import Foundation

/// Device health metrics (spec 2026-12-07-device-health-metrics). Pure decisions; the app reads the platform values.

public enum MetricEvent: String, Codable, Sendable {
    case tick, foreground, background, thermal
    case callStart = "call_start"
    case callEnd = "call_end"
}

public enum MetricActivity: String, Codable, Sendable {
    case idle, chat
    case callAudio = "call_audio"
    case callVideo = "call_video"
}

public enum MetricCallKind: Sendable { case audio, video }

/// Totals for the call so far (bytes with packet overhead, the same count as "Data used"). Never negative.
public struct MetricCallTotals: Equatable, Sendable {
    public let bytesSent: Int64, bytesReceived: Int64, seconds: Int
    public init(bytesSent: Int64, bytesReceived: Int64, seconds: Int) {
        self.bytesSent = max(0, bytesSent); self.bytesReceived = max(0, bytesReceived); self.seconds = max(0, seconds)
    }
}

/// One sample. `nil` battery fields are sent as JSON null (desktop Mac). `battery_temp_c` is always null on Apple.
public struct MetricSample: Codable, Equatable, Sendable {
    public var at: Date
    public var event: MetricEvent
    public var activity: MetricActivity
    public var thermal: Int
    public var batteryPct: Int?
    public var charging: Bool?
    public var lowPower: Bool
    public var cpuMs: Int
    public var memMb: Int
    /// Call totals so far; set only on `call_end` samples and on ticks during a call.
    public var callBytesSent: Int64?
    public var callBytesReceived: Int64?
    public var callSeconds: Int?

    public init(at: Date, event: MetricEvent, activity: MetricActivity, thermal: Int, batteryPct: Int?, charging: Bool?,
                lowPower: Bool, cpuMs: Int, memMb: Int,
                callBytesSent: Int64? = nil, callBytesReceived: Int64? = nil, callSeconds: Int? = nil) {
        self.at = at; self.event = event; self.activity = activity; self.thermal = thermal
        self.batteryPct = batteryPct; self.charging = charging; self.lowPower = lowPower
        self.cpuMs = cpuMs; self.memMb = memMb
        self.callBytesSent = callBytesSent; self.callBytesReceived = callBytesReceived; self.callSeconds = callSeconds
    }
}

public enum DeviceMetrics {
    /// A sample every 5 minutes while the app is in the foreground.
    public static let tickInterval: TimeInterval = 300

    public static func tickDue(now: Date, lastTick: Date?, foreground: Bool) -> Bool {
        guard foreground else { return false }
        guard let lastTick else { return true }
        return now.timeIntervalSince(lastTick) >= tickInterval
    }

    #if canImport(Darwin)
    /// 0 nominal, 1 fair, 2 serious, 3 critical. `ProcessInfo.ThermalState` exists only on Apple platforms.
    public static func thermal(_ state: ProcessInfo.ThermalState) -> Int {
        switch state {
        case .nominal: 0
        case .fair: 1
        case .serious: 2
        case .critical: 3
        @unknown default: 3
        }
    }
    #endif

    /// A call wins over the scene; no call in the background is idle.
    public static func activity(foreground: Bool, call: MetricCallKind?) -> MetricActivity {
        switch call {
        case .audio: .callAudio
        case .video: .callVideo
        case nil: foreground ? .chat : .idle
        }
    }

    /// Call totals go on `call_end` samples and on ticks during a call; every other sample leaves them out.
    public static func totals(for event: MetricEvent, call: MetricCallKind?, latest: MetricCallTotals?) -> MetricCallTotals? {
        switch event {
        case .callEnd: latest
        case .tick: call == nil ? nil : latest
        default: nil
        }
    }

    /// CPU time used since the previous sample, in ms. The first sample and a counter that went back are 0.
    public static func cpuDeltaMs(total: Int, previous: Int?) -> Int {
        guard let previous else { return 0 }
        return max(0, total - previous)
    }
}

public struct DeviceMetricsInfo: Equatable, Sendable {
    public var platform: String, model: String, os: String, appVersion: String, appBuild: String
    public init(platform: String, model: String, os: String, appVersion: String, appBuild: String) {
        self.platform = platform; self.model = model; self.os = os; self.appVersion = appVersion; self.appBuild = appBuild
    }
}

public struct DeviceMetricsBatch: Equatable, Sendable {
    public let samples: [MetricSample]
    public let metrickit: [Data]
}

public enum UploadTrigger: Sendable { case foreground, background }

