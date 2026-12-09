package org.example.app.core.log

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class AppLogTest {
    @Test
    fun formatsAreaOperationOutcomeAndKeys() {
        val line = LogFormat.line(LogOp.SocketConnect, LogOutcome.Ok, listOf(LogField.ms(120), LogField.code(101)))
        assertEquals("socket.connect ok ms=120 code=101", line)
    }

    @Test
    fun callRecordFailureLine() {
        assertEquals("calls.record fail code=400", LogFormat.line(LogOp.CallsRecord, LogOutcome.Fail, listOf(LogField.code(400))))
        assertEquals("Yapp.calls", LogOp.CallsRecord.area.tag)
    }

    @Test
    fun lineWithoutFields() {
        assertEquals("app.foreground ok", LogFormat.line(LogOp.AppForeground, LogOutcome.Ok, emptyList()))
    }

    @Test
    fun levelsFollowTheOutcome() {
        assertEquals(LogLevel.Error, LogFormat.level(LogOutcome.Fail))
        assertEquals(LogLevel.Warn, LogFormat.level(LogOutcome.Retry))
        assertEquals(LogLevel.Info, LogFormat.level(LogOutcome.Ok))
    }

    @Test
    fun tagIsYappArea() {
        assertEquals("Yapp.signin", LogArea.Signin.tag)
        assertEquals("Yapp.db", LogOp.DbOpen.area.tag)
    }

    @Test
    fun errorShowsTypeNameNeverMessage() {
        val f = LogField.err(IllegalStateException("alice@example.com secret text"))
        assertEquals("IllegalStateException", f.value)
        assertFalse(f.value.contains("alice"))
    }

    @Test
    fun idIsCutToEightCharactersAndCleaned() {
        assertEquals("01234567", LogField.messageId("0123456789abcdef").value)
        assertEquals("msg", LogField.messageId("x").key)
        assertEquals("att", LogField.attachmentId("x").key)
        assertEquals("ab-cd", LogField.attachmentId("ab-cd").value)
        assertFalse(LogField.messageId("a b=c\nd").value.any { it == ' ' || it == '=' || it == '\n' })
    }

    @Test
    fun negativeNumbersAreClamped() {
        assertEquals("0", LogField.ms(-5).value)
        assertEquals("0", LogField.bytes(-1).value)
    }

    @Test
    fun noFreeFormFieldCanBeBuilt() {
        // The constructor is private and every factory takes a number, boolean, enum, Throwable or an ID that is cut to
        // 8 characters: the only factories that accept a String are the two ID ones.
        val factories = LogField.Companion::class.java.declaredMethods.filter { it.returnType == LogField::class.java }
        val stringTaking = factories.filter { m -> m.parameterTypes.any { it == String::class.java } }.map { it.name }
        assertEquals(listOf("attachmentId", "messageId"), stringTaking.sorted())
        assertTrue(LogField::class.java.declaredConstructors.filter { !it.isSynthetic }.all { !java.lang.reflect.Modifier.isPublic(it.modifiers) })
    }

    @Test
    fun eventWritesThroughTheSinkAndSurvivesASinkFailure() {
        val seen = mutableListOf<Triple<LogLevel, String, String>>()
        val old = AppLog.sink
        try {
            AppLog.sink = LogSink { l, t, m -> seen += Triple(l, t, m) }
            AppLog.fail(LogOp.SigninVerify, LogField.code(401), LogField.ms(30))
            assertEquals(Triple(LogLevel.Error, "Yapp.signin", "signin.verify fail code=401 ms=30"), seen.single())
            AppLog.sink = LogSink { _, _, _ -> error("boom") }
            AppLog.ok(LogOp.AppForeground)
        } finally {
            AppLog.sink = old
        }
    }
}
