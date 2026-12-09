import Foundation
import Testing
@testable import AppCore

@Suite struct AppEventTests {
    private enum Sample: Error { case bad(String), plain }

    @Test func lineShape() {
        let s = AppEventFormat.line(.send, "sent", .ok, [.ms(120), .code(204), .n(3), .attempt(2), .bytes(10)])
        #expect(s == "send.sent ok ms=120 code=204 n=3 attempt=2 bytes=10")
    }

    @Test func noKeys() {
        #expect(AppEventFormat.line(.app, "launch", .ok, []) == "app.launch ok")
    }

    @Test func outcomesAndAreas() {
        #expect(AppEventFormat.line(.socket, "connect", .fail, [.err(Sample.plain)]) == "socket.connect fail err=Sample.plain")
        #expect(AppEventFormat.line(.sync, "inbox", .retry, []) == "sync.inbox retry")
        #expect(LogArea.allCases.map(\.rawValue).sorted() ==
            ["app", "calls", "crypto", "db", "media", "push", "receive", "send", "signin", "socket", "sync"])
    }

    @Test func callRecordFailureLine() {
        #expect(AppEventFormat.line(.calls, "record", .fail, [.code(400)]) == "calls.record fail code=400")
    }

    @Test func errorKeepsCaseNameNotPayload() {
        let s = AppEventFormat.line(.receive, "decrypt", .fail, [.err(Sample.bad("alice@example.com secret text"))])
        #expect(s == "receive.decrypt fail err=Sample.bad")
        #expect(!s.contains("alice"))
    }

    @Test func nsErrorUsesDomainAndCode() {
        let e = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: "offline for Bob"])
        let s = AppEventFormat.line(.socket, "connect", .fail, [.err(e)])
        #expect(s == "socket.connect fail err=NSURLErrorDomain.-1009")
    }

    private struct Coded: LogCodedError { let logCode = LogServerCode("invite_invalid"); let message = "bob@example.com" }

    @Test func codedErrorUsesItsCode() {
        #expect(AppEventFormat.line(.signin, "verify", .fail, [.err(Coded())]) == "signin.verify fail err=Coded.invite_invalid")
    }

    @Test func idCutToEightCharacters() {
        let s = AppEventFormat.line(.media, "download", .fail, [.attachmentID("0123456789abcdef")])
        #expect(s == "media.download fail att=01234567")
    }

    @Test func valuesCannotBreakTheLine() {
        #expect(AppEventFormat.clean("a b=c\nd") == "a_b_c_d")
        #expect(AppEventFormat.clean(String(repeating: "x", count: 200)).count == 80)
    }

    @Test func durationKey() {
        let t = Date(timeIntervalSince1970: 100)
        let k = LogKey.ms(since: t, now: t.addingTimeInterval(1.5))
        #expect(AppEventFormat.pair(k) == "ms=1500")
        #expect(AppEventFormat.pair(.ms(since: t, now: t.addingTimeInterval(-1))) == "ms=0")
    }

    /// Typed keys only: there is no case that takes an arbitrary String, so user text cannot be passed.
    /// Every case is exercised here; adding a case that takes free text needs a deliberate change to this test.
    @Test func everyKeyIsTypedNotFreeText() {
        let all: [LogKey] = [.ms(1), .code(2), .err(Sample.plain), .n(3), .attempt(4), .bytes(5), .waitMs(6),
                             .clean(true), .messageID("abcdefghij"), .from(1), .to(2), .kind("message"),
                             .reason("timeout"), .state("granted"), .by("local")]
        let s = AppEventFormat.line(.push, "x", .ok, all)
        #expect(s == "push.x ok ms=1 code=2 err=Sample.plain n=3 attempt=4 bytes=5 wait_ms=6 clean=true msg=abcdefgh from=1 to=2 kind=message reason=timeout state=granted by=local")
    }

    private enum Named: Error, CustomStringConvertible {
        case person(String), other
        var description: String { "Alice Smith wrote hello" }
    }
    private struct Described: LocalizedError {
        var errorDescription: String? { "Bob Jones" }
    }
    private enum Payload: Error { case failed(name: String) }

    @Test func errorTextAndPayloadNeverReachTheLine() {
        for e in [Named.person("Alice Smith"), Named.other, Described(), Payload.failed(name: "Alice Smith")] as [Error] {
            let s = AppEventFormat.line(.receive, "decrypt", .fail, [.err(e)])
            #expect(!s.contains("Alice") && !s.contains("Bob") && !s.contains("hello") && !s.contains("Jones"))
        }
        #expect(AppEventFormat.line(.receive, "x", .fail, [.err(Payload.failed(name: "Alice"))]) == "receive.x fail err=Payload.failed")
    }

    @Test func serverCodesKeepOnlyThePattern() {
        #expect(LogServerCode("invite_invalid").text == "invite_invalid")
        #expect(LogServerCode("Alice Smith").text == "other")
        #expect(LogServerCode("bob@example.com").text == "other")
        #expect(LogServerCode(String(repeating: "a", count: 41)).text == "other")
        #expect(LogServerCode("").text == "other")
    }

    @Test func idsAreCutAndCleaned() {
        #expect(AppEventFormat.pair(.messageID("ab cd/ef\ngh12345")) == "msg=abcdefgh")
        #expect(AppEventFormat.pair(.attachmentID("0123456789")) == "att=01234567")
    }

    @Test func versionsKeepOnlyDigitsAndDots() {
        #expect(AppEventFormat.pair(.appVersion(LogVersion("0.4.13"))) == "app=0.4.13")
        #expect(AppEventFormat.pair(.osVersion(LogVersion("Alice's iPhone 27.1"))) == "os=27.1")
    }

    @Test func emitDoesNotCrash() {
        AppEvent.log(.app, "launch", .ok, .ms(5), .kind("cold"))
    }
}
