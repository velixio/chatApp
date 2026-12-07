import AppCore
import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

/// The Send crash reports switch is kept on the device (off until the person turns it on).
enum ReportSetting {
    private static let key = "settings.sendCrashReports"
    static func load() -> Bool { UserDefaults.standard.bool(forKey: key) }
    static func save(_ on: Bool) { UserDefaults.standard.set(on, forKey: key) }

    private static let sinceKey = "settings.sendCrashReportsSince"
    /// When the switch was turned on. Crashes from before that are never sent.
    static var enabledSince: Date? {
        get { (UserDefaults.standard.object(forKey: sinceKey) as? Double).map { Date(timeIntervalSince1970: $0) } }
        set { UserDefaults.standard.set(newValue?.timeIntervalSince1970, forKey: sinceKey) }
    }
}

/// Crash and error reports (docs/superpowers/plans/2026-12-07-crash-reports.md). Nothing here runs unless the build has
/// an address (`CrashReportDSN`) and the person turned the switch on. What a report may contain is decided in
/// `AppCore/Reports`; this file only gathers the allow-listed fields and sends the result.
enum Reporter {
    /// The build's address; `nil` when the build has none or it is not valid.
    static let dsn = ReportDSN(AppConfig.current.crashReportDSN)

    /// Whether this build can report at all. Settings shows the switch only when it can.
    static var isAvailable: Bool { dsn != nil }

    private static let store: ReportStore? = dsn.map { ReportStore(dsn: $0, directory: ReportStore.defaultDirectory) }

    /// Applies the switch: on starts listening and sends what is waiting; off stops and deletes the queue.
    static func setEnabled(_ on: Bool) {
        guard let store else { return }
        if on {
            ReportHub.shared.install { code in Reporter.report(code) }
        } else {
            ReportHub.shared.install(nil)
        }
        // One serialized operation on the store: a late "on" can never leave the subscriber added after "off".
        Task { await store.apply(enabled: on) }
    }

    /// An error from the fixed list. Dropped while the switch is off.
    static func report(_ code: ReportCode) {
        guard let store else { return }
        let event = makeEvent(kind: .error, code: code.rawValue)
        Task { await store.submit(event, limitedBy: code) }
    }

    /// A crash found by the system (MetricKit) after the app started again.
    static func report(crash event: ReportEvent) {
        guard let store else { return }
        Task { await store.submit(event) }
    }

    static func makeEvent(kind: ReportKind, code: String, exceptionType: String? = nil, frames: [ReportFrame] = [], time: Date = Date()) -> ReportEvent {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var version = "\(os.majorVersion).\(os.minorVersion)"
        if os.patchVersion != 0 { version += ".\(os.patchVersion)" }
        return ReportEvent(
            kind: kind, code: code, exceptionType: exceptionType, frames: frames, platform: platform,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "", build: info["CFBundleVersion"] as? String ?? "",
            osName: osName, osVersion: version, deviceModel: deviceModel, debug: isDebug, time: time)
    }

    #if os(iOS)
    static let platform = ReportPlatform.ios
    static let osName = "iOS"
    private static let modelKey = "hw.machine"
    #else
    static let platform = ReportPlatform.macos
    static let osName = "macOS"
    private static let modelKey = "hw.model"
    #endif

    #if DEBUG
    static let isDebug = true
    #else
    static let isDebug = false
    #endif

