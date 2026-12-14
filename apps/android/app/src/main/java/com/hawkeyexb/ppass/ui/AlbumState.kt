package com.hawkeyexb.ppass.ui

import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.proto.AlbumItemMeta
import com.hawkeyexb.ppass.proto.AlbumItemsReply
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import kotlinx.coroutines.CancellationException

/**
 * 公共相册 / 我的相册的纯函数业务模型（权限投影、离线只读闸门、分区排序与多选状态）。
 */

internal const val ALBUM_KIND_SHARED = "shared"
internal const val ALBUM_KIND_SOURCE = "source"
internal const val LOCAL_MIRROR_ALBUM_PREFIX = "local-mirror:"

/** 本机备份范围里一个来源相册的镜像信息（用于服务端尚无对应 `kind='source'` 记录时的兜底展示）。 */
internal data class LocalSourceAlbumMirror(
    val bucketId: Long,
    val name: String,
    val confirmedHashes: List<String> = emptyList(),
    val coverHash: String? = confirmedHashes.firstOrNull(),
    /** 同名来源相册合并后对应的全部 bucket；单目录时即 `{bucketId}`。 */
    val bucketIds: Set<Long> = setOf(bucketId),
) {
    val albumId: String get() = "$LOCAL_MIRROR_ALBUM_PREFIX$bucketId"

    /** 合并镜像必须保留完整 bucket 集合，释放范围不能只取第一个目录。 */
    val allBucketIds: Set<Long> get() = bucketIds.ifEmpty { setOf(bucketId) }

    fun toAlbumSummary(localNodeId: String?): AlbumSummary = AlbumSummary(
        albumId = albumId,
        kind = ALBUM_KIND_SOURCE,
        ownerDevice = localNodeId,
        sourceKey = name,
        name = name,
        coverHash = coverHash ?: confirmedHashes.firstOrNull(),
        itemCount = confirmedHashes.size.toLong(),
    )
}

internal fun isLocalMirrorAlbum(album: AlbumSummary): Boolean =
    album.albumId.startsWith(LOCAL_MIRROR_ALBUM_PREFIX)

/** 本地镜像相册详情项：优先复用时间线元数据，未落在已加载分页里的已确认 hash 兜底生成条目，避免张数与详情错位。 */
internal fun resolveLocalMirrorAlbumItems(
    mirror: LocalSourceAlbumMirror,
    timelineItems: List<AssetMeta>,
    localNodeId: String? = null,
): List<AlbumItemMeta> {
    if (mirror.confirmedHashes.isEmpty()) return emptyList()
    val byHash = timelineItems.associateBy { it.hash }
    val seen = HashSet<String>(mirror.confirmedHashes.size)
    val result = ArrayList<AlbumItemMeta>(mirror.confirmedHashes.size)
    // 先保留已落在时间线里的条目（按时间线顺序），再补齐不在当前分页里的已确认 hash。
    val wanted = mirror.confirmedHashes.toHashSet()
    for (asset in timelineItems) {
        if (asset.hash in wanted && seen.add(asset.hash)) {
            result.add(AlbumItemMeta(asset = asset, addedBy = asset.srcDevice, addedAt = asset.takenAt))
        }
    }
    for (hash in mirror.confirmedHashes) {
        if (seen.add(hash)) {
            val fallback = byHash[hash] ?: AssetMeta(
                hash = hash,
                mediaType = "image/jpeg",
                srcDevice = localNodeId.orEmpty(),
            )
            result.add(AlbumItemMeta(asset = fallback, addedBy = fallback.srcDevice, addedAt = fallback.takenAt))
        }
    }
    return result
}

/** 将服务端来源相册条目与同来源本地镜像的已确认条目按 hash 去重补差合并。 */
internal fun mergeSourceAlbumItems(
    serverItems: List<AlbumItemMeta>,
    mirror: LocalSourceAlbumMirror?,
    timelineItems: List<AssetMeta>,
    localNodeId: String? = null,
): List<AlbumItemMeta> {
    if (mirror == null) return serverItems
    val seen = serverItems.mapTo(HashSet(serverItems.size)) { it.asset.hash }
    val extras = resolveLocalMirrorAlbumItems(mirror, timelineItems, localNodeId)
        .filter { seen.add(it.asset.hash) }
    return if (extras.isEmpty()) serverItems else serverItems + extras
}

