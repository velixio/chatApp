import Foundation

/// The one parser for an MLS credential identity, `"<accountID>/<deviceID>"`.
///
/// The engine accepts any 1 to 255 bytes as an identity and the members choose their own, so nothing here may be
/// lenient: a lenient split (one that drops empty parts, or keeps a second `/` in the device) lets a member whose
/// identity reads as someone else's account pass for them. Every place that needs the account or the device of an
/// identity uses this, and an identity that does not parse is never treated as any account.
///
/// Rule: exactly one `/`, with a non-empty part on each side; each part is 1 to 128 bytes of ASCII letters, digits,
/// `-` or `_`. Real account and device IDs are UUIDs (which fit); the rule is not narrowed to the UUID shape because
/// the test server's IDs ("acc-ana", "dev-1") are not UUIDs.
public enum MLSIdentity {
    public static let maxPartBytes = 128

    public static func parse(_ identity: String) -> (account: String, device: String)? {
        let bytes = Array(identity.utf8)
        guard let slash = bytes.firstIndex(of: 0x2F), bytes.lastIndex(of: 0x2F) == slash else { return nil }
        let account = bytes[..<slash], device = bytes[(slash + 1)...]
        guard isValidPart(account), isValidPart(device) else { return nil }
        return (String(decoding: account, as: UTF8.self), String(decoding: device, as: UTF8.self))
    }

    public static func account(of identity: String) -> String? { parse(identity)?.account }
    public static func device(of identity: String) -> String? { parse(identity)?.device }
    public static func isValid(_ identity: String) -> Bool { parse(identity) != nil }

    private static func isValidPart(_ part: ArraySlice<UInt8>) -> Bool {
        guard !part.isEmpty, part.count <= maxPartBytes else { return false }
        return part.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F || byte == 0x2D
        }
    }
}
