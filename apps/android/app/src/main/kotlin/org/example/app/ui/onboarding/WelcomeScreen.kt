package org.example.app.ui.onboarding

import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.TextButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Density
import kotlin.math.roundToInt
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.example.app.R
import org.example.app.core.account.AccountError
import org.example.app.core.chats.DeliveryStatus
import org.example.app.core.chats.Message
import org.example.app.core.chats.MessageContent
import org.example.app.ui.chat.MessageBubble
import org.example.app.ui.theme.appColors

/** The text and the two buttons under the picture (or beside it, in two panes). [showChat] is false when the host draws the chat itself. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun WelcomeScreen(
    canCreateAccount: Boolean,
    busy: Boolean,
    error: AccountError?,
    onGetStarted: () -> Unit,
    onHaveAccount: () -> Unit,
    onOtherServer: () -> Unit,
    showChat: Boolean = true,
) {
    val brand = stringResource(R.string.app_name)
    val title: @Composable () -> Unit = {
        Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Image(
                    painterResource(R.drawable.yapp_logo), contentDescription = null,
                    modifier = Modifier.size(40.dp).clip(RoundedCornerShape(9.dp)),
                )
                Text(
                    brand, fontSize = 34.sp, lineHeight = 40.sp, fontWeight = FontWeight.Bold, letterSpacing = (-0.4).sp,
                    color = MaterialTheme.colorScheme.onSurface, textAlign = TextAlign.Center,
                )
            }
            Text(
                stringResource(R.string.ob_welcome_line), Modifier.padding(top = 6.dp), fontSize = 16.sp, lineHeight = 22.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
            )
        }
    }
    val buttons: @Composable () -> Unit = {
        if (error != null && error != AccountError.Cancelled) ErrorLine(accountErrorText(error), Modifier.padding(bottom = 8.dp))
        if (canCreateAccount) {
            PrimaryButton(stringResource(R.string.ob_get_started), onGetStarted, busy = busy)
            // Side by side when both labels fit on one line, otherwise stacked and centred. A label never wraps.
            FlowRow(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterHorizontally),
            ) {
                WelcomeLink(stringResource(R.string.ob_have_account), onHaveAccount, enabled = !busy)
                WelcomeLink(stringResource(R.string.ob_other_server), onOtherServer, enabled = !busy)
            }
        } else {
            PrimaryButton(stringResource(R.string.ob_have_account), onHaveAccount)
        }
    }
    if (showChat) {
        WelcomeLayout(
            hero = { WelcomeChat(Modifier.fillMaxSize(), rounded = true) },
            bottom = {
                Column(Modifier.padding(horizontal = STEP_MARGIN).padding(top = 12.dp, bottom = 12.dp).navigationBarsPadding()) {
                    title()
                    Spacer(Modifier.height(28.dp))
                    buttons()
                }
            },
        )
    } else {
        // Two panes: the name, the line and the buttons, stacked and centred in the step's 360 dp column.
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(Modifier.width(360.dp)) {
                title()
                Spacer(Modifier.height(28.dp))
                buttons()
            }
        }
    }
}

/** A text button that never wraps its label. */
@Composable
private fun WelcomeLink(text: String, onClick: () -> Unit, enabled: Boolean) {
    TextButton(onClick, Modifier.heightIn(min = 48.dp), enabled = enabled) {
        Text(text, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, softWrap = false)
    }
}

/**
 * The picture takes 58% of the height; when the text and buttons need more room than the rest, the picture shrinks first.
 * The text block is centred in the space under the picture.
 */