/** 查找与某个「我的相册」条目匹配的本地镜像（优先按稳定 albumId 匹配；服务端条目按同名聚合全部 bucket 避免同名目录互相覆盖）。 */
internal fun findMatchingLocalMirror(
    album: AlbumSummary,
    localMirrors: List<LocalSourceAlbumMirror>,
): LocalSourceAlbumMirror? {
    if (album.kind != ALBUM_KIND_SOURCE) return null
    val byId = localMirrors.firstOrNull { it.albumId == album.albumId }
    if (byId != null) return byId
    val keys = listOfNotNull(album.sourceKey?.trim(), album.name.trim())
        .filter { it.isNotEmpty() }
        .map { it.lowercase() }
        .toSet()
    if (keys.isEmpty()) return null
    val matched = localMirrors.filter { it.name.trim().lowercase() in keys }
    if (matched.isEmpty()) return null
    if (matched.size == 1) return matched.first()
    val mergedHashes = matched.flatMap { it.confirmedHashes }.distinct()
    val first = matched.first()
    return LocalSourceAlbumMirror(
        bucketId = first.bucketId,
        name = first.name,
        confirmedHashes = mergedHashes,
        coverHash = matched.firstNotNullOfOrNull { it.coverHash } ?: mergedHashes.firstOrNull(),
        bucketIds = matched.flatMapTo(LinkedHashSet()) { it.allBucketIds },
    )
}

/**
 * 来源相册详情的释放范围：单目录相册按原 bucket 限域；同名合并相册保留完整 bucket 集合，
 * 并与合并后的 hash 集求交集。素材文件夹（`isFolderId`）永不提供释放入口。
 */
internal fun cleanupFilterForSourceAlbum(
    album: AlbumSummary,
    mirror: LocalSourceAlbumMirror?,
): com.hawkeyexb.ppass.backup.cleanup.CleanupFilter? {
    if (album.kind != ALBUM_KIND_SOURCE) return null
    val hashes = mirror?.confirmedHashes
        ?.mapNotNull { it.trim().takeIf { h -> h.isNotEmpty() } }
        ?.toSet()
        ?.takeIf { it.isNotEmpty() }
    val rawBuckets = mirror?.allBucketIds
        ?: album.albumId.removePrefix(LOCAL_MIRROR_ALBUM_PREFIX).toLongOrNull()?.let { setOf(it) }
        ?: emptySet()
    if (rawBuckets.isNotEmpty() && rawBuckets.all(::isFolderId)) return null
    val buckets = rawBuckets.filterNot(::isFolderId).toSet()
    if (buckets.isEmpty() && hashes == null) return null
    return com.hawkeyexb.ppass.backup.cleanup.CleanupFilter(
        bucketIds = buckets.takeIf { it.isNotEmpty() },
        hashes = hashes,
    )
}

/** 相册页两个主区块：公共相册（家庭共享）与我的相册（本机来源映射）。 */
internal data class AlbumSections(
    val shared: List<AlbumSummary>,
    val mine: List<AlbumSummary>,
)

/**
 * 将 `album.list` 结果拆分为「公共相册」与「我的相册」：
 * - 公共相册：`kind == "shared"`，按最近更新时间倒序；
 * - 我的相册：`kind == "source"` 且属于当前设备（或 `ownerDevice == null` 兜底），
 *   并与 [localMirrors] 按来源名合并：服务端已有同名相册时保留服务端条目并汇总同来源名全部本地镜像的已确认数/空封面，
 *   服务端缺失时保留各 bucketId 对应的本地镜像（同名不同目录不会互相覆盖），按名称排序。
 */
