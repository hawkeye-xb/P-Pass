// 断开清单行为测试与持久化登记门禁（真实目录文件检查 + .class 字节码扫描所有持有 File/SharedPreferences/SQLite 的类）。
package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.backup.flow.FlowControlStore
import com.hawkeyexb.ppass.transport.FakeIdentityKeyWrapper
import com.hawkeyexb.ppass.transport.IdentityStore
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PairingStore
import com.hawkeyexb.ppass.update.UpdatePrefs
import java.io.DataInputStream
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DisconnectStateManifestTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val nodeId = "a".repeat(64)
    private lateinit var dataDir: File
    private lateinit var filesDir: File
    private lateinit var cacheDir: File

    @Before
    fun layout() {
        dataDir = tmp.newFolder("data")
        filesDir = File(dataDir, "files").apply { mkdirs() }
        cacheDir = File(dataDir, "cache").apply { mkdirs() }
    }

    private class RecordingRuntime : DisconnectRuntime {
        var flowStopped = false
        var mediaWatchCancelled = false
        var previewsCleared = false
        val cancelled = mutableListOf<String>()
        override fun stopFlowRuntime() {
            flowStopped = true
        }
        override fun cancelUniqueWork(name: String) {
            cancelled += name
        }
        override fun cancelMediaWatch() {
            mediaWatchCancelled = true
        }
        override fun clearPreviewCache() {
            previewsCleared = true
        }
    }

    /**
     * 每一行清单各写一份。`when` 穷举：清单新增一行而这里不补写法，编译不过。
     * files/ 下的全部用生产 store 写；shared_prefs / databases / 原生仓库在 JVM 上
     * 跑不起来（本仓没有 Robolectric），按它们在设备上的真实文件名落一个文件。
     */
    private fun seed(state: DisconnectState) {
        val legacyDir = File(filesDir, "backup-state/$nodeId")
        when (state) {
            DisconnectState.PAIRING -> PairingStore(filesDir).save(
                Pairing(daemonNodeId = nodeId, daemonAddrToken = "t", storageDeviceName = "Home"),
            )
            DisconnectState.AUTO_BACKUP_PREFS -> AutoBackupPrefs(filesDir).apply {
                setRequested(true)
                setEnabled(true)
            }
            DisconnectState.IDENTITY -> IdentityStore(filesDir, FakeIdentityKeyWrapper()).secretKey()
            DisconnectState.IDENTITY_RETIRED_PLAINTEXT -> fake("files/identity.key")
            DisconnectState.ONBOARDED_DESKTOPS -> OnboardedDesktopsStore(filesDir).markOnboarded(nodeId)
            // FolderRegistry 是 files/ JSON，用真实 store 写入。
            DisconnectState.FOLDER_REGISTRY ->
                com.hawkeyexb.ppass.backup.folder.FolderRegistry(java.io.File(filesDir, "folder-registry.json"))
                    .addFolder("content://tree/primary%3ADCIM", "DCIM")
            DisconnectState.BACKUP_SCOPE -> fake("shared_prefs/backup_scope-$nodeId.xml")
            DisconnectState.BACKUP_SCOPE_LEGACY -> fake("shared_prefs/backup_scope.xml")
            DisconnectState.ALBUM_ACCESS_PROMPT -> fake("shared_prefs/album_access_prompt.xml")
            DisconnectState.APP_LANGUAGE -> fake("shared_prefs/ppass_language.xml")
            DisconnectState.BACKUP_SETTINGS -> BackupSettings(filesDir).save(wifiOnly = false)
            DisconnectState.ORDER_DB -> {
                fake("databases/backup-orders.db")
                fake("databases/backup-orders.db-wal")
            }
            DisconnectState.AUTO_BACKUP_RULE -> AutoBackupRulePrefs(filesDir).set(true)
            DisconnectState.PICKED_DB -> fake("databases/picked-uploads.db")
            DisconnectState.OFFLINE_INDEX_DB -> fake("databases/offline-index.db")
            DisconnectState.NATIVE_BLOB_STORE -> fake("files/iroh-blobs-provider/blobs.db")
            DisconnectState.FLOW_MIGRATION_MARKER -> com.hawkeyexb.ppass.backup.flow.migrateLegacyFlowState(filesDir)
            DisconnectState.ONBOARDING_NOTIFICATION_ASK -> fake("files/onboarding_notification_ask.json")
            DisconnectState.BACKGROUND_BACKUP_OFFER -> BackgroundBackupOfferStore(filesDir).dismiss()
            DisconnectState.PAIRING_REMOVED_NOTICE -> PairingRemovedNoticeStore(filesDir).record("e1")
            DisconnectState.WORK_MANAGER_DB -> fake("databases/androidx.work.workdb")
            DisconnectState.FLOW_CONTROL -> FlowControlStore(filesDir).setPaused(true)
            DisconnectState.NOTIFY_ON_FAILURE_PREFS -> NotifyOnFailurePrefs(filesDir).setEnabled(false)
            DisconnectState.UPDATE_PREFS -> UpdatePrefs(filesDir).markChecked(now = 1L)
            DisconnectState.BACKUP_HEALTH -> BackupHealthPrefs(filesDir).recordInterrupted(now = 1L)
            DisconnectState.SENTINEL -> SentinelStore(filesDir).recordReachable(now = 1L)
            DisconnectState.DEFINITIVE_NOTICES ->
                DefinitiveNoticeStore(filesDir).save(DefinitiveNoticeState(notifiedLostPairingId = "e1"))
            DisconnectState.LEGACY_BACKUP_STATE -> {
                ConfirmedStore(legacyDir).recordRun(confirmed = setOf("h1"), lastSuccessAt = 1L)
                ReuploadQueue(legacyDir).add(setOf("k1"))
                PausePrefs(legacyDir).setPausedAt(1L)
                RunStartPrefs(legacyDir).setStartedAt(1L)
                ReuploadNoticePrefs(legacyDir).record(setOf("h1"), now = 1L)
            }
            DisconnectState.LEGACY_WATERMARK -> WatermarkStore(filesDir).save(42L)
            DisconnectState.LEGACY_HASH_CACHE -> HashCache(File(filesDir, "hash-cache.json")).apply {
                put("k", "h")
                flush()
            }
            DisconnectState.LEGACY_BACKUP_ATTEMPT -> BackupAttemptStore(filesDir).recordFailure()
            DisconnectState.LEGACY_WHITELIST_NUDGE -> WhitelistNudgeStore(filesDir).recordFailure(now = 1L)
            DisconnectState.LEGACY_FLOW_LEDGER -> fake("files/flow-state/$nodeId/discovery-ledger.json")
            DisconnectState.LEGACY_TRANSFER_PROTECTION -> fake("files/flow-transfer-protection.json")
            DisconnectState.ORIGINAL_VIDEO_CACHE -> {
                fake("cache/video-0123456789abcdef.mp4")
                fake("cache/video-0123456789abcdef.mp4.part")
                fake("cache/video-fedcba9876543210.mp4")
            }
            DisconnectState.THUMB_256_BUCKET_CACHE -> fake("cache/cache-thumb-256/a_256.jpg")
            DisconnectState.PREVIEW_1440_BUCKET_CACHE -> fake("cache/cache-preview-1440/a_1440.jpg")
            DisconnectState.VIDEO_SEGMENT_BUCKET_CACHE -> fake("cache/cache-video-segments/video-a.mp4")
            DisconnectState.ORIGINALS_BUCKET_CACHE -> fake("cache/cache-originals/${"a".repeat(64)}.jpg")
            DisconnectState.SAVED_TO_GALLERY -> SavedToGalleryStore(filesDir).put(
                hash = "a".repeat(64),
                mediaStoreUri = "content://media/external/images/media/99",
                bytes = 1234L,
            )
            DisconnectState.CLEANUP_TRASH_JOURNAL ->
                com.hawkeyexb.ppass.backup.cleanup.FileCleanupTrashJournalStore(filesDir).write(
                    com.hawkeyexb.ppass.backup.cleanup.TrashJournalEntry(
                        phase = com.hawkeyexb.ppass.backup.cleanup.TrashJournalPhase.SUBMITTED_UNKNOWN,
                        batchAttemptId = "attempt-1",
                        regKey = "ppass_trash_attempt-1",
                        pairingId = "pair-1",
                        items = emptyList(),
                        updatedAtMs = 1L,
                    ),
                )
            DisconnectState.SHARE_CACHE -> fake("cache/share/video-0123456789abcdef.mp4")
            DisconnectState.UPDATE_ARTIFACTS -> fake("cache/update/k1/app.apk")
            DisconnectState.FLOW_RUNTIME,
            DisconnectState.AUTO_BACKUP_WORKS,
            DisconnectState.OTHER_WORKS,
            DisconnectState.ENGINE_WAKE_WORKS,
            DisconnectState.MEDIA_WATCH_JOB,
            DisconnectState.PREVIEW_MEMORY_CACHE,
            -> Unit // 不落盘
        }
    }

    private fun fake(rel: String) {
        File(dataDir, rel).apply { parentFile.mkdirs() }.writeText("x")
    }

    /** 某一行清单在盘上的全部文件 → 内容。 */
    private fun snapshot(state: DisconnectState): Map<String, String> {
        val root = File(dataDir, state.location.dirName ?: return emptyMap())
        return root.walkTopDown().filter { it.isFile }
            .map { it.relativeTo(root).invariantSeparatorsPath to it }
            .filter { (rel, _) -> state.matches(rel) }
            .associate { (rel, f) -> rel to f.readText() }
    }

    private fun seedAll() {
        // 迁移标记要先落：它的一次性迁移会删掉旧 flow-state，放在后面会把刚写的旧账本也删了。
        seed(DisconnectState.FLOW_MIGRATION_MARKER)
        DisconnectState.entries.filter { it != DisconnectState.FLOW_MIGRATION_MARKER }.forEach(::seed)
    }

    // ── 1. 行为：写入各状态 → 断开 → 逐行断言 ─────────────────────
    @Test
    fun disconnect_does_exactly_what_the_manifest_says_for_every_state() {
        seedAll()
        val before = DisconnectState.entries.associateWith(::snapshot)
        for (state in DisconnectState.entries.filter { it.location != StateLocation.RUNTIME }) {
            assertTrue("$state 没写出任何文件——这一行的写法或路径模式是错的", before.getValue(state).isNotEmpty())
        }

        val runtime = RecordingRuntime()
        applyDisconnectManifest(filesDir, cacheDir, runtime)

        for (state in DisconnectState.entries) {
            val after = snapshot(state)
            when (state.disposition) {
                DisconnectDisposition.KEEP, DisconnectDisposition.RETIRED ->
                    assertEquals("$state 是 ${state.disposition}：断开后必须原样还在", before.getValue(state), after)
                DisconnectDisposition.CLEAR ->
                    assertTrue("$state 是 CLEAR：断开后必须没有了，实际还剩 ${after.keys}", after.isEmpty())
                DisconnectDisposition.RESET ->
                    assertTrue("$state 是 RESET：文件留着、内容改写", after.isNotEmpty())
                DisconnectDisposition.STOP -> Unit // 下面按运行时记账断言
            }
        }

        // RESET 的逐项语义。
        if (DisconnectState.AUTO_BACKUP_PREFS.disposition == DisconnectDisposition.RESET) {
            assertFalse("MOB-93：断开停生产者", AutoBackupPrefs(filesDir).enabled())
            assertTrue("MOB-93：断开留意图", AutoBackupPrefs(filesDir).requested())
        }

        // STOP / 运行时 KEEP。
        fun stopped(s: DisconnectState) = s.disposition == DisconnectDisposition.STOP
        assertEquals(stopped(DisconnectState.FLOW_RUNTIME), runtime.flowStopped)
        assertEquals(stopped(DisconnectState.MEDIA_WATCH_JOB), runtime.mediaWatchCancelled)
        assertEquals(stopped(DisconnectState.PREVIEW_MEMORY_CACHE), runtime.previewsCleared)
        assertEquals(
            "取消的 unique work 必须正好是清单里 STOP 的那几行",
            DisconnectState.entries.filter(::stopped).flatMap { it.workNames }.toSet(),
            runtime.cancelled.toSet(),
        )

        assertEquals("断开之后也不许留下清单之外的东西", emptyList<String>(), unregisteredStatePaths(dataDir))
    }

    // 原图缓存 / 分享目录断开后清空；与配对无关的 cache/update 保留；全部后台任务都在取消名单里。
    @Test
    fun disconnect_empties_the_original_caches_and_cancels_every_background_work() {
        seedAll()
        assertTrue(File(cacheDir, "video-0123456789abcdef.mp4.part").isFile)
        val runtime = RecordingRuntime()
        applyDisconnectManifest(filesDir, cacheDir, runtime)

        assertEquals(
            "cache/ 里只剩与配对无关的更新产物",
            listOf("update"),
            cacheDir.list().orEmpty().sorted(),
        )
        assertTrue("内存缩略图缓存必须清空", runtime.previewsCleared)
        assertEquals(
            "九条后台任务一条不少（原 4 条 + 约束唤醒 / 相册变更 / 探测梯 / 额度复位 / 续传哨兵）",
            setOf(
                "ppass-auto-backup", "ppass-catchup-backup", "ppass-process-catchup", "ppass-manual-backup",
                "ppass-constraint-wake", "ppass-media-watch-backup",
                "ppass-unreachable-probe-ladder", "ppass-fgs-budget-reset-wake", "ppass-resume-sentinel",
            ),
            runtime.cancelled.toSet(),
        )
    }

    // 反证：给 BackupWorker.kt / MediaWatchJob.kt 新增一个 *_WORK_NAME 常量却不登记进清单 → 红。
    @Test
    fun every_backup_work_name_constant_is_cancelled_by_the_manifest() {
        val pattern = Regex("const val \\w+_WORK_NAME\\s*=\\s*\"([^\"]+)\"")
        val declared = listOf("backup/BackupWorker.kt", "backup/MediaWatchJob.kt")
            .map { File("src/main/java/com/hawkeyexb/ppass/$it").readText() }
            .flatMap { src -> pattern.findAll(src).map { it.groupValues[1] }.toList() }
            .toSet()
        assertTrue("没扫到足够的任务名——门禁空转", declared.size >= 9)
        val cancelled = DisconnectState.entries
            .filter { it.disposition == DisconnectDisposition.STOP }
            .flatMap { it.workNames }
            .toSet()
        assertEquals("这些后台任务名没有登记进断开清单（会在断开后空转）", emptySet<String>(), declared - cancelled)
    }

    @Test
    fun the_behaviour_that_other_cards_decided_is_unchanged() {
        // 断开后账本、相册选择、Wi-Fi/充电设置保留；配对记录、租约、生产者清停。
        // 「连过这台」记录须保留（身份红线）。
        val keep = listOf(
            DisconnectState.IDENTITY, DisconnectState.ONBOARDED_DESKTOPS, DisconnectState.BACKUP_SCOPE,
            DisconnectState.BACKUP_SETTINGS, DisconnectState.ORDER_DB, DisconnectState.NATIVE_BLOB_STORE,
        )
        keep.forEach { assertEquals(it.name, DisconnectDisposition.KEEP, it.disposition) }
        assertEquals(DisconnectDisposition.CLEAR, DisconnectState.PAIRING.disposition)
        assertEquals("#1106：退役明文断开也删", DisconnectDisposition.CLEAR, DisconnectState.IDENTITY_RETIRED_PLAINTEXT.disposition)
        assertEquals(DisconnectDisposition.RESET, DisconnectState.AUTO_BACKUP_PREFS.disposition)
        listOf(DisconnectState.FLOW_RUNTIME, DisconnectState.AUTO_BACKUP_WORKS, DisconnectState.MEDIA_WATCH_JOB)
            .forEach { assertEquals(it.name, DisconnectDisposition.STOP, it.disposition) }
        assertEquals(
            listOf(BACKUP_WORK_NAME, CATCHUP_WORK_NAME, PROCESS_CATCHUP_WORK_NAME, MANUAL_BACKUP_WORK_NAME),
            DisconnectState.AUTO_BACKUP_WORKS.workNames,
        )
        // 断开时统一取消引擎登记的相关唤醒。
        listOf(DisconnectState.OTHER_WORKS, DisconnectState.ENGINE_WAKE_WORKS)
            .forEach { assertEquals(it.name, DisconnectDisposition.STOP, it.disposition) }
        listOf(DisconnectState.ORIGINAL_VIDEO_CACHE, DisconnectState.SHARE_CACHE)
            .forEach { assertEquals(it.name, DisconnectDisposition.CLEAR, it.disposition) }
        assertEquals(DisconnectDisposition.STOP, DisconnectState.PREVIEW_MEMORY_CACHE.disposition)
        assertEquals("配对凭据最先作废（原 clearLocalPairing 的次序）", DisconnectState.PAIRING, DisconnectState.entries.first())
    }

    @Test
    fun manifest_rows_are_well_formed() {
        for (s in DisconnectState.entries) {
            assertTrue("$s 缺依据", s.basis.isNotBlank())
            if (s.disposition == DisconnectDisposition.RESET) {
                assertEquals("$s：${s.disposition} 只能落在 files/", StateLocation.FILES, s.location)
            }
            if (s.disposition == DisconnectDisposition.CLEAR) {
                assertTrue("$s：CLEAR 只能落在 files/ 或 cache/", s.location in setOf(StateLocation.FILES, StateLocation.CACHE))
            }
            if (s.location == StateLocation.RUNTIME) {
                assertTrue("$s：运行时生产者只能 STOP / KEEP", s.disposition in setOf(DisconnectDisposition.STOP, DisconnectDisposition.KEEP))
            } else {
                assertTrue("$s：STOP 只用于运行时生产者", s.disposition != DisconnectDisposition.STOP)
            }
        }
    }

    // ── 2. 门禁（文件层）──────────────────────────────────────────
    @Test
    fun every_file_the_stores_write_is_registered() {
        seedAll()
        assertEquals(emptyList<String>(), unregisteredStatePaths(dataDir))
    }

    @Test
    fun an_unregistered_file_is_caught() {
        seedAll()
        fake("files/brand_new_store.json")
        fake("shared_prefs/brand_new_prefs.xml")
        File(filesDir, "empty-dir").mkdirs()
        fake("cache/brand_new_cache.bin")
        assertEquals(
            listOf("files/brand_new_store.json", "files/empty-dir", "shared_prefs/brand_new_prefs.xml", "cache/brand_new_cache.bin"),
            unregisteredStatePaths(dataDir),
        )
    }

    // ── 3. 门禁（编译产物）────────────────────────────────────────

    /** 构造参数带 File、但不是持久状态的类。新增一行要写明理由。 */
    private val notPersistentState = mapOf(
        "com.hawkeyexb.ppass.ui.VideoPhase" to "播放器状态（cacheDir 里的临时视频文件），不是持久状态",
        "com.hawkeyexb.ppass.ui.VideoSource" to
            "#1963 视频来源值对象（本机 content:// URI 或已登记为 ORIGINAL_VIDEO_CACHE 的临时缓存文件），不是持久状态",
        "com.hawkeyexb.ppass.ui.VideoPlayback" to
            "视频页的取回状态机，只读写 cacheDir/video-<hash>.mp4，该缓存已登记为 ORIGINAL_VIDEO_CACHE",
        "com.hawkeyexb.ppass.update.UpdateArtifacts" to
            "#719 更新下载产物（cacheDir/update/<身份>/），系统可随时清，不是持久状态；生命周期由更新线自己管",
        "com.hawkeyexb.ppass.backup.folder.FileFolderTree" to
            "#1762：JVM 测试用的树访问实现——构造参数里的 File 是被枚举的临时目录（源目录，不是 App 状态）；持久化全部在 FolderRegistry",
        "com.hawkeyexb.ppass.ui.PreparedBatchShare" to
            "#2310 批量分享单次临时目录句柄（cacheDir/share/batch-share-*，已在 SHARE_CACHE 登记），分享结束/失败/取消即删，不是持久状态",
    )

    private data class ClassInfo(val name: String, val superName: String?, val initDescriptors: List<String>, val utf8: Set<String>)

    private val stateApis = setOf(
        "getSharedPreferences", "deleteSharedPreferences", "openOrCreateDatabase", "getDatabasePath",
        "deleteDatabase", "getNoBackupFilesDir", "getDataDir", "openFileOutput",
    )

    @Test
    fun every_class_that_can_hold_app_state_is_registered() {
        val classes = compiledAppClasses()
        assertTrue("没扫到编译产物（${classes.size} 个类）——门禁空转", classes.size > 100)

        val suspects = classes.filter { c ->
            !isGenerated(c.name) && (
                c.initDescriptors.any { "Ljava/io/File;" in it } ||
                    c.utf8.any { it in stateApis } ||
                    c.superName == "android/database/sqlite/SQLiteOpenHelper"
                )
        }.map { outermost(it.name) }.toSortedSet()

        // 探测本身不许空转：已知的三种持久化形态（files/ JSON、SharedPreferences、SQLite）都得被认出来。
        for (known in listOf(
            "com.hawkeyexb.ppass.transport.PairingStore",
            "com.hawkeyexb.ppass.backup.BackupScopeStore",
            "com.hawkeyexb.ppass.backup.order.SqliteOrderStore",
        )) {
            assertTrue("探测没认出 $known——门禁空转", known in suspects)
        }

        val owners = DisconnectState.entries.flatMap { it.owners }.toSet()
        val unregistered = suspects - owners - notPersistentState.keys
        assertEquals(
            "这些类能读写持久状态，却没有登记进 DisconnectState（或写明理由放进白名单）",
            emptySet<String>(),
            unregistered,
        )

        val known = classes.map { outermost(it.name) }.toSet()
        assertEquals("清单 owner 指向了不存在的类（改名 / 删类后没同步）", emptySet<String>(), owners - known)
        assertEquals("白名单里有已经不存在的类", emptySet<String>(), notPersistentState.keys - known)
    }

    /** Kotlin 生成的 lambda / 协程状态机 / 匿名对象：名字里某一段是纯数字或带 lambda。 */
    private fun isGenerated(binaryName: String): Boolean =
        binaryName.split('$').drop(1).any { seg -> seg.isEmpty() || seg.all(Char::isDigit) || "lambda" in seg }

    private fun outermost(binaryName: String): String = binaryName.substringBefore('$').replace('/', '.')

    /** app 自己的编译产物（单测 classpath 上是目录或 classes.jar，两种都认）。 */
    private fun compiledAppClasses(): List<ClassInfo> {
        val root = File(DisconnectState::class.java.protectionDomain.codeSource.location.toURI())
        val prefix = "com/hawkeyexb/ppass/"
        return if (root.isDirectory) {
            File(root, prefix).walkTopDown()
                .filter { it.isFile && it.name.endsWith(".class") }
                .map { f -> f.inputStream().use { parseClass(it, f.path) } }
                .toList()
        } else {
            java.util.zip.ZipFile(root).use { zip ->
                zip.entries().asSequence()
                    .filter { it.name.startsWith(prefix) && it.name.endsWith(".class") }
                    .map { e -> zip.getInputStream(e).use { parseClass(it, e.name) } }
                    .toList()
            }
        }
    }

    /** 最小 class 文件解析：常量池里的 Utf8、this/super、全部 `<init>` 的描述符。 */
    private fun parseClass(stream: java.io.InputStream, file: String): ClassInfo = DataInputStream(stream.buffered()).let { input ->
        check(input.readInt() == 0xCAFEBABE.toInt()) { "not a class file: $file" }
        input.readUnsignedShort()
        input.readUnsignedShort()
        val count = input.readUnsignedShort()
        val utf8 = arrayOfNulls<String>(count)
        val classRef = IntArray(count)
        var i = 1
        while (i < count) {
            when (val tag = input.readUnsignedByte()) {
                1 -> utf8[i] = input.readUTF()
                7 -> classRef[i] = input.readUnsignedShort()
                8, 16, 19, 20 -> input.readUnsignedShort()
                3, 4, 9, 10, 11, 12, 17, 18 -> input.readInt()
                5, 6 -> {
                    input.readLong()
                    i++
                }
                15 -> {
                    input.readUnsignedByte()
                    input.readUnsignedShort()
                }
                else -> error("unknown constant tag $tag in $file")
            }
            i++
        }
        input.readUnsignedShort()
        val thisName = utf8[classRef[input.readUnsignedShort()]]!!
        val superIndex = input.readUnsignedShort()
        val superName = if (superIndex == 0) null else utf8[classRef[superIndex]]
        repeat(input.readUnsignedShort()) { input.readUnsignedShort() }
        fun members(): List<Pair<String, String>> = List(input.readUnsignedShort()) {
            input.readUnsignedShort()
            val name = utf8[input.readUnsignedShort()]!!
            val desc = utf8[input.readUnsignedShort()]!!
            repeat(input.readUnsignedShort()) {
                input.readUnsignedShort()
                input.skipNBytes(input.readInt().toLong())
            }
            name to desc
        }
        members()
        val inits = members().filter { it.first == "<init>" }.map { it.second }
        ClassInfo(thisName, superName, inits, utf8.filterNotNull().toSet())
    }

    @Test
    fun runDisconnectCleanupStepsStopsOriginalServicesFirstAndIsolatesManifestFailure() {
        val log = mutableListOf<String>()
        var capturedError: Throwable? = null
        try {
            runDisconnectCleanupSteps(
                stopOriginalServices = { log += "original_services" },
                applyManifest = {
                    log += "manifest_start"
                    throw IllegalStateException("AUTO_BACKUP_PREFS write failed")
                },
                discardPickedUploads = { log += "picked_uploads" },
                clearOfflineIndex = { log += "offline_index" },
                onStepFailure = { step, _ -> log += "failed:$step" },
            )
        } catch (t: Throwable) {
            capturedError = t
        }
        assertTrue(capturedError is IllegalStateException)
        assertEquals(
            listOf(
                "original_services",
                "manifest_start",
                "failed:disconnect_manifest",
                "picked_uploads",
                "offline_index",
            ),
            log,
        )
    }
}
