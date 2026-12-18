import AVFoundation
import AVKit
import Combine
import PPassCore
import SwiftUI

struct MediaViewer: View {
    /// 顶栏固定视觉高度（44pt 按钮行 + 上下各 4pt 内边距 = 52pt），供活跃视频播放态顶部避让 `AVPlayerViewController` 原生控件。
    static let topOverlayBarHeight: CGFloat = 52

    let session: ViewerSession
    let timeline: TimelineSource
    let media: MediaLibrary
    let rangeLoopback: any VideoRangeLoopbackProviding
    let livePhotoViewing: any LivePhotoViewing
    let originals: (any OriginalAssetCoordinating)?
    let safeCleanup: (any SafeCleanupService)?
    let cleanupProjection: SafeCleanupProjection
    let isOnline: Bool
    let requireWriteOrPresentBuyout: () -> Bool
    let onPresentBuyout: () -> Void
    let onRemovedFromPhone: (Set<String>) -> Void
    let onSavedToGallery: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state: ViewerState
    @StateObject private var removal = DeviceRemovalController()
    @State private var localProjection: SafeCleanupProjection
    @State private var share: URL?
    @State private var dragY: CGFloat = 0
    @State private var busy = false
    @State private var work: Task<Void, Never>?
    @State private var sharedFile: URL?
    @State private var shareLease: OriginalAssetLease?
    @State private var pageStates: [String: PageAssetState] = [:]
    @State private var localSourceRevision: UInt64 = 0
    @State private var pendingRemovalToken: ViewerRemovalToken?
    @State private var showPhotoDetails = false
    @State private var detailMetadata: LocalAssetMetadata = .none

    init(
        session: ViewerSession,
        timeline: TimelineSource,
        media: MediaLibrary,
        rangeLoopback: any VideoRangeLoopbackProviding = NoopVideoRangeLoopbackProvider(),
        livePhotoViewing: any LivePhotoViewing = NoopLivePhotoViewing(),
        originals: (any OriginalAssetCoordinating)? = nil,
        safeCleanup: (any SafeCleanupService)? = nil,
        cleanupProjection: SafeCleanupProjection = SafeCleanupProjection(pool: .empty),
        isOnline: Bool = true,
        requireWriteOrPresentBuyout: @escaping () -> Bool = { true },
        onPresentBuyout: @escaping () -> Void = {},
        onRemovedFromPhone: @escaping (Set<String>) -> Void = { _ in },
        onSavedToGallery: @escaping () async -> Void = {},
        state: ViewerState? = nil
    ) {
        self.session = session
        self.timeline = timeline
        self.media = media
        self.rangeLoopback = rangeLoopback
        self.livePhotoViewing = livePhotoViewing
        self.originals = originals
        self.safeCleanup = safeCleanup
        self.cleanupProjection = cleanupProjection
        self.isOnline = isOnline
        self.requireWriteOrPresentBuyout = requireWriteOrPresentBuyout
        self.onPresentBuyout = onPresentBuyout
        self.onRemovedFromPhone = onRemovedFromPhone
        self.onSavedToGallery = onSavedToGallery
        _localProjection = State(initialValue: cleanupProjection)
        _state = StateObject(wrappedValue: state ?? ViewerState(index: session.start, isOnline: isOnline))
    }

    /// 存回系统相册后主动失效 L2 缓存池并重建投影，避免菜单落入「存回」与「移除」双空状态。
    @MainActor
    static func refreshProjectionAfterSave(
        safeCleanup: (any SafeCleanupService)?
    ) async -> SafeCleanupProjection? {
        guard let safeCleanup else { return nil }
        safeCleanup.invalidatePool()
        let pool = await safeCleanup.loadPool()
        return SafeCleanupProjection(pool: pool)
    }

    private var current: TimelineItem { session.items[min(max(state.index, 0), session.items.count - 1)] }

    private func pageState(for item: TimelineItem) -> PageAssetState {
        pageStates[item.id]
            ?? originals?.initialState(for: item)
            ?? PageAssetState(
                hash: item.id,
                inSystemGallery: timeline.hasLocalOriginal(hash: item.id),
                displaySource: .preview1440,
                loadPhase: .idle,
                localFileURL: nil,
                declaredBytes: item.bytes,
                isVideo: item.isVideo
            )
    }

    private var currentPageState: PageAssetState {
        pageState(for: current)
    }

    private var currentEligibility: SafeCleanupAssetEligibility {
        localProjection.eligibility(forHash: current.id)
    }

    static func resolvedStorageKind(
        pageState: PageAssetState,
        timeline: TimelineSource,
        hash: String
    ) -> LocalAssetStorageKind {
        ViewerPresentationProjection.resolveLocalStorageKind(
            pageState: pageState,
            indexedStorageKind: timeline.localStorageKind(hash: hash)
        )
    }

    static func resolvedDetailMetadata(
        timeline: TimelineSource,
        hash: String
    ) -> LocalAssetMetadata {
        timeline.localAssetMetadata(hash: hash)
    }

    static func postRemovalPageState(
        for item: TimelineItem,
        existing: PageAssetState?,
        originals: (any OriginalAssetCoordinating)?,
        timeline: TimelineSource
    ) -> PageAssetState {
        let storageKind = timeline.localStorageKind(hash: item.id)
        let stillInGallery = storageKind == .systemGallery
        if let originals {
            let fresh = originals.initialState(for: item)
            if fresh.isShowingOriginal || fresh.inSystemGallery {
                return fresh
            }
        }
        if let existing {
            switch existing.displaySource {
            case .original(.localLibrary):
                switch storageKind {
                case .authorizedFolder:
                    return PageAssetState(
                        hash: existing.hash,
                        inSystemGallery: false,
                        displaySource: .original(.localFolder),
                        loadPhase: .ready(.localFolder),
                        localFileURL: nil,
                        declaredBytes: existing.declaredBytes,
                        isVideo: existing.isVideo
                    )
                case .systemGallery:
                    return existing
                case .computerOnly:
                    return PageAssetState(
                        hash: existing.hash,
                        inSystemGallery: false,
                        displaySource: .preview1440,
                        loadPhase: .idle,
                        localFileURL: nil,
                        declaredBytes: existing.declaredBytes,
                        isVideo: existing.isVideo
                    )
                }
            case .original(.localFolder), .original(.cacheBucket4), .original(.sessionBypass), .preview1440:
                return PageAssetState(
                    hash: existing.hash,
                    inSystemGallery: stillInGallery,
                    displaySource: existing.displaySource,
                    loadPhase: existing.loadPhase,
                    localFileURL: existing.localFileURL,
                    declaredBytes: existing.declaredBytes,
                    isVideo: existing.isVideo
                )
            }
        }
        switch storageKind {
        case .systemGallery:
            return PageAssetState(
                hash: item.id,
                inSystemGallery: true,
                displaySource: .original(.localLibrary),
                loadPhase: .ready(.localLibrary),
                localFileURL: nil,
                declaredBytes: item.bytes,
                isVideo: item.isVideo
            )
        case .authorizedFolder:
            return PageAssetState(
                hash: item.id,
                inSystemGallery: false,
                displaySource: .original(.localFolder),
                loadPhase: .ready(.localFolder),
                localFileURL: nil,
                declaredBytes: item.bytes,
                isVideo: item.isVideo
            )
        case .computerOnly:
            return PageAssetState(
                hash: item.id,
                inSystemGallery: false,
                displaySource: .preview1440,
                loadPhase: .idle,
                localFileURL: nil,
                declaredBytes: item.bytes,
                isVideo: item.isVideo
            )
        }
    }

    private var currentStorageKind: LocalAssetStorageKind {
        _ = localSourceRevision
        return Self.resolvedStorageKind(
            pageState: currentPageState,
            timeline: timeline,
            hash: current.id
        )
    }

    private var currentOnLocalDevice: Bool {
        currentStorageKind != .computerOnly
    }

