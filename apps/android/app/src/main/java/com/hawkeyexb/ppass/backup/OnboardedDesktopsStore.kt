package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
private data class OnboardedDesktopsData(
    val nodeIds: Set<String> = emptySet(),
    /** 升级后一次性补记是否已完成（旧文件缺此字段视为未完成）。 */
    val initialized: Boolean = false,
)

/**
 * 记录走完过 onboarding 的桌面（按 daemonNodeId）：存于 `filesDir` 顶层、只增不减（断开配对不清），
 * 文件损坏视为空集以便重走 onboarding。
 */
class OnboardedDesktopsStore(private val dir: File) {
    private val file = File(dir, "onboarded_desktops.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun wasOnboarded(daemonNodeId: String): Boolean =
        daemonNodeId.isNotBlank() && daemonNodeId in load().nodeIds

    /** 当前手机是否完成过任意一次 onboarding（用于识别已有用户）。 */
    fun anyOnboarded(): Boolean = load().nodeIds.isNotEmpty()

    fun markOnboarded(daemonNodeId: String) {
        if (daemonNodeId.isBlank()) return
        val current = load()
        if (daemonNodeId in current.nodeIds) return
        write(current.copy(nodeIds = current.nodeIds + daemonNodeId))
    }

    /** 升级后首次启动对当时已配对且范围非空的桌面补记一次，避免后续误将认领老范围的新桌面记为已引导。 */
    fun initIfAbsent(daemonNodeId: String?, scopeNonEmpty: () -> Boolean): Boolean {
        val current = read() ?: return false
        if (current.initialized) return false
        val backfill = !daemonNodeId.isNullOrBlank() && daemonNodeId !in current.nodeIds && scopeNonEmpty()
        val ids = if (backfill) current.nodeIds + daemonNodeId!! else current.nodeIds
        write(current.copy(nodeIds = ids))
        return backfill
    }

    private fun write(data: OnboardedDesktopsData) {
        dir.mkdirs()
        val tmp = File(dir, "onboarded_desktops.json.tmp")
        tmp.writeText(json.encodeToString(OnboardedDesktopsData.serializer(), data.copy(initialized = true)))
        check(atomicReplace(tmp, file)) { "cannot persist onboarded_desktops.json" }
    }

    private fun load(): OnboardedDesktopsData = read() ?: OnboardedDesktopsData()

    /** null 表示文件存在但读取失败。 */
    private fun read(): OnboardedDesktopsData? =
        if (file.isFile) {
            runCatching { json.decodeFromString(OnboardedDesktopsData.serializer(), file.readText()) }.getOrNull()
        } else {
            OnboardedDesktopsData()
        }
}

/** 判别是否已知桌面；[scopeNonEmpty] 惰性求值，防止未引导过的新桌面触发一次性范围认领。 */
fun isKnownDesktop(
    store: OnboardedDesktopsStore,
    daemonNodeId: String,
    scopeNonEmpty: () -> Boolean,
): Boolean = store.wasOnboarded(daemonNodeId) && scopeNonEmpty()
