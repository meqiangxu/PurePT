import Foundation
import PurePTCore
import StoreKit

/// Production StoreKit 2 client backing the single non-consumable Mobile Pro purchase.
struct StoreKitMobileProClient: MobileProStoreClient {
  func loadProduct(productID: String) async throws -> MobileProStoreProduct {
    let products: [Product]
    do {
      products = try await Product.products(for: [productID])
    } catch {
      throw Self.mapError(error)
    }
    guard let product = products.first(where: { $0.id == productID }) else {
      throw MobileProStoreError.productUnavailable
    }
    return Self.snapshot(product)
  }

  private static func snapshot(_ product: Product) -> MobileProStoreProduct {
    MobileProStoreProduct(
      id: product.id,
      displayName: product.displayName,
      description: product.description,
      displayPrice: product.displayPrice,
      price: product.price,
      currencyCode: product.priceFormatStyle.currencyCode
    )
  }

  func purchase(
    productID: String, displayedProduct: MobileProStoreProduct?
  ) async throws -> MobileProPurchaseOutcome {
    let products: [Product]
    do {
      products = try await Product.products(for: [productID])
    } catch {
      throw Self.mapError(error)
    }
    guard let product = products.first(where: { $0.id == productID }) else {
      throw MobileProStoreError.productUnavailable
    }

    // Compare the exact Product that will be passed to StoreKit with the tapped quote.
    let current = Self.snapshot(product)
    if let displayedProduct,
      displayedProduct.price != current.price
        || displayedProduct.currencyCode != current.currencyCode
        || displayedProduct.displayPrice != current.displayPrice
    {
      return .priceChanged(current)
    }

    let result: Product.PurchaseResult
    do {
      result = try await product.purchase()
    } catch {
      throw Self.mapError(error)
    }

    switch result {
    case .success(let verification):
      switch verification {
      case .verified(let transaction):
        await transaction.finish()
        return .verified(Self.mapTransaction(transaction))
      case .unverified(_, let error):
        return .unverified(SafetyRedactor.redactError(error))
      }
    case .pending:
      return .pending
    case .userCancelled:
      return .userCancelled
    @unknown default:
      return .interrupted("")
    }
  }

