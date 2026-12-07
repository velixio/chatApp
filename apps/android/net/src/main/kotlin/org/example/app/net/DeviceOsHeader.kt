package org.example.app.net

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

    @Volatile
    private var cached: String? = null

    /** Set once at app start (this module is plain JVM, so it cannot read `android.os.Build` itself). */
    fun install(release: String?, model: String?) {
        cached = value(release, model)
    }

    /** The header for this device, or null before [install]. */
    fun current(): String? = cached

    private fun isPart(s: String) = s.isNotEmpty() && s.length <= 64 && s.all { it in ' '..'~' }
}