    /// For example `iPhone16,2` or `Mac15,6`.
    static var deviceModel: String {
        var size = 0
        guard sysctlbyname(modelKey, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(modelKey, &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
    }
}

/// The queue on disk and the sending. One attempt when a report is made, one more at the next launch, then it is dropped.
actor ReportStore {
    private let dsn: ReportDSN
    private let directory: URL
    private var enabled = false
    private var generation = 0
    private var limit = ReportRateLimit()
    private var inFlight: Set<String> = []

    init(dsn: ReportDSN, directory: URL) {
        self.dsn = dsn
        self.directory = directory
    }

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("CrashReports", isDirectory: true)
    }

    /// Turning the switch on or off, one at a time. On starts listening and sends what is waiting; off stops, forgets
    /// the date it was turned on and deletes everything waiting.
    func apply(enabled on: Bool) async {
        generation += 1
        let mine = generation
        if on {
            enabled = true
            if ReportSetting.enabledSince == nil { ReportSetting.enabledSince = Date() }
            CrashSubscriber.shared.start()
            if mine == generation { await flush() }
        } else {
            enabled = false
            CrashSubscriber.shared.stop()
            ReportSetting.enabledSince = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// `limitedBy` is set for error reports (one per code, five per launch); crashes are not limited.
    func submit(_ event: ReportEvent, limitedBy code: ReportCode? = nil) async {
        guard enabled else { return }
        if let code, !limit.allow(code) { return }
        let request = ReportEnvelope.encode(event, dsn: dsn, now: Date())
        guard ReportQueueRules.accepts(byteCount: request.body.count) else { return }
        prune(adding: 1)
        let url = file(id: event.id, attempts: 0)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            try request.body.write(to: url, options: .atomic)
        } catch { return }
        await send(name: url.lastPathComponent)
    }

    /// At launch (and when the switch goes on): sends what is waiting.
    func flush() async {
        guard enabled else { return }
        prune(adding: 0)
        for entry in entries() { await send(name: entry.name) }
    }

    private func send(name: String) async {
        guard enabled else { return }
        let url = directory.appendingPathComponent(name)
        guard let body = try? Data(contentsOf: url), let (id, attempts) = Self.parse(name) else { try? FileManager.default.removeItem(at: url); return }
        guard inFlight.insert(name).inserted else { return }
        defer { inFlight.remove(name) }
        let request = ReportEnvelope.request(body: body, dsn: dsn)
        var urlRequest = URLRequest(url: URL(string: request.url)!, timeoutInterval: 15)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = request.body
        for (field, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: field) }
        let ok: Bool
        do {
            let (_, response) = try await Self.session.data(for: urlRequest)
            ok = ((response as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2
        } catch { ok = false }
        guard enabled else { return }   // switched off while sending: the queue is already gone
        if ok || attempts + 1 >= ReportQueueRules.maxAttempts {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? FileManager.default.moveItem(at: url, to: file(id: id, attempts: attempts + 1))
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Redirects are not followed: a report goes to the address in the build and nowhere else.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func file(id: String, attempts: Int) -> URL { directory.appendingPathComponent("\(id)-\(attempts).report") }

    private static func parse(_ name: String) -> (id: String, attempts: Int)? {
        guard name.hasSuffix(".report") else { return nil }
        let parts = name.dropLast(".report".count).split(separator: "-")
        guard parts.count == 2, ReportText.isEventID(String(parts[0])), let attempts = Int(parts[1]) else { return nil }
        return (String(parts[0]), attempts)
    }

    private func entries() -> [QueuedReport] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.compactMap { url in
            guard let (_, attempts) = Self.parse(url.lastPathComponent) else { return nil }
            let created = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return QueuedReport(name: url.lastPathComponent, created: created, attempts: attempts)
        }
    }

    private func prune(adding: Int) {
        let all = entries()
        for name in ReportQueueRules.deletions(from: all, now: Date(), adding: adding) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        // Anything in the folder that is not a report of ours is removed too.
        let known = Set(all.map(\.name))
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where !known.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

#if canImport(MetricKit)
/// Receives the crash diagnostics the system collected, on a later launch.
final class CrashSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = CrashSubscriber()

    func start() { MXMetricManager.shared.add(self) }
    func stop() { MXMetricManager.shared.remove(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let since = ReportSetting.enabledSince ?? .distantFuture
        for payload in payloads where payload.timeStampBegin >= since {
            for crash in payload.crashDiagnostics ?? [] { Reporter.report(crash: Self.event(for: crash, at: payload.timeStampEnd)) }
        }
    }

    /// Only numbers (turned into names from a fixed table), the binary names and offsets of the call stack, and the version fields.
    private static func event(for crash: MXCrashDiagnostic, at time: Date) -> ReportEvent {
        let binary = (Bundle.main.executableURL?.lastPathComponent) ?? ""
        let frames = CrashCallStack.frames(from: crash.callStackTree.jsonRepresentation(), appBinary: binary)
        let signal = CrashNames.signal(crash.signal?.intValue)
        let base = Reporter.makeEvent(kind: .crash, code: signal, exceptionType: CrashNames.exception(crash.exceptionType?.intValue), frames: frames, time: time)
        return ReportEvent(
            kind: .crash, code: base.code, exceptionType: base.exceptionType, frames: frames, platform: base.platform,
            appVersion: crash.applicationVersion, build: crash.metaData.applicationBuildVersion,
            osName: base.osName, osVersion: CrashCallStack.osVersion(from: crash.metaData.osVersion) ?? base.osVersion,
            deviceModel: crash.metaData.deviceType, debug: base.debug, time: time)
    }
}
#else
final class CrashSubscriber: @unchecked Sendable {
    static let shared = CrashSubscriber()
    func start() {}
    func stop() {}
}
#endif