    var body: some View {
        let showTopChrome = state.showsTopChrome
        let showBottomChrome = state.showsBottomChrome(isCurrentVideo: current.isVideo)
        ZStack {
            PPColor.surfaceDark.ignoresSafeArea()

            pager
                .ignoresSafeArea()

            if showTopChrome || showBottomChrome {
                VStack(spacing: 0) {
                    if showTopChrome {
                        topOverlayBar
                            .transition(.opacity)
                    }
                    Spacer(minLength: 0)
                    if showBottomChrome {
                        bottomInfoOverlayBar
                            .transition(.opacity)
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showTopChrome)
        .animation(.easeInOut(duration: 0.2), value: showBottomChrome)
        .statusBarHidden(!showTopChrome)
        .preferredColorScheme(.dark)
        .tint(PPColor.paper)
        .ppToast($state.toast, bottomPadding: 108)
        .onChange(of: removal.toast) { nextToast in
            if let nextToast {
                state.toast = nextToast
                removal.toast = nil
            }
        }
        .onChange(of: cleanupProjection) { nextProjection in
            localProjection = nextProjection
        }
        .sheet(item: $share, onDismiss: {
            shareLease?.release()
            shareLease = nil
            if let sharedFile { LiveTimeline.discardShared(sharedFile) }
            sharedFile = nil
        }) { url in ShareSheet(items: [url]) }
        .sheet(isPresented: $showPhotoDetails) {
            ViewerPhotoDetailSheet(
                snapshot: ViewerPhotoDetailProjection.snapshot(
                    item: current,
                    onLocalDevice: currentOnLocalDevice,
                    releasableBytes: currentEligibility.releasableBytes,
                    pageState: currentPageState,
                    eligibility: currentEligibility,
                    localMetadata: detailMetadata
                )
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .ppDeviceRemovalAlerts(
            controller: removal,
            service: safeCleanup,
            onEntitlementBlocked: {
                dismiss()
                onPresentBuyout()
            },
            onRemoved: { removedIds, _ in
                handleRemovedFromPhone(removedIds: removedIds)
            }
        )
        .onAppear {
            if state.isOnline != isOnline {
                state.isOnline = isOnline
            }
        }
        .onChange(of: isOnline) { nextOnline in
            state.isOnline = nextOnline
        }
        .onDisappear {
            work?.cancel()
            removal.cancelActiveWork()
            state.toggleActiveLivePhoto = nil
            state.requestActiveOriginal = nil
        }
    }

    private var topOverlayBar: some View {
        let primaryAction = ViewerPresentationProjection.primaryMenuAction(
            onLocalDevice: currentOnLocalDevice,
            eligibility: currentEligibility,
            storageKind: currentStorageKind
        )
        let actionsDisabled = busy || removal.isBusy
        return HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(PPFont.iconNav)
                    .foregroundStyle(PPColor.paper)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L.s("back"))
            .accessibilityIdentifier("viewerBackButton")

            Text(ViewerPresentationProjection.compactDateText(for: current.takenAt))
                .font(PPFont.subheadlineBold)
                .foregroundStyle(PPColor.paper)
                .lineLimit(1)
                .accessibilityIdentifier("viewerCompactDate")

            Spacer(minLength: 8)

            if current.isLivePhoto {
                ViewerTopLiveBadge(
                    phase: state.activeLivePhase,
                    onTap: {
                        state.toggleActiveLivePhoto?()
                    }
                )
            }

            if actionsDisabled {
                ProgressView()
                    .controlSize(.small)
                    .tint(PPColor.paper)
            }

            Menu {
                Button {
                    work?.cancel()
                    work = Task { await prepareShare() }
                } label: {
                    Label(L.s("share"), systemImage: "square.and.arrow.up")
                }
                .disabled(actionsDisabled)

                switch primaryAction {
                case .saveToGallery:
                    Button {
                        work?.cancel()
                        work = Task { await save() }
                    } label: {
                        Label(L.s("save_to_gallery"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(actionsDisabled)
                case .removeFromPhone(let releasableBytes):
                    if safeCleanup != nil {
                        Button(role: .destructive) {
                            triggerRemoveCurrentFromPhone()
                        } label: {
                            Label(
                                ViewerPresentationProjection.removeActionLabel(releasableBytes: releasableBytes),
                                systemImage: "iphone.slash"
                            )
                        }
                        .disabled(actionsDisabled)
                    }
                case .none:
                    EmptyView()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(PPFont.iconNav)
                    .foregroundStyle(PPColor.paper)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L.s("source_more_actions"))
            .accessibilityIdentifier("viewerMoreMenu")
        }
        .frame(height: 44)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(PPColor.surfaceDark.opacity(0.68).ignoresSafeArea(edges: .top))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewerTopOverlayBar")
    }

    private var bottomInfoOverlayBar: some View {
        ViewerBottomInfoBar(
            item: current,
            onLocalDevice: currentOnLocalDevice,
            releasableBytes: currentEligibility.releasableBytes,
            hasOriginalsCoordinator: originals != nil,
            pageState: currentPageState,
            isOnline: isOnline,
            hasSafeCleanup: safeCleanup != nil,
            eligibility: currentEligibility,
            storageKind: currentStorageKind,
            actionsDisabled: busy || removal.isBusy,
            onShowInfo: {
                detailMetadata = Self.resolvedDetailMetadata(timeline: timeline, hash: current.id)
                showPhotoDetails = true
            },
            onRequestRemove: {
                triggerRemoveCurrentFromPhone()
            },
            onRequestOriginal: {
                state.requestActiveOriginal?(isOnline)
            }
        )
    }

    @discardableResult
    @MainActor
    static func handleRemoveFromPhoneRequest(
        hash: String,
        isBusy: Bool,
        isOnline: Bool,
        projection: SafeCleanupProjection,
        removal: DeviceRemovalController,
        state: ViewerState,
        requireWrite: () -> Bool
    ) -> ViewerRemovalToken? {
        guard !isBusy, !removal.isBusy else { return nil }
        guard isOnline else {
            state.toast = L.s("viewer_original_computer_offline")
            Haptics.failure()
            return nil
        }
        let token = state.beginRemovalToken(assetId: hash)
        guard removal.requestSingleRemoval(
            hash: hash,
            projection: projection,
            isOnline: isOnline,
            requireWrite: requireWrite
        ) else {
            return nil
        }
        return token
    }

    private func triggerRemoveCurrentFromPhone() {
        if let token = Self.handleRemoveFromPhoneRequest(
            hash: current.id,
            isBusy: busy,
            isOnline: isOnline,
            projection: localProjection,
            removal: removal,
            state: state,
            requireWrite: requireWriteOrPresentBuyout
        ) {
            pendingRemovalToken = token
        }
    }

    private func handleRemovedFromPhone(removedIds: Set<String>) {
        let token = pendingRemovalToken ?? state.beginRemovalToken(assetId: current.id)
        let targetHash = token.assetId
        pendingRemovalToken = nil
        if !removedIds.isEmpty {
            localProjection = localProjection.removing(localIdentifiers: removedIds)
        }
        onRemovedFromPhone(removedIds)
        let targetItem = session.items.first(where: { $0.id == targetHash }) ?? current
        pageStates[targetHash] = Self.postRemovalPageState(
            for: targetItem,
            existing: pageStates[targetHash],
            originals: originals,
            timeline: timeline
        )
        if targetHash.caseInsensitiveCompare(current.id) == .orderedSame {
            detailMetadata = Self.resolvedDetailMetadata(timeline: timeline, hash: current.id)
        }
        if !removedIds.isEmpty {
            localSourceRevision &+= 1
        }
        Haptics.success()
        if !removedIds.isEmpty {
            _ = state.completeRemovalAndAdvance(
                token: token,
                itemIds: session.items.map(\.id)
            )
        }
    }

    private var pager: some View {
        PageViewer(count: session.items.count, state: state) { i in
            AnyView(
                PageSlot(
                    state: state,
                    index: i,
                    item: session.items[i],
                    timeline: timeline,
                    rangeLoopback: rangeLoopback,
                    livePhotoViewing: livePhotoViewing,
                    originals: originals,
                    onPageStateChanged: { updated in
                        pageStates[updated.hash] = updated
                    },
                    onShowToast: { msg in
                        state.toast = msg
                    },
                    onShareOriginal: {
                        work?.cancel()
                        work = Task { await prepareShare() }
                    }
                )
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: dragY)
        .opacity(1 - min(dragY / 400, 0.5))
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onChanged { v in
                    guard !state.zoomed, abs(v.translation.height) > abs(v.translation.width) else { return }
                    dragY = max(v.translation.height, 0)
                }
                .onEnded { v in
                    guard dragY > 0 else { return }
                    if dragY >= 96 || v.predictedEndTranslation.height > 400 { dismiss() } else {
                        withAnimation(.interpolatingSpring(stiffness: 220, damping: 26)) { dragY = 0 }
                    }
                }
        )
    }

    private func save() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let item = current
        if let originals {
            do {
                let outcome = try await originals.saveToGallery(item: item, isOnline: isOnline, progress: { _ in })
                switch outcome {
                case .alreadyExists:
                    state.toast = L.s("already_in_gallery")
                case .saved:
                    state.toast = L.s("saved_to_gallery")
                    Haptics.success()
                case .savedPendingIndex:
                    AppLog.log("viewer save: PhotoKit asset created, local index pending retry")
                    state.toast = L.s("saved_to_gallery")
                    Haptics.success()
                }
                await handleSavedToGallery(item: item)
            } catch let failure as OriginalAssetFailure {
                AppLog.log("viewer save: coordinator failed: \(failure)")
                state.toast = failure.userMessage(forSave: true)
                Haptics.failure()
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                AppLog.log("viewer save: coordinator failed: \(error)")
                state.toast = L.s("share_download_failed")
                Haptics.failure()
            }
            return
        }
        let url: URL
        do { url = try await timeline.original(item, progress: { _ in }) } catch {
            if error is CancellationError || Task.isCancelled { return }
            AppLog.log("viewer save: original failed: \(error)")
            state.toast = L.s("share_download_failed")
            Haptics.failure()
            return
        }
        defer { if !item.isVideo { LiveTimeline.discardShared(url) } }
        do {
            let outcome: SaveToGalleryOutcome
            if item.isLivePhoto, let clipURL = try? await timeline.motionClipFile(item) {
                defer { LiveTimeline.discardShared(clipURL) }
                outcome = try await media.saveLivePhotoToGallery(stillImageURL: url, pairedVideoURL: clipURL, hash: item.id)
            } else {
                outcome = try await media.saveToGallery(fileURL: url, isVideo: item.isVideo, hash: item.id)
            }
            switch outcome {
            case .alreadyExists:
                state.toast = L.s("already_in_gallery")
            case .saved:
                state.toast = L.s("saved_to_gallery")
                Haptics.success()
            case .savedPendingIndex:
                AppLog.log("viewer save: PhotoKit asset created, local index pending retry")
                state.toast = L.s("saved_to_gallery")
                Haptics.success()
            }
            await handleSavedToGallery(item: item)
        } catch {
            AppLog.log("viewer save: media library failed: \(error)")
            state.toast = L.s("share_download_failed")
            Haptics.failure()
        }
    }

    private func handleSavedToGallery(item: TimelineItem) async {
        localSourceRevision &+= 1
        if let refreshed = await Self.refreshProjectionAfterSave(safeCleanup: safeCleanup) {
            localProjection = refreshed
        }
        if originals == nil {
            let existing = pageState(for: item)
            pageStates[item.id] = PageAssetState(
                hash: item.id,
                inSystemGallery: true,
                displaySource: existing.displaySource,
                loadPhase: existing.loadPhase,
                localFileURL: existing.localFileURL,
                declaredBytes: existing.declaredBytes,
                isVideo: existing.isVideo
            )
        }
        await onSavedToGallery()
    }

    private func prepareShare() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let item = current
        if let originals {
            do {
                let lease = try await originals.prepareSingleShare(item: item, isOnline: isOnline, progress: { _ in })
                if Task.isCancelled {
                    lease.release()
                    return
                }
                shareLease?.release()
                shareLease = lease
                sharedFile = nil
                share = lease.fileURL
            } catch let failure as OriginalAssetFailure {
                AppLog.log("viewer share: coordinator failed: \(failure)")
                state.toast = failure.userMessage(forSave: false)
                Haptics.failure()
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                AppLog.log("viewer share: coordinator failed: \(error)")
                state.toast = L.s("share_download_failed")
                Haptics.failure()
            }
            return
        }
        do {
            let url = try await timeline.original(item, progress: { _ in })
            if Task.isCancelled { if !item.isVideo { LiveTimeline.discardShared(url) }; return }
            sharedFile = item.isVideo ? nil : url
            share = url
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            AppLog.log("viewer share: original failed: \(error)")
            state.toast = L.s("share_download_failed")
            Haptics.failure()
        }
    }
}

@MainActor
final class VideoPlaybackModel: ObservableObject {
    enum Phase: Equatable { case cover, fetching(Double), ready(URL), noRoom, failed }

    @Published private(set) var phase: Phase = .cover
    @Published private(set) var streamAsset: AVURLAsset?
    @Published private(set) var errorKind: VideoPlaybackErrorKind?
    @Published private(set) var streamGeneration: UInt64 = 0
    @Published private(set) var resumeAtSeconds: Double?

    var isStreaming: Bool { streamSession != nil }

    private let item: TimelineItem
    private let timeline: TimelineSource
    private let rangeLoopback: any VideoRangeLoopbackProviding
    private let loaderQueue = DispatchQueue(label: "com.ppass.ios.video-range-loader")
    private var task: Task<Void, Never>?
    private var recoveryTask: Task<Bool, Never>?
    private var operationToken: UInt64 = 0
    private var streamSession: (any VideoRangeStreamSession)?
    private var wasStreaming = false
    private var pendingRecoverySeconds: Double?

    init(
        item: TimelineItem,
        timeline: TimelineSource,
        rangeLoopback: any VideoRangeLoopbackProviding = NoopVideoRangeLoopbackProvider()
    ) {
        self.item = item
        self.timeline = timeline
        self.rangeLoopback = rangeLoopback
    }

    func play() {
        guard task == nil else { return }
        if case .ready = phase { return }
        AppLog.log("viewer video play tapped")
        recoveryTask?.cancel()
        recoveryTask = nil
        operationToken &+= 1
        let myToken = operationToken
        errorKind = nil
        resumeAtSeconds = nil
        pendingRecoverySeconds = nil
        if let cached = timeline.cachedOriginal(item) {
            wasStreaming = false
            streamAsset = nil
            phase = .ready(cached)
            return
        }
        phase = .fetching(0)
        task = Task { await startPlayback(token: myToken) }
    }

    /// 供需要确定性等待起播结果的调用方/单测使用（避免任何 sleep 轮询）。
    func playAndWait() async {
        play()
        if let running = task {
            await running.value
        }
    }

    func retry() {
        operationToken &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        closeStreamSession()
        task?.cancel()
        task = nil
        errorKind = nil
        resumeAtSeconds = nil
        pendingRecoverySeconds = nil
        wasStreaming = false
        phase = .cover
        play()
    }

    func stop() {
        operationToken &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        task?.cancel()
        task = nil
        let hadStream = streamSession != nil
        closeStreamSession()
        wasStreaming = false
        resumeAtSeconds = nil
        pendingRecoverySeconds = nil
        if case .fetching = phase {
            phase = .cover
        } else if hadStream, case .ready = phase {
            phase = .cover
        }
    }

    /// 切后台时记下当前播放秒数并中止在飞分片拉取，回前台时自动重建流并 seek 回原秒数（复用桶 3 分片）。
    func handleDidEnterBackground(currentSeconds: Double?) {
        guard isStreaming || (wasStreaming && errorKind == .network) else { return }
        let saved = Self.sanitizedSeconds(currentSeconds) ?? pendingRecoverySeconds ?? resumeAtSeconds ?? 0
        pendingRecoverySeconds = saved
        streamSession?.cancelInFlight()
        AppLog.log("viewer video backgrounded at \(Int(saved))s; marked for stream recovery")
    }

    /// 切回前台时若此前处于流式播放或后台期间切网，自动重建 Range 流并 seek 回原秒数。
    @discardableResult
    func handleDidBecomeActive() async -> Bool {
        guard wasStreaming, let targetSeconds = pendingRecoverySeconds else { return false }
        pendingRecoverySeconds = nil
        return await recoverStream(resumeAtSeconds: targetSeconds)
    }

    /// 切网（如 Wi-Fi ↔ 蜂窝或断网恢复）时：前台立即重建流并 seek 回当前秒数；后台先登记待恢复秒数。
    @discardableResult
    func handleNetworkChanged(currentSeconds: Double?, isForeground: Bool) async -> Bool {
        guard isStreaming || (wasStreaming && errorKind == .network) else { return false }
        let saved = Self.sanitizedSeconds(currentSeconds) ?? pendingRecoverySeconds ?? resumeAtSeconds ?? 0
        guard isForeground else {
            pendingRecoverySeconds = saved
            streamSession?.cancelInFlight()
            return false
        }
        pendingRecoverySeconds = nil
        return await recoverStream(resumeAtSeconds: saved)
    }

    /// 重建 Range 流会话：先打开新会话（维持桶 3 活跃保护计数 >= 1 不被淘汰），再关闭旧会话并驱动播放器 seek。
    /// 携带递增操作标识（`operationToken`）并在 `stop()` / `retry()` / 新恢复时使旧标识失效，
    /// 失效的并发恢复无论成功、`nil` 还是失败均只清理自己新开的会话，绝不污染当前会话或页面状态。
    @discardableResult
    func recoverStream(resumeAtSeconds seconds: Double) async -> Bool {
        task?.cancel()
        task = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        operationToken &+= 1
        let myToken = operationToken
        let clampedSeconds = Self.sanitizedSeconds(seconds) ?? 0
        let oldSession = streamSession
        oldSession?.cancelInFlight()
        errorKind = nil

        let runner = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.operationToken == myToken {
                    self.recoveryTask = nil
                }
            }
            do {
                let target = VideoRangeStreamTarget.video(hash: self.item.id, totalBytes: self.item.bytes ?? 0)
                let maybeSession = try await self.rangeLoopback.openSession(target: target)
                guard myToken == self.operationToken, !Task.isCancelled else {
                    maybeSession?.cancelInFlight()
                    maybeSession?.close()
                    return false
                }
                guard let newSession = maybeSession else {
                    oldSession?.close()
                    self.streamSession = nil
                    self.streamAsset = nil
                    self.wasStreaming = false
                    self.phase = .cover
                    return false
                }
                let asset = AVURLAsset(url: newSession.playbackURL)
                if let delegate = newSession.resourceLoaderDelegate {
                    asset.resourceLoader.setDelegate(delegate, queue: self.loaderQueue)
                }
                self.streamSession = newSession
                self.streamAsset = asset
                self.wasStreaming = true
                self.resumeAtSeconds = clampedSeconds
                self.streamGeneration &+= 1
                self.phase = .ready(newSession.playbackURL)
                // 新会话已持有桶 3 protect 计数后再释放旧会话，全程不留无保护窗口。
                oldSession?.close()
                AppLog.log("viewer video stream recovered at \(Int(clampedSeconds))s (gen=\(self.streamGeneration))")
                return true
            } catch is CancellationError {
                return false
            } catch {
                guard myToken == self.operationToken, !Task.isCancelled else {
                    return false
                }
                oldSession?.close()
                self.streamSession = nil
                self.streamAsset = nil
                self.pendingRecoverySeconds = clampedSeconds
                let kind = VideoPlaybackErrorClassifier.classify(error)
                self.errorKind = (kind == .unknown || kind == .cancelled) ? .network : kind
                AppLog.log("viewer video stream recovery failed: \(LiveTimeline.category(error))")
                self.phase = .failed
                return false
            }
        }
        recoveryTask = runner
        return await runner.value
    }

    private static func sanitizedSeconds(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private func closeStreamSession() {
        streamSession?.cancelInFlight()
        streamSession?.close()
        streamSession = nil
        streamAsset = nil
    }

    private func startPlayback(token: UInt64) async {
        defer {
            if operationToken == token {
                task = nil
            }
        }
        do {
            let target = VideoRangeStreamTarget.video(hash: item.id, totalBytes: item.bytes ?? 0)
            if let session = try await rangeLoopback.openSession(target: target) {
                guard token == operationToken, !Task.isCancelled else {
                    session.cancelInFlight()
                    session.close()
                    return
                }
                let asset = AVURLAsset(url: session.playbackURL)
                if let delegate = session.resourceLoaderDelegate {
                    asset.resourceLoader.setDelegate(delegate, queue: loaderQueue)
                }
                streamSession = session
                streamAsset = asset
                wasStreaming = true
                resumeAtSeconds = nil
                streamGeneration &+= 1
                phase = .ready(session.playbackURL)
                AppLog.log("viewer video loopback stream ready")
                return
            }

            guard token == operationToken, !Task.isCancelled else { return }
            let url = try await timeline.original(item) { p in
                Task { @MainActor [weak self] in
                    guard let self, self.operationToken == token, case .fetching = self.phase else { return }
                    self.phase = .fetching(p)
                }
            }
            guard token == operationToken, !Task.isCancelled else { return }
            wasStreaming = false
            streamAsset = nil
            phase = .ready(url)
            AppLog.log("viewer video fetched, playing")
        } catch is CancellationError {
            guard token == operationToken else { return }
            closeStreamSession()
            if case .fetching = phase { phase = .cover }
        } catch LiveTimeline.Failure.noRoom {
            guard token == operationToken else { return }
            closeStreamSession()
            phase = .noRoom
        } catch {
            guard token == operationToken else { return }
            closeStreamSession()
            let kind = VideoPlaybackErrorClassifier.classify(error)
            errorKind = (kind == .unknown || kind == .cancelled) ? .network : kind
            AppLog.log("viewer video failed: \(LiveTimeline.category(error))")
            phase = .failed
        }
    }
}

@MainActor
final class LivePhotoPlaybackModel: ObservableObject {
    enum Phase: Equatable {
        case still
        case loading
        case playingSynthesized
        case playingClip(URL)
    }

    @Published private(set) var phase: Phase = .still
    @Published private(set) var synthesizedLivePhoto: AnyObject?
    @Published private(set) var clipAsset: AVURLAsset?
    @Published private(set) var noticeText: String?

    private let item: TimelineItem
    private let timeline: TimelineSource
    private let rangeLoopback: any VideoRangeLoopbackProviding
    private let livePhotoViewing: any LivePhotoViewing
    private let existingLocalOriginal: (@Sendable (TimelineItem) async -> OriginalAssetLease?)?
    private let loaderQueue = DispatchQueue(label: "com.ppass.ios.live-photo-loader")
    private var task: Task<Void, Never>?
    private var playGeneration: UInt64 = 0
    private var streamSession: (any VideoRangeStreamSession)?
    private var activeStillLease: OriginalAssetLease?
    private var tempClipURL: URL?

    var hasActiveTask: Bool { task != nil }

    var isPlaying: Bool {
        switch phase {
        case .playingSynthesized, .playingClip: return true
        case .still, .loading: return false
        }
    }

    init(
        item: TimelineItem,
        timeline: TimelineSource,
        rangeLoopback: any VideoRangeLoopbackProviding = NoopVideoRangeLoopbackProvider(),
        livePhotoViewing: any LivePhotoViewing = NoopLivePhotoViewing(),
        existingLocalOriginal: (@Sendable (TimelineItem) async -> OriginalAssetLease?)? = nil
    ) {
        self.item = item
        self.timeline = timeline
        self.rangeLoopback = rangeLoopback
        self.livePhotoViewing = livePhotoViewing
        self.existingLocalOriginal = existingLocalOriginal
    }

    func toggle(stillImage: UIImage?) {
        if isPlaying || phase == .loading {
            stop()
        } else {
            play(stillImage: stillImage, muted: true)
        }
    }

    func play(stillImage: UIImage?, muted: Bool = true) {
        _ = muted // 实况与长按回放默认强制静音
        guard item.isLivePhoto else { return }
        stop(clearNotice: true)
        let myGeneration = playGeneration
        phase = .loading
        task = Task { await loadAndPlay(stillImage: stillImage, generation: myGeneration) }
    }

    /// 供需要确定性等待实况/动图加载完成的调用方/单测使用（避免任何 sleep 轮询）。
    func playAndWait(stillImage: UIImage?, muted: Bool = true) async {
        play(stillImage: stillImage, muted: muted)
        if let running = task {
            await running.value
        }
    }

    func stop(clearNotice: Bool = true) {
        playGeneration &+= 1
        task?.cancel()
        task = nil
        closeResources()
        if clearNotice { noticeText = nil }
        phase = .still
    }

    func onPlaybackEnded() {
        stop(clearNotice: true)
    }

    func onPlaybackFailed(showNotice: Bool = true) {
        stop(clearNotice: false)
        if showNotice {
            noticeText = L.s("ios_live_photo_unavailable")
        }
    }

    private func closeResources() {
        streamSession?.cancelInFlight()
        streamSession?.close()
        streamSession = nil
        clipAsset = nil
        synthesizedLivePhoto = nil
        activeStillLease?.release()
        activeStillLease = nil
        if let tempClipURL { LiveTimeline.discardShared(tempClipURL) }
        tempClipURL = nil
    }

    private func loadAndPlay(stillImage: UIImage?, generation myGeneration: UInt64) async {
        var localClipURL: URL?
        var localStillLease: OriginalAssetLease?
        var localSession: (any VideoRangeStreamSession)?
        var committed = false

        func cleanupLocalIfUncommitted() {
            guard !committed else { return }
            localStillLease?.release()
            localStillLease = nil
            if let localClipURL { LiveTimeline.discardShared(localClipURL) }
            if let localSession {
                localSession.cancelInFlight()
                localSession.close()
            }
            localClipURL = nil
            localSession = nil
        }

        defer {
            cleanupLocalIfUncommitted()
            if playGeneration == myGeneration {
                task = nil
            }
        }

        guard let clip = item.motionClip else {
            if playGeneration == myGeneration {
                onPlaybackFailed(showNotice: true)
            }
            return
        }
        do {
            // 1. 优先尝试通过本地/远端提取伴随视频片段：
            //    - INV-9：播放实况严禁触发远端下载静态原图；若 L1/L2 已有现成静态原图（不触网）可复用合成 PHLivePhotoView，
            //      否则直接将桶 2 `.mov` 叠在 1440 底图上经 MutedMotionClipOverlay 秒播；
            //    - offset > 0（Android 嵌入式动态照片，#2265 决策 D1）：优先 L1/L2 本机原图切片，否则仅走 Range 直拉片段入桶 2。
            if let clipURL = try await timeline.motionClipFile(item) {
                localClipURL = clipURL
                guard playGeneration == myGeneration, !Task.isCancelled else {
                    return
                }
                if clip.offset == 0, let lease = await existingLocalOriginal?(item) {
                    localStillLease = lease
                    guard playGeneration == myGeneration, !Task.isCancelled else {
                        return
                    }
                    if let synthesized = await livePhotoViewing.synthesizeLivePhoto(
                        stillImageURL: lease.fileURL,
                        pairedVideoURL: clipURL,
                        placeholderImage: stillImage
                    ) {
                        guard playGeneration == myGeneration, !Task.isCancelled else {
                            return
                        }
                        committed = true
                        tempClipURL = clipURL
                        activeStillLease = lease
                        synthesizedLivePhoto = synthesized
                        phase = .playingSynthesized
                        return
                    }
                }
                // 静图尚未在 L1/L2 或 offset > 0 时，直接以 1440 底图叠静音短片秒播，绝不偷拉远端静图。
                guard playGeneration == myGeneration, !Task.isCancelled else {
                    return
                }
                localStillLease?.release()
                localStillLease = nil
                committed = true
                tempClipURL = clipURL
                clipAsset = AVURLAsset(url: clipURL)
                phase = .playingClip(clipURL)
                return
            }

            guard playGeneration == myGeneration, !Task.isCancelled else { return }

            // 2. 未实现文件直提时，回退到 Range 回环流式会话播放动图片段。
            //    offset == 0 为独立 MOV blob（总长即 clip.length）；offset > 0 为嵌入式动态照片（总长为宿主原图 item.bytes）。
            let target = VideoRangeStreamTarget.motionClip(
                hash: clip.blobHash,
                offset: clip.offset,
                length: clip.length,
                totalBytes: clip.offset == 0 ? clip.length : (item.bytes ?? 0),
                kind: clip.kind
            )
            if let session = try await rangeLoopback.openSession(target: target) {
                localSession = session
                guard playGeneration == myGeneration, !Task.isCancelled else {
                    return
                }
                let asset = AVURLAsset(url: session.playbackURL)
                if let delegate = session.resourceLoaderDelegate {
                    asset.resourceLoader.setDelegate(delegate, queue: loaderQueue)
                }
                committed = true
                streamSession = session
                clipAsset = asset
                phase = .playingClip(session.playbackURL)
                return
            }

            if playGeneration == myGeneration {
                onPlaybackFailed(showNotice: true)
            }
        } catch is CancellationError {
            cleanupLocalIfUncommitted()
            if playGeneration == myGeneration {
                stop(clearNotice: true)
            }
        } catch {
            cleanupLocalIfUncommitted()
            guard playGeneration == myGeneration else { return }
            AppLog.log("viewer live photo failed: \(LiveTimeline.category(error))")
            onPlaybackFailed(showNotice: true)
        }
    }
}

@MainActor
final class PlaybackPositionRef {
    var readCurrentSeconds: (() -> Double)?
    var lastRecordedSeconds: Double = 0

    func currentSeconds() -> Double {
        if let value = readCurrentSeconds?(), value.isFinite, value >= 0 {
            lastRecordedSeconds = value
            return value
        }
        return lastRecordedSeconds
    }
}

@MainActor
final class ViewerPageAssetModel: ObservableObject {
    @Published private(set) var state: PageAssetState
    @Published private(set) var hdImage: UIImage?
    @Published private(set) var lastError: String?

    private let item: TimelineItem
    private let originals: (any OriginalAssetCoordinating)?
    private let decodeImage: @Sendable (URL, Int) -> UIImage?
    private var observerToken: UUID?
    private var activeLease: OriginalAssetLease?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var activeRequestGeneration: UInt64?
    private var isActive = false
    private var lastDisplayMaxPx = 2560

    init(
        item: TimelineItem,
        originals: (any OriginalAssetCoordinating)?,
        decodeImage: @escaping @Sendable (URL, Int) -> UIImage? = { url, maxPixelSize in
            OriginalImageDecoder.decodeForDisplay(url: url, maxPixelSize: maxPixelSize)
        }
    ) {
        self.item = item
        self.originals = originals
        self.decodeImage = decodeImage
        self.state = originals?.initialState(for: item) ?? PageAssetState(
            hash: item.id,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: item.bytes,
            isVideo: item.isVideo
        )
        let targetHash = item.id.lowercased()
        self.observerToken = originals?.observeStateChanges { [weak self] changed in
            guard changed.isEmpty || changed.contains(targetHash) else { return }
            Task { @MainActor [weak self] in
                await self?.handleObservedChange()
            }
        }
    }

    deinit {
        if let token = observerToken {
            originals?.removeStateObserver(token)
        }
        loadTask?.cancel()
        activeLease?.release()
    }

    func activate(maxDisplayPixelSize: Int = 2560) async {
        isActive = true
        lastDisplayMaxPx = maxDisplayPixelSize
        lastError = nil
        await refreshFromCoordinator(maxDisplayPixelSize: maxDisplayPixelSize)
    }

    func deactivate() {
        isActive = false
        loadGeneration &+= 1
        activeRequestGeneration = nil
        loadTask?.cancel()
        loadTask = nil
        hdImage = nil
        activeLease?.release()
        activeLease = nil
    }

    /// 取消正在进行的按需原图加载并恢复到可再次点按下载态（不影响已就绪原图展示）。
    func cancelViewOriginal() {
        loadGeneration &+= 1
        activeRequestGeneration = nil
        loadTask?.cancel()
        loadTask = nil
        lastError = nil
        guard !state.isShowingOriginal else { return }
        state = PageAssetState(
            hash: item.id,
            inSystemGallery: state.inSystemGallery,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: item.bytes,
            isVideo: false
        )
    }

    @discardableResult
    func requestViewOriginal(isOnline: Bool, maxDisplayPixelSize: Int = 2560) async -> Bool {
        lastDisplayMaxPx = maxDisplayPixelSize
        lastError = nil
        guard let originals, !item.isVideo else { return false }
        if !isOnline && !state.isShowingOriginal {
            let msg = OriginalAssetFailure.computerOffline.userMessage(forSave: false)
            lastError = msg
            return true
        }
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        activeRequestGeneration = generation
        state = PageAssetState(
            hash: state.hash,
            inSystemGallery: state.inSystemGallery,
            displaySource: state.displaySource,
            loadPhase: .loading(progress: 0),
            localFileURL: state.localFileURL,
            declaredBytes: state.declaredBytes,
            isVideo: false
        )
        let targetHash = item.id.lowercased()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.loadGeneration == generation {
                    self.loadTask = nil
                }
                if self.activeRequestGeneration == generation {
                    self.activeRequestGeneration = nil
                }
            }
            do {
                let lease = try await originals.viewOriginal(for: item, isOnline: isOnline) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.isActive, self.loadGeneration == generation else { return }
                        if case .loading = self.state.loadPhase {
                            self.state = PageAssetState(
                                hash: self.state.hash,
                                inSystemGallery: self.state.inSystemGallery,
                                displaySource: self.state.displaySource,
                                loadPhase: .loading(progress: progress),
                                localFileURL: self.state.localFileURL,
                                declaredBytes: self.state.declaredBytes,
                                isVideo: false
                            )
                        }
                    }
                }
                guard !Task.isCancelled, self.isActive, self.loadGeneration == generation else {
                    lease.release()
                    return
                }
                let decoder = self.decodeImage
                let fileURL = lease.fileURL
                let decoded = await Task.detached(priority: .userInitiated) {
                    decoder(fileURL, maxDisplayPixelSize)
                }.value
                guard !Task.isCancelled, self.isActive, self.loadGeneration == generation else {
                    lease.release()
                    return
                }
                guard let decoded else {
                    let failedOrigin = lease.origin
                    lease.release()
                    self.replaceLease(nil)
                    originals.discardCachedOriginal(forHash: self.item.id, origin: failedOrigin)
                    self.hdImage = nil
                    self.lastError = OriginalAssetFailure.invalidContent.userMessage(forSave: false)
                    self.state = PageAssetState(
                        hash: self.item.id,
                        inSystemGallery: self.state.inSystemGallery,
                        displaySource: .preview1440,
                        loadPhase: .failed(.invalidContent),
                        localFileURL: nil,
                        declaredBytes: self.item.bytes,
                        isVideo: false
                    )
                    return
                }
                self.replaceLease(lease)
                self.hdImage = decoded
                self.state = PageAssetState(
                    hash: self.item.id,
                    inSystemGallery: self.state.inSystemGallery || lease.origin == .localLibrary,
                    displaySource: .original(lease.origin),
                    loadPhase: .ready(lease.origin),
                    localFileURL: lease.fileURL,
                    declaredBytes: self.item.bytes,
                    isVideo: false
                )
            } catch is CancellationError {
                guard self.isActive, self.loadGeneration == generation else { return }
                if !self.state.isShowingOriginal {
                    self.state = PageAssetState(
                        hash: self.item.id,
                        inSystemGallery: self.state.inSystemGallery,
                        displaySource: .preview1440,
                        loadPhase: .idle,
                        localFileURL: nil,
                        declaredBytes: self.item.bytes,
                        isVideo: false
                    )
                }
            } catch let failure as OriginalAssetFailure {
                guard self.isActive, self.loadGeneration == generation else { return }
                self.lastError = failure.userMessage(forSave: false)
                self.state = PageAssetState(
                    hash: targetHash,
                    inSystemGallery: self.state.inSystemGallery,
                    displaySource: .preview1440,
                    loadPhase: .failed(failure),
                    localFileURL: nil,
                    declaredBytes: self.item.bytes,
                    isVideo: false
                )
            } catch {
                guard self.isActive, self.loadGeneration == generation else { return }
                self.lastError = OriginalAssetFailure.originalUnavailable.userMessage(forSave: false)
                self.state = PageAssetState(
                    hash: targetHash,
                    inSystemGallery: self.state.inSystemGallery,
                    displaySource: .preview1440,
                    loadPhase: .failed(.originalUnavailable),
                    localFileURL: nil,
                    declaredBytes: self.item.bytes,
                    isVideo: false
                )
            }
        }
        loadTask = task
        await task.value
        return loadGeneration == generation
    }

