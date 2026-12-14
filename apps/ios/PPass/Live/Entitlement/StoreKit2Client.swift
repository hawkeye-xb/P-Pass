import Foundation
import PPassCore
import StoreKit
import UIKit

/// StoreKit 2 买断商品元数据（价格由系统 `Product.displayPrice` 动态提供）。
public struct BuyoutProduct: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let description: String
    public let displayPrice: String
    public let price: Decimal
    public let isFamilyShareable: Bool

    public var isFree: Bool {
        price == .zero
    }

    public init(
        id: String,
        displayName: String,
        description: String,
        displayPrice: String,
        price: Decimal,
        isFamilyShareable: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.displayPrice = displayPrice
        self.price = price
        self.isFamilyShareable = isFamilyShareable
    }
}

/// 已通过 StoreKit 2 验签的买断交易事件。
public struct VerifiedBuyoutTransaction: Equatable, Sendable {
    public let transactionId: UInt64
    public let productId: String
    public let isFamilyShared: Bool
    public let revocationDate: Date?

    public init(
        transactionId: UInt64,
        productId: String,
        isFamilyShared: Bool,
        revocationDate: Date?
    ) {
        self.transactionId = transactionId
        self.productId = productId
        self.isFamilyShared = isFamilyShared
        self.revocationDate = revocationDate
    }

    /// 仅当商品 ID 属于本模块买断商品且未被退款/撤销（`revocationDate == nil`）时有效（`INV-IAP-7`）。
    public var isActiveEntitlement: Bool {
        EntitlementConstants.allProductIdSet.contains(productId) && revocationDate == nil
    }
}

/// 发起购买后的确定性结果。
public enum BuyoutPurchaseOutcome: Equatable, Sendable {
    case purchased(VerifiedBuyoutTransaction)
    case userCancelled
    case pending
    case unverified(String)
}

public enum StoreKit2ClientError: Error, Equatable, CustomStringConvertible, Sendable {
    case productNotFound(String)
    case unverifiedTransaction(String)

    public var description: String {
        switch self {
        case let .productNotFound(productId):
            return "StoreKit product not found: \(productId)"
        case let .unverifiedTransaction(reason):
            return "StoreKit transaction failed verification: \(reason)"
        }
    }
}

/// StoreKit 2 抽象端口（生产走系统 `storekitd` XPC，测试可由真实 `SKTestSession` 或 stub 驱动）。
protocol StoreKit2Client: Sendable {
    func loadProducts() async throws -> [BuyoutProduct]
    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome
    func currentVerifiedEntitlements() async -> Set<String>
    func currentVerifiedTransactionIds() async -> Set<UInt64>
    func transactionUpdates() -> AsyncStream<VerifiedBuyoutTransaction>
    func cachedOriginalAppVersion() async -> Int64?
    func restorePurchases() async throws -> VerifiedPurchaseSnapshot
}

extension StoreKit2Client {
    func currentVerifiedTransactionIds() async -> Set<UInt64> { [] }
}

/// iOS 16+ 原生 `StoreKit 2` 客户端（零第三方 SDK、零额外网络请求）。
struct LiveStoreKit2Client: StoreKit2Client {
    init() {}

