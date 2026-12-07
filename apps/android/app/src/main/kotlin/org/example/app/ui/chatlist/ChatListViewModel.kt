package org.example.app.ui.chatlist

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import org.example.app.core.account.ConnectionStatus
import org.example.app.core.calls.DataModePolicy
import org.example.app.core.calls.NetworkType
import org.example.app.core.chats.Chat
import org.example.app.core.chats.ChatFolder
import org.example.app.core.chats.ChatListOrder
import org.example.app.core.chats.ChatStore
import org.example.app.core.chats.MessagePreview
import org.example.app.core.settings.UserSettings
import org.example.app.core.settings.ServerPolicy

data class FolderChip(val folder: ChatFolder, val unreadCount: Int)

data class ChatRowModel(
    val chatId: String,
    val name: String,
    val preview: MessagePreview?,
    val time: Instant?,
    val unreadCount: Int,
    val pinned: Boolean = false,
    val muted: Boolean = false,
    /** Unsent text saved for this chat; the row shows it in place of the last message. */
    val draft: String? = null,
    /** The other person's account ID, which picks the colour of the letter tile. */
    val colorKey: String? = null,
    /** The other person is typing: the row shows "typing…" in place of the preview. */
    val typing: Boolean = false,
    /** In a group, the names of the people typing (null for one whose name is not known); empty in a one-to-one chat. */
    val typers: List<String?> = emptyList(),
    /** In a group, who sent the last message when it is not me: the row shows "Name: text". */
    val previewSender: String? = null,
    /** In a group, the last message is mine: the row shows "You: text". */
    val previewFromMe: Boolean = false,
    /** A group chat: the Groups filter keeps only these. */
    val isGroup: Boolean = false,
    /** Delivery state of the last message when it is mine (shown as a tick before the preview); null otherwise. */
    val lastStatus: org.example.app.core.chats.DeliveryStatus? = null,
    /** The person marked the chat unread by hand: a dot shows until it is opened. */
    val markedUnread: Boolean = false,
    /** Whether Delete chat applies: false for a group the person is still in. */
    val canDelete: Boolean = false,
)

data class ChatListState(
    val folders: List<FolderChip>,
    val selectedFolderId: String,
    val rows: List<ChatRowModel>,
    val serverHost: String,
    val modeKey: String,
    val status: ConnectionStatus = ConnectionStatus.Connected,
    /** The archive: its chats, and the unread chats among them (shown on the Archived row). */
    val archivedRows: List<ChatRowModel> = emptyList(),
    val archivedUnread: Int = 0,
    /** False until the lists were first read: the screen shows placeholder rows then, not the empty message. */
    val loaded: Boolean = true,
)

