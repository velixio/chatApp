package org.example.app.ui.media

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.example.app.R
import org.example.app.core.profile.FullPhotoPixels
import org.example.app.core.profile.FullPhotoSource
import org.example.app.profile.ProfilePhoto

/** Test tags of the profile photo viewer. */
const val PROFILE_VIEWER_TAG = "profile-photo-viewer"
const val PROFILE_VIEWER_RETRY_TAG = "profile-photo-retry"

/** The longest side the viewer decodes the full photo at (the photo is at most 1,600 px; this only bounds a bad file). */
private const val FULL_DECODE_MAX_SIDE = 2_048

/**
 * A person's profile photo full screen: black background, pinch and double-tap zoom, a Close button, the name as the
 * title. With a full-size copy ([source]) it shows the cached photo at once; otherwise the small photo [small] enlarged
 * with a progress indicator while [load] downloads it (checked and stored by the store), then swaps in the full photo.
 * On failure the small photo stays, with "Couldn't load the full photo" and "Try again". Without a [source] only the
 * small photo is shown.
 *
 * [cached] must not touch the network; [load] returns the verified JPEG or null. Both run off the main thread.
 */
@Composable
fun ProfilePhotoViewer(
    name: String,
    small: ByteArray?,
    source: FullPhotoSource?,
    cached: (FullPhotoSource) -> ByteArray?,
    load: suspend (FullPhotoSource) -> ByteArray?,
    onDismiss: () -> Unit,
) {
    var full by remember { mutableStateOf<Bitmap?>(null) }
    var thumb by remember { mutableStateOf<Bitmap?>(null) }
    var loading by remember { mutableStateOf(source != null) }
    var failed by remember { mutableStateOf(false) }
    var attempt by remember { mutableIntStateOf(0) }

    LaunchedEffect(small) {
        if (small != null) thumb = withContext(Dispatchers.Default) { ProfilePhoto.bitmap(small) }
    }
    LaunchedEffect(source, attempt) {
        if (source == null || full != null) { loading = false; return@LaunchedEffect }
        failed = false
        loading = true
        val bitmap = withContext(Dispatchers.IO) {
            val bytes = cached(source) ?: load(source)
            // The pixel size is checked before any decode: a small file can still expand to a huge bitmap.
            bytes?.takeIf { FullPhotoPixels.isAcceptable(it, source.ref) }?.let { decodeBounded(it) }
        }
        loading = false
        if (bitmap != null) full = bitmap else failed = true
    }

    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Box(Modifier.fillMaxSize().background(Color.Black).testTag(PROFILE_VIEWER_TAG)) {
            val shown = full ?: thumb
            if (shown != null) ZoomableImage(shown, name)
            Row(
                Modifier.fillMaxWidth().statusBarsPadding().padding(horizontal = 4.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = onDismiss, colors = IconButtonDefaults.iconButtonColors(contentColor = Color.White)) {
                    Icon(painterResource(R.drawable.ic_back), contentDescription = stringResource(R.string.close))
                }
                Text(
                    name, color = Color.White, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).semantics { heading() },
                )
            }
            if (loading) {
                val label = stringResource(R.string.profile_photo_full_loading)
                CircularProgressIndicator(
                    Modifier.align(Alignment.Center).semantics { contentDescription = label },
                    color = Color.White,
                )
            }
            if (failed) {
                Column(
                    Modifier.align(Alignment.BottomCenter).fillMaxWidth().background(Color.Black.copy(alpha = 0.7f)).navigationBarsPadding().padding(16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(stringResource(R.string.profile_photo_full_failed), color = Color.White, style = MaterialTheme.typography.bodyMedium)
                    TextButton(onClick = { attempt++ }, modifier = Modifier.testTag(PROFILE_VIEWER_RETRY_TAG)) {
                        Text(stringResource(R.string.try_again), color = Color.White)
                    }
                }
            }
        }
    }
}

/** A decode of at most [FULL_DECODE_MAX_SIDE] px on the long side; null when it fails. The bounds were already checked. */
private fun decodeBounded(jpeg: ByteArray): Bitmap? = try {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= FULL_DECODE_MAX_SIDE) sample *= 2
    BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, BitmapFactory.Options().apply { inSampleSize = sample })
} catch (e: Exception) {
    null
} catch (e: OutOfMemoryError) {
    null
}
