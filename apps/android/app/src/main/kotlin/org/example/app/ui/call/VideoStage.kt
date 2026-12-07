package org.example.app.ui.call

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.VectorConverter
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import kotlin.math.roundToInt
import kotlinx.coroutines.launch
import org.example.app.ui.theme.Motion
import org.example.app.ui.theme.rememberReduceMotion
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import org.example.app.R
import org.example.app.calls.android.media.VideoFeed
import org.example.app.ui.Avatar
import org.webrtc.EglBase
import org.webrtc.RendererCommon
import org.webrtc.SurfaceViewRenderer

/** The four places the small picture rests in. [end] is the trailing side: the right in left-to-right, the left in right-to-left. */
enum class TileCorner(val top: Boolean, val end: Boolean) {
    TopStart(true, false), TopEnd(true, true), BottomStart(false, false), BottomEnd(false, true),
}

/** The corner nearest to [center] (a point inside a [box]-sized stage). */
internal fun nearestCorner(center: Offset, box: Size, rtl: Boolean): TileCorner {
    val top = center.y < box.height / 2f
    val right = center.x >= box.width / 2f
    return TileCorner.entries.first { it.top == top && it.end == (right != rtl) }
}

/** Top-left point of a [tile]-sized picture resting in [corner] of a [box]-sized stage. */
internal fun tileOrigin(corner: TileCorner, box: Size, tile: Size, margin: Float, topMargin: Float, rtl: Boolean): Offset {
    val right = corner.end != rtl
    val x = if (right) box.width - tile.width - margin else margin
    val y = if (corner.top) topMargin else box.height - tile.height - margin
    return Offset(x.coerceAtLeast(0f), y.coerceAtLeast(0f))
}

private val TileWidth = 84.dp
private val TileHeight = 120.dp
private val TileMargin = 12.dp

/** Clears the name and status lines the call screen draws over the top of the stage. */
private val TileTopMargin = 48.dp

private fun TileCorner.label(): Int = when (this) {
    TileCorner.TopStart -> R.string.call_tile_move_top_start
    TileCorner.TopEnd -> R.string.call_tile_move_top_end
    TileCorner.BottomStart -> R.string.call_tile_move_bottom_start
    TileCorner.BottomEnd -> R.string.call_tile_move_bottom_end
}

/**
 * The call's video: one picture full screen, the other in a small tile that can be dragged (it settles in the nearest
 * corner) and tapped (the two pictures swap). By default the other person is large and you are in the tile; the tile
 * only exists while your own video is on ([localVideoOn]). Where a picture has no video (before the first remote frame,
 * after the other side turns video off, [remoteVideoOn] false) the contact's avatar is shown instead (as on iPhone).
 * [remote] and [local] are null where there is no media session (sample data): the avatar and a plain tile show.
 * Each renderer is initialised with the session's [egl] context and released when it leaves the screen. The stage is
 * laid out inside the call screen's safe area, between the banner and the controls.
 */
