package com.hawkeyexb.ppass.backup.flow

// Flow 引擎、导入与 UI 之间的共享契约类型。

/** 全局状态。暂停是全局的，不是 order 的状态。 */
enum class GlobalState {
    IDLE,
    RUNNING,
    /** 只有用户能解除。 */
    PAUSED,
    /** 条件不满足 / 桌面不可达或不健康，由我们自动恢复；原因见 [EngineView.waitReason]。 */
    WAITING,
}

/** 探测时桌面带回的健康状况。旧版桌面不报时为 null（视为健康）。 */
data class DesktopHealth(
    val freeBytes: Long?,
    val libraryWritable: Boolean = true,
    val indexOk: Boolean = true,
) {
    val lowSpace: Boolean get() = freeBytes != null && freeBytes < LOW_SPACE_BYTES

    /** 盘满阈值：与 `libraryWritable=false` 区分「文件夹打不开」与「盘满（ENOSPC）」。 */
    val criticallyLow: Boolean get() = freeBytes != null && freeBytes < CRITICALLY_LOW_BYTES

    companion object {
        const val LOW_SPACE_BYTES: Long = 5L * 1024 * 1024 * 1024

        /** 与 daemon 的 `SPACE_RESERVE_BYTES`（crates/daemon/src/flow_delivery.rs）
         *  同值；改一边要同步另一边（Flow555 测试钉住）。 */
        const val CRITICALLY_LOW_BYTES: Long = 256L * 1024 * 1024
    }
}

/** 对端失败的具体原因：桌面自身的问题，不计入这张照片的失败次数。 */
/** 桌面返回 `internal` 错因（电脑端自身错误）。 */
enum class PeerFailureKind { STORAGE_FULL, LIBRARY_UNAVAILABLE, STORAGE_ERROR, DESKTOP_INTERNAL }

/** UI 与 FGS 通知读的唯一视图。[pending] 是现算的待办张数。 */
data class EngineView(
    val state: GlobalState = GlobalState.IDLE,
    /** 仅 [GlobalState.WAITING] 时非空。 */
    val waitReason: WaitReason? = null,
    val pending: Int = 0,
    val doneThisRound: Int = 0,
    val current: CurrentItem? = null,
    val desktopHealth: DesktopHealth? = null,
)

/** 导入结果：流式读一次原图，得到 BLAKE3。 */
internal sealed interface ImportResult {
    /** 读取字节是否被系统抹去了拍摄地点（见 [AndroidMediaImporter]）。 */
    data class Imported(
        val contentHash: String,
        val sizeBytes: Long,
        val byReference: Boolean,
        val locationRedacted: Boolean = false,
    ) : ImportResult
    data object SourceMissing : ImportResult
}

/**
 * 原图 → 手机侧 iroh store。引用优先（不复制内容），条件不满足回退复制。
 * 导入与供数分两步：先拿 hash 建 order，再用这张 order 的 lease [serve]。
 */
internal interface MediaImporter {
    fun import(mediaId: Long, contentUri: String, dataPath: String?): ImportResult

    /** 导入系统选择器 URI（无 `setRequireOriginal`，按普通描述符读取）。 */
    fun importPicked(contentUri: String): ImportResult = import(0L, contentUri, null)

    /** 让 provider 以这张 order 的 lease 对外供数，返回 ticket。 */
    fun serve(lease: ProviderLease): String

    /** 这份内容不再需要（桌面已有、放弃这一张）。不许抛。 */
    fun release(contentHash: String)
}

// ---- [MediaImporter.serve] 的来源级错误分类 ----

/** 供数时发现原文件在导入之后被改 / 截断（内容与导入时的 hash 对不上）→ W1 记「源已删」，不计失败。 */
class SourceChangedException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)

/** provider 端点在限时内没上线（`wait_online` 超时）→ W1 记路径失败（网络问题，不计这张照片的失败）。 */
class ProviderOfflineException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)

/**
 * 目录来源授权失效（SAF 树 URI 被撤销或根不可达），代表整个来源暂不可用，区别于单张 [SourceMissingException]。
 * 引擎捕获后进 [WaitReason.SOURCE_UNAVAILABLE]，不推进游标也不标源缺失或单张失败。
 */
class SourceUnavailableException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)
