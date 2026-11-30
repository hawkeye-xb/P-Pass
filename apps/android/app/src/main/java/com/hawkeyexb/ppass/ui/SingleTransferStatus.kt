package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.backup.picked.PickedBatchSummary

/**
 * 单次传输英雄区状态纯函数（开放任务按「正在传 x/y」展示；全部结算且有失败仅报失败张数；全送达或未选返 null）。
 * 进程被杀未传完的手选项留在 open 态供续传，不判失败。
 */
object SingleTransferStatus {

    /** 英雄区的单次传输那一句。 */
    sealed interface Line {
        /** 进行中：[done] 含正在传的那一张。 */
        data class Progress(val done: Int, val total: Int) : Line

        /** 结算有失败：只报失败张数。 */
        data class Result(val failed: Int) : Line
    }

    fun heroLine(batch: PickedBatchSummary?): Line? = when {
        batch == null || batch.total <= 0 -> null
        batch.open > 0 -> Line.Progress(done = batch.settled + 1, total = batch.total)
        batch.failed > 0 -> Line.Result(failed = batch.failed)
        else -> null
    }
}
