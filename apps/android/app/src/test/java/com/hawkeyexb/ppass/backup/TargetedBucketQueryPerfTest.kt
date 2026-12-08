package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.content.SharedPreferences
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.provider.MediaStore
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.flow.DeliveryRequest
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.backup.flow.SourceAlbumResolver
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.folder.FolderRegistry
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.proto.FLOW_SOURCE_AUTO
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class TargetedBucketQueryPerfTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private lateinit var filesDir: File
    private lateinit var context: Context
    private lateinit var resolver: ContentResolver
    private lateinit var prefs: SharedPreferences
    private val queries = mutableListOf<QueryCall>()

    private data class QueryCall(
        val uri: Uri?,
        val projection: List<String>?,
        val selection: String?,
        val selectionArgs: List<String>?,
    )

    private fun resetFolderAccessSingleton() {
        val field = FolderAccess::class.java.getDeclaredField("instance")
        field.isAccessible = true
        field.set(FolderAccess, null)
    }

    @Before
    fun setUp() {
        clearLocalSourceBucketNameCache()
        resetFolderAccessSingleton()
        queries.clear()
        filesDir = tmp.newFolder("app-files")
        context = mockk(relaxed = true)
        resolver = mockk(relaxed = true)
        prefs = mockk(relaxed = true)

        every { context.applicationContext } returns context
        every { context.filesDir } returns filesDir
        every { context.contentResolver } returns resolver
        every { context.getString(R.string.bucket_unnamed) } returns "未命名"
        every { context.getSharedPreferences(any(), any()) } returns prefs

        mockkStatic(ContentUris::class)
        every { ContentUris.withAppendedId(any(), any()) } answers {
            val id = secondArg<Long>()
            mockk<Uri>(relaxed = true).also {
                every { it.toString() } returns "content://media/external/images/media/$id"
            }
        }
    }

    @After
    fun tearDown() {
        clearLocalSourceBucketNameCache()
        unmockkStatic(ContentUris::class)
        resetFolderAccessSingleton()
    }

    @Test
    fun `source_album_resolver_for_android_resolves_target_bucket_without_full_scan_and_caches`() {
        val registry = FolderRegistry(File(filesDir, "folder-registry.json"))
        stubResolverBuckets(mapOf(42L to "Camera", 99L to "Screenshots"))

        val resolverUnderTest = SourceAlbumResolver.forAndroid(context, registry)
        val req = requestForBucket(42L)

        repeat(5) {
            assertEquals("Camera", resolverUnderTest.resolve(req))
        }

        val fullScans = queries.count { it.selection == null }
        assertEquals("禁止调用全表 listBuckets()（selection == null）", 0, fullScans)
        assertTrue("多次查询同一 bucketId 应命中缓存，仅查 1 次", queries.size <= 2 && queries.isNotEmpty())
        val firstPassCount = queries.size
        assertEquals("Camera", resolverUnderTest.resolve(req))
        assertEquals("缓存命中后不应再次查询 MediaStore", firstPassCount, queries.size)
    }

    @Test
    fun `source_album_resolver_for_android_handles_unnamed_root_and_missing_bucket_without_full_scan`() {
        val registry = FolderRegistry(File(filesDir, "folder-registry.json"))
        val unnamedBucketId = 1389444597L
        stubResolverBuckets(mapOf(unnamedBucketId to null))

        val resolverUnderTest = SourceAlbumResolver.forAndroid(context, registry)

        assertEquals("未命名", resolverUnderTest.resolve(requestForBucket(unnamedBucketId)))
        assertEquals("未命名", resolverUnderTest.resolve(requestForBucket(unnamedBucketId)))
        val afterUnnamed = queries.size
        assertEquals(0, queries.count { it.selection == null })
        assertTrue(afterUnnamed in 1..2)

        assertNull(resolverUnderTest.resolve(requestForBucket(999999L)))
        val afterMissing = queries.size
        assertNull(resolverUnderTest.resolve(requestForBucket(999999L)))
        assertEquals("不存在的 bucket 负缓存后不应重复查库", afterMissing, queries.size)
        assertEquals(0, queries.count { it.selection == null })
    }

    @Test
    fun `local_source_albums_resolves_selected_buckets_without_full_scan_and_reuses_cache`() {
        every { prefs.getString("bucket_ids", null) } returns "42,88"
        every { prefs.getString("since_sec", null) } returns null
        stubResolverBuckets(mapOf(42L to "Camera", 88L to null, 999L to "Other"))

        val first = loadLocalBackupAlbumSnapshots(context)
        assertEquals(listOf("Camera", "未命名"), first.map { it.name })
        assertEquals("禁止全表 listBuckets() 扫描", 0, queries.count { it.selection == null })
        val afterFirst = queries.size
        assertTrue(afterFirst > 0)

        val second = loadLocalBackupAlbumSnapshots(context)
        assertEquals(listOf("Camera", "未命名"), second.map { it.name })
        assertEquals("复用相册名缓存后第二次加载应 0 次查库", afterFirst, queries.size)
    }

    @Test
    fun `existing_bucket_ids_queries_only_requested_buckets_and_short_circuits_empty`() {
        assertEquals(emptySet<Long>(), MediaScanner(null).existingBucketIds(emptySet()))

        val imagesUri = mockk<Uri>(relaxed = true)
        val videoUri = mockk<Uri>(relaxed = true)
        every {
            resolver.query(any(), any(), any(), any(), any())
        } answers {
            val uri = firstArg<Uri?>()
            val projection = secondArg<Array<String>?>()
            val selection = thirdArg<String?>()
            val args = arg<Array<String>?>(3)
            queries += QueryCall(uri, projection?.toList(), selection, args?.toList())
            val bucketId = args?.firstOrNull()?.toLongOrNull()
            val hasMatch = (uri == imagesUri && bucketId == 100L) || (uri == videoUri && bucketId == 200L)
            bucketRowsCursor(projection.orEmpty(), if (hasMatch) listOf(bucketId!! to null) else emptyList())
        }

        val scanner = MediaScanner(resolver, mediaCollections = { listOf(imagesUri, videoUri) })
        val existing = scanner.existingBucketIds(setOf(100L, 200L, 300L))

        assertEquals(setOf(100L, 200L), existing)
        assertEquals("不允许出现无 WHERE 的全表扫描", 0, queries.count { it.selection == null })
        assertTrue(queries.all { it.projection == listOf(MediaStore.MediaColumns._ID) })
        // 100L 在 Images 命中后应短路跳过 Video；200L 查 Images+Video；300L 查 Images+Video → 共 5 次
        assertEquals(5, queries.size)
        assertEquals(listOf(imagesUri), queries.filter { it.selectionArgs == listOf("100") }.map { it.uri })

        // 对未命中的 bucket 返回 null 游标时应保守返回 null（未知）
        queries.clear()
        every { resolver.query(any(), any(), any(), any(), any()) } returns null
        assertNull(scanner.existingBucketIds(setOf(999L)))
    }

    private fun stubResolverBuckets(buckets: Map<Long, String?>) {
        every {
            resolver.query(
                any(),
                any(),
                any(),
                any(),
                any(),
            )
        } answers {
            val uri = firstArg<Uri?>()
            val projection = secondArg<Array<String>?>()
            val selection = thirdArg<String?>()
            val args = arg<Array<String>?>(3)
            queries += QueryCall(uri, projection?.toList(), selection, args?.toList())
            val requestedBucketId = args?.firstOrNull()?.toLongOrNull()
            if (selection == null) {
                bucketRowsCursor(
                    projection.orEmpty(),
                    buckets.entries.map { (id, name) -> id to name },
                )
            } else if (requestedBucketId != null && requestedBucketId in buckets) {
                bucketRowsCursor(
                    projection.orEmpty(),
                    listOf(requestedBucketId to buckets[requestedBucketId]),
                )
            } else {
                bucketRowsCursor(projection.orEmpty(), emptyList())
            }
        }
        every {
            resolver.query(
                any(),
                any(),
                any(),
                any(),
            )
        } answers {
            val uri = firstArg<Uri?>()
            val projection = secondArg<Array<String>?>()
            val bundle = thirdArg<Bundle?>()
            val selection = bundle?.getString(ContentResolver.QUERY_ARG_SQL_SELECTION)
            val args = bundle?.getStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS)
            queries += QueryCall(uri, projection?.toList(), selection, args?.toList())
            val requestedBucketId = args?.firstOrNull()?.toLongOrNull()
            if (requestedBucketId != null && requestedBucketId in buckets) {
                bucketRowsCursor(
                    projection.orEmpty(),
                    listOf(requestedBucketId to buckets[requestedBucketId]),
                )
            } else {
                bucketRowsCursor(projection.orEmpty(), emptyList())
            }
        }
    }

    private fun bucketRowsCursor(projection: Array<out String>, rows: List<Pair<Long, String?>>): Cursor {
        val c = mockk<Cursor>(relaxed = true)
        var idx = -1
        val colIndices = projection.withIndex().associate { (i, name) -> name to i }
        every { c.moveToNext() } answers {
            idx++
            idx < rows.size
        }
        every { c.moveToFirst() } answers {
            idx = 0
            rows.isNotEmpty()
        }
        every { c.getColumnIndex(any()) } answers {
            colIndices[firstArg()] ?: -1
        }
        every { c.getColumnIndexOrThrow(any()) } answers {
            val col = firstArg<String>()
            colIndices[col] ?: throw IllegalArgumentException("missing column $col")
        }
        every { c.getLong(any()) } answers {
            val row = rows[idx]
            when (projection[firstArg()]) {
                MediaStore.MediaColumns.BUCKET_ID -> row.first
                MediaStore.MediaColumns._ID -> row.first + 1000L
                MediaStore.MediaColumns.DATE_ADDED -> 1_700_000_000L
                else -> 0L
            }
        }
        every { c.getString(any()) } answers {
            val row = rows[idx]
            when (projection[firstArg()]) {
                MediaStore.MediaColumns.BUCKET_DISPLAY_NAME -> row.second
                MediaStore.MediaColumns.RELATIVE_PATH,
                @Suppress("DEPRECATION")
                MediaStore.MediaColumns.DATA,
                -> "/storage/emulated/0/Pictures/${row.second ?: "Root"}/1.jpg"
                else -> null
            }
        }
        return c
    }

    private fun requestForBucket(bucketId: Long) = DeliveryRequest(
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
        source = FLOW_SOURCE_AUTO,
    )
}