    @discardableResult
    static func handleOriginalButtonTap(
        assetModel: ViewerPageAssetModel,
        isOnline currentOnline: Bool,
        maxDisplayPixelSize: Int = 2560,
        onShowToast: @escaping @MainActor (String) -> Void
    ) -> Task<Void, Never>? {
        if assetModel.state.isLoadingOriginal {
            assetModel.cancelViewOriginal()
            return nil
        }
        guard currentOnline || assetModel.state.isShowingOriginal else {
            onShowToast(L.s("viewer_original_computer_offline"))
            Haptics.failure()
            return nil
        }
        let wasShowingOriginal = assetModel.state.isShowingOriginal
        return Task { @MainActor in
            let settled = await assetModel.requestViewOriginal(
                isOnline: currentOnline,
                maxDisplayPixelSize: maxDisplayPixelSize
            )
            guard settled else { return }
            if let err = assetModel.lastError {
                onShowToast(err)
                Haptics.failure()
            } else if !wasShowingOriginal && assetModel.state.isShowingOriginal {
                onShowToast(L.s("ios_viewer_original_loaded_toast"))
                Haptics.success()
            }
        }
    }

    func handleObservedChange() async {
        guard activeRequestGeneration == nil else { return }
        guard isActive else {
            if let originals {
                state = originals.initialState(for: item)
            }
            return
        }
        await refreshFromCoordinator(maxDisplayPixelSize: lastDisplayMaxPx)
    }

