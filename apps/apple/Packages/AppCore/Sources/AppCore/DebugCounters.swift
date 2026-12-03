import Foundation

/// Named counters and short traces for finding a redraw or layout loop. The app uses them in debug builds only.
/// Safe from any thread, so a background heartbeat can still write them out while the main thread is stuck.
public final class DebugCounters: @unchecked Sendable {
    /// One traced event: a label and up to four numbers (a size asked and a size answered, an offset and a height).
    public struct Entry: Equatable, Sendable {
        public let label: String
        public let a: Double
        public let b: Double
        public let c: Double
        public let d: Double
    }

    private let lock = NSLock()
    private let traceCapacity: Int
    private let channelCapacities: [String: Int]
    private var names: [String]
    private var counts: [String: Int] = [:]
    private var channels: [String] = []
    private var traces: [String: [Entry]] = [:]
    private var changes = 0

    /// `names` fixes the order of the summary and shows a counter that never ran as 0.
    /// `channelCapacities` gives a channel its own length (a channel of many rows needs more than 24).
    public init(names: [String] = [], traceCapacity: Int = 24, channelCapacities: [String: Int] = [:]) {
        self.channelCapacities = channelCapacities
        self.names = names
        self.traceCapacity = max(1, traceCapacity)
    }

    public func add(_ name: String, _ amount: Int = 1) {
        lock.lock()
        defer { lock.unlock() }
        if counts[name] == nil, !names.contains(name) { names.append(name) }
        counts[name, default: 0] += amount
        changes += 1
    }

    public func value(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[name, default: 0]
    }

    /// Keeps the last `traceCapacity` entries of each channel: in a loop they show what repeats.
    public func trace(_ channel: String, label: String = "", _ a: Double = 0, _ b: Double = 0, _ c: Double = 0, _ d: Double = 0) {
        lock.lock()
        defer { lock.unlock() }
        if traces[channel] == nil { channels.append(channel) }
        var entries = traces[channel] ?? []
        entries.append(Entry(label: label, a: a, b: b, c: c, d: d))
        let capacity = max(1, channelCapacities[channel] ?? traceCapacity)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        traces[channel] = entries
        changes += 1
    }

    public func entries(_ channel: String) -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return traces[channel] ?? []
    }

    /// Back to zero; the names and their order stay.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        counts = [:]
        traces = [:]
        channels = []
        changes += 1
    }

    /// Goes up with every change; a heartbeat compares it to know whether to write.
    public var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return changes
    }

    /// "listBody=3 loadOlder=0": every counter, in the order of the names.
    public var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return summaryLocked()
    }

    /// The summary, then one line per traced entry, oldest first.
    public var report: String {
        lock.lock()
        defer { lock.unlock() }
        var lines = [summaryLocked()]
        for channel in channels {
            for entry in traces[channel] ?? [] {
                let numbers = [entry.a, entry.b, entry.c, entry.d].map(Self.number).joined(separator: " ")
                lines.append(entry.label.isEmpty ? "\(channel): \(numbers)" : "\(channel): \(entry.label) \(numbers)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func summaryLocked() -> String {
        names.map { "\($0)=\(counts[$0, default: 0])" }.joined(separator: " ")
    }

    /// One decimal; "nil" for not-a-number (a size that was not given) and "inf" for an unlimited one.
    private static func number(_ value: Double) -> String {
        if value.isNaN { return "nil" }
        let tenths = (value * 10).rounded()
        guard abs(tenths) < 1e15 else { return value < 0 ? "-inf" : "inf" }
        let whole = Int64(tenths) / 10
        let part = abs(Int64(tenths) % 10)
        let sign = tenths < 0 && whole == 0 ? "-" : ""
        return "\(sign)\(whole).\(part)"
    }

    /// Reads a summary back: "a=1 b=2" gives ["a": 1, "b": 2]. Words that are not `name=number` are skipped.
    public static func parse(_ summary: String) -> [String: Int] {
        var values: [String: Int] = [:]
        for word in summary.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
            let pair = word.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let number = Int(pair[1]) else { continue }
            values[String(pair[0])] = number
        }
        return values
    }
}

/// Writes the report of a `DebugCounters` to a file whenever it changed, from a background queue, so the file is
/// current while the main thread is busy or stuck. `onChange` gets the summary on that queue.
public final class DebugHeartbeat: @unchecked Sendable {
    private let counters: DebugCounters
    private let file: URL
    private let onChange: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "debug-heartbeat", qos: .utility)
    private let timer: DispatchSourceTimer
    private let started = Date()
    // Only the queue touches these two.
    private var lastChange = -1
    private var beats = 0

    public init(counters: DebugCounters, file: URL, interval: TimeInterval = 0.25,
                onChange: @escaping @Sendable (String) -> Void = { _ in }) {
        self.counters = counters
        self.file = file
        self.onChange = onChange
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in self?.beat() }
        timer.resume()
    }

    deinit { timer.cancel() }

    public func stop() { timer.cancel() }

    private func beat() {
        let change = counters.changeCount
        guard change != lastChange else { return }
        lastChange = change
        beats += 1
        let seconds = Int(Date().timeIntervalSince(started).rounded())
        let text = "write \(beats), \(seconds) s after the start\n\(counters.report)\n"
        try? text.write(to: file, atomically: true, encoding: .utf8)
        onChange(counters.summary)
    }
}
