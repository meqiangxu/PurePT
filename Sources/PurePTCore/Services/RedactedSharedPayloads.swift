import Foundation

/// Centralized redaction helpers for logs, diagnostics, errors, and cross-process previews.
public enum SafetyRedactor: Sendable {
  private static let unreservedQueryAllowed: CharacterSet = {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return allowed
  }()

  /// Redacts explicit secrets, URLs, passkeys, cookies, and control chars for single-line logs.
  public static func redactForLog(_ text: String, secrets: [String] = []) -> String {
    DiagnosticsSanitizer.sanitizeSingleLine(redactText(text, secrets: secrets))
  }

  /// Redacts explicit secrets, userinfo, passkeys, and sensitive path segments from a tracker URL.
  public static func redactTrackerURL(_ rawURL: String, secrets: [String] = []) -> String {
    scrubExplicitSecrets(SensitiveTextRedactor.redactTrackerURL(rawURL), secrets: secrets)
  }

  /// Extracts and redacts a user-visible description from any thrown error.
  public static func redactError(_ error: Error, secrets: [String] = []) -> String {
    let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return redactText(rawDetail, secrets: secrets)
  }

  // Parse URLs and field names before a password such as "pass" can rewrite "passkey".
  static func redactText(_ text: String, secrets: [String]) -> String {
    scrubExplicitSecrets(SensitiveTextRedactor.redactSensitiveText(text), secrets: secrets)
  }

  // Display names are untrusted metadata. Keep URLs out of shared title fields,
  // even when a magnet's display name is itself a download link.
  static func sharedTitle(_ name: String, secrets: [String] = []) -> String {
    let decoded = name.removingPercentEncoding ?? name
    guard !decoded.contains("://"), !decoded.lowercased().contains("magnet:?") else {
      return ""
    }
    return redactText(
      SensitiveTextRedactor.redactTorrentSourceName(name, isTransferTitle: true),
      secrets: secrets)
  }

  /// Keep ordinary transfer titles such as "Basic Mathematics" distinguishable.
  static func redactTransferTitle(_ name: String, secrets: [String]) -> String {
    let title = SensitiveTextRedactor.redactTorrentSourceName(name, isTransferTitle: true)
    // Previews may be checked again. Do not expand a password inside its own mask.
    let mask = secrets.contains { !$0.isEmpty && "REDACTED".contains($0) } ? "•••" : "REDACTED"
    return scrubExplicitSecrets(title, secrets: secrets, replacement: mask)
  }

  private static func scrubExplicitSecrets(
    _ text: String, secrets: [String], replacement: String = "REDACTED"
  ) -> String {
    var sanitized = text
    for secret in secrets where !secret.isEmpty {
      sanitized = sanitized.replacingOccurrences(of: secret, with: replacement)
      if let fullyEncoded = secret.addingPercentEncoding(
        withAllowedCharacters: unreservedQueryAllowed
      ), fullyEncoded != secret {
        sanitized = sanitized.replacingOccurrences(
          of: fullyEncoded,
          with: replacement,
          options: .caseInsensitive
        )
      }
      if let queryEncoded = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
        queryEncoded != secret
      {
        sanitized = sanitized.replacingOccurrences(
          of: queryEncoded,
          with: replacement,
          options: .caseInsensitive
        )
      }
    }
    return sanitized
  }
}

/// Allowlisted server summary safe to share across app extensions without credentials.
public struct RedactedCrossProcessServerSummary: Codable, Equatable, Hashable, Sendable {
  /// Stable server profile identifier.
  public let id: UUID
  /// Redacted display name of the server.
  public let name: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Strictly redacted RPC/API endpoint string.
  public let redactedEndpoint: String
  /// Redacted remote download directory presets.
  public let redactedDownloadDirPresets: [String]
  /// Whether PT Safe Mode was explicitly verified disabled on this server.
  public let isPTSafeVerified: Bool
  /// Localized concise PT Safe Mode badge label.
  public let ptSafeBadgeTitle: String

