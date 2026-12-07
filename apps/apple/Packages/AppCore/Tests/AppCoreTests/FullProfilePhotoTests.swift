import Foundation
import Testing
@testable import AppCore

@Suite struct FullPhotoRefTests {
    static let good = FullPhotoRef(id: "abc_DEF-1", key: Data(repeating: 7, count: 32),
                                   sha256: String(repeating: "ab", count: 32), size: 1_500_000, w: 1600, h: 1200)

    @Test func goodRefIsValid() { #expect(Self.good.isValid) }

    @Test func badFieldsAreInvalid() {
        var r = Self.good; r.id = "../x"; #expect(!r.isValid)
        r = Self.good; r.id = ""; #expect(!r.isValid)
        r = Self.good; r.key = Data(count: 16); #expect(!r.isValid)
        r = Self.good; r.sha256 = "AB"; #expect(!r.isValid)
        r = Self.good; r.sha256 = String(repeating: "AB", count: 32); #expect(!r.isValid)
        r = Self.good; r.size = 0; #expect(!r.isValid)
        r = Self.good; r.size = FullPhotoRef.maxCipherBytes + 1; #expect(!r.isValid)
        r = Self.good; r.w = 0; #expect(!r.isValid)
        r = Self.good; r.h = 5000; #expect(!r.isValid)
    }

    @Test func digestIsTheHexBytes() {
        #expect(Self.good.digest == Data(repeating: 0xAB, count: 32))
        #expect(FullPhotoRef.hex(Data([0x00, 0xff, 0x0a])) == "00ff0a")
    }
}

@Suite struct FullPhotoSizingTests {
    @Test func startsAt1600And85() {
        #expect(FullPhotoSizing.first == .init(side: 1600, quality: 0.85))
    }

    @Test func acceptsWithinTwoMegabytes() {
        #expect(FullPhotoSizing.decision(after: FullPhotoSizing.first, bytes: 1_000_000) == .accept)
        #expect(FullPhotoSizing.decision(after: FullPhotoSizing.first, bytes: 0) == .giveUp)
    }

    @Test func qualityGoesDownThenSizeThenGivesUp() {
        var attempt = FullPhotoSizing.first
        var seen = [attempt]
        for _ in 0..<40 {
            guard case .retry(let next) = FullPhotoSizing.decision(after: attempt, bytes: 3_000_000) else { break }
            attempt = next; seen.append(next)
        }
        #expect(seen[1] == .init(side: 1600, quality: 0.75))
        #expect(seen.contains(.init(side: 1280, quality: 0.75)))
        #expect(seen.last == .init(side: 800, quality: 0.45))
        #expect(FullPhotoSizing.decision(after: seen.last!, bytes: 3_000_000) == .giveUp)
    }

    @Test func fitScalesLongestSideAndNeverUpscales() {
        #expect(FullPhotoSizing.fit(width: 4000, height: 3000, longest: 1600)! == (1600, 1200))
        #expect(FullPhotoSizing.fit(width: 3000, height: 4000, longest: 1600)! == (1200, 1600))
        #expect(FullPhotoSizing.fit(width: 800, height: 600, longest: 1600)! == (800, 600))
        #expect(FullPhotoSizing.fit(width: 0, height: 600, longest: 1600) == nil)
    }
}

@Suite struct FullPhotoCachePlanTests {
    @Test func fileNameAndParse() {
        #expect(FullPhotoCachePlan.fileName(account: "acc-1", ver: 3) == "acc-1-3.jpg")
        #expect(FullPhotoCachePlan.parse("acc-1-3.jpg")! == ("acc-1", 3))
        #expect(FullPhotoCachePlan.fileName(account: "a/b", ver: 1) == nil)
        #expect(FullPhotoCachePlan.fileName(account: "a", ver: 0) == nil)
        #expect(FullPhotoCachePlan.parse("notes.txt") == nil)
        #expect(FullPhotoCachePlan.parse("x-y.jpg") == nil)
    }

    @Test func staleIsOlderVersionsOfThatAccountOnly() {
        let files = ["a-1.jpg", "a-2.jpg", "a-3.jpg", "a-4.jpg", "b-1.jpg", "junk"]
        #expect(Set(FullPhotoCachePlan.stale(existing: files, account: "a", keeping: 3)) == ["a-1.jpg", "a-2.jpg"])
    }

    @Test func evictsLeastRecentlyViewedUntilUnderCap() {
        let t = Date(timeIntervalSince1970: 1000)
        let entries = [
            FullPhotoCachePlan.Entry(name: "new-1.jpg", bytes: 60, lastViewed: t.addingTimeInterval(30)),
            FullPhotoCachePlan.Entry(name: "old-1.jpg", bytes: 60, lastViewed: t),
            FullPhotoCachePlan.Entry(name: "mid-1.jpg", bytes: 60, lastViewed: t.addingTimeInterval(10)),
        ]
        #expect(FullPhotoCachePlan.evictions(entries: entries, cap: 100) == ["old-1.jpg", "mid-1.jpg"])
        #expect(FullPhotoCachePlan.evictions(entries: entries, cap: 180).isEmpty)
        #expect(FullPhotoCachePlan.evictions(entries: entries, cap: 0, keep: "old-1.jpg") == ["mid-1.jpg", "new-1.jpg"])
        #expect(FullPhotoCachePlan.capBytes == 209_715_200)
    }
}

@Suite struct FullPhotoCacheTests {
    private func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("fullcache-\(UUID().uuidString)")
    }

