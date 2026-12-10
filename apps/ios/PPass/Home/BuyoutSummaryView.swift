import PPassCore
import StoreKit
import SwiftUI

struct BuyoutStatusRowView: View {
    let state: EntitlementState

    var body: some View {
        let model = BuyoutProjection.statusRow(state: state)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(PPFont.body)
                    .foregroundStyle(titleColor(model.tone))
                if let subtitle = model.subtitle {
                    Text(subtitle)
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink40)
                }
            }
            Spacer(minLength: 8)
            Text(model.trailingText)
                .font(PPFont.subheadline)
                .foregroundStyle(trailingColor(model.tone))
        }
        .contentShape(Rectangle())
    }

    private func titleColor(_ tone: BuyoutStatusTone) -> Color {
        switch tone {
        case .act: return PPColor.act
        case .safe: return PPColor.safe
        case .waiting: return PPColor.waiting
        case .neutral: return PPColor.ink
        }
    }

    private func trailingColor(_ tone: BuyoutStatusTone) -> Color {
        switch tone {
        case .act: return PPColor.act
        case .safe: return PPColor.safe
        case .waiting: return PPColor.waiting
        case .neutral: return PPColor.ink40
        }
    }
}

struct BuyoutSummaryView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppModel

    let trigger: BuyoutPresentationTrigger
    var showsCloseButton: Bool = true

    @State private var busy = false
    @State private var loadingProducts = false
    @State private var showOfferCodeRedemption = false
    @State private var showWhyOneTimePricing = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        let model = BuyoutProjection.summary(
            state: app.entitlementState,
            ledger: app.entitlementLedger,
            products: app.buyoutProducts,
            trigger: trigger
        )
        let content = BuyoutSummaryContent(
            model: model,
            showsCloseButton: showsCloseButton,
            busy: busy,
            loadingProducts: loadingProducts,
            statusMessage: statusMessage,
            errorMessage: errorMessage,
            showWhyOneTimePricing: $showWhyOneTimePricing,
            onRetryVerification: { Task { await retryEntitlementVerification() } },
            onReloadProducts: { Task { await reloadProductsIfNeeded(force: true) } },
            onPurchase: { productId in Task { await purchase(productId: productId) } },
            onActivateGrace: { activateGrace() },
            onRestore: { Task { await restorePurchases() } },
            onRedeem: { showOfferCodeRedemption = true },
            onClose: { dismiss() }
        )
        Group {
            if showsCloseButton {
                NavigationStack {
                    content
                }
            } else {
                content
            }
        }
        .offerCodeRedemption(isPresented: $showOfferCodeRedemption) { result in
            handleOfferCodeRedemption(result)
        }
        .task {
            if app.buyoutProducts.isEmpty && !app.entitlementState.isUnlocked {
                await reloadProductsIfNeeded()
            }
        }
    }

    @MainActor
    private func reloadProductsIfNeeded(force: Bool = false) async {
        guard !loadingProducts else { return }
        if !force, !app.buyoutProducts.isEmpty { return }
        loadingProducts = true
        if force {
            errorMessage = nil
        }
        defer { loadingProducts = false }
        do {
            _ = try await app.reloadBuyoutProducts()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func retryEntitlementVerification() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        statusMessage = nil
        defer { busy = false }
        await app.refreshEntitlement()
        if let err = app.entitlementError, app.entitlementState == .ledgerUnavailable {
            errorMessage = err
        }
    }

    @MainActor
    private func purchase(productId: String) async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        statusMessage = nil
        defer { busy = false }
        do {
            let outcome = try await app.purchaseBuyout(productId: productId)
            switch outcome {
            case .purchased:
                let unlockedMsg = L.s("ios_buyout_purchase_unlocked_toast")
                statusMessage = unlockedMsg
                app.buyoutToast = unlockedMsg
                Haptics.success()
            case .userCancelled:
                break
            case .pending:
                statusMessage = L.s("ios_buyout_purchase_pending")
            case let .unverified(reason):
                errorMessage = L.f("ios_buyout_purchase_unverified", reason)
                Haptics.failure()
            }
        } catch {
            errorMessage = error.localizedDescription
            Haptics.failure()
        }
    }

    @MainActor
    private func activateGrace() {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        statusMessage = nil
        defer { busy = false }
        do {
            try app.activateOneTimeGrace()
            let msg = L.s("ios_buyout_grace_activated_toast")
            statusMessage = msg
            app.buyoutToast = msg
            Haptics.success()
        } catch {
            errorMessage = error.localizedDescription
            Haptics.failure()
        }
    }

    @MainActor
    private func restorePurchases() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        statusMessage = nil
        defer { busy = false }
        do {
            try await app.restoreBuyoutPurchases()
            if app.entitlementState.isUnlocked {
                let msg = L.s("ios_buyout_restore_unlocked")
                statusMessage = msg
                app.buyoutToast = msg
                Haptics.success()
            } else {
                statusMessage = L.s("ios_buyout_restore_none")
            }
        } catch {
            errorMessage = error.localizedDescription
            Haptics.failure()
        }
    }

    @MainActor
    private func handleOfferCodeRedemption(_ result: Result<Void, any Error>) {
        switch result {
        case .success:
            Task {
                await app.refreshEntitlement()
                if app.entitlementState.isUnlocked {
                    let msg = L.s("ios_buyout_purchase_unlocked_toast")
                    statusMessage = msg
                    app.buyoutToast = msg
                    Haptics.success()
                }
            }
        case let .failure(error):
            if error is CancellationError { return }
            if let skError = error as? StoreKitError, case .userCancelled = skError { return }
            errorMessage = error.localizedDescription
            Haptics.failure()
        }
    }
}