  /// Creates an allowlisted cross-process server summary.
  public init(
    id: UUID,
    name: String,
    engine: EngineKind,
    redactedEndpoint: String,
    redactedDownloadDirPresets: [String],
    isPTSafeVerified: Bool,
    ptSafeBadgeTitle: String
  ) {
    self.id = id
    self.name = name
    self.engine = engine
    self.redactedEndpoint = redactedEndpoint
    self.redactedDownloadDirPresets = redactedDownloadDirPresets
    self.isPTSafeVerified = isPTSafeVerified
    self.ptSafeBadgeTitle = ptSafeBadgeTitle
  }

  /// Builds a credential-free summary from a profile and its current PT Safe Mode assessment.
  public static func from(
    profile: ServerProfile,
    ptSafeAssessment: PTSafeModeAssessment
  ) -> RedactedCrossProcessServerSummary {
    let secrets = [profile.password]
    let safeName = SafetyRedactor.redactText(profile.name, secrets: secrets)
    let safeEndpoint = SafetyRedactor.redactText(
      profile.redactedRPCEndpoint,
      secrets: secrets
    )
    let safePresets = profile.downloadDirPresets.map {
      SafetyRedactor.redactText($0, secrets: secrets)
    }
    return RedactedCrossProcessServerSummary(
      id: profile.id,
      name: safeName,
      engine: profile.engine,
      redactedEndpoint: safeEndpoint,
      redactedDownloadDirPresets: safePresets,
      isPTSafeVerified: ptSafeAssessment.isVerified,
      ptSafeBadgeTitle: ptSafeAssessment.badgeTitle
    )
  }
}

/// Allowlisted import preview payload safe for manual and Share Extension handoffs.
public struct RedactedSharedImportPayload: Codable, Equatable, Hashable, Sendable {
  /// Entry point that constructed this preview.
  public let entryPoint: SafetyEntryPoint
  /// Target server profile identifier.
  public let serverID: UUID
  /// Redacted display name of the target server.
  public let serverName: String
  /// Target daemon engine kind.
  public let engine: EngineKind
  /// Strictly redacted target server endpoint.
  public let redactedEndpoint: String
  /// Redacted display title for the torrent or magnet link.
  public let redactedTitle: String
  /// Optional redacted remote destination directory.
  public let redactedDestinationDir: String?
  /// Normalized tracker hostnames extracted without passkeys or query parameters.
  public let trackerHosts: [String]
  /// Strictly redacted announce URLs.
  public let redactedAnnounceURLs: [String]
  /// Optional redacted magnet or remote URL source string.
  public let redactedSourceURI: String?
  /// Whether the torrent is private (`nil` when magnet metadata is unavailable).
  public let isPrivate: Bool?
  /// File count when metadata is available.
  public let fileCount: Int?
  /// Total payload byte size when metadata is available.
  public let totalSizeBytes: Int64?
  /// Human-readable summary of the matching local H&R rule, if any.
  public let hitAndRunRuleSummary: String?
  /// Localized concise PT Safe Mode badge label.
  public let ptSafeBadgeTitle: String
  /// Whether PT Safe Mode is verified disabled on the target server.
  public let isPTSafeVerified: Bool

  /// Creates an allowlisted redacted import preview payload.
  public init(
    entryPoint: SafetyEntryPoint,
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    redactedEndpoint: String,
    redactedTitle: String,
    redactedDestinationDir: String?,
    trackerHosts: [String],
    redactedAnnounceURLs: [String],
    redactedSourceURI: String?,
    isPrivate: Bool?,
    fileCount: Int?,
    totalSizeBytes: Int64?,
    hitAndRunRuleSummary: String?,
    ptSafeBadgeTitle: String,
    isPTSafeVerified: Bool
  ) {
    self.entryPoint = entryPoint
    self.serverID = serverID
    self.serverName = serverName
    self.engine = engine
    self.redactedEndpoint = redactedEndpoint
    self.redactedTitle = redactedTitle
    self.redactedDestinationDir = redactedDestinationDir
    self.trackerHosts = trackerHosts
    self.redactedAnnounceURLs = redactedAnnounceURLs
    self.redactedSourceURI = redactedSourceURI
    self.isPrivate = isPrivate
    self.fileCount = fileCount
    self.totalSizeBytes = totalSizeBytes
    self.hitAndRunRuleSummary = hitAndRunRuleSummary
    self.ptSafeBadgeTitle = ptSafeBadgeTitle
    self.isPTSafeVerified = isPTSafeVerified
  }

