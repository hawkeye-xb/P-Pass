// 失败红卡渲染闸门测试：主文案不含错误代码或安抚话，原文仅入折叠 detail 与诊断导出。
package com.hawkeyexb.ppass.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

class TroubleTextTest {

    /** 卡面钦定的输入形状：iroh 原始错误 dump。 */
    private val rawIrohError =
        """IrohError { kind: KeyParsing, message: "invalid public key: length 12, expected 32" }"""

    // ── 主文案绝不含代码碎片（验收第 2 条） ────────────────────────

    @Test
    fun rawIrohErrorNeverReachesMainCopy() {
        val t = troubleTextOf(
            rawError = rawIrohError,
            humanBody = zhStrings().getValue("run_failed"),
        )
        assertFalse("主文案不得含 '{': ${t.main}", t.main.contains("{"))
        assertFalse("主文案不得含 'kind:': ${t.main}", t.main.contains("kind:"))
        assertFalse("主文案不得含错误类名 'IrohError': ${t.main}", t.main.contains("IrohError"))
    }

    @Test
    fun exceptionDumpAlsoStaysOutOfMainCopy() {
        // BackupUiStateHolder catch 的真实形状：Throwable.toString()。
        val dump = IllegalStateException("backup.begin failed: err.backup_failed").toString()
        val t = troubleTextOf(rawError = dump, humanBody = zhStrings().getValue("run_failed"))
        assertFalse("主文案不得含异常类名: ${t.main}", t.main.contains("IllegalStateException"))
        assertFalse("主文案不得含 msg_key: ${t.main}", t.main.contains("err.backup_failed"))
    }

    // ── 详情字段才含原文（折叠区 + 诊断路径的输入） ────────────────

    @Test
    fun detailKeepsTheFullRawError() {
        val t = troubleTextOf(rawError = rawIrohError, humanBody = "人话正文")
        assertTrue("详情必须含原文 kind 字段: ${t.detail}", t.detail.contains("kind: KeyParsing"))
        assertTrue("详情必须含原文 message: ${t.detail}", t.detail.contains("invalid public key"))
        assertEquals("详情 = 原文（仅 trim）", rawIrohError, t.detail)
    }

    // ── 资源级红线：红卡人话正文只说现状和出路，自身不含代码 ──────

    @Test
    fun redCardHumanCopySaysWhatHappenedAndCarriesNoCode() {
        val zh = zhStrings()
        // 配对失效卡仅陈述现状与出路，不含安抚话与代码碎片。
        val pairingLost = zh.getValue("pairing_lost_body")
        assertTrue("pairing_lost_body 要给出路「重新配对」: $pairingLost", pairingLost.contains("重新配对"))
        assertFalse("pairing_lost_body 不再写安抚话: $pairingLost", pairingLost.contains("没丢"))
        assertFalse("pairing_lost_body 不得含代码碎片", pairingLost.contains("{") || pairingLost.contains("kind:"))
        // 失败超上限后引导点「再试一次」，不承诺无限自动重试且不含代码碎片。
        val runFailed = zh.getValue("run_failed")
        assertEquals("run_failed 必须是定稿文案", "有照片没能备份。", runFailed)
        assertFalse("run_failed 不许承诺自动重试: $runFailed", runFailed.contains("自动再试"))
        assertFalse("run_failed 不得含代码碎片", runFailed.contains("{") || runFailed.contains("kind:"))
        // 配对失效主按钮 = 「重新配对」（进去后可扫码也可输入配对码）。
        assertEquals("重新配对", zh.getValue("reconnect"))
        // 普通失败主按钮 = 「再试一次」语义。
        assertEquals("再试一次", zh.getValue("try_again"))
    }

    // ── 工具：解析真实 values-zh/strings.xml（同 BackupStatusTest 手法）──

    private fun zhStrings(): Map<String, String> {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found above ${System.getProperty("user.dir")}")
        }
        val xml = File(dir, "apps/android/app/src/main/res/values-zh/strings.xml")
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(xml)
        val nodes = doc.getElementsByTagName("string")
        val result = LinkedHashMap<String, String>()
        for (i in 0 until nodes.length) {
            val el = nodes.item(i) as Element
            result[el.getAttribute("name")] = el.textContent?.trim().orEmpty()
        }
        return result
    }
}
