import Foundation

/// Shared daemon safety helpers for Turtle Mode, PT Safe Mode enforcement, and H&R pause guards.
public enum DaemonSafetyOperations: Sendable {
  /// Validation failure thrown when Turtle Mode caps are not configured before enabling.
  public enum TurtleModeError: Error, Equatable, Sendable {
    /// Download or upload Turtle Mode speed cap is below 1 KB/s.
    case invalidLimits
  }

  /// Result of partitioning candidate torrents against a `HitAndRunPolicy` before pausing.
  public struct HitAndRunPausePartition: Sendable {
    /// Active torrents that are safe to pause under the current policy and override flag.
    public let pausable: [Torrent]
    /// Torrents that were already paused.
    public let alreadyPaused: [Torrent]
    /// Active torrents blocked from pausing due to H&R protection.
    public let blockedProtected: [(torrent: Torrent, evaluation: HitAndRunEvaluation)]

    /// Creates a pause partition value.
    public init(
      pausable: [Torrent],
      alreadyPaused: [Torrent],
      blockedProtected: [(torrent: Torrent, evaluation: HitAndRunEvaluation)]
    ) {
      self.pausable = pausable
      self.alreadyPaused = alreadyPaused
      self.blockedProtected = blockedProtected
    }
  }

  /// Resolves the target Turtle Mode boolean for `action`, validating non-zero caps when enabling.
  public static func resolveTurtleModeTarget(
    action: AutomationTurtleAction,
    current: SessionConfig
  ) throws -> Bool {
    switch action {
    case .enable:
      guard current.altSpeedDown >= 1 && current.altSpeedUp >= 1 else {
        throw TurtleModeError.invalidLimits
      }
      return true
    case .disable:
      return false
    case .toggle:
      let nextEnabled = !current.altSpeedEnabled
      if nextEnabled {
        guard current.altSpeedDown >= 1 && current.altSpeedUp >= 1 else {
          throw TurtleModeError.invalidLimits
        }
      }
      return nextEnabled
    }
  }

  /// Applies a Turtle Mode action on `backend` without modifying DHT/PEX/LPD flags and re-verifies.
  public static func applyTurtleMode(
    action: AutomationTurtleAction,
    using backend: any TorrentBackend,
    skipInitialFetchOnDisable: Bool = false
  ) async throws -> SessionConfig {
    let targetEnabled: Bool
    if action == .disable && skipInitialFetchOnDisable {
      targetEnabled = false
    } else {
      let current = try await backend.getSession()
      targetEnabled = try resolveTurtleModeTarget(action: action, current: current)
    }

    // Preserve PT Safe Mode: send ONLY altSpeedEnabled in SessionUpdate.
    try await backend.setSession(SessionUpdate(altSpeedEnabled: targetEnabled))
    return try await backend.getSession()
  }

  /// Combined result of evaluating and optionally enforcing PT Safe Mode against a backend.
  public struct PTSafeModeVerificationResult: Equatable, Sendable {
    /// Fail-closed PT Safe Mode assessment derived from daemon state and capabilities.
    public let assessment: PTSafeModeAssessment
    /// Latest session configuration fetched from the daemon, if reachable.
    public let session: SessionConfig?
    /// True when `enforcePTSafeMode(timeout:)` was invoked during this check.
    public let didEnforce: Bool

    /// Creates a PT Safe Mode verification result.
    public init(
      assessment: PTSafeModeAssessment,
      session: SessionConfig?,
      didEnforce: Bool
    ) {
      self.assessment = assessment
      self.session = session
      self.didEnforce = didEnforce
    }
  }

  /// Verifies that the daemon is PT-safe, enforcing PT Safe Mode if needed and re-fetching config.
  public static func verifyOrEnforcePTSafeMode(
    using backend: any TorrentBackend
  ) async throws -> SessionConfig {
    var config = try await backend.getSession()
    if !config.isPTSafe {
      try await backend.enforcePTSafeMode()
      config = try await backend.getSession()
    }
    return config
  }

