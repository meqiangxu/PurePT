import Foundation

/// Validation errors returned when saving or verifying a `TrackerProfile`.
public enum TrackerProfileValidationError: LocalizedError, Equatable, Sendable {
  /// The edited profiles could not be saved.
  case persistenceFailed(String)
  /// Saving these aliases may displace stronger linked protections.
  case weakerAliasProtection([String])
  /// Two archived profiles have the same identity.
  case duplicateProfileID
  /// An archived H&R link cannot distinguish two overrides with the same ID.
  case duplicateOverrideID
  /// Display name is empty after trimming whitespace.
  case emptyDisplayName
  /// Profile does not contain at least one host rule.
  case noHostRules
  /// A host rule inside the profile is invalid.
  case invalidHostRule(TrackerHostRuleError)
  /// The same host rule appears more than once inside the same profile.
  case duplicateHostInProfile(TrackerHostRule)
  /// Another profile already owns the same normalized host rule.
  case duplicateHostOwnership(
    rule: TrackerHostRule,
    existingProfileID: UUID,
    existingProfileName: String
  )
  /// Unattended routing cannot be enabled while hold reasons or unresolved destinations remain.
  case unattendedRoutingBlocked(reasons: [TrackerRoutingHoldReason])

  /// Localized human-readable error message with sensitive text redacted.
  public var errorDescription: String? {
    switch self {
    case .persistenceFailed(let detail):
      return L10n.format("Could not save tracker profiles: %@", detail)
    case .weakerAliasProtection(let hosts):
      return L10n.format(
        "These aliases may lose their current H&R protection: %@",
        hosts.joined(separator: ", ")
      )
    case .duplicateOverrideID:
      return L10n.string("Two H&R overrides have the same ID.")
    case .duplicateProfileID:
      return L10n.string("Two tracker profiles have the same ID.")
    case .emptyDisplayName:
      return L10n.string("Enter a display name for this tracker profile.")
    case .noHostRules:
      return L10n.string("Add at least one tracker host or domain suffix rule.")
    case .invalidHostRule(let error):
      return error.errorDescription
    case .duplicateHostInProfile(let rule):
      return L10n.format(
        "Host rule \"%@\" is already listed in this profile.",
        SensitiveTextRedactor.redactSensitiveText(rule.displayPattern)
      )
    case .duplicateHostOwnership(let rule, _, let existingProfileName):
      return L10n.format(
        "Host rule \"%@\" is already assigned to \"%@\".",
        SensitiveTextRedactor.redactSensitiveText(rule.displayPattern),
        SensitiveTextRedactor.redactSensitiveText(existingProfileName)
      )
    case .unattendedRoutingBlocked(let reasons):
      let detail = reasons.map(\.localizedDescription).joined(separator: " ")
      if detail.isEmpty {
        return L10n.string(
          "Unattended routing cannot be enabled until the destination is resolved and confirmed."
        )
      }
      return L10n.format("Unattended routing is blocked: %@", detail)
    }
  }
}

/// Resolution status of a tracker profile's home server and download directory preset.
public struct TrackerDestinationResolution: Equatable, Sendable {
  /// Health status of the profile's target `ServerProfile`.
  public enum ServerStatus: Equatable, Sendable {
    /// No home server is assigned; imports fall back to the active server.
    case unassigned
    /// Target server exists and is available.
    case resolved(ServerProfile)
    /// Target server ID no longer exists in saved server profiles.
    case missingServer(UUID)

    /// Returns `true` when a concrete target server was resolved.
    public var isResolved: Bool {
      if case .resolved = self { return true }
      return false
    }

    /// Returns `true` when the referenced server is missing.
    public var isMissing: Bool {
      if case .missingServer = self { return true }
      return false
    }
  }

  /// Health status of the profile's target directory preset.
  public enum DirectoryStatus: Equatable, Sendable {
    /// No directory can be verified because no target server is resolved.
    case unavailableNoServer
    /// Profile uses the target server's default download directory.
    case serverDefault(knownDefaultPath: String?)
    /// Profile references an existing normalized preset or known server default directory.
    case resolvedPreset(String)
    /// Profile references a directory preset that was removed or changed on the target server.
    case missingPreset(String)