    private func refreshFromCoordinator(maxDisplayPixelSize: Int) async {
        guard let originals, activeRequestGeneration == nil else { return }
        let generation = loadGeneration
        let (preparedState, newLease) = await originals.preparePage(for: item)
        guard isActive, !Task.isCancelled, loadGeneration == generation, activeRequestGeneration == nil else {
            newLease?.release()
            return
        }
        if let fileURL = preparedState.localFileURL {
            let decoder = self.decodeImage
            let decoded = await Task.detached(priority: .userInitiated) {
                decoder(fileURL, maxDisplayPixelSize)
            }.value
            guard isActive, !Task.isCancelled, loadGeneration == generation, activeRequestGeneration == nil else {
                newLease?.release()
                return
            }
            guard let decoded else {
                let failedOrigin = newLease?.origin
                newLease?.release()
                replaceLease(nil)
                if let failedOrigin {
                    originals.discardCachedOriginal(forHash: item.id, origin: failedOrigin)
                }
                hdImage = nil
                lastError = OriginalAssetFailure.invalidContent.userMessage(forSave: false)
                state = PageAssetState(
                    hash: item.id,
                    inSystemGallery: preparedState.inSystemGallery,
                    displaySource: .preview1440,
                    loadPhase: .failed(.invalidContent),
                    localFileURL: nil,
                    declaredBytes: item.bytes,
                    isVideo: false
                )
                return
            }
            replaceLease(newLease)
            state = preparedState
            hdImage = decoded
        } else {
            replaceLease(newLease)
            state = preparedState
            hdImage = nil
        }
    }

    private func replaceLease(_ next: OriginalAssetLease?) {
        let old = activeLease
        activeLease = next
        if old !== next {
            old?.release()
        }
    }
}

/// `#2369` 顶栏唯一小型 `◎ LIVE` 徽标（不挡图，轻点触发播/停，播放中带轻柔高亮与微脉冲反馈）。
struct ViewerTopLiveBadge: View {
    let phase: LivePhotoPlaybackModel.Phase
    let onTap: () -> Void

    private var isPlaying: Bool {
        switch phase {
        case .playingSynthesized, .playingClip: return true
        case .still, .loading: return false
        }
    }

    private var isActive: Bool {
        phase != .still
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                if phase == .loading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(isActive ? PPColor.ink : PPColor.paper)
                } else {
                    Image(systemName: "livephoto")
                        .font(PPFont.iconBadge)
                }
                Text(L.s("ios_live_photo_badge"))
                    .font(PPFont.captionBold)
            }
            .foregroundStyle(isActive ? PPColor.ink : PPColor.paper)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                (isActive ? PPColor.paper : PPColor.paper.opacity(0.16)),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(PPColor.paper.opacity(isActive ? 0.9 : 0.28), lineWidth: 1)
            )
            .scaleEffect(isPlaying ? 1.04 : 1.0)
            .animation(.easeInOut(duration: 0.2), value: isPlaying)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L.s(isActive ? "ios_live_photo_stop" : "ios_live_photo_play"))
        .accessibilityIdentifier("viewerTopLiveBadge")
    }
}

struct ViewerPhotoStageView: View {
    let item: TimelineItem
    let active: Bool
    let isOnline: Bool
    let hasOriginalsCoordinator: Bool
    let previewImage: UIImage?
    let hdImage: UIImage?
    let photoError: String?
    let photoRejected: Bool
    let pageState: PageAssetState
    var livePhase: LivePhotoPlaybackModel.Phase = .still
    var liveNotice: String? = nil
    var liveIsPlaying: Bool = false
    var synthesizedLivePhoto: AnyObject? = nil
    var clipAsset: AVURLAsset? = nil
    var livePhotoViewing: any LivePhotoViewing = NoopLivePhotoViewing()
    var onZoom: (Bool) -> Void = { _ in }
    var onSingleTap: () -> Void = {}
    var onLongPressBegan: (UIImage) -> Void = { _ in }
    var onLongPressEnded: () -> Void = {}
    var onLiveEnded: () -> Void = {}
    var onLiveFailed: () -> Void = {}

    var body: some View {
        let displayImage = hdImage ?? previewImage
        ZStack {
            if let displayImage {
                ZStack {
                    ZoomableImage(
                        image: displayImage,
                        onZoom: onZoom,
                        originalFileURL: active ? pageState.localFileURL : nil,
                        active: active,
                        supportsLongPressPlayback: item.isLivePhoto,
                        onSingleTap: onSingleTap,
                        onLongPressBegan: {
                            onLongPressBegan(displayImage)
                        },
                        onLongPressEnded: onLongPressEnded
                    )

                    switch livePhase {
                    case .playingSynthesized:
                        if let synthesized = synthesizedLivePhoto {
                            livePhotoViewing.makeLivePhotoView(
                                livePhoto: synthesized,
                                muted: true,
                                onEnded: onLiveEnded
                            )
                            .allowsHitTesting(false)
                        }
                    case .playingClip(let clipURL):
                        MutedMotionClipOverlay(
                            url: clipURL,
                            asset: clipAsset,
                            onEnded: onLiveEnded,
                            onFailed: onLiveFailed
                        )
                        .allowsHitTesting(false)
                    case .still, .loading:
                        EmptyView()
                    }
                }
            } else if photoError != nil {
                VStack(spacing: 10) {
                    Image(systemName: "photo").font(.largeTitle).foregroundStyle(PPColor.paperDim)
                    Text(L.s(photoRejected ? "preview_unavailable" : "photos_unreachable"))
                        .font(PPFont.body)
                        .foregroundStyle(PPColor.paperDim)
                        .padding(.horizontal, 24)
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onSingleTap)
                .accessibilityIdentifier("viewerPreviewErrorPlaceholder")
            } else {
                ProgressView()
                    .tint(PPColor.paperDim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onSingleTap)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if let notice = liveNotice {
                Text(notice)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.paper)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(PPColor.surfaceDark.opacity(0.84), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 64)
                    .accessibilityIdentifier("viewerLivePhotoNotice")
            }
        }
    }
}

