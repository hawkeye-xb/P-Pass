// 本机已备份照片优先读取本地源契约：缩略图/大图/保存/分享命中本机（零远端调用）、异常回退远端，
// content:// 与 mediaId 绝不上行（MediaStore 由 FakeReader 替换）。
package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.backup.LOCAL_INDEX_EMPTY_RETRY_MS
import com.hawkeyexb.ppass.backup.LOCAL_INDEX_REFRESH_MS
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalOriginal
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.backup.localIndexReloadDue
import com.hawkeyexb.ppass.backup.sampleSizeFor
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.ThumbSize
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

class LocalSourceFirstTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val version = "1700000000:4096"
    private val imageUri = "content://media/external/images/media/42"
    private val videoUri = "content://media/external/video/media/42"

    private fun order(
        mediaId: Long,
        hash: String?,
        state: OrderState = OrderState.CONFIRMED,
        sourceMissing: Boolean = false,
        sourceVersion: String = version,
    ) = Order(
        id = mediaId,
        mediaId = mediaId,
        sourceVersion = sourceVersion,
        bucketId = 7,
        contentHash = hash,
        state = state,
        attempts = 0,
        pairingId = "pairing",
        createdAtMs = 0,
        updatedAtMs = 0,
        sourceMissing = sourceMissing,
    )

    private fun photo(hash: String = "hashA", mediaType: String = "photo") =
        AssetMeta(hash = hash, mediaType = mediaType, bytes = 4096)

    /** 记录调用的假本机读取器：可以模拟「读不了 / 核对不上」。 */
    private class FakeReader : OriginalReader<String> {
        val thumbed = mutableListOf<Pair<String, Int>>()
        val versions = mutableListOf<String>()
        val copied = mutableListOf<String>()
        val playableChecked = mutableListOf<String>()
        var thumbAvailable = true
        var copyAvailable = true
        var playableAvailable = true

        override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): String? {
            thumbed += uri to maxPx
            versions += sourceVersion
            return if (thumbAvailable) "local-$maxPx" else null
        }

        override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean {
            copied += uri
            versions += sourceVersion
            if (!copyAvailable) return false
            dest.writeText("local")
            return true
        }

        override suspend fun playableUri(uri: String, sourceVersion: String): String? {
            playableChecked += uri
            versions += sourceVersion
            return if (playableAvailable) uri else null
        }
    }

    /** 远端桩：只记录「上行拿到了什么」。 */
    private class Remote {
        var thumbCalls = 0
        var downloadCalls = 0
        val args = mutableListOf<String>()

        val thumb: suspend (String, ThumbSize) -> String? = { hash, _ ->
            thumbCalls++
            args += hash
            "remote"
        }
        val download: suspend (String, File) -> Unit = { hash, dest ->
            downloadCalls++
            args += hash
            dest.writeText("remote")
        }
    }

    private fun loader(
        index: LocalSourceIndex,
        reader: FakeReader = FakeReader(),
        remote: Remote = Remote(),
        clock: () -> Long = { 0L },
    ) = LocalFirstLoader(
        local = LocalFirstOriginals(reader, loadIndex = { index }, clock = clock),
        remoteThumb = remote.thumb,
        remoteDownload = remote.download,
    )

    private fun hitIndex(): LocalSourceIndex = LocalSourceIndex.of(sequenceOf(order(42, "hashA")))

    // ── ① 本机命中：四条路都读本机，远端一次都不调 ──

    @Test
    fun localHitFeedsAllFourPathsWithoutTouchingRemote() = runBlocking {
        val reader = FakeReader()
        val remote = Remote()
        val media = loader(hitIndex(), reader, remote)
        val asset = photo()

        assertEquals("local-256", media.thumb(asset, ThumbSize.S256, isMine = true)) // 网格缩略图
        assertEquals("local-1024", media.thumb(asset, ThumbSize.S1024, isMine = true)) // 大图

        val saved = File(tmp.root, "asset-hashA")
        media.fetchOriginal(asset, isMine = true, dest = saved) // 保存
        assertEquals("local", saved.readText())

        val shared = File(tmp.root, "asset-hashA-share")
        media.fetchOriginal(asset, isMine = true, dest = shared) // 分享
        assertEquals("local", shared.readText())

        assertEquals("远端缩略图一次都不该调", 0, remote.thumbCalls)
        assertEquals("远端下载一次都不该调", 0, remote.downloadCalls)

        assertEquals(listOf(imageUri, imageUri), reader.thumbed.map { it.first })
        assertEquals(listOf(256, 1024), reader.thumbed.map { it.second })
        assertEquals(listOf(imageUri, imageUri), reader.copied)
        assertTrue("尺寸与修改时间按账本口径核对", reader.versions.all { it == version })
    }

    @Test
    fun videoAssetUsesVideoCollection() = runBlocking {
        val reader = FakeReader()
        val media = loader(hitIndex(), reader, Remote())

        media.thumb(photo(mediaType = "video/mp4"), ThumbSize.S256, isMine = true)

        assertEquals(listOf(videoUri), reader.thumbed.map { it.first })
    }

    @Test
    fun localVideoResolvesDirectUriForMediaStoreAndSafFolderWithoutRemote() = runBlocking {
        val safMediaId = FOLDER_ID_FLAG or 7L
        val safUri = "content://com.android.externalstorage.documents/tree/primary%3ABlackmagic/document/primary%3ABlackmagic%2Fclip.mov"
        val reader = FakeReader()
        val remote = Remote()
        val index = LocalSourceIndex.of(
            sequenceOf(
                order(42, "vidMedia"),
                order(safMediaId, "vidSaf"),
            ),
        )
        val media = LocalFirstLoader(
            local = LocalFirstOriginals(
                reader = reader,
                loadIndex = { index },
                resolveUri = { mediaType, mediaId ->
                    if (mediaId == safMediaId) safUri else com.hawkeyexb.ppass.backup.localMediaUri(mediaType, mediaId)
                },
            ),
            remoteThumb = remote.thumb,
            remoteDownload = remote.download,
        )

        val mediaStoreVideo = photo(hash = "vidMedia", mediaType = "video/mp4")
        val safVideo = photo(hash = "vidSaf", mediaType = "video/quicktime")

        assertEquals(videoUri, media.localVideoUri(mediaStoreVideo, isMine = true))
        assertEquals(safUri, media.localVideoUri(safVideo, isMine = true))

        val dest = File(tmp.root, "saf-copy.mov")
        media.fetchOriginal(safVideo, isMine = true, dest = dest)
        assertEquals("local", dest.readText())
        assertEquals("本机视频（MediaStore + SAF）直读与导出均不走远端下载", 0, remote.downloadCalls)

        // 移除 isMine 硬门控：即使 isMine = false，命中 L1 本机源同样直读，仅版本校验失败退回 null。
        assertEquals(safUri, media.localVideoUri(safVideo, isMine = false))
        reader.playableAvailable = false
        assertNull(media.localVideoUri(mediaStoreVideo, isMine = true))
    }

    // ── ② 取不到就走老路：缺失或版本不符才回退远端，不展示成别的照片 ──

    @Test
    fun savedOrBackedUpAssetReadsLocallyEvenWhenIsMineIsFalse() = runBlocking {
        val reader = FakeReader()
        val remote = Remote()
        val media = loader(hitIndex(), reader, remote)
        val asset = photo()

        assertEquals("local-256", media.thumb(asset, ThumbSize.S256, isMine = false))
        val dest = File(tmp.root, "asset-hashA")
        media.fetchOriginal(asset, isMine = false, dest = dest)

        assertEquals(0, remote.thumbCalls)
        assertEquals(0, remote.downloadCalls)
        assertEquals("local", dest.readText())
        assertEquals(listOf(imageUri), reader.thumbed.map { it.first })
        assertEquals(listOf(imageUri), reader.copied)
    }

    @Test
    fun invalidateAndMarkSourceMissingTakeEffectImmediatelyWithoutWaiting60Seconds() = runBlocking {
        var now = 1_000L
        var currentIndex = hitIndex()
        var loads = 0
        val originals = LocalFirstOriginals(
            reader = FakeReader(),
            loadIndex = { loads++; currentIndex },
            clock = { now },
        )
        val asset = photo()
        assertEquals("local-256", originals.thumb(asset, 256))
        assertEquals(1, loads)

        // 即使未过 60 秒窗口，调用 markSourceMissing 后立即屏蔽缺失条目（0ms 生效）
        originals.markSourceMissing(listOf(asset.hash))
        assertNull("markSourceMissing 后立即不命中旧条目", originals.peekFind(asset.hash))

        // 重新刷新账本后，invalidate 绕过 60 秒盲区立即触发重读
        currentIndex = LocalSourceIndex.of(sequenceOf(order(99, "hashB")))
        originals.invalidate()
        assertEquals("local-256", originals.thumb(photo(hash = "hashB"), 256))
        assertEquals(2, loads)
    }

    @Test
    fun hashMissingFromLedgerFallsBackToRemote() = runBlocking {
        val remote = Remote()
        val media = loader(LocalSourceIndex.of(sequenceOf(order(42, "other"))), FakeReader(), remote)

        assertEquals("remote", media.thumb(photo(), ThumbSize.S1024, isMine = true))
        assertEquals(1, remote.thumbCalls)
    }

    @Test
    fun sourceMissingRowFallsBackToRemote() = runBlocking {
        val remote = Remote()
        val reader = FakeReader()
        val index = LocalSourceIndex.of(sequenceOf(order(42, "hashA", sourceMissing = true)))
        val media = loader(index, reader, remote)

        assertEquals("remote", media.thumb(photo(), ThumbSize.S256, isMine = true))
        assertEquals(1, remote.thumbCalls)
        assertTrue(reader.thumbed.isEmpty())
    }

    @Test
    fun unconfirmedRowFallsBackToRemote() = runBlocking {
        val remote = Remote()
        val index = LocalSourceIndex.of(
            sequenceOf(
                order(42, "hashA", state = OrderState.FAILED),
                order(43, "hashA", state = OrderState.TRANSFERRING),
                order(44, "hashA", state = OrderState.SKIPPED_SOURCE_MISSING),
            ),
        )
        val media = loader(index, FakeReader(), remote)

        assertEquals("remote", media.thumb(photo(), ThumbSize.S256, isMine = true))
        assertEquals(1, remote.thumbCalls)
    }

    @Test
    fun versionMismatchOrUnreadableUriFallsBackToRemote() = runBlocking {
        val reader = FakeReader().apply {
            thumbAvailable = false // 打开后核对不上（或权限没了、行没了）
            copyAvailable = false
        }
        val remote = Remote()
        val media = loader(hitIndex(), reader, remote)
        val asset = photo()

        assertEquals("remote", media.thumb(asset, ThumbSize.S1024, isMine = true))
        val dest = File(tmp.root, "asset-hashA")
        media.fetchOriginal(asset, isMine = true, dest = dest)

        assertEquals(1, remote.thumbCalls)
        assertEquals(1, remote.downloadCalls)
        assertEquals("回退远端后拿到的是远端那份", "remote", dest.readText())
    }

    // ── ③ 安全：content:// 与 mediaId 不出本机这一层 ──

    @Test
    fun localAddressAndMediaIdNeverReachAnyUplink() = runBlocking {
        val remote = Remote()
        val media = loader(hitIndex(), FakeReader(), remote)
        val asset = photo()

        media.thumb(asset, ThumbSize.S256, isMine = true)
        media.thumb(asset, ThumbSize.S1024, isMine = false)
        media.fetchOriginal(asset, isMine = true, dest = File(tmp.root, "a"))
        media.fetchOriginal(asset, isMine = false, dest = File(tmp.root, "b"))

        assertTrue("上行只拿内容指纹", remote.args.all { it == asset.hash })
        assertFalse(remote.args.any { it.contains("content://") })
        assertFalse(remote.args.any { it.contains("media") })
        assertFalse(remote.args.any { it == "42" || it == "4242" })
    }

    @Test
    fun newFileHasNoUplinkOfItsOwn() {
        val source = File("src/main/java/com/hawkeyexb/ppass/backup/LocalSourceIndex.kt").readText()
        for (banned in listOf("DaemonClient", "ProtoJson", "Methods.", "downloadAsset", "subscribeTimeline")) {
            assertFalse("LocalSourceIndex.kt 不应出现 $banned", source.contains(banned))
        }
    }

    // ── 索引与重读节奏 ──

    @Test
    fun indexKeepsOnlyUsableCurrentRows() {
        val index = LocalSourceIndex.of(
            sequenceOf(
                order(1, "good"),
                order(2, null), // 没导入过，没有指纹
                order(3, "   "), // 空白指纹
                order(4, "failed", state = OrderState.FAILED),
                order(5, "gone", sourceMissing = true),
                order(6, "pending", state = OrderState.PENDING),
            ),
        )

        assertNotNull(index.find("good"))
        assertNull(index.find("failed"))
        assertNull(index.find("gone"))
        assertNull(index.find("pending"))
    }

    @Test
    fun duplicateHashPicksLargestMediaId() {
        val index = LocalSourceIndex.of(
            sequenceOf(
                order(9, "dup", sourceVersion = "1:1"),
                order(5, "dup", sourceVersion = "2:2"),
                order(7, "dup", sourceVersion = "3:3"),
            ),
        )
        assertEquals(LocalOriginal(9, "1:1"), index.find("dup"))
    }

    @Test
    fun indexIsReadOnceInsideTheRefreshWindow() = runBlocking {
        var loads = 0
        val originals = LocalFirstOriginals(
            FakeReader(),
            loadIndex = { loads++; hitIndex() },
            clock = { 1_000L },
        )

        originals.thumb(photo(), 256)
        originals.thumb(photo(), 1024)
        assertEquals("同一窗口内只读一次账本", 1, loads)
    }

    @Test
    fun emptyIndexIsRetriedAndFullIndexRefreshedOnSchedule() {
        assertTrue(localIndexReloadDue(0, loadedAtMs = null, hasEntries = false))
        assertFalse(
            "空索引 5 秒内不重读",
            localIndexReloadDue(LOCAL_INDEX_EMPTY_RETRY_MS - 1, loadedAtMs = 0, hasEntries = false),
        )
        assertTrue(
            "空索引 5 秒后重读（账本运行时可能刚起来）",
            localIndexReloadDue(LOCAL_INDEX_EMPTY_RETRY_MS, loadedAtMs = 0, hasEntries = false),
        )
        assertFalse(
            "有内容的索引 60 秒内不重读",
            localIndexReloadDue(LOCAL_INDEX_REFRESH_MS - 1, loadedAtMs = 0, hasEntries = true),
        )
        assertTrue(
            "有内容的索引 60 秒后重读",
            localIndexReloadDue(LOCAL_INDEX_REFRESH_MS, loadedAtMs = 0, hasEntries = true),
        )
    }

    // ── 解码采样（大图 / 网格都用同一份原图，不能被整张吃内存） ──

    @Test
    fun sampleSizeCapsTheLongEdge() {
        assertEquals(1, sampleSizeFor(100, 80, 1024))
        assertEquals(4, sampleSizeFor(4000, 3000, 1024))
        assertEquals(16, sampleSizeFor(4000, 3000, 256))
        assertEquals("竖图按长边算", 4, sampleSizeFor(3000, 4000, 1024))
        assertEquals("异常尺寸不采样", 1, sampleSizeFor(0, 0, 1024))
    }
}
