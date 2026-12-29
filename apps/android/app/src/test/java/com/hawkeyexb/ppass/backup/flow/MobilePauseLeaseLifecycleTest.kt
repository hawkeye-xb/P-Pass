// #2476：Android 真实原生库（libtransport）× IrohBlobsProviderBridge × NativeFlowDeliveryPort × FlowEngine
// 确定性行为与反证测试（TC-CORE-007、TC-CORE-008、TC-CORE-009）。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.FakeMedia
import com.hawkeyexb.ppass.backup.order.InMemoryOrderStore
import com.hawkeyexb.ppass.backup.order.LEGACY_VOLUME
import com.hawkeyexb.ppass.backup.order.MediaDetails
import com.hawkeyexb.ppass.backup.order.MediaSnapshot
import com.hawkeyexb.ppass.backup.order.MediaSnapshotSource
import com.hawkeyexb.ppass.backup.order.NewOrder
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.order.VolumeState
import com.hawkeyexb.ppass.ffi.CtrlClient
import com.hawkeyexb.ppass.ffi.CtrlConfig
import com.hawkeyexb.ppass.ffi.FetchCancel
import com.hawkeyexb.ppass.ffi.FetchProgress
import com.hawkeyexb.ppass.ffi.Provider
import com.hawkeyexb.ppass.proto.FLOW_SUPERSEDE_CAPABILITY
import com.hawkeyexb.ppass.proto.FlowCompletionReceipt
import com.hawkeyexb.ppass.proto.FlowFetchRequest
import com.hawkeyexb.ppass.proto.FlowStatusReply
import com.hawkeyexb.ppass.proto.FlowTupleRef
import com.hawkeyexb.ppass.transport.Pairing
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeFalse
import org.junit.Before
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class MobilePauseLeaseLifecycleTest {
    private lateinit var tempDir: File
    private lateinit var client: CtrlClient
    private lateinit var nativeProvider: AndroidNativeIrohBlobsProvider
    private lateinit var bridge: IrohBlobsProviderBridge
    private lateinit var desktopNodeId: String

    @Before
    fun setUp() {
        assumeFalse("host libtransport mobile-ffi requires unix", System.getProperty("os.name").startsWith("Windows"))
        tempDir = Files.createTempDirectory("ppass-2476-android-").toFile()
        client = CtrlClient.bind(
            CtrlConfig(
                secretKey = null,
                relayUrls = emptyList(),
                offline = true,
                bindTimeoutMs = 0UL,
            ),
        )
        desktopNodeId = client.nodeId()
        val rawProvider = Provider.newLoopback(File(tempDir, "provider").apply { mkdirs() }.absolutePath)
        nativeProvider = AndroidNativeIrohBlobsProvider(rawProvider)
        nativeProvider.setAllowedPeer(desktopNodeId)
        bridge = IrohBlobsProviderBridge(nativeProvider)
    }

    @After
    fun tearDown() {
        runCatching { client.shutdown() }
        runCatching { client.close() }
        runCatching { nativeProvider.close() }
        tempDir.deleteRecursively()
    }

    private fun writePayload(name: String, size: Int, seed: Int): File {
        val file = File(tempDir, name)
        val bytes = ByteArray(size) { i -> ((i * 31 + seed) and 0xff).toByte() }
        file.writeBytes(bytes)
        return file
    }

    private fun pullTicket(ticket: String): String {
        val scratch = File(tempDir, "scratch-${System.nanoTime()}").apply { mkdirs() }
        val dest = File(scratch, "pulled.bin")
        return client.fetchBlob(
            ticket = ticket,
            scratchDir = scratch.absolutePath,
            destPath = dest.absolutePath,
            stallMs = 8_000UL,
            progress = null,
            cancel = null,
        )
    }

    /**
     * TC-CORE-007（Android 真桥 + 真实原生库）：
     * 2 MiB 第 1 单首段后连续两次注入瞬时断流（触发真实 `bridge.pause(served)` 仅走 `stop_lease`，绝不 `revoke`），
     * 受控时钟跑满 `2s + 4s` 两段重试，复用原导入（原生导入次数恒为 1）经真实 `CtrlClient.fetchBlob` 拉完全部 2 MiB 确认，
     * 随后 64 KiB 第 2 单顺序确认，结束后原生导入引用归 0。
     */
    @Test
    fun `TC-CORE-007 2MiB retries across 2s and 4s reuse real native import and confirm with zero leaks`() = runTest {
        val file1 = writePayload("item1-2m.bin", 2 * 1024 * 1024, seed = 11)
        val file2 = writePayload("item2-64k.bin", 64 * 1024, seed = 22)

        val harness = RealAndroidFlowHarness(
            test = this,
            bridge = bridge,
            client = client,
            desktopNodeId = desktopNodeId,
            tempDir = tempDir,
            files = listOf(1L to file1, 2L to file2),
            pairingId = "pair-007",
        )
        // 第 1 单（2 MiB）连续注入 2 次瞬时路径断流，验证跑满 2s + 4s 后第 3 次成功复用原导入。
        harness.desktop.setTransientFailures(orderIndex = 1, count = 2)

        harness.trigger()

        assertEquals("必须精确跑满 2s + 4s 两段退避", listOf(2_000L, 4_000L), harness.sleeps)
        assertEquals("两次瞬断均应先拉取真实首段字节再中断", 2, harness.desktop.midStreamInterrupted.get())
        assertEquals("第 1 单 2 MiB 在 2s + 4s 重试期间原生导入次数必须恒为 1", 1, harness.importer.importCount(1L))
        assertEquals(1, harness.importer.importCount(2L))
        assertFalse(
            "全程不得出现 NotImported：${harness.logs}",
            harness.logs.any { it.contains("NotImported") || it.contains("not imported") },
        )

        val o1 = harness.store.currentForMedia(1L)!!
        val o2 = harness.store.currentForMedia(2L)!!
        assertEquals(OrderState.CONFIRMED, o1.state)
        assertEquals(OrderState.CONFIRMED, o2.state)
        assertEquals("短重试不得增加订单失败次数", 0, o1.attempts)
        assertEquals("短重试不得增加订单失败次数", 0, o2.attempts)
        assertEquals(2 * 1024 * 1024L, harness.desktop.pulledSizeBySeq[o1.id])
        assertEquals(64 * 1024L, harness.desktop.pulledSizeBySeq[o2.id])
        assertEquals("全部确认后原生导入引用必须归 0", 0L, bridge.totalHeldImports())
        harness.close()
    }

    /**
     * TC-CORE-008（Android 真桥）：
     * 同配对预约防抢槽（进 FFI 前被 B 取代零发布）、A 迟到按自身 `leaseGen` 调用 `pause` 绝不碰 B、
     * 精准代次 `pause(servedB)` 清槽后 `transferStatus(servedB)` 返回 `TransferStatus.NoLease`。
     */
    @Test
    fun `TC-CORE-008 reservation fencing and generation-checked pause protect active B`() {
        val fileA = writePayload("a.bin", 64 * 1024, seed = 31)
        val fileB = writePayload("b.bin", 64 * 1024, seed = 32)
        val epoch = bridge.currentRevokeEpoch()

        val impA = bridge.importMedia(null, fileA, epoch)
        val impB = bridge.importMedia(null, fileB, epoch)
        val leaseA = ProviderLease(1L, leaseTokenFor(1L), impA.contentHash, impA.importId, impA.revokeEpoch)
        val leaseB = ProviderLease(2L, leaseTokenFor(2L), impB.contentHash, impB.importId, impB.revokeEpoch)

        // 1) A 预领预约但在进 FFI 前被同配对 B 取代
        val resA = bridge.beginServeReservation()
        val resB = bridge.beginServeReservation()
        val servedB = bridge.serve(leaseB, resB)
        assertEquals(impB.contentHash, pullTicket(servedB.ticket))

        var staleThrown = false
        try {
            bridge.serve(leaseA, resA)
        } catch (_: ServeReservationStaleException) {
            staleThrown = true
        }
        assertTrue("被 B 取代的预约 A 必须抛 ServeReservationStaleException", staleThrown)
        // B 未受影响，仍可继续读取
        assertEquals(impB.contentHash, pullTicket(servedB.ticket))

        // 2) A 发布后被 B2 取代，A 迟到调用 pause(servedA) 绝不碰 B2
        val servedA = bridge.serve(leaseA, bridge.beginServeReservation())
        val servedB2 = bridge.serve(leaseB, bridge.beginServeReservation())
        assertTrue(servedB2.leaseGen > servedA.leaseGen)
        bridge.pause(servedA)
        assertNotEquals(TransferStatus.NoLease, bridge.transferStatus(servedB2))
        assertEquals(impB.contentHash, pullTicket(servedB2.ticket))

        // 3) 精准代次 pause(servedB2) 清槽后快照返回 NoLease
        bridge.pause(servedB2)
        assertEquals(TransferStatus.NoLease, bridge.transferStatus(servedB2))

        bridge.release(impA.handle)
        bridge.release(impB.handle)
        assertEquals(0L, bridge.totalHeldImports())
    }

    /**
     * TC-CORE-009（Android 真桥）：
     * 1) 同电脑重配复用键纳入 `pairingId`，旧条目已选中未进 importer 时跨同电脑重配零打开、零入表、不重领代次、不增失败，新配对正常；
     * 2) 原生导入成功但在 `withContext(io)` 恢复至外层单写者之前协程取消：本次 `importId` 引用立刻归 0，且同 hash 另一活跃持有者仍可读；
     * 3) 全退出边（回执失配、`PathFailure` 耗尽、`PeerFailure`、`PairingLost`、`NeedsUpdate`）离开作用域后原生引用全部归 0。
     */
    @Test
    fun `TC-CORE-009 same-desktop repair fencing, io-handoff cancel release, and all exit paths`() = runTest {
        // --- Part 0: 运行时复用键必须区分同台电脑重配 ---
        assertNotEquals(
            "同台电脑不同 pairingId 的运行时复用键必须不同",
            flowRuntimeOwnerKey(desktopNodeId, "pair-old"),
            flowRuntimeOwnerKey(desktopNodeId, "pair-new"),
        )

        // --- Part 1: 旧条目已选中但尚未进入 importer 时跨同电脑重配 ---
        val file1 = writePayload("repair.bin", 128 * 1024, seed = 41)
        val harness = RealAndroidFlowHarness(
            test = this,
            bridge = bridge,
            client = client,
            desktopNodeId = desktopNodeId,
            tempDir = tempDir,
            files = listOf(1L to file1),
            pairingId = "pair-old",
        )
        harness.media.beforeLookupReturn = {
            // 模拟同台电脑断开 revoke 并以新 pairingId 重配
            nativeProvider.revoke()
            val newEpoch = bridge.currentRevokeEpoch()
            harness.currentPairingId.set(PairingId("pair-new"))
            harness.currentOwnership.set(ImportOwnershipToken(PairingId("pair-new"), newEpoch))
        }

        harness.trigger()

        assertEquals("过期代次在入口即拒，绝不打开源文件", 0, harness.importer.openedCount.get())
        assertEquals("首次报 RevokedEpoch 后绝不重试、绝不重领代次", 1, harness.importer.importCalls.get())
        assertNull("代次过期退出不得建失败行或增失败计数", harness.store.currentForMedia(1L))
        assertEquals("旧导入零入表", 0L, bridge.totalHeldImports())

        // 重配后的新轮次（pair-new）正常导入并供数确认
        harness.media.beforeLookupReturn = null
        harness.trigger(TriggerReason.PAIRING_REPAIRED)
        val confirmed = harness.store.currentForMedia(1L)!!
        assertEquals(OrderState.CONFIRMED, confirmed.state)
        assertEquals(0, confirmed.attempts)
        assertEquals(0L, bridge.totalHeldImports())
        harness.close()

        // --- Part 2: Android 原生导入成功但在 withContext(io) 恢复至外层前协程取消 ---
        // 先建立一个同 hash 的另一活跃持有者 holderA，确保取消释放仅摘除本次 importId，绝不误伤 holderA。
        val sharedFile = writePayload("shared-cancel.bin", 128 * 1024, seed = 55)
        val currentEpoch = bridge.currentRevokeEpoch()
        val holderA = bridge.importMedia(null, sharedFile, currentEpoch)
        assertEquals(1L, bridge.heldImportCount(holderA.contentHash))

        // 使用真实后台线程池作为 io dispatcher，在 doImport() 刚完成真实原生导入并即将返回给 withContext(io) 时
        // 由外层取消 scope，使 withContext(io) 切回外层单写者时抛 CancellationException 丢弃返回值。
        val ioExecutor = Executors.newSingleThreadExecutor()
        val ioDispatcher = ioExecutor.asCoroutineDispatcher()
        val writerExecutor = Executors.newSingleThreadExecutor()
        val writerDispatcher = writerExecutor.asCoroutineDispatcher()
        val importedInsideIo = CountDownLatch(1)
        val cancelledFromOuter = CountDownLatch(1)
        try {
            val cancelHarness = RealAndroidFlowHarness(
                test = this,
                bridge = bridge,
                client = client,
                desktopNodeId = desktopNodeId,
                tempDir = tempDir,
                files = listOf(10L to sharedFile),
                pairingId = "pair-cancel",
                writerOverride = writerDispatcher,
                ioOverride = ioDispatcher,
                onAfterNativeImportInIo = {
                    // 原生导入已经真实入表（此时 heldImportCount == 2），通知外层立即取消并等待取消信号落地后再返回！
                    importedInsideIo.countDown()
                    assertTrue(cancelledFromOuter.await(5, TimeUnit.SECONDS))
                },
            )
            cancelHarness.engine.start()
            cancelHarness.engine.trigger(TriggerReason.MEDIA_CHANGE)

            assertTrue("io 线程应完成原生导入并触发门闩", importedInsideIo.await(5, TimeUnit.SECONDS))
            assertEquals("取消前同 hash 应有 2 个独立持有者", 2L, bridge.heldImportCount(holderA.contentHash))

            // 立刻取消外层引擎作用域，然后放行 io 线程返回——withContext(io) 切回外层时必抛 CancellationException！
            cancelHarness.scope.cancel()
            cancelledFromOuter.countDown()

            // 等待 NonCancellable 兜底释放落定（无固定 sleep，用短边界轮询）
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (bridge.heldImportCount(holderA.contentHash) != 1L && System.nanoTime() < deadline) {
                Thread.yield()
            }
            assertEquals(
                "withContext(io) 切回前取消必须立刻精确释放本次 importId，计数回落为 1（保留 holderA）",
                1L,
                bridge.heldImportCount(holderA.contentHash),
            )
            // 验证 holderA 仍可正常供数并读出完整字节！
            val leaseA = ProviderLease(99L, leaseTokenFor(99L), holderA.contentHash, holderA.importId, holderA.revokeEpoch)
            val servedA = bridge.serve(leaseA, bridge.beginServeReservation())
            assertEquals(holderA.contentHash, pullTicket(servedA.ticket))
            bridge.pause(servedA)
            bridge.release(holderA.handle)
            assertEquals(0L, bridge.totalHeldImports())
        } finally {
            writerDispatcher.close()
            writerExecutor.shutdownNow()
            ioDispatcher.close()
            ioExecutor.shutdownNow()
        }

        // --- Part 3: 全退出边（回执失配、pathFailure 耗尽、peerFailure、pairingLost、needsUpdate）均释放原生句柄 ---
        val exitModes = listOf(
            "receipt-mismatch" to DesktopMode.BAD_RECEIPT,
            "path-exhausted" to DesktopMode.ALWAYS_PATH_ERROR,
            "peer-storage-full" to DesktopMode.REJECT("storage_full"),
            "pairing-lost" to DesktopMode.REJECT("not_paired"),
            "needs-update" to DesktopMode.REJECT("desktop_outdated"),
        )
        for ((idx, pair) in exitModes.withIndex()) {
            val (tag, mode) = pair
            val f = writePayload("exit-$tag.bin", 64 * 1024, seed = 60 + idx)
            val subHarness = RealAndroidFlowHarness(
                test = this,
                bridge = bridge,
                client = client,
                desktopNodeId = desktopNodeId,
                tempDir = tempDir,
                files = listOf(100L + idx to f),
                pairingId = "pair-exit-$idx",
            )
            subHarness.desktop.mode = mode
            subHarness.trigger()
            assertTrue("退出路径 $tag 必须先完成导入再验证释放", subHarness.importer.importCalls.get() >= 1)
            assertTrue("退出路径 $tag 必须真正执行 offer 分支再验证释放", subHarness.desktop.offerCalls.get() >= 1)
            val orderAfterExit = subHarness.store.currentForMedia(100L + idx)
            assertNotEquals("退出路径 $tag 不应误判为 CONFIRMED", OrderState.CONFIRMED, orderAfterExit?.state)
            assertEquals("退出路径 $tag 后原生导入引用必须归 0", 0L, bridge.totalHeldImports())
            subHarness.close()
        }
    }

    /**
     * #2476 盲审回归反证（processUpgrade serve io-handoff）：
     * `processUpgrade` 内 `importer.serve(...)` 在 `io` 线程已真实发布新 `leaseGen`，
     * 在 `withContext(io)` 切回外层单写者之前协程被取消，切回时抛 `CancellationException` 丢弃返回值；
     * 必须在 `NonCancellable` 清理中按该精确 `leaseGen` 调 `pause(served)` 使槽位回到 `NoLease`，同时外层 `withHeldImport` 释放原生导入句柄。
     */
    @Test
    fun `TC-CORE-009 processUpgrade serve io-handoff cancellation pauses exact leaseGen`() = runTest {
        val upgradeFile = writePayload("upgrade-cancel.bin", 64 * 1024, seed = 77)
        val ioExecutor = Executors.newSingleThreadExecutor()
        val ioDispatcher = ioExecutor.asCoroutineDispatcher()
        val writerExecutor = Executors.newSingleThreadExecutor()
        val writerDispatcher = writerExecutor.asCoroutineDispatcher()
        val servedInsideIo = CountDownLatch(1)
        val cancelledFromOuter = CountDownLatch(1)
        val publishedLease = AtomicReference<ServedProviderLease?>(null)
        val supersedeCalls = AtomicInteger(0)
        try {
            val upgradeHarness = RealAndroidFlowHarness(
                test = this,
                bridge = bridge,
                client = client,
                desktopNodeId = desktopNodeId,
                tempDir = tempDir,
                files = listOf(20L to upgradeFile),
                pairingId = "pair-upgrade-cancel",
                writerOverride = writerDispatcher,
                ioOverride = ioDispatcher,
                locationReadable = { true },
                capabilities = setOf(FLOW_SUPERSEDE_CAPABILITY),
                supersede = SupersedeClient { _, _, _, _ ->
                    supersedeCalls.incrementAndGet()
                    SupersedeOutcome.Replaced
                },
                onAfterNativeServeInIo = { served ->
                    publishedLease.set(served)
                    assertNotEquals(
                        "取消前原生槽位必须已发布该 leaseGen",
                        TransferStatus.NoLease,
                        bridge.transferStatus(served),
                    )
                    servedInsideIo.countDown()
                    assertTrue(cancelledFromOuter.await(5, TimeUnit.SECONDS))
                },
            )
            // 预置一条已确认但 locationRedacted=true 的旧单，并将游标推进到 1/20 使唯一待办为 WorkItem.Upgrade。
            upgradeHarness.store.insert(
                NewOrder(
                    mediaId = 20L,
                    sourceVersion = "1:${upgradeFile.length()}",
                    bucketId = 7L,
                    contentHash = "11".repeat(32),
                    state = OrderState.CONFIRMED,
                    pairingId = "pair-upgrade-cancel",
                    locationRedacted = true,
                    dateAddedSec = 1_700_000_000L,
                ),
            )
            upgradeHarness.store.saveVolumeState(VolumeState(LEGACY_VOLUME, 1L, 20L, "v1"))
            upgradeHarness.store.advanceScan(20L)

            upgradeHarness.engine.start()
            upgradeHarness.engine.trigger(TriggerReason.MEDIA_CHANGE)

            assertTrue("io 线程应完成原生 serve 并触发门闩", servedInsideIo.await(5, TimeUnit.SECONDS))
            val served = publishedLease.get()!!
            assertNotEquals(TransferStatus.NoLease, bridge.transferStatus(served))

            // 取消外层作用域后再放行 io 线程返回——withContext(io) 切回单写者时抛 CancellationException 丢弃返回值。
            upgradeHarness.scope.cancel()
            cancelledFromOuter.countDown()

            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (
                (bridge.transferStatus(served) != TransferStatus.NoLease || bridge.totalHeldImports() != 0L) &&
                System.nanoTime() < deadline
            ) {
                Thread.yield()
            }
            assertEquals(
                "processUpgrade 在 withContext(io) 切回前取消必须立刻按精确 leaseGen pause 清槽",
                TransferStatus.NoLease,
                bridge.transferStatus(served),
            )
            assertEquals("取消后外层 withHeldImport 必须同步归零原生导入引用", 0L, bridge.totalHeldImports())
            assertEquals("取消发生在 serve 切回边界，不得继续发出 supersede", 0, supersedeCalls.get())
        } finally {
            writerDispatcher.close()
            writerExecutor.shutdownNow()
            ioDispatcher.close()
            ioExecutor.shutdownNow()
        }
    }
}

