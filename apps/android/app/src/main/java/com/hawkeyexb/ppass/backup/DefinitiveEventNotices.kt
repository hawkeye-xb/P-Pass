// 确定事件系统通知：只发「配对失效 / 相册权限降级 / 后台备份被停」三类需用户处理的事件；
// 状态落盘去重，通知开关与系统通知权限仅控制实际发送，后台从不申请 POST_NOTIFICATIONS。
package com.hawkeyexb.ppass.backup

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.content.ContextCompat
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.backup.flow.flowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.folder.SafFolderTree
import com.hawkeyexb.ppass.battery.isIgnoringBatteryOptimizations
import com.hawkeyexb.ppass.io.atomicReplace
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.PairingStore
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 三类确定事件，每类固定一个通知 id（后发替换先发）。 */
enum class DefinitiveEvent { PAIRING_LOST, MEDIA_ACCESS_REVOKED, BACKGROUND_STOPPED }

/** 单条待发送的确定事件通知及文案所需事实。 */
sealed class DefinitiveNotice(val event: DefinitiveEvent) {
    data object PairingLost : DefinitiveNotice(DefinitiveEvent.PAIRING_LOST)

    /** [now] 为降级后的档位（PARTIAL 或 NONE）。 */
    data class MediaAccessRevoked(val now: MediaAccess) : DefinitiveNotice(DefinitiveEvent.MEDIA_ACCESS_REVOKED)

    /** [batteryOnly] 为 true 表示仅电池优化被打开（无其他调度中断）；两者并存时按中断表述。 */
    data class BackgroundStopped(val batteryOnly: Boolean) : DefinitiveNotice(DefinitiveEvent.BACKGROUND_STOPPED)
}

/** 运行时采集的确定事件输入事实（纯函数 [decideDefinitiveNotices] 只读它）。 */
data class DefinitiveFacts(
    /** 当前配对 id；null 表示未配对。 */
    val pairingId: String?,
    /** 当前配对是否被桌面明确拒绝过（`flowDeliveryPairingLoss.isLost(pairingId)`）。 */
    val pairingLost: Boolean,
    val mediaAccess: MediaAccess,
    /** 用户是否要求后台备份（意图状态，非此刻调度状态）。 */
    val backgroundRequested: Boolean,
    /** 未被用户确认的调度中断时刻 `detectedAt`；null 表示无未确认中断。 */
    val interruptionDetectedAt: Long?,
    val batteryWhitelisted: Boolean,
    /** 「自动备份」规则是否开启（关闭时相册权限降级属于常态，不发通知）。 */
    val autoBackupRuleOn: Boolean = true,
    /** 本次是否仍有可用备份来源（仅在相册权限非完整时用于判定是否需要降级通知）。 */
    val hasUsableSource: Boolean,
)

@Serializable
data class DefinitiveNoticeState(
    /** 已为其发送过「配对失效」通知的配对 id。 */
    val notifiedLostPairingId: String? = null,
    /** 上次观测到的相册权限档位（[MediaAccess.name]）；null 表示从未记录。 */
    val lastMediaAccess: String? = null,
    /** 已为其发送过「系统停止了后台备份」的中断时刻 `detectedAt`。 */
    val notifiedInterruptionAt: Long? = null,
    /** 上次观测到的电池优化豁免状态；null 表示从未记录。 */
    val lastBatteryWhitelisted: Boolean? = null,
)

data class DefinitiveDecision(
    val next: DefinitiveNoticeState,
    val post: List<DefinitiveNotice>,
    /** 已恢复的事件：须撤回仍挂着的旧通知。 */
    val cancel: Set<DefinitiveEvent>,
)

private fun rankOf(access: MediaAccess): Int = when (access) {
    MediaAccess.FULL -> 2
    MediaAccess.PARTIAL -> 1
    MediaAccess.NONE -> 0
}