    @Test func storeReadAndDeleteOlderVersion() {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let cache = FullPhotoCache(directory: dir)
        #expect(cache.data(account: "a", ver: 1) == nil)
        #expect(cache.store(Data([1, 2, 3]), account: "a", ver: 1))
        #expect(cache.data(account: "a", ver: 1) == Data([1, 2, 3]))
        #expect(cache.store(Data([9]), account: "a", ver: 2))
        #expect(cache.data(account: "a", ver: 1) == nil)
        #expect(cache.data(account: "a", ver: 2) == Data([9]))
    }

    @Test func overTheCapDropsTheLeastRecentlyViewed() {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let clock = TickClock()
        let cache = FullPhotoCache(directory: dir, capBytes: 25, now: { clock.next() })
        cache.store(Data(count: 10), account: "a", ver: 1)
        cache.store(Data(count: 10), account: "b", ver: 1)
        _ = cache.data(account: "a", ver: 1)            // a is now the most recently viewed
        cache.store(Data(count: 10), account: "c", ver: 1)
        #expect(cache.data(account: "b", ver: 1) == nil)
        #expect(cache.data(account: "a", ver: 1) != nil)
        #expect(cache.data(account: "c", ver: 1) != nil)
    }

    @Test func removeDeletesEveryVersionOfTheAccount() {
        let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let cache = FullPhotoCache(directory: dir)
        cache.store(Data([1]), account: "a", ver: 5)
        cache.store(Data([1]), account: "b", ver: 5)
        cache.remove(account: "a")
        #expect(cache.data(account: "a", ver: 5) == nil)
        #expect(cache.data(account: "b", ver: 5) != nil)
    }
}

private final class FetchCounter: @unchecked Sendable { var n = 0 }

@Suite struct FullPhotoLoaderTests {
    private func dir() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("fullloader-" + UUID().uuidString) }

    @Test func downloadsOnceThenServesFromTheCache() async {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        let counter = FetchCounter()
        let loader = FullPhotoLoader(cache: FullPhotoCache(directory: d), fetch: { _ in counter.n += 1; return Data([5, 6]) })
        let source = FullPhotoSource(account: "a", ver: 2, ref: FullPhotoRefTests.good)
        #expect(loader.cached(source) == nil)
        #expect(await loader.load(source) == Data([5, 6]))
        #expect(loader.cached(source) == Data([5, 6]))
        #expect(await loader.load(source) == Data([5, 6]))
        #expect(counter.n == 1)
    }

    @Test func failureStoresNothing() async {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        let loader = FullPhotoLoader(cache: FullPhotoCache(directory: d), fetch: { _ in nil })
        let source = FullPhotoSource(account: "a", ver: 2, ref: FullPhotoRefTests.good)
        #expect(await loader.load(source) == nil)
        #expect(loader.cached(source) == nil)
    }
}

private final class TickClock: @unchecked Sendable {
    private var t = 1_000_000.0
    func next() -> Date { t += 10; return Date(timeIntervalSince1970: t) }
}

@Suite struct FullPhotoPixelsTests {
    static let ref = FullPhotoRef(id: "abc", key: Data(repeating: 7, count: 32),
                                  sha256: String(repeating: "ab", count: 32), size: 100, w: 5000, h: 5000)

    @Test func garbageIsRejected() { #expect(!FullPhotoPixels.isAcceptable(Data([1, 2, 3]), ref: Self.ref)) }

    @Test func oversizeSideIsRejectedEvenWhenTheProfileSaysSo() {
        // SOF0 header claiming 5000 x 5000 px: over 4,096 whatever the profile message says.
        let sof: [UInt8] = [0xFF, 0xD8, 0xFF, 0xC0, 0, 17, 8, 0x13, 0x88, 0x13, 0x88, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xFF, 0xD9]
        #expect(!FullPhotoPixels.isAcceptable(Data(sof), ref: Self.ref))
    }

    @Test func cacheFolderIsNextToChatMedia() { #expect(FullPhotoCache.folderName == "full-profile") }
}

@Suite struct FullPhotoOneMegabyteTests {
    @Test func capIsOneMegabyteWithExactCipherOverhead() {
        #expect(FullPhotoSizing.maxBytes == 1_000_000)
        #expect(FullPhotoRef.maxCipherBytes == 1_000_256)   // 16 chunks of 65,536 bytes, 16-byte tag each
    }
}
