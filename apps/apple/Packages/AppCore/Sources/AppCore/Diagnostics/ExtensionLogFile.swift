import Foundation

/// Log lines of a process that never uploads (the notification extension), kept in a small file in the shared
/// container. The app moves them into its own upload queue (spec 2026-12-08-app-logging-coverage). At most 500
/// lines are kept; the oldest go first. Lines keep their original times.
///
/// Writes in one process are serialised by a lock; between the extension and the app every read and write goes
/// through `NSFileCoordinator` (Apple platforms), so the app taking the file mid-write cannot duplicate or lose a
/// line. The file is written with protection "complete until first user authentication", so the extension can
/// write while the device is locked once it has been unlocked after start.
public struct ExtensionLogFile: Sendable {
    public static let maxLines = 500
    public static let fileName = "extension-logs.json"
    private static let processLock = NSLock()
    private let url: URL

    public init(url: URL) { self.url = url }

    public init(container: URL) { url = container.appendingPathComponent(Self.fileName) }

    private var takenURL: URL { url.appendingPathExtension("taken") }

    /// Pure: the stored lines plus the new ones, cut to the newest 500.
    public static func appending(_ new: [AppLogLine], to lines: [AppLogLine]) -> [AppLogLine] {
        var all = lines + new
        if all.count > maxLines { all.removeFirst(all.count - maxLines) }
        return all
    }

    public static func appending(_ line: AppLogLine, to lines: [AppLogLine]) -> [AppLogLine] {
        appending([line], to: lines)
    }

    /// Adds lines in one write. Best effort: a failure to write loses these lines, nothing else.
    public func append(contentsOf lines: [AppLogLine]) {
        guard !lines.isEmpty else { return }
        coordinated {
            let current = Self.decode((try? Data(contentsOf: url)) ?? Data())
            guard let data = try? JSONEncoder().encode(Self.appending(lines, to: current)) else { return }
            Self.write(data, to: url)
        }
    }

    public func append(_ line: AppLogLine) { append(contentsOf: [line]) }

    /// The app's side: every line waiting, oldest first. The file is emptied but the lines stay in a side file until
    /// `confirmTaken()`, so the app can save its queue first; lines left from a run that did not confirm come again.
    public func take() -> [AppLogLine] {
        let fm = FileManager.default
        var result: [AppLogLine] = []
        coordinated {
            var all = Self.decode((try? Data(contentsOf: takenURL)) ?? Data())
            if fm.fileExists(atPath: url.path) {
                all += Self.decode((try? Data(contentsOf: url)) ?? Data())
                guard let data = try? JSONEncoder().encode(all) else { return }
                Self.write(data, to: takenURL)
                try? fm.removeItem(at: url)
            }
            result = all
        }
        return result
    }

    /// The taken lines are safely in the app's queue: forget them.
    public func confirmTaken() {
        coordinated { try? FileManager.default.removeItem(at: takenURL) }
    }

    /// Sign-out: forget the waiting lines and the side file, so one account's lines never go out under the next.
    public func clear() {
        coordinated {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: takenURL)
        }
    }

    static func decode(_ data: Data) -> [AppLogLine] {
        (try? JSONDecoder().decode([AppLogLine].self, from: data)) ?? []
    }

    private static func write(_ data: Data, to url: URL) {
        #if canImport(Darwin)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: .atomic)
        #endif
    }

    /// One writer at a time in this process, and across processes on Apple platforms.
    private func coordinated(_ body: () -> Void) {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        #if canImport(Darwin)
        var error: NSError?
        var ran = false
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { _ in
            ran = true
            body()
        }
        // Coordination failed: still do the work under the process lock rather than lose the lines.
        if !ran { body() }
        #else
        body()
        #endif
    }
}
