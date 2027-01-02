import Foundation

/// Input configuration controlling multi-server import review and execution checks.
public struct MultiServerImportConfig: Sendable {
  /// Whether PT Safe Mode must be verified before starting an unpaused copy.
  public let ptSafeModeEnabled: Bool
  /// Whether to attempt enforcing PT Safe Mode on an unsafe server before unpaused add.
  public let enforcePTSafeModeIfUnsafe: Bool
  /// Configured tracker profiles used for site restriction and default destination checks.
  public let trackerProfiles: [TrackerProfile]
  /// True when persisted tracker profiles could not be read cleanly.
  public let trackerProfilesUnreadable: Bool
  /// Active Hit & Run policy used during tracker profile resolution.
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Default paused state requested for the primary target copy.
  public let defaultPaused: Bool
  /// Default explicit download directory inherited by targets without overrides, if any.
  public let defaultDownloadDir: String?
  /// Default explicit category inherited by category-capable targets without overrides, if any.
  public let defaultCategory: String?
  /// Default explicit labels inherited by targets without overrides.
  public let defaultLabels: [String]
  /// Optional timeout applied to PT Safe Mode verification requests.
  public let requestTimeout: TimeInterval

  /// Creates a multi-server import configuration.
  public init(
    ptSafeModeEnabled: Bool = true,
    enforcePTSafeModeIfUnsafe: Bool = true,
    trackerProfiles: [TrackerProfile] = [],
    trackerProfilesUnreadable: Bool = false,
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    defaultPaused: Bool = false,
    defaultDownloadDir: String? = nil,
    defaultCategory: String? = nil,
    defaultLabels: [String] = [],
    requestTimeout: TimeInterval = FleetMonitor.defaultRequestTimeout
  ) {
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.enforcePTSafeModeIfUnsafe = enforcePTSafeModeIfUnsafe
    self.trackerProfiles = trackerProfiles
    self.trackerProfilesUnreadable = trackerProfilesUnreadable
    self.hitAndRunPolicy = hitAndRunPolicy
    self.defaultPaused = defaultPaused
    self.defaultDownloadDir = defaultDownloadDir
    self.defaultCategory = defaultCategory
    self.defaultLabels = TorrentLabelUtility.normalizeList(defaultLabels)
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0
      ? requestTimeout
      : FleetMonitor.defaultRequestTimeout
  }
}

/// Live server handle returned immediately before submitting one target copy.
public struct MultiServerImportResolvedServer: Sendable {
  /// Current live server profile.
  public let profile: ServerProfile
  /// Effective connection profile targeting the active endpoint.
  public let connectionProfile: ServerProfile
  /// Current monotonic connection generation.
  public let connectionGeneration: UInt64
  /// Whether the server is currently eligible and reachable.
  public let isAvailable: Bool
  /// Whether the server is held for restore review or credential recovery.
  public let isHeld: Bool
  /// Redacted unavailable detail when `isAvailable` is `false`.
  public let unavailableReason: String?
  /// Live identity snapshot if already captured for re-verification.
  public let identitySnapshot: ServerIdentitySnapshot?
  /// Isolated backend actor bound strictly to this server profile.
  public let backend: (any TorrentBackend)?

  /// Creates a resolved server entry.
  public init(
    profile: ServerProfile,
    connectionProfile: ServerProfile? = nil,
    connectionGeneration: UInt64,
    isAvailable: Bool,
    isHeld: Bool = false,
    unavailableReason: String? = nil,
    identitySnapshot: ServerIdentitySnapshot? = nil,
    backend: (any TorrentBackend)?
  ) {
    self.profile = profile
    self.connectionProfile = connectionProfile ?? profile
    self.connectionGeneration = connectionGeneration
    self.isAvailable = isAvailable
    self.isHeld = isHeld
    self.unavailableReason = unavailableReason.map(SensitiveTextRedactor.redactSensitiveText)
    self.identitySnapshot = identitySnapshot
    self.backend = backend
  }
}

/// Runtime dependencies injected into `MultiServerImportCoordinator.execute`.
public struct MultiServerImportDependencies: Sendable {
  /// Re-resolves live profile state and isolated backend immediately before dispatching a target.
  public let resolveServer: @Sendable (UUID) async -> MultiServerImportResolvedServer?
  /// Write-ahead `#338` batch operation log store.
  public let logStore: any BatchOperationLogStoring
  /// Deterministic clock provider.
  public let nowProvider: @Sendable () -> Date
  /// Optional hook invoked immediately before each server's `addTorrent` RPC dispatch.
  public let beforeAddDispatch: (@Sendable (UUID) async -> Void)?
  /// Optional live reader returning the current PT Safe Mode policy setting.
  public let isPTSafeModeEnabled: (@Sendable () async -> Bool)?

  /// Creates execution dependencies.
  public init(
    resolveServer: @escaping @Sendable (UUID) async -> MultiServerImportResolvedServer?,
    logStore: any BatchOperationLogStoring,
    nowProvider: @escaping @Sendable () -> Date = { Date() },
    beforeAddDispatch: (@Sendable (UUID) async -> Void)? = nil,
    isPTSafeModeEnabled: (@Sendable () async -> Bool)? = nil
  ) {
    self.resolveServer = resolveServer
    self.logStore = logStore
    self.nowProvider = nowProvider
    self.beforeAddDispatch = beforeAddDispatch
    self.isPTSafeModeEnabled = isPTSafeModeEnabled
  }
}

/// Builds review plans and executes single-submission multi-server imports safely.
public enum MultiServerImportCoordinator: Sendable {
  /// Computes a canonical endpoint deduplication key using `ServerEndpointNormalizer`.
  ///
  /// Uses `canonicalComparisonKey` to compress non-loopback IPv6 literals, trim trailing
  /// qBittorrent slashes, and preserve meaningful percent-encoding distinctions while collapsing
  /// loopback aliases (`localhost`, `127.0.0.1`, `[::1]`) sharing scheme, port, engine, and path.
  public static func canonicalEndpointDeduplicationKey(
    for endpoint: ServerEndpoint,
    engine: EngineKind
  ) -> String {
    let rawHost = endpoint.host.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedHost =
      isLoopbackAliasHost(rawHost) ? "127.0.0.1" : rawHost
    let key = ServerEndpointNormalizer.canonicalComparisonKey(
      useHTTPS: endpoint.useHTTPS,
      host: normalizedHost,
      port: endpoint.port,
      rpcPath: endpoint.rpcPath,
      engine: engine,
      isPercentEncoded: endpoint.rpcPathIsPercentEncoded
    )
    return "\(engine.rawValue)|\(key)"
  }

  /// Computes all normalized endpoint keys belonging to `profile` (primary and alternatives).
  public static func allEndpointDeduplicationKeys(for profile: ServerProfile) -> Set<String> {
    var keys = Set<String>()
    keys.insert(
      canonicalEndpointDeduplicationKey(for: profile.primaryEndpoint, engine: profile.engine)
    )
    for endpoint in profile.orderedEndpoints {
      keys.insert(canonicalEndpointDeduplicationKey(for: endpoint, engine: profile.engine))
    }
    return keys
  }

