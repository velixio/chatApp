/// What happened that may move the call's sound between the receiver, the loudspeaker and an external output.
public enum SpeakerEvent: Sendable, Equatable {
    /// CallKit activated the call's audio session (an override set earlier is lost).
    case audioActivated
    /// Our camera was turned on (or the call began with video).
    case videoTurnedOn
    /// Headphones, Bluetooth, a car or a USB device were connected (true) or disconnected (false).
    case externalChanged(connected: Bool)
    /// The user tapped Speaker: on or off.
    case userTapped(Bool)
}

/// The decision: what the output override should be, and what the Speaker button shows.
public struct SpeakerDecision: Sendable, Equatable {
    /// True: override the output to the loudspeaker. False: no override (the system picks an external output if
    /// there is one, otherwise the receiver).
    public let overrideToSpeaker: Bool
    /// The Speaker button follows the real route.
    public var showsSpeaker: Bool { overrideToSpeaker }
}

/// Where the sound goes. An external output always wins unless the user explicitly taps Speaker.
public enum SpeakerPlan {
    /// - Parameters:
    ///   - wantsSpeaker: `CallState.isSpeakerOn` now.
    ///   - externalConnected: an external output is connected now (after the event).
    ///   - videoOn: our camera is on now.
    public static func decide(wantsSpeaker: Bool, externalConnected: Bool, videoOn: Bool, event: SpeakerEvent) -> SpeakerDecision {
        switch event {
        case .userTapped(let on):
            return SpeakerDecision(overrideToSpeaker: on)
        case .audioActivated:
            return SpeakerDecision(overrideToSpeaker: wantsSpeaker && !externalConnected)
        case .videoTurnedOn:
            return SpeakerDecision(overrideToSpeaker: !externalConnected)
        case .externalChanged(let connected):
            return SpeakerDecision(overrideToSpeaker: !connected && videoOn)
        }
    }
}
