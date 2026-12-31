import Foundation
import Observation

/// StoreKit 2 product metadata, pricing plans, and shipped feature catalog for PurePT Mobile Pro.
public enum MobileProProductCatalog: Sendable {
  /// Non-consumable App Store product ID shared by iPhone and iPad.
  public static let productID = "com.purept.ios.pro"

  /// Reference pricing plan documented for App Store Connect launch setup.
  public struct StorefrontPricingPlan: Equatable, Hashable, Sendable {
    /// ISO 3166-1 alpha-2 storefront code (for example `CN` or `US`).
    public let storefrontCode: String
    /// ISO 4217 currency code (for example `CNY` or `USD`).
    public let currencyCode: String
    /// Planned launch offer price before switching to standard pricing.
    public let launchPrice: Decimal
    /// Planned standard non-consumable price after the launch offer ends.
    public let standardPrice: Decimal

    /// Creates a storefront pricing reference plan.
    public init(
      storefrontCode: String,
      currencyCode: String,
      launchPrice: Decimal,
      standardPrice: Decimal
    ) {
      self.storefrontCode = storefrontCode
      self.currencyCode = currencyCode
      self.launchPrice = launchPrice
      self.standardPrice = standardPrice
    }
  }

  /// Mainland China reference pricing plan (¥18 launch, ¥38 standard).
  public static let chinaMainlandPricing = StorefrontPricingPlan(
    storefrontCode: "CN",
    currencyCode: "CNY",
    launchPrice: Decimal(18),
    standardPrice: Decimal(38)
  )

  /// United States reference pricing plan (US$2.99 launch, US$5.99 standard).
  public static let unitedStatesPricing = StorefrontPricingPlan(
    storefrontCode: "US",
    currencyCode: "USD",
    launchPrice: Decimal(sign: .plus, exponent: -2, significand: 299),
    standardPrice: Decimal(sign: .plus, exponent: -2, significand: 599)
  )

  /// All documented launch-vs-standard reference plans for pre-launch verification.
  public static let referencePricingPlans: [StorefrontPricingPlan] = [
    chinaMainlandPricing,
    unitedStatesPricing,
  ]

  /// Returns only Mobile Pro benefits that are currently shipped in this build.
  public static var shippedBenefits: [MobileProFeature] {
    MobileProFeature.allCases.filter(\.isShippedInCurrentRelease)
  }
}

/// Delivery phase grouping Mobile Pro features unlocked by the single purchase.
public enum MobileProReleasePhase: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
  /// Phase 2 Mobile Pro features.
  case phase2
  /// Phase 3 Mobile Pro additions included automatically when shipped.
  case phase3
}

/// Mobile Pro features unlocked by the single non-consumable purchase.
public enum MobileProFeature: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
  /// Save and switch between multiple Transmission and qBittorrent servers.
  case multipleServers
  /// View transfers from multiple servers in a single combined list (`#349`).
  case combinedTransferView
  /// Share `.torrent` files and `magnet:` links from Safari or Files (`#350`).
  case shareExtension
  /// Remote directory presets, auto-categorization rules, and safe batch actions (`#351`).
  case directoryPresetsAndBatchActions
  /// Live Activities, Dynamic Island, and Home Screen widgets (Phase 3).
  case liveActivitiesAndWidgets
  /// Opt-in iCloud configuration sync across Mac, iPhone, and iPad (Phase 3).
  case iCloudConfigurationSync
  /// Advanced seeding statistics and historical trends (Phase 3).
  case advancedStatistics

  /// Stable feature identifier.
  public var id: String { rawValue }

  /// Planned delivery phase for this feature.
  public var releasePhase: MobileProReleasePhase {
    switch self {
    case .multipleServers, .combinedTransferView, .shareExtension,
      .directoryPresetsAndBatchActions:
      return .phase2
    case .liveActivitiesAndWidgets, .iCloudConfigurationSync, .advancedStatistics:
      return .phase3
    }
  }

  /// Whether this feature is shipped in the current build and allowed on the upgrade screen.
  public var isShippedInCurrentRelease: Bool {
    switch self {
    case .multipleServers, .combinedTransferView, .shareExtension,
      .directoryPresetsAndBatchActions:
      return true
    case .liveActivitiesAndWidgets, .iCloudConfigurationSync, .advancedStatistics:
      return false
    }
  }

  /// Localized short display title for UI surfaces.
  public var title: String {
    switch self {
    case .multipleServers:
      return L10n.string("Multiple Saved Servers")
    case .combinedTransferView:
      return L10n.string("Combined Transfer List")
    case .shareExtension:
      return L10n.string("Safari & Files Share Extension")
    case .directoryPresetsAndBatchActions:
      return L10n.string("Directory Presets & Batch Actions")
    case .liveActivitiesAndWidgets:
      return L10n.string("Live Activities & Widgets")
    case .iCloudConfigurationSync:
      return L10n.string("Opt-in iCloud Sync")
    case .advancedStatistics:
      return L10n.string("Advanced Statistics & Trends")
    }
  }

  /// Localized concise benefit description for UI surfaces.
  public var summary: String {
    switch self {
    case .multipleServers:
      return L10n.string(
        "Save multiple Transmission and qBittorrent servers and switch between them at any time."
      )
    case .combinedTransferView:
      return L10n.string("Manage transfers across saved servers in one combined list.")
    case .shareExtension:
      return L10n.string(
        "Send torrent files and magnet links directly from Safari or Files."
      )
    case .directoryPresetsAndBatchActions:
      return L10n.string("Reuse directory presets, category rules, and safe batch controls.")
    case .liveActivitiesAndWidgets:
      return L10n.string("Track transfer progress from Live Activities and Home Screen widgets.")
    case .iCloudConfigurationSync:
      return L10n.string("Sync non-sensitive server configuration across your Apple devices.")
    case .advancedStatistics:
      return L10n.string("Explore extended seeding statistics and long-term transfer trends.")
    }
  }

  /// SF Symbol name representing this feature.
  public var symbolName: String {
    switch self {
    case .multipleServers:
      return "server.rack"
    case .combinedTransferView:
      return "rectangle.stack"
    case .shareExtension:
      return "square.and.arrow.up"
    case .directoryPresetsAndBatchActions:
      return "folder.badge.gearshape"
    case .liveActivitiesAndWidgets:
      return "widget.small"
    case .iCloudConfigurationSync:
      return "icloud"
    case .advancedStatistics:
      return "chart.line.uptrend.xyaxis"
    }
  }
}

