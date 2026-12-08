import Foundation

/// Log lines of a process that never uploads (the notification extension), kept in a small file in the shared
/// container. The app moves them into its own upload queue (spec 2026-12-08-app-logging-coverage). At most 500
/// lines are kept; the oldest go first. Lines keep their original times.
public struct ExtensionLogFile: Sendable {
    public static let maxLines = 500
    public static let fileName = "extension-logs.json"
    private let url: URL

    public init(url: URL) { self.url = url }

    public init(container: URL) { url = container.appendingPathComponent(Self.fileName) }

    /// Pure: the stored lines plus the new one, cut to the newest 500.
    public static func appending(_ line: AppLogLine, to lines: [AppLogLine]) -> [AppLogLine] {
        var all = lines
        all.append(line)
        if all.count > maxLines { all.removeFirst(all.count - maxLines) }
        return all
    }

    /// Adds one line. Best effort: a failure to write loses the line, nothing else.
    public func append(_ line: AppLogLine) {
        let current = Self.decode((try? Data(contentsOf: url)) ?? Data())
        let next = Self.appending(line, to: current)
        guard let data = try? JSONEncoder().encode(next) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The app's side: takes every stored line and clears the file. The file is renamed first (atomic), so a line
    /// the extension writes meanwhile goes to a new file and is not lost.
    public func take() -> [AppLogLine] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return [] }
        let taken = url.appendingPathExtension("taken")
        try? fm.removeItem(at: taken)
        do { try fm.moveItem(at: url, to: taken) } catch { return [] }
        let lines = Self.decode((try? Data(contentsOf: taken)) ?? Data())
        try? fm.removeItem(at: taken)
        return lines
    }

    static func decode(_ data: Data) -> [AppLogLine] {
        (try? JSONDecoder().decode([AppLogLine].self, from: data)) ?? []
    }
}
