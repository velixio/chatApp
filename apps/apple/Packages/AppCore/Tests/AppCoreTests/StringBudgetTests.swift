import Foundation
import Testing

/// Text budget (docs/superpowers/specs/2026-12-03-onboarding-v2-and-text.md): no string in the app's and
/// the notification extension's String Catalogs is longer than 80 characters, except the ones listed here with a reason.
@Suite struct StringBudgetTests {
    static let limit = 80

    /// Strings allowed to be longer, with the reason.
    static let allowed: Set<String> = [
        // Removed by onboarding v2 (ui2/apple-onboarding-2).
        "No password to remember. Your passkey is saved in iCloud Keychain, so your other Apple devices can sign in too.",
        // Crash reports (docs/superpowers/plans/2026-12-07-crash-reports.md): the owner-approved footnote under the switch.
        "Sends technical details about crashes and errors to the developers. Never your messages, contacts or keys.",
        // Early caller video (docs/superpowers/specs/2026-12-07-early-caller-video.md, copy deck): the owner-approved footer
        // under "Show video before answering".
        "When a contact video calls you, see them while it rings. They can tell you're online, and may see your IP address unless you hide it. Turning this off also stops your video showing before others answer.",
        // The notification extension's catalog is not in this pass (it needs the owner).
        "%@ can now read your new messages. If this wasn't you, remove it in Settings > Linked devices.",
    ]

    /// `apps/apple/App/Resources/Localizable.xcstrings` (this file is `Packages/AppCore/Tests/AppCoreTests/`).
    static var catalogURLs: [URL] {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return [url.appendingPathComponent("App/Resources/Localizable.xcstrings"),
                url.appendingPathComponent("NotificationService/Localizable.xcstrings")]
    }

    /// Every English text of one catalog entry: its value, each plural form, or the key itself.
    static func englishTexts(of entry: [String: Any], key: String) -> [String] {
        var found: [String] = []
        func walk(_ node: Any) {
            guard let dict = node as? [String: Any] else { return }
            for (name, child) in dict {
                if name == "value", let text = child as? String { found.append(text) } else { walk(child) }
            }
        }
        if let localizations = entry["localizations"] as? [String: Any], let en = localizations["en"] { walk(en) }
        return found.isEmpty ? [key] : found
    }

    @Test func noCatalogStringIsOverEightyCharacters() throws {
        var tooLong: [String] = []
        var total = 0
        for url in Self.catalogURLs {
            let data = try Data(contentsOf: url)
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(root["strings"] as? [String: Any])
            total += strings.count
            for (key, value) in strings {
                guard let entry = value as? [String: Any] else { continue }
                for text in Self.englishTexts(of: entry, key: key) where text.count > Self.limit && !Self.allowed.contains(text) {
                    tooLong.append("\(text.count) characters: \(text)")
                }
            }
        }
        #expect(tooLong.isEmpty, "Strings over \(Self.limit) characters: \(tooLong.sorted())")
        #expect(total > 100)
    }
}