    /// Returns `true` when the directory preset is missing or changed.
    public var isMissingPreset: Bool {
      if case .missingPreset = self { return true }
      return false
    }
  }

  /// Resolved server status.
  public let serverStatus: ServerStatus
  /// Resolved directory preset status.
  public let directoryStatus: DirectoryStatus
  /// Routing hold reasons recorded on the evaluated profile.
  public let holdReasons: [TrackerRoutingHoldReason]

  /// Creates a destination resolution snapshot.
  public init(
    serverStatus: ServerStatus,
    directoryStatus: DirectoryStatus,
    holdReasons: [TrackerRoutingHoldReason]
  ) {
    self.serverStatus = serverStatus
    self.directoryStatus = directoryStatus
    self.holdReasons = holdReasons
  }

  /// Returns `true` when server is missing, preset is missing, or any hold reason is present.
  public var isUnresolved: Bool {
    serverStatus.isMissing || directoryStatus.isMissingPreset || !holdReasons.isEmpty
  }

  /// Returns `true` when unattended routing can safely be enabled for this destination.
  public var canEnableUnattendedRouting: Bool {
    !isUnresolved && serverStatus.isResolved
  }
}

/// Conflict reported when linking an override or merging aliases would weaken an existing rule.
public struct TrackerAliasHitAndRunConflict: Equatable, Sendable {
  /// Host rule or alias whose existing override is affected.
  public let aliasHost: String
  /// Existing H&R override matching `aliasHost`.
  public let existingOverride: TrackerHitAndRunOverride
  /// Candidate rule that could relax protection compared to `existingOverride.rule`.
  public let candidateRule: HitAndRunRule?
  /// Returns `true` when applying `candidateRule` could relax `existingOverride.rule`.
  public let wouldRelaxProtection: Bool

  /// Creates an alias H&R conflict record.
  public init(
    aliasHost: String,
    existingOverride: TrackerHitAndRunOverride,
    candidateRule: HitAndRunRule?,
    wouldRelaxProtection: Bool
  ) {
    self.aliasHost = aliasHost
    self.existingOverride = existingOverride
    self.candidateRule = candidateRule
    self.wouldRelaxProtection = wouldRelaxProtection
  }
}

/// Effective Hit & Run rule resolution for a `TrackerProfile`.
public struct TrackerProfileHitAndRunResolution: Equatable, Sendable {
  /// Origin of the effective H&R rule shown for a tracker profile.
  public enum Source: Equatable, Sendable {
    /// Global H&R protection is disabled.
    case policyDisabled
    /// Rule comes from the profile's linked `TrackerHitAndRunOverride`.
    case linkedOverride(TrackerHitAndRunOverride)
    /// Rule comes from a direct host override matching one of the profile's hosts/aliases.
    case matchedHostOverride(TrackerHitAndRunOverride)
    /// Rule falls back to the global default H&R rule.
    case defaultRule(HitAndRunRule, privateTorrentsOnly: Bool)
    /// Private torrents retain the default while public torrents use the linked override.
    case privateDefaultWithPublicLink(HitAndRunRule, TrackerHitAndRunOverride)
    /// No active H&R rule is configured for this profile.
    case unconfigured
  }

  /// Resolved H&R rule, if active.
  public let effectiveRule: HitAndRunRule?
  /// Source explaining where `effectiveRule` came from.
  public let source: Source
  /// Linked override UUID if it no longer exists in `policy.trackerOverrides`.
  public let missingLinkedOverrideID: UUID?
  /// All existing overrides that match any host or alias in the profile.
  public let matchedAliasOverrides: [TrackerHitAndRunOverride]
  /// Conflicts detected across matched alias overrides or a linked override.
  public let aliasProtectionConflicts: [TrackerAliasHitAndRunConflict]
  /// Default H&R rule that would be relaxed by the linked override on alias hosts, if any.
  public let defaultRuleConflict: HitAndRunRule?

