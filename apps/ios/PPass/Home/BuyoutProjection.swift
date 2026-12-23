import Foundation
import PPassCore

enum BuyoutPresentationTrigger: Equatable {
    case expiredGate
    case expiredBanner
    case manual
}

struct BuyoutPresentation: Identifiable, Equatable {
    let id = UUID()
    let trigger: BuyoutPresentationTrigger
}

enum BuyoutStatusTone: Equatable {
    case neutral
    case waiting
    case safe
    case act
}

struct BuyoutStatusRowModel: Equatable {
    let title: String
    let subtitle: String?
    let trailingText: String
    let tone: BuyoutStatusTone
}

struct BuyoutProductButtonModel: Equatable, Identifiable {
    enum Kind: Equatable {
        case personal
        case family
    }

    let id: String
    let kind: Kind
    let title: String
    let accessibilityIdentifier: String
    let isUpgrade: Bool

    init(
        id: String,
        kind: Kind,
        title: String,
        accessibilityIdentifier: String,
        isUpgrade: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.accessibilityIdentifier = accessibilityIdentifier
        self.isUpgrade = isUpgrade
    }
}

struct BuyoutValueAnchorModel: Equatable, Identifiable {
    let id: String
    let iconName: String
    let title: String
    let body: String
}

struct BuyoutRedemptionSnapshot: Equatable, Sendable {
    let state: EntitlementState
    let verifiedTransactionIds: Set<UInt64>
}

struct BuyoutStatMetricModel: Equatable, Identifiable {
    let id: String
    let value: String
    let label: String
    let accessibilityIdentifier: String
}

struct BuyoutSummaryModel: Equatable {
    let navigationTitle: String
    let isUnlocked: Bool
    let unlockedBadgeText: String?
    let unlockedDetailText: String?
    let isLedgerUnavailable: Bool
    let ledgerUnavailableTitle: String?
    let ledgerUnavailableBody: String?
    let ledgerUnavailableRetryTitle: String
    let showsStatsCard: Bool
    let statMetrics: [BuyoutStatMetricModel]
    let showsPurchaseSection: Bool
    let purchaseSectionHeader: String?
    let purchaseSectionFootnote: String?
    let personalButton: BuyoutProductButtonModel?
    let familyButton: BuyoutProductButtonModel?
    let hasMissingProducts: Bool
    let valueAnchors: [BuyoutValueAnchorModel]
    let showsOneTimeGraceButton: Bool
    let oneTimeGraceTitle: String
    let oneTimeGraceFootnote: String
}

enum BuyoutProjection {
    static func statusRow(state: EntitlementState, bundle: Bundle? = nil, locale: Locale? = nil) -> BuyoutStatusRowModel {
        let resolvedLocale = locale ?? L.currentLocale
        switch state {
        case .notStarted:
            return BuyoutStatusRowModel(
                title: L.s("ios_buyout_row_not_started_title", bundle: bundle),
                subtitle: L.s("ios_buyout_row_not_started_subtitle", bundle: bundle),
                trailingText: L.s("ios_buyout_row_trial_trailing", bundle: bundle),
                tone: .neutral
            )
        case let .trial(daysRemaining):
            let days = max(0, daysRemaining)
            return BuyoutStatusRowModel(
                title: String(format: L.s("ios_buyout_row_trial_title", bundle: bundle), locale: resolvedLocale, days),
                subtitle: nil,
                trailingText: L.s("ios_buyout_row_trial_trailing", bundle: bundle),
                tone: .neutral
            )
        case let .grace(daysRemaining):
            let days = max(0, daysRemaining)
            return BuyoutStatusRowModel(
                title: String(format: L.s("ios_buyout_row_grace_title", bundle: bundle), locale: resolvedLocale, days),
                subtitle: nil,
                trailingText: L.s("ios_buyout_row_trial_trailing", bundle: bundle),
                tone: .waiting
            )
        case .expiredReadOnly:
            return BuyoutStatusRowModel(
                title: L.s("ios_buyout_row_expired_title", bundle: bundle),
                subtitle: nil,
                trailingText: L.s("ios_buyout_row_expired_trailing", bundle: bundle),
                tone: .act
            )
        case let .unlocked(source):
            return BuyoutStatusRowModel(
                title: L.s("ios_buyout_row_unlocked_title", bundle: bundle),
                subtitle: nil,
                trailingText: unlockSourceLabel(source, bundle: bundle),
                tone: .safe
            )
        case .ledgerUnavailable:
            return BuyoutStatusRowModel(
                title: L.s("ios_buyout_row_ledger_unavailable_title", bundle: bundle),
                subtitle: nil,
                trailingText: L.s("ios_buyout_row_ledger_unavailable_trailing", bundle: bundle),
                tone: .waiting
            )
        }
    }

