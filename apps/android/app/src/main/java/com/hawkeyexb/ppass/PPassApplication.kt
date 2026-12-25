package com.hawkeyexb.ppass

import android.app.Activity
import android.app.Application
import android.content.IntentSender
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Bundle
import android.os.SystemClock
import com.hawkeyexb.ppass.backup.cleanup.CleanupTrashJournalStore
import com.hawkeyexb.ppass.backup.cleanup.FileCleanupTrashJournalStore
import com.hawkeyexb.ppass.backup.cleanup.TrashLaunchCoordinator
import com.hawkeyexb.ppass.backup.flow.TriggerReason
import com.hawkeyexb.ppass.backup.flow.onFlowAppForeground
import com.hawkeyexb.ppass.backup.flow.onFlowNetworkChanged
import com.hawkeyexb.ppass.backup.flow.onUnmeteredNetworkChanged
import com.hawkeyexb.ppass.backup.flow.requestFlowWake
import com.hawkeyexb.ppass.backup.evaluateDefinitiveEvents
import com.hawkeyexb.ppass.backup.NotifyOnFailurePrefs
import com.hawkeyexb.ppass.backup.OnboardedDesktopsStore
import com.hawkeyexb.ppass.backup.flow.flowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.reconcileWatchOnProcessStart
import com.hawkeyexb.ppass.backup.flow.parkFlowNetwork
import com.hawkeyexb.ppass.i18n.AppLanguagePrefs
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.AndroidKeystoreIdentityWrapper
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.recordDesktopClose
import com.hawkeyexb.ppass.transport.IdentityStore
import com.hawkeyexb.ppass.transport.PairingRejectionCleanup
import com.hawkeyexb.ppass.transport.PairingStore
import com.hawkeyexb.ppass.transport.NetworkIdleReaper
import com.hawkeyexb.ppass.transport.cancelLegacyUnpairNotices
import com.hawkeyexb.ppass.transport.peerCloseListener
import kotlin.concurrent.thread
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

class PPassApplication : Application() {
    /** 进程内唯一的设备身份；轮换新身份前先清理旧配对，以免后台拿新身份被拒。 */
    val identity: IdentityStore by lazy {
        IdentityStore(
            filesDir,
            AndroidKeystoreIdentityWrapper(),
            beforeNewIdentity = { PairingStore(filesDir).load()?.let { clearLocalPairingLogged(this, it) } },
            log = { PLog.i("PPassIdentity", it) },
        )
    }

    /** 桌面明确拒绝配对后的本地清理与提示落盘。 */
    internal val pairingRejectionCleanup by lazy {
        PairingRejectionCleanup(
            currentPairing = { PairingStore(filesDir).load() },
            loss = flowDeliveryPairingLoss,
            clear = { clearLocalPairingLogged(this, it) },
            recordNotice = {
                runCatching { com.hawkeyexb.ppass.backup.PairingRemovedNoticeStore(filesDir).record(it.pairingId) }
                    .onFailure { e -> PLog.w("PPassDisconnect", "pairing-removed notice not persisted", e) }
            },
        )
    }

    /** #2478：进程级系统回收站启动协调器，批次身份与接收/丢弃策略与 Activity 实例彻底解耦。 */
    internal val trashLaunchCoordinator: TrashLaunchCoordinator<IntentSender> by lazy {
        TrashLaunchCoordinator(
            onDrainedLateResult = { regKey, resultCode ->
                PLog.i("PPassCleanup", "drained late trash result for $regKey resultCode=$resultCode")
            },
        )
    }

    /** #2478：进程级释放单槽持久日志（SUBMITTED_UNKNOWN / SYSTEM_CONFIRMED）。 */
    internal val trashJournalStore: CleanupTrashJournalStore by lazy {
        FileCleanupTrashJournalStore(filesDir)
    }

    /** 内存镜像当前有效 pairingId，供步骤 4 交接点零新增持久 I/O 同步终检使用。 */
    @Volatile
    private var livePairingIdCache: String? = null

