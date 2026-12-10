package org.example.app

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import org.example.app.ui.theme.AppTheme
import org.junit.Rule
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class AccountUnavailableScreenTest {
    @get:Rule val rule = createAndroidComposeRule<ComponentActivity>()

    @Test
    fun noEraseActionWhenNotAllowed() {
        rule.setContent { AppTheme { AccountUnavailableScreen(onTryAgain = {}, onEraseAndSignIn = null) } }
        rule.onNodeWithText("Try again").assertIsDisplayed()
        assertTrue(rule.onAllNodesWithText("Sign in again").fetchSemanticsNodes().isEmpty())
    }

    @Test
    fun cancelAndBackEraseNothing_onlyTheConfirmButtonDoes() {
        var erased = 0
        rule.setContent { AppTheme { AccountUnavailableScreen(onTryAgain = {}, onEraseAndSignIn = { erased++ }) } }
        rule.onNodeWithText("Sign in again").performClick()
        rule.onNodeWithText("Erase everything on this device?").assertIsDisplayed()
        rule.onNodeWithText("Cancel").performClick()
        assertEquals(0, erased)
        assertTrue(rule.onAllNodesWithText("Erase everything on this device?").fetchSemanticsNodes().isEmpty())
        rule.onNodeWithText("Sign in again").performClick()
        rule.runOnUiThread { rule.activity.onBackPressedDispatcher.onBackPressed() }
        rule.waitForIdle()
        assertEquals(0, erased)
        rule.onNodeWithText("Sign in again").performClick()
        rule.onNodeWithText("Erase and sign in").performClick()
        assertEquals(1, erased)
    }
}
