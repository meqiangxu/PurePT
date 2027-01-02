import Foundation
import OSLog

/// Availability and freshness state returned by read-only mobile Siri and Shortcuts queries.
public enum MobileQueryAvailability: String, Codable, Equatable, Hashable, Sendable {
  /// Fresh live observation from the selected server containing one or more tasks.
  case live
  /// Fresh live observation confirming the selected server currently has zero tasks.
  case empty
  /// Cached observation shown because fresh data is unavailable or aged out.
  case stale
  /// The selected server could not be reached.
  case offline
  /// The query exceeded its request timeout before the server responded.
  case timedOut
  /// Required flags, telemetry, or local H&R rules are missing, disabled, or unverified.
  case unknown
  /// No server profile is configured in PurePT.
  case unconfigured
  /// Multiple server profiles exist and no active selection is saved in PurePT.
  case selectionRequired
  /// Device authentication, Keychain access, or server authorization is required.
  case authenticationRequired
  /// Saved configuration is corrupt or paused on a restore safety hold.
  case configurationUnavailable
}

/// High-level PT Safe Mode classification returned by read-only mobile queries.
public enum MobilePTSafetyStatus: String, Codable, Equatable, Hashable, Sendable {
  /// DHT, PEX, and LPD are all explicitly verified disabled.
  case verifiedSafe
  /// One or more peer discovery protocols are enabled.
  case unsafe
  /// Safety could not be verified due to missing flags, unsupported controls, or offline state.
  case unavailable
}

/// Distinguishes configured H&R rules from unknown or disabled rule state.
public enum MobileHitAndRunRuleStatus: String, Codable, Equatable, Hashable, Sendable {
  /// At least one active H&R rule is configured and readable.
  case configured
  /// H&R policy is disabled, has no active targets, is corrupt, or metadata is incomplete.
  case unknown
}

/// Optional cached mobile telemetry snapshot used only for unlocked stale fallback reporting.
public struct MobileCachedTransferSnapshot: Equatable, Sendable {
  /// Identifier of the server profile this snapshot belongs to.
  public let profileID: UUID
  /// Timestamp when this snapshot was originally observed from the server.
  public let observedAt: Date
  /// Aggregate upload rate in bytes per second.
  public let uploadSpeedBytesPerSecond: Int64
  /// Aggregate download rate in bytes per second.
  public let downloadSpeedBytesPerSecond: Int64
  /// Active task count at observation time.
  public let activeTaskCount: Int
  /// Total task count at observation time.
  public let totalTaskCount: Int
  /// Turtle Mode enabled state at observation time, if known.
  public let isTurtleModeEnabled: Bool?
  /// Error-affected task count at observation time, if known.
  public let affectedErrorCount: Int?
  /// Tracker error count at observation time, if known.
  public let trackerErrorCount: Int?
  /// Local error count at observation time, if known.
  public let localErrorCount: Int?
  /// Last observed PT Safe Mode assessment, if available.
  public let ptSafeAssessment: PTSafeModeAssessment?
  /// Protected H&R task count at observation time, if known.
  public let protectedHitAndRunCount: Int?
  /// Nearest remaining H&R seeding duration in seconds, if duration-constrained.
  public let nearestHitAndRunRemainingSeconds: Int64?
  /// Short redacted H&R obligation summary (duration or ratio target).
  public let nearestHitAndRunObligationSummary: String?
  /// Whether active H&R rules were known at observation time.
  public let hitAndRunRuleStatus: MobileHitAndRunRuleStatus

  /// Creates a cached snapshot scoped to `profileID`.
  public init(
    profileID: UUID,
    observedAt: Date,
    uploadSpeedBytesPerSecond: Int64,
    downloadSpeedBytesPerSecond: Int64,
    activeTaskCount: Int,
    totalTaskCount: Int,
    isTurtleModeEnabled: Bool? = nil,
    affectedErrorCount: Int? = nil,
    trackerErrorCount: Int? = nil,
    localErrorCount: Int? = nil,
    ptSafeAssessment: PTSafeModeAssessment? = nil,
    protectedHitAndRunCount: Int? = nil,
    nearestHitAndRunRemainingSeconds: Int64? = nil,
    nearestHitAndRunObligationSummary: String? = nil,
    hitAndRunRuleStatus: MobileHitAndRunRuleStatus = .unknown
  ) {
    self.profileID = profileID
    self.observedAt = observedAt
    self.uploadSpeedBytesPerSecond = max(0, uploadSpeedBytesPerSecond)
    self.downloadSpeedBytesPerSecond = max(0, downloadSpeedBytesPerSecond)
    self.activeTaskCount = max(0, activeTaskCount)
    self.totalTaskCount = max(0, totalTaskCount)
    self.isTurtleModeEnabled = isTurtleModeEnabled
    self.affectedErrorCount = affectedErrorCount.map { max(0, $0) }
    self.trackerErrorCount = trackerErrorCount.map { max(0, $0) }
    self.localErrorCount = localErrorCount.map { max(0, $0) }
    self.ptSafeAssessment = ptSafeAssessment
    self.protectedHitAndRunCount = protectedHitAndRunCount.map { max(0, $0) }
    self.nearestHitAndRunRemainingSeconds = nearestHitAndRunRemainingSeconds.map { max(0, $0) }
    self.nearestHitAndRunObligationSummary = nearestHitAndRunObligationSummary
    self.hitAndRunRuleStatus = hitAndRunRuleStatus
  }
}

