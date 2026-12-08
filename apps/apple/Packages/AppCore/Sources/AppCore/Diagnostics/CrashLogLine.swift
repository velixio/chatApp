import Foundation

/// What the app reads from one MetricKit crash or hang diagnostic. No message text or contact data is in MetricKit.
public struct CrashLogInput: Sendable {
    public enum Kind: Sendable { case crash, hang }
    public var kind: Kind
    public var at: Date
    public var appVersion: String, appBuild: String, osVersion: String
    /// Mach exception type and BSD signal numbers; `nil` for hangs.
    public var exceptionType: Int?, signal: Int?
    public var terminationReason: String?, exceptionReason: String?
    /// `MXCallStackTree.jsonRepresentation()`.
    public var callStackJSON: Data
    /// Name of the app's main binary, to pick the top app frame.
    public var appBinary: String

    public init(kind: Kind, at: Date, appVersion: String, appBuild: String, osVersion: String,
                exceptionType: Int?, signal: Int?, terminationReason: String?, exceptionReason: String?,
                callStackJSON: Data, appBinary: String) {
        self.kind = kind; self.at = at; self.appVersion = appVersion; self.appBuild = appBuild
        self.osVersion = osVersion; self.exceptionType = exceptionType; self.signal = signal
        self.terminationReason = terminationReason; self.exceptionReason = exceptionReason
        self.callStackJSON = callStackJSON; self.appBinary = appBinary
    }
}

/// Builds the one uploaded log line (level `crash`, or `fault` for hangs, cat `app.crash`) for a diagnostic.
public enum CrashLogLine {
    public static let maxFrames = 150
    public static let maxLength = AppLogLine.maxCrashMessageLength
    public static let cat = "app.crash"

    private struct Frame { var binary: String, uuid: String, offset: UInt64? }

    public static func make(_ input: CrashLogInput) -> AppLogLine {
        let frames = parse(input.callStackJSON)
        var lines = [signature(input, frames)]
        lines.append("app \(input.appVersion) (\(input.appBuild))")
        lines.append("os \(input.osVersion)")
        if let t = input.terminationReason, !t.isEmpty { lines.append("termination \(t)") }
        if let r = input.exceptionReason, !r.isEmpty { lines.append("objc \(r)") }
        for f in frames.prefix(maxFrames) {
            lines.append("\(f.binary) \(f.uuid) +\(hex(f.offset))")
        }
        var msg = lines.joined(separator: "\n")
        if msg.count > maxLength { msg = String(msg.prefix(maxLength)) }
        return AppLogLine(at: input.at, level: input.kind == .crash ? .crash : .fault, cat: cat, msg: msg)
    }

    private static func signature(_ input: CrashLogInput, _ frames: [Frame]) -> String {
        let head: String
        switch input.kind {
        case .hang: head = "hang"
        case .crash:
            let type = input.exceptionType.map { exceptionNames[$0] ?? "EXC_\($0)" } ?? "EXC_UNKNOWN"
            let sig = input.signal.map { signalNames[$0] ?? "SIG\($0)" } ?? "SIG_UNKNOWN"
            head = "\(type) \(sig)"
        }
        let top = frames.first { $0.binary == input.appBinary } ?? frames.first
        return "\(head) · " + (top.map { "\($0.binary)+\(hex($0.offset))" } ?? "no frames")
    }

    private static func hex(_ offset: UInt64?) -> String { offset.map { "0x" + String($0, radix: 16) } ?? "0x?" }

    /// The attributed thread's frames, crash site first (MetricKit's root frame is the crashing one).
    private static func parse(_ json: Data) -> [Frame] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        guard var node = (stack["callStackRootFrames"] as? [[String: Any]])?.first else { return [] }
        var frames: [Frame] = []
        for _ in 0..<10_000 {
            frames.append(Frame(binary: (node["binaryName"] as? String) ?? "unknown",
                                uuid: (node["binaryUUID"] as? String) ?? "unknown",
                                offset: (node["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value))
            guard let next = (node["subFrames"] as? [[String: Any]])?.first else { break }
            node = next
        }
        return frames
    }

    private static let exceptionNames: [Int: String] = [
        1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION", 5: "EXC_SOFTWARE",
        6: "EXC_BREAKPOINT", 7: "EXC_SYSCALL", 8: "EXC_MACH_SYSCALL", 9: "EXC_RPC_ALERT", 10: "EXC_CRASH",
        11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
    ]
    private static let signalNames: [Int: String] = [
        1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGEMT", 8: "SIGFPE",
        9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE", 14: "SIGALRM", 15: "SIGTERM",
    ]
}
