package com.hawkeyexb.ppass.i18n

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test
import java.io.File

/**
 * Pure-JVM tests for DiagText resolution, en/zh key parity, placeholder formatting,
 * unknown key fallback, and repo-to-app assets parity.
 */
class DiagTextTest {

    private fun repoRoot(): File {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "assets/i18n").isDirectory) {
            dir = dir.parentFile ?: error("assets/i18n not found above ${System.getProperty("user.dir")}")
        }
        return dir
    }

    private fun dict(lang: String): String =
        File(repoRoot(), "assets/i18n/$lang.json").readText()

    /** Key list via names()——Android 框架的 org.json 是老版本：没有 keySet()，
     *  keys() 返回的 Iterator 的 toList() 扩展在此 stdlib 配置下不解析。 */
    private fun keysOf(dictJson: String): List<String> {
        val arr = org.json.JSONObject(dictJson).names() ?: org.json.JSONArray()
        return (0 until arr.length()).map { arr.getString(it) }
    }

    @Test
    fun every_diag_key_resolves_in_both_languages() {
        val enKeys = keysOf(dict("en"))
        val zhKeys = keysOf(dict("zh"))
        assertEquals("en/zh 字典 key 集必须一致", enKeys.sorted(), zhKeys.sorted())

        for (key in enKeys) {
            val enText = DiagText.resolveFromJson(dict("en"), key)
            val zhText = DiagText.resolveFromJson(dict("zh"), key)
            assertFalse("en 翻译缺失或为空: $key", enText.isNullOrBlank())
            assertFalse("zh 翻译缺失或为空: $key", zhText.isNullOrBlank())
        }
    }

    // 使用内联样例字典测占位符替换（手机端仅打包跨端 msg_key）。
    @Test
    fun placeholder_formatting_works() {
        val en = """{"ui.paired_count": "Paired devices: {n}"}"""
        val withVars = DiagText.resolveFromJson(en, "ui.paired_count", mapOf("n" to "3"))
        assertEquals("Paired devices: 3", withVars)
        // 无变量时占位符原样保留（调用方负责传参）
        val raw = DiagText.resolveFromJson(en, "ui.paired_count")
        assertEquals("Paired devices: {n}", raw)
    }

    @Test
    fun unknown_key_returns_null_not_crash() {
        assertNull(DiagText.resolveFromJson(dict("en"), "err.brand_new_from_future_server"))
        assertNull(DiagText.resolveFromJson(dict("zh"), "err.unknown"))
    }

    @Test
    fun bundled_assets_never_drift_from_repo_source() {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found above ${System.getProperty("user.dir")}")
        }
        for (lang in listOf("en", "zh")) {
            val bundled = File(dir, "apps/android/app/src/main/assets/i18n/$lang.json").readText()
            val source = File(dir, "assets/i18n/$lang.json").readText()
            assertEquals("捆绑的 $lang.json 与仓库源发生漂移——重新拷贝 assets/i18n/", source, bundled)
        }
    }
}
