// 意图层的暂停标志、持久化等待原因、FGS 受阻原因与系统额度事实存储（单 JSON 文件，唯一临时文件名原子替换防并发踩踏）。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
internal data class FlowControlState(
    val paused: Boolean = false,
    /** [WaitReason] 的 name；空 = 没在等。 */
    val waitReason: String = "",
    /** [FgsBlockReason] 的 name；空 = 没有受阻。 */
    val fgsBlocked: String = "",
    val fgsBlockedAtMs: Long = 0L,
    val missingSourceAckAtMs: Long = 0L,
    /** 最近一次 startForeground 成功时刻（开机序号 + elapsedRealtime），-1 表示未知。 */
    val fgsGrantBoot: Int = -1,
    val fgsGrantElapsedMs: Long = -1L,
    /** 系统明确报告额度耗尽的时刻；-1 表示无（或之后已成功/回过前台）。 */
    val budgetRefusalBoot: Int = -1,
    val budgetRefusalElapsedMs: Long = -1L,
    /** 本次故障的退避探测是否已调度（恢复成功时清零）。 */
    val retryLadderSpent: Boolean = false,
    /** 连续开启却未处理完任何一张的轮次计数。 */
    val resumeStrikes: Int = 0,
    /** 只有权威失败后才生成；完成、主动丢弃或更换配对后清理。 */
    val attempts: Map<Long, FlowAttempt> = emptyMap(),
)

private fun instantOf(boot: Int, elapsedMs: Long): BootInstant? =
    if (boot < 0 || elapsedMs < 0) null else BootInstant(boot, elapsedMs)

class FlowControlStore(private val dir: File, private val clock: () -> Long = System::currentTimeMillis) : FlowControl {
    private val file = File(dir, FILE_NAME)
    private val json = Json { ignoreUnknownKeys = true }

    @Volatile
    private var cached: FlowControlState? = null

    private fun load(): FlowControlState =
        cached ?: synchronized(this) {
            cached ?: (
                if (file.isFile) {
                    runCatching { json.decodeFromString(FlowControlState.serializer(), file.readText()) }.getOrDefault(FlowControlState())
                } else {
                    FlowControlState()
                }
                ).also { cached = it }
        }

    @Synchronized
    private fun update(transform: (FlowControlState) -> FlowControlState) {
        val next = transform(load())
        cached = next
        // 写盘失败不能变成崩溃（这条路径多半本来就在处理别的失败）；内存里的事实照样生效。
        runCatching {
            dir.mkdirs()
            val tmp = File.createTempFile("$FILE_NAME.", ".tmp", dir)
            try {
                tmp.writeText(json.encodeToString(FlowControlState.serializer(), next))
                check(atomicReplace(tmp, file)) { "rename failed" }
            } finally {
                tmp.delete()
            }
        }
    }

    internal fun attempts(): Map<Long, FlowAttempt> = load().attempts

    internal fun saveAttempts(attempts: Map<Long, FlowAttempt>) = update { it.copy(attempts = attempts) }

    override fun paused(): Boolean = load().paused

    override fun setPaused(paused: Boolean) = update { it.copy(paused = paused) }

    override fun waitReason(): WaitReason? = WaitReason.entries.firstOrNull { it.name == load().waitReason }

    override fun setWaitReason(reason: WaitReason?) {
        val name = reason?.name.orEmpty()
        if (load().waitReason != name) update { it.copy(waitReason = name) }
    }

    override fun fgsBlock(): FgsBlockReason? = FgsBlockReason.entries.firstOrNull { it.name == load().fgsBlocked }

    override fun recordFgsBlock(reason: FgsBlockReason) = update {
        // 已有受阻原因时不覆盖，防止明确原因（如额度耗尽）被笼统拒绝冲掉。
        if (it.fgsBlocked.isNotEmpty()) it else it.copy(fgsBlocked = reason.name, fgsBlockedAtMs = clock())
    }

    override fun clearFgsBlock() {
        if (load().fgsBlocked.isNotEmpty()) update { it.copy(fgsBlocked = "", fgsBlockedAtMs = 0L) }
    }

    override fun fgsBudgetFacts(): FgsBudgetFacts = load().let {
        FgsBudgetFacts(
            lastGrantAt = instantOf(it.fgsGrantBoot, it.fgsGrantElapsedMs),
            exhaustedRefusalAt = instantOf(it.budgetRefusalBoot, it.budgetRefusalElapsedMs),
        )
    }

    override fun recordFgsGrant(at: BootInstant?) = update {
        it.copy(
            fgsGrantBoot = at?.bootCount ?: -1,
            fgsGrantElapsedMs = at?.elapsedMs ?: -1L,
            budgetRefusalBoot = -1,
            budgetRefusalElapsedMs = -1L,
        )
    }

    override fun recordBudgetRefusal(at: BootInstant?) = update {
        it.copy(budgetRefusalBoot = at?.bootCount ?: -1, budgetRefusalElapsedMs = at?.elapsedMs ?: -1L)
    }

    override fun clearBudgetRefusal(): Boolean {
        if (load().budgetRefusalElapsedMs < 0) return false
        update { it.copy(budgetRefusalBoot = -1, budgetRefusalElapsedMs = -1L) }
        return true
    }

    override fun retryLadderSpent(): Boolean = load().retryLadderSpent

    override fun setRetryLadderSpent(spent: Boolean) {
        if (load().retryLadderSpent != spent) update { it.copy(retryLadderSpent = spent) }
    }

    override fun resumeStrikes(): Int = load().resumeStrikes

    override fun setResumeStrikes(strikes: Int) {
        if (load().resumeStrikes != strikes) update { it.copy(resumeStrikes = strikes) }
    }

    override fun missingSourceAckAt(): Long = load().missingSourceAckAtMs

    override fun setMissingSourceAckAt(atMs: Long) = update { it.copy(missingSourceAckAtMs = atMs) }

    companion object {
        const val FILE_NAME = "flow-control.json"
    }
}
