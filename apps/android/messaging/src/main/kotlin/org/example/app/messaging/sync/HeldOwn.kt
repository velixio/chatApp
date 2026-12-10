package org.example.app.messaging.sync

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import org.example.app.contracts.GroupId
import org.example.app.contracts.Incoming
import org.example.app.messaging.ports.Repository

/**
 * An application message the engine has already decrypted (the call path does that for a message that is not a call
 * signal) from a leaf of my own account that is not on my stored list of devices. It cannot be left for the inbox to
 * decrypt again, so it is kept here, decrypted, until the inbox has read the device list: then it is applied (the device
 * is listed: a newly linked device) or dropped (it is not: a fake one). Written in `kv` under `heldOwn.<payload hash>`.
 */
object HeldOwn {
    private const val PREFIX = "heldOwn."

    class Held(val key: String, val incoming: Incoming.Application)

    fun save(repo: Repository, hash: ByteArray, incoming: Incoming.Application) {
        val out = ByteArrayOutputStream()
        DataOutputStream(out).use { d ->
            d.writeUTF(incoming.sender)
            d.writeInt(incoming.group.raw.size); d.write(incoming.group.raw)
            d.writeLong(incoming.epoch)
            d.writeInt(incoming.plaintext.size); d.write(incoming.plaintext)
        }
        repo.set(PREFIX + hash.joinToString("") { "%02x".format(it) }, out.toByteArray())
    }

    fun all(repo: Repository): List<Held> = repo.entries(PREFIX).filterValues { it.isNotEmpty() }.mapNotNull { (key, value) ->
        try {
            DataInputStream(ByteArrayInputStream(value)).use { d ->
                val sender = d.readUTF()
                val group = ByteArray(d.readInt()).also { d.readFully(it) }
                val epoch = d.readLong()
                val plaintext = ByteArray(d.readInt()).also { d.readFully(it) }
                Held(key, Incoming.Application(GroupId(group), sender, plaintext, epoch))
            }
        } catch (_: java.io.IOException) {
            repo.set(key, ByteArray(0))
            null
        }
    }

    fun clear(repo: Repository, held: Held) = repo.set(held.key, ByteArray(0))
}
