#if os(macOS)
import AppCore
import AppKit
import CryptoKit
import Foundation
import Observation
import ServerKit

// TRUST RULES (this is an update channel: it leads people to run downloaded code; owner review list).
//
// 1. The app asks only ITS OWN chat server whether a newer Mac version exists. It never asks GitHub.
// 2. The server only names a file. The app downloads it only when the address is on this project's GitHub releases
//    (https, host exactly github.com, path under AppBrand.releasesPath, ending in -mac.dmg; see UpdateRules).
//    Any other address from the server is ignored, so a hostile self-hosted server cannot send people elsewhere.
// 3. When the server gives a checksum, the file must match it or it is deleted. With no checksum the download goes
//    on; macOS still checks the app (Gatekeeper) because a sandboxed app's downloads are quarantined.
// 4. Nothing downloads until the person clicks, and nothing installs until they click "Update and Relaunch". The app
//    is sandboxed and cannot replace itself: it launches its embedded, unsandboxed helper (Updater/main.swift), which
//    re-checks the file, the app's identity, version and signature and swaps the app (rules: AppCore.SelfUpdate).
//    Where that is not possible (folder not writable, no checksum, any failure) the disk image is opened and the
//    person drags the new app to Applications.
// 5. A check never blocks launch, and its failures are silent unless the person asked for the check.

/// Looks for a newer Mac version at most once a day and downloads it when asked.
@MainActor
@Observable
final class MacUpdater {
    enum State: Equatable {
        case none
        case available(String)
        /// 0...1.
        case downloading(Double)
        case ready(URL)
        /// The helper has been asked to replace the app; this app is about to quit.
        case updating
        /// The download or its check failed; a click tries again.
        case failed
    }

    /// What the last check the person asked for found, for Settings.
    enum Notice: Equatable { case upToDate, checkFailed }

    private(set) var state: State = .none
    private(set) var notice: Notice?
    private(set) var isChecking = false
    /// The disk image was opened: the row explains the drag to Applications.
    private(set) var opened = false
    /// The automatic update was not possible or failed: the disk image was opened for a manual install.
    private(set) var autoFailed = false
    /// The offered version, for any state past `none`.
    private(set) var version: String?

    /// Asks the signed-in server. Throws when there is no server to ask (not signed in, offline).
    @ObservationIgnored var fetch: (() async throws -> UpdateInfo?)?
    /// `false` with sample data and UI tests: no network, no files.
    @ObservationIgnored var enabled = false

    /// The Mac App Store build is updated by TestFlight / the App Store and has no helper to swap the app:
    /// it never checks and never offers an update (project.yml sets MAC_APP_STORE for that build only).
    static let isStoreBuild: Bool = {
        #if MAC_APP_STORE
        true
        #else
        false
        #endif
    }()

    private var offer: UpdateInfo.Mac?
    private var task: Task<Void, Never>?

    private static let lastCheckKey = "update.lastCheck"
    private static let day: TimeInterval = 24 * 60 * 60

    /// This app's own version, e.g. `0.1.0`.
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    // MARK: - Checking

    /// Called now and then while the app runs; does nothing when a check ran in the last day.
    func checkIfDue() async {
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        if last > 0, Date().timeIntervalSince1970 - last < Self.day, Date().timeIntervalSince1970 >= last { return }
        await check(userAsked: false)
    }

    /// `userAsked`: the person pressed Check for updates, so a failure is reported.
    func check(userAsked: Bool) async {
        guard enabled, !Self.isStoreBuild, !isChecking, let fetch else { return }
        if case .downloading = state { return }
        isChecking = true
        notice = nil
        defer { isChecking = false }
        let info: UpdateInfo?
        do {
            info = try await fetch()
        } catch {
            if userAsked { notice = .checkFailed }
            return
        }
        // The person clicked while the check was in flight: the download owns the state now.
        if case .downloading = state { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)

        guard let mac = info?.mac, let url = URL(string: mac.url),
              UpdateRules.isAllowedDownload(url, releasesPath: AppBrand.releasesPath, version: mac.version),
              UpdateRules.isNewer(mac.version, than: Self.currentVersion) else {
            offer = nil
            version = nil
            state = .none
            opened = false
            if userAsked { notice = .upToDate }
            await Self.removeDownloads(keeping: nil)
            return
        }
        if case .ready = state, version == mac.version { return }
        offer = mac
        version = mac.version
        state = .available(mac.version)
        opened = false
        // A file from an earlier check is used again, after the same checksum test.
        let file = Self.fileURL(for: mac.version)
        if await Self.isGood(file, sha256: mac.sha256) { state = .ready(file) }
        await Self.removeDownloads(keeping: file)
    }

    // MARK: - The click

