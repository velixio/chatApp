package org.example.app.push

import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import org.example.app.contracts.NotificationOutcome
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MessageNotifierTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private var muted: Set<String> = emptySet()
    private var locked = false
    private var preview = org.example.app.core.notify.NotificationPreview.Full
    private val nm get() = context.getSystemService(NotificationManager::class.java)

    @BeforeTest
    fun setUp() {
        MessageNotifier.forgetRecent()
        shadowOf(context as Application).grantPermissions("android.permission.POST_NOTIFICATIONS")
    }

    private fun notifier() = MessageNotifier(context, mutedChatIds = { muted }, appLockOn = { locked }, preview = { preview })

    private fun chatNotifications(): List<StatusBarNotification> = nm.activeNotifications.filter { it.tag?.startsWith("chat:") == true }

    private fun summary(): StatusBarNotification? = nm.activeNotifications.firstOrNull { it.tag == "summary" }

    private fun lines(n: Notification): List<String> =
        NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(n)!!.messages.map { it.text.toString() }

    private fun say(chatId: String, who: String, text: String) =
        notifier().show(NotificationOutcome.Message(chatId, who, text))

    @Test
    fun oneChatKeepsOneNotificationWithAllItsLines() {
        say("c1", "Ana", "one")
        say("c1", "Ana", "two")
        val only = chatNotifications().single()
        assertEquals(listOf("one", "two"), lines(only.notification))
        assertEquals("Ana", only.notification.extras.getString("android.title"))
        assertNull(summary(), "one chat needs no summary")
    }

    @Test
    fun onlyTheNewestSixLinesAreKept() {
        for (i in 1..9) say("c1", "Ana", "m$i")
        assertEquals((4..9).map { "m$it" }, lines(chatNotifications().single().notification))
    }

    @Test
    fun twoChatsAreGroupedUnderASummaryThatCountsUnmutedChats() {
        say("c1", "Ana", "hi")
        say("c2", "Bo", "yo")
        assertEquals(2, chatNotifications().size)
        val s = checkNotNull(summary())
        assertTrue(s.notification.flags and Notification.FLAG_GROUP_SUMMARY != 0)
        assertEquals(2, s.notification.number)
        val groups = (chatNotifications() + s).map { it.notification.group }.toSet()
        assertEquals(1, groups.size)
        assertNotNull(groups.single())
    }

    @Test
    fun mutedChatIsQuietOnTheMutedChannelAndNotCountedInTheBadge() {
        muted = setOf("c2")
        say("c1", "Ana", "hi")
        say("c2", "Bo", "yo")
        val quiet = chatNotifications().single { it.tag == "chat:c2" }
        assertEquals("muted", quiet.notification.channelId)
        assertEquals(NotificationManager.IMPORTANCE_LOW, nm.getNotificationChannel("muted").importance)
        assertEquals("Muted chats", nm.getNotificationChannel("muted").name.toString())
        assertEquals("messages", chatNotifications().single { it.tag == "chat:c1" }.notification.channelId)
        assertEquals(1, checkNotNull(summary()).notification.number)
        assertEquals(listOf("yo"), lines(quiet.notification), "muted still shows its text")
    }

    @Test
    fun aMissedCallIsNeverMuted() {
        muted = setOf("c1")
        notifier().showMissedCall("c1", "Ana")
        val n = nm.activeNotifications.single { it.tag == "call:c1" }
        assertEquals("messages", n.notification.channelId)
    }

    @Test
    fun appLockHidesSenderAndTextAndForgetsEarlierLines() {
        say("c1", "Ana", "before the lock")
        locked = true
        say("c1", "Ana", "secret")
        val n = chatNotifications().single().notification
        assertEquals(listOf("New message"), lines(n))
        assertEquals("New message", n.extras.getString("android.text"))
        val shown = n.extras.keySet().mapNotNull { n.extras.get(it)?.toString() }.joinToString("|")
        assertTrue(!shown.contains("Ana") && !shown.contains("secret") && !shown.contains("before the lock"), shown)
    }

    private fun everything(n: Notification): String = n.extras.keySet().mapNotNull { n.extras.get(it)?.toString() }.joinToString("|") +
        "|" + (NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(n)?.messages?.joinToString("|") { it.text.toString() } ?: "") + "|" + n.actions?.joinToString("|") { it.title.toString() }

    @Test
    fun nameOnlyKeepsTheNameButNoTextNoReplyAndNoHistory() {
        say("c1", "Ana", "before the setting")
        preview = org.example.app.core.notify.NotificationPreview.NameOnly
        say("c1", "Ana", "secret")
        val n = chatNotifications().single().notification
        assertEquals("Ana", n.extras.getString("android.title"))
        assertEquals(listOf("New message"), lines(n))
        assertEquals("New message", n.extras.getString("android.text"))
        val all = everything(n)
        assertTrue(!all.contains("secret") && !all.contains("before the setting") && !all.contains("Reply"), all)
        assertEquals(listOf("Mark as read"), n.actions.map { it.title.toString() })
        say("c1", "Ana", "again")
        assertEquals(listOf("New message"), lines(chatNotifications().single().notification))
    }

    @Test
    fun nothingShowsTheAppNameAndNoText() {
        preview = org.example.app.core.notify.NotificationPreview.None
        say("c1", "Ana", "secret")
        say("c2", "Quinn", "also secret")
        val chats = chatNotifications().map { it.notification }
        assertEquals(2, chats.size)
        for (n in chats) {
            val all = everything(n)
            assertTrue(!all.contains("secret") && !all.contains("Ana") && !all.contains("Quinn") && !all.contains("Reply"), all)
            assertEquals(listOf("New message"), lines(n))
        }
        val all = everything(summary()!!.notification)
        assertTrue(!all.contains("secret") && !all.contains("Ana"), all)
    }

    @Test
    fun missedCallNamesTheCallerUnlessNothing() {
        preview = org.example.app.core.notify.NotificationPreview.NameOnly
        notifier().showMissedCall("c1", "Zed")
        assertEquals("Zed", nm.activeNotifications.single { it.tag == "call:c1" }.notification.extras.getString("android.title"))
        preview = org.example.app.core.notify.NotificationPreview.None
        notifier().showMissedCall("c2", "Yan")
        val n = nm.activeNotifications.single { it.tag == "call:c2" }.notification
        assertTrue(!everything(n).contains("Yan"), everything(n))
        assertEquals("Missed call", n.extras.getString("android.text"))
    }

    @Test
    fun notSentDoesNotNameTheContactUnderNothing() {
        say("c1", "Ana", "hi")
        preview = org.example.app.core.notify.NotificationPreview.None
        notifier().showNotSent("c1")
        val n = nm.activeNotifications.single { it.tag == "notsent:c1" }.notification
        assertTrue(!everything(n).contains("Ana"), everything(n))
    }

    @Test
    fun sentAndRefreshAddNoTextUnderNameOnlyOrNothing() {
        for (p in listOf(org.example.app.core.notify.NotificationPreview.NameOnly, org.example.app.core.notify.NotificationPreview.None)) {
            MessageNotifier.forgetRecent()
            nm.cancelAll()
            preview = p
            say("c1", "Ana", "secret")
            notifier().showSent("c1", "my reply")
            notifier().refreshChat("c1")
            val all = chatNotifications().joinToString("|") { everything(it.notification) }
            assertTrue(!all.contains("secret") && !all.contains("my reply") && !all.contains("Reply"), all)
            assertEquals(listOf("New message"), lines(chatNotifications().single().notification))
        }
    }

    @Test
    fun fullStillOffersReplyAndHistory() {
        say("c1", "Ana", "one")
        say("c1", "Ana", "two")
        val n = chatNotifications().single().notification
        assertEquals(listOf("one", "two"), lines(n))
        assertTrue(n.actions.any { it.title.toString() == "Reply" })
    }

    @Test
    fun readingAChatRemovesItsNotificationAndTheSummaryWhenOneIsLeft() {
        say("c1", "Ana", "hi")
        say("c2", "Bo", "yo")
        notifier().cancelChat("c1")
        assertEquals(listOf("chat:c2"), chatNotifications().map { it.tag })
        assertNull(summary())
        notifier().cancelChat("c2")
        assertTrue(chatNotifications().isEmpty())
    }

    @Test
    fun readingAChatAlsoRemovesItsMissedCallNotice() {
        say("c1", "Ana", "hi")
        notifier().showMissedCall("c1", "Ana")
        notifier().cancelChat("c1")
        assertTrue(nm.activeNotifications.isEmpty())
    }

    @Test
    fun theSummaryIsRightEvenWhenTheSystemHasNotYetAppliedACancel() {
        say("c1", "Ana", "hi")
        say("c2", "Bo", "yo")
        // c1 was just cancelled but the (asynchronous) system list still shows it.
        notifier().refreshSummary(cancelled = "chat:c1")
        assertNull(summary(), "one chat is left: no summary")
    }

    @Test
    fun theSummaryCountsAChatThatWasJustPostedEvenIfNotYetListed() {
        say("c1", "Ana", "hi")
        notifier().refreshSummary(posted = "chat:c9" to false)
        assertEquals(2, checkNotNull(summary()).notification.number)
        notifier().refreshSummary(posted = "chat:c9" to true)
        assertEquals(1, checkNotNull(summary()).notification.number, "a muted chat is not counted")
    }

    @Test
    fun hidingShownContentRepostsEveryChatInItsLockedForm() {
        say("c1", "Ana", "first secret")
        say("c1", "Ana", "second secret")
        say("c2", "Zed", "other secret")
        notifier().showNotSent("c1")
        notifier().hideShownContent()
        val all = chatNotifications()
        assertEquals(2, all.size)
        for (sbn in all) {
            val n = sbn.notification
            assertEquals(listOf("New message"), lines(n), sbn.tag)
            val shown = n.extras.keySet().mapNotNull { n.extras.get(it)?.toString() }.joinToString("|")
            assertTrue(listOf("Ana", "Zed", "secret").none { shown.contains(it) }, shown)
            assertNull(n.actions?.firstOrNull { it.title == "Reply" }, "no Reply")
            assertNotNull(n.actions?.firstOrNull { it.title == "Mark as read" })
        }
        assertNotNull(summary(), "two chats: still grouped")
        val notSent = checkNotNull(nm.activeNotifications.firstOrNull { it.tag == "notsent:c1" }).notification
        assertNull(notSent.extras.getString("android.text"), "the Not sent notice no longer names the chat")
    }

    @Test
    fun hidingTwiceOrWithNothingShowingIsHarmless() {
        notifier().hideShownContent()
        say("c1", "Ana", "x")
        notifier().hideShownContent()
        notifier().hideShownContent()
        assertEquals(listOf("New message"), lines(chatNotifications().single().notification))
    }

    private fun appLabel() = context.applicationInfo.loadLabel(context.packageManager).toString()

    private fun assertNamesNobody(sbn: StatusBarNotification, name: String) {
        val n = sbn.notification
        assertEquals(appLabel(), n.extras.getString("android.title"))
        assertEquals("Missed call", n.extras.getString("android.text"))
        val shown = n.extras.keySet().mapNotNull { n.extras.get(it)?.toString() }.joinToString("|") + n.tickerText + n.sortKey
        assertTrue(!shown.contains(name), shown)
        assertEquals("messages", n.channelId)
    }

    @Test
    fun aMissedCallWithAppLockNamesNobody() {
        locked = true
        notifier().showMissedCall("c1", "Zed")
        assertNamesNobody(nm.activeNotifications.single { it.tag == "call:c1" }, "Zed")
    }

    @Test
    fun aMissedCallWithoutAppLockStillNamesTheCaller() {
        notifier().showMissedCall("c1", "Zed")
        assertEquals("Zed", nm.activeNotifications.single { it.tag == "call:c1" }.notification.extras.getString("android.title"))
    }

    @Test
    fun hidingShownContentAlsoHidesAMissedCallsCaller() {
        notifier().showMissedCall("c1", "Zed")
        notifier().showMissedCall("c2", "Yan")
        notifier().hideShownContent()
        assertNamesNobody(nm.activeNotifications.single { it.tag == "call:c1" }, "Zed")
        assertNamesNobody(nm.activeNotifications.single { it.tag == "call:c2" }, "Yan")
    }
}
