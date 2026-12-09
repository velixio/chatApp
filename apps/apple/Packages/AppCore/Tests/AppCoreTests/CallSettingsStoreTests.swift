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
    CallSettingsStore(defaults: d).save(s, changedFrom: CallSettings())
    #expect(CallSettingsStore(defaults: UserDefaults(suiteName: name)!).load() == s)
    let before = s
    s.callDataMode = .auto
    s.mobileDataLimit = .high
    s.videoOffOnMobile = false
    CallSettingsStore(defaults: d).save(s, changedFrom: before)
    #expect(CallSettingsStore(defaults: d).load() == s)
}

/// Changing one field must not store the others: the server's default mode keeps following the server.
@Test func callSettingsOnlyStoreWhatThePersonChanged() {
    let (d, name) = fresh()
    defer { d.removePersistentDomain(forName: name) }
    var serverDefault = CallSettings()
    serverDefault.callDataMode = .fixed(.balanced)
    var edited = serverDefault
    edited.videoOffOnMobile = true
    CallSettingsStore(defaults: d).save(edited, changedFrom: serverDefault)
    #expect(d.object(forKey: CallSettingsStore.modeKey) == nil && d.object(forKey: CallSettingsStore.mobileLimitKey) == nil)
    var changedServer = CallSettings()
    changedServer.callDataMode = .fixed(.high)
    let loaded = CallSettingsStore(defaults: d).load(base: changedServer)
    #expect(loaded.callDataMode == .fixed(.high) && loaded.videoOffOnMobile)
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
