// #1732 / M3 PR-3：释放 / 恢复 / 存回后再次扫描 0 字节重读与 0 数据面重传（INV-7）。
package com.hawkeyexb.ppass.backup.cleanup

import com.hawkeyexb.ppass.backup.HashCache
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.hashCacheKey
import com.hawkeyexb.ppass.backup.hashWithCache
import com.hawkeyexb.ppass.backup.flow.Rig
import com.hawkeyexb.ppass.backup.flow.TriggerReason
import com.hawkeyexb.ppass.backup.order.GenerationAdvance
import com.hawkeyexb.ppass.backup.order.LEGACY_VOLUME
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.recordSavedHashForResult
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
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
        // 走生产写回入口（读盘 → 合并 → flush），而不是在测试里手工调用底层 helper。
        recordSavedHashForResult(
            cacheFile = file,
            hash = hash.uppercase(),
            uri = uri,
            sdkInt = 30,
            generationModified = 7L,
            dateModified = 100L,
            size = 4096L,
        )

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
        val file = tmp.newFile("hash-cache-legacy.json")
        recordSavedHashForResult(
            cacheFile = file,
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
        assertEquals(hash, HashCache(file).get(key))
    }

    @Test
    fun `flow engine restore clears sourceMissing and sends zero data bytes`() = runTest {
        val rig = Rig(this)
        val photo = rig.photo(1, generation = 1, content = "restore-me")
        rig.order(photo, OrderState.CONFIRMED)
        rig.store.advanceGeneration(GenerationAdvance(LEGACY_VOLUME, 1))

        rig.trigger(TriggerReason.APP_FOREGROUND)
        assertFalse(rig.store.currentForMedia(1L)!!.sourceMissing)

        // 移入回收站期间：对账轮把订单标成 sourceMissing，且不产生任何数据面发送。
        rig.media.remove(1L)
        rig.trigger(TriggerReason.APP_FOREGROUND)
        assertTrue("移入回收站后订单必须标记 sourceMissing", rig.store.currentForMedia(1L)!!.sourceMissing)
        val bytesAfterTrash = rig.delivery.sentBytes

        // 30 天内从回收站恢复（_id 不变）：对账轮必须清回 sourceMissing，数据面仍为 0 字节。
        rig.media.put(photo)
        rig.trigger(TriggerReason.APP_FOREGROUND)
        assertFalse(
            "恢复后订单 sourceMissing 必须被对账轮正确清除",
            rig.store.currentForMedia(1L)!!.sourceMissing,
        )
        assertEquals(OrderState.CONFIRMED, rig.state(1L))
        assertEquals("恢复闭环不得产生任何数据面发送", bytesAfterTrash, rig.delivery.sentBytes)
        rig.close()
    }

    @Test
    fun `flow engine scan after save-back hits desktop content dedup with zero data bytes`() = runTest {
        val rig = Rig(this)
        val original = rig.photo(1, generation = 1, content = "same-content")
        rig.order(original, OrderState.CONFIRMED)
        rig.store.advanceGeneration(GenerationAdvance(LEGACY_VOLUME, 1))

        // 存回相册后以新 _ID / 新 generation 再次出现：内容 hash 与桌面已有副本相同。
        val savedBack = rig.photo(2, generation = 5, content = "same-content")
        rig.delivery.alreadyOnDesktop += savedBack.hash
        rig.trigger(TriggerReason.MEDIA_CHANGE)

        assertEquals(listOf(2L), rig.delivery.deliveredMediaIds)
        assertEquals(OrderState.CONFIRMED, rig.state(2L))
        assertEquals("命中 flow.offer 内容去重时数据面发送字节必须为 0", 0L, rig.delivery.sentBytes)
        rig.close()
    }
}
