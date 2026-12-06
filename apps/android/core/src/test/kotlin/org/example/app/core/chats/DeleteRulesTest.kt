package org.example.app.core.chats

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DeleteRulesTest {
    private val sent = Instant.parse("2026-12-01T10:00:00Z")
    private fun m(status: DeliveryStatus = DeliveryStatus.Sent, content: MessageContent = MessageContent.Text("hi")) =
        Message("x", "me", sent, content, status, null, emptyList())

    private fun everyone(message: Message, mine: Boolean, afterSeconds: Long) =
        DeleteRules.canDeleteForEveryone(message, mine, sent.plusSeconds(afterSeconds))

    @Test fun theWindowIsTwoDays() = assertEquals(172_800L, DeleteRules.everyoneWindow)

    @Test fun ownSentMessageOffersEveryoneAtZeroAndJustInsideTheWindow() {
        assertTrue(everyone(m(), true, 0))
        assertTrue(everyone(m(), true, DeleteRules.everyoneWindow - 1))
    }

    @Test fun ownMessageOlderThanTwoDaysOffersOnlyForMe() = assertFalse(everyone(m(), true, DeleteRules.everyoneWindow + 1))

    @Test fun someoneElsesMessageNeverOffersEveryone() = assertFalse(everyone(m(), false, 0))

    @Test fun aMessageNeverQueuedOffersOnlyForMe() {
        assertFalse(everyone(m(DeliveryStatus.Failed), true, 0))
        assertFalse(everyone(m(DeliveryStatus.Sending), true, 0))
    }

    @Test fun deliveredAndReadMessagesOfferEveryone() {
        assertTrue(everyone(m(DeliveryStatus.Delivered), true, 10))
        assertTrue(everyone(m(DeliveryStatus.Read), true, 10))
    }

    @Test fun nothingIsOfferedForRowsThatCannotBeDeleted() {
        assertFalse(everyone(m(content = MessageContent.Deleted), true, 0))
        assertFalse(everyone(m(content = MessageContent.Unsupported), true, 0))
    }

    @Test fun aClockSetBackStillOffersEveryone() = assertTrue(everyone(m(), true, -60))

    private fun all(vararg items: Pair<Message, Boolean>, afterSeconds: Long = 0) =
        DeleteRules.canDeleteForEveryone(items.toList(), sent.plusSeconds(afterSeconds))

    @Test fun aSelectionOffersEveryoneOnlyWhenEveryMessagePassesTheRule() {
        assertTrue(all(m() to true, m(DeliveryStatus.Read) to true))
        assertFalse(all(m() to true, m() to false))
        assertFalse(all(m() to true, m(DeliveryStatus.Failed) to true))
    }

    @Test fun anEmptySelectionOffersNothing() = assertFalse(all())

    @Test fun aSelectionWhoseWindowClosesFallsBackToForMe() {
        val items = arrayOf(m() to true)
        assertTrue(all(*items, afterSeconds = DeleteRules.everyoneWindow))
        assertFalse(all(*items, afterSeconds = DeleteRules.everyoneWindow + 1))
    }

    @Test fun onlyDeletableRowsAreSelectable() {
        assertTrue(MessageActions.selectable(m(), true))
        assertTrue(MessageActions.selectable(m(), false))
        assertTrue(MessageActions.selectable(m(DeliveryStatus.Failed), true))
        for (c in listOf(MessageContent.Deleted, MessageContent.Unsupported, MessageContent.Call(CallSummary.MissedAudio)))
            assertFalse(MessageActions.selectable(m(content = c), false), "$c")
    }
}