/** 纯判定：结合上次状态与本次事实，输出新状态、待发通知与待撤通知。 */
fun decideDefinitiveNotices(prev: DefinitiveNoticeState, facts: DefinitiveFacts): DefinitiveDecision {
    val post = mutableListOf<DefinitiveNotice>()
    val cancel = mutableSetOf<DefinitiveEvent>()
    val paired = facts.pairingId != null

    // 配对失效以 pairingId 去重；被拒清理删配对后仍保留已发记录，直到重新配出新 pairingId 才复位撤销。
    var notifiedLostPairingId = prev.notifiedLostPairingId
    if (notifiedLostPairingId != null && facts.pairingId != null && notifiedLostPairingId != facts.pairingId) {
        notifiedLostPairingId = null
        cancel += DefinitiveEvent.PAIRING_LOST
    }
    if (paired && facts.pairingLost && notifiedLostPairingId != facts.pairingId) {
        post += DefinitiveNotice.PairingLost
        notifiedLostPairingId = facts.pairingId
        cancel -= DefinitiveEvent.PAIRING_LOST
    }

    val lastAccess = prev.lastMediaAccess?.let { name -> MediaAccess.entries.firstOrNull { it.name == name } }
    if (lastAccess != null && rankOf(facts.mediaAccess) < rankOf(lastAccess) && paired && facts.autoBackupRuleOn && !facts.hasUsableSource) {
        post += DefinitiveNotice.MediaAccessRevoked(facts.mediaAccess)
    }
    if (lastAccess != null && lastAccess != MediaAccess.FULL && facts.mediaAccess == MediaAccess.FULL) {
        cancel += DefinitiveEvent.MEDIA_ACCESS_REVOKED
    }

    val interruptionAt = facts.interruptionDetectedAt?.takeIf { facts.backgroundRequested }
    val newInterruption = interruptionAt != null && interruptionAt != prev.notifiedInterruptionAt
    val batteryReenabled = prev.lastBatteryWhitelisted == true && !facts.batteryWhitelisted && facts.backgroundRequested
    if (paired && (newInterruption || batteryReenabled)) {
        post += DefinitiveNotice.BackgroundStopped(batteryOnly = interruptionAt == null)
    }
    val wasStopped = prev.notifiedInterruptionAt != null || prev.lastBatteryWhitelisted == false
    val isStopped = interruptionAt != null || (!facts.batteryWhitelisted && facts.backgroundRequested)
    if (wasStopped && !isStopped) cancel += DefinitiveEvent.BACKGROUND_STOPPED

    return DefinitiveDecision(
        next = DefinitiveNoticeState(
            notifiedLostPairingId = notifiedLostPairingId,
            lastMediaAccess = facts.mediaAccess.name,
            notifiedInterruptionAt = interruptionAt,
            lastBatteryWhitelisted = facts.batteryWhitelisted,
        ),
        post = post,
        cancel = cancel,
    )
}

