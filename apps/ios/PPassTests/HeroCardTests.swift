import SwiftUI
@testable import PPass
@testable import PPassCore
import UIKit
import XCTest

/// 英雄卡与 Android `HomeScreen.kt` 双端对齐的纯值测试及真实视图几何回归测试。
@MainActor
final class HeroCardTests: XCTestCase {
    private final class StubHeroEngine: BackupEngine {
        var syncPairingId: String? = "pair1"
        var onRetry: ((SyncItem.ID) -> Void)?
        func syncItems() async throws -> [SyncItem] {
            guard let pair = syncPairingId else { return [] }
            let name = pair == "pair1" ? "A.mov" : "B.mov"
            let a = SyncItem.ID(orderId: 1, companionId: nil, pairingId: pair, version: "v1")
            let b = SyncItem.ID(orderId: 2, companionId: nil, pairingId: pair, version: "v1")
            return [SyncItem(id: a, mediaId: "id-1", fileName: name, sizeBytes: 1000, failed: true, lastError: .read),
                    SyncItem(id: b, mediaId: "id-2", fileName: name, sizeBytes: nil, failed: false, lastError: nil)]
        }
        func retrySyncItem(_ id: SyncItem.ID) async throws -> Bool { onRetry?(id); return true }
        var stubFacts: FlowFacts
        var stubPicked: PickedBatchSummary?
        var stubBanner: ContinuedBackupBannerState
        init(facts: FlowFacts, picked: PickedBatchSummary? = nil, banner: ContinuedBackupBannerState = .hidden) {
            self.stubFacts = facts
            self.stubPicked = picked
            self.stubBanner = banner
        }
        func facts() -> FlowFacts { stubFacts }
        func observe(_ onChange: @escaping () -> Void) {}
        func pauseOrResume() async {}
        func wake() async {}
        func continuedBackupBanner() -> ContinuedBackupBannerState { stubBanner }
        func autoRule() -> Bool { true }
        func setAutoRule(_ on: Bool) throws {}
        func sendAllowedPhotos() async -> Int { 0 }
        func pickedSummary() -> PickedBatchSummary? { stubPicked }
        func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int { items.count }
        func retryFailed() async throws {}
        func remainingSnapshot() async throws -> RemainingSnapshot { throw FakeBackendError.demoHasNoLedger }
        func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? { nil }
        func restoreSkipped() async throws {}
        func acknowledgeMissingSource() {}
        func notifyOnFailure() -> Bool { true }
        func setNotifyOnFailure(_ on: Bool) throws {}
        func notificationAuthorization() async -> NotificationAuthorization { .authorized }
        func requestNotificationAuthorization() async -> NotificationAuthorization { .authorized }
        @MainActor func openNotificationSettings() {}
        func onboardedCurrent() -> Bool { true }
        func finishOnboarding() throws {}
        func wifiOnly() -> Bool { true }
        func setWifiOnly(_ on: Bool) throws {}
        func autoBackup() -> Bool { true }
        func setAutoBackup(_ on: Bool) throws {}
        func backgroundCardDismissed() -> Bool { false }
        func dismissBackgroundCard() throws {}
        func pendingFullPhotoAccess() -> Bool { false }
        func setPendingFullPhotoAccess(_ pending: Bool) throws {}
        func backgroundRefresh() -> BackgroundRefreshAvailability { .available }
        func folderSourceCount() -> Int { 0 }
        func folderSources() async -> [FolderSourceInfo] { [] }
        func addFolderSource(at url: URL, displayName: String) async throws {}
        func reauthorizeFolderSource(id: String, at url: URL) async throws {}
        func removeFolderSource(id: String) throws {}
    }