@Composable
private fun WelcomeLayout(hero: @Composable () -> Unit, bottom: @Composable () -> Unit) {
    Layout(content = { Box { hero() }; Box { bottom() } }, modifier = Modifier.fillMaxSize()) { measurables, c ->
        val w = c.maxWidth
        val h = c.maxHeight
        val below = measurables[1].measure(Constraints(minWidth = w, maxWidth = w, minHeight = 0, maxHeight = h))
        val heroH = minOf((h * 0.58f).roundToInt(), h - below.height).coerceAtLeast(0)
        val above = measurables[0].measure(Constraints.fixed(w, heroH))
        layout(w, h) {
            above.place(0, 0)
            below.place(0, heroH + ((h - heroH - below.height) / 2).coerceAtLeast(0))
        }
    }
}

/** The sample conversation, built once; times read 18:02 and 18:03 in the phone's own clock. */
private fun sampleMessages(landed: String, finally: String, onMyWay: String): List<Message> {
    val zone = ZoneId.systemDefault()
    fun at(minute: Int) = LocalDate.now(zone).atTime(LocalTime.of(18, minute)).atZone(zone).toInstant()
    fun msg(id: String, own: Boolean, content: MessageContent, minute: Int, status: DeliveryStatus, reactions: List<String> = emptyList()) =
        Message(id, if (own) "me" else "maya", at(minute), content, status, replyToId = null, reactions = reactions)
    return listOf(
        msg("w1", false, MessageContent.Text(landed), 2, DeliveryStatus.Read),
        msg("w2", true, MessageContent.Text(finally), 2, DeliveryStatus.Sent),
        msg("w3", false, MessageContent.Voice(7.0), 2, DeliveryStatus.Read),
        msg("w4", true, MessageContent.Text(onMyWay), 3, DeliveryStatus.Sent),
    )
}

/**
 * The picture that shows the product: the chat wallpaper with a short conversation drawn by the app's own message bubbles.
 * Plays once, holds, and repeats about every ten seconds ([loop]; beside a form it plays once and holds). It pauses while the
 * screen is not visible. With animations off, or under an instrumented test, it shows the last picture and nothing moves.
 * Hidden from screen readers and from touch.
 */
