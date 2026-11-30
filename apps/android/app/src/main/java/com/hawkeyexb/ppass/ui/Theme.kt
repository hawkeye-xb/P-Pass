// Material3 主题：将 PPColor 映射至 M3 colorScheme（primary 取 Ink，开关 Safe 色在 RuleSwitchRow 单独指定）。
// 仅支持暖纸浅色外观，不跟随系统深色也不启用 dynamicColorScheme（避免三星按壁纸取色）。
package com.hawkeyexb.ppass.ui

import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import com.hawkeyexb.ppass.ui.theme.PPShapes
import com.hawkeyexb.ppass.ui.theme.PPTypography

/** 槽位成对给全：contentColorFor(bg) 按 scheme 查表，漏了 on- 色会让现有 Surface 的内容色变。 */
val PPColorScheme: ColorScheme = lightColorScheme(
    primary = PPColor.Ink,
    onPrimary = PPColor.Paper,
    primaryContainer = PPColor.Linen,
    onPrimaryContainer = PPColor.Ink,
    inversePrimary = PPColor.Paper,
    secondary = PPColor.Ink60,
    onSecondary = PPColor.Paper,
    secondaryContainer = PPColor.Linen,
    onSecondaryContainer = PPColor.Ink,
    tertiary = PPColor.Ink60,
    onTertiary = PPColor.Paper,
    tertiaryContainer = PPColor.Linen,
    onTertiaryContainer = PPColor.Ink,
    background = PPColor.Paper,
    onBackground = PPColor.Ink,
    surface = PPColor.Paper,
    onSurface = PPColor.Ink,
    surfaceVariant = PPColor.Linen,
    onSurfaceVariant = PPColor.Ink60,
    // tonalElevation 叠色用 Paper 叠 Paper，等于不叠。
    surfaceTint = PPColor.Paper,
    inverseSurface = PPColor.Ink,
    inverseOnSurface = PPColor.Paper,
    error = PPColor.Act,
    onError = PPColor.Paper,
    errorContainer = PPColor.ActBg,
    onErrorContainer = PPColor.Act,
    // 开关关闭态：滑块与描边取 outline，轨道取 surfaceContainerHighest。
    outline = PPColor.Ink40,
    outlineVariant = PPColor.Divider,
    surfaceBright = PPColor.Paper,
    surfaceDim = PPColor.Canvas,
    // AlertDialog 底取 surfaceContainerHigh——与界面同一张纸。
    surfaceContainerLowest = PPColor.Paper,
    surfaceContainerLow = PPColor.Paper,
    surfaceContainer = PPColor.Paper,
    surfaceContainerHigh = PPColor.Paper,
    surfaceContainerHighest = PPColor.Hairline,
)

@Composable
fun PPTheme(
    content: @Composable () -> Unit,
) {
    MaterialTheme(
        colorScheme = PPColorScheme,
        typography = PPTypography,
        shapes = PPShapes,
        content = content,
    )
}
