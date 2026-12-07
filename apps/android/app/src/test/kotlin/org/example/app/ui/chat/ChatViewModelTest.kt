package org.example.app.ui.chat

import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import org.example.app.core.calls.NetworkType
import org.example.app.core.chats.ChatStore
import org.example.app.core.chats.MessageContent
import org.example.app.core.chats.SampleChatStore
import org.example.app.core.chats.SampleData
import org.example.app.core.settings.AutoDownloadSettings
import org.example.app.core.settings.MediaKind
import org.example.app.ui.msg
import org.example.app.ui.storeWith
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChatViewModelTest {
    @Before fun setUp() = Dispatchers.setMain(UnconfinedTestDispatcher())

    @After fun tearDown() = Dispatchers.resetMain()

    private class CountingStore(private val inner: SampleChatStore) : ChatStore by inner {
        var chatReads = 0
        override fun chat(id: String) = inner.chat(id).also { chatReads++ }
    }

    @Test
    fun aChangeToAnotherChatDoesNotRecomputeThisChatsState() {
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Text("hi"))))
        val store = CountingStore(inner)
        val vm = ChatViewModel(store, "chat-riya", NetworkType.Wifi) { AutoDownloadSettings() }
        val reads = store.chatReads
        // Another contact's message changes the chat list but not this chat.
        val stranger = inner.contacts.value.first { it.id != "riya" }
        inner.receive(MessageContent.Text("elsewhere"), stranger)
        assertEquals(reads, store.chatReads)
        // A message in this chat does update the state.
        inner.receive(MessageContent.Text("here"), inner.contact("riya")!!)
        assertEquals(2, vm.state.value.messages.size)
    }

    @Test
    fun sendingInAMessageRequestAcceptsIt() {
        val store = SampleChatStore(SampleData.make(java.time.Instant.now()))
        val vm = ChatViewModel(store, "chat-stranger1", NetworkType.Wifi) { AutoDownloadSettings() }
        assertTrue(store.chat("chat-stranger1")!!.isRequest)
        assertTrue(vm.send("hello"))
        assertFalse(store.chat("chat-stranger1")!!.isRequest)
        assertTrue(store.requests.value.none { it.id == "chat-stranger1" })
    }

    @Test
    fun aMessageArrivingInTheOpenVisibleChatIsReadAtOnce() {
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Text("hi"))))
        ChatViewModel(inner, "chat-riya", NetworkType.Wifi) { AutoDownloadSettings() }
        inner.receive(MessageContent.Text("here"), inner.contact("riya")!!)
        assertEquals(0, inner.chat("chat-riya")!!.unreadCount)
    }

    @Test
    fun aMessageArrivingWhileTheChatIsNotOnScreenStaysUnreadUntilItIsShownAgain() {
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Text("hi"))))
        val vm = ChatViewModel(inner, "chat-riya", NetworkType.Wifi) { AutoDownloadSettings() }
        vm.setVisible(false) // the app went to the background, or another screen is on top
        inner.receive(MessageContent.Text("here"), inner.contact("riya")!!)
        assertEquals(1, inner.chat("chat-riya")!!.unreadCount)
        vm.setVisible(true)
        assertEquals(0, inner.chat("chat-riya")!!.unreadCount)
    }

    @Test
    fun aChatNotStartedYetStillShowsTheContactsName() {
        val inner = storeWith(emptyList())
        val vm = ChatViewModel(inner, "riya", NetworkType.Wifi) { AutoDownloadSettings() }
        assertEquals(null, inner.chat("riya"))
        assertEquals(inner.contact("riya")!!.displayName, vm.state.value.contactName)
    }

    @Test
    fun aChatWithAnEmptyTitleStillShowsTheContactsName() {
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Text("hi"))))
        val store = object : ChatStore by inner {
            override fun chat(id: String) = inner.chat(id)?.copy(title = "")
        }
        val vm = ChatViewModel(store, "chat-riya", NetworkType.Wifi) { AutoDownloadSettings() }
        assertEquals(inner.contact("riya")!!.displayName, vm.state.value.contactName)
    }

    @Test
    fun autoDownloadIsRequestedOncePerMessage() {
        val downloads = mutableListOf<String>()
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Photo(1000))))
        val store = object : ChatStore by inner {
            override fun download(messageId: String, chatId: String) { downloads += messageId }
        }
        val vm = ChatViewModel(store, "chat-riya", NetworkType.Wifi) { AutoDownloadSettings() }
        vm.requestAutoDownload("1", MediaKind.Photo)
        vm.requestAutoDownload("1", MediaKind.Photo)
        assertEquals(listOf("1"), downloads)
        // A tap still downloads.
        vm.download("1")
        assertEquals(listOf("1", "1"), downloads)
    }

    @Test
    fun autoDownloadRespectsTheNetworkRule() {
        val downloads = mutableListOf<String>()
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Photo(1000))))
        val store = object : ChatStore by inner {
            override fun download(messageId: String, chatId: String) { downloads += messageId }
        }
        val vm = ChatViewModel(store, "chat-riya", NetworkType.Mobile) { AutoDownloadSettings() }
        vm.requestAutoDownload("1", MediaKind.Photo)
        assertEquals(emptyList(), downloads)
    }

    @Test
    fun aSendProblemIsHandedToTheChatOnceShownAndForgotten() {
        val inner = storeWith(listOf(msg("1", "riya", MessageContent.Text("hi"))))
        val kept = kotlinx.coroutines.flow.MutableStateFlow<org.example.app.core.chats.SendProblem.Reason?>(org.example.app.core.chats.SendProblem.Reason.TooBig)
        val taken = mutableListOf<String>()
        val store = object : ChatStore by inner {
            override fun sendProblem(chatId: String) = if (chatId == "chat-riya") kept else kotlinx.coroutines.flow.flowOf(null)
            override fun takeSendProblem(chatId: String) { taken += chatId; kept.value = null }
        }
        val vm = ChatViewModel(store, "chat-riya", NetworkType.Wifi) { AutoDownloadSettings() }
        val seen = mutableListOf<org.example.app.core.chats.SendProblem.Reason?>()
        val job = kotlinx.coroutines.CoroutineScope(Dispatchers.Main).launch { vm.sendProblem.collect { seen += it } }
        vm.sendProblemShown()
        job.cancel()
        assertEquals(listOf(org.example.app.core.chats.SendProblem.Reason.TooBig, null), seen)
        assertEquals(listOf("chat-riya"), taken)
    }
}
