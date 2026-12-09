/// The user's call data settings.
public struct CallSettings: Equatable, Codable, Sendable {
    public var callDataMode: ModePreference = .auto
    public var mobileDataLimit: DataMode = .balanced
    public var videoOffOnMobile = false

    public init() {}
}

public enum NoiseSuppression: String, CaseIterable, Codable, Sendable {
    case standard, enhanced, off
}

public struct UserSettings: Equatable, Codable, Sendable {
    public var call: CallSettings
    public var autoDownload: AutoDownloadSettings
    public var ipHiding: IPHiding
    public var findByEmail = false
    public var readReceipts = true
    /// Settings > Privacy > Link previews: whether this device may contact a website to make a preview of a link it sends.
    /// Off until the person turns it on.
    public var linkPreviews = false
    /// Settings > Privacy > "Typing indicator" and "Online and last seen": off means nothing is sent and nothing is shown.
    public var typingIndicator = true
    public var onlineAndLastSeen = true
    /// Settings > Privacy > "Show video before answering": see a contact's video while their call rings, and let them see
    /// yours before they answer. Off stops both directions. On by default.
    public var showVideoBeforeAnswering = true
    /// Settings > Privacy > Send crash reports. Off until the person turns it on; kept per device, not per account.
    public var sendCrashReports = false
    public var noiseSuppression: NoiseSuppression = .standard
    /// App lock and its delay; mirrors `AppLock`, which owns the stored values.
    public var appLock = false
    public var lockAfterSeconds = AppLockPolicy.defaultSeconds

    public init(call: CallSettings = .init(), autoDownload: AutoDownloadSettings = .init(), ipHiding: IPHiding = .nonContacts) {
        self.call = call
        self.autoDownload = autoDownload
        self.ipHiding = ipHiding
    }

    /// A new user's settings, taking the server administrator's defaults.
    public static func initial(from server: ServerPolicy) -> UserSettings {
        var call = CallSettings()
        call.callDataMode = server.defaultPreference
        return UserSettings(call: call, ipHiding: server.defaultIPHiding)
    }
}
