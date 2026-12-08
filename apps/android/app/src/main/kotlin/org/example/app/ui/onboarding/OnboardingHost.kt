package org.example.app.ui.onboarding

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import org.example.app.R
import org.example.app.core.account.OnboardingStep
import org.example.app.core.account.SignUpProgress
import org.example.app.core.layout.PaneLayout
import org.example.app.ui.qr.PermissionedQrScanner

/**
 * Shows the screen for the view model's current step; [onFinished] runs once the account is ready. From 840 dp the welcome chat stays in a leading pane for the whole sign-up and
 * the step sits in the trailing one.
 */
@Composable
fun OnboardingHost(vm: OnboardingViewModel, onFinished: () -> Unit) {
    val state by vm.state.collectAsStateWithLifecycle()
    LaunchedEffect(state.step) { if (state.step == OnboardingStep.Done) onFinished() }
    BackHandler(enabled = state.step != OnboardingStep.Welcome && state.step != OnboardingStep.Done) { vm.back() }
    // The link code is shown from the moment the screen opens, and only while it is the current step.
    // Opening the screen again (rotation) keeps the code that is already there.
    LaunchedEffect(state.step) { if (state.step == OnboardingStep.LinkDevice) vm.ensureLinking() }

    val wide = PaneLayout.forWidth(LocalConfiguration.current.screenWidthDp) == PaneLayout.TwoPane
    Row(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background).imePadding()) {
        if (wide) WelcomeChat(Modifier.width(380.dp).fillMaxHeight(), rounded = false, loop = false)
        Box(Modifier.weight(1f).fillMaxHeight()) {
            StepBar(state.step, state.progress, vm::back)
            StepContent(state, vm, showChatInWelcome = !wide)
        }
    }
}

/** Back and, on the sign-up steps, a thin line showing how far along this person's path they are. */
@Composable
private fun StepBar(step: OnboardingStep, progress: SignUpProgress?, onBack: () -> Unit) {
    val visible = progress != null || step == OnboardingStep.LinkDevice || step == OnboardingStep.LostDevice
    if (!visible) return
    val reduce = rememberReduceMotion()
    val fraction = animatedProgress(progress?.fraction ?: 0f, reduce)
    Row(
        Modifier.fillMaxWidth().statusBarsPadding().height(STEP_BAR_HEIGHT).padding(start = 10.dp, end = STEP_MARGIN),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onBack) {
            Icon(
                painterResource(R.drawable.ic_back), contentDescription = stringResource(R.string.back),
                tint = MaterialTheme.colorScheme.onSurface,
            )
        }
        if (progress != null) {
            val description = stringResource(R.string.ob_progress, progress.index, progress.total)
            Box(
                Modifier.padding(start = 6.dp).weight(1f).height(4.dp).clip(RoundedCornerShape(2.dp))
                    .background(MaterialTheme.colorScheme.outlineVariant)
                    .semantics { contentDescription = description },
            ) {
                Box(Modifier.fillMaxHeight().fillMaxWidth(fraction).clip(RoundedCornerShape(2.dp)).background(MaterialTheme.colorScheme.primary))
            }
        }
    }
}

@Composable
private fun StepContent(state: OnboardingUiState, vm: OnboardingViewModel, showChatInWelcome: Boolean) {
    val reduce = rememberReduceMotion()
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    AnimatedContent(
        targetState = state.step,
        modifier = Modifier.fillMaxSize(),
        transitionSpec = {
            if (reduce) {
                EnterTransition.None togetherWith ExitTransition.None
            } else {
                // Forward comes in from the trailing edge; back goes the other way.
                val dir = (if (state.backward) -1 else 1) * (if (rtl) -1 else 1)
                (slideInHorizontally(tween(320)) { dir * it / 4 } + fadeIn(tween(260))) togetherWith
                    (slideOutHorizontally(tween(320)) { -dir * it / 4 } + fadeOut(tween(160)))
            }
        },
        label = "step",
    ) { step ->
        when (step) {
            OnboardingStep.Welcome -> WelcomeScreen(state.canCreateAccount, state.busy, state.error, vm::getStarted, vm::alreadyHaveAccount, vm::otherServer, showChat = showChatInWelcome)
            OnboardingStep.Invite -> InviteScreen(state.inviteServer, false, state.error, state.notInviteLink, state.busy, vm::submitInvite, vm::clearError, vm::clearInviteServer)
            OnboardingStep.OtherServer -> InviteScreen(state.inviteServer, true, state.error, state.notInviteLink, state.busy, vm::submitOtherServer, vm::clearError, vm::clearInviteServer)
            OnboardingStep.Name -> NameScreen(state.draft, state.usernameCheck, state.error, vm::nameChanged, vm::usernameChanged, vm::submitName, state.photoRejected, vm::photoPicked, vm::removePhoto)
            OnboardingStep.Email -> EmailScreen(state.draft.email, state.error, state.busy, vm::emailChanged, vm::submitEmail)
            OnboardingStep.VerifyEmail -> VerifyEmailScreen(state.draft.email.trim(), state.error, state.busy, vm::startAgain, vm::back, state.failures, vm::verifyEmail)
            OnboardingStep.CreatePasskey -> PasskeyScreen(state.supportsPasskeys, state.error, state.busy, vm::createPasskey, vm::useEmailCodeInstead, vm::startAgain)
            OnboardingStep.LinkDevice -> LinkDeviceScreen(
                state.serverHost, state.customServer, state.linkCode, state.linkExpired, state.error, state.canCreateAccount,
                onNewCode = vm::startLinking, onChangeServer = vm::changeLinkServer, onNoOldDevice = vm::noOldDevice,
            )
            OnboardingStep.LostDevice -> LostDeviceScreen(
                state.recoveryCodeSent, state.emailEntry, state.error, state.busy, vm::signInWithPasskey, vm::useEmailCode,
                vm::sendRecoveryCode, vm::changeRecoveryEmail, vm::recover, state.supportsPasskeys, state.failures,
            )
            OnboardingStep.Done -> {}
        }
    }
}

/**
 * Approving phone: scan the new device's code, show who is asking, approve. [scanner] is the camera view
 * (a fake in tests). The biometric check runs once, inside the service's `approveLink`.
 */
@Composable
fun LinkApprovalFlow(
    vm: LinkApprovalViewModel,
    onDone: () -> Unit,
    scanner: @Composable (onResult: (String) -> Unit) -> Unit = { PermissionedQrScanner(it) },
) {
    val state by vm.state.collectAsStateWithLifecycle()
    LaunchedEffect(state.approved) { if (state.approved) onDone() }
    val request = state.request
    if (request == null) {
        Scaffold { padding ->
            Column(Modifier.padding(padding).fillMaxSize()) {
                Text(stringResource(R.string.link_scan_title), Modifier.padding(16.dp), style = MaterialTheme.typography.titleMedium)
                AccountErrorText(state.error, Modifier.padding(horizontal = 16.dp))
                // A new scanner for each rejected code, so the person can try again.
                Box(Modifier.weight(1f)) { key(state.rejections) { scanner(vm::scanned) } }
            }
        }
    } else {
        Scaffold { padding ->
            Box(Modifier.padding(padding)) {
                LinkApprovalScreen(request, state.error, state.busy, vm::approve, onCancel = { vm.reset(); onDone() })
            }
        }
    }
}
