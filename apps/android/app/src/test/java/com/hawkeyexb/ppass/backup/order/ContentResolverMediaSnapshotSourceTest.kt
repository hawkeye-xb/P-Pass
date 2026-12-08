// #1771：真实构造 ContentResolverMediaSnapshotSource（不是 FakeMedia 替身），验证「缺席不可信 → 回答不知道」。
// JVM 单测里 android.jar 的 Context / ContentResolver 只是 stub（方法一调就抛 "Stub!"），
// 所以用 MockK 替身这两个平台类，被测类本身真实实例化。
// 反证：删掉 existingIds 开头的 `if (!absenceTrusted()) return null` 后，前两条断言变红
// （空请求会返回空集、非空请求会去查 resolver）。
package com.hawkeyexb.ppass.backup.order

import android.content.ContentResolver
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import io.mockk.every
import io.mockk.mockk
import io.mockk.slot
import io.mockk.verify
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ContentResolverMediaSnapshotSourceTest {

    private val resolver = mockk<ContentResolver>(relaxed = true)
    private val collectionUri = mockk<Uri>()

    private fun source(
        absenceTrusted: Boolean = true,
        sdkInt: Int = Build.VERSION_CODES.R,
        bundleFactory: () -> Bundle = ::recordingBundle,
    ): ContentResolverMediaSnapshotSource =
        ContentResolverMediaSnapshotSource(
            context = mockk<Context>(relaxed = true),
            scope = { null },
            resolver = resolver,
            absenceTrusted = { absenceTrusted },
            sdkInt = sdkInt,
            collectionUri = { collectionUri },
            bundleFactory = bundleFactory,
        )

    private fun recordingBundle(store: MutableMap<String, Any?> = linkedMapOf()): Bundle =
        mockk<Bundle>().also { bundle ->
            every { bundle.putInt(any(), any()) } answers {
                store[firstArg()] = secondArg<Int>()
            }
            every { bundle.putString(any(), any()) } answers {
                store[firstArg()] = secondArg<String?>()
            }
            every { bundle.putStringArray(any(), any()) } answers {
                store[firstArg()] = secondArg<Array<String>?>()
            }
            every { bundle.getInt(any()) } answers {
                (store[firstArg()] as? Int) ?: 0
            }
            every { bundle.getString(any()) } answers {
                store[firstArg()] as? String
            }
            every { bundle.getStringArray(any()) } answers {
                @Suppress("UNCHECKED_CAST")
                store[firstArg()] as? Array<String>
            }
        }

    // 非完整相册权限：查得到的是偏小集合，问到的 ID 一个都不能断言成「还在」，也不该白查一次。
    @Test
    fun `untrusted absence answers unknown for the asked ids`() {
        assertNull(source(absenceTrusted = false).existingIds(listOf(1L)))
        verify(exactly = 0) {
            resolver.query(any<Uri>(), any(), any(), any(), any())
        }
    }

    // 不可信就是不知道，与这次问没问 ID 无关——空请求同样不许回答空集。
    @Test
    fun `untrusted absence answers unknown even for an empty ask`() {
        assertNull(source(absenceTrusted = false).existingIds(emptyList()))
    }

    // 反证基准：同一空请求在缺席可信时回答空集，证明上一条的 null 来自权限判定而不是「没有 ID 可问」。
    @Test
    fun `trusted absence answers an empty set for an empty ask`() {
        assertEquals(emptySet<Long>(), source(absenceTrusted = true).existingIds(emptyList()))
    }

    // #2318：API 30+ 走 Bundle 查询，显式传 QUERY_ARG_LIMIT = 1 与 GENERATION_MODIFIED DESC，且仅读首行。
    @Test
    fun `maxGeneration on API 30+ passes QUERY_ARG_LIMIT 1 and descending generation sort`() {
        val capturedArgs = linkedMapOf<String, Any?>()
        val cursor = mockk<Cursor>(relaxed = true)
        every { cursor.moveToFirst() } returns true
        every { cursor.getLong(0) } returns 42L

        val projectionSlot = slot<Array<String>>()
        val bundleSlot = slot<Bundle>()
        every {
            resolver.query(
                eq(collectionUri),
                capture(projectionSlot),
                capture(bundleSlot),
                isNull(),
            )
        } returns cursor

        val result = source(
            sdkInt = Build.VERSION_CODES.R,
            bundleFactory = { recordingBundle(capturedArgs) },
        ).maxGeneration(MediaStore.VOLUME_EXTERNAL_PRIMARY)

        assertEquals(42L, result)
        assertArrayEquals(arrayOf(MediaStore.MediaColumns.GENERATION_MODIFIED), projectionSlot.captured)
        assertEquals(1, bundleSlot.captured.getInt(ContentResolver.QUERY_ARG_LIMIT))
        assertEquals(
            "${MediaStore.MediaColumns.GENERATION_MODIFIED} DESC",
            bundleSlot.captured.getString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER),
        )
        assertEquals(
            "${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (?, ?)",
            bundleSlot.captured.getString(ContentResolver.QUERY_ARG_SQL_SELECTION),
        )
        assertArrayEquals(
            arrayOf(
                MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
                MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString(),
            ),
            bundleSlot.captured.getStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS),
        )
        verify(exactly = 1) { cursor.moveToFirst() }
        verify(exactly = 1) { cursor.getLong(0) }
        verify(exactly = 0) { cursor.moveToNext() }
        verify(exactly = 1) { cursor.close() }
        verify(exactly = 0) {
            resolver.query(any<Uri>(), any(), any<String>(), any<Array<String>>(), any<String>())
        }
    }

    // #2318：API 30+ 空游标返回 0L 且关闭游标。
    @Test
    fun `maxGeneration on API 30+ returns 0L on empty cursor`() {
        val cursor = mockk<Cursor>(relaxed = true)
        every { cursor.moveToFirst() } returns false
        every {
            resolver.query(eq(collectionUri), any(), any<Bundle>(), isNull())
        } returns cursor

        val result = source(sdkInt = Build.VERSION_CODES.R).maxGeneration(MediaStore.VOLUME_EXTERNAL_PRIMARY)

        assertEquals(0L, result)
        verify(exactly = 1) { cursor.moveToFirst() }
        verify(exactly = 0) { cursor.getLong(any()) }
        verify(exactly = 1) { cursor.close() }
    }

    // #2318：API 30+ null 游标返回 0L。
    @Test
    fun `maxGeneration on API 30+ returns 0L on null cursor`() {
        every {
            resolver.query(eq(collectionUri), any(), any<Bundle>(), isNull())
        } returns null

        val result = source(sdkInt = Build.VERSION_CODES.R).maxGeneration(MediaStore.VOLUME_EXTERNAL_PRIMARY)

        assertEquals(0L, result)
        verify(exactly = 1) {
            resolver.query(eq(collectionUri), any(), any<Bundle>(), isNull())
        }
    }

    // #2318：API < 30 保持兼容路径，使用 DATE_MODIFIED DESC，不走 API 30+ Bundle 限条参数。
    @Test
    fun `maxGeneration on API below 30 keeps legacy query path with DATE_MODIFIED DESC`() {
        val cursor = mockk<Cursor>(relaxed = true)
        every { cursor.moveToFirst() } returns true
        every { cursor.getLong(0) } returns 1_700_000_000L

        val projectionSlot = slot<Array<String>>()
        val selectionSlot = slot<String>()
        val argsSlot = slot<Array<String>>()
        val sortSlot = slot<String>()
        every {
            resolver.query(
                eq(collectionUri),
                capture(projectionSlot),
                capture(selectionSlot),
                capture(argsSlot),
                capture(sortSlot),
            )
        } returns cursor

        val result = source(sdkInt = Build.VERSION_CODES.Q).maxGeneration(LEGACY_VOLUME)

        assertEquals(1_700_000_000L, result)
        assertArrayEquals(arrayOf(MediaStore.MediaColumns.DATE_MODIFIED), projectionSlot.captured)
        assertEquals("${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (?, ?)", selectionSlot.captured)
        assertArrayEquals(
            arrayOf(
                MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
                MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString(),
            ),
            argsSlot.captured,
        )
        assertEquals("${MediaStore.MediaColumns.DATE_MODIFIED} DESC", sortSlot.captured)
        verify(exactly = 1) { cursor.moveToFirst() }
        verify(exactly = 1) { cursor.getLong(0) }
        verify(exactly = 0) { cursor.moveToNext() }
        verify(exactly = 1) { cursor.close() }
        verify(exactly = 0) {
            resolver.query(any<Uri>(), any(), any<Bundle>(), any())
        }
    }

    // #2318：API < 30 空游标返回 0L 且关闭游标。
    @Test
    fun `maxGeneration on API below 30 returns 0L on empty cursor`() {
        val cursor = mockk<Cursor>(relaxed = true)
        every { cursor.moveToFirst() } returns false
        every {
            resolver.query(eq(collectionUri), any(), any<String>(), any<Array<String>>(), any<String>())
        } returns cursor

        val result = source(sdkInt = Build.VERSION_CODES.Q).maxGeneration(LEGACY_VOLUME)

        assertEquals(0L, result)
        verify(exactly = 1) { cursor.moveToFirst() }
        verify(exactly = 0) { cursor.getLong(any()) }
        verify(exactly = 1) { cursor.close() }
    }

    // #2318：API < 30 null 游标返回 0L。
    @Test
    fun `maxGeneration on API below 30 returns 0L on null cursor`() {
        every {
            resolver.query(eq(collectionUri), any(), any<String>(), any<Array<String>>(), any<String>())
        } returns null

        val result = source(sdkInt = Build.VERSION_CODES.Q).maxGeneration(LEGACY_VOLUME)

        assertEquals(0L, result)
        verify(exactly = 1) {
            resolver.query(eq(collectionUri), any(), any<String>(), any<Array<String>>(), any<String>())
        }
    }
}
