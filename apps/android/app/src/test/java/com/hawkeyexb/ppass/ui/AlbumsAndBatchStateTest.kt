package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.MediaScanner
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element
import com.hawkeyexb.ppass.backup.buildLocalBackupAlbumSnapshots
import com.hawkeyexb.ppass.backup.collectLocalBackupBucketNames
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.folder.FolderRecord
import com.hawkeyexb.ppass.backup.flow.DeliveryRequest
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.backup.flow.SourceAlbumResolver
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AlbumItemMeta
import com.hawkeyexb.ppass.proto.AlbumItemsReply
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.FLOW_SOURCE_AUTO
import com.hawkeyexb.ppass.proto.FLOW_SOURCE_PICKED
import com.hawkeyexb.ppass.proto.FlowFetchRequest
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.transport.readSubscriptionFrames
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * #2177：Android M2-2 公共/我的相册权限投影、离线只读、多选批量状态、
 * 详情三态/来源、#248 重复合并统计、`source_album` 上传与 `albums.changed` 订阅行为单测（JVM E2）。
 */
class AlbumsAndBatchStateTest {

    private val me = "a".repeat(64)
    private val other = "b".repeat(64)

    @Test
    fun partition_albums_separates_shared_and_local_source_albums() {
        val list = listOf(
            AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, ownerDevice = other, name = "Family", updatedAt = 10),
            AlbumSummary(albumId = "s2", kind = ALBUM_KIND_SHARED, ownerDevice = me, name = "Trip", updatedAt = 30),
            AlbumSummary(albumId = "m1", kind = ALBUM_KIND_SOURCE, ownerDevice = me, name = "Screenshots"),
            AlbumSummary(albumId = "m2", kind = ALBUM_KIND_SOURCE, ownerDevice = me, name = "Camera"),
            AlbumSummary(albumId = "m-other", kind = ALBUM_KIND_SOURCE, ownerDevice = other, name = "OtherPhone"),
        )
        val sections = partitionAlbums(list, localNodeId = me)
        assertEquals(listOf("s2", "s1"), sections.shared.map { it.albumId })
        assertEquals(listOf("m2", "m1"), sections.mine.map { it.albumId })
    }

    @Test
    fun partition_albums_mirrors_selected_backup_albums_when_server_has_no_source_rows() {
        // 复现 #2188：手机备份范围已选并备份了 2 个相册，但服务端 album.list 尚无 kind='source' 记录时，
        // 「我的相册」必须镜像呈现这两个已备份相册，并按来源名与服务端记录合并去重。
        val localMirrors = listOf(
            LocalSourceAlbumMirror(
                bucketId = 100L,
                name = "Camera",
                confirmedHashes = listOf("h1", "h2"),
                coverHash = "h2",
            ),
            LocalSourceAlbumMirror(
                bucketId = 200L,
                name = "Screenshots",
                confirmedHashes = listOf("h3"),
                coverHash = "h3",
            ),
        )
        val sectionsNoServer = partitionAlbums(
            albums = emptyList(),
            localNodeId = me,
            localMirrors = localMirrors,
        )
        assertEquals(listOf("Camera", "Screenshots"), sectionsNoServer.mine.map { it.name })
        assertEquals(listOf(2L, 1L), sectionsNoServer.mine.map { it.itemCount })
        assertEquals(listOf("h2", "h3"), sectionsNoServer.mine.map { it.coverHash })

        // 当服务端已有 Camera（source_key = "Camera"，但仅有 1 张新图、旧版 2 张尚在本地）且尚无 Screenshots 时，
        // 应保留服务端 Camera 并按本地已确认数取大值/补齐空封面，同时补齐本地 Screenshots。
        val serverCameraPartial = AlbumSummary(
            albumId = "srv-cam",
            kind = ALBUM_KIND_SOURCE,
            ownerDevice = me,
            sourceKey = "Camera",
            name = "Camera",
            coverHash = null,
            itemCount = 1L,
        )
        val sectionsMerged = partitionAlbums(
            albums = listOf(serverCameraPartial),
            localNodeId = me,
            localMirrors = localMirrors,
        )
        assertEquals(listOf("Camera", "Screenshots"), sectionsMerged.mine.map { it.name })
        assertEquals("srv-cam", sectionsMerged.mine[0].albumId)
        assertEquals(2L, sectionsMerged.mine[0].itemCount)
        assertEquals("h2", sectionsMerged.mine[0].coverHash)
        assertTrue(isLocalMirrorAlbum(sectionsMerged.mine[1]))
        assertEquals(1L, sectionsMerged.mine[1].itemCount)
        assertEquals(localMirrors[0], findMatchingLocalMirror(sectionsMerged.mine[0], localMirrors))
    }

    @Test
    fun local_mirror_and_server_source_album_merge_by_hash_and_keep_unloaded_confirmed_items() {
        val mirror = LocalSourceAlbumMirror(
            bucketId = 100L,
            name = "Camera",
            confirmedHashes = listOf("h3", "h2", "h1"),
            coverHash = "h3",
        )
        // 模拟时间线首屏分页只加载了 h2，h1/h3 不在当前分页里：仍须补全全部 3 张，不出现张数与详情错位。
        val timeline = listOf(
            AssetMeta(hash = "h2", mediaType = "image/jpeg", takenAt = 200, srcDevice = me),
            AssetMeta(hash = "h-other", mediaType = "image/jpeg", takenAt = 150, srcDevice = me),
        )
        val resolved = resolveLocalMirrorAlbumItems(mirror, timeline, localNodeId = me)
        assertEquals(listOf("h2", "h3", "h1"), resolved.map { it.asset.hash })
        assertEquals(me, resolved[1].asset.srcDevice)

        // 服务端来源相册已有新图 h4 与重叠图 h2，合并本地镜像后按 hash 去重补齐旧图 h3、h1。
        val serverItems = listOf(
            AlbumItemMeta(asset = AssetMeta(hash = "h4", mediaType = "image/jpeg", takenAt = 400)),
            AlbumItemMeta(asset = AssetMeta(hash = "h2", mediaType = "image/jpeg", takenAt = 200)),
        )
        val merged = mergeSourceAlbumItems(serverItems, mirror, timeline, localNodeId = me)
        assertEquals(listOf("h4", "h2", "h3", "h1"), merged.map { it.asset.hash })
    }

    @Test
    fun settings_cache_row_lives_in_more_page_not_main_conditions_list() {
        val mainWithCache = SettingsLayout.mainConditionRowIds(hasCache = true)
        val moreWithCache = SettingsLayout.moreRowIds(hasCache = true, hasUpdate = true)
        val moreWithoutCache = SettingsLayout.moreRowIds(hasCache = false, hasUpdate = false)

        assertFalse(
            "主设置条件列表不得出现清理缓存行",
            SettingsLayout.SettingsRowId.PREVIEW_CACHE in mainWithCache,
        )
        assertEquals(
            listOf(
                SettingsLayout.SettingsRowId.WIFI,
                SettingsLayout.SettingsRowId.NOTIFICATIONS,
                SettingsLayout.SettingsRowId.MORE,
            ),
            mainWithCache,
        )
        assertEquals(
            listOf(
                SettingsLayout.SettingsRowId.STORAGE_COMPUTER,
                SettingsLayout.SettingsRowId.PREVIEW_CACHE,
                SettingsLayout.SettingsRowId.LANGUAGE,
                SettingsLayout.SettingsRowId.VERSION,
                SettingsLayout.SettingsRowId.ABOUT,
                SettingsLayout.SettingsRowId.CHECK_UPDATE,
            ),
            moreWithCache,
        )
        assertEquals(
            listOf(
                SettingsLayout.SettingsRowId.STORAGE_COMPUTER,
                SettingsLayout.SettingsRowId.LANGUAGE,
                SettingsLayout.SettingsRowId.VERSION,
                SettingsLayout.SettingsRowId.ABOUT,
            ),
            moreWithoutCache,
        )
    }

    @Test
    fun duplicate_named_local_mirrors_are_not_lost_and_aggregate_into_server_source_album() {
        val cam1 = LocalSourceAlbumMirror(bucketId = 101L, name = "Camera", confirmedHashes = listOf("h1"), coverHash = "h1")
        val cam2 = LocalSourceAlbumMirror(bucketId = 102L, name = "Camera", confirmedHashes = listOf("h2", "h3"), coverHash = "h2")
        val noServer = partitionAlbums(albums = emptyList(), localNodeId = me, localMirrors = listOf(cam1, cam2))
        assertEquals(2, noServer.mine.size)
        assertEquals(listOf("local-mirror:101", "local-mirror:102"), noServer.mine.map { it.albumId })

        val srvCam = AlbumSummary(
            albumId = "srv-cam",
            kind = ALBUM_KIND_SOURCE,
            ownerDevice = me,
            sourceKey = "Camera",
            name = "Camera",
            coverHash = null,
            itemCount = 1L,
        )
        val withServer = partitionAlbums(albums = listOf(srvCam), localNodeId = me, localMirrors = listOf(cam1, cam2))
        assertEquals(1, withServer.mine.size)
        assertEquals(3L, withServer.mine[0].itemCount)
        assertEquals("h1", withServer.mine[0].coverHash)
        val matched = findMatchingLocalMirror(withServer.mine[0], listOf(cam1, cam2))
        assertEquals(listOf("h1", "h2", "h3"), matched?.confirmedHashes)
        assertEquals(
            "合并镜像必须保留完整 bucket 集合，释放范围不能只取第一个目录",
            setOf(101L, 102L),
            matched?.allBucketIds,
        )

        val filter = cleanupFilterForSourceAlbum(withServer.mine[0], matched)
        assertEquals(setOf(101L, 102L), filter?.bucketIds)
        assertEquals(listOf("h1", "h2", "h3"), filter?.hashes?.sorted())
    }

    @Test
    fun folder_mirror_albums_never_offer_a_cleanup_entry() {
        val folderBucket = com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG or 7L
        val folderMirror = LocalSourceAlbumMirror(
            bucketId = folderBucket,
            name = "Camera",
            confirmedHashes = listOf("h1"),
            bucketIds = setOf(folderBucket),
        )
        assertNull(cleanupFilterForSourceAlbum(folderMirror.toAlbumSummary(me), folderMirror))
        assertNull(
            "没有本地镜像、只有 folder bucket 的服务端来源相册也不得提供入口",
            cleanupFilterForSourceAlbum(
                AlbumSummary(
                    albumId = "local-mirror:$folderBucket",
                    kind = ALBUM_KIND_SOURCE,
                    ownerDevice = me,
                    sourceKey = "Camera",
                    name = "Camera",
                ),
                null,
            ),
        )
    }

    @Test
    fun local_backup_album_snapshots_group_confirmed_orders_by_selected_bucket() {
        val orders = sequenceOf(
            Order(1, 10, "1:1", 100L, "h-old", OrderState.CONFIRMED, 0, "p1", 100, 100, dateAddedSec = 500),
            Order(2, 11, "1:1", 100L, "h-new", OrderState.CONFIRMED, 0, "p1", 200, 300, dateAddedSec = 501),
            Order(3, 12, "1:1", 100L, "h-new", OrderState.CONFIRMED, 0, "p1", 250, 250, dateAddedSec = 502),
            Order(4, 13, "1:1", 200L, "h-ss", OrderState.CONFIRMED, 0, "p1", 150, 150, dateAddedSec = 503),
            Order(5, 14, "1:1", 200L, "h-pending", OrderState.PENDING, 0, "p1", 400, 400, dateAddedSec = 504),
            Order(6, 15, "1:1", 300L, "h-unselected", OrderState.CONFIRMED, 0, "p1", 500, 500, dateAddedSec = 505),
        )
        val snaps = buildLocalBackupAlbumSnapshots(
            selectedBucketIds = setOf(100L, 200L),
            bucketNames = mapOf(100L to "Camera", 200L to "Screenshots", 300L to "Downloads"),
            orders = orders,
            sinceSec = 500L,
        )
        assertEquals(listOf("Camera", "Screenshots"), snaps.map { it.name })
        assertEquals(listOf("h-new", "h-old"), snaps[0].confirmedHashes)
        assertEquals("h-new", snaps[0].coverHash)
        assertEquals(listOf("h-ss"), snaps[1].confirmedHashes)
        assertEquals("h-ss", snaps[1].coverHash)
    }

    @Test
    fun local_backup_album_snapshots_fallback_to_unnamed_for_null_and_blank_buckets() {
        // 复现 #2199：系统 BUCKET_DISPLAY_NAME = NULL（如外部存储根目录）或空白名称的相册、
        // 以及空白展示名的 SAF 目录被选中并确认备份后，必须用 bucket_unnamed 口径兜底，不得被过滤丢弃。
        val unnamedRootBucketId = 1389444597L
        val blankMediaBucketId = 1389444598L
        val blankFolderBucketId = FOLDER_ID_FLAG or 9L
        val missingBucketId = 999999L
        val selected = setOf(100L, unnamedRootBucketId, blankMediaBucketId, blankFolderBucketId, missingBucketId)

        val collectedNames = collectLocalBackupBucketNames(
            selectedBucketIds = selected,
            folderRecords = listOf(
                FolderRecord(
                    id = "f-blank",
                    displayName = "   ",
                    treeUri = "content://tree/blank",
                    bucketId = blankFolderBucketId,
                ),
            ),
            mediaBuckets = listOf(
                MediaScanner.Bucket(id = 100L, name = "Blackmagic Camera", count = 2),
                MediaScanner.Bucket(id = unnamedRootBucketId, name = null, count = 18),
                MediaScanner.Bucket(id = blankMediaBucketId, name = "  ", count = 3),
            ),
            unnamedName = "未命名",
        )
        assertEquals(
            mapOf(
                100L to "Blackmagic Camera",
                unnamedRootBucketId to "未命名",
                blankMediaBucketId to "未命名",
                blankFolderBucketId to "未命名",
            ),
            collectedNames,
        )

        val orders = sequenceOf(
            Order(1, 10, "1:1", 100L, "h-bm-1", OrderState.CONFIRMED, 0, "p1", 100, 100, dateAddedSec = 500),
            Order(2, 11, "1:1", unnamedRootBucketId, "h-root-old", OrderState.CONFIRMED, 0, "p1", 100, 150, dateAddedSec = 501),
            Order(3, 12, "1:1", unnamedRootBucketId, "h-root-new", OrderState.CONFIRMED, 0, "p1", 200, 300, dateAddedSec = 502),
            Order(4, 13, "1:1", blankMediaBucketId, "h-blank-media", OrderState.CONFIRMED, 0, "p1", 120, 120, dateAddedSec = 503),
            Order(5, 14, "1:1", blankFolderBucketId, "h-blank-folder", OrderState.CONFIRMED, 0, "p1", 130, 130, dateAddedSec = 504),
            Order(6, 15, "1:1", missingBucketId, "h-missing", OrderState.CONFIRMED, 0, "p1", 140, 140, dateAddedSec = 505),
        )
        // 直接向 buildLocalBackupAlbumSnapshots 传入含 null / 空白值的映射，也应按 unnamedName 兜底并忽略不在映射中的 bucket。
        val snaps = buildLocalBackupAlbumSnapshots(
            selectedBucketIds = selected,
            bucketNames = mapOf(
                100L to "Blackmagic Camera",
                unnamedRootBucketId to null,
                blankMediaBucketId to "   ",
                blankFolderBucketId to "",
            ),
            orders = orders,
            sinceSec = 500L,
            unnamedName = "未命名",
        )
        assertEquals(4, snaps.size)
        assertEquals(listOf(100L, unnamedRootBucketId, blankMediaBucketId, blankFolderBucketId), snaps.map { it.bucketId })
        assertEquals(listOf("Blackmagic Camera", "未命名", "未命名", "未命名"), snaps.map { it.name })
        assertEquals(listOf("h-root-new", "h-root-old"), snaps[1].confirmedHashes)
        assertEquals("h-root-new", snaps[1].coverHash)

        // 投影到「我的相册」后，Blackmagic Camera 与未命名相册均可见。
        val sections = partitionAlbums(
            albums = emptyList(),
            localNodeId = me,
            localMirrors = snaps.map {
                LocalSourceAlbumMirror(it.bucketId, it.name, it.confirmedHashes, it.coverHash)
            },
        )
        assertEquals(4, sections.mine.size)
        assertEquals(listOf("Blackmagic Camera", "未命名", "未命名", "未命名"), sections.mine.map { it.name })
        assertEquals(listOf(1L, 2L, 1L, 1L), sections.mine.map { it.itemCount })
    }

    @Test
    fun shared_album_permissions_enforce_creator_and_online_rules() {
        val myShared = AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, ownerDevice = me, name = "Trip")
        val otherShared = AlbumSummary(albumId = "s2", kind = ALBUM_KIND_SHARED, ownerDevice = other, name = "Family")
        val sourceAlbum = AlbumSummary(albumId = "m1", kind = ALBUM_KIND_SOURCE, ownerDevice = me, name = "Camera")

        val creatorOnline = albumPermissionsOf(myShared, localNodeId = me, isOnline = true)
        assertTrue(creatorOnline.canAddItems)
        assertTrue(creatorOnline.canRename)
        assertTrue(creatorOnline.canDelete)

        val creatorOffline = albumPermissionsOf(myShared, localNodeId = me, isOnline = false)
        assertFalse(creatorOffline.canAddItems)
        assertFalse(creatorOffline.canRename)
        assertFalse(creatorOffline.canDelete)
        assertTrue(creatorOffline.isCreator)

        val memberOnline = albumPermissionsOf(otherShared, localNodeId = me, isOnline = true)
        assertTrue(memberOnline.canAddItems)
        assertFalse(memberOnline.canRename)
        assertFalse(memberOnline.canDelete)

        val sourcePerms = albumPermissionsOf(sourceAlbum, localNodeId = me, isOnline = true)
        assertFalse(sourcePerms.isShared)
        assertFalse(sourcePerms.canAddItems)
        assertFalse(sourcePerms.canRename)
        assertFalse(sourcePerms.canDelete)

        assertTrue(canCreateSharedAlbum(isOnline = true))
        assertFalse(canCreateSharedAlbum(isOnline = false))
    }

    @Test
    fun remove_album_item_allows_creator_all_and_member_only_own_when_online() {
        val myShared = AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, ownerDevice = me, name = "Trip")
        val otherShared = AlbumSummary(albumId = "s2", kind = ALBUM_KIND_SHARED, ownerDevice = other, name = "Family")
        val mineItem = AlbumItemMeta(asset = AssetMeta(hash = "h1"), addedBy = me)
        val otherItem = AlbumItemMeta(asset = AssetMeta(hash = "h2"), addedBy = other)

        assertTrue(canRemoveAlbumItem(myShared, otherItem, localNodeId = me, isOnline = true))
        assertFalse(canRemoveAlbumItem(myShared, otherItem, localNodeId = me, isOnline = false))

        assertTrue(canRemoveAlbumItem(otherShared, mineItem, localNodeId = me, isOnline = true))
        assertFalse(canRemoveAlbumItem(otherShared, otherItem, localNodeId = me, isOnline = true))

        val removable = removableHashesInAlbum(
            album = otherShared,
            items = listOf(mineItem, otherItem),
            selectedHashes = setOf("h1", "h2"),
            localNodeId = me,
            isOnline = true,
        )
        assertEquals(listOf("h1"), removable)
    }

    @Test
    fun multi_select_state_transitions_and_retention() {
        val initial = MultiSelectState()
        assertFalse(initial.active)
        assertEquals(0, initial.count)

        val entered = initial.enterWith("h1")
        assertTrue(entered.active)
        assertEquals(setOf("h1"), entered.selectedHashes)

        val toggled = entered.toggle("h2").toggle("h1")
        assertEquals(setOf("h2"), toggled.selectedHashes)

        val retained = toggled.selectAll(listOf("h1", "h2", "h3")).retainVisible(setOf("h2", "h3"))
        assertEquals(setOf("h2", "h3"), retained.selectedHashes)

        val cleared = retained.clear()
        assertFalse(cleared.active)
        assertFalse(cleared.hasSelection)
    }

    @Test
    fun asset_detail_info_projects_presence_and_backup_sources() {
        assertEquals(AssetPresenceState.LocalAndDesktop, assetPresenceOf(onDesktop = true, onLocalDevice = true))
        assertEquals(AssetPresenceState.DesktopOnly, assetPresenceOf(onDesktop = true, onLocalDevice = false))
        assertEquals(AssetPresenceState.LocalOnly, assetPresenceOf(onDesktop = false, onLocalDevice = true))

        val multiSource = assetDetailInfoOf(
            asset = AssetMeta(hash = "h1", srcDevice = me, sourceCount = 3),
            isMine = true,
            onLocalDevice = true,
            thisDeviceLabel = "本机",
            otherDeviceLabel = "家人设备",
        )
        assertEquals(AssetPresenceState.LocalAndDesktop, multiSource.presence)
        assertEquals(listOf("本机", "家人设备"), multiSource.backupSources)
        assertEquals(1, multiSource.extraSourceCount)

        val desktopOnly = assetDetailInfoOf(
            asset = AssetMeta(hash = "h2", srcDevice = other, sourceCount = 1),
            isMine = false,
            onLocalDevice = false,
            thisDeviceLabel = "本机",
            otherDeviceLabel = "家人设备",
        )
        assertEquals(AssetPresenceState.DesktopOnly, desktopOnly.presence)
        assertEquals(listOf("家人设备"), desktopOnly.backupSources)
        assertEquals(0, desktopOnly.extraSourceCount)
    }

    @Test
    fun merged_duplicate_count_only_counts_confirmed_in_scope_duplicate_hashes() {
        val orders = sequenceOf(
            Order(1, 10, "1:1", 100L, "hash-a", OrderState.CONFIRMED, 0, "p1", 0, 0, dateAddedSec = 500),
            Order(2, 11, "1:1", 100L, "hash-a", OrderState.CONFIRMED, 0, "p1", 0, 0, dateAddedSec = 501),
            Order(3, 12, "1:1", 100L, "hash-a", OrderState.CONFIRMED, 0, "p1", 0, 0, sourceMissing = true, dateAddedSec = 502),
            Order(4, 13, "1:1", 100L, "hash-b", OrderState.CONFIRMED, 0, "p1", 0, 0, dateAddedSec = 503),
            Order(5, 14, "1:1", 200L, "hash-a", OrderState.CONFIRMED, 0, "p1", 0, 0, dateAddedSec = 504),
            Order(6, 15, "1:1", 100L, "hash-b", OrderState.PENDING, 0, "p1", 0, 0, dateAddedSec = 505),
        )
        assertEquals(1, mergedDuplicateCountOf(orders, bucketIds = setOf(100L), sinceSec = 500L))
        assertEquals(2, mergedDuplicateCountOf(orders, bucketIds = setOf(100L, 200L), sinceSec = null))
        assertEquals(0, mergedDuplicateCountOf(orders, bucketIds = emptySet(), sinceSec = null))
    }

    @Test
    fun source_album_resolver_maps_system_bucket_and_saf_folder_and_skips_picked() {
        val folderBucket = FOLDER_ID_FLAG or 7L
        val resolver = SourceAlbumResolver(
            lookupFolderName = { id -> if (id == folderBucket) "Travel RAW" else null },
            listMediaBuckets = { mapOf(42L to "Camera", 99L to "Screenshots") },
        )
        fun req(bucketId: Long, source: String = FLOW_SOURCE_AUTO) = DeliveryRequest(
            orderId = 1L,
            pairingId = PairingId("p1"),
            contentHash = "h".repeat(64),
            details = MediaDetails(
                snapshot = MediaSnapshot(mediaId = 1L, sourceVersion = "1:1", bucketId = bucketId, generation = 1L),
                uri = "content://media/1",
                fileName = "IMG_001.jpg",
                mimeType = "image/jpeg",
                sizeBytes = 100L,
                captureAtMs = 1000L,
            ),
            source = source,
        )

        assertEquals("Camera", resolver.resolve(req(42L)))
        assertEquals("Travel RAW", resolver.resolve(req(folderBucket)))
        assertNull(resolver.resolve(req(42L, source = FLOW_SOURCE_PICKED)))

        val encodedWithAlbum = ProtoJson.encodeToJsonElement(
            FlowFetchRequest.serializer(),
            FlowFetchRequest(queueSequence = 1L, sourceAlbum = "Camera"),
        ) as JsonObject
        assertEquals(JsonPrimitive("Camera"), encodedWithAlbum["source_album"])

        val encodedLegacy = ProtoJson.encodeToJsonElement(
            FlowFetchRequest.serializer(),
            FlowFetchRequest(queueSequence = 1L, sourceAlbum = null),
        ) as JsonObject
        assertFalse("source_album 为 null 时不应上线", encodedLegacy.containsKey("source_album"))
    }

    @Test
    fun source_album_resolver_falls_back_to_unnamed_for_null_and_blank_buckets_and_folders() {
        // 复现 #2199：MediaStore bucket.name == null / 空白及 SAF 空展示名在上报 source_album 时
        // 均应兜底为 bucket_unnamed，且未知 bucket / 手选单次传输仍返回 null。
        val unnamedRootBucketId = 1389444597L
        val blankMediaBucketId = 1389444598L
        val blankFolderBucketId = FOLDER_ID_FLAG or 11L
        val unknownFolderBucketId = FOLDER_ID_FLAG or 12L
        var mediaListCalls = 0
        var nowMs = 1_000L

        val resolver = SourceAlbumResolver.forSources(
            listFolders = {
                listOf(
                    FolderRecord(
                        id = "f-blank",
                        displayName = "   ",
                        treeUri = "content://tree/blank",
                        bucketId = blankFolderBucketId,
                    ),
                )
            },
            listMediaBuckets = {
                mediaListCalls++
                listOf(
                    MediaScanner.Bucket(id = 100L, name = "Blackmagic Camera", count = 2),
                    MediaScanner.Bucket(id = unnamedRootBucketId, name = null, count = 18),
                    MediaScanner.Bucket(id = blankMediaBucketId, name = "  ", count = 3),
                )
            },
            unnamedAlbumName = { "未命名" },
            clockMs = { nowMs },
        )

        fun req(bucketId: Long, source: String = FLOW_SOURCE_AUTO) = DeliveryRequest(
            orderId = 1L,
            pairingId = PairingId("p1"),
            contentHash = "h".repeat(64),
            details = MediaDetails(
                snapshot = MediaSnapshot(mediaId = 1L, sourceVersion = "1:1", bucketId = bucketId, generation = 1L),
                uri = "content://media/1",
                fileName = "IMG_001.png",
                mimeType = "image/png",
                sizeBytes = 100L,
                captureAtMs = 1000L,
            ),
            source = source,
        )

        assertEquals("Blackmagic Camera", resolver.resolve(req(100L)))
        assertEquals("未命名", resolver.resolve(req(unnamedRootBucketId)))
        assertEquals("未命名", resolver.resolve(req(blankMediaBucketId)))
        assertEquals("缓存命中后不应为未命名相册重复扫描 MediaStore", 1, mediaListCalls)

        assertEquals("未命名", resolver.resolve(req(blankFolderBucketId)))
        assertNull(resolver.resolve(req(unknownFolderBucketId)))
        assertNull(resolver.resolve(req(999999L)))
        assertNull(resolver.resolve(req(unnamedRootBucketId, source = FLOW_SOURCE_PICKED)))
    }

    @Test
    fun albums_changed_push_triggers_invalidation() = runBlocking {
        val frames = ArrayDeque<JsonObject>(
            listOf(
                buildJsonObject { put("ok", JsonPrimitive(true)) },
                buildJsonObject { put("event", JsonPrimitive("albums.changed")) },
            ),
        )
        var connected = 0
        var invalidated = 0
        try {
            readSubscriptionFrames(
                nextFrame = { frames.removeFirstOrNull() ?: throw CancellationException("done") },
                onConnected = { connected++ },
                onFlowEvent = { _, _ -> },
                onInvalidated = { invalidated++ },
            )
        } catch (_: CancellationException) {
        }
        assertEquals(1, connected)
        assertEquals(1, invalidated)
    }

    /**
     * #2253 (D#2243)：「我的相册」分组头规格与双语共享文案验证。
     * 反证：若将副标题改回旧文案、移出共享 strings.xml，或把「备份范围 ›」规格改错，以下断言必红。
     */
    @Test
    fun my_albums_header_spec_and_shared_bilingual_strings_match_scope_clarity_copy() {
        val spec = myAlbumsHeaderSpec()
        assertEquals(R.string.albums_section_mine, spec.titleRes)
        assertEquals(R.string.albums_mine_readonly_hint, spec.subtitleRes)
        assertEquals(R.string.backup_scope, spec.scopeActionRes)
        assertEquals("›", spec.scopeChevron)

        val root = repoRoot()
        fun readXmlString(localeDir: String, fileName: String, key: String): String? {
            val xml = File(root, "apps/android/app/src/main/res/$localeDir/$fileName")
            val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(xml)
                .getElementsByTagName("string")
            for (i in 0 until nodes.length) {
                val el = nodes.item(i) as Element
                if (el.getAttribute("name") == key) {
                    return el.textContent.trim().replace("\\'", "'")
                }
            }
            return null
        }

        assertEquals(
            "按手机备份范围自动生成，增删请到备份范围调整",
            readXmlString("values-zh", "strings.xml", "albums_mine_readonly_hint"),
        )
        assertEquals(
            "Generated automatically from your phone's backup range. Add or remove albums in Backup range.",
            readXmlString("values", "strings.xml", "albums_mine_readonly_hint"),
        )
        assertNull(
            "共用手机端副标题应放在 strings.xml 供 iOS 同步，不得残留在 strings_android_only.xml",
            readXmlString("values-zh", "strings_android_only.xml", "albums_mine_readonly_hint"),
        )
        assertNull(
            "Shared mobile subtitle must live in strings.xml, not strings_android_only.xml",
            readXmlString("values", "strings_android_only.xml", "albums_mine_readonly_hint"),
        )
        assertEquals("备份范围", readXmlString("values-zh", "strings.xml", "backup_scope"))
        assertEquals("Backup range", readXmlString("values", "strings.xml", "backup_scope"))
    }

    // ── #2310 INV-1..4 & INV-6：相册占位图标、顶栏收拢、BottomSheet 限高、忙碌文案与完整去重分页 ──

    @Test
    fun empty_album_cover_placeholder_distinguishes_shared_and_source() {
        val shared = AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, ownerDevice = me, name = "Trip")
        val source = AlbumSummary(albumId = "m1", kind = ALBUM_KIND_SOURCE, ownerDevice = me, name = "Camera")
        val mirror = LocalSourceAlbumMirror(bucketId = 10L, name = "DCIM").toAlbumSummary(me)

        val sharedSpec = albumCoverPlaceholderSpecOf(shared)
        val sourceSpec = albumCoverPlaceholderSpecOf(source)
        val mirrorSpec = albumCoverPlaceholderSpecOf(mirror)

        assertEquals(AlbumCoverPlaceholderKind.SHARED, sharedSpec.kind)
        assertEquals(AlbumCoverPlaceholderKind.SOURCE, sourceSpec.kind)
        assertEquals(AlbumCoverPlaceholderKind.SOURCE, mirrorSpec.kind)
        // INV-1 颜色约束：占位与底色必须取 PPColor token，不得漂出品牌色盘
        assertEquals(PPColor.Ink40, sharedSpec.iconTint)
        assertEquals(PPColor.Linen, sharedSpec.background)
        assertEquals(PPColor.Ink40, sourceSpec.iconTint)
        assertEquals(PPColor.Linen, sourceSpec.background)
    }

    @Test
    fun album_detail_top_bar_actions_follow_inv2_truth_table() {
        val sharedCreator = albumPermissionsOf(
            AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, ownerDevice = me, name = "Trip"),
            localNodeId = me,
            isOnline = true,
        )
        val sharedMember = albumPermissionsOf(
            AlbumSummary(albumId = "s2", kind = ALBUM_KIND_SHARED, ownerDevice = other, name = "Family"),
            localNodeId = me,
            isOnline = true,
        )
        val sourceOnline = albumPermissionsOf(
            AlbumSummary(albumId = "m1", kind = ALBUM_KIND_SOURCE, ownerDevice = me, name = "Camera"),
            localNodeId = me,
            isOnline = true,
        )

        // 1. 公共相册创建者·非空·非多选：顶栏露 + 与 ...；更多菜单含 多选/重命名/删除
        val creatorWithItems = albumDetailTopBarActionsOf(sharedCreator, hasItems = true, multiSelectActive = false)
        assertTrue(creatorWithItems.showAddPhotos)
        assertTrue(creatorWithItems.showMoreMenu)
        assertTrue(creatorWithItems.menuShowSelect)
        assertTrue(creatorWithItems.menuShowRename)
        assertTrue(creatorWithItems.menuShowDelete)

        // 2. 公共相册创建者·空相册：顶栏仍露 + 与 ...；更多菜单不含「多选」，保留 重命名/删除
        val creatorEmpty = albumDetailTopBarActionsOf(sharedCreator, hasItems = false, multiSelectActive = false)
        assertTrue(creatorEmpty.showAddPhotos)
        assertTrue(creatorEmpty.showMoreMenu)
        assertFalse(creatorEmpty.menuShowSelect)
        assertTrue(creatorEmpty.menuShowRename)
        assertTrue(creatorEmpty.menuShowDelete)

        // 3. 公共相册非创建者·非空：顶栏露 + 与 ...；更多菜单只含「多选」
        val memberWithItems = albumDetailTopBarActionsOf(sharedMember, hasItems = true, multiSelectActive = false)
        assertTrue(memberWithItems.showAddPhotos)
        assertTrue(memberWithItems.showMoreMenu)
        assertTrue(memberWithItems.menuShowSelect)
        assertFalse(memberWithItems.menuShowRename)
        assertFalse(memberWithItems.menuShowDelete)

        // 4. 公共相册非创建者·空相册：仅露 +，无更多菜单项
        val memberEmpty = albumDetailTopBarActionsOf(sharedMember, hasItems = false, multiSelectActive = false)
        assertTrue(memberEmpty.showAddPhotos)
        assertFalse(memberEmpty.showMoreMenu)

        // 5. 来源相册（我的相册）·非空：不露 +，只露 ... 含「多选」
        val sourceWithItems = albumDetailTopBarActionsOf(sourceOnline, hasItems = true, multiSelectActive = false)
        assertFalse(sourceWithItems.showAddPhotos)
        assertTrue(sourceWithItems.showMoreMenu)
        assertTrue(sourceWithItems.menuShowSelect)
        assertFalse(sourceWithItems.menuShowRename)
        assertFalse(sourceWithItems.menuShowDelete)

        // 6. 来源相册·空相册：既无 + 也无 ...
        val sourceEmpty = albumDetailTopBarActionsOf(sourceOnline, hasItems = false, multiSelectActive = false)
        assertFalse(sourceEmpty.showAddPhotos)
        assertFalse(sourceEmpty.showMoreMenu)

        // 7. 多选态：收起全部普通动作
        val multi = albumDetailTopBarActionsOf(sharedCreator, hasItems = true, multiSelectActive = true)
        assertFalse(multi.showAddPhotos)
        assertFalse(multi.showMoreMenu)
    }

    @Test
    fun shared_album_picker_height_is_bounded_around_58_percent_of_screen() {
        assertEquals(464, sharedAlbumPickerMaxHeightDp(800))
        assertEquals(493, sharedAlbumPickerMaxHeightDp(850))
        assertEquals(240, sharedAlbumPickerMaxHeightDp(300))
    }

    @Test
    fun batch_busy_status_and_shared_bilingual_strings_match_inv4_and_inv6() {
        val root = repoRoot()
        fun readXmlString(localeDir: String, fileName: String, key: String): String? {
            val xml = File(root, "apps/android/app/src/main/res/$localeDir/$fileName")
            val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(xml)
                .getElementsByTagName("string")
            for (i in 0 until nodes.length) {
                val el = nodes.item(i) as Element
                if (el.getAttribute("name") == key) {
                    return el.textContent.trim().replace("\\'", "'")
                }
            }
            return null
        }

        val expectedZh = mapOf(
            "batch_saving_progress" to "正在存回 %1\$d/%2\$d",
            "batch_sharing_progress" to "正在准备分享 %1\$d/%2\$d",
            "batch_adding_to_album" to "正在加入相册…",
            "batch_removing_from_album" to "正在移出…",
            "albums_add_photos_all_added" to "所有照片都已在这个相册里",
        )
        val expectedEn = mapOf(
            "batch_saving_progress" to "Saving %1\$d/%2\$d",
            "batch_sharing_progress" to "Preparing to share %1\$d/%2\$d",
            "batch_adding_to_album" to "Adding to album…",
            "batch_removing_from_album" to "Removing…",
            "albums_add_photos_all_added" to "All photos are already in this album",
        )
        for ((key, zhVal) in expectedZh) {
            assertEquals(zhVal, readXmlString("values-zh", "strings.xml", key))
            assertEquals(expectedEn.getValue(key), readXmlString("values", "strings.xml", key))
            assertNull(readXmlString("values-zh", "strings_android_only.xml", key))
            assertNull(readXmlString("values", "strings_android_only.xml", key))
        }

        val zhResolver: (Int, Array<out Any>) -> String = { resId, args ->
            val fmt = when (resId) {
                R.string.batch_saving_progress -> expectedZh.getValue("batch_saving_progress")
                R.string.batch_sharing_progress -> expectedZh.getValue("batch_sharing_progress")
                R.string.batch_adding_to_album -> expectedZh.getValue("batch_adding_to_album")
                R.string.batch_removing_from_album -> expectedZh.getValue("batch_removing_from_album")
                else -> error("unexpected resId $resId")
            }
            if (args.isEmpty()) fmt else String.format(java.util.Locale.SIMPLIFIED_CHINESE, fmt, *args)
        }
        assertEquals("正在存回 2/10", formatBatchBusyStatus(BatchBusyStatus.Saving(2, 10), zhResolver))
        assertEquals("正在准备分享 3/8", formatBatchBusyStatus(BatchBusyStatus.Sharing(3, 8), zhResolver))
        assertEquals("正在加入相册…", formatBatchBusyStatus(BatchBusyStatus.AddingToAlbum, zhResolver))
        assertEquals("正在移出…", formatBatchBusyStatus(BatchBusyStatus.RemovingFromAlbum, zhResolver))
    }

    @Test
    fun collect_all_album_item_hashes_paginates_past_200_and_filters_candidates() = runBlocking {
        // 模拟老相册共有 450 张照片（跨越 3 页，突破首屏 limit=200 限制），第 250 张、第 450 张必须被彻底去重过滤。
        val page1 = (1..200).map { idx -> AlbumItemMeta(asset = AssetMeta(hash = "h-$idx")) }
        val page2 = (201..400).map { idx -> AlbumItemMeta(asset = AssetMeta(hash = "h-$idx")) }
        val page3 = (401..450).map { idx -> AlbumItemMeta(asset = AssetMeta(hash = "h-$idx")) }
        val fetchedCursors = mutableListOf<String?>()

        val allExistingResult = collectAllAlbumItemHashes(
            initialHashes = page1.map { it.asset.hash }.toSet(),
            initialNextCursor = "c2",
            hasInitialPage = true,
        ) { cursor ->
            fetchedCursors += cursor
            when (cursor) {
                "c2" -> AlbumItemsReply(albumId = "s1", items = page2, next = "c3")
                "c3" -> AlbumItemsReply(albumId = "s1", items = page3, next = null)
                else -> error("unexpected cursor: $cursor")
            }
        }
        assertTrue(allExistingResult.complete)
        val allExisting = allExistingResult.hashes
        assertEquals(listOf("c2", "c3"), fetchedCursors)
        assertEquals(450, allExisting.size)
        assertTrue("h-250" in allExisting)
        assertTrue("h-450" in allExisting)

        val timelineCandidates = listOf(
            AssetMeta(hash = "h-1"),
            AssetMeta(hash = "h-250"),
            AssetMeta(hash = "h-450"),
            AssetMeta(hash = "h-new-1"),
            AssetMeta(hash = "h-new-1"), // 重复候选同步去重
            AssetMeta(hash = "h-new-2"),
        )
        val filtered = filterAvailableAlbumCandidates(timelineCandidates, allExisting)
        assertEquals(listOf("h-new-1", "h-new-2"), filtered.map { it.hash })

        // 若首屏已拉全（next == null），零额外 RPC 直接返回
        var rpcCalls = 0
        val alreadyComplete = collectAllAlbumItemHashes(
            initialHashes = setOf("h-1", "h-2"),
            initialNextCursor = null,
            hasInitialPage = true,
        ) {
            rpcCalls++
            null
        }
        assertEquals(0, rpcCalls)
        assertTrue(alreadyComplete.complete)
        assertEquals(setOf("h-1", "h-2"), alreadyComplete.hashes)

        // 游标自环保护（若服务端返回相同游标必须终止不死循环，并标记为不完整）
        var loopCalls = 0
        val cycleSafe = collectAllAlbumItemHashes { _ ->
            loopCalls++
            AlbumItemsReply(albumId = "s1", items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-loop-$loopCalls"))), next = "same")
        }
        assertEquals(2, loopCalls)
        assertEquals(setOf("h-loop-1", "h-loop-2"), cycleSafe.hashes)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun existing_album_hashes_revalidates_completeness_when_first_page_changes_with_same_cursor() = runTest {
        val page1V1 = (1..200).map { "h-$it" }.toSet()
        val page2 = (201..250).map { AlbumItemMeta(asset = AssetMeta(hash = "h-$it")) }
        val session = AlbumExistingHashesSession("s1")

        // 首轮完整补齐第 2 页
        var fetchCalls = 0
        session.sync(
            rev = 1L,
            albumItemCount = 250L,
            initialHashes = page1V1,
            initialNextCursor = "c2",
            firstPageLoaded = true,
            hasLoader = true,
        ) { cursor ->
            fetchCalls++
            assertEquals("c2", cursor)
            AlbumItemsReply(albumId = "s1", items = page2, next = null)
        }
        val firstReady = session.state as ExistingAlbumHashesState.Ready
        assertEquals(250, firstReady.hashes.size)
        assertTrue("h-250" in firstReady.hashes)
        assertEquals(1, fetchCalls)

        // 首屏变化（h-1 换为 h-new-top，第 200 张未变且游标仍为 "c2"、rev 未变）
        // 在补齐完成前不得降级为 Ready(仅首屏)，补齐完成后必须同时保留 h-new-top 与 h-250
        val page1V2 = ((2..200).map { "h-$it" } + "h-new-top").toSet()
        val page2Entered = CompletableDeferred<Unit>()
        val page2Release = CompletableDeferred<Unit>()
        val job = async {
            session.sync(
                rev = 1L,
                albumItemCount = 250L,
                initialHashes = page1V2,
                initialNextCursor = "c2",
                firstPageLoaded = true,
                hasLoader = true,
            ) { cursor ->
                fetchCalls++
                assertEquals("c2", cursor)
                page2Entered.complete(Unit)
                page2Release.await()
                AlbumItemsReply(albumId = "s1", items = page2, next = null)
            }
        }

        runCurrent()
        assertTrue("首屏变化后必须重新进入第 2 页补齐请求，不能跳过补齐", page2Entered.isCompleted)
        assertEquals(ExistingAlbumHashesState.Loading, session.state)
        page2Release.complete(Unit)
        job.await()

        val secondReady = session.state as ExistingAlbumHashesState.Ready
        assertEquals(250, secondReady.hashes.size)
        assertTrue("h-new-top" in secondReady.hashes)
        assertTrue("h-250" in secondReady.hashes)
        assertFalse("h-1" in secondReady.hashes)
        assertEquals(2, fetchCalls)
    }

    @Test
    fun collect_all_album_item_hashes_marks_incomplete_on_failure_dup_cursor_max_pages_and_propagates_cancel() = runBlocking {
        // 1. 第 2 页请求失败/超时 → 必须返回 complete = false，且 session 处于 Incomplete 供重试
        val failed = collectAllAlbumItemHashes(
            initialHashes = setOf("h-1"),
            initialNextCursor = "c2",
            hasInitialPage = true,
        ) { _ ->
            throw IllegalStateException("timeout")
        }
        assertFalse(failed.complete)
        assertEquals(AlbumHashesIncompleteReason.FETCH_FAILED, failed.incompleteReason)
        assertEquals(setOf("h-1"), failed.hashes)

        val session = AlbumExistingHashesSession("s1")
        session.sync(
            rev = 1L,
            albumItemCount = 250L,
            initialHashes = setOf("h-1"),
            initialNextCursor = "c2",
            firstPageLoaded = true,
            hasLoader = true,
            retryTick = 0,
        ) { _ -> null }
        assertTrue(session.state is ExistingAlbumHashesState.Incomplete)

        // 重试成功后恢复 Ready
        session.sync(
            rev = 1L,
            albumItemCount = 2L,
            initialHashes = setOf("h-1"),
            initialNextCursor = "c2",
            firstPageLoaded = true,
            hasLoader = true,
            retryTick = 1,
        ) { _ ->
            AlbumItemsReply(albumId = "s1", items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-250"))), next = null)
        }
        assertEquals(ExistingAlbumHashesState.Ready(setOf("h-1", "h-250")), session.state)

        // 2. 重复游标 → complete = false (DUPLICATE_CURSOR)
        val dup = collectAllAlbumItemHashes { _ ->
            AlbumItemsReply(albumId = "s1", items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-dup"))), next = "same")
        }
        assertFalse(dup.complete)
        assertEquals(AlbumHashesIncompleteReason.DUPLICATE_CURSOR, dup.incompleteReason)

        // 3. 超过 maxPages 且游标未归 null → complete = false (MAX_PAGES_REACHED)
        var n = 0
        val capped = collectAllAlbumItemHashes(maxPages = 2) { _ ->
            n++
            AlbumItemsReply(albumId = "s1", items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-$n"))), next = "c-$n")
        }
        assertFalse(capped.complete)
        assertEquals(AlbumHashesIncompleteReason.MAX_PAGES_REACHED, capped.incompleteReason)

        // 4. CancellationException 必须向上传播，绝不吞成不完整或已完成
        var cancelPropagated = false
        try {
            collectAllAlbumItemHashes { _ -> throw CancellationException("cancelled") }
        } catch (_: CancellationException) {
            cancelPropagated = true
        }
        assertTrue(cancelPropagated)
    }

    @Test
    fun collect_all_album_item_hashes_marks_incomplete_on_albums_rev_mismatch() = runBlocking {
        // 1. 首屏 albumsRev=10，第 2 页返回 albumsRev=11 → 不可标为 complete，必须归入 REVISION_MISMATCH
        val driftedFromInitial = collectAllAlbumItemHashes(
            initialHashes = setOf("h-1"),
            initialNextCursor = "c2",
            hasInitialPage = true,
            initialAlbumsRev = 10L,
        ) { cursor ->
            assertEquals("c2", cursor)
            AlbumItemsReply(
                albumId = "s1",
                albumsRev = 11L,
                items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-2"))),
                next = null,
            )
        }
        assertFalse(driftedFromInitial.complete)
        assertEquals(AlbumHashesIncompleteReason.REVISION_MISMATCH, driftedFromInitial.incompleteReason)
        assertEquals(setOf("h-1"), driftedFromInitial.hashes)

        // 2. 从头分页：第 1 页 albumsRev=5，第 2 页 albumsRev=6 → 同样归入 REVISION_MISMATCH
        val driftedMidPagination = collectAllAlbumItemHashes { cursor ->
            when (cursor) {
                null -> AlbumItemsReply(
                    albumId = "s1",
                    albumsRev = 5L,
                    items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-1"))),
                    next = "c2",
                )
                "c2" -> AlbumItemsReply(
                    albumId = "s1",
                    albumsRev = 6L,
                    items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-2"))),
                    next = null,
                )
                else -> error("unexpected cursor: $cursor")
            }
        }
        assertFalse(driftedMidPagination.complete)
        assertEquals(AlbumHashesIncompleteReason.REVISION_MISMATCH, driftedMidPagination.incompleteReason)
        assertEquals(setOf("h-1"), driftedMidPagination.hashes)

        // 3. AlbumExistingHashesSession 透传 initialAlbumsRev：跨页版本漂移必须落入 Incomplete 阻塞确认
        val session = AlbumExistingHashesSession("s1")
        session.sync(
            rev = 1L,
            albumItemCount = 250L,
            initialHashes = setOf("h-1"),
            initialNextCursor = "c2",
            firstPageLoaded = true,
            hasLoader = true,
            initialAlbumsRev = 10L,
        ) {
            AlbumItemsReply(
                albumId = "s1",
                albumsRev = 12L,
                items = listOf(AlbumItemMeta(asset = AssetMeta(hash = "h-2"))),
                next = null,
            )
        }
        val state = session.state as ExistingAlbumHashesState.Incomplete
        assertEquals(AlbumHashesIncompleteReason.REVISION_MISMATCH, state.reason)
    }

    private fun repoRoot(): File {
        var dir = File(System.getProperty("user.dir"))
        while (!File(dir, "apps/android").isDirectory) {
            dir = dir.parentFile ?: error("apps/android not found above ${System.getProperty("user.dir")}")
        }
        return dir
    }
}
