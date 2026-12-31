import Foundation
import PPassCore

enum MediaAccess: Equatable { case full, partial, none }

struct EngineSnapshot: Equatable {
    var state: GlobalState = .idle
    var waitReason: WaitReason?
    var pending: Int = 0
    var doneThisRound: Int = 0
    var currentFileName: String?
    var desktopFreeBytes: Int64?
    var currentOrderId: Int64?
    var currentBytesSent: Int64 = 0
    var currentTotalBytes: Int64 = 0
    var fetchingMediaId: String?
    var fetchingFileName: String?
    var fetchingFromICloud = false
    var fetchingFraction: Double?

    init(state: GlobalState = .idle, waitReason: WaitReason? = nil, pending: Int = 0, doneThisRound: Int = 0,
         currentFileName: String? = nil, desktopFreeBytes: Int64? = nil,
         currentOrderId: Int64? = nil, currentBytesSent: Int64 = 0, currentTotalBytes: Int64 = 0) {
        self.currentOrderId = currentOrderId
        self.currentBytesSent = currentBytesSent
        self.currentTotalBytes = currentTotalBytes
        self.state = state
        self.waitReason = waitReason
        self.pending = pending
        self.doneThisRound = doneThisRound
        self.currentFileName = currentFileName
        self.desktopFreeBytes = desktopFreeBytes
    }

    init(_ view: EngineView) {
        self.init(state: view.state, waitReason: view.waitReason, pending: view.pending,
                  doneThisRound: view.doneThisRound, currentFileName: view.current?.fileName,
                  desktopFreeBytes: view.desktopHealth?.freeBytes,
                  currentOrderId: view.current?.orderId, currentBytesSent: view.current?.bytesSent ?? 0,
                  currentTotalBytes: view.current?.totalBytes ?? 0)
        fetchingMediaId = view.fetching?.mediaId
        fetchingFileName = view.fetching?.fileName
        fetchingFromICloud = view.fetching?.fromICloud ?? false
        fetchingFraction = view.fetching?.fraction
    }
}

struct FlowFacts: Equatable {
    var view: EngineSnapshot?
    var syncSnapshot: [SyncItem]?
    var confirmed: Int64 = 0
    var inScopeTotal: Int64?
    var failed: Int64 = 0
    var waitingForStability: Int64 = 0
    private var onlyChangingFiles: Bool { waitingForStability > 0 && failed == waitingForStability }
    var troubleTextKey: String { onlyChangingFiles ? "state_waiting_for_stability" : "state_trouble" }
    var failureSummary: String {
        onlyChangingFiles ? L.s(troubleTextKey) : L.f("sync_failed_count", failed)
    }
    var unfinished: Int64 = 0
    var lastSuccessAt: Int64 = 0
    var lastReachableAt: Int64 = 0
    var missingSourceUnacknowledged: Int64 = 0
    var skippedByUser: Int64 = 0
    var missingSourceAcknowledged: Int64 = 0
    var countsReadable = true
    /// #248：当前备份范围内已确认但内容重复被合并的张数（仅在 > 0 时于备份页对账状态交代）。
    var mergedDuplicates: Int = 0

    var state: GlobalState { view?.state ?? .idle }
    var waitReason: WaitReason? { state == .waiting ? view?.waitReason : nil }
    var remaining: Int64? { view.map { Int64($0.pending) } }
    var paused: Bool { state == .paused }

    var done: Int64 {
        guard let n = inScopeTotal, let k = remaining else { return confirmed }
        return min(max(n - k - skippedByUser, 0), n)
    }
}

enum BackupUiState: Equatable {
    case idle, preparing, paused, noAlbums
    case sending(done: Int, total: Int, currentFile: String)
    case fetchingFromICloud(done: Int, total: Int, currentFile: String, fraction: Double?)
    case allSafe(ingested: Int)
    case waiting(WaitReason)
    case trouble(String)

    var isRunning: Bool {
        switch self {
        case .preparing, .sending, .fetchingFromICloud: return true
        default: return false
        }
    }
}

