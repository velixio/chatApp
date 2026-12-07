package org.example.app.messaging.content

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import org.example.app.contracts.CallSignalPayload
import org.example.app.core.chats.LinkPreviewParse
import org.example.app.core.chats.ImageHeader
import org.example.app.core.chats.PollOption
import org.example.app.core.chats.PollRules
import org.example.app.core.chats.LinkPreviewRule
import org.example.app.core.groups.GroupNameRule
import org.example.app.core.people.Expiry
import org.example.app.core.people.TimerChoice
import org.example.app.core.profile.DisplayNameRule
import org.example.app.core.profile.FullPhotoRef
import java.util.Base64

/** Message payload: versioned JSON with short keys, carried as the MLS application-message plaintext. */
sealed interface ContentEnvelope {
    val v: Int
    val id: String
    val at: Long

    /** [ttl] (seconds, 1...31,622,400) makes the message disappear at `at + ttl`. [lp] is the sender's link preview. */
    data class Text(
        override val id: String, override val at: Long, val t: String, val r: String? = null, override val v: Int = 1,
        val ttl: Int? = null, val lp: LinkPreview? = null,
    ) : ContentEnvelope {
        /** The same message with new text: it keeps its `ttl`, and its link preview while the link is still in the text. */
        fun edited(newText: String): Text = copy(t = newText, lp = lp?.takeIf { newText.contains(it.url) })
    }
    /** [c] is the caption. */
    class Photo(
        override val id: String, override val at: Long, val a: Att, val w: Int, val h: Int,
        val th: ByteArray? = null, val r: String? = null, override val v: Int = 1,
        val ttl: Int? = null, val c: String? = null,
    ) : ContentEnvelope {
        override fun equals(other: Any?) = other is Photo && id == other.id && at == other.at && a == other.a &&
            w == other.w && h == other.h && (th contentEquals other.th) && r == other.r && v == other.v &&
            ttl == other.ttl && c == other.c
        override fun hashCode() = id.hashCode() + at.hashCode() + a.hashCode()
    }
    /** [dur] is seconds. The audio is Ogg Opus (`audio/ogg; codecs=opus`); the envelope carries no mime for it. */
    data class Voice(override val id: String, override val at: Long, val a: Att, val dur: Double, val r: String? = null, override val v: Int = 1, val ttl: Int? = null) : ContentEnvelope
    data class File(override val id: String, override val at: Long, val a: Att, val name: String, val mime: String, val r: String? = null, override val v: Int = 1, val ttl: Int? = null, val c: String? = null) : ContentEnvelope
    data class Edit(override val id: String, override val at: Long, val target: String, val t: String, override val v: Int = 1) : ContentEnvelope
    data class Delete(override val id: String, override val at: Long, val target: String, override val v: Int = 1) : ContentEnvelope
    data class React(override val id: String, override val at: Long, val target: String, val e: String, override val v: Int = 1) : ContentEnvelope
    /** A poll. Limits are [PollRules]'s; an envelope outside them decodes as [Unknown]. */
    data class Poll(
        override val id: String, override val at: Long, val question: String, val options: List<PollOption>, val multi: Boolean, override val v: Int = 1,
    ) : ContentEnvelope
    /** A sender's vote on poll [pollId]; it replaces their earlier one, and an empty [optionIds] takes it back. */
    data class PollVote(override val id: String, override val at: Long, val pollId: String, val optionIds: List<String>, override val v: Int = 1) : ContentEnvelope
    data class Receipt(override val id: String, override val at: Long, val s: ReceiptKind, val ids: List<String>, override val v: Int = 1) : ContentEnvelope
    data class CallSig(override val id: String, override val at: Long, val p: CallSignalPayload, override val v: Int = 1) : ContentEnvelope
    data class Mode(override val id: String, override val at: Long, val m: String, override val v: Int = 1) : ContentEnvelope

