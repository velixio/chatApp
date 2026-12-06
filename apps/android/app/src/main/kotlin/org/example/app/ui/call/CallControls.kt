package org.example.app.ui.call

import androidx.compose.animation.Crossfade
import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalHapticFeedback
import org.example.app.ui.theme.Haptics
import org.example.app.ui.theme.Motion
import org.example.app.ui.theme.pressScale
import org.example.app.ui.theme.rememberReduceMotion
import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.unit.dp
import org.example.app.R
import org.example.app.core.calls.CallState

/** Wider than tall: the call screens put their controls along the short edge. */
@Composable
internal fun isLandscape(): Boolean = LocalConfiguration.current.let { it.screenWidthDp > it.screenHeightDp }

internal val EndRed = Color(0xFFE5484D)

/** Speaker (Flip on video), Mute, Video, Data, End. */
@Composable
fun CallControls(
    call: CallState,
    onSpeaker: () -> Unit,
    onFlip: () -> Unit,
    onMute: () -> Unit,
    onVideo: () -> Unit,
    onData: () -> Unit,
    onEnd: () -> Unit,
    modifier: Modifier = Modifier,
    /** Flip camera shows only once a camera exists; until then the video call has no such control. */
    canFlip: Boolean = false,
    /** Landscape: one column along the end edge instead of a row along the bottom. */
    vertical: Boolean = false,
) {
    @Composable
    fun controls(item: () -> Modifier) {
        if (call.isVideoOn) {
            if (canFlip) CallControl(stringResource(R.string.call_ctrl_flip), R.drawable.ic_sync, onClick = onFlip, modifier = item())
        } else {
            CallControl(stringResource(R.string.call_ctrl_speaker), R.drawable.ic_volume_up, isOn = call.isSpeakerOn, onClick = onSpeaker, modifier = item(), toggle = true)
        }
        CallControl(
            stringResource(if (call.isMuted) R.string.call_ctrl_unmute else R.string.call_ctrl_mute),
            if (call.isMuted) R.drawable.ic_mic_off else R.drawable.ic_mic,
            isOn = call.isMuted, onClick = onMute, modifier = item(), toggle = true,
        )
        CallControl(
            stringResource(R.string.call_ctrl_video),
            if (call.isVideoOn) R.drawable.ic_videocam else R.drawable.ic_videocam_off,
            isOn = call.isVideoOn, onClick = onVideo, modifier = item(), toggle = true,
        )
        CallControl(stringResource(R.string.call_ctrl_data), R.drawable.ic_data_usage, onClick = onData, modifier = item())
        CallControl(stringResource(R.string.call_ctrl_end), R.drawable.ic_call_end, tint = EndRed, onClick = onEnd, modifier = item(), buttonSize = 64.dp)
    }
    if (vertical) {
        // Landscape: the controls run along the short edge, and scroll when the window is too short for all five.
        Surface(modifier.fillMaxHeight(), shape = MaterialTheme.shapes.extraLarge, color = MaterialTheme.colorScheme.surfaceContainerHigh.copy(alpha = 0.85f)) {
            Column(
                Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 8.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) { controls { Modifier } }
        }
    } else {
        Surface(modifier.fillMaxWidth(), shape = MaterialTheme.shapes.extraLarge, color = MaterialTheme.colorScheme.surfaceContainerHigh.copy(alpha = 0.85f)) {
            Row(Modifier.padding(horizontal = 6.dp, vertical = 12.dp), horizontalArrangement = Arrangement.SpaceEvenly) {
                controls { Modifier.weight(1f) }
            }
        }
    }
}

/** A round button with its label underneath. One TalkBack element, labelled with the visible text. */
@Composable
fun CallControl(
    label: String,
    @DrawableRes icon: Int,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    isOn: Boolean = false,
    tint: Color? = null,
    buttonSize: androidx.compose.ui.unit.Dp = 56.dp,
    /** A button that switches something on or off (mute, speaker, camera): it gives a light tap, and its icon and fill change quickly. */
    toggle: Boolean = false,
) {
    val reduce = rememberReduceMotion()
    val haptic = LocalHapticFeedback.current
    val press = remember { MutableInteractionSource() }
    val fillTarget = tint ?: if (isOn) Color.White else Color.White.copy(alpha = 0.20f)
    val fill by animateColorAsState(fillTarget, Motion.quick(reduce), label = "callFill")
    val content by animateColorAsState(if (tint == null && isOn) Color.Black else Color.White, Motion.quick(reduce), label = "callIcon")
    val act = { if (toggle) Haptics.toggle(haptic, !isOn); onClick() }
    Column(
        modifier
            .defaultMinSize(minHeight = 48.dp)
            .pressScale(press, 0.94f)
            .clip(MaterialTheme.shapes.medium)
            .clickable(interactionSource = press, indication = LocalIndication.current, role = Role.Button, onClick = act)
            .clearAndSetSemantics {
                contentDescription = label
                role = Role.Button
                selected = isOn
                onClick { act(); true }
            },
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Box(Modifier.size(buttonSize).background(fill, CircleShape), contentAlignment = Alignment.Center) {
            // Mic and mic-off, camera and camera-off turn into each other with a quick cross-fade.
            Crossfade(icon, animationSpec = Motion.quick(reduce), label = "callIconSwap") { res ->
                Icon(painterResource(res), contentDescription = null, tint = content)
            }
        }
        Text(label, style = MaterialTheme.typography.labelMedium, color = Color.White, maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
    }
}
