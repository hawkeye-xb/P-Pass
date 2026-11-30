// 两条「已跳过」文案前缀区分门禁：`missing_source_notice_body`（源缺失）与
// `cancelled_round_cell_label`/`_value`（用户跳过）去掉占位符与空白后公共前缀须短于 4 个字符。
package com.hawkeyexb.ppass.i18n

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

class MOB100SkippedCopyDistinctTest {

    /** 共用起首词的上限：公共前缀 >= 这个长度就算「第一行分不出来」。 */
    private val maxSharedPrefix = 3

    private fun appRes(): File {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found above ${System.getProperty("user.dir")}")
        }
        return File(dir, "apps/android/app/src/main/res")
    }

    private fun keys(localeDir: String): Map<String, String> {
        val xml = File(appRes(), "$localeDir/strings.xml")
        val factory = DocumentBuilderFactory.newInstance()
        factory.isNamespaceAware = true
        val doc = factory.newDocumentBuilder().parse(xml)
        val nodes = doc.getElementsByTagName("string")
        val result = LinkedHashMap<String, String>()
        for (i in 0 until nodes.length) {
            val el = nodes.item(i) as Element
            result[el.getAttribute("name")] = el.textContent?.trim().orEmpty()
        }
        // state_pending 等带数量文案为 plurals，取 other 参与断言。
        val plurals = doc.getElementsByTagName("plurals")
        for (i in 0 until plurals.length) {
            val el = plurals.item(i) as Element
            val items = el.getElementsByTagName("item")
            for (j in 0 until items.length) {
                val item = items.item(j) as Element
                if (item.getAttribute("quantity") == "other") result[el.getAttribute("name")] = item.textContent?.trim().orEmpty()
            }
        }
        return result
    }

    /** 去掉格式化占位符与空白——比的是用户读到的第一个词，不是排版。 */
    private fun normalize(text: String): String =
        text.replace(Regex("%\\d+\\\$[a-zA-Z]"), "")
            .replace(Regex("%[a-zA-Z]"), "")
            .filterNot { it.isWhitespace() }

    private fun sharedPrefix(a: String, b: String): Int =
        a.commonPrefixWith(b).length

    private fun assertDistinct(localeDir: String) {
        val strings = keys(localeDir)
        val missingSource = normalize(strings.getValue("missing_source_notice_body"))
        val cancelled = normalize(strings.getValue("cancelled_round_cell_label"))
        val shared = sharedPrefix(missingSource, cancelled)
        assertTrue(
            "$localeDir：「源已删除、不会再重传」与「用户取消、点一下全回来」" +
                "语义正好相反，第一行必须能分开。当前公共前缀 $shared 个字符" +
                "（「${missingSource.take(shared)}」）：\n" +
                "  missing_source_notice_body   = ${strings.getValue("missing_source_notice_body")}\n" +
                "  cancelled_round_cell_label   = ${strings.getValue("cancelled_round_cell_label")}",
            shared < maxSharedPrefix,
        )
    }

    @Test
    fun zh_the_two_skipped_notices_do_not_share_a_leading_word() = assertDistinct("values-zh")

    @Test
    fun en_the_two_skipped_notices_do_not_share_a_leading_word() = assertDistinct("values")
}
