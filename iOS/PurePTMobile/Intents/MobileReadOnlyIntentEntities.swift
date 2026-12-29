import AppIntents
import Foundation
import PurePTCore

/// Availability and freshness status exposed to Shortcuts automation steps.
enum MobileQueryAvailabilityEntityEnum: String, AppEnum, Sendable {
  case live
  case empty
  case stale
  case offline
  case timedOut
  case unknown
  case unconfigured
  case selectionRequired
  case authenticationRequired
  case configurationUnavailable

  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Query Availability")
  }

  static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
    [
      .live: "Live",
      .empty: "Empty",
      .stale: "Stale",
      .offline: "Offline",
      .timedOut: "Timed Out",
      .unknown: "Unknown",
      .unconfigured: "No Server Selected",
      .selectionRequired: "Select Active Server",
      .authenticationRequired: "Authentication Required",
      .configurationUnavailable: "Configuration Unavailable",
    ]
  }

  init(_ availability: MobileQueryAvailability) {
    self = Self(rawValue: availability.rawValue) ?? .unknown
  }
}

/// PT Safe Mode status exposed to Shortcuts automation steps.
enum MobilePTSafetyStatusEntityEnum: String, AppEnum, Sendable {
  case verifiedSafe
  case unsafe
  case unavailable

  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "PT Safety Status")
  }

  static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
    [
      .verifiedSafe: "Verified Safe",
      .unsafe: "Unsafe",
      .unavailable: "Unavailable",
    ]
  }

  init(_ status: MobilePTSafetyStatus) {
    self = Self(rawValue: status.rawValue) ?? .unavailable
  }
}

/// Individual peer discovery protocol state exposed to Shortcuts automation steps.
enum MobilePeerDiscoveryStateEntityEnum: String, AppEnum, Sendable {
  case disabled
  case enabled
  case unknown
  case unsupported

  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Discovery Protocol State")
  }

  static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
    [
      .disabled: "Off",
      .enabled: "On",
      .unknown: "Unknown",
      .unsupported: "Unsupported",
    ]
  }

  init(_ state: PeerDiscoveryFlagState) {
    switch state {
    case .disabled: self = .disabled
    case .enabled: self = .enabled
    case .unknown: self = .unknown
    case .unsupported: self = .unsupported
    }
  }
}

/// Distinguishes configured H&R rules from unknown or disabled rule state in Shortcuts.
enum MobileHitAndRunRuleStatusEntityEnum: String, AppEnum, Sendable {
  case configured
  case unknown

  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "H&R Rule Status")
  }

  static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
    [
      .configured: "Configured",
      .unknown: "Unknown",
    ]
  }

  init(_ status: MobileHitAndRunRuleStatus) {
    self = Self(rawValue: status.rawValue) ?? .unknown
  }
}

/// Structured, privacy-redacted transfer status output returned by `MobileGetTransferStatusIntent`.
struct MobileTransferStatusEntity: AppEntity, Sendable {
  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Transfer Status")
  }

  static var defaultQuery: MobileTransferStatusEntityQuery {
    MobileTransferStatusEntityQuery()
  }

  let id: String

  @Property(title: "Availability")
  var availability: MobileQueryAvailabilityEntityEnum

  @Property(title: "Observed At")
  var observedAt: Date

  @Property(title: "Upload Rate (B/s)")
  var uploadSpeedBytesPerSecond: Int?

  @Property(title: "Download Rate (B/s)")
  var downloadSpeedBytesPerSecond: Int?

  @Property(title: "Upload Speed")
  var uploadSpeedText: String?

  @Property(title: "Download Speed")
  var downloadSpeedText: String?

  @Property(title: "Active Tasks")
  var activeTaskCount: Int?

  @Property(title: "Total Tasks")
  var totalTaskCount: Int?

  @Property(title: "Turtle Mode Enabled")
  var isTurtleModeEnabled: Bool?

  @Property(title: "Summary")
  var summary: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(summary)")
  }

  init(from result: MobileTransferStatusResult) {
    self.id = "mobile-transfer-status"
    self.availability = MobileQueryAvailabilityEntityEnum(result.availability)
    self.observedAt = result.observedAt
    self.uploadSpeedBytesPerSecond = result.uploadSpeedBytesPerSecond.map { Int(clamping: $0) }
    self.downloadSpeedBytesPerSecond = result.downloadSpeedBytesPerSecond.map { Int(clamping: $0) }
    self.uploadSpeedText = result.uploadSpeedText
    self.downloadSpeedText = result.downloadSpeedText
    self.activeTaskCount = result.activeTaskCount
    self.totalTaskCount = result.totalTaskCount
    self.isTurtleModeEnabled = result.isTurtleModeEnabled
    self.summary = result.accessibleSummary
  }
}

struct MobileTransferStatusEntityQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [MobileTransferStatusEntity] {
    []
  }
}

