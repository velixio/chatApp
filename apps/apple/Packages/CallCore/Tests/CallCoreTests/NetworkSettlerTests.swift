import Testing
import Foundation
import AppCore
@testable import CallCore

@Suite struct NetworkSettlerTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    @Test func firstReportAppliesAtOnce() {
        var s = NetworkSettler()
        #expect(s.observe(.wifi, meaningful: false, at: t0)?.network == .wifi)
    }

    @Test func briefWifiMobileFlapNeverChangesTheCeilingInput() {
        // The logged flapping: high -> dataSaver -> high every few seconds on Wi-Fi.
        var s = NetworkSettler()
        _ = s.observe(.wifi, meaningful: false, at: t0)
        #expect(s.observe(.mobile, meaningful: false, at: t0 + 1) == nil)
        #expect(s.poll(at: t0 + 2) == nil)
        #expect(s.observe(.wifi, meaningful: false, at: t0 + 2.5) == nil)
        #expect(!s.isPending)
        #expect(s.poll(at: t0 + 10) == nil)
    }

    @Test func aLastingChangeAppliesAfterTheSettleTime() {
        var s = NetworkSettler()
        _ = s.observe(.wifi, meaningful: false, at: t0)
        #expect(s.observe(.mobile, meaningful: true, at: t0 + 1) == nil)
        #expect(s.observe(.mobile, meaningful: false, at: t0 + 2) == nil)
        #expect(s.poll(at: t0 + 3) == nil)
        #expect(s.poll(at: t0 + 4.5) == NetworkSettler.Report(network: .mobile, meaningful: true))
    }

    @Test func offlineAppliesAtOnceBothWays() {
        var s = NetworkSettler()
        _ = s.observe(.wifi, meaningful: false, at: t0)
        #expect(s.observe(.offline, meaningful: true, at: t0 + 1)?.network == .offline)
        #expect(s.observe(.mobile, meaningful: true, at: t0 + 2)?.network == .mobile)
    }
}
