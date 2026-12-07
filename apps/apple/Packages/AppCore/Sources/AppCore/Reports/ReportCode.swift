/// The fixed list of error codes a report may carry. Nothing else (no system or server text) is ever sent as an error.
public enum ReportCode: String, CaseIterable, Sendable {
    case chatsNoDataFolder = "chats_no_data_folder"
    case mlsEngineUnavailable = "mls_engine_unavailable"
    case chatsDatabaseFailed = "chats_database_failed"
    case chatsLocalDataFailed = "chats_local_data_failed"
    case chatsMediaFolderFailed = "chats_media_folder_failed"
    case mlsStorageFailed = "mls_storage_failed"
    case sendRejectedNoPeerDevice = "send_rejected:no_peer_device"
    case sendRejectedEscrowRequired = "send_rejected:escrow_required"
    case sendRejectedEscrowForbidden = "send_rejected:escrow_forbidden"
    case sendRejectedBadRequest = "send_rejected:bad_request"
    case sendRejectedNotFound = "send_rejected:not_found"
    case sendRejectedForbidden = "send_rejected:forbidden"
    case sendRejectedTooLarge = "send_rejected:too_large"
    case sendRejectedStaleEpoch = "send_rejected:stale_epoch"
    case sendRejectedOther = "send_rejected:other"
    case callSetupFailed = "call_setup_failed"

    /// The code for a message the server refused. A server code that is not on the list becomes `other`: its text is never sent.
    public init(sendRejected serverCode: String) {
        self = ReportCode(rawValue: "send_rejected:" + serverCode) ?? .sendRejectedOther
    }
}