  /// Probes target inventory for duplicate infohashes (including qBittorrent v2 hashes).
  public static func probeInventory(
    profile: ServerProfile,
    backend: any TorrentBackend,
    source: MultiServerImportSource,
    session: SessionConfig,
    cachedSelectedStats: SessionStats? = nil,
    cachedSelectedTorrents: [Torrent]? = nil,
    timeout: TimeInterval = FleetMonitor.defaultRequestTimeout
  ) async -> MultiServerImportInventoryProbeResult {
    let canonicalHashes = source.canonicalInfoHashes
    let hashesToCheck = Set(canonicalHashes)
    let hasV2Hash = canonicalHashes.contains { $0.count == 64 }
    let hasCache = cachedSelectedTorrents != nil && cachedSelectedStats != nil

    if let qbBackend = backend as? QBittorrentBackend,
      let primaryHash = canonicalHashes.first,
      hasV2Hash || !hasCache
    {
      let alternateHash = canonicalHashes.dropFirst().first
      do {
        let result = try await qbBackend.fetchImportInventory(
          matching: primaryHash,
          alternate: alternateHash,
          timeout: timeout
        )
        switch result {
        case .clear(let torrents):
          return MultiServerImportInventoryProbeResult(
            identitySnapshot: captureIdentity(
              engine: profile.engine,
              session: session,
              torrents: torrents
            )
          )
        case .matched(let torrents, let match, let matchedHash):
          return MultiServerImportInventoryProbeResult(
            existingTorrentNamesByHash: [matchedHash: match.name],
            identitySnapshot: captureIdentity(
              engine: profile.engine,
              session: session,
              torrents: torrents
            )
          )
        case .ambiguous(let reason):
          return MultiServerImportInventoryProbeResult(
            ambiguousInventoryError: reason
          )
        }
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MultiServerImportInventoryProbeResult(
          inventoryError: SensitiveTextRedactor.redactSensitiveText(detail)
        )
      }
    }

    if let cachedSelectedTorrents, let cachedSelectedStats {
      var existingByHash: [String: String] = [:]
      for torrent in cachedSelectedTorrents where torrent.id.isCanonicalInfoHash {
        let key = torrent.id.rawValue.lowercased()
        if hashesToCheck.contains(key) {
          existingByHash[key] = torrent.name
        }
      }
      return MultiServerImportInventoryProbeResult(
        existingTorrentNamesByHash: existingByHash,
        identitySnapshot: ServerIdentitySnapshot.capture(
          engine: profile.engine,
          session: session,
          stats: cachedSelectedStats,
          torrents: cachedSelectedTorrents
        )
      )
    }

    do {
      let summaries = try await backend.getFleetTorrentSummaries(timeout: timeout)
      var existingByHash: [String: String] = [:]
      for summary in summaries where summary.id.isCanonicalInfoHash {
        let key = summary.id.rawValue.lowercased()
        if hashesToCheck.contains(key) {
          existingByHash[key] = summary.name
        }
      }
      let stats = SessionStats(
        activeTorrentCount: summaries.filter(\.isActive).count,
        downloadSpeed: summaries.reduce(0) { $0 + $1.rateDownload },
        pausedTorrentCount: summaries.filter { $0.status == .stopped }.count,
        torrentCount: summaries.count,
        uploadSpeed: summaries.reduce(0) { $0 + $1.rateUpload }
      )
      return MultiServerImportInventoryProbeResult(
        existingTorrentNamesByHash: existingByHash,
        identitySnapshot: ServerIdentitySnapshot.capture(
          engine: profile.engine,
          session: session,
          stats: stats,
          summaries: summaries
        )
      )
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return MultiServerImportInventoryProbeResult(
        inventoryError: SensitiveTextRedactor.redactSensitiveText(detail)
      )
    }
  }

  private static func captureIdentity(
    engine: EngineKind,
    session: SessionConfig,
    torrents: [Torrent]
  ) -> ServerIdentitySnapshot {
    let stats = SessionStats(
      activeTorrentCount: torrents.filter(\.isActive).count,
      downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
      pausedTorrentCount: torrents.filter { $0.status == .stopped }.count,
      torrentCount: torrents.count,
      uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
    )
    return ServerIdentitySnapshot.capture(
      engine: engine,
      session: session,
      stats: stats,
      torrents: torrents
    )
  }

