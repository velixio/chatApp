import AppCore
import Foundation
import MetricKit
import ServerKit
#if os(iOS)
import UIKit
#else
import AppKit
import IOKit.ps
#endif

/// Device health metrics (docs/superpowers/specs/2026-12-07-device-health-metrics.md). The decisions (schedule, queue,
/// batches, mapping, body) live in `AppCore.DeviceMetrics*`; this class reads the platform and talks to the server.
/// Never reads location, contacts, message data, names, addresses or other apps.
@MainActor
final class DeviceMetricsRecorder {
    enum CallEvent { case start, end }

    private let client: @MainActor () -> ServerClient?
    private let fileURL: URL?
    private var queue: DeviceMetricsQueue
    private var foreground = false
    private var callKind: MetricCallKind?
    private var callTotals: MetricCallTotals?
    private var lastTick: Date?
    private var lastCPUMs: Int?
    private var tickTask: Task<Void, Never>?
    private var uploading = false
    private var thermalObserver: NSObjectProtocol?
    private let kit = MetricKitReceiver()

    init(client: @escaping @MainActor () -> ServerClient?) {
        self.client = client
        let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        fileURL = base?.appendingPathComponent("device-metrics.json")
        queue = fileURL.flatMap { try? Data(contentsOf: $0) }.flatMap(DeviceMetricsQueue.decode) ?? DeviceMetricsQueue()
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.record(.thermal) }
        }
        // MetricKit calls from any thread.
        kit.onPayload = { [weak self] json in
            Task { @MainActor in self?.addMetricKit(json) }
        }
        MXMetricManager.shared.add(kit)
    }

    // MARK: - Lifecycle

    func enteredForeground() {
        guard !foreground else { return }
        foreground = true
        record(.foreground)
        lastTick = Date()
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(DeviceMetrics.tickInterval))
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
        // A pending queue from the last run goes out if the hour has passed.
        upload(.foreground)
    }

    func enteredBackground() {
        guard foreground else { return }
        record(.background)
        foreground = false
        tickTask?.cancel()
        tickTask = nil
        #if os(iOS)
        let app = UIApplication.shared
        var id = UIBackgroundTaskIdentifier.invalid
        id = app.beginBackgroundTask { app.endBackgroundTask(id) }
        upload(.background) { app.endBackgroundTask(id) }
        #else
        upload(.background)
        #endif
    }

    func call(_ event: CallEvent, video: Bool, totals: MetricCallTotals? = nil) {
        switch event {
        case .start: callKind = video ? .video : .audio; callTotals = nil
        case .end: if let totals { callTotals = totals }
        }
        record(event == .start ? .callStart : .callEnd)
        if event == .end { callKind = nil; callTotals = nil }
    }

    /// The call's running totals, kept for the next tick and the call-end sample.
    func callTotalsChanged(_ totals: MetricCallTotals) {
        if callKind != nil { callTotals = totals }
    }

    /// A video call turned its camera on or off.
    func callVideoChanged(_ video: Bool) {
        if callKind != nil { callKind = video ? .video : .audio }
    }

    // MARK: - Sampling

    private func tick() {
        let now = Date()
        guard DeviceMetrics.tickDue(now: now, lastTick: lastTick, foreground: foreground) else { return }
        lastTick = now
        record(.tick)
        upload(.foreground)
    }

    private func record(_ event: MetricEvent) {
        let now = Date()
        let power = Self.readBattery()
        let cpu = Self.cpuTotalMs()
        let delta = DeviceMetrics.cpuDeltaMs(total: cpu, previous: lastCPUMs)
        lastCPUMs = cpu
        let totals = DeviceMetrics.totals(for: event, call: callKind, latest: callTotals)
        queue.add(MetricSample(
            at: now, event: event, activity: DeviceMetrics.activity(foreground: foreground, call: callKind),
            thermal: DeviceMetrics.thermal(ProcessInfo.processInfo.thermalState),
            batteryPct: power.pct, charging: power.charging, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            cpuMs: delta, memMb: Self.memoryMB(),
            callBytesSent: totals?.bytesSent, callBytesReceived: totals?.bytesReceived, callSeconds: totals?.seconds))
        persist()
    }

    private func addMetricKit(_ json: Data) {
        queue.addMetricKit(json)
        persist()
    }

    /// Sign-out: forget every waiting sample and MetricKit payload, so one account's data never goes out under the next.
    func clear() {
        queue.clear()
        persist()
    }

    private func persist() {
        guard let fileURL, let data = try? queue.encoded() else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: - Upload

    private func upload(_ trigger: UploadTrigger, done: (@MainActor () -> Void)? = nil) {
        guard !uploading, let client = client(), queue.uploadDue(now: Date(), trigger: trigger) else { done?(); return }
        uploading = true
        let info = Self.info()
        Task { [weak self] in
            // Batches of 200 until the queue is empty or one fails.
            while let self, let batch = self.queue.nextBatch() {
                do {
                    let body = try DeviceMetricsBody.encode(batch, info: info)
                    try await client.postDeviceDiagnostics(body: body)
                    self.queue.sent(batch)
                    self.queue.uploadSucceeded(at: Date())
                } catch let error as ServerError where error.status == 400 || error.status == 413 {
                    // The server rejected this batch for good; retrying would loop forever, so drop it.
                    self.queue.sent(batch)
                } catch {
                    self.queue.uploadFailed(at: Date())
                    break
                }
            }
            self?.persist()
            self?.uploading = false
            done?()
        }
    }

    // MARK: - Platform reads

    private static func info() -> DeviceMetricsInfo {
        let bundle = Bundle.main.infoDictionary
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let platform = "iphone", key = "hw.machine"
        #else
        let platform = "mac", key = "hw.model"
        #endif
        return DeviceMetricsInfo(
            platform: platform, model: sysctlString(key) ?? "unknown",
            os: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            appVersion: bundle?["CFBundleShortVersionString"] as? String ?? "",
            appBuild: bundle?["CFBundleVersion"] as? String ?? "")
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func readBattery() -> (pct: Int?, charging: Bool?) {
        #if os(iOS)
        let device = UIDevice.current
        let level = device.batteryLevel
        let pct = level < 0 ? nil : min(100, max(0, Int((level * 100).rounded())))
        let charging: Bool?
        switch device.batteryState {
        case .charging, .full: charging = true
        case .unplugged: charging = false
        default: charging = nil
        }
        return (pct, charging)
        #else
        // A Mac without a battery (desktop) has no internal battery power source: both stay nil.
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (nil, nil) }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let pct = Swift.min(100, Swift.max(0, cur * 100 / max))
            return (pct, d[kIOPSIsChargingKey] as? Bool)
        }
        return (nil, nil)
        #endif
    }

    /// App CPU time (user + system) in ms since launch.
    private static func cpuTotalMs() -> Int {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func ms(_ t: timeval) -> Int { Int(t.tv_sec) * 1000 + Int(t.tv_usec) / 1000 }
        return ms(usage.ru_utime) + ms(usage.ru_stime)
    }

    /// App memory footprint in MB (`task_vm_info.phys_footprint`).
    private static func memoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }
}

/// Receives the daily MetricKit payload and diagnostic payloads (hangs, CPU exceptions) as JSON.
final class MetricKitReceiver: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    var onPayload: (@Sendable (Data) -> Void)?

    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads { onPayload?(p.jsonRepresentation()) }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads { onPayload?(p.jsonRepresentation()) }
    }
}
