import Foundation

/// Reads the JSON of a MetricKit call stack tree (`MXCallStackTree.jsonRepresentation()`) into report frames.
/// Only the binary's name and the offset are used; nothing else in the tree is read.
public enum CrashCallStack {
    /// Frames, oldest first (the crash site last), at most `ReportEvent.maxFrames`. In MetricKit the root frame is the
    /// crashing one and its sub frames are its callers, so the crash site is kept when there are too many. Empty when the JSON is not a call stack tree.
    public static func frames(from json: Data, appBinary: String) -> [ReportFrame] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        guard var node = (stack["callStackRootFrames"] as? [[String: Any]])?.first else { return [] }
        var frames: [ReportFrame] = []
        var guardCount = 0
        while guardCount < 10_000 {
            guardCount += 1
            let binary = (node["binaryName"] as? String) ?? "unknown"
            let offset = (node["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value
            let function = offset.map { "offset 0x" + String($0, radix: 16) } ?? "unknown"
            frames.append(ReportFrame(module: binary, function: function, inApp: binary == appBinary))
            guard let next = (node["subFrames"] as? [[String: Any]])?.first else { break }
            node = next
        }
        return Array(frames.prefix(ReportEvent.maxFrames).reversed())
    }

    /// The version number inside MetricKit's OS text (`iPhone OS 17.4 (21E219)` gives `17.4`); `nil` when there is none.
    public static func osVersion(from text: String) -> String? {
        text.split(separator: " ").map(String.init).first { part in
            part.first?.isNumber == true && part.allSatisfy { $0.isNumber || $0 == "." }
        }
    }
}
