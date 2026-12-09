/// The line under the contact's name that says why a video call has no video: the camera is off to save data,
/// or the connection is too slow. Nil when there is nothing to explain.
public enum CallVideoHint: Equatable, Sendable {
    /// The person's own data mode (Data saver or Ultra-low) started the call with the camera off, on mobile data.
    case savingMobileData
    /// The same, on a network that is not mobile data (a fixed Data saver or Ultra-low mode on Wi-Fi).
    case savingData
    /// The person wants video but the adaptor stopped it for lack of bandwidth; it comes back by itself.
    case tooSlow

    /// `ownCeiling` is this device's own limit for the call, not the combined one. No hint once the person turned
    /// video off themselves during the call (`CallState.videoTurnedOffByPerson`).
    public static func hint(for call: CallState, ownCeiling: DataMode, network: NetworkType) -> CallVideoHint? {
        guard call.isVideoCall, !call.isVideoOn, !call.videoTurnedOffByPerson else { return nil }
        let saving: CallVideoHint? = ownCeiling <= .dataSaver ? (network == .wifi ? .savingData : .savingMobileData) : nil
        switch call.phase {
        case .ringing, .connecting:
            return !call.isVideoWanted ? saving : nil
        case .active, .reconnecting:
            return call.isVideoWanted ? .tooSlow : saving
        case .incoming, .ended:
            return nil
        }
    }
}
