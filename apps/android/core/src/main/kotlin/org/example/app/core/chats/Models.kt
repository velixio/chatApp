package org.example.app.core.chats

import java.time.Instant
import kotlin.math.roundToInt

data class Contact(val id: String, val displayName: String, val username: String)

/** Shown only on the chat info page. */
enum class ChatEncryption(val infoKey: String) {
    EndToEnd("chat_info_encryption_end_to_end"),
    ServerReadable("chat_info_encryption_server_readable"),
}

sealed interface CallSummary {
    data object MissedAudio : CallSummary
    data object MissedVideo : CallSummary
    data class Audio(val duration: Double) : CallSummary
    data class Video(val duration: Double) : CallSummary
}

/** Chat lines for device and safety changes. A null `name` means "You". */
sealed interface SystemEvent {
    data class DeviceAdded(val name: String?) : SystemEvent
    data class DeviceRemoved(val name: String?) : SystemEvent
    data object SafetyNumberChanged : SystemEvent
    data object MessagesPaused : SystemEvent
    /** The disappearing-message timer was set to [seconds] (0 = off) by [name]; a null name is "You". */
    data class Timer(val seconds: Int, val name: String?) : SystemEvent
    /** [name] added this account to a group ("%1$s added you"); a null name is "You were added". */
    data class AddedYou(val name: String?) : SystemEvent
    /** [by] added [who] (display names); [byYou] means this account did it; neither is an unknown actor. */
    data class GroupAdded(val by: String?, val who: String, val byYou: Boolean = false) : SystemEvent
    data class GroupRemoved(val by: String?, val who: String, val byYou: Boolean = false) : SystemEvent
    /** A null name is "You left". */
    data class GroupLeft(val who: String?) : SystemEvent
    data object YouWereRemoved : SystemEvent
    /** A null name is "You". */
    data class MadeAdmin(val who: String?) : SystemEvent
    data class NoLongerAdmin(val who: String?) : SystemEvent
    /** [by] changed the group name to [name]; a null [by] is "You". */
    data class GroupRenamed(val by: String?, val name: String) : SystemEvent
    data class GroupPhotoChanged(val by: String?) : SystemEvent
}

sealed interface MessageContent {
    /** [preview] is the link preview the sender's app made; it is shown as carried and never fetched. */
    data class Text(val text: String, val preview: LinkPreviewCard? = null) : MessageContent
    data class Voice(val duration: Double) : MessageContent
    data class Photo(val bytes: Long, val caption: String? = null) : MessageContent
    data class File(val name: String, val bytes: Long, val mime: String = "", val caption: String? = null) : MessageContent
    data class Call(val summary: CallSummary) : MessageContent
    /** A poll with its votes as they stand now. */
    data class Poll(val question: String, val options: List<PollOption>, val multi: Boolean, val tally: PollTally = PollTally.Empty) : MessageContent
    /** The sender deleted it. */
    data object Deleted : MessageContent
    /** Unknown kind or newer format: "Update Yapp to see this message". */
    data object Unsupported : MessageContent
    /** A line in the chat, not a bubble. */
    data class System(val event: SystemEvent) : MessageContent
}

/** Download state of a photo, voice message or file. */
data class MediaState(val attachmentId: String, val phase: Phase) {
    companion object {
        /** A local path that starts like this is a picture the sample data draws itself: there is no file. Never a real path. */
        const val SAMPLE_PREFIX = "sample:"
    }

    sealed interface Phase {
        data object Remote : Phase
        data class Downloading(val progress: Double) : Phase
        data class Local(val path: String) : Phase
        data object Failed : Phase
    }
}

data class MessageHit(val chatId: String, val messageId: String, val preview: String, val sentAt: Instant? = null)

/** 12 groups of 5 digits, shown 3 per row in the Verify screen. */
data class SafetyNumber(val groups: List<String>, val isVerified: Boolean)

/** `Failed`: the outbox gave up; the bubble offers "Try again". */
enum class DeliveryStatus { Sending, Sent, Delivered, Read, Failed }

