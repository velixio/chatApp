import Testing
@testable import CallCore

@Suite struct SpeakerPlanTests {
    private func speaker(_ wants: Bool, external: Bool, video: Bool, _ event: SpeakerEvent) -> Bool {
        SpeakerPlan.decide(wantsSpeaker: wants, externalConnected: external, videoOn: video, event: event).overrideToSpeaker
    }

    @Test func videoCallStartsOnSpeakerOnlyWithoutEarphones() {
        #expect(speaker(true, external: false, video: true, .audioActivated))
        #expect(!speaker(true, external: true, video: true, .audioActivated))
    }

    @Test func audioCallStartsOnReceiver() {
        #expect(!speaker(false, external: false, video: false, .audioActivated))
        #expect(!speaker(false, external: true, video: false, .audioActivated))
    }

    @Test func turningVideoOnUsesSpeakerOnlyWithoutEarphones() {
        #expect(speaker(false, external: false, video: true, .videoTurnedOn))
        #expect(!speaker(false, external: true, video: true, .videoTurnedOn))
    }

    @Test func connectingEarphonesMovesSoundToThem() {
        #expect(!speaker(true, external: true, video: true, .externalChanged(connected: true)))
        #expect(!speaker(true, external: true, video: false, .externalChanged(connected: true)))
    }

    @Test func disconnectingGoesToSpeakerWithVideoOtherwiseReceiver() {
        #expect(speaker(false, external: false, video: true, .externalChanged(connected: false)))
        #expect(!speaker(false, external: false, video: false, .externalChanged(connected: false)))
    }

    @Test func tappingSpeakerIsHonouredEvenWithEarphones() {
        #expect(speaker(false, external: true, video: false, .userTapped(true)))
        #expect(!speaker(true, external: true, video: true, .userTapped(false)))
        #expect(SpeakerPlan.decide(wantsSpeaker: false, externalConnected: true, videoOn: false, event: .userTapped(true)).showsSpeaker)
    }
}
