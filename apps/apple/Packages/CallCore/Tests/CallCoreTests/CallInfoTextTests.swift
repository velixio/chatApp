import Testing
import Foundation
import AppCore
@testable import CallCore

private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
private func state(mode: DataMode, bytes: Int64) -> CallState {
    CallState(contact: bob, phase: .active, isVideoCall: false, isVideoOn: false, bytesUsed: bytes,
              effectiveMode: mode, network: .wifi)
}

@Suite struct CallInfoTextTests {
    @Test func infoRows() {
        let stats = MediaStats(roundTripTime: 0.123, inboundLossFraction: 0.031, usingRelay: true)
        let rate = DataRate(sendingBytesPerSecond: 48_000, receivingBytesPerSecond: 1_200_000)
        let rows = CallInfoText.rows(stats: stats, state: state(mode: .dataSaver, bytes: 1_500_000), rate: rate)
        #expect(rows.map(\.label) == ["Connection", "Delay", "Sound lost", "Quality", "Data used", "Sending now", "Receiving now"])
        #expect(rows.map(\.value) == ["Through your server", "123 ms", "3%", "Data saver", "≈ 1.5 MB used",
                                      "48 KB a second", "1.2 MB a second"])
    }

    @Test func directConnectionAndMissingDelay() {
        let rows = CallInfoText.rows(stats: MediaStats(), state: state(mode: .high, bytes: 0))
        #expect(rows.map(\.value) == ["Direct", "—", "0%", "High quality", "≈ 0 KB used", "0 KB a second", "0 KB a second"])
    }

    @Test func rateFromStatDeltas() {
        var t = DataRateTracker()
        let t0 = Date(timeIntervalSince1970: 1000)
        // The first sample has nothing to compare with.
        #expect(t.ingest(MediaStats(bytesSent: 1000, bytesReceived: 2000, packetsSent: 10, packetsReceived: 20), at: t0) == .zero)
        // 2 s later: sent +9_440 bytes and +10 packets (28 each) = 9_720 -> 4_860/s; received +19_720 +20 packets = 20_280 -> 10_140/s.
        let r = t.ingest(MediaStats(bytesSent: 10_440, bytesReceived: 21_720, packetsSent: 20, packetsReceived: 40),
                         at: t0.addingTimeInterval(2))
        #expect(r == DataRate(sendingBytesPerSecond: 4_860, receivingBytesPerSecond: 10_140))
    }

    @Test func rateIgnoresCounterResetAndZeroInterval() {
        var t = DataRateTracker()
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = t.ingest(MediaStats(bytesSent: 5000, bytesReceived: 5000), at: t0)
        #expect(t.ingest(MediaStats(bytesSent: 100, bytesReceived: 100), at: t0.addingTimeInterval(1)) == .zero)
        #expect(t.ingest(MediaStats(bytesSent: 900, bytesReceived: 900), at: t0.addingTimeInterval(1)) == .zero)
        t.reset()
        #expect(t.ingest(MediaStats(bytesSent: 9000), at: t0.addingTimeInterval(5)) == .zero)
    }

    @Test func wireBytesMatchDataUsed() {
        let s = MediaStats(bytesSent: 100, bytesReceived: 200, packetsSent: 2, packetsReceived: 3)
        #expect(s.wireBytesSent == 156 && s.wireBytesReceived == 284)
        #expect(s.wireBytesSent + s.wireBytesReceived == s.bytesSent + s.bytesReceived + 28 * (s.packetsSent + s.packetsReceived))
    }

    @Test func infoRowsPlainWords() {
        for relay in [true, false] {
            for mode in DataMode.allCases {
                let stats = MediaStats(roundTripTime: 0.05, inboundLossFraction: 0.5, usingRelay: relay, audioCodec: "opus")
                let rows = CallInfoText.rows(stats: stats, state: state(mode: mode, bytes: 12_345_678))
                for text in rows.flatMap({ [$0.label, $0.value] }) {
                    for banned in ["codec", "kbps", "relay", "opus"] {
                        #expect(!text.lowercased().contains(banned))
                    }
                }
            }
        }
    }
}
