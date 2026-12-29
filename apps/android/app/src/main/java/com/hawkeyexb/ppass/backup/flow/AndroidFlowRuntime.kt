package com.hawkeyexb.ppass.backup.flow

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import com.hawkeyexb.ppass.proto.FlowSupersedeRequest
import android.os.BatteryManager
import android.os.Build
import android.os.SystemClock
import androidx.core.content.ContextCompat
import com.hawkeyexb.ppass.PPassApplication
import com.hawkeyexb.ppass.backup.AutoBackupPrefs
import com.hawkeyexb.ppass.backup.AutoBackupRulePrefs
import com.hawkeyexb.ppass.backup.BackupScopeStore
import com.hawkeyexb.ppass.backup.effectiveBackupScope
import com.hawkeyexb.ppass.backup.BackupSettings
import com.hawkeyexb.ppass.backup.WorkManagerWakeScheduler
import com.hawkeyexb.ppass.backup.mediaAbsenceTrusted
import com.hawkeyexb.ppass.backup.order.OrderStore
import com.hawkeyexb.ppass.backup.order.ContentResolverMediaSnapshotSource
import com.hawkeyexb.ppass.backup.order.SqliteOrderStore
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PairingStore
import com.hawkeyexb.ppass.transport.parsePeerAddrToken
import java.io.File
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.concurrent.thread
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull

private const val TAG = "PPassFlow"
private val androidLog = FlowLogger { PLog.i(TAG, it) }

/** 「仅 Wi-Fi 时备份」× 当前网络状态的传输门控（即使用户手动触发也受其约束）。 */
internal fun flowConstraintsSatisfied(context: Context): Boolean {
    val settings = BackupSettings(context.filesDir).load()
    return !settings.wifiOnly || isOnUnmetered(context)
}