  func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
    do {
      try await AppStore.sync()
    } catch {
      throw Self.mapError(error)
    }
    return try await currentEntitlementStatus(productID: productID)
  }

  func currentEntitlementStatus(
    productID: String
  ) async throws -> MobileProEntitlementCheckResult {
    var sawUnverifiedDetail: String?
    for await result in Transaction.currentEntitlements {
      switch result {
      case .verified(let transaction):
        guard transaction.productID == productID else { continue }
        let record = Self.mapTransaction(transaction)
        if record.isActiveEntitlement {
          return .entitled(record)
        }
      case .unverified(let transaction, let error):
        if transaction.productID == productID {
          sawUnverifiedDetail = SafetyRedactor.redactError(error)
        }
      }
    }

    if let latest = await Transaction.latest(for: productID) {
      switch latest {
      case .verified(let transaction):
        let record = Self.mapTransaction(transaction)
        if record.isActiveEntitlement {
          return .entitled(record)
        }
        if record.revocationDate != nil {
          return .revoked(record.revocationRecord())
        }
      case .unverified(_, let error):
        sawUnverifiedDetail = sawUnverifiedDetail ?? SafetyRedactor.redactError(error)
      }
    }

    if let sawUnverifiedDetail {
      return .verificationFailed(sawUnverifiedDetail)
    }
    return .notEntitled
  }

  func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
    AsyncStream { continuation in
      let task = Task {
        for await result in Transaction.updates {
          guard !Task.isCancelled else { break }
          switch result {
          case .verified(let transaction):
            guard transaction.productID == productID else { continue }
            await transaction.finish()
            continuation.yield(.verified(Self.mapTransaction(transaction)))
          case .unverified(let transaction, let error):
            guard transaction.productID == productID else { continue }
            continuation.yield(.unverified(SafetyRedactor.redactError(error)))
          }
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }

  private static func mapTransaction(
    _ transaction: Transaction
  ) -> MobileProTransactionRecord {
    let reason: MobileProRevocationReason?
    if let rawReason = transaction.revocationReason {
      switch rawReason {
      case .developerIssue:
        reason = .developerIssue
      case .other:
        reason = .other
      default:
        reason = .unknown
      }
    } else {
      reason = nil
    }
    return MobileProTransactionRecord(
      productID: transaction.productID,
      transactionID: transaction.id,
      originalTransactionID: transaction.originalID,
      purchaseDate: transaction.purchaseDate,
      revocationDate: transaction.revocationDate,
      revocationReason: reason,
      isUpgraded: transaction.isUpgraded,
      isFamilyShared: transaction.ownershipType == .familyShared
    )
  }

  private static func mapError(_ error: Error) -> MobileProStoreError {
    if error is CancellationError {
      return .userCancelled
    }
    if let storeError = error as? MobileProStoreError {
      return storeError
    }
    if let skError = error as? StoreKitError {
      switch skError {
      case .userCancelled:
        return .userCancelled
      case .networkError(let urlError):
        return .storeUnavailable(SafetyRedactor.redactError(urlError))
      case .systemError(let underlying):
        return .storeUnavailable(SafetyRedactor.redactError(underlying))
      case .notAvailableInStorefront:
        return .productUnavailable
      case .notEntitled:
        return .storeUnavailable(SafetyRedactor.redactError(skError))
      case .unknown:
        return .storeUnavailable(SafetyRedactor.redactError(skError))
      @unknown default:
        return .storeUnavailable(SafetyRedactor.redactError(skError))
      }
    }
    if let purchaseError = error as? Product.PurchaseError {
      switch purchaseError {
      case .purchaseNotAllowed:
        return .paymentNotAllowed
      case .productUnavailable:
        return .productUnavailable
      case .invalidQuantity, .ineligibleForOffer, .invalidOfferIdentifier,
        .invalidOfferPrice, .invalidOfferSignature, .missingOfferParameters:
        return .interrupted(SafetyRedactor.redactError(purchaseError))
      @unknown default:
        return .interrupted(SafetyRedactor.redactError(purchaseError))
      }
    }
    if let urlError = error as? URLError {
      return .storeUnavailable(SafetyRedactor.redactError(urlError))
    }
    let nsError = error as NSError
    if nsError.domain == SKErrorDomain, nsError.code == SKError.paymentCancelled.rawValue {
      return .userCancelled
    }
    if nsError.domain == NSURLErrorDomain {
      return .storeUnavailable(SafetyRedactor.redactError(error))
    }
    return .unknown(SafetyRedactor.redactError(error))
  }
}

/// Offline configurable stub client used in `--use-stub-backend` launches and unit tests.
actor StubMobileProStoreClient: MobileProStoreClient {
  var product: MobileProStoreProduct
  var loadError: MobileProStoreError?
  var purchaseOutcome: MobileProPurchaseOutcome
  var purchaseError: MobileProStoreError?
  var entitlementResult: MobileProEntitlementCheckResult
  var entitlementError: MobileProStoreError?
  var restoreResult: MobileProEntitlementCheckResult
  var restoreError: MobileProStoreError?

  private var continuations: [UUID: AsyncStream<MobileProTransactionUpdate>.Continuation] = [:]

  init(
    product: MobileProStoreProduct = MobileProStoreProduct(
      id: MobileProProductCatalog.productID,
      displayName: "PurePT Mobile Pro",
      description: "Save multiple servers and switch between them.",
      displayPrice: "$2.99",
      price: MobileProProductCatalog.unitedStatesPricing.launchPrice,
      currencyCode: "USD"
    ),
    purchaseOutcome: MobileProPurchaseOutcome = .verified(
      MobileProTransactionRecord(
        productID: MobileProProductCatalog.productID,
        transactionID: 1,
        originalTransactionID: 1,
        purchaseDate: Date(timeIntervalSince1970: 1_750_000_000)
      )
    ),
    entitlementResult: MobileProEntitlementCheckResult = .notEntitled,
    restoreResult: MobileProEntitlementCheckResult = .notEntitled
  ) {
    self.product = product
    self.purchaseOutcome = purchaseOutcome
    self.entitlementResult = entitlementResult
    self.restoreResult = restoreResult
  }

  func loadProduct(productID: String) async throws -> MobileProStoreProduct {
    if let loadError { throw loadError }
    guard product.id == productID else { throw MobileProStoreError.productUnavailable }
    return product
  }

  func purchase(
    productID: String, displayedProduct: MobileProStoreProduct?
  ) async throws -> MobileProPurchaseOutcome {
    if let purchaseError { throw purchaseError }
    return purchaseOutcome
  }

  func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
    if let restoreError { throw restoreError }
    return restoreResult
  }

  func currentEntitlementStatus(
    productID: String
  ) async throws -> MobileProEntitlementCheckResult {
    if let entitlementError { throw entitlementError }
    return entitlementResult
  }

  nonisolated func transactionUpdates(
    productID: String
  ) -> AsyncStream<MobileProTransactionUpdate> {
    let id = UUID()
    return AsyncStream { continuation in
      Task {
        await self.registerContinuation(id: id, continuation: continuation)
      }
      continuation.onTermination = { _ in
        Task {
          await self.removeContinuation(id: id)
        }
      }
    }
  }

  var hasUpdateSubscriber: Bool { !continuations.isEmpty }

  func emitUpdate(_ update: MobileProTransactionUpdate) {
    for continuation in continuations.values {
      continuation.yield(update)
    }
  }

  private func registerContinuation(
    id: UUID,
    continuation: AsyncStream<MobileProTransactionUpdate>.Continuation
  ) {
    continuations[id] = continuation
  }

  private func removeContinuation(id: UUID) {
    continuations[id] = nil
  }
}
