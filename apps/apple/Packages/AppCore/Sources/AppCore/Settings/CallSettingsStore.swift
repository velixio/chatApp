import Foundation

/// Keeps the call data choices (Settings > Data and storage) in `UserDefaults`, per device and not synced; the same
/// store and pattern as `PrivacySwitchesStore`. A missing or unknown value leaves the given default in place.
public struct CallSettingsStore {
    public static let modeKey = "calls.dataMode"
    public static let mobileLimitKey = "calls.mobileDataLimit"
    public static let videoOffKey = "calls.videoOffOnMobile"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// `base` holds the defaults (the server's default mode, the new-install limits).
    public func load(base: CallSettings = .init()) -> CallSettings {
        var s = base
        if let raw = defaults.object(forKey: Self.modeKey) as? String {
            if raw == "auto" {
                s.callDataMode = .auto
            } else if let n = Int(raw), let mode = DataMode(rawValue: n) {
                s.callDataMode = .fixed(mode)
            }
        }
        if let n = defaults.object(forKey: Self.mobileLimitKey) as? Int, let mode = DataMode(rawValue: n) {
            s.mobileDataLimit = mode
        }
        if let b = defaults.object(forKey: Self.videoOffKey) as? Bool { s.videoOffOnMobile = b }
        return s
    }

    /// Writes only the fields that differ from `old`: a field the person never changed stays absent, so it keeps
    /// following the default (and the server's default mode).
    public func save(_ s: CallSettings, changedFrom old: CallSettings) {
        if s.callDataMode != old.callDataMode {
            switch s.callDataMode {
            case .auto: defaults.set("auto", forKey: Self.modeKey)
            case .fixed(let mode): defaults.set(String(mode.rawValue), forKey: Self.modeKey)
            }
        }
        if s.mobileDataLimit != old.mobileDataLimit { defaults.set(s.mobileDataLimit.rawValue, forKey: Self.mobileLimitKey) }
        if s.videoOffOnMobile != old.videoOffOnMobile { defaults.set(s.videoOffOnMobile, forKey: Self.videoOffKey) }
    }
}