    static func unlockSourceLabel(_ source: EntitlementUnlockSource, bundle: Bundle? = nil) -> String {
        switch source {
        case .personal:
            return L.s("ios_buyout_source_personal", bundle: bundle)
        case .family:
            return L.s("ios_buyout_source_family", bundle: bundle)
        case .earlyAdopter:
            return L.s("ios_buyout_source_early_adopter", bundle: bundle)
        }
    }

    static func hasMissingProducts(_ products: [BuyoutProduct]) -> Bool {
        let loadedIds = Set(products.map(\.id))
        return !EntitlementConstants.allProductIdSet.isSubset(of: loadedIds)
    }

    static func hasMissingProducts(_ products: [BuyoutProduct], for state: EntitlementState) -> Bool {
        switch state {
        case .unlocked(.family):
            return false
        case .unlocked(.earlyAdopter), .unlocked(.personal):
            return !products.contains { $0.id == EntitlementConstants.familyProductId }
        case .notStarted, .trial, .grace, .expiredReadOnly, .ledgerUnavailable:
            return hasMissingProducts(products)
        }
    }

    /// 校验 Offer Code 兑换是否真实产生新增已验签交易或权益等级升级（空关闭返回 `.success(())` 时静默不误报）。
    static func didOfferCodeRedemptionSucceed(
        before: BuyoutRedemptionSnapshot,
        after: BuyoutRedemptionSnapshot
    ) -> Bool {
        guard case let .unlocked(afterSource) = after.state else { return false }
        if !after.verifiedTransactionIds.subtracting(before.verifiedTransactionIds).isEmpty {
            return true
        }
        guard afterSource == .personal || afterSource == .family else {
            return false
        }
        return unlockTierRank(after.state) > unlockTierRank(before.state)
    }

    private static func unlockTierRank(_ state: EntitlementState) -> Int {
        switch state {
        case .unlocked(.family): return 3
        case .unlocked(.personal): return 2
        case .unlocked(.earlyAdopter): return 1
        case .notStarted, .trial, .grace, .expiredReadOnly, .ledgerUnavailable: return 0
        }
    }

    static func formatDisplayPrice(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"^([A-Za-z]+)\$(?=\d)"#, with: "$1 $", options: .regularExpression)
    }