    func loadProducts() async throws -> [BuyoutProduct] {
        let products = try await Product.products(for: EntitlementConstants.allProductIds)
        let order = Dictionary(
            uniqueKeysWithValues: EntitlementConstants.allProductIds.enumerated().map { ($1, $0) }
        )
        return products
            .sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
            .map { product in
                BuyoutProduct(
                    id: product.id,
                    displayName: product.displayName,
                    description: product.description,
                    displayPrice: product.displayPrice,
                    price: product.price,
                    isFamilyShareable: product.isFamilyShareable
                )
            }
    }

    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome {
        let products = try await Product.products(for: [productId])
        guard let product = products.first else {
            throw StoreKit2ClientError.productNotFound(productId)
        }
        let result: Product.PurchaseResult
        if #available(iOS 18.2, *) {
            result = try await Self.purchaseOnMainActor(product)
        } else {
            result = try await product.purchase()
        }
        switch result {
        case let .success(.verified(transaction)):
            let mapped = Self.mapTransaction(transaction)
            await transaction.finish()
            return .purchased(mapped)
        case let .success(.unverified(_, verificationError)):
            return .unverified(verificationError.localizedDescription)
        case .userCancelled:
            return .userCancelled
        case .pending:
            return .pending
        @unknown default:
            return .pending
        }
    }

    static func activeEntitlementProductIds(from transactions: [VerifiedBuyoutTransaction]) -> Set<String> {
        Set(transactions.filter(\.isActiveEntitlement).map(\.productId))
    }

    static func activeEntitlementTransactionIds(from transactions: [VerifiedBuyoutTransaction]) -> Set<UInt64> {
        Set(transactions.filter(\.isActiveEntitlement).map(\.transactionId))
    }

    private func collectCurrentVerifiedTransactions() async -> [VerifiedBuyoutTransaction] {
        var collected: [VerifiedBuyoutTransaction] = []
        for await verification in Transaction.currentEntitlements {
            guard case let .verified(transaction) = verification else { continue }
            collected.append(Self.mapTransaction(transaction))
        }
        return collected
    }

    func currentVerifiedEntitlements() async -> Set<String> {
        let collected = await collectCurrentVerifiedTransactions()
        return Self.activeEntitlementProductIds(from: collected)
    }

    func currentVerifiedTransactionIds() async -> Set<UInt64> {
        let collected = await collectCurrentVerifiedTransactions()
        return Self.activeEntitlementTransactionIds(from: collected)
    }

    func transactionUpdates() -> AsyncStream<VerifiedBuyoutTransaction> {
        AsyncStream { continuation in
            let task = Task(priority: .userInitiated) {
                for await verification in Transaction.updates {
                    if Task.isCancelled { break }
                    guard case let .verified(transaction) = verification else { continue }
                    let mapped = Self.mapTransaction(transaction)
                    guard EntitlementConstants.allProductIdSet.contains(mapped.productId) else {
                        continue
                    }
                    await transaction.finish()
                    continuation.yield(mapped)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// 解析签名收据中的构建号（复用纯逻辑 `parseOriginalAppVersion`，Sandbox `"1.0"` 与营销版本号返回 `nil`）。
    static func parseBuildNumber(_ raw: String?) -> Int64? {
        EntitlementEvaluator.parseOriginalAppVersion(raw)
    }

    func cachedOriginalAppVersion() async -> Int64? {
        // 仅读系统缓存签名收据，启动期绝不弹 Apple ID 登录框。
        guard let verification = try? await AppTransaction.shared else {
            return nil
        }
        guard case let .verified(appTransaction) = verification else {
            return nil
        }
        return Self.parseBuildNumber(appTransaction.originalAppVersion)
    }

    func restorePurchases() async throws -> VerifiedPurchaseSnapshot {
        try await AppStore.sync()
        let originalVersion: Int64?
        if let refreshed = try? await AppTransaction.refresh(),
           case let .verified(appTransaction) = refreshed
        {
            originalVersion = Self.parseBuildNumber(appTransaction.originalAppVersion)
        } else {
            originalVersion = await cachedOriginalAppVersion()
        }
        let activeIds = await currentVerifiedEntitlements()
        return VerifiedPurchaseSnapshot(
            activeProductIds: activeIds,
            originalAppVersion: originalVersion
        )
    }

    @available(iOS 18.2, *)
    @MainActor
    private static func purchaseOnMainActor(_ product: Product) async throws -> Product.PurchaseResult {
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        if let activeScene {
            return try await product.purchase(confirmIn: activeScene)
        }
        return try await product.purchase()
    }

    private static func mapTransaction(_ transaction: StoreKit.Transaction) -> VerifiedBuyoutTransaction {
        VerifiedBuyoutTransaction(
            transactionId: transaction.id,
            productId: transaction.productID,
            isFamilyShared: transaction.ownershipType == .familyShared,
            revocationDate: transaction.revocationDate
        )
    }
}
