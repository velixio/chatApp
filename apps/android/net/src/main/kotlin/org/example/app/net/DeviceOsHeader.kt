package org.example.app.net

import android.os.Build

/** The `X-Device-OS` header sent on every request to our own server: `Android <release>; <model>`. */
object DeviceOsHeader {
    const val NAME = "X-Device-OS"

    /** Null when a part is empty, longer than 64 characters or not printable ASCII (or the model holds `;`). */
    fun value(release: String?, model: String?): String? {
        if (release.isNullOrBlank()) return null
        val os = "Android ${release.trim()}"
        val m = model.orEmpty().trim()
        if (!isPart(os) || !isPart(m) || ';' in m) return null
        return "$os; $m"
    }

    private val cached: String? by lazy { runCatching { value(Build.VERSION.RELEASE, Build.MODEL) }.getOrNull() }

    /** The header for this device, computed once. */
    fun current(): String? = cached

    private fun isPart(s: String) = s.isNotEmpty() && s.length <= 64 && s.all { it in ' '..'~' }
}