class ChatListViewModel(
    private val store: ChatStore,
    private val server: ServerPolicy,
    private val settings: StateFlow<UserSettings>,
    private val network: NetworkType,
    /** The live connection (`AppGraph.connectionStatus`); sample data and tests are connected. */
    private val status: StateFlow<ConnectionStatus> = MutableStateFlow(ConnectionStatus.Connected),
    /** Typing signals for the rows; null shows none. */
    signals: org.example.app.core.people.PeopleSignals? = null,
) : ViewModel() {
    private val selected = MutableStateFlow(ChatFolder.All.id)

    val state: StateFlow<ChatListState> =
        combine(store.chats, store.folders, selected, settings) { all, folders, selectedId, user ->
            val archived = ChatListOrder.visible(all, archive = true)
            val groups = selectedId == GROUPS.id
            val folder = if (groups) ChatFolder.All else folders.firstOrNull { it.id == selectedId } ?: ChatFolder.All
            val chips = folders.map { FolderChip(it, if (it.kind == ChatFolder.Kind.Unread) store.unreadChatCount() else 0) }
            // Groups is a filter of this screen, not a stored folder: it sits after All and Unread.
            val unreadAt = chips.indexOfFirst { it.folder.kind == ChatFolder.Kind.Unread }
            ChatListState(
                folders = chips.toMutableList().apply { add(unreadAt + 1, FolderChip(GROUPS, 0)) },
                selectedFolderId = if (groups) GROUPS.id else folder.id,
                rows = store.chats(folder).filter { !groups || it.isGroup }.map(::rowOf),
                archivedRows = archived.map(::rowOf),
                archivedUnread = archived.count { it.isUnread },
                serverHost = server.host,
                modeKey = DataModePolicy.stripLabelKey(server, user.call, network),
            )
        }.combine(status) { state, connection -> state.copy(status = connection) }
            .combine(signals?.views ?: MutableStateFlow<Map<String, org.example.app.core.people.PeerView>>(emptyMap())) { state, views ->
                if (views.values.none { it.typing }) state
                else state.copy(
                    rows = state.rows.map { withTyping(it, views[it.chatId]) },
                    archivedRows = state.archivedRows.map { withTyping(it, views[it.chatId]) },
                )
            }
            .stateIn(viewModelScope, SharingStarted.Eagerly, initial().copy(status = status.value))

    private fun withTyping(row: ChatRowModel, view: org.example.app.core.people.PeerView?): ChatRowModel = row.copy(
        typing = view?.typing == true,
        typers = view?.typers.orEmpty().map { store.personName(it)?.takeIf { n -> n.isNotEmpty() } },
    )

    private fun rowOf(chat: Chat): ChatRowModel {
        val last = chat.lastMessage
        // In a group the preview says who wrote it, except for a line of the chat itself (an added or removed member).
        val named = chat.isGroup && last != null && last.content !is org.example.app.core.chats.MessageContent.System && last.senderId != "system"
        val fromMe = named && last!!.senderId == store.me.id
        return ChatRowModel(
            // A group that has no name yet shows an empty name, which the row replaces with a word.
            chat.id, if (chat.isGroup) chat.title.orEmpty() else chat.contactId?.let { store.contact(it)?.displayName }.orEmpty(),
            last?.preview, last?.sentAt, chat.unreadCount,
            colorKey = chat.contactId ?: chat.id,
            pinned = chat.pinnedAt != null, muted = chat.muted, draft = chat.draft,
            previewSender = if (named && !fromMe) store.personName(last!!.senderId)?.takeIf { it.isNotEmpty() } ?: "" else null,
            previewFromMe = fromMe,
            isGroup = chat.isGroup, markedUnread = chat.markedUnread, canDelete = store.canRemoveChat(chat.id),
            lastStatus = last?.takeIf { it.senderId == store.me.id && it.content !is org.example.app.core.chats.MessageContent.System }?.status,
        )
    }

    private fun initial() = ChatListState(emptyList(), ChatFolder.All.id, emptyList(), server.host, DataModePolicy.stripLabelKey(server, settings.value.call, network), loaded = false)

    companion object {
        /** The Groups filter chip. */
        val GROUPS = ChatFolder("ui:groups", "Groups", ChatFolder.Kind.Custom)
    }

    fun select(folderId: String) { selected.value = folderId }

    /** Archived chats are left alone: they keep their unread count. */
    fun markAllRead() {
        store.chats.value.filter { it.isUnread && !it.archived }.forEach { store.markRead(it.id) }
    }

    /** False, and nothing changed, when this would be a sixth pinned chat. */
    fun setPinned(chatId: String, pinned: Boolean): Boolean = store.setPinned(chatId, pinned)
    fun setMuted(chatId: String, muted: Boolean) = store.setMuted(chatId, muted)
    fun setArchived(chatId: String, archived: Boolean) = store.setArchived(chatId, archived)
    fun markRead(chatId: String) = store.markRead(chatId)
    fun markUnread(chatId: String) = store.markUnread(chatId)
    fun deleteChat(chatId: String) = store.removeChat(chatId)
}
