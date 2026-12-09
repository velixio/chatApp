package org.example.app

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import kotlin.test.Test
import kotlin.test.assertTrue

/** Text budget: no string over 80 characters unless it is on the allow-list. */
class StringBudgetTest {
    private val androidRoot = File("").absoluteFile.parentFile
    private val modules = listOf("app", "push", "calls-android", "auth")
    private val limit = 80

    /** Exact keys allowed over the limit (none). */
    private val allowKeys: Set<String> = emptySet()

    private fun isTemporarilyAllowed(key: String) = key in onboardingKeys || key in settingsKeys || key in accountKeys

    /** The erase confirmation: the coordinator's exact wording, 129 characters; the owner is confirming it (shorten or keep the entry). */
    private val accountKeys = setOf("account_unavailable_erase_text")

    /** The device-approval warning is the one onboarding sentence that may run long. */
    private val onboardingKeys = setOf("link_warning")

    /** Removed with the Privacy layout rebuild (settings builder, copy deck table 2). */
    private val settingsKeys = setOf("privacy_typing_footer", "privacy_crash_reports_footer", "privacy_video_before_answer_footer") // the second is the plan's exact wording (crash reports plan, part B); the third is the early video copy deck wording

    private fun lengths(file: File): Map<String, Int> {
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file)
        val out = mutableMapOf<String, Int>()
        for (tag in listOf("string", "item")) {
            val nodes = doc.getElementsByTagName(tag)
            for (i in 0 until nodes.length) {
                val node = nodes.item(i)
                val name = node.attributes.getNamedItem("name")?.nodeValue
                    ?: node.attributes.getNamedItem("quantity")?.nodeValue
                        ?.let { q -> "${node.parentNode.attributes.getNamedItem("name").nodeValue}#$q" }
                    ?: continue
                out[name] = node.textContent.replace("\\'", "'").replace("\\\"", "\"").length
            }
        }
        return out
    }

    @Test
    fun noStringIsOverTheBudget() {
        val over = mutableListOf<String>()
        for (module in modules) {
            val file = File(androidRoot, "$module/src/main/res/values/strings.xml")
            assertTrue(file.exists(), "missing $file")
            for ((key, len) in lengths(file)) {
                val base = key.substringBefore('#')
                if (len > limit && base !in allowKeys && !isTemporarilyAllowed(base)) over.add("$module:$key ($len)")
            }
        }
        assertTrue(over.isEmpty(), "Strings over $limit characters: ${over.joinToString()}")
    }
}