@Composable
fun WelcomeChat(modifier: Modifier = Modifier, rounded: Boolean, loop: Boolean = true) {
    val colors = appColors()
    val landed = stringResource(R.string.ob_demo_landed)
    val finally = stringResource(R.string.ob_demo_finally)
    val onMyWay = stringResource(R.string.ob_demo_on_my_way)
    val base = remember(landed, finally, onMyWay) { sampleMessages(landed, finally, onMyWay) }
    val reduce = rememberReduceMotion()

    val enter = remember { List(4) { Animatable(if (reduce) 1f else 0f) } }
    var read by remember { mutableStateOf(reduce) }
    var heart by remember { mutableStateOf(reduce) }
    val pill = remember { Animatable(0f) }
    val fade = remember { Animatable(1f) }

    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(reduce, loop) {
        if (reduce) {
            enter.forEach { it.snapTo(1f) }
            read = true; heart = true
            return@LaunchedEffect
        }
        val bubbleSpring = spring<Float>(dampingRatio = 0.72f, stiffness = Spring.StiffnessMediumLow)
        // Runs only while the screen is visible: stopped when the app goes to the background, started again when it returns.
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            do {
                enter.forEach { it.snapTo(0f) }
                read = false; heart = false
                pill.snapTo(0f); fade.snapTo(1f)
                delay(300)
                launch { enter[0].animateTo(1f, bubbleSpring) }
                delay(1300)
                launch { enter[1].animateTo(1f, bubbleSpring) }
                delay(1800)
                launch { enter[2].animateTo(1f, bubbleSpring) }
                read = true
                delay(1800)
                launch { enter[3].animateTo(1f, bubbleSpring) }
                delay(1200)
                heart = true
                delay(600)
                pill.animateTo(1f, tween(500))
                delay(1900)
                if (loop) launch { fade.animateTo(0f, tween(400)) }
                pill.animateTo(0f, tween(400))
                delay(300)
            } while (loop)
        }
    }

    val shape = if (rounded) RoundedCornerShape(bottomStart = 32.dp, bottomEnd = 32.dp) else RoundedCornerShape(0.dp)
    val messages = base.mapIndexed { i, m ->
        when (i) {
            1 -> m.copy(status = if (read) DeliveryStatus.Read else DeliveryStatus.Sent)
            2 -> m.copy(reactions = if (heart) listOf("❤️") else emptyList())
            3 -> m.copy(status = if (read) DeliveryStatus.Delivered else DeliveryStatus.Sent)
            else -> m
        }
    }
    val density = LocalDensity.current
    // Larger than the real chat, as large as keeps "Finally ... in 5?" on one line at 360 dp (the phone is narrower than the pane).
    val demoScale = if (rounded) 1.04f else 1.12f
    Box(modifier.clip(shape).background(colors.chatWallpaper).clearAndSetSemantics {}) {
        // The conversation: 16 dp from the sides, drawn 12% larger, a little below the middle; if it does not fit, the top is cut.
        Box(
            Modifier.fillMaxSize().statusBarsPadding()
                .then(if (rounded) Modifier else Modifier.navigationBarsPadding().padding(bottom = 34.dp))
                .padding(horizontal = 16.dp).clipToBounds().graphicsLayer { alpha = fade.value },
        ) {
            CompositionLocalProvider(LocalDensity provides Density(density.density * demoScale, density.fontScale)) {
                BiasedColumn {
                    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy((10f / demoScale).dp)) {
                        messages.forEachIndexed { i, m ->
                            val p = enter[i].value
                            Box(
                                Modifier.graphicsLayer {
                                    alpha = p.coerceIn(0f, 1f)
                                    translationY = (1f - p) * 14.dp.toPx()
                                    val sc = 0.96f + 0.04f * p
                                    scaleX = sc; scaleY = sc
                                }.animateContentSize(),
                            ) {
                                MessageBubble(
                                    message = m, isOwn = m.senderId == "me", replyTo = null, replyAuthor = null,
                                    autoDownloads = { false }, onDownload = {}, maxWidthFraction = 0.88f,
                                )
                            }
                        }
                    }
                }
            }
        }
        CallPill(Modifier.align(Alignment.TopCenter).statusBarsPadding().padding(top = 12.dp), pill.value)
        // The picture is not touchable: a tap on the sample voice message does nothing.
        Box(
            Modifier.matchParentSize().pointerInput(Unit) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    down.consume()
                }
            },
        )
    }
}

/** Places its one child 65% of the way down the free space; when the child is taller than the space, its top is cut instead. */
@Composable
private fun BiasedColumn(content: @Composable () -> Unit) {
    Layout(content, Modifier.fillMaxSize()) { measurables, c ->
        val p = measurables.first().measure(Constraints(minWidth = c.maxWidth, maxWidth = c.maxWidth, minHeight = 0, maxHeight = Constraints.Infinity))
        layout(c.maxWidth, c.maxHeight) {
            val free = c.maxHeight - p.height
            p.place(0, if (free < 0) free else (free * 0.65f).roundToInt())
        }
    }
}

/** "Maya is calling" with a round green call button; slides down from above the top edge and back. */
@Composable
private fun CallPill(modifier: Modifier, shown: Float) {
    Surface(
        modifier.graphicsLayer {
            translationY = -(1f - shown) * 160.dp.toPx()
            alpha = if (shown <= 0f) 0f else 1f
        },
        shape = RoundedCornerShape(22.dp), color = MaterialTheme.colorScheme.background, shadowElevation = 6.dp,
    ) {
        Row(
            Modifier.padding(start = 14.dp, top = 7.dp, end = 8.dp, bottom = 7.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(stringResource(R.string.ob_demo_calling), fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurface)
            Box(Modifier.size(32.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primary), contentAlignment = Alignment.Center) {
                Icon(painterResource(R.drawable.ic_call), contentDescription = null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onPrimary)
            }
        }
    }
}