enum StatusLine: Equatable { case ready, working, pending(Int64), allSafe, noAlbums, trouble, waiting, paused }
enum HeroAction: Equatable { case pause, resume }
enum HeroRender: Equatable {
    case accessBlocked
    case mixedAlbumIncomplete
    case countsUnreadable, noAlbums, unreadable, unreconciled, triplet
}
enum HeroSurfaceTone: Equatable { case act, waiting, neutral, safe }

enum LastSuccess: Equatable {
    case never, justNow
    case minutesAgo(Int64), hoursAgo(Int64)
    case at(Int64)
}

struct BackupTriplet: Equatable {
    let n: Int64
    let m: Int64
    let lastSuccessAt: Int64
    let confirmedRaw: Int64
    var hasFailedNeedsUser = false
    var pausedByUser = false
    var remaining: Int64?
    var skippedByUser: Int64 = 0
    var k: Int64 { max(remaining ?? (n - m), 0) }
}

enum HomeProjection {
    static func pickedLine(_ batch: PickedBatchSummary?) -> String? {
        guard let batch, !batch.interrupted, batch.total > 0, batch.open > 0 else { return nil }
        return L.f("picked_progress", batch.settled + 1, batch.total)
    }

    static func tripletOf(n: Int64, confirmed: Int64, lastSuccessAt: Int64, hasFailedNeedsUser: Bool = false,
                          pausedByUser: Bool = false, remaining: Int64? = nil, skippedByUser: Int64 = 0) -> BackupTriplet {
        BackupTriplet(n: n, m: min(confirmed, n), lastSuccessAt: lastSuccessAt, confirmedRaw: confirmed,
                      hasFailedNeedsUser: hasFailedNeedsUser, pausedByUser: pausedByUser,
                      remaining: remaining, skippedByUser: skippedByUser)
    }

    static func triplet(_ f: FlowFacts, scopeSaved: Bool) -> BackupTriplet? {
        guard f.countsReadable, scopeSaved, let n = f.inScopeTotal else { return nil }
        return tripletOf(n: n, confirmed: f.done, lastSuccessAt: f.lastSuccessAt, hasFailedNeedsUser: f.failed > 0,
                         pausedByUser: f.paused, remaining: f.remaining, skippedByUser: f.skippedByUser)
    }

    static func backupUiState(_ f: FlowFacts, noAlbums: Bool, pickedBatch: PickedBatchSummary? = nil) -> BackupUiState {
        switch f.state {
        case .paused: return .paused
        case .running:
            guard let v = f.view, let file = v.currentFileName ?? v.fetchingFileName else { return .preparing }
            let (x, y) = transferOrdinal(view: v, pickedBatch: pickedBatch)
            if v.currentFileName == nil, v.fetchingFromICloud {
                return .fetchingFromICloud(done: x, total: y, currentFile: file, fraction: v.fetchingFraction)
            }
            return .sending(done: x, total: y, currentFile: file)
        case .waiting:
            if let r = f.waitReason, r != .notPaired { return .waiting(r) }
            return idleState(f, noAlbums: noAlbums)
        case .idle:
            return idleState(f, noAlbums: noAlbums)
        }
    }

    /// 手选批次进行中（`open > 0 && !interrupted`）时，进度行第 2 行直接展示手选批次真实序号，
    /// 避免底部再叠一层重复的 `pickedStatus` 或误显 `1 / 1`。
    static func transferOrdinal(view: EngineSnapshot, pickedBatch: PickedBatchSummary?) -> (Int, Int) {
        if let batch = pickedBatch, !batch.interrupted, batch.open > 0, batch.total > 0 {
            let current = min(max(batch.settled, 0) + 1, batch.total)
            return (current, batch.total)
        }
        return roundOrdinal(doneThisRound: view.doneThisRound, pending: view.pending)
    }

    private static func idleState(_ f: FlowFacts, noAlbums: Bool) -> BackupUiState {
        if noAlbums { return .noAlbums }
        if !f.countsReadable { return .idle }
        if f.failed > 0 { return .trouble(f.failureSummary) }
        if allDone(f) { return .allSafe(ingested: Int(f.done)) }
        return .idle
    }

