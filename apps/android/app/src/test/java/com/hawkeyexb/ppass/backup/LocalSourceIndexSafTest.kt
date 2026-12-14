package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.Context
import android.content.res.AssetFileDescriptor
import android.database.Cursor
import android.graphics.Bitmap
import android.net.Uri
import android.os.CancellationSignal
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.util.Size
import com.hawkeyexb.ppass.backup.flow.sourceVersionOf
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetMeta
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import io.mockk.verify
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class LocalSourceIndexSafTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private lateinit var filesDir: File
    private lateinit var resolver: ContentResolver
    private lateinit var context: Context

    private fun resetFolderAccessSingleton() {
        val field = FolderAccess::class.java.getDeclaredField("instance")
        field.isAccessible = true
        field.set(FolderAccess, null)
    }

    private fun mockUri(raw: String): Uri {
        val uri = mockk<Uri>(relaxed = true)
        every { uri.toString() } returns raw
        every { Uri.parse(raw) } returns uri
        return uri
    }

    @Before
    fun setUp() {
        resetFolderAccessSingleton()
        filesDir = tmp.newFolder("app-files")
        resolver = mockk(relaxed = true)
        context = mockk(relaxed = true)
        every { context.applicationContext } returns context
        every { context.filesDir } returns filesDir
        every { context.contentResolver } returns resolver
        mockkStatic(Uri::class)
        mockkStatic(DocumentsContract::class)
    }

    @After
    fun tearDown() {
        unmockkStatic(DocumentsContract::class)
        unmockkStatic(Uri::class)
        resetFolderAccessSingleton()
    }

    private fun cursorRow(col0: Long, col1: Long): Cursor {
        val c = mockk<Cursor>(relaxed = true)
        every { c.moveToFirst() } returns true
        every { c.getLong(0) } returns col0
        every { c.getLong(1) } returns col1
        return c
    }

    private fun childrenCursor(entries: List<Pair<String, String>>): Cursor {
        val c = mockk<Cursor>(relaxed = true)
        var idx = -1
        every { c.moveToNext() } answers {
            idx++
            idx < entries.size
        }
        every { c.getString(0) } answers { entries[idx].first }
        every { c.getString(1) } answers { entries[idx].second }
        return c
    }

    @Test
    fun resolveLocalMediaUriResolvesSafFolderTreeDocumentUriAndHandlesMediaStoreAndMissing() = runBlocking {
        // 非目录 ID 走 MediaStore URI，不碰 SAF 注册表。
        assertEquals(
            "content://media/external/video/media/42",
            resolveLocalMediaUri(context, "video/mp4", 42L),
        )

        val treeRaw = "content://com.android.externalstorage.documents/tree/primary%3ABlackmagic"
        val rootDocId = "primary:Blackmagic"
        val subDocId = "primary:Blackmagic/Clips"
        val fileDocId = "primary:Blackmagic/Clips/take1.mov"
        val fileDocRaw = "content://com.android.externalstorage.documents/tree/primary%3ABlackmagic/document/primary%3ABlackmagic%2FClips%2Ftake1.mov"

        val treeUri = mockUri(treeRaw)
        val rootDocUri = mockUri("$treeRaw/document/root")
        val subDocUri = mockUri("$treeRaw/document/clips")
        val fileDocUri = mockUri(fileDocRaw)
        val rootChildrenUri = mockUri("$treeRaw/children/root")
        val subChildrenUri = mockUri("$treeRaw/children/clips")

        every { DocumentsContract.getTreeDocumentId(treeUri) } returns rootDocId
        every { DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocId) } returns rootDocUri
        every { DocumentsContract.buildDocumentUriUsingTree(treeUri, subDocId) } returns subDocUri
        every { DocumentsContract.buildDocumentUriUsingTree(treeUri, fileDocId) } returns fileDocUri
        every { DocumentsContract.getDocumentId(rootDocUri) } returns rootDocId
        every { DocumentsContract.getDocumentId(subDocUri) } returns subDocId
        every { DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, rootDocId) } returns rootChildrenUri
        every { DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, subDocId) } returns subChildrenUri

        every { resolver.query(rootChildrenUri, any(), any(), any(), any()) } answers {
            childrenCursor(listOf(subDocId to "Clips"))
        }
        every { resolver.query(subChildrenUri, any(), any(), any(), any()) } answers {
            childrenCursor(listOf(fileDocId to "take1.mov"))
        }

        val registry = FolderAccess.registry(context)
        val sourceId = registry.addFolder(treeRaw, "Blackmagic")
        val opaqueId = registry.opaqueId(sourceId, "Clips/take1.mov")
        val mediaId = registry.mediaIdOf(sourceId, opaqueId)!!

        assertEquals(fileDocRaw, resolveLocalMediaUri(context, "video/quicktime", mediaId))

        // 反证：未知 mediaId 或子目录文件缺失时返回 null。
        assertNull(resolveLocalMediaUri(context, "video/quicktime", FOLDER_ID_FLAG or 9999L))
        every { resolver.query(subChildrenUri, any(), any(), any(), any()) } answers {
            childrenCursor(emptyList())
        }
        assertNull(resolveLocalMediaUri(context, "video/quicktime", mediaId))
    }

    @Test
    fun androidOriginalReaderVerifiesDocumentsContractAndMediaStoreVersionsForPlayableUri() = runBlocking {
        val safRaw = "content://com.android.externalstorage.documents/tree/primary%3ABlackmagic/document/take1.mov"
        val safUri = mockUri(safRaw)
        val mediaRaw = "content://media/external/video/media/42"
        val mediaUri = mockUri(mediaRaw)

        every { DocumentsContract.isDocumentUri(context, safUri) } returns true
        every { DocumentsContract.isDocumentUri(context, mediaUri) } returns false

        val expectedVersion = sourceVersionOf(1_700_000_123L, 8_192L)
        // SAF COLUMN_LAST_MODIFIED 是毫秒，AndroidOriginalReader 会除以 1000L 对齐秒级口径。
        every {
            resolver.query(
                safUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_SIZE,
                ),
                null,
                null,
                null,
            )
        } returns cursorRow(1_700_000_123_456L, 8_192L)
        every {
            resolver.query(
                mediaUri,
                arrayOf(MediaStore.MediaColumns.DATE_MODIFIED, MediaStore.MediaColumns.SIZE),
                null,
                null,
                null,
            )
        } returns cursorRow(1_700_000_123L, 8_192L)

        val afd = mockk<AssetFileDescriptor>(relaxed = true)
        every { resolver.openAssetFileDescriptor(safUri, "r") } returns afd
        every { resolver.openAssetFileDescriptor(mediaUri, "r") } returns afd

        val reader = AndroidOriginalReader(context)
        assertEquals(safRaw, reader.playableUri(safRaw, expectedVersion))
        assertEquals(mediaRaw, reader.playableUri(mediaRaw, expectedVersion))

        // 反证 1：SAF 文档修改时间或大小变化 → 版本比对失败，返回 null 且不打开文件描述符。
        every {
            resolver.query(
                safUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_SIZE,
                ),
                null,
                null,
                null,
            )
        } returns cursorRow(1_700_000_999_000L, 8_192L)
        assertNull(reader.playableUri(safRaw, expectedVersion))
        verify(exactly = 1) { resolver.openAssetFileDescriptor(safUri, "r") }

        // 反证 2：MediaStore 大小变化 → 返回 null。
        every {
            resolver.query(
                mediaUri,
                arrayOf(MediaStore.MediaColumns.DATE_MODIFIED, MediaStore.MediaColumns.SIZE),
                null,
                null,
                null,
            )
        } returns cursorRow(1_700_000_123L, 4_096L)
        assertNull(reader.playableUri(mediaRaw, expectedVersion))
        verify(exactly = 1) { resolver.openAssetFileDescriptor(mediaUri, "r") }
    }

    @Test
    fun localFirstLoaderUsesProductionSafResolutionAndVersionCheckEndToEnd() = runBlocking {
        val treeRaw = "content://com.android.externalstorage.documents/tree/primary%3ACam"
        val rootDocId = "primary:Cam"
        val fileDocId = "primary:Cam/clip.mov"
        val fileDocRaw = "$treeRaw/document/clip.mov"
        val treeUri = mockUri(treeRaw)
        val rootDocUri = mockUri("$treeRaw/document/root")
        val fileDocUri = mockUri(fileDocRaw)
        val rootChildrenUri = mockUri("$treeRaw/children/root")

        every { DocumentsContract.getTreeDocumentId(treeUri) } returns rootDocId
        every { DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocId) } returns rootDocUri
        every { DocumentsContract.buildDocumentUriUsingTree(treeUri, fileDocId) } returns fileDocUri
        every { DocumentsContract.getDocumentId(rootDocUri) } returns rootDocId
        every { DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, rootDocId) } returns rootChildrenUri
        every { resolver.query(rootChildrenUri, any(), any(), any(), any()) } answers {
            childrenCursor(listOf(fileDocId to "clip.mov"))
        }

        every { DocumentsContract.isDocumentUri(context, fileDocUri) } returns true
        every {
            resolver.query(
                fileDocUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_SIZE,
                ),
                null,
                null,
                null,
            )
        } returns cursorRow(1_700_000_500_000L, 12_345L)
        every { resolver.openAssetFileDescriptor(fileDocUri, "r") } returns mockk(relaxed = true)

        val registry = FolderAccess.registry(context)
        val sourceId = registry.addFolder(treeRaw, "Cam")
        val opaqueId = registry.opaqueId(sourceId, "clip.mov")
        val mediaId = registry.mediaIdOf(sourceId, opaqueId)!!

        val index = LocalSourceIndex.of(
            sequenceOf(
                Order(
                    id = 1L,
                    mediaId = mediaId,
                    sourceVersion = sourceVersionOf(1_700_000_500L, 12_345L),
                    bucketId = registry.bucketIdOf(sourceId)!!,
                    contentHash = "safHash",
                    state = OrderState.CONFIRMED,
                    attempts = 0,
                    pairingId = "p",
                    createdAtMs = 0,
                    updatedAtMs = 0,
                    sourceMissing = false,
                ),
            ),
        )

        var remoteDownloads = 0
        val loader = LocalFirstLoader(
            local = LocalFirstOriginals(
                reader = AndroidOriginalReader(context),
                loadIndex = { index },
                resolveUri = { mediaType, id -> resolveLocalMediaUri(context, mediaType, id) },
            ),
            remoteThumb = { _, _ -> null },
            remoteDownload = { _, _ -> remoteDownloads++ },
        )

        val asset = AssetMeta(hash = "safHash", mediaType = "video/quicktime", bytes = 12_345L)
        assertEquals(fileDocRaw, loader.localVideoUri(asset, isMine = true))
        assertEquals(0, remoteDownloads)

        // 反证：文档修改后版本不匹配，localVideoUri 必须拒绝直读返回 null。
        every {
            resolver.query(
                fileDocUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_SIZE,
                ),
                null,
                null,
                null,
            )
        } returns cursorRow(1_700_000_999_000L, 12_345L)
        assertNull(loader.localVideoUri(asset, isMine = true))
    }

    @Test
    fun androidOriginalReaderSplitsSystemThumbnailAt512PxAndPropagatesCancellation() = runBlocking {
        val videoRaw = "content://media/external/video/media/99"
        val videoUri = mockUri(videoRaw)
        val safRaw = "content://com.android.externalstorage.documents/tree/primary%3ACam/document/pic.jpg"
        val safUri = mockUri(safRaw)
        val sysBmp = mockk<Bitmap>(relaxed = true)
        val decodedBmp = mockk<Bitmap>(relaxed = true)

        assertTrue(shouldUseSystemThumbnail(sdkInt = 29, maxPx = 256, isDocumentUri = false))
        assertTrue(shouldUseSystemThumbnail(sdkInt = 34, maxPx = SYSTEM_THUMBNAIL_MAX_PX, isDocumentUri = false))
        assertFalse("超过 512px（如 1440 大图）严禁走系统缩略图", shouldUseSystemThumbnail(sdkInt = 34, maxPx = 1440, isDocumentUri = false))
        assertFalse("SAF 文档 URI 不走 MediaProvider loadThumbnail", shouldUseSystemThumbnail(sdkInt = 34, maxPx = 256, isDocumentUri = true))
        assertFalse("API < 29 无 loadThumbnail", shouldUseSystemThumbnail(sdkInt = 28, maxPx = 256, isDocumentUri = false))

        // 1) maxPx = 256 (<= 512) + API 34 + MediaStore URI → 走系统缩略图且不触发 decodeDownscaled（支持视频）
        var sysCalls = 0
        var decodeCalls = 0
        val reader256 = AndroidOriginalReader(
            context = context,
            sdkInt = 34,
            isDocumentUri = { it == safUri },
            systemThumbnailLoader = { target, _, _ ->
                sysCalls++
                if (target == videoUri) sysBmp else null
            },
            downscaledDecoder = { _, _ ->
                decodeCalls++
                decodedBmp
            },
        )
        assertEquals(sysBmp, reader256.thumbUnchecked(videoRaw, 256))
        assertEquals(1, sysCalls)
        assertEquals("系统缩略图命中后不得打开原文件流", 0, decodeCalls)

        // 2) maxPx = 1440 (> 512) → 绝不调系统缩略图，直走 decodeDownscaled 保清晰度
        assertEquals(decodedBmp, reader256.thumbUnchecked(videoRaw, 1440))
        assertEquals("1440px 大图绝不可调 loadThumbnail", 1, sysCalls)
        assertEquals(1, decodeCalls)

        // 3) SAF 文档 URI → 跳过系统缩略图，直走 decodeDownscaled
        assertEquals(decodedBmp, reader256.thumbUnchecked(safRaw, 256))
        assertEquals(1, sysCalls)
        assertEquals(2, decodeCalls)

        // 4) API 28 → 跳过系统缩略图，直走 decodeDownscaled
        var sysCalls28 = 0
        var decodeCalls28 = 0
        val reader28 = AndroidOriginalReader(
            context = context,
            sdkInt = 28,
            isDocumentUri = { false },
            systemThumbnailLoader = { _, _, _ ->
                sysCalls28++
                sysBmp
            },
            downscaledDecoder = { _, _ ->
                decodeCalls28++
                decodedBmp
            },
        )
        assertEquals(decodedBmp, reader28.thumbUnchecked(videoRaw, 256))
        assertEquals(0, sysCalls28)
        assertEquals(1, decodeCalls28)

        // 5) 系统缩略图抛错或返回 null → 正常回退 decodeDownscaled
        var fallbackDecodeCalls = 0
        val fallbackReader = AndroidOriginalReader(
            context = context,
            sdkInt = 34,
            isDocumentUri = { false },
            systemThumbnailLoader = { _, _, _ -> error("provider busy") },
            downscaledDecoder = { _, _ ->
                fallbackDecodeCalls++
                decodedBmp
            },
        )
        assertEquals(decodedBmp, fallbackReader.thumbUnchecked(videoRaw, 256))
        assertEquals(1, fallbackDecodeCalls)

        // 6) 协程取消 → 立即透传给 CancellationSignal.cancel() 且绝不回退到 decodeDownscaled
        val entered = CountDownLatch(1)
        val signalCancelled = CountDownLatch(1)
        val decodedAfterCancel = AtomicBoolean(false)
        val mockSignal = mockk<CancellationSignal>(relaxed = true)
        every { mockSignal.cancel() } answers { signalCancelled.countDown() }
        val cancelReader = AndroidOriginalReader(
            context = context,
            sdkInt = 34,
            isDocumentUri = { false },
            cancellationSignalFactory = { mockSignal },
            systemThumbnailLoader = { _, _, _ ->
                entered.countDown()
                signalCancelled.await(2, TimeUnit.SECONDS)
                null
            },
            downscaledDecoder = { _, _ ->
                decodedAfterCancel.set(true)
                decodedBmp
            },
        )
        val job = async(Dispatchers.Default) { cancelReader.thumbUnchecked(videoRaw, 256) }
        assertTrue(entered.await(2, TimeUnit.SECONDS))
        job.cancelAndJoin()
        assertTrue("协程取消必须透传给 CancellationSignal.cancel()", signalCancelled.await(2, TimeUnit.SECONDS))
        verify(exactly = 1) { mockSignal.cancel() }
        assertFalse("取消后不得继续回退 decodeDownscaled", decodedAfterCancel.get())
    }
}
