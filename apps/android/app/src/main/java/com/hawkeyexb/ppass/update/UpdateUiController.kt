// 更新状态机：检查 → 决策 → 下载 → 校验 → 安装 → 回执。
// 自动检查仅挂在冷启动与 ON_RESUME（共用 6h 节流门，避免匿名调用 GitHub API 触发限流）；手动检查不受限。
package com.hawkeyexb.ppass.update

import android.content.Context
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.log.PLog
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch

/** 更新 UI 的互斥状态。 */
sealed interface UpdateUiState {
    data object Idle : UpdateUiState

    /** 手动检查进行中（设置行内反馈，不弹窗）。 */
    data object Checking : UpdateUiState

    data class Available(val info: UpdateInfo, val manual: Boolean) : UpdateUiState
    data class Downloading(val received: Long, val total: Long, val version: String) : UpdateUiState
    data class Verifying(val version: String) : UpdateUiState
    data class Failed(val kind: UpdateFailureKind, val version: String) : UpdateUiState
    data class ReadyToInstall(val version: String) : UpdateUiState
    data class Installing(val version: String) : UpdateUiState
}

/** Snackbar 级一过性反馈。 */
data class UpdateNotice(val textRes: Int, val arg: String? = null)

/** WorkManager 状态归约输入（提纯以支持 JVM 单测，不依赖 `WorkInfo`）。 */
internal enum class WorkSignal { None, Enqueued, Running, Succeeded, Failed, Cancelled }

/**
 * worker 信号归约为 UI 状态；None/Cancelled 返回 null，避免 pending 已写但 work 尚未入队可见的竞态回退到 Idle。
 */
internal fun reduceWorkSignal(
    signal: WorkSignal,
    received: Long,
    total: Long,
    verifying: Boolean,
    failureKind: UpdateFailureKind?,
    pending: PendingUpdate,
): UpdateUiState? = when (signal) {
    WorkSignal.Enqueued, WorkSignal.Running ->
        if (verifying) {
            UpdateUiState.Verifying(pending.version)
        } else {
            UpdateUiState.Downloading(received, total, pending.version)
        }
    WorkSignal.Succeeded -> UpdateUiState.ReadyToInstall(pending.version)
    WorkSignal.Failed ->
        UpdateUiState.Failed(failureKind ?: UpdateFailureKind.Unexpected, pending.version)
    WorkSignal.None, WorkSignal.Cancelled -> null
}

/** 自动检查遇到落盘待办时的策略（[pendingAutoCheckAction] 返回值）。 */
internal enum class PendingAutoCheckAction {
    Check,
    Skip,
    ClearStaleThenCheck,
}

/**
 * 自动检查前判定落盘待办是否孤儿：WorkManager 满 1 天会清理终态记录（未设 keepResultsForAtLeast），
 * 若记录已为 None 或 Cancelled，按孤儿清掉待办后再查。
 */
internal fun pendingAutoCheckAction(
    pending: PendingUpdate?,
    signal: WorkSignal,
): PendingAutoCheckAction = when {
    pending == null -> PendingAutoCheckAction.Check
    signal == WorkSignal.None || signal == WorkSignal.Cancelled ->
        PendingAutoCheckAction.ClearStaleThenCheck
    else -> PendingAutoCheckAction.Skip
}

/** 同一份更新是否已有活跃请求在跑（只认待办绑定的 workId）。 */
internal fun downloadAlreadyInFlight(
    pending: PendingUpdate?,
    info: UpdateInfo,
    signal: WorkSignal,
): Boolean =
    pending != null &&
        downloadIdentityOf(pending.version, pending.url, pending.sha256) ==
        downloadIdentityOf(info.version, info.url, info.sha256) &&
        (signal == WorkSignal.Enqueued || signal == WorkSignal.Running)