    static func allDone(_ f: FlowFacts) -> Bool {
        guard f.countsReadable else { return false }
        if let k = f.remaining, f.inScopeTotal != nil { return k == 0 && f.done > 0 }
        if f.confirmed <= 0 || f.unfinished != 0 { return false }
        if let k = f.remaining { return k == 0 }
        return f.inScopeTotal.map { f.confirmed >= $0 } ?? true
    }

    static func roundOrdinal(doneThisRound: Int, pending: Int) -> (Int, Int) {
        let done = max(doneThisRound, 0) + 1
        return (done, max(max(doneThisRound, 0) + max(pending, 0), done))
    }

    static func statusLine(_ s: BackupUiState, pendingK: Int64) -> StatusLine {
        switch s {
        case .trouble: return .trouble
        case .preparing, .sending, .fetchingFromICloud: return .working
        case .noAlbums: return .noAlbums
        case .waiting: return .waiting
        case .paused: return .paused
        case .idle, .allSafe:
            if pendingK > 0 { return .pending(pendingK) }
            if case .allSafe = s { return .allSafe }
            return .ready
        }
    }

    static func heroAction(_ s: BackupUiState, pairingLost: Bool) -> HeroAction? {
        if pairingLost { return nil }
        if s.isRunning { return .pause }
        if s == .paused { return .resume }
        return nil
    }

    static func heroAction(_ s: BackupUiState, connection: ConnectionState) -> HeroAction? {
        heroAction(s, pairingLost: connection.needsRepair)
    }

    static func lastSuccess(ts: Int64, now: Int64) -> LastSuccess {
        if ts <= 0 { return .never }
        let mins = (now - ts) / 60_000
        if mins < 1 { return .justNow }
        if mins < 60 { return .minutesAgo(mins) }
        if mins < 60 * 24 { return .hoursAgo(mins / 60) }
        return .at(ts)
    }

    static func heroRender(_ access: MediaAccess, _ t: BackupTriplet?, countsReadable: Bool = true, scopeSaved: Bool = true,
                           hasUsableSource: Bool = false, hasSelectedAlbum: Bool = true, mixedAlbumIncomplete: Bool = false) -> HeroRender {
        if access != .full {
            if mixedAlbumIncomplete { return .mixedAlbumIncomplete }
            if !hasUsableSource && hasSelectedAlbum { return .accessBlocked }
        }
        if !countsReadable { return .countsUnreadable }
        guard let t else { return scopeSaved ? .unreadable : .noAlbums }
        if t.confirmedRaw > t.n { return .unreconciled }
        return .triplet
    }

    static func heroNumberIsSafe(_ access: MediaAccess, _ t: BackupTriplet?, pairingLost: Bool) -> Bool {
        guard access == .full, let t, !pairingLost else { return false }
        return !t.hasFailedNeedsUser && !t.pausedByUser
    }

    static func heroNumberIsSafe(_ access: MediaAccess, _ t: BackupTriplet?, connection: ConnectionState) -> Bool {
        heroNumberIsSafe(access, t, pairingLost: connection.needsRepair)
    }

    static func allSafeTextAllowed(_ access: MediaAccess, _ t: BackupTriplet?, pairingLost: Bool, missingSource: Int64) -> Bool {
        heroNumberIsSafe(access, t, pairingLost: pairingLost)
            && heroRender(access, t) != .unreconciled
            && missingSource == 0
            && (t?.skippedByUser ?? 0) == 0
    }

    static func allSafeTextAllowed(_ access: MediaAccess, _ t: BackupTriplet?, connection: ConnectionState, missingSource: Int64) -> Bool {
        allSafeTextAllowed(access, t, pairingLost: connection.needsRepair, missingSource: missingSource)
    }

    static func heroSurfaceTone(autoRule: Bool, render: HeroRender, uiState: BackupUiState,
                                triplet: BackupTriplet?, fromTodayEmpty: Bool, allSafeAllowed: Bool) -> HeroSurfaceTone {
        guard autoRule else { return .neutral }
        if render == .accessBlocked || render == .mixedAlbumIncomplete { return .act }
        if render == .noAlbums { return .neutral }
        if render == .unreconciled || uiState.isRunning || uiState == .paused || (triplet?.k ?? 0) > 0 {
            return .waiting
        }
        if case .waiting = uiState { return .waiting }
        if render == .countsUnreadable || render == .unreadable || fromTodayEmpty { return .neutral }
        if case .trouble = uiState { return .neutral }
        if case .noAlbums = uiState { return .neutral }
        let hasConfirmedOrAllSafe: Bool
        if case .allSafe = uiState {
            hasConfirmedOrAllSafe = true
        } else {
            hasConfirmedOrAllSafe = (triplet?.n ?? 0) > 0 && (triplet?.m ?? 0) > 0
        }
        return (allSafeAllowed && hasConfirmedOrAllSafe) ? .safe : .neutral
    }

