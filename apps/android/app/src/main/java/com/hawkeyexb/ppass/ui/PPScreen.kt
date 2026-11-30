// 全应用唯一安全区容器：背景铺满整屏（含系统栏区域），内容通过 WindowInsets 统一让出状态栏/导航栏/挖孔区/IME，
// 并随背景相对亮度自动切换系统栏图标深浅。
package com.hawkeyexb.ppass.ui

import android.app.Activity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat

/** 系统栏图标亮度阈值：背景相对亮度 ≥ 0.5 视为浅色背景，用深色图标。 */
internal const val SYSTEM_BAR_LIGHT_APPEARANCE_THRESHOLD = 0.5f

/** 背景亮度 → `isAppearanceLightStatusBars` / `isAppearanceLightNavigationBars` 的值。
 *  true = 图标画成深色（浅色背景），false = 图标画成浅色（深色背景）。 */
internal fun isAppearanceLightFor(luminance: Float): Boolean =
    luminance >= SYSTEM_BAR_LIGHT_APPEARANCE_THRESHOLD

internal fun isAppearanceLightFor(background: Color): Boolean =
    isAppearanceLightFor(background.luminance())

/** 单个 Window 同一时刻只能有一个顶层 [PPScreen]（嵌套会二次消费安全区与锁死系统栏外观），通过 CompositionLocal 拦截嵌套。 */
internal val LocalInsidePPScreen = compositionLocalOf { false }

@Composable
fun PPScreen(
    background: Color = PPColor.Paper,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    check(!LocalInsidePPScreen.current) {
        "PPScreen must not be nested; switch the top-level PPScreen background instead."
    }
    val view = LocalView.current
    val lightAppearance = isAppearanceLightFor(background)
    if (!view.isInEditMode) {
        DisposableEffect(view, lightAppearance) {
            val window = (view.context as? Activity)?.window
            if (window != null) {
                WindowCompat.getInsetsController(window, view).apply {
                    isAppearanceLightStatusBars = lightAppearance
                    isAppearanceLightNavigationBars = lightAppearance
                }
            }
            onDispose {}
        }
    }
    CompositionLocalProvider(LocalInsidePPScreen provides true) {
        Box(
            modifier
                .fillMaxSize()
                .background(background)
                .safeDrawingPadding(),
        ) { content() }
    }
}