private struct ViewerPage: View {
    let item: TimelineItem
    let timeline: TimelineSource
    let livePhotoViewing: any LivePhotoViewing
    let originals: (any OriginalAssetCoordinating)?
    var active = true
    var isOnline = true
    var onZoom: (Bool) -> Void = { _ in }
    var onSingleTap: () -> Void = {}
    var onPageStateChanged: (PageAssetState) -> Void = { _ in }
    var onActiveLivePhaseChanged: (LivePhotoPlaybackModel.Phase) -> Void = { _ in }
    var onActiveVideoPlayingChanged: (Bool) -> Void = { _ in }
    var onVideoPlayRequested: () -> Void = {}
    var onBindActiveHandlers: ((_ toggleLive: @escaping () -> Void, _ requestOriginal: @escaping (Bool) -> Void) -> Void)? = nil
    var onShowToast: (String) -> Void = { _ in }
    var onShareOriginal: () -> Void = {}
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var photoError: String?
    @State private var photoRejected = false
    @State private var positionRef = PlaybackPositionRef()
    @StateObject private var video: VideoPlaybackModel
    @StateObject private var livePhoto: LivePhotoPlaybackModel
    @StateObject private var assetModel: ViewerPageAssetModel

    init(
        item: TimelineItem,
        timeline: TimelineSource,
        rangeLoopback: any VideoRangeLoopbackProviding = NoopVideoRangeLoopbackProvider(),
        livePhotoViewing: any LivePhotoViewing = NoopLivePhotoViewing(),
        originals: (any OriginalAssetCoordinating)? = nil,
        active: Bool = true,
        isOnline: Bool = true,
        onZoom: @escaping (Bool) -> Void = { _ in },
        onSingleTap: @escaping () -> Void = {},
        onPageStateChanged: @escaping (PageAssetState) -> Void = { _ in },
        onActiveLivePhaseChanged: @escaping (LivePhotoPlaybackModel.Phase) -> Void = { _ in },
        onActiveVideoPlayingChanged: @escaping (Bool) -> Void = { _ in },
        onVideoPlayRequested: @escaping () -> Void = {},
        onBindActiveHandlers: ((_ toggleLive: @escaping () -> Void, _ requestOriginal: @escaping (Bool) -> Void) -> Void)? = nil,
        onShowToast: @escaping (String) -> Void = { _ in },
        onShareOriginal: @escaping () -> Void = {}
    ) {
        self.item = item
        self.timeline = timeline
        self.livePhotoViewing = livePhotoViewing
        self.originals = originals
        self.active = active
        self.isOnline = isOnline
        self.onZoom = onZoom
        self.onSingleTap = onSingleTap
        self.onPageStateChanged = onPageStateChanged
        self.onActiveLivePhaseChanged = onActiveLivePhaseChanged
        self.onActiveVideoPlayingChanged = onActiveVideoPlayingChanged
        self.onVideoPlayRequested = onVideoPlayRequested
        self.onBindActiveHandlers = onBindActiveHandlers
        self.onShowToast = onShowToast
        self.onShareOriginal = onShareOriginal
        _video = StateObject(wrappedValue: VideoPlaybackModel(item: item, timeline: timeline, rangeLoopback: rangeLoopback))
        _livePhoto = StateObject(wrappedValue: LivePhotoPlaybackModel(
            item: item,
            timeline: timeline,
            rangeLoopback: rangeLoopback,
            livePhotoViewing: livePhotoViewing,
            existingLocalOriginal: originals.map { coord in
                { target in await coord.existingLocalOriginal(for: target) }
            }
        ))
        _assetModel = StateObject(wrappedValue: ViewerPageAssetModel(item: item, originals: originals))
    }

    private var maxDisplayPixelSize: Int {
        max(1440, min(Int(1200 * displayScale), OriginalImageDecoder.maxDecodeEdgeCap))
    }

    private var isVideoReady: Bool {
        if case .ready = video.phase { return true }
        return false
    }

    private func bindActivePageCallbacksIfNeeded() {
        guard active else { return }
        onActiveLivePhaseChanged(livePhoto.phase)
        onActiveVideoPlayingChanged(item.isVideo && isVideoReady)
        onBindActiveHandlers?(
            { livePhoto.toggle(stillImage: assetModel.hdImage ?? image) },
            { liveIsOnline in triggerViewOriginal(isOnline: liveIsOnline) }
        )
    }

    var body: some View {
        Group {
            if item.isVideo { videoBody } else { photoBody }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            bindActivePageCallbacksIfNeeded()
        }
        .task(id: item.id) { await load() }
        .task(id: "\(item.id)-\(active)") {
            if active {
                bindActivePageCallbacksIfNeeded()
                await assetModel.activate(maxDisplayPixelSize: maxDisplayPixelSize)
            } else {
                assetModel.deactivate()
            }
        }
        .onChange(of: assetModel.state) { newState in
            onPageStateChanged(newState)
        }
        .onChange(of: livePhoto.phase) { newPhase in
            if active {
                onActiveLivePhaseChanged(newPhase)
            }
        }
        .onChange(of: video.phase) { newPhase in
            if active {
                if case .fetching = newPhase {
                    onVideoPlayRequested()
                }
                onActiveVideoPlayingChanged(item.isVideo && isVideoReady)
            }
        }
        .onChange(of: active) { now in
            if now {
                bindActivePageCallbacksIfNeeded()
            } else {
                video.stop()
                livePhoto.stop()
                assetModel.deactivate()
            }
        }
        .onDisappear {
            assetModel.deactivate()
        }
        .onChange(of: scenePhase) { phase in
            guard item.isVideo, active else { return }
            switch phase {
            case .background:
                video.handleDidEnterBackground(currentSeconds: positionRef.currentSeconds())
            case .active:
                Task { _ = await video.handleDidBecomeActive() }
            default:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .ppassNetworkPathChanged)) { _ in
            guard item.isVideo, active else { return }
            let isForeground = (scenePhase == .active)
            let seconds = positionRef.currentSeconds()
            Task { _ = await video.handleNetworkChanged(currentSeconds: seconds, isForeground: isForeground) }
        }
    }

    @ViewBuilder private var photoBody: some View {
        ViewerPhotoStageView(
            item: item,
            active: active,
            isOnline: isOnline,
            hasOriginalsCoordinator: originals != nil,
            previewImage: image,
            hdImage: assetModel.hdImage,
            photoError: photoError,
            photoRejected: photoRejected,
            pageState: assetModel.state,
            livePhase: livePhoto.phase,
            liveNotice: livePhoto.noticeText,
            liveIsPlaying: livePhoto.isPlaying,
            synthesizedLivePhoto: livePhoto.synthesizedLivePhoto,
            clipAsset: livePhoto.clipAsset,
            livePhotoViewing: livePhotoViewing,
            onZoom: onZoom,
            onSingleTap: {
                if livePhoto.isPlaying || livePhoto.phase == .loading {
                    livePhoto.stop(clearNotice: true)
                } else {
                    onSingleTap()
                }
            },
            onLongPressBegan: { stillImage in
                livePhoto.play(stillImage: stillImage, muted: true)
            },
            onLongPressEnded: {
                livePhoto.stop(clearNotice: true)
            },
            onLiveEnded: {
                livePhoto.onPlaybackEnded()
            },
            onLiveFailed: {
                livePhoto.onPlaybackFailed(showNotice: true)
            }
        )
    }

    private func triggerViewOriginal(isOnline currentOnline: Bool) {
        _ = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: assetModel,
            isOnline: currentOnline,
            maxDisplayPixelSize: maxDisplayPixelSize,
            onShowToast: onShowToast
        )
    }

    @ViewBuilder private var videoBody: some View {
        switch video.phase {
        case .fetching(let p):
            VStack(spacing: 12) {
                PPProgressBar(value: p, total: 1, tint: PPColor.paper, track: PPColor.paperDim.opacity(0.3)).frame(maxWidth: 220)
                Text(L.f("video_loading", Int(p * 100))).font(PPFont.body).foregroundStyle(PPColor.paperDim)
            }
        case .ready(let url):
            InlineVideo(
                url: url,
                asset: video.streamAsset,
                itemId: item.id,
                active: active,
                streamGeneration: video.streamGeneration,
                resumeAtSeconds: video.resumeAtSeconds,
                positionRef: positionRef,
                onRetry: video.retry,
                onShareOriginal: onShareOriginal
            )
            .padding(.top, MediaViewer.topOverlayBarHeight)
        case .cover, .noRoom, .failed:
            VideoCover(
                image: image,
                bytes: item.bytes,
                notice: coverNotice,
                onPlay: video.play,
                onBackgroundTap: onSingleTap
            )
        }
    }

    private var coverNotice: String? {
        switch video.phase {
        case .noRoom: return L.s("video_no_space")
        case .failed:
            if video.errorKind == .unsupportedCodec { return L.s("ios_video_unsupported_codec") }
            if video.errorKind == .network { return L.s("ios_video_stream_interrupted") }
            return L.s("video_failed")
        default: return nil
        }
    }

    private func load() async {
        do { image = try await timeline.thumbnail(item, large: true) } catch {
            AppLog.log("viewer 1440 thumb failed: \(LiveTimeline.category(error))")
            do { image = try await timeline.thumbnail(item, large: false) } catch {
                AppLog.log("viewer 256 thumb failed: \(LiveTimeline.category(error))")
                photoRejected = error is DesktopThumb.Rejection
                photoError = String(String(describing: error).prefix(160))
            }
        }
    }
}

struct VideoCover: View {
    let image: UIImage?
    let bytes: Int64?
    let notice: String?
    let onPlay: () -> Void
    var onBackgroundTap: () -> Void = {}