    func test2508RedCardOpensDetailsAndSameCountPairChangeReplacesRows() throws {
        let fake = FakeBackend.make(.trouble)
        let engine = StubHeroEngine(facts: FlowFacts(view: EngineSnapshot(), failed: 1, unfinished: 2))
        let app = AppModel(backend: Backend(isDemo: true, timeline: fake.timeline, live: fake.live,
            media: fake.media, pairing: fake.pairing, engine: engine, entitlement: fake.entitlement))
        L.apply(.zh)
        defer { L.reset() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let probe = SyncRenderProbe()
        let host = UIHostingController(rootView: SettingsScreen().environmentObject(app).environment(\.syncRenderProbe, probe))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        func waitUntil(_ message: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                window.layoutIfNeeded()
                host.view.layoutIfNeeded()
                if condition() { return }
                RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(1.0 / 60)))
            } while Date() < deadline
            XCTFail("\(message)，实际渲染：\(probe.texts.values)")
            throw CocoaError(.coderValueNotFound)
        }
        func find(_ text: String) throws {
            try waitUntil("缺少 \(text)") { probe.texts.values.contains { $0.contains(text) } }
        }
        func tap(_ action: String) throws {
            try waitUntil("缺少可用动作 \(action)") { probe.actions[action] != nil }
            try XCTUnwrap(probe.actions[action])()
        }
        let idle = engine.stubFacts
        var v = EngineSnapshot(state: .running, pending: 1)
        v.fetchingFileName = "A.mov"
        for (sent, total, title) in [(0, 0, "准备导入 · A.mov"), (1, 2, "发送中 · A.mov"), (2, 2, "电脑保存中 · A.mov")] {
            if total > 0 {
                v = EngineSnapshot(state: .running, pending: 1, currentFileName: "A.mov", currentOrderId: 1,
                                   currentBytesSent: Int64(sent), currentTotalBytes: Int64(total))
            }
            engine.stubFacts.view = v
            app.refresh()
            try find(title)
            if total > 0 { try find("\(sent) / 2 B") }
        }
        engine.stubFacts = idle
        app.refresh()
        try find("1 项备份失败")
        try find("未完成与失败")
        let collection = try XCTUnwrap(firstCollectionView(in: host.view))
        let title = try XCTUnwrap(probe.texts.first { $0.value == "未完成与失败" }?.key)
        try waitUntil("未找到明细入口布局") { probe.frames[title] != nil }
        let frame = try XCTUnwrap(probe.frames[title])
        let center = collection.convert(CGPoint(x: frame.midX, y: frame.midY), from: host.view)
        let path = try XCTUnwrap(collection.indexPathForItem(at: center))
        collection.selectItem(at: path, animated: false, scrollPosition: [])
        collection.delegate?.collectionView?(collection, didSelectItemAt: path)
        try find("A.mov")
        try find(L.byteCount(1000))
        try find("无法读取文件")
        try find("大小未知")
        try find("等待发送")
        try find("释放空间前仍需检查电脑上的文件。")
        XCTAssertFalse(probe.texts.values.contains { $0.contains("flow.failed") })
        let accepted = expectation(description: "按唯一订单重试")
        engine.onRetry = { id in
            XCTAssertEqual(id.orderId, 1)
            XCTAssertEqual(id.pairingId, "pair1")
            accepted.fulfill()
        }
        try find("重试")
        try tap("retry-1")
        wait(for: [accepted], timeout: 3)
        engine.syncPairingId = "pair2"
        app.refresh()
        try find("B.mov")
        try waitUntil("切换后仍有旧素材") { !probe.texts.values.contains { $0.contains("A.mov") } }
    }

    private func firstCollectionView(in root: UIView) -> UICollectionView? {
        if let cv = root as? UICollectionView { return cv }
        for sub in root.subviews {
            if let found = firstCollectionView(in: sub) { return found }
        }
        return nil
    }

    private func measureHeroLayout(
        app: AppModel,
        sizeCategory: ContentSizeCategory,
        probe: SyncRenderProbe? = nil
    ) throws -> (cellHeight: CGFloat, frames: [String: CGRect]) {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        var measured: [String: CGRect] = [:]
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name("PPassHeroLayoutMeasured"),
            object: nil,
            queue: .main
        ) { note in
            if let raw = note.userInfo?["frames"] as? [String: NSValue] {
                for (k, v) in raw {
                    measured[k] = v.cgRectValue
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let view = AnyView(
            List {
                HeroCard()
                    .environmentObject(app)
            }
            .ppList()
            .ppCardSpacing()
            .environment(\.sizeCategory, sizeCategory)
            .environment(\.syncRenderProbe, probe)
        )
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        let cv = try XCTUnwrap(firstCollectionView(in: host.view), "HeroCard 必须渲染在 List(UICollectionView) 内")
        cv.layoutIfNeeded()
        let cell = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)), "HeroCard cell 未实例化")
        return (cell.frame.height, measured)
    }

    private func makeHeroApp(
        state: GlobalState,
        pending: Int,
        currentFile: String? = nil,
        bytesSent: Int64 = 0,
        totalBytes: Int64 = 0,
        doneThisRound: Int = 11,
        picked: PickedBatchSummary? = nil,
        banner: ContinuedBackupBannerState = .hidden
    ) -> AppModel {
        let fake = FakeBackend.make(.allSafe)
        let facts = FlowFacts(
            view: EngineSnapshot(
                state: state,
                pending: pending,
                doneThisRound: doneThisRound,
                currentFileName: currentFile,
                currentOrderId: currentFile == nil ? nil : 1,
                currentBytesSent: bytesSent,
                currentTotalBytes: totalBytes
            ),
            confirmed: 100,
            inScopeTotal: 100,
            lastSuccessAt: Int64(Date().timeIntervalSince1970 * 1000) - 42 * 60_000
        )
        let engine = StubHeroEngine(facts: facts, picked: picked, banner: banner)
        let backend = Backend(isDemo: true, timeline: fake.timeline, live: fake.live, media: fake.media, pairing: fake.pairing, engine: engine)
        return AppModel(backend: backend)
    }
    /// 反证：`showsFromTodayEmpty` 去掉 `since` 或 0/0 任一条件，对应断言红。
    func testShowsFromTodayEmptyOnlyForZeroTripletWithAStartDate() {
        let zero = BackupTriplet(n: 0, m: 0, lastSuccessAt: 0, confirmedRaw: 0)
        let nonZero = BackupTriplet(n: 1, m: 1, lastSuccessAt: 0, confirmedRaw: 1)
        let since = BackupSince.since(ms: 1_700_000_000_000)

        XCTAssertTrue(HeroCard.showsFromTodayEmpty(render: .triplet, triplet: zero, since: since), "0/0 + 从今天起")
        XCTAssertFalse(HeroCard.showsFromTodayEmpty(render: .triplet, triplet: zero, since: .all), "0/0 + 全部")
        XCTAssertFalse(HeroCard.showsFromTodayEmpty(render: .triplet, triplet: zero, since: nil), "0/0 + 没存时间档")
        XCTAssertFalse(HeroCard.showsFromTodayEmpty(render: .triplet, triplet: nonZero, since: since), "1/1 + 从今天起")
        XCTAssertFalse(HeroCard.showsFromTodayEmpty(render: .accessBlocked, triplet: zero, since: since), "非三元组")
    }

    /// 中英文词条都存在且不是 fallback key（L.s 缺 key 会断言失败 / 返回 key 本身）。
    func testFromTodayEmptyCopyExistsInBothLanguages() {
        for lang in ["en", "zh-Hans"] {
            guard let path = Bundle.main.path(forResource: lang, ofType: "lproj"),
                  let bundle = Bundle(path: path) else {
                XCTFail("缺 \(lang).lproj")
                continue
            }
            let missing = "\u{1}__missing__"
            let value = bundle.localizedString(forKey: "auto_backup_from_today_empty", value: missing, table: nil)
            XCTAssertNotEqual(value, missing, "\(lang) 缺 auto_backup_from_today_empty")
            XCTAssertNotEqual(value, "auto_backup_from_today_empty", "\(lang) 是 fallback key")
            XCTAssertFalse(value.isEmpty, "\(lang) 词条为空")
        }
    }

    /// 紧凑描边次级按钮的样式与 Android 英雄卡 OutlinedButton 对齐：
    /// 高 40、圆角 14、1pt 描边 @40%、act 字色、15pt 粗体。
    func testCompactActionButtonStyleMatchesAndroid() {
        let style = HeroActionButtonStyleConfig.standard
        XCTAssertEqual(style.height, 40)
        XCTAssertEqual(style.cornerRadius, 14)
        XCTAssertEqual(style.borderWidth, 1)
        XCTAssertEqual(style.borderOpacity, 0.4, accuracy: 0.0001)
        XCTAssertEqual(style.fontSize, 15)
        XCTAssertTrue(UIColor(style.contentColor).isEqual(UIColor(PPColor.act)), "文字颜色必须是 PPColor.act")

        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(UIColor(style.borderColor).getRed(&r, green: &g, blue: &b, alpha: &a))
        XCTAssertEqual(a, 0.4, accuracy: 0.01, "描边是 act 的 40%")
    }

    /// 按钮组件确实按样式绘制：标题、动作都可传入（编译期契约 + 运行期构造不崩）。
    func testCompactActionButtonConstructsWithTitleAndAction() {
        var tapped = false
        let button = HeroCompactActionButton(title: L.s("auto_backup_blocked_action")) { tapped = true }
        XCTAssertEqual(button.title, L.s("auto_backup_blocked_action"))
        button.action()
        XCTAssertTrue(tapped)
    }

    /// 英雄卡四档底色与分隔线颜色一一对应 tokens.json 语义色。
    func testHeroSurfaceToneColorsAndDividers() {
        XCTAssertEqual(HeroCard.surfaceBackground(.act), PPColor.actBg)
        XCTAssertEqual(HeroCard.dividerColor(.act), PPColor.act.opacity(0.18))
        XCTAssertEqual(HeroCard.surfaceBackground(.waiting), PPColor.waitingBg)
        XCTAssertEqual(HeroCard.dividerColor(.waiting), PPColor.waiting.opacity(0.18))
        XCTAssertEqual(HeroCard.surfaceBackground(.neutral), PPColor.linen)
        XCTAssertEqual(HeroCard.dividerColor(.neutral), PPColor.hairline)
        XCTAssertEqual(HeroCard.surfaceBackground(.safe), PPColor.safeBg)
        XCTAssertEqual(HeroCard.dividerColor(.safe), PPColor.safe.opacity(0.18))
    }

    /// 上半区 lastLine 只显示最近成功，即使 k > 0 也不再拼接待备份张数（避免与下半区 state_pending 重复）。
    func testLastLineDoesNotAppendPendingCountWhenKIsPositive() {
        let withPending = BackupTriplet(n: 10, m: 4, lastSuccessAt: 1_700_000_000_000, confirmedRaw: 4)
        let zeroPending = BackupTriplet(n: 10, m: 10, lastSuccessAt: 1_700_000_000_000, confirmedRaw: 10)
        XCTAssertEqual(HeroCard.lastLine(withPending), HeroCard.lastLine(zeroPending))
        XCTAssertFalse(HeroCard.lastLine(withPending).contains("·"))
    }

    private func assertFrameContained(_ childName: String, _ child: CGRect, in container: CGRect,
                                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(child.minX, container.minX - 0.5, "\(childName) minX(\(child.minX)) 超出进度行左边界(\(container.minX))", file: file, line: line)
        XCTAssertLessThanOrEqual(child.maxX, container.maxX + 0.5, "\(childName) maxX(\(child.maxX)) 超出进度行右边界(\(container.maxX))", file: file, line: line)
        XCTAssertGreaterThanOrEqual(child.minY, container.minY - 0.5, "\(childName) minY(\(child.minY)) 超出进度行上边界(\(container.minY))", file: file, line: line)
        XCTAssertLessThanOrEqual(child.maxY, container.maxY + 0.5, "\(childName) maxY(\(child.maxY)) 超出进度行下边界(\(container.maxY))", file: file, line: line)
    }

    /// 标准字号下空闲态（AllSafe / Pending）与忙碌态（Preparing / Sending）进度行及整卡高度一致，
    /// 1.5× 大字号下进度行自身自然撑高，且两行文字与进度条完整落在进度行区域内不裁剪。
    func testHeroProgressRowHeightIsStableAcrossIdleAndBusyStatesAndExpandsAt1_5x() throws {
        let safeApp = makeHeroApp(state: .idle, pending: 0)
        let pendingApp = makeHeroApp(state: .idle, pending: 20)
        let pausedApp = makeHeroApp(state: .paused, pending: 20)
        let preparingApp = makeHeroApp(state: .running, pending: 20, currentFile: nil)
        let sendingApp = makeHeroApp(
            state: .running,
            pending: 20,
            currentFile: "IMG_4821.HEIC",
            bytesSent: 12_300_000,
            totalBytes: 45_600_000
        )

        XCTAssertEqual(HomeProjection.statusLine(safeApp.uiState, pendingK: safeApp.triplet?.k ?? 0), .allSafe)
        XCTAssertEqual(HomeProjection.statusLine(pendingApp.uiState, pendingK: pendingApp.triplet?.k ?? 0), .pending(20))
        XCTAssertEqual(HomeProjection.statusLine(pausedApp.uiState, pendingK: pausedApp.triplet?.k ?? 0), .paused)
        XCTAssertEqual(preparingApp.uiState, .preparing)
        XCTAssertEqual(sendingApp.uiState, .sending(done: 12, total: 31, currentFile: "IMG_4821.HEIC"))

        let safe = try measureHeroLayout(app: safeApp, sizeCategory: .large)
        let pending = try measureHeroLayout(app: pendingApp, sizeCategory: .large)
        let paused = try measureHeroLayout(app: pausedApp, sizeCategory: .large)
        let preparing = try measureHeroLayout(app: preparingApp, sizeCategory: .large)
        let sending = try measureHeroLayout(app: sendingApp, sizeCategory: .large)

        XCTAssertEqual(safe.cellHeight, sending.cellHeight, accuracy: 1.0,
                       "AllSafe(\(safe.cellHeight)) 与 Sending(\(sending.cellHeight)) 英雄卡高度必须一致")
        XCTAssertEqual(pending.cellHeight, sending.cellHeight, accuracy: 1.0,
                       "Pending(\(pending.cellHeight)) 与 Sending(\(sending.cellHeight)) 英雄卡高度必须一致")
        XCTAssertEqual(paused.cellHeight, sending.cellHeight, accuracy: 1.0,
                       "Paused(\(paused.cellHeight)) 与 Sending(\(sending.cellHeight)) 英雄卡高度必须一致")
        XCTAssertEqual(preparing.cellHeight, sending.cellHeight, accuracy: 1.0,
                       "Preparing(\(preparing.cellHeight)) 与 Sending(\(sending.cellHeight)) 英雄卡高度必须一致")

        let safeRow = try XCTUnwrap(safe.frames["hero_progress_row"], "AllSafe 缺 hero_progress_row 测量框：\(safe.frames.keys)")
        let pendingRow = try XCTUnwrap(pending.frames["hero_progress_row"], "Pending 缺 hero_progress_row 测量框：\(pending.frames.keys)")
        let pausedRow = try XCTUnwrap(paused.frames["hero_progress_row"], "Paused 缺 hero_progress_row 测量框：\(paused.frames.keys)")
        let preparingRow = try XCTUnwrap(preparing.frames["hero_progress_row"], "Preparing 缺 hero_progress_row 测量框：\(preparing.frames.keys)")
        let sendingRow = try XCTUnwrap(sending.frames["hero_progress_row"], "Sending 缺 hero_progress_row 测量框：\(sending.frames.keys)")
        let line1_10x = try XCTUnwrap(sending.frames["hero_progress_line1"], "1.0× 缺 hero_progress_line1")
        let line2_10x = try XCTUnwrap(sending.frames["hero_progress_line2"], "1.0× 缺 hero_progress_line2")
        let bar_10x = try XCTUnwrap(sending.frames["hero_progress_bar"], "1.0× 缺 hero_progress_bar")
        let safeDivider = try XCTUnwrap(safe.frames["hero_divider"])
        let safeIdle = try XCTUnwrap(safe.frames["hero_progress_idle_line"])
        let safeCard = try XCTUnwrap(safe.frames["hero_card"])

        XCTAssertGreaterThanOrEqual(sendingRow.height, 49.5, "进度行最小高度须 >= 50pt（实际=\(sendingRow.height)）")
        XCTAssertLessThanOrEqual(sendingRow.height, 52.5, "进度行最小高度须收紧到 <= 52pt（实际=\(sendingRow.height)）")
        XCTAssertEqual(safeRow.height, sendingRow.height, accuracy: 1.0, "AllSafe 与 Sending 进度行自身高度必须一致")
        XCTAssertEqual(pendingRow.height, sendingRow.height, accuracy: 1.0, "Pending 与 Sending 进度行自身高度必须一致")
        XCTAssertEqual(pausedRow.height, sendingRow.height, accuracy: 1.0, "Paused 与 Sending 进度行自身高度必须一致")
        XCTAssertEqual(preparingRow.height, sendingRow.height, accuracy: 1.0, "Preparing 与 Sending 进度行自身高度必须一致")
        assertFrameContained("1.0× line1", line1_10x, in: sendingRow)
        assertFrameContained("1.0× line2", line2_10x, in: sendingRow)
        assertFrameContained("1.0× bar", bar_10x, in: sendingRow)

        let cellBottomInset = (safe.cellHeight - safeCard.height) / 2.0
        let safeTopGap = safeIdle.minY - safeDivider.maxY
        let safeBottomGap = (safeCard.maxY + cellBottomInset) - safeIdle.maxY
        XCTAssertLessThanOrEqual(safeCard.height, 154.0, "单行安全态卡片内容高度须收紧 <= 154pt（实际=\(safeCard.height)）")
        XCTAssertLessThanOrEqual(safeTopGap, 29.0, "单行安全态分隔线到文字留白须 <= 29pt（实际=\(safeTopGap)）")
        XCTAssertLessThanOrEqual(safeBottomGap, 32.5, "单行安全态文字到底边留白须 <= 32.5pt（实际=\(safeBottomGap)）")
        XCTAssertLessThanOrEqual(abs(safeTopGap - safeBottomGap), 4.0,
                                 "单行安全态上下留白须均衡（top=\(safeTopGap), bottom=\(safeBottomGap)）")

        // 1.5× 动态字号下直接量测进度行自身及其内部两行文字、进度条边界
        let scale15Trait = UITraitCollection(preferredContentSizeCategory: .accessibilityMedium)
        let scaledBody = UIFontMetrics(forTextStyle: .body).scaledValue(for: PPSize.bodyMin, compatibleWith: scale15Trait)
        XCTAssertGreaterThanOrEqual(scaledBody, PPSize.bodyMin * 1.5, "测试档位须达到至少 1.5× 放大倍数")

        let sending15x = try measureHeroLayout(app: sendingApp, sizeCategory: .accessibilityMedium)
        let row15x = try XCTUnwrap(sending15x.frames["hero_progress_row"], "1.5× 缺 hero_progress_row")
        let line1_15x = try XCTUnwrap(sending15x.frames["hero_progress_line1"], "1.5× 缺 hero_progress_line1")
        let line2_15x = try XCTUnwrap(sending15x.frames["hero_progress_line2"], "1.5× 缺 hero_progress_line2")
        let bar_15x = try XCTUnwrap(sending15x.frames["hero_progress_bar"], "1.5× 缺 hero_progress_bar")

        XCTAssertGreaterThan(row15x.height, sendingRow.height + 4.0,
                             "1.5× 下进度行自身高度(\(row15x.height))必须严格大于 1.0×(\(sendingRow.height))")
        XCTAssertGreaterThan(line1_15x.height, line1_10x.height * 1.35,
                             "1.5× 下第一行文字高度(\(line1_15x.height))须按动态字号放大，不能被压缩")
        XCTAssertGreaterThan(line2_15x.height, line2_10x.height * 1.35,
                             "1.5× 下第二行文字高度(\(line2_15x.height))须按动态字号放大，不能被压缩")
        assertFrameContained("line1", line1_15x, in: row15x)
        assertFrameContained("line2", line2_15x, in: row15x)
        assertFrameContained("bar", bar_15x, in: row15x)
        XCTAssertLessThanOrEqual(line1_15x.maxY, line2_15x.minY + 0.5, "1.5× 下两行文字不能重叠")
        XCTAssertLessThanOrEqual(line2_15x.maxY, bar_15x.minY + 0.5, "1.5× 下第二行文字与进度条不能重叠")
        XCTAssertGreaterThanOrEqual(bar_15x.height, 5.5, "1.5× 下进度条高度必须保持 >= 6pt")
    }

    /// #2554：自动备份开启时，`.ready` 与 `!allSafeAllowed` 的 `.allSafe` 不再留 50pt 空白洞，
    /// 改为展示既有 4 语 `idle_auto_hint`（`wifiOnly == false` 为 `idle_auto_hint_any_network`）且文字色为 `PPColor.ink60`；
    /// 自动备份关闭时保持 `nil`。
    func testIdleAutoHintFillsEmptyHeroProgressRowWhenAutoRuleEnabled() throws {
        L.apply(.zh)
        defer { L.reset() }

        XCTAssertEqual(
            HeroCard.idleStatusText(state: .idle, pendingK: 0, autoRule: true, wifiOnly: true, allSafeAllowed: false),
            L.s("idle_auto_hint")
        )
        XCTAssertEqual(
            HeroCard.idleStatusText(state: .idle, pendingK: 0, autoRule: true, wifiOnly: false, allSafeAllowed: false),
            L.s("idle_auto_hint_any_network")
        )
        XCTAssertEqual(
            HeroCard.idleStatusText(state: .allSafe(ingested: 10), pendingK: 0, autoRule: true, wifiOnly: true, allSafeAllowed: false),
            L.s("idle_auto_hint")
        )
        XCTAssertEqual(
            HeroCard.idleStatusText(state: .allSafe(ingested: 10), pendingK: 0, autoRule: true, wifiOnly: true, allSafeAllowed: true),
            L.s("state_safe")
        )
        XCTAssertNil(
            HeroCard.idleStatusText(state: .idle, pendingK: 0, autoRule: false, wifiOnly: true, allSafeAllowed: false)
        )
        XCTAssertNil(
            HeroCard.idleStatusText(state: .allSafe(ingested: 10), pendingK: 0, autoRule: false, wifiOnly: true, allSafeAllowed: false)
        )
        XCTAssertEqual(
            HeroCard.heroIdleLineColor(hasWaitReason: false, line: .ready, allSafeAllowed: false),
            PPColor.ink60
        )
        XCTAssertEqual(
            HeroCard.heroIdleLineColor(hasWaitReason: false, line: .allSafe, allSafeAllowed: false),
            PPColor.ink60
        )

        // 真实视图挂载：fromTodayEmpty（0/0）且 autoRule == true 时，progressRow 内必须渲染 hero_progress_idle_line 且高度保持锁高 50pt
        let fake = FakeBackend.make(.allSafe)
        let zeroFacts = FlowFacts(
            view: EngineSnapshot(state: .idle, pending: 0),
            confirmed: 0,
            inScopeTotal: 0
        )
        let engine = StubHeroEngine(facts: zeroFacts)
        let app = AppModel(backend: Backend(isDemo: true, timeline: fake.timeline, live: fake.live, media: fake.media, pairing: fake.pairing, engine: engine))
        let layout = try measureHeroLayout(app: app, sizeCategory: .large)
        let row = try XCTUnwrap(layout.frames["hero_progress_row"], "缺 hero_progress_row")
        let idleLine = try XCTUnwrap(layout.frames["hero_progress_idle_line"], "autoRule=true 空闲态必须渲染 idle_auto_hint，不得留 50pt 空白洞")
        XCTAssertGreaterThanOrEqual(row.height, 49.5)
        XCTAssertLessThanOrEqual(row.height, 52.5)
        XCTAssertGreaterThan(idleLine.height, 10)
        assertFrameContained("idle_auto_hint", idleLine, in: row)
    }

    /// #2554：真机跳高回归——空闲、手选传输、`.granted` 后台已生效传输、手选暂停四态整卡高度严格一致（0pt 跳动）；
    /// 手选传输中 `progressRow` 第 2 行直接展示手选批次真实序号（如「第 1 / 2 张」），底部无重复 `pickedStatus` 和 `.granted` 附加行。
    func testHeroCardHeightIsZeroJumpAcrossIdlePickedSendingGrantedAndPaused() throws {
        L.apply(.zh)
        defer { L.reset() }

        let openPicked = PickedBatchSummary(total: 2, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false)
        let idleApp = makeHeroApp(state: .idle, pending: 0, doneThisRound: 0)
        let pickedSendingApp = makeHeroApp(
            state: .running,
            pending: 0,
            currentFile: "PICK_1.HEIC",
            bytesSent: 4_000_000,
            totalBytes: 12_000_000,
            doneThisRound: 0,
            picked: openPicked,
            banner: .hidden
        )
        let grantedSendingApp = makeHeroApp(
            state: .running,
            pending: 0,
            currentFile: "PICK_1.HEIC",
            bytesSent: 4_000_000,
            totalBytes: 12_000_000,
            doneThisRound: 0,
            picked: openPicked,
            banner: .granted
        )
        let pausedPickedApp = makeHeroApp(
            state: .paused,
            pending: 0,
            doneThisRound: 0,
            picked: openPicked,
            banner: .hidden
        )

        XCTAssertEqual(pickedSendingApp.uiState, .sending(done: 1, total: 2, currentFile: "PICK_1.HEIC"))
        XCTAssertEqual(grantedSendingApp.uiState, .sending(done: 1, total: 2, currentFile: "PICK_1.HEIC"))
        XCTAssertEqual(pausedPickedApp.uiState, .paused)

        let pickedProbe = SyncRenderProbe()
        let idle = try measureHeroLayout(app: idleApp, sizeCategory: .large)
        let pickedSending = try measureHeroLayout(app: pickedSendingApp, sizeCategory: .large, probe: pickedProbe)
        let grantedSending = try measureHeroLayout(app: grantedSendingApp, sizeCategory: .large)
        let pausedPicked = try measureHeroLayout(app: pausedPickedApp, sizeCategory: .large)

        XCTAssertEqual(pickedSending.cellHeight, idle.cellHeight, accuracy: 1.0,
                       "手选传输(\(pickedSending.cellHeight)) 与空闲态(\(idle.cellHeight)) 整卡高度必须 0 跳动")
        XCTAssertEqual(grantedSending.cellHeight, idle.cellHeight, accuracy: 1.0,
                       ".granted 传输(\(grantedSending.cellHeight)) 与空闲态(\(idle.cellHeight)) 整卡高度必须 0 跳动")
        XCTAssertEqual(pausedPicked.cellHeight, idle.cellHeight, accuracy: 1.0,
                       "手选暂停(\(pausedPicked.cellHeight)) 与空闲态(\(idle.cellHeight)) 整卡高度必须 0 跳动")

        XCTAssertNil(pickedSending.frames["hero_continued_strip"], "普通手选传输不得额外渲染底条")
        XCTAssertNil(grantedSending.frames["hero_continued_strip"], ".granted 态顶部已有灵动岛，底部不得再额外渲染附加行")
        XCTAssertNil(pausedPicked.frames["hero_continued_strip"], "暂停态不得渲染底条")

        let expectedDetail = L.f("state_sending_detail", TransferText.bytes(4_000_000, 12_000_000)!, 1, 2)
        XCTAssertTrue(pickedProbe.texts.values.contains(expectedDetail),
                      "progressRow 第 2 行应直接展示手选批次真实序号「\(expectedDetail)」，实际：\(pickedProbe.texts.values)")
        let forbiddenPickedLine = L.f("picked_progress", 1, 2)
        XCTAssertFalse(pickedProbe.texts.values.contains { $0.contains(forbiddenPickedLine) || $0.contains("正在传") },
                       "不得在 progressRow 下方再叠一层重复 pickedStatus")
    }
}
