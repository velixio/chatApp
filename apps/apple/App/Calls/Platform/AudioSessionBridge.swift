#if os(iOS)
import AVFoundation
import CallCore
#if canImport(WebRTC)
import WebRTC
#endif

/// Connects CallKit's audio session activation to WebRTC. Audio starts only after `didActivate`.
/// WebRTC is optional here: until plan 3's package is linked the WebRTC calls compile out.
@MainActor
final class AudioSessionBridge {
    static let category: AVAudioSession.Category = .playAndRecord
    static let mode: AVAudioSession.Mode = .voiceChat
    static let options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP]

    private(set) var isActive = false
    /// An external output (headphones, Bluetooth, car, USB, AirPlay) is connected. Updated when the session is
    /// set up and on new or lost devices, never on our own speaker override (which hides the output but not the device).
    private(set) var externalConnected = false
    /// Called on the main actor when `externalConnected` changes during a call.
    var onExternalChange: ((Bool) -> Void)?
    private var routeObserver: (any NSObjectProtocol)?

    init() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated { self?.routeChanged(reason) }
        }
        #if canImport(WebRTC)
        RTCAudioSession.sharedInstance().useManualAudio = true
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        #endif
    }

    /// Sets the category before the call is reported or started, so CallKit activates the right session.
    func configure() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(Self.category, mode: Self.mode, options: Self.options)
        externalConnected = Self.hasExternalOutput(session)
    }

    /// Only a device coming or going matters; category changes and our own overrides are not a plug event.
    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
        refreshExternal()
    }

    private func refreshExternal() {
        let now = Self.hasExternalOutput(AVAudioSession.sharedInstance())
        guard now != externalConnected else { return }
        externalConnected = now
        onExternalChange?(now)
    }

    private static let externalPorts: Set<AVAudioSession.Port> = [
        .headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .carAudio, .usbAudio, .airPlay, .HDMI, .lineOut, .headsetMic,
    ]

    /// The route's outputs, plus the available inputs: a Bluetooth headset stays in `availableInputs` while the
    /// output is overridden to the speaker.
    static func hasExternalOutput(_ session: AVAudioSession) -> Bool {
        if session.currentRoute.outputs.contains(where: { externalPorts.contains($0.portType) }) { return true }
        return (session.availableInputs ?? []).contains { externalPorts.contains($0.portType) }
    }

    /// Logs the session state: values from fixed sets, the route as a port type only.
    func logState(_ session: AVAudioSession = .sharedInstance()) {
        #if canImport(WebRTC)
        let enabled = RTCAudioSession.sharedInstance().isAudioEnabled
        #else
        let enabled = false
        #endif
        CallDiagnostics.log(CallDiagnostics.audioSessionLine(
            active: isActive, enabled: enabled, category: session.category.rawValue, mode: session.mode.rawValue,
            route: session.currentRoute.outputs.first?.portType.rawValue ?? "none"))
    }

    func didActivate(_ session: AVAudioSession) {
        isActive = true
        externalConnected = Self.hasExternalOutput(session)
        #if canImport(WebRTC)
        let rtc = RTCAudioSession.sharedInstance()
        rtc.audioSessionDidActivate(session)
        rtc.isAudioEnabled = true
        #endif
        logState(session)
    }

    func didDeactivate(_ session: AVAudioSession) {
        isActive = false
        #if canImport(WebRTC)
        let rtc = RTCAudioSession.sharedInstance()
        rtc.isAudioEnabled = false
        rtc.audioSessionDidDeactivate(session)
        #endif
    }

    func setSpeaker(_ on: Bool) {
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }
}
#endif
