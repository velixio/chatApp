import Foundation

public enum IceTransportPolicy: Sendable, Equatable { case all, relay }
public struct IceServer: Sendable, Equatable {
    public var urls: [String]
    public var username: String?
    public var credential: String?
    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls; self.username = username; self.credential = credential
    }
}
public enum IceState: Sendable, Equatable { case new, checking, connected, completed, disconnected, failed, closed }
public enum VideoTier: Int, Sendable, Comparable, CaseIterable {
    case p180, p270, p360, p540, p720, p1080
    public static func < (a: VideoTier, b: VideoTier) -> Bool { a.rawValue < b.rawValue }
}

public struct MediaStats: Sendable, Equatable {
    public var availableOutgoingBitrate: Double?   // bps, from the selected candidate pair
    public var roundTripTime: Double?              // seconds
    public var inboundLossFraction: Double         // 0…1, audio inbound-rtp, since the last sample
    public var jitter: Double?                     // seconds
    public var bytesSent: Int64, bytesReceived: Int64, packetsSent: Int64, packetsReceived: Int64
    public var usingRelay: Bool                    // local candidate type == relay
    public var audioCodec: String?                 // log only
    public var bweCeiling: Double?                 // bps, the estimator ceiling the session set (the estimate cannot pass it)
    // Video send health for the quality adaptor. nil = not reported (the adaptor then treats the condition as not met).
    public var videoLimitReason: String?           // outbound video `qualityLimitationReason`: none, bandwidth, cpu, other
    public var videoLossFraction: Double?          // 0…1, packets of the sent video the peer reports lost, last 10 s
    public var videoSending: Bool?                 // video bytes left since the last sample
    public var videoSentBps: Double?               // bps really sent over the last sample period
    public var videoTargetBps: Double?             // bps, the encoder's target (`targetBitrate`)

    /// Bytes on the wire with 28 bytes of packet overhead each: the count "Data used" shows.
    public var wireBytesSent: Int64 { bytesSent + 28 * packetsSent }
    public var wireBytesReceived: Int64 { bytesReceived + 28 * packetsReceived }

    public init(availableOutgoingBitrate: Double? = nil, roundTripTime: Double? = nil,
                inboundLossFraction: Double = 0, jitter: Double? = nil,
                bytesSent: Int64 = 0, bytesReceived: Int64 = 0,
                packetsSent: Int64 = 0, packetsReceived: Int64 = 0,
                usingRelay: Bool = false, audioCodec: String? = nil, bweCeiling: Double? = nil,
                videoLimitReason: String? = nil, videoLossFraction: Double? = nil, videoSending: Bool? = nil,
                videoSentBps: Double? = nil, videoTargetBps: Double? = nil) {
        self.availableOutgoingBitrate = availableOutgoingBitrate; self.roundTripTime = roundTripTime
        self.inboundLossFraction = inboundLossFraction; self.jitter = jitter
        self.bytesSent = bytesSent; self.bytesReceived = bytesReceived
        self.packetsSent = packetsSent; self.packetsReceived = packetsReceived
        self.usingRelay = usingRelay; self.audioCodec = audioCodec; self.bweCeiling = bweCeiling
        self.videoLimitReason = videoLimitReason; self.videoLossFraction = videoLossFraction
        self.videoSending = videoSending; self.videoSentBps = videoSentBps; self.videoTargetBps = videoTargetBps
    }
}