/** Position on the way to read: Sending 0, Sent 1, Delivered 2, Read 3. `Failed` is not on that road and has no rank. */
fun DeliveryStatus.rank(): Int? = when (this) {
    DeliveryStatus.Sending -> 0
    DeliveryStatus.Sent -> 1
    DeliveryStatus.Delivered -> 2
    DeliveryStatus.Read -> 3
    DeliveryStatus.Failed -> null
}

/** True when this status is at least [wanted] on that road. A failed message reaches nothing. */
fun DeliveryStatus.reaches(wanted: DeliveryStatus): Boolean {
    val have = rank() ?: return false
    val need = wanted.rank() ?: return false
    return have >= need
}

/** When one group member's device got ([deliveredAt]) and read ([readAt]) one of my messages; null for what has not happened. */
data class MessageReceipt(val accountId: String, val deliveredAt: Instant?, val readAt: Instant?)

/** A one-line summary of a message: literal text, or a string resource key with its arguments. */
sealed interface MessagePreview {
    data class Text(val text: String) : MessagePreview
    data class Resource(val key: String, val args: List<String> = emptyList()) : MessagePreview
}

data class Message(
    val id: String,
    val senderId: String,
    val sentAt: Instant,
    val content: MessageContent,
    val status: DeliveryStatus,
    val replyToId: String?,
    val reactions: List<String>,
    val editedAt: Instant? = null,
    val media: MediaState? = null,
    val undecryptable: Boolean = false,
    /** When the message disappears; null when it does not. */
    val expiresAt: Instant? = null,
) {
    /** For the chat list; worked out once per message. */
    val preview: MessagePreview by lazy(LazyThreadSafetyMode.PUBLICATION) {
        when (val c = content) {
            is MessageContent.Text -> MessagePreview.Text(MessageFormat.plain(c.text))
            is MessageContent.Voice -> MessagePreview.Resource("preview_voice", listOf(clock(c.duration)))
            is MessageContent.Photo -> MessagePreview.Resource("preview_photo")
            is MessageContent.Poll -> MessagePreview.Resource("preview_poll", listOf(c.question))
            is MessageContent.File -> MessagePreview.Text(SafeFileName.of(c.name, "file"))
            is MessageContent.Call -> when (val s = c.summary) {
                CallSummary.MissedAudio -> MessagePreview.Resource("preview_missed_audio_call")
                CallSummary.MissedVideo -> MessagePreview.Resource("preview_missed_video_call")
                is CallSummary.Audio -> MessagePreview.Resource("preview_audio_call", listOf(clock(s.duration)))
                is CallSummary.Video -> MessagePreview.Resource("preview_video_call", listOf(clock(s.duration)))
            }
            MessageContent.Deleted -> MessagePreview.Resource("preview_deleted")
            MessageContent.Unsupported -> MessagePreview.Resource("preview_unsupported")
            is MessageContent.System -> when (val e = c.event) {
                is SystemEvent.DeviceAdded ->
                    if (e.name == null) MessagePreview.Resource("system_device_added_you") else MessagePreview.Resource("system_device_added", listOf(e.name))
                is SystemEvent.DeviceRemoved ->
                    if (e.name == null) MessagePreview.Resource("system_device_removed_you") else MessagePreview.Resource("system_device_removed", listOf(e.name))
                SystemEvent.SafetyNumberChanged -> MessagePreview.Resource("system_safety_number_changed")
                SystemEvent.MessagesPaused -> MessagePreview.Resource("system_messages_paused")
                is SystemEvent.Timer -> timerLine(e)
                is SystemEvent.AddedYou ->
                    if (e.name == null) MessagePreview.Resource("system_you_were_added") else MessagePreview.Resource("system_added_you", listOf(e.name))
                is SystemEvent.GroupAdded -> when {
                    e.byYou -> MessagePreview.Resource("system_group_added_by_you", listOf(e.who))
                    e.by != null -> MessagePreview.Resource("system_group_added", listOf(e.by, e.who))
                    else -> MessagePreview.Resource("system_group_added_plain", listOf(e.who))
                }
                is SystemEvent.GroupRemoved -> when {
                    e.byYou -> MessagePreview.Resource("system_group_removed_by_you", listOf(e.who))
                    e.by != null -> MessagePreview.Resource("system_group_removed", listOf(e.by, e.who))
                    else -> MessagePreview.Resource("system_group_removed_plain", listOf(e.who))
                }
                is SystemEvent.GroupLeft ->
                    if (e.who == null) MessagePreview.Resource("system_you_left") else MessagePreview.Resource("system_group_left", listOf(e.who))
                SystemEvent.YouWereRemoved -> MessagePreview.Resource("system_you_were_removed")
                is SystemEvent.MadeAdmin ->
                    if (e.who == null) MessagePreview.Resource("system_you_made_admin") else MessagePreview.Resource("system_made_admin", listOf(e.who))
                is SystemEvent.NoLongerAdmin ->
                    if (e.who == null) MessagePreview.Resource("system_you_no_longer_admin") else MessagePreview.Resource("system_no_longer_admin", listOf(e.who))
                is SystemEvent.GroupRenamed ->
                    if (e.by == null) MessagePreview.Resource("system_group_renamed_you", listOf(e.name)) else MessagePreview.Resource("system_group_renamed", listOf(e.by, e.name))
                is SystemEvent.GroupPhotoChanged ->
                    if (e.by == null) MessagePreview.Resource("system_group_photo_you") else MessagePreview.Resource("system_group_photo", listOf(e.by))
            }
        }
    }

    private companion object {
        /** "You set messages to disappear after 7 days" / "Ana set ..." / "... turned off disappearing messages". */
        fun timerLine(e: SystemEvent.Timer): MessagePreview {
            val who = if (e.name == null) "you" else "other"
            val args = listOfNotNull(e.name)
            val span = when (e.seconds) {
                86_400 -> "day"
                604_800 -> "week"
                7_776_000 -> "quarter"
                else -> return MessagePreview.Resource("system_timer_off_$who", args)
            }
            return MessagePreview.Resource("system_timer_set_${who}_$span", args)
        }

        fun clock(seconds: Double): String {
            val s = seconds.roundToInt()
            val rest = s % 60
            return "${s / 60}:${if (rest < 10) "0" else ""}$rest"
        }

    }
}