private sealed interface DesktopMode {
    data object NORMAL : DesktopMode
    data object BAD_RECEIPT : DesktopMode
    data object ALWAYS_PATH_ERROR : DesktopMode
    data class REJECT(val reason: String) : DesktopMode
}

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
private class RealAndroidFlowHarness(
    private val test: TestScope,
    private val bridge: IrohBlobsProviderBridge,
    private val client: CtrlClient,
    private val desktopNodeId: String,
    private val tempDir: File,
    files: List<Pair<Long, File>>,
    pairingId: String,
    writerOverride: kotlinx.coroutines.CoroutineDispatcher? = null,
    ioOverride: kotlinx.coroutines.CoroutineDispatcher? = null,
    onAfterNativeImportInIo: (() -> Unit)? = null,
    onAfterNativeServeInIo: ((ServedProviderLease) -> Unit)? = null,
    locationReadable: () -> Boolean = { false },
    capabilities: Set<String> = emptySet(),
    supersede: SupersedeClient? = null,
) {
    val dispatcher = writerOverride ?: StandardTestDispatcher(test.testScheduler)
    val scope = CoroutineScope(SupervisorJob() + dispatcher)
    val store = InMemoryOrderStore { 1_000L }
    val logs = mutableListOf<String>()
    val sleeps = mutableListOf<Long>()
    val currentPairingId = AtomicReference<PairingId?>(PairingId(pairingId))
    val currentOwnership = AtomicReference<ImportOwnershipToken?>(
        ImportOwnershipToken(PairingId(pairingId), bridge.currentRevokeEpoch()),
    )
    val media = ScriptedAndroidMediaSource(files)
    val importer = RealNativeAndroidFileImporter(
        bridge = bridge,
        filesById = files.toMap(),
        onAfterNativeImportInIo = onAfterNativeImportInIo,
        onAfterNativeServeInIo = onAfterNativeServeInIo,
    )
    val desktop = RealPullingAndroidDesktop(client, tempDir)
    val control = FakeControl()
    val foreground = FakeForeground(control)
    val scheduler = FakeScheduler()

    private val delivery = NativeFlowDeliveryPort(
        bridge = bridge,
        pairing = {
            currentPairingId.get()?.let { pid ->
                Pairing(
                    daemonNodeId = desktopNodeId,
                    daemonAddrToken = "unused",
                    storageDeviceName = "TestMac",
                    pairingId = pid.value,
                )
            }
        },
        desktopFor = { desktop },
        subscribe = { _, onConnected, _ ->
            onConnected()
            awaitCancellation()
        },
        cancelTuple = { _, _ -> },
        serve = { lease, _, reservationId -> importer.serve(lease, reservationId) },
        log = FlowLogger { logs += it },
        clock = { test.testScheduler.currentTime },
        sideEffects = CoroutineScope(SupervisorJob() + dispatcher),
    )

    val engine = FlowEngine(
        store = store,
        media = media,
        importer = importer,
        delivery = delivery,
        probe = DesktopProbe {
            if (currentPairingId.get() == null) ProbeResult.PairingLost else ProbeResult.Reachable(capabilities = capabilities)
        },
        presence = RemotePresence { emptySet() },
        foreground = foreground,
        scheduler = scheduler,
        control = control,
        conditions = { Conditions(paired = currentPairingId.get() != null) },
        syncScope = { null },
        inScope = { _, _, _ -> true },
        pairingId = { currentPairingId.get() },
        scope = scope,
        io = ioOverride ?: dispatcher,
        importOwnership = { pid -> currentOwnership.get()?.takeIf { it.pairingId == pid } },
        log = FlowLogger { logs += it },
        clock = { 1_000L },
        monotonicClock = { test.testScheduler.currentTime },
        locationReadable = locationReadable,
        supersede = supersede,
        delayMs = { ms -> sleeps += ms },
    )

    init {
        store.saveVolumeState(VolumeState(LEGACY_VOLUME, 0L, 0L, "v1"))
    }

    fun trigger(reason: TriggerReason = TriggerReason.MEDIA_CHANGE) {
        engine.start()
        test.testScheduler.advanceUntilIdle()
        engine.trigger(reason)
        test.testScheduler.advanceUntilIdle()
    }

    fun close() {
        scope.cancel()
    }
}

