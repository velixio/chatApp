import Testing
@testable import AppCore

struct ContactHandleTests {
    @Test func handleHiddenWhenUsernameEmpty() {
        #expect(Contact(id: "a", displayName: "Ann", username: "").handle == nil)
        #expect(Contact(id: "a", displayName: "Ann", username: "  ").handle == nil)
        #expect(Contact(id: "a", displayName: "Ann", username: "ann").handle == "@ann")
    }

    @Test func nameFallsBackToUsernameThenUnknown() {
        #expect(Contact(id: "a", displayName: "Ann", username: "ann").shownName(unknown: "Unknown") == "Ann")
        #expect(Contact(id: "a", displayName: "", username: "ann").shownName(unknown: "Unknown") == "ann")
        #expect(Contact(id: "a", displayName: " ", username: "").shownName(unknown: "Unknown") == "Unknown")
    }
}
