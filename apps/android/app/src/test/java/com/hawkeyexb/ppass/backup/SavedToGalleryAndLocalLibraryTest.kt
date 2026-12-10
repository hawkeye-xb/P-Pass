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

        fun rowCursor(size: Long, pending: Int, trashed: Int): Cursor = mockk(relaxed = true) {
            every { moveToFirst() } returns true
            every { getLong(0) } returns size
            every { getInt(1) } returns pending
            every { getInt(2) } returns trashed
        }

        // 1) 正常有效的本包名 owner URI：SIZE 匹配、IS_PENDING=0、IS_TRASHED=0 且可打开
        every {
            resolver.query(
                uri,
                arrayOf(
                    MediaStore.MediaColumns.SIZE,
                    MediaStore.MediaColumns.IS_PENDING,
                    MediaStore.MediaColumns.IS_TRASHED,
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
        val markedMissingHashes = mutableListOf<Set<String>>()

        val port = DefaultLocalLibraryPort(
            savedStore = savedStore,
            localOriginals = localOriginals,
            verifySavedUri = { uri, expectedBytes -> uri in validUris && expectedBytes == 4096L },
            findSavedByDisplayName = { displayNameMatch },
            copyUriToFile = { _, dest -> dest.writeText("copied"); true },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
            markOrdersSourceMissing = { hashes ->
                markedMissingHashes += hashes
                currentOrders = currentOrders.map {
                    if (it.contentHash in hashes) it.copy(sourceMissing = true) else it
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
        port.unbindReleasedAssets(listOf(hashA, hashB))
        assertTrue(port.revisions.value > revBeforeUnbind)
        assertTrue(markedMissingHashes.any { hashA in it && hashB in it })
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
            verifySavedUri = { _, _ -> true },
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
}