/// Core capabilities that remain permanently free regardless of purchase or revocation state.
public enum MobileFreeCapability: String, CaseIterable, Identifiable, Hashable, Sendable {
  /// Everyday management of one Transmission or qBittorrent server.
  case singleServerConnection
  /// PT Safe Mode verification and enforcement.
  case ptSafeMode
  /// Hit & Run rules, countdowns, and removal warnings.
  case hitAndRunProtection
  /// Passkey, token, and cookie redaction across UI, previews, and diagnostics.
  case passkeyRedaction
  /// Manual in-app import of `.torrent` files and `magnet:` links.
  case manualImport
  /// Basic pause, resume, reannounce, and removal controls.
  case basicTransferControls

  /// Stable capability identifier.
  public var id: String { rawValue }

  /// Localized concise label describing the always-free capability.
  public var title: String {
    switch self {
    case .singleServerConnection:
      return L10n.string("One Full Server Connection")
    case .ptSafeMode:
      return L10n.string("PT Safe Mode Verification")
    case .hitAndRunProtection:
      return L10n.string("H&R Rules & Deletion Protection")
    case .passkeyRedaction:
      return L10n.string("Passkey & Secret Redaction")
    case .manualImport:
      return L10n.string("Manual Torrent & Magnet Import")
    case .basicTransferControls:
      return L10n.string("Pause, Resume, Reannounce & Remove")
    }
  }

  /// SF Symbol name representing this capability.
  public var symbolName: String {
    switch self {
    case .singleServerConnection:
      return "server.rack"
    case .ptSafeMode:
      return "lock.shield.fill"
    case .hitAndRunProtection:
      return "shield.checkered"
    case .passkeyRedaction:
      return "eye.slash"
    case .manualImport:
      return "plus.circle"
    case .basicTransferControls:
      return "arrow.up.arrow.down.circle"
    }
  }
}

/// Reason attached to a verified StoreKit transaction revocation.
public enum MobileProRevocationReason: String, Codable, Equatable, Hashable, Sendable {
  /// Refund or revocation issued due to a developer or app issue.
  case developerIssue
  /// Refund or revocation issued for another reason.
  case other
  /// StoreKit did not report a specific revocation reason.
  case unknown
}

/// Verified unlock metadata persisted for offline launches and extension parity.
public struct MobileProUnlockRecord: Codable, Equatable, Hashable, Sendable {
  /// Purchased product identifier.
  public let productID: String
  /// Latest verified StoreKit transaction identifier.
  public let transactionID: UInt64
  /// Original StoreKit transaction identifier retained across restores and price changes.
  public let originalTransactionID: UInt64
  /// Original purchase date recorded by StoreKit.
  public let purchaseDate: Date
  /// Whether entitlement was granted via Family Sharing.
  public let isFamilyShared: Bool

  /// Creates a verified unlock record.
  public init(
    productID: String,
    transactionID: UInt64,
    originalTransactionID: UInt64,
    purchaseDate: Date,
    isFamilyShared: Bool = false
  ) {
    self.productID = productID
    self.transactionID = transactionID
    self.originalTransactionID = originalTransactionID
    self.purchaseDate = purchaseDate
    self.isFamilyShared = isFamilyShared
  }
}

/// Verified revocation metadata distinguishing refunds from temporary store outages.
public struct MobileProRevocationRecord: Codable, Equatable, Hashable, Sendable {
  /// Revoked product identifier.
  public let productID: String
  /// Verified StoreKit transaction identifier.
  public let transactionID: UInt64
  /// Original StoreKit transaction identifier.
  public let originalTransactionID: UInt64
  /// Original purchase date recorded by StoreKit.
  public let purchaseDate: Date
  /// Date StoreKit recorded the revocation or refund.
  public let revocationDate: Date
  /// Reason reported by StoreKit for the revocation.
  public let reason: MobileProRevocationReason

  /// Creates a verified revocation record.
  public init(
    productID: String,
    transactionID: UInt64,
    originalTransactionID: UInt64,
    purchaseDate: Date,
    revocationDate: Date,
    reason: MobileProRevocationReason = .unknown
  ) {
    self.productID = productID
    self.transactionID = transactionID
    self.originalTransactionID = originalTransactionID
    self.purchaseDate = purchaseDate
    self.revocationDate = revocationDate
    self.reason = reason
  }
}

/// Normalized, verified StoreKit transaction fields mapped outside `PurePTCore`.
public struct MobileProTransactionRecord: Codable, Equatable, Hashable, Sendable {
  /// StoreKit product identifier.
  public let productID: String
  /// StoreKit transaction identifier.
  public let transactionID: UInt64
  /// Original StoreKit transaction identifier.
  public let originalTransactionID: UInt64
  /// Purchase timestamp reported by StoreKit.
  public let purchaseDate: Date
  /// Revocation timestamp when refunded or revoked.
  public let revocationDate: Date?
  /// Revocation reason when `revocationDate` is non-nil.
  public let revocationReason: MobileProRevocationReason?
  /// Whether this transaction was superseded by an upgrade.
  public let isUpgraded: Bool
  /// Whether ownership came from Family Sharing.
  public let isFamilyShared: Bool

