import Foundation

/// Import surface that initiated routing resolution.
public enum ImportRoutingEntryPoint: String, Codable, Hashable, Sendable {
  /// Interactive Add Torrent sheet in the macOS app.
  case interactiveSheet
  /// App-mediated browser handoff (`purept://add`, magnet, or `.torrent` file open).
  case browserHandoff
  /// Unattended Watch Folder auto-add pipeline.
  case watchFolderAutoAdd
  /// Unattended RSS feed auto-add pipeline.
  case rssAutoAdd
  /// Manual RSS feed item add initiated by the user.
  case rssManualAdd
  /// Opted-in CLI import (`purept add --route-by-tracker`).
  case cli

  /// Returns `true` when this entry point runs without interactive user confirmation.
  public var isUnattended: Bool {
    switch self {
    case .watchFolderAutoAdd, .rssAutoAdd:
      return true
    case .interactiveSheet, .browserHandoff, .rssManualAdd, .cli:
      return false
    }
  }
}

/// Reason explaining how the target server and destination were selected.
public enum ImportRoutingReason: Equatable, Hashable, Sendable {
  /// User or caller specified an explicit target server override.
  case explicitServer(serverName: String)
  /// Tracker hosts matched a saved `TrackerProfile`.
  case matchedTrackerProfile(profileID: UUID, profileName: String, matchedHost: String)
  /// Caller supplied an RSS rule override without matching a tracker profile server.
  case rssRuleOverride
  /// Caller supplied a Watch Folder default destination without matching a tracker profile.
  case watchFolderDefault
  /// No explicit override or tracker profile applied; preserved the selected/active server.
  case selectedServerFallback

  /// Localized, redacted one-line description explaining why the target was selected.
  public var localizedSummary: String {
    switch self {
    case .explicitServer(let serverName):
      return L10n.format(
        "Explicit server override (%@)",
        SensitiveTextRedactor.redactSensitiveText(serverName)
      )
    case .matchedTrackerProfile(_, let profileName, let matchedHost):
      return L10n.format(
        "Matched tracker profile \"%@\" (%@)",
        SensitiveTextRedactor.redactSensitiveText(profileName),
        SensitiveTextRedactor.redactSensitiveText(matchedHost)
      )
    case .rssRuleOverride:
      return L10n.string("RSS rule defaults on selected server")
    case .watchFolderDefault:
      return L10n.string("Watch folder defaults on selected server")
    case .selectedServerFallback:
      return L10n.string("Selected server (no matching rule)")
    }
  }

  /// Stable redacted diagnostic string suitable for CLI/JSON output.
  public var diagnosticCode: String {
    switch self {
    case .explicitServer:
      return "explicit_server"
    case .matchedTrackerProfile:
      return "matched_tracker_profile"
    case .rssRuleOverride:
      return "rss_rule_override"
    case .watchFolderDefault:
      return "watch_folder_default"
    case .selectedServerFallback:
      return "selected_server_fallback"
    }
  }
}

/// Category capability reported by the target backend engine.
public enum ImportCategoryCapability: Equatable, Hashable, Sendable {
  /// Engine supports managing and assigning categories on import.
  case supported
  /// Engine does not currently support category management (pending #330).
  case unsupported

  /// Returns `true` when categories are supported.
  public var isSupported: Bool {
    if case .supported = self { return true }
    return false
  }
}

/// Reason why an import was held for review instead of falling back or submitting.
public enum ImportRoutingHoldReason: Equatable, Hashable, Sendable {
  /// Input tracker hosts matched two or more distinct tracker profiles.
  case conflictingProfiles(profileNames: [String])
  /// Matched tracker profile carries persisted hold reasons (e.g., backup restore review).
  case profileOnHold(profileName: String, reasons: [TrackerRoutingHoldReason])
  /// Unattended import matched a profile without unattended routing opt-in.
  case unattendedOptInRequired(profileName: String)
  /// Configured target server does not exist or is currently held for restore review.
  case unavailableServer(description: String)
  /// Configured target directory preset is missing from the target server.
  case unavailableDestination(path: String)
  /// Destination path failed safety validation (control characters, relative path, traversal, or
  /// invalid POSIX/Windows/UNC path syntax).
  case unsafeDestination(path: String)
  /// Explicit category was requested on an engine without category support.
  case missingCategoryCapability(category: String)
  /// Target server configuration or revision changed between preview/preflight and submission.
  case serverRevisionChanged
  /// Saved tracker profiles could not be read, so unattended routing cannot be verified safely.
  case unreadableTrackerProfiles