/// Redacted structured result for the Get Transfer Status query.
public struct MobileTransferStatusResult: Equatable, Sendable {
  /// Freshness or failure availability state.
  public let availability: MobileQueryAvailability
  /// Observation timestamp associated with this result.
  public let observedAt: Date
  /// Current upload speed in bytes per second, or `nil` when unavailable.
  public let uploadSpeedBytesPerSecond: Int64?
  /// Current download speed in bytes per second, or `nil` when unavailable.
  public let downloadSpeedBytesPerSecond: Int64?
  /// Formatted upload rate matching in-app units (`Formatters.compactSpeed`).
  public let uploadSpeedText: String?
  /// Formatted download rate matching in-app units (`Formatters.compactSpeed`).
  public let downloadSpeedText: String?
  /// Active task count, or `nil` when unavailable.
  public let activeTaskCount: Int?
  /// Total task count, or `nil` when unavailable.
  public let totalTaskCount: Int?
  /// Turtle Mode status, or `nil` when unavailable.
  public let isTurtleModeEnabled: Bool?
  /// Concise localized spoken response free of sensitive identifiers.
  public let spokenDialog: String
  /// Accessible summary matching the spoken and visual snippet state.
  public let accessibleSummary: String

  /// Creates a transfer status result.
  public init(
    availability: MobileQueryAvailability,
    observedAt: Date,
    uploadSpeedBytesPerSecond: Int64?,
    downloadSpeedBytesPerSecond: Int64?,
    uploadSpeedText: String?,
    downloadSpeedText: String?,
    activeTaskCount: Int?,
    totalTaskCount: Int?,
    isTurtleModeEnabled: Bool?,
    spokenDialog: String,
    accessibleSummary: String
  ) {
    self.availability = availability
    self.observedAt = observedAt
    self.uploadSpeedBytesPerSecond = uploadSpeedBytesPerSecond
    self.downloadSpeedBytesPerSecond = downloadSpeedBytesPerSecond
    self.uploadSpeedText = uploadSpeedText
    self.downloadSpeedText = downloadSpeedText
    self.activeTaskCount = activeTaskCount
    self.totalTaskCount = totalTaskCount
    self.isTurtleModeEnabled = isTurtleModeEnabled
    self.spokenDialog = spokenDialog
    self.accessibleSummary = accessibleSummary
  }
}

/// Redacted structured result for the Check Errors query.
public struct MobileErrorCheckResult: Equatable, Sendable {
  /// Freshness or failure availability state.
  public let availability: MobileQueryAvailability
  /// Observation timestamp associated with this result.
  public let observedAt: Date
  /// Number of tasks reporting tracker or local errors, or `nil` when unavailable.
  public let affectedTaskCount: Int?
  /// Number of affected tasks classified as tracker errors or warnings.
  public let trackerErrorCount: Int?
  /// Number of affected tasks classified as local errors.
  public let localErrorCount: Int?
  /// Total task count observed on the selected server.
  public let totalTaskCount: Int?
  /// True only when unlocked, live or stale, and at least one affected task can be opened.
  public let canOpenFilteredErrorsInApp: Bool
  /// Concise localized spoken response free of sensitive identifiers.
  public let spokenDialog: String
  /// Accessible summary matching the spoken and visual snippet state.
  public let accessibleSummary: String

  /// Creates an error check result.
  public init(
    availability: MobileQueryAvailability,
    observedAt: Date,
    affectedTaskCount: Int?,
    trackerErrorCount: Int?,
    localErrorCount: Int?,
    totalTaskCount: Int?,
    canOpenFilteredErrorsInApp: Bool,
    spokenDialog: String,
    accessibleSummary: String
  ) {
    self.availability = availability
    self.observedAt = observedAt
    self.affectedTaskCount = affectedTaskCount
    self.trackerErrorCount = trackerErrorCount
    self.localErrorCount = localErrorCount
    self.totalTaskCount = totalTaskCount
    self.canOpenFilteredErrorsInApp = canOpenFilteredErrorsInApp
    self.spokenDialog = spokenDialog
    self.accessibleSummary = accessibleSummary
  }
}

/// Redacted structured result for the Check PT Safety query.
public struct MobilePTSafetyResult: Equatable, Sendable {
  /// Freshness or failure availability state.
  public let availability: MobileQueryAvailability
  /// Observation timestamp associated with this result.
  public let observedAt: Date
  /// Fail-closed PT safety classification.
  public let safetyStatus: MobilePTSafetyStatus
  /// Reported DHT state, or `nil` when gated by lock or missing configuration.
  public let dhtState: PeerDiscoveryFlagState?
  /// Reported PEX state, or `nil` when gated by lock or missing configuration.
  public let pexState: PeerDiscoveryFlagState?
  /// Reported LPD/LSD state, or `nil` when gated by lock or missing configuration.
  public let lpdState: PeerDiscoveryFlagState?
  /// Concise localized spoken response free of sensitive identifiers.
  public let spokenDialog: String
  /// Accessible summary matching the spoken and visual snippet state.
  public let accessibleSummary: String

  /// Creates a PT safety result.
  public init(
    availability: MobileQueryAvailability,
    observedAt: Date,
    safetyStatus: MobilePTSafetyStatus,
    dhtState: PeerDiscoveryFlagState?,
    pexState: PeerDiscoveryFlagState?,
    lpdState: PeerDiscoveryFlagState?,
    spokenDialog: String,
    accessibleSummary: String
  ) {
    self.availability = availability
    self.observedAt = observedAt
    self.safetyStatus = safetyStatus
    self.dhtState = dhtState
    self.pexState = pexState
    self.lpdState = lpdState
    self.spokenDialog = spokenDialog
    self.accessibleSummary = accessibleSummary
  }
}