/// The on-device queue and upload schedule.
public struct DeviceMetricsQueue: Codable, Equatable, Sendable {
    public static let sampleCap = 2000
    public static let batchSize = 200
    public static let metrickitCap = 20
    /// One MetricKit payload above this is dropped (the server body cap is 512 KiB).
    public static let metrickitMaxBytes = 128 * 1024
    /// MetricKit bytes in one upload, so the body stays under the server's 512 KiB cap with 200 samples.
    public static let metrickitBatchBytes = 256 * 1024
    public static let foregroundUploadInterval: TimeInterval = 3600
    public static let retryInterval: TimeInterval = 300

    public private(set) var samples: [MetricSample] = []
    public private(set) var metrickit: [Data] = []
    public private(set) var lastSuccess: Date?
    public private(set) var lastFailure: Date?

    public init() {}

    public mutating func add(_ sample: MetricSample) {
        samples.append(sample)
        if samples.count > Self.sampleCap { samples.removeFirst(samples.count - Self.sampleCap) }
    }

    /// Keeps a MetricKit JSON payload as is. Anything that is not a JSON object, or is too large, is dropped.
    public mutating func addMetricKit(_ json: Data) {
        guard json.count <= Self.metrickitMaxBytes,
              (try? JSONSerialization.jsonObject(with: json)) is [String: Any] else { return }
        metrickit.append(json)
        if metrickit.count > Self.metrickitCap { metrickit.removeFirst(metrickit.count - Self.metrickitCap) }
    }

    public func uploadDue(now: Date, trigger: UploadTrigger) -> Bool {
        guard !samples.isEmpty || !metrickit.isEmpty else { return false }
        if let lastFailure, now.timeIntervalSince(lastFailure) < Self.retryInterval { return false }
        switch trigger {
        case .background: return true
        case .foreground:
            guard let lastSuccess else { return true }
            return now.timeIntervalSince(lastSuccess) >= Self.foregroundUploadInterval
        }
    }

    /// Up to 200 samples, oldest first, with the queued MetricKit payloads.
    public func nextBatch() -> DeviceMetricsBatch? {
        guard !samples.isEmpty || !metrickit.isEmpty else { return nil }
        var kit: [Data] = [], bytes = 0
        for item in metrickit {
            bytes += item.count
            if bytes > Self.metrickitBatchBytes { break }
            kit.append(item)
        }
        return DeviceMetricsBatch(samples: Array(samples.prefix(Self.batchSize)), metrickit: kit)
    }

    /// Removes what the batch carried after the server accepted it.
    public mutating func sent(_ batch: DeviceMetricsBatch) {
        samples.removeFirst(min(batch.samples.count, samples.count))
        metrickit.removeFirst(min(batch.metrickit.count, metrickit.count))
    }

    public mutating func uploadSucceeded(at: Date) { lastSuccess = at; lastFailure = nil }
    public mutating func uploadFailed(at: Date) { lastFailure = at }

    /// Sign-out: forget every waiting sample and MetricKit payload.
    public mutating func clear() {
        samples = []
        metrickit = []
        lastFailure = nil
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    public static func decode(_ data: Data) -> DeviceMetricsQueue? { try? JSONDecoder().decode(DeviceMetricsQueue.self, from: data) }
}

/// The POST body: `{"platform","model","os","appVersion","appBuild","samples":[...],"metrickit":[...]}`.
public enum DeviceMetricsBody {
    public static func encode(_ batch: DeviceMetricsBatch, info: DeviceMetricsInfo) throws -> Data {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        let samples: [[String: Any]] = batch.samples.map { s in
            var o: [String: Any] = [
                "at": f.string(from: s.at),
                "event": s.event.rawValue,
                "activity": s.activity.rawValue,
                "thermal": s.thermal,
                "battery_pct": s.batteryPct.map { $0 as Any } ?? NSNull(),
                "charging": s.charging.map { $0 as Any } ?? NSNull(),
                "low_power": s.lowPower,
                "battery_temp_c": NSNull(),
                "cpu_ms": s.cpuMs,
                "mem_mb": s.memMb,
            ]
            if let v = s.callBytesSent { o["call_bytes_sent"] = v }
            if let v = s.callBytesReceived { o["call_bytes_received"] = v }
            if let v = s.callSeconds { o["call_seconds"] = v }
            return o
        }
        let kit: [Any] = batch.metrickit.compactMap { try? JSONSerialization.jsonObject(with: $0) }
        let body: [String: Any] = [
            "platform": info.platform, "model": info.model, "os": info.os,
            "appVersion": info.appVersion, "appBuild": info.appBuild,
            "samples": samples, "metrickit": kit,
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
}
