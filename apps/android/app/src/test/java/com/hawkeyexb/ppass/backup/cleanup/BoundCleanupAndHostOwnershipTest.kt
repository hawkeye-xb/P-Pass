// #2478 (2478-B)：Android 强绑定逐批复核、宿主独立注册键、预登记终检与崩溃隔离确定性行为测试。
// 覆盖 TC-CORE-048 / 049 / 050 / 053、T4、INV-2478-1..4（零固定 sleep，零源码字符串假测）。
package com.hawkeyexb.ppass.backup.cleanup

import android.app.Activity
import android.content.Context
import com.hawkeyexb.ppass.backup.LocalLibraryPort
import com.hawkeyexb.ppass.backup.SavedToGalleryStore
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.ASSET_VERIFY_PRESENT_BOUND_V1
import com.hawkeyexb.ppass.proto.ASSET_VERIFY_PRESENT_V1
import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.Hello
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.Resp
import com.hawkeyexb.ppass.proto.VerifyBinding
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PeerAddrParts
import com.hawkeyexb.ppass.transport.toToken
import io.mockk.coEvery
import io.mockk.every
import io.mockk.mockk
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class BoundCleanupAndHostOwnershipTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val bindingA = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    private val bindingOtherRoot = bindingA.copy(rootFingerprint = "bb".repeat(32))
    private val bindingOtherDaemon = bindingA.copy(daemonInstanceId = "11223344556677881122334455667788")

    private fun hash(i: Int): String = i.toString(16).padStart(64, '0')

    private fun candidate(
        id: Long,
        version: String = "100:4096",
        bytes: Long = 4096L,
        companionHash: String? = null,
    ) = CleanupCandidate(
        mediaId = id,
        bucketId = 10L,
        uri = "content://media/external/images/media/$id",
        contentHash = hash(id.toInt()),
        bytes = bytes,
        sourceVersion = version,
        protectAnchorMs = 1_000L,
        takenAtMs = 1_000L,
        isFavorite = false,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
        companionHash = companionHash,
    )

    private class FakeTrashHost : TrashActivityResultHost<String> {
        val registeredKeys = mutableListOf<String>()
        val activeCallbacks = LinkedHashMap<String, (Int) -> Unit>()
        val launchedKeys = mutableListOf<String>()
        var launchCount = 0

        override fun register(
            key: String,
            onResult: (resultCode: Int) -> Unit,
        ): RegisteredTrashHandle<String> {
            registeredKeys += key
            activeCallbacks[key] = onResult
            return object : RegisteredTrashHandle<String> {
                override fun launch(request: String) {
                    launchCount++
                    launchedKeys += key
                }

                override fun unregister() {
                    activeCallbacks.remove(key)
                }
            }
        }

        fun deliver(key: String, resultCode: Int): Boolean {
            val cb = activeCallbacks[key] ?: return false
            cb(resultCode)
            return true
        }
    }

    // ── TC-CORE-048 / INV-2478-3: 旧桌面缺 bound.v1 禁用释放 & 实时重读 PairingStore ──

    @Test
    fun `tc_core_048 legacy desktop without bound v1 fails closed with capability missing`() = runTest {
        val appContext = mockk<Context>(relaxed = true)
        every { appContext.applicationContext } returns appContext
        every { appContext.filesDir } returns tmp.newFolder("files-cap")

        val nodeId = "a".repeat(64)
        val livePairing = Pairing(
            daemonNodeId = nodeId,
            daemonAddrToken = PeerAddrParts(nodeId, null, emptyList()).toToken(),
            storageDeviceName = "Home",
            pairingId = "pair-1",
        )
        val client = mockk<DaemonClient>()
        coEvery { client.call(any(), Methods.HELLO, any(), any()) } returns Resp(
            id = "1",
            ok = true,
            // 仅广播旧 asset.verify_present.v1，缺少 asset.verify_present.bound.v1
            result = ProtoJson.encodeToJsonElement(
                Hello.serializer(),
                Hello(capabilities = listOf(ASSET_VERIFY_PRESENT_V1), pairingId = "pair-1"),
            ),
            ver = 3,
            minVer = 3,
        )

        val service = CleanupService(
            context = appContext,
            client = client,
            localLibrary = mockk<LocalLibraryPort>(relaxed = true),
            savedStore = SavedToGalleryStore(tmp.newFolder("saved-cap")),
            sdkInt = 34,
            currentPairing = { livePairing },
            livePairingIdProvider = { livePairing.pairingId },
            mediaSource = object : CleanupMediaSource {
                override fun queryByIds(ids: Collection<Long>): Map<Long, CleanupMedia> = emptyMap()
            },
        )

        val err = runCatching { service.verify(listOf(candidate(1))) }.exceptionOrNull() as? CleanupAbort
        assertNotNull("缺 asset.verify_present.bound.v1 必须抛 CleanupAbort", err)
        assertEquals(CleanupFailure.CAPABILITY_MISSING, err!!.failure)
    }

    @Test
    fun `tc_core_048 cleanup service reloads live pairing on every call and rejects pairing switch`() = runTest {
        val appContext = mockk<Context>(relaxed = true)
        every { appContext.applicationContext } returns appContext
        every { appContext.filesDir } returns tmp.newFolder("files-pair")

        val node1 = "1".repeat(64)
        val node2 = "2".repeat(64)
        val token1 = PeerAddrParts(node1, null, emptyList()).toToken()
        val token2 = PeerAddrParts(node2, null, emptyList()).toToken()
        var current: Pairing? = Pairing(node1, token1, "Home-1", pairingId = "pair-1")
        val seenPeers = mutableListOf<PeerAddrParts>()
        val client = mockk<DaemonClient>()
        coEvery { client.call(any(), Methods.HELLO, any(), any()) } answers {
            seenPeers += firstArg<PeerAddrParts>()
            Resp(
                id = "h",
                ok = true,
                result = ProtoJson.encodeToJsonElement(
                    Hello.serializer(),
                    Hello(capabilities = listOf(ASSET_VERIFY_PRESENT_BOUND_V1), pairingId = current?.pairingId),
                ),
                ver = 3,
                minVer = 3,
            )
        }
        coEvery { client.call(any(), Methods.ASSET_VERIFY_PRESENT, any(), any()) } answers {
            seenPeers += firstArg<PeerAddrParts>()
            val req = ProtoJson.decodeFromJsonElement(
                com.hawkeyexb.ppass.proto.AssetVerifyPresentRequest.serializer(),
                thirdArg(),
            )
            Resp(
                id = "v",
                ok = true,
                result = ProtoJson.encodeToJsonElement(
                    AssetVerifyPresentReply.serializer(),
                    AssetVerifyPresentReply(verified = req.hashes, missing = emptyList(), binding = bindingA),
                ),
                ver = 3,
                minVer = 3,
            )
        }

        val service = CleanupService(
            context = appContext,
            client = client,
            localLibrary = mockk<LocalLibraryPort>(relaxed = true),
            savedStore = SavedToGalleryStore(tmp.newFolder("saved-pair")),
            sdkInt = 34,
            currentPairing = { current },
            livePairingIdProvider = { current?.pairingId },
            mediaSource = object : CleanupMediaSource {
                override fun queryByIds(ids: Collection<Long>): Map<Long, CleanupMedia> = emptyMap()
            },
        )

        val verified = service.verify(listOf(candidate(1))) as VerifyOutcome.Ready
        assertEquals(bindingA, verified.binding)
        assertEquals(node1, seenPeers.last().idHex)

        // 切换实时配对到新电脑（pair-2）：绝不沿用构造期缓存地址，且与 planBinding.pairingId 失配立刻拒绝。
        current = Pairing(node2, token2, "Home-2", pairingId = "pair-2")
        var trashCalls = 0
        val res = service.createExecutor(
            submit = {
                trashCalls++
                mockk(relaxed = true)
            },
            launch = {
                trashCalls++
                TrashLaunchOutcome.Approved
            },
        ).executeVerified(verified.verified, verified.binding)

        assertTrue(res is TrashRunResult.Failed)
        val abort = (res as TrashRunResult.Failed).cause as? CleanupAbort
        assertEquals(CleanupFailure.NOT_PAIRED, abort?.failure)
        assertEquals("配对变化后系统提交必须为 0", 0, trashCalls)
    }

    @Test
    fun `tc_core_048 per-batch reverify catches post-confirm deletion and binding change without third full verify`() = runTest {
        val c1 = candidate(1)
        val c2 = candidate(2)
        val verifyLog = mutableListOf<Pair<List<String>, VerifyBinding?>>()
        var phase = 0
        var trashCalls = 0

        val executor = SafeCleanupExecutor<String>(
            sdkInt = 34,
            checkCapability = {},
            verifyBatch = { chunk, expected ->
                verifyLog += chunk to expected
                when (phase) {
                    0 -> AssetVerifyPresentReply(
                        verified = listOf(c1.hashKey),
                        missing = listOf(c2.hashKey),
                        binding = bindingA,
                    )
                    1 -> AssetVerifyPresentReply(
                        verified = chunk,
                        missing = emptyList(),
                        binding = bindingOtherRoot, // 二次确认停留期换盘！
                    )
                    else -> AssetVerifyPresentReply(
                        verified = emptyList(),
                        missing = chunk, // 二次确认停留期删图！
                        binding = bindingA,
                    )
                }
            },
            submit = { "req" },
            launch = {
                trashCalls++
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = {},
        )

        val partial = executor.submit(listOf(c1, c2)) as SafeCleanupSubmissionOutcome.NeedsPartialConfirmation
        assertEquals(1, verifyLog.size)
        assertNull(verifyLog[0].second)
        assertEquals(bindingA, partial.binding)

        // 二次确认后执行第 1 批：仅跑本批 1 次强绑定复核（不加执行入口第 3 轮全量重验），检出换盘立即中止。
        phase = 1
        val rootChanged = executor.executeVerified(partial.verified, partial.binding) as TrashRunResult.Failed
        assertEquals(CleanupFailure.PROTOCOL_ERROR, (rootChanged.cause as CleanupAbort).failure)
        assertEquals("初验 1 次 + 第 1 批复核 1 次 = 共 2 次，无多余第 3 轮全量重验", 2, verifyLog.size)
        assertEquals(bindingA, verifyLog[1].second)
        assertEquals(0, trashCalls)

        // 二次确认停留期删图 → 每批复核立即中止，系统提交 = 0。
        phase = 2
        val deletedOnDesktop = executor.executeVerified(partial.verified, partial.binding) as TrashRunResult.Failed
        assertEquals(CleanupFailure.NOTHING_VERIFIED, (deletedOnDesktop.cause as CleanupAbort).failure)
        assertEquals(0, trashCalls)

        // daemon 重启（daemon_instance_id 变化）→ 每批复核立即中止。
        val daemonRestartedExec = SafeCleanupExecutor<String>(
            sdkInt = 34,
            checkCapability = {},
            verifyBatch = { chunk, expected ->
                assertEquals(bindingA, expected)
                AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = bindingOtherDaemon)
            },
            submit = { "req" },
            launch = {
                trashCalls++
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = {},
        )
        val restartedRes = daemonRestartedExec.executeVerified(listOf(c1), bindingA) as TrashRunResult.Failed
        assertEquals(CleanupFailure.PROTOCOL_ERROR, (restartedRes.cause as CleanupAbort).failure)
        assertEquals(0, trashCalls)
    }

    // ── TC-CORE-049 / INV-2478-4 / T4: 同页超时隔离、离页收尾、预登记后换版/超龄拦截、崩溃隔离 ──

    @Test
    fun `tc_core_049 timeout batch A drains late RESULT_OK without settling B or clearing B journal`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val drainedKeys = mutableListOf<String>()
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "attempt-${seq.incrementAndGet()}" },
            onDrainedLateResult = { regKey, _ -> drainedKeys += regKey },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val releasedByBatch = mutableListOf<List<Long>>()
        val itemA = candidate(101)
        val itemB = candidate(202)

        fun buildExecutor(timeoutMs: Long) = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { uris -> uris.joinToString(",") },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                    awaitTimeoutMs = timeoutMs,
                )
            },
            probeTrashedIds = { ids -> ids.toSet() },
            release = { batch -> releasedByBatch += batch.map { it.mediaId } },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        // 1) 启动批次 A（100ms 等待超时，系统弹窗一直未返回）
        val jobA = async(dispatcher) { buildExecutor(timeoutMs = 100L).run(listOf(itemA)) }
        advanceTimeBy(50L)
        val regKeyA = trashRegKeyFor("attempt-1")
        assertTrue("A 应已以独立真实注册键注册", host.activeCallbacks.containsKey(regKeyA))

        // A 超时进入 TIMED_OUT_DRAINING，保留 regKeyA 隔离迟到回调
        advanceTimeBy(100L)
        val resultA = jobA.await() as TrashRunResult.Failed
        assertEquals(CleanupFailure.TIMEOUT, (resultA.cause as CleanupAbort).failure)
        assertEquals(0, resultA.systemDeletedCount)
        assertTrue("超时后 regKeyA 必须保持注册隔离迟到结果", host.activeCallbacks.containsKey(regKeyA))
        assertEquals(setOf(regKeyA), coordinator.drainingRegKeysSnapshot())

        // 2) 同一页面启动新批次 B：必须分配全新 regKeyB，绝不复用未排空的 regKeyA
        val jobB = async(dispatcher) { buildExecutor(timeoutMs = 5_000L).run(listOf(itemB)) }
        runCurrent()
        val regKeyB = trashRegKeyFor("attempt-2")
        assertNotEquals(regKeyA, regKeyB)
        assertTrue(host.activeCallbacks.containsKey(regKeyB))
        assertEquals("B 的预登记必须在槽位中", "attempt-2", journal.load()?.batchAttemptId)
        assertEquals(TrashJournalPhase.SUBMITTED_UNKNOWN, journal.load()?.phase)

        // 3) A 迟到的 RESULT_OK 送达：必须只丢弃并注销 regKeyA，绝不结算 B、绝不清除 B 的预登记！
        assertTrue(host.deliver(regKeyA, Activity.RESULT_OK))
        runCurrent()
        assertEquals(listOf(regKeyA), drainedKeys)
        assertFalse("regKeyA 排空后应注销", host.activeCallbacks.containsKey(regKeyA))
        assertFalse("A 的迟到 RESULT_OK 绝不能完成 B", jobB.isCompleted)
        assertTrue("A 的迟到回调绝不能结算任何账本", releasedByBatch.isEmpty())
        assertEquals("A 的迟到回调绝不能清除 B 的预登记", "attempt-2", journal.load()?.batchAttemptId)

        // 4) B 收到自己 regKeyB 的 RESULT_OK → 正常探针、落账并清槽
        assertTrue(host.deliver(regKeyB, Activity.RESULT_OK))
        runCurrent()
        val resultB = jobB.await() as TrashRunResult.Completed
        assertEquals(1, resultB.systemDeletedCount)
        assertEquals(listOf(202L), resultB.released.map { it.mediaId })
        assertEquals(listOf(listOf(202L)), releasedByBatch)
        assertNull("B 落账完成后槽位应清零", journal.load())
    }

    @Test
    fun `tc_core_049 leaving page destroys composable scope while host still settles in-flight batch`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val pageScope = CoroutineScope(SupervisorJob() + dispatcher)
        val settlementScope = CoroutineScope(SupervisorJob() + dispatcher)
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "leave-1" },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val releasedIds = mutableListOf<Long>()
        val photo = candidate(7)

        val executor = SafeCleanupExecutor<String>(
            sdkInt = 34,
            checkCapability = {},
            verifyBatch = { chunk, _ -> AssetVerifyPresentReply(chunk, emptyList(), bindingA) },
            submit = { "req-7" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { batch -> batch.mapTo(releasedIds) { it.mediaId } },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        val session = object : CleanupSession {
            override suspend fun checkCapability() = Unit
            override suspend fun loadPool() = CleanupLocalPool(
                eligibleCandidates = listOf(photo),
                ineligibleReasonsByHash = emptyMap(),
                capturedAtMs = 1_800_000_000_000L,
            )
            override suspend fun verify(candidates: List<CleanupCandidate>, onProgress: (Int, Int) -> Unit) =
                executor.verify(candidates, onProgress)
            override fun createTrashRequest(uris: List<String>) = error("unused")
            override suspend fun release(
                candidates: List<CleanupCandidate>,
                planBinding: VerifyBinding,
                shouldContinue: () -> Boolean,
                onProgress: (Int, Int, Int, Int) -> Unit,
            ) = executor.executeVerified(candidates, planBinding, shouldContinue, onProgress)
        }

        val controller = CleanupController(session, pageScope, settlementScope = settlementScope)
        controller.load()
        runCurrent()
        controller.startRelease()
        runCurrent()

        val regKey = trashRegKeyFor("leave-1")
        assertTrue("系统弹窗应在宿主挂起等待", host.activeCallbacks.containsKey(regKey))
        assertEquals(TrashJournalPhase.SUBMITTED_UNKNOWN, journal.load()?.phase)

        // 用户离开页面：销毁页面 Composable 作用域并调 cancelWork()
        controller.cancelWork()
        pageScope.cancel()
        runCurrent()
        assertTrue("离页不得销毁宿主上已在途的 regKey", host.activeCallbacks.containsKey(regKey))

        // 系统弹窗返回 RESULT_OK：宿主正常完成步骤 5 探针 + SYSTEM_CONFIRMED + 落账 + 清槽
        assertTrue(host.deliver(regKey, Activity.RESULT_OK))
        runCurrent()
        assertEquals(listOf(7L), releasedIds)
        assertNull(journal.load())
        assertTrue(controller.state.value is CleanupUiState.Done)
        assertEquals(1, (controller.state.value as CleanupUiState.Done).releasedCount)

        settlementScope.cancel()
    }

    @Test
    fun `tc_core_049 local media version mutated during pre-launch journal write aborts with zero system calls and clears slot`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "ver-change-1" },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val item = candidate(55, version = "100:4096")
        var currentMediaVersionOnPhone = "100:4096"
        var monoClock = 1_000L

        // 在步骤 3 持久写入 SUBMITTED_UNKNOWN 期间，单调时钟仍未超龄（仅过 50ms），
        // 但手机同一 mediaId=55 被相册原地编辑换了新版本！
        val journal = InMemoryCleanupTrashJournalStore(
            onBeforeWrite = { entry ->
                if (entry.phase == TrashJournalPhase.SUBMITTED_UNKNOWN) {
                    monoClock += 50L
                    currentMediaVersionOnPhone = "200:4096"
                }
            },
        )

        val executor = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req-55" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { error("must not release") },
            journal = journal,
            revalidate = { batch ->
                // 步骤 2 初筛时版本还是旧版本 100:4096
                assertEquals("100:4096", currentMediaVersionOnPhone)
                batch
            },
            verifyLocalVersionsSync = { batch ->
                // 步骤 4 同步终检（写完预登记之后、调起系统 launch 之前）读到最新本机版本
                batch.all { it.sourceVersion == currentMediaVersionOnPhone }
            },
            monotonicNowMs = { monoClock },
            maxEvidenceAgeMs = 30_000L,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        val result = executor.run(listOf(item)) as TrashRunResult.Failed
        assertEquals(CleanupFailure.NOTHING_VERIFIED, (result.cause as CleanupAbort).failure)
        assertEquals("系统删除调用次数必须严格为 0", 0, host.launchCount)
        assertEquals("未拉起系统弹窗，不得残留注册键", emptySet<String>(), host.activeCallbacks.keys)
        assertNull("必须清理本批刚写下的 SUBMITTED_UNKNOWN 预登记", journal.load())
        assertEquals(
            "确认确实先写了 SUBMITTED_UNKNOWN 再做步骤 4 终检",
            listOf(TrashJournalPhase.SUBMITTED_UNKNOWN),
            journal.writeHistory.map { it.phase },
        )
    }

    @Test
    fun `tc_core_049 slow journal write exhausting evidence age aborts after bounded halving retries with zero system calls`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "age-${seq.incrementAndGet()}" },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        var monoClock = 10_000L
        val verifiedBatchSizes = mutableListOf<Int>()
        // 每次写 SUBMITTED_UNKNOWN 都耗时超过 MAX_EVIDENCE_AGE_MS（30_000ms）
        val journal = InMemoryCleanupTrashJournalStore(
            onBeforeWrite = { entry ->
                if (entry.phase == TrashJournalPhase.SUBMITTED_UNKNOWN) {
                    monoClock += MAX_EVIDENCE_AGE_MS + 1L
                }
            },
        )

        val batch = (1L..4L).map { candidate(it) }
        val executor = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { items, _ -> verifiedBatchSizes += items.size },
            submit = { "req" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { error("must not release") },
            journal = journal,
            monotonicNowMs = { monoClock },
            maxEvidenceAgeMs = MAX_EVIDENCE_AGE_MS,
            maxReverifyRetriesPerBatch = 2,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        val result = executor.run(batch) as TrashRunResult.Failed
        assertEquals(CleanupFailure.TIMEOUT, (result.cause as CleanupAbort).failure)
        assertEquals("超龄拦截时系统调用次数必须严格为 0", 0, host.launchCount)
        assertNull("每次超龄拦截都必须清理本批预登记，退出时槽位为空", journal.load())
        // 初始 4 → 第 1 次折半重验 2 → 第 2 次折半重验 1 → 耗尽 2 次上限中止
        assertEquals(listOf(4, 2, 1), verifiedBatchSizes)

        // 正例：仅第 1 次写盘超龄，折半重验后在有效期内恢复并成功释放全批 4 张
        var slowOnce = true
        var monoClock2 = 10_000L
        val verifiedSizes2 = mutableListOf<Int>()
        val released2 = mutableListOf<Long>()
        val journal2 = InMemoryCleanupTrashJournalStore(
            onBeforeWrite = { entry ->
                if (entry.phase == TrashJournalPhase.SUBMITTED_UNKNOWN) {
                    if (slowOnce) {
                        slowOnce = false
                        monoClock2 += MAX_EVIDENCE_AGE_MS + 5L
                    } else {
                        monoClock2 += 10L
                    }
                }
            },
        )
        val execRecover = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { items, _ -> verifiedSizes2 += items.size },
            submit = { "req" },
            launch = { batchLaunch ->
                val fail = batchLaunch.finalHandoffCheck()
                if (fail != null) {
                    batchLaunch.onBeforeLaunchAborted()
                    TrashLaunchOutcome.AbortedBeforeLaunch(fail)
                } else {
                    TrashLaunchOutcome.Approved
                }
            },
            probeTrashedIds = { it.toSet() },
            release = { items -> items.mapTo(released2) { it.mediaId } },
            journal = journal2,
            monotonicNowMs = { monoClock2 },
            maxEvidenceAgeMs = MAX_EVIDENCE_AGE_MS,
            maxReverifyRetriesPerBatch = 2,
        )
        val ok = execRecover.run(batch) as TrashRunResult.Completed
        assertEquals(4, ok.systemDeletedCount)
        assertEquals(listOf(1L, 2L, 3L, 4L), released2)
        assertEquals("初次 4 超龄后应折半为 [2, 2] 完成", listOf(4, 2, 2), verifiedSizes2)
        assertNull(journal2.load())
    }

    @Test
    fun `tc_core_049 crash isolation between SUBMITTED_UNKNOWN and SYSTEM_CONFIRMED plus unattributed absence`() = runTest {
        val crashedItem = candidate(10)
        val nextItem = candidate(20)

        // 1) 冷启动见 SUBMITTED_UNKNOWN（哪怕外部把 mediaId=10 删掉了）：一律清槽计 0 成功，绝不把旧项补记进账本！
        val unknownJournal = InMemoryCleanupTrashJournalStore(
            initial = TrashJournalEntry(
                phase = TrashJournalPhase.SUBMITTED_UNKNOWN,
                batchAttemptId = "crashed-unknown",
                regKey = trashRegKeyFor("crashed-unknown"),
                pairingId = bindingA.pairingId,
                items = listOf(crashedItem.toJournalItem()),
                updatedAtMs = 1L,
            ),
        )
        val releasedAfterUnknown = mutableListOf<Long>()
        val execAfterUnknown = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { TrashLaunchOutcome.Approved },
            // 即使探针里 10 已被外部删掉/进回收站，旧 SUBMITTED_UNKNOWN 绝不补记成功
            probeTrashedIds = { ids -> ids.toSet() + 10L },
            release = { batch -> batch.mapTo(releasedAfterUnknown) { it.mediaId } },
            journal = unknownJournal,
        )
        val resUnknown = execAfterUnknown.run(listOf(nextItem)) as TrashRunResult.Completed
        assertEquals(listOf(20L), releasedAfterUnknown)
        assertFalse("冷启动遗留 SUBMITTED_UNKNOWN 绝不可补记入账本", 10L in releasedAfterUnknown)
        assertEquals(1, resUnknown.systemDeletedCount)
        assertNull(unknownJournal.load())

        // 2) 重启见 SYSTEM_CONFIRMED：新批开始前必须先幂等补完旧账本再开启新批
        val confirmedJournal = InMemoryCleanupTrashJournalStore(
            initial = TrashJournalEntry(
                phase = TrashJournalPhase.SYSTEM_CONFIRMED,
                batchAttemptId = "crashed-confirmed",
                regKey = trashRegKeyFor("crashed-confirmed"),
                pairingId = bindingA.pairingId,
                items = listOf(crashedItem.toJournalItem()),
                updatedAtMs = 1L,
            ),
        )
        val orderLog = mutableListOf<String>()
        val execAfterConfirmed = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { batch, _ -> orderLog += "verify-${batch.map { it.mediaId }}" },
            submit = { "req" },
            launch = {
                orderLog += "launch"
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = { batch -> orderLog += "release-${batch.map { it.mediaId }}" },
            journal = confirmedJournal,
        )
        val resConfirmed = execAfterConfirmed.run(listOf(nextItem)) as TrashRunResult.Completed
        assertEquals(1, resConfirmed.systemDeletedCount)
        assertEquals(
            "必须先幂等补完 SYSTEM_CONFIRMED 旧账本（mediaId=10），才开启新批（mediaId=20）",
            listOf("release-[10]", "verify-[20]", "launch", "release-[20]"),
            orderLog,
        )
        assertNull(confirmedJournal.load())

        // 3) SYSTEM_CONFIRMED 补账失败 → 保留槽位、绝不开启新批、显式标 ledgerCommitFailed = true
        val stuckConfirmedJournal = InMemoryCleanupTrashJournalStore(
            initial = TrashJournalEntry(
                phase = TrashJournalPhase.SYSTEM_CONFIRMED,
                batchAttemptId = "stuck-confirmed",
                regKey = trashRegKeyFor("stuck-confirmed"),
                pairingId = bindingA.pairingId,
                items = listOf(crashedItem.toJournalItem()),
                updatedAtMs = 1L,
            ),
        )
        var newBatchLaunches = 0
        val execStuck = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = {
                newBatchLaunches++
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = { throw CleanupAbort(CleanupFailure.LEDGER_FAILED, "db busy") },
            journal = stuckConfirmedJournal,
        )
        val resStuck = execStuck.run(listOf(nextItem)) as TrashRunResult.Failed
        assertTrue(resStuck.ledgerCommitFailed)
        assertEquals(0, resStuck.systemDeletedCount)
        assertEquals("SYSTEM_CONFIRMED 未补账清槽前绝不可开启新批", 0, newBatchLaunches)
        assertEquals("stuck-confirmed", stuckConfirmedJournal.load()?.batchAttemptId)

        // 4) 收到 RESULT_OK 但专用不过滤 IS_TRASHED 探针返回空（无归属缺席）→ 绝不补成本批成功
        val probeEmptyJournal = InMemoryCleanupTrashJournalStore()
        var releaseOnEmptyProbe = 0
        val execEmptyProbe = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { TrashLaunchOutcome.Approved },
            probeTrashedIds = { emptySet() },
            release = { releaseOnEmptyProbe++ },
            journal = probeEmptyJournal,
        )
        val resEmptyProbe = execEmptyProbe.run(listOf(nextItem)) as TrashRunResult.Failed
        assertEquals(0, resEmptyProbe.systemDeletedCount)
        assertFalse(resEmptyProbe.ledgerCommitFailed)
        assertEquals(0, releaseOnEmptyProbe)
        assertNull(probeEmptyJournal.load())
    }

    @Test
    fun `file journal enforces atomic write promote and batchAttemptId CAS clear`() {
        val dir = tmp.newFolder("journal-dir")
        val store = FileCleanupTrashJournalStore(dir)
        assertNull(store.load())

        val item = candidate(33).toJournalItem()
        store.write(
            TrashJournalEntry(
                phase = TrashJournalPhase.SUBMITTED_UNKNOWN,
                batchAttemptId = "batch-B",
                regKey = trashRegKeyFor("batch-B"),
                pairingId = bindingA.pairingId,
                items = listOf(item),
                updatedAtMs = 100L,
            ),
        )
        assertTrue(File(dir, FileCleanupTrashJournalStore.FILE_NAME).isFile)
        assertFalse("原子替换后不得残留 .tmp 文件", File(dir, "${FileCleanupTrashJournalStore.FILE_NAME}.tmp").exists())

        // 旧批次 A 尝试清理必须被 CAS 拒绝，B 的预登记完好无损
        assertFalse(store.clearIfMatches("batch-A"))
        assertEquals("batch-B", store.load()?.batchAttemptId)
        assertNull(store.promoteToSystemConfirmed("batch-A", listOf(item), 200L))
        assertEquals(TrashJournalPhase.SUBMITTED_UNKNOWN, store.load()?.phase)

        // 本批次 B 翻为 SYSTEM_CONFIRMED 并持久读回
        val promoted = store.promoteToSystemConfirmed("batch-B", listOf(item), 200L)
        assertNotNull(promoted)
        val reloaded = FileCleanupTrashJournalStore(dir).load()
        assertEquals(TrashJournalPhase.SYSTEM_CONFIRMED, reloaded?.phase)
        assertEquals("batch-B", reloaded?.batchAttemptId)

        // 匹配 batch-B 清理成功
        assertTrue(store.clearIfMatches("batch-B"))
        assertNull(store.load())
    }

    // ── TC-CORE-050 & INV-2478-1: Live Photo 伴随件缺失整组 0 提交 & 候选缩减单调性 ──

    @Test
    fun `tc_core_050 live photo missing companion yields zero system trash submissions`() = runTest {
        val live = candidate(9, companionHash = hash(9001))
        var trashSubmissions = 0
        val executor = SafeCleanupExecutor<String>(
            sdkInt = 34,
            checkCapability = {},
            verifyBatch = { chunk, _ ->
                // 主图存在，伴随视频缺失
                AssetVerifyPresentReply(
                    verified = chunk.filter { it == live.hashKey },
                    missing = chunk.filter { it != live.hashKey },
                    binding = bindingA,
                )
            },
            submit = {
                trashSubmissions++
                "req"
            },
            launch = {
                trashSubmissions++
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = {},
        )

        val err = runCatching { executor.submit(listOf(live)) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.NOTHING_VERIFIED, err?.failure)
        assertEquals("Live Photo 伴随视频缺失时整组必须 0 提交", 0, trashSubmissions)
    }

    @Test
    fun `inv_2478_1 monotonic subset guard blocks newly injected or mutated candidate during execution`() = runTest {
        val original = candidate(1, version = "100:4096")
        val intruder = candidate(999, version = "100:4096")
        var systemLaunches = 0

        val executor = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = {
                systemLaunches++
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = {},
            revalidate = { listOf(original, intruder) },
        )

        val failed = executor.run(listOf(original)) as TrashRunResult.Failed
        assertEquals(CleanupFailure.PROTOCOL_ERROR, (failed.cause as CleanupAbort).failure)
        assertEquals("混入非初验候选时必须 0 提交", 0, systemLaunches)
    }

    // ── TC-CORE-053: API 29 禁用 & 外部文件夹素材永不入候选 ──

    @Test
    fun `tc_core_053 api 29 disabled and external folder assets never enter cleanup pool`() {
        val folderId = FOLDER_ID_FLAG or 42L
        val pool = buildCleanupLocalPool(
            nowMs = 1_800_000_000_000L,
            scopeBucketIds = setOf(10L, folderId),
            orders = listOf(
                Order(
                    id = 1L,
                    mediaId = folderId,
                    sourceVersion = "100:4096",
                    bucketId = folderId,
                    contentHash = hash(1),
                    state = OrderState.CONFIRMED,
                    attempts = 0,
                    pairingId = "pair-1",
                    createdAtMs = 0L,
                    updatedAtMs = 0L,
                ),
            ),
            orderMedia = mapOf(
                folderId to CleanupMedia(
                    mediaId = folderId,
                    uri = "content://media/external/images/media/42",
                    bucketId = folderId,
                    sourceVersion = "100:4096",
                    bytes = 4096L,
                    dateTakenMs = 1L,
                    dateAddedMs = 1L,
                    isFavorite = false,
                    mimeType = "image/jpeg",
                ),
            ),
            savedEntries = emptyMap(),
            savedMediaByUri = emptyMap(),
        )
        assertTrue("外部素材文件夹永不进入释放候选池", pool.eligibleCandidates.isEmpty())
        assertEquals(CleanupIneligibleReason.FOLDER_SOURCE, pool.ineligibleReasonsByHash[hash(1)])

        // API 29 严禁通过
        val err = runCatching { requireTrashSupported(29) }.exceptionOrNull()
        assertTrue(err is UnsupportedOsVersionException)
    }

    // ── R1 评审加固反证 1..4 ──

    @Test
    fun `r1_1 promoteToSystemConfirmed CAS null fails closed with LEDGER_FAILED and skips ledger write`() = runTest {
        val base = InMemoryCleanupTrashJournalStore()
        val casNullJournal = object : CleanupTrashJournalStore by base {
            override fun promoteToSystemConfirmed(
                batchAttemptId: String,
                confirmedItems: List<TrashJournalItem>,
                updatedAtMs: Long,
            ): TrashJournalEntry? = null
        }
        var releaseCalls = 0
        val executor = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { TrashLaunchOutcome.Approved },
            probeTrashedIds = { it.toSet() },
            release = { releaseCalls++ },
            journal = casNullJournal,
        )

        val failed = executor.run(listOf(candidate(71))) as TrashRunResult.Failed
        assertEquals(CleanupFailure.LEDGER_FAILED, (failed.cause as CleanupAbort).failure)
        assertTrue("CAS 失配必须显式标记 ledgerCommitFailed=true", failed.ledgerCommitFailed)
        assertEquals("系统与探针已确认删除的数量必须如实保留", 1, failed.systemDeletedCount)
        assertEquals("promoteToSystemConfirmed 返回 null 时绝不可继续写账本", 0, releaseCalls)
    }

    @Test
    fun `r1_2 evidence expired halving propagates incremented retry count to secondHalf`() = runTest {
        val batch = (1L..4L).map { candidate(it) }
        var monoClock = 10_000L
        val verifiedSizes = mutableListOf<Int>()
        val releasedIds = mutableListOf<Long>()
        var writeIndex = 0

        // 写盘时序：
        // 1) 初始 4 张 → 超龄（retries 0 -> 拆分为 firstHalf[2](retries=1) + secondHalf[2](retries=1)）
        // 2) firstHalf[2](retries=1) → 正常在有效期内完成
        // 3) secondHalf[2](retries=1) → 超龄（retries 1 -> 拆分为 [1](retries=2) + [1](retries=2)）
        // 4) [1](retries=2) → 超龄（已达 maxReverifyRetriesPerBatch=2，必须立即中止 TIMEOUT，绝不再重验！）
        val journal = InMemoryCleanupTrashJournalStore(
            onBeforeWrite = { entry ->
                if (entry.phase == TrashJournalPhase.SUBMITTED_UNKNOWN) {
                    writeIndex++
                    if (writeIndex == 2) {
                        monoClock += 10L
                    } else {
                        monoClock += MAX_EVIDENCE_AGE_MS + 1L
                    }
                }
            },
        )

        val executor = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { items, _ -> verifiedSizes += items.size },
            submit = { "req" },
            launch = { batchLaunch ->
                val fail = batchLaunch.finalHandoffCheck()
                if (fail != null) {
                    batchLaunch.onBeforeLaunchAborted()
                    TrashLaunchOutcome.AbortedBeforeLaunch(fail)
                } else {
                    TrashLaunchOutcome.Approved
                }
            },
            probeTrashedIds = { it.toSet() },
            release = { items -> items.mapTo(releasedIds) { it.mediaId } },
            journal = journal,
            monotonicNowMs = { monoClock },
            maxEvidenceAgeMs = MAX_EVIDENCE_AGE_MS,
            maxReverifyRetriesPerBatch = 2,
        )

        val failed = executor.run(batch) as TrashRunResult.Failed
        assertEquals(CleanupFailure.TIMEOUT, (failed.cause as CleanupAbort).failure)
        assertEquals("firstHalf 2 张已成功，secondHalf 仅允许再折半 1 次即触顶中止", listOf(4, 2, 2, 1), verifiedSizes)
        assertEquals(listOf(1L, 2L), releasedIds)
        assertNull(journal.load())
    }

    @Test
    fun `r1_3 stale cross-pairing SYSTEM_CONFIRMED is never applied to new pairing and fails closed cleanly`() = runTest {
        val staleOtherPairingItem = candidate(88)
        val newItem = candidate(89)
        val journal = InMemoryCleanupTrashJournalStore(
            initial = TrashJournalEntry(
                phase = TrashJournalPhase.SYSTEM_CONFIRMED,
                batchAttemptId = "old-pair-batch",
                regKey = trashRegKeyFor("old-pair-batch"),
                pairingId = "pair-old",
                items = listOf(staleOtherPairingItem.toJournalItem()),
                updatedAtMs = 1L,
            ),
        )
        val releasedIds = mutableListOf<Long>()
        var launches = 0

        fun newExecutor() = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA, // pairingId = "pair-1"
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = {
                launches++
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { it.toSet() },
            release = { items -> items.mapTo(releasedIds) { it.mediaId } },
            journal = journal,
        )

        val firstRun = newExecutor().run(listOf(newItem)) as TrashRunResult.Failed
        assertEquals(CleanupFailure.NOT_PAIRED, (firstRun.cause as CleanupAbort).failure)
        assertFalse(firstRun.ledgerCommitFailed)
        assertEquals("跨配对 SYSTEM_CONFIRMED 绝不能套用到新配对账本", emptyList<Long>(), releasedIds)
        assertEquals("跨配对拦截时不得发起新批删除", 0, launches)
        assertNull("过期的跨配对槽位已清理，避免新配对永久死锁", journal.load())

        // 重试后在新配对上正常完成
        val secondRun = newExecutor().run(listOf(newItem)) as TrashRunResult.Completed
        assertEquals(1, secondRun.systemDeletedCount)
        assertEquals(listOf(89L), releasedIds)
    }

    @Test
    fun `r1_4 settling attempt blocks concurrent overwrite and journal write refuses overwriting SYSTEM_CONFIRMED`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "settle-${seq.incrementAndGet()}" },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val probeEntered = CompletableDeferred<Unit>()
        val probeRelease = CompletableDeferred<Unit>()
        val releasedBatches = mutableListOf<List<Long>>()

        fun buildExecutor(blockProbe: Boolean) = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { ids ->
                if (blockProbe) {
                    probeEntered.complete(Unit)
                    probeRelease.await()
                }
                ids.toSet()
            },
            release = { batch -> releasedBatches += batch.map { it.mediaId } },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        // 1) A 收到 RESULT_OK 进入步骤 5 探针挂起（此时 coordinator 保持 SETTLING 状态）
        val jobA = async(dispatcher) { buildExecutor(blockProbe = true).run(listOf(candidate(91))) }
        runCurrent()
        val regKeyA = trashRegKeyFor("settle-1")
        assertTrue(host.deliver(regKeyA, Activity.RESULT_OK))
        runCurrent()
        probeEntered.await()

        assertTrue("A 在步骤 5 落账完成前必须保持 active/settling", coordinator.isAttemptInFlight("settle-1"))
        assertEquals("settle-1", coordinator.activeInFlightAttemptId())

        // 2) 并发进入 B：必须被拦截，绝不能清掉或覆盖 A 尚未翻态的 SUBMITTED_UNKNOWN 槽位
        val concurrentB = buildExecutor(blockProbe = false).run(listOf(candidate(92))) as TrashRunResult.Failed
        assertEquals(CleanupFailure.LAUNCH_FAILED, (concurrentB.cause as CleanupAbort).failure)
        assertEquals("A 的预登记槽位必须完好无损", "settle-1", journal.load()?.batchAttemptId)

        // 3) 放行 A 完成探针、翻态、落账、清槽与 finishSettlement
        probeRelease.complete(Unit)
        runCurrent()
        val resA = jobA.await() as TrashRunResult.Completed
        assertEquals(1, resA.systemDeletedCount)
        assertFalse(coordinator.isAttemptInFlight("settle-1"))
        assertNull(journal.load())

        // 4) A 结案后 B 正常启动并完成
        val jobB = async(dispatcher) { buildExecutor(blockProbe = false).run(listOf(candidate(92))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("settle-2"), Activity.RESULT_OK))
        runCurrent()
        val resB = jobB.await() as TrashRunResult.Completed
        assertEquals(1, resB.systemDeletedCount)
        assertEquals(listOf(listOf(91L), listOf(92L)), releasedBatches)

        // 5) 文件与内存持久槽直接 write(SUBMITTED_UNKNOWN) 时若已存在 SYSTEM_CONFIRMED 必须拒绝覆盖
        val dir = tmp.newFolder("journal-no-overwrite")
        val fileStore = FileCleanupTrashJournalStore(dir)
        val item = candidate(93).toJournalItem()
        fileStore.write(
            TrashJournalEntry(
                phase = TrashJournalPhase.SYSTEM_CONFIRMED,
                batchAttemptId = "pending-confirmed",
                regKey = trashRegKeyFor("pending-confirmed"),
                pairingId = bindingA.pairingId,
                items = listOf(item),
                updatedAtMs = 1L,
            ),
        )
        val overwriteErr = runCatching {
            fileStore.write(
                TrashJournalEntry(
                    phase = TrashJournalPhase.SUBMITTED_UNKNOWN,
                    batchAttemptId = "new-batch",
                    regKey = trashRegKeyFor("new-batch"),
                    pairingId = bindingA.pairingId,
                    items = listOf(item),
                    updatedAtMs = 2L,
                ),
            )
        }.exceptionOrNull()
        assertTrue("已有 SYSTEM_CONFIRMED 时 write 必须抛出 IllegalStateException", overwriteErr is IllegalStateException)
        assertEquals("原 SYSTEM_CONFIRMED 必须完好保留", "pending-confirmed", fileStore.load()?.batchAttemptId)
        assertEquals(TrashJournalPhase.SYSTEM_CONFIRMED, fileStore.load()?.phase)
    }

    // ── R2 评审阻塞项与相关加固确定性反证 ──

    @Test
    fun `r2_1 timeout racing with RESULT_OK returns Approved completes settlement and allows subsequent batch`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        var fireTimeoutInsideRace = true
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "race-to-${seq.incrementAndGet()}" },
            beforeCompleteDeferredForTest = {
                // 确定性复现竞态：onKeyResult 已在锁内将 state 翻为 SETTLING 并清空 deferred，
                // 但尚未调用 deferred.complete(Approved) 时，withTimeoutOrNull 恰好超时触发！
                if (fireTimeoutInsideRace) {
                    fireTimeoutInsideRace = false
                    testScheduler.advanceTimeBy(150L)
                    testScheduler.runCurrent()
                }
            },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val releasedBatches = mutableListOf<List<Long>>()

        fun buildExecutor(timeoutMs: Long) = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                    awaitTimeoutMs = timeoutMs,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { batch -> releasedBatches += batch.map { it.mediaId } },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        // 1) 启动 A（timeout=100ms），系统回调 RESULT_OK 与超时竞态
        val jobA = async(dispatcher) { buildExecutor(timeoutMs = 100L).run(listOf(candidate(101))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("race-to-1"), Activity.RESULT_OK))
        runCurrent()

        val resA = jobA.await() as TrashRunResult.Completed
        assertEquals("timeout 与 RESULT_OK 竞态时必须走 Approved 完成结算而非死锁", 1, resA.systemDeletedCount)
        assertEquals(listOf(listOf(101L)), releasedBatches)
        assertNull("步骤 5 finally 必须释放 SETTLING，不得残留死锁", coordinator.activeInFlightAttemptId())
        assertNull(journal.load())

        // 2) 下一批 B 正常启动并完成（无永久死锁）
        val jobB = async(dispatcher) { buildExecutor(timeoutMs = 5_000L).run(listOf(candidate(102))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("race-to-2"), Activity.RESULT_OK))
        runCurrent()
        val resB = jobB.await() as TrashRunResult.Completed
        assertEquals(1, resB.systemDeletedCount)
        assertEquals(listOf(listOf(101L), listOf(102L)), releasedBatches)
        assertNull(coordinator.activeInFlightAttemptId())
    }

    @Test
    fun `r2_2 caller cancellation during IN_FLIGHT drains late RESULT_OK without orphan SETTLING`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val drainedKeys = mutableListOf<String>()
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "cancel-inf-${seq.incrementAndGet()}" },
            onDrainedLateResult = { regKey, _ -> drainedKeys += regKey },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val released = mutableListOf<List<Long>>()

        fun buildExecutor() = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { batch -> released += batch.map { it.mediaId } },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        val jobA = launch(dispatcher) { buildExecutor().run(listOf(candidate(111))) }
        runCurrent()
        val regKeyA = trashRegKeyFor("cancel-inf-1")
        assertTrue(host.activeCallbacks.containsKey(regKeyA))

        // 调用方协程在 IN_FLIGHT 期间被外部取消
        jobA.cancel()
        runCurrent()
        assertNull("取消后必须转为 TIMED_OUT_DRAINING，不得保留 IN_FLIGHT/SETTLING", coordinator.activeInFlightAttemptId())
        assertEquals(setOf(regKeyA), coordinator.drainingRegKeysSnapshot())

        // 迟到 RESULT_OK 送达：必须干净排空，绝不造出孤儿 SETTLING
        assertTrue(host.deliver(regKeyA, Activity.RESULT_OK))
        runCurrent()
        assertEquals(listOf(regKeyA), drainedKeys)
        assertNull("迟到 RESULT_OK 排空后不得遗留任何 SETTLING", coordinator.activeInFlightAttemptId())
        assertTrue(released.isEmpty())

        // 下一批 B 正常启动并完成（同时清掉 A 留下的 SUBMITTED_UNKNOWN 且不补记 A）
        val jobB = async(dispatcher) { buildExecutor().run(listOf(candidate(112))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("cancel-inf-2"), Activity.RESULT_OK))
        runCurrent()
        val resB = jobB.await() as TrashRunResult.Completed
        assertEquals(1, resB.systemDeletedCount)
        assertEquals(listOf(listOf(112L)), released)
    }

    @Test
    fun `r2_3 caller cancellation during SETTLING clears coordinator entry so subsequent batch never deadlocks`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        var jobToCancel: kotlinx.coroutines.Job? = null
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "cancel-settle-${seq.incrementAndGet()}" },
            beforeCompleteDeferredForTest = {
                // onKeyResult 已将 state 翻为 SETTLING、尚未 complete deferred 时外部取消调用方协程！
                jobToCancel?.let { j ->
                    jobToCancel = null
                    j.cancel()
                    testScheduler.runCurrent()
                }
            },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val released = mutableListOf<List<Long>>()

        fun buildExecutor() = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { batch -> released += batch.map { it.mediaId } },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        val jobA = launch(dispatcher) { buildExecutor().run(listOf(candidate(121))) }
        jobToCancel = jobA
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("cancel-settle-1"), Activity.RESULT_OK))
        runCurrent()

        assertTrue(jobA.isCancelled)
        assertNull("SETTLING 期间调用方取消必须移除跟踪项，杜绝永久死锁", coordinator.activeInFlightAttemptId())
        assertEquals(TrashJournalPhase.SUBMITTED_UNKNOWN, journal.load()?.phase)
        assertTrue("未进入步骤 5，不得误写 A 账本", released.isEmpty())

        // 后续批次 B 畅通无阻（清掉旧 SUBMITTED_UNKNOWN 计 0 并正常释放 B）
        val jobB = async(dispatcher) { buildExecutor().run(listOf(candidate(122))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("cancel-settle-2"), Activity.RESULT_OK))
        runCurrent()
        val resB = jobB.await() as TrashRunResult.Completed
        assertEquals(1, resB.systemDeletedCount)
        assertEquals(listOf(listOf(122L)), released)
        assertNull(coordinator.activeInFlightAttemptId())
    }

    @Test
    fun `r2_4 SYSTEM_CONFIRMED recovery is blocked while previous attempt is still SETTLING in-process`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val seq = AtomicInteger(0)
        val coordinator = TrashLaunchCoordinator<String>(
            mainDispatcher = dispatcher,
            idGenerator = { "sysconf-settle-${seq.incrementAndGet()}" },
        )
        val host = FakeTrashHost()
        coordinator.attachHost(host)

        val journal = InMemoryCleanupTrashJournalStore()
        val releaseEntered = CompletableDeferred<Unit>()
        val releaseContinue = CompletableDeferred<Unit>()
        val releasedBatches = mutableListOf<List<Long>>()

        fun buildExecutor(blockRelease: Boolean) = CleanupTrashExecutor<String>(
            sdkInt = 34,
            planBinding = bindingA,
            verifyBoundBatch = { _, _ -> },
            submit = { "req" },
            launch = { batchLaunch ->
                coordinator.launchAndAwait(
                    batchAttemptId = batchLaunch.batchAttemptId,
                    request = batchLaunch.request,
                    finalHandoffCheck = batchLaunch.finalHandoffCheck,
                    onBeforeLaunchAborted = batchLaunch.onBeforeLaunchAborted,
                )
            },
            probeTrashedIds = { it.toSet() },
            release = { batch ->
                if (blockRelease) {
                    releaseEntered.complete(Unit)
                    releaseContinue.await()
                }
                releasedBatches += batch.map { it.mediaId }
            },
            journal = journal,
            isAttemptActiveInProcess = coordinator::isAttemptInFlight,
            onAttemptSettled = coordinator::finishSettlement,
            nextAttemptId = coordinator::nextBatchAttemptId,
        )

        // 1) A 收到 RESULT_OK → 探针核实 → 持久翻为 SYSTEM_CONFIRMED → 挂起在 release(A)（仍处于 SETTLING）
        val jobA = async(dispatcher) { buildExecutor(blockRelease = true).run(listOf(candidate(131))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("sysconf-settle-1"), Activity.RESULT_OK))
        runCurrent()
        releaseEntered.await()

        assertEquals(TrashJournalPhase.SYSTEM_CONFIRMED, journal.load()?.phase)
        assertTrue(coordinator.isAttemptInFlight("sysconf-settle-1"))

        // 2) 并发进入 B：必须被 reconcileJournalBeforeNewBatch 的活跃守卫拦截（不并发重复写账本、不清 A 槽）
        val concurrentB = buildExecutor(blockRelease = false).run(listOf(candidate(132))) as TrashRunResult.Failed
        assertEquals(CleanupFailure.LAUNCH_FAILED, (concurrentB.cause as CleanupAbort).failure)
        assertTrue("并发 B 不得抢跑调用 release", releasedBatches.isEmpty())
        assertEquals("A 的 SYSTEM_CONFIRMED 槽位必须保持完整", "sysconf-settle-1", journal.load()?.batchAttemptId)

        // 3) 放行 A 完成落账与 finishSettlement → 之后 B 正常完成
        releaseContinue.complete(Unit)
        runCurrent()
        val resA = jobA.await() as TrashRunResult.Completed
        assertEquals(1, resA.systemDeletedCount)
        assertNull(journal.load())
        assertNull(coordinator.activeInFlightAttemptId())

        val jobB = async(dispatcher) { buildExecutor(blockRelease = false).run(listOf(candidate(132))) }
        runCurrent()
        assertTrue(host.deliver(trashRegKeyFor("sysconf-settle-2"), Activity.RESULT_OK))
        runCurrent()
        val resB = jobB.await() as TrashRunResult.Completed
        assertEquals(1, resB.systemDeletedCount)
        assertEquals(listOf(listOf(131L), listOf(132L)), releasedBatches)
    }
}