    static func playLabel(bytes: Int64?, locale: Locale = L.currentLocale) -> String {
        L.f("video_play_size", L.byteCount(max(bytes ?? 0, 0), locale: locale))
    }

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: onBackgroundTap)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 12) {
                Button(action: onPlay) {
                    Label(Self.playLabel(bytes: bytes), systemImage: "play.fill")
                        .frame(minHeight: PPSize.tapMin)
                }
                .buttonStyle(PPChipButtonStyle())
                if let notice {
                    Text(notice).font(PPFont.body).foregroundStyle(PPColor.paper).multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(PPColor.surfaceDark.opacity(0.8), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.horizontal, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// #847: 视频轨可解码性探测结果。
enum VideoTrackCodecSupport: Equatable, Sendable {
    /// 至少存在一条可解码且可播放的视频轨，或当前素材不含视频轨（如纯音频流）。
    case supported
    /// 存在至少一条视频轨，但全部视频轨均不可解码或不可播放（如合法 MP4 容器内的 VP9 / MPEG-2）。
    case unsupported
}

/// #847: 异步探测 `AVAsset` 视频轨在当前设备是否可解码/可播放。
protocol VideoTrackCodecProbing: Sendable {
    func probeVideoTrackSupport(for asset: AVAsset) async throws -> VideoTrackCodecSupport
}

struct AVFoundationVideoTrackCodecProbe: VideoTrackCodecProbing {
    func probeVideoTrackSupport(for asset: AVAsset) async throws -> VideoTrackCodecSupport {
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { return .supported }
        for track in videoTracks {
            try Task.checkCancellation()
            let (isDecodable, isPlayable) = try await track.load(.isDecodable, .isPlayable)
            if isDecodable && isPlayable {
                return .supported
            }
        }
        return .unsupported
    }
}

/// #156 / #847: 视频播放器状态控制器（强默认静音 + 错误分类 + 视频轨编码探测 + 防卡死转圈 + 断流/回前台续播 seek）。
@MainActor
final class InlineVideoPlayerController: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isMuted: Bool = true
    @Published private(set) var isBuffering: Bool = false
    @Published private(set) var playbackFailure: VideoPlaybackErrorKind?
    private(set) var lastSeekedSeconds: Double?

    private let trackCodecProbe: any VideoTrackCodecProbing
    private var loadedSignature: String?
    private var loadedItemId: String?
    private var loadedStreamGeneration: UInt64 = 0
    private var isPlaybackActive: Bool = false
    private var pendingSeekSeconds: Double?
    private var statusCancellable: AnyCancellable?
    private var timeControlCancellable: AnyCancellable?
    private var muteCancellable: AnyCancellable?
    private var failedObserver: NSObjectProtocol?
    private var codecProbeToken: UInt64 = 0
    private var lastCodecProbeTaskToken: UInt64 = 0
    private var codecProbeTask: Task<Void, Never>?
    private weak var probingItem: AVPlayerItem?
    private weak var verifiedSupportedItem: AVPlayerItem?

    init(trackCodecProbe: any VideoTrackCodecProbing = AVFoundationVideoTrackCodecProbe()) {
        self.trackCodecProbe = trackCodecProbe
    }

    var currentPlaybackSeconds: Double {
        if let time = player?.currentTime(), time.isValid, !time.isIndefinite, time.seconds.isFinite, time.seconds >= 0 {
            return time.seconds
        }
        return pendingSeekSeconds ?? lastSeekedSeconds ?? 0
    }

    deinit {
        codecProbeTask?.cancel()
        if let failedObserver {
            NotificationCenter.default.removeObserver(failedObserver)
        }
    }

    func prepare(
        url: URL,
        asset: AVURLAsset?,
        itemId: String,
        active: Bool,
        streamGeneration: UInt64 = 0,
        resumeAtSeconds: Double? = nil
    ) {
        let sig = "\(itemId)|\(url.absoluteString)|\(asset.map { ObjectIdentifier($0).hashValue } ?? 0)|gen=\(streamGeneration)"
        let itemChanged = loadedSignature != sig
        let isSameItemStreamRecovery = itemChanged && loadedItemId == itemId && streamGeneration != loadedStreamGeneration && streamGeneration > 0

        if player == nil {
            let p = AVPlayer()
            p.isMuted = true
            isMuted = true
            observePlayer(p)
            player = p
        }

        isPlaybackActive = active

        if itemChanged {
            cancelCodecProbe()
            verifiedSupportedItem = nil
            loadedSignature = sig
            loadedItemId = itemId
            loadedStreamGeneration = streamGeneration
            // 每次进入或切到新视频条目时强制从静音起播，禁止跨条目延续未静音状态；
            // 同条视频的后台/切网自动重连续播保持用户当前的静音选择。
            if !isSameItemStreamRecovery {
                resetMute()
            }
            playbackFailure = nil
            let playerItem = AVPlayerItem(asset: asset ?? AVURLAsset(url: url))
            observeItem(playerItem)
            player?.replaceCurrentItem(with: playerItem)
            if let target = resumeAtSeconds, target.isFinite, target > 0 {
                pendingSeekSeconds = target
                applySeek(to: target)
            } else {
                pendingSeekSeconds = nil
            }
        }

        if active {
            if playbackFailure == nil {
                player?.play()
                if !itemChanged, let currentItem = player?.currentItem, currentItem.status == .readyToPlay {
                    startCodecProbeIfNeeded(for: currentItem)
                }
            }
        } else {
            cancelCodecProbe()
            player?.pause()
        }
    }

    func handleActiveChange(_ active: Bool) {
        isPlaybackActive = active
        if !active {
            cancelCodecProbe()
            player?.pause()
            resetMute()
        } else {
            // 重新滑回该视频条目同样强制复位为静音起播。
            resetMute()
            if playbackFailure == nil {
                player?.play()
                if let currentItem = player?.currentItem, currentItem.status == .readyToPlay {
                    startCodecProbeIfNeeded(for: currentItem)
                }
            }
        }
    }

    func resetMute() {
        isMuted = true
        player?.isMuted = true
    }

    func toggleMute() {
        let next = !isMuted
        isMuted = next
        player?.isMuted = next
    }

    func pause() {
        isPlaybackActive = false
        cancelCodecProbe()
        player?.pause()
        resetMute()
    }

    func pauseForBackground() {
        isPlaybackActive = false
        cancelCodecProbe()
        player?.pause()
    }

    func handleDidBecomeActive(isPageActive: Bool) {
        isPlaybackActive = isPageActive
        guard isPageActive, playbackFailure == nil,
              let currentItem = player?.currentItem, currentItem.status == .readyToPlay else {
            return
        }
        startCodecProbeIfNeeded(for: currentItem)
    }

    /// 供单测确定性等待在途视频轨编码探测结束（避免 sleep 轮询）。
    func waitForPendingCodecProbe() async {
        if let running = codecProbeTask {
            await running.value
        }
    }

    func handleItemStatusChange(_ status: AVPlayerItem.Status, for item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        if status == .failed {
            handleItemError(item.error)
        } else if status == .readyToPlay {
            isBuffering = false
            if let target = pendingSeekSeconds {
                pendingSeekSeconds = nil
                applySeek(to: target)
            }
            startCodecProbeIfNeeded(for: item)
        }
    }

    private func applySeek(to seconds: Double) {
        lastSeekedSeconds = seconds
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func cancelCodecProbe() {
        codecProbeToken &+= 1
        codecProbeTask?.cancel()
        probingItem = nil
    }

    private func startCodecProbeIfNeeded(for item: AVPlayerItem) {
        guard isPlaybackActive,
              playbackFailure == nil,
              player?.currentItem === item,
              verifiedSupportedItem !== item else {
            return
        }
        if probingItem === item, codecProbeTask != nil {
            return
        }

        cancelCodecProbe()
        let token = codecProbeToken
        let asset = item.asset
        let probe = trackCodecProbe
        probingItem = item
        lastCodecProbeTaskToken = token

        codecProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.lastCodecProbeTaskToken == token {
                    self.codecProbeTask = nil
                }
                if self.codecProbeToken == token {
                    self.probingItem = nil
                }
            }
            do {
                let support = try await probe.probeVideoTrackSupport(for: asset)
                guard !Task.isCancelled,
                      self.codecProbeToken == token,
                      self.isPlaybackActive,
                      self.player?.currentItem === item,
                      self.playbackFailure == nil else {
                    return
                }
                switch support {
                case .supported:
                    self.verifiedSupportedItem = item
                case .unsupported:
                    self.markUnsupportedTrackCodec()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.codecProbeToken == token,
                      self.isPlaybackActive,
                      self.player?.currentItem === item,
                      self.playbackFailure == nil else {
                    return
                }
                if VideoPlaybackErrorClassifier.classify(error) == .unsupportedCodec {
                    self.markUnsupportedTrackCodec()
                }
            }
        }
    }

    private func markUnsupportedTrackCodec() {
        isBuffering = false
        playbackFailure = .unsupportedCodec
        player?.pause()
        AppLog.log("viewer video unsupported track codec")
    }

    private func observePlayer(_ p: AVPlayer) {
        timeControlCancellable = p.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                if self.playbackFailure != nil {
                    self.isBuffering = false
                    return
                }
                self.isBuffering = (status == .waitingToPlayAtSpecifiedRate)
            }
        muteCancellable = p.publisher(for: \.isMuted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] muted in
                guard let self, self.isMuted != muted else { return }
                self.isMuted = muted
            }
    }

    private func observeItem(_ item: AVPlayerItem) {
        if let failedObserver {
            NotificationCenter.default.removeObserver(failedObserver)
            self.failedObserver = nil
        }
        statusCancellable = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                self?.handleItemStatusChange(status, for: item)
            }
        failedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, self.player?.currentItem === item else { return }
                self.handleItemError(err ?? item.error)
            }
        }
    }

    func handleItemError(_ error: Error?) {
        isBuffering = false
        let kind = VideoPlaybackErrorClassifier.classify(error)
        guard kind != .cancelled else { return }
        cancelCodecProbe()
        playbackFailure = kind
        player?.pause()
        AppLog.log("viewer video item failed kind=\(kind)")
    }
}

/// 供布局回归测试读取真实托管渲染出的 `#viewerVideoMuteButton` 全局坐标。
struct InlineVideoMuteButtonFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// 系统播放器；播放器实例只建一次（直接在 body 里 `AVPlayer(url:)` 会在每次刷新时重建），
/// 显式使用 `.resizeAspect` 铺满可用画幅，避免竖屏视频被限制在固定横框内。
struct InlineVideo: View {
    /// 避让 `AVPlayerViewController` 顶部系统控制栏（左上全屏/隔空播放 + 右上系统音量/静音圆形控件，
    /// 实测在 390×844 上占顶栏内约 6–52pt 高度），避免控制栏展开时 `#viewerVideoMuteButton` 与系统控件重叠。
    static let muteButtonTopInset: CGFloat = 68

    static func muteButtonAccessibilityLabel(isMuted: Bool) -> String {
        L.s(isMuted ? "ios_video_unmute" : "ios_video_mute")
    }

    let url: URL
    var asset: AVURLAsset? = nil
    var itemId: String = ""
    var active: Bool = true
    var streamGeneration: UInt64 = 0
    var resumeAtSeconds: Double? = nil
    var positionRef: PlaybackPositionRef? = nil
    var onRetry: (() -> Void)? = nil
    var onShareOriginal: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var controller: InlineVideoPlayerController

    init(
        url: URL,
        asset: AVURLAsset? = nil,
        itemId: String = "",
        active: Bool = true,
        streamGeneration: UInt64 = 0,
        resumeAtSeconds: Double? = nil,
        positionRef: PlaybackPositionRef? = nil,
        onRetry: (() -> Void)? = nil,
        onShareOriginal: (() -> Void)? = nil,
        trackCodecProbe: any VideoTrackCodecProbing = AVFoundationVideoTrackCodecProbe()
    ) {
        self.url = url
        self.asset = asset
        self.itemId = itemId
        self.active = active
        self.streamGeneration = streamGeneration
        self.resumeAtSeconds = resumeAtSeconds
        self.positionRef = positionRef
        self.onRetry = onRetry
        self.onShareOriginal = onShareOriginal
        _controller = StateObject(wrappedValue: InlineVideoPlayerController(trackCodecProbe: trackCodecProbe))
    }

    struct StreamPresentationSnapshot: Equatable {
        let url: URL
        let asset: AVURLAsset?
        let itemId: String
        let active: Bool
        let streamGeneration: UInt64
        let resumeAtSeconds: Double?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.url == rhs.url &&
            lhs.asset === rhs.asset &&
            lhs.itemId == rhs.itemId &&
            lhs.streamGeneration == rhs.streamGeneration &&
            lhs.resumeAtSeconds == rhs.resumeAtSeconds
        }
    }

    var presentationSnapshot: StreamPresentationSnapshot {
        StreamPresentationSnapshot(
            url: url,
            asset: asset,
            itemId: itemId,
            active: active,
            streamGeneration: streamGeneration,
            resumeAtSeconds: resumeAtSeconds
        )
    }

    @MainActor
    static func applyPresentation(_ snapshot: StreamPresentationSnapshot, to controller: InlineVideoPlayerController) {
        controller.prepare(
            url: snapshot.url,
            asset: snapshot.asset,
            itemId: snapshot.itemId,
            active: snapshot.active,
            streamGeneration: snapshot.streamGeneration,
            resumeAtSeconds: snapshot.resumeAtSeconds
        )
    }

    var body: some View {
        ZStack {
            InlinePlayerController(player: controller.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if controller.isBuffering && controller.playbackFailure == nil {
                ProgressView()
                    .tint(PPColor.paper)
                    .padding(12)
                    .background(PPColor.surfaceDark.opacity(0.72), in: Circle())
                    .accessibilityIdentifier("viewerVideoBuffering")
            }

            if let failure = controller.playbackFailure {
                videoErrorOverlay(failure)
            }
        }
        .overlay(alignment: .topTrailing) {
            if controller.playbackFailure == nil {
                Button {
                    controller.toggleMute()
                } label: {
                    Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(PPFont.iconAction)
                        .foregroundStyle(PPColor.paper)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(PPColor.surfaceDark.opacity(0.72), in: Circle())
                        .overlay(Circle().stroke(PPColor.paper.opacity(0.24), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: InlineVideoMuteButtonFrameKey.self, value: geo.frame(in: .global))
                    }
                )
                .padding(.trailing, PPUI.Layout.photosGutter)
                .padding(.top, Self.muteButtonTopInset)
                .accessibilityLabel(Self.muteButtonAccessibilityLabel(isMuted: controller.isMuted))
                .accessibilityIdentifier("viewerVideoMuteButton")
            }
        }
        .onAppear {
            positionRef?.readCurrentSeconds = { [weak controller] in controller?.currentPlaybackSeconds ?? 0 }
            Self.applyPresentation(presentationSnapshot, to: controller)
        }
        .onChange(of: presentationSnapshot) { next in
            // 仅从同一会话快照 `next` 读取 url / asset / itemId / active / streamGeneration / resumeAtSeconds，
            // 彻底避免单参数 onChange 捕获切网前的旧 asset 或旧 seek 位置。
            Self.applyPresentation(next, to: controller)
        }
        .onChange(of: itemId) { _ in
            controller.resetMute()
        }
        .onChange(of: active) { now in
            controller.handleActiveChange(now)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                _ = positionRef?.currentSeconds()
                controller.pauseForBackground()
            } else if phase == .active {
                controller.handleDidBecomeActive(isPageActive: active)
            }
        }
        .onDisappear {
            _ = positionRef?.currentSeconds()
            positionRef?.readCurrentSeconds = nil
            controller.pause()
        }
    }

    @ViewBuilder
    private func videoErrorOverlay(_ failure: VideoPlaybackErrorKind) -> some View {
        InlineVideoErrorCard(
            failure: failure,
            onRetry: onRetry,
            onShareOriginal: onShareOriginal
        )
    }
}

struct InlineVideoErrorCard: View {
    struct Presentation: Equatable {
        let message: String
        let actionTitle: String?
        let actionIdentifier: String?
    }

    let failure: VideoPlaybackErrorKind
    let onRetry: (() -> Void)?
    let onShareOriginal: (() -> Void)?

    static func presentation(
        for failure: VideoPlaybackErrorKind,
        hasRetry: Bool,
        hasShareOriginal: Bool
    ) -> Presentation {
        let message = L.s(
            failure == .unsupportedCodec
                ? "ios_video_unsupported_codec"
                : (failure == .network ? "ios_video_stream_interrupted" : "video_failed")
        )
        if failure == .unsupportedCodec, hasShareOriginal {
            return Presentation(
                message: message,
                actionTitle: L.s("ios_video_share_original"),
                actionIdentifier: "viewerVideoShareOriginalButton"
            )
        }
        if failure != .unsupportedCodec, hasRetry {
            return Presentation(
                message: message,
                actionTitle: L.s("try_again"),
                actionIdentifier: "viewerVideoRetryButton"
            )
        }
        return Presentation(message: message, actionTitle: nil, actionIdentifier: nil)
    }