  /// Builds a redacted import preview payload from a validated source and policy snapshot.
  public static func from(
    source: SafetyImportSource,
    profile: ServerProfile,
    destinationDir: String?,
    entryPoint: SafetyEntryPoint,
    ptSafeAssessment: PTSafeModeAssessment,
    hitAndRunPolicy: HitAndRunPolicy
  ) -> RedactedSharedImportPayload {
    let secrets = [profile.password]
    let safeServerName = SafetyRedactor.redactText(profile.name, secrets: secrets)
    let safeEndpoint = SafetyRedactor.redactText(
      profile.redactedRPCEndpoint,
      secrets: secrets
    )
    let safeDestination = destinationDir.flatMap { raw -> String? in
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      return SafetyRedactor.redactText(trimmed, secrets: secrets)
    }

    let extracted = extractSourceDetails(source, secrets: secrets)
    let matchedRule = predictHitAndRunRule(
      trackerHosts: extracted.trackerHosts,
      isPrivate: extracted.isPrivate,
      policy: hitAndRunPolicy
    )

    return RedactedSharedImportPayload(
      entryPoint: entryPoint,
      serverID: profile.id,
      serverName: safeServerName,
      engine: profile.engine,
      redactedEndpoint: safeEndpoint,
      redactedTitle: extracted.redactedTitle,
      redactedDestinationDir: safeDestination,
      trackerHosts: extracted.trackerHosts,
      redactedAnnounceURLs: extracted.redactedAnnounceURLs,
      redactedSourceURI: extracted.redactedSourceURI,
      isPrivate: extracted.isPrivate,
      fileCount: extracted.fileCount,
      totalSizeBytes: extracted.totalSizeBytes,
      hitAndRunRuleSummary: matchedRule.rule?.summaryLabel,
      ptSafeBadgeTitle: ptSafeAssessment.badgeTitle,
      isPTSafeVerified: ptSafeAssessment.isVerified
    )
  }

  static func predictHitAndRunRule(
    trackerHosts: [String],
    isPrivate: Bool?,
    policy: HitAndRunPolicy
  ) -> (rule: HitAndRunRule?, matchedHost: String?) {
    guard policy.isEnabled else { return (nil, nil) }
    if let override = policy.matchedOverride(for: trackerHosts) {
      return override.rule.hasActiveTargets ? (override.rule, override.trackerHost) : (nil, nil)
    }
    let privateOrUnknown = isPrivate ?? true
    if policy.privateTorrentsOnly && !privateOrUnknown {
      return (nil, nil)
    }
    guard policy.defaultRule.hasActiveTargets else { return (nil, nil) }
    return (policy.defaultRule, nil)
  }

  static func extractTrackerHosts(from rawURLs: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for rawURL in rawURLs {
      let host = TrackerHitAndRunOverride.normalizeHost(rawURL)
      if !host.isEmpty && seen.insert(host).inserted {
        result.append(host)
      }
    }
    return result
  }

  private struct ExtractedSourceDetails {
    let redactedTitle: String
    let trackerHosts: [String]
    let redactedAnnounceURLs: [String]
    let redactedSourceURI: String?
    let isPrivate: Bool?
    let fileCount: Int?
    let totalSizeBytes: Int64?
  }