internal fun partitionAlbums(
    albums: List<AlbumSummary>,
    localNodeId: String?,
    localMirrors: List<LocalSourceAlbumMirror> = emptyList(),
): AlbumSections {
    val shared = albums
        .filter { it.kind == ALBUM_KIND_SHARED }
        .sortedWith(compareByDescending<AlbumSummary> { it.updatedAt }.thenBy { it.albumId })
    val mirrorsByKey = localMirrors
        .filter { it.name.trim().isNotEmpty() }
        .groupBy { it.name.trim().lowercase() }
    val matchedMirrorKeys = HashSet<String>()
    val serverMine = albums
        .filter { album ->
            album.kind == ALBUM_KIND_SOURCE &&
                (localNodeId.isNullOrBlank() || album.ownerDevice == null || album.ownerDevice == localNodeId)
        }
        .map { album ->
            val keys = listOfNotNull(album.sourceKey?.trim(), album.name.trim())
                .filter { it.isNotEmpty() }
                .map { it.lowercase() }
            val matched = keys.firstNotNullOfOrNull { k ->
                mirrorsByKey[k]?.also { matchedMirrorKeys.add(k) }
            }
            if (matched.isNullOrEmpty()) {
                album
            } else {
                val combinedHashes = matched.flatMap { it.confirmedHashes }.distinct()
                val mergedCount = maxOf(album.itemCount, combinedHashes.size.toLong())
                val mergedCover = album.coverHash?.takeIf { it.isNotBlank() }
                    ?: matched.firstNotNullOfOrNull { it.coverHash }
                    ?: combinedHashes.firstOrNull()
                album.copy(itemCount = mergedCount, coverHash = mergedCover)
            }
        }
    val extraMirrors = localMirrors
        .filter { mirror ->
            val key = mirror.name.trim().lowercase()
            key.isNotEmpty() && key !in matchedMirrorKeys
        }
        .map { it.toAlbumSummary(localNodeId) }
    val mine = (serverMine + extraMirrors)
        .sortedWith(compareBy<AlbumSummary> { it.name.lowercase() }.thenBy { it.albumId })
    return AlbumSections(shared = shared, mine = mine)
}

/** 单个相册的写权限投影（对齐服务端 `album_repo.rs` 鉴权口径）。 */
internal data class AlbumPermissions(
    val isShared: Boolean,
    val isOnline: Boolean,
    val canAddItems: Boolean,
    val canRename: Boolean,
    val canDelete: Boolean,
    val isCreator: Boolean,
)

internal fun albumPermissionsOf(
    album: AlbumSummary,
    localNodeId: String?,
    isOnline: Boolean,
): AlbumPermissions {
    val isShared = album.kind == ALBUM_KIND_SHARED
    val isCreator = isShared && !localNodeId.isNullOrBlank() && album.ownerDevice == localNodeId
    return AlbumPermissions(
        isShared = isShared,
        isOnline = isOnline,
        canAddItems = isShared && isOnline,
        canRename = isCreator && isOnline,
        canDelete = isCreator && isOnline,
        isCreator = isCreator,
    )
}

/**
 * 公共相册单条照片的「移出」权限投影：
 * - 仅公共相册且电脑在线时可操作；
 * - 相册创建者可移出任意照片；其他成员仅可移出自己添加的（`addedBy == localNodeId`）。
 */
internal fun canRemoveAlbumItem(
    album: AlbumSummary,
    item: AlbumItemMeta,
    localNodeId: String?,
    isOnline: Boolean,
): Boolean {
    if (album.kind != ALBUM_KIND_SHARED || !isOnline || localNodeId.isNullOrBlank()) return false
    if (album.ownerDevice == localNodeId) return true
    return item.addedBy == localNodeId
}

/** 批量移出前过滤出当前设备有权移出的 hash 列表。 */
internal fun removableHashesInAlbum(
    album: AlbumSummary,
    items: List<AlbumItemMeta>,
    selectedHashes: Set<String>,
    localNodeId: String?,
    isOnline: Boolean,
): List<String> =
    items.filter { it.asset.hash in selectedHashes && canRemoveAlbumItem(album, it, localNodeId, isOnline) }
        .map { it.asset.hash }

/** 公共相册写操作前在线检查：新建/加图/改名/删相册均要求电脑在线。 */
internal fun canCreateSharedAlbum(isOnline: Boolean): Boolean = isOnline

