import Testing
@testable import AppCore

private func call(_ phase: CallPhase = .active, video: Bool = true, on: Bool = false, wanted: Bool? = nil) -> CallState {
    CallState(contact: Contact(id: "b", displayName: "Bob", username: "bob"), phase: phase, isVideoCall: video,
              isVideoOn: on, isVideoWanted: wanted ?? on, effectiveMode: .dataSaver, network: .mobile)
}

@Suite struct CallVideoHintTests {
    @Test func dataSaverAndUltraLowExplainTheCameraOff() {
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .dataSaver) == .savingData)
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .ultraLow) == .savingData)
        #expect(CallVideoHint.hint(for: call(.ringing), ownCeiling: .dataSaver) == .savingData)
        #expect(CallVideoHint.hint(for: call(.connecting), ownCeiling: .dataSaver) == .savingData)
    }

    @Test func noHintWhenVideoIsOnOrNotAVideoCall() {
        #expect(CallVideoHint.hint(for: call(on: true), ownCeiling: .dataSaver) == nil)
        #expect(CallVideoHint.hint(for: call(video: false), ownCeiling: .dataSaver) == nil)
    }

    @Test func noDataHintForOtherReasons() {
        // The person turned the camera off in Balanced: not a data-mode reason.
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .balanced) == nil)
        #expect(CallVideoHint.hint(for: call(.ringing), ownCeiling: .high) == nil)
    }

    @Test func tooSlowOnlyWhenVideoIsWantedButStopped() {
        #expect(CallVideoHint.hint(for: call(wanted: true), ownCeiling: .balanced) == .tooSlow)
        #expect(CallVideoHint.hint(for: call(.reconnecting, wanted: true), ownCeiling: .high) == .tooSlow)
        #expect(CallVideoHint.hint(for: call(.connecting, wanted: true), ownCeiling: .balanced) == nil)
    }

    @Test func noHintBeforeAnswerOrAfterTheEnd() {
        #expect(CallVideoHint.hint(for: call(.incoming), ownCeiling: .dataSaver) == nil)
        #expect(CallVideoHint.hint(for: call(.ended(.hungUp)), ownCeiling: .dataSaver) == nil)
    }
}