    /** Ephemeral: sent only through the `conv.ephemeral` frame. Never stored, never notifies. */
    data class Typing(override val id: String, override val at: Long, val on: Boolean, override val v: Int = 1) : ContentEnvelope
    /** Ephemeral. [state] is `online` or `away`. */
    data class Presence(override val id: String, override val at: Long, val state: String, override val v: Int = 1) : ContentEnvelope
    /** The chat's disappearing-message timer, one of the [TimerChoice] values (0 = off). Stored as a system line. */
    data class Timer(override val id: String, override val at: Long, val seconds: Int, override val v: Int = 1) : ContentEnvelope
    /** A contact's name and photo. Never stored as a message. */
    class Profile(
        override val id: String, override val at: Long, val name: String, val photo: ByteArray?, val ver: Int, override val v: Int = 1,
        /** The full-size copy of [photo]; only with a photo. Null when absent or invalid (old apps send none). */
        val full: FullPhotoRef? = null,
    ) : ContentEnvelope {
        override fun equals(other: Any?) = other is Profile && id == other.id && at == other.at && name == other.name &&
            (photo contentEquals other.photo) && ver == other.ver && v == other.v && full == other.full
        override fun hashCode() = id.hashCode() + ver
    }

    /** A group's name and photo, sent by an owner or admin. [ver] only ever rises; a lower or equal one is ignored. Never stored as a message. */
    class Group(
        override val id: String, override val at: Long, val name: String, val photo: ByteArray?, val ver: Int, override val v: Int = 1,
    ) : ContentEnvelope {
        override fun equals(other: Any?) = other is Group && id == other.id && at == other.at && name == other.name &&
            (photo contentEquals other.photo) && ver == other.ver && v == other.v
        override fun hashCode() = id.hashCode() + ver
    }

    /** A newer version, an unknown kind or a malformed message. [kind] is `"invalid"` when not even the header reads. [raw] is the original JSON text. */
    data class Unknown(override val id: String, override val at: Long, val kind: String, val raw: String, override val v: Int = 1) : ContentEnvelope
}

/** A link preview made by the sender's app. Receivers show it and never fetch. */
class LinkPreview(val url: String, val title: String, val desc: String? = null, val img: ByteArray? = null) {
    override fun equals(other: Any?) = other is LinkPreview && url == other.url && title == other.title && desc == other.desc &&
        (img contentEquals other.img)
    override fun hashCode() = url.hashCode()
}

enum class ReceiptKind(val wire: String) { Delivered("delivered"), Read("read") }

object ContentCodec {
    /** Loose backstop on a whole envelope (UTF-8 bytes), both ways. The real text limit is [TextLimit], applied at compose time. */
    const val MAX_ENVELOPE_BYTES = 64 * 1024
    private val json = Json { ignoreUnknownKeys = true }
    private val knownKinds = setOf("text", "photo", "voice", "file", "edit", "delete", "react", "poll", "pollVote", "receipt", "callsig", "mode", "typing", "presence", "timer", "profile", "group")
    private val invalidKinds = setOf("mode", "receipt", "typing", "presence", "timer", "profile", "group")

    /** Sorted keys, no whitespace, like the Swift encoder. Throws [IllegalArgumentException] only over the 64 KiB backstop. [ContentEnvelope.Unknown] is re-emitted verbatim. */
    fun encode(env: ContentEnvelope): ByteArray {
        val bytes = encodeUnchecked(env)
        require(bytes.size <= MAX_ENVELOPE_BYTES) { "envelope larger than $MAX_ENVELOPE_BYTES bytes" }
        return bytes
    }