/// Redacted structured result for the Check H&R Protection query.
public struct MobileHitAndRunResult: Equatable, Sendable {
  /// Freshness or failure availability state.
  public let availability: MobileQueryAvailability
  /// Observation timestamp associated with this result.
  public let observedAt: Date
  /// Distinguishes configured H&R rules from unknown or disabled policy state.
  public let ruleStatus: MobileHitAndRunRuleStatus
  /// Count of protected tasks, or `nil` when unavailable or rules are unknown.
  public let protectedTaskCount: Int?
  /// Nearest remaining seeding duration in seconds among duration-constrained protected tasks.
  public let nearestRemainingSeconds: Int64?
  /// Short redacted obligation summary (duration or ratio target), never containing names/hosts.
  public let nearestObligationSummary: String?
  /// Total task count observed on the selected server.
  public let totalTaskCount: Int?
  /// Concise localized spoken response free of sensitive identifiers.
  public let spokenDialog: String
  /// Accessible summary matching the spoken and visual snippet state.
  public let accessibleSummary: String

  /// Creates an H&R protection result.
  public init(
    availability: MobileQueryAvailability,
    observedAt: Date,
    ruleStatus: MobileHitAndRunRuleStatus,
    protectedTaskCount: Int?,
    nearestRemainingSeconds: Int64?,
    nearestObligationSummary: String?,
    totalTaskCount: Int?,
    spokenDialog: String,
    accessibleSummary: String
  ) {
    self.availability = availability
    self.observedAt = observedAt
    self.ruleStatus = ruleStatus
    self.protectedTaskCount = protectedTaskCount
    self.nearestRemainingSeconds = nearestRemainingSeconds
    self.nearestObligationSummary = nearestObligationSummary
    self.totalTaskCount = totalTaskCount
    self.spokenDialog = spokenDialog
    self.accessibleSummary = accessibleSummary
  }
}

/// Strictly read-only, privacy-redacted mobile query facade over `PurePTAutomationService`.
///
/// Designed for iOS/iPadOS Siri, App Intents, and Shortcuts without requiring StoreKit
/// entitlements, AI providers, or MCP hosts.
public struct MobileReadOnlyQueryService: Sendable {
  private static let logger = Logger(subsystem: "PurePT", category: "MobileQueries")

  private let store: PurePTStore
  private let automationService: PurePTAutomationService
  private let requestTimeout: TimeInterval
  private let staleThreshold: TimeInterval
  private let isAuthenticationRequired: @Sendable () async -> Bool
  private let cachedSnapshotProvider: (@Sendable (UUID) async -> MobileCachedTransferSnapshot?)?
  private let nowProvider: @Sendable () -> Date

  /// Creates a read-only mobile query service backed by `PurePTAutomationService`.
  public init(
    store: PurePTStore,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend = {
      TorrentBackendFactory.makeBackend(profile: $0)
    },
    errorDictionary: TrackerErrorDictionary = .shared,
    requestTimeout: TimeInterval = 10,
    staleThreshold: TimeInterval = RemoteTransferBrowser.defaultStaleThreshold,
    isAuthenticationRequired: @escaping @Sendable () async -> Bool = { false },
    cachedSnapshotProvider: (@Sendable (UUID) async -> MobileCachedTransferSnapshot?)? = nil,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.store = store
    self.automationService = PurePTAutomationService(
      store: store,
      backendFactory: backendFactory,
      errorDictionary: errorDictionary,
      nowProvider: nowProvider
    )
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0 ? requestTimeout : 10
    self.staleThreshold =
      staleThreshold.isFinite && staleThreshold > 0
      ? staleThreshold
      : RemoteTransferBrowser.defaultStaleThreshold
    self.isAuthenticationRequired = isAuthenticationRequired
    self.cachedSnapshotProvider = cachedSnapshotProvider
    self.nowProvider = nowProvider
  }

  /// Returns `true` when an observation timestamp has aged past `staleThreshold`.
  public func isObservationStale(_ observedAt: Date) -> Bool {
    let age = nowProvider().timeIntervalSince(observedAt)
    guard age.isFinite else { return true }
    return age > staleThreshold
  }

  private func availabilityForSnapshot(observedAt: Date, count: Int) -> MobileQueryAvailability {
    if isObservationStale(observedAt) { return .stale }
    return count == 0 ? .empty : .live
  }

