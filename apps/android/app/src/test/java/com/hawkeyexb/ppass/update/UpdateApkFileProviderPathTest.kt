package com.hawkeyexb.ppass.update

import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * 验证下载 APK 路径严格位于 FileProvider `<cache-path>` 声明目录之下（避免 SimplePathStrategy 截取越界）
 * 及 manifest 声明了 `REQUEST_INSTALL_PACKAGES`。
 */
class UpdateApkFileProviderPathTest {

    private fun appMain(): File {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found above ${System.getProperty("user.dir")}")
        }
        return File(dir, "apps/android/app/src/main")
    }

    /** file_paths.xml 里所有 `<cache-path>` 的 path 属性。 */
    private fun cachePathRoots(): List<String> {
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder()
            .parse(File(appMain(), "res/xml/file_paths.xml"))
        val nodes = doc.getElementsByTagName("cache-path")
        return (0 until nodes.length).map { (nodes.item(it) as Element).getAttribute("path") }
    }

    @Test
    fun update_apk_sits_strictly_inside_a_declared_cache_path_directory() {
        val cacheDir = File("/data/user/0/com.hawkeyexb.ppass/cache")
        // 按身份分子目录（update/<key>/ppass-update.apk）须同样位于声明根下，按 `/` 分隔以跨宿主 OS 一致。
        val apk = updateArtifactsOf(cacheDir, downloadIdentityOf("0.9.12", "https://x.invalid/a.apk", "ab".repeat(32))).apk.invariantSeparatorsPath
        val roots = cachePathRoots().map { File(cacheDir, it).invariantSeparatorsPath.trimEnd('/') }
        assertTrue(
            "更新 APK $apk 不在任何 <cache-path> 目录之下（声明的根：$roots）；" +
                "FileProvider.getUriForFile 会越界抛异常，安装器拉不起来",
            roots.any { apk.startsWith("$it/") },
        )
    }

    /** targetSdk ≥ 26 须声明 `REQUEST_INSTALL_PACKAGES`，否则系统安装器静默退出。 */
    @Test
    fun manifest_declares_request_install_packages() {
        val manifest = File(appMain(), "AndroidManifest.xml").readText()
        assertTrue(
            "manifest 缺 <uses-permission android:name=\"android.permission.REQUEST_INSTALL_PACKAGES\" />",
            manifest.contains("android:name=\"android.permission.REQUEST_INSTALL_PACKAGES\""),
        )
    }
}