  /// Creates a normalized verified transaction record.
  public init(
    productID: String,
    transactionID: UInt64,
    originalTransactionID: UInt64,
    purchaseDate: Date,
    revocationDate: Date? = nil,
    revocationReason: MobileProRevocationReason? = nil,
    isUpgraded: Bool = false,
    isFamilyShared: Bool = false
  ) {
    self.productID = productID
    self.transactionID = transactionID
    self.originalTransactionID = originalTransactionID
    self.purchaseDate = purchaseDate
    self.revocationDate = revocationDate
    self.revocationReason = revocationReason
    self.isUpgraded = isUpgraded
    self.isFamilyShared = isFamilyShared
  }

  /// True when the transaction grants active Pro access.
  public var isActiveEntitlement: Bool {
    revocationDate == nil && !isUpgraded
  }

  /// Converts this active transaction into a persisted unlock record.
  public var unlockRecord: MobileProUnlockRecord {
    MobileProUnlockRecord(
      productID: productID,
      transactionID: transactionID,
      originalTransactionID: originalTransactionID,
      purchaseDate: purchaseDate,
      isFamilyShared: isFamilyShared
    )
  }

  /// Converts this revoked transaction into a persisted revocation record.
  public func revocationRecord(fallbackDate: Date = Date()) -> MobileProRevocationRecord {
    MobileProRevocationRecord(
      productID: productID,
      transactionID: transactionID,
      originalTransactionID: originalTransactionID,
      purchaseDate: purchaseDate,
      revocationDate: revocationDate ?? fallbackDate,
      reason: revocationReason ?? .unknown
    )
  }
}

/// Verified access status for PurePT Mobile Pro.
public enum MobileProAccessStatus: Codable, Equatable, Hashable, Sendable {
  /// Standard free single-server tier.
  case free
  /// Active one-time Mobile Pro unlock verified by StoreKit.
  case pro(MobileProUnlockRecord)
  /// Purchase submitted and awaiting Ask to Buy or external approval.
  case pendingApproval
  /// Previously unlocked purchase that was verified refunded or revoked by StoreKit.
  case revoked(MobileProRevocationRecord)
}

/// Credential-free entitlement snapshot persisted locally and mirrored to app extensions.
public struct MobileProEntitlementSnapshot: Codable, Equatable, Hashable, Sendable {
  /// Schema version for forward-compatible decoding across app and extensions.
  public static let currentSchemaVersion = 1

  /// Default free snapshot used before any verified purchase is recorded.
  public static let defaultFree = MobileProEntitlementSnapshot(
    schemaVersion: currentSchemaVersion,
    productID: MobileProProductCatalog.productID,
    status: .free,
    lastVerifiedAt: nil
  )

  /// Snapshot schema version.
  public let schemaVersion: Int
  /// StoreKit non-consumable product identifier.
  public let productID: String
  /// Current verified access status.
  public let status: MobileProAccessStatus
  /// Timestamp of the last completed StoreKit verification, if any.
  public let lastVerifiedAt: Date?

  /// The prior refunded purchase, if any, while a new Ask to Buy request is pending.
  public let pendingRefundTransactionID: UInt64?

  /// Creates an entitlement snapshot.
  public init(
    schemaVersion: Int = currentSchemaVersion,
    productID: String = MobileProProductCatalog.productID,
    status: MobileProAccessStatus,
    lastVerifiedAt: Date?,
    pendingRefundTransactionID: UInt64? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.productID = productID
    self.status = status
    self.lastVerifiedAt = lastVerifiedAt
    self.pendingRefundTransactionID = status == .pendingApproval ? pendingRefundTransactionID : nil
  }

  fileprivate var knownRefundID: UInt64? {
    if case .revoked(let refund) = status { return refund.transactionID }
    return pendingRefundTransactionID
  }

  /// True when Mobile Pro is currently unlocked by a verified transaction.
  public var isProUnlocked: Bool {
    if case .pro = status {
      return true
    }
    return false
  }

  /// True when a purchase is waiting for Ask to Buy or external approval.
  public var isPendingApproval: Bool {
    if case .pendingApproval = status {
      return true
    }
    return false
  }

  /// True when StoreKit returned a verified revocation or refund.
  public var isVerifiedRevocation: Bool {
    if case .revoked = status {
      return true
    }
    return false
  }

  /// Maps this entitlement snapshot onto the safety audit `MobilePurchaseState`.
  public var purchaseState: MobilePurchaseState {
    switch status {
    case .pro:
      return .pro
    case .revoked:
      return .revokedPro
    case .free, .pendingApproval:
      return .free
    }
  }

  /// Returns whether `feature` is unlocked by the single Mobile Pro purchase.
  public func hasAccess(to feature: MobileProFeature) -> Bool {
    _ = feature
    return isProUnlocked
  }

  /// Always returns `true` because everyday safety and single-server features are never gated.
  public func hasAccess(to capability: MobileFreeCapability) -> Bool {
    _ = capability
    return true
  }
}

/// Reachability state of the App Store, kept strictly separate from verified revocation.
public enum MobileStoreAvailability: Equatable, Hashable, Sendable {
  /// Store availability has not been checked yet in this session.
  case unknown
  /// StoreKit responded successfully.
  case available
  /// StoreKit or the network could not be reached; cached verified entitlements remain intact.
  case unavailable(message: String)
}

/// Localized product display details retrieved from StoreKit 2.
public struct MobileProStoreProduct: Equatable, Hashable, Sendable {
  /// Product identifier matching `MobileProProductCatalog.productID`.
  public let id: String
  /// StoreKit-localized product display name.
  public let displayName: String
  /// StoreKit-localized product description.
  public let description: String
  /// StoreKit-formatted localized price string (never hardcoded).
  public let displayPrice: String
  /// Numeric price in the active storefront currency.
  public let price: Decimal
  /// Optional ISO 4217 currency code for the active storefront.
  public let currencyCode: String?

  /// Creates a localized StoreKit product snapshot.
  public init(
    id: String,
    displayName: String,
    description: String,
    displayPrice: String,
    price: Decimal,
    currencyCode: String? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.description = description
    self.displayPrice = displayPrice
    self.price = price
    self.currencyCode = currencyCode
  }
}