    static func settingsAlert(
        connection: ConnectionState,
        hasBackgroundNotice: Bool,
        entitlement: EntitlementState = .notStarted
    ) -> Bool {
        connection.needsRepair || hasBackgroundNotice || !entitlement.canWriteAndCleanup
    }

    struct EntitlementHeroCardProjection: Equatable {
        let titleKey: String
        let bodyKey: String
        let primaryActionKey: String
        let secondaryGraceActionKey: String?
        let surfaceTone: HeroSurfaceTone
        let isLedgerUnavailable: Bool
    }

    static func entitlementHeroCard(_ entitlement: EntitlementState) -> EntitlementHeroCardProjection? {
        switch entitlement {
        case let .expiredReadOnly(canExtendGrace):
            return EntitlementHeroCardProjection(
                titleKey: "ios_buyout_hero_expired_title",
                bodyKey: "ios_buyout_hero_expired_body",
                primaryActionKey: "ios_buyout_hero_unlock_action",
                secondaryGraceActionKey: canExtendGrace ? "ios_buyout_hero_extend_grace_action" : nil,
                surfaceTone: .waiting,
                isLedgerUnavailable: false
            )
        case .ledgerUnavailable:
            return EntitlementHeroCardProjection(
                titleKey: "ios_buyout_hero_ledger_title",
                bodyKey: "ios_buyout_hero_ledger_body",
                primaryActionKey: "ios_buyout_hero_ledger_retry",
                secondaryGraceActionKey: nil,
                surfaceTone: .waiting,
                isLedgerUnavailable: true
            )
        case .unlocked, .notStarted, .trial, .grace:
            return nil
        }
    }

    static func waitTextKey(_ r: WaitReason) -> String {
        switch r {
        case .notPaired, .disabled: return "state_waiting_disabled"
        case .wifi: return "wifi_deferred_hint"
        case .battery: return "state_waiting_battery"
        case .executionBlocked: return "state_waiting_execution_blocked"
        case .desktopUnreachable: return "state_waiting_desktop_unreachable"
        case .desktopStorageFull: return "state_waiting_desktop_full"
        case .desktopLibraryUnavailable: return "state_waiting_desktop_library"
        case .desktopStorageError: return "state_waiting_desktop_error"
        case .unexpectedError: return "state_waiting_unexpected_error"
        case .originalUnavailable: return "state_waiting_original_unavailable"
        case .localStorageFull: return "state_waiting_local_storage_full"
        case .desktopInternal: return "state_waiting_desktop_internal"
        case .phoneOutdated: return "state_waiting_phone_outdated"
        case .desktopOutdated: return "state_waiting_desktop_outdated"
        case .sourceUnavailable: return "state_waiting_source_unavailable"
        }
    }
}

struct SyncDetailsLoad {
    private(set) var items: [SyncItem]?
    var failed = false
    private var generation = 0

    mutating func begin() -> Int {
        failed = false
        generation += 1
        return generation
    }

    mutating func receive(_ snapshot: [SyncItem]?) {
        generation += 1
        items = snapshot
        failed = snapshot == nil
    }

    mutating func finish(_ snapshot: [SyncItem]?, generation: Int) {
        guard generation == self.generation else { return }
        receive(snapshot)
    }
}

struct SyncRow: Identifiable, Equatable {
    let id: SyncItem.ID
    let name: String
    let size: String
    let status: String
    let canRetry: Bool

