/// The line under the contact's name that says why a video call has no video: the camera is off to save mobile data,
/// or the connection is too slow. Nil when there is nothing to explain.
public enum CallVideoHint: Equatable, Sendable {
    /// The person's own data mode (Data saver or Ultra-low) starts video calls with the camera off.
    case savingData
    /// The person wants video but the adaptor stopped it for lack of bandwidth; it comes back by itself.
    case tooSlow

    /// `ownCeiling` is this device's own limit for the call, not the combined one.
    public static func hint(for call: CallState, ownCeiling: DataMode) -> CallVideoHint? {
        guard call.isVideoCall, !call.isVideoOn else { return nil }
        switch call.phase {
        case .ringing, .connecting:
            return !call.isVideoWanted && ownCeiling <= .dataSaver ? .savingData : nil
        case .active, .reconnecting:
            if call.isVideoWanted { return .tooSlow }
            return ownCeiling <= .dataSaver ? .savingData : nil
        case .incoming, .ended:
            return nil
        }
    }
}
