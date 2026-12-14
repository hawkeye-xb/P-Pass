import Foundation
import PPassCore
import SwiftUI
import UIKit

/// 批量存回与分享执行器（3 路受限并发，严格遵守 1x 占盘红线：非视频原图临时文件用完立即清理）。
enum BatchMediaActions {
    static let maxConcurrency = 3

    private enum SaveItemOutcome: Sendable {
        case saved
        case alreadyExists
        case failed
        case cancelled
    }

    static func saveBatch(
        items: [TimelineItem],
        timeline: TimelineSource,
        media: MediaLibrary,
        coordinator: (any OriginalAssetCoordinating)? = nil,
        isOnline: Bool = true,
        maxConcurrency: Int = maxConcurrency,
        onProgress: (@MainActor (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> BatchSaveSummary {
        guard !items.isEmpty else { return BatchSaveSummary() }
        if let coordinator {
            let result = await coordinator.saveBatch(
                items: items,
                isOnline: isOnline,
                maxConcurrency: maxConcurrency,
                onProgress: { done, total in
                    Task { @MainActor in
                        onProgress?(done, total)
                    }
                }
            )
            return BatchSaveSummary(
                saved: result.saved,
                alreadyExisted: result.alreadyExisted,
                failed: result.failed,
                firstFailure: result.firstFailure
            )
        }
        let total = items.count
        let limit = max(1, min(maxConcurrency, total))
        var summary = BatchSaveSummary()
        var completed = 0

        await withTaskGroup(of: SaveItemOutcome.self) { group in
            var nextIndex = 0

            func enqueue(_ item: TimelineItem) {
                group.addTask {
                    guard !Task.isCancelled else { return .cancelled }
                    do {
                        let url = try await timeline.original(item, progress: { _ in })
                        defer { if !item.isVideo { LiveTimeline.discardShared(url) } }
                        let outcome: SaveToGalleryOutcome
                        if item.isLivePhoto, let clipURL = try? await timeline.motionClipFile(item) {
                            defer { LiveTimeline.discardShared(clipURL) }
                            outcome = try await media.saveLivePhotoToGallery(
                                stillImageURL: url,
                                pairedVideoURL: clipURL,
                                hash: item.id
                            )
                        } else {
                            outcome = try await media.saveToGallery(fileURL: url, isVideo: item.isVideo, hash: item.id)
                        }
                        switch outcome {
                        case .saved, .savedPendingIndex: return .saved
                        case .alreadyExists: return .alreadyExists
                        }
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        if Task.isCancelled { return .cancelled }
                        AppLog.log("batch save: item failed: \(error)")
                        return .failed
                    }
                }
            }

            while nextIndex < limit {
                enqueue(items[nextIndex])
                nextIndex += 1
            }

            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    while await group.next() != nil {}
                    return
                }
                switch outcome {
                case .saved: summary.saved += 1
                case .alreadyExists: summary.alreadyExisted += 1
                case .failed: summary.failed += 1
                case .cancelled: continue
                }
                completed += 1
                await onProgress?(completed, total)
                if nextIndex < total, !Task.isCancelled {
                    enqueue(items[nextIndex])
                    nextIndex += 1
                }
            }
        }
        return summary
    }

    static func saveSummaryText(_ summary: BatchSaveSummary) -> String {
        if summary.failed > 0 {
            if summary.saved == 0,
               summary.alreadyExisted == 0,
               let failure = summary.firstFailure,
               failure == .storageLowForSave || failure == .storageLowForView || failure == .computerOffline {
                return failure.userMessage(forSave: true)
            }
            return L.f("batch_save_partial_failed", summary.saved, summary.failed)
        }
        if summary.saved == 0, summary.alreadyExisted > 0 {
            return L.s("batch_save_all_existing")
        }
        if summary.alreadyExisted > 0 {
            return L.f("batch_save_done_with_existing", summary.saved, summary.alreadyExisted)
        }
        return L.f("batch_save_done", summary.saved)
    }

    struct PreparedSharePayload: Identifiable {
        let id = UUID()
        let urls: [URL]
        let discardable: [URL]
        let leases: [OriginalAssetLease]
        let sessionDirectory: URL?

        init(
            urls: [URL],
            discardable: [URL] = [],
            leases: [OriginalAssetLease] = [],
            sessionDirectory: URL? = nil
        ) {
            self.urls = urls
            self.discardable = discardable
            self.leases = leases
            self.sessionDirectory = sessionDirectory
        }

        func cleanup() {
            for lease in leases {
                lease.release()
            }
            discardable.forEach(LiveTimeline.discardShared)
            if let sessionDirectory {
                try? FileManager.default.removeItem(at: sessionDirectory)
            }
        }
    }

    private struct ShareItemResult: Sendable {
        let index: Int
        let url: URL?
        let discardable: Bool
        let cancelled: Bool
    }

    static func prepareShare(
        items: [TimelineItem],
        timeline: TimelineSource,
        coordinator: (any OriginalAssetCoordinating)? = nil,
        isOnline: Bool = true,
        maxConcurrency: Int = maxConcurrency,
        onError: (@MainActor (String) -> Void)? = nil,
        onProgress: (@MainActor (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> PreparedSharePayload? {
        guard !items.isEmpty else { return nil }
        if let coordinator {
            do {
                let prepared = try await coordinator.prepareBatchShare(
                    items: items,
                    isOnline: isOnline,
                    maxConcurrency: maxConcurrency,
                    onProgress: { done, total in
                        Task { @MainActor in
                            onProgress?(done, total)
                        }
                    }
                )
                return PreparedSharePayload(
                    urls: prepared.urls,
                    discardable: [],
                    leases: prepared.leases,
                    sessionDirectory: prepared.sessionDirectory
                )
            } catch let failure as OriginalAssetFailure {
                await onError?(failure.userMessage(forSave: false))
                return nil
            } catch {
                return nil
            }
        }
        let total = items.count
        let limit = max(1, min(maxConcurrency, total))
        var results: [ShareItemResult] = []
        results.reserveCapacity(total)
        var completed = 0
        var cancelled = false

        await withTaskGroup(of: ShareItemResult.self) { group in
            var nextIndex = 0

            func enqueue(index: Int, item: TimelineItem) {
                group.addTask {
                    guard !Task.isCancelled else {
                        return ShareItemResult(index: index, url: nil, discardable: false, cancelled: true)
                    }
                    do {
                        let url = try await timeline.original(item, progress: { _ in })
                        if Task.isCancelled {
                            if !item.isVideo { LiveTimeline.discardShared(url) }
                            return ShareItemResult(index: index, url: nil, discardable: false, cancelled: true)
                        }
                        return ShareItemResult(index: index, url: url, discardable: !item.isVideo, cancelled: false)
                    } catch is CancellationError {
                        return ShareItemResult(index: index, url: nil, discardable: false, cancelled: true)
                    } catch {
                        AppLog.log("batch share: original failed: \(error)")
                        return ShareItemResult(index: index, url: nil, discardable: false, cancelled: false)
                    }
                }
            }

            while nextIndex < limit {
                enqueue(index: nextIndex, item: items[nextIndex])
                nextIndex += 1
            }

            while let itemResult = await group.next() {
                if itemResult.cancelled || Task.isCancelled {
                    cancelled = true
                    if itemResult.discardable, let url = itemResult.url {
                        LiveTimeline.discardShared(url)
                    }
                    group.cancelAll()
                    while let pending = await group.next() {
                        if pending.discardable, let url = pending.url {
                            LiveTimeline.discardShared(url)
                        }
                    }
                    return
                }
                results.append(itemResult)
                completed += 1
                await onProgress?(completed, total)
                if nextIndex < total, !Task.isCancelled {
                    enqueue(index: nextIndex, item: items[nextIndex])
                    nextIndex += 1
                }
            }
        }

        if cancelled || Task.isCancelled {
            for r in results where r.discardable {
                if let url = r.url { LiveTimeline.discardShared(url) }
            }
            return nil
        }

        let ordered = results.sorted { $0.index < $1.index }
        let urls = ordered.compactMap(\.url)
        let discardable = ordered.compactMap { $0.discardable ? $0.url : nil }
        if urls.isEmpty {
            discardable.forEach(LiveTimeline.discardShared)
            return nil
        }
        return PreparedSharePayload(urls: urls, discardable: discardable)
    }
}

/// 多选模式底部批量操作栏（图库与相册详情共用）。
struct BatchActionBar: View {
    let selectedCount: Int
    let busy: Bool
    var busyStatus: BatchBusyStatus? = nil
    let canAddToShared: Bool
    let canRemoveFromAlbum: Bool
    var removableOnPhoneCount: Int = 0
    let onSave: () -> Void
    let onShare: () -> Void
    let onAddToShared: (() -> Void)?
    let onRemoveFromAlbum: (() -> Void)?
    var onRemoveFromPhone: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(PPColor.hairline).frame(height: 1)
            if busy {
                if let fraction = busyStatus?.progressFraction {
                    ProgressView(value: fraction, total: 1)
                        .progressViewStyle(.linear)
                        .tint(PPColor.ink)
                }
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(PPColor.ink)
                        .accessibilityIdentifier("batchBusyIndicator")
                    Text(busyStatus?.localizedText ?? L.s("photos_loading"))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink60)
                        .lineLimit(1)
                        .accessibilityIdentifier("batchBusyStatusText")
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, PPUI.Layout.photosGutter)
                .padding(.top, 8)
                .padding(.bottom, 2)
                .background(PPColor.paper)
                .accessibilityIdentifier("batchBusyStatus")
            }
            HStack(spacing: 4) {
                actionButton(
                    title: L.s("batch_save_action"),
                    systemImage: "square.and.arrow.down",
                    enabled: selectedCount > 0 && !busy,
                    action: onSave
                )
                .accessibilityIdentifier("batchSaveAction")

                actionButton(
                    title: L.s("batch_share_action"),
                    systemImage: "square.and.arrow.up",
                    enabled: selectedCount > 0 && !busy,
                    action: onShare
                )
                .accessibilityIdentifier("batchShareAction")

                if let onAddToShared {
                    actionButton(
                        title: L.s("albums_add_to_shared_action"),
                        systemImage: "folder.badge.plus",
                        enabled: selectedCount > 0 && !busy && canAddToShared,
                        action: onAddToShared
                    )
                    .accessibilityIdentifier("batchAddToAlbumAction")
                }

                if let onRemoveFromAlbum {
                    actionButton(
                        title: L.s("albums_remove_from_album_action"),
                        systemImage: "minus.circle",
                        enabled: selectedCount > 0 && !busy && canRemoveFromAlbum,
                        destructive: true,
                        action: onRemoveFromAlbum
                    )
                    .accessibilityIdentifier("batchRemoveFromAlbumAction")
                }

                if let onRemoveFromPhone {
                    let removeLabel = removableOnPhoneCount > 0
                        ? L.f("batch_remove_from_phone_count", removableOnPhoneCount)
                        : L.s("batch_remove_from_phone")
                    actionButton(
                        title: removeLabel,
                        systemImage: "iphone.slash",
                        enabled: removableOnPhoneCount > 0 && !busy,
                        destructive: true,
                        action: onRemoveFromPhone
                    )
                    .accessibilityIdentifier("batchRemoveFromPhoneAction")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(PPColor.paper)
        }
    }

    private func actionButton(
        title: String,
        systemImage: String,
        enabled: Bool,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(PPFont.iconNav)
                    .frame(height: 24)
                Text(title)
                    .font(PPFont.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .allowsTightening(true)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(enabled ? (destructive ? PPColor.act : PPColor.ink) : PPColor.ink40)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// 公共相册选择器单行视图：全宽对齐并补齐 `.contentShape(Rectangle())`，避免中间 `Spacer()` 点击死区。
struct SharedAlbumPickerRow: View {
    let album: AlbumSummaryV2
    let onSelect: (AlbumSummaryV2) -> Void

    var body: some View {
        Button {
            onSelect(album)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(album.name)
                        .font(PPFont.bodyMedium)
                        .foregroundStyle(PPColor.ink)
                    Text(L.f("albums_item_count", Int(clamping: album.itemCount)))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink40)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(PPFont.caption)
                    .foregroundStyle(PPColor.ink40)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sharedAlbumPickerRow_\(album.albumId)")
    }
}

/// 选择目标公共相册弹窗（用于从图库批量加入公共相册）。
struct SharedAlbumPickerSheet: View {
    let sharedAlbums: [AlbumSummaryV2]
    var loading: Bool = false
    let onSelect: (AlbumSummaryV2) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if sharedAlbums.isEmpty && loading {
                    PPStateMessage(text: L.s("photos_loading"), loading: true)
                } else if sharedAlbums.isEmpty {
                    PPStateMessage(text: L.s("albums_picker_empty"), symbol: "rectangle.stack")
                } else {
                    List(sharedAlbums) { album in
                        SharedAlbumPickerRow(album: album) { picked in
                            dismiss()
                            onSelect(picked)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .ppList()
                }
            }
            .navigationTitle(L.s("albums_picker_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.s("batch_cancel_action")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