/// Outcome returned by initiating a non-consumable purchase via StoreKit 2.
public enum MobileProPurchaseOutcome: Equatable, Sendable {
  /// The storefront quote changed before checkout. No purchase was initiated.
  case priceChanged(MobileProStoreProduct)
  /// StoreKit returned a cryptographically verified transaction.
  case verified(MobileProTransactionRecord)
  /// StoreKit returned a transaction whose signature failed verification.
  case unverified(String)
  /// Purchase requires external approval such as Ask to Buy.
  case pending
  /// User dismissed or cancelled the purchase sheet.
  case userCancelled
  /// Purchase was interrupted before completing and may resolve via `transactionUpdates`.
  case interrupted(String)
}

/// Result returned when checking verified entitlements or restoring purchases.
public enum MobileProEntitlementCheckResult: Equatable, Sendable {
  /// StoreKit verified an active non-revoked entitlement.
  case entitled(MobileProTransactionRecord)
  /// StoreKit verified that the transaction was refunded or revoked.
  case revoked(MobileProRevocationRecord)
  /// StoreKit responded normally and no entitlement exists for this Apple ID.
  case notEntitled
  /// StoreKit returned an unverified transaction; existing verified state must not be overwritten.
  case verificationFailed(String)
}

/// Asynchronous transaction update emitted by StoreKit 2's `Transaction.updates`.
public enum MobileProTransactionUpdate: Equatable, Sendable {
  /// A verified transaction update (purchase, Ask to Buy approval, interruption recovery, refund).
  case verified(MobileProTransactionRecord)
  /// An unverified transaction update that must never grant access.
  case unverified(String)
}

/// Redacted, localized errors thrown by a `MobileProStoreClient`.
public enum MobileProStoreError: LocalizedError, Equatable, Sendable {
  /// The configured product identifier was not returned by StoreKit.
  case productUnavailable
  /// The App Store or network is temporarily unreachable.
  case storeUnavailable(String)
  /// In-app purchases are restricted on this device or account.
  case paymentNotAllowed
  /// The user cancelled the store operation.
  case userCancelled
  /// The purchase flow was interrupted and can be resolved when StoreKit delivers an update.
  case interrupted(String)
  /// StoreKit returned a transaction that failed cryptographic verification.
  case verificationFailed(String)
  /// Any other unexpected store failure.
  case unknown(String)

  /// Localized, redacted error description safe for user alerts.
  public var errorDescription: String? {
    switch self {
    case .productUnavailable:
      return L10n.string(
        "PurePT Mobile Pro is currently unavailable from the App Store. Please try again later."
      )
    case .storeUnavailable(let detail):
      let safe = SafetyRedactor.redactForLog(detail)
      if safe.isEmpty {
        return L10n.string(
          "The App Store could not be reached. Existing verified access is preserved."
        )
      }
      return L10n.format(
        "The App Store could not be reached (%@). Existing verified access is preserved.",
        safe
      )
    case .paymentNotAllowed:
      return L10n.string("In-app purchases are disabled on this device.")
    case .userCancelled:
      return L10n.string("The purchase was cancelled.")
    case .interrupted(let detail):
      let safe = SafetyRedactor.redactForLog(detail)
      if safe.isEmpty {
        return L10n.string(
          "The purchase was interrupted before completing. PurePT will unlock automatically once "
            + "the App Store finishes processing."
        )
      }
      return L10n.format(
        "The purchase was interrupted (%@). PurePT will unlock automatically once the App Store "
          + "finishes processing.",
        safe
      )
    case .verificationFailed(let detail):
      let safe = SafetyRedactor.redactForLog(detail)
      if safe.isEmpty {
        return L10n.string("The App Store transaction could not be verified.")
      }
      return L10n.format("The App Store transaction could not be verified (%@).", safe)
    case .unknown(let detail):
      let safe = SafetyRedactor.redactForLog(detail)
      if safe.isEmpty {
        return L10n.string("The App Store request failed. Please try again.")
      }
      return safe
    }
  }
}

/// Concise status feedback rendered after purchase, restore, or transaction update events.
public enum MobileProActionFeedback: Equatable, Hashable, Sendable {
  /// No active feedback banner.
  case none
  /// Purchase completed and unlocked Mobile Pro.
  case purchased
  /// Existing purchase was successfully restored.
  case restored
  /// Restore completed cleanly with no Mobile Pro purchase found.
  case restoreNothingFound
  /// Purchase is waiting for Ask to Buy or external approval.
  case pendingApproval
  /// User cancelled purchase or restore authentication.
  case cancelled
  /// StoreKit verified a refund or revocation.
  case revoked
  /// Store could not be reached; prior verified entitlement was preserved.
  case storeUnavailable(String)
  /// Verification or purchase error.
  case failed(String)

  /// Localized message text for display in UI banners, or `nil` when `.none`.
  public var message: String? {
    switch self {
    case .none:
      return nil
    case .purchased:
      return L10n.string("PurePT Mobile Pro is unlocked on this iPhone and iPad.")
    case .restored:
      return L10n.string("PurePT Mobile Pro has been restored.")
    case .restoreNothingFound:
      return L10n.string("No PurePT Mobile Pro purchase was found for this Apple Account.")
    case .pendingApproval:
      return L10n.string(
        "Your purchase is pending approval. PurePT Mobile Pro will unlock automatically once "
          + "approved."
      )
    case .cancelled:
      return L10n.string("Purchase cancelled. Your current access and saved data are unchanged.")
    case .revoked:
      return L10n.string(
        "PurePT Mobile Pro access was refunded or revoked. All saved servers are preserved, and "
          + "safety features remain free."
      )
    case .storeUnavailable(let message):
      return message
    case .failed(let message):
      return message
    }
  }
}

