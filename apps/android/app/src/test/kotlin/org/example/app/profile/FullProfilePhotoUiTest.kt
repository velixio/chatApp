package org.example.app.profile

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import java.io.ByteArrayOutputStream
import kotlin.random.Random
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import org.example.app.core.profile.FullPhotoRef
import org.example.app.core.profile.FullPhotoSizing
import org.example.app.core.profile.FullPhotoSource
import org.example.app.ui.media.PROFILE_VIEWER_RETRY_TAG
import org.example.app.ui.media.ProfilePhotoViewer
import org.example.app.ui.theme.AppTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** The full-size copy of the own photo, and the full-screen viewer that shows it. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class FullProfilePhotoUiTest {
    @get:Rule val rule = createComposeRule()

    private fun noisy(w: Int, h: Int): ByteArray {
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val r = Random(7)
        for (x in 0 until w) for (y in 0 until h) bmp.setPixel(x, y, Color.rgb(r.nextInt(256), r.nextInt(256), r.nextInt(256)))
        return ByteArrayOutputStream().also { bmp.compress(Bitmap.CompressFormat.JPEG, 100, it) }.toByteArray()
    }

    @Test fun theFullCopyIsAtMost1600OnTheLongSideAndUnderTheCap() {
        val out = requireNotNull(ProfilePhoto.prepareFull(noisy(2400, 1200)))
        val bmp = BitmapFactory.decodeByteArray(out, 0, out.size)
        assertEquals(1600, bmp.width)
        assertEquals(800, bmp.height)
        assertTrue(out.size <= FullPhotoSizing.MAX_BYTES)
    }

    @Test fun aSmallPictureIsNotScaledUp() {
        val out = requireNotNull(ProfilePhoto.prepareFull(noisy(300, 200)))
        val bmp = BitmapFactory.decodeByteArray(out, 0, out.size)
        assertEquals(300, bmp.width)
        assertEquals(200, bmp.height)
    }

    @Test fun nothingReadableGivesNull() {
        assertNull(ProfilePhoto.prepareFull(ByteArray(0)))
        assertNull(ProfilePhoto.prepareFull(ByteArray(100)))
    }

    private fun source(jpeg: ByteArray): FullPhotoSource {
        val (w, h) = org.example.app.core.people.JpegFrame.dimensions(jpeg)!!
        return FullPhotoSource("acc", 3, FullPhotoRef("att", ByteArray(32), "0f".repeat(32), 1000, w, h))
    }

    @Test fun theViewerShowsTheNameAClosableBarAndSwapsInTheFullPhoto() {
        val small = requireNotNull(SamplePhoto.make())
        val full = noisy(640, 480)
        val gate = CompletableDeferred<ByteArray?>()
        var closed = false
        rule.setContent {
            AppTheme { ProfilePhotoViewer("Riya", small, source(full), cached = { null }, load = { gate.await() }, onDismiss = { closed = true }) }
        }
        rule.onNodeWithText("Riya").assertIsDisplayed()
        // While it downloads: a progress indicator, no error.
        rule.onNodeWithContentDescription("Loading the full photo").assertIsDisplayed()
        rule.onNodeWithText("Couldn't load the full photo").assertDoesNotExist()
        gate.complete(full)
        rule.waitUntil(10_000) { rule.onAllNodes(hasContentDescription("Loading the full photo")).fetchSemanticsNodes().isEmpty() }
        rule.onNodeWithText("Couldn't load the full photo").assertDoesNotExist()
        rule.onNodeWithContentDescription("Close").performClick()
        assertTrue(closed)
    }

    @Test fun aCachedPhotoNeverCallsTheNetwork() {
        val full = noisy(640, 480)
        var loads = 0
        rule.setContent {
            AppTheme { ProfilePhotoViewer("Riya", null, source(full), cached = { full }, load = { loads++; null }, onDismiss = {}) }
        }
        rule.waitUntil(10_000) { rule.onAllNodes(hasContentDescription("Loading the full photo")).fetchSemanticsNodes().isEmpty() }
        assertEquals(0, loads)
        rule.onNodeWithText("Couldn't load the full photo").assertDoesNotExist()
    }

    @Test fun aFailureKeepsTheSmallPhotoAndOffersTryAgain() {
        val small = requireNotNull(SamplePhoto.make())
        val full = noisy(640, 480)
        var attempts = 0
        rule.setContent {
            AppTheme {
                ProfilePhotoViewer("Riya", small, source(full), cached = { null }, load = { attempts++; if (attempts == 1) null else full }, onDismiss = {})
            }
        }
        rule.waitUntil(10_000) { rule.onAllNodes(hasTestTag(PROFILE_VIEWER_RETRY_TAG)).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithText("Couldn't load the full photo").assertIsDisplayed()
        rule.onNodeWithText("Try again").performClick()
        rule.waitUntil(10_000) { rule.onAllNodes(hasTestTag(PROFILE_VIEWER_RETRY_TAG)).fetchSemanticsNodes().isEmpty() }
        assertEquals(2, attempts)
    }

    @Test fun aPhotoWhosePixelsDifferFromTheProfileIsAFailure() {
        val small = requireNotNull(SamplePhoto.make())
        val full = noisy(640, 480)
        val lie = FullPhotoSource("acc", 3, FullPhotoRef("att", ByteArray(32), "0f".repeat(32), 1000, 641, 480))
        rule.setContent { AppTheme { ProfilePhotoViewer("Riya", small, lie, cached = { null }, load = { full }, onDismiss = {}) } }
        rule.waitUntil(10_000) { rule.onAllNodes(hasTestTag(PROFILE_VIEWER_RETRY_TAG)).fetchSemanticsNodes().isNotEmpty() }
    }
}
