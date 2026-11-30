// 被拒即清理后的一次性前端说明标记。
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.io.atomicReplace
import java.io.File

/**
 * 后台触发被拒即清理后落盘的一次性前端提示标记（存 `filesDir` 顶层并在断开清单 KEEP，以活过当次清理；
 * 重配成功或用户点击确认即清除）。
 */
class PairingRemovedNoticeStore(private val dir: File) {
    private val file = File(dir, FILE_NAME)

    /** 记下：配对 [pairingId] 已被被拒即清理删掉，待说明。 */
    fun record(pairingId: String) {
        dir.mkdirs()
        val tmp = File(dir, "$FILE_NAME.tmp")
        tmp.writeText(pairingId)
        check(atomicReplace(tmp, file)) { "cannot persist $FILE_NAME" }
    }

    /** 有没有待说明的移除。 */
    fun pending(): Boolean = file.exists()

    /** 用户看过了（或已经重新配对），不再说明。 */
    fun clear() {
        file.delete()
    }

    companion object {
        const val FILE_NAME = "pairing_removed_notice"
    }
}