/** 自动检查完整门序：6h 节流门 → 空闲检查 → 待办/孤儿判定 → 发起检查 → 记账。 */
internal suspend fun runAutoCheck(
    prefs: UpdatePrefs,
    now: () -> Long,
    isIdle: () -> Boolean,
    readWorkSignal: suspend () -> WorkSignal,
    check: suspend () -> Unit,
    onOrphanCleared: (version: String) -> Unit = {},
): Boolean {
    if (!shouldAutoCheck(prefs.lastCheckAt(), now())) return false
    if (!isIdle()) return false
    val pending = prefs.pendingUpdate()
    if (pending != null) {
        when (pendingAutoCheckAction(pending, readWorkSignal())) {
            PendingAutoCheckAction.Skip -> return false
            PendingAutoCheckAction.ClearStaleThenCheck -> {
                // 清掉过期/孤儿待办重新检查新版；缓存产物按身份分目录，同类更新仍可直接复用。
                if (!isIdle()) return false
                prefs.clearPending()
                onOrphanCleared(pending.version)
            }
            PendingAutoCheckAction.Check -> Unit
        }
    }
    check()
    // 无论成败都记账，避免限流下每次 resume 重复请求。
    prefs.markChecked(now())
    return true
}

/** App 回到前台时安装步骤的收尾动作（[resumeInstallAction] 返回值）。 */
internal enum class ResumeInstallAction {
    None,
    ContinueInstall,
    StayReady,
    ReconcileInstalling,
}

/**
 * App 回到前台时的安装状态对账：会话仍存活时继续等待系统安装页回执，
 * 仅当会话已消失且无回执时才准备退回 ReadyToInstall。
 */
internal fun resumeInstallAction(
    state: UpdateUiState,
    awaitingInstallPermission: Boolean,
    canInstall: Boolean,
    sessionAlive: Boolean,
): ResumeInstallAction = when {
    awaitingInstallPermission && state is UpdateUiState.ReadyToInstall ->
        if (canInstall) ResumeInstallAction.ContinueInstall else ResumeInstallAction.StayReady
    state is UpdateUiState.Installing && !sessionAlive -> ResumeInstallAction.ReconcileInstalling
    else -> ResumeInstallAction.None
}

/** 回到前台后等待迟到安装回执的宽限时间。 */
internal const val INSTALL_RECONCILE_GRACE_MS = 1_500L

