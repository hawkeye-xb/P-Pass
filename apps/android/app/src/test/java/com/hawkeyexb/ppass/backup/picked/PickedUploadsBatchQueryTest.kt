package com.hawkeyexb.ppass.backup.picked

import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.provider.MediaStore
import android.provider.OpenableColumns
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.mockkStatic
import io.mockk.unmockkObject
import io.mockk.unmockkStatic
import io.mockk.verify
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class PickedUploadsBatchQueryTest {

    private lateinit var context: Context
    private lateinit var resolver: ContentResolver
    private lateinit var store: InMemoryPickedStore
    private lateinit var imagesUri: Uri

    private data class RecordedQuery(
        val uri: Uri?,
        val projection: List<String>?,
        val selection: String?,
        val sortOrder: String?,
    )

    @Before
    fun setUp() {
        context = mockk(relaxed = true)
        resolver = mockk(relaxed = true)
        store = InMemoryPickedStore()
        imagesUri = mockk(relaxed = true)
        every { imagesUri.toString() } returns "content://media/external/images/media"
        every { context.applicationContext } returns context
        every { context.contentResolver } returns resolver

        mockkObject(PickedUploads)
        every { PickedUploads.store(any()) } returns store

        mockkStatic(ContentUris::class)
        every { ContentUris.withAppendedId(any(), any()) } answers {
            val id = secondArg<Long>()
            mockk<Uri>(relaxed = true).also {
                every { it.toString() } returns "content://media/external/images/media/$id"
                every { it.lastPathSegment } returns id.toString()
            }
        }
    }

    @After
    fun tearDown() {
        unmockkStatic(ContentUris::class)
        unmockkObject(PickedUploads)
    }

    @Test
    fun `enqueue_allowed_images_uses_single_batch_query_with_full_metadata_projection`() {
        val rows = (1L..5L).map { id ->
            ImageRow(
                id = id,
                displayName = "IMG_$id.jpg",
                size = 1024L * id,
                dateTaken = 1_700_000_000_000L + id,
                mimeType = "image/jpeg",
            )
        }
        val queries = mutableListOf<RecordedQuery>()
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
            val sortOrder = arg<String?>(4)
            queries += RecordedQuery(uri, projection?.toList(), selection, sortOrder)
            if (projection != null) {
                batchCursor(projection, rows)
            } else {
                emptyCursor()
            }
        }

        val count = PickedUploads.enqueueAllowedImages(context)

        assertEquals(5, count)
        assertEquals("有限权限入队必须且仅发起 1 次批量查询（禁止逐张 describe 查询）", 1, queries.size)
        val proj = queries.single().projection.orEmpty()
        assertTrue("投影必须包含 _ID", MediaStore.Images.Media._ID in proj)
        assertTrue("投影必须包含 DISPLAY_NAME", MediaStore.MediaColumns.DISPLAY_NAME in proj)
        assertTrue("投影必须包含 SIZE", MediaStore.MediaColumns.SIZE in proj)
        assertTrue("投影必须包含 DATE_TAKEN", MediaStore.MediaColumns.DATE_TAKEN in proj)
        assertTrue("投影必须包含 MIME_TYPE", MediaStore.MediaColumns.MIME_TYPE in proj)

        verify(exactly = 0) { resolver.getType(any()) }
        verify(exactly = 0) { resolver.takePersistableUriPermission(any(), any()) }

        assertEquals(1L, store.batches)
        assertEquals(5, store.rows.size)
        rows.forEachIndexed { idx, expected ->
            val actual = store.rows[idx]
            assertEquals("content://media/external/images/media/${expected.id}", actual.uri)
            assertEquals(expected.displayName, actual.fileName)
            assertEquals(expected.mimeType, actual.mimeType)
            assertEquals(expected.size, actual.sizeBytes)
            assertEquals(expected.dateTaken, actual.captureAtMs)
        }
    }

    @Test
    fun `enqueue_allowed_images_empty_cursor_creates_no_batch_and_defaults_blank_fields`() {
        var emptyCalls = 0
        every {
            resolver.query(
                any(),
                any(),
                any(),
                any(),
                any(),
            )
        } answers {
            emptyCalls++
            emptyCursor()
        }

        assertEquals(0, PickedUploads.enqueueAllowedImages(context))
        assertEquals(1, emptyCalls)
        assertEquals(0L, store.batches)
        assertTrue(store.rows.isEmpty())

        val fallbackQueries = mutableListOf<List<String>?>()
        every {
            resolver.query(
                any(),
                any(),
                any(),
                any(),
                any(),
            )
        } answers {
            val projection = secondArg<Array<String>?>()
            fallbackQueries += projection?.toList()
            if (projection != null) {
                batchCursor(
                    projection,
                    listOf(ImageRow(id = 42L, displayName = "   ", size = 0L, dateTaken = 0L, mimeType = null)),
                )
            } else {
                emptyCursor()
            }
        }

        assertEquals(1, PickedUploads.enqueueAllowedImages(context))
        assertEquals(1, fallbackQueries.size)
        val item = store.rows.single()
        assertEquals("42", item.fileName)
        assertEquals("image/*", item.mimeType)
    }

    private data class ImageRow(
        val id: Long,
        val displayName: String?,
        val size: Long,
        val dateTaken: Long,
        val mimeType: String?,
    )

    private fun batchCursor(projection: Array<String>, rows: List<ImageRow>): Cursor {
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
        every { c.isNull(any()) } answers {
            val row = rows[idx]
            when (projection[firstArg()]) {
                MediaStore.MediaColumns.DISPLAY_NAME, OpenableColumns.DISPLAY_NAME -> row.displayName == null
                MediaStore.MediaColumns.MIME_TYPE -> row.mimeType == null
                else -> false
            }
        }
        every { c.getLong(any()) } answers {
            val row = rows[idx]
            when (projection[firstArg()]) {
                MediaStore.Images.Media._ID -> row.id
                MediaStore.MediaColumns.SIZE, OpenableColumns.SIZE -> row.size
                MediaStore.MediaColumns.DATE_TAKEN -> row.dateTaken
                else -> 0L
            }
        }
        every { c.getString(any()) } answers {
            val row = rows[idx]
            when (projection[firstArg()]) {
                MediaStore.MediaColumns.DISPLAY_NAME, OpenableColumns.DISPLAY_NAME -> row.displayName
                MediaStore.MediaColumns.MIME_TYPE -> row.mimeType
                else -> null
            }
        }
        return c
    }

    private fun emptyCursor(): Cursor {
        val c = mockk<Cursor>(relaxed = true)
        every { c.moveToNext() } returns false
        every { c.moveToFirst() } returns false
        return c
    }

    private class InMemoryPickedStore : PickedStore {
        val rows = mutableListOf<NewPicked>()
        var batches = 0L

        override fun addBatch(items: List<NewPicked>): Long {
            if (items.isEmpty()) return 0L
            batches++
            rows += items
            return batches
        }

        override fun nextOpen(): PickedItem? = null
        override fun hasOpen(): Boolean = false
        override fun mark(id: Long, state: PickedState) = Unit
        override fun latestBatch(): PickedBatchSummary? = null
        override fun summary(): PickedBatchSummary? = null
        override fun clearSettled() = Unit
        override fun clearAll(): List<String> = emptyList()
    }
}
