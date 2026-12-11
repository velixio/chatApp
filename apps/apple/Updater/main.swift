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
// - Any failure leaves the installed app untouched and it is reopened. The disk image is opened for a manual install only
//   when the failure says nothing against the file (SelfUpdate.Failure.allowsManualInstall); otherwise it is deleted.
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

    /// Set while the swap runs: the watchdog never interrupts it.
    nonisolated(unsafe) static var swapping = false
    static let lock = NSLock()
    nonisolated(unsafe) static var mountPoint: URL?
    nonisolated(unsafe) static var stageDir: URL?

    static func main(_ raw: [String]) {
        // The installed app is the one holding this helper, never a path the caller names.
        guard let derived = SelfUpdate.installedApp(helperPath: Bundle.main.bundleURL.path) else {
            log.error("update: helper is not inside an app")
            // Leave the person a way forward: the image the app downloaded, if it is where the app keeps it.
            let helperID = Bundle.main.bundleIdentifier ?? ""
            let appID = helperID.hasSuffix(".updater") ? String(helperID.dropLast(".updater".count)) + ".mac" : ""
            if let a = try? SelfUpdate.Arguments.parse(raw), SelfUpdate.isAllowedImage(a.dmg, appID: appID, home: NSHomeDirectory()) {
                NSWorkspace.shared.open(URL(fileURLWithPath: a.dmg))
            }
            return
        }
        let installed = URL(fileURLWithPath: derived)
        let appID = Bundle(url: installed)?.bundleIdentifier ?? ""
        if !appID.isEmpty { log = Logger(subsystem: appID, category: "update") }
        guard let args = try? SelfUpdate.Arguments.parse(raw), args.appPath == derived else {
            log.error("update: bad arguments")
            relaunch(installed)
            return
        }
        let dmg = URL(fileURLWithPath: args.dmg)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)", isDirectory: true)
        // Overall limit: after five minutes, give up (unless the swap is running), keep the old app and reopen it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 300) {
            lock.lock()
            if swapping { lock.unlock(); return }
            log.error("update: overall timeout")
            if let m = mountPoint { detach(m) }
            if let d = stageDir { try? FileManager.default.removeItem(at: d) }
            relaunch(installed)
            exit(1)
        }
        defer {
            if let m = mountPoint { detach(m) }
            try? FileManager.default.removeItem(at: work)
        }
        do {
            let now = try run(args, installed: installed, work: work)
            log.notice("update: done, relaunching")
            relaunch(now)
        } catch {
            let failure = error as? SelfUpdate.Failure
            log.error("update: failed (\(String(describing: failure), privacy: .public)); keeping the old app")
            relaunch(installed)
            // A file that failed a trust check (checksum, contents, identity, signature, Gatekeeper) is deleted and never
            // opened; the app offers the update again. An unknown error is treated the same way.
            if SelfUpdate.isAllowedImage(dmg.path, appID: appID, home: NSHomeDirectory()) {
                if failure?.allowsManualInstall == true {
                    NSWorkspace.shared.open(dmg)
                } else {
                    try? FileManager.default.removeItem(at: dmg)
                }
            }
        }
    }

    private static func note(_ step: SelfUpdate.Step) { log.notice("update: step \(step.rawValue, privacy: .public)") }

    /// Returns where the new app now is (its name can differ from the installed one: App.app becomes Yapp.app).
    private static func run(_ a: SelfUpdate.Arguments, installed: URL, work: URL) throws -> URL {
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
        guard exec("/usr/bin/hdiutil", ["attach", "-noverify", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", point.path, image.path]) == 0
        else { throw SelfUpdate.Failure.mount }
        mountPoint = point

        // c. Exactly one app; same id; announced and newer version.
        note(.inspect)
        let names = (try? fm.contentsOfDirectory(atPath: point.path)) ?? []
        guard let name = SelfUpdate.pickSingleApp(names) else { throw SelfUpdate.Failure.noSingleApp }
        let candidate = point.appendingPathComponent(name)
        guard isRealDirectory(candidate) else { throw SelfUpdate.Failure.noSingleApp }
        guard let old = Bundle(url: installed), let new = Bundle(url: candidate) else { throw SelfUpdate.Failure.noSingleApp }
        let info = new.infoDictionary ?? [:]
        if let failure = SelfUpdate.checkCandidate(
            installedID: old.bundleIdentifier ?? "", installedVersion: old.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
            candidateID: new.bundleIdentifier ?? "", candidateVersion: info["CFBundleShortVersionString"] as? String ?? "",
            expectedVersion: a.version) { throw failure }

        // d. Signature from the installed app's own team, then Gatekeeper.
        note(.verifySignature)
        guard let team = teamID(of: installed), let text = SelfUpdate.requirement(teamID: team, bundleID: old.bundleIdentifier ?? "") else { throw SelfUpdate.Failure.signature }
        try checkSignature(candidate, requirement: text)
        guard exec("/usr/sbin/spctl", ["--assess", "--type", "execute", candidate.path]) == 0 else { throw SelfUpdate.Failure.gatekeeper }

        // f. Wait for the app to quit before anything is staged, so what is checked is what gets swapped in.
        note(.waitForExit)
        let deadline = Date().addingTimeInterval(30)
        while kill(a.pid, 0) == 0 || errno != ESRCH {
            if Date() > deadline { throw SelfUpdate.Failure.timeout }
            Thread.sleep(forTimeInterval: 0.2)
        }

        // e. Copy next to the installed app (same volume, so the swap is a rename), then release the image.
        note(.stage)
        let token = String(UUID().uuidString.prefix(8))
        let parent = installed.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(SelfUpdate.stagingName(token: token), isDirectory: true)
        stageDir = stage
        defer { try? fm.removeItem(at: stage); stageDir = nil }
        // The new app keeps the name it has in the image (App.app -> Yapp.app), unless that name is already in use.
        let finalName = SelfUpdate.installedName(installed: installed.lastPathComponent, candidate: name,
                                                 candidateNameTaken: (try? fm.attributesOfItem(atPath: parent.appendingPathComponent(name).path)) != nil)
        let target = parent.appendingPathComponent(finalName)
        let staged = stage.appendingPathComponent(finalName)
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            guard exec("/usr/bin/ditto", [candidate.path, staged.path]) == 0 else { throw SelfUpdate.Failure.stage }
        } catch { throw SelfUpdate.Failure.stage }
        // The copy must still be the right, validly signed app.
        guard isRealDirectory(staged) else { throw SelfUpdate.Failure.stage }
        try checkSignature(staged, requirement: text)
        // The copy is ours now: no "downloaded from the Internet" prompt and no translocation at relaunch.
        _ = exec("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged.path])
        note(.detach)
        detach(point)
        mountPoint = nil

        note(.swap)
        lock.lock(); swapping = true; lock.unlock()
        let backup = parent.appendingPathComponent(SelfUpdate.backupName(for: installed.lastPathComponent, token: token))
        do { try fm.moveItem(at: installed, to: backup) } catch { throw SelfUpdate.Failure.swap }
        do {
            try fm.moveItem(at: staged, to: target)
        } catch {
            if target == installed { try? fm.removeItem(at: installed) }  // never remove a different, pre-existing item
            do { try fm.moveItem(at: backup, to: installed) } catch {
                log.error("update: could not restore; the old app is at \(backup.path, privacy: .public)")
                tellWhereTheAppIs(backup)
            }
            throw SelfUpdate.Failure.swap
        }
        do { try fm.trashItem(at: backup, resultingItemURL: nil) } catch { log.error("update: could not trash the old app") }
        note(.relaunch)
        return target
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

    /// Runs a tool with no input and no output; killed after `limit` seconds.
    private static func exec(_ path: String, _ arguments: [String], limit: TimeInterval = 120) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        let start = Date()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        let pid = p.processIdentifier
        let killer = DispatchWorkItem { kill(pid, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: killer)
        p.waitUntilExit()
        let timedOut = killer.isCancelled == false && Date() >= start.addingTimeInterval(limit)
        killer.cancel()
        // A tool that had to be killed may have left the image mounted.
        if timedOut, path.hasSuffix("hdiutil"), let m = mountPoint { _ = exec(path, ["detach", "-force", m.path], limit: 30) }
        return p.terminationStatus
    }

    /// A real folder, not a symbolic link (the attributes come from lstat).
    private static func isRealDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
    }

    private static func tellWhereTheAppIs(_ backup: URL) {
        DispatchQueue.main.sync {
            NSApplication.shared.setActivationPolicy(.accessory)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn't finish the update.")
            let folder = backup.deletingLastPathComponent().path
            alert.informativeText = String(localized: "The app is at \(backup.path). Move it back to \(folder) and rename it.")
            alert.runModal()
        }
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
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &cfInfo) == errSecSuccess,
              let info = cfInfo as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func checkSignature(_ app: URL, requirement text: String) throws {
        var req: SecRequirement?
        guard let code = staticCode(app), SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req
        else { throw SelfUpdate.Failure.signature }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures) | UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckNestedCode))
        guard SecStaticCodeCheckValidityWithErrors(code, flags, req, nil) == errSecSuccess else { throw SelfUpdate.Failure.signature }
    }
}
