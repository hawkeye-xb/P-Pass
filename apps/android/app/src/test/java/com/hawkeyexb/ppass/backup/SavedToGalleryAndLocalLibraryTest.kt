package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.provider.MediaStore
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetMeta
import io.mockk.every
import io.mockk.mockk
import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SavedToGalleryAndLocalLibraryTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val hashA = "a1".repeat(32)
    private val hashB = "b2".repeat(32)

    private fun asset(hash: String, bytes: Long = 4096L, mediaType: String = "photo") =
        AssetMeta(hash = hash, mediaType = mediaType, bytes = bytes, srcDevice = "other-device")

    private class MemoryOriginalReader : OriginalReader<String> {
        val validUris = HashSet<String>()
        override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): String? = null
        override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
        override suspend fun playableUri(uri: String, sourceVersion: String): String? =
            if (uri in validUris) uri else null
    }

    @Test
    fun savedToGalleryStorePersistsNormalizesAndClearsAtomically() {
        val dir = tmp.newFolder("files")
        val store = SavedToGalleryStore(dir)
        val upperHash = hashA.uppercase()
        store.put(upperHash, "content://media/external/images/media/10", 4096L, savedAtEpochMs = 123_456L)

        // 验证磁盘 JSON 使用 mediaStoreUri / bytes / savedAtEpochMs 字段名
        val rawJson = File(dir, SavedToGalleryStore.FILE_NAME).readText()
        assertTrue(rawJson.contains("\"mediaStoreUri\""))
        assertTrue(rawJson.contains("\"bytes\""))
        assertTrue(rawJson.contains("\"savedAtEpochMs\""))

        // 重新实例化从磁盘读取，验证 entry(hash) / allEntries() / savedAtEpochMs 持久化
        val reloaded = SavedToGalleryStore(dir)
        val got = reloaded.entry(hashA)
        assertNotNull(got)
        assertEquals("content://media/external/images/media/10", got!!.mediaStoreUri)
        assertEquals("content://media/external/images/media/10", got.uri)
        assertEquals(4096L, got.bytes)
        assertEquals(123_456L, got.savedAtEpochMs)
        assertEquals(mapOf(hashA to got), reloaded.allEntries())
        assertEquals(setOf(hashA), reloaded.savedHashes())

        // 默认时间戳必须为当前 epoch ms (> 0)
        reloaded.put(hashB, "content://media/external/images/media/20", 8192L)
        val reloadedAgain = SavedToGalleryStore(dir)
        val gotB = reloadedAgain.entry(hashB)
        assertNotNull(gotB)
        assertTrue(gotB!!.savedAtEpochMs > 0L)
        assertEquals(setOf(hashA, hashB), reloadedAgain.allEntries().keys)

        assertTrue(reloadedAgain.remove(upperHash))
        assertNull(SavedToGalleryStore(dir).entry(hashA))

        reloadedAgain.put(hashA, "content://1", 10L)
        reloadedAgain.put(hashB, "content://2", 20L)
        assertEquals(2, reloadedAgain.remove(listOf(upperHash, hashB)))
        assertTrue(SavedToGalleryStore(dir).allEntries().isEmpty())

        reloadedAgain.put(hashA, "content://1", 10L)
        reloadedAgain.clear()
        assertFalse(File(dir, SavedToGalleryStore.FILE_NAME).exists())
    }

    @Test
    fun verifySavedGalleryUriRejectsTrashedPendingResizedAndUnreadableRows() {
        val context = mockk<Context>()
        val resolver = mockk<ContentResolver>()
        every { context.contentResolver } returns resolver
        val uri = mockk<Uri>(relaxed = true)
        val uriStr = "content://media/external/images/media/55"

        fun rowCursor(
            size: Long,
            pending: Int,
            trashed: Int,
            dateModified: Long = 1_700_000_000L,
            generationModified: Long = 7L,
        ): Cursor = mockk(relaxed = true) {
            every { columnCount } returns 5
            every { moveToFirst() } returns true
            every { getLong(0) } returns size
            every { getInt(1) } returns pending
            every { getInt(2) } returns trashed
            every { getLong(3) } returns dateModified
            every { getLong(4) } returns generationModified
        }

        // 1) 正常有效的本包名 owner URI：SIZE 匹配、IS_PENDING=0、IS_TRASHED=0 且可打开
        every {
            resolver.query(
                uri,
                arrayOf(
                    MediaStore.MediaColumns.SIZE,
                    MediaStore.MediaColumns.IS_PENDING,
                    MediaStore.MediaColumns.IS_TRASHED,
                    MediaStore.MediaColumns.DATE_MODIFIED,
                    MediaStore.MediaColumns.GENERATION_MODIFIED,
                ),
                null,
                null,
                null,
            )
        } returns rowCursor(4096L, pending = 0, trashed = 0)
        assertTrue(
            verifySavedGalleryUri(
                context = context,
                uriString = uriStr,
                expectedBytes = 4096L,
                sdkInt = 30,
                parseUri = { uri },
                canOpen = { true },
            ),
        )

        // 2) Android 11+ 系统 30 天回收站（IS_TRASHED = 1）必须拒绝
        every { resolver.query(uri, any(), null, null, null) } returns rowCursor(4096L, pending = 0, trashed = 1)
        assertFalse(
            "回收站照片绝不可误判仍在系统相册",
            verifySavedGalleryUri(context, uriStr, 4096L, sdkInt = 30, parseUri = { uri }, canOpen = { true }),
        )

        // 3) IS_PENDING = 1 必须拒绝
        every { resolver.query(uri, any(), null, null, null) } returns rowCursor(4096L, pending = 1, trashed = 0)
        assertFalse(
            verifySavedGalleryUri(context, uriStr, 4096L, sdkInt = 30, parseUri = { uri }, canOpen = { true }),
        )

        // 4) 系统相册内裁剪涂改导致 SIZE 不一致必须拒绝
        every { resolver.query(uri, any(), null, null, null) } returns rowCursor(3000L, pending = 0, trashed = 0)
        assertFalse(
            "尺寸变更（涂改/裁剪）后不可张冠李戴",
            verifySavedGalleryUri(context, uriStr, 4096L, sdkInt = 30, parseUri = { uri }, canOpen = { true }),
        )

        // 5) 打开句柄失败（无权限或已删）必须拒绝
        every { resolver.query(uri, any(), null, null, null) } returns rowCursor(4096L, pending = 0, trashed = 0)
        assertFalse(
            verifySavedGalleryUri(context, uriStr, 4096L, sdkInt = 30, parseUri = { uri }, canOpen = { false }),
        )
    }

    @Test
    fun localLibrarySelfHealsDirtyRecordsBackfillsDisplayNameAndSupportsM3Unbind() = runBlocking {
        val dir = tmp.newFolder("lib-files")
        val savedStore = SavedToGalleryStore(dir)
        val reader = MemoryOriginalReader()
        var currentOrders = listOf(
            Order(
                id = 101L,
                mediaId = 77L,
                sourceVersion = "1:4096",
                bucketId = 1L,
                contentHash = hashB,
                state = OrderState.CONFIRMED,
                attempts = 0,
                pairingId = "pair",
                createdAtMs = 0L,
                updatedAtMs = 0L,
                sourceMissing = false,
            ),
        )
        reader.validUris.add("content://media/external/images/media/77")

        val localOriginals = LocalFirstOriginals(
            reader = reader,
            loadIndex = { LocalSourceIndex.of(currentOrders.asSequence()) },
        )
        val validUris = mutableSetOf("content://media/external/images/media/88")
        var displayNameMatch: SavedGalleryMatch? = null
        val releasedRefs = mutableListOf<Collection<ReleasedLocalAsset>>()

        val port = DefaultLocalLibraryPort(
            savedStore = savedStore,
            localOriginals = localOriginals,
            verifySavedUri = { uri, expectedBytes, _ -> uri in validUris && expectedBytes == 4096L },
            findSavedByDisplayName = { displayNameMatch },
            copyUriToFile = { _, dest -> dest.writeText("copied"); true },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
            markOrdersSourceMissing = { released ->
                releasedRefs += released
                currentOrders = currentOrders.map { order ->
                    if (released.any {
                            it.mediaId == order.mediaId &&
                                it.sourceVersion == order.sourceVersion &&
                                it.contentHash.equals(order.contentHash, ignoreCase = true)
                        }
                    ) {
                        order.copy(sourceMissing = true)
                    } else {
                        order
                    }
                }
            },
        )

        // 1) 跨设备照片（isMine == false）存入 SavedToGalleryStore 后立即可直读，且版本号递增
        val revBefore = port.revisions.value
        port.recordSavedToGallery(hashA, "content://media/external/images/media/88", 4096L)
        assertTrue(port.revisions.value > revBefore)
        val hitA = port.resolveValidLocalOriginal(asset(hashA))
        assertNotNull(hitA)
        assertEquals(LocalGallerySource.SAVED_GALLERY, hitA!!.source)
        assertEquals("content://media/external/images/media/88", hitA.uri)

        // 2) INV-5 自愈：用户在系统相册删除/回收站/涂改后，读时验活静默剔除脏记录并刷新 revision
        validUris.remove("content://media/external/images/media/88")
        val revBeforeHeal = port.revisions.value
        val healedHit = port.resolveValidLocalOriginal(asset(hashA))
        assertNull(healedHit)
        assertNull("脏记录必须从 SavedToGalleryStore 静默剔除", savedStore.get(hashA))
        assertTrue(port.revisions.value > revBeforeHeal)

        // 3) 兜底按 P-Pass-<hash12>. 命中后自动回填 SavedToGalleryStore
        displayNameMatch = SavedGalleryMatch("content://media/external/images/media/99", 4096L)
        val backfilled = port.resolveValidLocalOriginal(asset(hashA))
        assertNotNull(backfilled)
        assertEquals("content://media/external/images/media/99", savedStore.get(hashA)?.uri)

        // 4) M3 PR-3 批量即时失效解绑：同时清理 OrderStore、SavedToGalleryStore 与内存索引（0ms 生效）
        val hitB = port.resolveValidLocalOriginal(asset(hashB))
        assertNotNull(hitB)
        assertEquals(LocalGallerySource.BACKUP_LEDGER, hitB!!.source)

        val revBeforeUnbind = port.revisions.value
        port.unbindReleasedAssets(
            listOf(
                // 步骤 3 回填后 hashA 的实际存回记录已指向 uri 99。
                ReleasedLocalAsset(99L, "1:4096", "content://media/external/images/media/99", hashA),
                ReleasedLocalAsset(77L, "1:4096", "content://media/external/images/media/77", hashB),
            ),
        )
        assertTrue(port.revisions.value > revBeforeUnbind)
        assertEquals(1, releasedRefs.size)
        assertEquals(2, releasedRefs.single().size)
        assertNull("解绑后 SavedToGalleryStore 必须立即清掉 hashA", savedStore.get(hashA))
        assertNull("解绑后 LocalFirstOriginals 内存索引必须立即屏蔽 hashB", localOriginals.peekFind(hashB))

        displayNameMatch = null
        assertNull(port.resolveValidLocalOriginal(asset(hashA)))
        assertNull(port.resolveValidLocalOriginal(asset(hashB)))
    }

    @Test
    fun localLibraryBatchInvalidateRemovesSavedEntriesAndRefreshesIndexImmediately() = runBlocking {
        val dir = tmp.newFolder("lib-batch-invalidate")
        val savedStore = SavedToGalleryStore(dir)
        val reader = MemoryOriginalReader()
        val orders = listOf(
            Order(
                id = 201L,
                mediaId = 90L,
                sourceVersion = "1:4096",
                bucketId = 1L,
                contentHash = hashB,
                state = OrderState.CONFIRMED,
                attempts = 0,
                pairingId = "pair",
                createdAtMs = 0L,
                updatedAtMs = 0L,
                sourceMissing = false,
            ),
        )
        reader.validUris.add("content://media/external/images/media/90")
        val localOriginals = LocalFirstOriginals(
            reader = reader,
            loadIndex = { LocalSourceIndex.of(orders.asSequence()) },
        )
        val port = DefaultLocalLibraryPort(
            savedStore = savedStore,
            localOriginals = localOriginals,
            verifySavedUri = { _, _, _ -> true },
            findSavedByDisplayName = { null },
            copyUriToFile = { _, _ -> false },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
        )

        port.recordSavedToGallery(hashA, "content://media/external/images/media/80", 4096L)
        assertNotNull(port.resolveValidLocalOriginal(asset(hashB)))
        assertTrue(port.peekKnownInGallery(hashA))
        assertTrue(port.peekKnownInGallery(hashB))

        val revBefore = port.revisions.value
        port.invalidate(listOf(hashA.uppercase(), hashB))

        assertTrue(port.revisions.value > revBefore)
        assertNull(SavedToGalleryStore(dir).entry(hashA))
        assertFalse(port.peekKnownInGallery(hashA))
        assertFalse(port.peekKnownInGallery(hashB))
        assertFalse(hashA in port.knownLocalHashesSnapshot())
        assertFalse(hashB in port.knownLocalHashesSnapshot())
    }

    @Test
    fun verifySavedGalleryUriAndDisplayNameRejectSameLengthTamperedFilesAndCacheByVersion() {
        val context = mockk<Context>()
        val resolver = mockk<ContentResolver>()
        every { context.contentResolver } returns resolver
        val uri = mockk<Uri>(relaxed = true)
        val uriStr = "content://media/external/images/media/701"
        val cache = VerifiedGalleryHashCache()
        val originalHash = "ab".repeat(32)
        val tamperedHash = "cd".repeat(32)

        var dateMod = 100L
        var genMod = 1L
        var currentFileHash = tamperedHash
        var computeCalls = 0
        every { resolver.query(uri, any(), null, null, null) } answers {
            mockk<Cursor>(relaxed = true) {
                every { columnCount } returns 5
                every { moveToFirst() } returns true
                every { getLong(0) } returns 4096L
                every { getInt(1) } returns 0
                every { getInt(2) } returns 0
                every { getLong(3) } returns dateMod
                every { getLong(4) } returns genMod
            }
        }

        // 1) 同名同长度但内容已被外部改写：必须拒绝
        assertFalse(
            verifySavedGalleryUri(
                context = context,
                uriString = uriStr,
                expectedBytes = 4096L,
                expectedHash = originalHash,
                sdkInt = 30,
                hashCache = cache,
                parseUri = { uri },
                canOpen = { true },
                computeUriBlake3 = {
                    computeCalls++
                    currentFileHash
                },
            ),
        )
        assertEquals(1, computeCalls)

        // 2) 元数据版本未变时复用缓存（不重复全文件哈希）；版本变更后触发重算并接受匹配内容
        currentFileHash = originalHash
        assertFalse(
            "版本未变时直接复用缓存的 tamperedHash 拒绝结果",
            verifySavedGalleryUri(
                context = context,
                uriString = uriStr,
                expectedBytes = 4096L,
                expectedHash = originalHash,
                sdkInt = 30,
                hashCache = cache,
                parseUri = { uri },
                canOpen = { true },
                computeUriBlake3 = {
                    computeCalls++
                    currentFileHash
                },
            ),
        )
        assertEquals(1, computeCalls)

        genMod = 2L
        assertTrue(
            "generationModified 变化必须失效缓存并重新验哈希通过",
            verifySavedGalleryUri(
                context = context,
                uriString = uriStr,
                expectedBytes = 4096L,
                expectedHash = originalHash,
                sdkInt = 30,
                hashCache = cache,
                parseUri = { uri },
                canOpen = { true },
                computeUriBlake3 = {
                    computeCalls++
                    currentFileHash
                },
            ),
        )
        assertEquals(2, computeCalls)
        assertTrue(
            verifySavedGalleryUri(
                context = context,
                uriString = uriStr,
                expectedBytes = 4096L,
                expectedHash = originalHash,
                sdkInt = 30,
                hashCache = cache,
                parseUri = { uri },
                canOpen = { true },
                computeUriBlake3 = {
                    computeCalls++
                    currentFileHash
                },
            ),
        )
        assertEquals("版本未变二次查看必须命中缓存不再重算哈希", 2, computeCalls)

        // 3) 兜底按 P-Pass-<hash12>. 查询同样拦截同名同长度篡改文件，仅接纳内容哈希一致行
        val collectionUri = mockk<Uri>(relaxed = true)
        var rowIdx = -1
        val matchCursor = mockk<Cursor>(relaxed = true) {
            every { columnCount } returns 5
            every { moveToNext() } answers {
                rowIdx++
                rowIdx < 2
            }
            every { getLong(0) } answers { if (rowIdx == 0) 801L else 802L }
            every { getString(1) } answers { "P-Pass-${originalHash.take(12)}.jpg" }
            every { getLong(2) } returns 4096L
            every { getLong(3) } returns 200L
            every { getLong(4) } returns 5L
        }
        every { resolver.query(collectionUri, any(), any(), any(), null) } returns matchCursor
        val found = findSavedGalleryUriByDisplayName(
            context = context,
            asset = asset(originalHash, bytes = 4096L),
            sdkInt = 30,
            collectionUri = collectionUri,
            hashCache = cache,
            buildContentUri = { _, id -> "content://media/external/images/media/$id" },
            canOpen = { true },
            computeUriBlake3 = { uriArg ->
                if (uriArg.endsWith("/801")) tamperedHash else originalHash
            },
        )
        assertEquals("content://media/external/images/media/802", found?.uri)
    }

    @Test
    fun savedToGalleryStoreDiskFailurePreservesMemoryMapForRetry() {
        val blockerFile = File(tmp.root, "blocker-not-a-dir").apply { writeText("file-blocks-mkdir") }
        val store = SavedToGalleryStore(blockerFile)

        // put 落盘失败不得污染内存缓存
        var putThrew = false
        try {
            store.put(hashA, "content://media/1", 100L)
        } catch (_: Throwable) {
            putThrew = true
        }
        assertTrue(putThrew)
        assertNull("落盘失败后内存不得提前写入记录", store.entry(hashA))

        // 清除阻塞后重试同一 put 必须成功落盘
        assertTrue(blockerFile.delete())
        store.put(hashA, "content://media/1", 100L)
        assertEquals("content://media/1", SavedToGalleryStore(blockerFile).entry(hashA)?.uri)

        // remove 落盘失败（用非空同名 .tmp 目录阻塞写入与 delete()）时，内存也不得先删导致后续重试返回 false
        store.put(hashB, "content://media/2", 200L)
        val tmpBlocker = File(blockerFile, "${SavedToGalleryStore.FILE_NAME}.tmp").apply {
            mkdirs()
            File(this, "lock").writeText("x")
        }
        var removeThrew = false
        try {
            store.remove(hashA)
        } catch (_: Throwable) {
            removeThrew = true
        }
        assertTrue(removeThrew)
        assertNotNull("remove 落盘失败时内存仍必须保留 hashA，允许立即重试", store.entry(hashA))

        var batchRemoveThrew = false
        try {
            store.remove(listOf(hashA, hashB))
        } catch (_: Throwable) {
            batchRemoveThrew = true
        }
        assertTrue(batchRemoveThrew)
        assertEquals(setOf(hashA, hashB), store.allEntries().keys)

        assertTrue(tmpBlocker.deleteRecursively())
        assertTrue(store.remove(hashA))
        assertNull(SavedToGalleryStore(blockerFile).entry(hashA))
        assertEquals(1, store.remove(listOf(hashB)))
        assertTrue(SavedToGalleryStore(blockerFile).allEntries().isEmpty())
    }

    @Test
    fun unbindReleasedAssetsFailureDoesNotMaskUnboundOrdersAndRetriesCleanly() = runBlocking {
        val dir = tmp.newFolder("lib-unbind-retry")
        val savedStore = SavedToGalleryStore(dir)
        val reader = MemoryOriginalReader().apply {
            validUris.add("content://media/external/images/media/90")
        }
        var orders = listOf(
            Order(
                id = 301L,
                mediaId = 90L,
                sourceVersion = "1:4096",
                bucketId = 1L,
                contentHash = hashB,
                state = OrderState.CONFIRMED,
                attempts = 0,
                pairingId = "pair",
                createdAtMs = 0L,
                updatedAtMs = 0L,
                sourceMissing = false,
            ),
        )
        val localOriginals = LocalFirstOriginals(
            reader = reader,
            loadIndex = { LocalSourceIndex.of(orders.asSequence()) },
        )
        var orderWriteHealthy = false
        val port = DefaultLocalLibraryPort(
            savedStore = savedStore,
            localOriginals = localOriginals,
            verifySavedUri = { _, _, _ -> true },
            findSavedByDisplayName = { null },
            copyUriToFile = { _, _ -> false },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
            markOrdersSourceMissing = { released ->
                if (!orderWriteHealthy) error("backup flow runtime unavailable")
                orders = orders.map { order ->
                    if (released.any {
                            it.mediaId == order.mediaId &&
                                it.sourceVersion == order.sourceVersion &&
                                it.contentHash.equals(order.contentHash, ignoreCase = true)
                        }
                    ) {
                        order.copy(sourceMissing = true)
                    } else {
                        order
                    }
                }
            },
        )
        port.recordSavedToGallery(hashA, "content://media/external/images/media/80", 4096L)
        assertNotNull(port.resolveValidLocalOriginal(asset(hashB)))

        val released = listOf(
            ReleasedLocalAsset(90L, "1:4096", "content://media/external/images/media/90", hashB),
            ReleasedLocalAsset(80L, "1:4096", "content://media/external/images/media/80", hashA),
        )
        // 运行时不可用/写盘异常时返回 RetryRequired，保留待解绑集合且不假清本地态
        val failedRes = port.unbindReleasedAssets(released)
        assertTrue(failedRes is UnbindReleasedResult.RetryRequired)
        assertEquals(released.toSet(), port.pendingUnbindAssetsSnapshot())
        assertNotNull("解绑未完成前不得提前丢失 savedStore", savedStore.entry(hashA))

        // 恢复后重试即使不再传参也应自动补完待解绑列表
        orderWriteHealthy = true
        val retryRes = port.unbindReleasedAssets(emptyList())
        assertEquals(UnbindReleasedResult.Completed, retryRes)
        assertTrue(port.pendingUnbindAssetsSnapshot().isEmpty())
        assertNull(savedStore.entry(hashA))
        assertNull(localOriginals.peekFind(hashB))
        assertNull(port.resolveValidLocalOriginal(asset(hashB)))
    }

    @Test
    fun sameHashSurvivingCopyKeepsItsOrderIndexAndSavedRecordWhenTheOtherCopyIsReleased() = runBlocking {
        val dir = tmp.newFolder("lib-same-hash")
        val savedStore = SavedToGalleryStore(dir)
        val reader = MemoryOriginalReader().apply {
            validUris += "content://media/external/images/media/91"
            validUris += "content://media/external/images/media/92"
        }
        // A（本批释放）与 B（同 hash、仍存活且不在本批）都是 CONFIRMED。
        var orders = listOf(
            Order(
                id = 401L,
                mediaId = 91L,
                sourceVersion = "1:4096",
                bucketId = 1L,
                contentHash = hashB,
                state = OrderState.CONFIRMED,
                attempts = 0,
                pairingId = "pair",
                createdAtMs = 0L,
                updatedAtMs = 0L,
                sourceMissing = false,
            ),
            Order(
                id = 402L,
                mediaId = 92L,
                sourceVersion = "1:4096",
                bucketId = 1L,
                contentHash = hashB,
                state = OrderState.CONFIRMED,
                attempts = 0,
                pairingId = "pair",
                createdAtMs = 0L,
                updatedAtMs = 0L,
                sourceMissing = false,
            ),
        )
        val localOriginals = LocalFirstOriginals(
            reader = reader,
            loadIndex = { LocalSourceIndex.of(orders.asSequence()) },
        )
        val port = DefaultLocalLibraryPort(
            savedStore = savedStore,
            localOriginals = localOriginals,
            verifySavedUri = { _, _, _ -> true },
            findSavedByDisplayName = { null },
            copyUriToFile = { _, _ -> false },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
            markOrdersSourceMissing = { released ->
                orders = orders.map { order ->
                    if (released.any {
                            it.mediaId == order.mediaId &&
                                it.sourceVersion == order.sourceVersion &&
                                it.contentHash.equals(order.contentHash, ignoreCase = true)
                        }
                    ) {
                        order.copy(sourceMissing = true)
                    } else {
                        order
                    }
                }
            },
        )
        // B 的存回记录指向另一份仍存活副本（uri 92），不得被 A 的释放连坐删除。
        savedStore.put(hashB, "content://media/external/images/media/92", 4096L)

        port.unbindReleasedAssets(
            listOf(
                ReleasedLocalAsset(
                    mediaId = 91L,
                    sourceVersion = "1:4096",
                    mediaStoreUri = "content://media/external/images/media/91",
                    contentHash = hashB,
                ),
            ),
        )

        assertTrue("A 必须被标记 sourceMissing", orders.single { it.mediaId == 91L }.sourceMissing)
        assertFalse("B 仍存活，绝不能被同 hash 连坐", orders.single { it.mediaId == 92L }.sourceMissing)
        assertNotNull("B 的存回记录必须保留", savedStore.entry(hashB))
        assertEquals(
            "重建后的本地索引仍应指向存活的 B",
            92L,
            localOriginals.currentIndex().find(hashB)?.mediaId,
        )
    }
}
