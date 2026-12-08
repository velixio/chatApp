package org.example.app.ui.settings

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import kotlin.test.assertEquals
import org.example.app.push.PushTransport
import org.example.app.ui.theme.AppTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class NotificationsScreenTest {
    @get:Rule val rule = createComposeRule()
    private var opened = 0

    private fun launch(canFullScreen: Boolean, transport: PushTransport = PushTransport.Fcm) = rule.setContent {
        AppTheme {
            NotificationsScreen(SettingsStore(), transport = transport, canUseFullScreenIntent = canFullScreen, onOpenFullScreenSettings = { opened++ }, onBack = {})
        }
    }

    @Test
    fun namesTheTransportInUseAndOffersNoChoice() {
        launch(true, PushTransport.UnifiedPush)
        rule.onNodeWithText("Notification delivery").assertIsDisplayed()
        rule.onNodeWithText("Delivered through").assertIsDisplayed()
        rule.onNodeWithText("UnifiedPush").assertIsDisplayed()
        rule.onNodeWithText("Google").assertDoesNotExist()
        rule.onNodeWithText("UnifiedPush").performClick() // a read-only row: nothing to select, nothing happens
    }

    @Test
    fun theShowInNotificationsPickerChangesTheSetting() {
        val store = SettingsStore()
        rule.setContent { AppTheme { NotificationsScreen(store, PushTransport.Fcm, canUseFullScreenIntent = true, onOpenFullScreenSettings = {}, onBack = {}) } }
        rule.onNodeWithText("Show in notifications").assertIsDisplayed()
        rule.onNodeWithText("This is what appears on the lock screen and in banners.").assertIsDisplayed()
        rule.onNodeWithText("Name and message").assertIsDisplayed()
        rule.onNodeWithText("Name only").performClick()
        assertEquals(org.example.app.core.notify.NotificationPreview.NameOnly, store.notificationPreview.value)
        rule.onNodeWithText("Nothing").performClick()
        assertEquals(org.example.app.core.notify.NotificationPreview.None, store.notificationPreview.value)
    }

    @Test
    fun saysSoWhenNoPushServiceIsSetUp() {
        launch(true, PushTransport.None)
        rule.onNodeWithText("No push service set up").assertIsDisplayed()
    }

    @Test
    fun fullScreenRowOnlyWhenNotAllowed() {
        launch(true)
        rule.onNodeWithText("Full-screen incoming calls").assertDoesNotExist()
    }

    @Test
    fun fullScreenRowOpensSystemPage() {
        launch(false)
        rule.onNodeWithText("Full-screen incoming calls").performClick()
        assertEquals(1, opened)
    }
}
