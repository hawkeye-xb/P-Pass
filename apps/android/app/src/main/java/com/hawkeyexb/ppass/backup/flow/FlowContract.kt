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

/** #2476：原配对不可变归属令牌，由配对状态与撤配/重配统一排序处签发，在进入 I/O 或导入层前绑定并贯穿全过程。 */
internal data class ImportOwnershipToken(
    val pairingId: PairingId,
    val expectedEpoch: Long,
)

/** #2476：原生导入精确句柄，按 `(contentHash, importId, revokeEpoch)` 隔离同 hash 多持有者并校验撤配代次。 */
internal data class ImportHandle(
    val contentHash: String,
    val importId: Long = 0L,
    val revokeEpoch: Long = 0L,
)

/** #2476：原生 `serve_leased` 发布的单次供数尝试租约，携带精确 `leaseGen` 供暂停、释放保留与健康快照核验。 */
internal data class ServedProviderLease(
    val lease: ProviderLease,
    val ticket: String,
    val leaseGen: Long,
)

/** 导入结果：流式读一次原图，得到 BLAKE3 与精确句柄。 */
internal sealed interface ImportResult {
    /** 读取字节是否被系统抹去了拍摄地点（见 [AndroidMediaImporter]）。 */
    data class Imported(
        val contentHash: String,
        val sizeBytes: Long,
        val byReference: Boolean,
        val locationRedacted: Boolean = false,
        val importId: Long = 0L,
        val revokeEpoch: Long = 0L,
    ) : ImportResult {
        val handle: ImportHandle get() = ImportHandle(contentHash, importId, revokeEpoch)
    }

    data object SourceMissing : ImportResult

    /** #2476：原配对撤配代次已过期（跨断开或同电脑重配），按取消/配对变化退出，绝不重领代次、绝不计单张失败。 */
    data object RevokedEpoch : ImportResult
}

/**
 * 原图 → 手机侧 iroh store。引用优先（不复制内容），条件不满足回退复制。
 * 导入与供数分两步：先拿精确句柄建 order，再凭预领预约与 lease [serve]。
 */
internal interface MediaImporter {
    fun import(mediaId: Long, contentUri: String, dataPath: String?, ownership: ImportOwnershipToken): ImportResult =
        import(mediaId, contentUri, dataPath)

    fun import(mediaId: Long, contentUri: String, dataPath: String?): ImportResult =
        throw UnsupportedOperationException("import")

    /** 导入系统选择器 URI（无 `setRequireOriginal`，按普通描述符读取）。 */
    fun importPicked(contentUri: String, ownership: ImportOwnershipToken): ImportResult =
        importPicked(contentUri)

    fun importPicked(contentUri: String): ImportResult = import(0L, contentUri, null)

    /** 认领本次 `serve`、派发之前预领原生单调预约编号。 */
    fun beginServeReservation(): Long = 1L

    /** 取消尚未生效的供数预约（仅当该预约仍为当前有效时清零）。 */
    fun cancelServeReservation(reservationId: Long) = Unit

    /** 让 provider 以预领预约对外供数，返回含精确 `leaseGen` 的租约。 */
    fun serve(lease: ProviderLease, reservationId: Long): ServedProviderLease =
        ServedProviderLease(lease, serve(lease), 1L)

    fun serve(lease: ProviderLease): String = throw UnsupportedOperationException("serve")

    /** 仅按精确代次停掉本次供数（绝不调 revoke）。 */
    fun pause(served: ServedProviderLease) = Unit

    /** 精确释放本次导入句柄（仅摘除自身 `importId`，绝不误清同 hash 其他持有者）。不许抛。 */
    fun release(handle: ImportHandle) = release(handle.contentHash)

    fun release(contentHash: String) = Unit
}

// ---- [MediaImporter.serve] / [MediaImporter.import] 的来源与代次级错误分类 ----

/** 供数时发现原文件在导入之后被改 / 截断（内容与导入时的 hash 对不上）→ W1 记「源已删」，不计失败。 */
class SourceChangedException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)

/** provider 端点在限时内没上线（`wait_online` 超时）→ W1 记路径失败（网络问题，不计这张照片的失败）。 */
class ProviderOfflineException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)

/** #2476：导入或供数所属的原配对撤配代次已过期（跨断开或同电脑重配）→ 绝不重领代次、绝不计单张失败。 */
class RevokedEpochException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)

/** #2476：供数预领预约已取消或被同配对更新的请求取代 → 绝不计单张失败。 */
class ServeReservationStaleException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)

/**
 * 目录来源授权失效（SAF 树 URI 被撤销或根不可达），代表整个来源暂不可用，区别于单张 [SourceMissingException]。
 * 引擎捕获后进 [WaitReason.SOURCE_UNAVAILABLE]，不推进游标也不标源缺失或单张失败。
 */
class SourceUnavailableException(message: String? = null, cause: Throwable? = null) : Exception(message, cause)
