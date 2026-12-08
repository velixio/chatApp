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
        XCTAssertEqual(SelfUpdate.requirement(teamID: "ABCDE12345"),
                       "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
        XCTAssertNil(SelfUpdate.requirement(teamID: "AB\" or true"))
        XCTAssertNil(SelfUpdate.requirement(teamID: ""))
    }

    func testFallbackDecision() {
        XCTAssertEqual(SelfUpdate.route(folderWritable: true, hasChecksum: true), .inPlace)
        XCTAssertEqual(SelfUpdate.route(folderWritable: false, hasChecksum: true), .openImage)
        XCTAssertEqual(SelfUpdate.route(folderWritable: true, hasChecksum: false), .openImage)
    }

    func testNames() {
        XCTAssertEqual(SelfUpdate.backupName(for: "Yapp.app", token: "t1"), "Yapp.app.old-t1")
        XCTAssertEqual(SelfUpdate.stagingName(token: "t1"), ".update-t1")
        XCTAssertEqual(SelfUpdate.steps.first, .verifyImage)
        XCTAssertEqual(SelfUpdate.steps.last, .relaunch)
    }
}
