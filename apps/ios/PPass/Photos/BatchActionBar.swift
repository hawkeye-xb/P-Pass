import Foundation
import PPassCore
import SwiftUI
import UIKit

/// 批量存回与分享执行器（严格遵守 1x 占盘红线：非视频原图临时文件用完立即清理）。
enum BatchMediaActions {
    static func saveBatch(
        items: [TimelineItem],
        timeline: TimelineSource,
        media: MediaLibrary
    ) async -> BatchSaveSummary {
        var summary = BatchSaveSummary()
        for item in items {
            if Task.isCancelled { break }
            do {
                let url = try await timeline.original(item, progress: { _ in })
                defer { if !item.isVideo { LiveTimeline.discardShared(url) } }
                let outcome: SaveToGalleryOutcome
                if item.isLivePhoto, let clipURL = try? await timeline.motionClipFile(item) {
                    defer { LiveTimeline.discardShared(clipURL) }
                    outcome = try await media.saveLivePhotoToGallery(stillImageURL: url, pairedVideoURL: clipURL, hash: item.id)
                } else {
                    outcome = try await media.saveToGallery(fileURL: url, isVideo: item.isVideo, hash: item.id)
                }
                switch outcome {
                case .saved: summary.saved += 1
                case .alreadyExists: summary.alreadyExisted += 1
                }
            } catch is CancellationError {
                break
            } catch {
                AppLog.log("batch save: item failed: \(error)")
                summary.failed += 1
            }
        }
        return summary
    }

    static func saveSummaryText(_ summary: BatchSaveSummary) -> String {
        if summary.failed > 0 {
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
    }

    static func prepareShare(
        items: [TimelineItem],
        timeline: TimelineSource
    ) async -> PreparedSharePayload? {
        var urls: [URL] = []
        var discardable: [URL] = []
        for item in items {
            if Task.isCancelled {
                discardable.forEach(LiveTimeline.discardShared)
                return nil
            }
            do {
                let url = try await timeline.original(item, progress: { _ in })
                urls.append(url)
                if !item.isVideo { discardable.append(url) }
            } catch is CancellationError {
                discardable.forEach(LiveTimeline.discardShared)
                return nil
            } catch {
                AppLog.log("batch share: original failed: \(error)")
            }
        }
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
    let canAddToShared: Bool
    let canRemoveFromAlbum: Bool
    let onSave: () -> Void
    let onShare: () -> Void
    let onAddToShared: (() -> Void)?
    let onRemoveFromAlbum: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(PPColor.hairline).frame(height: 1)
            HStack(spacing: 12) {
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
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)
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
                    .font(PPFont.iconAction)
                Text(title)
                    .font(PPFont.caption)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(enabled ? (destructive ? PPColor.act : PPColor.ink) : PPColor.ink40)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// 选择目标公共相册弹窗（用于从图库批量加入公共相册）。
struct SharedAlbumPickerSheet: View {
    let sharedAlbums: [AlbumSummaryV2]
    let onSelect: (AlbumSummaryV2) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if sharedAlbums.isEmpty {
                    PPStateMessage(text: L.s("albums_picker_empty"), symbol: "rectangle.stack")
                } else {
                    List(sharedAlbums) { album in
                        Button {
                            dismiss()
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
                        }
                        .buttonStyle(.plain)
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
    }
}
