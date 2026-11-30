package com.hawkeyexb.ppass.backup

/** 备份触发档位，仅在运行条件检测上有区别。 */
enum class BackupTier {
    /** 人在场非直接命令（打开 App / 改完范围返回）。 */
    USER_PRESENT,
    /** 机器自动触发（新照片 / 周期兜底）。 */
    BACKGROUND,
    /** 用户手点「立即备份」：人在场明确指令，压过自动规则限制（不检条件）。 */
    MANUAL,
}

/** WorkManager 约束纯数据描述（不依赖 `androidx.work`，便于 JVM 单测）。 */
data class BackupConstraintsSpec(
    /** 取代 `requiresCharging`，避免部分机型充到上限呈 NOT_CHARGING 误杀任务。 */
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

/** 单轮最多短退避重试 2 次（扛网络瞬断），第 3 次放弃交由后续触发事件捞回。 */
const val MAX_BACKUP_RETRIES = 2

fun shouldRetryAfter(consecutiveFailures: Int): Boolean =
    consecutiveFailures <= MAX_BACKUP_RETRIES

/** 新相册判定：[known] 为 null（全量模式）不标新；否则返回未曾见过且默认不勾选的新相册集合。 */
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