@Composable
fun VideoStage(
    remote: VideoFeed?,
    local: VideoFeed?,
    avatarName: String,
    modifier: Modifier = Modifier,
    egl: EglBase.Context? = null,
    remoteVideoOn: Boolean = remote != null,
    mirrorLocal: Boolean = true,
    avatarKey: String? = null,
    localVideoOn: Boolean = true,
) {
    val remoteLabel = stringResource(R.string.call_remote_video)
    val selfLabel = stringResource(R.string.call_self_video)
    val switchLabel = stringResource(R.string.call_tile_switch)
    var swappedRaw by rememberSaveable { mutableStateOf(false) }
    var corner by rememberSaveable { mutableStateOf(TileCorner.TopEnd) }
    val swapped = swappedRaw && localVideoOn
    val reduce = rememberReduceMotion()
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current

    @Composable
    fun selfPicture(mod: Modifier, overlay: Boolean) {
        Box(mod) {
            if (local != null && egl != null) FeedView(local, egl, mirror = mirrorLocal, overlay = overlay, Modifier.fillMaxSize())
        }
    }

    @Composable
    fun remotePicture(mod: Modifier, overlay: Boolean, avatarSize: Dp) {
        Box(mod, contentAlignment = Alignment.Center) {
            if (remote != null && egl != null && remoteVideoOn) FeedView(remote, egl, mirror = false, overlay = overlay, Modifier.fillMaxSize())
            else Avatar(avatarName, size = avatarSize, colorKey = avatarKey)
        }
    }

    BoxWithConstraints(modifier.fillMaxSize().testTag("videoStage")) {
        val box = with(density) { Size(maxWidth.toPx(), maxHeight.toPx()) }
        val tile = with(density) { Size(TileWidth.toPx(), TileHeight.toPx()) }
        val margin = with(density) { TileMargin.toPx() }
        val topMargin = with(density) { TileTopMargin.toPx() }
        val origin = { c: TileCorner -> tileOrigin(c, box, tile, margin, topMargin, rtl) }
        val position = remember { Animatable(origin(corner), Offset.VectorConverter) }
        val latestBox by rememberUpdatedState(box)
        val latestRtl by rememberUpdatedState(rtl)
        val latestOrigin by rememberUpdatedState(origin)
        val latestReduce by rememberUpdatedState(reduce)

        fun settle(c: TileCorner) {
            corner = c
            scope.launch { position.animateTo(latestOrigin(c), Motion.standard(latestReduce)) }
        }
        fun settleNearest() = settle(nearestCorner(position.value + Offset(tile.width / 2f, tile.height / 2f), latestBox, latestRtl))
        // The stage changed size (rotation, a banner came or went): follow the corner.
        LaunchedEffect(box, rtl) { position.animateTo(origin(corner), Motion.standard(reduce)) }

        // Large picture. Its renderer is not a media overlay, so the tile draws above it.
        if (swapped) {
            selfPicture(Modifier.fillMaxSize().testTag("video_large_self").semantics { contentDescription = selfLabel }, overlay = false)
        } else {
            val shown = remote != null && egl != null && remoteVideoOn
            remotePicture(
                Modifier.fillMaxSize().testTag("video_large_remote").then(if (shown) Modifier.semantics { contentDescription = remoteLabel } else Modifier),
                overlay = false, avatarSize = 160.dp,
            )
        }

        if (localVideoOn) {
            val tileLabel = if (swapped) remoteLabel else selfLabel
            val actions = TileCorner.entries.filter { it != corner }.map { c ->
                CustomAccessibilityAction(stringResource(c.label())) { settle(c); true }
            }
            val tileModifier = Modifier
                .offset { IntOffset(position.value.x.roundToInt(), position.value.y.roundToInt()) }
                .size(width = TileWidth, height = TileHeight)
                .clip(RoundedCornerShape(16.dp))
                .background(Brush.verticalGradient(listOf(Color.Gray, Color(0x663B6FD8))))
                .testTag(if (swapped) "video_tile_remote" else "video_tile_self")
                .pointerInput(Unit) {
                    detectDragGestures(onDragEnd = { settleNearest() }, onDragCancel = { settleNearest() }) { change, drag ->
                        change.consume()
                        scope.launch { position.snapTo(position.value + drag) }
                    }
                }
                .clickable(onClickLabel = switchLabel, role = Role.Button) { swappedRaw = !swappedRaw }
                .semantics { contentDescription = tileLabel; customActions = actions }
            if (swapped) remotePicture(tileModifier, overlay = true, avatarSize = 48.dp)
            else selfPicture(tileModifier, overlay = true)
        }
    }
}

/**
 * One [SurfaceViewRenderer] on a [VideoFeed]. The renderer is made once per feed, inside the view's factory (so what is
 * on screen is what is attached), and detached and released when the view is released: the screen goes, the call ends,
 * or the composition is abandoned. The feed and its role (large or tile) key the renderer: a swap makes new ones, so each has the right z-order. A new [egl] object on a recomposition does not make another renderer.
 */
@Composable
internal fun FeedView(feed: VideoFeed, egl: EglBase.Context, mirror: Boolean, overlay: Boolean, modifier: Modifier) {
    key(feed, overlay) {
        AndroidView(
            factory = { context ->
                SurfaceViewRenderer(context).apply {
                    init(egl, null)
                    setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FILL)
                    setEnableHardwareScaler(true)
                    setZOrderMediaOverlay(overlay)
                    feed.attach(this)
                }
            },
            modifier = modifier,
            onRelease = {
                feed.detach(it)
                it.release()
            },
            update = { it.setMirror(mirror) },
        )
    }
}