  /// Localized, redacted explanation for the hold.
  public var localizedDescription: String {
    switch self {
    case .conflictingProfiles(let names):
      let redacted = names.map { SensitiveTextRedactor.redactSensitiveText($0) }
      return L10n.format(
        "Import held: trackers match multiple profiles (%@). Review and choose a target.",
        redacted.joined(separator: ", ")
      )
    case .profileOnHold(let name, let reasons):
      let detail = reasons.map(\.localizedDescription).joined(separator: " ")
      return L10n.format(
        "Import held: tracker profile \"%@\" requires review. %@",
        SensitiveTextRedactor.redactSensitiveText(name),
        detail
      )
    case .unattendedOptInRequired(let name):
      return L10n.format(
        "Import held: tracker profile \"%@\" does not have unattended routing enabled.",
        SensitiveTextRedactor.redactSensitiveText(name)
      )
    case .unavailableServer(let description):
      return L10n.format(
        "Import held: target server is unavailable (%@).",
        SensitiveTextRedactor.redactSensitiveText(description)
      )
    case .unavailableDestination(let path):
      return L10n.format(
        "Import held: destination preset \"%@\" is no longer configured on the target server.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .unsafeDestination(let path):
      return L10n.format(
        "Import held: destination path \"%@\" is invalid or unsafe.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .missingCategoryCapability(let category):
      return L10n.format(
        "Import held: category \"%@\" cannot be applied because this server does not support "
          + "categories yet.",
        SensitiveTextRedactor.redactSensitiveText(category)
      )
    case .serverRevisionChanged:
      return L10n.string(
        "Import held: target server configuration changed during preflight. Re-verify and retry."
      )
    case .unreadableTrackerProfiles:
      return L10n.string(
        "Import held: saved tracker profiles could not be read. Restore tracker profiles in "
          + "Settings before unattended imports."
      )
    }
  }
}

/// Immutable binding capturing the target server revision and resolved import options.
public struct ImportTargetBinding: Equatable, Hashable, Sendable {
  /// Target server profile UUID.
  public let serverID: UUID
  /// Target engine kind.
  public let engine: EngineKind
  /// Normalized endpoint key of the target server.
  public let endpointKey: String
  /// Revision key covering connection, endpoint, auth identity, and presets.
  public let serverRevisionKey: String
  /// Resolved download directory (`nil` means server default).
  public let downloadDir: String?
  /// Explicit category requested, if any.
  public let category: String?
  /// Normalized labels to assign on or after add.
  public let labels: [String]
  /// Resolved paused state for the import.
  public let paused: Bool
  /// Matched tracker profile ID, if routed by a profile.
  public let matchedProfileID: UUID?

  /// Creates an `ImportTargetBinding`.
  public init(
    serverID: UUID,
    engine: EngineKind,
    endpointKey: String,
    serverRevisionKey: String,
    downloadDir: String?,
    category: String?,
    labels: [String],
    paused: Bool,
    matchedProfileID: UUID?
  ) {
    self.serverID = serverID
    self.engine = engine
    self.endpointKey = endpointKey
    self.serverRevisionKey = serverRevisionKey
    self.downloadDir = downloadDir
    self.category = category
    self.labels = labels
    self.paused = paused
    self.matchedProfileID = matchedProfileID
  }

  /// Returns `true` when `liveProfile` still matches this binding's endpoint and revision.
  public func matches(liveProfile: ServerProfile) -> Bool {
    guard liveProfile.id == serverID,
      liveProfile.engine == engine,
      liveProfile.normalizedEndpointKey == endpointKey
    else {
      return false
    }
    return ImportRoutingResolver.serverRevisionKey(for: liveProfile) == serverRevisionKey
  }
}

/// Input parameters for `ImportRoutingResolver.resolve(...)`.
public struct ImportRoutingRequest: Sendable {
  /// Entry point requesting routing resolution.
  public let entryPoint: ImportRoutingEntryPoint
  /// Normalized or raw tracker hosts/announce URLs extracted from trusted metadata only.
  public let trackerInputs: [String]
  /// Explicit server selector (name, UUID string, or profile reference), if provided.
  public let explicitServerQuery: String?
  /// Explicit server profile ID override, if already resolved by caller.
  public let explicitServerID: UUID?
  /// Explicit download directory override, if provided.
  public let explicitDownloadDir: String?
  /// Explicit category override, if provided.
  public let explicitCategory: String?
  /// Explicit labels override, if provided (non-empty overrides profile default labels).
  public let explicitLabels: [String]
  /// Explicit paused state override, if provided.
  public let explicitPaused: Bool?
  /// Fallback paused state when neither explicit nor profile preference specifies one.
  public let defaultPaused: Bool
  /// Whether to allow tracker-profile routing for this request (`false` skips rule matching).
  public let enableTrackerProfileRouting: Bool
  /// Watch Folder default directory when no explicit or profile directory is provided.
  public let watchFolderDefaultDir: String?
  /// Currently selected or active fallback server profile.
  public let fallbackServer: ServerProfile
  /// All configured server profiles.
  public let servers: [ServerProfile]
  /// All configured tracker profiles.
  public let trackerProfiles: [TrackerProfile]
  /// Whether persisted tracker profiles failed to load cleanly.
  public let trackerProfilesUnreadable: Bool
  /// Active Hit & Run policy used when resolving profile metadata.
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Known default download directories keyed by server profile ID.
  public let sessionDownloadDirsByServerID: [UUID: String]
  /// Server profile IDs currently held by backup/restore safety hold.
  public let heldServerIDs: Set<UUID>
  /// Category capability resolver for a given server profile.
  public let categoryCapability: @Sendable (ServerProfile) -> ImportCategoryCapability

  /// Creates an `ImportRoutingRequest`.
  public init(
    entryPoint: ImportRoutingEntryPoint,
    trackerInputs: [String] = [],
    explicitServerQuery: String? = nil,
    explicitServerID: UUID? = nil,
    explicitDownloadDir: String? = nil,
    explicitCategory: String? = nil,
    explicitLabels: [String] = [],
    explicitPaused: Bool? = nil,
    defaultPaused: Bool = false,
    enableTrackerProfileRouting: Bool = true,
    watchFolderDefaultDir: String? = nil,
    fallbackServer: ServerProfile,
    servers: [ServerProfile],
    trackerProfiles: [TrackerProfile],
    trackerProfilesUnreadable: Bool = false,
    hitAndRunPolicy: HitAndRunPolicy,
    sessionDownloadDirsByServerID: [UUID: String] = [:],
    heldServerIDs: Set<UUID> = [],
    categoryCapability: @escaping @Sendable (ServerProfile) -> ImportCategoryCapability = {
      $0.capabilities.supportsCategories ? .supported : .unsupported
    }
  ) {
    self.entryPoint = entryPoint
    self.trackerInputs = trackerInputs
    self.explicitServerQuery = explicitServerQuery
    self.explicitServerID = explicitServerID
    self.explicitDownloadDir = explicitDownloadDir
    self.explicitCategory = explicitCategory
    self.explicitLabels = explicitLabels
    self.explicitPaused = explicitPaused
    self.defaultPaused = defaultPaused
    self.enableTrackerProfileRouting = enableTrackerProfileRouting
    self.watchFolderDefaultDir = watchFolderDefaultDir
    self.fallbackServer = fallbackServer
    self.servers = servers
    self.trackerProfiles = trackerProfiles
    self.trackerProfilesUnreadable = trackerProfilesUnreadable
    self.hitAndRunPolicy = hitAndRunPolicy
    self.sessionDownloadDirsByServerID = sessionDownloadDirsByServerID
    self.heldServerIDs = heldServerIDs
    self.categoryCapability = categoryCapability
  }
}

/// Origin of `ImportRoutingPlan.downloadDir`.
public enum ImportDownloadDirSource: String, Equatable, Sendable {
  /// Explicitly supplied by the user, browser prefill, or RSS rule override.
  case explicit
  /// Resolved from a matched tracker profile's saved directory preset.
  case matchedTrackerPreset
  /// Resolved from the watch folder's configured default directory.
  case watchFolderDefault
  /// Incidental session default reported by the target server (or `nil` if unknown).
  case sessionDefault
}

/// Resolved import routing plan ready for preview, preflight, and submission.
public struct ImportRoutingPlan: Equatable, Sendable {
  /// Target server profile receiving the import.
  public let targetServer: ServerProfile
  /// Whether the resolved target differs from the currently selected fallback server.
  public let routesAwayFromFallbackServer: Bool
  /// Matched tracker profile, if any.
  public let matchedProfile: TrackerProfile?
  /// Normalized tracker host that matched `matchedProfile`, if any.
  public let matchedHost: String?
  /// Resolved download directory (`nil` uses the server's default download directory).
  public let downloadDir: String?
  /// Origin of `downloadDir`, distinguishing matched tracker presets from session defaults.
  public let downloadDirSource: ImportDownloadDirSource
  /// Resolved category, if requested and supported.
  public let category: String?
  /// Resolved normalized labels.
  public let labels: [String]
  /// Resolved initial paused state.
  public let paused: Bool
  /// Explanation of how the target server and destination were chosen.
  public let reason: ImportRoutingReason
  /// Immutable binding capturing the target server revision at resolution time.
  public let binding: ImportTargetBinding

  /// Creates an `ImportRoutingPlan`.
  public init(
    targetServer: ServerProfile,
    routesAwayFromFallbackServer: Bool,
    matchedProfile: TrackerProfile?,
    matchedHost: String?,
    downloadDir: String?,
    category: String?,
    labels: [String],
    paused: Bool,
    reason: ImportRoutingReason,
    binding: ImportTargetBinding,
    downloadDirSource: ImportDownloadDirSource = .sessionDefault
  ) {
    self.targetServer = targetServer
    self.routesAwayFromFallbackServer = routesAwayFromFallbackServer
    self.matchedProfile = matchedProfile
    self.matchedHost = matchedHost
    self.downloadDir = downloadDir
    self.downloadDirSource = downloadDirSource
    self.category = category
    self.labels = labels
    self.paused = paused
    self.reason = reason
    self.binding = binding
  }

  /// Returns `true` when `freshDecision` still authorizes submitting this resolved plan without
  /// changing its tracker match, consent state, target server, destination, or options.
  public func matchesRevalidatedDecision(_ freshDecision: ImportRoutingDecision) -> Bool {
    guard case .ready(let freshPlan) = freshDecision else { return false }
    let destinationMatches: Bool
    if downloadDirSource == .sessionDefault {
      destinationMatches =
        freshPlan.downloadDirSource == .sessionDefault
        && (downloadDir == nil || freshPlan.downloadDir == downloadDir)
    } else {
      destinationMatches =
        freshPlan.downloadDirSource == downloadDirSource
        && freshPlan.downloadDir == downloadDir
    }
    return freshPlan.binding.serverID == binding.serverID
      && freshPlan.binding.engine == binding.engine
      && freshPlan.binding.endpointKey == binding.endpointKey
      && freshPlan.binding.serverRevisionKey == binding.serverRevisionKey
      && freshPlan.routesAwayFromFallbackServer == routesAwayFromFallbackServer
      && freshPlan.matchedProfile?.id == matchedProfile?.id
      && freshPlan.matchedProfile?.unattendedRoutingEnabled
        == matchedProfile?.unattendedRoutingEnabled
      && freshPlan.matchedProfile?.serverID == matchedProfile?.serverID
      && freshPlan.matchedProfile?.downloadDirectoryPreset
        == matchedProfile?.downloadDirectoryPreset
      && freshPlan.matchedHost == matchedHost
      && freshPlan.reason.diagnosticCode == reason.diagnosticCode
      && destinationMatches
      && freshPlan.category == category
      && freshPlan.labels == labels
      && freshPlan.paused == paused
  }
}

/// Held import routing decision requiring user review before submission.
public struct ImportRoutingHold: Equatable, Sendable {
  /// Primary reason this import was held.
  public let reason: ImportRoutingHoldReason
  /// Matched tracker profile, if one was identified before holding.
  public let matchedProfile: TrackerProfile?
  /// Normalized tracker host that matched `matchedProfile`, if any.
  public let matchedHost: String?
  /// Resolved explicit or fallback labels preserved for review display.
  public let labels: [String]
  /// Resolved category preserved for review display, if any.
  public let category: String?
  /// Resolved paused state preserved for review display.
  public let paused: Bool

  /// Creates an `ImportRoutingHold`.
  public init(
    reason: ImportRoutingHoldReason,
    matchedProfile: TrackerProfile? = nil,
    matchedHost: String? = nil,
    labels: [String] = [],
    category: String? = nil,
    paused: Bool = false
  ) {
    self.reason = reason
    self.matchedProfile = matchedProfile
    self.matchedHost = matchedHost
    self.labels = labels
    self.category = category
    self.paused = paused
  }
}

/// Outcome of `ImportRoutingResolver.resolve(...)`.
public enum ImportRoutingDecision: Equatable, Sendable {
  /// Safe to preview, preflight, and submit using the bound target plan.
  case ready(ImportRoutingPlan)
  /// Held for review; callers must not fall back to an unrelated active server.
  case held(ImportRoutingHold)

  /// Returns the ready plan if available, otherwise `nil`.
  public var plan: ImportRoutingPlan? {
    if case .ready(let plan) = self { return plan }
    return nil
  }

  /// Returns the hold descriptor if held, otherwise `nil`.
  public var hold: ImportRoutingHold? {
    if case .held(let hold) = self { return hold }
    return nil
  }

  /// Returns `true` when this decision is ready to submit.
  public var isReady: Bool {
    plan != nil
  }
}

/// Unified routing resolver shared across AddTorrentSheet, browser handoff, Watch Folder, RSS,
/// and opted-in CLI imports.
public enum ImportRoutingResolver: Sendable {
  /// Extracts trusted tracker announce URLs/hosts from a magnet URI or raw torrent metadata.
  ///
  /// Never guesses tracker hosts from filenames, HTTP download URLs, or magnet display names.
  public static func extractTrackerHosts(fromSource source: String) -> [String] {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?"),
      let components = URLComponents(string: trimmed),
      let queryItems = components.queryItems
    else {
      return []
    }
    let trackers = queryItems.compactMap { item -> String? in
      guard item.name.lowercased() == "tr", let value = item.value else { return nil }
      let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
      return cleaned.isEmpty ? nil : cleaned
    }
    return TrackerProfileResolver.normalizeStructuredHosts(trackers)
  }

  /// Extracts normalized tracker hosts directly from parsed `.torrent` metadata.
  public static func extractTrackerHosts(from metadata: TorrentFileMetadata) -> [String] {
    if !metadata.trackerHosts.isEmpty {
      return TrackerProfileResolver.normalizeStructuredHosts(metadata.trackerHosts)
    }
    var candidates: [String] = []
    if let announce = metadata.announceURL {
      candidates.append(announce)
    }
    if let host = metadata.trackerHost {
      candidates.append(host)
    }
    return TrackerProfileResolver.normalizeStructuredHosts(candidates)
  }

  /// Computes a deterministic revision key for a server profile covering connection, auth, and
  /// presets without embedding plaintext secrets.
  public static func serverRevisionKey(for profile: ServerProfile) -> String {
    let presets = profile.downloadDirPresets
      .compactMap(DownloadDirectoryCatalog.normalizePath)
      .joined(separator: "\u{1F}")
    let components = [
      profile.id.uuidString,
      profile.engine.rawValue,
      profile.normalizedEndpointKey,
      profile.rpcURL?.absoluteString ?? "",
      profile.host,
      String(profile.port),
      profile.rpcPath,
      profile.useHTTPS ? "1" : "0",
      profile.username,
      profile.fleetConnectionToken,
      presets,
    ]
    return components.joined(separator: "\u{1E}")
  }

  /// Validates and normalizes an explicit or preset destination path, rejecting unsafe paths.
  ///
  /// Accepts absolute POSIX paths, Windows drive paths (e.g. `D:\PT\Movies`, `D:/PT/Movies`,
  /// `C:\`), and UNC share paths (e.g. `\\server\share\Movies`, `//server/share/Movies`), while
  /// preserving original casing and root separator syntax and rejecting relative paths, parent
  /// traversal (`..`), malformed roots/components, and control characters.
  public static func validatePathSafety(_ raw: String) -> String? {
    guard !containsControlCharacter(raw) else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      !containsParentTraversal(trimmed)
    else {
      return nil
    }

    if hasLeadingMixedSlashPrefix(trimmed) {
      return nil
    }
    if hasScalarPrefix(trimmed, "\\\\") {
      return normalizeUNCPath(trimmed, separator: "\\")
    }
    if hasScalarPrefix(trimmed, "//"), !hasScalarPrefix(trimmed, "///") {
      return normalizeUNCPath(trimmed, separator: "/")
    }
    if hasScalarPrefix(trimmed, "\\") {
      return nil
    }
    if hasWindowsDrivePrefix(trimmed) {
      return normalizeWindowsDrivePath(trimmed)
    }
    return normalizePOSIXPathScalars(trimmed)
  }

  /// Resolves the target server, destination folder, category, labels, paused state, and reason.
  public static func resolve(_ request: ImportRoutingRequest) -> ImportRoutingDecision {
    let explicitCategory = normalizedOptional(request.explicitCategory)
    let explicitLabels = TorrentLabelUtility.normalizeList(request.explicitLabels)
    let rawExplicitDir = rawNonBlankOptional(request.explicitDownloadDir)
    let rawWatchDir = rawNonBlankOptional(request.watchFolderDefaultDir)

    // Validate explicit path early if supplied.
    let validatedExplicitDir: String?
    if let rawExplicitDir {
      guard let safe = validatePathSafety(rawExplicitDir) else {
        return .held(
          ImportRoutingHold(
            reason: .unsafeDestination(path: rawExplicitDir),
            labels: explicitLabels,
            category: explicitCategory,
            paused: request.explicitPaused ?? request.defaultPaused
          )
        )
      }
      validatedExplicitDir = safe
    } else {
      validatedExplicitDir = nil
    }

    // 1. Resolve explicit server override first if provided.
    let explicitServer: ServerProfile?
    if let serverID = request.explicitServerID {
      guard let found = request.servers.first(where: { $0.id == serverID }) else {
        return .held(
          ImportRoutingHold(
            reason: .unavailableServer(description: serverID.uuidString),
            labels: explicitLabels,
            category: explicitCategory,
            paused: request.explicitPaused ?? request.defaultPaused
          )
        )
      }
      explicitServer = found
    } else if let query = normalizedOptional(request.explicitServerQuery) {
      switch matchServer(query: query, in: request.servers) {
      case .matched(let found):
        explicitServer = found
      case .unavailable(let message):
        return .held(
          ImportRoutingHold(
            reason: .unavailableServer(description: message),
            labels: explicitLabels,
            category: explicitCategory,
            paused: request.explicitPaused ?? request.defaultPaused
          )
        )
      }
    } else {
      explicitServer = nil
    }

    // 2. Hold unattended routing when persisted tracker profiles could not be read.
    if request.enableTrackerProfileRouting,
      request.entryPoint.isUnattended,
      request.trackerProfilesUnreadable
    {
      return .held(
        ImportRoutingHold(
          reason: .unreadableTrackerProfiles,
          labels: explicitLabels,
          category: explicitCategory,
          paused: request.explicitPaused ?? request.defaultPaused
        )
      )
    }

    // 3. Match tracker profiles when enabled and trusted tracker hosts are available.
    let trackerResolution: TrackerResolutionResult
    if request.enableTrackerProfileRouting && !request.trackerInputs.isEmpty {
      trackerResolution = TrackerProfileResolver.resolve(
        normalizedHosts: TrackerProfileResolver.normalizeStructuredHosts(request.trackerInputs),
        profiles: request.trackerProfiles,
        servers: request.servers,
        hitAndRunPolicy: request.hitAndRunPolicy,
        sessionDownloadDirsByServerID: request.sessionDownloadDirsByServerID
      )
    } else {
      trackerResolution = .unmatched(normalizedHosts: [])
    }

    let matched: TrackerProfileMatch?
    switch trackerResolution {
    case .unmatched:
      matched = nil
    case .matched(let singleMatch):
      matched = singleMatch
    case .conflict(_, let matches):
      // Interactive callers may pick an explicit server; unattended imports always stay on hold.
      if explicitServer == nil || request.entryPoint.isUnattended {
        return .held(
          ImportRoutingHold(
            reason: .conflictingProfiles(profileNames: matches.map(\.profile.displayName)),
            labels: explicitLabels,
            category: explicitCategory,
            paused: request.explicitPaused ?? request.defaultPaused
          )
        )
      }
      matched = nil
    }

    // 3. Enforce profile hold & unattended opt-in invariants before any fallback.
    if let matched {
      let profile = matched.profile
      let profileLabels = explicitLabels.isEmpty ? profile.labels : explicitLabels
      let profilePaused = resolvePaused(
        explicit: request.explicitPaused,
        preference: profile.pausedPreference,
        defaultPaused: request.defaultPaused
      )

      if profile.hasRoutingHold {
        return .held(
          ImportRoutingHold(
            reason: .profileOnHold(
              profileName: profile.displayName,
              reasons: profile.routingHoldReasons
            ),
            matchedProfile: profile,
            matchedHost: matched.matchedHost,
            labels: profileLabels,
            category: explicitCategory,
            paused: profilePaused
          )
        )
      }

      if explicitServer == nil {
        let profileHasRoutingOverrides =
          profile.serverID != nil
          || profile.downloadDirectoryPreset != nil
          || !profile.labels.isEmpty
          || profile.pausedPreference != .inherit
        if request.entryPoint.isUnattended && !profile.unattendedRoutingEnabled
          && profileHasRoutingOverrides
        {
          return .held(
            ImportRoutingHold(
              reason: .unattendedOptInRequired(profileName: profile.displayName),
              matchedProfile: profile,
              matchedHost: matched.matchedHost,
              labels: profileLabels,
              category: explicitCategory,
              paused: profilePaused
            )
          )
        }

        switch matched.destination.serverStatus {
        case .missingServer(let missingID):
          return .held(
            ImportRoutingHold(
              reason: .unavailableServer(description: missingID.uuidString),
              matchedProfile: profile,
              matchedHost: matched.matchedHost,
              labels: profileLabels,
              category: explicitCategory,
              paused: profilePaused
            )
          )
        case .resolved, .unassigned:
          break
        }

        if validatedExplicitDir == nil,
          case .missingPreset(let missingPreset) = matched.destination.directoryStatus
        {
          return .held(
            ImportRoutingHold(
              reason: .unavailableDestination(path: missingPreset),
              matchedProfile: profile,
              matchedHost: matched.matchedHost,
              labels: profileLabels,
              category: explicitCategory,
              paused: profilePaused
            )
          )
        }
      }
    }

    // 4. Select final target server and reason.
    let targetServer: ServerProfile
    let reason: ImportRoutingReason
    if let explicitServer {
      targetServer = explicitServer
      reason = .explicitServer(serverName: explicitServer.name)
    } else if let matched,
      case .resolved(let profileServer) = matched.destination.serverStatus
    {
      targetServer = profileServer
      reason = .matchedTrackerProfile(
        profileID: matched.profile.id,
        profileName: matched.profile.displayName,
        matchedHost: matched.matchedHost
      )
    } else if let matched {
      targetServer = request.fallbackServer
      reason = .matchedTrackerProfile(
        profileID: matched.profile.id,
        profileName: matched.profile.displayName,
        matchedHost: matched.matchedHost
      )
    } else {
      targetServer = request.fallbackServer
      switch request.entryPoint {
      case .rssAutoAdd, .rssManualAdd:
        reason =
          (validatedExplicitDir != nil || !explicitLabels.isEmpty || request.explicitPaused != nil)
          ? .rssRuleOverride : .selectedServerFallback
      case .watchFolderAutoAdd:
        reason = rawWatchDir != nil ? .watchFolderDefault : .selectedServerFallback
      case .interactiveSheet, .browserHandoff, .cli:
        reason = .selectedServerFallback
      }
    }

    let finalLabels = explicitLabels.isEmpty ? (matched?.profile.labels ?? []) : explicitLabels
    let finalPaused = resolvePaused(
      explicit: request.explicitPaused,
      preference: matched?.profile.pausedPreference ?? .inherit,
      defaultPaused: request.defaultPaused
    )

    // 5. Reject held target servers (backup restore safety hold).
    if request.heldServerIDs.contains(targetServer.id) {
      return .held(
        ImportRoutingHold(
          reason: .unavailableServer(
            description: L10n.format("%@ is held for restore review", targetServer.name)
          ),
          matchedProfile: matched?.profile,
          matchedHost: matched?.matchedHost,
          labels: finalLabels,
          category: explicitCategory,
          paused: finalPaused
        )
      )
    }

    // 6. Do not silently discard an explicit category when unsupported (pending #330).
    if let explicitCategory, !request.categoryCapability(targetServer).isSupported {
      return .held(
        ImportRoutingHold(
          reason: .missingCategoryCapability(category: explicitCategory),
          matchedProfile: matched?.profile,
          matchedHost: matched?.matchedHost,
          labels: finalLabels,
          category: explicitCategory,
          paused: finalPaused
        )
      )
    }

    // 7. Resolve destination directory (explicit > profile preset > watch folder default > server).
    let finalDir: String?
    let finalDirSource: ImportDownloadDirSource
    if let validatedExplicitDir {
      finalDir = validatedExplicitDir
      finalDirSource = .explicit
    } else if let matched,
      case .resolvedPreset(let presetPath) = matched.destination.directoryStatus
    {
      if explicitServer == nil || explicitServer?.id == matched.profile.serverID {
        guard let safe = validatePathSafety(presetPath) else {
          return .held(
            ImportRoutingHold(
              reason: .unsafeDestination(path: presetPath),
              matchedProfile: matched.profile,
              matchedHost: matched.matchedHost,
              labels: finalLabels,
              category: explicitCategory,
              paused: finalPaused
            )
          )
        }
        finalDir = safe
        finalDirSource = .matchedTrackerPreset
      } else {
        finalDir = request.sessionDownloadDirsByServerID[targetServer.id]
        finalDirSource = .sessionDefault
      }
    } else if let rawWatchDir, targetServer.id == request.fallbackServer.id {
      guard let safe = validatePathSafety(rawWatchDir) else {
        return .held(
          ImportRoutingHold(
            reason: .unsafeDestination(path: rawWatchDir),
            matchedProfile: matched?.profile,
            matchedHost: matched?.matchedHost,
            labels: finalLabels,
            category: explicitCategory,
            paused: finalPaused
          )
        )
      }
      finalDir = safe
      finalDirSource = .watchFolderDefault
    } else {
      finalDir = request.sessionDownloadDirsByServerID[targetServer.id]
      finalDirSource = .sessionDefault
    }

    let binding = ImportTargetBinding(
      serverID: targetServer.id,
      engine: targetServer.engine,
      endpointKey: targetServer.normalizedEndpointKey,
      serverRevisionKey: serverRevisionKey(for: targetServer),
      downloadDir: finalDir,
      category: explicitCategory,
      labels: finalLabels,
      paused: finalPaused,
      matchedProfileID: matched?.profile.id
    )

    return .ready(
      ImportRoutingPlan(
        targetServer: targetServer,
        routesAwayFromFallbackServer: targetServer.id != request.fallbackServer.id,
        matchedProfile: matched?.profile,
        matchedHost: matched?.matchedHost,
        downloadDir: finalDir,
        category: explicitCategory,
        labels: finalLabels,
        paused: finalPaused,
        reason: reason,
        binding: binding,
        downloadDirSource: finalDirSource
      )
    )
  }

  private static func normalizePOSIXPathScalars(_ trimmed: String) -> String? {
    guard hasScalarPrefix(trimmed, "/") else { return nil }
    let components = trimmed.unicodeScalars
      .split(omittingEmptySubsequences: true, whereSeparator: { $0 == "/" })
      .map { String(String.UnicodeScalarView($0)) }
      .filter { !$0.unicodeScalars.elementsEqual(".".unicodeScalars) }
    return components.isEmpty ? "/" : "/\(components.joined(separator: "/"))"
  }

  private static func normalizeWindowsDrivePath(_ trimmed: String) -> String? {
    guard hasWindowsDriveRootPrefix(trimmed),
      !containsParentTraversal(trimmed)
    else {
      return nil
    }
    let scalars = trimmed.unicodeScalars
    var iterator = scalars.makeIterator()
    guard let driveScalar = iterator.next(),
      iterator.next() != nil,
      let sepScalar = iterator.next()
    else {
      return nil
    }
    let driveLetter = String(driveScalar)
    let separator = String(sepScalar)
    let driveRoot = "\(driveLetter):\(separator)"
    let remainderStart = scalars.index(scalars.startIndex, offsetBy: 3)
    let components = splitPathScalars(
      scalars[remainderStart...], omittingEmptySubsequences: true
    )
    .filter { !$0.unicodeScalars.elementsEqual(".".unicodeScalars) }

    guard !components.contains(where: { !isValidWindowsComponent($0) }) else {
      return nil
    }
    guard !components.isEmpty else {
      return driveRoot
    }
    return "\(driveRoot)\(components.joined(separator: separator))"
  }

  private static func normalizeUNCPath(_ trimmed: String, separator: String) -> String? {
    guard !hasScalarPrefix(trimmed, "\\\\\\"),
      !hasScalarPrefix(trimmed, "///"),
      !containsParentTraversal(trimmed)
    else {
      return nil
    }
    let scalars = trimmed.unicodeScalars
    let afterPrefix = scalars.index(scalars.startIndex, offsetBy: 2)
    // Preserve empty segments for server/share validation so "\\server\\share" fails closed.
    let rawSegments = splitPathScalars(
      scalars[afterPrefix...], omittingEmptySubsequences: false
    )
    guard rawSegments.count >= 2 else { return nil }

    let server = rawSegments[0]
    let share = rawSegments[1]
    guard isValidUNCServerComponent(server),
      isValidWindowsComponent(share)
    else {
      return nil
    }

    let restComponents =
      rawSegments
      .dropFirst(2)
      .filter { !$0.isEmpty && !$0.unicodeScalars.elementsEqual(".".unicodeScalars) }
    guard !restComponents.contains(where: { !isValidWindowsComponent($0) }) else {
      return nil
    }

    let prefix = separator + separator
    let shareRoot = "\(prefix)\(server)\(separator)\(share)"
    guard !restComponents.isEmpty else {
      return shareRoot
    }
    return "\(shareRoot)\(separator)\(restComponents.joined(separator: separator))"
  }

  private static func containsControlCharacter(_ value: String) -> Bool {
    value.unicodeScalars.contains { scalar in
      scalar.value == 0 || CharacterSet.controlCharacters.contains(scalar)
    }
  }

  private static func isPathSeparator(_ scalar: Unicode.Scalar) -> Bool {
    scalar == "/" || scalar == "\\"
  }

  private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
    (scalar.value >= 0x41 && scalar.value <= 0x5A)
      || (scalar.value >= 0x61 && scalar.value <= 0x7A)
  }

  private static func hasScalarPrefix(_ value: String, _ prefix: String) -> Bool {
    value.unicodeScalars.starts(with: prefix.unicodeScalars)
  }

  private static func splitPathScalars(
    _ scalars: String.UnicodeScalarView.SubSequence,
    omittingEmptySubsequences: Bool
  ) -> [String] {
    scalars.split(
      omittingEmptySubsequences: omittingEmptySubsequences,
      whereSeparator: isPathSeparator
    ).map { String(String.UnicodeScalarView($0)) }
  }

  private static func hasLeadingMixedSlashPrefix(_ path: String) -> Bool {
    let scalars = path.unicodeScalars
    guard scalars.first == "/" else { return false }
    guard let firstNonForwardSlash = scalars.firstIndex(where: { $0 != "/" }) else {
      return false
    }
    return scalars[firstNonForwardSlash] == "\\"
  }

  private static func hasWindowsDrivePrefix(_ path: String) -> Bool {
    var iterator = path.unicodeScalars.makeIterator()
    guard let first = iterator.next(),
      isASCIILetter(first),
      iterator.next() == ":"
    else {
      return false
    }
    return true
  }

  private static func hasWindowsDriveRootPrefix(_ path: String) -> Bool {
    var iterator = path.unicodeScalars.makeIterator()
    guard let first = iterator.next(),
      isASCIILetter(first),
      iterator.next() == ":",
      let third = iterator.next(),
      isPathSeparator(third)
    else {
      return false
    }
    return true
  }

  private static func isValidWindowsComponent(_ component: String) -> Bool {
    let scalars = component.unicodeScalars
    guard let last = scalars.last else { return false }
    return !scalars.contains(where: {
      $0 == "\0" || $0 == "\r" || $0 == "\n" || $0 == ":"
    })
      && last != " "
      && last != "."
  }

  private static func isValidUNCServerComponent(_ component: String) -> Bool {
    isValidWindowsComponent(component)
      && !component.unicodeScalars.elementsEqual(".".unicodeScalars)
      && !component.unicodeScalars.elementsEqual("?".unicodeScalars)
  }

  private static func containsParentTraversal(_ path: String) -> Bool {
    path.unicodeScalars
      .split(omittingEmptySubsequences: true, whereSeparator: isPathSeparator)
      .contains { $0.elementsEqual("..".unicodeScalars) }
  }

  private static func rawNonBlankOptional(_ raw: String?) -> String? {
    guard let raw else { return nil }
    if containsControlCharacter(raw) {
      return raw
    }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func resolvePaused(
    explicit: Bool?,
    preference: TrackerPausedPreference,
    defaultPaused: Bool
  ) -> Bool {
    if let explicit { return explicit }
    switch preference {
    case .inherit:
      return defaultPaused
    case .startImmediately:
      return false
    case .addPaused:
      return true
    }
  }

  private static func normalizedOptional(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  private enum ServerMatchResult {
    case matched(ServerProfile)
    case unavailable(String)
  }

  private static func matchServer(
    query: String,
    in servers: [ServerProfile]
  ) -> ServerMatchResult {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .unavailable(L10n.format("No server matches \"%@\"", query))
    }
    if let uuid = UUID(uuidString: trimmed) {
      guard let exact = servers.first(where: { $0.id == uuid }) else {
        return .unavailable(L10n.format("No server matches \"%@\"", trimmed))
      }
      return .matched(exact)
    }
    let exactMatches = servers.filter {
      $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
        .caseInsensitiveCompare(trimmed) == .orderedSame
    }
    if exactMatches.count == 1, let single = exactMatches.first {
      return .matched(single)
    }
    if exactMatches.count > 1 {
      return .unavailable(L10n.format("Multiple servers match \"%@\"", trimmed))
    }
    let substringMatches = servers.filter {
      $0.name.localizedCaseInsensitiveContains(trimmed)
        || $0.displayAddress.localizedCaseInsensitiveContains(trimmed)
    }
    if substringMatches.count == 1, let single = substringMatches.first {
      return .matched(single)
    }
    if substringMatches.count > 1 {
      return .unavailable(L10n.format("Multiple servers match \"%@\"", trimmed))
    }
    return .unavailable(L10n.format("No server matches \"%@\"", trimmed))
  }
}
