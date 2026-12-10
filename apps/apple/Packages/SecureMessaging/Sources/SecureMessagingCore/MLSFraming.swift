import Foundation

/// What an MLSMessage says about itself in the clear (RFC 9420 section 6), read without decrypting or checking anything:
/// the group, the epoch it was made in, and for a PublicMessage its sender and content type. Hostile input: every length is
/// bounds-checked and anything unexpected gives `nil`.
///
///     MLSMessage:     u16 version (1), u16 wire_format, then
///       PublicMessage  (wire_format 1):  FramedContent { opaque group_id<V>, u64 epoch, Sender, opaque authenticated_data<V>,
///                                                       u8 content_type, ... } and the signature
///       PrivateMessage (wire_format 2):  opaque group_id<V>, u64 epoch, u8 content_type, ... (the sender is encrypted)
///     Sender:         u8 sender_type; 1 (member) and 2 (external) are followed by a u32 index, 3 and 4 by nothing
///     content_type:   1 application, 2 proposal, 3 commit
///
/// Our engine sends commits as PublicMessage (it does not turn on handshake encryption), applications as PrivateMessage.
public struct MLSFraming: Equatable, Sendable {
    public enum WireFormat: UInt16, Sendable { case publicMessage = 1, privateMessage = 2 }

    public let wireFormat: WireFormat
    public let group: Data
    /// The epoch the message was made in (a commit leads to the next one).
    public let epoch: UInt64
    /// 1 application, 2 proposal, 3 commit; any other value makes the whole message unreadable (`nil`).
    public let contentType: UInt8
    /// A PublicMessage's sender leaf index when its sender is a member; `nil` otherwise and for a PrivateMessage.
    public let memberLeaf: UInt32?

    public var isCommit: Bool { contentType == 3 }

    public init(wireFormat: WireFormat, group: Data, epoch: UInt64, contentType: UInt8, memberLeaf: UInt32?) {
        self.wireFormat = wireFormat; self.group = group; self.epoch = epoch; self.contentType = contentType; self.memberLeaf = memberLeaf
    }

    public static func read(_ data: Data) -> MLSFraming? {
        let b = [UInt8](data.prefix(4096))
        var p = 0
        func u8() -> UInt8? { guard p < b.count else { return nil }; defer { p += 1 }; return b[p] }
        func u16() -> UInt16? {
            guard p + 2 <= b.count else { return nil }
            defer { p += 2 }
            return UInt16(b[p]) << 8 | UInt16(b[p + 1])
        }
        func u32() -> UInt32? {
            guard p + 4 <= b.count else { return nil }
            defer { p += 4 }
            return b[p..<p + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        func u64() -> UInt64? {
            guard p + 8 <= b.count else { return nil }
            defer { p += 8 }
            return b[p..<p + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        /// An opaque vector with the MLS variable-length prefix.
        func vector() -> [UInt8]? {
            guard let first = u8() else { return nil }
            let width: Int
            switch first >> 6 {
            case 0: width = 1
            case 1: width = 2
            case 2: width = 4
            default: return nil
            }
            var length = Int(first & 0x3F)
            for _ in 1..<width { guard let next = u8() else { return nil }; length = length << 8 | Int(next) }
            guard length <= b.count - p else { return nil }
            defer { p += length }
            return Array(b[p..<p + length])
        }

        guard u16() == 1, let wire = u16().flatMap(WireFormat.init(rawValue:)) else { return nil }
        guard let group = vector(), !group.isEmpty, let epoch = u64() else { return nil }
        var leaf: UInt32?
        switch wire {
        case .publicMessage:
            guard let senderType = u8() else { return nil }
            switch senderType {
            case 1: guard let index = u32() else { return nil }; leaf = index
            case 2: guard u32() != nil else { return nil }
            case 3, 4: break
            default: return nil
            }
            guard vector() != nil else { return nil }   // authenticated_data
        case .privateMessage:
            break
        }
        guard let content = u8(), (1...3).contains(content) else { return nil }
        return MLSFraming(wireFormat: wire, group: Data(group), epoch: epoch, contentType: content, memberLeaf: leaf)
    }
}