private class ScriptedAndroidMediaSource(
    files: List<Pair<Long, File>>,
) : MediaSnapshotSource {
    private val items: List<Pair<MediaSnapshot, MediaDetails>> = files.mapIndexed { idx, (id, file) ->
        val size = file.length()
        val snap = MediaSnapshot(mediaId = id, sourceVersion = "1:$size", bucketId = 7L, generation = (idx + 1).toLong(), volumeName = LEGACY_VOLUME)
        val details = MediaDetails(snap, "content://test/$id", file.name, "application/octet-stream", size, 1_700_000_000_000L + idx)
        snap to details
    }

    @Volatile
    var beforeLookupReturn: (() -> Unit)? = null

    override fun <R> readInScope(afterId: Long, block: (Sequence<MediaSnapshot>) -> R): R =
        block(items.map { it.first }.filter { it.mediaId > afterId }.sortedBy { it.mediaId }.asSequence())

    override fun <R> readChangedSince(volumeName: String, afterGeneration: Long, afterMediaId: Long, block: (Sequence<MediaSnapshot>) -> R): R =
        block(
            items.map { it.first }
                .filter { it.generation > afterGeneration || (it.generation == afterGeneration && it.mediaId > afterMediaId) }
                .asSequence(),
        )

    override fun maxGeneration(volumeName: String): Long = items.maxOfOrNull { it.first.generation } ?: 0L
    override val preciseGeneration: Boolean = true
    override fun volumeNames(): List<String> = listOf(LEGACY_VOLUME)
    override fun volumeVersions(): Map<String, String> = mapOf(LEGACY_VOLUME to "v1")
    override fun lookup(mediaId: Long): MediaDetails? {
        beforeLookupReturn?.invoke()
        return items.firstOrNull { it.first.mediaId == mediaId }?.second
    }
    override fun existingIds(mediaIds: Collection<Long>): Set<Long> =
        mediaIds.filterTo(mutableSetOf()) { id -> items.any { it.first.mediaId == id } }
}

