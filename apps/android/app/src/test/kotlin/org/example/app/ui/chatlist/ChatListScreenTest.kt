package org.example.app.ui.chatlist

import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import java.time.Instant
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import org.example.app.core.calls.DataMode
import org.example.app.core.calls.ModePreference
import org.example.app.core.calls.NetworkType
import org.example.app.core.chats.Contact
import org.example.app.core.chats.MessageContent
import org.example.app.core.chats.SampleChatStore
import org.example.app.core.chats.SampleData
import org.example.app.core.settings.CallSettings
import org.example.app.core.settings.IPHiding
import org.example.app.core.settings.ServerPolicy
import org.example.app.ui.allLabels
import org.example.app.ui.theme.AppTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class ChatListScreenTest {
    @get:Rule val rule = createComposeRule()

    private val server = ServerPolicy(ModePreference.Auto, DataMode.High, IPHiding.NonContacts, true, "home.example.org")
    private val opened = mutableListOf<String>()

    private fun launch(store: SampleChatStore, network: NetworkType = NetworkType.Wifi, status: org.example.app.core.account.ConnectionStatus = org.example.app.core.account.ConnectionStatus.Connected) {
        val vm = ChatListViewModel(store, server, kotlinx.coroutines.flow.MutableStateFlow(org.example.app.core.settings.UserSettings()), network, kotlinx.coroutines.flow.MutableStateFlow(status))
        rule.setContent {
            AppTheme { ChatListScreen(vm, onOpenChat = { opened += it }, onNewChat = {}, onSearch = {}) }
        }
    }

    private fun store() = SampleChatStore(org.example.app.ui.plainSample())

    @Test
    fun folderChipsFilterTheList() {
        launch(store())
        rule.onNodeWithText("All").assertIsSelected()
        rule.onNodeWithText("Sam").assertIsDisplayed()
        rule.onNodeWithText("Riya").assertIsDisplayed()

        rule.onNodeWithText("Work").performClick()
        rule.onNodeWithText("Work").assertIsSelected()
        rule.onNodeWithText("Sam").assertIsDisplayed()
        rule.onNodeWithText("Riya").assertDoesNotExist()

        rule.onNodeWithText("Personal").performClick()
        rule.onNodeWithText("Riya").assertIsDisplayed()
        rule.onNodeWithText("Sam").assertDoesNotExist()

        rule.onNodeWithText("Unread 1").performClick()
        rule.onNodeWithText("Riya").assertIsDisplayed()
        rule.onNodeWithText("Arjun").assertDoesNotExist()

        rule.onNodeWithText("All").performClick()
        rule.onNodeWithText("Sam").assertIsDisplayed()
    }

    @Test
    fun aRequestChatIsAnOrdinaryRowAndThereIsNoRequestsRow() {
        val s = store()
        launch(s)
        assertTrue(s.chat("chat-stranger1")!!.isRequest)
        rule.onNodeWithText("Unknown Caller").assertIsDisplayed()
        rule.onNodeWithText("Message requests", substring = true).assertDoesNotExist()
        rule.onNodeWithText("Unknown Caller").performClick()
        assertEquals(listOf("chat-stranger1"), opened)
    }

    @Test
    fun aStrangersNewMessageCountsAsUnreadAndShowsInTheUnreadFolder() {
        val s = store()
        launch(s)
        s.receive(MessageContent.Text("hello"), Contact("new1", "New Person", "new1"))
        rule.waitForIdle()
        rule.onNodeWithText("New Person").assertIsDisplayed()
        rule.onNodeWithText("Unread 2").performClick()
        rule.onNodeWithText("New Person").assertIsDisplayed()
        rule.onNodeWithText("Riya").assertIsDisplayed()
    }

    @Test
    fun connectedShowsNoServerAddressAndNoBanner() {
        launch(store(), NetworkType.Mobile)
        rule.onNodeWithText("home.example.org").assertDoesNotExist()
        rule.onNodeWithText("No connection").assertDoesNotExist()
        rule.onNodeWithText("Connecting…").assertDoesNotExist()
    }

    @Test
    fun offlineShowsTheBanner() {
        launch(store(), status = org.example.app.core.account.ConnectionStatus.Offline)
        rule.onNodeWithText("No connection").assertIsDisplayed()
    }

    @Test
    fun groupsChipKeepsOnlyGroups() {
        launch(store())
        rule.onNodeWithText("Groups").performClick()
        rule.onNodeWithText("Groups").assertIsSelected()
        rule.onNodeWithText("Riya").assertDoesNotExist()
    }

    @Test
    fun tappingARowOpensTheChat() {
        launch(store())
        rule.onNodeWithText("Riya").performClick()
        assertEquals(listOf("chat-riya"), opened)
    }

    @Test
    fun noEncryptionWordsOnTheList() {
        launch(store())
        val offenders = rule.allLabels().filter { it.contains("encrypt", ignoreCase = true) }
        assertEquals(emptyList(), offenders)
    }

    @Test
    fun everyClickableHasALabel() {
        launch(store())
        val unlabeled = rule.onAllNodes(hasClickAction()).fetchSemanticsNodes().filter { node ->
            node.config.getOrNull(SemanticsProperties.Text).orEmpty().isEmpty() &&
                node.config.getOrNull(SemanticsProperties.ContentDescription).orEmpty().isEmpty()
        }
        assertTrue(unlabeled.isEmpty(), "unlabelled clickable: $unlabeled")
    }
}