/// Structured, privacy-redacted error summary returned by `MobileCheckErrorsIntent`.
struct MobileErrorCheckEntity: AppEntity, Sendable {
  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Error Check Result")
  }

  static var defaultQuery: MobileErrorCheckEntityQuery {
    MobileErrorCheckEntityQuery()
  }

  let id: String

  @Property(title: "Availability")
  var availability: MobileQueryAvailabilityEntityEnum

  @Property(title: "Observed At")
  var observedAt: Date

  @Property(title: "Affected Tasks")
  var affectedTaskCount: Int?

  @Property(title: "Tracker Errors")
  var trackerErrorCount: Int?

  @Property(title: "Local Errors")
  var localErrorCount: Int?

  @Property(title: "Total Tasks")
  var totalTaskCount: Int?

  @Property(title: "Open Filtered Errors URL")
  var openErrorsURL: URL?

  @Property(title: "Summary")
  var summary: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(summary)")
  }

  init(from result: MobileErrorCheckResult) {
    self.id = "mobile-error-check"
    self.availability = MobileQueryAvailabilityEntityEnum(result.availability)
    self.observedAt = result.observedAt
    self.affectedTaskCount = result.affectedTaskCount
    self.trackerErrorCount = result.trackerErrorCount
    self.localErrorCount = result.localErrorCount
    self.totalTaskCount = result.totalTaskCount
    self.openErrorsURL =
      result.canOpenFilteredErrorsInApp ? PurePTMobileDeepLink.errorsURL : nil
    self.summary = result.accessibleSummary
  }
}

struct MobileErrorCheckEntityQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [MobileErrorCheckEntity] {
    []
  }
}

/// Structured, privacy-redacted PT Safe Mode output returned by `MobileCheckPTSafetyIntent`.
struct MobilePTSafetyEntity: AppEntity, Sendable {
  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "PT Safety Result")
  }

  static var defaultQuery: MobilePTSafetyEntityQuery {
    MobilePTSafetyEntityQuery()
  }

  let id: String

  @Property(title: "Availability")
  var availability: MobileQueryAvailabilityEntityEnum

  @Property(title: "Observed At")
  var observedAt: Date

  @Property(title: "Safety Status")
  var safetyStatus: MobilePTSafetyStatusEntityEnum

  @Property(title: "DHT")
  var dhtState: MobilePeerDiscoveryStateEntityEnum?

  @Property(title: "PEX")
  var pexState: MobilePeerDiscoveryStateEntityEnum?

  @Property(title: "LPD")
  var lpdState: MobilePeerDiscoveryStateEntityEnum?

  @Property(title: "Summary")
  var summary: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(summary)")
  }

  init(from result: MobilePTSafetyResult) {
    self.id = "mobile-pt-safety"
    self.availability = MobileQueryAvailabilityEntityEnum(result.availability)
    self.observedAt = result.observedAt
    self.safetyStatus = MobilePTSafetyStatusEntityEnum(result.safetyStatus)
    self.dhtState = result.dhtState.map { MobilePeerDiscoveryStateEntityEnum($0) }
    self.pexState = result.pexState.map { MobilePeerDiscoveryStateEntityEnum($0) }
    self.lpdState = result.lpdState.map { MobilePeerDiscoveryStateEntityEnum($0) }
    self.summary = result.accessibleSummary
  }
}

struct MobilePTSafetyEntityQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [MobilePTSafetyEntity] {
    []
  }
}

/// Structured, privacy-redacted H&R protection output returned by `MobileCheckHitAndRunIntent`.
struct MobileHitAndRunEntity: AppEntity, Sendable {
  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "H&R Protection Result")
  }

  static var defaultQuery: MobileHitAndRunEntityQuery {
    MobileHitAndRunEntityQuery()
  }

  let id: String

  @Property(title: "Availability")
  var availability: MobileQueryAvailabilityEntityEnum

  @Property(title: "Observed At")
  var observedAt: Date

  @Property(title: "Rule Status")
  var ruleStatus: MobileHitAndRunRuleStatusEntityEnum

  @Property(title: "Protected Tasks")
  var protectedTaskCount: Int?

  @Property(title: "Nearest Remaining Seconds")
  var nearestRemainingSeconds: Int?

  @Property(title: "Nearest Obligation")
  var nearestObligationSummary: String?

  @Property(title: "Total Tasks")
  var totalTaskCount: Int?

  @Property(title: "Summary")
  var summary: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(summary)")
  }

  init(from result: MobileHitAndRunResult) {
    self.id = "mobile-hr-protection"
    self.availability = MobileQueryAvailabilityEntityEnum(result.availability)
    self.observedAt = result.observedAt
    self.ruleStatus = MobileHitAndRunRuleStatusEntityEnum(result.ruleStatus)
    self.protectedTaskCount = result.protectedTaskCount
    self.nearestRemainingSeconds = result.nearestRemainingSeconds.map { Int(clamping: $0) }
    self.nearestObligationSummary = result.nearestObligationSummary
    self.totalTaskCount = result.totalTaskCount
    self.summary = result.accessibleSummary
  }
}

struct MobileHitAndRunEntityQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [MobileHitAndRunEntity] {
    []
  }
}