  /// Executes `operation` bound to the backend's current profile generation if not already bound.
  static func withProfileBinding<T: Sendable>(
    for backend: any TorrentBackend,
    operation: @Sendable () async throws -> T
  ) async throws -> T {
    let backendID = UInt(bitPattern: ObjectIdentifier(backend))
    if let existing = BackendProfileBinding.current, existing.backendID == backendID {
      return try await operation()
    }
    let snapshot = await backend.profileSnapshot
    let binding = BackendProfileBinding(
      backendID: backendID,
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )
    return try await BackendProfileBinding.withBinding(binding, operation: operation)
  }

  // qBittorrent combines preferences and version requests. If a later request
  // reauthenticates, the flags may belong to the old session. Retry the read once.
  static func readSafetySession(
    using backend: any TorrentBackend, timeout: TimeInterval
  ) async throws -> SessionConfig {
    guard backend.engineKind == .qbittorrent else {
      return try await backend.getSession(timeout: timeout)
    }
    let before = await backend.sessionSyncState.rotationCount
    let session = try await backend.getSession(timeout: timeout)
    let after = await backend.sessionSyncState.rotationCount
    guard before != after else { return session }
    try Task.checkCancellation()
    let refreshed = try await backend.getSession(timeout: timeout)
    guard await backend.sessionSyncState.rotationCount == after else {
      throw TransmissionRPCError.profileChanged
    }
    return refreshed
  }

  /// Evaluates PT Safe Mode against backend capabilities and optionally enforces safe flags.
  public static func assessOrEnforcePTSafeMode(
    using backend: any TorrentBackend,
    policyEnabled: Bool = true,
    enforceIfUnsafe: Bool = true,
    timeout: TimeInterval = 10,
    now: Date = Date(),
    authorizeEnforcement: @Sendable () async -> Bool = { true }
  ) async -> PTSafeModeVerificationResult {
    let snapshot = await backend.profileSnapshot
    let profile = snapshot.profile
    let engine = backend.engineKind
    let capabilities = backend.capabilities
    let secrets = [profile.password]
    let backendID = UInt(bitPattern: ObjectIdentifier(backend))
    let binding: BackendProfileBinding
    if let existing = BackendProfileBinding.current, existing.backendID == backendID {
      binding = existing
    } else {
      binding = BackendProfileBinding(
        backendID: backendID,
        expectedProfileID: snapshot.profile.id,
        expectedEpoch: snapshot.epoch
      )
    }

    do {
      return try await BackendProfileBinding.withBinding(binding) {
        let initialSession: SessionConfig
        do {
          initialSession = try await readSafetySession(using: backend, timeout: timeout)
        } catch {
          let redacted = SafetyRedactor.redactError(error, secrets: secrets)
          let assessment = PTSafeModeEvaluator.evaluate(
            session: nil,
            capabilities: capabilities,
            engine: engine,
            policyEnabled: policyEnabled,
            unavailableReason: .disconnected(message: redacted),
            checkedAt: now,
            lastErrorMessage: redacted
          )
          return PTSafeModeVerificationResult(
            assessment: assessment,
            session: nil,
            didEnforce: false
          )
        }

        let initialAssessment = PTSafeModeEvaluator.evaluate(
          session: initialSession,
          capabilities: capabilities,
          engine: engine,
          policyEnabled: policyEnabled,
          checkedAt: now
        )

        let shouldEnforce: Bool
        if policyEnabled && enforceIfUnsafe && capabilities.supportsFullPTSafeModeVerification {
          switch initialAssessment.state {
          case .unsafe:
            shouldEnforce = true
          case .unavailable(.missingDaemonFlags):
            shouldEnforce = true
          default:
            shouldEnforce = false
          }
        } else {
          shouldEnforce = false
        }

        guard shouldEnforce, !Task.isCancelled, await authorizeEnforcement() else {
          return PTSafeModeVerificationResult(
            assessment: initialAssessment,
            session: initialSession,
            didEnforce: false
          )
        }

        do {
          try await backend.enforcePTSafeMode(timeout: timeout)
        } catch {
          let redacted = SafetyRedactor.redactError(error, secrets: secrets)
          let fallback = PTSafeModeEvaluator.evaluate(
            session: initialSession,
            capabilities: capabilities,
            engine: engine,
            policyEnabled: policyEnabled,
            checkedAt: now,
            lastErrorMessage: redacted
          )
          return PTSafeModeVerificationResult(
            assessment: fallback,
            session: initialSession,
            didEnforce: true
          )
        }

        do {
          let verifiedSession = try await readSafetySession(using: backend, timeout: timeout)
          let verifiedAssessment = PTSafeModeEvaluator.evaluate(
            session: verifiedSession,
            capabilities: capabilities,
            engine: engine,
            policyEnabled: policyEnabled,
            checkedAt: now
          )
          return PTSafeModeVerificationResult(
            assessment: verifiedAssessment,
            session: verifiedSession,
            didEnforce: true
          )
        } catch {
          let redacted = SafetyRedactor.redactError(error, secrets: secrets)
          let unavailable = PTSafeModeEvaluator.evaluate(
            session: nil,
            capabilities: capabilities,
            engine: engine,
            policyEnabled: policyEnabled,
            unavailableReason: .disconnected(message: redacted),
            checkedAt: now,
            lastErrorMessage: redacted
          )
          return PTSafeModeVerificationResult(
            assessment: unavailable,
            session: nil,
            didEnforce: true
          )
        }
      }
    } catch {
      let redacted = SafetyRedactor.redactError(error, secrets: secrets)
      let unavailable = PTSafeModeEvaluator.evaluate(
        session: nil,
        capabilities: capabilities,
        engine: engine,
        policyEnabled: policyEnabled,
        unavailableReason: .disconnected(message: redacted),
        checkedAt: now,
        lastErrorMessage: redacted
      )
      return PTSafeModeVerificationResult(
        assessment: unavailable,
        session: nil,
        didEnforce: false
      )
    }
  }