/// Abstraction wrapping StoreKit 2 so entitlement logic is testable inside `PurePTCore`.
public protocol MobileProStoreClient: Sendable {
  /// Loads the localized StoreKit product metadata for `productID`.
  func loadProduct(productID: String) async throws -> MobileProStoreProduct
  /// Initiates a purchase for `productID` and returns its verified outcome.
  func purchase(
    productID: String, displayedProduct: MobileProStoreProduct?
  ) async throws -> MobileProPurchaseOutcome
  /// Synchronizes with the App Store and checks verified entitlement status for `productID`.
  func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult
  /// Checks current verified entitlement status without prompting for App Store authentication.
  func currentEntitlementStatus(productID: String) async throws -> MobileProEntitlementCheckResult
  /// Streams ongoing verified and unverified transaction updates for `productID`.
  func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate>
}

/// Credential-free App Group mirror keeping the host app and Share Extension in parity.
public struct MobileProEntitlementMirror: Sendable {
  private let defaultsBox: UserDefaultsBox?

  /// Creates a mirror backed by the supplied `UserDefaults` box, or a no-op mirror when `nil`.
  public init(defaultsBox: UserDefaultsBox?) {
    self.defaultsBox = defaultsBox
  }

  /// Creates a mirror backed by `UserDefaults`, or a no-op mirror when `suiteName` is invalid.
  public static func suite(_ suiteName: String) -> MobileProEntitlementMirror {
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return .disabled
    }
    return MobileProEntitlementMirror(defaultsBox: UserDefaultsBox(defaults, suiteName: suiteName))
  }

  /// No-op mirror used when no App Group is configured (for example Personal Team builds).
  public static let disabled = MobileProEntitlementMirror(defaultsBox: nil)

  /// Resolves an App Group mirror only when an App Group is explicitly configured or entitled.
  public static func liveAppGroup(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    infoDictionary: [String: Any]? = nil,
    entitledGroups: [String]? = nil
  ) -> MobileProEntitlementMirror {
    if let rawEnv = environment[PurePTStore.appGroupEnvKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !rawEnv.isEmpty,
      !rawEnv.contains("$(")
    {
      return .suite(rawEnv)
    }

    let groups =
      entitledGroups
      ?? CorePlatformAdapter.entitlementStringArray(forKey: "com.apple.security.application-groups")
    for rawGroup in groups {
      let group = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !group.isEmpty, !group.contains("$(") else { continue }
      if group == PurePTStore.sharedAppGroupIdentifier
        || group.hasSuffix(".\(PurePTStore.sharedAppGroupIdentifier)")
      {
        return .suite(group)
      }
    }

    let resolvedInfo = infoDictionary ?? Bundle.main.infoDictionary
    if let rawPlist = resolvedInfo?[PurePTStore.infoPlistAppGroupKey] as? String {
      let plistGroup = rawPlist.trimmingCharacters(in: .whitespacesAndNewlines)
      if !plistGroup.isEmpty, !plistGroup.contains("$(") {
        return .suite(plistGroup)
      }
    }

    return .disabled
  }

  /// Reads the mirrored credential-free entitlement snapshot, or `nil` when absent or invalid.
  public func loadSnapshot() -> MobileProEntitlementSnapshot? {
    guard let defaults = defaultsBox?.defaults,
      let data = defaults.data(forKey: AppPersistenceKeys.mobileProEntitlementSnapshot)
    else {
      return nil
    }
    return try? JSONDecoder().decode(MobileProEntitlementSnapshot.self, from: data)
  }

  /// Mirrors the verified entitlement snapshot without storing any passwords or tokens.
  public func saveSnapshot(_ snapshot: MobileProEntitlementSnapshot) {
    guard let defaults = defaultsBox?.defaults,
      let data = try? JSONEncoder().encode(snapshot)
    else {
      return
    }
    defaults.set(data, forKey: AppPersistenceKeys.mobileProEntitlementSnapshot)
  }

  /// Removes any mirrored entitlement snapshot from the shared App Group defaults.
  public func clearSnapshot() {
    defaultsBox?.defaults.removeObject(forKey: AppPersistenceKeys.mobileProEntitlementSnapshot)
  }
}

private final class ObservationCancellationHandle: @unchecked Sendable {
  private let lock = NSLock()
  private var task: Task<Void, Never>?

  func replace(with newTask: Task<Void, Never>?) {
    let previous = lock.withLock {
      let old = task
      task = newTask
      return old
    }
    previous?.cancel()
  }

  deinit {
    task?.cancel()
  }
}

/// Observable StoreKit 2 entitlement controller backing the iPhone and iPad app shell.
@MainActor
@Observable
public final class MobileProEntitlementController {
  /// Non-consumable product identifier managed by this controller.
  public let productID: String
  /// Current verified entitlement snapshot hydrated synchronously for offline launches.
  public private(set) var snapshot: MobileProEntitlementSnapshot
  /// Live localized StoreKit product details, if loaded.
  public private(set) var product: MobileProStoreProduct?
  /// Reachability state of the App Store, kept separate from verified revocations.
  public private(set) var storeAvailability: MobileStoreAvailability = .unknown
  /// Whether a product metadata fetch is in flight.
  public private(set) var isLoadingProduct: Bool = false
  /// Whether a purchase request is currently active.
  public private(set) var isPurchasing: Bool = false
  /// Whether a Restore Purchases operation is currently active.
  public private(set) var isRestoring: Bool = false
  /// Whether a silent entitlement verification check is currently active.
  public private(set) var isRefreshing: Bool = false
  /// User-facing feedback produced by the latest purchase, restore, or update event.
  public private(set) var feedback: MobileProActionFeedback = .none
  /// Last non-sensitive error string if persisting the snapshot locally failed.
  public private(set) var persistenceWarning: String?

  /// Callback invoked whenever `snapshot.status` transitions.
  @ObservationIgnored
  public var onEntitlementStatusChange: ((MobileProAccessStatus) -> Void)?

