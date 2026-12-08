import Foundation
import AVFoundation
import AppCore
import CallCore
import CoreMedia
import os
@preconcurrency import WebRTC

/// Camera capture and sender limits for a video tier. UNVERIFIED against WebRTC M156 (not compiled here).
/// Tier values come from CallCore (`MediaLogic.videoParameters`, which reads `VideoLadder`).
// @unchecked Sendable: the mutable fields (`position`, `running`, `lastTierStore`) are only touched under `lock`, the rest are immutable `let`s, and WebRTC's sender, source and capturer accept calls from any thread.
final class VideoController: @unchecked Sendable {
    private static let log = Logger(subsystem: "app.messenger", category: "calls")
    private let source: RTCVideoSource
    private let track: RTCVideoTrack
    /// Nil until the peer connection exists: the camera and the local picture start first (self-view at the tap).
    private var senderStore: RTCRtpSender?   // behind `lock`
    /// Nil for an early-video preview connection: it shares the call's camera and never starts or stops capture.
    private let capturer: RTCCameraVideoCapturer?
    /// The controller that owns the camera this one shares (preview connections only). Its capture size decides how far
    /// this connection's encoder scales the picture down, because the shared source cannot be resized per connection.
    private let following: VideoController?
    private let lock = NSLock()
    private var position: AVCaptureDevice.Position = .front   // behind `lock`
    private var running: Int?                                  // fps of the running capture; nil when stopped (behind `lock`)

    init(source: RTCVideoSource, track: RTCVideoTrack, sender: RTCRtpSender?, capturer: RTCCameraVideoCapturer?,
         following: VideoController? = nil) {
        self.source = source; self.track = track; self.senderStore = sender; self.capturer = capturer
        self.following = following
    }

    /// The peer connection's video sender, once it exists. The next `setVideo` applies the tier's limits to it.
    func attach(sender: RTCRtpSender) { lock.withLock { senderStore = sender } }

    /// A preview connection that becomes the call's media keeps the camera state of the controller it replaces.
    func inherit(from other: VideoController?) {
        guard let other else { return }
        let (p, r, t, o, f) = other.lock.withLock { (other.position, other.running, other.lastTierStore, other.adaptedHeightStore, other.formatHeightStore) }
        lock.withLock { position = p; running = r; lastTierStore = t; adaptedHeightStore = o; formatHeightStore = f }
    }

    private var adaptedHeightStore: Int?   // height the source is adapted to by the last setVideo (behind `lock`)
    private var formatHeightStore: Int?    // height of the camera format actually running (behind `lock`)

    /// The height the shared source outputs now: the adapted size, at most the camera format's height.
    /// A preview connection scales its encoder from this, not from the capture size.
    var outputHeight: Int? {
        lock.withLock { adaptedHeightStore.map { MediaLogic.outputHeight(planHeight: $0, formatHeight: formatHeightStore) } }
    }

    /// True when the device has a front and a back camera (iPhone). Always false on a Mac.
    static var canSwitchCamera: Bool {
        #if os(iOS)
        let devices = RTCCameraVideoCapturer.captureDevices()
        return devices.contains { $0.position == .front } && devices.contains { $0.position == .back }
        #else
        return false
        #endif
    }

    /// Camera format for `tier`: the exact size, else the nearest larger, else the largest (rule in `VideoFormatPicker`).
    static func format(for tier: VideoTier, available: [AVCaptureDevice.Format]) -> AVCaptureDevice.Format? {
        let sizes = available.map { f -> VideoSize in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let fps = f.videoSupportedFrameRateRanges.map { Int($0.maxFrameRate.rounded()) }.max() ?? Int.max
            return VideoSize(width: Int(d.width), height: Int(d.height), maxFps: fps)
        }
        return VideoFormatPicker.index(in: sizes, for: tier).map { available[$0] }
    }

