import XCTest
@testable import AppCore

final class SelfUpdateTests: XCTestCase {
    private let sha = String(repeating: "ab", count: 32)

    func testArgumentsRoundTrip() throws {
        let args = SelfUpdate.Arguments(dmg: "/c/u.dmg", version: "0.5.0", sha256: sha, appPath: "/Applications/Yapp.app", pid: 42)
        XCTAssertEqual(try SelfUpdate.Arguments.parse(args.commandLine), args)
    }

    func testArgumentsRejectBadInput() {
        func bad(_ a: [String]) { XCTAssertThrowsError(try SelfUpdate.Arguments.parse(a)) }
        bad([])
        bad(["--dmg", "/a.dmg", "--version", "x.y", "--sha256", sha, "--app", "/A/B.app", "--pid", "1"])
        bad(["--dmg", "/a.dmg", "--version", "1.0", "--sha256", "", "--app", "/A/B.app", "--pid", "1"])
        bad(["--dmg", "/a.dmg", "--version", "1.0", "--sha256", "zz", "--app", "/A/B.app", "--pid", "1"])
        bad(["--dmg", "/a.dmg", "--version", "1.0", "--sha256", sha, "--app", "/A/B.txt", "--pid", "1"])
        bad(["--dmg", "a.dmg", "--version", "1.0", "--sha256", sha, "--app", "/A/B.app", "--pid", "1"])
        bad(["--dmg", "/a.dmg", "--version", "1.0", "--sha256", sha, "--app", "/A/B.app", "--pid", "0"])
    }

    func testPickSingleApp() {
        XCTAssertEqual(SelfUpdate.pickSingleApp(["Yapp.app", "Applications", ".fseventsd", ".background"]), "Yapp.app")
        XCTAssertNil(SelfUpdate.pickSingleApp(["Applications"]))
        XCTAssertNil(SelfUpdate.pickSingleApp(["A.app", "B.app"]))
        XCTAssertNil(SelfUpdate.pickSingleApp([".Hidden.app"]))
        XCTAssertNil(SelfUpdate.pickSingleApp(["../x.app"]))
    }

    func testCandidateChecks() {
        func check(_ id: String = "com.x.mac", v: String = "0.5.0", expected: String = "0.5.0") -> SelfUpdate.Failure? {
            SelfUpdate.checkCandidate(installedID: "com.x.mac", installedVersion: "0.4.0",
                                      candidateID: id, candidateVersion: v, expectedVersion: expected)
        }
        XCTAssertNil(check())
        XCTAssertEqual(check("com.evil"), .wrongApp)
        XCTAssertEqual(check(v: "0.3.9", expected: "0.3.9"), .notNewer)
        XCTAssertEqual(check(v: "0.4.0", expected: "0.4.0"), .notNewer)
        XCTAssertEqual(check(v: "0.6.0"), .wrongVersion)
        XCTAssertEqual(check(v: "junk", expected: "junk"), .notNewer)
    }

    func testRequirement() {
        let r = SelfUpdate.requirement(teamID: "ABCDE12345", bundleID: "com.x.mac")
        XCTAssertEqual(r, "anchor apple generic and identifier \"com.x.mac\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"ABCDE12345\"")
        XCTAssertNil(SelfUpdate.requirement(teamID: "AB\" or true", bundleID: "com.x.mac"))
        XCTAssertNil(SelfUpdate.requirement(teamID: "", bundleID: "com.x.mac"))
        XCTAssertNil(SelfUpdate.requirement(teamID: "ABCDE12345", bundleID: "com.x\" or true"))
        XCTAssertNil(SelfUpdate.requirement(teamID: "ABCDE12345", bundleID: ""))
    }