data class Chat(
    val id: String,
    /** The other person's account ID in a one-to-one chat (equal to [id]); null in a group chat. */
    val contactId: String?,
    val encryption: ChatEncryption,
    val folderIds: Set<String>,
    val unreadCount: Int,
    val messages: List<Message>,
    val isRequest: Boolean,
    /** The server and the conversation disagree about the chat's mode; sending is paused. */
    val modeMismatch: Boolean = false,
    /** When the chat was pinned on this device; null when not pinned. */
    val pinnedAt: Instant? = null,
    val muted: Boolean = false,
    val archived: Boolean = false,
    /** Unsent composer text saved for this chat; null when there is none. */
    val draft: String? = null,
    /** A group chat's name; null for a one-to-one chat (and for a group that has none yet). */
    val title: String? = null,
    /** The chat's disappearing-message time in seconds; 0 is off. */
    val timerSeconds: Int = 0,
    /** A group this account left or was removed from: nothing can be sent, the history stays until the chat is deleted. */
    val readOnly: Boolean = false,
    /** A group chat's member list and whether this account is still in it; null for a one-to-one chat. */
    val group: org.example.app.core.groups.GroupInfo? = null,
    /** The person marked the chat as unread (local only): it shows the unread dot until the chat is opened. */
    val markedUnread: Boolean = false,
) {
    /** Unread messages, or marked unread by hand. */
    val isUnread: Boolean get() = unreadCount > 0 || markedUnread

    /** True for a group chat (`g:<conversationID>`). */
    val isGroup: Boolean get() = org.example.app.core.groups.ChatID.isGroup(id)

    val lastMessage: Message? get() = messages.lastOrNull()
}
