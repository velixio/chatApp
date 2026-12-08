package org.example.app.ui.onboarding

import android.provider.Settings
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.lifecycle.SavedStateHandle
import kotlin.test.assertEquals
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.example.app.core.account.AccountError
import org.example.app.core.account.AccountService
import org.example.app.core.account.OnboardingStep
import org.example.app.core.account.SampleAccountService
import org.example.app.core.settings.ServerPolicy
import org.example.app.ui.theme.AppTheme
import org.junit.After
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class OnboardingRedesignTest {
    @get:Rule val rule = createComposeRule()

    @Before fun setUp() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        // "Remove animations": steps change without sliding and the welcome chat shows its last picture.
        Settings.Global.putFloat(RuntimeEnvironment.getApplication().contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
    }
    @After fun tearDown() = Dispatchers.resetMain()

    private class Expiring(val inner: SampleAccountService = SampleAccountService()) : AccountService by inner {
        override suspend fun finishSignUp() { throw AccountError.SignupExpired }
    }

    private class NoPasskeys(val inner: SampleAccountService = SampleAccountService()) : AccountService by inner {
        override val supportsPasskeys: Boolean get() = false
    }

    /** A server with invites turned off. */
    private class Open(val inner: SampleAccountService = SampleAccountService()) : AccountService by inner {
        override suspend fun connect(host: String): ServerPolicy = inner.connect(host).copy(requiresInvite = false)
    }

    private class Offline(val inner: SampleAccountService = SampleAccountService()) : AccountService by inner {
        override suspend fun connect(host: String): ServerPolicy = throw AccountError.Network
    }

    /** Linking waits for the other phone instead of approving at once, so the link screen stays up. */
    private class Waiting(val inner: SampleAccountService = SampleAccountService()) : AccountService by inner {
        override suspend fun waitForLinkApproval(): org.example.app.core.account.LinkedResult = kotlinx.coroutines.awaitCancellation()
    }

    private fun host(service: AccountService): OnboardingViewModel {
        val vm = OnboardingViewModel(service, saved = SavedStateHandle(), debounceMs = 0)
        rule.setContent { AppTheme { OnboardingHost(vm, onFinished = {}) } }
        return vm
    }

    /** Through the screens: name, then email, as a person would type them. */
    private fun typeNameAndEmail(name: String = "Asha", email: String = "asha@example.com") {
        rule.onNodeWithContentDescription("Name").performTextInput(name)
        rule.waitForIdle()
        rule.onNodeWithText("Continue").performClick()
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Email").performTextInput(email)
        rule.onNodeWithText("Continue").performClick()
        rule.waitForIdle()
    }

    @Test
    fun welcomeHasNoBackBar() {
        host(SampleAccountService())
        rule.onAllNodesWithContentDescription("Back").assertCountEquals(0)
    }

    @Test
    fun everyStepAfterWelcomeHasTheBackBarAndTheProgressLine() {
        val vm = host(SampleAccountService())
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        rule.onNodeWithContentDescription("Back").assertIsDisplayed() // invite (the sample server needs one)
        rule.onNodeWithContentDescription("Step 1 of 5").assertExists()
        vm.submitInvite(SampleAccountService.SAMPLE_INVITE_CODE); rule.waitForIdle()
        rule.onNodeWithContentDescription("Step 2 of 5").assertExists()
        typeNameAndEmail()
        rule.onNodeWithContentDescription("Step 4 of 5").assertExists() // code
        vm.verifyEmail(SampleAccountService.SAMPLE_EMAIL_CODE); rule.waitForIdle()
        rule.onNodeWithContentDescription("Step 5 of 5").assertExists() // passkey
    }

    @Test
    fun linkAndLostDeviceStepsHaveTheBackBar() {
        val vm = host(Waiting())
        vm.alreadyHaveAccount(); rule.waitForIdle()
        rule.onNodeWithContentDescription("Back").assertIsDisplayed()
        vm.noOldDevice(); rule.waitForIdle()
        rule.onNodeWithContentDescription("Back").assertIsDisplayed()
    }

    @Test
    fun backBarGoesBackOneStep() {
        val vm = host(SampleAccountService())
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        rule.onNodeWithContentDescription("Back").performClick()
        rule.waitForIdle()
        assertEquals(OnboardingStep.Welcome, vm.state.value.step)
    }

    @Test
    fun aServerWithoutInvitesNeverShowsTheInviteScreen() {
        val vm = host(Open())
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        assertEquals(OnboardingStep.Name, vm.state.value.step)
        rule.onNodeWithText("What's your name?").assertIsDisplayed()
        rule.onNodeWithText("Your invite").assertDoesNotExist()
        rule.onNodeWithContentDescription("Invite code").assertDoesNotExist()
        rule.onNodeWithContentDescription("Step 1 of 4").assertExists()
    }

    @Test
    fun aServerThatNeedsAnInviteShowsTheInviteScreen() {
        host(SampleAccountService())
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        rule.onNodeWithText("Your invite").assertIsDisplayed()
    }

    @Test
    fun offlineAtGetStartedShowsNoConnectionAboveTheButton() {
        val vm = host(Offline())
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        assertEquals(OnboardingStep.Welcome, vm.state.value.step)
        rule.onNodeWithText("No connection. Try again.").assertIsDisplayed()
        rule.onNodeWithText("Get started").assertIsDisplayed()
    }

    @Test
    fun otherServerThatNeedsAnInviteKeepsTheScreenWithAChip() {
        val vm = host(SampleAccountService())
        rule.onNodeWithText("Other server").performClick(); rule.waitForIdle()
        rule.onNodeWithText("Your server").assertIsDisplayed()
        rule.onNodeWithContentDescription("Server address").performTextInput("chat.example.net")
        rule.onNodeWithText("Continue").performClick(); rule.waitForIdle()
        assertEquals(OnboardingStep.OtherServer, vm.state.value.step)
        rule.onNodeWithText("chat.example.net").assertIsDisplayed()
        rule.onNodeWithContentDescription("Invite code").assertIsDisplayed()
        rule.onNodeWithContentDescription("Invite code").performTextInput(SampleAccountService.SAMPLE_INVITE_CODE)
        rule.onNodeWithText("Continue").performClick(); rule.waitForIdle()
        assertEquals(OnboardingStep.Name, vm.state.value.step)
    }

    @Test
    fun otherServerWithoutInvitesGoesStraightToName() {
        val vm = host(Open())
        rule.onNodeWithText("Other server").performClick(); rule.waitForIdle()
        rule.onNodeWithContentDescription("Server address").performTextInput("chat.example.net")
        rule.onNodeWithText("Continue").performClick(); rule.waitForIdle()
        assertEquals(OnboardingStep.Name, vm.state.value.step)
        rule.onNodeWithContentDescription("Invite code").assertDoesNotExist()
    }

    @Test
    fun usernameTakenAtSignUpReturnsToNameWithTheErrorUnderTheOpenUsername() {
        val inner = SampleAccountService()
        val racing = object : AccountService by inner {
            override suspend fun connect(host: String) = inner.connect(host).copy(requiresInvite = false)
            override suspend fun startSignUp(displayName: String, username: String, email: String) { throw AccountError.UsernameTaken }
        }
        val vm = host(racing)
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        typeNameAndEmail()
        assertEquals(OnboardingStep.Name, vm.state.value.step)
        rule.onNodeWithContentDescription("Username").assertIsDisplayed()
        rule.onNodeWithText("Taken").assertIsDisplayed()
    }

    @Test
    fun signupExpiredShowsStartAgainAndKeepsTheFields() {
        val inner = SampleAccountService()
        val expiring = object : AccountService by inner {
            override suspend fun connect(host: String) = inner.connect(host).copy(requiresInvite = false)
            override suspend fun finishSignUp() { throw AccountError.SignupExpired }
        }
        val vm = host(expiring)
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        typeNameAndEmail("Asha Rao")
        vm.verifyEmail(SampleAccountService.SAMPLE_EMAIL_CODE); rule.waitForIdle()
        vm.createPasskey(); rule.waitForIdle()
        rule.onNodeWithText("Sign-up expired. Start again.").assertIsDisplayed()
        rule.onNodeWithText("Start again").performClick()
        rule.waitForIdle()
        assertEquals(OnboardingStep.Email, vm.state.value.step)
        rule.onNodeWithText("asha@example.com").assertIsDisplayed()
        assertEquals("Asha Rao", vm.state.value.draft.name)
        assertEquals("asharao", vm.state.value.draft.username)
    }

    @Test
    fun passkeyStepIsSkippedWhenUnsupported() {
        val inner = SampleAccountService()
        val vm = host(object : AccountService by inner {
            override suspend fun connect(host: String) = inner.connect(host).copy(requiresInvite = false)
            override val supportsPasskeys: Boolean get() = false
        })
        rule.onNodeWithText("Get started").performClick(); rule.waitForIdle()
        typeNameAndEmail()
        vm.verifyEmail(SampleAccountService.SAMPLE_EMAIL_CODE); rule.waitForIdle()
        assertEquals(OnboardingStep.Done, vm.state.value.step)
    }

    @Test
    fun lostDeviceWithoutPasskeysOffersOnlyTheEmailCode() {
        rule.setContent {
            AppTheme {
                LostDeviceScreen(false, false, null, false, onPasskey = {}, onUseEmail = {}, onSendCode = {}, onChangeEmail = {}, onSignIn = { _, _ -> }, supportsPasskeys = false)
            }
        }
        rule.onNodeWithText("Use passkey").assertDoesNotExist()
        rule.onNodeWithText("Continue").assertIsDisplayed()
    }
}

/** From 840 dp the welcome chat stays in a leading pane for the whole sign-up and the step sits in the trailing pane. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w900dp-h700dp")
class OnboardingTwoPaneTest {
    @get:Rule val rule = createComposeRule()

    @Before fun setUp() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        Settings.Global.putFloat(RuntimeEnvironment.getApplication().contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
    }
    @After fun tearDown() = Dispatchers.resetMain()

    @Test
    fun welcomeAndNameShowInTwoPanes() {
        val vm = OnboardingViewModel(SampleAccountService(), saved = SavedStateHandle(), debounceMs = 0)
        rule.setContent { AppTheme { OnboardingHost(vm, onFinished = {}) } }
        rule.onNodeWithText("Get started").assertIsDisplayed()
        rule.onNodeWithText("Yapp").assertIsDisplayed()
        vm.getStarted(); vm.submitInvite(SampleAccountService.SAMPLE_INVITE_CODE); rule.waitForIdle()
        rule.onNodeWithText("What's your name?").assertIsDisplayed()
    }
}