/** 确定事件去重状态落盘存储（tmp+rename 原子替换）。 */
class DefinitiveNoticeStore(private val dir: File) {
    private val file = File(dir, "definitive_notices.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): DefinitiveNoticeState =
        if (file.isFile) {
            runCatching { json.decodeFromString(DefinitiveNoticeState.serializer(), file.readText()) }
                .getOrDefault(DefinitiveNoticeState())
        } else {
            DefinitiveNoticeState()
        }

    fun save(state: DefinitiveNoticeState) {
        dir.mkdirs()
        val tmp = File(dir, "definitive_notices.json.tmp")
        tmp.writeText(json.encodeToString(DefinitiveNoticeState.serializer(), state))
        check(atomicReplace(tmp, file)) { "cannot persist definitive_notices.json" }
    }
}

/** 系统通知发送边界（Android 侧走系统实现，JVM 单测注入 fake）。 */
interface DefinitiveEventNotifier {
    /** 「需要处理时通知我」开关开启且系统允许本 App 发通知。 */
    fun enabled(): Boolean
    fun post(notice: DefinitiveNotice)
    fun cancel(event: DefinitiveEvent)
}

/** 先落盘状态推进再尽力发送系统通知，确保开关关闭时状态不积压补发。 */
class DefinitiveEventMonitor(
    private val store: DefinitiveNoticeStore,
    private val notifier: DefinitiveEventNotifier,
) {
    fun evaluate(facts: DefinitiveFacts) = synchronized(LOCK) {
        val decision = decideDefinitiveNotices(store.load(), facts)
        store.save(decision.next)
        decision.cancel.forEach { runCatching { notifier.cancel(it) } }
        if (decision.post.isNotEmpty() && runCatching { notifier.enabled() }.getOrDefault(false)) {
            decision.post.forEach { runCatching { notifier.post(it) } }
        }
        decision
    }

    private companion object {
        /** 启动线程、Worker、前台与配对失效订阅可能并发评估，进程内串行化保证状态单调。 */
        val LOCK = Any()
    }
}

/** 相册权限三档生产查询点（API 33+ 查 `READ_MEDIA_IMAGES`，低版本查 `READ_EXTERNAL_STORAGE`）。 */
fun currentMediaAccess(context: Context): MediaAccess = mediaAccessOf(
    imagesGranted = ContextCompat.checkSelfPermission(
        context,
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE,
    ) == PackageManager.PERMISSION_GRANTED,
    visualSelectedGranted = ContextCompat.checkSelfPermission(
        context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
    ) == PackageManager.PERMISSION_GRANTED,
    sdkInt = Build.VERSION.SDK_INT,
)

/** 采集本次运行的确定事件事实（含阻塞文件读取与 binder 调用，须在非主线程调用）。 */
internal fun definitiveFactsOf(context: Context): DefinitiveFacts {
    val dir = context.filesDir
    val pairing = PairingStore(dir).load()
    val pid = pairing?.pairingId
    val health = BackupHealthPrefs(dir).load()
    val mediaAccess = currentMediaAccess(context)
    val autoRuleOn = autoBackupRulePrefs(context).enabled()
    val hasUsableSource = if (pairing != null && autoRuleOn && mediaAccess != MediaAccess.FULL) {
        val store = BackupScopeStore(context, pairing.daemonNodeId)
        // 轻查根目录确认当前 SAF 授权仍有效，不递归枚举素材。
        val readableFolders = FolderAccess.registry(context).allRecords().filter { folder ->
            runCatching { SafFolderTree(context, Uri.parse(folder.treeUri)).checkReadable() }.isSuccess
        }.mapTo(HashSet()) { it.bucketId }
        SourceAvailability.usableSource(
            selected = store.selectedBucketIds(),
            known = store.knownBucketIds().orEmpty(),
            existingFolders = readableFolders,
            existingAlbums = null,
            photoAccess = mediaAccess,
        )
    } else {
        false
    }
    return DefinitiveFacts(
        pairingId = pid,
        pairingLost = pid != null && flowDeliveryPairingLoss.isLost(PairingId(pid)),
        mediaAccess = mediaAccess,
        backgroundRequested = AutoBackupPrefs(dir).requested(),
        interruptionDetectedAt = health.detectedAt.takeIf { health.interruptedUnacknowledged },
        batteryWhitelisted = isIgnoringBatteryOptimizations(context),
        autoBackupRuleOn = autoRuleOn,
        hasUsableSource = hasUsableSource,
    )
}

/** 进程启动、Worker 唤醒、回前台及配对失效时幂等评估确定事件，吞掉发送异常。 */
fun evaluateDefinitiveEvents(context: Context) {
    val app = context.applicationContext
    runCatching {
        DefinitiveEventMonitor(
            DefinitiveNoticeStore(app.filesDir),
            SystemDefinitiveEventNotifier(app, NotifyOnFailurePrefs(app.filesDir)),
        ).evaluate(definitiveFactsOf(app))
    }.onFailure { PLog.w("PPassNotice", "definitive event evaluation failed", it) }
}