    init(_ item: SyncItem, view: EngineSnapshot?) {
        id = item.id
        name = item.fileName ?? L.s("sync_unknown_name")
        let primary = item.id.companionId == nil && view?.state == .running
        let sending = primary && view?.currentOrderId == item.id.orderId
        let preparing = primary && view?.fetchingMediaId == item.mediaId
        size = Self.size(item.sizeBytes ?? (sending ? view?.currentTotalBytes : nil))
        canRetry = item.failed && !item.sourceUnavailable && !sending && !preparing
        if item.sourceUnavailable { status = L.s("state_waiting_source_unavailable") }
        else if canRetry { status = Self.reason(item.lastError) }
        else if item.uploadingCompanion { status = L.s("sync_sending") }
        else if preparing { status = L.s("sync_preparing_label") }
        else if sending, let view { status = TransferText.stage(view) }
        else { status = L.s("sync_waiting") }
    }

    static func size(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return L.s("sync_unknown_size") }
        return L.byteCount(bytes)
    }

    static func reason(_ failure: SyncFailure?) -> String {
        switch failure {
        case .read: return L.s("sync_error_read")
        case .waitingForStability: return L.s("state_waiting_for_stability")
        case .save: return L.s("sync_error_save")
        case .connection: return L.s("sync_error_connection")
        case .unknown, nil: return L.s("sync_error_unknown")
        }
    }
}

enum TransferText {
    static func stage(_ view: EngineSnapshot) -> String {
        if view.currentFileName == nil, let name = view.fetchingFileName {
            return L.f("sync_preparing", name)
        }
        return L.s(isFinishing(sent: view.currentBytesSent, total: view.currentTotalBytes) ? "sync_saving" : "sync_sending")
    }

    static func bytes(_ sent: Int64, _ total: Int64) -> String? {
        guard total > 0 else { return sent > 0 ? L.byteCount(sent) : nil }
        if total < 1000 { return "\(min(max(sent, 0), total)) / \(total) B" }
        let (div, unit): (Double, String) = total >= 1_000_000_000 ? (1e9, "GB") : total >= 1_000_000 ? (1e6, "MB") : (1e3, "KB")
        func fmt(_ v: Int64) -> String {
            if v <= 0 { return "0" }
            let x = Double(v) / div
            return String(format: x >= 100 ? "%.0f" : "%.1f", x)
        }
        return "\(fmt(min(max(sent, 0), total))) / \(fmt(total)) \(unit)"
    }

    static let slowAfterSeconds = 15

    /// 以同一帧的进度决定慢速文案和颜色，电脑保存时不计传输静默。
    static func slowSeconds(_ view: EngineSnapshot?, mark: (orderId: Int64, bytes: Int64, at: Date)?, now: Date) -> Int? {
        guard let view, let mark, mark.orderId == view.currentOrderId,
              mark.bytes == view.currentBytesSent,
              !isFinishing(sent: view.currentBytesSent, total: view.currentTotalBytes) else { return nil }
        let seconds = Int(now.timeIntervalSince(mark.at))
        return seconds >= slowAfterSeconds ? seconds : nil
    }


    static func isFinishing(sent: Int64, total: Int64) -> Bool { total > 0 && sent >= total }
}

extension FlowFacts {
    func applying(counts: Result<OrderCounts, Error>) -> FlowFacts {
        var f = self
        switch counts {
        case .success(let c):
            f.syncSnapshot = c.syncSnapshot
            f.countsReadable = true
            f.confirmed = c.confirmed
            f.waitingForStability = c.waitingForStability
            f.failed = c.byState[.failed] ?? 0
            f.unfinished = (c.byState[.pending] ?? 0) + (c.byState[.transferring] ?? 0) + (c.byState[.failed] ?? 0)
            f.lastSuccessAt = c.lastSuccessAt
            f.missingSourceUnacknowledged = c.missingSourceUnacknowledged
            f.skippedByUser = c.byState[.skippedByUser] ?? 0
            f.missingSourceAcknowledged = c.missingSourceAcknowledged
        case .failure:
            f.syncSnapshot = nil
            f.waitingForStability = 0
            f.countsReadable = false
            f.confirmed = 0; f.failed = 0; f.unfinished = 0; f.lastSuccessAt = 0
            f.missingSourceUnacknowledged = 0; f.skippedByUser = 0; f.missingSourceAcknowledged = 0
        }
        return f
    }
}
