package org.example.app.messaging.media

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put
import org.example.app.core.profile.FullPhotoRef
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.ports.Repository

/**
 * Where each profile version's full-size photo is on the server, kept in the key-value store: the own one under
 * `profile.full` (a `full` object), a contact's under `profile.full:<account>` (`{"ver":n,"full":{...}}`, tied to the
 * version it came with). An empty value is none.
 */
object FullPhotoStore {
    const val OWN = "profile.full"
    const val CONTACT_PREFIX = "profile.full:"

    fun own(repo: Repository): FullPhotoRef? = parse(repo.get(OWN))

    fun setOwn(repo: Repository, ref: FullPhotoRef?) {
        repo.set(OWN, ref?.let { ContentCodec.fullJson(it).toString().encodeToByteArray() } ?: ByteArray(0))
    }

    /** The version a contact's pointer belongs to and the pointer, or null. */
    fun contact(repo: Repository, account: String): Pair<Int, FullPhotoRef>? {
        val o = obj(repo.get(CONTACT_PREFIX + account)) ?: return null
        val ver = (o["ver"] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull?.takeIf { it >= 1 } ?: return null
        val ref = ContentCodec.fullRef(o["full"]) ?: return null
        return ver to ref
    }

    /** Remembers the full-size copy of profile version [ver]; null clears it (that version has none). */
    fun setContact(repo: Repository, account: String, ver: Int, ref: FullPhotoRef?) {
        val value = ref?.let {
            buildJsonObject { put("ver", ver); put("full", ContentCodec.fullJson(it)) }.toString().encodeToByteArray()
        } ?: ByteArray(0)
        repo.set(CONTACT_PREFIX + account, value)
    }

    private fun obj(bytes: ByteArray?): JsonObject? {
        if (bytes == null || bytes.isEmpty()) return null
        return try { Json.parseToJsonElement(bytes.decodeToString()) as? JsonObject } catch (_: Exception) { null }
    }

    private fun parse(bytes: ByteArray?): FullPhotoRef? = ContentCodec.fullRef(obj(bytes))
}