private extension EntitlementState {
    var isUnlocked: Bool {
        if case .unlocked = self { return true }
        return false
    }
}

struct BuyoutSummaryContent: View {
    let model: BuyoutSummaryModel
    let showsCloseButton: Bool
    let busy: Bool
    let loadingProducts: Bool
    let statusMessage: String?
    let errorMessage: String?
    @Binding var showWhyOneTimePricing: Bool
    let onRetryVerification: () -> Void
    let onReloadProducts: () -> Void
    let onPurchase: (String) -> Void
    let onActivateGrace: () -> Void
    let onRestore: () -> Void
    let onRedeem: () -> Void
    let onClose: () -> Void

    var body: some View {
        List {
            if model.isUnlocked, let badge = model.unlockedBadgeText {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(badge, systemImage: "checkmark.seal.fill")
                            .font(PPFont.cardTitle)
                            .foregroundStyle(PPColor.safe)
                            .accessibilityIdentifier("buyoutUnlockedBadge")
                        if let detail = model.unlockedDetailText {
                            Text(detail)
                                .font(PPFont.cardBody)
                                .foregroundStyle(PPColor.ink60)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .ppTinted(PPColor.safeBg)
            }

            if model.isLedgerUnavailable,
               let title = model.ledgerUnavailableTitle,
               let bodyText = model.ledgerUnavailableBody
            {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(title)
                            .font(PPFont.cardTitle)
                            .foregroundStyle(PPColor.waiting)
                            .accessibilityIdentifier("buyoutLedgerUnavailableTitle")
                        Text(bodyText)
                            .font(PPFont.cardBody)
                            .foregroundStyle(PPColor.ink60)
                        PPButton(title: model.ledgerUnavailableRetryTitle, kind: .quiet, enabled: !busy, action: onRetryVerification)
                            .accessibilityIdentifier("buyoutRetryVerificationButton")
                    }
                    .padding(.vertical, 6)
                }
                .ppTinted(PPColor.waitingBg)
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.backedUpLine)
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                        .accessibilityIdentifier("buyoutStatsBackedUp")
                    Text(model.freedSpaceLine)
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                        .accessibilityIdentifier("buyoutStatsFreedSpace")
                    PPDivider()
                    Text(model.zeroCloudLine)
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink60)
                        .accessibilityIdentifier("buyoutStatsZeroCloud")
                }
                .padding(.vertical, 6)
            } header: {
                Text(L.s("ios_buyout_stats_heading"))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .textCase(nil)
            }
            .ppTinted(PPUI.Surface.settingsCard)

            if !model.isUnlocked {
                purchaseSection
            }

            if model.showsOneTimeGraceButton {
                Section {
                    PPButton(title: model.oneTimeGraceTitle, kind: .quiet, enabled: !busy, action: onActivateGrace)
                        .accessibilityIdentifier("buyoutOneTimeGraceButton")
                }
                .ppTinted(PPColor.waitingBg)
            }

            if let statusMessage {
                Section {
                    Text(statusMessage)
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.safe)
                        .accessibilityIdentifier("buyoutStatusMessage")
                }
                .ppTinted(PPColor.safeBg)
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.act)
                        .accessibilityIdentifier("buyoutErrorMessage")
                }
                .ppTinted(PPColor.actBg)
            }

            Section {
                Button(action: onRestore) {
                    Text(L.s("ios_buyout_restore_button"))
                        .font(PPFont.body)
                        .foregroundStyle(PPColor.ink)
                }
                .disabled(busy)
                .accessibilityIdentifier("buyoutRestoreButton")

                Button(action: onRedeem) {
                    Text(L.s("ios_buyout_redeem_button"))
                        .font(PPFont.body)
                        .foregroundStyle(PPColor.ink)
                }
                .disabled(busy)
                .accessibilityIdentifier("buyoutRedeemButton")

                DisclosureGroup(
                    isExpanded: $showWhyOneTimePricing,
                    content: {
                        Text(L.s("ios_buyout_why_body"))
                            .font(PPFont.footnote)
                            .foregroundStyle(PPColor.ink60)
                            .padding(.vertical, 4)
                    },
                    label: {
                        Text(L.s("ios_buyout_why_button"))
                            .font(PPFont.body)
                            .foregroundStyle(PPColor.ink)
                    }
                )
                .accessibilityIdentifier("buyoutWhyDisclosure")
            }
            .ppTinted(PPUI.Surface.settingsCard)
        }
        .listStyle(.insetGrouped)
        .ppList()
        .ppCardSpacing()
        .ppNavBar()
        .navigationTitle(model.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.s("ios_buyout_unpaired_close"), action: onClose)
                        .accessibilityIdentifier("buyoutCloseButton")
                }
            }
        }
    }

    @ViewBuilder
    private var purchaseSection: some View {
        Section {
            if model.personalButton == nil && model.familyButton == nil {
                VStack(alignment: .leading, spacing: 10) {
                    if loadingProducts {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L.s("ios_buyout_products_loading"))
                                .font(PPFont.cardBody)
                                .foregroundStyle(PPColor.ink60)
                        }
                        .accessibilityIdentifier("buyoutProductsLoading")
                    } else {
                        Text(L.s("ios_buyout_products_unavailable"))
                            .font(PPFont.cardBody)
                            .foregroundStyle(PPColor.ink60)
                            .accessibilityIdentifier("buyoutProductsUnavailable")
                        PPButton(title: L.s("ios_buyout_products_reload"), kind: .quiet, enabled: !busy, action: onReloadProducts)
                            .accessibilityIdentifier("buyoutReloadProductsButton")
                    }
                }
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 12) {
                    if let personal = model.personalButton {
                        PPButton(title: personal.title, kind: .main, enabled: !busy) {
                            onPurchase(personal.id)
                        }
                        .accessibilityIdentifier(personal.accessibilityIdentifier)
                    }
                    if let family = model.familyButton {
                        PPButton(title: family.title, kind: .quiet, enabled: !busy) {
                            onPurchase(family.id)
                        }
                        .accessibilityIdentifier(family.accessibilityIdentifier)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .ppTinted(PPUI.Surface.settingsCard)
    }
}
