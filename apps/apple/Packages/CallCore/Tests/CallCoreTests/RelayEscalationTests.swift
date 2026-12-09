import Testing
import Foundation
import AppCore
@testable import CallCore

private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
private let server = ServerPolicy(defaultPreference: .auto, maximum: .high, defaultIPHiding: .nonContacts, requiresInvite: true, host: "h")
private func ctx() -> CallContext {
    CallContext(server: server, settings: UserSettings(ipHiding: .nonContacts), network: .wifi, isContact: true)
}
private let calleeFP = "sha-256 11:22:33"
private let callerFP = "sha-256 AB:CD:EF"
private func sdp(_ f: String) -> String { "v=0\r\na=fingerprint:\(f)\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" }

private func activeCaller(relay: Bool?) -> (CallSessionMachine, ManualClock) {
    let clock = ManualClock()
    var m = CallSessionMachine(context: ctx(), clock: clock)
    _ = m.handle(.start(contact: bob, video: false, callID: "c1"))
    if let relay { _ = m.handle(.relayAvailable(relay)) }
    _ = m.handle(.server(.answered(callID: "c1", deviceID: "d1", payload: Data())))
    _ = m.handle(.remote(CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP), fromDeviceID: "d1"))
    _ = m.handle(.localAnswer(sdp(callerFP)))
    _ = m.handle(.media(.iceState(.connected)))
    return (m, clock)
}
private func activeCallee(relay: Bool) -> (CallSessionMachine, ManualClock) {
    let clock = ManualClock()
    var m = CallSessionMachine(context: ctx(), clock: clock)
    _ = m.handle(.incoming(callID: "c1", contact: bob, fromDeviceID: "dA", ring: CallSignalPayload(kind: .ring, callID: "c1", video: false)))
    _ = m.handle(.relayAvailable(relay))
    _ = m.handle(.localOffer(sdp(calleeFP)))
    _ = m.handle(.answer(video: false))
    _ = m.handle(.remote(CallSignalPayload(kind: .answer, callID: "c1", sdp: sdp(callerFP), dtlsFingerprint: callerFP), fromDeviceID: "dA"))
    _ = m.handle(.media(.iceState(.connected)))
    return (m, clock)
}
private func isRelayOnly(_ e: CallEffect) -> Bool { if case .setRelayOnly = e { true } else { false } }
private func isRestartOffer(_ e: CallEffect) -> Bool { if case .makeOffer(_, true) = e { true } else { false } }

@Suite struct RelayEscalationTests {
    @Test func pureRule() {
        var e = RelayEscalation(relayAvailable: true)
        #expect(e.restartStarted() == nil)
        #expect(e.restartStarted() == nil)
        #expect(e.restartStarted() == 3)
        #expect(e.isRelayOnly)
        #expect(e.restartStarted() == nil)   // announced once
        #expect(e.isRelayOnly)
        e.recovered()
        #expect(e.isRelayOnly)
        for _ in 0..<5 { #expect(e.restartStarted() == nil) }
    }

    @Test func recoveryResetsTheCountBeforeTheSwitch() {
        var e = RelayEscalation(relayAvailable: true)
        #expect(e.restartStarted() == nil)
        #expect(e.restartStarted() == nil)
        e.recovered()
        #expect(e.restartStarted() == nil)
        #expect(e.restartStarted() == nil)
        #expect(e.restartStarted() == 3)
    }

    @Test func noRelayNeverSwitches() {
        var e = RelayEscalation(relayAvailable: false)
        for _ in 0..<10 { #expect(e.restartStarted() == nil) }
        #expect(!e.isRelayOnly)
    }

    @Test func callerSwitchesAtThirdRestartBeforeTheOffer() {
        var (m, clock) = activeCaller(relay: true)
        _ = m.handle(.media(.iceState(.disconnected)))
        var seen: [[CallEffect]] = []
        for t in [2.5, 5.0, 5.0, 5.0] {
            clock.advance(t)
            seen.append(m.handle(.tick))
        }
        for i in 0..<4 { #expect(seen[i].contains(where: isRestartOffer), "restart \(i + 1)") }
        #expect(!seen[0].contains(where: isRelayOnly))
        #expect(!seen[1].contains(where: isRelayOnly))
        #expect(seen[2].contains(.setRelayOnly(attempt: 3)))
        let idx = seen[2].firstIndex(of: .setRelayOnly(attempt: 3))!
        let offer = seen[2].firstIndex(where: isRestartOffer)!
        #expect(idx < offer)
        #expect(!seen[3].contains(where: isRelayOnly))   // once
    }

    @Test func noRelayOfferedNothingChanges() {
        for relay in [false, nil] as [Bool?] {
            var (m, clock) = activeCaller(relay: relay)
            _ = m.handle(.media(.iceState(.disconnected)))
            for t in [2.5, 5.0, 5.0, 5.0] {
                clock.advance(t)
                #expect(!m.handle(.tick).contains(where: isRelayOnly))
            }
        }
    }

    @Test func calleeSwitchesAtThirdRequest() {
        var (m, clock) = activeCallee(relay: true)
        _ = m.handle(.media(.iceState(.disconnected)))
        var all: [[CallEffect]] = []
        for t in [2.5, 5.0, 5.0] {
            clock.advance(t)
            all.append(m.handle(.tick))
        }
        #expect(!all[0].contains(where: isRelayOnly) && !all[1].contains(where: isRelayOnly))
        #expect(all[2].contains(.setRelayOnly(attempt: 3)))
    }

    @Test func pathChangesWhileConnectedDoNotCountTowardsTheSwitch() {
        var (m, clock) = activeCaller(relay: true)
        for _ in 0..<4 {
            clock.advance(6)
            #expect(!m.handle(.pathChanged).contains(where: isRelayOnly))
        }
        clock.advance(6)   // the last path-change offer is no longer outstanding
        _ = m.handle(.media(.iceState(.disconnected)))
        var seen: [[CallEffect]] = []
        for t in [2.5, 5.0, 5.0] { clock.advance(t); seen.append(m.handle(.tick)) }
        #expect(!seen[0].contains(where: isRelayOnly) && !seen[1].contains(where: isRelayOnly))
        #expect(seen[2].contains(.setRelayOnly(attempt: 3)))
    }

    @Test func countIsPerEpisode() {
        var (m, clock) = activeCaller(relay: true)
        _ = m.handle(.media(.iceState(.disconnected)))
        for t in [2.5, 5.0] { clock.advance(t); _ = m.handle(.tick) }   // restarts 1 and 2
        _ = m.handle(.media(.iceState(.connected)))                     // recovered on restart 2
        clock.advance(10)
        _ = m.handle(.media(.iceState(.disconnected)))
        var seen: [[CallEffect]] = []
        for t in [2.5, 5.0, 5.0] { clock.advance(t); seen.append(m.handle(.tick)) }
        #expect(!seen[0].contains(where: isRelayOnly) && !seen[1].contains(where: isRelayOnly))
        #expect(seen[2].contains(.setRelayOnly(attempt: 3)))
    }

    @Test func relayOnlyStaysOnAfterRecovery() {
        var (m, clock) = activeCaller(relay: true)
        _ = m.handle(.media(.iceState(.disconnected)))
        for t in [2.5, 5.0, 5.0] { clock.advance(t); _ = m.handle(.tick) }
        _ = m.handle(.media(.iceState(.connected)))
        clock.advance(10)
        _ = m.handle(.media(.iceState(.disconnected)))
        for t in [2.5, 5.0, 5.0, 5.0] { clock.advance(t); #expect(!m.handle(.tick).contains(where: isRelayOnly)) }
    }
}
