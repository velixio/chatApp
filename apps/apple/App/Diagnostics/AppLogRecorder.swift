import AppCore
import Foundation
import LocalStore
import Messaging
import MetricKit
import OSLog
import ServerKit
#if os(iOS)
import UIKit
#endif

/// App logs on the server (docs/superpowers/specs/2026-12-08-app-logs-upload.md). The decisions (filter, queue,
/// schedule, batches, body) live in `AppCore.AppLog*`; this class reads this process's log and talks to the server.
/// The OSLogStore read and the file writes run off the main thread.
@MainActor
final class AppLogRecorder {
    private let client: @MainActor () -> ServerClient?
    private let fileURL: URL?
    private var queue: AppLogQueue
    private var foregroundTask: Task<Void, Never>?
    private var callEndTask: Task<Void, Never>?
    private var running = false
    private var pending: AppLogTrigger?
    /// Bumped by `clear()`: a read that started before it must not put the old account's lines back.
    private var generation = 0
    private let crashReceiver = CrashDiagnosticReceiver()
    /// Runs just before a log upload starts (the app sends waiting call quality records here).
    var beforeUpload: (@MainActor () async -> Void)?

    init(client: @escaping @MainActor () -> ServerClient?) {
        self.client = client
        let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        fileURL = base?.appendingPathComponent("app-logs.json")
        queue = fileURL.flatMap { try? Data(contentsOf: $0) }.flatMap(AppLogQueue.decode) ?? AppLogQueue()
        // Crash and hang reports from MetricKit go to our server whatever the opt-in crash reporter is set to.
        crashReceiver.onLines = { [weak self] lines in Task { @MainActor in await self?.record(lines) } }
        MXMetricManager.shared.add(crashReceiver)
    }

    // MARK: - Lifecycle

