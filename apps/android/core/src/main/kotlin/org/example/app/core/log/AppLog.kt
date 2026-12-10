package org.example.app.core.log

/**
 * App event logging (spec 2026-12-08-app-logging-coverage). Every line is `<area>.<operation> <outcome> key=value ...`.
 * The only way to build a line is [AppLog.event] with typed [LogField]s: there is no free-form text or map, so message
 * text, names, keys, tokens and similar values cannot be passed.
 */
enum class LogArea(val area: String) {
    Signin("signin"),
    Socket("socket"),
    Sync("sync"),
    Send("send"),
    Receive("receive"),
    Crypto("crypto"),
    Push("push"),
    Media("media"),
    Db("db"),
    App("app"),
    Calls("calls");

    /** The Android log tag. */
    val tag: String get() = "Yapp.$area"
}

enum class LogOutcome(val word: String) { Ok("ok"), Fail("fail"), Retry("retry") }

enum class LogLevel { Info, Warn, Error }

/** The events of the spec's table. The operation name is part of the type, so it cannot carry data. */
enum class LogOp(val area: LogArea, val op: String) {
    SigninRequestCode(LogArea.Signin, "request_code"),
    SigninVerify(LogArea.Signin, "verify"),
    SigninRegisterDevice(LogArea.Signin, "register_device"),
    SigninRestore(LogArea.Signin, "restore"),
    SigninSignOut(LogArea.Signin, "sign_out"),

    SocketConnect(LogArea.Socket, "connect"),
    SocketDisconnect(LogArea.Socket, "disconnect"),
    SocketReconnect(LogArea.Socket, "reconnect"),
    SocketPingTimeout(LogArea.Socket, "ping_timeout"),
    SocketResume(LogArea.Socket, "resume"),

    SyncInboxFetch(LogArea.Sync, "inbox_fetch"),
    SyncAck(LogArea.Sync, "ack"),
    SyncGap(LogArea.Sync, "gap"),
    SyncCatchUp(LogArea.Sync, "catch_up"),
    SyncParked(LogArea.Sync, "parked"),
    SyncContactDevices(LogArea.Sync, "contact_devices"),
    SyncOwnDevices(LogArea.Sync, "own_devices"),
    SyncWipe(LogArea.Sync, "wipe"),

    SendQueued(LogArea.Send, "queued"),
    SendSent(LogArea.Send, "sent"),
    SendRetry(LogArea.Send, "retry"),
    SendFailed(LogArea.Send, "failed"),
    SendGaveUp(LogArea.Send, "gave_up"),

    ReceiveDecrypt(LogArea.Receive, "decrypt"),
    ReceiveDuplicate(LogArea.Receive, "duplicate"),
    ReceiveStored(LogArea.Receive, "stored"),
    ReceiveBatch(LogArea.Receive, "batch"),

    CryptoGroupJoin(LogArea.Crypto, "group_join"),
    CryptoCommit(LogArea.Crypto, "commit"),
    CryptoKeyPackageUpload(LogArea.Crypto, "key_package_upload"),
    CryptoEpochMismatch(LogArea.Crypto, "epoch_mismatch"),
    CryptoEncrypt(LogArea.Crypto, "encrypt"),

    PushPermission(LogArea.Push, "permission"),
    PushToken(LogArea.Push, "token"),
    PushRegister(LogArea.Push, "register"),
    PushReceived(LogArea.Push, "received"),
    PushNotificationShown(LogArea.Push, "notification_shown"),
    PushOutOfTime(LogArea.Push, "out_of_time"),
    PushDecrypt(LogArea.Push, "decrypt"),

    MediaUpload(LogArea.Media, "upload"),
    MediaDownload(LogArea.Media, "download"),
    MediaEncode(LogArea.Media, "encode"),
    MediaDecode(LogArea.Media, "decode"),
    MediaVoiceRecord(LogArea.Media, "voice_record"),

    CallsEnd(LogArea.Calls, "end"),
    CallsHangup(LogArea.Calls, "hangup"),
    CallsRinging(LogArea.Calls, "ringing"),
    CallsReconnect(LogArea.Calls, "reconnect"),

    DbOpen(LogArea.Db, "open"),
    DbMigration(LogArea.Db, "migration"),
    DbWrite(LogArea.Db, "write"),
    DbUnlock(LogArea.Db, "unlock"),

    AppLaunch(LogArea.App, "launch"),
    AppForeground(LogArea.App, "foreground"),
    AppBackground(LogArea.App, "background"),
    AppMemoryWarning(LogArea.App, "memory_warning"),
    AppVersion(LogArea.App, "version"),
    AppTask(LogArea.App, "task"),

    CallsRecord(LogArea.Calls, "record"),

    /** The call service could not use the microphone foreground type it asked for (`from`/`to` are the type masks). */
    CallsForeground(LogArea.Calls, "foreground"),
}

