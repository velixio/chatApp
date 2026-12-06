import Foundation
import Testing
@testable import AppCore

private let releases = "/owner/repo/releases/download/"
private func ok(_ s: String) -> Bool { UpdateRules.isAllowedDownload(URL(string: s)!, releasesPath: releases) }

@Suite struct UpdateRulesTests {
    @Test func versionOrder() {
        #expect(UpdateRules.isNewer("0.10.0", than: "0.9.3"))
        #expect(UpdateRules.isNewer("v0.2.0", than: "0.1.0"))
        #expect(UpdateRules.isNewer("1.0", than: "0.9.9"))
        #expect(UpdateRules.isNewer("0.1.1", than: "0.1"))
        #expect(!UpdateRules.isNewer("0.1.0", than: "0.1.0"))
        #expect(!UpdateRules.isNewer("0.1", than: "0.1.0"))
        #expect(!UpdateRules.isNewer("0.1.0", than: "0.2.0"))
    }

    @Test func garbageIsNotNewer() {
        for bad in ["", "v", "abc", "1..2", "1.2.x", "1.2.3.4.5", "-1.0", "1.0-beta", "99999999.0"] {
            #expect(!UpdateRules.isNewer(bad, than: "0.1.0"))
            #expect(!UpdateRules.isNewer("9.0.0", than: bad))
        }
    }

    @Test func downloadAllowList() {
        #expect(ok("https://github.com/owner/repo/releases/download/v0.2.0/App-v0.2.0-mac.dmg"))
        #expect(!ok("http://github.com/owner/repo/releases/download/v0.2.0/App-v0.2.0-mac.dmg"))
        #expect(!ok("https://github.com.evil.test/owner/repo/releases/download/v0.2.0/App-mac.dmg"))
        #expect(!ok("https://evil.test/owner/repo/releases/download/v0.2.0/App-mac.dmg"))
        #expect(!ok("https://user@github.com/owner/repo/releases/download/v0.2.0/App-mac.dmg"))
        #expect(!ok("https://github.com:8443/owner/repo/releases/download/v0.2.0/App-mac.dmg"))
        #expect(!ok("https://github.com/other/repo/releases/download/v0.2.0/App-mac.dmg"))
        #expect(!ok("https://github.com/owner/repo/releases/download/v0.2.0/App.zip"))
        #expect(!ok("https://github.com/owner/repo/releases/download/../../x/App-mac.dmg"))
        #expect(!ok("https://github.com/owner/repo/releases/download/%2e%2e/App-mac.dmg"))
    }

    @Test func checksum() {
        let hex = String(repeating: "ab", count: 32)
        #expect(UpdateRules.checksumAccepts(expected: "", actual: hex))
        #expect(UpdateRules.checksumAccepts(expected: "  ", actual: hex))
        #expect(UpdateRules.checksumAccepts(expected: hex.uppercased(), actual: hex))
        #expect(!UpdateRules.checksumAccepts(expected: String(repeating: "cd", count: 32), actual: hex))
        #expect(!UpdateRules.checksumAccepts(expected: "abc", actual: "abc"))
    }
}