  /// Queries transfer rates, active/total task counts, and Turtle Mode state.
  public func getTransferStatus(locale: String? = nil) async -> MobileTransferStatusResult {
    let resolvedLocale = L10n.normalizeLocale(locale ?? L10n.currentLocale)
    switch await resolveActivePermittedProfile() {
    case .blocked(let availability):
      Self.logOutcome(query: "transfer_status", availability: availability)
      return makeUnavailableTransferStatus(availability: availability, locale: resolvedLocale)
    case .ready(let profile):
      let observation = NetworkErrorObservation.Box()
      do {
        let report = try await performQuery(for: profile, observation: observation) {
          try await automationService.mobileTransferSnapshot(
            for: profile,
            timeout: requestTimeout
          )
        }
        if let failure = await accessFailure(afterQueryFor: profile) {
          return makeUnavailableTransferStatus(
            availability: failure, locale: resolvedLocale)
        }
        let availability = availabilityForSnapshot(
          observedAt: report.observedAt, count: report.totalTorrentCount)
        let uploadText = Formatters.compactSpeed(report.uploadSpeedBytesPerSecond)
        let downloadText = Formatters.compactSpeed(report.downloadSpeedBytesPerSecond)
        let dialog = Self.transferStatusDialog(
          availability: availability,
          uploadText: uploadText,
          downloadText: downloadText,
          activeCount: report.activeTorrentCount,
          totalCount: report.totalTorrentCount,
          isTurtleModeEnabled: report.isTurtleModeEnabled,
          locale: resolvedLocale
        )
        Self.logOutcome(query: "transfer_status", availability: availability)
        return MobileTransferStatusResult(
          availability: availability,
          observedAt: report.observedAt,
          uploadSpeedBytesPerSecond: report.uploadSpeedBytesPerSecond,
          downloadSpeedBytesPerSecond: report.downloadSpeedBytesPerSecond,
          uploadSpeedText: uploadText,
          downloadSpeedText: downloadText,
          activeTaskCount: report.activeTorrentCount,
          totalTaskCount: report.totalTorrentCount,
          isTurtleModeEnabled: report.isTurtleModeEnabled,
          spokenDialog: dialog,
          accessibleSummary: dialog
        )
      } catch {
        let failure =
          await accessFailure(afterQueryFor: profile)
          ?? Self.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
        if failure == .offline || failure == .timedOut,
          let cached = await cachedSnapshotIfUsable(for: profile.id)
        {
          if let failure = await accessFailure(afterQueryFor: profile) {
            return makeUnavailableTransferStatus(
              availability: failure, locale: resolvedLocale)
          }
          let uploadText = Formatters.compactSpeed(cached.uploadSpeedBytesPerSecond)
          let downloadText = Formatters.compactSpeed(cached.downloadSpeedBytesPerSecond)
          let dialog = Self.transferStatusDialog(
            availability: .stale,
            uploadText: uploadText,
            downloadText: downloadText,
            activeCount: cached.activeTaskCount,
            totalCount: cached.totalTaskCount,
            isTurtleModeEnabled: cached.isTurtleModeEnabled,
            locale: resolvedLocale
          )
          Self.logOutcome(query: "transfer_status", availability: .stale)
          return MobileTransferStatusResult(
            availability: .stale,
            observedAt: cached.observedAt,
            uploadSpeedBytesPerSecond: cached.uploadSpeedBytesPerSecond,
            downloadSpeedBytesPerSecond: cached.downloadSpeedBytesPerSecond,
            uploadSpeedText: uploadText,
            downloadSpeedText: downloadText,
            activeTaskCount: cached.activeTaskCount,
            totalTaskCount: cached.totalTaskCount,
            isTurtleModeEnabled: cached.isTurtleModeEnabled,
            spokenDialog: dialog,
            accessibleSummary: dialog
          )
        }
        Self.logOutcome(query: "transfer_status", availability: failure)
        return makeUnavailableTransferStatus(availability: failure, locale: resolvedLocale)
      }
    }
  }

  /// Queries affected task count and tracker/local error breakdown without leaking details.
  public func checkErrors(locale: String? = nil) async -> MobileErrorCheckResult {
    let resolvedLocale = L10n.normalizeLocale(locale ?? L10n.currentLocale)
    switch await resolveActivePermittedProfile() {
    case .blocked(let availability):
      Self.logOutcome(query: "errors", availability: availability)
      return makeUnavailableErrorCheck(availability: availability, locale: resolvedLocale)
    case .ready(let profile):
      let observation = NetworkErrorObservation.Box()
      do {
        let breakdown = try await performQuery(for: profile, observation: observation) {
          try await automationService.diagnoseErrorsWithBreakdown(
            for: profile,
            locale: resolvedLocale,
            timeout: requestTimeout
          )
        }
        if let failure = await accessFailure(afterQueryFor: profile) {
          return makeUnavailableErrorCheck(
            availability: failure, locale: resolvedLocale)
        }
        let affectedCount = breakdown.report.errorCount
        let availability = availabilityForSnapshot(
          observedAt: breakdown.observedAt, count: breakdown.totalTorrentCount)
        let canOpen = affectedCount > 0
        let dialog = Self.errorCheckDialog(
          availability: availability,
          affectedCount: affectedCount,
          trackerErrorCount: breakdown.trackerErrorCount,
          localErrorCount: breakdown.localErrorCount,
          locale: resolvedLocale
        )
        Self.logOutcome(query: "errors", availability: availability)
        return MobileErrorCheckResult(
          availability: availability,
          observedAt: breakdown.observedAt,
          affectedTaskCount: affectedCount,
          trackerErrorCount: breakdown.trackerErrorCount,
          localErrorCount: breakdown.localErrorCount,
          totalTaskCount: breakdown.totalTorrentCount,
          canOpenFilteredErrorsInApp: canOpen,
          spokenDialog: dialog,
          accessibleSummary: dialog
        )
      } catch {
        let failure =
          await accessFailure(afterQueryFor: profile)
          ?? Self.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
        if failure == .offline || failure == .timedOut,
          let cached = await cachedSnapshotIfUsable(for: profile.id),
          let affected = cached.affectedErrorCount,
          let trackerCount = cached.trackerErrorCount,
          let localCount = cached.localErrorCount
        {
          if let failure = await accessFailure(afterQueryFor: profile) {
            return makeUnavailableErrorCheck(
              availability: failure, locale: resolvedLocale)
          }
          let canOpen = affected > 0
          let dialog = Self.errorCheckDialog(
            availability: .stale,
            affectedCount: affected,
            trackerErrorCount: trackerCount,
            localErrorCount: localCount,
            locale: resolvedLocale
          )
          Self.logOutcome(query: "errors", availability: .stale)
          return MobileErrorCheckResult(
            availability: .stale,
            observedAt: cached.observedAt,
            affectedTaskCount: affected,
            trackerErrorCount: trackerCount,
            localErrorCount: localCount,
            totalTaskCount: cached.totalTaskCount,
            canOpenFilteredErrorsInApp: canOpen,
            spokenDialog: dialog,
            accessibleSummary: dialog
          )
        }
        Self.logOutcome(query: "errors", availability: failure)
        return makeUnavailableErrorCheck(availability: failure, locale: resolvedLocale)
      }
    }
  }

