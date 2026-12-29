// Flow 状态单写者：所有变更均在单线程 CoroutineDispatcher 上顺序执行，并由 [WriterGuardedOrderStore] 拦截越线程写入。
package com.hawkeyexb.ppass.backup.flow

import com.hawkeyexb.ppass.backup.order.AuditRecord
import com.hawkeyexb.ppass.backup.order.GenerationAdvance
import com.hawkeyexb.ppass.backup.order.LocationVerdict
import com.hawkeyexb.ppass.backup.order.OrderError
import com.hawkeyexb.ppass.backup.order.NewOrder
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.backup.order.OrderStore
import com.hawkeyexb.ppass.backup.order.SkipResult
import com.hawkeyexb.ppass.backup.order.SkipTarget
import com.hawkeyexb.ppass.backup.order.VolumeState
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher

class FlowWriter private constructor(
    private val executor: java.util.concurrent.ExecutorService,
    val thread: Thread,
) {
    val dispatcher: CoroutineDispatcher = executor.asCoroutineDispatcher()

    fun shutdown() = executor.shutdownNow()

    companion object {
        fun start(name: String): FlowWriter {
            val threadRef = AtomicReference<Thread>()
            val executor = Executors.newSingleThreadExecutor { runnable ->
                Thread(runnable, name).also { threadRef.set(it) }
            }
            // 强制把线程创建出来：写入门禁要拿它的引用。
            executor.submit { }.get()
            return FlowWriter(executor, requireNotNull(threadRef.get()) { "single writer thread was not created" })
        }
    }
}

/** 写入线程归属门禁。 */
fun interface WriteGuard {
    fun assertAllowed()
}

/** 生产用：只有 [owner] 这一个线程可以写。 */
class SingleThreadWrites(private val owner: Thread) : WriteGuard {
    override fun assertAllowed() {
        val current = Thread.currentThread()
        check(current === owner) { "order store written off the single-writer thread: ${current.name} (owner=${owner.name})" }
    }
}

/** 读直通，写先过门禁。 */
class WriterGuardedOrderStore(private val delegate: OrderStore, private val guard: WriteGuard) : OrderStore by delegate {
    private inline fun <T> write(block: () -> T): T {
        guard.assertAllowed()
        return block()
    }

    override fun insert(order: NewOrder, advance: GenerationAdvance?, scanTo: Long?, audit: AuditRecord?): Order =
        write { delegate.insert(order, advance, scanTo, audit) }
    override fun transition(
        id: Long,
        expected: Set<OrderState>,
        to: OrderState,
        countAttempt: Boolean,
        contentHash: String?,
        advance: GenerationAdvance?,
        scanTo: Long?,
        audit: AuditRecord?,
        error: OrderError?,
        receipt: Boolean,
    ): Boolean = write { delegate.transition(id, expected, to, countAttempt, contentHash, advance, scanTo, audit, error, receipt) }
    override fun setSourceMissing(id: Long, missing: Boolean, audit: AuditRecord?): Boolean =
        write { delegate.setSourceMissing(id, missing, audit) }
    override fun resolveLocationRedaction(id: Long, verdict: LocationVerdict) = write { delegate.resolveLocationRedaction(id, verdict) }
    override fun cancelRemaining(targets: List<SkipTarget>, audit: AuditRecord?): SkipResult =
        write { delegate.cancelRemaining(targets, audit) }
    override fun restoreSkipped(audit: AuditRecord?): Int = write { delegate.restoreSkipped(audit) }
    override fun markScanDirty() = write { delegate.markScanDirty() }
    override fun advanceScan(cursor: Long) = write { delegate.advanceScan(cursor) }
    override fun finishScan() = write { delegate.finishScan() }
    override fun retryFailed(audit: AuditRecord?): Int = write { delegate.retryFailed(audit) }
    override fun saveVolumeState(state: VolumeState) = write { delegate.saveVolumeState(state) }
    override fun advanceGeneration(advance: GenerationAdvance) = write { delegate.advanceGeneration(advance) }
    override fun appendAudit(audit: AuditRecord) = write { delegate.appendAudit(audit) }
    override fun appendAuditOnce(onceKey: String, audit: AuditRecord): Boolean = write { delegate.appendAuditOnce(onceKey, audit) }
    override fun acknowledgeAudit(eventIds: Set<String>) = write { delegate.acknowledgeAudit(eventIds) }
    override fun claimOwner(ownerKey: String, idFloor: Long): Boolean = write { delegate.claimOwner(ownerKey, idFloor) }
}