class UpdateUiController(
    private val context: Context,
    private val scope: CoroutineScope,
    private val versionName: String,
    private val prefs: UpdatePrefs = UpdatePrefs(context.filesDir),
    private val source: UpdateSource = defaultUpdateSource(),
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val _state = MutableStateFlow<UpdateUiState>(UpdateUiState.Idle)
    val state: StateFlow<UpdateUiState> = _state.asStateFlow()

    /** 一过性反馈（已是最新 / 检查失败）——Snackbar 渲染。 */
    val notices = MutableSharedFlow<UpdateNotice>(extraBufferCapacity = 4)

    private val workManager = WorkManager.getInstance(context)

    /** 当前更新线的请求 id（只观察它，避免被 REPLACE 顶替的旧请求发出 CANCELLED 误清待办）。 */
    private val currentWorkId = MutableStateFlow(prefs.pendingUpdate()?.workUuid())

    private var suppressedReadyVersion: String? = null
    private var lastSignal: WorkSignal = WorkSignal.None

    /** 后台下载时压制进度弹窗；终态（失败/待安装）到达时解除压制以展示结果。 */
    val dialogSuppressed = MutableStateFlow(false)

    init {
        receiptCheck()
        observeWorker()
    }

    /** 升级回执：版本号变化说明新 APK 已装上，清理上版本遗留产物与待办。 */
    private fun receiptCheck() {
        val seen = prefs.lastSeenVersion()
        if (seen == null) {
            prefs.markSeenVersion(versionName)
        } else if (seen != versionName) {
            prefs.markSeenVersion(versionName)
            prefs.clearPending()
            currentWorkId.value = null
            UpdateDownloadWorker.cancel(context)
            discardUpdateArtifacts(context.cacheDir)
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    private fun observeWorker() {
        scope.launch {
            currentWorkId
                .flatMapLatest { id -> if (id == null) flowOf(null) else workManager.getWorkInfoByIdFlow(id) }
                .collect { info ->
                    val pending = prefs.pendingUpdate() ?: return@collect
                    val signal = lineSignalOf(info, pending) ?: return@collect
                    lastSignal = signal
                    if (signal == WorkSignal.Cancelled) {
                        prefs.clearPending()
                        if (_state.value !is UpdateUiState.Idle) {
                            _state.value = UpdateUiState.Idle
                        }
                        return@collect
                    }
                    if (signal == WorkSignal.Succeeded &&
                        suppressedReadyVersion == pending.version
                    ) {
                        return@collect
                    }
                    val reduced = reduceWorkSignal(
                        signal = signal,
                        received = info?.progress?.getLong(UpdateDownloadWorker.PROGRESS_RECEIVED, 0L) ?: 0L,
                        total = info?.progress?.getLong(UpdateDownloadWorker.PROGRESS_TOTAL, -1L) ?: -1L,
                        verifying = info?.progress?.getBoolean(UpdateDownloadWorker.PROGRESS_VERIFYING, false) ?: false,
                        failureKind = info?.outputData?.getString(UpdateDownloadWorker.KEY_FAILURE_KIND)
                            ?.let { runCatching { UpdateFailureKind.valueOf(it) }.getOrNull() },
                        pending = pending,
                    ) ?: return@collect
                    // 安装交互进行中不许被 worker 信号覆盖。
                    if (_state.value is UpdateUiState.Installing) return@collect
                    _state.value = reduced
                    if (reduced is UpdateUiState.Failed || reduced is UpdateUiState.ReadyToInstall) {
                        dialogSuppressed.value = false
                    }
                }
        }
    }

    // ── 触发节点 1+2：冷启动 / ON_RESUME，共用 6h 节流门 ──

    fun onColdStart() = autoCheck()

    fun onResume() {
        reconcileInstallOnResume()
        autoCheck()
    }

    private var awaitingInstallPermission = false
    private var installJob: Job? = null

    /** 安装系统会话 id；写入 APK 阶段尚未建好时为 null，视作仍存活。 */
    @Volatile private var installSessionId: Int? = null

    private fun installSessionAlive(): Boolean =
        installSessionId?.let { UpdateInstaller.sessionAlive(context, it) } ?: true

    private fun abandonInstallSession() {
        installSessionId?.let { UpdateInstaller.abandonSession(context, it) }
        installSessionId = null
    }

    private fun reconcileInstallOnResume() {
        val alive = installSessionAlive()
        val action = resumeInstallAction(_state.value, awaitingInstallPermission, UpdateInstaller.canInstall(context), alive)
        if (action == ResumeInstallAction.ContinueInstall || action == ResumeInstallAction.StayReady) {
            awaitingInstallPermission = false
        }
        if (_state.value is UpdateUiState.Installing && alive) {
            PLog.i(UPDATE_LOG_TAG, "#828: back in foreground, install session still alive; waiting")
        }
        when (action) {
            ResumeInstallAction.ContinueInstall -> onUserInstall()
            ResumeInstallAction.ReconcileInstalling -> {
                val job = installJob
                scope.launch {
                    delay(INSTALL_RECONCILE_GRACE_MS)
                    val s = _state.value
                    if (s is UpdateUiState.Installing && installJob === job && !installSessionAlive()) {
                        job?.cancel()
                        installSessionId = null
                        PLog.i(UPDATE_LOG_TAG, "#793: back in foreground, session gone, no install result; back to ready")
                        _state.value = UpdateUiState.ReadyToInstall(s.version)
                    }
                }
            }
            ResumeInstallAction.StayReady, ResumeInstallAction.None -> Unit
        }
    }

    /** 系统确认页被 Home 盖到后台时将其重新拉到前台。 */
    fun onReopenInstall() {
        if (!UpdateInstaller.reopenConfirm(context)) {
            PLog.i(UPDATE_LOG_TAG, "#828: no pending confirm page to reopen")
        }
    }

    /** 「正在安装」弹窗点击「以后再说」：用户显式放弃此次安装，回退待安装状态。 */
    fun onGiveUpInstall() {
        val s = _state.value as? UpdateUiState.Installing ?: return
        installJob?.cancel()
        abandonInstallSession()
        _state.value = UpdateUiState.ReadyToInstall(s.version)
    }

    private fun autoCheck() {
        scope.launch {
            runAutoCheck(
                prefs = prefs,
                now = now,
                isIdle = { _state.value is UpdateUiState.Idle },
                // 直接读库而不用 lastSignal：冷启动时 observeWorker 可能尚未收到第一帧。
                readWorkSignal = {
                    val id = prefs.pendingUpdate()?.workUuid()
                    if (id == null) WorkSignal.None else signalOf(workManager.getWorkInfoByIdFlow(id).first())
                },
                onOrphanCleared = { version ->
                    PLog.i(UPDATE_LOG_TAG, "orphan pending $version cleared: work record gone")
                },
                check = {
                    val outcome = checkUpdate(versionName, channelFromVersion(versionName), source)
                    if (outcome is UpdateCheckOutcome.Available &&
                        _state.value is UpdateUiState.Idle
                    ) {
                        dialogSuppressed.value = false
                        _state.value = UpdateUiState.Available(outcome.info, manual = false)
                    }
                },
            )
        }
    }

    /** 有活跃或被压制的更新线时重新打开弹窗，否则触发手动检查。 */
    fun onCheckRowClick() {
        val s = _state.value
        if (dialogSuppressed.value &&
            (s is UpdateUiState.Downloading || s is UpdateUiState.Verifying)
        ) {
            dialogSuppressed.value = false
            return
        }
        val pending = prefs.pendingUpdate()
        if (pending != null && lastSignal == WorkSignal.Succeeded) {
            suppressedReadyVersion = null
            dialogSuppressed.value = false
            _state.value = UpdateUiState.ReadyToInstall(pending.version)
            return
        }
        checkNow()
    }

    fun checkNow() {
        if (_state.value is UpdateUiState.Checking) return
        scope.launch {
            _state.value = UpdateUiState.Checking
            when (val outcome = checkUpdate(versionName, channelFromVersion(versionName), source)) {
                is UpdateCheckOutcome.Available -> {
                    prefs.markChecked(now())
                    dialogSuppressed.value = false
                    _state.value = UpdateUiState.Available(outcome.info, manual = true)
                }
                UpdateCheckOutcome.UpToDate -> {
                    prefs.markChecked(now())
                    _state.value = UpdateUiState.Idle
                    notices.tryEmit(UpdateNotice(R.string.update_up_to_date))
                }
                UpdateCheckOutcome.Failed -> {
                    prefs.markChecked(now())
                    _state.value = UpdateUiState.Idle
                    notices.tryEmit(UpdateNotice(R.string.update_check_failed))
                }
            }
        }
    }

    /** 确认下载：后台静默下载，下完或失败时由 [observeWorker] 解除压制弹窗。 */
    fun onUserConfirmDownload() {
        val s = _state.value as? UpdateUiState.Available ?: return
        startDownload(s.info)
        dialogSuppressed.value = true
        _state.value = UpdateUiState.Downloading(0L, -1L, s.info.version)
    }

    /** 先落盘待办再入队下载，若中间进程死亡可由孤儿清理兜底。 */
    private fun startDownload(info: UpdateInfo) {
        if (downloadAlreadyInFlight(prefs.pendingUpdate(), info, lastSignal)) return
        val request = UpdateDownloadWorker.request(info)
        prefs.markPending(
            PendingUpdate(
                version = info.version,
                notes = info.notes,
                url = info.url,
                sha256 = info.sha256,
                signature = info.signature,
                workId = request.id.toString(),
            )
        )
        lastSignal = WorkSignal.None
        currentWorkId.value = request.id
        UpdateDownloadWorker.enqueue(context, request)
    }

    /** 「稍后」：Available 关闭本次；ReadyToInstall 本次会话暂压制；Downloading/Verifying 收起弹窗继续后台下载。 */
    fun onUserLater() {
        when (val s = _state.value) {
            is UpdateUiState.Available -> _state.value = UpdateUiState.Idle
            is UpdateUiState.ReadyToInstall -> {
                suppressedReadyVersion = s.version
                _state.value = UpdateUiState.Idle
            }
            is UpdateUiState.Downloading, is UpdateUiState.Verifying ->
                dialogSuppressed.value = true
            else -> Unit
        }
    }

    /** 「重试」：安装失败直接退回待安装；下载类失败按落盘待办重新入队并保持后台下载。 */
    fun onUserRetry() {
        val s = _state.value as? UpdateUiState.Failed ?: return
        val pending = prefs.pendingUpdate() ?: run {
            _state.value = UpdateUiState.Idle
            return
        }
        if (s.kind == UpdateFailureKind.Install) {
            // 安装失败时已验包仍在缓存，直接退回待安装。
            _state.value = UpdateUiState.ReadyToInstall(pending.version)
            return
        }
        startDownload(
            UpdateInfo(
                version = pending.version,
                notes = pending.notes,
                url = pending.url,
                sha256 = pending.sha256,
                signature = pending.signature,
            ),
        )
        dialogSuppressed.value = true
        _state.value = UpdateUiState.Downloading(0L, -1L, pending.version)
    }

    /** 失败弹窗点击「关闭」：放弃当前更新线并清理待办与残包。 */
    fun onUserDismissFailed() {
        dialogSuppressed.value = false
        prefs.clearPending()
        currentWorkId.value = null
        UpdateDownloadWorker.cancel(context)
        discardUpdateArtifacts(context.cacheDir)
        _state.value = UpdateUiState.Idle
    }

    /** 「立即安装」：检查未知来源授权后将已校验 APK 交给系统安装器等待回执。 */
    fun onUserInstall() {
        val s = _state.value as? UpdateUiState.ReadyToInstall ?: return
        val apk = prefs.pendingUpdate()?.artifacts(context.cacheDir)?.apk ?: run {
            _state.value = UpdateUiState.Failed(UpdateFailureKind.Install, s.version)
            return
        }
        if (!UpdateInstaller.canInstall(context)) {
            awaitingInstallPermission = true
            context.startActivity(UpdateInstaller.installPermissionIntent(context))
            return
        }
        installJob?.cancel()
        abandonInstallSession()
        installJob = scope.launch {
            _state.value = UpdateUiState.Installing(s.version)
            val outcome = UpdateInstaller.install(context, apk, onSession = { installSessionId = it })
            installSessionId = null
            when (outcome) {
                UpdateInstaller.Outcome.Success -> {
                    prefs.clearPending()
                    currentWorkId.value = null
                    discardUpdateArtifacts(context.cacheDir)
                    _state.value = UpdateUiState.Idle
                }
                UpdateInstaller.Outcome.AbortedByUser ->
                    _state.value = UpdateUiState.ReadyToInstall(s.version)
                is UpdateInstaller.Outcome.Failed, is UpdateInstaller.Outcome.Error ->
                    _state.value = UpdateUiState.Failed(UpdateFailureKind.Install, s.version)
            }
        }
    }
}

/** 仅识别待办绑定的 workId，忽略被 REPLACE 顶替的旧请求发出的 CANCELLED。 */
internal fun lineSignalOf(info: WorkInfo?, pending: PendingUpdate): WorkSignal? =
    if (info != null && info.id != pending.workUuid()) null else signalOf(info)

internal fun signalOf(info: WorkInfo?): WorkSignal = when (info?.state) {
    null -> WorkSignal.None
    WorkInfo.State.ENQUEUED, WorkInfo.State.BLOCKED -> WorkSignal.Enqueued
    WorkInfo.State.RUNNING -> WorkSignal.Running
    WorkInfo.State.SUCCEEDED -> WorkSignal.Succeeded
    WorkInfo.State.FAILED -> WorkSignal.Failed
    WorkInfo.State.CANCELLED -> WorkSignal.Cancelled
}