  /// Creates an H&R resolution snapshot for a tracker profile.
  public init(
    effectiveRule: HitAndRunRule?,
    source: Source,
    missingLinkedOverrideID: UUID?,
    matchedAliasOverrides: [TrackerHitAndRunOverride],
    aliasProtectionConflicts: [TrackerAliasHitAndRunConflict],
    defaultRuleConflict: HitAndRunRule? = nil
  ) {
    self.effectiveRule = effectiveRule
    self.source = source
    self.missingLinkedOverrideID = missingLinkedOverrideID
    self.matchedAliasOverrides = matchedAliasOverrides
    self.aliasProtectionConflicts = aliasProtectionConflicts
    self.defaultRuleConflict = defaultRuleConflict
  }

  /// Returns `true` when the linked override is weaker than or exempts the active default rule.
  public var relaxesDefaultRule: Bool {
    defaultRuleConflict != nil
  }

  /// Returns `true` when any alias conflict, default-rule conflict, or missing link needs review.
  public var hasWarning: Bool {
    missingLinkedOverrideID != nil || !aliasProtectionConflicts.isEmpty || relaxesDefaultRule
  }

  /// Localized one-line summary of the effective rule source.
  public var summaryLabel: String {
    switch source {
    case .policyDisabled:
      return L10n.string("H&R Policy Disabled")
    case .linkedOverride(let override):
      return L10n.format("Linked: %@ (%@)", override.trackerHost, override.rule.summaryLabel)
    case .matchedHostOverride(let override):
      return L10n.format("Override: %@ (%@)", override.trackerHost, override.rule.summaryLabel)
    case .privateDefaultWithPublicLink(let rule, let link):
      return L10n.format(
        "Private: %@ · Public: %@ (%@)", rule.summaryLabel, link.trackerHost, link.rule.summaryLabel
      )
    case .defaultRule(let rule, let privateOnly):
      if privateOnly {
        return L10n.format("Default PT Rule (%@)", rule.summaryLabel)
      }
      return L10n.format("Default Rule (%@)", rule.summaryLabel)
    case .unconfigured:
      return L10n.string("Unconfigured")
    }
  }
}

/// Resolved match associating a tracker host with its owning `TrackerProfile` and metadata.
public struct TrackerProfileMatch: Equatable, Sendable {
  /// Matched tracker profile.
  public let profile: TrackerProfile
  /// Normalized tracker host from the input that produced this match.
  public let matchedHost: String
  /// Specific host rule within `profile` that matched `matchedHost`.
  public let matchedRule: TrackerHostRule
  /// Destination server and directory health snapshot.
  public let destination: TrackerDestinationResolution
  /// Effective H&R rule resolution for `profile`.
  public let hitAndRun: TrackerProfileHitAndRunResolution

  /// Creates a matched tracker profile result.
  public init(
    profile: TrackerProfile,
    matchedHost: String,
    matchedRule: TrackerHostRule,
    destination: TrackerDestinationResolution,
    hitAndRun: TrackerProfileHitAndRunResolution
  ) {
    self.profile = profile
    self.matchedHost = matchedHost
    self.matchedRule = matchedRule
    self.destination = destination
    self.hitAndRun = hitAndRun
  }
}

/// Result of resolving one or more tracker hosts or announce URLs against saved profiles.
public enum TrackerResolutionResult: Equatable, Sendable {
  /// No saved tracker profile matched any normalized input host.
  case unmatched(normalizedHosts: [String])
  /// All matched hosts resolved to a single tracker profile.
  case matched(TrackerProfileMatch)
  /// Input hosts matched two or more distinct tracker profiles.
  case conflict(normalizedHosts: [String], matches: [TrackerProfileMatch])
}