  /// Builds a complete review plan evaluating duplicates, shared paths, site rules, and safety.
  public static func buildReview(
    source: MultiServerImportSource,
    drafts: [MultiServerImportTargetDraft],
    probesByServerID: [UUID: MultiServerImportServerProbe],
    allServers: [ServerProfile],
    config: MultiServerImportConfig,
    now: Date = Date()
  ) -> MultiServerImportReviewPlan {
    // Deduplicate drafts by serverID preserving explicit selection order.
    var seenDraftIDs = Set<UUID>()
    let uniqueDrafts = drafts.filter { seenDraftIDs.insert($0.serverID).inserted }
    let includedDrafts = uniqueDrafts.filter(\.isIncluded)

    var globalWarnings: [MultiServerImportWarning] = []
    if case .magnet = source {
      globalWarnings.append(.magnetMetadataMissing)
    }
    if includedDrafts.count >= 2 {
      globalWarnings.append(.siteSimultaneousUseWarning(isPrivate: source.isPrivate == true))
    }
    if config.trackerProfilesUnreadable {
      globalWarnings.append(.unreadableTrackerProfiles)
    }

    let trackerResolution = resolveTrackerProfiles(
      source: source,
      allServers: allServers,
      config: config
    )
    var globalTrackerWarnings: [MultiServerImportWarning] = []
    var matchedTrackerProfile: TrackerProfile?
    var configuredTrackerServer: ServerProfile?
    switch trackerResolution {
    case .unmatched:
      break
    case .matched(let match):
      matchedTrackerProfile = match.profile
      if case .resolved(let server) = match.destination.serverStatus {
        configuredTrackerServer = server
      }
      if match.profile.hasRoutingHold {
        let warning = MultiServerImportWarning.trackerProfileOnHold(
          profileName: match.profile.displayName,
          reasons: match.profile.routingHoldReasons
        )
        globalTrackerWarnings.append(warning)
        globalWarnings.append(warning)
      }
    case .conflict(_, let matches):
      let warning = MultiServerImportWarning.conflictingTrackerProfiles(
        profileNames: matches.map(\.profile.displayName)
      )
      globalTrackerWarnings.append(warning)
      globalWarnings.append(warning)
    }

    // First pass: endpoint deduplication and identity-based duplicate daemon checks.
    var activeEndpointOwner: [String: (name: String, address: String)] = [:]
    var knownEndpointOwners: [(serverID: UUID, name: String, keys: Set<String>)] = []
    var populatedIdentities: [(name: String, snapshot: ServerIdentitySnapshot)] = []

    var duplicateEndpointInfoByID: [UUID: MultiServerImportWarning] = [:]
    var suspectedSameServerByID: [UUID: MultiServerImportWarning] = [:]
    var effectivePausedByID: [UUID: Bool] = [:]
    var isAdditionalCopyByID: [UUID: Bool] = [:]
    var acceptedCopyIndex = 0

    let includedIDSet = Set(includedDrafts.map(\.serverID))
    for draft in uniqueDrafts {
      guard includedIDSet.contains(draft.serverID),
        let probe = probesByServerID[draft.serverID]
      else {
        continue
      }
      let profile = probe.profile
      let activeEndpoint = profile.activeEndpoint
      let activeKey = canonicalEndpointDeduplicationKey(for: activeEndpoint, engine: profile.engine)
      let primaryKey = canonicalEndpointDeduplicationKey(
        for: profile.primaryEndpoint,
        engine: profile.engine
      )
      let allKeys = allEndpointDeduplicationKeys(for: profile)

      if let owner = activeEndpointOwner[activeKey] ?? activeEndpointOwner[primaryKey] {
        duplicateEndpointInfoByID[profile.id] = .duplicateEndpoint(
          collidingServerName: owner.name,
          matchedAddress: activeEndpoint.displayAddress,
          isAlternativeAlias: false
        )
        continue
      }

      if let aliasOwner = knownEndpointOwners.first(where: {
        !$0.keys.isDisjoint(with: allKeys)
      }) {
        duplicateEndpointInfoByID[profile.id] = .duplicateEndpoint(
          collidingServerName: aliasOwner.name,
          matchedAddress: activeEndpoint.displayAddress,
          isAlternativeAlias: true
        )
        continue
      }

      activeEndpointOwner[activeKey] = (profile.name, activeEndpoint.displayAddress)
      activeEndpointOwner[primaryKey] = (profile.name, profile.primaryEndpoint.displayAddress)
      knownEndpointOwners.append((profile.id, profile.name, allKeys))

      if let candidate = probe.identitySnapshot,
        let match = findSuspectedSameDaemon(candidate: candidate, among: populatedIdentities)
      {
        suspectedSameServerByID[profile.id] = .suspectedSameServer(
          collidingServerName: match.name,
          overlapCount: match.overlapCount
        )
      } else if let candidate = probe.identitySnapshot {
        populatedIdentities.append((profile.name, candidate))
      }

      let isAdditional = acceptedCopyIndex > 0
      isAdditionalCopyByID[profile.id] = isAdditional
      acceptedCopyIndex += 1

      if let override = draft.pausedOverride {
        effectivePausedByID[profile.id] = override
      } else if isAdditional {
        // Safety invariant: additional copies always default to paused.
        effectivePausedByID[profile.id] = true
      } else if let preference = matchedTrackerProfile?.pausedPreference, preference != .inherit {
        effectivePausedByID[profile.id] = (preference == .addPaused)
      } else {
        effectivePausedByID[profile.id] = config.defaultPaused
      }
    }

    // Second pass: resolve routing/paths per included non-duplicate target for shared-path checks.
    var routingDecisionByID: [UUID: ImportRoutingDecision] = [:]
    var pathInfos: [ComparableTargetPath] = []
    let sessionDirsByID = probesByServerID.compactMapValues(\.sessionDownloadDir)
    let heldServerIDs = Set(probesByServerID.values.filter(\.isHeld).map(\.profile.id))

    for draft in uniqueDrafts {
      guard let probe = probesByServerID[draft.serverID] else { continue }
      let profile = probe.profile
      let isAdditional = isAdditionalCopyByID[profile.id] ?? false
      let proposedPaused = effectivePausedByID[profile.id] ?? true
      let requestedDir =
        rawNonBlank(draft.downloadDirOverride) ?? rawNonBlank(config.defaultDownloadDir)
      let requestedCategory =
        profile.capabilities.supportsCategories
        ? draft.categoryOverride.resolvedCategory(defaultCategory: config.defaultCategory)
        : nil
      let requestedLabels = draft.labelsOverride ?? config.defaultLabels

      let decision = ImportRoutingResolver.resolve(
        ImportRoutingRequest(
          entryPoint: .interactiveSheet,
          trackerInputs: source.trackerInputs,
          explicitServerID: profile.id,
          explicitDownloadDir: requestedDir,
          explicitCategory: requestedCategory,
          explicitLabels: requestedLabels,
          explicitPaused: proposedPaused,
          defaultPaused: isAdditional ? true : config.defaultPaused,
          enableTrackerProfileRouting: !config.trackerProfilesUnreadable,
          fallbackServer: profile,
          servers: allServers,
          trackerProfiles: config.trackerProfiles,
          trackerProfilesUnreadable: config.trackerProfilesUnreadable,
          hitAndRunPolicy: config.hitAndRunPolicy,
          sessionDownloadDirsByServerID: sessionDirsByID,
          heldServerIDs: heldServerIDs
        )
      )
      routingDecisionByID[profile.id] = decision

      if draft.isIncluded, duplicateEndpointInfoByID[profile.id] == nil {
        let rawPath =
          decision.plan?.downloadDir
          ?? probe.sessionDownloadDir.flatMap { ImportRoutingResolver.validatePathSafety($0) }
        if let rawPath {
          let normalized = normalizeComparablePath(rawPath)
          let mapped = mappedLocalPaths(for: rawPath, mappings: profile.remotePathMappings)
          pathInfos.append(
            ComparableTargetPath(
              serverID: profile.id,
              serverName: profile.name,
              isLocal: profile.isLocal,
              resolvedPath: rawPath,
              normalizedRawPath: normalized,
              mappedLocalPaths: mapped,
              isUNC: isUNCPath(rawPath)
            )
          )
        }
      }
    }

    // Cross-target shared path detection.
    var sharedPathWarningsByID: [UUID: [MultiServerImportWarning]] = [:]
    for i in 0..<pathInfos.count {
      for j in (i + 1)..<pathInfos.count {
        let lhs = pathInfos[i]
        let rhs = pathInfos[j]
        guard let comparison = compareTargetPaths(lhs: lhs, rhs: rhs) else { continue }
        let lhsWarning: MultiServerImportWarning
        let rhsWarning: MultiServerImportWarning
        if comparison.isKnownShared {
          lhsWarning = .knownSharedPath(
            otherServerName: rhs.serverName,
            path: comparison.displayPath,
            isExactMatch: comparison.isExactMatch
          )
          rhsWarning = .knownSharedPath(
            otherServerName: lhs.serverName,
            path: comparison.displayPath,
            isExactMatch: comparison.isExactMatch
          )
        } else {
          lhsWarning = .uncertainSharedPath(
            otherServerName: rhs.serverName,
            path: comparison.displayPath
          )
          rhsWarning = .uncertainSharedPath(
            otherServerName: lhs.serverName,
            path: comparison.displayPath
          )
        }
        sharedPathWarningsByID[lhs.serverID, default: []].append(lhsWarning)
        sharedPathWarningsByID[rhs.serverID, default: []].append(rhsWarning)
      }
    }
    if !sharedPathWarningsByID.isEmpty {
      let hasKnown = sharedPathWarningsByID.values.flatMap { $0 }.contains {
        if case .knownSharedPath = $0 { return true }
        return false
      }
      if let sample = sharedPathWarningsByID.values.flatMap({ $0 }).first {
        if hasKnown,
          !globalWarnings.contains(where: {
            if case .knownSharedPath = $0 { return true }
            return false
          })
        {
          globalWarnings.append(sample)
        } else if !hasKnown,
          !globalWarnings.contains(where: {
            if case .uncertainSharedPath = $0 { return true }
            return false
          })
        {
          globalWarnings.append(sample)
        }
      }
    }

    // Third pass: assemble final per-server target reviews.
    let targets: [MultiServerImportTargetReview] = uniqueDrafts.compactMap { draft in
      guard let probe = probesByServerID[draft.serverID] else { return nil }
      let profile = probe.profile
      let activeEndpoint = profile.activeEndpoint
      let dedupKey = canonicalEndpointDeduplicationKey(for: activeEndpoint, engine: profile.engine)
      let isAdditional = isAdditionalCopyByID[profile.id] ?? false
      let proposedPaused = effectivePausedByID[profile.id] ?? (isAdditional || config.defaultPaused)
      let decision = routingDecisionByID[profile.id]
      let plan = decision?.plan

      let supportsCategories = profile.capabilities.supportsCategories
      let requestedCategory = draft.categoryOverride.resolvedCategory(
        defaultCategory: config.defaultCategory
      )
      let effectiveCategory = supportsCategories ? (plan?.category ?? requestedCategory) : nil
      let requestedLabels = TorrentLabelUtility.normalizeList(
        draft.labelsOverride ?? plan?.labels ?? decision?.hold?.labels ?? config.defaultLabels
      )
      let effectiveLabels = probe.supportsLabels ? requestedLabels : []

      let ptSafeStatus: MultiServerImportPTSafeStatus
      if probe.isPTSafe == true {
        ptSafeStatus = .verifiedSafe
      } else if probe.isPTSafe == false {
        ptSafeStatus = .unsafe(protocols: probe.unsafeProtocols)
      } else {
        ptSafeStatus = .unverified
      }

      let identityStatus: MultiServerImportIdentityStatus
      if let snapshot = probe.identitySnapshot {
        if let baseline = probe.baselineIdentity {
          switch ServerIdentityVerifier.compare(baseline: baseline, candidate: snapshot) {
          case .match(let overlapCount):
            identityStatus = .verified(overlapCount: overlapCount)
          case .uncertain(let reason):
            identityStatus = .uncertain(reason: reason)
          case .mismatch(let reason, _):
            identityStatus = .mismatch(reason: reason)
          }
        } else {
          identityStatus = .noBaseline
        }
      } else if probe.baselineIdentity != nil {
        identityStatus = .uncertain(
          reason: L10n.string("Could not capture daemon identity during preflight.")
        )
      } else {
        identityStatus = .noBaseline
      }

      var warnings: [MultiServerImportWarning] = []
      if !draft.isIncluded {
        return MultiServerImportTargetReview(
          serverID: profile.id,
          serverName: profile.name,
          engine: profile.engine,
          displayAddress: activeEndpoint.displayAddress,
          endpointDedupKey: dedupKey,
          connectionGeneration: probe.connectionGeneration,
          connectionToken: profile.fleetConnectionToken,
          binding: plan?.binding,
          isAdditionalCopy: isAdditional,
          targetPath: plan?.downloadDir ?? probe.sessionDownloadDir,
          targetPathSource: plan?.downloadDirSource ?? .sessionDefault,
          availableSpace: probe.availableSpace,
          supportsCategories: supportsCategories,
          effectiveCategory: effectiveCategory,
          availableCategories: probe.supportedCategories,
          categoriesLoaded: probe.categoriesLoaded,
          supportsLabels: probe.supportsLabels,
          effectiveLabels: effectiveLabels,
          fileSelectionSummary: source.localizedFileSelectionSummary,
          hasFileMetadata: source.hasFileMetadata,
          unwantedFileIndices: source.unwantedFileIndices,
          proposedPaused: proposedPaused,
          ptSafeStatus: ptSafeStatus,
          identityStatus: identityStatus,
          baselineIdentity: probe.baselineIdentity,
          reviewedIdentity: probe.identitySnapshot,
          warnings: [],
          disposition: .excludedByUser,
          requiresReviewAcknowledgement: false,
          reviewAcknowledged: false
        )
      }

      var duplicateHashMatch: String?
      for hash in source.canonicalInfoHashes {
        if let existingName = probe.existingTorrentNamesByHash[hash] {
          duplicateHashMatch = existingName
          break
        }
      }

      let duplicateEndpointWarning = duplicateEndpointInfoByID[profile.id]
      if let duplicateEndpointWarning {
        warnings.append(duplicateEndpointWarning)
      }
      if let suspected = suspectedSameServerByID[profile.id] {
        warnings.append(suspected)
      }
      if let duplicateHashMatch {
        warnings.append(.duplicateHash(existingName: duplicateHashMatch))
      }
      if let sharedWarnings = sharedPathWarningsByID[profile.id] {
        warnings.append(contentsOf: sharedWarnings)
      }
      if let requestedCategory, !supportsCategories {
        warnings.append(.categoryUnsupported(requestedCategory: requestedCategory))
      }
      if !requestedLabels.isEmpty && !probe.supportsLabels {
        warnings.append(.labelsUnsupported(requestedLabels: requestedLabels))
      }
      if let matchedTrackerProfile,
        let configuredTrackerServer,
        configuredTrackerServer.id != profile.id
      {
        warnings.append(
          .trackerProfileServerMismatch(
            profileName: matchedTrackerProfile.displayName,
            configuredServerName: configuredTrackerServer.name
          )
        )
      }
      for trackerWarning in globalTrackerWarnings {
        warnings.append(trackerWarning)
      }

      if probe.isHeld {
        warnings.append(.serverHeldForReview)
      } else if !probe.isAvailable {
        warnings.append(
          .serverUnavailable(detail: probe.unavailableReason ?? L10n.string("Unreachable"))
        )
      }

      if let hold = decision?.hold {
        switch hold.reason {
        case .unsafeDestination(let path):
          warnings.append(.unsafeDestination(path: path))
        case .unavailableServer:
          if !probe.isHeld && probe.isAvailable {
            warnings.append(.serverUnavailable(detail: hold.reason.localizedDescription))
          }
        case .conflictingProfiles(let names):
          let conflict = MultiServerImportWarning.conflictingTrackerProfiles(profileNames: names)
          if !warnings.contains(conflict) {
            warnings.append(conflict)
          }
        case .profileOnHold(let name, let reasons):
          let holdWarning = MultiServerImportWarning.trackerProfileOnHold(
            profileName: name,
            reasons: reasons
          )
          if !warnings.contains(holdWarning) {
            warnings.append(holdWarning)
          }
        case .unreadableTrackerProfiles, .unattendedOptInRequired, .unavailableDestination,
          .missingCategoryCapability, .serverRevisionChanged:
          break
        }
      }

      if probe.isAvailable && !probe.isHeld {
        if let ambiguousInventoryError = probe.ambiguousInventoryError {
          warnings.append(.ambiguousDuplicateHash(detail: ambiguousInventoryError))
        } else if let inventoryError = probe.inventoryError {
          warnings.append(.duplicateCheckUnverified(detail: inventoryError))
        }
        if case .mismatch(let reason) = identityStatus {
          warnings.append(.targetIdentityMismatch(reason: reason))
        } else if case .uncertain(let reason) = identityStatus {
          warnings.append(.targetIdentityUncertain(reason: reason))
        }

        if config.ptSafeModeEnabled && !proposedPaused {
          switch ptSafeStatus {
          case .verifiedSafe:
            break
          case .unsafe(let protocols):
            warnings.append(.ptSafeModeUnsafe(unsafeProtocols: protocols))
          case .unverified:
            warnings.append(.ptSafeModeUnverified)
          }
        }
      }

      let resolvedTargetPath = plan?.downloadDir ?? probe.sessionDownloadDir
      let effectiveAvailableSpace: MultiServerImportAvailableSpace
      switch probe.availableSpace {
      case .known(_, let spacePath):
        if let resolvedTargetPath,
          let normTarget = normalizeComparablePath(resolvedTargetPath),
          let normSpace = normalizeComparablePath(spacePath),
          normTarget == normSpace
        {
          effectiveAvailableSpace = probe.availableSpace
        } else {
          effectiveAvailableSpace = .unknown(reason: nil)
        }
      case .unknown:
        effectiveAvailableSpace = probe.availableSpace
      }

      if let required = source.requiredBytes,
        required > 0,
        case .known(let available, _) = effectiveAvailableSpace,
        available < required
      {
        warnings.append(.insufficientDiskSpace(required: required, available: available))
      }

      let reviewWarnings = Set(warnings.filter { $0.severity == .requiresReview })
      let requiresReview = !reviewWarnings.isEmpty
      let allReviewWarningsAcknowledged = reviewWarnings.isSubset(of: draft.acknowledgedWarnings)
      let blockingWarnings = warnings.filter { $0.severity == .blocking }

      let disposition: MultiServerImportTargetDisposition
      if duplicateEndpointWarning != nil {
        disposition = .skippedDuplicateEndpoint
      } else if duplicateHashMatch != nil {
        disposition = .skippedDuplicate
      } else if let firstBlock = blockingWarnings.first {
        disposition = .blocked(reason: firstBlock.localizedDescription)
      } else if requiresReview && !allReviewWarningsAcknowledged {
        disposition = .needsReview
      } else {
        disposition = .ready
      }

      return MultiServerImportTargetReview(
        serverID: profile.id,
        serverName: profile.name,
        engine: profile.engine,
        displayAddress: activeEndpoint.displayAddress,
        endpointDedupKey: dedupKey,
        connectionGeneration: probe.connectionGeneration,
        connectionToken: profile.fleetConnectionToken,
        binding: plan?.binding,
        isAdditionalCopy: isAdditional,
        targetPath: resolvedTargetPath,
        targetPathSource: plan?.downloadDirSource ?? .sessionDefault,
        availableSpace: effectiveAvailableSpace,
        supportsCategories: supportsCategories,
        effectiveCategory: effectiveCategory,
        availableCategories: probe.supportedCategories,
        categoriesLoaded: probe.categoriesLoaded,
        supportsLabels: probe.supportsLabels,
        effectiveLabels: effectiveLabels,
        fileSelectionSummary: source.localizedFileSelectionSummary,
        hasFileMetadata: source.hasFileMetadata,
        unwantedFileIndices: source.unwantedFileIndices,
        proposedPaused: proposedPaused,
        ptSafeStatus: ptSafeStatus,
        identityStatus: identityStatus,
        baselineIdentity: probe.baselineIdentity,
        reviewedIdentity: probe.identitySnapshot,
        warnings: warnings,
        disposition: disposition,
        requiresReviewAcknowledgement: requiresReview,
        reviewAcknowledged: requiresReview && allReviewWarningsAcknowledged
      )
    }

    return MultiServerImportReviewPlan(
      source: source,
      createdAt: now,
      targets: targets,
      globalWarnings: globalWarnings
    )
  }