/**
 * 网格多选状态机（图库与相册详情共用）。
 */
internal data class MultiSelectState(
    val active: Boolean = false,
    val selectedHashes: Set<String> = emptySet(),
) {
    val count: Int get() = selectedHashes.size
    val hasSelection: Boolean get() = selectedHashes.isNotEmpty()

    fun enterWith(hash: String): MultiSelectState =
        MultiSelectState(active = true, selectedHashes = setOf(hash))

    fun enterEmpty(): MultiSelectState =
        MultiSelectState(active = true, selectedHashes = emptySet())

    fun toggle(hash: String): MultiSelectState {
        if (!active) return enterWith(hash)
        val next = if (hash in selectedHashes) selectedHashes - hash else selectedHashes + hash
        return copy(selectedHashes = next)
    }

    fun selectAll(hashes: Collection<String>): MultiSelectState =
        MultiSelectState(active = true, selectedHashes = hashes.toSet())

    fun clear(): MultiSelectState = MultiSelectState()

    fun retainVisible(visibleHashes: Set<String>): MultiSelectState =
        if (!active) this else copy(selectedHashes = selectedHashes.intersect(visibleHashes))
}

/** 「我的相册」分组头部的资源与交互规格（标题 + 副标题 + 右侧「备份范围 ›」入口）。 */
internal data class MyAlbumsHeaderSpec(
    @StringRes val titleRes: Int,
    @StringRes val subtitleRes: Int,
    @StringRes val scopeActionRes: Int,
    val scopeChevron: String,
)

internal fun myAlbumsHeaderSpec(): MyAlbumsHeaderSpec = MyAlbumsHeaderSpec(
    titleRes = R.string.albums_section_mine,
    subtitleRes = R.string.albums_mine_readonly_hint,
    scopeActionRes = R.string.backup_scope,
    scopeChevron = "›",
)

/** 批量存回系统相册的结果汇总。 */
internal data class BatchSaveSummary(
    val saved: Int = 0,
    val alreadyExisted: Int = 0,
    val failed: Int = 0,
) {
    val totalHandled: Int get() = saved + alreadyExisted + failed
}

/** INV-1：空相册封面占位小图标类型与 token 配色规格（按公共相册与来源相册区分）。 */
internal enum class AlbumCoverPlaceholderKind {
    SHARED,
    SOURCE,
}

internal data class AlbumCoverPlaceholderSpec(
    val kind: AlbumCoverPlaceholderKind,
    val background: Color,
    val iconTint: Color,
)

internal fun albumCoverPlaceholderKindOf(album: AlbumSummary): AlbumCoverPlaceholderKind =
    if (album.kind == ALBUM_KIND_SHARED) AlbumCoverPlaceholderKind.SHARED else AlbumCoverPlaceholderKind.SOURCE

internal fun albumCoverPlaceholderSpecOf(album: AlbumSummary): AlbumCoverPlaceholderSpec =
    AlbumCoverPlaceholderSpec(
        kind = albumCoverPlaceholderKindOf(album),
        background = PPColor.Linen,
        iconTint = PPColor.Ink40,
    )

/** INV-2：非多选状态下相册详情顶栏动作投影（顶栏仅露「+ 添加」与「... 更多」，其余收进更多菜单）。 */
internal data class AlbumDetailTopBarActions(
    val showAddPhotos: Boolean,
    val showMoreMenu: Boolean,
    val menuShowSelect: Boolean,
    val menuShowRename: Boolean,
    val menuShowDelete: Boolean,
)

internal fun albumDetailTopBarActionsOf(
    perms: AlbumPermissions,
    hasItems: Boolean,
    multiSelectActive: Boolean,
): AlbumDetailTopBarActions {
    if (multiSelectActive) {
        return AlbumDetailTopBarActions(
            showAddPhotos = false,
            showMoreMenu = false,
            menuShowSelect = false,
            menuShowRename = false,
            menuShowDelete = false,
        )
    }
    val showAdd = perms.isShared
    val menuSelect = hasItems
    val menuRename = perms.isCreator
    val menuDelete = perms.isCreator
    return AlbumDetailTopBarActions(
        showAddPhotos = showAdd,
        showMoreMenu = menuSelect || menuRename || menuDelete,
        menuShowSelect = menuSelect,
        menuShowRename = menuRename,
        menuShowDelete = menuDelete,
    )
}

