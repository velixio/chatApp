import AppCore
import AppKit
import CryptoKit
import Foundation
import OSLog
import Security

// "Yapp Updater": a small background helper inside the Mac app (Contents/Library/Updater). The Mac app is sandboxed and
// cannot replace itself, so it launches this helper through LaunchServices; the helper is not sandboxed.
// TRUST RULES (owner review list: it replaces the installed app).
// - It acts only on what the app passed; it re-checks everything itself and never trusts the app's earlier checks.
// - The new app must carry the same bundle id, the announced and a newer version, an Apple-issued signature from the
//   INSTALLED app's own team (read from its signature, never hard-coded), and pass Gatekeeper (spctl).
// - Any failure leaves the installed app untouched: it is reopened and the disk image is opened for a manual install.
// - It never asks for administrator rights and does not work in a folder the person cannot write to.

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
DispatchQueue.global(qos: .userInitiated).async {
    Updater.main(Array(CommandLine.arguments.dropFirst()))
    exit(0)
}
app.run()

enum Updater {
    nonisolated(unsafe) static var log = Logger(subsystem: "updater", category: "update")

    static func main(_ raw: [String]) {
        guard let args = try? SelfUpdate.Arguments.parse(raw) else {
            log.error("update: bad arguments")
            return
        }
        let installed = URL(fileURLWithPath: args.appPath)
        if let id = Bundle(url: installed)?.bundleIdentifier { log = Logger(subsystem: id, category: "update") }
        let dmg = URL(fileURLWithPath: args.dmg)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)", isDirectory: true)
        var mount: URL?
        defer {
            if let mount { detach(mount) }
            try? FileManager.default.removeItem(at: work)
        }
        do {
            try run(args, installed: installed, work: work, mount: &mount)
            log.notice("update: done, relaunching")
            relaunch(installed)
        } catch {
            let step = (error as? SelfUpdate.Failure).map { "\($0)" } ?? "\(error)"
            log.error("update: failed (\(step, privacy: .public)); keeping the old app")
            relaunch(installed)
            NSWorkspace.shared.open(dmg)
        }
    }

    private static func note(_ step: SelfUpdate.Step) { log.notice("update: step \(step.rawValue, privacy: .public)") }

    private static func run(_ a: SelfUpdate.Arguments, installed: URL, work: URL, mount: inout URL?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // a. Copy to a private folder, then hash that copy: nothing can change the file between check and use.
        note(.verifyImage)
        let image = work.appendingPathComponent("update.dmg")
        do { try fm.copyItem(atPath: a.dmg, toPath: image.path) } catch { throw SelfUpdate.Failure.checksum }
        guard (try? sha256Hex(of: image)) == a.sha256 else { throw SelfUpdate.Failure.checksum }

        // b. Mount read-only, hidden, in a private folder.
        note(.mount)
        let point = work.appendingPathComponent("mnt", isDirectory: true)
        try fm.createDirectory(at: point, withIntermediateDirectories: false)
        guard exec("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", point.path, image.path]) == 0
        else { throw SelfUpdate.Failure.mount }
        mount = point

        // c. Exactly one app; same id; announced and newer version.
        note(.inspect)
        let names = (try? fm.contentsOfDirectory(atPath: point.path)) ?? []
        guard let name = SelfUpdate.pickSingleApp(names) else { throw SelfUpdate.Failure.noSingleApp }
        let candidate = point.appendingPathComponent(name)
        guard let old = Bundle(url: installed), let new = Bundle(url: candidate) else { throw SelfUpdate.Failure.noSingleApp }
        let info = new.infoDictionary ?? [:]
        if let failure = SelfUpdate.checkCandidate(
            installedID: old.bundleIdentifier ?? "", installedVersion: old.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
            candidateID: new.bundleIdentifier ?? "", candidateVersion: info["CFBundleShortVersionString"] as? String ?? "",
            expectedVersion: a.version) { throw failure }

        // d. Signature from the installed app's own team, then Gatekeeper.
        note(.verifySignature)
        guard let team = teamID(of: installed), let text = SelfUpdate.requirement(teamID: team) else { throw SelfUpdate.Failure.signature }
        try checkSignature(candidate, requirement: text)
        guard exec("/usr/sbin/spctl", ["--assess", "--type", "execute", candidate.path]) == 0 else { throw SelfUpdate.Failure.gatekeeper }

        // e. Copy next to the installed app (same volume, so the swap is a rename), then release the image.
        note(.stage)
        let token = String(UUID().uuidString.prefix(8))
        let parent = installed.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(SelfUpdate.stagingName(token: token), isDirectory: true)
        defer { try? fm.removeItem(at: stage) }
        let staged = stage.appendingPathComponent(installed.lastPathComponent)
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            guard exec("/usr/bin/ditto", [candidate.path, staged.path]) == 0 else { throw SelfUpdate.Failure.stage }
        } catch { throw SelfUpdate.Failure.stage }
        // The copy must still be the right, validly signed app.
        try checkSignature(staged, requirement: text)
        note(.detach)
        detach(point)
        mount = nil

        // f. Wait for the app to quit, then swap with a way back.
        note(.waitForExit)
        let deadline = Date().addingTimeInterval(30)
        while kill(a.pid, 0) == 0 || errno != ESRCH {
            if Date() > deadline { throw SelfUpdate.Failure.timeout }
            Thread.sleep(forTimeInterval: 0.2)
        }
        note(.swap)
        let backup = parent.appendingPathComponent(SelfUpdate.backupName(for: installed.lastPathComponent, token: token))
        do { try fm.moveItem(at: installed, to: backup) } catch { throw SelfUpdate.Failure.swap }
        do {
            try fm.moveItem(at: staged, to: installed)
        } catch {
            try? fm.removeItem(at: installed)
            try? fm.moveItem(at: backup, to: installed)
            throw SelfUpdate.Failure.swap
        }
        do { try fm.trashItem(at: backup, resultingItemURL: nil) } catch { log.error("update: could not trash the old app") }
        note(.relaunch)
    }

    // MARK: - Thin system calls

    private static func relaunch(_ app: URL) {
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in done.signal() }
        _ = done.wait(timeout: .now() + 10)
    }

    private static func detach(_ point: URL) {
        if exec("/usr/bin/hdiutil", ["detach", point.path]) != 0 { _ = exec("/usr/bin/hdiutil", ["detach", "-force", point.path]) }
    }

    private static func exec(_ path: String, _ arguments: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func sha256Hex(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func staticCode(_ url: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        return SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess ? code : nil
    }

    private static func teamID(of app: URL) -> String? {
        guard let code = staticCode(app) else { return nil }
        var cfInfo: CFDictionary?
        guard SecCodeCopySigningInformation(code, .signingInformation, &cfInfo) == errSecSuccess,
              let info = cfInfo as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func checkSignature(_ app: URL, requirement text: String) throws {
        var req: SecRequirement?
        guard let code = staticCode(app), SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req
        else { throw SelfUpdate.Failure.signature }
        let flags: SecCSFlags = [.checkAllArchitectures, .strictValidate, .checkNestedCode]
        guard SecStaticCodeCheckValidityWithErrors(code, flags, req, nil) == errSecSuccess else { throw SelfUpdate.Failure.signature }
    }
}
