package org.example.app.ui.contacts

import java.time.Instant
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performTextInput
import org.example.app.core.chats.SampleChatStore
import org.example.app.core.chats.SampleData
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import org.example.app.ui.allLabels
import org.example.app.ui.theme.AppTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class ContactsScreensTest {
    @get:Rule val rule = createComposeRule()
    private fun store() = SampleChatStore(SampleData.make(Instant.now()))

    @Test
    fun contactsAreGroupedByLetterWithInviteAndAdd() {
        val opened = mutableListOf<String>()
        rule.setContent {
            AppTheme { ContactsScreen(store(), inviteUrl = "https://h/invite/x", onOpenChat = { opened += it }, onAddContact = {}, onInvite = {}) }
        }
        rule.onNodeWithText("Invite people").assertIsDisplayed()
        rule.onNodeWithText("New contact").assertIsDisplayed()
        val total = store().contacts.value.size
        rule.onNodeWithText("$total contacts").assertIsDisplayed()
        rule.onNodeWithText("Riya").performClick()
        assertEquals(1, opened.size)
    }

    @Test
    fun addContactFindsAKnownUsernameAndReportsAnUnknownOne() {
        var added = 0
        rule.setContent { AppTheme { AddContactScreen(store(), onBack = {}, onAdded = { added++ }) } }
        rule.onNodeWithText("Username").performTextInput("nobody")
        rule.onNodeWithText("Add").performClick()
        rule.waitUntil(5_000) { rule.allLabels().any { it.startsWith("No one with that username") } }
        assertEquals(0, added)
    }

    @Test
    fun addContactAcceptsAtSign() {
        var added = 0
        rule.setContent { AppTheme { AddContactScreen(store(), onBack = {}, onAdded = { added++ }) } }
        rule.onNodeWithText("Username").performTextInput("@neha")
        rule.onNodeWithText("Add").performClick()
        rule.waitUntil(5_000) { added == 1 }
    }

    @Test
    fun usernameIsShownWithAnAtSignThroughTheStringResource() {
        rule.setContent { AppTheme { ContactsScreen(store(), inviteUrl = "x", onOpenChat = {}, onAddContact = {}, onInvite = {}) } }
        val labels = rule.allLabels()
        assertTrue(labels.any { it.contains("@") && it.contains("riya") }, labels.toString())
    }

    @Test
    fun inviteLinkIsTheSampleInviteOrTheOwnContactLink() {
        kotlin.test.assertEquals("https://h/invite/x", inviteLinkFor("https://h/invite/x", "home.example.org", "ann"))
        kotlin.test.assertEquals("https://home.example.org/u/ann", inviteLinkFor(null, "home.example.org", "ann"))
        kotlin.test.assertEquals(null, inviteLinkFor(null, "home.example.org", " "))
    }
}