/** INV-3：Android 目标公共相册 BottomSheet 限高（约 55%–60% 屏幕高度，下限 240dp）。 */
internal fun sharedAlbumPickerMaxHeightDp(screenHeightDp: Int): Int =
    (screenHeightDp * 0.58f).toInt().coerceAtLeast(240)

/** INV-4：批量操作实时执行状态与文案投影。 */
internal sealed interface BatchBusyStatus {
    data class Saving(val completed: Int, val total: Int) : BatchBusyStatus
    data class Sharing(val completed: Int, val total: Int) : BatchBusyStatus
    data object AddingToAlbum : BatchBusyStatus
    data object RemovingFromAlbum : BatchBusyStatus
    data object RemovingFromPhone : BatchBusyStatus
}

internal fun formatBatchBusyStatus(
    status: BatchBusyStatus,
    resolve: (resId: Int, args: Array<out Any>) -> String,
): String = when (status) {
    is BatchBusyStatus.Saving -> resolve(R.string.batch_saving_progress, arrayOf(status.completed, status.total))
    is BatchBusyStatus.Sharing -> resolve(R.string.batch_sharing_progress, arrayOf(status.completed, status.total))
    BatchBusyStatus.AddingToAlbum -> resolve(R.string.batch_adding_to_album, emptyArray())
    BatchBusyStatus.RemovingFromAlbum -> resolve(R.string.batch_removing_from_album, emptyArray())
    BatchBusyStatus.RemovingFromPhone -> resolve(R.string.batch_removing_from_phone, emptyArray())
}

internal enum class AlbumHashesIncompleteReason {
    FETCH_FAILED,
    DUPLICATE_CURSOR,
    MAX_PAGES_REACHED,
    REVISION_MISMATCH,
}

internal data class AlbumHashesCollectionResult(
    val hashes: Set<String>,
    val complete: Boolean,
    val incompleteReason: AlbumHashesIncompleteReason? = null,
)

internal sealed interface ExistingAlbumHashesState {
    data object Loading : ExistingAlbumHashesState
    data class Ready(val hashes: Set<String>) : ExistingAlbumHashesState
    data class Incomplete(
        val partialHashes: Set<String>,
        val reason: AlbumHashesIncompleteReason,
    ) : ExistingAlbumHashesState
}

/**
 * INV-6：分页拉全当前相册已存在的全部照片 hash（不受详情页首屏 limit=200 截断限制），
 * 若首屏已一次性返回全部且 next == null，直接零额外 RPC 复用。
 */
internal suspend fun collectAllAlbumItemHashes(
    initialHashes: Set<String> = emptySet(),
    initialNextCursor: String? = null,
    hasInitialPage: Boolean = false,
    initialAlbumsRev: Long? = null,
    maxPages: Int = 500,
    fetchPage: suspend (cursor: String?) -> AlbumItemsReply?,
): AlbumHashesCollectionResult {
    val hashes = LinkedHashSet(initialHashes)
    if (hasInitialPage && initialNextCursor.isNullOrBlank()) {
        return AlbumHashesCollectionResult(hashes = hashes, complete = true)
    }
    val seenCursors = HashSet<String>()
    var cursor: String? = if (hasInitialPage) initialNextCursor else null
    var expectedRev: Long? = if (hasInitialPage) initialAlbumsRev else null
    var pages = 0
    while (pages < maxPages) {
        if (cursor != null && !seenCursors.add(cursor)) {
            return AlbumHashesCollectionResult(
                hashes = hashes,
                complete = false,
                incompleteReason = AlbumHashesIncompleteReason.DUPLICATE_CURSOR,
            )
        }
        val reply = try {
            fetchPage(cursor)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            return AlbumHashesCollectionResult(
                hashes = hashes,
                complete = false,
                incompleteReason = AlbumHashesIncompleteReason.FETCH_FAILED,
            )
        } ?: return AlbumHashesCollectionResult(
            hashes = hashes,
            complete = false,
            incompleteReason = AlbumHashesIncompleteReason.FETCH_FAILED,
        )
        if (expectedRev == null) {
            expectedRev = reply.albumsRev
        } else if (reply.albumsRev != expectedRev) {
            return AlbumHashesCollectionResult(
                hashes = hashes,
                complete = false,
                incompleteReason = AlbumHashesIncompleteReason.REVISION_MISMATCH,
            )
        }
        pages++
        for (item in reply.items) {
            hashes.add(item.asset.hash)
        }
        val nextCursor = reply.next?.takeIf { it.isNotBlank() }
        if (nextCursor == null) {
            return AlbumHashesCollectionResult(hashes = hashes, complete = true)
        }
        cursor = nextCursor
    }
    return AlbumHashesCollectionResult(
        hashes = hashes,
        complete = false,
        incompleteReason = AlbumHashesIncompleteReason.MAX_PAGES_REACHED,
    )
}