    internal fun updateLivePairingId(pairingId: String?) {
        livePairingIdCache = pairingId?.takeIf { it.isNotBlank() }
    }

    internal fun currentLivePairingId(): String? {
        val cached = livePairingIdCache
        val cleared = pairingRejectionCleanup.clearedPairingId.value
        if (cached != null && cleared != null && cached == cleared) {
            return null
        }
        return cached
    }

    /** One iroh Endpoint for every foreground and Flow delivery connection in this process. */
    val daemonClient = DaemonClient(
        bindLog = { PLog.i("PPassBind", it) },
        secretKey = { identity.secretKey() },
    ).also { client ->
        client.onPeerClosed = { nodeId, code -> onDesktopClosedConnection(nodeId, code) }
    }

    /** 上传 provider 入站关闭监听（与 [daemonClient] 共用 [onDesktopClosedConnection]，由运行时打开时登记）。 */
    internal val providerCloseListener by lazy {
        peerCloseListener { nodeId, code -> onDesktopClosedConnection(nodeId, code) }
    }

    private fun onDesktopClosedConnection(nodeId: String, code: Long) {
        if (recordDesktopClose(nodeId, code, PairingStore(filesDir).load(), flowDeliveryPairingLoss)) {
            PLog.i("PPassFlow", "connection closed by the recorded desktop code=$code — pairing rejected")
        } else {
            PLog.i("PPassFlow", "connection closed by peer code=$code — not the recorded desktop's not-paired close; treated as unreachable")
        }
    }

    /** 后台空闲 30s 后关闭 iroh endpoints。 */
    internal val networkIdleReaper by lazy {
        NetworkIdleReaper(
            scope = noticeScope,
            park = { daemonClient.closeIfIdle() and parkFlowNetwork() },
            log = { PLog.i("PPassFlow", it) },
        ).also { reaper -> daemonClient.onBound = reaper::onBound }
    }

    @Volatile private var lastNetworkSignature: String? = null

    override fun onCreate() {
        super.onCreate()
        AppLanguagePrefs.applyOnApplicationCreate(this)
        // 冷启动初始化四桶缓存定额（读一次可用空间，按 clamp(5%, 150 MiB, 1.5 GiB) 隔离四桶并清扫残留暂存）。
        runCatching { com.hawkeyexb.ppass.cache.AppMediaCache.initOnColdStart(this) }
            .onFailure { PLog.w("PPassCache", "four-bucket cache cold-start init failed", it) }
        resolveIdentityFirst()
        updateLivePairingId(runCatching { PairingStore(filesDir).load()?.pairingId }.getOrNull())
        // 任何 Activity/Worker 读取前先初始化通知偏好（新装默认关、已有用户保持原值）。
        runCatching {
            NotifyOnFailurePrefs(filesDir).initIfAbsent(
                existingUser = PairingStore(filesDir).load() != null || OnboardedDesktopsStore(filesDir).anyOnboarded(),
            )
        }.onFailure { PLog.w("PPassNotify", "notify prefs init failed; stays off until next launch", it) }
        // 排在老用户通知初始化之后：一次性为升级时已配对且范围非空的桌面补记 onboarded。
        runCatching {
            val nodeId = PairingStore(filesDir).load()?.daemonNodeId
            if (OnboardedDesktopsStore(filesDir).initIfAbsent(nodeId) {
                    com.hawkeyexb.ppass.backup.BackupScopeStore(this, nodeId).selectedBucketIds()?.isNotEmpty() == true
                }
            ) PLog.i("PPassFlow", "onboarding: backfilled desktop=${nodeId?.take(8)} at upgrade")
        }.onFailure { PLog.w("PPassFlow", "onboarding: backfill init failed; retried next launch", it) }
        thread(name = "ppass-boot-check") {
            requestFlowWake(this, TriggerReason.PROCESS_START)
            runCatching {
                reconcileWatchOnProcessStart(
                    this, System.currentTimeMillis(), SystemClock.elapsedRealtime(),
                )
            }.onFailure { error ->
                PLog.w("PPassLegacyWatch", "legacy watch reconciliation failed; Flow continues", error)
            }
            // 排在监听对账之后，确保刚记下的中断在本轮即可被评估发通知。
            evaluateDefinitiveEvents(this)
            runCatching { cancelLegacyUnpairNotices(this) }
                .onFailure { PLog.w("PPassDisconnect", "legacy unpair notice cancel failed", it) }
        }
        registerNetworkCallback()
        registerActivityLifecycleCallbacks(ForegroundWatcher())
        networkIdleReaper.setForeground(false)
        // 配对失效时先评估发送通知（此时配对记录仍在），再执行本地清理。
        noticeScope.launch {
            flowDeliveryPairingLoss.changes.collect {
                evaluateDefinitiveEvents(this@PPassApplication)
                pairingRejectionCleanup.onLossRecorded()
            }
        }
    }

