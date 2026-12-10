// #1732 / M3 PR-3：释放 / 恢复 / 存回后再次扫描 0 字节重读与 0 数据面重传（INV-7）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.HashCache
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.hashCacheKey
import com.hawkeyexb.ppass.backup.hashWithCache
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.recordSavedHashInCache
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CleanupZeroReuploadTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val hash = "ab".repeat(32)
    private val uri = "content://media/external/images/media/42"

    private fun order(sourceMissing: Boolean) = Order(
        id = 1L,
        mediaId = 42L,
        sourceVersion = "100:4096",
        bucketId = 10L,
        contentHash = hash,
        state = OrderState.CONFIRMED,
        attempts = 0,
        pairingId = "pair",
        createdAtMs = 0L,
        updatedAtMs = 0L,
        sourceMissing = sourceMissing,
    )

    @Test
    fun `saved hash write-back uses the scanner key so a rescan reads zero bytes`() {
        val file = tmp.newFile("hash-cache.json")
        val cache = HashCache(file)
        recordSavedHashInCache(
            cache = cache,
            hash = hash.uppercase(),
            uri = uri,
            sdkInt = 30,
            generationModified = 7L,
            dateModified = 100L,
            size = 4096L,
        )
        cache.flush()

        val scannerKey = hashCacheKey(
            uri = uri,
            generation = 7L,
            dateModified = 100L,
            bytes = 4096L,
            api30Plus = true,
        )
        val reloaded = HashCache(file)
        assertEquals("存回的新 uri 必须持久化到同一扫描 key", hash, reloaded.get(scannerKey))

        var bytesRead = 0
        val reused = hashWithCache(reloaded, scannerKey) {
            bytesRead += 1
            error("rescan must not re-read the saved file")
        }
        assertEquals(hash, reused)
        assertEquals("再次扫描读取字节数必须为 0", 0, bytesRead)
    }

    @Test
    fun `released asset leaves the offer index and restore reuses the same hash`() {
        assertNull(
            "释放后 sourceMissing 必须让本机直读索引立即排除该 hash",
            LocalSourceIndex.of(sequenceOf(order(sourceMissing = true))).find(hash),
        )

        val restored = LocalSourceIndex.of(sequenceOf(order(sourceMissing = false)))
        assertNotNull("从回收站恢复后清回 sourceMissing，同一 contentHash 重新可用", restored.find(hash))
        assertEquals(hash, restored.find(hash)?.let { hash })
    }

    @Test
    fun `api 29 write-back key uses date modified and size`() {
        val cache = HashCache(tmp.newFile("hash-cache-legacy.json"))
        recordSavedHashInCache(
            cache = cache,
            hash = hash,
            uri = "file:///storage/emulated/0/Pictures/P-Pass/x.jpg",
            sdkInt = 28,
            generationModified = 0L,
            dateModified = 123L,
            size = 88L,
        )
        val key = hashCacheKey(
            uri = "file:///storage/emulated/0/Pictures/P-Pass/x.jpg",
            generation = 0L,
            dateModified = 123L,
            bytes = 88L,
            api30Plus = false,
        )
        assertEquals(hash, cache.get(key))
    }
}