    func testInstalledAppFromHelperPath() {
        XCTAssertEqual(SelfUpdate.installedApp(helperPath: "/Applications/Yapp.app/Contents/Library/Updater/Updater.app"), "/Applications/Yapp.app")
        XCTAssertNil(SelfUpdate.installedApp(helperPath: "/tmp/Updater.app"))
        XCTAssertNil(SelfUpdate.installedApp(helperPath: "/Applications/Yapp/Contents/Library/Updater/Updater.app"))
        XCTAssertNil(SelfUpdate.installedApp(helperPath: "/A/Y.app/Contents/Helpers/Updater/Updater.app"))
    }

    func testImageLocation() {
        let home = "/Users/p"
        let ok = "/Users/p/Library/Containers/com.x.mac/Data/Library/Caches/Updates/update-0.5.0.dmg"
        XCTAssertTrue(SelfUpdate.isAllowedImage(ok, appID: "com.x.mac", home: home))
        XCTAssertFalse(SelfUpdate.isAllowedImage(ok.replacingOccurrences(of: ".dmg", with: ".app"), appID: "com.x.mac", home: home))
        XCTAssertFalse(SelfUpdate.isAllowedImage("/Users/p/Downloads/a.dmg", appID: "com.x.mac", home: home))
        XCTAssertFalse(SelfUpdate.isAllowedImage(ok, appID: "com.other", home: home))
        XCTAssertFalse(SelfUpdate.isAllowedImage("/Users/p/Library/Containers/com.x.mac/Data/Library/Caches/../../../../x.dmg", appID: "com.x.mac", home: home))
    }

    func testFallbackDecision() {
        XCTAssertEqual(SelfUpdate.route(folderWritable: true, hasChecksum: true), .inPlace)
        XCTAssertEqual(SelfUpdate.route(folderWritable: false, hasChecksum: true), .openImage)
        XCTAssertEqual(SelfUpdate.route(folderWritable: true, hasChecksum: false), .openImage)
    }

    func testManualInstallOnlyForFailuresThatAreNotAboutTrust() {
        let allowed: [SelfUpdate.Failure] = [.mount, .stage, .swap, .timeout]
        let blocked: [SelfUpdate.Failure] = [.badArguments, .checksum, .noSingleApp, .wrongApp, .wrongVersion, .notNewer, .signature, .gatekeeper]
        for f in allowed { XCTAssertTrue(f.allowsManualInstall, "\(f)") }
        for f in blocked { XCTAssertFalse(f.allowsManualInstall, "\(f)") }
        XCTAssertEqual(allowed.count + blocked.count, SelfUpdate.Failure.allCases.count)
    }

    func testInstalledName() {
        XCTAssertEqual(SelfUpdate.installedName(installed: "App.app", candidate: "Yapp.app", candidateNameTaken: false), "Yapp.app")
        XCTAssertEqual(SelfUpdate.installedName(installed: "App.app", candidate: "Yapp.app", candidateNameTaken: true), "App.app")
        XCTAssertEqual(SelfUpdate.installedName(installed: "Yapp.app", candidate: "Yapp.app", candidateNameTaken: false), "Yapp.app")
        XCTAssertEqual(SelfUpdate.installedName(installed: "Yapp.app", candidate: "App.app", candidateNameTaken: false), "App.app")
        for bad in ["", ".app", ".H.app", "x", "../x.app", "a/b.app", "Other.app", "yapp.app"] {
            XCTAssertEqual(SelfUpdate.installedName(installed: "App.app", candidate: bad, candidateNameTaken: false), "App.app", bad)
        }
    }

    func testNames() {
        XCTAssertEqual(SelfUpdate.backupName(for: "Yapp.app", token: "t1"), "Yapp.app.old-t1")
        XCTAssertEqual(SelfUpdate.stagingName(token: "t1"), ".update-t1")
        XCTAssertEqual(SelfUpdate.steps.first, .verifyImage)
        XCTAssertEqual(SelfUpdate.steps.last, .relaunch)
    }

    func testTranslocation() {
        XCTAssertTrue(SelfUpdate.isTranslocated(path: "/private/var/folders/ab/T/AppTranslocation/UUID/d/Yapp.app"))
        XCTAssertFalse(SelfUpdate.isTranslocated(path: "/Applications/Yapp.app"))
    }
}
