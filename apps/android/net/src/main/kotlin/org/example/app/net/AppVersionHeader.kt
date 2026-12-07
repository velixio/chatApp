package org.example.app.net

/** The `X-App-Version` header the app sends to its own server: `android/<versionName> (<versionCode>)`. */
object AppVersionHeader {
    const val NAME = "X-App-Version"

    private val versionPattern = Regex("[0-9]+(\\.[0-9]+)*")
    private val buildPattern = Regex("[0-9]+")

    /** Null unless [version] is digits and dots; the build is left out unless it is digits only. */
    fun value(platform: String, version: String?, build: String?): String? {
        if (platform != "android" && platform != "ios" && platform != "macos") return null
        if (version == null || !versionPattern.matches(version)) return null
        return if (build != null && buildPattern.matches(build)) "$platform/$version ($build)" else "$platform/$version"
    }
}