    var body: some View {
        let p = Self.presentation(for: failure, hasRetry: onRetry != nil, hasShareOriginal: onShareOriginal != nil)
        VStack(spacing: 12) {
            Text(p.message)
                .font(PPFont.body)
                .foregroundStyle(PPColor.paper)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("viewerVideoErrorMessage")

            if failure == .unsupportedCodec, let onShareOriginal, let actionTitle = p.actionTitle {
                Button(action: onShareOriginal) {
                    Label(actionTitle, systemImage: "square.and.arrow.up")
                }
                .buttonStyle(PPChipButtonStyle())
                .accessibilityIdentifier(p.actionIdentifier ?? "viewerVideoShareOriginalButton")
            } else if let onRetry, let actionTitle = p.actionTitle {
                Button(actionTitle, action: onRetry)
                    .buttonStyle(PPChipButtonStyle())
                    .accessibilityIdentifier(p.actionIdentifier ?? "viewerVideoRetryButton")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .background(PPColor.surfaceDark.opacity(0.88), in: RoundedRectangle(cornerRadius: PPRadius.control, style: .continuous))
        .padding(.horizontal, 24)
        .accessibilityIdentifier("viewerVideoErrorOverlay")
    }
}

/// 非 Apple 实况或无法合成 `PHLivePhoto` 时的静音片段叠层播放（播完或失败即刻退出，不留黑帧）。
private struct MutedMotionClipOverlay: UIViewRepresentable {
    let url: URL
    let asset: AVURLAsset?
    let onEnded: () -> Void
    let onFailed: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEnded: onEnded, onFailed: onFailed)
    }

    func makeUIView(context: Context) -> ClipPlayerView {
        let view = ClipPlayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .clear
        context.coordinator.attach(url: url, asset: asset, to: view)
        return view
    }

    func updateUIView(_ view: ClipPlayerView, context: Context) {
        context.coordinator.onEnded = onEnded
        context.coordinator.onFailed = onFailed
        context.coordinator.attachIfNeeded(url: url, asset: asset, to: view)
    }

    static func dismantleUIView(_ view: ClipPlayerView, coordinator: Coordinator) {
        coordinator.teardown(view: view)
    }

    final class ClipPlayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator: NSObject {
        var onEnded: () -> Void
        var onFailed: () -> Void
        private var currentURL: URL?
        private var player: AVPlayer?
        private var endObserver: NSObjectProtocol?
        private var failObserver: NSObjectProtocol?
        private var statusObserver: NSKeyValueObservation?

        init(onEnded: @escaping () -> Void, onFailed: @escaping () -> Void) {
            self.onEnded = onEnded
            self.onFailed = onFailed
        }

        func attachIfNeeded(url: URL, asset: AVURLAsset?, to view: ClipPlayerView) {
            guard currentURL != url else { return }
            attach(url: url, asset: asset, to: view)
        }

        func attach(url: URL, asset: AVURLAsset?, to view: ClipPlayerView) {
            teardownObservers()
            currentURL = url
            let item = AVPlayerItem(asset: asset ?? AVURLAsset(url: url))
            let p = AVPlayer(playerItem: item)
            p.isMuted = true
            p.actionAtItemEnd = .pause
            player = p
            view.playerLayer.player = p

            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                self?.onEnded()
            }
            failObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                self?.onFailed()
            }
            statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                if item.status == .failed {
                    DispatchQueue.main.async { self?.onFailed() }
                }
            }
            p.play()
        }

        func teardown(view: ClipPlayerView) {
            teardownObservers()
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            view.playerLayer.player = nil
        }

        private func teardownObservers() {
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
            endObserver = nil
            failObserver = nil
            statusObserver?.invalidate()
            statusObserver = nil
        }
    }
}

private struct InlinePlayerController: UIViewControllerRepresentable {
    let player: AVPlayer?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.videoGravity = .resizeAspect
        controller.showsPlaybackControls = true
        controller.view.backgroundColor = .clear
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        controller.videoGravity = .resizeAspect
        if controller.player !== player {
            controller.player = player
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player?.pause()
        controller.player = nil
    }
}

extension URL: Identifiable { public var id: String { absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ZoomableImage: UIViewRepresentable {
    static let livePhotoLongPressDuration: TimeInterval = 0.2
    static let livePhotoLongPressGestureName = "ppass.zoomable.livephoto.longpress"
    static let singleTapGestureName = "ppass.zoomable.singletap"
    static let doubleTapGestureName = "ppass.zoomable.doubletap"

    static func fireLightImpact() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
    }

