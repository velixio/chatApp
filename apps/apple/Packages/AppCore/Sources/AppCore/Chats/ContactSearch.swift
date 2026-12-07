import Foundation

/// Sorts contacts by name and filters them by a typed query (New chat).
public enum ContactSearch {
    /// Contacts sorted by display name; when `query` is not blank, only those whose display name or username
    /// contains it (case and diacritic insensitive; a leading "@" is ignored).
    public static func matches(_ contacts: [Contact], query: String) -> [Contact] {
        let sorted = contacts.sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
        var needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.hasPrefix("@") { needle.removeFirst() }
        if needle.isEmpty { return sorted }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return sorted.filter {
            $0.displayName.range(of: needle, options: options) != nil
                || $0.username.range(of: needle, options: options) != nil
        }
    }
}
