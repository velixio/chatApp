package org.example.app.ui.onboarding

import android.provider.Settings
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import kotlin.test.assertEquals
import org.example.app.core.account.AccountError
import org.example.app.ui.theme.AppTheme
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class WelcomeScreenTest {
    @get:Rule val rule = createComposeRule()

    /** "Remove animations" is on: the chat shows its last picture and nothing loops. */
    @Before fun noAnimations() {
        Settings.Global.putFloat(RuntimeEnvironment.getApplication().contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
    }

    @Test
    fun showsTheNameTheLineAndTheButtons() {
        var started = 0; var have = 0; var other = 0
        rule.setContent { AppTheme { WelcomeScreen(true, false, null, { started++ }, { have++ }, { other++ }) } }
        rule.onNodeWithText("Yapp").assertExists()
        rule.onNodeWithText("Private chats. Clear calls.").assertExists()
        rule.onNodeWithText("Get started").performClick()
        rule.onNodeWithText("I have an account").performClick()
        rule.onNodeWithText("Other server").performClick()
        assertEquals(1, started); assertEquals(1, have); assertEquals(1, other)
    }

    @Test
    fun theLiveChatIsHiddenFromScreenReaders() {
        rule.setContent { AppTheme { WelcomeScreen(true, false, null, {}, {}, {}) } }
        rule.onNodeWithText("Landed! ✈️").assertDoesNotExist()
        rule.onNodeWithText("Maya is calling").assertDoesNotExist()
    }

    @Test
    fun busyBlocksTheOtherButtons() {
        rule.setContent { AppTheme { WelcomeScreen(true, true, null, {}, {}, {}) } }
        rule.onNodeWithText("I have an account").assertIsNotEnabled()
        rule.onNodeWithText("Other server").assertIsNotEnabled()
    }

    @Test
    fun offlineShowsTheErrorAboveTheButton() {
        rule.setContent { AppTheme { WelcomeScreen(true, false, AccountError.Network, {}, {}, {}) } }
        rule.onNodeWithText("No connection. Try again.").assertIsDisplayed()
    }

    @Test
    fun withoutAccountCreationOnlyLinkingIsOffered() {
        rule.setContent { AppTheme { WelcomeScreen(false, false, null, {}, {}, {}) } }
        rule.onNodeWithText("Get started").assertDoesNotExist()
        rule.onNodeWithText("I have an account").assertExists()
    }
}