    /// `ceiling` is the data mode in effect for the call; the tier is clamped to what it allows.
    func setVideo(_ requested: VideoTier?, ceiling: DataMode) async {
        let sender = lock.withLock { senderStore }
        Self.log.info("setVideo requested=\(String(describing: requested), privacy: .public) ceiling=\(String(describing: ceiling), privacy: .public) hasCapturer=\(self.capturer != nil, privacy: .public)")
        guard let tier = MediaLogic.effectiveTier(requested, ceiling: ceiling) else {
            Self.log.info("setVideo: no effective tier, video stopped")
            track.isEnabled = false
            sender?.track = nil   // no frames, so the peer sees the video stop
            if let capturer {
                await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in capturer.stopCapture { k.resume() } }
            }
            lock.withLock { running = nil }
            return
        }
        let p = MediaLogic.videoParameters(tier)
        // A preview connection cannot resize the shared source (that would change the call's own picture), so its
        // encoder scales down from whatever the camera captures.
        let scale = capturer == nil ? MediaLogic.followerScale(ownerOutputHeight: following?.outputHeight, tierHeight: p.height) : 1.0
        if let sender {
            let params = sender.parameters
            for e in params.encodings {
                e.maxBitrateBps = NSNumber(value: p.maxBitrate)
                e.maxFramerate = NSNumber(value: p.fps)
                e.scaleResolutionDownBy = NSNumber(value: scale)
            }
            sender.parameters = params
        }
        track.isEnabled = true
        sender?.track = track
        for (i, e) in (sender?.parameters.encodings ?? []).enumerated() {
            CallDiagnostics.log(CallDiagnostics.encodingLine(
                active: e.isActive, maxBitrateBps: e.maxBitrateBps?.intValue, maxFramerate: e.maxFramerate?.intValue,
                scaleResolutionDownBy: e.scaleResolutionDownBy?.doubleValue, index: i))
        }
        guard capturer != nil else { return }
        // The camera runs at the ceiling's top tier format and stays there: a tier change only adapts the output size.
        // It restarts only when video turns on, the ceiling needs another format, or the camera is switched.
        let (isRunning, captured) = lock.withLock { (running != nil, lastTierStore) }
        let plan = MediaLogic.capturePlan(running: isRunning, capturedTier: captured, tier: tier, ceiling: ceiling)
        lock.withLock { adaptedHeightStore = plan.height }
        source.adaptOutputFormat(toWidth: Int32(plan.width), height: Int32(plan.height), fps: Int32(plan.fps))
        if !plan.restart {
            Self.log.info("adaptOutput tier=\(String(describing: tier), privacy: .public) size=\(plan.width, privacy: .public)x\(plan.height, privacy: .public) fps=\(plan.fps, privacy: .public) (capture \(self.capturedSizeText, privacy: .public) kept)")
            return
        }
        await startCapture(tier: plan.captureTier, fps: MediaLogic.videoParameters(plan.captureTier).fps, position: lock.withLock { position })
    }

    private var capturedSizeText: String {
        guard let t = lastTier else { return "none" }
        let p = MediaLogic.videoParameters(t)
        return "\(p.width)x\(p.height)"
    }

    /// Restarts capture on the other camera at the same tier. Does nothing when capture is not running
    /// or the device has no second camera.
    func switchCamera() async {
        let (fps, current) = lock.withLock { (running, position) }
        guard let fps, let tier = lastTier else { return }
        let target: AVCaptureDevice.Position = current == .front ? .back : .front
        guard RTCCameraVideoCapturer.captureDevices().contains(where: { $0.position == target }) else {
            Self.log.info("switchCamera: no camera at the target position")
            return
        }
        await startCapture(tier: tier, fps: fps, position: target)
    }

    private var lastTierStore: VideoTier?   // behind `lock`
    private var lastTier: VideoTier? { lock.withLock { lastTierStore } }

    private func startCapture(tier: VideoTier, fps: Int, position wanted: AVCaptureDevice.Position) async {
        let devices = RTCCameraVideoCapturer.captureDevices()
        guard let device = devices.first(where: { $0.position == wanted }) ?? devices.first else {
            Self.log.error("startCapture: no camera device (count=\(devices.count, privacy: .public))")
            return
        }
        guard let format = Self.format(for: tier, available: RTCCameraVideoCapturer.supportedFormats(for: device)) else {
            Self.log.error("startCapture: no camera format for tier \(String(describing: tier), privacy: .public)")
            return
        }
        guard let capturer else {
            Self.log.error("startCapture: no capturer")
            return
        }
        // The camera may not offer the tier's size or rate (a Mac camera that stops at 720p, or 24 fps at 1080p): the best
        // format is used at the rate it supports, and logged.
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let maxFps = format.videoSupportedFrameRateRanges.map { Int($0.maxFrameRate.rounded()) }.max() ?? 0
        let fps = maxFps > 0 ? min(fps, maxFps) : fps
        do {
            try await capturer.startCapture(with: device, format: format, fps: fps)
            Self.log.info("startCapture: running tier=\(String(describing: tier), privacy: .public) fps=\(fps, privacy: .public) format=\(d.width, privacy: .public)x\(d.height, privacy: .public) formatMaxFps=\(maxFps, privacy: .public)")
            lock.withLock { position = device.position; running = fps; lastTierStore = tier; formatHeightStore = Int(d.height) }
        } catch {
            Self.log.error("startCapture failed: \(String(describing: error), privacy: .public)")
            lock.withLock { running = nil }
        }
    }
}
