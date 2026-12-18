// The two-tab shell (Photos and Backup): flat bottom bar with a top divider.
// Selected vs unselected state is expressed by color, label weight, and icon morphology.
package com.hawkeyexb.ppass.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.hawkeyexb.ppass.R

internal val TWO_TABS_BAR_HEIGHT: Dp = 64.dp
internal val TWO_TABS_DIVIDER_HEIGHT: Dp = 1.dp
internal val TWO_TABS_TOTAL_HEIGHT: Dp = TWO_TABS_BAR_HEIGHT + TWO_TABS_DIVIDER_HEIGHT
internal val LocalTwoTabsBarReservedHeight = compositionLocalOf { 0.dp }

/**
 * [showTabBar] = false 时不渲染底部主 tab 栏（用于全屏大图查看器切换至自身操作栏）。
 */
/** 首页与全屏查看器共用同一顶层 [PPScreen]（查看器打开时切至 [PPColor.SurfaceDark]，不嵌套第二层）。 */
internal fun twoTabsBackground(viewerOpen: Boolean): Color =
    if (viewerOpen) PPColor.SurfaceDark else PPColor.Paper

internal data class TabCellStyle(
    val tint: Color,
    val fontWeight: FontWeight,
)

internal fun tabCellStyle(selected: Boolean): TabCellStyle =
    if (selected) {
        TabCellStyle(tint = PPColor.Ink, fontWeight = FontWeight.Bold)
    } else {
        TabCellStyle(tint = PPColor.Ink40, fontWeight = FontWeight.Medium)
    }

/** 手机端底部 3 Tab 枚举：图库（0）/ 相册（1）/ 备份（2）。 */
internal enum class MainTab(val index: Int) {
    Gallery(0),
    Albums(1),
    Backup(2);

    companion object {
        fun fromIndex(index: Int): MainTab = entries.firstOrNull { it.index == index } ?: Gallery
    }
}

@Composable
fun TwoTabs(
    tab: Int,
    onTab: (Int) -> Unit,
    photos: @Composable () -> Unit,
    backup: @Composable () -> Unit,
    albums: (@Composable () -> Unit)? = null,
    background: Color = PPColor.Paper,
    showTabBar: Boolean = true,
    // 长期失联时在备份图标角标显示红点。
    settingsAlert: Boolean = false,
    // 系统告示条仅在「备份」tab（HomeScreen）展示。
) {
    val activeTab = MainTab.fromIndex(tab)
    val backupIndex = if (albums != null) MainTab.Backup.index else 1
    PPScreen(background = background) {
        CompositionLocalProvider(LocalTwoTabsBarReservedHeight provides TWO_TABS_TOTAL_HEIGHT) {
            Box(Modifier.fillMaxSize()) {
                Box(Modifier.fillMaxSize()) {
                    if (albums != null) {
                        when (activeTab) {
                            MainTab.Gallery -> photos()
                            MainTab.Albums -> albums()
                            MainTab.Backup -> Box(
                                Modifier
                                    .fillMaxSize()
                                    .padding(bottom = if (showTabBar) TWO_TABS_TOTAL_HEIGHT else 0.dp),
                            ) { backup() }
                        }
                    } else {
                        if (tab == 0) {
                            photos()
                        } else {
                            Box(
                                Modifier
                                    .fillMaxSize()
                                    .padding(bottom = if (showTabBar) TWO_TABS_TOTAL_HEIGHT else 0.dp),
                            ) { backup() }
                        }
                    }
                }
                if (showTabBar) {
                    Column(
                        Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .background(PPColor.Paper),
                    ) {
                        HorizontalDivider(thickness = TWO_TABS_DIVIDER_HEIGHT, color = PPColor.Border)
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .height(TWO_TABS_BAR_HEIGHT)
                                .background(PPColor.Paper)
                                .selectableGroup()
                                .testTag("two_tabs_bar"),
                        ) {
                            TabCell(
                                label = stringResource(if (albums != null) R.string.tab_gallery else R.string.tab_photos),
                                selected = tab == 0,
                                modifier = Modifier.weight(1f).testTag("tab_cell_photos"),
                                icon = { tint ->
                                    PhotosTabIcon(
                                        tint = tint,
                                        selected = tab == 0,
                                        modifier = Modifier.testTag("tab_icon_photos"),
                                    )
                                },
                                onClick = { onTab(0) },
                            )
                            if (albums != null) {
                                TabCell(
                                    label = stringResource(R.string.tab_albums),
                                    selected = tab == MainTab.Albums.index,
                                    modifier = Modifier.weight(1f).testTag("tab_cell_albums"),
                                    icon = { tint ->
                                        AlbumsTabIcon(
                                            tint = tint,
                                            selected = tab == MainTab.Albums.index,
                                            modifier = Modifier.testTag("tab_icon_albums"),
                                        )
                                    },
                                    onClick = { onTab(MainTab.Albums.index) },
                                )
                            }
                            TabCell(
                                label = stringResource(R.string.tab_settings),
                                selected = tab == backupIndex,
                                modifier = Modifier.weight(1f).testTag("tab_cell_settings"),
                                icon = { tint ->
                                    BackupTabIcon(
                                        tint = tint,
                                        selected = tab == backupIndex,
                                        modifier = Modifier.testTag("tab_icon_settings"),
                                    )
                                },
                                alert = settingsAlert,
                                onClick = { onTab(backupIndex) },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun TabCell(
    label: String,
    selected: Boolean,
    modifier: Modifier,
    icon: @Composable (Color) -> Unit,
    alert: Boolean = false,
    onClick: () -> Unit,
) {
    val style = tabCellStyle(selected)
    Column(
        modifier
            .fillMaxHeight()
            .selectable(
                selected = selected,
                role = Role.Tab,
                onClick = onClick,
            ),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        if (alert) {
            BadgedBox(
                badge = {
                    Badge(
                        containerColor = PPColor.Act,
                        modifier = Modifier.testTag("tab_alert_badge"),
                    )
                },
            ) { icon(style.tint) }
        } else {
            icon(style.tint)
        }
        Spacer(Modifier.height(3.dp))
        Text(
            label,
            fontSize = 11.5.sp,
            fontWeight = style.fontWeight,
            color = style.tint,
        )
    }
}
