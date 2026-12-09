package org.example.app.ui.call

import androidx.compose.animation.core.Animatable
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalHapticFeedback
import org.example.app.ui.theme.Haptics
import org.example.app.ui.theme.Motion
import org.example.app.ui.theme.rememberReduceMotion
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import android.app.Activity
import android.content.ContextWrapper
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import org.example.app.R
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.CallPhase
import org.example.app.core.calls.CallQuality
import org.example.app.core.calls.CallState
import org.example.app.core.calls.VideoHint
import org.example.app.calls.android.media.CallVideo
import org.example.app.core.calls.SimulatedNetwork
import org.example.app.ui.Avatar
import org.example.app.ui.DataText
import org.example.app.ui.dataUsedText
import org.example.app.ui.keyString
import org.example.app.ui.theme.BaselineDark
import org.example.app.ui.theme.AppTypography

/** The call screens ignore the system light or dark setting: always dark, like the iPhone ones. */
@Composable
fun CallTheme(onResolved: (ColorScheme) -> Unit = {}, content: @Composable () -> Unit) {
    LightStatusBarIcons()
    val colors = BaselineDark.copy(
        background = Color(0xFF0B0D1C),
        surface = Color(0xFF14172B),
        surfaceContainerHigh = Color(0xFF232844),
        onBackground = Color.White,
        onSurface = Color.White,
    )
    onResolved(colors)
    MaterialTheme(colorScheme = colors, typography = AppTypography, content = content)
}

/** Dark backdrop, so the status bar icons must be light while a call screen shows; restores the previous look after. */
@Composable
internal fun LightStatusBarIcons() {
    val view = LocalView.current
    if (view.isInEditMode) return
    DisposableEffect(view) {
        val window = generateSequence(view.context) { (it as? ContextWrapper)?.baseContext }
            .filterIsInstance<Activity>().firstOrNull()?.window
        if (window == null) return@DisposableEffect onDispose {}
        val controller = WindowCompat.getInsetsController(window, view)
        val previous = controller.isAppearanceLightStatusBars
        controller.isAppearanceLightStatusBars = false
        onDispose { controller.isAppearanceLightStatusBars = previous }
    }
}

/** Blocks touches from reaching whatever is under a call screen, and owns system Back (see [CallBackHandler]). */
internal fun Modifier.consumeTouches(): Modifier = pointerInput(Unit) {
    awaitPointerEventScope { while (true) awaitPointerEvent().changes.forEach { it.consume() } }
}

/** A call screen is not a back-stack entry: Back never reaches the chat under it. [onMinimise] is null until an in-call banner exists. */
@Composable
internal fun CallBackHandler(onMinimise: (() -> Unit)?) {
    BackHandler { onMinimise?.invoke() }
}

/** The one-second tick of the sample call clock. Tests inject their own. */
fun interface CallClock {
    suspend fun awaitNextSecond()
}

object SystemCallClock : CallClock {
    override suspend fun awaitNextSecond() = delay(1_000)
}

internal val ALWAYS_OFF = kotlinx.coroutines.flow.MutableStateFlow(false)
private val ALWAYS_ON = kotlinx.coroutines.flow.MutableStateFlow(true)

private val CallBackdrop = Brush.verticalGradient(listOf(Color(0xFF2A3560), Color(0xFF11142B), Color(0xFF070914)))

/**
 * In-app call screen: audio or video, network and data pills, banner, controls. The sample clock ticks once a second
 * only while the screen is on and visible (`ticking`), and stops when the call has ended.
 */