  /// Executes all ready targets sequentially with strict single-submission guarantees.
  ///
  /// Never switches the active profile and never retries or resubmits failed targets.
  public static func execute(
    plan: MultiServerImportReviewPlan,
    config: MultiServerImportConfig,
    dependencies: MultiServerImportDependencies
  ) async -> MultiServerImportExecutionResult {
    let parentBatchID = UUID()
    let startedAt = dependencies.nowProvider()
    var outcomes: [MultiServerImportTargetOutcome] = []
    outcomes.reserveCapacity(plan.targets.count)

    var attemptedServerIDs = Set<UUID>()
    var attemptedEndpointKeys = Set<String>()
    var loggingFailed = false

    for target in plan.targets {
      switch target.disposition {
      case .excludedByUser:
        continue

      case .skippedDuplicate:
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .skipped,
            failureCategory: .duplicate,
            redactedMessage: L10n.string("Skipped: torrent already exists on this server."),
            wasDuplicate: true,
            submissionAttemptCount: 0
          )
        )
        continue

      case .skippedDuplicateEndpoint:
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .skipped,
            failureCategory: .noChange,
            redactedMessage: L10n.string(
              "Skipped: duplicate address for an already selected server."),
            submissionAttemptCount: 0
          )
        )
        continue

      case .needsReview:
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .skipped,
            failureCategory: .validation,
            redactedMessage: L10n.string(
              "Skipped: review acknowledgement required before submitting."),
            submissionAttemptCount: 0
          )
        )
        continue

      case .blocked(let reason):
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .skipped,
            failureCategory: .validation,
            redactedMessage: reason,
            submissionAttemptCount: 0
          )
        )
        continue

      case .ready:
        break
      }

      if loggingFailed {
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .failed,
            failureCategory: .loggingFailed,
            redactedMessage: L10n.string("Could not record outcome locally"),
            submissionAttemptCount: 0
          )
        )
        continue
      }

      if Task.isCancelled {
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .skipped,
            failureCategory: .cancelled,
            redactedMessage: L10n.string("Cancelled before submitting."),
            submissionAttemptCount: 0
          )
        )
        continue
      }

      // Single-submission enforcement by both profile ID and canonical endpoint key.
      guard attemptedServerIDs.insert(target.serverID).inserted,
        attemptedEndpointKeys.insert(target.endpointDedupKey).inserted
      else {
        outcomes.append(
          MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: target.serverName,
            displayAddress: target.displayAddress,
            recordID: nil,
            status: .skipped,
            failureCategory: .noChange,
            redactedMessage: L10n.string("Skipped: duplicate submission prevented."),
            submissionAttemptCount: 0
          )
        )
        continue
      }

      let outcome = await executeSingleTarget(
        target: target,
        source: plan.source,
        parentBatchID: parentBatchID,
        config: config,
        dependencies: dependencies
      )
      outcomes.append(outcome)
      if outcome.failureCategory == .loggingFailed {
        loggingFailed = true
      }
    }

    let finishedAt = dependencies.nowProvider()
    return MultiServerImportExecutionResult(
      parentBatchID: parentBatchID,
      startedAt: startedAt,
      finishedAt: finishedAt,
      targetOutcomes: outcomes
    )
  }

  // MARK: - Single Target Execution

  private static func executeSingleTarget(
    target: MultiServerImportTargetReview,
    source: MultiServerImportSource,
    parentBatchID: UUID,
    config: MultiServerImportConfig,
    dependencies: MultiServerImportDependencies
  ) async -> MultiServerImportTargetOutcome {
    guard let live = await dependencies.resolveServer(target.serverID) else {
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: target.serverName,
        displayAddress: target.displayAddress,
        recordID: nil,
        status: .failed,
        failureCategory: .profileChanged,
        redactedMessage: L10n.string("Server profile is no longer available."),
        submissionAttemptCount: 0
      )
    }

    let liveDedupKey = canonicalEndpointDeduplicationKey(
      for: live.profile.activeEndpoint,
      engine: live.profile.engine
    )
    guard !live.isHeld,
      live.isAvailable,
      let backend = live.backend
    else {
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: nil,
        status: .failed,
        failureCategory: live.isHeld ? .validation : .serverUnavailable,
        redactedMessage: live.unavailableReason
          ?? L10n.string("Server is unavailable or held for review."),
        submissionAttemptCount: 0
      )
    }

    guard live.connectionGeneration == target.connectionGeneration,
      live.profile.fleetConnectionToken == target.connectionToken,
      liveDedupKey == target.endpointDedupKey,
      target.binding?.matches(liveProfile: live.profile) ?? true
    else {
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: nil,
        status: .failed,
        failureCategory: .staleTarget,
        redactedMessage: L10n.string("Server configuration changed during review. Re-run checks."),
        submissionAttemptCount: 0
      )
    }

    let snapshot = await backend.profileSnapshot
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )

    // Independent live identity verification and qBittorrent duplicate check (fail closed).
    let expectedIdentities = expectedIdentities(for: target)
    let wasVerified = targetWasVerified(target)
    if wasVerified && expectedIdentities.isEmpty {
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: nil,
        status: .failed,
        failureCategory: .unverifiedTarget,
        redactedMessage: L10n.string("Could not capture daemon identity during preflight."),
        submissionAttemptCount: 0
      )
    }
    let needsIdentityVerification = !expectedIdentities.isEmpty
    var verifiedSession: SessionConfig?
    let canonicalHashes = source.canonicalInfoHashes
    if let qbBackend = backend as? QBittorrentBackend,
      let primaryHash = canonicalHashes.first
    {
      let alternateHash = canonicalHashes.dropFirst().first
      let needsIdentityFetch = needsIdentityVerification && live.identitySnapshot == nil
      let inventoryResult: QBittorrentBackend.ImportInventoryResult
      do {
        if needsIdentityFetch {
          verifiedSession = try await BackendProfileBinding.withBinding(binding) {
            try await backend.getSession()
          }
        }
        inventoryResult = try await BackendProfileBinding.withBinding(binding) {
          try await qbBackend.fetchImportInventory(
            matching: primaryHash,
            alternate: alternateHash,
            timeout: config.requestTimeout
          )
        }
      } catch {
        let category = BatchFailureCategory.classify(error: error)
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: nil,
          status: .failed,
          failureCategory: needsIdentityFetch && category == .unknown
            ? .unverifiedTarget : category,
          redactedMessage: SensitiveTextRedactor.redactSensitiveText(detail),
          submissionAttemptCount: 0
        )
      }

      let inventoryTorrents: [Torrent]
      let duplicateMatch: Torrent?
      switch inventoryResult {
      case .ambiguous(let reason):
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: nil,
          status: .failed,
          failureCategory: .validation,
          redactedMessage: SensitiveTextRedactor.redactSensitiveText(reason),
          submissionAttemptCount: 0
        )
      case .clear(let torrents):
        inventoryTorrents = torrents
        duplicateMatch = nil
      case .matched(let torrents, let match, _):
        inventoryTorrents = torrents
        duplicateMatch = match
      }

      if needsIdentityVerification {
        let liveIdentity: ServerIdentitySnapshot
        if let provided = live.identitySnapshot {
          liveIdentity = provided
        } else if let session = verifiedSession {
          liveIdentity = captureIdentity(
            engine: live.profile.engine,
            session: session,
            torrents: inventoryTorrents
          )
        } else {
          return MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: live.profile.name,
            displayAddress: live.profile.activeDisplayAddress,
            recordID: nil,
            status: .failed,
            failureCategory: .unverifiedTarget,
            redactedMessage: L10n.string("Could not capture daemon identity during preflight."),
            submissionAttemptCount: 0
          )
        }
        if let failure = verifyLiveIdentity(
          target: target,
          expectedIdentities: expectedIdentities,
          liveIdentity: liveIdentity
        ) {
          return MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: live.profile.name,
            displayAddress: live.profile.activeDisplayAddress,
            recordID: nil,
            status: .failed,
            failureCategory: failure.category,
            redactedMessage: failure.message,
            submissionAttemptCount: 0
          )
        }
      }

      if let duplicateMatch {
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: nil,
          status: .skipped,
          failureCategory: .duplicate,
          redactedMessage: L10n.format(
            "Already on %@: %@",
            live.profile.name,
            SensitiveTextRedactor.redactSensitiveText(duplicateMatch.name)
          ),
          resolvedTorrentID: duplicateMatch.id,
          wasDuplicate: true,
          submissionAttemptCount: 0
        )
      }
    } else if needsIdentityVerification {
      do {
        let liveIdentity: ServerIdentitySnapshot
        if let provided = live.identitySnapshot {
          liveIdentity = provided
        } else {
          let session = try await BackendProfileBinding.withBinding(binding) {
            try await backend.getSession()
          }
          verifiedSession = session
          let summaries = try await BackendProfileBinding.withBinding(binding) {
            try await backend.getFleetTorrentSummaries(timeout: config.requestTimeout)
          }
          let stats = SessionStats(
            activeTorrentCount: summaries.filter(\.isActive).count,
            downloadSpeed: summaries.reduce(0) { $0 + $1.rateDownload },
            pausedTorrentCount: summaries.filter { $0.status == .stopped }.count,
            torrentCount: summaries.count,
            uploadSpeed: summaries.reduce(0) { $0 + $1.rateUpload }
          )
          liveIdentity = ServerIdentitySnapshot.capture(
            engine: live.profile.engine,
            session: session,
            stats: stats,
            summaries: summaries
          )
        }
        if let failure = verifyLiveIdentity(
          target: target,
          expectedIdentities: expectedIdentities,
          liveIdentity: liveIdentity
        ) {
          return MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: live.profile.name,
            displayAddress: live.profile.activeDisplayAddress,
            recordID: nil,
            status: .failed,
            failureCategory: failure.category,
            redactedMessage: failure.message,
            submissionAttemptCount: 0
          )
        }
      } catch {
        let category = BatchFailureCategory.classify(error: error)
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: nil,
          status: .failed,
          failureCategory: category == .unknown ? .unverifiedTarget : category,
          redactedMessage: L10n.format(
            "Target identity unverified: %@",
            SensitiveTextRedactor.redactSensitiveText(detail)
          ),
          submissionAttemptCount: 0
        )
      }
    }

    // Independent PT Safe Mode verification before dispatching any unpaused add.
    let isPTSafeModeRequired: @Sendable () async -> Bool = {
      guard !target.proposedPaused else { return false }
      if let provider = dependencies.isPTSafeModeEnabled {
        return await provider()
      }
      return config.ptSafeModeEnabled
    }
    let ptSafeRequired = await isPTSafeModeRequired()
    if ptSafeRequired {
      do {
        let session = try await BackendProfileBinding.withBinding(binding) {
          if config.enforcePTSafeModeIfUnsafe {
            return try await DaemonSafetyOperations.verifyOrEnforcePTSafeMode(using: backend)
          }
          return try await backend.getSession()
        }
        guard session.isPTSafe else {
          return MultiServerImportTargetOutcome(
            serverID: target.serverID,
            serverName: live.profile.name,
            displayAddress: live.profile.activeDisplayAddress,
            recordID: nil,
            status: .failed,
            failureCategory: .ptSafeBlocked,
            redactedMessage: ptSafeBlockedMessage(unsafeProtocols: session.unsafeProtocols),
            submissionAttemptCount: 0
          )
        }
        verifiedSession = session
      } catch {
        let category = BatchFailureCategory.classify(error: error)
        let status: BatchOutcomeStatus = category.isUncertainAfterDispatch ? .unknown : .failed
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: nil,
          status: status,
          failureCategory: category,
          redactedMessage: detail,
          submissionAttemptCount: 0
        )
      }
    } else if live.profile.engine == .transmission
      && !target.effectiveLabels.isEmpty
      && verifiedSession == nil
    {
      do {
        verifiedSession = try await BackendProfileBinding.withBinding(binding) {
          try await backend.getSession()
        }
      } catch {
        let category = BatchFailureCategory.classify(error: error)
        let status: BatchOutcomeStatus = category.isUncertainAfterDispatch ? .unknown : .failed
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: nil,
          status: status,
          failureCategory: category,
          redactedMessage: detail,
          submissionAttemptCount: 0
        )
      }
    }

    // Write-ahead #338 intent record *before* sending addTorrent; fail closed on write error.
    let intentTorrentID =
      source.canonicalInfoHashes.first.map(TorrentID.init)
      ?? BatchOperationSanitizer.makePendingImportTorrentID()
    let importDigest = BatchOperationDigest.forImport(
      sourceKind: source.digestSourceKind,
      destinationPath: target.targetPath
    )
    let now = dependencies.nowProvider()
    let intentItem = BatchOperationItem(
      torrentID: intentTorrentID,
      status: .requested,
      evidenceDigest: importDigest,
      updatedAt: now
    )
    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: live.profile.id,
      serverEngine: live.profile.engine,
      serverConnectionToken: live.connectionProfile.fleetConnectionToken,
      kind: .importTorrent,
      items: [intentItem],
      parentBatchID: parentBatchID
    )
    do {
      try dependencies.logStore.recordIntent(record, now: now)
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: nil,
        status: .failed,
        failureCategory: .loggingFailed,
        redactedMessage: detail,
        submissionAttemptCount: 0
      )
    }

    let supportsLabels =
      live.profile.engine != .transmission
      || (verifiedSession?.supportsLabels ?? target.supportsLabels)
    let supportsLabelsOnAdd = verifiedSession?.supportsLabelsOnAdd ?? true
    let normalizedLabels = supportsLabels ? target.effectiveLabels : []
    let addLabels = supportsLabelsOnAdd ? normalizedLabels : []
    let pendingLabels = supportsLabelsOnAdd ? [] : normalizedLabels
    let addCategory = target.supportsCategories ? target.effectiveCategory : nil
    let verifiedPTSafe = verifiedSession?.isPTSafe == true
    let unsafeProtocols = verifiedSession?.unsafeProtocols ?? []
    let ptSafeLatch = PTSafeCheckLatch()
    let submissionGuard: TorrentAddCheck = {
      if ptSafeLatch.isRejected { return false }
      guard !Task.isCancelled else { return false }
      guard let currentLive = await dependencies.resolveServer(target.serverID),
        !currentLive.isHeld,
        currentLive.isAvailable,
        currentLive.connectionGeneration == target.connectionGeneration,
        currentLive.profile.fleetConnectionToken == target.connectionToken
      else {
        return false
      }
      let currentDedupKey = canonicalEndpointDeduplicationKey(
        for: currentLive.profile.activeEndpoint,
        engine: currentLive.profile.engine
      )
      guard currentDedupKey == target.endpointDedupKey,
        target.binding?.matches(liveProfile: currentLive.profile) ?? true
      else {
        return false
      }
      if !verifiedPTSafe, await isPTSafeModeRequired() {
        ptSafeLatch.markRejected()
        return false
      }
      return true
    }

    if let beforeAddDispatch = dependencies.beforeAddDispatch {
      await beforeAddDispatch(target.serverID)
    }

    guard await submissionGuard() else {
      let blockedByPTSafe = ptSafeLatch.isRejected
      let status: BatchOutcomeStatus = blockedByPTSafe ? .failed : .skipped
      let category: BatchFailureCategory =
        blockedByPTSafe
        ? .ptSafeBlocked
        : (Task.isCancelled ? .cancelled : .staleTarget)
      let detail =
        blockedByPTSafe
        ? ptSafeBlockedMessage(unsafeProtocols: unsafeProtocols)
        : (Task.isCancelled
          ? L10n.string("Cancelled before submitting.")
          : L10n.string("Server configuration changed during review. Re-run checks."))
      let logged = updateLogItem(
        store: dependencies.logStore,
        recordID: record.id,
        itemID: intentItem.id,
        status: status,
        failureCategory: category,
        resolvedTorrentID: nil,
        now: dependencies.nowProvider()
      )
      if !logged {
        // Best-effort secondary write so transient failures do not strand unsent rows in requested.
        _ = updateLogItem(
          store: dependencies.logStore,
          recordID: record.id,
          itemID: intentItem.id,
          status: .failed,
          failureCategory: .loggingFailed,
          resolvedTorrentID: nil,
          now: dependencies.nowProvider()
        )
      }
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: record.id,
        status: logged ? status : .failed,
        failureCategory: logged ? category : .loggingFailed,
        redactedMessage: detail,
        submissionAttemptCount: 0
      )
    }

    let addResult: AddTorrentResult
    do {
      addResult = try await BackendProfileBinding.withBinding(binding) {
        try await BackendProfileBinding.withSubmissionCheck(submissionGuard) {
          switch source {
          case .torrentFile(let metadata, _):
            return try await backend.addTorrent(
              metainfoBase64: metadata.metainfoBase64,
              downloadDir: target.targetPath,
              paused: target.proposedPaused,
              labels: addLabels,
              category: addCategory,
              autoManaged: nil,
              filesUnwanted: target.unwantedFileIndices,
              canSubmit: submissionGuard
            )
          case .magnet(let uri, _, _, _, _):
            return try await backend.addTorrent(
              filenameOrMagnet: uri,
              downloadDir: target.targetPath,
              paused: target.proposedPaused,
              labels: addLabels,
              category: addCategory,
              autoManaged: nil,
              canSubmit: submissionGuard
            )
          }
        }
      }
    } catch let postAddError as PostAddOperationBlockedError {
      let category: BatchFailureCategory =
        ptSafeLatch.isRejected ? .ptSafeBlocked : .profileChanged
      let detail: String
      if postAddError.fileSelectionApplied {
        detail =
          ptSafeLatch.isRejected
          ? L10n.string("Transfer added paused. Verify PT Safe Mode before starting it.")
          : (postAddError.errorDescription ?? postAddError.localizedDescription)
      } else {
        detail =
          ptSafeLatch.isRejected
          ? L10n.format(
            "Added \"%@\" stopped, but could not apply file selection: %@. "
              + "Review the torrent's files before starting it.",
            postAddError.name,
            ptSafeBlockedMessage(unsafeProtocols: unsafeProtocols)
          )
          : (postAddError.errorDescription ?? postAddError.localizedDescription)
      }
      let logged = updateLogItem(
        store: dependencies.logStore,
        recordID: record.id,
        itemID: intentItem.id,
        status: .unknown,
        failureCategory: category,
        resolvedTorrentID: postAddError.torrentID,
        now: dependencies.nowProvider()
      )
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: record.id,
        status: .unknown,
        failureCategory: logged ? category : .loggingFailed,
        redactedMessage: detail,
        resolvedTorrentID: postAddError.torrentID,
        submissionAttemptCount: 1
      )
    } catch {
      if ptSafeLatch.isRejected,
        error is CancellationError || (error as? TransmissionRPCError) == .profileChanged
      {
        let logged = updateLogItem(
          store: dependencies.logStore,
          recordID: record.id,
          itemID: intentItem.id,
          status: .failed,
          failureCategory: .ptSafeBlocked,
          resolvedTorrentID: nil,
          now: dependencies.nowProvider()
        )
        if !logged {
          _ = updateLogItem(
            store: dependencies.logStore,
            recordID: record.id,
            itemID: intentItem.id,
            status: .failed,
            failureCategory: .loggingFailed,
            resolvedTorrentID: nil,
            now: dependencies.nowProvider()
          )
        }
        return MultiServerImportTargetOutcome(
          serverID: target.serverID,
          serverName: live.profile.name,
          displayAddress: live.profile.activeDisplayAddress,
          recordID: record.id,
          status: .failed,
          failureCategory: logged ? .ptSafeBlocked : .loggingFailed,
          redactedMessage: ptSafeBlockedMessage(unsafeProtocols: unsafeProtocols),
          submissionAttemptCount: 0
        )
      }
      let category = BatchFailureCategory.classify(error: error)
      let status: BatchOutcomeStatus = category.isUncertainAfterDispatch ? .unknown : .failed
      let logged = updateLogItem(
        store: dependencies.logStore,
        recordID: record.id,
        itemID: intentItem.id,
        status: status,
        failureCategory: category,
        resolvedTorrentID: nil,
        now: dependencies.nowProvider()
      )
      let finalStatus: BatchOutcomeStatus = logged ? status : .unknown
      let finalCategory: BatchFailureCategory = logged ? category : .loggingFailed
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: record.id,
        status: finalStatus,
        failureCategory: finalCategory,
        redactedMessage: detail,
        submissionAttemptCount: 1
      )
    }

    let finalStatus: BatchOutcomeStatus = addResult.isDuplicate ? .skipped : .confirmed
    let finalFailureCategory: BatchFailureCategory? = addResult.isDuplicate ? .duplicate : nil
    let loggedOutcome = updateLogItem(
      store: dependencies.logStore,
      recordID: record.id,
      itemID: intentItem.id,
      status: finalStatus,
      failureCategory: finalFailureCategory,
      resolvedTorrentID: addResult.id,
      now: dependencies.nowProvider()
    )

    if !loggedOutcome {
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: record.id,
        status: .unknown,
        failureCategory: .loggingFailed,
        redactedMessage: L10n.string(
          "Operation submitted, but failed to persist outcome (marked unknown)."
        ),
        resolvedTorrentID: addResult.id,
        wasDuplicate: addResult.isDuplicate,
        submissionAttemptCount: 1
      )
    }

    if addResult.isDuplicate {
      return MultiServerImportTargetOutcome(
        serverID: target.serverID,
        serverName: live.profile.name,
        displayAddress: live.profile.activeDisplayAddress,
        recordID: record.id,
        status: .skipped,
        failureCategory: .duplicate,
        redactedMessage: L10n.format(
          "Already on %@: %@",
          live.profile.name,
          addResult.name
        ),
        resolvedTorrentID: addResult.id,
        wasDuplicate: true,
        submissionAttemptCount: 1
      )
    }

    var message =
      target.proposedPaused
      ? L10n.format("Added paused to %@", live.profile.name)
      : L10n.format("Added to %@", live.profile.name)

    if !pendingLabels.isEmpty {
      do {
        try await BackendProfileBinding.withBinding(binding) {
          try await backend.setTorrentLabels(ids: [addResult.id], labels: pendingLabels)
        }
      } catch {
        let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        message = L10n.format(
          "Added to %@, but failed to assign labels: %@",
          live.profile.name,
          SensitiveTextRedactor.redactSensitiveText(rawDetail)
        )
      }
    } else if !supportsLabels && !target.effectiveLabels.isEmpty {
      let redactedLabels = target.effectiveLabels
        .map(SensitiveTextRedactor.redactSensitiveText)
        .joined(separator: ", ")
      if let rpcVersion = verifiedSession?.rpcVersion, rpcVersion > 0 {
        message = L10n.format(
          "Added %@ to %@, but labels were skipped (RPC v%lld; requires RPC v16+): %@",
          source.redactedDisplayName,
          live.profile.name,
          rpcVersion,
          redactedLabels
        )
      } else {
        message = L10n.format(
          "Added %@ to %@, but labels were skipped (requires RPC v16+): %@",
          source.redactedDisplayName,
          live.profile.name,
          redactedLabels
        )
      }
    }

    return MultiServerImportTargetOutcome(
      serverID: target.serverID,
      serverName: live.profile.name,
      displayAddress: live.profile.activeDisplayAddress,
      recordID: record.id,
      status: .confirmed,
      failureCategory: nil,
      redactedMessage: message,
      resolvedTorrentID: addResult.id,
      wasDuplicate: false,
      submissionAttemptCount: 1
    )
  }

  private static func expectedIdentities(
    for target: MultiServerImportTargetReview
  ) -> [ServerIdentitySnapshot] {
    var result: [ServerIdentitySnapshot] = []
    if let baseline = target.baselineIdentity {
      result.append(baseline)
    }
    if let reviewed = target.reviewedIdentity, reviewed != target.baselineIdentity {
      result.append(reviewed)
    }
    return result
  }

  private static func targetWasVerified(_ target: MultiServerImportTargetReview) -> Bool {
    if case .verified = target.identityStatus {
      return true
    }
    return false
  }

  private static func verifyLiveIdentity(
    target: MultiServerImportTargetReview,
    expectedIdentities: [ServerIdentitySnapshot],
    liveIdentity: ServerIdentitySnapshot
  ) -> (category: BatchFailureCategory, message: String)? {
    let wasVerified = targetWasVerified(target)
    if expectedIdentities.isEmpty {
      if wasVerified {
        return (
          .unverifiedTarget,
          L10n.string("Could not capture daemon identity during preflight.")
        )
      }
      return nil
    }
    for expected in expectedIdentities {
      switch ServerIdentityVerifier.compare(baseline: expected, candidate: liveIdentity) {
      case .match:
        continue
      case .mismatch(let reason, _):
        return (.staleTarget, L10n.format("Target identity mismatch: %@", reason))
      case .uncertain(let reason):
        if wasVerified {
          return (.unverifiedTarget, L10n.format("Target identity unverified: %@", reason))
        }
        // Reject any new uncertainty between review and execution (including sparse overlap on
        // nonempty targets and drift from empty targets), while preserving unchanged empty servers
        // and explicitly acknowledged baseline uncertainties when a distinct reviewed snapshot was
        // captured and still holds.
        let matchesReviewedUncertainty: Bool
        if let reviewed = target.reviewedIdentity,
          target.reviewAcknowledged,
          expected == target.baselineIdentity,
          expected != reviewed,
          case .uncertain(let reviewedReason) = target.identityStatus,
          reviewedReason == reason
        {
          matchesReviewedUncertainty = true
        } else {
          matchesReviewedUncertainty = false
        }
        let isUnchangedEmpty =
          expected.torrentCount == 0
          && liveIdentity.torrentCount == 0
          && expected.downloadDir == liveIdentity.downloadDir
          && expected.daemonVersion == liveIdentity.daemonVersion
        if !matchesReviewedUncertainty && !isUnchangedEmpty {
          return (.staleTarget, L10n.format("Target identity unverified: %@", reason))
        }
      }
    }
    return nil
  }

  private static func ptSafeBlockedMessage(unsafeProtocols: [String]) -> String {
    unsafeProtocols.isEmpty
      ? L10n.string("PT Safe Mode could not be verified.")
      : L10n.format(
        "PT Safe Mode could not disable %@",
        unsafeProtocols.joined(separator: ", ")
      )
  }

  private final class PTSafeCheckLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var didReject = false

    func markRejected() {
      lock.lock()
      didReject = true
      lock.unlock()
    }

    var isRejected: Bool {
      lock.lock()
      defer { lock.unlock() }
      return didReject
    }
  }

  @discardableResult
  private static func updateLogItem(
    store: any BatchOperationLogStoring,
    recordID: UUID,
    itemID: UUID,
    status: BatchOutcomeStatus,
    failureCategory: BatchFailureCategory?,
    resolvedTorrentID: TorrentID?,
    now: Date
  ) -> Bool {
    do {
      try store.updateItemStatuses(
        recordID: recordID,
        updates: [
          itemID: BatchOperationItemUpdate(
            status: status,
            failureCategory: failureCategory,
            resolvedTorrentID: resolvedTorrentID
          )
        ],
        now: now
      )
      return true
    } catch {
      return false
    }
  }

  // MARK: - Helpers

  private static func resolveTrackerProfiles(
    source: MultiServerImportSource,
    allServers: [ServerProfile],
    config: MultiServerImportConfig
  ) -> TrackerResolutionResult {
    guard !config.trackerProfilesUnreadable, !source.trackerInputs.isEmpty else {
      return .unmatched(normalizedHosts: [])
    }
    return TrackerProfileResolver.resolve(
      normalizedHosts: source.trackerInputs,
      profiles: config.trackerProfiles,
      servers: allServers,
      hitAndRunPolicy: config.hitAndRunPolicy,
      sessionDownloadDirsByServerID: [:]
    )
  }

  private static func isLoopbackAliasHost(_ rawHost: String) -> Bool {
    var normalized = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
    if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count > 2 {
      normalized = String(normalized.dropFirst().dropLast())
    }
    let lowered = normalized.lowercased()
    var canonical = lowered
    while canonical.hasSuffix(".") && canonical.count > 1 {
      canonical.removeLast()
    }
    if canonical == "localhost" || canonical == "127.0.0.1" {
      return true
    }
    if let ipv6 = ServerEndpointNormalizer.parseIPv6Address(normalized) {
      return ServerEndpointNormalizer.isLoopbackIPv6(ipv6)
    }
    return false
  }

  private static func findSuspectedSameDaemon(
    candidate: ServerIdentitySnapshot,
    among existing: [(name: String, snapshot: ServerIdentitySnapshot)]
  ) -> (name: String, overlapCount: Int)? {
    guard candidate.torrentCount > 0, !candidate.sampleInfoHashes.isEmpty else {
      return nil
    }
    for entry in existing {
      let other = entry.snapshot
      guard other.engine == candidate.engine,
        other.torrentCount == candidate.torrentCount,
        !other.sampleInfoHashes.isEmpty,
        !other.downloadDir.isEmpty,
        other.downloadDir == candidate.downloadDir,
        other.sampleInfoHashes == candidate.sampleInfoHashes
      else {
        continue
      }
      return (entry.name, candidate.sampleInfoHashes.count)
    }
    return nil
  }

  private struct PathComparison {
    let isKnownShared: Bool
    let isExactMatch: Bool
    let displayPath: String
  }

  private static func compareTargetPaths(
    lhs: ComparableTargetPath,
    rhs: ComparableTargetPath
  ) -> PathComparison? {
    // 1. Compare resolved local mount paths (mapped remote paths and local profiles).
    var lhsLocalCandidates = lhs.mappedLocalPaths
    if lhs.isLocal, let raw = lhs.normalizedRawPath {
      lhsLocalCandidates.append(raw)
    }
    var rhsLocalCandidates = rhs.mappedLocalPaths
    if rhs.isLocal, let raw = rhs.normalizedRawPath {
      rhsLocalCandidates.append(raw)
    }
    for lhsPath in lhsLocalCandidates {
      for rhsPath in rhsLocalCandidates {
        let result = pathsOverlap(lhsPath, rhsPath)
        if result.overlaps {
          return PathComparison(
            isKnownShared: true,
            isExactMatch: result.exact,
            displayPath: lhsPath
          )
        }
      }
    }

    // 2. Compare normalized raw paths across targets.
    guard let lhsRaw = lhs.normalizedRawPath, let rhsRaw = rhs.normalizedRawPath else {
      return nil
    }
    let rawResult = pathsOverlap(lhsRaw, rhsRaw)
    guard rawResult.overlaps else { return nil }

    // Same UNC share (e.g. //nas/media/...) is a known shared destination.
    if lhs.isUNC && rhs.isUNC {
      return PathComparison(
        isKnownShared: true,
        isExactMatch: rawResult.exact,
        displayPath: lhs.resolvedPath
      )
    }

    // Non-local targets sharing a raw path without distinguishing mount mappings are uncertain.
    if lhs.mappedLocalPaths.isEmpty || rhs.mappedLocalPaths.isEmpty {
      return PathComparison(
        isKnownShared: false,
        isExactMatch: rawResult.exact,
        displayPath: lhs.resolvedPath
      )
    }

    return nil
  }

  private static func mappedLocalPaths(
    for remotePath: String,
    mappings: [RemotePathMapping]
  ) -> [String] {
    guard
      let normalizedRemote = LocalFilePathResolver.normalizePOSIXPath(
        remotePath,
        expandTilde: false
      )
    else {
      return []
    }
    var results: [String] = []
    for mapping in mappings where mapping.isValid {
      guard
        let remotePrefix = LocalFilePathResolver.normalizePOSIXPath(
          mapping.remotePrefix,
          expandTilde: false
        ),
        let localPrefix = LocalFilePathResolver.normalizePOSIXPath(
          mapping.localMountPrefix,
          expandTilde: true
        )
      else {
        continue
      }
      if normalizedRemote == remotePrefix {
        results.append(localPrefix)
      } else if remotePrefix == "/" {
        let joined =
          localPrefix == "/" ? normalizedRemote : localPrefix + normalizedRemote
        results.append(joined)
      } else if normalizedRemote.hasPrefix(remotePrefix + "/") {
        let suffix = String(normalizedRemote.dropFirst(remotePrefix.count))
        let joined = localPrefix == "/" ? suffix : localPrefix + suffix
        results.append(joined)
      }
    }
    return results
  }

  private static func isUNCPath(_ path: String) -> Bool {
    path.hasPrefix("\\\\") || (path.hasPrefix("//") && !path.hasPrefix("///"))
  }

  private static func normalizeComparablePath(_ raw: String) -> String? {
    guard let safe = ImportRoutingResolver.validatePathSafety(raw) else {
      return nil
    }
    var normalized = safe.replacingOccurrences(of: "\\", with: "/")
    let isUNC = normalized.hasPrefix("//")
    while normalized.count > (isUNC ? 2 : 1) && normalized.hasSuffix("/") {
      normalized.removeLast()
    }
    return isUNC ? normalized.lowercased() : normalized
  }

  private static func pathsOverlap(_ lhs: String, _ rhs: String) -> (overlaps: Bool, exact: Bool) {
    if lhs == rhs {
      return (true, true)
    }
    if lhs == "/" || rhs == "/" {
      return (false, false)
    }
    if lhs.hasPrefix(rhs + "/") || rhs.hasPrefix(lhs + "/") {
      return (true, false)
    }
    return (false, false)
  }

  private static func rawNonBlank(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

extension MultiServerImportCoordinator {
  fileprivate struct ComparableTargetPath {
    let serverID: UUID
    let serverName: String
    let isLocal: Bool
    let resolvedPath: String
    let normalizedRawPath: String?
    let mappedLocalPaths: [String]
    let isUNC: Bool
  }
}
