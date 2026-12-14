package com.hawkeyexb.ppass.ui

import java.io.File
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * #1886 / #1882 / #2370：照片页顶栏 3 项筛选已折叠为 Material 3 原生 `DropdownMenu`
 * （触发器保留 `heightIn(min = 40.dp)` 与 `zIndex(1f)` 防止网格滚动触控区外溢遮挡），
 * 同时保留 `ViewerAction` 自适应最小高度。
 */
class ScopeTimeChipLayoutTest {

    private fun source(rel: String): String {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found")
        }
        return File(dir, "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/$rel").readText()
    }

    /** 反证：把照片页筛选下拉触发器改回固定高度本条即红。 */
    @Test
    fun filter_dropdown_height_is_a_minimum_not_a_fixed_height() {
        val photos = source("PhotosScreen.kt")
        assertTrue("筛选下拉触发器必须使用最小高度", photos.contains("heightIn(min = 40.dp)"))
        assertFalse("写死固定高度会让大字号标签被裁掉", photos.contains("Modifier.height(36.dp)"))
    }

    /** 反证：删掉筛选下拉菜单中的三项或把 ViewerAction 改回固定高度，本条即红。 */
    @Test
    fun photos_timeline_uses_native_dropdown_menu_and_viewer_actions_grow() {
        val photos = source("PhotosScreen.kt")
        assertTrue("照片页筛选必须使用原生 DropdownMenu", photos.contains("DropdownMenu("))
        for (chip in listOf("chip_all", "chip_local", "chip_family")) {
            assertTrue("照片页筛选必须包含 $chip", photos.contains("R.string.$chip"))
        }
        assertTrue(
            "查看页按钮要只有最小高度（换行时自己长高）",
            photos.contains("modifier = modifier.heightIn(min = height)"),
        )
        assertFalse(
            "写死固定高度会让换行后的标签被裁掉",
            photos.contains("modifier = modifier.height(height)"),
        )
    }

    /**
     * #1882：筛选入口必须压在下方的滚动网格之上，否则网格向上滚动时，顶边被裁剩 1px 的
     * 可点卡片会把自己的虚拟触控框外扩 24dp，遮住上面的筛选控件。
     */
    @Test
    fun scrolled_card_touch_bounds_would_clip_chip_to_32dp_without_stacking() {
        val pxPerDp = 450.0 / 160.0 // 2.8125
        val chipTopPx = 317.0
        val chipBottomPx = 452.0
        val gridViewportTopPx = 474.0
        val cardTouchExpansionPx = 24.0 * pxPerDp
        val cardTouchTopPx = gridViewportTopPx - cardTouchExpansionPx
        assertEquals("顶边残片触控框上边 = 474 − 24dp", 406.5, cardTouchTopPx, 0.01)

        val clippedHeightPx = cardTouchTopPx - chipTopPx
        val clippedHeightDp = clippedHeightPx / pxPerDp
        assertTrue(
            "被遮挡后触控区只剩 ~32dp（实测 ${"%.1f".format(clippedHeightDp)}dp）",
            abs(clippedHeightDp - 32.0) <= 0.5,
        )
        assertTrue("32dp 低于 48dp 无障碍下限", clippedHeightDp < 48.0)
        assertEquals("完整触控区仍是 48dp", 135.0, chipBottomPx - chipTopPx, 0.01)
    }

    /** 反证：删掉照片页筛选下拉触发器的 `.zIndex(1f)` 或重新套回手搓胶囊边框，本条即红。 */
    @Test
    fun photos_filter_row_is_stacked_above_the_scrolling_grid() {
        val photos = source("PhotosScreen.kt")
        val idx = photos.indexOf("photos_filter_dropdown")
        assertTrue("找不到 photos_filter_dropdown", idx > 0)
        val window = photos.substring((idx - 350).coerceAtLeast(0), (idx + 600).coerceAtMost(photos.length))
        assertTrue("筛选下拉触发器必须抬到网格之上", window.contains(".zIndex(1f)"))
        assertTrue("筛选下拉触发器必须保留最小高度", window.contains("heightIn(min = 40.dp)"))
        assertTrue("筛选下拉触发器必须使用原生 TextButton", window.contains("TextButton("))
        assertFalse("筛选下拉触发器不得手搓胶囊框", window.contains("RoundedCornerShape(999.dp)"))
        assertFalse("筛选下拉触发器不得按 isFiltered 切换字号或边框", window.contains("isFiltered"))
        assertTrue("筛选下拉触发器 3 态必须统一使用 titleMedium", window.contains("MaterialTheme.typography.titleMedium"))
    }
}