/// Validates tracker profile invariants before saving.
public enum TrackerProfileValidator: Sendable {
  /// Identifies new claims that can supersede an existing linked rule.
  public static func displacedProtections(
    by candidate: TrackerProfile,
    existingProfiles: [TrackerProfile],
    policy: HitAndRunPolicy
  ) -> [String] {
    guard policy.isEnabled else { return [] }
    let saved = existingProfiles.first { $0.id == candidate.id }
    let newLink = policy.trackerOverrides.first { $0.id == candidate.linkedHitAndRunOverrideID }
    return candidate.hostRules.compactMap { rule in
      guard saved?.hostRules.contains(rule) != true else { return nil }
      // The suffix apex is not one of its children. An active override there can
      // be superseded by a more specific exemption, ignored on a secondary tracker.
      if policy.matchedOverride(for: [rule.host])?.rule.hasActiveTargets == true {
        guard rule.matchKind == .domainSuffix,
          policy.trackerOverrides.contains(where: {
            !$0.rule.hasActiveTargets && rule.matches(normalizedHost: $0.trackerHost)
          })
        else { return nil }
      }
      // Include the saved profile when finding the current longest suffix. A new
      // exact alias inside our own suffix does not displace a broader owner.
      let previous = existingProfiles.flatMap { profile in
        profile.hostRules.compactMap { old -> (length: Int, profile: TrackerProfile)? in
          guard old.matchKind == .domainSuffix, old.matches(normalizedHost: rule.host) else {
            return nil
          }
          return (old.host.count, profile)
        }
      }.max { $0.length < $1.length }
      guard previous?.profile.id != candidate.id,
        let id = previous?.profile.linkedHitAndRunOverrideID,
        let old = policy.trackerOverrides.first(where: { $0.id == id }),
        old.rule.hasActiveTargets
      else { return nil }

      // A public torrent can use a link even when the private-only default is stronger.
      if policy.privateTorrentsOnly,
        newLink?.rule.couldRelaxProtection(comparedTo: old.rule) ?? true
      {
        return rule.displayPattern
      }
      let baseline = effectiveRule(link: old, defaultRule: policy.defaultRule)
      let proposed = effectiveRule(link: newLink, defaultRule: policy.defaultRule)
      return proposed.couldRelaxProtection(comparedTo: baseline) ? rule.displayPattern : nil
    }
  }

  private static func effectiveRule(
    link: TrackerHitAndRunOverride?, defaultRule: HitAndRunRule
  ) -> HitAndRunRule {
    guard let link, !link.rule.couldRelaxProtection(comparedTo: defaultRule) else {
      return defaultRule
    }
    return link.rule
  }

  /// Validates a candidate tracker profile against existing profiles and available servers.
  public static func validate(
    _ candidate: TrackerProfile,
    existingProfiles: [TrackerProfile],
    servers: [ServerProfile],
    sessionDownloadDirsByServerID: [UUID: String] = [:]
  ) -> Result<TrackerProfile, TrackerProfileValidationError> {
    var sanitized = candidate
    sanitized.displayName = TrackerProfile.sanitizeDisplayName(candidate.displayName)
    guard !sanitized.displayName.isEmpty else {
      return .failure(.emptyDisplayName)
    }

    guard !sanitized.hostRules.isEmpty else {
      return .failure(.noHostRules)
    }

    var seenInProfile = Set<TrackerHostRule>()
    for rule in sanitized.hostRules {
      guard !rule.host.isEmpty else {
        return .failure(.invalidHostRule(.invalidHost("")))
      }
      if rule.matchKind == .domainSuffix && !TrackerHostRule.isValidSuffixHost(rule.host) {
        if TrackerHitAndRunOverride.isIPLiteral(rule.host) {
          return .failure(.invalidHostRule(.ipLiteralCannotUseSuffix(rule.host)))
        }
        return .failure(.invalidHostRule(.singleLabelCannotUseSuffix(rule.host)))
      }
      if !seenInProfile.insert(rule).inserted {
        return .failure(.duplicateHostInProfile(rule))
      }
    }

    for existing in existingProfiles where existing.id != sanitized.id {
      let existingRules = Set(existing.hostRules)
      for rule in sanitized.hostRules where existingRules.contains(rule) {
        return .failure(
          .duplicateHostOwnership(
            rule: rule,
            existingProfileID: existing.id,
            existingProfileName: existing.displayName
          )
        )
      }
    }

    if sanitized.unattendedRoutingEnabled {
      let destination = TrackerProfileResolver.resolveDestination(
        for: sanitized,
        servers: servers,
        sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
      )
      if !destination.canEnableUnattendedRouting {
        var reasons = sanitized.routingHoldReasons
        if destination.serverStatus.isMissing || destination.directoryStatus.isMissingPreset
          || !destination.serverStatus.isResolved
        {
          reasons.append(.unresolvedDestination)
        }
        return .failure(
          .unattendedRoutingBlocked(reasons: TrackerProfile.deduplicateHoldReasons(reasons))
        )
      }
    }

    return .success(sanitized)
  }
}