  /// Keeps only the origin because paths, queries and fragments may embed other URLs.
  private static func previewOrigin(_ raw: String, secrets: [String]) -> String? {
    guard let url = URLComponents(string: raw), let scheme = url.scheme?.lowercased(),
      TrackerURLValidator.supportedSchemes.contains(scheme), let host = url.host, !host.isEmpty
    else { return nil }
    var origin = URLComponents()
    origin.scheme = scheme
    origin.host = host
    origin.port = url.port
    return origin.string.map { SafetyRedactor.redactText($0, secrets: secrets) }
  }

  private static func extractSourceDetails(
    _ source: SafetyImportSource,
    secrets: [String]
  ) -> ExtractedSourceDetails {
    switch source {
    case .torrentFile(let metadata):
      let rawAnnounces = metadata.announceURL.map { [$0] } ?? []
      let trackerHosts = extractTrackerHosts(
        from: (metadata.trackerHost.map { [$0] } ?? []) + rawAnnounces + metadata.trackerHosts
      )
      let redactedAnnounces = rawAnnounces.compactMap { previewOrigin($0, secrets: secrets) }
      let safeTitle = SafetyRedactor.sharedTitle(metadata.name, secrets: secrets)
      return ExtractedSourceDetails(
        redactedTitle: safeTitle.isEmpty ? L10n.string("Untitled Torrent") : safeTitle,
        trackerHosts: trackerHosts,
        redactedAnnounceURLs: redactedAnnounces,
        redactedSourceURI: nil,
        isPrivate: metadata.isPrivate,
        fileCount: metadata.fileCount,
        totalSizeBytes: metadata.hasKnownFileLayout ? metadata.totalSize : nil
      )

    case .magnetURI(let rawURI):
      let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
      let rawTrackers = extractMagnetTrackers(from: trimmed)
      let trackerHosts = extractTrackerHosts(from: rawTrackers)
      let redactedAnnounces = rawTrackers.compactMap { previewOrigin($0, secrets: secrets) }
      let rawName = extractMagnetDisplayName(from: trimmed) ?? L10n.string("Magnet Transfer")
      let safeTitle = SafetyRedactor.sharedTitle(rawName, secrets: secrets)
      // Titles and hosts have dedicated fields. Only share the validated topic from a magnet.
      let safeURI = MagnetLinkParser.parse(trimmed).map { parsed in
        let prefix = parsed.infoHash.count == 64 ? "urn:btmh:1220" : "urn:btih:"
        return SafetyRedactor.redactTrackerURL(
          "magnet:?xt=\(prefix)\(parsed.infoHash)", secrets: secrets)
      }
      return ExtractedSourceDetails(
        redactedTitle: safeTitle.isEmpty ? L10n.string("Magnet Transfer") : safeTitle,
        trackerHosts: trackerHosts,
        redactedAnnounceURLs: redactedAnnounces,
        redactedSourceURI: safeURI,
        isPrivate: nil,
        fileCount: nil,
        totalSizeBytes: nil
      )

    case .remoteURL(let rawURL):
      let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
      let trackerHosts = extractTrackerHosts(from: [trimmed])
      let safeURI = previewOrigin(trimmed, secrets: secrets) ?? ""
      return ExtractedSourceDetails(
        redactedTitle: safeURI.isEmpty ? L10n.string("Remote Torrent") : safeURI,
        trackerHosts: trackerHosts,
        redactedAnnounceURLs: safeURI.isEmpty ? [] : [safeURI],
        redactedSourceURI: safeURI.isEmpty ? nil : safeURI,
        isPrivate: nil,
        fileCount: nil,
        totalSizeBytes: nil
      )
    }
  }

  private static func extractMagnetTrackers(from magnetURI: String) -> [String] {
    guard let components = URLComponents(string: magnetURI),
      let items = components.queryItems
    else {
      return []
    }
    return items.compactMap { item in
      let name = item.name.lowercased()
      guard name == "tr" || name.hasPrefix("tr."),
        let value = item.value,
        !value.isEmpty
      else {
        return nil
      }
      return value
    }
  }

