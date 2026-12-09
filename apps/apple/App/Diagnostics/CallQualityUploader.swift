import AppCore
import CallCore
import Foundation
import ServerKit

/// Sends each call's quality record to the server when the call ends (docs/superpowers/specs/2026-12-08-call-quality-record.md).
/// A record that cannot be sent stays in a small file (at most 20, `CallQualityQueue`) and goes out with the next log
/// upload. The decisions are in `CallCore` (`CallQualityQueue.dropsRecord`); this class only talks to the server.
@MainActor
final class CallQualityUploader {
    private let client: @MainActor () -> ServerClient?
    private let fileURL: URL?
    private var queue: CallQualityQueue
    private var sending = false

    init(client: @escaping @MainActor () -> ServerClient?) {
        self.client = client
        fileURL = Self.fileURL
        if client() == nil {
            // Not signed in (the app is at welcome): a file left by a wipe that was cut short is never sent.
            queue = CallQualityQueue()
            Self.deleteFile()
        } else {
            queue = fileURL.flatMap { try? Data(contentsOf: $0) }.flatMap(CallQualityQueue.decode) ?? CallQualityQueue()
        }
    }

    private nonisolated static var fileURL: URL? {
        let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base?.appendingPathComponent("call-records.json")
    }

    /// Sign-out or wipe: forget every waiting record, so one account's records never go out under the next session.
    func clear() {
        queue = CallQualityQueue()
        Self.deleteFile()
    }

    /// Deletes the queue file (also when no uploader exists yet in this launch).
    nonisolated static func deleteFile() {
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
    }

    /// A call ended: keep its record and try to send it now.
    func submit(_ record: CallQualityRecord) {
        queue.add(record)
        persist()
        Task { await flush() }
    }

    /// Sends the waiting records, oldest first, until one fails for a reason that may pass.
    func flush() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        while let record = queue.records.first {
            guard let client = client() else { return }
            // The server rejects a record without `X-App-Version` for good: a build with no valid version cannot send any.
            guard client.sendsAppVersion else {
                AppEvent.log(.calls, "record", .fail, .reason("no_app_version"))
                finish(record)
                continue
            }
            do {
                try await client.uploadCallRecord(try record.body())
                finish(record)
            } catch let error as ServerError {
                guard CallQualityQueue.dropsRecord(status: error.status) else {
                    AppEvent.log(.calls, "record", .retry, .code(error.status))
                    return
                }
                // Rejected for good (bad request, too large): retrying would loop forever, so the record is dropped.
                AppEvent.log(.calls, "record", .fail, .code(error.status))
                finish(record)
            } catch {
                AppEvent.log(.calls, "record", .fail, .err(error))
                finish(record)   // a record that cannot be encoded never will be
            }
        }
    }

    /// Takes `record` out of the queue, unless the 20-record cap already pushed it out while it was being sent.
    private func finish(_ record: CallQualityRecord) {
        if queue.records.first == record { queue.removeFirst() }
        persist()
    }

    private func persist() {
        guard let fileURL, let data = try? queue.encoded() else { return }
        #if canImport(Darwin)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: fileURL, options: .atomic)
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = fileURL
        try? url.setResourceValues(values)
    }
}
