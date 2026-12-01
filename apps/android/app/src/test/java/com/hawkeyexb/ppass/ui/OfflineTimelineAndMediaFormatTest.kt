package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import android.util.Base64
import android.util.LruCache
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.CACHE_MIB
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.InMemoryOfflineIndexStore
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.computeThreeBucketQuota
import com.hawkeyexb.ppass.proto.AlbumListReply
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.Codes
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.Resp
import com.hawkeyexb.ppass.proto.RespError
import com.hawkeyexb.ppass.proto.ThumbGet
import com.hawkeyexb.ppass.proto.ThumbSize
import com.hawkeyexb.ppass.proto.TimelinePage
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PeerAddrParts
import io.mockk.coEvery
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class OfflineTimelineAndMediaFormatTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val daemonId = "a".repeat(64)
    private val pairing = Pairing(
        daemonNodeId = daemonId,
        daemonAddrToken = "tok",
        storageDeviceName = "HomeMac",
    )

    @Test
    fun offlineTimelineRendersLocalIndexImmediatelyWithoutBlockingLoading() = runTest {
        val offlineIndex = InMemoryOfflineIndexStore()
        val cachedAssets = listOf(
            AssetMeta(
                hash = "1".repeat(64),
                takenAt = 1_700_000_200L,
                mediaType = "photo",
                width = 4032,
                height = 3024,
                bytes = 2_000_000L,
                thumbhash = "1QcSHQRnh493V4dIh4eXh1h4kJUI",
            ),
            AssetMeta(
                hash = "2".repeat(64),
                takenAt = 1_700_000_100L,
                mediaType = "video",
                width = 1920,
                height = 1080,
                bytes = 12_000_000L,
                durationMs = 65_000L,
            ),
        )
        val cachedAlbums = listOf(
            AlbumSummary(albumId = "alb-1", kind = "shared", name = "Trip", itemCount = 2, rev = 7),
        )
        offlineIndex.replaceAssets(daemonId, cachedAssets)
        offlineIndex.replaceAlbums(daemonId, 7L, cachedAlbums)

        val unreachableChannel = object : TimelineChannel {
            override val loader: TimelineLoader? get() = null
            override suspend fun loadPage(cursor: String?): TimelinePage {
                throw IllegalStateException("desktop offline")
            }
            override suspend fun subscribe(onConnected: suspend () -> Unit, onInvalidated: suspend () -> Unit) {
                throw IllegalStateException("desktop offline")
            }
            override fun onRefreshed(hashes: Set<String>) = Unit
            override fun onAppended(hashes: Set<String>) = Unit
        }

        val holder = TimelineSubscriptionHolder(
            scope = backgroundScope,
            currentPairing = { pairing },
            channelFor = { unreachableChannel },
            offlineIndex = offlineIndex,
        )

        holder.start()
        runCurrent()

        assertFalse("电脑离线且有本地索引时绝不能卡在 loading", holder.loading)
        assertTrue("离线展示本地索引时应标记 showingOfflineIndex", holder.showingOfflineIndex)
        assertEquals(cachedAssets, holder.items)
        assertEquals(7L, holder.albums.albumsRev)
        assertEquals(cachedAlbums, holder.albums.albums)
    }

    @Test
    fun onlineRefreshUpdatesOfflineIndexAndClearsOfflineFlag() = runTest {
        val offlineIndex = InMemoryOfflineIndexStore()
        val release = CompletableDeferred<Unit>()
        val freshAsset = AssetMeta(
            hash = "3".repeat(64),
            takenAt = 1_700_000_500L,
            mediaType = "photo",
            width = 3000,
            height = 2000,
            bytes = 1_500_000L,
            thumbhash = "1QcSHQRnh493V4dIh4eXh1h4kJUI",
        )
        val freshAlbum = AlbumSummary(albumId = "alb-2", kind = "shared", name = "Family", itemCount = 1, rev = 12)

        val onlineChannel = object : TimelineChannel {
            override val loader: TimelineLoader? get() = null
            override suspend fun loadPage(cursor: String?): TimelinePage = TimelinePage(items = listOf(freshAsset))
            override suspend fun loadAlbums(): AlbumListReply = AlbumListReply(albumsRev = 12L, albums = listOf(freshAlbum))
            override suspend fun subscribe(onConnected: suspend () -> Unit, onInvalidated: suspend () -> Unit) {
                onConnected()
                release.await()
            }
            override fun onRefreshed(hashes: Set<String>) = Unit
            override fun onAppended(hashes: Set<String>) = Unit
        }

        val holder = TimelineSubscriptionHolder(
            scope = backgroundScope,
            currentPairing = { pairing },
            channelFor = { onlineChannel },
            offlineIndex = offlineIndex,
        )

        holder.start()
        runCurrent()

        assertFalse(holder.loading)
        assertFalse(holder.showingOfflineIndex)
        assertEquals(listOf(freshAsset), offlineIndex.loadAssets(daemonId))
        assertEquals(12L, offlineIndex.loadAlbums(daemonId).albumsRev)
        assertEquals(listOf(freshAlbum), offlineIndex.loadAlbums(daemonId).albums)
    }

    @Test
    fun thumb1440CachesIntoBucket2FallsBackTo1024OnLegacyServerAndReadsDiskOffline() = runBlocking {
        val backing = LinkedHashMap<String, Bitmap>()
        val fakeCache = mockk<LruCache<String, Bitmap>>()
        every { fakeCache.get(any()) } answers { backing[firstArg()] }
        every { fakeCache.put(any(), any()) } answers { backing.put(firstArg(), secondArg()) }
        every { fakeCache.remove(any()) } answers { backing.remove(firstArg()) }
        every { fakeCache.evictAll() } answers { backing.clear() }
        every { fakeCache.snapshot() } answers { LinkedHashMap(backing) }

        mockkStatic("com.hawkeyexb.ppass.ui.PhotosScreenKt")
        every { thumbCache } returns fakeCache
        mockkStatic(Base64::class)
        every { Base64.decode(any<String>(), any()) } answers {
            java.util.Base64.getDecoder().decode(firstArg<String>())
        }
        mockkStatic("com.hawkeyexb.ppass.ui.DesktopThumbKt")

        try {
            val bmp1024 = mockk<Bitmap>(name = "bmp1024")
            val jpeg1024 = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 0x42)
            val jpeg1024B64 = java.util.Base64.getEncoder().encodeToString(jpeg1024)
            every { decodeDesktopThumb(any(), any(), any()) } returns bmp1024

            val daemon = PeerAddrParts(idHex = daemonId, relayUrl = null, directAddresses = emptyList())
            val requestedSizes = mutableListOf<ThumbSize>()
            val client = mockk<DaemonClient>()
            var failRemote = false
            coEvery { client.call(daemon, Methods.THUMB_GET, any(), any()) } coAnswers {
                if (failRemote) throw IllegalStateException("offline")
                val req = ProtoJson.decodeFromJsonElement(ThumbGet.serializer(), arg<JsonElement>(2))
                requestedSizes += req.size
                if (req.size == ThumbSize.S1440) {
                    Resp(ok = false, error = RespError(code = Codes.INVALID_REQUEST, reason = "unknown ThumbSize: 1440"))
                } else {
                    Resp(ok = true, result = ProtoJson.parseToJsonElement("""{"jpeg_base64":"$jpeg1024B64"}"""))
                }
            }

            val cacheDir = tmp.newFolder("thumb-disk-cache")
            val diskCache = ThreeBucketCache(
                cacheRoot = cacheDir,
                quota = computeThreeBucketQuota(10L * 1024L * CACHE_MIB),
                freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            )
            val loader = TimelineLoader(client, daemon, diskCache = diskCache) {}
            val hash = "f".repeat(64)

            // 老服务端拒收 1440，自动降级 1024 并落盘桶 2
            val fetched = loader.thumb(hash, ThumbSize.S1440)
            assertSame(bmp1024, fetched)
            assertEquals(listOf(ThumbSize.S1440, ThumbSize.S1024), requestedSizes)
            assertTrue(File(diskCache.bucketDir(CacheBucket.PREVIEW_1440), "${hash}_1024.jpg").isFile)

            // 清空内存缓存并断网，再次请求仍可直接命中磁盘桶 2
            backing.clear()
            failRemote = true
            val fromDisk = loader.thumb(hash, ThumbSize.S1440)
            assertSame("断网后应直接命中桶 2 磁盘缓存", bmp1024, fromDisk)
        } finally {
            unmockkStatic("com.hawkeyexb.ppass.ui.DesktopThumbKt")
            unmockkStatic(Base64::class)
            unmockkStatic("com.hawkeyexb.ppass.ui.PhotosScreenKt")
        }
    }

    @Test
    fun thumbHashDecodesValidPayloadAndRejectsMalformedInput() {
        // 标准 ThumbHash 示例（来自 Evan Wallace 规范示例）
        val raw = java.util.Base64.getDecoder().decode("1QcSHQRnh493V4dIh4eXh1h4kJUI")
        val decoded = decodeThumbHashToRgba(raw)
        assertNotNull("合法 ThumbHash 应成功解码", decoded)
        assertTrue(decoded!!.width in 1..32)
        assertTrue(decoded.height in 1..32)
        assertEquals(decoded.width * decoded.height * 4, decoded.rgba.size)

        assertNull("空数组应返回 null", decodeThumbHashToRgba(ByteArray(0)))
        assertNull("过短字节应返回 null", decodeThumbHashToRgba(byteArrayOf(1, 2, 3)))
    }

    @Test
    fun videoDurationAndCacheSizeFormattingCoverAllBoundaries() {
        assertNull(formatVideoDuration(null))
        assertNull(formatVideoDuration(0L))
        assertNull(formatVideoDuration(-100L))
        assertEquals("0:01", formatVideoDuration(400L))
        assertEquals("0:09", formatVideoDuration(9_000L))
        assertEquals("1:05", formatVideoDuration(65_000L))
        assertEquals("1:00:00", formatVideoDuration(3_600_000L))
        assertEquals("2:05:09", formatVideoDuration((2 * 3600 + 5 * 60 + 9) * 1000L))

        assertEquals("0 B", formatCacheSizeBytes(0L))
        assertEquals("512 B", formatCacheSizeBytes(512L))
        assertEquals("1.5 KB", formatCacheSizeBytes(1536L))
        assertEquals("12.5 MB", formatCacheSizeBytes((12.5 * 1024 * 1024).toLong()))
        assertEquals("1.25 GB", formatCacheSizeBytes((1.25 * 1024 * 1024 * 1024).toLong()))
    }
}
