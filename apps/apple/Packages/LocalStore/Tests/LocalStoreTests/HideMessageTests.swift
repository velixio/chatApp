import Foundation
import Testing
@testable import LocalStore

private func attach(_ repo: Repository, _ id: String, path: String?) throws {
    try repo.upsertAttachment(AttachmentRecord(
        id: "att-\(id)", messageID: id, kind: "photo", key: Data(), digest: Data(), size: 1, cipherSize: 1, state: "local",
        downloaded: 1, localPath: path))
}

@Test func testHideMessageKeepsATombstoneAndReturnsMediaPaths() throws {
    let (_, repo) = try makeRepo()
    try repo.upsertChat(chat())
    _ = try repo.insertMessage(message("m1", at: 1, folded: "hello"))
    _ = try repo.insertMessage(message("m2", at: 2, folded: "world"))
    try attach(repo, "m2", path: "/media/a.jpg")
    try repo.setReaction(messageID: "m2", accountID: "x", emoji: "👍")

    #expect(try repo.hideMessage(id: "m2", chatID: "other", me: "me") == nil)
    #expect(try repo.hideMessage(id: "m2", chatID: "c1", me: "me") == ["/media/a.jpg"])
    #expect(try repo.hideMessage(id: "m2", chatID: "c1", me: "me") == nil, "already hidden")

    #expect(try repo.messages(chatID: "c1", before: nil, limit: 10).map(\.id) == ["m1"])
    #expect(try repo.attachmentMessages(chatID: "c1", before: nil, limit: 10).isEmpty)
    #expect(try repo.search("world", limit: 10).isEmpty)
    #expect(try repo.attachment(messageID: "m2") == nil)
    #expect(try repo.reactions(messageID: "m2").isEmpty)

    // The same message delivered again, and a later edit, change nothing.
    #expect(try repo.insertMessage(message("m2", at: 2, folded: "world")) == false)
    #expect(try repo.applyEdit(id: "m2", sender: "me", envelope: Data("x".utf8), folded: "x", at: t(5)) == false)
    #expect(try repo.message(id: "m2")?.deleted == true)
}

@Test func testHideMessageLowersUnreadForSomeoneElsesUnreadMessage() throws {
    let (_, repo) = try makeRepo()
    try repo.upsertChat(ChatRecord(id: "c1", isRequest: false, unread: 2, muted: false, lastActivity: t(1)))
    var m = message("m1", status: "delivered")
    m.senderAccount = "other"
    _ = try repo.insertMessage(m)
    _ = try repo.hideMessage(id: "m1", chatID: "c1", me: "me")
    #expect(try repo.chat(id: "c1")?.unread == 1)
}

@Test func testDeleteForEveryoneReturnsPathsAndDropsReactions() throws {
    let (_, repo) = try makeRepo()
    try repo.upsertChat(chat())
    _ = try repo.insertMessage(message("m1"))
    try attach(repo, "m1", path: "/media/b.jpg")
    try repo.setReaction(messageID: "m1", accountID: "x", emoji: "👍")
    #expect(try repo.deleteForEveryone(id: "m1", sender: "other") == nil)
    #expect(try repo.deleteForEveryone(id: "m1", sender: "me") == ["/media/b.jpg"])
    #expect(try repo.attachment(messageID: "m1") == nil)
    #expect(try repo.reactions(messageID: "m1").isEmpty)
    #expect(try repo.message(id: "m1")?.deleted == true)
}
