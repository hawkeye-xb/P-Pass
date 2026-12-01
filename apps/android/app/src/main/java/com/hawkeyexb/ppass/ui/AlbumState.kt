package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.proto.AlbumItemMeta
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta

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
) {
    val albumId: String get() = "$LOCAL_MIRROR_ALBUM_PREFIX$bucketId"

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

/** 本地镜像相册详情项：按已确认 hash 集合从当前时间线元数据里匹配条目（保持时间线顺序）。 */
internal fun resolveLocalMirrorAlbumItems(
    mirror: LocalSourceAlbumMirror,
    timelineItems: List<AssetMeta>,
): List<AlbumItemMeta> {
    if (mirror.confirmedHashes.isEmpty() || timelineItems.isEmpty()) return emptyList()
    val wanted = mirror.confirmedHashes.toHashSet()
    return timelineItems
        .filter { it.hash in wanted }
        .map { AlbumItemMeta(asset = it, addedBy = it.srcDevice, addedAt = it.takenAt) }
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
 *   并与 [localMirrors] 按来源名去重合并（服务端已有优先，缺失则补齐本机已选备份范围的镜像相册），按名称排序。
 */
internal fun partitionAlbums(
    albums: List<AlbumSummary>,
    localNodeId: String?,
    localMirrors: List<LocalSourceAlbumMirror> = emptyList(),
): AlbumSections {
    val shared = albums
        .filter { it.kind == ALBUM_KIND_SHARED }
        .sortedWith(compareByDescending<AlbumSummary> { it.updatedAt }.thenBy { it.albumId })
    val serverMine = albums.filter { album ->
        album.kind == ALBUM_KIND_SOURCE &&
            (localNodeId.isNullOrBlank() || album.ownerDevice == null || album.ownerDevice == localNodeId)
    }
    val coveredKeys = serverMine
        .flatMap { listOfNotNull(it.sourceKey?.trim(), it.name.trim()) }
        .filter { it.isNotEmpty() }
        .map { it.lowercase() }
        .toHashSet()
    val extraMirrors = localMirrors
        .filter { mirror ->
            val key = mirror.name.trim().lowercase()
            key.isNotEmpty() && key !in coveredKeys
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

/** 批量存回系统相册的结果汇总。 */
internal data class BatchSaveSummary(
    val saved: Int = 0,
    val alreadyExisted: Int = 0,
    val failed: Int = 0,
) {
    val totalHandled: Int get() = saved + alreadyExisted + failed
}
