import Testing
@testable import AppCore

@Suite("MLSIdentity") struct MLSIdentityTests {
    @Test func aValidIdentityParses() {
        let parsed = MLSIdentity.parse("0b1c2d3e-0000-4000-8000-000000000001/d_1-x")
        #expect(parsed?.account == "0b1c2d3e-0000-4000-8000-000000000001" && parsed?.device == "d_1-x")
        #expect(MLSIdentity.account(of: "acc-ana/dev-1") == "acc-ana" && MLSIdentity.device(of: "acc-ana/dev-1") == "dev-1")
    }

    @Test(arguments: ["", "/", "/X", "X/", "X", "a/b/c", "a//b", "a/b/", "/a/b", "a b/c", "a/b c", "a/b\n", "é/x", "a/é", "a\u{0}/b",
                      String(repeating: "a", count: 129) + "/b", "a/" + String(repeating: "b", count: 129)])
    func anyOtherIdentityIsInvalid(identity: String) {
        #expect(MLSIdentity.parse(identity) == nil)
        #expect(MLSIdentity.account(of: identity) == nil && !MLSIdentity.isValid(identity))
    }

    @Test func thePartLimitIsInclusive() {
        let part = String(repeating: "a", count: 128)
        #expect(MLSIdentity.parse(part + "/" + part) != nil)
    }
}
