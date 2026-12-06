package org.example.app.ui.onboarding

import android.provider.Settings
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import kotlin.test.assertEquals
import org.example.app.core.account.AccountError
import org.example.app.core.account.UsernameCheck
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
class AccountStepsTest {
    @get:Rule val rule = createComposeRule()

    @Before fun noAnimations() {
        Settings.Global.putFloat(RuntimeEnvironment.getApplication().contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
    }

    // ---- Name

    @Test
    fun nameShowsTheSuggestedUsernameAsAChipAndNoUsernameField() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Maya", "maya"), UsernameCheck.Available, null, {}, {}, {}) } }
        rule.onNodeWithContentDescription("@maya, available").assertExists()
        rule.onNodeWithContentDescription("Username").assertDoesNotExist()
    }

    @Test
    fun tappingTheChipOpensTheUsernameField() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Maya", "maya"), UsernameCheck.Available, null, {}, {}, {}) } }
        rule.onNodeWithContentDescription("@maya, available").performClick()
        rule.onNodeWithContentDescription("Username").assertExists()
    }

    @Test
    fun noSuggestionShowsTheUsernameFieldFromTheStart() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("মায়া", ""), null, null, {}, {}, {}) } }
        rule.onNodeWithContentDescription("Username").assertExists()
    }

    @Test
    fun usernameTakenShowsTheSpecsWords() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Maya", "sh", usernameEdited = true), UsernameCheck.Taken, null, {}, {}, {}) } }
        rule.onNodeWithText("Taken").assertExists()
    }

    @Test
    fun usernameInvalidShowsTheSpecsWords() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Maya", "sh", usernameEdited = true), UsernameCheck.Invalid, null, {}, {}, {}) } }
        rule.onNodeWithText("3–32 letters, numbers or _").assertExists()
    }

    @Test
    fun usernameUnknownShowsTheSpecsWords() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Maya", "sh", usernameEdited = true), UsernameCheck.Unknown, null, {}, {}, {}) } }
        rule.onNodeWithText("Couldn't check").assertExists()
    }

    @Test
    fun aTakenUsernameFromSignUpShowsTheErrorUnderTheOpenField() {
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Maya", "maya", usernameEdited = true), UsernameCheck.Taken, AccountError.UsernameTaken, {}, {}, {}) } }
        rule.onNodeWithContentDescription("Username").assertExists()
        rule.onNodeWithText("Taken").assertIsDisplayed()
    }

    @Test
    fun nameContinuesOnlyWithANameAndAnAvailableUsername() {
        var continued = 0
        var check by androidx.compose.runtime.mutableStateOf<UsernameCheck?>(null)
        rule.setContent { AppTheme { NameScreen(SignUpDraft("Asha", "asha"), check, null, {}, {}, { continued++ }) } }
        rule.onNodeWithText("Continue").assertIsNotEnabled()
        check = UsernameCheck.Available
        rule.onNodeWithText("Continue").assertIsEnabled().performClick()
        assertEquals(1, continued)
    }

    @Test
    fun typingTheNameCallsBack() {
        val names = mutableListOf<String>()
        rule.setContent { AppTheme { NameScreen(SignUpDraft(), null, null, { names += it }, {}, {}) } }
        rule.onNodeWithContentDescription("Name").performTextInput("Asha")
        assertEquals(listOf("Asha"), names)
    }

    // ---- Email

    @Test
    fun emailHasOneLineOfHelpAndContinuesOnlyWithAnAddress() {
        var sent = 0
        var email by androidx.compose.runtime.mutableStateOf("")
        rule.setContent { AppTheme { EmailScreen(email, null, false, { email = it }, { sent++ }) } }
        rule.onNodeWithText("Only to get back into your account.").assertExists()
        rule.onNodeWithText("Continue").assertIsNotEnabled()
        rule.onNodeWithContentDescription("Email").performTextInput("asha@example.com")
        rule.onNodeWithText("Continue").assertIsEnabled().performClick()
        assertEquals(1, sent)
    }

    @Test
    fun invalidEmailErrorReplacesTheHelp() {
        rule.setContent { AppTheme { EmailScreen("a", AccountError.InvalidEmail, false, {}, {}) } }
        rule.onNodeWithText("Enter a valid email address.").assertIsDisplayed()
        rule.onNodeWithText("Only to get back into your account.").assertDoesNotExist()
    }

    @Test
    fun emailButtonShowsItsBusyStateAndIgnoresTaps() {
        var sent = 0
        rule.setContent { AppTheme { EmailScreen("asha@example.com", null, true, {}, { sent++ }) } }
        rule.onNodeWithText("Continue").performClick()
        assertEquals(0, sent)
    }

    // ---- Code

    @Test
    fun theSixthDigitSubmitsAndThereIsNoButton() {
        val verified = mutableListOf<String>()
        rule.setContent { AppTheme { VerifyEmailScreen("a@example.com", null, false) { verified += it } } }
        rule.onNodeWithText("Verify").assertDoesNotExist()
        rule.onNodeWithContentDescription("Code").performTextInput("12ab34-5")
        assertEquals(emptyList(), verified)
        rule.onNodeWithContentDescription("Code").performTextInput("6")
        assertEquals(listOf("123456"), verified)
    }

    @Test
    fun aPastedCodeFillsAllSixCellsAndSubmits() {
        val verified = mutableListOf<String>()
        rule.setContent { AppTheme { VerifyEmailScreen("a@example.com", null, false) { verified += it } } }
        rule.onNodeWithContentDescription("Code").performTextInput("481 762")
        assertEquals(listOf("481762"), verified)
    }

    @Test
    fun codeScreenSaysWhereItWasSentAndOffersChange() {
        var changed = 0
        rule.setContent { AppTheme { VerifyEmailScreen("a@example.com", null, false, onChangeEmail = { changed++ }) {} } }
        rule.onNodeWithText("Sent to a@example.com.").assertExists()
        rule.onNodeWithText("Change").performClick()
        assertEquals(1, changed)
    }

    @Test
    fun aWrongCodeIsSaidUnderTheCellsAndTheCellsClear() {
        var error by androidx.compose.runtime.mutableStateOf<AccountError?>(null)
        rule.setContent { AppTheme { VerifyEmailScreen("a@example.com", error, false) {} } }
        rule.onNodeWithContentDescription("Code").performTextInput("123")
        error = AccountError.CodeInvalid
        rule.waitForIdle()
        rule.onNodeWithText("Wrong code").assertIsDisplayed()
        rule.onNodeWithContentDescription("Code").assertTextEquals("", includeEditableText = true)
    }

    @Test
    fun anExpiredSignUpOffersStartAgain() {
        var again = 0
        rule.setContent { AppTheme { VerifyEmailScreen("a@example.com", AccountError.SignupExpired, false, { again++ }) {} } }
        rule.onNodeWithText("Sign-up expired. Start again.").assertIsDisplayed()
        rule.onNodeWithText("Start again").performClick()
        assertEquals(1, again)
    }

    // ---- Invite and Other server

    @Test
    fun inviteTakesACodeAndContinuesOnlyWhenNotEmpty() {
        val got = mutableListOf<String>()
        rule.setContent { AppTheme { InviteScreen(null, false, null, false, false, { got += it }, {}, {}) } }
        rule.onNodeWithText("Your invite").assertExists()
        rule.onNodeWithText("Continue").assertIsNotEnabled()
        rule.onNodeWithContentDescription("Code or link").performTextInput("abcde-fgh23")
        rule.onNodeWithText("Continue").assertIsEnabled().performClick()
        assertEquals(listOf("abcde-fgh23"), got)
    }

    @Test
    fun inviteHelpIsOnlyTheNoInviteLinkAndItOpensTheSheet() {
        rule.setContent { AppTheme { InviteScreen(null, false, null, false, false, {}, {}, {}) } }
        rule.onNodeWithText("Or your own server's address.", substring = true).assertDoesNotExist()
        rule.onNodeWithText("No invite?").assertExists().performClick()
        rule.onNodeWithText("Invite only").assertExists()
        rule.onNodeWithText("Ask someone on [App] to invite you.").assertExists()
        rule.onNodeWithText("OK").performClick()
    }

    @Test
    fun inviteHasAScanButtonLabelledForScreenReaders() {
        rule.setContent { AppTheme { InviteScreen(null, false, null, false, false, {}, {}, {}) } }
        rule.onNodeWithContentDescription("Scan QR code").assertExists()
    }

    @Test
    fun scanningSubmitsTheScannedText() {
        val got = mutableListOf<String>()
        rule.setContent {
            AppTheme {
                InviteScreen(null, false, null, false, false, { got += it }, {}, {}, scanner = { onResult ->
                    androidx.compose.material3.Button({ onResult("https://chat.example.org/invite/ABCDE-FGH23") }) { androidx.compose.material3.Text("fake scanner") }
                })
            }
        }
        rule.onNodeWithContentDescription("Scan QR code").performClick()
        rule.onNodeWithText("fake scanner").performClick()
        assertEquals(listOf("https://chat.example.org/invite/ABCDE-FGH23"), got)
    }

    @Test
    fun notAnInviteLinkShowsTheError() {
        rule.setContent { AppTheme { InviteScreen(null, false, null, true, false, {}, {}, {}) } }
        rule.onNodeWithText("That isn't an invite link.").assertIsDisplayed()
    }

    @Test
    fun otherServerHasItsOwnTitleAndPlaceholderAndNoHelpLine() {
        rule.setContent { AppTheme { InviteScreen(null, true, null, false, false, {}, {}, {}) } }
        rule.onNodeWithText("Your server").assertExists()
        rule.onNodeWithContentDescription("Server address").assertExists()
        rule.onNodeWithText("No invite?").assertDoesNotExist()
        rule.onNodeWithContentDescription("Invite code").assertDoesNotExist()
    }

    @Test
    fun aServerThatNeedsAnInviteShowsItsChipAndAnInviteCodePlaceholder() {
        var removed = 0
        rule.setContent { AppTheme { InviteScreen("chat.example.net", true, null, false, false, {}, {}, { removed++ }) } }
        rule.onNodeWithText("chat.example.net").assertExists()
        rule.onNodeWithContentDescription("Invite code").assertExists()
        rule.onNodeWithContentDescription("Remove chat.example.net").performClick()
        assertEquals(1, removed)
    }

    // ---- Passkey

    @Test
    fun passkeyIsOneLineAndTwoButtons() {
        var created = 0; var email = 0
        rule.setContent { AppTheme { PasskeyScreen(true, null, false, { created++ }, { email++ }) } }
        rule.onNodeWithText("No password").assertExists()
        rule.onNodeWithText("Sign in with your fingerprint or face.").assertExists()
        rule.onNodeWithText("Continue").performClick()
        rule.onNodeWithText("Use email codes instead").performClick()
        assertEquals(1, created); assertEquals(1, email)
    }

    @Test
    fun unsupportedPasskeysFallBackToTheEmailCodeButton() {
        rule.setContent { AppTheme { PasskeyScreen(false, null, false, {}, {}) } }
        rule.onNodeWithText("Use email codes instead").assertDoesNotExist()
        rule.onNodeWithText("Passkeys aren't available. Use an email code.").assertExists()
    }

    @Test
    fun anExpiredPasskeyStepOffersStartAgain() {
        rule.setContent { AppTheme { PasskeyScreen(true, AccountError.SignupExpired, false, {}, {}) } }
        rule.onNodeWithText("Start again").assertExists()
        rule.onNodeWithText("Use email codes instead").assertDoesNotExist()
    }
}
