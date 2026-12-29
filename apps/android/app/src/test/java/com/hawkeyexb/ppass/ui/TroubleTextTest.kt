// 失败红卡渲染闸门测试：配对失效与单条重试。
package com.hawkeyexb.ppass.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

class TroubleTextTest {

    // ── 资源级红线：红卡人话正文只说现状和出路，自身不含代码 ──────

    @Test
    fun redCardHumanCopySaysWhatHappenedAndCarriesNoCode() {
        val zh = zhStrings()
        // 配对失效卡仅陈述现状与出路，不含安抚话与代码碎片。
        val pairingLost = zh.getValue("pairing_lost_body")
        assertTrue("pairing_lost_body 要给出路「重新配对」: $pairingLost", pairingLost.contains("重新配对"))
        assertFalse("pairing_lost_body 不再写安抚话: $pairingLost", pairingLost.contains("没丢"))
        assertFalse("pairing_lost_body 不得含代码碎片", pairingLost.contains("{") || pairingLost.contains("kind:"))
        // 配对失效主按钮 = 「重新配对」（进去后可扫码也可输入配对码）。
        assertEquals("重新配对", zh.getValue("reconnect"))
        assertEquals("重试", zh.getValue("sync_retry"))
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
