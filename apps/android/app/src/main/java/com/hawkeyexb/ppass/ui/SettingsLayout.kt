package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R

internal object SettingsLayout {
    enum class Group(val headerRes: Int? = null) {
        BACKUP(null),
        SELECTION(R.string.settings_section_single_transfer),
        CONDITIONS(R.string.settings_section_preferences),
    }
    enum class Backup { RULE, SCOPE, BACKGROUND }
    enum class Condition { WIFI, NOTIFICATIONS, MORE }
    enum class More { STORAGE_COMPUTER, PREVIEW_CACHE, LANGUAGE, VERSION, ABOUT, CHECK_UPDATE }

    /**
     * 主设置列表（含备份、单次传输、偏好设置）与「更多」子页的统一行路由模型：
     * 任何设置项（如清理缓存）归属唯一容器，渲染层直接消费 [mainConditionRowIds] 与 [moreRows]。
     */
    enum class SettingsRowId {
        WIFI,
        NOTIFICATIONS,
        MORE,
        STORAGE_COMPUTER,
        PREVIEW_CACHE,
        LANGUAGE,
        VERSION,
        ABOUT,
        CHECK_UPDATE,
    }

    enum class Selection(val labelRes: Int) {
        PHOTOS(R.string.pick_from_photos_label),
        FILES(R.string.pick_from_files_label);

        fun request(photos: () -> Unit, files: () -> Unit) {
            when (this) {
                PHOTOS -> photos()
                FILES -> files()
            }
        }
    }

    val sections: List<Group> = listOf(Group.BACKUP, Group.SELECTION, Group.CONDITIONS)
    val conditionRows: List<Condition> = listOf(Condition.WIFI, Condition.NOTIFICATIONS, Condition.MORE)

    fun mainConditionRowIds(hasCache: Boolean): List<SettingsRowId> =
        conditionRows.map {
            when (it) {
                Condition.WIFI -> SettingsRowId.WIFI
                Condition.NOTIFICATIONS -> SettingsRowId.NOTIFICATIONS
                Condition.MORE -> SettingsRowId.MORE
            }
        }

    fun moreRowIds(hasCache: Boolean, hasUpdate: Boolean): List<SettingsRowId> =
        moreRows(hasCache = hasCache, hasUpdate = hasUpdate).map {
            when (it) {
                More.STORAGE_COMPUTER -> SettingsRowId.STORAGE_COMPUTER
                More.PREVIEW_CACHE -> SettingsRowId.PREVIEW_CACHE
                More.LANGUAGE -> SettingsRowId.LANGUAGE
                More.VERSION -> SettingsRowId.VERSION
                More.ABOUT -> SettingsRowId.ABOUT
                More.CHECK_UPDATE -> SettingsRowId.CHECK_UPDATE
            }
        }

    fun moreRows(hasCache: Boolean, hasUpdate: Boolean): List<More> = buildList {
        add(More.STORAGE_COMPUTER)
        if (hasCache) add(More.PREVIEW_CACHE)
        add(More.LANGUAGE)
        add(More.VERSION)
        add(More.ABOUT)
        if (hasUpdate) add(More.CHECK_UPDATE)
    }

    fun backupRows(autoRule: Boolean): List<Backup> =
        if (autoRule) listOf(Backup.RULE, Backup.SCOPE, Backup.BACKGROUND) else listOf(Backup.RULE)

    fun selectionRows(photoPickerAvailable: Boolean): List<Selection> =
        if (photoPickerAvailable) listOf(Selection.PHOTOS, Selection.FILES) else listOf(Selection.FILES)
}
