package com.hawkeyexb.ppass.backup

/** 备份触发档位，仅在运行条件检测上有区别。 */
enum class BackupTier {
    USER_PRESENT,
    BACKGROUND,
    MANUAL,
}

data class BackupConstraintsSpec(
    val requiresBatteryNotLow: Boolean,
    val requiresUnmetered: Boolean,
)

/**
 * 各档约束：后台档用 `requiresBatteryNotLow` 而非 `requiresCharging`（OEM 电池保护充到上限会呈
 * `NOT_CHARGING` 导致后台任务被系统掐掉）；手动档不读 settings，零约束立即执行。
 */
fun constraintsFor(tier: BackupTier, settings: BackupSettingsState): BackupConstraintsSpec =
    when (tier) {
        BackupTier.MANUAL -> BackupConstraintsSpec(
            requiresBatteryNotLow = false,
            requiresUnmetered = false,
        )
        BackupTier.USER_PRESENT -> BackupConstraintsSpec(
            requiresBatteryNotLow = false,
            requiresUnmetered = settings.wifiOnly,
        )
        BackupTier.BACKGROUND -> BackupConstraintsSpec(
            requiresBatteryNotLow = true,
            requiresUnmetered = settings.wifiOnly,
        )
    }

const val MAX_BACKUP_RETRIES = 2

fun shouldRetryAfter(consecutiveFailures: Int): Boolean =
    consecutiveFailures <= MAX_BACKUP_RETRIES

fun newAlbumIds(current: Set<Long>, known: Set<Long>?): Set<Long> =
    if (known == null) emptySet() else current - known

/**
 * API 34+ 部分照片授权判定。系统升级到完整授权时不会撤销历史 `READ_MEDIA_VISUAL_USER_SELECTED`，
 * 因此 `imagesGranted` 本身即完整授权充分条件。
 */
fun isPartialMediaAccess(
    imagesGranted: Boolean,
    visualSelectedGranted: Boolean,
    sdkInt: Int,
): Boolean = sdkInt >= 34 && !imagesGranted && visualSelectedGranted

/**
 * 相册权限三档。`imagesGranted`（API 33+ 为 `READ_MEDIA_IMAGES`，低版本为 `READ_EXTERNAL_STORAGE`）是完整授权的充分条件。
 */
enum class MediaAccess {
    /** 完整相册权限——正常三元组。 */
    FULL,

    /** 只给了部分照片（API 34+）——N/M 是假数，出引导卡。 */
    PARTIAL,

    /** 一张都看不到——出引导卡，绝不能显示「照片都存好了」。 */
    NONE,
}

fun mediaAccessOf(
    imagesGranted: Boolean,
    visualSelectedGranted: Boolean,
    sdkInt: Int,
): MediaAccess = when {
    imagesGranted -> MediaAccess.FULL
    isPartialMediaAccess(imagesGranted, visualSelectedGranted, sdkInt) -> MediaAccess.PARTIAL
    else -> MediaAccess.NONE
}

/** 仅完整相册权限（API 33+ 含 `READ_MEDIA_VIDEO`）下，MediaStore 缺席才可判为原图被删。 */
fun mediaAbsenceTrusted(imagesGranted: Boolean, videoGranted: Boolean, sdkInt: Int): Boolean =
    imagesGranted && (sdkInt < 33 || videoGranted)