/** A fixed vocabulary for the `kind` and `reason` keys. */
enum class LogKind(val word: String) {
    Message("message"), Welcome("welcome"), Commit("commit"), Call("call"), Receipt("receipt"), Other("other"),
    Cold("cold"), Warm("warm"),
    Photo("photo"), Voice("voice"), File("file"), Video("video"),
    SenderNotListed("sender_not_listed"), ListInvalid("list_invalid"), CreateLost("create_lost"), ModeMismatch("mode_mismatch"), Parked("parked"), Network("network"), RelayOnly("relayOnly"),
    BadIdentity("bad_identity"), BadKeyPackage("bad_key_package"), KeyPackageUnreadable("key_package_unreadable"),
}

/** Who ended a call (the `by` key). */
enum class LogBy(val word: String) { Local("local"), Remote("remote"), Timeout("timeout") }

/** One typed `key=value`. Values are numbers, booleans, error type names or the first 8 characters of an ID. */
class LogField private constructor(val key: String, val value: String) {
    companion object {
        fun ms(v: Long) = LogField("ms", v.coerceAtLeast(0).toString())
        fun waitMs(v: Long) = LogField("wait_ms", v.coerceAtLeast(0).toString())
        fun code(v: Int) = LogField("code", v.toString())
        fun n(v: Int) = LogField("n", v.toString())
        fun attempt(v: Int) = LogField("attempt", v.toString())
        fun bytes(v: Long) = LogField("bytes", v.coerceAtLeast(0).toString())
        fun from(v: Int) = LogField("from", v.toString())
        fun to(v: Int) = LogField("to", v.toString())
        fun clean(v: Boolean) = LogField("clean", v.toString())
        fun build(v: Int) = LogField("build", v.toString())
        fun sdk(v: Int) = LogField("sdk", v.toString())
        fun granted(v: Boolean) = LogField("granted", v.toString())
        fun kind(v: LogKind) = LogField("kind", v.word)
        fun reason(v: LogKind) = LogField("reason", v.word)

        /** The error's type name only, never its message (which can hold user data). */
        fun err(t: Throwable) = LogField("err", typeName(t))

        fun dup(v: Int) = LogField("dup", v.toString())

        /** How a call ended: the end reason's name (an enum, never free text). */
        fun endReason(v: org.example.app.core.calls.CallEndReason) = LogField("reason", v.name)

        /** Who ended the call. */
        fun by(v: LogBy) = LogField("by", v.word)

        /** A message may be referred to by the first 8 characters of its own ID only. Never pass a chat or account ID. */
        fun messageId(v: String) = LogField("msg", shortId(v))

        /** An attachment may be referred to by the first 8 characters of its own ID only. */
        fun attachmentId(v: String) = LogField("att", shortId(v))

        private fun shortId(v: String) = v.filter { it.isLetterOrDigit() || it == '-' }.take(ID_CHARS)

        const val ID_CHARS = 8

        private fun typeName(t: Throwable): String =
            (t.javaClass.simpleName.ifEmpty { t.javaClass.name.substringAfterLast('.') })
                .filter { it.isLetterOrDigit() || it == '_' || it == '$' }
                .ifEmpty { "Error" }
    }
}

/** The pure formatter. */
object LogFormat {
    fun line(op: LogOp, outcome: LogOutcome, fields: List<LogField>): String =
        buildString {
            append(op.area.area).append('.').append(op.op).append(' ').append(outcome.word)
            for (f in fields) append(' ').append(f.key).append('=').append(f.value)
        }

    /** `fail` is error, `retry` is warning, `ok` is info. */
    fun level(outcome: LogOutcome): LogLevel = when (outcome) {
        LogOutcome.Fail -> LogLevel.Error
        LogOutcome.Retry -> LogLevel.Warn
        LogOutcome.Ok -> LogLevel.Info
    }
}

/** Where lines go. The app installs one that writes through android.util.Log; tests install a list. */
fun interface LogSink {
    fun write(level: LogLevel, tag: String, line: String)
}

object AppLog {
    @Volatile
    var sink: LogSink = LogSink { _, _, _ -> }

    fun event(op: LogOp, outcome: LogOutcome, vararg fields: LogField) {
        try {
            sink.write(LogFormat.level(outcome), op.area.tag, LogFormat.line(op, outcome, fields.asList()))
        } catch (_: Exception) {
            // Logging never changes behaviour.
        }
    }

    fun ok(op: LogOp, vararg fields: LogField) = event(op, LogOutcome.Ok, *fields)
    fun fail(op: LogOp, vararg fields: LogField) = event(op, LogOutcome.Fail, *fields)
    fun retry(op: LogOp, vararg fields: LogField) = event(op, LogOutcome.Retry, *fields)
}
