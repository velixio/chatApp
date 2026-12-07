import Foundation
import AppCore

/// The call info sheet's rows, in plain words. Codec and bitrate are never shown; they go only to the log.
public enum CallInfoText {
    public static func rows(stats: MediaStats, state: CallState, rate: DataRate = .zero) -> [(label: String, value: String)] {
        let delay = stats.roundTripTime.map { "\(Int(($0 * 1000).rounded())) ms" } ?? "—"
        let lost = "\(Int((stats.inboundLossFraction * 100).rounded()))%"
        return [
            ("Connection", stats.usingRelay ? "Through your server" : "Direct"),
            ("Delay", delay),
            ("Sound lost", lost),
            ("Quality", state.effectiveMode.title),
            ("Data used", DataFormat.used(bytes: state.bytesUsed)),
            ("Sending now", DataFormat.rate(bytesPerSecond: rate.sendingBytesPerSecond)),
            ("Receiving now", DataFormat.rate(bytesPerSecond: rate.receivingBytesPerSecond)),
        ]
    }
}
