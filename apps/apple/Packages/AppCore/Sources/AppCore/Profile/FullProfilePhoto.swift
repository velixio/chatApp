import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

/// Where to fetch, and how to open, the full-size copy of a profile photo (the optional `full` field of the profile
/// message). The server only holds the ciphertext; the key travels inside the end-to-end encrypted message.
/// `{"id", "key" (base64, 32 bytes), "sha256" (hex of the ciphertext), "size" (ciphertext bytes), "w", "h"}`.
public struct FullPhotoRef: Codable, Sendable, Equatable {
    public var id: String
    public var key: Data
    public var sha256: String
    public var size: Int
    public var w: Int
    public var h: Int

    public init(id: String, key: Data, sha256: String, size: Int, w: Int, h: Int) {
        self.id = id; self.key = key; self.sha256 = sha256; self.size = size; self.w = w; self.h = h
    }

    /// Ciphertext limit: the photo's 1,000,000 bytes plus a 16-byte tag per 65,536-byte chunk (1,000,256).
    public static let maxCipherBytes = FullPhotoSizing.maxBytes + 16 * ((FullPhotoSizing.maxBytes + 65_535) / 65_536)
    public static let maxSide = 4_096

    /// An ID that is safe as a path part (1 to 128 letters, digits, `_` or `-`), a 32-byte key, a 64-digit lower-case
    /// hex digest, a positive size within the limit and a picture size from 1 up to `maxSide`.
    public var isValid: Bool {
        guard !id.isEmpty, id.utf8.count <= 128,
              id.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D }),
              key.count == 32,
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }),
              (1...Self.maxCipherBytes).contains(size),
              (1...Self.maxSide).contains(w), (1...Self.maxSide).contains(h) else { return false }
        return true
    }

    /// The digest as bytes, for the cipher's check.
    public var digest: Data? {
        guard sha256.utf8.count == 64 else { return nil }
        var out = Data()
        var index = sha256.startIndex
        while index < sha256.endIndex {
            let next = sha256.index(index, offsetBy: 2)
            guard let byte = UInt8(sha256[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    public static func hex(_ digest: Data) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}

/// How the full-size copy of the own photo is made: longest side 1,600 px, JPEG quality 0.85, at most 1,000,000 bytes.
/// Quality goes down first (steps of 0.1 to 0.45), then the picture gets smaller and starts again at a middle quality.
public enum FullPhotoSizing {
    public static let maxBytes = 1_000_000
    public static let first = ProfilePhotoSizing.Attempt(side: 1_600, quality: 0.85)
    static let qualitySteps: [Double] = [0.85, 0.75, 0.65, 0.55, 0.45]
    static let sides: [Int] = [1_600, 1_280, 1_024, 800]

    /// The pixel size of a picture scaled so its longest side is `longest`; never larger than the original.
    public static func fit(width: Int, height: Int, longest: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0, longest > 0 else { return nil }
        let big = max(width, height)
        if big <= longest { return (width, height) }
        let scale = Double(longest) / Double(big)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    public static func decision(after attempt: ProfilePhotoSizing.Attempt, bytes: Int) -> ProfilePhotoSizing.Decision {
        guard bytes > 0 else { return .giveUp }
        if bytes <= maxBytes { return .accept }
        if let lower = qualitySteps.first(where: { $0 < attempt.quality - 0.0001 }) {
            return .retry(.init(side: attempt.side, quality: lower))
        }
        if let smaller = sides.first(where: { $0 < attempt.side }) {
            return .retry(.init(side: smaller, quality: 0.75))
        }
        return .giveUp
    }
}

/// The decisions of the full-photo cache: file names (`<account id>-<profile version>.jpg`), which older files to
/// delete when a newer version arrives, and which to drop when the cache is over its cap (least recently viewed first).
public enum FullPhotoCachePlan {
    public static let capBytes = 200 * 1_024 * 1_024

    public struct Entry: Equatable, Sendable {
        public var name: String
        public var bytes: Int
        public var lastViewed: Date
        public init(name: String, bytes: Int, lastViewed: Date) { self.name = name; self.bytes = bytes; self.lastViewed = lastViewed }
    }

    /// `nil` when the account ID is not safe in a file name (letters, digits, `_`, `-`) or the version is below 1.
    public static func fileName(account: String, ver: Int) -> String? {
        guard ver >= 1, !account.isEmpty, account.utf8.count <= 128,
              account.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D })
        else { return nil }
        return "\(account)-\(ver).jpg"
    }

    public static func parse(_ name: String) -> (account: String, ver: Int)? {
        guard name.hasSuffix(".jpg") else { return nil }
        let stem = name.dropLast(4)
        guard let dash = stem.lastIndex(of: "-"), let ver = Int(stem[stem.index(after: dash)...]),
              fileName(account: String(stem[..<dash]), ver: ver) == name else { return nil }
        return (String(stem[..<dash]), ver)
    }

    /// The files of `account` with a version below `ver`.
    public static func stale(existing: [String], account: String, keeping ver: Int) -> [String] {
        existing.filter { name in
            guard let parsed = parse(name) else { return false }
            return parsed.account == account && parsed.ver < ver
        }
    }

    /// The files to drop so the rest fit in `cap`: least recently viewed first, the file named `keep` never.
    public static func evictions(entries: [Entry], cap: Int = capBytes, keep: String? = nil) -> [String] {
        var total = entries.reduce(0) { $0 + $1.bytes }
        var dropped: [String] = []
        for entry in entries.sorted(by: { ($0.lastViewed, $0.name) < ($1.lastViewed, $1.name) }) {
            if total <= cap { break }
            if entry.name == keep { continue }
            dropped.append(entry.name)
            total -= entry.bytes
        }
        return dropped
    }
}

/// The full-photo cache on disk (`media/full-profile/` in the app-group container, so a sign-out wipe of `media/` clears it). "Viewed" is the file's modification time,
/// refreshed on every read.
public final class FullPhotoCache: @unchecked Sendable {
    public static let folderName = "full-profile"
    private let directory: URL
    private let now: @Sendable () -> Date
    private let capBytes: Int
    private let lock = NSLock()

    public init(directory: URL, capBytes: Int = FullPhotoCachePlan.capBytes, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.capBytes = capBytes
        self.now = now
    }

    /// Complete file protection on iOS: the photo is readable only while the device is unlocked.
    static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtection]
        #else
        [.atomic]
        #endif
    }

    /// Keeps the folder (and so its files) out of backups, like the rest of the decrypted media.
    static func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var u = url
        try? u.setResourceValues(values)
    }

    public func data(account: String, ver: Int) -> Data? {
        guard let name = FullPhotoCachePlan.fileName(account: account, ver: ver) else { return nil }
        lock.lock(); defer { lock.unlock() }
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
        return data
    }

    /// Writes the photo, deletes this account's older versions, then drops the least recently viewed files over the cap.
    @discardableResult
    public func store(_ data: Data, account: String, ver: Int) -> Bool {
        guard let name = FullPhotoCachePlan.fileName(account: account, ver: ver) else { return false }
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name), options: Self.writeOptions)
            Self.excludeFromBackup(directory)
            try fm.setAttributes([.modificationDate: now()], ofItemAtPath: directory.appendingPathComponent(name).path)
        } catch { return false }
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        for old in FullPhotoCachePlan.stale(existing: names, account: account, keeping: ver) {
            try? fm.removeItem(at: directory.appendingPathComponent(old))
        }
        let entries: [FullPhotoCachePlan.Entry] = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).compactMap { file in
            guard FullPhotoCachePlan.parse(file) != nil,
                  let attrs = try? fm.attributesOfItem(atPath: directory.appendingPathComponent(file).path) else { return nil }
            return .init(name: file, bytes: (attrs[.size] as? Int) ?? 0, lastViewed: (attrs[.modificationDate] as? Date) ?? .distantPast)
        }
        for drop in FullPhotoCachePlan.evictions(entries: entries, cap: capBytes, keep: name) {
            try? fm.removeItem(at: directory.appendingPathComponent(drop))
        }
        return true
    }

    /// Removes every cached photo of the account (the photo was removed).
    public func remove(account: String) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where FullPhotoCachePlan.parse(name)?.account == account {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// The full-size copy of one person's current photo: which account, which profile version it belongs to, and where it is.
public struct FullPhotoSource: Sendable, Equatable {
    public var account: String
    public var ver: Int
    public var ref: FullPhotoRef
    public init(account: String, ver: Int, ref: FullPhotoRef) { self.account = account; self.ver = ver; self.ref = ref }
}

/// What the full-screen viewer asks for on a tap: the cached photo at once, otherwise a download that is stored.
public struct FullPhotoLoader: Sendable {
    public let cache: FullPhotoCache
    /// Downloads and verifies the photo; `nil` on any failure.
    public let fetch: @Sendable (FullPhotoRef) async -> Data?

    public init(cache: FullPhotoCache, fetch: @escaping @Sendable (FullPhotoRef) async -> Data?) {
        self.cache = cache
        self.fetch = fetch
    }

    public func cached(_ source: FullPhotoSource) -> Data? { cache.data(account: source.account, ver: source.ver) }

    /// The cached photo, or the downloaded one (stored for next time); `nil` when it could not be loaded.
    public func load(_ source: FullPhotoSource) async -> Data? {
        if let hit = cached(source) { return hit }
        guard let data = await fetch(source.ref) else { return nil }
        cache.store(data, account: source.account, ver: source.ver)
        return data
    }
}

/// The pixel size check made before a full-size photo is decoded (a small file can still expand to a huge bitmap):
/// each side at most 4,096 px and equal to what the profile said.
public enum FullPhotoPixels {
    public static let maxSide = 4_096

    public static func isAcceptable(_ jpeg: Data, ref: FullPhotoRef) -> Bool {
        guard let (w, h) = pixelSize(jpeg) else { return false }
        return w >= 1 && h >= 1 && w <= maxSide && h <= maxSide && w == ref.w && h == ref.h
    }

    static func pixelSize(_ jpeg: Data) -> (Int, Int)? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
        #else
        JPEGFrame.size(of: jpeg).map { ($0.width, $0.height) }
        #endif
    }
}