internal class AlbumExistingHashesSession(private val albumId: String) {
    var state by mutableStateOf<ExistingAlbumHashesState>(ExistingAlbumHashesState.Loading)
        private set

    private var lastSyncedKey: List<Any?>? = null

    suspend fun sync(
        rev: Long,
        albumItemCount: Long,
        initialHashes: Set<String>,
        initialNextCursor: String?,
        firstPageLoaded: Boolean,
        hasLoader: Boolean,
        initialAlbumsRev: Long? = null,
        retryTick: Int = 0,
        maxPages: Int = 500,
        fetchPage: suspend (cursor: String?) -> AlbumItemsReply?,
    ) {
        val snapshotKey = listOf(
            albumId,
            rev,
            albumItemCount,
            firstPageLoaded,
            initialHashes,
            initialNextCursor,
            initialAlbumsRev,
            hasLoader,
            retryTick,
        )
        if (lastSyncedKey == snapshotKey && state is ExistingAlbumHashesState.Ready) {
            return
        }
        val initialComplete = firstPageLoaded &&
            initialNextCursor.isNullOrBlank() &&
            initialHashes.size.toLong() >= albumItemCount
        if (initialComplete) {
            lastSyncedKey = snapshotKey
            state = ExistingAlbumHashesState.Ready(initialHashes)
            return
        }
        if (!hasLoader) {
            lastSyncedKey = snapshotKey
            state = ExistingAlbumHashesState.Incomplete(
                partialHashes = initialHashes,
                reason = AlbumHashesIncompleteReason.FETCH_FAILED,
            )
            return
        }
        state = ExistingAlbumHashesState.Loading
        val canResumeFromPage1 = firstPageLoaded && !initialNextCursor.isNullOrBlank()
        val res = collectAllAlbumItemHashes(
            initialHashes = if (canResumeFromPage1) initialHashes else emptySet(),
            initialNextCursor = if (canResumeFromPage1) initialNextCursor else null,
            hasInitialPage = canResumeFromPage1,
            initialAlbumsRev = if (canResumeFromPage1) initialAlbumsRev else null,
            maxPages = maxPages,
            fetchPage = fetchPage,
        )
        lastSyncedKey = snapshotKey
        state = if (res.complete) {
            ExistingAlbumHashesState.Ready(res.hashes)
        } else {
            ExistingAlbumHashesState.Incomplete(
                partialHashes = res.hashes,
                reason = res.incompleteReason ?: AlbumHashesIncompleteReason.FETCH_FAILED,
            )
        }
    }
}

/** INV-6：从图库候选中过滤已在本相册内的照片并按 hash 保序去重。 */
internal fun filterAvailableAlbumCandidates(
    candidates: List<AssetMeta>,
    existingHashes: Set<String>,
): List<AssetMeta> {
    if (candidates.isEmpty()) return emptyList()
    val seen = HashSet<String>(candidates.size)
    val out = ArrayList<AssetMeta>(candidates.size)
    for (asset in candidates) {
        if (asset.hash !in existingHashes && seen.add(asset.hash)) {
            out.add(asset)
        }
    }
    return out
}