  /// Queries PT Safe Mode strictly read-only, reporting DHT, PEX, and LPD states where known.
  public func checkPTSafety(locale: String? = nil) async -> MobilePTSafetyResult {
    let resolvedLocale = L10n.normalizeLocale(locale ?? L10n.currentLocale)
    switch await resolveActivePermittedProfile() {
    case .blocked(let availability):
      Self.logOutcome(query: "pt_safety", availability: availability)
      return makeUnavailablePTSafety(availability: availability, locale: resolvedLocale)
    case .ready(let profile):
      let observation = NetworkErrorObservation.Box()
      let assessmentOutcome: (assessment: PTSafeModeAssessment, observedAt: Date)
      do {
        assessmentOutcome = try await performQuery(for: profile, observation: observation) {
          try await automationService.assessPTSafetyReadOnly(
            for: profile,
            timeout: requestTimeout
          )
        }
      } catch {
        let failure =
          await accessFailure(afterQueryFor: profile)
          ?? Self.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
        if failure == .offline || failure == .timedOut,
          let cached = await cachedSnapshotIfUsable(for: profile.id),
          let cachedAssessment = cached.ptSafeAssessment
        {
          if let failure = await accessFailure(afterQueryFor: profile) {
            return makeUnavailablePTSafety(
              availability: failure, locale: resolvedLocale)
          }
          return buildPTSafetyResult(
            from: cachedAssessment,
            availability: .stale,
            observedAt: cached.observedAt,
            locale: resolvedLocale
          )
        }
        Self.logOutcome(query: "pt_safety", availability: failure)
        return makeUnavailablePTSafety(availability: failure, locale: resolvedLocale)
      }

      if let failure = await accessFailure(afterQueryFor: profile) {
        return makeUnavailablePTSafety(
          availability: failure, locale: resolvedLocale)
      }
      let assessment = assessmentOutcome.assessment
      let availability: MobileQueryAvailability
      switch assessment.state {
      case .verified, .unsafe:
        availability = isObservationStale(assessmentOutcome.observedAt) ? .stale : .live
      case .unavailable:
        availability = .unknown
      }

      return buildPTSafetyResult(
        from: assessment,
        availability: availability,
        observedAt: assessmentOutcome.observedAt,
        locale: resolvedLocale
      )
    }
  }

  /// Queries protected H&R task count and nearest seeding obligation under configured rules.
  public func checkHitAndRunProtection(locale: String? = nil) async -> MobileHitAndRunResult {
    let resolvedLocale = L10n.normalizeLocale(locale ?? L10n.currentLocale)
    switch await resolveActivePermittedProfile() {
    case .blocked(let availability):
      Self.logOutcome(query: "hr_protection", availability: availability)
      return makeUnavailableHitAndRun(
        availability: availability,
        ruleStatus: .unknown,
        locale: resolvedLocale
      )
    case .ready(let profile):
      let policy: HitAndRunPolicy
      let trackerProfiles: [TrackerProfile]
      do {
        policy = try store.inspectHitAndRunPolicyReadOnly() ?? HitAndRunPolicy()
        trackerProfiles = try store.loadTrackerProfilesStrict() ?? []
      } catch {
        Self.logOutcome(query: "hr_protection", availability: .unknown)
        return makeUnavailableHitAndRun(
          availability: .unknown,
          ruleStatus: .unknown,
          locale: resolvedLocale
        )
      }

      func rulesAreCurrent() -> Bool {
        do {
          let current = try store.inspectHitAndRunPolicyReadOnly() ?? HitAndRunPolicy()
          let profiles = try store.loadTrackerProfilesStrict() ?? []
          return current == policy && profiles == trackerProfiles
        } catch {
          return false
        }
      }

      let hasActiveRules =
        policy.isEnabled
        && (policy.defaultRule.hasActiveTargets
          || policy.trackerOverrides.contains(where: { $0.rule.hasActiveTargets }))
      guard hasActiveRules else {
        Self.logOutcome(query: "hr_protection", availability: .unknown)
        return makeUnavailableHitAndRun(
          availability: .unknown,
          ruleStatus: .unknown,
          locale: resolvedLocale
        )
      }

      let observation = NetworkErrorObservation.Box()
      do {
        let snapshot = try await performQuery(for: profile, observation: observation) {
          try await automationService.evaluateHitAndRunSnapshot(
            for: profile,
            policy: policy,
            trackerProfiles: trackerProfiles,
            locale: resolvedLocale,
            timeout: requestTimeout
          )
        }
        if let failure = await accessFailure(afterQueryFor: profile) {
          return makeUnavailableHitAndRun(
            availability: failure, ruleStatus: .unknown, locale: resolvedLocale)
        }
        if !rulesAreCurrent() || snapshot.hasIncompleteTrackerMetadata {
          Self.logOutcome(query: "hr_protection", availability: .unknown)
          return MobileHitAndRunResult(
            availability: .unknown,
            observedAt: snapshot.observedAt,
            ruleStatus: .unknown,
            protectedTaskCount: nil,
            nearestRemainingSeconds: nil,
            nearestObligationSummary: nil,
            totalTaskCount: snapshot.totalCount,
            spokenDialog: Self.hitAndRunUnknownRulesDialog(locale: resolvedLocale),
            accessibleSummary: Self.hitAndRunUnknownRulesDialog(locale: resolvedLocale)
          )
        }
        let availability = availabilityForSnapshot(
          observedAt: snapshot.observedAt, count: snapshot.totalCount)
        let dialog = Self.hitAndRunDialog(
          availability: availability,
          protectedCount: snapshot.protectedCount,
          nearestRemainingSeconds: snapshot.nearestRemainingSeconds,
          nearestObligationSummary: snapshot.nearestObligationSummary,
          locale: resolvedLocale
        )
        Self.logOutcome(query: "hr_protection", availability: availability)
        return MobileHitAndRunResult(
          availability: availability,
          observedAt: snapshot.observedAt,
          ruleStatus: .configured,
          protectedTaskCount: snapshot.protectedCount,
          nearestRemainingSeconds: snapshot.nearestRemainingSeconds,
          nearestObligationSummary: snapshot.nearestObligationSummary,
          totalTaskCount: snapshot.totalCount,
          spokenDialog: dialog,
          accessibleSummary: dialog
        )
      } catch {
        let failure =
          await accessFailure(afterQueryFor: profile)
          ?? Self.classifyFailure(
            error,
            observedURLErrorCode: observation.lastURLErrorCode
          )
        if failure == .offline || failure == .timedOut,
          let cached = await cachedSnapshotIfUsable(for: profile.id),
          cached.hitAndRunRuleStatus == .configured,
          let protectedCount = cached.protectedHitAndRunCount
        {
          if let failure = await accessFailure(afterQueryFor: profile) {
            return makeUnavailableHitAndRun(
              availability: failure, ruleStatus: .unknown, locale: resolvedLocale)
          }
          guard rulesAreCurrent() else {
            return makeUnavailableHitAndRun(
              availability: .unknown, ruleStatus: .unknown, locale: resolvedLocale)
          }
          let dialog = Self.hitAndRunDialog(
            availability: .stale,
            protectedCount: protectedCount,
            nearestRemainingSeconds: cached.nearestHitAndRunRemainingSeconds,
            nearestObligationSummary: cached.nearestHitAndRunObligationSummary,
            locale: resolvedLocale
          )
          Self.logOutcome(query: "hr_protection", availability: .stale)
          return MobileHitAndRunResult(
            availability: .stale,
            observedAt: cached.observedAt,
            ruleStatus: .configured,
            protectedTaskCount: protectedCount,
            nearestRemainingSeconds: cached.nearestHitAndRunRemainingSeconds,
            nearestObligationSummary: cached.nearestHitAndRunObligationSummary,
            totalTaskCount: cached.totalTaskCount,
            spokenDialog: dialog,
            accessibleSummary: dialog
          )
        }
        guard rulesAreCurrent() else {
          return makeUnavailableHitAndRun(
            availability: .unknown, ruleStatus: .unknown, locale: resolvedLocale)
        }
        Self.logOutcome(query: "hr_protection", availability: failure)
        return makeUnavailableHitAndRun(
          availability: failure,
          ruleStatus: failure == .offline || failure == .timedOut ? .configured : .unknown,
          locale: resolvedLocale
        )
      }
    }
  }

