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
    enum class More { STORAGE_COMPUTER, PREVIEW_CACHE, VERSION, ABOUT, CHECK_UPDATE }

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

    fun moreRows(hasCache: Boolean, hasUpdate: Boolean): List<More> = buildList {
        add(More.STORAGE_COMPUTER)
        if (hasCache) add(More.PREVIEW_CACHE)
        add(More.VERSION)
        add(More.ABOUT)
        if (hasUpdate) add(More.CHECK_UPDATE)
    }

    fun backupRows(autoRule: Boolean): List<Backup> =
        if (autoRule) listOf(Backup.RULE, Backup.SCOPE, Backup.BACKGROUND) else listOf(Backup.RULE)

    fun selectionRows(photoPickerAvailable: Boolean): List<Selection> =
        if (photoPickerAvailable) listOf(Selection.PHOTOS, Selection.FILES) else listOf(Selection.FILES)
}
