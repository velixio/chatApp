import Testing
@testable import AppCore

private func call(_ phase: CallPhase = .active, video: Bool = true, on: Bool = false, wanted: Bool? = nil,
                  byPerson: Bool = false) -> CallState {
    var c = CallState(contact: Contact(id: "b", displayName: "Bob", username: "bob"), phase: phase, isVideoCall: video,
                      isVideoOn: on, isVideoWanted: wanted ?? on, effectiveMode: .dataSaver, network: .mobile)
    c.videoTurnedOffByPerson = byPerson
    return c
}

@Suite struct CallVideoHintTests {
    @Test func dataSaverAndUltraLowExplainTheCameraOffOnMobileData() {
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .dataSaver, network: .mobile) == .savingMobileData)
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .ultraLow, network: .mobile) == .savingMobileData)
        #expect(CallVideoHint.hint(for: call(.ringing), ownCeiling: .dataSaver, network: .mobile) == .savingMobileData)
        #expect(CallVideoHint.hint(for: call(.connecting), ownCeiling: .dataSaver, network: .mobile) == .savingMobileData)
    }

    @Test func offMobileDataTheLineDoesNotSayMobile() {
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .dataSaver, network: .wifi) == .savingData)
        #expect(CallVideoHint.hint(for: call(.ringing), ownCeiling: .ultraLow, network: .wifi) == .savingData)
    }

    @Test func noHintWhenVideoIsOnOrNotAVideoCall() {
        #expect(CallVideoHint.hint(for: call(on: true), ownCeiling: .dataSaver, network: .mobile) == nil)
        #expect(CallVideoHint.hint(for: call(video: false), ownCeiling: .dataSaver, network: .mobile) == nil)
    }

    @Test func noDataHintForOtherReasons() {
        #expect(CallVideoHint.hint(for: call(), ownCeiling: .balanced, network: .mobile) == nil)
        #expect(CallVideoHint.hint(for: call(.ringing), ownCeiling: .high, network: .wifi) == nil)
    }

    @Test func noHintAfterThePersonTurnedVideoOffThemselves() {
        #expect(CallVideoHint.hint(for: call(byPerson: true), ownCeiling: .dataSaver, network: .mobile) == nil)
        #expect(CallVideoHint.hint(for: call(wanted: true, byPerson: true), ownCeiling: .balanced, network: .mobile) == nil)
    }

    @Test func tooSlowOnlyWhenVideoIsWantedButStopped() {
        #expect(CallVideoHint.hint(for: call(wanted: true), ownCeiling: .balanced, network: .mobile) == .tooSlow)
        #expect(CallVideoHint.hint(for: call(.reconnecting, wanted: true), ownCeiling: .high, network: .wifi) == .tooSlow)
        #expect(CallVideoHint.hint(for: call(.connecting, wanted: true), ownCeiling: .balanced, network: .mobile) == nil)
    }

    @Test func noHintBeforeAnswerOrAfterTheEnd() {
        #expect(CallVideoHint.hint(for: call(.incoming), ownCeiling: .dataSaver, network: .mobile) == nil)
        #expect(CallVideoHint.hint(for: call(.ended(.hungUp)), ownCeiling: .dataSaver, network: .mobile) == nil)
    }
}