  // MARK: - Profile & Access Gate

  private enum ProfileResolution {
    case ready(ServerProfile)
    case blocked(MobileQueryAvailability)
  }

  private func resolveActivePermittedProfile() async -> ProfileResolution {
    if await isAuthenticationRequired() {
      return .blocked(.authenticationRequired)
    }

    do {
      switch try store.readOnlySelection() {
      case .empty: return .blocked(.unconfigured)
      case .selectionRequired: return .blocked(.selectionRequired)
      case .unavailable: return .blocked(.configurationUnavailable)
      case .selected(let profile): return .ready(profile)
      }
    } catch {
      switch KeychainAccessFailure.classify(error)?.kind {
      case .locked, .denied, .cancelled: return .blocked(.authenticationRequired)
      default: return .blocked(.configurationUnavailable)
      }
    }
  }

  // Bind every dispatch and retry, including tracker fan-out and reauthentication.
  private func performQuery<T: Sendable>(
    for profile: ServerProfile,
    observation: NetworkErrorObservation.Box,
    operation: @Sendable () async throws -> T
  ) async throws -> T {
    let canSubmit: @Sendable () async -> Bool = {
      await accessFailure(afterQueryFor: profile) == nil
    }
    return try await BackendProfileBinding.withSubmissionCheck(canSubmit) {
      try await NetworkErrorObservation.$current.withValue(observation) {
        try await operation()
      }
    }
  }

  private func accessFailure(afterQueryFor original: ServerProfile) async
    -> MobileQueryAvailability?
  {
    switch await resolveActivePermittedProfile() {
    case .blocked(let failure): return failure
    case .ready(let current): return current == original ? nil : .selectionRequired
    }
  }

  private func cachedSnapshotIfUsable(for profileID: UUID) async -> MobileCachedTransferSnapshot? {
    guard let cached = await cachedSnapshotProvider?(profileID),
      cached.profileID == profileID
    else { return nil }
    let age = nowProvider().timeIntervalSince(cached.observedAt)
    guard age.isFinite, age >= 0 else { return nil }
    return cached
  }

  // MARK: - Error Classification

