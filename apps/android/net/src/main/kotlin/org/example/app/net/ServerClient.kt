package org.example.app.net

import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.Call
import org.example.app.core.account.ServerAddress
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.example.app.contracts.ServerException

/**
 * Why the server ended the session. Ruling (decision log, 2026-10-28): only [Revoked] wipes local data. It is a 4003
 * close, or a 401 whose body is the server's own `unauthorized` error and that a second authenticated call
 * (`GET /v1/me`) confirms. Any other 401 is [SessionEnded]: signed out, data kept.
 */
enum class SignOutReason { Revoked, SessionEnded }

/** A suspended account is tried again at most this often. */
internal const val SUSPENDED_RETRY_MS = 60_000L

class ServerClient internal constructor(
    internal val baseUrl: HttpUrl,
    private val session: SessionStore,
    http: OkHttpClient,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val clock: () -> Long = System::currentTimeMillis,
    /** The `X-App-Version` value (see [AppVersionHeader]); null sends no header. */
    private val appVersion: String? = null,
) {
    constructor(host: String, session: SessionStore, http: OkHttpClient = OkHttpClient(), appVersion: String? = null) :
        this(HttpUrl.Builder().scheme("https").host(host).build(), session, http, appVersion = appVersion)

    /**
     * The client for [address]: https, or plain http only for a loopback address (development servers), as
     * `LiveAccountService` requires. Throws [IllegalArgumentException] for plain http anywhere else.
     */
    constructor(address: ServerAddress, session: SessionStore, http: OkHttpClient = OkHttpClient(), appVersion: String? = null) :
        this(urlFor(address), session, http, appVersion = appVersion)

    // The API never redirects; following one could carry the Bearer token to another scheme or host.
    private val base: OkHttpClient = http.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
        .connectTimeout(30, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()

    /** JSON calls are capped as a whole. */
    internal val jsonHttp: OkHttpClient = base.newBuilder().callTimeout(30, TimeUnit.SECONDS).build()

    /** Attachment transfers have no whole-call cap; connect, read and write timeouts still apply. */
    internal val rawHttp: OkHttpClient = base.newBuilder().callTimeout(0, TimeUnit.SECONDS).build()

    private val _suspended = kotlinx.coroutines.flow.MutableStateFlow(false)

    /**
     * True while the server answers `account_suspended` (403) to signed-in requests. This is not a sign-out: the session and
     * all local data stay. While it is true a signed-in request goes out at most once a minute; any success clears it.
     */
    val suspended: kotlinx.coroutines.flow.StateFlow<Boolean> = _suspended

    @Volatile private var suspendedAt = 0L

    internal fun noteSuspended() {
        suspendedAt = clock()
        _suspended.value = true
    }

    internal fun noteReachable() {
        _suspended.value = false
    }

    private var onUnauthorized: (suspend (SignOutReason) -> Unit)? = null
    private val unauthorizedLock = Mutex()

    /** Generation at which a 401 was already handled; stays until the next `SessionStore.save`. */
    private var signedOutAtGeneration: Int? = null

    fun setOnUnauthorized(f: suspend (SignOutReason) -> Unit) {
        onUnauthorized = f
    }

    suspend fun <T> request(
        method: String,
        path: String,
        body: JsonElement?,
        auth: Auth,
        deserializer: DeserializationStrategy<T>,
    ): T {
        val res = perform(jsonHttp, method, path, jsonBody(body), auth, emptyMap())
        return withContext(io) {
            try {
                ServerJson.json.decodeFromString(deserializer, res.body.decodeToString())
            } catch (e: SerializationException) {
                throw ServerException(0, "decoding", null, null)
            } catch (e: IllegalArgumentException) {
                throw ServerException(0, "decoding", null, null)
            }
        }
    }

    /** For endpoints that answer 204 or whose body is ignored. */
    suspend fun requestNoContent(method: String, path: String, body: JsonElement?, auth: Auth) {
        perform(jsonHttp, method, path, jsonBody(body), auth, emptyMap())
    }

    /** Raw bytes in and out (attachments). No whole-call timeout. */
    suspend fun requestRaw(method: String, path: String, body: RequestBody?, headers: Map<String, String>, auth: Auth): RawResponse =
        perform(rawHttp, method, path, body, auth, headers)

    /**
     * Attachment download: the open response body, not buffered. The caller must close [StreamResponse.body].
     * Same host, no redirects and 401 handling as every other call; no whole-call timeout.
     */
    suspend fun openStream(path: String, headers: Map<String, String>, auth: Auth): StreamResponse {
        val (request, sentAt) = buildRequest("GET", path, null, auth, headers)
        val response = try {
            rawHttp.newCall(request).await()
        } catch (e: CancellationException) {
            throw e
        } catch (e: IOException) {
            throw ServerException(0, "network", null, null)
        }
        val outcome = withContext(io) {
            if (response.code in 200..299) {
                StreamResponse(response.code, response.headers.toMultimap().mapKeys { it.key.lowercase() }.mapValues { it.value.first() }, response.body.byteStream())
            } else {
                response.use { r ->
                    val data = try {
                        r.body.bytes()
                    } catch (e: IOException) {
                        throw ServerException(0, "network", null, null)
                    }
                    if (r.code in 300..399) ServerException(r.code, "redirect", null, null)
                    else mapError(r.code, r.header("Retry-After"), data)
                }
            }
        }
        if (outcome is StreamResponse) {
            if (auth == Auth.Session) noteReachable()
            return outcome
        }
        outcome as ServerException
        if (outcome.status == 401 && auth == Auth.Session) handleUnauthorized(sentAt, outcome.code == "unauthorized")
        if (outcome.code == "account_suspended" && auth == Auth.Session) {
            noteSuspended()
            // "Not now", never "no": every caller already retries a network failure and none reads this as a refusal.
            throw ServerException(0, "network", null, null, suspended = true)
        }
        throw outcome
    }

    /** Header names are lower case. */
    class StreamResponse(val status: Int, val headers: Map<String, String>, val body: java.io.InputStream)

    class RawResponse(val status: Int, val body: ByteArray, val headers: Map<String, String>)

    private fun jsonBody(body: JsonElement?): RequestBody? =
        body?.let { ServerJson.json.encodeToString(JsonElement.serializer(), it).toRequestBody(JSON) }

    /** Only paths on the base URL's own host and scheme: a single leading `/`, never `//host` or a full URL. */
    private fun resolveSameHost(path: String): HttpUrl {
        if (!path.startsWith("/") || path.startsWith("//") || path.contains('\\')) throw ServerException(0, "invalid_path", null, null)
        val url = baseUrl.resolve(path) ?: throw ServerException(0, "invalid_path", null, null)
        if (url.host != baseUrl.host || url.scheme != baseUrl.scheme || url.port != baseUrl.port) {
            throw ServerException(0, "invalid_path", null, null)
        }
        return url
    }

    private fun buildRequest(method: String, path: String, body: RequestBody?, auth: Auth, headers: Map<String, String>, paced: Boolean = true): Pair<Request, Int> {
        val url = resolveSameHost(path)
        val needsBody = method == "POST" || method == "PUT" || method == "PATCH"
        val rb = Request.Builder().url(url).method(method, body ?: if (needsBody) ByteArray(0).toRequestBody() else null)
        rb.header("Accept", "application/json")
        appVersion?.let { rb.header(AppVersionHeader.NAME, it) }
        DeviceOsHeader.current()?.let { rb.header(DeviceOsHeader.NAME, it) }
        headers.forEach { (k, v) -> rb.header(k, v) }
        // Generation first: a save between the two reads then only makes this request look older, never newer.
        val sentAt = session.generation
        if (auth == Auth.Session) {
            if (paced && _suspended.value && clock() - suspendedAt < SUSPENDED_RETRY_MS) throw ServerException(0, "network", null, null, suspended = true) // paced: "not now", never a made-up refusal
            val s = session.current ?: throw ServerException(401, "unauthorized", null, null)
            rb.header("Authorization", "Bearer ${s.token}")
        }
        return rb.build() to sentAt
    }

    private suspend fun perform(
        client: OkHttpClient, method: String, path: String, body: RequestBody?, auth: Auth, headers: Map<String, String>,
    ): RawResponse {
        val (request, sentAt) = buildRequest(method, path, body, auth, headers)
        val response = try {
            client.newCall(request).await()
        } catch (e: CancellationException) {
            throw e
        } catch (e: IOException) {
            throw ServerException(0, "network", null, null)
        }
        val outcome = withContext(io) {
            response.use { r ->
                val data = try {
                    r.body.bytes()
                } catch (e: IOException) {
                    throw ServerException(0, "network", null, null)
                }
                when {
                    r.code in 200..299 -> RawResponse(r.code, data, r.headers.toMultimap().mapValues { it.value.first() })
                    r.code in 300..399 -> ServerException(r.code, "redirect", null, null)
                    else -> mapError(r.code, r.header("Retry-After"), data)
                }
            }
        }
        if (outcome is RawResponse) {
            if (auth == Auth.Session) noteReachable()
            return outcome
        }
        outcome as ServerException
        if (outcome.status == 401 && auth == Auth.Session) handleUnauthorized(sentAt, outcome.code == "unauthorized")
        if (outcome.code == "account_suspended" && auth == Auth.Session) {
            noteSuspended()
            // "Not now", never "no": every caller already retries a network failure and none reads this as a refusal.
            throw ServerException(0, "network", null, null, suspended = true)
        }
        throw outcome
    }

    /** The WebSocket upgrade request (`GET /v1/ws`, same host, Bearer header); null when signed out. */
    internal fun liveEndpoint(): LiveEndpoint? {
        val url = resolveSameHost("/v1/ws")
        val sentAt = session.generation
        val s = session.current ?: return null
        val request = Request.Builder().url(url).header("Authorization", "Bearer ${s.token}")
            .apply {
                appVersion?.let { header(AppVersionHeader.NAME, it) }
                DeviceOsHeader.current()?.let { header(DeviceOsHeader.NAME, it) }
            }.build()
        return LiveEndpoint(request, sentAt)
    }

    /** Close code 4003: the server revoked this device. */
    internal suspend fun handleRevoked(generation: Int): SignOutReason = handleUnauthorized(generation, serverError = true, revoked = true)

    /** A 401 on the WebSocket upgrade (its body is not read): revoked only if a second call confirms it. */
    internal suspend fun handleUpgradeUnauthorized(generation: Int): SignOutReason = handleUnauthorized(generation, serverError = true)

    internal class LiveEndpoint(val request: Request, val generation: Int)

    /**
     * Signs out once per session generation and tells the app why ([SignOutReason]). The confirming call runs before the
     * session is cleared, with the same token, and never comes back here.
     */
    private suspend fun handleUnauthorized(sentAt: Int, serverError: Boolean, revoked: Boolean = false): SignOutReason {
        var reason = SignOutReason.SessionEnded
        val first = unauthorizedLock.withLock {
            // A login (save) since the request was sent means the 401 is about an old token.
            if (session.generation != sentAt || signedOutAtGeneration == sentAt) return@withLock false
            reason = when {
                revoked -> SignOutReason.Revoked
                serverError && confirmUnauthorized() -> SignOutReason.Revoked
                else -> SignOutReason.SessionEnded
            }
            val cleared = withContext(io) {
                try {
                    session.clear()
                    true
                } catch (e: Exception) {
                    false
                }
            }
            // If the storage delete failed, the next 401 tries again; the app is still told to sign out.
            if (cleared) signedOutAtGeneration = sentAt
            true
        }
        if (first) {
            try {
                onUnauthorized?.invoke(reason)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // The caller still gets the 401.
            }
        }
        return reason
    }

    /** True only when `GET /v1/me` with the current token is also the server's own 401 `unauthorized`. */
    private suspend fun confirmUnauthorized(): Boolean {
        // Not paced: a revoked device must be told so even while the app believes the account is suspended.
        val request = try {
            buildRequest("GET", "/v1/me", null, Auth.Session, emptyMap(), paced = false).first
        } catch (_: ServerException) {
            return false
        }
        return try {
            jsonHttp.newCall(request).await().use { r ->
                val data = withContext(io) { r.body.bytes() }
                r.code == 401 && mapError(r.code, null, data).code == "unauthorized"
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        }
    }

    private fun mapError(status: Int, retryAfter: String?, data: ByteArray): ServerException {
        val retry = retryAfter?.trim()?.toIntOrNull()
        try {
            val root = ServerJson.json.parseToJsonElement(data.decodeToString()) as? JsonObject
            val error = root?.get("error") as? JsonObject
            val code = (error?.get("code") as? JsonPrimitive)?.takeIf { it.isString }?.content
            if (error != null && code != null) {
                val details = (error["details"] as? JsonObject)
                    ?.mapNotNull { (k, v) -> (v as? JsonPrimitive)?.longOrNull?.let { k to it } }
                    ?.toMap()
                return ServerException(status, code, retry, details)
            }
        } catch (_: Exception) {
        }
        return ServerException(status, "unknown", retry, null)
    }

    private companion object {
        val JSON = "application/json".toMediaType()
        val LOOPBACK = setOf("localhost", "127.0.0.1", "::1")

        fun urlFor(address: ServerAddress): HttpUrl {
            require(address.secure || address.host in LOOPBACK) { "plain http is only for loopback" }
            return HttpUrl.Builder().scheme(if (address.secure) "https" else "http").host(address.host)
                .apply { address.port?.let { port(it) } }.build()
        }
    }
}

private suspend fun Call.await(): Response = suspendCancellableCoroutine { cont ->
    cont.invokeOnCancellation { cancel() }
    enqueue(object : Callback {
        override fun onFailure(call: Call, e: IOException) {
            if (cont.isActive) cont.resumeWithException(e)
        }

        override fun onResponse(call: Call, response: Response) {
            cont.resume(response) { _, _, _ -> response.close() }
        }
    })
}
