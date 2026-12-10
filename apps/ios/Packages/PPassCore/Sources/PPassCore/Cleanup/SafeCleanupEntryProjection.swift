import Foundation

/// 对端成员角色（严格区分 `member` 与 `viewer` / `guest` / `unknown`）。
public enum CleanupPeerRole: Equatable, Sendable {
    case member
    case viewer
    case guest
    case unknown

    public static func fromWireRole(_ raw: String?) -> CleanupPeerRole {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return .unknown
        }
        switch normalized {
        case "member":
            return .member
        case "viewer":
            return .viewer
        case "guest":
            return .guest
        default:
            return .unknown
        }
    }
}

/// 桌面端实盘验证能力状态。
public enum CleanupDesktopCapability: Equatable, Sendable {
    case supported
    case unsupported
    case unknown
}

/// 安全释放全局/相册入口可见性与可操作态投影（纯函数，`INV-M3-9`）。
public enum SafeCleanupEntryState: Equatable, Sendable {
    case hidden
    case disabledUpgradeDesktop
    case disabledPendingCapability(estimatedBytes: Int64)
    case disabledOffline(estimatedBytes: Int64)
    case enabled(estimatedBytes: Int64)

    public var isActionable: Bool {
        if case .enabled = self { return true }
        return false
    }

    public var isVisible: Bool {
        self != .hidden
    }
}

/// 「我的相册」详情页的清理入口 / 只读摘要呈现形态。
public enum AlbumCleanupEntryKind: Equatable, Sendable {
    case hidden
    case folderReadOnlySummary
    case cleanupEntry(SafeCleanupEntryState)
}

/// 两条核心安全提示中 iCloud 提示的视觉严重程度。
public enum SafeCleanupNoticeSeverity: Equatable, Sendable {
    case standard
    case highVisibilityWarning
}

/// 确认页与结果页必须同时呈现的两条核心提示投影。
public struct SafeCleanupNoticePresentation: Equatable, Sendable {
    public let cloudNoticeSeverity: SafeCleanupNoticeSeverity
    public let showsICloudSyncNotice: Bool
    public let showsRecentlyDeletedNotice: Bool

    public init(
        cloudNoticeSeverity: SafeCleanupNoticeSeverity,
        showsICloudSyncNotice: Bool = true,
        showsRecentlyDeletedNotice: Bool = true
    ) {
        self.cloudNoticeSeverity = cloudNoticeSeverity
        self.showsICloudSyncNotice = showsICloudSyncNotice
        self.showsRecentlyDeletedNotice = showsRecentlyDeletedNotice
    }
}

/// 纯函数 UI 入口与提示投影（不包含任何 PhotoKit 或 UI 框架依赖）。
public enum SafeCleanupEntryProjection {
    public static func globalEntryState(
        isDemo: Bool,
        isPaired: Bool,
        role: CleanupPeerRole,
        desktopCapability: CleanupDesktopCapability,
        isOnline: Bool,
        estimatedBytes: Int64
    ) -> SafeCleanupEntryState {
        guard !isDemo, isPaired, role == .member else {
            return .hidden
        }
        if desktopCapability == .unsupported {
            return .disabledUpgradeDesktop
        }
        guard isOnline else {
            return .disabledOffline(estimatedBytes: max(0, estimatedBytes))
        }
        switch desktopCapability {
        case .supported:
            return .enabled(estimatedBytes: max(0, estimatedBytes))
        case .unknown:
            return .disabledPendingCapability(estimatedBytes: max(0, estimatedBytes))
        case .unsupported:
            return .disabledUpgradeDesktop
        }
    }

    public static func albumDetailEntryKind(
        isDemo: Bool,
        isPaired: Bool,
        role: CleanupPeerRole,
        albumId: String,
        albumKind: String,
        isLocalDeviceAlbum: Bool,
        desktopCapability: CleanupDesktopCapability,
        isOnline: Bool,
        estimatedBytes: Int64
    ) -> AlbumCleanupEntryKind {
        if albumId.hasPrefix("folder:") {
            return .folderReadOnlySummary
        }
        // 严禁出现在共享相册（"shared"）或非本机所有相册
        guard albumKind == "source", isLocalDeviceAlbum else {
            return .hidden
        }
        let state = globalEntryState(
            isDemo: isDemo,
            isPaired: isPaired,
            role: role,
            desktopCapability: desktopCapability,
            isOnline: isOnline,
            estimatedBytes: estimatedBytes
        )
        return state == .hidden ? .hidden : .cleanupEntry(state)
    }

    public static func noticePresentation(hasCloudOptimizedItems: Bool) -> SafeCleanupNoticePresentation {
        SafeCleanupNoticePresentation(
            cloudNoticeSeverity: hasCloudOptimizedItems ? .highVisibilityWarning : .standard,
            showsICloudSyncNotice: true,
            showsRecentlyDeletedNotice: true
        )
    }
}
