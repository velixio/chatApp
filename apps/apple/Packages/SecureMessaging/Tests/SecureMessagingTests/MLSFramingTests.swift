import Foundation
import Testing
import SecureMessagingCore
#if canImport(MLSFFIBindings)
import SecureMessaging
#endif

@Suite struct MLSFramingTests {
    private let group: [UInt8] = Array(repeating: 0xAB, count: 32)
    private let epoch7: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 7]

    private func vector(_ bytes: [UInt8]) -> [UInt8] { [UInt8(bytes.count)] + bytes }
    private func cat(_ parts: [[UInt8]]) -> Data { Data(parts.flatMap { $0 }) }

    private func publicMessage(sender: [UInt8], authenticated: [UInt8] = [], content: UInt8) -> Data {
        cat([[0, 1, 0, 1], vector(group), epoch7, sender, vector(authenticated), [content, 0xFF, 0xFF]])
    }

    @Test func aPublicMessageCommitIsRead() {
        // version 1, wire format 1, group id, epoch 7, sender member leaf 2, empty authenticated data, content type 3.
        let framing = MLSFraming.read(publicMessage(sender: [1, 0, 0, 0, 2], content: 3))
        #expect(framing == MLSFraming(wireFormat: .publicMessage, group: Data(group), epoch: 7, contentType: 3, memberLeaf: 2))
        #expect(framing?.isCommit == true)
    }

    @Test func otherPublicSendersAndAPublicProposalAreRead() {
        let external = MLSFraming.read(publicMessage(sender: [2, 0, 0, 0, 1], authenticated: [9], content: 2))
        #expect(external?.memberLeaf == nil && external?.contentType == 2 && external?.isCommit == false)
        #expect(MLSFraming.read(publicMessage(sender: [4], content: 3))?.isCommit == true)
    }

    @Test func aPrivateMessageIsRead() {
        let bytes = cat([[0, 1, 0, 2], vector(group), epoch7, [1, 0xAA, 0xBB]])
        #expect(MLSFraming.read(bytes) == MLSFraming(wireFormat: .privateMessage, group: Data(group), epoch: 7, contentType: 1, memberLeaf: nil))
        // A group ID with a two-byte length prefix.
        let long = [UInt8](repeating: 1, count: 100)
        let wide = cat([[0, 1, 0, 2, 0x40, 100], long, epoch7, [1]])
        #expect(MLSFraming.read(wide)?.group == Data(long))
    }

    @Test func anythingElseIsUnreadable() {
        let good = publicMessage(sender: [1, 0, 0, 0, 2], content: 3)
        #expect(MLSFraming.read(good) != nil)
        #expect(MLSFraming.read(Data()) == nil)
        #expect(MLSFraming.read(good.prefix(10)) == nil)
        let noContent = cat([[0, 1, 0, 1], vector(group), epoch7, [1, 0, 0, 0, 2], vector([])])
        #expect(MLSFraming.read(noContent) == nil)
        #expect(MLSFraming.read(cat([[0, 2], [UInt8](good.dropFirst(2))])) == nil)       // version 2
        #expect(MLSFraming.read(cat([[0, 1, 0, 3], [UInt8](good.dropFirst(4))])) == nil)  // a Welcome
        #expect(MLSFraming.read(cat([[0, 1, 0, 1], vector([]), epoch7, [3]])) == nil)     // empty group ID
        #expect(MLSFraming.read(Data([0, 1, 0, 1, 0xC0, 1, 2, 3])) == nil)               // bad length prefix
        #expect(MLSFraming.read(cat([[0, 1, 0, 1, 0x3F], [UInt8](repeating: 0, count: 5)])) == nil)   // length past the end
        #expect(MLSFraming.read(cat([[0, 1, 0, 2], vector(group), epoch7, [9]])) == nil)  // content type 9
    }

    #if canImport(MLSFFIBindings)
    /// Real engine bytes (runs where the Rust bindings are built, i.e. Mac CI): a commit is a PublicMessage naming the
    /// group, the epoch it was made in and its sender's leaf; an application message is a PrivateMessage.
    @Test func realEngineCommitsAndMessagesAreRead() async throws {
        func live(_ identity: String) throws -> LiveMLSEngine {
            try LiveMLSEngine(identity: identity, storage: FileManager.default.temporaryDirectory
                .appendingPathComponent("mls-framing-\(UUID().uuidString)"), keys: InMemorySigningKeyStore())
        }
        let a = try live("acct-a/dev-1"), b = try live("acct-b/dev-1"), c = try live("acct-c/dev-1")
        let g = try await a.createGroup()
        let add = try await a.add(keyPackages: try await b.makeKeyPackages(count: 1), to: g)
        let first = try #require(MLSFraming.read(add.commit))
        #expect(first.group == g.raw && first.epoch == 0 && first.isCommit && first.wireFormat == .publicMessage)
        try await a.commitAccepted(g)
        _ = try await b.process(try #require(add.welcome))
        let add2 = try await a.add(keyPackages: try await c.makeKeyPackages(count: 1), to: g)
        let second = try #require(MLSFraming.read(add2.commit))
        #expect(second.group == g.raw && second.epoch == 1 && second.isCommit && second.memberLeaf == 0)
        let (ciphertext, epoch) = try await a.encrypt(Data("hi".utf8), in: g)
        let message = try #require(MLSFraming.read(ciphertext))
        #expect(message.wireFormat == .privateMessage && message.group == g.raw && message.epoch == epoch && message.contentType == 1)
    }
    #endif
}
