package org.example.app.messaging.send

import org.example.app.messaging.ports.Repository

/**
 * Delivered receipts the push path owes. The push handler stores a message under `MlsGate` and may not send, so it
 * records `receipt.pending.<messageId>` = chat ID here; [Receipts] sends them after the gate is released and at the
 * start of every drain, and clears each marker only after its send succeeded. Keyed by message ID, so a duplicate
 * collapses. Port of the iPhone `receiptPendingPrefix`.
 */
class PendingReceipts(private val repo: Repository) {
    fun record(messageId: String, chatId: String) = repo.set(PREFIX + messageId, chatId.encodeToByteArray())

    /** The pending message IDs, by chat, in a stable order. */
    fun byChat(): Map<String, List<String>> {
        val out = linkedMapOf<String, MutableList<String>>()
        for ((key, value) in repo.entries(PREFIX).filterValues { it.isNotEmpty() }.toSortedMap()) {
            out.getOrPut(value.decodeToString()) { mutableListOf() } += key.removePrefix(PREFIX)
        }
        return out
    }

    fun clear(messageIds: Collection<String>) {
        for (id in messageIds) if (repo.get(PREFIX + id)?.isNotEmpty() == true) repo.set(PREFIX + id, ByteArray(0))
    }

    companion object {
        const val PREFIX = "receipt.pending."
    }
}
