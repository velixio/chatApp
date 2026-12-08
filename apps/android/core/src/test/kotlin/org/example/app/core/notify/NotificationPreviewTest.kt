package org.example.app.core.notify

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class NotificationPreviewTest {
    private val lines = listOf(Line("secret one", Instant.ofEpochSecond(1)), Line("secret two", Instant.ofEpochSecond(2)))
    private fun plan(hide: Boolean = false) = ChatNotification("c1", "Ana", lines, silent = false, hideContent = hide)

    @Test fun keysRoundTripAndUnknownMeansFull() {
        assertEquals("full", NotificationPreview.Full.key)
        assertEquals("nameOnly", NotificationPreview.NameOnly.key)
        assertEquals("none", NotificationPreview.None.key)
        for (p in NotificationPreview.entries) assertEquals(p, NotificationPreview.fromKey(p.key))
        assertEquals(NotificationPreview.Full, NotificationPreview.fromKey(null))
        assertEquals(NotificationPreview.Full, NotificationPreview.fromKey("bogus"))
    }

    @Test fun fullShowsEverything() {
        val s = NotificationPlan.shown(plan(), NotificationPreview.Full)
        assertTrue(s.showName); assertTrue(s.allowReply); assertTrue(s.keepText)
        assertEquals(listOf("secret one", "secret two"), s.lines.map { it.text })
    }

    @Test fun nameOnlyKeepsTheNameButNoText() {
        val s = NotificationPlan.shown(plan(), NotificationPreview.NameOnly)
        assertTrue(s.showName); assertFalse(s.allowReply); assertFalse(s.keepText)
        assertEquals(listOf(NotificationPlan.HIDDEN_TEXT), s.lines.map { it.text })
        assertEquals(Instant.ofEpochSecond(2), s.lines.single().sentAt)
    }

    @Test fun nothingHidesTheNameToo() {
        val s = NotificationPlan.shown(plan(), NotificationPreview.None)
        assertFalse(s.showName); assertFalse(s.allowReply); assertFalse(s.keepText)
        assertEquals(listOf(NotificationPlan.HIDDEN_TEXT), s.lines.map { it.text })
    }

    @Test fun missedCallAndNotSentNoticesNameTheContactUnlessNothing() {
        assertTrue(NotificationPlan.namesContactInNotices(NotificationPreview.Full))
        assertTrue(NotificationPlan.namesContactInNotices(NotificationPreview.NameOnly))
        assertFalse(NotificationPlan.namesContactInNotices(NotificationPreview.None))
    }

    @Test fun aPlanThatAlreadyHidesStaysHiddenUnderEveryChoice() {
        for (p in NotificationPreview.entries) {
            val s = NotificationPlan.shown(plan(hide = true), p)
            assertFalse(s.showName); assertFalse(s.allowReply); assertFalse(s.keepText)
        }
    }
}