    /** 在 onCreate 有限等待 Keystore 身份解密完成，避免卡死引发启动 ANR；超时后由调用方在锁/Gate 上等待。 */
    private fun resolveIdentityFirst() {
        val resolver = thread(name = "ppass-identity") {
            runCatching { identity.secretKey() }
                .onFailure { PLog.w("PPassIdentity", "identity unavailable at process start", it) }
        }
        resolver.join(IDENTITY_WAIT_MS)
        if (resolver.isAlive) PLog.w("PPassIdentity", "identity still resolving after ${IDENTITY_WAIT_MS}ms; continuing start-up")
    }

    /** 确定事件评估与监听用的进程级 IO scope（涉及阻塞文件读取与 binder 调用）。 */
    internal val noticeScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private fun registerNetworkCallback() {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        runCatching {
            cm.registerDefaultNetworkCallback(
                object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) = changed("available:$network")

                    override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                        // 过滤信号强度等高频抖动，仅在网络或计费状态变化时触发。
                        changed("caps:$network:${caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)}")
                    }

                    override fun onLost(network: Network) = changed("lost:$network", lost = true)
                },
            )
        }.onFailure { PLog.w("PPassFlow", "network callback registration failed", it) }
        // Wi-Fi 无外网时系统默认网络会切到移动数据，需单独监听不计流量网络以支持纯局域网。
        runCatching {
            cm.registerNetworkCallback(
                NetworkRequest.Builder().addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED).build(),
                object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) = onUnmeteredNetworkChanged(this@PPassApplication, network, lost = false)

                    override fun onLost(network: Network) = onUnmeteredNetworkChanged(this@PPassApplication, network, lost = true)
                },
            )
        }.onFailure { PLog.w("PPassFlow", "unmetered network callback registration failed", it) }
    }

    private fun changed(signature: String, lost: Boolean = false) {
        if (signature == lastNetworkSignature) return
        lastNetworkSignature = signature
        onFlowNetworkChanged(this, lost)
    }

    /** 按 started/stopped 计数判断前后台切换，避免权限弹窗、旋转屏幕引起的误触发。 */
    private inner class ForegroundWatcher : ActivityLifecycleCallbacks {
        private var started = 0
        private var recreating = false

        override fun onActivityStarted(activity: Activity) {
            appVisible = true
            networkIdleReaper.setForeground(true)
            if (started++ == 0 && !recreating) {
                onFlowAppForeground(this@PPassApplication)
                noticeScope.launch { evaluateDefinitiveEvents(this@PPassApplication) }
            }
            recreating = false
        }

        override fun onActivityStopped(activity: Activity) {
            started = (started - 1).coerceAtLeast(0)
            appVisible = started > 0
            networkIdleReaper.setForeground(appVisible)
            if (activity.isChangingConfigurations) recreating = true
        }

        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }
}

@Volatile private var appVisible = false

internal fun isAppVisible(): Boolean = appVisible

private const val IDENTITY_WAIT_MS = 3_000L