  /// Returns whether a tracker stat provides a valid non-empty host.
  public static func hasTrackerHost(_ tracker: TrackerStat) -> Bool {
    if tracker.announce.isEmpty {
      return !TrackerHitAndRunOverride.normalizeHost(tracker.host).isEmpty
    }
    guard let url = URLComponents(string: tracker.announce), url.scheme != nil,
      let host = url.host, !host.isEmpty
    else { return false }
    return !TrackerHitAndRunOverride.normalizeHost(tracker.announce).isEmpty
  }

  /// Loads fresh daemon torrents with verified complete trackers without retaining stale errors.
  public static func loadFreshTorrentsWithTrackers(
    _ targets: [Torrent], using backend: any TorrentBackend, includePaused: Bool = false
  ) async throws -> [Torrent] {
    try await resolveVerifiedTrackers(
      targets,
      using: backend,
      includePaused: includePaused,
      mergeIntoTarget: false
    )
  }

  /// Loads full tracker lists for qBittorrent targets before checking linked protection.
  ///
  /// The summary can report only the working tracker. Preserve selection and order.
  public static func loadTargetsWithTrackers(
    _ targets: [Torrent], using backend: any TorrentBackend, includePaused: Bool = false
  ) async throws -> [Torrent] {
    try await resolveVerifiedTrackers(
      targets,
      using: backend,
      includePaused: includePaused,
      mergeIntoTarget: true
    )
  }

  private static func resolveVerifiedTrackers(
    _ targets: [Torrent],
    using backend: any TorrentBackend,
    includePaused: Bool,
    mergeIntoTarget: Bool
  ) async throws -> [Torrent] {
    let ids = targets.filter { includePaused || !$0.status.isPaused }.map(\.id)
    guard !ids.isEmpty else { return targets }
    let details: [Torrent]
    if let qb = backend as? QBittorrentBackend {
      details = try await qb.fetchInspectorTorrents(
        ids: ids,
        includeFiles: false,
        includeFileStats: false,
        includePeers: false,
        includePieces: false,
        forceRefresh: true,
        requireCompleteTrackers: true
      ).torrents
    } else {
      details = try await backend.getTorrents(ids: ids)
    }
    let byID = Dictionary(grouping: details, by: \.id)
    return try targets.map { target in
      if !includePaused && target.status.isPaused { return target }
      guard let matches = byID[target.id], matches.count == 1, let torrent = matches.first,
        torrent.telemetry.trackerStats,
        torrent.trackerStats.allSatisfy(hasTrackerHost)
      else {
        throw TransmissionRPCError.decodingError(
          L10n.string("Could not verify all trackers.")
        )
      }
      if mergeIntoTarget {
        // Keep the fresh list's progress, ratio and status. Fill unknown privacy
        // only when the inspector can confirm it, and propagate verified tracker telemetry.
        return target.mergingVerifiedTrackerDetails(from: torrent)
      }
      return torrent
    }
  }