    let image: UIImage
    var onZoom: (Bool) -> Void
    var originalFileURL: URL? = nil
    var active: Bool = true
    var supportsLongPressPlayback: Bool = false
    var onSingleTap: () -> Void = {}
    var onLongPressBegan: () -> Void = {}
    var onLongPressEnded: () -> Void = {}
    var onLongPressHaptic: () -> Void = { ZoomableImage.fireLightImpact() }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = FitScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.backgroundColor = .clear
        scroll.isScrollEnabled = false
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.isUserInteractionEnabled = true
        let detail = UIImageView()
        detail.contentMode = .scaleToFill
        detail.isUserInteractionEnabled = false
        detail.isHidden = true
        view.addSubview(detail)
        scroll.addSubview(view)
        context.coordinator.scrollView = scroll
        context.coordinator.imageView = view
        context.coordinator.detailImageView = detail

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.name = Self.doubleTapGestureName
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap(_:)))
        singleTap.name = Self.singleTapGestureName
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)

        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.name = Self.livePhotoLongPressGestureName
        longPress.minimumPressDuration = Self.livePhotoLongPressDuration
        longPress.allowableMovement = 12
        longPress.delegate = context.coordinator
        scroll.addGestureRecognizer(longPress)
        context.coordinator.longPressRecognizer = longPress
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scroll.setNeedsLayout()
        }
        if !active {
            context.coordinator.resetForInactivePage(in: scroll)
            return
        }
        if !supportsLongPressPlayback {
            let endedLongPress = context.coordinator.consumeActiveLongPressWithoutCallback()
            if endedLongPress {
                DispatchQueue.main.async {
                    onLongPressEnded()
                }
            }
        }
        if originalFileURL == nil || scroll.zoomScale <= 1.05 {
            context.coordinator.clearZoomDetail()
        } else if context.coordinator.lastDecodedURL != originalFileURL {
            context.coordinator.scheduleZoomDetailDecode(in: scroll)
        }
    }

    /// 未缩放时让图片视图始终等于可视区（首次布局 / 旋转后才有真实尺寸，不能在 make/update 里一次性设）。
    final class FitScrollView: UIScrollView {
        override func layoutSubviews() {
            super.layoutSubviews()
            guard zoomScale == 1, let view = subviews.first else { return }
            view.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomableImage
        weak var scrollView: UIScrollView?
        var imageView: UIImageView?
        var detailImageView: UIImageView?
        weak var longPressRecognizer: UILongPressGestureRecognizer?
        var lastDecodedURL: URL?
        private var detailTask: Task<Void, Never>?
        private var longPressActive = false
        private var isResetting = false

        init(parent: ZoomableImage) {
            self.parent = parent
        }

        deinit {
            detailTask?.cancel()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === longPressRecognizer {
                guard parent.supportsLongPressPlayback, parent.active else { return false }
                let scale = scrollView?.zoomScale ?? 1
                return scale <= 1.01
            }
            return true
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard parent.supportsLongPressPlayback,
                      parent.active,
                      (scrollView?.zoomScale ?? 1) <= 1.01
                else { return }
                longPressActive = true
                parent.onLongPressHaptic()
                parent.onLongPressBegan()
            case .ended, .cancelled, .failed:
                endLongPressIfNeeded()
            default:
                break
            }
        }

        func endLongPressIfNeeded() {
            guard longPressActive else { return }
            longPressActive = false
            parent.onLongPressEnded()
        }

        func consumeActiveLongPressWithoutCallback() -> Bool {
            guard longPressActive else { return false }
            longPressActive = false
            return true
        }

        func resetForInactivePage(in scroll: UIScrollView) {
            let hadLongPress = consumeActiveLongPressWithoutCallback()
            if let lp = longPressRecognizer, lp.state == .began || lp.state == .changed {
                lp.isEnabled = false
                lp.isEnabled = true
            }
            clearZoomDetail()
            let wasZoomed = scroll.zoomScale > 1.01
            if scroll.zoomScale != 1 || scroll.isScrollEnabled || scroll.contentOffset != .zero {
                isResetting = true
                defer { isResetting = false }
                scroll.setZoomScale(1, animated: false)
                scroll.contentOffset = .zero
                scroll.isScrollEnabled = false
            }
            if hadLongPress || wasZoomed {
                DispatchQueue.main.async { [parent] in
                    if hadLongPress { parent.onLongPressEnded() }
                    if wasZoomed { parent.onZoom(false) }
                }
            }
        }

        func clearZoomDetail() {
            detailTask?.cancel()
            detailTask = nil
            lastDecodedURL = nil
            detailImageView?.image = nil
            detailImageView?.isHidden = true
        }

        func scheduleZoomDetailDecode(in scroll: UIScrollView) {
            guard parent.active,
                  scroll.zoomScale > 1.05,
                  let fileURL = parent.originalFileURL,
                  let imageView,
                  let baseImage = imageView.image,
                  baseImage.size.width > 0,
                  baseImage.size.height > 0,
                  imageView.bounds.width > 0,
                  imageView.bounds.height > 0
            else {
                clearZoomDetail()
                return
            }

            let imageRect = AVMakeRect(aspectRatio: baseImage.size, insideRect: imageView.bounds)
            guard imageRect.width > 0, imageRect.height > 0 else { return }
            let visibleInView = scroll.convert(scroll.bounds, to: imageView).intersection(imageRect)
            guard !visibleInView.isNull, visibleInView.width > 1, visibleInView.height > 1 else { return }

            let normalized = CGRect(
                x: (visibleInView.minX - imageRect.minX) / imageRect.width,
                y: (visibleInView.minY - imageRect.minY) / imageRect.height,
                width: visibleInView.width / imageRect.width,
                height: visibleInView.height / imageRect.height
            )
            let screenScale = scroll.window?.windowScene?.screen.scale ?? UIScreen.main.scale
            let viewportPx = CGSize(
                width: scroll.bounds.width * screenScale,
                height: scroll.bounds.height * screenScale
            )

            detailTask?.cancel()
            lastDecodedURL = fileURL
            detailTask = Task { @MainActor [weak self, weak scroll] in
                let decoded = await Task.detached(priority: .userInitiated) {
                    OriginalImageDecoder.decodeVisibleRegion(
                        url: fileURL,
                        normalizedRect: normalized,
                        targetViewportPixelSize: viewportPx
                    )
                }.value
                guard !Task.isCancelled,
                      let self,
                      let scroll,
                      self.parent.active,
                      scroll.zoomScale > 1.05,
                      self.parent.originalFileURL == fileURL,
                      let detail = self.detailImageView
                else { return }
                if let decoded {
                    detail.frame = visibleInView
                    detail.image = decoded
                    detail.isHidden = false
                }
            }
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let zoomed = scrollView.zoomScale > 1.01
            // 未放大时关掉内部平移：否则 UIScrollView 的手势会吞掉横向拖动，外层翻页就跟不上手指。
            scrollView.isScrollEnabled = zoomed
            if zoomed {
                endLongPressIfNeeded()
            }
            if scrollView.zoomScale <= 1.05 {
                clearZoomDetail()
            }
            if !isResetting {
                parent.onZoom(zoomed)
            }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            if scale > 1.05 {
                scheduleZoomDetailDecode(in: scrollView)
            } else {
                clearZoomDetail()
            }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate && scrollView.zoomScale > 1.05 {
                scheduleZoomDetailDecode(in: scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if scrollView.zoomScale > 1.05 {
                scheduleZoomDetailDecode(in: scrollView)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func singleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            parent.onSingleTap()
        }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let scroll = g.view as? UIScrollView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: imageView)
                let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
                scroll.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}

struct ViewerAutoAdvanceTarget: Equatable {
    let targetIndex: Int
    let navigationDirection: Int
}

struct ViewerRemovalToken: Equatable {
    let assetId: String
    let startIndex: Int
    let navigationGeneration: UInt64
}

struct ViewerPendingAutoAdvance: Equatable {
    let token: ViewerRemovalToken
    let itemIds: [String]
}

final class ViewerState: ObservableObject {
    @Published var index: Int
    /// 最近一次浏览翻页方向（`+1` 向后/更早，`-1` 向前/更新），默认 `+1`。
    @Published var browseDirection: Int = 1
    @Published var zoomed = false
    @Published var isOnline: Bool
    @Published var chromeVisible = true
    @Published var activeLivePhase: LivePhotoPlaybackModel.Phase = .still
    @Published var activeVideoPlaying = false
    @Published var toast: String?
    @Published private(set) var navigationGeneration: UInt64 = 0
    @Published private(set) var isUserTransitioning = false
    private(set) var pendingAutoAdvance: ViewerPendingAutoAdvance?
    var toggleActiveLivePhoto: (() -> Void)?
    var requestActiveOriginal: ((Bool) -> Void)?

    init(index: Int, isOnline: Bool = true, browseDirection: Int = 1) {
        self.index = index
        self.isOnline = isOnline
        self.browseDirection = browseDirection < 0 ? -1 : 1
    }

    /// 活跃视频播放态始终展示顶栏，避免返回键与「···」菜单被播放器吞掉点击后无法召回。
    var showsTopChrome: Bool {
        chromeVisible || activeVideoPlaying
    }

    /// 活跃视频播放态自动隐藏底栏信息条，把底部空间 100% 让给系统原生视频播控与进度条。
    func showsBottomChrome(isCurrentVideo: Bool) -> Bool {
        chromeVisible && !(isCurrentVideo && activeVideoPlaying)
    }

    func setActiveVideoPlaying(_ playing: Bool) {
        activeVideoPlaying = playing
        if playing, !chromeVisible {
            chromeVisible = true
        }
    }

    func toggleChrome() {
        guard !activeVideoPlaying else {
            chromeVisible = true
            return
        }
        chromeVisible.toggle()
    }

    func beginRemovalToken(assetId: String) -> ViewerRemovalToken {
        ViewerRemovalToken(
            assetId: assetId,
            startIndex: index,
            navigationGeneration: navigationGeneration
        )
    }

    func beginUserTransition() {
        isUserTransitioning = true
    }

    func finishUserTransition(completed: Bool, landedIndex: Int?, count: Int) {
        isUserTransitioning = false
        if completed, let landedIndex, count > 0 {
            let safeIndex = min(max(landedIndex, 0), count - 1)
            pendingAutoAdvance = nil
            if safeIndex > index {
                browseDirection = 1
            } else if safeIndex < index {
                browseDirection = -1
            }
            navigationGeneration &+= 1
            zoomed = false
            activeLivePhase = .still
            setActiveVideoPlaying(false)
            index = safeIndex
            return
        }
        if !completed, let pending = pendingAutoAdvance {
            pendingAutoAdvance = nil
            _ = applyRemovalAutoAdvance(token: pending.token, itemIds: pending.itemIds)
        }
    }

    func recordUserNavigation(to nextIndex: Int) {
        finishUserTransition(completed: true, landedIndex: nextIndex, count: max(nextIndex + 1, index + 1))
    }

    /// 当程序翻页动画被打断（`finished == false`）时，以当前实际显示的页码核对并同步状态（保持 `chromeVisible` 不变）。
    func reconcileDisplayedIndex(_ displayedIndex: Int, count: Int) {
        guard count > 0 else { return }
        let safeIndex = min(max(displayedIndex, 0), count - 1)
        guard index != safeIndex else { return }
        navigationGeneration &+= 1
        zoomed = false
        activeLivePhase = .still
        setActiveVideoPlaying(false)
        index = safeIndex
    }

    /// 计算移除当前项后的顺向自动翻页目标：
    /// 列表仅剩 1 张返回 nil 停原地；触达首/尾边界时向反方向退 1 张；其余沿当前 `browseDirection` 滑向下一张。
    static func nextIndexAfterRemoval(
        currentIndex: Int,
        count: Int,
        browseDirection: Int
    ) -> ViewerAutoAdvanceTarget? {
        guard count > 1 else { return nil }
        let safeIndex = min(max(currentIndex, 0), count - 1)
        let dir = browseDirection < 0 ? -1 : 1
        let preferred = safeIndex + dir
        if preferred >= 0 && preferred < count {
            return ViewerAutoAdvanceTarget(targetIndex: preferred, navigationDirection: dir)
        }
        let fallbackDir = -dir
        let fallback = safeIndex + fallbackDir
        guard fallback >= 0 && fallback < count else { return nil }
        return ViewerAutoAdvanceTarget(targetIndex: fallback, navigationDirection: fallbackDir)
    }

    /// 原子校验当前资产身份与翻页代次，若正处于用户手势翻页中则挂起，待手势落定后再由主协调器串行决策。
    @discardableResult
    func completeRemovalAndAdvance(
        token: ViewerRemovalToken,
        itemIds: [String]
    ) -> ViewerAutoAdvanceTarget? {
        guard !itemIds.isEmpty else { return nil }
        guard index >= 0 && index < itemIds.count else {
            index = min(max(index, 0), itemIds.count - 1)
            return nil
        }
        guard token.navigationGeneration == navigationGeneration,
              itemIds[index] == token.assetId else {
            return nil
        }
        if isUserTransitioning {
            pendingAutoAdvance = ViewerPendingAutoAdvance(token: token, itemIds: itemIds)
            return nil
        }
        return applyRemovalAutoAdvance(token: token, itemIds: itemIds)
    }

    @discardableResult
    private func applyRemovalAutoAdvance(
        token: ViewerRemovalToken,
        itemIds: [String]
    ) -> ViewerAutoAdvanceTarget? {
        guard !itemIds.isEmpty,
              index >= 0 && index < itemIds.count,
              token.navigationGeneration == navigationGeneration,
              itemIds[index] == token.assetId else {
            return nil
        }
        guard let target = Self.nextIndexAfterRemoval(
            currentIndex: index,
            count: itemIds.count,
            browseDirection: browseDirection
        ) else {
            return nil
        }
        browseDirection = target.navigationDirection
        zoomed = false
        activeLivePhase = .still
        activeVideoPlaying = false
        navigationGeneration &+= 1
        index = target.targetIndex
        return target
    }

    /// 在保留当前 `chromeVisible` 沉浸状态的前提下，按浏览方向自动推进至相邻下一张。
    @discardableResult
    func advanceAfterRemoval(count: Int) -> ViewerAutoAdvanceTarget? {
        guard !isUserTransitioning else { return nil }
        guard let target = Self.nextIndexAfterRemoval(
            currentIndex: index,
            count: count,
            browseDirection: browseDirection
        ) else {
            return nil
        }
        browseDirection = target.navigationDirection
        zoomed = false
        activeLivePhase = .still
        activeVideoPlaying = false
        navigationGeneration &+= 1
        index = target.targetIndex
        return target
    }
}

private struct PageSlot: View {
    @ObservedObject var state: ViewerState
    let index: Int
    let item: TimelineItem
    let timeline: TimelineSource
    let rangeLoopback: any VideoRangeLoopbackProviding
    let livePhotoViewing: any LivePhotoViewing
    let originals: (any OriginalAssetCoordinating)?
    let onPageStateChanged: (PageAssetState) -> Void
    let onShowToast: (String) -> Void
    let onShareOriginal: () -> Void

    var body: some View {
        ViewerPage(
            item: item,
            timeline: timeline,
            rangeLoopback: rangeLoopback,
            livePhotoViewing: livePhotoViewing,
            originals: originals,
            active: state.index == index,
            isOnline: state.isOnline,
            onZoom: { if state.index == index { state.zoomed = $0 } },
            onSingleTap: { if state.index == index { state.toggleChrome() } },
            onPageStateChanged: onPageStateChanged,
            onActiveLivePhaseChanged: { phase in
                if state.index == index {
                    state.activeLivePhase = phase
                }
            },
            onActiveVideoPlayingChanged: { playing in
                if state.index == index {
                    state.setActiveVideoPlaying(playing)
                }
            },
            onVideoPlayRequested: {
                if state.index == index {
                    state.chromeVisible = true
                }
            },
            onBindActiveHandlers: { toggleLive, requestOriginal in
                if state.index == index {
                    state.toggleActiveLivePhoto = toggleLive
                    state.requestActiveOriginal = requestOriginal
                }
            },
            onShowToast: onShowToast,
            onShareOriginal: onShareOriginal
        )
    }
}

final class IndexedHost: UIHostingController<AnyView> {
    var pageIndex = 0
}

struct PageViewer: UIViewControllerRepresentable {
    let count: Int
    @ObservedObject var state: ViewerState
    let page: (Int) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let vc = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                      options: [.interPageSpacing: 20])
        vc.dataSource = context.coordinator
        vc.delegate = context.coordinator
        vc.view.backgroundColor = .clear
        context.coordinator.pager = vc
        if count > 0 {
            let initialIndex = min(max(state.index, 0), count - 1)
            vc.setViewControllers([context.coordinator.controller(initialIndex)], direction: .forward, animated: false)
        }
        return vc
    }

    func updateUIViewController(_ vc: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        // 放大时关掉系统翻页的横向滚动，手势归缩放视图。
        for case let scroll as UIScrollView in vc.view.subviews { scroll.isScrollEnabled = !state.zoomed }
        context.coordinator.syncProgrammaticPageIfNeeded(on: vc)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageViewer
        weak var pager: UIPageViewController?
        private var nextProgrammaticToken: UInt64 = 0
        var activeProgrammaticToken: UInt64?
        var activeProgrammaticTarget: Int?
        var performSetViewControllers: (
            UIPageViewController,
            [UIViewController],
            UIPageViewController.NavigationDirection,
            Bool,
            @escaping (Bool) -> Void
        ) -> Void = { vc, controllers, direction, animated, completion in
            vc.setViewControllers(controllers, direction: direction, animated: animated, completion: completion)
        }
        /// 页控制器按序号复用：每次滑动都新建会丢掉页内状态（视频进度 / 缩放），表现为「滑回来又从头加载」。
        private var hosts: [Int: IndexedHost] = [:]
        init(_ parent: PageViewer) { self.parent = parent }

        func controller(_ i: Int) -> UIViewController {
            if let hit = hosts[i] { return hit }
            let host = IndexedHost(rootView: parent.page(i))
            host.pageIndex = i
            host.view.backgroundColor = .clear
            hosts[i] = host
            return host
        }

        func trim(around i: Int) {
            for key in hosts.keys where abs(key - i) > 2 { hosts[key] = nil }
        }

        func syncProgrammaticPageIfNeeded(on vc: UIPageViewController) {
            guard parent.count > 0, !parent.state.isUserTransitioning else { return }
            guard activeProgrammaticToken == nil else { return }
            let targetIndex = min(max(parent.state.index, 0), parent.count - 1)
            let currentDisplayed = (vc.viewControllers?.first as? IndexedHost)?.pageIndex
            if currentDisplayed == targetIndex {
                return
            }
            nextProgrammaticToken &+= 1
            let token = nextProgrammaticToken
            activeProgrammaticToken = token
            activeProgrammaticTarget = targetIndex
            let direction: UIPageViewController.NavigationDirection =
                (currentDisplayed ?? targetIndex) <= targetIndex ? .forward : .reverse
            let nextVC = controller(targetIndex)
            let shouldAnimate = vc.view.window != nil
            performSetViewControllers(vc, [nextVC], direction, shouldAnimate) { [weak self, weak vc] finished in
                guard let self, let vc else { return }
                self.handleProgrammaticTransitionCompletion(token: token, finished: finished, on: vc)
            }
        }

        func handleProgrammaticTransitionCompletion(
            token: UInt64,
            finished: Bool,
            on vc: UIPageViewController
        ) {
            guard activeProgrammaticToken == token else { return }
            activeProgrammaticToken = nil
            activeProgrammaticTarget = nil
            guard parent.count > 0 else { return }
            let desiredIndex = min(max(parent.state.index, 0), parent.count - 1)
            let displayedIndex = (vc.viewControllers?.first as? IndexedHost)?.pageIndex
            if finished {
                let anchor = displayedIndex ?? desiredIndex
                trim(around: anchor)
                if desiredIndex != displayedIndex {
                    syncProgrammaticPageIfNeeded(on: vc)
                }
                return
            }
            if let displayedIndex {
                let clampedDisplayed = min(max(displayedIndex, 0), parent.count - 1)
                if parent.state.index != clampedDisplayed {
                    parent.state.reconcileDisplayedIndex(clampedDisplayed, count: parent.count)
                }
                trim(around: clampedDisplayed)
            } else {
                trim(around: desiredIndex)
                syncProgrammaticPageIfNeeded(on: vc)
            }
        }

        func pageViewController(_ pvc: UIPageViewController, viewControllerBefore vc: UIViewController) -> UIViewController? {
            guard let i = (vc as? IndexedHost)?.pageIndex, i > 0 else { return nil }
            return controller(i - 1)
        }

        func pageViewController(_ pvc: UIPageViewController, viewControllerAfter vc: UIViewController) -> UIViewController? {
            guard let i = (vc as? IndexedHost)?.pageIndex, i < parent.count - 1 else { return nil }
            return controller(i + 1)
        }

        func pageViewController(_ pvc: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            parent.state.beginUserTransition()
        }

        func pageViewController(_ pvc: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            let landed = (pvc.viewControllers?.first as? IndexedHost)?.pageIndex
            parent.state.finishUserTransition(completed: completed, landedIndex: landed, count: parent.count)
            if completed, let landed {
                trim(around: landed)
            }
            syncProgrammaticPageIfNeeded(on: pvc)
        }
    }
}
