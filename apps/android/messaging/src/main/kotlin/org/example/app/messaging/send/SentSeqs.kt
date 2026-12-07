package org.example.app.messaging.send

import org.example.app.messaging.ports.Repository

/**
 * Which of my messages the server numbered `seq` in a conversation (the answer of the post call). The server's
 * `delivered` event names a message this way, so it is kept per sent message. Stored in the key-value table; a post that
 * is repeated gives the same `seq` and writes the same value.
 */
object SentSeqs {
    private fun key(conversationId: String, seq: Long) = "sent.seq.$conversationId.$seq"

    /** Keeps the number for a message that has a row (a control message, such as a receipt, has none and gets no tick). */
    fun record(repo: Repository, conversationId: String, seq: Long, messageId: String) {
        if (repo.message(messageId) == null) return
        repo.set(key(conversationId, seq), messageId.encodeToByteArray())
        repo.set(convKey(messageId), conversationId.encodeToByteArray())
    }

    private fun convKey(messageId: String) = "sent.conv.$messageId"

    /** The conversation a sent message was posted in, once the post was answered. */
    fun conversationOf(repo: Repository, messageId: String): String? = repo.get(convKey(messageId))?.decodeToString()

    fun messageId(repo: Repository, conversationId: String, seq: Long): String? =
        repo.get(key(conversationId, seq))?.decodeToString()
}