    /// Downloads the new version and opens it; when it is already downloaded, just opens it.
    func install() {
        switch state {
        case .ready(let file):
            if canSelfUpdate { updateAndRelaunch() } else { autoFailed = true; open(file) }
        case .available, .failed:
            guard let offer, let url = URL(string: offer.url),
                  UpdateRules.isAllowedDownload(url, releasesPath: AppBrand.releasesPath, version: offer.version) else { return }
            state = .downloading(0)
            notice = nil
            opened = false
            autoFailed = false
            task = Task { [weak self] in
                do {
                    let file = try await Self.download(url, version: offer.version, sha256: offer.sha256) { fraction in
                        Task { @MainActor in
                            guard let self, case .downloading = self.state else { return }
                            self.state = .downloading(fraction)
                        }
                    }
                    guard let self else { return }
                    self.state = .ready(file)
                    if !self.canSelfUpdate {
                        self.autoFailed = true
                        self.open(file)
                    }
                } catch {
                    self?.state = .failed
                }
            }
        case .none, .downloading, .updating:
            break
        }
    }

    private func open(_ file: URL) {
        NSWorkspace.shared.open(file)
        opened = true
    }

    // MARK: - Update and Relaunch

    private static var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Updater/Updater.app", isDirectory: true)
    }

    /// Running from a read-only translocated copy: the app cannot tell where it is installed.
    var isTranslocated: Bool { SelfUpdate.isTranslocated(path: Bundle.main.bundleURL.path) }

    /// The helper is there and the server gave a checksum. Whether the app's folder is writable is the helper's call
    /// (the sandbox hides it from this app); when it is not, the helper opens the disk image.
    var canSelfUpdate: Bool {
        guard enabled, let offer, !isTranslocated, FileManager.default.fileExists(atPath: Self.helperURL.path) else { return false }
        return SelfUpdate.route(folderWritable: true, hasChecksum: !offer.sha256.isEmpty) == .inPlace
    }

    /// The "Update and Relaunch" click: starts the helper through LaunchServices (so it is not sandboxed), then quits.
    func updateAndRelaunch() {
        guard case .ready(let file) = state, let offer, canSelfUpdate else { return }
        let args = SelfUpdate.Arguments(dmg: file.path, version: offer.version, sha256: offer.sha256,
                                        appPath: Bundle.main.bundleURL.path, pid: ProcessInfo.processInfo.processIdentifier)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = args.commandLine
        configuration.activates = false
        state = .updating
        NSWorkspace.shared.openApplication(at: Self.helperURL, configuration: configuration) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if error != nil {
                    self.state = .ready(file)
                    self.autoFailed = true
                    self.open(file)
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // MARK: - Files (all inside the app's own caches folder; no extra entitlement)

    private enum UpdateError: Error { case badResponse, checksum }

    nonisolated private static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Updates", isDirectory: true)
    }

    /// The version has passed `UpdateRules.parse` (digits and dots), so it is safe in a file name.
    nonisolated private static func fileURL(for version: String) -> URL {
        folder.appendingPathComponent("update-\(version).dmg")
    }

    nonisolated private static func removeDownloads(keeping keep: URL?) async {
        await Task.detached {
            let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for item in items where item.lastPathComponent != keep?.lastPathComponent { try? FileManager.default.removeItem(at: item) }
        }.value
    }

    /// The file exists and passes the checksum test.
    nonisolated private static func isGood(_ file: URL, sha256: String) async -> Bool {
        await Task.detached {
            guard FileManager.default.fileExists(atPath: file.path), let actual = try? sha256Hex(of: file) else { return false }
            if UpdateRules.checksumAccepts(expected: sha256, actual: actual) { return true }
            try? FileManager.default.removeItem(at: file)
            return false
        }.value
    }

    nonisolated private static func sha256Hex(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads, checks the checksum (deleting the file when it does not match) and puts the file in its place.
    nonisolated private static func download(_ url: URL, version: String, sha256: String,
                                             progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let temp = try await downloadToTemp(url, progress: progress)
        let actual: String
        do { actual = try sha256Hex(of: temp) } catch { try? FileManager.default.removeItem(at: temp); throw error }
        guard UpdateRules.checksumAccepts(expected: sha256, actual: actual) else {
            try? FileManager.default.removeItem(at: temp)
            throw UpdateError.checksum
        }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = fileURL(for: version)
        try? fm.removeItem(at: destination)
        do { try fm.moveItem(at: temp, to: destination) } catch { try? fm.removeItem(at: temp); throw error }
        return destination
    }

    private final class Watch: @unchecked Sendable { var token: NSKeyValueObservation? }

    nonisolated private static func downloadToTemp(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let watch = Watch()
        return try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: url) { location, response, error in
                watch.token = nil
                if let error { continuation.resume(throwing: error); return }
                guard let location, let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.scheme == "https" else {
                    continuation.resume(throwing: UpdateError.badResponse)
                    return
                }
                // The system deletes `location` when this closure returns, so the file moves now.
                let kept = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dmg")
                do {
                    try FileManager.default.moveItem(at: location, to: kept)
                    continuation.resume(returning: kept)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            watch.token = task.progress.observe(\.fractionCompleted) { p, _ in progress(p.fractionCompleted) }
            task.resume()
        }
    }
}
#endif