/// Resolves tracker hosts, destination health, and effective H&R rules for tracker profiles.
public enum TrackerProfileResolver: Sendable {
  /// Normalizes structured tracker URLs or hosts one entry at a time without free-form list
  /// splitting.
  static func normalizeStructuredHosts(_ rawInputs: [String]) -> [String] {
    var result: [String] = []
    var seen = Set<String>()
    for raw in rawInputs {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let normalized = TrackerHitAndRunOverride.normalizeHost(trimmed)
      guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
      result.append(normalized)
    }
    return result
  }

  /// Splits and normalizes raw hosts or announce URLs, stripping credentials, ports, and paths.
  public static func normalizeInputHosts(_ rawInputs: [String]) -> [String] {
    var result: [String] = []
    var seen = Set<String>()
    for raw in rawInputs {
      // Whitespace separates explicit list entries. A compact URL list may also use
      // commas, but a query or fragment can contain nested URLs that must stay opaque.
      let separated: String
      if raw.contains(",") || raw.contains(";") {
        separated = raw.replacingOccurrences(
          of: #"[,;](?=\s)"#, with: "\n", options: .regularExpression
        )
      } else {
        separated = raw
      }
      let parts = separated.split(whereSeparator: \.isNewline).flatMap { token -> [Substring] in
        guard token.contains(where: { "/?#@".contains($0) }) else {
          return token.split(whereSeparator: { $0 == "," || $0 == ";" })
        }
        guard token.contains(",") else { return [token] }
        return splitCompactList(token)
      }
      for part in parts {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let normalized = TrackerHitAndRunOverride.normalizeHost(trimmed)
        guard !normalized.isEmpty else { continue }
        if seen.insert(normalized).inserted {
          result.append(normalized)
        }
      }
    }
    return result
  }

  // Never derive tracker hosts from query strings, fragments or user information.
  // Compact bare-host entries are safe after an authority or a standard announce
  // endpoint. Arbitrary path components can contain credentials, including commas.
  private static func splitCompactList(_ token: Substring) -> [Substring] {
    var parts: [Substring] = []
    var start = token.startIndex
    for index in token.indices {
      let char = token[index]
      if char == "?" || char == "#" { break }
      guard char == "," else { continue }
      let next = token.index(after: index)
      let tail = token[next...]
      let candidate = tail.prefix { $0 != "," }
      let current = token[start..<index]
      let hostPart = TrackerHitAndRunOverride.hostInputWithoutScheme(String(current))
      let isURL = candidate.contains("://")
      let isHost =
        !candidate.contains(where: { "/?#@".contains($0) })
        && (candidate.contains(".") || candidate.contains(":"))
        && !TrackerHitAndRunOverride.normalizeHost(String(candidate)).isEmpty
      guard isURL || (isHost && (!hostPart.contains("/") || hostPart.hasSuffix("/announce")))
      else { continue }
      // A comma in userinfo may be followed by a host-shaped password component.
      if !isURL && !hostPart.contains("/")
        && tail.prefix(while: {
          !"/?#".contains($0)
        }).contains("@")
      {
        continue
      }
      parts.append(current)
      start = next
    }
    parts.append(token[start...])
    return parts
  }

  /// Resolves one or more raw tracker URLs or hosts against configured profiles.
  public static func resolve(
    rawTrackers: [String],
    profiles: [TrackerProfile],
    servers: [ServerProfile],
    hitAndRunPolicy: HitAndRunPolicy,
    sessionDownloadDirsByServerID: [UUID: String] = [:]
  ) -> TrackerResolutionResult {
    resolve(
      normalizedHosts: normalizeInputHosts(rawTrackers),
      profiles: profiles,
      servers: servers,
      hitAndRunPolicy: hitAndRunPolicy,
      sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
    )
  }

