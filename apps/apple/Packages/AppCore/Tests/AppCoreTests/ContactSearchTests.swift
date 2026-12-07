import XCTest
@testable import AppCore

final class ContactSearchTests: XCTestCase {
    private let people = [
        Contact(id: "1", displayName: "Zoë Khan", username: "zoe"),
        Contact(id: "2", displayName: "Amir Ali", username: "amir_a"),
        Contact(id: "3", displayName: "Bea", username: "Zed"),
    ]

    func testBlankQueryReturnsAllSortedByName() {
        XCTAssertEqual(ContactSearch.matches(people, query: "  ").map(\.id), ["2", "3", "1"])
    }

    func testMatchesNameIgnoringCaseAndDiacritics() {
        XCTAssertEqual(ContactSearch.matches(people, query: "zoe").map(\.id), ["1"])
        XCTAssertEqual(ContactSearch.matches(people, query: "AMIR").map(\.id), ["2"])
    }

    func testMatchesUsernameAndIgnoresLeadingAt() {
        XCTAssertEqual(ContactSearch.matches(people, query: "@zed").map(\.id), ["3"])
        XCTAssertEqual(ContactSearch.matches(people, query: "amir_").map(\.id), ["2"])
    }

    func testNoMatchGivesEmpty() {
        XCTAssertTrue(ContactSearch.matches(people, query: "nobody").isEmpty)
    }

    func testBareAtSignReturnsAll() {
        XCTAssertEqual(ContactSearch.matches(people, query: "@").count, 3)
    }
}