/** 此刻的相册权限是否足以把「MediaStore 查不到」判为原图已删除。 */
internal fun mediaAbsenceTrustedNow(context: Context): Boolean {
    fun granted(permission: String) = ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
    val sdk = Build.VERSION.SDK_INT
    return mediaAbsenceTrusted(
        imagesGranted = granted(if (sdk >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE),
        videoGranted = sdk < 33 || granted(Manifest.permission.READ_MEDIA_VIDEO),
        sdkInt = sdk,
    )
}

/** 未充电且电量 ≤ 15% 时视为低电量（对齐 WorkManager `requiresBatteryNotLow` 口径）。 */
internal fun isBatteryLow(context: Context): Boolean {
    val intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return false
    val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
    val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
    val plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
    if (level < 0 || scale <= 0 || plugged) return false
    return level * 100 / scale <= 15
}

// ------------------------------------------------------------------ 触发入口

/** 通用异步唤醒入口（不阻塞调用方，暂停校验统一在引擎内部处理）。 */
internal fun requestFlowWake(context: Context, reason: TriggerReason) {
    val app = context.applicationContext
    thread(name = "ppass-flow-wake") {
        runCatching { runtimeFor(app)?.engine?.trigger(reason) }
            .onFailure { PLog.e(TAG, "wake $reason failed", it) }
    }
}

/** worker 入口：仅等检查阶段结束，实际传输跑在进程级 scope + FGS 中。 */
internal suspend fun runFlowWake(context: Context, reason: TriggerReason) {
    val runtime = runtimeFor(context.applicationContext) ?: return
    withTimeoutOrNull(WORKER_CHECK_BUDGET_MS) { runtime.engine.triggerAndAwaitChecks(reason) }
        ?: PLog.w(TAG, "wake $reason: checks did not finish within ${WORKER_CHECK_BUDGET_MS}ms; the cycle continues on its own")
}

/** 新增相册：立刻唤醒并对账（新相册历史照片在 G 以下，仅对账可扫出）；缩小范围无需调用。 */
@Suppress("UNUSED_PARAMETER")
internal fun requestFlowScopeBackfillAndWake(context: Context, constraintsSatisfied: Boolean) =
    requestFlowWake(context, TriggerReason.SCOPE_ADDED)

/** 重新配对成功：触发唤醒并对账（含向桌面确认已传清单）。 */
internal fun requestFlowWakeAfterRepair(context: Context) = requestFlowWake(context, TriggerReason.PAIRING_REPAIRED)

/** 暂停备份（仅在备份中有效）。 */
internal fun pauseFlow(context: Context) {
    runtimeFor(context.applicationContext)?.engine?.pause()
}

/** 继续备份（仅在已暂停有效）。 */
internal fun continueFlow(context: Context) {
    runtimeFor(context.applicationContext)?.engine?.resume()
}

/** 用户点击「重试」：将 FAILED 改回待传输（不受兜底上限约束）并唤醒循环。 */
internal fun retryFailedFlow(context: Context) {
    val app = context.applicationContext
    thread(name = "ppass-flow-retry") {
        runCatching { runtimeFor(app)?.engine?.retryFailed() }.onFailure { PLog.e(TAG, "retry failed", it) }
    }
}

/** UI 与 FGS 通知共享的引擎唯一状态流；未配对/运行时不可用时返回 null。 */
internal fun engineViewFlow(context: Context): kotlinx.coroutines.flow.StateFlow<EngineView>? =
    runtimeFor(context.applicationContext)?.engine?.view

/** 获取「取消剩余 N 张」弹窗弹出瞬间的边界与张数快照；运行时不可用时返回 null。 */
internal suspend fun remainingSnapshotFlow(context: Context): RemainingSnapshot? =
    runtimeFor(context.applicationContext)?.engine?.remainingSnapshot()

/** 确认取消剩余（仅已暂停/等待中有效），返回实际写入张数；状态不允许或不可用返回 null。 */
internal suspend fun cancelRemainingFlow(context: Context, snapshot: RemainingSnapshot): Int? =
    runtimeFor(context.applicationContext)?.engine?.cancelRemaining(snapshot)?.await()

/** 恢复已跳过照片并返回恢复张数。 */
internal suspend fun restoreSkippedFlow(context: Context): Int =
    runtimeFor(context.applicationContext)?.engine?.restoreSkipped()?.await() ?: 0

/** 计算设置页「取消剩余 N 张」展示数（与取消执行同一边界）；不可用时返回 null。 */
internal suspend fun countRemainingFlow(context: Context): Int? =
    runtimeFor(context.applicationContext)?.engine?.countRemaining()

internal fun acknowledgeFlowMissingSource(context: Context) {
    runtimeFor(context.applicationContext)?.engine?.acknowledgeMissingSource()
}

/** App 进入前台：同步记录前台时刻后异步触发带对账唤醒。 */
internal fun onFlowAppForeground(context: Context) {
    val app = context.applicationContext
    // 先同步记录前台时刻，防止后续获取运行时失败或超时导致额度闸门漏判。
    FlowForegroundHandoff.lastAppForegroundAt = androidBootInstant(app)
    thread(name = "ppass-flow-foreground") {
        runCatching { runtimeFor(app)?.engine?.onAppForeground() }.onFailure { PLog.e(TAG, "foreground trigger failed", it) }
    }
}

/** 处于 [WaitReason.SOURCE_UNAVAILABLE] 时检查目录是否恢复可读，已可读则清等待并唤醒循环。 */
internal fun healFlowSourceUnavailableIfReadable(context: Context) {
    val app = context.applicationContext
    thread(name = "ppass-flow-heal") {
        runCatching {
            val live = runtimeFor(app) ?: return@runCatching
            if (live.control.waitReason() == WaitReason.SOURCE_UNAVAILABLE) {
                live.engine.onSourcesReadable()
            }
        }.onFailure { PLog.e(TAG, "source heal check failed", it) }
    }
}

/** 前台心跳确认桌面可达时通知引擎（仅在等待桌面不可达/不健康时唤醒）。 */
internal fun onFlowDesktopReachable(context: Context) {
    val app = context.applicationContext
    thread(name = "ppass-flow-reachable") {
        runCatching { runtimeFor(app)?.engine?.onDesktopReachable() }.onFailure { PLog.e(TAG, "reachable trigger failed", it) }
    }
}

/** 网络变化时先通知 iroh 重探路径；仅当完全无默认网络时才判 [lost] 路径失败。 */
internal fun onFlowNetworkChanged(context: Context, lost: Boolean = false) {
    val app = context.applicationContext
    thread(name = "ppass-flow-network") {
        runCatching {
            val runtime = runtimeFor(app) ?: return@runCatching
            runCatching { runtime.bridge.networkChange() }.onFailure { PLog.w(TAG, "network_change failed", it) }
            if (lost && !hasDefaultNetwork(app)) runtime.engine.onNetworkLost() else runtime.engine.onNetworkChanged()
        }.onFailure { PLog.e(TAG, "network trigger failed", it) }
    }
}

/** 不计流量网络出现或断开：出现时重新检查仅 Wi‑Fi 条件；固定流量网络断开时立即判路径失败，不退回移动数据。 */
internal fun onUnmeteredNetworkChanged(context: Context, network: android.net.Network, lost: Boolean) {
    val app = context.applicationContext
    thread(name = "ppass-flow-network") {
        runCatching {
            val runtime = runtimeFor(app) ?: return@runCatching
            if (lost && runtime.route.isBound(network)) runtime.engine.onNetworkLost() else runtime.engine.onNetworkChanged()
        }.onFailure { PLog.e(TAG, "unmetered network trigger failed", it) }
    }
}

private fun hasDefaultNetwork(context: Context): Boolean {
    val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager ?: return false
    return cm.activeNetwork != null
}

// ------------------------------------------------------------------ UI 读取

/** 当前运行时（不触发构造）；UI 投影用。 */
internal fun liveFlowRuntime(): AndroidFlowRuntime? = synchronized(runtimeLock) { runtime }

internal fun flowProjection(context: Context, bucketIds: Set<Long>?, inScopeTotal: Long?, remaining: Long?): FlowProjection? {
    val live = runtimeFor(context.applicationContext) ?: return null
    return FlowProjection.of(live.store, live.engine.display.value, live.control, bucketIds, inScopeTotal, remaining, live.scopeTimeOf, details = live.engine.syncDetails())
}

// ------------------------------------------------------------------ 生命周期

internal class AndroidFlowRuntime(
    val ownerKey: String,
    val daemonNodeId: String,
    val pairingId: String,
    val engine: FlowEngine,
    val store: OrderStore,
    val control: FlowControl,
    val bridge: IrohBlobsProviderBridge,
    val route: UnmeteredNetworkRoute,
    private val writer: FlowWriter,
    private val scope: CoroutineScope,
    private val sqlite: SqliteOrderStore,
    val scopeTimeOf: (mediaId: Long, storedSec: Long) -> Long,
    private val onShutdown: () -> Unit = {},
) {
    fun shutdown() {
        scope.cancel()
        writer.shutdown()
        runCatching { sqlite.close() }
        onShutdown()
    }
}

/** 断开配对时停止运行时并撤销权限，保留 order 表供同台桌面重连复用；与新配对启用、令牌发放统一在 [pairingStateLock] 串行排序。 */
internal fun clearFlowRuntime(context: Context, daemonNodeId: String) {
    val stale = synchronized(runtimeLock) {
        runtime?.takeIf { it.daemonNodeId == daemonNodeId }?.also { runtime = null }
    }
    stale?.shutdown()
    synchronized(pairingStateLock) {
        activePairingOwnership = null
        runCatching { sharedNativeProvider?.setAllowedPeer(null) }.onFailure { PLog.w(TAG, "clearFlowRuntime: clearing allowed peer failed; ignoring", it) }
        runCatching { sharedNativeProvider?.revoke() }.onFailure { PLog.w(TAG, "clearFlowRuntime: revoke failed; ignoring", it) }
    }
}

internal fun flowRuntimeOwnerKey(daemonNodeId: String, pairingId: String): String =
    "$daemonNodeId:$pairingId"

/** 有限等待运行时构造完成（避免原生 open 阻塞拖死所有调用入口）；复用键纳入 `pairingId` 以区分同电脑重配。 */
internal fun runtimeFor(context: Context): AndroidFlowRuntime? {
    val app = context.applicationContext
    val pairing = PairingStore(app.filesDir).load() ?: return null.also { PLog.i(TAG, "runtimeFor: not paired") }
    if (pairing.pairingId.isBlank()) return null.also { PLog.w(TAG, "runtimeFor: blank pairing id; refusing to build") }
    val key = flowRuntimeOwnerKey(pairing.daemonNodeId, pairing.pairingId)
    val task = synchronized(runtimeLock) {
        runtime?.let { live ->
            if (live.ownerKey == key) return live
            runtime = null
            live.shutdown()
        }
        building?.takeIf { it.first == key }?.second ?: FutureTask {
            buildRuntime(app, pairing.daemonNodeId, pairing.pairingId, key)
        }.also { future ->
            building = key to future
            thread(name = "ppass-flow-init") { future.run() }
        }
    }
    val started = SystemClock.elapsedRealtime()
    return try {
        task.get(INIT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
    } catch (_: TimeoutException) {
        PLog.e(TAG, "runtimeFor: initialization still running after ${INIT_TIMEOUT_MS}ms; giving up this call")
        null
    } catch (failure: Exception) {
        PLog.e(TAG, "runtimeFor: initialization failed", failure)
        synchronized(runtimeLock) { if (building?.second === task) building = null }
        null
    }.also { PLog.i(TAG, "runtimeFor: ready=${it != null} in ${SystemClock.elapsedRealtime() - started}ms") }
}

private fun buildRuntime(app: Context, daemonNodeId: String, pairingId: String, ownerKey: String): AndroidFlowRuntime {
    PLog.i(TAG, "buildRuntime: start")
    migrateLegacyFlowState(app.filesDir)
    val application = app as PPassApplication
    val writer = FlowWriter.start("ppass-flow-writer")
    val sqlite = SqliteOrderStore.open(app)
    val store = WriterGuardedOrderStore(sqlite, SingleThreadWrites(writer.thread))
    val cleared = runBlocking(writer.dispatcher) { store.claimOwner(daemonNodeId, idFloor = System.currentTimeMillis()) }
    PLog.i(TAG, "buildRuntime: order store ready (cleared for a different desktop=$cleared)")
    val native = sharedNativeProvider(app)
    synchronized(pairingStateLock) {
        val persisted = PairingStore(app.filesDir).load()
        val persistedKey = persisted?.takeIf { it.pairingId.isNotBlank() }?.let { flowRuntimeOwnerKey(it.daemonNodeId, it.pairingId) }
        if (persistedKey != ownerKey) {
            PLog.w(TAG, "buildRuntime: pairing moved before native activation; discarding without mutating active pairing")
            writer.shutdown()
            runCatching { sqlite.close() }
            error("pairing moved during construction")
        }
        val targetPid = PairingId(pairingId)
        if (activePairingOwnership != null && activePairingOwnership?.pairingId != targetPid) {
            // 同电脑或跨电脑直接重配覆盖：先 revoke 递增代次作废旧配对在途导入，再启用新配对。
            native.revoke()
        }
        native.setAllowedPeer(daemonNodeId)
        activePairingOwnership = ImportOwnershipToken(targetPid, native.currentRevokeEpoch())
    }
    PLog.i(TAG, "buildRuntime: native blobs provider ready")
    val bridge = IrohBlobsProviderBridge(native)
    val pairing: () -> Pairing? = { PairingStore(app.filesDir).load() }
    val client = application.daemonClient
    val desktopFor: suspend (Pairing) -> FlowReceiptClient = { p ->
        client.bind(application.identity.secretKey())
        DaemonFlowReceiptClient(client, parsePeerAddrToken(p.daemonAddrToken))
    }
    val androidImporter = AndroidMediaImporter.forContentResolver(app, bridge, androidLog)
    val importer: MediaImporter = com.hawkeyexb.ppass.backup.folder.CompositeMediaImporter(androidImporter)
    val scopeStore = BackupScopeStore(app)
    val folderRegistry = com.hawkeyexb.ppass.backup.folder.FolderAccess.registry(app)
    val effectiveScope = {
        effectiveBackupScope(
            scopeStore.scope(), scopeStore.knownBucketIds(),
            folderRegistry.allRecords().mapTo(HashSet()) { it.bucketId }, scopeStore.sinceSec(),
        )
    }
    val captureTimeReader = com.hawkeyexb.ppass.backup.folder.SafFolderCaptureTimeReader(app)
    val folderSource = com.hawkeyexb.ppass.backup.folder.FolderMediaSnapshotSource(
        folderRegistry,
        treeFor = { record -> com.hawkeyexb.ppass.backup.folder.SafFolderTree(app, android.net.Uri.parse(record.treeUri)) },
        scopeProvider = { effectiveScope() },
        captureAtMs = captureTimeReader::read,
    )
    val sourceAlbumResolver = SourceAlbumResolver.forAndroid(app, folderRegistry)
    val control = FlowControlStore(app.filesDir)
    val delivery = NativeFlowDeliveryPort(
        attempts = FlowAttempts(control) { androidBootInstant(app)?.bootCount },
        bridge = bridge,
        serve = { lease, _, reservationId -> importer.serve(lease, reservationId) },
        resolveSourceAlbum = sourceAlbumResolver::resolve,
        pairing = pairing,
        desktopFor = desktopFor,
        subscribe = { p, onConnected, onEvent ->
            client.bind(application.identity.secretKey())
            client.subscribeTimeline(
                parsePeerAddrToken(p.daemonAddrToken),
                onConnected = { onConnected() },
                onFlowEvent = { kind, data -> onEvent(kind, data) },
                onInvalidated = {},
            )
        },
        cancelTuple = { p, tuple ->
            client.bind(application.identity.secretKey())
            client.flowCancelTuple(parsePeerAddrToken(p.daemonAddrToken), tuple)
        },
        log = androidLog,
        clock = SystemClock::elapsedRealtime,
    )
    // inScope 每张候选都会问，规则开关按 1 秒节流缓存。
    val rulePrefs = com.hawkeyexb.ppass.backup.autoBackupRulePrefs(app)
    var ruleCache = false
    var ruleCachedAt = RULE_CACHE_NEVER_MS
    val ruleOn = {
        val now = SystemClock.elapsedRealtime()
        if (ruleCacheDue(now, ruleCachedAt)) {
            ruleCache = rulePrefs.enabled()
            ruleCachedAt = now
        }
        ruleCache
    }
    val compositeMedia = com.hawkeyexb.ppass.backup.folder.CompositeMediaSnapshotSource(
        primary = ContentResolverMediaSnapshotSource(app, {
            if (ruleOn()) scopeStore.scope()?.let { scope ->
                scope.copy(buckets = scope.buckets.filterNot { com.hawkeyexb.ppass.backup.folder.isFolderId(it) }.toSet())
            } else null
        }, absenceTrusted = { mediaAbsenceTrustedNow(app) }),
        folder = folderSource,
    )
    val scopeTimeOf = { mediaId: Long, storedSec: Long ->
        compositeMedia.lookup(mediaId)?.snapshot?.dateAddedSec ?: storedSec
    }
    // 切换绑定线路后需重置两端点套接字以使用新网络绑定。
    val route = UnmeteredNetworkRoute(
        app,
        wifiOnly = { BackupSettings(app.filesDir).load().wifiOnly },
        onRebound = {
            runCatching { bridge.networkChange() }.onFailure { PLog.w(TAG, "route: provider network_change failed", it) }
            runCatching { client.closeIfIdle() }.onFailure { PLog.w(TAG, "route: closing the idle control endpoint failed", it) }
        },
    )
    val scope = CoroutineScope(SupervisorJob() + writer.dispatcher)
    val auditScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    lateinit var engine: FlowEngine
    val dispatcher = AuditOutboxDispatcher(
        store = store,
        pairing = pairing,
        transportFor = { p ->
            client.bind(application.identity.secretKey())
            DaemonFlowAuditTransport(client, parsePeerAddrToken(p.daemonAddrToken))
        },
        acknowledgeEvents = { ids -> engine.acknowledgeAudit(ids) },
    )
    engine = FlowEngine(
        store = store,
        media = compositeMedia,
        importer = importer,
        delivery = delivery,
        // 探测前预热 provider endpoint 与 hello 并行连 relay，避免首次 serve 耗尽上线预算。
        probe = DaemonDesktopProbe(pairing, desktopFor, log = androidLog, clock = SystemClock::elapsedRealtime).let { hello ->
            DesktopProbe {
                runCatching { native.prewarm() }.onFailure { PLog.w(TAG, "provider prewarm failed; serve binds instead", it) }
                hello.probe()
            }
        },
        presence = RemotePresence { hashes ->
            val p = pairing() ?: error("not paired")
            client.bind(application.identity.secretKey())
            RemotePresenceProbe(client).missing(parsePeerAddrToken(p.daemonAddrToken), hashes)
        },
        foreground = AndroidForegroundLease(app, control),
        scheduler = WorkManagerWakeScheduler(app),
        control = control,
        conditions = {
            val settings = BackupSettings(app.filesDir).load()
            Conditions(
                paired = pairing() != null,
                autoBackupEnabled = AutoBackupPrefs(app.filesDir).enabled(),
                wifiOnly = settings.wifiOnly,
                onUnmetered = isOnUnmetered(app),
                batteryLow = isBatteryLow(app),
            )
        },
        syncScope = { if (ruleOn()) effectiveScope() else null },
        inScope = { bucket, added, mediaId ->
            ruleOn() && run {
                val effective = if (com.hawkeyexb.ppass.backup.folder.isFolderId(bucket)) effectiveScope() else scopeStore.scope()
                if (effective == null || bucket !in effective.buckets) return@run false
                // 仅设起始时间门槛时按当前来源重算拍摄时间，全部范围跳过 lookup。
                val effectiveAdded = if (effective.sinceSec != null) scopeTimeOf(mediaId, added) else added
                effective.contains(bucket, effectiveAdded)
            }
        },
        pairingId = { pairing()?.pairingId?.takeIf { it.isNotBlank() }?.let(::PairingId) },
        importOwnership = { pid ->
            synchronized(pairingStateLock) {
                activePairingOwnership?.takeIf { it.pairingId == pid }
            }
        },
        scope = scope,
        io = Dispatchers.IO,
        log = androidLog,
        bootClock = { androidBootInstant(app) },
        appForegroundAt = { FlowForegroundHandoff.lastAppForegroundAt },
        locationReadable = { AndroidMediaImporter.canReadMediaLocation(app) },
        supersede = SupersedeClient { pid, oldHash, newHash, provider ->
            val p = pairing() ?: error("not paired")
            client.bind(application.identity.secretKey())
            RemoteSupersede(client).supersede(
                parsePeerAddrToken(p.daemonAddrToken),
                FlowSupersedeRequest(pid.value, oldHash, newHash, provider),
            )
        },
        afterCycle = { auditScope.launch { dispatcher.flush() } },
        route = route,
        picked = com.hawkeyexb.ppass.backup.picked.PickedUploads.store(app),
        onPickedSettled = { com.hawkeyexb.ppass.backup.picked.PickedUploads.release(app, it.uri) },
        folderDiscovery = { if (ruleOn()) compositeMedia.readFolderInScope() else emptySequence() },
        sourcesReadable = { com.hawkeyexb.ppass.backup.folder.FolderAccess.areAllReadable(app) },
    )
    FlowForegroundHandoff.control = control
    FlowForegroundHandoff.onLost = { reason -> engine.onForegroundLost(reason) }
    scope.launch { engine.status.collect { application.networkIdleReaper.setEngineBusy(it.phase != LoopPhase.IDLE) } }
    engine.start()
    val built = AndroidFlowRuntime(ownerKey, daemonNodeId, pairingId, engine, store, control, bridge, route, writer, scope, sqlite, scopeTimeOf) {
        application.networkIdleReaper.setEngineBusy(false)
    }
    synchronized(runtimeLock) {
        val current = PairingStore(app.filesDir).load()
        val currentKey = current?.takeIf { it.pairingId.isNotBlank() }?.let { flowRuntimeOwnerKey(it.daemonNodeId, it.pairingId) }
        if (currentKey != ownerKey) {
            PLog.w(TAG, "buildRuntime: pairing moved during construction; discarding")
            built.shutdown()
            building = null
            error("pairing moved during construction")
        }
        runtime = built
        building = null
    }
    PLog.i(TAG, "buildRuntime: published")
    return built
}

/** 一次性清理旧账本与旧保护状态文件（桌面按内容去重，不迁移旧账本；仅通过标记文件执行一次）。 */
internal fun migrateLegacyFlowState(filesDir: File) {
    val marker = File(filesDir, "flow-migrated-arch13")
    if (marker.exists()) return
    File(filesDir, "flow-state").deleteRecursively()
    File(filesDir, "flow-transfer-protection.json").delete()
    filesDir.listFiles { f -> f.name.startsWith("flow-transfer-protection.json.") }?.forEach { it.delete() }
    runCatching { marker.writeText("1") }
}

/** 进程内单例约束：同一进程第二次打开原生仓库会永久阻塞，断开只 revoke 不关闭。 */
private val nativeProviderLock = Any()

@Volatile
private var sharedNativeProvider: AndroidNativeIrohBlobsProvider? = null

/** 关闭原生 provider endpoint（不关 store）；未打开返回 true，桌面仍在传输时返回 false。 */
internal fun parkFlowNetwork(): Boolean =
    sharedNativeProvider?.let { runCatching { it.park() }.getOrElse { failure -> PLog.w(TAG, "park failed", failure); false } } ?: true

private fun sharedNativeProvider(context: Context): AndroidNativeIrohBlobsProvider =
    sharedNativeProvider ?: synchronized(nativeProviderLock) {
        sharedNativeProvider ?: run {
            PLog.i(TAG, "native blobs provider: opening (once per process)")
            AndroidNativeIrohBlobsProvider.open(
                context.filesDir,
                (context.applicationContext as PPassApplication).providerCloseListener,
            ).also { sharedNativeProvider = it }
        }
    }

private val runtimeLock = Any()
private var runtime: AndroidFlowRuntime? = null
private var building: Pair<String, FutureTask<AndroidFlowRuntime>>? = null

/** 统一排序撤配 `revoke()`、新配对启用与 `(pairingId, expectedEpoch)` 令牌发放，防止同电脑重配竞态。 */
private val pairingStateLock = Any()
private var activePairingOwnership: ImportOwnershipToken? = null

private const val INIT_TIMEOUT_MS = 20_000L
private const val WORKER_CHECK_BUDGET_MS = 8 * 60 * 1000L