  static func resolve(
    normalizedHosts: [String],
    profiles: [TrackerProfile],
    servers: [ServerProfile],
    hitAndRunPolicy: HitAndRunPolicy,
    sessionDownloadDirsByServerID: [UUID: String] = [:]
  ) -> TrackerResolutionResult {
    guard !normalizedHosts.isEmpty, !profiles.isEmpty else {
      return .unmatched(normalizedHosts: normalizedHosts)
    }

    var bestMatchByProfileID: [UUID: (match: TrackerProfileMatch, priority: MatchPriority)] = [:]
    var orderedProfileIDs: [UUID] = []

    for (inputIndex, host) in normalizedHosts.enumerated() {
      guard let winner = bestRuleMatch(for: host, in: profiles) else { continue }
      let priority = MatchPriority(
        isExact: winner.rule.matchKind == .exact,
        suffixLength: winner.rule.matchKind == .domainSuffix ? winner.rule.host.count : Int.max,
        inputIndex: inputIndex
      )
      if let existing = bestMatchByProfileID[winner.profile.id] {
        if priority.isBetterThan(existing.priority) {
          let match = makeMatch(
            profile: winner.profile,
            matchedHost: host,
            trackerHosts: normalizedHosts,
            matchedRule: winner.rule,
            servers: servers,
            hitAndRunPolicy: hitAndRunPolicy,
            sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
          )
          bestMatchByProfileID[winner.profile.id] = (match, priority)
        }
      } else {
        let match = makeMatch(
          profile: winner.profile,
          matchedHost: host,
          trackerHosts: normalizedHosts,
          matchedRule: winner.rule,
          servers: servers,
          hitAndRunPolicy: hitAndRunPolicy,
          sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
        )
        bestMatchByProfileID[winner.profile.id] = (match, priority)
        orderedProfileIDs.append(winner.profile.id)
      }
    }

    guard !orderedProfileIDs.isEmpty else {
      return .unmatched(normalizedHosts: normalizedHosts)
    }

    let sortedMatches = orderedProfileIDs.compactMap { bestMatchByProfileID[$0] }
      .sorted { lhs, rhs in
        lhs.priority.isBetterThan(rhs.priority)
      }
      .map(\.match)

    if sortedMatches.count == 1, let onlyMatch = sortedMatches.first {
      return .matched(onlyMatch)
    }
    return .conflict(normalizedHosts: normalizedHosts, matches: sortedMatches)
  }

  /// Resolves a tracker profile's server and download directory preset health.
  public static func resolveDestination(
    for profile: TrackerProfile,
    servers: [ServerProfile],
    sessionDownloadDirsByServerID: [UUID: String] = [:]
  ) -> TrackerDestinationResolution {
    guard let serverID = profile.serverID else {
      return TrackerDestinationResolution(
        serverStatus: .unassigned,
        directoryStatus: profile.downloadDirectoryPreset.map {
          .missingPreset($0)
        } ?? .unavailableNoServer,
        holdReasons: profile.routingHoldReasons
      )
    }

    guard let server = servers.first(where: { $0.id == serverID }) else {
      return TrackerDestinationResolution(
        serverStatus: .missingServer(serverID),
        directoryStatus: .unavailableNoServer,
        holdReasons: profile.routingHoldReasons
      )
    }

    let knownDefault = sessionDownloadDirsByServerID[server.id].flatMap(
      DownloadDirectoryCatalog.normalizePath
    )

    guard let rawPreset = profile.downloadDirectoryPreset,
      let normalizedPreset = DownloadDirectoryCatalog.normalizePath(rawPreset)
    else {
      return TrackerDestinationResolution(
        serverStatus: .resolved(server),
        directoryStatus: .serverDefault(knownDefaultPath: knownDefault),
        holdReasons: profile.routingHoldReasons
      )
    }

    let savedPresets = Set(
      server.downloadDirPresets.compactMap(DownloadDirectoryCatalog.normalizePath)
    )
    let matchesSaved = savedPresets.contains(normalizedPreset)

    let directoryStatus: TrackerDestinationResolution.DirectoryStatus =
      matchesSaved
      ? .resolvedPreset(normalizedPreset)
      : .missingPreset(normalizedPreset)

    return TrackerDestinationResolution(
      serverStatus: .resolved(server),
      directoryStatus: directoryStatus,
      holdReasons: profile.routingHoldReasons
    )
  }