    private fun encodeUnchecked(env: ContentEnvelope): ByteArray {
        if (env is ContentEnvelope.Unknown) return env.raw.encodeToByteArray()
        val obj = when (env) {
            is ContentEnvelope.Text -> { head(env, "text") {
                put("t", env.t); env.r?.let { put("r", it) }; env.ttl?.let { put("ttl", it) }; env.lp?.let { put("lp", lpJson(it)) }
            } }
            is ContentEnvelope.Photo -> head(env, "photo") {
                put("a", attJson(env.a)); put("w", env.w); put("h", env.h)
                env.th?.let { put("th", b64(it)) }; env.r?.let { put("r", it) }
                env.ttl?.let { put("ttl", it) }; env.c?.let { put("c", it) }
            }
            is ContentEnvelope.Voice -> head(env, "voice") { put("a", attJson(env.a)); put("dur", number(env.dur)); env.r?.let { put("r", it) }; env.ttl?.let { put("ttl", it) } }
            is ContentEnvelope.File -> head(env, "file") {
                put("a", attJson(env.a)); put("name", env.name); put("mime", env.mime); env.r?.let { put("r", it) }
                env.ttl?.let { put("ttl", it) }; env.c?.let { put("c", it) }
            }
            is ContentEnvelope.Edit -> { head(env, "edit") { put("target", env.target); put("t", env.t) } }
            is ContentEnvelope.Delete -> head(env, "delete") { put("target", env.target) }
            is ContentEnvelope.React -> head(env, "react") { put("target", env.target); put("e", env.e) }
            is ContentEnvelope.Poll -> head(env, "poll") {
                put("question", env.question); put("multi", env.multi)
                put("options", JsonArray(env.options.map { o -> buildJsonObject { put("id", o.id); put("text", o.text) } }))
            }
            is ContentEnvelope.PollVote -> head(env, "pollVote") {
                put("pollID", env.pollId); put("optionIDs", JsonArray(env.optionIds.map { JsonPrimitive(it) }))
            }
            is ContentEnvelope.Receipt -> head(env, "receipt") {
                put("s", env.s.wire); put("ids", JsonArray(env.ids.map { JsonPrimitive(it) }))
            }
            is ContentEnvelope.CallSig -> head(env, "callsig") {
                put("p", json.encodeToJsonElement(CallSignalPayload.serializer(), env.p))
            }
            is ContentEnvelope.Mode -> head(env, "mode") { put("m", env.m) }
            is ContentEnvelope.Typing -> head(env, "typing") { put("on", env.on) }
            is ContentEnvelope.Presence -> head(env, "presence") { put("state", env.state) }
            is ContentEnvelope.Timer -> head(env, "timer") { put("seconds", env.seconds) }
            is ContentEnvelope.Profile -> head(env, "profile") {
                put("name", env.name); env.photo?.let { put("photo", b64(it)) }; put("ver", env.ver)
                // The full-size copy goes only with a photo.
                if (env.photo != null) env.full?.let { put("full", fullJson(it)) }
            }
            is ContentEnvelope.Group -> head(env, "group") {
                put("name", env.name); env.photo?.let { put("photo", b64(it)) }; put("ver", env.ver)
            }
            is ContentEnvelope.Unknown -> error("handled above")
        }
        return sorted(obj).toString().encodeToByteArray()
    }

    /** Never throws: bad JSON, a newer version, an unknown kind or a malformed known kind all give [ContentEnvelope.Unknown]. */
    fun decode(data: ByteArray): ContentEnvelope {
        if (data.size > MAX_ENVELOPE_BYTES) return ContentEnvelope.Unknown("", 0, "invalid", "")
        val text = data.decodeToString()
        val obj = try { json.parseToJsonElement(text) as? JsonObject } catch (_: Exception) { null }
        val v = obj?.get("v").int(); val id = obj?.get("id").str(); val at = obj?.get("at").long(); val k = obj?.get("k").str()
        if (obj == null || v == null || id == null || at == null || k == null) return ContentEnvelope.Unknown("", 0, "invalid", text)
        fun unknown(kind: String) = ContentEnvelope.Unknown(id, at, kind, text, v)
        if (v != 1 || k !in knownKinds) return unknown(k)
        return try { body(obj, k, id, at) } catch (_: Exception) { null } ?: unknown(if (k in invalidKinds) k else "invalid")
    }