@Composable
fun CallScreen(
    viewModel: CallViewModel,
    modifier: Modifier = Modifier,
    ticking: Boolean = true,
    clock: CallClock = SystemCallClock,
    /** Null: flip shows when the live session reports more than one camera. */
    canFlipCamera: Boolean? = null,
    /** Null: the system's camera permission. */
    cameraAccess: CameraAccess? = null,
    onMinimise: (() -> Unit)? = null,
    onThemeResolved: (ColorScheme) -> Unit = {},
) {
    CallTheme(onResolved = onThemeResolved) {
        val call by viewModel.call.collectAsStateWithLifecycle()
        val current = call ?: return@CallTheme
        var showData by rememberSaveable { mutableStateOf(false) }
        val reduce = rememberReduceMotion()
        val haptic = LocalHapticFeedback.current
        val fade = remember { Animatable(1f) }
        CallBackHandler(onMinimise)
        val surface by CallVideo.surface.collectAsStateWithLifecycle()
        val remoteOn by (surface?.remoteVideoOn ?: ALWAYS_OFF).collectAsStateWithLifecycle()
        val camera = CameraGate(viewModel, current, surface, cameraAccess ?: rememberSystemCameraAccess())

        if (ticking) {
            val lifecycle = LocalLifecycleOwner.current.lifecycle
            val live = !current.isEnded
            LaunchedEffect(lifecycle, live) {
                if (!live) return@LaunchedEffect
                lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                    while (true) {
                        clock.awaitNextSecond()
                        viewModel.tick()
                    }
                }
            }
            // A finished call stays up for a moment so the last banner can be read, then fades out over 200 ms.
            LaunchedEffect(current.isEnded) {
                if (current.isEnded) {
                    Haptics.ended(haptic)
                    delay(2_000L - Motion.STANDARD_MS)
                    fade.animateTo(0f, Motion.standard(reduce))
                    viewModel.dismissEnded()
                }
            }
            // The call went from connecting to connected: one tap.
            val connected = current.phase == CallPhase.Active
            LaunchedEffect(connected) { if (connected) Haptics.connected(haptic) }
        }

        Box(modifier.fillMaxSize().graphicsLayer { alpha = fade.value }.background(CallBackdrop).consumeTouches()) {
            val landscape = isLandscape()
            val controls: @Composable (Boolean) -> Unit = { vertical ->
                CallControls(
                    current,
                    onSpeaker = viewModel::toggleSpeaker,
                    canFlip = canFlipCamera ?: ((surface?.cameraCount ?: 0) > 1),
                    onFlip = { surface?.flipCamera() },
                    onMute = viewModel::toggleMute,
                    onVideo = viewModel::toggleVideo,
                    onData = { showData = true },
                    onEnd = viewModel::hangUp,
                    vertical = vertical,
                )
            }
            val stage: @Composable ColumnScope.() -> Unit = {
                AnimatedVisibility(
                    visible = VideoHint.visibleBanner(current) != null,
                    enter = fadeIn() + expandVertically(),
                    exit = fadeOut() + shrinkVertically(),
                ) {
                    // Keep the last banner while it animates out.
                    val shown = VideoHint.visibleBanner(current)
                    val banner = remember(shown) { shown }
                    banner?.let { CallBannerView(it, Modifier.padding(bottom = 8.dp)) }
                }
                camera.message?.let {
                    Text(it, Modifier.fillMaxWidth().padding(bottom = 8.dp), style = MaterialTheme.typography.bodyMedium, color = Color.White, textAlign = TextAlign.Center)
                }
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    if (current.isVideoOn || remoteOn) {
                        val live = surface
                        val front by (live?.frontCamera ?: ALWAYS_ON).collectAsStateWithLifecycle()
                        VideoStage(
                            remote = live?.remote, local = live?.local, avatarName = viewModel.contactName(current), avatarKey = current.contactId,
                            egl = live?.eglContext, remoteVideoOn = remoteOn, mirrorLocal = front, localVideoOn = current.isVideoOn,
                        )
                        Column(Modifier.align(Alignment.TopCenter).padding(top = 8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                            Text(viewModel.contactName(current), style = MaterialTheme.typography.titleLarge, color = Color.White, textAlign = TextAlign.Center)
                            StatusLine(current.phase, statusText(current), MaterialTheme.typography.titleSmall, Color.White.copy(alpha = 0.8f))
                            VideoHintLine(current, MaterialTheme.typography.bodyMedium, Color.White.copy(alpha = 0.8f))
                        }
                    } else {
                        AudioStage(current, viewModel.contactName(current), modeText(viewModel, current), compact = landscape)
                    }
                }
                if (viewModel.showSimulator) SimulateMenu(viewModel, Modifier.align(Alignment.CenterHorizontally).padding(bottom = 8.dp))
            }
            val inset = Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing).padding(horizontal = 14.dp, vertical = 12.dp)
            if (landscape) {
                // The controls run along the short edge (the end side), the stage takes the rest.
                Row(inset, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Column(Modifier.weight(1f).fillMaxHeight()) { stage() }
                    controls(true)
                }
            } else {
                Column(inset) {
                    stage()
                    controls(false)
                }
            }
        }

        if (showData) {
            DataModeSheet(
                options = viewModel.sheetOptions(current),
                onSelect = { viewModel.setMode(it); showData = false },
                onDismiss = { showData = false },
            )
        }
    }
}

/** "Auto · Data saver" when automatic, otherwise the mode in use. */
@Composable
private fun modeText(viewModel: CallViewModel, call: CallState): String {
    val mode = keyString(org.example.app.core.calls.DataModeInfo.titleKey(call.effectiveMode))
    return if (viewModel.isAuto(call)) stringResource(R.string.call_mode_pill_auto, stringResource(R.string.mode_auto), mode) else mode
}