  internal static func classifyFailure(
    _ error: Error,
    observedURLErrorCode: Int? = nil
  ) -> MobileQueryAvailability {
    if error is PurePTAutomationService.QueryTimeoutError {
      return .timedOut
    }
    if let urlError = error as? URLError {
      if urlError.code == .timedOut { return .timedOut }
      if urlError.code == .userAuthenticationRequired { return .authenticationRequired }
      return .offline
    }
    if let posix = error as? POSIXError, posix.code == .ETIMEDOUT {
      return .timedOut
    }
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .unauthorized, .forbidden:
        return .authenticationRequired
      case .httpError(let statusCode, _):
        if statusCode == 401 || statusCode == 403 {
          return .authenticationRequired
        }
        return .offline
      case .networkError:
        if observedURLErrorCode == URLError.timedOut.rawValue {
          return .timedOut
        }
        if observedURLErrorCode == URLError.userAuthenticationRequired.rawValue {
          return .authenticationRequired
        }
        return .offline
      case .decodingError, .encodingError:
        return .unknown
      case .invalidURL, .invalidArgument:
        return .configurationUnavailable
      case .missingSessionID, .rpcError, .profileChanged, .addedTorrentFileSelectionFailed:
        return .offline
      }
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == URLError.timedOut.rawValue {
      return .timedOut
    }
    if nsError.domain == NSURLErrorDomain
      && nsError.code == URLError.userAuthenticationRequired.rawValue
    {
      return .authenticationRequired
    }
    if observedURLErrorCode == URLError.timedOut.rawValue {
      return .timedOut
    }
    if observedURLErrorCode == URLError.userAuthenticationRequired.rawValue {
      return .authenticationRequired
    }
    return .offline
  }

  // MARK: - Result & Localized Dialog Builders

  private func buildPTSafetyResult(
    from assessment: PTSafeModeAssessment,
    availability: MobileQueryAvailability,
    observedAt: Date,
    locale: String
  ) -> MobilePTSafetyResult {
    let status: MobilePTSafetyStatus
    switch assessment.state {
    case .verified:
      status = .verifiedSafe
    case .unsafe:
      status = .unsafe
    case .unavailable:
      status = .unavailable
    }
    let dht = assessment.protocols.first(where: { $0.protocolKind == .dht })?.state
    let pex = assessment.protocols.first(where: { $0.protocolKind == .pex })?.state
    let lpd = assessment.protocols.first(where: { $0.protocolKind == .lpd })?.state
    let dialog = Self.ptSafetyDialog(
      availability: availability,
      status: status,
      dhtState: dht,
      pexState: pex,
      lpdState: lpd,
      locale: locale
    )
    Self.logOutcome(query: "pt_safety", availability: availability)
    return MobilePTSafetyResult(
      availability: availability,
      observedAt: observedAt,
      safetyStatus: status,
      dhtState: dht,
      pexState: pex,
      lpdState: lpd,
      spokenDialog: dialog,
      accessibleSummary: dialog
    )
  }

  private func makeUnavailableTransferStatus(
    availability: MobileQueryAvailability,
    locale: String
  ) -> MobileTransferStatusResult {
    let dialog = Self.unavailableDialog(for: availability, locale: locale)
    return MobileTransferStatusResult(
      availability: availability,
      observedAt: nowProvider(),
      uploadSpeedBytesPerSecond: nil,
      downloadSpeedBytesPerSecond: nil,
      uploadSpeedText: nil,
      downloadSpeedText: nil,
      activeTaskCount: nil,
      totalTaskCount: nil,
      isTurtleModeEnabled: nil,
      spokenDialog: dialog,
      accessibleSummary: dialog
    )
  }

  private func makeUnavailableErrorCheck(
    availability: MobileQueryAvailability,
    locale: String
  ) -> MobileErrorCheckResult {
    let dialog = Self.unavailableDialog(for: availability, locale: locale)
    return MobileErrorCheckResult(
      availability: availability,
      observedAt: nowProvider(),
      affectedTaskCount: nil,
      trackerErrorCount: nil,
      localErrorCount: nil,
      totalTaskCount: nil,
      canOpenFilteredErrorsInApp: false,
      spokenDialog: dialog,
      accessibleSummary: dialog
    )
  }

  private func makeUnavailablePTSafety(
    availability: MobileQueryAvailability,
    locale: String
  ) -> MobilePTSafetyResult {
    let dialog = Self.unavailableDialog(for: availability, locale: locale)
    return MobilePTSafetyResult(
      availability: availability,
      observedAt: nowProvider(),
      safetyStatus: .unavailable,
      dhtState: nil,
      pexState: nil,
      lpdState: nil,
      spokenDialog: dialog,
      accessibleSummary: dialog
    )
  }

  private func makeUnavailableHitAndRun(
    availability: MobileQueryAvailability,
    ruleStatus: MobileHitAndRunRuleStatus,
    locale: String
  ) -> MobileHitAndRunResult {
    let dialog =
      availability == .unknown
      ? Self.hitAndRunUnknownRulesDialog(locale: locale)
      : Self.unavailableDialog(for: availability, locale: locale)
    return MobileHitAndRunResult(
      availability: availability,
      observedAt: nowProvider(),
      ruleStatus: ruleStatus,
      protectedTaskCount: nil,
      nearestRemainingSeconds: nil,
      nearestObligationSummary: nil,
      totalTaskCount: nil,
      spokenDialog: dialog,
      accessibleSummary: dialog
    )
  }

  private static func unavailableDialog(
    for availability: MobileQueryAvailability,
    locale: String
  ) -> String {
    switch availability {
    case .unconfigured:
      return L10n.string(
        "No server is selected in PurePT. Open PurePT to add and select a server.",
        locale: locale
      )
    case .selectionRequired:
      return L10n.string(
        "Multiple servers are saved in PurePT. Open PurePT to select the active server.",
        locale: locale
      )
    case .authenticationRequired:
      return L10n.string(
        "Authentication is required. Unlock your device or review server credentials in PurePT.",
        locale: locale
      )
    case .configurationUnavailable:
      return L10n.string(
        "The selected server configuration is unavailable. Open PurePT to review it.",
        locale: locale
      )
    case .timedOut:
      return L10n.string(
        "The selected server timed out before responding. Try again shortly.",
        locale: locale
      )
    case .offline:
      return L10n.string(
        "The selected server is offline or unreachable right now.",
        locale: locale
      )
    case .unknown:
      return L10n.string(
        "Status is unavailable because the selected server did not report complete data.",
        locale: locale
      )
    case .live, .empty, .stale:
      return L10n.string(
        "Status is unavailable right now.",
        locale: locale
      )
    }
  }

  private static func transferStatusDialog(
    availability: MobileQueryAvailability,
    uploadText: String,
    downloadText: String,
    activeCount: Int,
    totalCount: Int,
    isTurtleModeEnabled: Bool?,
    locale: String
  ) -> String {
    let prefix =
      availability == .stale
      ? L10n.string("Showing cached status.", locale: locale) + " "
      : ""
    if availability == .empty {
      let turtleText = turtleModeFragment(isTurtleModeEnabled, locale: locale)
      return prefix
        + L10n.format(
          "No tasks on the selected server. Upload %@, download %@.%@",
          locale: locale,
          uploadText,
          downloadText,
          turtleText
        )
    }
    let turtleText = turtleModeFragment(isTurtleModeEnabled, locale: locale)
    return prefix
      + L10n.format(
        "Upload %@, download %@. %lld active of %lld total.%@",
        locale: locale,
        uploadText,
        downloadText,
        Int64(activeCount),
        Int64(totalCount),
        turtleText
      )
  }

  private static func turtleModeFragment(_ enabled: Bool?, locale: String) -> String {
    guard let enabled else { return "" }
    let stateText =
      enabled
      ? L10n.string("Turtle Mode is on.", locale: locale)
      : L10n.string("Turtle Mode is off.", locale: locale)
    return " " + stateText
  }

  private static func errorCheckDialog(
    availability: MobileQueryAvailability,
    affectedCount: Int,
    trackerErrorCount: Int,
    localErrorCount: Int,
    locale: String
  ) -> String {
    let prefix =
      availability == .stale
      ? L10n.string("Showing cached error status.", locale: locale) + " "
      : ""
    if availability == .empty {
      return prefix + L10n.string("No tasks on the selected server.", locale: locale)
    }
    if affectedCount == 0 {
      return prefix
        + L10n.string("No tasks currently have errors on the selected server.", locale: locale)
    }
    let countSentence = L10n.plural(
      affectedCount,
      singular: "%lld task has an error.",
      plural: "%lld tasks have errors.",
      locale: locale
    )
    let breakdown = L10n.format(
      "%lld tracker, %lld local.",
      locale: locale,
      Int64(trackerErrorCount),
      Int64(localErrorCount)
    )
    let openHint = L10n.string(
      "Open the filtered error list privately in PurePT to review details.",
      locale: locale
    )
    return "\(prefix)\(countSentence) \(breakdown) \(openHint)"
  }

  private static func ptSafetyDialog(
    availability: MobileQueryAvailability,
    status: MobilePTSafetyStatus,
    dhtState: PeerDiscoveryFlagState?,
    pexState: PeerDiscoveryFlagState?,
    lpdState: PeerDiscoveryFlagState?,
    locale: String
  ) -> String {
    let prefix =
      availability == .stale
      ? L10n.string("Showing cached PT safety status.", locale: locale) + " "
      : ""
    let headline: String
    switch status {
    case .verifiedSafe:
      headline = L10n.string("PT Safe Mode is verified safe.", locale: locale)
    case .unsafe:
      headline = L10n.string("PT Safe Mode is unsafe.", locale: locale)
    case .unavailable:
      headline = L10n.string("PT Safe Mode status is unavailable.", locale: locale)
    }
    let flags = [
      ("DHT", dhtState),
      ("PEX", pexState),
      ("LPD", lpdState),
    ].compactMap { label, state -> String? in
      guard let state else { return nil }
      return "\(label) \(localizedFlagState(state, locale: locale))"
    }
    if flags.isEmpty {
      return prefix + headline
    }
    return prefix + headline + " " + flags.joined(separator: ", ") + "."
  }

  private static func localizedFlagState(
    _ state: PeerDiscoveryFlagState,
    locale: String
  ) -> String {
    switch state {
    case .disabled:
      return L10n.string("off", locale: locale)
    case .enabled:
      return L10n.string("on", locale: locale)
    case .unknown:
      return L10n.string("unknown", locale: locale)
    case .unsupported:
      return L10n.string("unsupported", locale: locale)
    }
  }

  private static func hitAndRunUnknownRulesDialog(locale: String) -> String {
    L10n.string(
      "Hit & Run rules are not configured or could not be verified. Open PurePT to review rules.",
      locale: locale
    )
  }

  private static func hitAndRunDialog(
    availability: MobileQueryAvailability,
    protectedCount: Int,
    nearestRemainingSeconds: Int64?,
    nearestObligationSummary: String?,
    locale: String
  ) -> String {
    let prefix =
      availability == .stale
      ? L10n.string("Showing cached H&R status.", locale: locale) + " "
      : ""
    if availability == .empty {
      return prefix
        + L10n.string("No tasks on the selected server under configured H&R rules.", locale: locale)
    }
    if protectedCount == 0 {
      return prefix
        + L10n.string("0 tasks are currently H&R protected under configured rules.", locale: locale)
    }
    let countSentence = L10n.plural(
      protectedCount,
      singular: "%lld task is H&R protected.",
      plural: "%lld tasks are H&R protected.",
      locale: locale
    )
    if let nearestRemainingSeconds,
      nearestObligationSummary == nil
        || nearestObligationSummary == Formatters.hoursDuration(nearestRemainingSeconds)
    {
      let durationText = Formatters.hoursDuration(nearestRemainingSeconds)
      return prefix + countSentence + " "
        + L10n.format("Nearest remaining time: %@.", locale: locale, durationText)
    }
    if let nearestObligationSummary, !nearestObligationSummary.isEmpty {
      return prefix + countSentence + " "
        + L10n.format("Nearest target: %@.", locale: locale, nearestObligationSummary)
    }
    return prefix + countSentence
  }

  private static func logOutcome(query: String, availability: MobileQueryAvailability) {
    let state = availability.rawValue
    logger.debug("Mobile query \(query, privacy: .public) state=\(state, privacy: .public)")
  }
}
