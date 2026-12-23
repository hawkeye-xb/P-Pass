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

@MainActor
final class BuyoutViewModel: ObservableObject {
    @Published var busy = false
    @Published var loadingProducts = false
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    private var pendingOfferCodeSnapshot: BuyoutRedemptionSnapshot?

    func reloadProductsIfNeeded(app: AppModel, force: Bool = false) async {
        guard !loadingProducts else { return }
        if !force, !BuyoutProjection.hasMissingProducts(app.buyoutProducts, for: app.entitlementState) { return }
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

    func retryEntitlementVerification(app: AppModel) async {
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

    func purchase(productId: String, app: AppModel) async {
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

    func activateGrace(app: AppModel) {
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

    func restorePurchases(app: AppModel) async {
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

    func prepareOfferCodeRedemption(app: AppModel) {
        pendingOfferCodeSnapshot = BuyoutRedemptionSnapshot(
            state: app.entitlementState,
            verifiedTransactionIds: app.verifiedEntitlementTransactionIds
        )
    }

    @discardableResult
    func handleOfferCodeRedemption(_ result: Result<Void, any Error>, app: AppModel) -> Task<Void, Never>? {
        let capturedBefore = pendingOfferCodeSnapshot
        pendingOfferCodeSnapshot = nil
        switch result {
        case .success:
            let before = capturedBefore ?? BuyoutRedemptionSnapshot(
                state: app.entitlementState,
                verifiedTransactionIds: app.verifiedEntitlementTransactionIds
            )
            return Task { @MainActor [weak self, weak app] in
                guard let self, let app else { return }
                await app.refreshEntitlement()
                let after = BuyoutRedemptionSnapshot(
                    state: app.entitlementState,
                    verifiedTransactionIds: app.verifiedEntitlementTransactionIds
                )
                if BuyoutProjection.didOfferCodeRedemptionSucceed(before: before, after: after) {
                    self.errorMessage = nil
                    let msg = L.s("ios_buyout_purchase_unlocked_toast")
                    self.statusMessage = msg
                    app.buyoutToast = msg
                    Haptics.success()
                }
            }
        case let .failure(error):
            if error is CancellationError { return nil }
            if let skError = error as? StoreKitError, case .userCancelled = skError { return nil }
            errorMessage = error.localizedDescription
            Haptics.failure()
            return nil
        }
    }
}

struct BuyoutSummaryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var app: AppModel

    let trigger: BuyoutPresentationTrigger
    var showsCloseButton: Bool = true

    @StateObject private var viewModel = BuyoutViewModel()
    @State private var showOfferCodeRedemption = false

    private var includeDemoValueAnchors: Bool {
        #if DEBUG
        return app.backend.isDemo && LaunchRoute.current == .buyout
        #else
        return false
        #endif
    }

    var body: some View {
        let model = BuyoutProjection.summary(
            state: app.entitlementState,
            ledger: app.entitlementLedger,
            products: app.buyoutProducts,
            trigger: trigger,
            fallbackStats: app.buyoutFallbackBackupStats,
            includeValueAnchorsWhenUnlocked: includeDemoValueAnchors
        )
        let content = BuyoutSummaryContent(
            model: model,
            showsCloseButton: showsCloseButton,
            busy: viewModel.busy,
            loadingProducts: viewModel.loadingProducts,
            statusMessage: viewModel.statusMessage,
            errorMessage: viewModel.errorMessage,
            onRetryVerification: { Task { await viewModel.retryEntitlementVerification(app: app) } },
            onReloadProducts: { Task { await viewModel.reloadProductsIfNeeded(app: app, force: true) } },
            onPurchase: { productId in Task { await viewModel.purchase(productId: productId, app: app) } },
            onActivateGrace: { viewModel.activateGrace(app: app) },
            onRestore: { Task { await viewModel.restorePurchases(app: app) } },
            onRedeem: {
                viewModel.prepareOfferCodeRedemption(app: app)
                showOfferCodeRedemption = true
            },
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
            viewModel.handleOfferCodeRedemption(result, app: app)
        }
        .task {
            if app.entitlementState.isUnlocked {
                await app.refreshBuyoutFallbackStats()
            }
            if BuyoutProjection.hasMissingProducts(app.buyoutProducts, for: app.entitlementState) {
                await viewModel.reloadProductsIfNeeded(app: app)
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active, BuyoutProjection.hasMissingProducts(app.buyoutProducts, for: app.entitlementState) {
                Task { await viewModel.reloadProductsIfNeeded(app: app) }
            }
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

            if model.showsStatsCard, !model.statMetrics.isEmpty {
                Section {
                    HStack(spacing: 0) {
                        ForEach(model.statMetrics) { metric in
                            BuyoutStatMetricColumn(
                                metric: metric,
                                showsLeadingDivider: metric.id != model.statMetrics.first?.id
                            )
                        }
                    }
                    .padding(.vertical, 12)
                }
                .ppTinted(PPUI.Surface.settingsCard)
            }

            if model.showsPurchaseSection {
                purchaseSection
            }

            if !model.valueAnchors.isEmpty {
                valueAnchorsSection
            }

            if model.showsOneTimeGraceButton {
                Section {
                    Button(action: onActivateGrace) {
                        HStack {
                            Text(model.oneTimeGraceTitle)
                                .font(PPFont.bodyMedium)
                                .foregroundStyle(PPColor.ink)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(PPFont.caption)
                                .foregroundStyle(PPColor.ink40)
                        }
                        .contentShape(Rectangle())
                        .opacity(busy ? 0.5 : 1)
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("buyoutOneTimeGraceButton")
                } footer: {
                    Text(model.oneTimeGraceFootnote)
                        .font(PPFont.caption)
                        .foregroundStyle(PPColor.ink40)
                }
                .ppTinted(PPUI.Surface.settingsCard)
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
            VStack(alignment: .leading, spacing: 12) {
                if let personal = model.personalButton {
                    PPButton(title: personal.title, kind: .main, enabled: !busy) {
                        onPurchase(personal.id)
                    }
                    .accessibilityIdentifier(personal.accessibilityIdentifier)
                }
                if let family = model.familyButton {
                    PPButton(
                        title: family.title,
                        kind: family.isUpgrade ? .upgrade : .quiet,
                        enabled: !busy,
                        systemImage: family.isUpgrade ? "person.3.fill" : nil
                    ) {
                        onPurchase(family.id)
                    }
                    .accessibilityIdentifier(family.accessibilityIdentifier)
                }
                if model.hasMissingProducts {
                    if model.personalButton != nil || model.familyButton != nil {
                        PPDivider()
                    }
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
                if let footnote = model.purchaseSectionFootnote {
                    Text(footnote)
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink60)
                        .accessibilityIdentifier("buyoutPurchaseFootnote")
                }
            }
            .padding(.vertical, 6)
        } header: {
            if let header = model.purchaseSectionHeader {
                Text(header)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .textCase(nil)
            }
        }
        .ppTinted(PPUI.Surface.settingsCard)
    }

    @ViewBuilder
    private var valueAnchorsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(model.valueAnchors) { anchor in
                    BuyoutValueAnchorRow(anchor: anchor)
                }
            }
            .padding(.vertical, 6)
        }
        .ppTinted(PPUI.Surface.settingsCard)
    }
}

struct BuyoutStatMetricColumn: View {
    let metric: BuyoutStatMetricModel
    let showsLeadingDivider: Bool

    var body: some View {
        HStack(spacing: 0) {
            if showsLeadingDivider {
                Rectangle()
                    .fill(PPColor.divider)
                    .frame(width: 1, height: 34)
            }
            VStack(spacing: 4) {
                Text(metric.value)
                    .font(PPFont.title2)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(PPColor.ink)
                Text(metric.label)
                    .font(PPFont.caption)
                    .foregroundStyle(PPColor.ink40)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(metric.accessibilityIdentifier)
        }
    }
}

struct BuyoutValueAnchorRow: View {
    let anchor: BuyoutValueAnchorModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: anchor.iconName)
                .font(PPFont.subheadlineBold)
                .foregroundStyle(PPColor.safe)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(anchor.title)
                    .font(PPFont.subheadlineBold)
                    .foregroundStyle(PPColor.ink)
                Text(anchor.body)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink60)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("buyoutValueAnchor_\(anchor.id)")
    }
}