  private let store: PurePTStore
  private let storeClient: any MobileProStoreClient
  private let sharedMirror: MobileProEntitlementMirror
  private let nowProvider: @Sendable () -> Date
  private let observationHandle = ObservationCancellationHandle()
  // A refund can be superseded by a later purchase. A completed sync or active
  // transaction can also reflect an account change and must invalidate stale reads.
  private struct EntitlementGeneration: Equatable {
    var authoritative: UInt64 = 0
    var refunds: UInt64 = 0
  }
  private var entitlementGeneration = EntitlementGeneration()
  private var actionID: UInt64 = 0
  private var purchaseRefreshStatus: MobileProAccessStatus?
  private var pendingActionID: UInt64 = 0
  private var refreshConflict: (id: UInt64, needsConfirmation: Bool)?
  private var deferredRefresh:
    (
      result: MobileProEntitlementCheckResult, generation: EntitlementGeneration, action: UInt64
    )?
  private var observationID: UInt64 = 0
  private var isObservingTransactions = false

  /// Creates an entitlement controller hydrated from local verified persistence.
  public init(
    productID: String = MobileProProductCatalog.productID,
    store: PurePTStore,
    storeClient: any MobileProStoreClient,
    sharedMirror: MobileProEntitlementMirror = .disabled,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.productID = productID
    self.store = store
    self.storeClient = storeClient
    self.sharedMirror = sharedMirror
    self.nowProvider = nowProvider
    let cached = store.loadMobileProEntitlementSnapshot()
    let hydrated =
      cached?.productID == productID
      ? cached
      : MobileProEntitlementSnapshot(productID: productID, status: .free, lastVerifiedAt: nil)
    let resolved = hydrated ?? .defaultFree
    self.snapshot = resolved
    if cached != nil {
      sharedMirror.saveSnapshot(resolved)
    }
  }

  /// True when Mobile Pro is unlocked by a verified transaction.
  public var isProUnlocked: Bool {
    snapshot.isProUnlocked
  }

  /// Localized benefit rows for currently shipped Mobile Pro features only.
  public var shippedBenefits: [MobileProFeature] {
    MobileProProductCatalog.shippedBenefits
  }

  /// Always-free capabilities listed alongside Mobile Pro benefits.
  public var freeCapabilities: [MobileFreeCapability] {
    MobileFreeCapability.allCases
  }

  /// Starts observing StoreKit 2 `Transaction.updates` if not already observing.
  public func startObservingTransactions() {
    guard !isObservingTransactions else { return }
    observationID &+= 1
    let activeID = observationID
    isObservingTransactions = true
    let stream = storeClient.transactionUpdates(productID: productID)
    let task = Task { @MainActor [weak self] in
      for await update in stream {
        guard !Task.isCancelled, let self, self.observationID == activeID else { break }
        await self.handleTransactionUpdate(update)
      }
      if let self, self.observationID == activeID {
        self.isObservingTransactions = false
      }
    }
    observationHandle.replace(with: task)
  }

  /// Stops observing StoreKit 2 `Transaction.updates`.
  public func stopObservingTransactions() {
    observationID &+= 1
    isObservingTransactions = false
    observationHandle.replace(with: nil)
  }

  /// Loads localized StoreKit product metadata without disturbing existing verified access.
  public func loadProduct() async {
    guard !isLoadingProduct else { return }
    product = nil
    isLoadingProduct = true
    defer { isLoadingProduct = false }

    do {
      let loaded = try await storeClient.loadProduct(productID: productID)
      product = loaded
      storeAvailability = .available
    } catch let error as MobileProStoreError {
      applyStoreErrorWithoutRevoking(error, surfaceFeedback: false)
    } catch {
      let wrapped = MobileProStoreError.storeUnavailable(SafetyRedactor.redactError(error))
      applyStoreErrorWithoutRevoking(wrapped, surfaceFeedback: false)
    }
  }

  /// Verifies current entitlements silently while keeping offline verified access intact.
  public func refreshEntitlements() async {
    guard !isRefreshing else { return }
    isRefreshing = true
    defer {
      isRefreshing = false
      refreshConflict = nil
    }
    repeat {
      refreshConflict = nil
      await performRefresh()
    } while refreshConflict?.needsConfirmation == true
      && refreshConflict?.id == snapshot.knownRefundID && !Task.isCancelled
  }

  private func performRefresh() async {
    let generation = entitlementGeneration
    let action = actionID
    do {
      let result = try await storeClient.currentEntitlementStatus(productID: productID)
      // A read started before a possible reversal cannot confirm it. A repeated
      // refund invalidates only a stale unlock for that same transaction.
      if let conflict = refreshConflict {
        if conflict.needsConfirmation && conflict.id == snapshot.knownRefundID { return }
        if case .entitled(let record) = result, record.transactionID == conflict.id { return }
      }
      applyCheckResult(result, source: .refresh, generation: generation, action: action)
    } catch let error as MobileProStoreError {
      guard action == actionID, generation == entitlementGeneration else { return }
      applyStoreErrorWithoutRevoking(error, surfaceFeedback: false)
    } catch {
      guard action == actionID, generation == entitlementGeneration else { return }
      let wrapped = MobileProStoreError.storeUnavailable(SafetyRedactor.redactError(error))
      applyStoreErrorWithoutRevoking(wrapped, surfaceFeedback: false)
    }
  }

  // Publishing even a transient unlock clears the Free server choice. Keep a
  // verified read for failed actions and discard it after a successful sync.
  private func finishAction() {
    guard let check = deferredRefresh else { return }
    deferredRefresh = nil
    applyCheckResult(
      check.result, source: .refresh, generation: check.generation, action: check.action)
  }

