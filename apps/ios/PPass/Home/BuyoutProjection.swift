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
    let backedUpLine: String
    let freedSpaceLine: String
    let zeroCloudLine: String
    let personalButton: BuyoutProductButtonModel?
    let familyButton: BuyoutProductButtonModel?
    let hasMissingProducts: Bool
    let showsOneTimeGraceButton: Bool
    let oneTimeGraceTitle: String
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
                subtitle: unlockSourceLabel(source, bundle: bundle),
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

    static func summary(
        state: EntitlementState,
        ledger: TrialLedgerRecord,
        products: [BuyoutProduct],
        trigger: BuyoutPresentationTrigger,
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
        let isUnlocked: Bool
        if case let .unlocked(source) = state {
            isUnlocked = true
            let sourceName = unlockSourceLabel(source, bundle: bundle)
            unlockedBadgeText = String(format: L.s("ios_buyout_unlocked_badge_format", bundle: bundle), locale: resolvedLocale, sourceName)
            unlockedDetailText = L.s("ios_buyout_unlocked_detail", bundle: bundle)
        } else {
            isUnlocked = false
        }

        let isLedgerUnavailable = (state == .ledgerUnavailable)
        let backedUpCount = Int(clamping: max(0, ledger.cumulativeBackedUpCount))
        let backedUpLine = String(
            format: L.s("ios_buyout_stats_backed_up", bundle: bundle),
            locale: resolvedLocale,
            backedUpCount
        )
        let freedFormatted = ByteCountFormatter.string(
            fromByteCount: max(0, ledger.cumulativeFreedBytes),
            countStyle: .file
        )
        let freedSpaceLine = String(
            format: L.s("ios_buyout_stats_freed_space", bundle: bundle),
            locale: resolvedLocale,
            freedFormatted
        )
        let zeroCloudLine = L.s("ios_buyout_stats_zero_cloud", bundle: bundle)

        let personalProduct = products.first { $0.id == EntitlementConstants.personalProductId }
        let familyProduct = products.first { $0.id == EntitlementConstants.familyProductId }

        let personalButton = personalProduct.map { product in
            BuyoutProductButtonModel(
                id: product.id,
                kind: .personal,
                title: String(format: L.s("ios_buyout_button_personal", bundle: bundle), locale: resolvedLocale, product.displayPrice),
                accessibilityIdentifier: "buyoutPersonalButton"
            )
        }
        let familyButton = familyProduct.map { product in
            BuyoutProductButtonModel(
                id: product.id,
                kind: .family,
                title: String(format: L.s("ios_buyout_button_family", bundle: bundle), locale: resolvedLocale, product.displayPrice),
                accessibilityIdentifier: "buyoutFamilyButton"
            )
        }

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
            backedUpLine: backedUpLine,
            freedSpaceLine: freedSpaceLine,
            zeroCloudLine: zeroCloudLine,
            personalButton: personalButton,
            familyButton: familyButton,
            hasMissingProducts: personalButton == nil || familyButton == nil,
            showsOneTimeGraceButton: showsOneTimeGraceButton,
            oneTimeGraceTitle: L.s("ios_buyout_button_grace", bundle: bundle)
        )
    }
}