    static func summary(
        state: EntitlementState,
        ledger: TrialLedgerRecord,
        products: [BuyoutProduct],
        trigger: BuyoutPresentationTrigger,
        fallbackStats: BuyoutLocalBackupStats = .zero,
        includeValueAnchorsWhenUnlocked: Bool = false,
        bundle: Bundle? = nil,
        locale: Locale? = nil
    ) -> BuyoutSummaryModel {
        let resolvedLocale = locale ?? L.currentLocale

        let useExpiredTitle: Bool
        switch state {
        case .expiredReadOnly, .ledgerUnavailable:
            useExpiredTitle = true
        case .unlocked, .notStarted, .trial, .grace:
            useExpiredTitle = trigger != .manual
        }
        let navigationTitle = L.s(
            useExpiredTitle ? "ios_buyout_summary_title_expired" : "ios_buyout_summary_title_manual",
            bundle: bundle
        )

        var unlockedBadgeText: String?
        var unlockedDetailText: String?
        let unlockSource: EntitlementUnlockSource?
        if case let .unlocked(source) = state {
            unlockSource = source
            let sourceName = unlockSourceLabel(source, bundle: bundle)
            unlockedBadgeText = String(format: L.s("ios_buyout_unlocked_badge_format", bundle: bundle), locale: resolvedLocale, sourceName)
            switch source {
            case .earlyAdopter:
                unlockedDetailText = L.s("ios_buyout_unlocked_detail_early_adopter", bundle: bundle)
            case .personal:
                unlockedDetailText = L.s("ios_buyout_unlocked_detail_personal", bundle: bundle)
            case .family:
                unlockedDetailText = L.s("ios_buyout_unlocked_detail_family", bundle: bundle)
            }
        } else {
            unlockSource = nil
        }
        let isUnlocked = (unlockSource != nil)

        let isLedgerUnavailable = (state == .ledgerUnavailable)
        let ledgerBackedUp = max(0, ledger.cumulativeBackedUpCount)
        let ledgerFreed = max(0, ledger.cumulativeFreedBytes)
        let showsStatsCard: Bool
        let backedUpCount: Int
        let effectiveConfirmedBytes: Int64
        if isUnlocked {
            let effectiveBackedUp = max(ledgerBackedUp, fallbackStats.confirmedCount)
            effectiveConfirmedBytes = fallbackStats.confirmedBytes
            showsStatsCard = (effectiveBackedUp > 0 || ledgerFreed > 0 || effectiveConfirmedBytes > 0)
            backedUpCount = Int(clamping: effectiveBackedUp)
        } else {
            showsStatsCard = true
            backedUpCount = Int(clamping: ledgerBackedUp)
            effectiveConfirmedBytes = 0
        }
        var statMetrics: [BuyoutStatMetricModel] = []
        if showsStatsCard {
            statMetrics.append(
                BuyoutStatMetricModel(
                    id: "backedUp",
                    value: backedUpCount.formatted(.number.locale(resolvedLocale)),
                    label: L.s("ios_buyout_stat_backed_up_label", bundle: bundle),
                    accessibilityIdentifier: "buyoutStatsBackedUp"
                )
            )
            if ledgerFreed > 0 || !isUnlocked {
                statMetrics.append(
                    BuyoutStatMetricModel(
                        id: "freedSpace",
                        value: L.byteCount(ledgerFreed, locale: resolvedLocale),
                        label: L.s("ios_buyout_stat_freed_label", bundle: bundle),
                        accessibilityIdentifier: "buyoutStatsFreedSpace"
                    )
                )
            } else if effectiveConfirmedBytes > 0 {
                statMetrics.append(
                    BuyoutStatMetricModel(
                        id: "confirmedBytes",
                        value: L.byteCount(effectiveConfirmedBytes, locale: resolvedLocale),
                        label: L.s("ios_buyout_stat_total_bytes_label", bundle: bundle),
                        accessibilityIdentifier: "buyoutStatsFreedSpace"
                    )
                )
            }
        }

        let personalProduct = products.first { $0.id == EntitlementConstants.personalProductId }
        let familyProduct = products.first { $0.id == EntitlementConstants.familyProductId }

        let showsPurchaseSection: Bool
        let purchaseSectionHeader: String?
        let purchaseSectionFootnote: String?
        let personalButton: BuyoutProductButtonModel?
        let familyButton: BuyoutProductButtonModel?
        let hasMissingProducts: Bool

        switch unlockSource {
        case .family:
            showsPurchaseSection = false
            purchaseSectionHeader = nil
            purchaseSectionFootnote = nil
            personalButton = nil
            familyButton = nil
            hasMissingProducts = false
        case .earlyAdopter, .personal:
            showsPurchaseSection = true
            purchaseSectionHeader = L.s("ios_buyout_upgrade_family_heading", bundle: bundle)
            purchaseSectionFootnote = L.s("ios_buyout_upgrade_family_footnote", bundle: bundle)
            personalButton = nil
            familyButton = familyProduct.map { product in
                BuyoutProductButtonModel(
                    id: product.id,
                    kind: .family,
                    title: String(format: L.s("ios_buyout_button_upgrade_family", bundle: bundle), locale: resolvedLocale, formatDisplayPrice(product.displayPrice)),
                    accessibilityIdentifier: "buyoutFamilyButton",
                    isUpgrade: true
                )
            }
            hasMissingProducts = (familyButton == nil)
        case nil:
            showsPurchaseSection = true
            purchaseSectionHeader = nil
            purchaseSectionFootnote = L.s("ios_buyout_unpaid_purchase_footnote", bundle: bundle)
            personalButton = personalProduct.map { product in
                BuyoutProductButtonModel(
                    id: product.id,
                    kind: .personal,
                    title: String(format: L.s("ios_buyout_button_personal", bundle: bundle), locale: resolvedLocale, formatDisplayPrice(product.displayPrice)),
                    accessibilityIdentifier: "buyoutPersonalButton",
                    isUpgrade: false
                )
            }
            familyButton = familyProduct.map { product in
                BuyoutProductButtonModel(
                    id: product.id,
                    kind: .family,
                    title: String(format: L.s("ios_buyout_button_family", bundle: bundle), locale: resolvedLocale, formatDisplayPrice(product.displayPrice)),
                    accessibilityIdentifier: "buyoutFamilyButton",
                    isUpgrade: false
                )
            }
            hasMissingProducts = (personalButton == nil || familyButton == nil)
        }

        let valueAnchors: [BuyoutValueAnchorModel] = (isUnlocked && !includeValueAnchorsWhenUnlocked) ? [] : [
            BuyoutValueAnchorModel(
                id: "oneTime",
                iconName: "checkmark.circle.fill",
                title: L.s("ios_buyout_value_one_time_title", bundle: bundle),
                body: L.s("ios_buyout_value_one_time_body", bundle: bundle)
            ),
            BuyoutValueAnchorModel(
                id: "localOnly",
                iconName: "desktopcomputer",
                title: L.s("ios_buyout_value_local_only_title", bundle: bundle),
                body: L.s("ios_buyout_value_local_only_body", bundle: bundle)
            ),
            BuyoutValueAnchorModel(
                id: "neverLocked",
                iconName: "photo.on.rectangle.angled",
                title: L.s("ios_buyout_value_never_locked_title", bundle: bundle),
                body: L.s("ios_buyout_value_never_locked_body", bundle: bundle)
            ),
        ]

        // INV-IAP-6：仅当处于 .expiredReadOnly(canExtendGrace: true) 时才展示一次性 7 天宽限入口。
        let showsOneTimeGraceButton = (state == .expiredReadOnly(canExtendGrace: true))

        return BuyoutSummaryModel(
            navigationTitle: navigationTitle,
            isUnlocked: isUnlocked,
            unlockedBadgeText: unlockedBadgeText,
            unlockedDetailText: unlockedDetailText,
            isLedgerUnavailable: isLedgerUnavailable,
            ledgerUnavailableTitle: isLedgerUnavailable ? L.s("ios_buyout_hero_ledger_title", bundle: bundle) : nil,
            ledgerUnavailableBody: isLedgerUnavailable ? L.s("ios_buyout_hero_ledger_body", bundle: bundle) : nil,
            ledgerUnavailableRetryTitle: L.s("ios_buyout_hero_ledger_retry", bundle: bundle),
            showsStatsCard: showsStatsCard,
            statMetrics: statMetrics,
            showsPurchaseSection: showsPurchaseSection,
            purchaseSectionHeader: purchaseSectionHeader,
            purchaseSectionFootnote: purchaseSectionFootnote,
            personalButton: personalButton,
            familyButton: familyButton,
            hasMissingProducts: hasMissingProducts,
            valueAnchors: valueAnchors,
            showsOneTimeGraceButton: showsOneTimeGraceButton,
            oneTimeGraceTitle: L.s("ios_buyout_button_grace", bundle: bundle),
            oneTimeGraceFootnote: L.s("ios_buyout_grace_footnote", bundle: bundle)
        )
    }
}
