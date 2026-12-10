package com.hawkeyexb.ppass.ui

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.FileDataSource
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import com.hawkeyexb.ppass.cache.originalBucketPrefix
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.MotionClip
import com.hawkeyexb.ppass.transport.RangeSliceSpec
import com.hawkeyexb.ppass.transport.VideoRangeReader
import io.mockk.mockk
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class LivePhotoMotionTest {

    @get:Rule
    val tmp = TemporaryFolder()

    @Before fun quietLog() { PLog.sink = PLog.Sink { _, _, _ -> } }
    @After fun resetLog() { PLog.resetSink() }

    private fun fakeReader(totalSize: Long): Pair<VideoRangeReader, () -> Boolean> {
        var closed = false
        val reader = object : VideoRangeReader {
            override val totalSize: Long = totalSize
            override fun readRange(offset: Long, length: Int): ByteArray = ByteArray(0)
            override fun cancel() = Unit
            override fun close() {
                closed = true
            }
        }
        return reader to { closed }
    }

    @Test
    fun gridLiveBadgeShowsOnlyForNonVideoAssetsWithValidMotionClip() {
        val photo = AssetMeta(hash = "p1".repeat(32), mediaType = "photo")
        val video = AssetMeta(hash = "v1".repeat(32), mediaType = "video", durationMs = 2_000L)
        val motionClip = MotionClipRef(
            blobHash = "p1".repeat(32),
            offset = 4_096L,
            length = 512_000L,
            kind = "motion_photo",
        )
        val liveClip = MotionClipRef(
            blobHash = "m1".repeat(32),
            offset = 0L,
            length = 1_200_000L,
            kind = "live_photo",
        )

        // motionClip == null 时绝不显示角标
        assertFalse(shouldShowLiveBadge(photo, null))
        assertNull(resolveMotionClip(photo, rawMotionClip = null))

        // 视频条目即使携带 motionClip 也不显示 LIVE 角标
        assertFalse(shouldShowLiveBadge(video, motionClip))
        assertNull(resolveMotionClip(video, rawMotionClip = motionClip))

        // 非法参数（空 hash / 负 offset / 非正 length / 空 kind）一律归一为 null，不显示假 LIVE
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(blobHash = "  ")))
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(offset = -1L)))
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(length = 0L)))
        assertFalse(shouldShowLiveBadge(photo, motionClip.copy(kind = "")))

        // Android motion_photo (offset > 0) 与 iPhone live_photo (offset == 0) 均显示角标并构造正确区间
        assertTrue(shouldShowLiveBadge(photo, motionClip))
        assertEquals(4_096L to 516_096L, motionClipSliceSpec(motionClip).let { it.offset to it.endExclusive })

        assertTrue(shouldShowLiveBadge(photo, liveClip))
        assertEquals(0L to 1_200_000L, motionClipSliceSpec(liveClip).let { it.offset to it.endExclusive })
    }

    @Test
    fun motionClipSourceResolvesMotionPhotoOffsetAndLivePhotoZeroOffsetAndRejectsTruncatedBlobs() = runBlocking {
        val photo = AssetMeta(hash = "a1".repeat(32), mediaType = "photo")
        val motionClip = MotionClipRef(
            blobHash = photo.hash,
            offset = 2_000_000L,
            length = 800_000L,
            kind = "motion_photo",
        )
        val liveClip = MotionClipRef(
            blobHash = "b2".repeat(32),
            offset = 0L,
            length = 1_500_000L,
            kind = "live_photo",
        )

        // 1) Android motion_photo (offset > 0) 优先直读本机匹配原图 URI（带完整 offset/length）
        val localRes = openMotionClipSource(
            asset = photo,
            clip = motionClip,
            isMine = true,
            localVideoUri = { _, _ -> "content://media/external/images/media/77" },
            openRangeReader = { error("命中本机原图时不应开远端流") },
        )
        assertTrue(localRes is LivePhotoOpenResult.Ready)
        val localSrc = (localRes as LivePhotoOpenResult.Ready).source as LivePhotoSource.LocalUri
        assertEquals(2_000_000L, localSrc.slice.offset)
        assertEquals(800_000L, localSrc.slice.length)

        // 2) iPhone live_photo (offset == 0) blobHash != asset.hash，走远端独立流，不得误用静图本机 URI
        val (liveReader, _) = fakeReader(1_500_000L)
        val liveRes = openMotionClipSource(
            asset = photo,
            clip = liveClip,
            isMine = true,
            localVideoUri = { _, _ -> "content://media/external/images/media/77" },
            openRangeReader = { liveReader },
        )
        assertTrue(liveRes is LivePhotoOpenResult.Ready)
        val liveSrc = (liveRes as LivePhotoOpenResult.Ready).source as LivePhotoSource.Stream
        assertEquals(liveClip.blobHash, liveSrc.hash)
        assertEquals(0L, liveSrc.slice.offset)
        assertEquals(1_500_000L, liveSrc.slice.length)

        // 3) 远端 blob 长度小于 offset + length 时，关闭 reader 并回 Unavailable（防假 LIVE 黑屏）
        val (shortReader, isShortClosed) = fakeReader(2_500_000L) // 需要 >= 2_800_000
        val truncatedRes = openMotionClipSource(
            asset = photo,
            clip = motionClip,
            isMine = false,
            localVideoUri = { _, _ -> null },
            openRangeReader = { shortReader },
        )
        assertEquals(LivePhotoOpenResult.Unavailable, truncatedRes)
        assertTrue("截断流必须立即关闭 reader", isShortClosed())
    }

    @OptIn(UnstableApi::class)
    @Test
    fun motionClipStreamFactoryCachesIntoBucket2Preview1440NotBucket3VideoSegment() {
        // #2265 (D1)：电脑态按 MotionClip 拉取的 2–5 MiB 动态照片短片段必须落桶 2（PREVIEW_1440），严禁占桶 3。
        assertEquals(CacheBucket.PREVIEW_1440, MOTION_CLIP_CACHE_BUCKET)

        val payload = ByteArray(4_096) { i -> (i * 13 + 5).toByte() }
        val sliceOffset = 1_024L
        val sliceLength = 2_048L
        val clipHash = "e5".repeat(32)
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("live-bucket2"),
            quota = ThreeBucketQuota(1_000_000L, 400_000L, 300_000L, 300_000L),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val reader = object : VideoRangeReader {
            override val totalSize: Long = payload.size.toLong()
            override fun readRange(offset: Long, length: Int): ByteArray {
                if (offset < 0 || offset >= payload.size) return ByteArray(0)
                val end = minOf(payload.size.toLong(), offset + length).toInt()
                return payload.copyOfRange(offset.toInt(), end)
            }
            override fun cancel() = Unit
            override fun close() = Unit
        }
        val activeReaderRef = AtomicReference<VideoRangeReader?>(reader)
        val streamSource = LivePhotoSource.Stream(
            hash = clipHash,
            slice = motionClipSliceSpec(
                MotionClipRef(blobHash = clipHash, offset = sliceOffset, length = sliceLength, kind = "motion_photo"),
            ),
            initialReader = reader,
        )
        val factory = buildLivePhotoDataSourceFactory(
            source = streamSource,
            mediaCache = cache,
            localUpstreamFactory = DataSource.Factory { error("Stream 不应走本地 DataSource") },
            activeReaderRef = activeReaderRef,
        )

        val ds = factory.createDataSource()
        val uri = mockk<Uri>(relaxed = true)
        assertEquals(sliceLength, ds.open(DataSpec.Builder().setUri(uri).setPosition(0L).build()))
        val out = ByteArrayOutputStream()
        val buf = ByteArray(512)
        while (true) {
            val n = ds.read(buf, 0, buf.size)
            if (n == C.RESULT_END_OF_INPUT) break
            out.write(buf, 0, n)
        }
        ds.close()

        assertArrayEquals(
            payload.copyOfRange(sliceOffset.toInt(), (sliceOffset + sliceLength).toInt()),
            out.toByteArray(),
        )
        assertTrue(
            "MotionClip 流片段必须写进桶 2（PREVIEW_1440）",
            cache.keys(CacheBucket.PREVIEW_1440).isNotEmpty(),
        )
        assertEquals(
            "MotionClip 流片段绝对不得写入桶 3（VIDEO_SEGMENT）",
            emptyList<String>(),
            cache.keys(CacheBucket.VIDEO_SEGMENT),
        )
        assertEquals(0L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))
    }

    @kotlin.OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun controllerStartsMutedAndResetsImmediatelyOnEndErrorUnavailableOrPageSwitch() = runTest {
        val clip = MotionClipRef(
            blobHash = "c3".repeat(32),
            offset = 1024L,
            length = 64_000L,
            kind = "motion_photo",
        )
        val (reader, _) = fakeReader(100_000L)
        val source = LivePhotoSource.Stream(
            hash = clip.blobHash,
            slice = motionClipSliceSpec(clip),
            initialReader = reader,
        )

        // 1) 默认静音起播 + 首帧未到前保持 firstFrameRendered=false（静图遮罩不黑屏）+ 播放结束立即复位 Still
        val controller = LivePhotoPlaybackController(clip = clip) {
            LivePhotoOpenResult.Ready(source)
        }
        assertEquals(LivePhotoPhase.Still, controller.phase.value)
        controller.play()
        val playing = controller.phase.value as LivePhotoPhase.Playing
        assertTrue("#156: LIVE 动态片段必须默认静音起播", playing.muted)
        assertEquals(0f, videoVolumeForMuteState(playing.muted), 0f)
        assertFalse(playing.firstFrameRendered)

        controller.onFirstFrameRendered(videoWidth = 1080, videoHeight = 1440)
        assertTrue((controller.phase.value as LivePhotoPhase.Playing).firstFrameRendered)

        controller.onPlaybackEnded()
        assertEquals("播放结束必须立即复位为静图", LivePhotoPhase.Still, controller.phase.value)
        assertNull("正常播完不弹错误提示", controller.noticeRes.value)

        // 2) 0x0 无效首帧（缺少解码器假黑框）与编码错误必须立即复位 Still 并提示不可直接解码
        controller.play()
        controller.onFirstFrameRendered(videoWidth = 0, videoHeight = 0)
        assertEquals(LivePhotoPhase.Still, controller.phase.value)
        assertEquals(R.string.video_unsupported_codec, controller.noticeRes.value)

        controller.play()
        controller.onPlaybackError(VideoPlaybackErrorKind.NetworkOrStream)
        assertEquals(LivePhotoPhase.Still, controller.phase.value)
        assertEquals(R.string.live_photo_failed, controller.noticeRes.value)

        // 3) 不可用（例如 range reader 暂未就绪或离线）立即复位 Still 并展示友好双语提示
        val unavailCtrl = LivePhotoPlaybackController(clip = clip) { LivePhotoOpenResult.Unavailable }
        unavailCtrl.play()
        assertEquals(LivePhotoPhase.Still, unavailCtrl.phase.value)
        assertEquals(R.string.live_photo_unavailable, unavailCtrl.noticeRes.value)
        assertEquals(R.string.live_photo_unavailable, livePhotoFallbackMessageRes(LivePhotoFallbackReason.Unavailable))
        assertEquals(R.string.video_unsupported_codec, livePhotoFallbackMessageRes(LivePhotoFallbackReason.UnsupportedCodec))
        assertEquals(R.string.live_photo_failed, livePhotoFallbackMessageRes(LivePhotoFallbackReason.Failed))

        // 4) 加载过程中用户左右滑切换条目：必须立即复位 Still，且迟到返回的 reader 被立即关闭不泄漏
        val gate = CompletableDeferred<LivePhotoOpenResult>()
        val (lateReader, isLateClosed) = fakeReader(100_000L)
        val lateCtrl = LivePhotoPlaybackController(clip = clip) { gate.await() }
        val job = launch(UnconfinedTestDispatcher(testScheduler)) { lateCtrl.play() }
        assertEquals(LivePhotoPhase.Loading, lateCtrl.phase.value)

        lateCtrl.onPageInactive()
        assertEquals("切页必须立即复位为静图", LivePhotoPhase.Still, lateCtrl.phase.value)

        gate.complete(
            LivePhotoOpenResult.Ready(
                LivePhotoSource.Stream(clip.blobHash, motionClipSliceSpec(clip), lateReader),
            ),
        )
        job.join()
        assertEquals("切页后迟到的结果不得重新进入 Playing", LivePhotoPhase.Still, lateCtrl.phase.value)
        assertTrue("切页后迟到的 reader 必须立即关闭释放", isLateClosed())
    }

    @Test
    fun defaultProtoResolverHydratesMotionClipDegradesNullAndComputesDeclaredBlobSize() {
        val motionHash = "11".repeat(32)
        val livePrimaryHash = "22".repeat(32)
        val liveMovHash = "33".repeat(32)

        // 1) Android Motion Photo：默认 resolver 必须直接从 AssetMeta.motionClip 投影，不依赖外部传参
        val androidMotionAsset = AssetMeta(
            hash = motionHash,
            mediaType = "photo",
            bytes = 700_000L, // 包含 MP4 尾部之外的 15,618 B padding/GainMap
            motionClip = MotionClip(
                blobHash = motionHash,
                offset = 8_524L,
                length = 675_858L,
                kind = "motion_photo",
            ),
        )
        val resolvedAndroid = resolveMotionClip(androidMotionAsset)
        assertEquals(
            MotionClipRef(blobHash = motionHash, offset = 8_524L, length = 675_858L, kind = "motion_photo"),
            resolvedAndroid,
        )
        assertTrue(shouldShowLiveBadge(androidMotionAsset, resolvedAndroid))
        assertEquals(
            "Android 单文件动图打开 Range 流必须传完整原文件大小 asset.bytes",
            700_000L,
            motionClipBlobDeclaredBytes(androidMotionAsset, resolvedAndroid!!),
        )

        // 2) iPhone Live Photo：blobHash 指向独立 companion MOV，声明长度取 offset + length (= mov_len)
        val iphoneLiveAsset = AssetMeta(
            hash = livePrimaryHash,
            mediaType = "photo",
            bytes = 420_000L,
            motionClip = MotionClip(
                blobHash = liveMovHash,
                offset = 0L,
                length = 1_800_000L,
                kind = "live_photo",
            ),
        )
        val resolvedLive = resolveMotionClip(iphoneLiveAsset)
        assertEquals(
            MotionClipRef(blobHash = liveMovHash, offset = 0L, length = 1_800_000L, kind = "live_photo"),
            resolvedLive,
        )
        assertTrue(shouldShowLiveBadge(iphoneLiveAsset, resolvedLive))
        assertEquals(1_800_000L, motionClipBlobDeclaredBytes(iphoneLiveAsset, resolvedLive!!))

        // 3) motionClip == null（普通静图 / 假 LIVE 图）：平滑降级为 null，不挂 LIVE 角标
        val plainStill = AssetMeta(hash = "44".repeat(32), mediaType = "photo", bytes = 12_634L, motionClip = null)
        assertNull(resolveMotionClip(plainStill))
        assertFalse(shouldShowLiveBadge(plainStill, null))

        // 4) motionClipBlobDeclaredBytes 防御性溢出与非法边界检查
        assertEquals(
            "offset + length 溢出 Long.MAX_VALUE 时必须安全返回 0L",
            0L,
            motionClipBlobDeclaredBytes(
                androidMotionAsset,
                MotionClipRef(blobHash = motionHash, offset = Long.MAX_VALUE - 5L, length = 10L, kind = "motion_photo"),
            ),
        )
        assertEquals(
            0L,
            motionClipBlobDeclaredBytes(
                androidMotionAsset,
                MotionClipRef(blobHash = motionHash, offset = -1L, length = 100L, kind = "motion_photo"),
            ),
        )
        assertEquals(
            0L,
            motionClipBlobDeclaredBytes(
                androidMotionAsset,
                MotionClipRef(blobHash = motionHash, offset = 100L, length = 0L, kind = "motion_photo"),
            ),
        )
    }

    @OptIn(UnstableApi::class)
    @Test
    fun remoteMotionClipSlicesWriteStrictlyToBucket2WithoutTouchingBucket3() {
        val motionHash = "55".repeat(32)
        val jpegPrefix = ByteArray(1024) { 0x11 }
        val mp4Body = ByteArray(3072) { i -> ((i + 5) % 251).toByte() }
        val wholeBlob = jpegPrefix + mp4Body

        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("motion-bucket2-only"),
            quota = ThreeBucketQuota(
                totalBytes = 256_000L,
                thumb256Bytes = 64_000L,
                preview1440Bytes = 96_000L,
                videoSegmentBytes = 96_000L,
            ),
            log = {},
        )
        val reader = object : VideoRangeReader {
            override val totalSize: Long = wholeBlob.size.toLong()
            override fun readRange(offset: Long, length: Int): ByteArray {
                val start = offset.toInt()
                val end = minOf(wholeBlob.size, start + length)
                return wholeBlob.copyOfRange(start, end)
            }
            override fun cancel() = Unit
            override fun close() = Unit
        }
        val source = LivePhotoSource.Stream(
            hash = motionHash,
            slice = RangeSliceSpec(offset = jpegPrefix.size.toLong(), length = mp4Body.size.toLong()),
            initialReader = reader,
        )
        val factory = buildLivePhotoDataSourceFactory(
            source = source,
            mediaCache = cache,
            localUpstreamFactory = mockk<DataSource.Factory>(relaxed = true),
            activeReaderRef = AtomicReference(reader),
        )
        val ds = factory.createDataSource()
        val uri = mockk<Uri>(relaxed = true)
        assertEquals(mp4Body.size.toLong(), ds.open(DataSpec.Builder().setUri(uri).setPosition(0L).build()))

        val out = ByteArrayOutputStream()
        val buf = ByteArray(1024)
        while (true) {
            val n = ds.read(buf, 0, buf.size)
            if (n == C.RESULT_END_OF_INPUT) break
            out.write(buf, 0, n)
        }
        assertArrayEquals("切片读取必须精准还原尾部 MP4 字节", mp4Body, out.toByteArray())
        assertTrue("动图片段必须落入桶 2 (PREVIEW_1440)", cache.keys(CacheBucket.PREVIEW_1440).isNotEmpty())
        assertEquals("动图片段绝不能占用桶 3 (VIDEO_SEGMENT)", 0L, cache.bucketUsageBytes(CacheBucket.VIDEO_SEGMENT))
        assertTrue(cache.keys(CacheBucket.VIDEO_SEGMENT).isEmpty())

        ds.close()
        assertFalse(cache.isProtected("${motionHash}_000000.seg"))
    }

    @OptIn(UnstableApi::class)
    @Test
    fun embeddedMotionPhotoReadsLocalBucket4OrL1SliceWithoutRemoteRangeWhenOriginalReady() = runBlocking {
        val motionHash = "77".repeat(32)
        val jpegPrefix = ByteArray(1_536) { 0x22 }
        val mp4Body = ByteArray(2_560) { i -> ((i * 7 + 3) % 251).toByte() }
        val fullMotionFileBytes = jpegPrefix + mp4Body

        val asset = AssetMeta(
            hash = motionHash,
            mediaType = "photo",
            bytes = fullMotionFileBytes.size.toLong(),
        )
        val motionClip = MotionClipRef(
            blobHash = motionHash,
            offset = jpegPrefix.size.toLong(),
            length = mp4Body.size.toLong(),
            kind = "motion_photo",
        )

        // 1) isMine == false 命中 L1（如存回相册的家人动态图）：0 远端 Range 请求
        val l1Res = openMotionClipSource(
            asset = asset,
            clip = motionClip,
            isMine = false,
            localVideoUri = { _, _ -> "content://media/external/images/media/501" },
            openRangeReader = { error("L1 命中时绝不得发远端 Range 请求") },
        )
        assertTrue(l1Res is LivePhotoOpenResult.Ready)
        val l1Src = (l1Res as LivePhotoOpenResult.Ready).source as LivePhotoSource.LocalUri
        assertEquals("content://media/external/images/media/501", l1Src.uri)
        assertEquals(jpegPrefix.size.toLong(), l1Src.slice.offset)
        assertEquals(mp4Body.size.toLong(), l1Src.slice.length)

        // 2) L1 未命中但 L2 桶 4 已缓存原图：直读桶 4 本地文件 [offset, offset + length) 切片，0 远端请求
        val cache = ThreeBucketCache(
            cacheRoot = tmp.newFolder("motion-bucket4-local"),
            quota = ThreeBucketQuota(
                totalBytes = 256_000L,
                thumb256Bytes = 64_000L,
                preview1440Bytes = 64_000L,
                videoSegmentBytes = 64_000L,
                originalsBytes = 64_000L,
            ),
            log = {},
        )
        val bucket4File = cache.putBytes(CacheBucket.ORIGINALS, "$motionHash.jpg", fullMotionFileBytes)!!
        val protectPrefix = originalBucketPrefix(motionHash)

        var remoteCalls = 0
        val l2Res = openMotionClipSource(
            asset = asset,
            clip = motionClip,
            isMine = false,
            localVideoUri = { _, _ -> null },
            openRangeReader = {
                remoteCalls++
                error("桶 4 已缓存原图时绝不得发远端 Range 请求")
            },
            localCachedOriginal = { bucket4File to protectPrefix },
        )
        assertEquals(0, remoteCalls)
        assertTrue(l2Res is LivePhotoOpenResult.Ready)
        val l2Src = (l2Res as LivePhotoOpenResult.Ready).source as LivePhotoSource.LocalUri
        assertEquals(protectPrefix, l2Src.bucketProtectPrefix)
        assertEquals(bucket4File.toURI().toString(), l2Src.uri)

        // 用真实 FileDataSource + RangeSliceDataSource 从本地桶 4 文件按 [offset, offset + length) 精确读出尾部 MP4 字节
        val factory = buildLivePhotoDataSourceFactory(
            source = l2Src,
            mediaCache = cache,
            localUpstreamFactory = DataSource.Factory { FileDataSource() },
            activeReaderRef = AtomicReference(null),
        )
        val ds = factory.createDataSource()
        val uri = mockk<Uri>(relaxed = true)
        everyUri(uri, l2Src.uri)
        assertEquals(mp4Body.size.toLong(), ds.open(DataSpec.Builder().setUri(uri).setPosition(0L).build()))
        val out = ByteArrayOutputStream()
        val buf = ByteArray(512)
        while (true) {
            val n = ds.read(buf, 0, buf.size)
            if (n == C.RESULT_END_OF_INPUT) break
            out.write(buf, 0, n)
        }
        ds.close()
        assertArrayEquals("桶 4 本地切片必须精准还原 [offset, offset + length) MP4 字节", mp4Body, out.toByteArray())

        // 3) 桶 4 文件截断小于 offset + length 时不得返回本地坏切片，安全回退到远端 RangeReader
        val truncatedFile = tmp.newFolder("truncated").resolve("bad.jpg").apply {
            writeBytes(ByteArray(1_000))
        }
        val (fallbackReader, _) = fakeReader(fullMotionFileBytes.size.toLong())
        val fallbackRes = openMotionClipSource(
            asset = asset,
            clip = motionClip,
            isMine = false,
            localVideoUri = { _, _ -> null },
            openRangeReader = { fallbackReader },
            localCachedOriginal = { truncatedFile to null },
        )
        assertTrue(fallbackRes is LivePhotoOpenResult.Ready)
        assertTrue((fallbackRes as LivePhotoOpenResult.Ready).source is LivePhotoSource.Stream)
    }

    private fun everyUri(uri: Uri, targetUri: String) {
        io.mockk.every { uri.toString() } returns targetUri
        io.mockk.every { uri.path } returns java.net.URI(targetUri).path
        io.mockk.every { uri.scheme } returns "file"
    }
}
