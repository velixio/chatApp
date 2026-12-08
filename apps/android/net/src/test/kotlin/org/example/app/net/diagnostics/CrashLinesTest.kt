package org.example.app.net.diagnostics

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CrashLinesTest {
    private val frames = listOf(
        "java.util.ArrayList.get(ArrayList.java:437)",
        "com.sample.demo.ui.ChatScreen.render(ChatScreen.kt:42)",
        "android.os.Handler.dispatchMessage(Handler.java:106)",
    )
    private val record = CrashRecord(
        atMs = 1_700_000_000_000L, appVersion = "0.5.0 (50)", thread = "main",
        exceptionClass = "java.lang.IndexOutOfBoundsException", causes = listOf("java.io.IOException"), frames = frames,
    )

    @Test
    fun recordRoundTrips() {
        assertEquals(record, CrashRecord.parse(record.serialize()))
    }

    @Test
    fun parseRejectsGarbage() {
        assertNull(CrashRecord.parse("nonsense"))
        assertNull(CrashRecord.parse(""))
    }

    @Test
    fun signatureUsesTopAppFrame() {
        val l = CrashLines.fromRecord(record, "com.sample.demo")
        assertEquals("crash", l.level)
        assertEquals("app.crash", l.cat)
        assertEquals(1_700_000_000_000L, l.atMs)
        assertEquals(
            "java.lang.IndexOutOfBoundsException · com.sample.demo.ui.ChatScreen.render(ChatScreen.kt:42)",
            l.msg.lines().first(),
        )
        assertTrue("com.sample.demo.ui.ChatScreen.render" in l.msg)
        assertTrue("java.io.IOException" in l.msg)
        assertTrue("main" in l.msg && "0.5.0 (50)" in l.msg)
    }

    @Test
    fun signatureFallsBackToFirstFrameThenNothing() {
        val noApp = record.copy(frames = listOf("a.B.c(B.java:1)"))
        assertEquals("java.lang.IndexOutOfBoundsException · a.B.c(B.java:1)", CrashLines.fromRecord(noApp, "com.sample.demo").msg.lines().first())
        val none = record.copy(frames = emptyList())
        assertEquals("java.lang.IndexOutOfBoundsException", CrashLines.fromRecord(none, "com.sample.demo").msg.lines().first())
    }

    @Test
    fun messageIsCappedAt30000() {
        val big = record.copy(frames = List(5000) { "com.sample.demo.X.m$it(X.kt:$it)" })
        assertEquals(CrashLines.MAX_MSG, CrashLines.fromRecord(big, "com.sample.demo").msg.length)
    }

    @Test
    fun exitReasons() {
        val native = CrashLines.fromExit(ExitKind.NativeCrash, 5L, "signal 11 (SIGSEGV), code 1", "trace line")
        assertEquals("crash", native.level)
        assertEquals("SIGNAL/native crash · signal 11 (SIGSEGV), code 1", native.msg.lines().first())
        assertTrue("trace line" in native.msg)
        val anr = CrashLines.fromExit(ExitKind.Anr, 6L, "user request after error: Input dispatching timed out", null)
        assertEquals("fault", anr.level)
        assertEquals("app.crash", anr.cat)
        assertEquals("ANR · user request after error: Input dispatching timed out", anr.msg.lines().first())
        val jvm = CrashLines.fromExit(ExitKind.Crash, 7L, null, null)
        assertEquals("crash", jvm.level)
        assertEquals("JVM crash", jvm.msg.lines().first())
        assertNotNull(jvm)
    }
}