    private fun body(o: JsonObject, k: String, id: String, at: Long): ContentEnvelope? {
        val r = o["r"].str()
        return when (k) {
            "text" -> o["t"].str()?.let { ContentEnvelope.Text(id, at, it, r, ttl = ttl(o), lp = linkPreview(o["lp"], it)) }
            "photo" -> {
                val a = att(o["a"]); val w = o["w"].int(); val h = o["h"].int()
                if (a == null || w == null || h == null) null
                else ContentEnvelope.Photo(id, at, a, w, h, o["th"].str()?.let { Base64.getDecoder().decode(it) }, r, ttl = ttl(o), c = caption(o))
            }
            "voice" -> { val a = att(o["a"]); val d = o["dur"].dbl(); if (a == null || d == null) null else ContentEnvelope.Voice(id, at, a, d, r, ttl = ttl(o)) }
            "file" -> {
                val a = att(o["a"]); val n = o["name"].str(); val m = o["mime"].str()
                if (a == null || n == null || m == null) null else ContentEnvelope.File(id, at, a, n, m, r, ttl = ttl(o), c = caption(o))
            }
            "edit" -> { val t = o["target"].str(); val x = o["t"].str(); if (t == null || x == null) null else ContentEnvelope.Edit(id, at, t, x) }
            "delete" -> o["target"].str()?.let { ContentEnvelope.Delete(id, at, it) }
            "react" -> { val t = o["target"].str(); val e = o["e"].str(); if (t == null || e == null) null else ContentEnvelope.React(id, at, t, e) }
            "poll" -> poll(o, id, at)
            "pollVote" -> {
                val p = o["pollID"].str()
                val ids = (o["optionIDs"] as? JsonArray)?.map { it.str() ?: return null }
                if (p == null || ids == null) null else ContentEnvelope.PollVote(id, at, p, ids)
            }
            "receipt" -> {
                val s = ReceiptKind.entries.firstOrNull { it.wire == o["s"].str() }
                val ids = (o["ids"] as? JsonArray)?.map { it.str() ?: return null }
                if (s == null || ids == null) null else ContentEnvelope.Receipt(id, at, s, ids)
            }
            "callsig" -> o["p"]?.let { ContentEnvelope.CallSig(id, at, json.decodeFromJsonElement(CallSignalPayload.serializer(), it)) }
            "mode" -> o["m"].str()?.takeIf { it == "e2ee" || it == "server_readable" }?.let { ContentEnvelope.Mode(id, at, it) }
            "typing" -> (o["on"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull?.let { ContentEnvelope.Typing(id, at, it) }
            "presence" -> o["state"].str()?.takeIf { it == "online" || it == "away" }?.let { ContentEnvelope.Presence(id, at, it) }
            "timer" -> o["seconds"].int()?.takeIf { TimerChoice.from(it) != null }?.let { ContentEnvelope.Timer(id, at, it) }
            "profile" -> profile(o, id, at)
            "group" -> group(o, id, at)
            else -> null
        }
    }

    /** Null (so the message shows as unsupported) unless the question and options pass [PollRules]. */
    private fun poll(o: JsonObject, id: String, at: Long): ContentEnvelope? {
        val question = o["question"].str() ?: return null
        val multi = (o["multi"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull ?: return null
        val options = (o["options"] as? JsonArray)?.map { e ->
            val obj = e as? JsonObject ?: return null
            PollOption(obj["id"].str() ?: return null, obj["text"].str() ?: return null)
        } ?: return null
        return if (PollRules.valid(question, options)) ContentEnvelope.Poll(id, at, question, options, multi) else null
    }

    /** `ttl` is an integer of 1...31,622,400; anything else is ignored and the message kept. */
    private fun ttl(o: JsonObject): Int? = o["ttl"].long()?.takeIf { it in 1..Expiry.MAX_TTL_SECONDS }?.toInt()

    /** A caption longer than a text message is cut to the same limit. */
    private fun caption(o: JsonObject): String? = o["c"].str()?.let { TextLimit.truncate(it) }?.takeIf { it.isNotBlank() }

    // Lengths: title and description count code points; a caption uses the same grapheme limit as a text message
    // ([TextLimit], applied by `caption` on receive and refused over it on send).
    private const val PREVIEW_IMAGE_MAX = 8_192
    private const val PREVIEW_IMAGE_SIDE = 1_024
    private const val TITLE_MAX = 200
    private const val DESC_MAX = 300

    /** A profile photo: base64 of bytes that pass the profile-photo rule (JPEG, 4..24,576 bytes, frame header 1..1024 per side). */
    private fun photo(b64: String): ByteArray? {
        val bytes = try { Base64.getDecoder().decode(b64) } catch (_: IllegalArgumentException) { return null }
        return bytes.takeIf { org.example.app.core.people.ProfilePhotoRule.isAcceptable(it) }
    }

    /** A group photo's size limit (the same as a profile photo's). */
    private const val PHOTO_MAX = 24_576

    private fun jpeg(b64: String, max: Int): ByteArray? {
        val bytes = try { Base64.getDecoder().decode(b64) } catch (_: IllegalArgumentException) { return null }
        return bytes.takeIf { it.size in 2..max && it[0] == 0xFF.toByte() && it[1] == 0xD8.toByte() }
    }

    /**
     * A received preview picture: a JPEG of at most 8 KiB. When its header declares a size, that is at most 1,024 x 1,024
     * (read before any decode); one whose size cannot be read is kept as bytes but the screen never decodes it.
     */
    private fun previewJpeg(b64: String): ByteArray? {
        val bytes = jpeg(b64, PREVIEW_IMAGE_MAX) ?: return null
        val info = ImageHeader.read(bytes) ?: return bytes
        return bytes.takeIf { info.format == ImageHeader.Format.Jpeg && info.width <= PREVIEW_IMAGE_SIDE && info.height <= PREVIEW_IMAGE_SIDE }
    }

    /** The whole profile is invalid (null) when the name, photo or version is. */
    private fun profile(o: JsonObject, id: String, at: Long): ContentEnvelope? {
        val name = o["name"].str()?.takeIf { DisplayNameRule.clean(it) == it } ?: return null
        val ver = o["ver"].int()?.takeIf { it >= 1 } ?: return null
        val photoEl = o["photo"]
        val photo = if (photoEl == null || photoEl is JsonNull) null else photo(photoEl.str() ?: return null) ?: return null
        // A malformed or invalid `full`, or one on a profile without a photo, is dropped and the profile kept.
        val full = if (photo == null) null else fullRef(o["full"])
        return ContentEnvelope.Profile(id, at, name, photo, ver, full = full)
    }

    /** `{"id","key" (base64),"sha256" (hex),"size","w","h"}`; null unless it passes [FullPhotoRef.isValid]. */
    internal fun fullRef(e: JsonElement?): FullPhotoRef? {
        val o = e as? JsonObject ?: return null
        return try {
            val key = Base64.getDecoder().decode(o["key"].str() ?: return null)
            FullPhotoRef(
                o["id"].str() ?: return null, key, o["sha256"].str() ?: return null,
                o["size"].int() ?: return null, o["w"].int() ?: return null, o["h"].int() ?: return null,
            ).takeIf { it.isValid }
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    internal fun fullJson(f: FullPhotoRef): JsonElement = buildJsonObject {
        put("id", f.id); put("key", b64(f.key)); put("sha256", f.sha256); put("size", f.size); put("w", f.w); put("h", f.h)
    }

    /**
     * The whole `group` envelope is invalid (null) when the name, photo or version is: the name is 1 to 50 code points
     * under the display-name character rules and must already be clean (as a profile name must); the photo is a JPEG
     * that passes the profile-photo rule (frame-header size included).
     */
    private fun group(o: JsonObject, id: String, at: Long): ContentEnvelope? {
        val name = o["name"].str()?.takeIf { GroupNameRule.clean(it) == it } ?: return null
        val ver = o["ver"].int()?.takeIf { it >= 1 } ?: return null
        val photoEl = o["photo"]
        val photo = if (photoEl == null || photoEl is JsonNull) null else photo(photoEl.str() ?: return null) ?: return null
        return ContentEnvelope.Group(id, at, name, photo, ver)
    }

    /** An invalid preview is dropped (null) and the text kept. */
    private fun linkPreview(e: JsonElement?, text: String): LinkPreview? {
        val o = e as? JsonObject ?: return null
        // The url must be one the sender could have fetched from: https, port 443, no user, a public-looking name.
        val url = o["url"].str()?.takeIf { it.startsWith("https://", ignoreCase = true) && it in text && LinkPreviewRule.checkUrl(it) != null } ?: return null
        val rawTitle = o["title"].str()?.takeIf { it.codePointCount(0, it.length) in 1..TITLE_MAX } ?: return null
        // What is shown is cleaned: no control or direction characters, one-space white space; nothing visible left drops the preview.
        val title = LinkPreviewParse.sanitize(rawTitle, TITLE_MAX) ?: return null
        val descEl = o["desc"]
        val desc = if (descEl == null || descEl is JsonNull) null else {
            val raw = descEl.str()?.takeIf { it.codePointCount(0, it.length) <= DESC_MAX } ?: return null
            LinkPreviewParse.sanitize(raw, DESC_MAX)
        }
        val imgEl = o["img"]
        val img = if (imgEl == null || imgEl is JsonNull) null else previewJpeg(imgEl.str() ?: return null) ?: return null
        return LinkPreview(url, title, desc, img)
    }

    /** The preview as the JSON stored in `messages.link_preview`. */
    fun linkPreviewJson(lp: LinkPreview): String = lpJson(lp).toString()

    private fun lpJson(lp: LinkPreview): JsonElement = buildJsonObject {
        put("url", lp.url); put("title", lp.title); lp.desc?.let { put("desc", it) }; lp.img?.let { put("img", b64(it)) }
    }

    private fun att(e: JsonElement?): Att? {
        val o = e as? JsonObject ?: return null
        return json.decodeFromJsonElement(Att.serializer(), o)
    }

    private fun attJson(a: Att): JsonElement = json.encodeToJsonElement(Att.serializer(), a)
    private fun b64(b: ByteArray) = Base64.getEncoder().encodeToString(b)

    /** Swift writes a whole-number Double as `3`, not `3.0`. */
    private fun number(d: Double): JsonPrimitive =
        if (d.isFinite() && d == Math.floor(d) && Math.abs(d) < 1e15) JsonPrimitive(d.toLong()) else JsonPrimitive(d)

    private inline fun head(env: ContentEnvelope, k: String, fields: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) =
        buildJsonObject { put("v", env.v); put("id", env.id); put("at", env.at); put("k", k); fields() }

    private fun sorted(e: JsonElement): JsonElement = when (e) {
        is JsonObject -> JsonObject(e.entries.sortedBy { it.key }.associate { it.key to sorted(it.value) })
        is JsonArray -> JsonArray(e.map { sorted(it) })
        else -> e
    }

    private fun JsonElement?.prim() = (this as? JsonPrimitive)?.takeIf { it !is JsonNull }
    private fun JsonElement?.str() = prim()?.takeIf { it.isString }?.contentOrNull
    private fun JsonElement?.int() = prim()?.takeIf { !it.isString }?.intOrNull
    private fun JsonElement?.long() = prim()?.takeIf { !it.isString }?.longOrNull
    private fun JsonElement?.dbl() = prim()?.takeIf { !it.isString }?.doubleOrNull
}