    /// Every 2 minutes while in the foreground: read new lines, upload when there are any.
    func enteredForeground() {
        guard foregroundTask == nil else { return }
        foregroundTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.run(.foreground)
                try? await Task.sleep(for: .seconds(AppLogQueue.foregroundInterval))
            }
        }
    }

    func enteredBackground() {
        foregroundTask?.cancel()
        foregroundTask = nil
        #if os(iOS)
        let app = UIApplication.shared
        var id = UIBackgroundTaskIdentifier.invalid
        id = app.beginBackgroundTask { app.endBackgroundTask(id) }
        Task { [weak self] in
            await self?.run(.background)
            app.endBackgroundTask(id)
        }
        #else
        Task { [weak self] in await self?.run(.background) }
        #endif
    }

    /// Ten seconds after a call ends, so the end-of-call lines are in.
    func callEnded() {
        callEndTask?.cancel()
        callEndTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AppLogQueue.callEndDelay))
            guard !Task.isCancelled else { return }
            await self?.run(.callEnd)
        }
    }

    /// Crash lines: queued, written to disk at once (the app may crash again), then uploaded right away.
    private func record(_ lines: [AppLogLine]) async {
        guard !lines.isEmpty else { return }
        queue.add(lines, newest: nil)
        await persist()
        await run(.background)
    }

    /// Sign-out: forget every waiting line (and the notification extension's file), so one account's lines never go
    /// out under the next session. The read position moves to now, so older log entries are not read again.
    func clear() {
        generation += 1
        queue.clear(now: Date())
        let extensionFile = MessagingLocations.appGroupID.flatMap(StoreLocation.appGroup).map(ExtensionLogFile.init(container:))
        Task.detached(priority: .utility) { extensionFile?.clear() }
        Task { await persist() }
    }

    // MARK: - Collect and upload

    /// One pass at a time; a trigger that arrives meanwhile runs once more afterwards.
    private func run(_ trigger: AppLogTrigger) async {
        if running { pending = trigger; return }
        running = true
        var next: AppLogTrigger? = trigger
        while let current = next {
            pending = nil
            await collect()
            await upload(current)
            await persist()
            next = pending
        }
        running = false
    }

    private func collect() async {
        let startedAt = generation
        let since = queue.cursor
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let result = await Task.detached(priority: .utility) {
            Self.read(since: since, bundleID: bundleID)
        }.value
        // The notification extension keeps its own lines in the app group; they go into the same queue with their
        // times. The file is read off the main thread, and only deleted after the queue is saved to disk.
        let extensionFile = MessagingLocations.appGroupID.flatMap(StoreLocation.appGroup).map(ExtensionLogFile.init(container:))
        let extensionLines = await Task.detached(priority: .utility) { extensionFile?.take() ?? [] }.value
        // Signed out while reading: these lines belong to the old account. The taken file is still emptied below.
        let stale = startedAt != generation
        if !stale { queue.add(result.lines + extensionLines, newest: result.newest) }
        if let extensionFile, !extensionLines.isEmpty {
            if !stale { await persist() }
            await Task.detached(priority: .utility) { extensionFile.confirmTaken() }.value
        }
    }

    private func upload(_ trigger: AppLogTrigger) async {
        guard let client = client(), queue.uploadDue(now: Date(), trigger: trigger) else { return }
        await beforeUpload?()
        let info = Self.info()
        // Batches of 2,000 until the queue is empty or one fails.
        while let batch = queue.nextBatch() {
            do {
                let (body, count) = try AppLogsBody.encodeFitting(batch, info: info)
                try await client.uploadLogs(body)
                queue.sent(Array(batch.prefix(count)))
                queue.uploadSucceeded(at: Date())
            } catch let error as ServerError where error.status == 400 || error.status == 413 {
                // Rejected for good; retrying would loop forever, so drop the batch.
                queue.sent(batch)
            } catch {
                queue.uploadFailed(at: Date())
                return
            }
        }
    }

    private func persist() async {
        guard let fileURL else { return }
        let snapshot = queue
        await Task.detached(priority: .utility) {
            guard let data = try? snapshot.encoded() else { return }
            try? data.write(to: fileURL, options: .atomic)
        }.value
    }

    // MARK: - Platform reads

    /// This process's entries after `since`, filtered per spec. Runs off the main thread.
    nonisolated private static func read(since: Date?, bundleID: String) -> (lines: [AppLogLine], newest: Date?) {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return ([], nil) }
        let position = since.map { store.position(date: $0) }
        guard let entries = try? store.getEntries(at: position) else { return ([], nil) }
        var lines: [AppLogLine] = []
        var newest: Date?
        for entry in entries {
            guard let log = entry as? OSLogEntryLog else { continue }
            if let since, log.date <= since { continue }
            if newest.map({ log.date > $0 }) ?? true { newest = log.date }
            let level = AppLogLevel(osLogRaw: log.level.rawValue)
            guard AppLogFilter.keep(subsystem: log.subsystem, level: level, bundleID: bundleID) else { continue }
            lines.append(AppLogLine(at: log.date, level: level,
                                    cat: AppLogFilter.cat(subsystem: log.subsystem, category: log.category),
                                    msg: log.composedMessage))
            // Only the newest lines can stay in the queue.
            if lines.count > AppLogQueue.cap * 2 { lines.removeFirst(lines.count - AppLogQueue.cap) }
        }
        return (lines, newest)
    }

    private static func info() -> AppLogsInfo {
        let bundle = Bundle.main.infoDictionary
        #if os(iOS)
        let platform = "iphone"
        #else
        let platform = "mac"
        #endif
        return AppLogsInfo(
            platform: platform,
            appVersion: bundle?["CFBundleShortVersionString"] as? String ?? "",
            appBuild: bundle?["CFBundleVersion"] as? String ?? "")
    }
}

/// Turns MetricKit crash and hang diagnostics into log lines (`AppCore.CrashLogLine`). MetricKit has no message text.
final class CrashDiagnosticReceiver: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    var onLines: (@Sendable ([AppLogLine]) -> Void)?

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let binary = Bundle.main.executableURL?.lastPathComponent ?? ""
        var lines: [AppLogLine] = []
        for payload in payloads {
            for d in payload.crashDiagnostics ?? [] {
                var reason: String?
                if #available(iOS 17.0, macOS 14.0, *) { reason = d.exceptionReason?.composedMessage }
                lines.append(CrashLogLine.make(CrashLogInput(
                    kind: .crash, at: payload.timeStampEnd, appVersion: d.applicationVersion,
                    appBuild: d.metaData.applicationBuildVersion, osVersion: d.metaData.osVersion,
                    exceptionType: d.exceptionType?.intValue, signal: d.signal?.intValue,
                    terminationReason: d.terminationReason, exceptionReason: reason,
                    callStackJSON: d.callStackTree.jsonRepresentation(), appBinary: binary)))
            }
            for d in payload.hangDiagnostics ?? [] {
                lines.append(CrashLogLine.make(CrashLogInput(
                    kind: .hang, at: payload.timeStampEnd, appVersion: d.applicationVersion,
                    appBuild: d.metaData.applicationBuildVersion, osVersion: d.metaData.osVersion,
                    exceptionType: nil, signal: nil, terminationReason: nil, exceptionReason: nil,
                    callStackJSON: d.callStackTree.jsonRepresentation(), appBinary: binary)))
            }
        }
        if !lines.isEmpty { onLines?(lines) }
    }
}
