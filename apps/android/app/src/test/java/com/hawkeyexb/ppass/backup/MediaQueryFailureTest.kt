// MediaStore 查询失败时须降级隐藏三元组（返回 null），不得在启动路径向上抛异常导致崩溃。
package com.hawkeyexb.ppass.backup

import java.io.File
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MediaQueryFailureTest {
    @get:Rule
    val tmp = TemporaryFolder()

    @Test
    fun mediaQueryFailureYieldsNullTripletInsteadOfCrash() {
        val store = ConfirmedStore(File(tmp.root, "backup-state/remote"))
        // refreshTriplet's production implementation; a throwing query
        // must be swallowed into null (UI hides the triplet), never
        // propagate to the caller (which would crash the app).
        val triplet = computeTripletSafe(null, store)
        assertNull(
            "media query failure must hide the triplet (null), never throw",
            triplet,
        )
    }
}
