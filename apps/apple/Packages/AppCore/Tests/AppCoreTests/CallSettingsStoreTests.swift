import Testing
import Foundation
@testable import AppCore

private func fresh() -> (UserDefaults, String) {
    let name = "test.callsettings.\(UUID().uuidString)"
    return (UserDefaults(suiteName: name)!, name)
}

@Test func callSettingsRoundTrip() {
    let (d, name) = fresh()
    defer { d.removePersistentDomain(forName: name) }
    var s = CallSettings()
    s.callDataMode = .fixed(.high)
    s.mobileDataLimit = .ultraLow
    s.videoOffOnMobile = true
    CallSettingsStore(defaults: d).save(s)
    #expect(CallSettingsStore(defaults: UserDefaults(suiteName: name)!).load() == s)
    s.callDataMode = .auto
    s.mobileDataLimit = .high
    s.videoOffOnMobile = false
    CallSettingsStore(defaults: d).save(s)
    #expect(CallSettingsStore(defaults: d).load() == s)
}

@Test func callSettingsMissingValuesGiveTheDefaults() {
    let (d, name) = fresh()
    defer { d.removePersistentDomain(forName: name) }
    let s = CallSettingsStore(defaults: d).load()
    #expect(s.mobileDataLimit == .balanced && !s.videoOffOnMobile && s.callDataMode == .auto)
    var base = CallSettings()
    base.callDataMode = .fixed(.balanced)
    #expect(CallSettingsStore(defaults: d).load(base: base).callDataMode == .fixed(.balanced))
}

@Test func callSettingsUnknownValuesGiveTheDefaults() {
    let (d, name) = fresh()
    defer { d.removePersistentDomain(forName: name) }
    d.set("turbo", forKey: CallSettingsStore.modeKey)
    d.set(99, forKey: CallSettingsStore.mobileLimitKey)
    d.set("yes", forKey: CallSettingsStore.videoOffKey)
    #expect(CallSettingsStore(defaults: d).load() == CallSettings())
}