private class RealNativeAndroidFileImporter(
    private val bridge: IrohBlobsProviderBridge,
    private val filesById: Map<Long, File>,
    private val onAfterNativeImportInIo: (() -> Unit)? = null,
    private val onAfterNativeServeInIo: ((ServedProviderLease) -> Unit)? = null,
) : MediaImporter {
    private val counts = mutableMapOf<Long, Int>()
    val importCalls = AtomicInteger(0)
    val openedCount = AtomicInteger(0)

    fun importCount(mediaId: Long): Int = synchronized(counts) { counts[mediaId] ?: 0 }

    override fun import(
        mediaId: Long,
        contentUri: String,
        dataPath: String?,
        ownership: ImportOwnershipToken,
    ): ImportResult {
        importCalls.incrementAndGet()
        synchronized(counts) { counts[mediaId] = (counts[mediaId] ?: 0) + 1 }
        if (bridge.currentRevokeEpoch() != ownership.expectedEpoch) {
            return ImportResult.RevokedEpoch
        }
        val file = filesById[mediaId] ?: return ImportResult.SourceMissing
        val imported = try {
            bridge.importMedia(null, file, ownership.expectedEpoch)
        } catch (_: RevokedEpochException) {
            return ImportResult.RevokedEpoch
        }
        openedCount.incrementAndGet()
        onAfterNativeImportInIo?.invoke()
        return ImportResult.Imported(
            contentHash = imported.contentHash,
            sizeBytes = imported.sizeBytes,
            byReference = imported.byReference,
            importId = imported.importId,
            revokeEpoch = imported.revokeEpoch,
        )
    }

    override fun beginServeReservation(): Long = bridge.beginServeReservation()
    override fun cancelServeReservation(reservationId: Long) = bridge.cancelServeReservation(reservationId)
    override fun serve(lease: ProviderLease, reservationId: Long): ServedProviderLease =
        bridge.serve(lease, reservationId).also { onAfterNativeServeInIo?.invoke(it) }
    override fun pause(served: ServedProviderLease) = bridge.pause(served)
    override fun release(handle: ImportHandle) = bridge.release(handle)
}

