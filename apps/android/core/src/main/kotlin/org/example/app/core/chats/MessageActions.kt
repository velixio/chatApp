package org.example.app.core.chats

/** What the long-press menu on a message can offer, in menu order (spec 5.2). */
enum class MessageAction { Reply, React, Copy, Forward, Edit, Delete }

object MessageActions {
    /** The six reactions, in the order the menu shows them. */
    val reactionEmoji: List<String> = listOf("👍", "❤️", "😂", "😮", "😢", "🙏")

    fun available(message: Message, isMine: Boolean): List<MessageAction> {
        val content = message.content
        when (content) {
            MessageContent.Deleted, MessageContent.Unsupported, is MessageContent.Call, is MessageContent.System -> return emptyList()
            else -> {}
        }
        val text = content is MessageContent.Text
        // A caption is text under the media: it can be copied, and edited by its sender.
        val captionText = (content as? MessageContent.Photo)?.caption ?: (content as? MessageContent.File)?.caption
        val caption = !captionText.isNullOrEmpty()
        val attachment = content is MessageContent.Photo || content is MessageContent.File
        if (isMine && message.status == DeliveryStatus.Failed) {
            // Never left this device: nothing to reply to, react to, forward or edit.
            return buildList {
                if (text || caption) add(MessageAction.Copy)
                add(MessageAction.Delete)
            }
        }
        return buildList {
            add(MessageAction.Reply)
            add(MessageAction.React)
            if (content is MessageContent.Poll) {
                // Nothing to copy, forward or edit: a poll can be replied to, reacted to and deleted.
            } else if (text) {
                add(MessageAction.Copy)
                add(MessageAction.Forward)
                if (isMine) add(MessageAction.Edit)
            } else if (attachment) {
                // Copy only a caption that is there; its sender may always edit (to add, change or remove it).
                if (caption) add(MessageAction.Copy)
                if (isMine) add(MessageAction.Edit)
            }
            // Delete for me is offered on every message; delete for everyone only on my own ([DeleteRules]).
            add(MessageAction.Delete)
        }
    }

    /** True when [message] can be picked in selection mode: system, call, deleted and unsupported rows cannot (spec F3). */
    fun selectable(message: Message, isMine: Boolean): Boolean = MessageAction.Delete in available(message, isMine)

    /**
     * True when [action] may still run on [current], the message as it is now (null when it is gone). A menu is built from
     * an earlier copy of the message; this decides whether the choice is still valid when it is made.
     */
    fun stillApplies(action: MessageAction, current: Message?, isMine: Boolean): Boolean =
        current != null && action in available(current, isMine)
}

/** Who may be asked to forget a message, and when (spec 2026-12-06 R1). */
object DeleteRules {
    /** How long after sending the sender may still delete for everyone: 2 days, in seconds. */
    const val everyoneWindow: Long = 172_800L

    /**
     * True when "Delete for everyone" is offered: my own, already sent (not failed, not still uploading) and sent no more
     * than [everyoneWindow] ago. Delete for me is offered whenever [MessageActions.available] has Delete.
     */
    fun canDeleteForEveryone(message: Message, isMine: Boolean, now: java.time.Instant): Boolean {
        if (!isMine) return false
        if (MessageAction.Delete !in MessageActions.available(message, true)) return false
        when (message.status) {
            DeliveryStatus.Sent, DeliveryStatus.Delivered, DeliveryStatus.Read -> {}
            DeliveryStatus.Sending, DeliveryStatus.Failed -> return false
        }
        return java.time.Duration.between(message.sentAt, now).seconds <= everyoneWindow
    }

    /** Selection form (spec F3): "Delete for everyone" is offered only when every selected message passes R1; none selected offers nothing. */
    fun canDeleteForEveryone(all: List<Pair<Message, Boolean>>, now: java.time.Instant): Boolean =
        all.isNotEmpty() && all.all { (m, mine) -> canDeleteForEveryone(m, mine, now) }
}
