import Testing
import Foundation
import AppCore
@testable import CallCore

@Suite struct HangupDeliveryTests {
    private func sig(_ k: CallSignalPayload.Kind) -> CallEffect { .sendSignal(CallSignalPayload(kind: k, callID: "c")) }

    @Test func splitTakesTheHangupOut() {
        let r = HangupOrdering.split([sig(.offer), .sendHangup, .closeMedia])
        #expect(r.hangup)
        #expect(r.rest.count == 2)
        let none = HangupOrdering.split([.closeMedia])
        #expect(!none.hangup && none.rest.count == 1)
    }

    @Test func prunedDropsOffersCandidatesAndRestarts() {
        let kept = HangupOrdering.pruned([
            sig(.offer), sig(.candidate), sig(.renegotiate), sig(.modeChange), sig(.renegotiateAnswer),
            .makeOffer(receive: .for(.high), iceRestart: true),
            sig(.answer), .sendDecline, .closeMedia, .openAudio,
        ])
        #expect(kept.count == 4)
        #expect(kept.contains { if case .sendDecline = $0 { true } else { false } })
        #expect(kept.contains { if case .closeMedia = $0 { true } else { false } })
    }

    @Test func retryStopsAtTheBudget() {
        let p = HangupRetry.standard
        #expect(p.wait(elapsed: .zero) == .milliseconds(500))
        #expect(p.wait(elapsed: .milliseconds(9_000)) == .milliseconds(500))
        #expect(p.wait(elapsed: .milliseconds(9_500)) == nil)
        #expect(p.wait(elapsed: .seconds(11)) == nil)
        #expect(p.remaining(elapsed: .seconds(4)) == .seconds(6))
        #expect(p.remaining(elapsed: .seconds(12)) == .zero)
    }

    @Test func eachAttemptIsCappedAtThreeSeconds() {
        let p = HangupRetry.standard
        #expect(p.limit(elapsed: .zero) == .seconds(3))
        #expect(p.limit(elapsed: .seconds(8)) == .seconds(2))
        #expect(p.limit(elapsed: .seconds(12)) == .zero)
        #expect(HangupRetry.signal.budget == .seconds(5))
    }

    @Test func onlyTransportFailuresAreRetried() {
        struct Net: Error {}
        #expect(HangupRetry.shouldRetry(Net()))
        #expect(!HangupRetry.shouldRetry(CallError.notFound))
        #expect(!HangupRetry.shouldRetry(CallError.suspended))
        #expect(!HangupRetry.shouldRetry(CallError.rejected))
        #expect(HangupRetry.shouldRetry(CallError.notConnected))
        #expect(!HangupRetry.shouldRetry(CancellationError()))
    }

    @Test func serverRepliesAreFinalAndTransportFailuresAreNot() {
        #expect(HangupRetry.serverReply(code: "network") == nil)
        #expect(HangupRetry.serverReply(code: "timeout") == nil)
        #expect(HangupRetry.serverReply(code: "internal") == nil)
        #expect(HangupRetry.serverReply(code: "bad_request") == .rejected)
        #expect(HangupRetry.serverReply(code: "not_found") == .notFound)
        #expect(HangupRetry.serverReply(code: "calls_disabled") == .disabled)
    }

    @Test func endLogWords() {
        #expect("\(CallEndLog.by(reason: .connectionLost, input: .tick))" == "timeout")
        #expect("\(CallEndLog.by(reason: .hungUp, input: .server(.ended(callID: "c", reason: "hangup"))))" == "remote")
        #expect("\(CallEndLog.by(reason: .hungUp, input: .hangup))" == "local")
        #expect("\(CallEndLog.by(reason: .failed, input: .localFailure))" == "local")
        #expect("\(CallEndLog.by(reason: .missed, input: .tick))" == "timeout")
        #expect("\(CallEndLog.reason(.connectionLost))" == "connection_lost")
    }
}