private class RealPullingAndroidDesktop(
    private val client: CtrlClient,
    private val tempDir: File,
) : FlowReceiptClient {
    var mode: DesktopMode = DesktopMode.NORMAL
    private val seqToIndex = mutableMapOf<Long, Int>()
    private val transientRemaining = mutableMapOf<Int, Int>()
    val pulledSizeBySeq = mutableMapOf<Long, Long>()
    val offerCalls = AtomicInteger(0)
    val midStreamInterrupted = AtomicInteger(0)

    fun setTransientFailures(orderIndex: Int, count: Int) {
        transientRemaining[orderIndex] = count
    }

    override suspend fun currentPairingId(): String = "pair"

    override suspend fun offer(request: FlowFetchRequest): FlowStatusReply {
        offerCalls.incrementAndGet()
        val idx = seqToIndex.getOrPut(request.queueSequence) { seqToIndex.size + 1 }
        val rem = transientRemaining[idx] ?: 0
        if (rem > 0) {
            transientRemaining[idx] = rem - 1
            // 先通过真实 iroh-blobs 拉取收到首段字节，再取消在飞拉取并抛网络中断，覆盖拉取进行中的暂停与重试。
            val scratch = File(tempDir, "mid-drop-${System.nanoTime()}").apply { mkdirs() }
            val dest = File(scratch, "partial.bin")
            val cancel = FetchCancel()
            val sawFirstBytes = AtomicBoolean(false)
            try {
                client.fetchBlob(
                    ticket = request.provider,
                    scratchDir = scratch.absolutePath,
                    destPath = dest.absolutePath,
                    stallMs = 8_000UL,
                    progress = object : FetchProgress {
                        override fun onBytes(bytes: ULong) {
                            if (bytes > 0UL && sawFirstBytes.compareAndSet(false, true)) {
                                cancel.cancel()
                            }
                        }
                    },
                    cancel = cancel,
                )
            } catch (_: Exception) {
                // 取消后 fetchBlob 抛出预期中断错误
            } finally {
                runCatching { cancel.close() }
            }
            assertTrue("断流前必须先从真实 provider 收到首段字节", sawFirstBytes.get())
            midStreamInterrupted.incrementAndGet()
            throw IOException("injected mid-stream network drop after first bytes")
        }
        return when (val m = mode) {
            DesktopMode.ALWAYS_PATH_ERROR -> throw IOException("persistent network drop")
            is DesktopMode.REJECT -> throw DesktopRejectedException(m.reason, "flow.offer")
            DesktopMode.BAD_RECEIPT -> FlowStatusReply(
                state = "completed",
                receipt = FlowCompletionReceipt(
                    queueSequence = request.queueSequence,
                    receiptId = "bad-rcpt",
                    pairingId = request.pairingId,
                    leaseToken = request.leaseToken,
                    contentHash = "00".repeat(32),
                ),
            )
            DesktopMode.NORMAL -> {
                val scratch = File(tempDir, "pull-${System.nanoTime()}").apply { mkdirs() }
                val dest = File(scratch, "pulled.bin")
                val pulledHash = client.fetchBlob(
                    ticket = request.provider,
                    scratchDir = scratch.absolutePath,
                    destPath = dest.absolutePath,
                    stallMs = 8_000UL,
                    progress = null,
                    cancel = null,
                )
                assertEquals(request.contentHash, pulledHash)
                pulledSizeBySeq[request.queueSequence] = dest.length()
                FlowStatusReply(
                    state = "completed",
                    receipt = FlowCompletionReceipt(
                        queueSequence = request.queueSequence,
                        receiptId = "rcpt-${request.queueSequence}",
                        pairingId = request.pairingId,
                        leaseToken = request.leaseToken,
                        contentHash = pulledHash,
                    ),
                )
            }
        }
    }

    override suspend fun status(tuple: FlowTupleRef): FlowStatusReply = FlowStatusReply(state = "active")
    override suspend fun suspendFetch(tuple: FlowTupleRef) = Unit
}