  private static func extractMagnetDisplayName(from magnetURI: String) -> String? {
    guard let components = URLComponents(string: magnetURI),
      let items = components.queryItems
    else {
      return nil
    }
    for item in items.reversed() where item.name.lowercased() == "dn" {
      if let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
        return value
      }
    }
    return nil
  }
}

/// Allowlisted per-transfer safety preview safe for widgets, Shortcuts, and share sheets.
public struct RedactedTransferSafetyPreview: Codable, Equatable, Hashable, Sendable {
  /// Canonical torrent identifier.
  public let id: TorrentID
  /// Redacted display name of the torrent.
  public let redactedName: String
  /// Normalized primary tracker host, if available.
  public let primaryTrackerHost: String?
  /// Redacted error message, if any.
  public let redactedErrorMessage: String?
  /// Canonical H&R status string (`notApplicable`, `pendingCompletion`, `protected`, `satisfied`).
  public let hitAndRunStatus: String
  /// Compact localized H&R badge text.
  public let compactHitAndRunBadge: String
  /// Detailed localized H&R description.
  public let detailedHitAndRunSummary: String
  /// Remaining seeding seconds required to clear H&R duration target.
  public let remainingSeedSeconds: Int64
  /// Remaining ratio delta required to clear H&R ratio target.
  public let remainingRatio: Double
  /// True when removing this torrent should display an H&R warning.
  public let requiresRemovalWarning: Bool

  /// Creates a redacted transfer safety preview.
  public init(
    id: TorrentID,
    redactedName: String,
    primaryTrackerHost: String?,
    redactedErrorMessage: String?,
    hitAndRunStatus: String,
    compactHitAndRunBadge: String,
    detailedHitAndRunSummary: String,
    remainingSeedSeconds: Int64,
    remainingRatio: Double,
    requiresRemovalWarning: Bool
  ) {
    self.id = id
    self.redactedName = redactedName
    self.primaryTrackerHost = primaryTrackerHost
    self.redactedErrorMessage = redactedErrorMessage
    self.hitAndRunStatus = hitAndRunStatus
    self.compactHitAndRunBadge = compactHitAndRunBadge
    self.detailedHitAndRunSummary = detailedHitAndRunSummary
    self.remainingSeedSeconds = remainingSeedSeconds
    self.remainingRatio = remainingRatio
    self.requiresRemovalWarning = requiresRemovalWarning
  }

  /// Builds a strictly redacted safety preview for `torrent` under `policy`.
  public static func from(
    torrent: Torrent,
    policy: HitAndRunPolicy
  ) -> RedactedTransferSafetyPreview {
    let evaluation = policy.evaluate(for: torrent)
    let statusName: String
    switch evaluation.status {
    case .notApplicable: statusName = "notApplicable"
    case .pendingCompletion: statusName = "pendingCompletion"
    case .protected: statusName = "protected"
    case .satisfied: statusName = "satisfied"
    }
    let safeName = SafetyRedactor.sharedTitle(torrent.name)
    let safeError = torrent.displayErrorMessage.map {
      SensitiveTextRedactor.redactSensitiveText($0)
    }
    let cleared = evaluation.status == .satisfied
    return RedactedTransferSafetyPreview(
      id: torrent.id,
      redactedName: safeName.isEmpty ? L10n.string("Untitled Torrent") : safeName,
      primaryTrackerHost: torrent.primaryTrackerHost,
      redactedErrorMessage: safeError,
      hitAndRunStatus: statusName,
      compactHitAndRunBadge: cleared ? L10n.string("H&R Cleared") : evaluation.compactBadgeLabel,
      detailedHitAndRunSummary: cleared
        ? evaluation.tooltipText : evaluation.detailedRemainingDescription,
      remainingSeedSeconds: cleared ? 0 : evaluation.remainingSeedSeconds,
      remainingRatio: cleared ? 0 : evaluation.remainingRatio,
      requiresRemovalWarning: evaluation.requiresRemovalWarning
    )
  }
}