  /// Fetches fresh daemon torrents for label verification without using cached qBittorrent tags.
  public static func fetchFreshTorrentsForLabels(
    ids: [TorrentID],
    using backend: any TorrentBackend
  ) async throws -> [Torrent] {
    guard !ids.isEmpty else { return [] }
    if let qb = backend as? QBittorrentBackend {
      return try await qb.fetchFreshTorrentsForLabels(ids: ids)
    }
    return try await backend.getTorrents(ids: ids)
  }

  /// Replaces labels using fresh daemon tag state for qBittorrent undo writes.
  public static func replaceVerifiedLabels(
    expectedLabelsByID: [TorrentID: [String]],
    newLabels: [String],
    using backend: any TorrentBackend
  ) async throws -> VerifiedLabelReplacementResult {
    let ids = expectedLabelsByID.keys.sorted()
    guard !ids.isEmpty else {
      return VerifiedLabelReplacementResult(appliedIDs: [], skippedByID: [:])
    }
    if let qb = backend as? QBittorrentBackend {
      return try await qb.replaceVerifiedLabels(
        expectedLabelsByID: expectedLabelsByID,
        newLabels: newLabels
      )
    }
    try await backend.setTorrentLabels(ids: ids, labels: newLabels)
    return VerifiedLabelReplacementResult(appliedIDs: ids, skippedByID: [:])
  }

  /// Result of a verified label replacement write against fresh daemon tags.
  public struct VerifiedLabelReplacementResult: Sendable {
    /// Torrent identifiers that were verified and updated.
    public let appliedIDs: [TorrentID]
    /// Torrent identifiers skipped before writing with failure categories.
    public let skippedByID: [TorrentID: BatchFailureCategory]
    /// Torrent identifiers whose write failed or only partially completed with failure categories.
    public let incompleteByID: [TorrentID: BatchFailureCategory]
    /// Whether the first write removed tags before a subsequent write failed.
    public let removedTagsBeforeFailure: Bool
    /// Tags removed before a subsequent write failed.
    public let removedTags: [String]
    /// Target tags that could not be added after tag removal.
    public let failedAddTags: [String]

    /// Creates a verified label replacement result.
    public init(
      appliedIDs: [TorrentID],
      skippedByID: [TorrentID: BatchFailureCategory],
      incompleteByID: [TorrentID: BatchFailureCategory] = [:],
      removedTagsBeforeFailure: Bool = false,
      removedTags: [String] = [],
      failedAddTags: [String] = []
    ) {
      self.appliedIDs = appliedIDs
      self.skippedByID = skippedByID
      self.incompleteByID = incompleteByID
      self.removedTagsBeforeFailure = removedTagsBeforeFailure
      self.removedTags = removedTags
      self.failedAddTags = failedAddTags
    }
  }

  /// Partitions `targets` into pausable, already-paused, and H&R-blocked torrents.
  public static func partitionForPause(
    targets: [Torrent],
    policy: HitAndRunPolicy,
    includeProtected: Bool = false,
    trackerProfiles: [TrackerProfile] = []
  ) -> HitAndRunPausePartition {
    var pausable: [Torrent] = []
    var alreadyPaused: [Torrent] = []
    var blockedProtected: [(torrent: Torrent, evaluation: HitAndRunEvaluation)] = []

    let allowProtected = policy.allowExternalPauseOfProtected && includeProtected
    for torrent in targets {
      if torrent.status.isPaused {
        alreadyPaused.append(torrent)
        continue
      }
      let evaluation = policy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
      if evaluation.isProtected && !allowProtected {
        blockedProtected.append((torrent, evaluation))
        continue
      }
      pausable.append(torrent)
    }

    return HitAndRunPausePartition(
      pausable: pausable,
      alreadyPaused: alreadyPaused,
      blockedProtected: blockedProtected
    )
  }
}