  /// Resolves the effective H&R rule and any alias protection conflicts for a tracker profile.
  public static func resolveHitAndRun(
    for profile: TrackerProfile,
    policy: HitAndRunPolicy,
    trackerHosts: [String]? = nil
  ) -> TrackerProfileHitAndRunResolution {
    let hosts = profile.hostRules.map(\.host).filter { !$0.isEmpty }
    let matchedOverrides = matchingOverrides(for: hosts, in: policy.trackerOverrides)
    let linkedOverride: TrackerHitAndRunOverride?
    let missingLinkedID: UUID?
    if let linkedID = profile.linkedHitAndRunOverrideID {
      if let found = policy.trackerOverrides.first(where: { $0.id == linkedID }) {
        linkedOverride = found
        missingLinkedID = nil
      } else {
        linkedOverride = nil
        missingLinkedID = linkedID
      }
    } else {
      linkedOverride = nil
      missingLinkedID = nil
    }

    var conflicts: [TrackerAliasHitAndRunConflict] = []
    if let linkedOverride {
      for override in matchedOverrides where override.id != linkedOverride.id {
        let relaxes = linkedOverride.rule.couldRelaxProtection(comparedTo: override.rule)
        if relaxes || override.rule != linkedOverride.rule {
          conflicts.append(
            TrackerAliasHitAndRunConflict(
              aliasHost: override.trackerHost,
              existingOverride: override,
              candidateRule: linkedOverride.rule,
              wouldRelaxProtection: relaxes
            )
          )
        }
      }
    } else if matchedOverrides.count > 1 {
      let primary = matchedOverrides[0]
      for other in matchedOverrides.dropFirst() {
        let relaxes = primary.rule.couldRelaxProtection(comparedTo: other.rule)
        let reverseRelaxes = other.rule.couldRelaxProtection(comparedTo: primary.rule)
        if relaxes || reverseRelaxes || other.rule != primary.rule {
          conflicts.append(
            TrackerAliasHitAndRunConflict(
              aliasHost: other.trackerHost,
              existingOverride: other,
              candidateRule: primary.rule,
              wouldRelaxProtection: relaxes
            )
          )
        }
      }
    }

    let defaultRuleConflict: HitAndRunRule?
    if let linkedOverride,
      policy.defaultRule.hasActiveTargets,
      linkedOverride.rule.couldRelaxProtection(comparedTo: policy.defaultRule)
    {
      defaultRuleConflict = policy.defaultRule
    } else {
      defaultRuleConflict = nil
    }

    if !policy.isEnabled {
      return TrackerProfileHitAndRunResolution(
        effectiveRule: nil,
        source: .policyDisabled,
        missingLinkedOverrideID: missingLinkedID,
        matchedAliasOverrides: matchedOverrides,
        aliasProtectionConflicts: conflicts,
        defaultRuleConflict: nil
      )
    }

    // Show the primary rule in the editor and the actual torrent hosts in preview.
    // Alias warnings describe the whole profile, but do not decide a host's rule.
    let previewHosts = trackerHosts ?? Array(hosts.prefix(1))
    if let direct = policy.matchedOverride(for: previewHosts) {
      return TrackerProfileHitAndRunResolution(
        effectiveRule: direct.rule.hasActiveTargets ? direct.rule : nil,
        source: .matchedHostOverride(direct),
        missingLinkedOverrideID: missingLinkedID,
        matchedAliasOverrides: matchedOverrides,
        aliasProtectionConflicts: conflicts,
        defaultRuleConflict: defaultRuleConflict
      )
    }

    if let linkedOverride, defaultRuleConflict == nil {
      return TrackerProfileHitAndRunResolution(
        effectiveRule: linkedOverride.rule.hasActiveTargets ? linkedOverride.rule : nil,
        source: .linkedOverride(linkedOverride),
        missingLinkedOverrideID: nil,
        matchedAliasOverrides: matchedOverrides,
        aliasProtectionConflicts: conflicts
      )
    }

    if policy.defaultRule.hasActiveTargets {
      let source: TrackerProfileHitAndRunResolution.Source
      if policy.privateTorrentsOnly, let linkedOverride {
        source = .privateDefaultWithPublicLink(policy.defaultRule, linkedOverride)
      } else {
        source = .defaultRule(policy.defaultRule, privateTorrentsOnly: policy.privateTorrentsOnly)
      }
      return TrackerProfileHitAndRunResolution(
        effectiveRule: policy.defaultRule,
        source: source,
        missingLinkedOverrideID: missingLinkedID,
        matchedAliasOverrides: matchedOverrides,
        aliasProtectionConflicts: conflicts,
        defaultRuleConflict: defaultRuleConflict
      )
    }

    return TrackerProfileHitAndRunResolution(
      effectiveRule: nil,
      source: .unconfigured,
      missingLinkedOverrideID: missingLinkedID,
      matchedAliasOverrides: [],
      aliasProtectionConflicts: conflicts
    )
  }