  /// Starts a non-consumable purchase flow and updates persisted verified state.
  public func purchase(displaying quote: MobileProStoreProduct? = nil) async {
    guard !isPurchasing && !isRestoring else { return }
    let generation = entitlementGeneration
    actionID &+= 1
    purchaseRefreshStatus = nil
    isPurchasing = true
    feedback = .none
    defer {
      isPurchasing = false
      finishAction()
    }

    do {
      let outcome = try await storeClient.purchase(
        productID: productID, displayedProduct: quote ?? product)
      if generation != entitlementGeneration {
        guard case .verified(let record) = outcome,
          supersedesRefund(record, since: generation)
        else { return }
      }
      switch outcome {
      case .priceChanged(let updated):
        product = updated
        storeAvailability = .available
        feedback = .failed(
          L10n.string("The price changed. Review the new price before continuing."))
      case .verified(let record):
        guard record.isActiveEntitlement || record.revocationDate != nil else { return }
        guard
          !supersededByRefresh(
            transactionID: record.transactionID, revocationDate: record.revocationDate)
        else { return }
        entitlementGeneration.authoritative &+= 1
        storeAvailability = .available
        if record.isActiveEntitlement {
          updateSnapshot(status: .pro(record.unlockRecord), verifiedAt: nowProvider())
          feedback = .purchased
        } else if record.revocationDate != nil {
          updateSnapshot(
            status: .revoked(record.revocationRecord(fallbackDate: nowProvider())),
            verifiedAt: nowProvider()
          )
          feedback = .revoked
        }
      case .unverified(let detail):
        let message =
          MobileProStoreError.verificationFailed(detail).errorDescription
          ?? L10n.string("The App Store transaction could not be verified.")
        feedback = .failed(message)
      case .pending:
        storeAvailability = .available
        if !snapshot.isProUnlocked {
          pendingActionID = actionID
          updateSnapshot(status: .pendingApproval, verifiedAt: nowProvider())
        }
        feedback = .pendingApproval
      case .userCancelled:
        feedback = .cancelled
      case .interrupted(let detail):
        let message =
          MobileProStoreError.interrupted(detail).errorDescription
          ?? L10n.string(
            "The purchase was interrupted before completing. PurePT will unlock automatically "
              + "once the App Store finishes processing."
          )
        feedback = .failed(message)
      }
    } catch let error as MobileProStoreError {
      guard generation == entitlementGeneration else { return }
      applyStoreErrorWithoutRevoking(error, surfaceFeedback: true)
    } catch {
      guard generation == entitlementGeneration else { return }
      let wrapped = MobileProStoreError.storeUnavailable(SafetyRedactor.redactError(error))
      applyStoreErrorWithoutRevoking(wrapped, surfaceFeedback: true)
    }
  }

  /// Synchronizes with the App Store and restores any verified Mobile Pro purchase.
  public func restorePurchases() async {
    guard !isRestoring && !isPurchasing else { return }
    let generation = entitlementGeneration
    actionID &+= 1
    purchaseRefreshStatus = nil
    isRestoring = true
    feedback = .none
    defer {
      isRestoring = false
      finishAction()
    }

    do {
      let result = try await storeClient.restorePurchases(productID: productID)
      applyCheckResult(result, source: .restore, generation: generation, action: actionID)
      // A successful sync invalidates all overlapping reads, even when an update
      // already applied the refund and the result itself was redundant.
      switch result {
      case .entitled, .revoked, .notEntitled:
        entitlementGeneration.authoritative &+= 1
      case .verificationFailed:
        break
      }
    } catch let error as MobileProStoreError {
      guard generation == entitlementGeneration else { return }
      applyStoreErrorWithoutRevoking(error, surfaceFeedback: true)
    } catch {
      guard generation == entitlementGeneration else { return }
      let wrapped = MobileProStoreError.storeUnavailable(SafetyRedactor.redactError(error))
      applyStoreErrorWithoutRevoking(wrapped, surfaceFeedback: true)
    }
  }

  /// Clears any transient feedback banner.
  public func clearFeedback() {
    feedback = .none
  }

  /// Refreshes localized feedback text after an in-app language change.
  public func refreshLocalization() {
    if case .unavailable = storeAvailability {
      let message =
        MobileProStoreError.storeUnavailable("").errorDescription
        ?? L10n.string(
          "The App Store could not be reached. Existing verified access is preserved."
        )
      storeAvailability = .unavailable(message: message)
      if case .storeUnavailable = feedback {
        feedback = .storeUnavailable(message)
      }
    }
  }

  private enum CheckSource {
    case refresh
    case restore
  }

  private func handleTransactionUpdate(_ update: MobileProTransactionUpdate) async {
    switch update {
    case .verified(let record):
      guard record.productID == productID else { return }
      guard record.isActiveEntitlement || record.revocationDate != nil else { return }
      if record.transactionID == snapshot.knownRefundID {
        // A previously active update may arrive after its refund. Only a fresh
        // entitlement check can establish a reversal for that same transaction.
        if isRefreshing {
          refreshConflict = (record.transactionID, record.isActiveEntitlement)
        }
        if record.isActiveEntitlement {
          if !isRefreshing { await refreshEntitlements() }
          return
        }
        // Keep pending checkout feedback without accepting an old unlock
        // that was deferred while a purchase or restore was in progress.
        if case .entitled(let cached) = deferredRefresh?.result,
          cached.transactionID == record.transactionID
        {
          deferredRefresh = nil
        }
        if snapshot.isPendingApproval || isPurchasing { return }
      }
      if case .pro(let active) = snapshot.status,
        record.transactionID != active.transactionID, record.purchaseDate < active.purchaseDate
      {
        // An older transaction or its refund does not supersede the active purchase.
        return
      }
      if case .revoked(let refund) = snapshot.status,
        record.transactionID != refund.transactionID, record.purchaseDate < refund.purchaseDate
      {
        // Keep the newest refund even if StoreKit replays an older one.
        return
      }
      if record.isActiveEntitlement {
        // Replaying a cached purchase during account sync is not a new purchase.
        if isRestoring && snapshot.status == .pro(record.unlockRecord) { return }
        entitlementGeneration.authoritative &+= 1
      } else {
        entitlementGeneration.refunds &+= 1
      }
      storeAvailability = .available
      let previousStatus = snapshot.status
      if record.isActiveEntitlement {
        updateSnapshot(status: .pro(record.unlockRecord), verifiedAt: nowProvider())
        if case .pro = previousStatus {
          // Keep existing feedback when StoreKit replays an already-unlocked transaction.
        } else {
          feedback = .purchased
        }
      } else {
        updateSnapshot(
          status: .revoked(record.revocationRecord(fallbackDate: nowProvider())),
          verifiedAt: nowProvider()
        )
        feedback = .revoked
      }
    case .unverified(let detail):
      // Do not bump entitlementGeneration here so unrelated unverified updates cannot drop
      // an in-flight user-initiated purchase or restore response.
      let message =
        MobileProStoreError.verificationFailed(detail).errorDescription
        ?? L10n.string("The App Store transaction could not be verified.")
      feedback = .failed(message)
    }
  }