@Composable
private fun statusText(call: CallState): String = when (val phase = call.phase) {
    CallPhase.Connecting -> stringResource(R.string.call_connecting)
    CallPhase.Ringing -> stringResource(if (call.calleeRinging) R.string.call_ringing else R.string.call_calling)
    CallPhase.Incoming -> stringResource(R.string.call_incoming)
    CallPhase.Active, CallPhase.Reconnecting -> DataText.clock(call.elapsed)
    is CallPhase.Ended -> when (phase.reason) {
        // The banner already says "Call ended: connection lost".
        CallEndReason.HungUp, CallEndReason.ConnectionLost -> stringResource(R.string.call_ended)
        CallEndReason.Declined -> stringResource(R.string.call_declined)
        CallEndReason.Missed -> stringResource(R.string.call_no_answer)
        CallEndReason.AnsweredElsewhere -> stringResource(R.string.call_answered_elsewhere)
        CallEndReason.Failed, CallEndReason.Unavailable, CallEndReason.AccountSuspended -> stringResource(R.string.call_failed)
    }
}

/** Why the camera is off, under the name; nothing when no hint applies. */
@Composable
private fun VideoHintLine(call: CallState, style: androidx.compose.ui.text.TextStyle, color: Color) {
    val hint = VideoHint.of(call) ?: return
    Text(
        keyString(hint.textKey), Modifier.padding(horizontal = 24.dp).semantics { liveRegion = LiveRegionMode.Polite },
        style = style, color = color, textAlign = TextAlign.Center,
    )
}

@Composable
private fun AudioStage(call: CallState, name: String, modeText: String, compact: Boolean = false) {
    val colorKey = call.contactId
    Column(
        Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(top = if (compact) 8.dp else 40.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(Modifier.padding(bottom = 8.dp).ringingRings(call.phase == CallPhase.Ringing)) { Avatar(name, size = 144.dp, colorKey = colorKey) }
        Text(name, style = MaterialTheme.typography.headlineMedium, color = Color.White, textAlign = TextAlign.Center)
        StatusLine(call.phase, statusText(call), MaterialTheme.typography.titleMedium, Color.White.copy(alpha = 0.7f))
        VideoHintLine(call, MaterialTheme.typography.bodyMedium, Color.White.copy(alpha = 0.7f))
        Row(Modifier.padding(top = 14.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            val quality = keyString(call.quality.titleKey)
            val a11y = stringResource(R.string.call_network_a11y, quality)
            Pill(Modifier.semantics(mergeDescendants = true) { contentDescription = a11y }) {
                SignalBars(if (call.quality == CallQuality.Good) 3 else 1)
                Text(quality, style = MaterialTheme.typography.labelLarge, color = Color.White)
            }
            Pill { Text(modeText, style = MaterialTheme.typography.labelLarge, color = Color.White) }
        }
        Pill { Text(dataUsedText(call.bytesUsed), style = MaterialTheme.typography.labelLarge, color = Color.White.copy(alpha = 0.85f)) }
    }
}

@Composable
private fun Pill(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Surface(modifier, shape = CircleShape, color = Color.White.copy(alpha = 0.14f)) {
        Row(Modifier.padding(horizontal = 12.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            content()
        }
    }
}

@Composable
private fun SignalBars(level: Int) {
    Row(verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        for (i in 0 until 4) {
            Box(Modifier.width(3.dp).height((4 + i * 3).dp).background(if (i < level) Color(0xFF4CD964) else Color.White.copy(alpha = 0.3f), RoundedCornerShape(1.dp)))
        }
    }
}

/** Sample build only: plays network conditions. */
@Composable
private fun SimulateMenu(viewModel: CallViewModel, modifier: Modifier = Modifier) {
    var open by rememberSaveable { mutableStateOf(false) }
    Box(modifier) {
        IconButton(onClick = { open = true }) {
            Icon(painterResource(R.drawable.ic_sync), contentDescription = stringResource(R.string.call_simulate), tint = Color.White)
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            @Composable fun item(label: Int, action: () -> Unit) = DropdownMenuItem(text = { Text(stringResource(label)) }, onClick = { open = false; action() }, modifier = Modifier.semantics { role = Role.Button })
            item(R.string.call_simulate_good) { viewModel.simulate(SimulatedNetwork.Good) }
            item(R.string.call_simulate_weak) { viewModel.simulate(SimulatedNetwork.Weak) }
            item(R.string.call_simulate_very_weak) { viewModel.simulate(SimulatedNetwork.VeryWeak) }
            item(R.string.call_simulate_lost) { viewModel.simulate(SimulatedNetwork.Lost) }
            item(R.string.call_simulate_advance) { viewModel.advance(10.0) }
        }
    }
}