  private struct MatchPriority {
    let isExact: Bool
    let suffixLength: Int
    let inputIndex: Int

    func isBetterThan(_ other: MatchPriority) -> Bool {
      if isExact != other.isExact {
        return isExact
      }
      if !isExact && suffixLength != other.suffixLength {
        return suffixLength > other.suffixLength
      }
      return inputIndex < other.inputIndex
    }
  }

  private static func bestRuleMatch(
    for normalizedHost: String,
    in profiles: [TrackerProfile]
  ) -> (profile: TrackerProfile, rule: TrackerHostRule)? {
    var bestSuffix: (profile: TrackerProfile, rule: TrackerHostRule, length: Int)?
    for profile in profiles {
      for rule in profile.hostRules where rule.matches(normalizedHost: normalizedHost) {
        if rule.matchKind == .exact {
          return (profile, rule)
        }
        if bestSuffix == nil || rule.host.count > (bestSuffix?.length ?? 0) {
          bestSuffix = (profile, rule, rule.host.count)
        }
      }
    }
    if let bestSuffix {
      return (bestSuffix.profile, bestSuffix.rule)
    }
    return nil
  }

  private static func makeMatch(
    profile: TrackerProfile,
    matchedHost: String,
    trackerHosts: [String],
    matchedRule: TrackerHostRule,
    servers: [ServerProfile],
    hitAndRunPolicy: HitAndRunPolicy,
    sessionDownloadDirsByServerID: [UUID: String]
  ) -> TrackerProfileMatch {
    TrackerProfileMatch(
      profile: profile,
      matchedHost: matchedHost,
      matchedRule: matchedRule,
      destination: resolveDestination(
        for: profile,
        servers: servers,
        sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
      ),
      hitAndRun: resolveHitAndRun(for: profile, policy: hitAndRunPolicy, trackerHosts: trackerHosts)
    )
  }

  private static func matchingOverrides(
    for normalizedHosts: [String],
    in overrides: [TrackerHitAndRunOverride]
  ) -> [TrackerHitAndRunOverride] {
    guard !normalizedHosts.isEmpty, !overrides.isEmpty else { return [] }
    let validOverrides = overrides.filter { !$0.trackerHost.isEmpty }
    guard !validOverrides.isEmpty else { return [] }

    var result: [TrackerHitAndRunOverride] = []
    var seenIDs = Set<UUID>()

    for host in normalizedHosts {
      for override in validOverrides where !seenIDs.contains(override.id) {
        let exactMatch = override.trackerHost == host
        let suffixMatch =
          !TrackerHitAndRunOverride.isIPLiteral(host)
          && TrackerHostRule.isValidSuffixHost(override.trackerHost)
          && host.hasSuffix(".\(override.trackerHost)")
        if exactMatch || suffixMatch {
          seenIDs.insert(override.id)
          result.append(override)
        }
      }
    }
    return result
  }
}