  private func supersedesRefund(
    _ record: MobileProTransactionRecord, since generation: EntitlementGeneration,
    afterSync: Bool = false
  ) -> Bool {
    guard generation.authoritative == entitlementGeneration.authoritative,
      case .revoked(let refund) = snapshot.status
    else { return false }
    // The newly synced account may have purchased before the old account's refund.
    return record.productID == productID && record.isActiveEntitlement
      && record.transactionID != refund.transactionID
      && (afterSync || record.purchaseDate > refund.revocationDate)
  }

  // A current check during checkout can verify a refund or a later repurchase.
  private func supersededByRefresh(transactionID: UInt64, revocationDate: Date?) -> Bool {
    guard purchaseRefreshStatus == snapshot.status else { return false }
    switch (purchaseRefreshStatus, revocationDate) {
    case (.pro(let active), .some(let date)):
      return active.transactionID != transactionID && active.purchaseDate > date
    case (.revoked(let refund), nil):
      return refund.transactionID == transactionID
    default:
      return false
    }
  }

  private func applyCheckResult(
    _ result: MobileProEntitlementCheckResult, source: CheckSource,
    generation: EntitlementGeneration, action: UInt64
  ) {
    if generation != entitlementGeneration {
      guard case .entitled(let record) = result,
        supersedesRefund(record, since: generation, afterSync: source == .restore)
      else { return }
    }
    if source == .refresh {
      guard action >= pendingActionID else { return }
      // Even a read begun during Restore can see the previous account until
      // AppStore.sync() returns. Transaction dates cannot order different accounts.
      if isRestoring || (isPurchasing && action != actionID) {
        if case .verificationFailed = result { return }
        deferredRefresh = (result, generation, action)
        return
      }
      if case .verificationFailed = result, deferredRefresh != nil { return }
      deferredRefresh = nil
    }
    switch result {
    case .entitled(let record):
      if isPurchasing {
        purchaseRefreshStatus = .pro(record.unlockRecord)
      }
      storeAvailability = .available
      updateSnapshot(status: .pro(record.unlockRecord), verifiedAt: nowProvider())
      if source == .restore {
        feedback = .restored
      } else if feedback == .pendingApproval || feedback == .revoked {
        feedback = .purchased
      }
    case .revoked(let record):
      if source == .refresh && snapshot.pendingRefundTransactionID == record.transactionID {
        // A pending request has no new transaction yet. StoreKit.latest can
        // still describe the refunded purchase, even after a relaunch.
        storeAvailability = .available
        return
      }
      if isPurchasing {
        purchaseRefreshStatus = .revoked(record)
      }
      storeAvailability = .available
      let repeated = source == .refresh && snapshot.status == .revoked(record)
      updateSnapshot(status: .revoked(record), verifiedAt: nowProvider())
      if !repeated || feedback == .none { feedback = .revoked }
    case .notEntitled:
      storeAvailability = .available
      if source == .restore {
        updateSnapshot(status: .free, verifiedAt: nowProvider())
        feedback = .restoreNothingFound
      } else if !snapshot.isPendingApproval {
        updateSnapshot(status: .free, verifiedAt: nowProvider())
      }
    case .verificationFailed(let detail):
      let message =
        MobileProStoreError.verificationFailed(detail).errorDescription
        ?? L10n.string("The App Store transaction could not be verified.")
      feedback = .failed(message)
    }
  }

  private func applyStoreErrorWithoutRevoking(
    _ error: MobileProStoreError,
    surfaceFeedback: Bool
  ) {
    switch error {
    case .userCancelled:
      if surfaceFeedback {
        feedback = .cancelled
      }
    case .productUnavailable, .storeUnavailable:
      let message =
        error.errorDescription
        ?? L10n.string(
          "The App Store could not be reached. Existing verified access is preserved."
        )
      storeAvailability = .unavailable(message: message)
      if surfaceFeedback {
        feedback = .storeUnavailable(message)
      }
    case .paymentNotAllowed, .interrupted, .verificationFailed, .unknown:
      let message =
        error.errorDescription
        ?? L10n.string("The App Store request failed. Please try again.")
      if surfaceFeedback {
        feedback = .failed(message)
      }
    }
  }

  private func updateSnapshot(status: MobileProAccessStatus, verifiedAt: Date) {
    let previousStatus = snapshot.status
    let next = MobileProEntitlementSnapshot(
      schemaVersion: MobileProEntitlementSnapshot.currentSchemaVersion,
      productID: productID,
      status: status,
      lastVerifiedAt: verifiedAt,
      pendingRefundTransactionID: snapshot.knownRefundID
    )
    snapshot = next
    do {
      try store.saveMobileProEntitlementSnapshot(next)
      persistenceWarning = nil
    } catch {
      persistenceWarning = SafetyRedactor.redactError(error)
    }
    sharedMirror.saveSnapshot(next)
    if previousStatus != status {
      onEntitlementStatusChange?(status)
    }
  }
}
