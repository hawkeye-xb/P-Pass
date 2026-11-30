// 本机相册权限申请发射记录（SharedPreferences，断开清单 KEEP）：
// 用于区分 shouldShowRequestPermissionRationale=false 是「从未申请」还是「被永久拒绝」。
package com.hawkeyexb.ppass.backup

import android.content.Context
import com.hawkeyexb.ppass.log.PLog

class AlbumAccessPromptPrefs(context: Context) {
    private val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * 是否发射过至少一次权限申请；未存值时按现状推导初值（已授权或 rationale=true 为 true，否则为 false）。
     */
    fun requestedOnce(photoGranted: Boolean, rationale: Boolean?): Boolean {
        if (prefs.contains(KEY_REQUESTED)) return prefs.getBoolean(KEY_REQUESTED, false)
        return initialAlbumRequestedOnce(photoGranted, rationale)
    }

    /** 发射相册权限申请成功后记一笔；写不进去只记日志——下次冷启动回到初值口径，行为不坏。 */
    fun markRequested() {
        val wrote = prefs.edit().putBoolean(KEY_REQUESTED, true).commit()
        if (!wrote) PLog.w("PPassScope", "album access: cannot persist requested-once record")
    }

    companion object {
        private const val PREFS = "album_access_prompt"
        private const val KEY_REQUESTED = "requested_once"

        /** 发射记录缺失时的纯函数初值推导（[rationale] 为 null 时视同 false）。 */
        internal fun initialAlbumRequestedOnce(photoGranted: Boolean, rationale: Boolean?): Boolean =
            photoGranted || rationale == true
    }
}
