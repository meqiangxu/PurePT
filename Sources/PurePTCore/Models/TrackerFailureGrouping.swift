import Foundation

/// Classified root cause for a persistent tracker or task error.
public enum TrackerFailureCause: String, Codable, CaseIterable, Identifiable, Sendable {
  /// Tracker explicitly reported the torrent is unregistered, deleted, trumped, or nuked.
  case explicitRemoval = "explicit_removal"
  /// Tracker rejected the passkey or account credentials.
  case passkeyOrAuthRejection = "passkey_or_auth"
  /// Tracker blocked the torrent client version or peer signature.
  case clientRejection = "client_rejection"
  /// Temporary network timeout, 5xx outage, invalid response, or rate limit.
  case temporaryTransportFailure = "temporary_transport"
  /// Local storage or file data error prevented normal seeding or downloading.
  case missingLocalData = "missing_local_data"
  /// Site policy, slot limit, or duplicate session restriction.
  case policyOrLimit = "policy_or_limit"
  /// Error could not be matched to a known category.
  case unknown

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Whether multiple affected tasks on one site indicate a shared site outage.
  public var isOutageEligible: Bool {
    switch self {
    case .temporaryTransportFailure, .passkeyOrAuthRejection, .clientRejection:
      return true
    case .explicitRemoval, .missingLocalData, .policyOrLimit, .unknown:
      return false
    }
  }

  /// Whether this cause can qualify a torrent for removal review when no healthy tracker exists.
  public var canQualifyForRemovalReview: Bool {
    self == .explicitRemoval
  }

  /// Localized display label for this failure cause.
  public var localizedTitle: String {
    switch self {
    case .explicitRemoval:
      return L10n.string("Explicitly Removed by Tracker")
    case .passkeyOrAuthRejection:
      return L10n.string("Passkey or Account Rejected")
    case .clientRejection:
      return L10n.string("Client Rejected")
    case .temporaryTransportFailure:
      return L10n.string("Temporary Transport Failure")
    case .missingLocalData:
      return L10n.string("Missing Local Data")
    case .policyOrLimit:
      return L10n.string("Site Policy or Limit")
    case .unknown:
      return L10n.string("Unknown Error")
    }
  }

  /// Classifies a dictionary diagnosis or raw torrent error code into a failure cause.
  public static func classify(
    diagnosis: TrackerErrorDiagnosis?,
    torrentErrorCode: Int
  ) -> TrackerFailureCause {
    if let diagnosis {
      switch diagnosis.entryID {
      case "unregistered_torrent":
        return .explicitRemoval
      case "passkey_invalid":
        return .passkeyOrAuthRejection
      case "client_not_whitelisted":
        return .clientRejection
      case "local_storage_error":
        return .missingLocalData
      case "tracker_timeout_or_unreachable",
        "tracker_http_5xx",
        "tracker_invalid_response",
        "ip_or_port_limit",
        "duplicate_announce":
        return .temporaryTransportFailure
      case "duplicate_peer_session",
        "slot_or_hnr_limit",
        "snatch_or_class_limit":
        return .policyOrLimit
      default:
        break
      }

      switch diagnosis.category {
      case "auth":
        return .passkeyOrAuthRejection
      case "client":
        return .clientRejection
      case "local":
        return .missingLocalData
      case "server", "network", "rate":
        return .temporaryTransportFailure
      case "policy":
        return .policyOrLimit
      default:
        break
      }
    }

    if torrentErrorCode == 3 {
      return .missingLocalData
    }
    return .unknown
  }
}

/// Distinguishes a shared site outage from isolated per-task exceptions.
public enum TrackerFailureIncidentKind: String, Codable, Equatable, Hashable, Sendable {
  /// Multiple tasks on the same server and site share an outage-eligible failure.
  case siteOutage = "site_outage"
  /// Single task or non-outage failure that should be handled individually.
  case perTaskException = "per_task_exception"

  /// Localized badge label for this incident kind.
  public var localizedLabel: String {
    switch self {
    case .siteOutage:
      return L10n.string("Site Outage")
    case .perTaskException:
      return L10n.string("Per-Task Exception")
    }
  }
}

/// Recommended follow-up action for a grouped tracker failure.
public enum TrackerFailureAction: String, Codable, Equatable, Hashable, Sendable {
  /// Reannounce affected tasks while respecting per-torrent cooldown limits.
  case retryWithCooldown = "retry_with_cooldown"
  /// Open the existing batch tracker replacement sheet to update announce URLs.
  case openTrackerReplaceSheet = "open_tracker_replace_sheet"
  /// Review eligible explicitly removed tasks for safe task-only removal.
  case reviewRemovalCandidates = "review_removal_candidates"
  /// Inspect missing local payload files on disk.
  case inspectLocalData = "inspect_local_data"
  /// Review tracker site policy or account limits.
  case checkSitePolicy = "check_site_policy"

  /// Localized button label for this action.
  public var localizedLabel: String {
    switch self {
    case .retryWithCooldown:
      return L10n.string("Retry (Cooldown-Aware)")
    case .openTrackerReplaceSheet:
      return L10n.string("Replace Tracker URL")
    case .reviewRemovalCandidates:
      return L10n.string("Review Removal Candidates")
    case .inspectLocalData:
      return L10n.string("Inspect Local Data")
    case .checkSitePolicy:
      return L10n.string("Check Site Policy")
    }
  }
}

/// Composite key grouping persistent tracker failures by server, site, and cause.
public struct TrackerFailureGroupKey: Codable, Equatable, Hashable, Sendable {
  /// Owning server profile identifier.
  public let serverID: UUID
  /// Normalized lowercase tracker host representing the site.
  public let site: String
  /// Classified failure cause.
  public let cause: TrackerFailureCause

  /// Creates a group key with a normalized lowercase site identifier.
  public init(serverID: UUID, site: String, cause: TrackerFailureCause) {
    self.serverID = serverID
    let trimmed = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    self.site = trimmed.isEmpty ? "unknown" : trimmed
    self.cause = cause
  }
}

/// Snapshot input representing one torrent on one server for failure classification.
public struct TrackerFailureTaskInput: Equatable, Sendable {
  /// Owning server profile identifier.
  public let serverID: UUID
  /// Display name of the owning server profile.
  public let serverName: String
  /// Live torrent snapshot.
  public let torrent: Torrent
  /// Time when this snapshot was observed.
  public let observedAt: Date

  /// Creates a tracker failure task input.
  public init(
    serverID: UUID,
    serverName: String,
    torrent: Torrent,
    observedAt: Date
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.torrent = torrent
    self.observedAt = observedAt
  }
}

/// Persistent failure evidence tracked for a single torrent inside a failure group.
public struct TrackerFailureTaskRecord: Identifiable, Equatable, Sendable {
  /// Composite key identifying this task within its server and failure group.
  public struct ID: Hashable, Sendable {
    /// Owning server profile identifier.
    public let serverID: UUID
    /// Canonical torrent identifier.
    public let torrentID: TorrentID
    /// Normalized failing tracker site host.
    public let site: String
    /// Classified failure cause.
    public let cause: TrackerFailureCause

    /// Creates a task failure identifier.
    public init(
      serverID: UUID,
      torrentID: TorrentID,
      site: String,
      cause: TrackerFailureCause
    ) {
      self.serverID = serverID
      self.torrentID = torrentID
      self.site = site
      self.cause = cause
    }
  }

  /// Stable identifier for this task failure record.
  public let id: ID
  /// Owning server profile identifier.
  public let serverID: UUID
  /// Redacted owning server profile name.
  public let serverName: String
  /// Canonical torrent identifier.
  public let torrentID: TorrentID
  /// Redacted torrent display name.
  public let torrentName: String
  /// Normalized failing site host.
  public let site: String
  /// Classified failure cause.
  public let cause: TrackerFailureCause
  /// First time this task failure was observed continuously.
  public let firstObservedAt: Date
  /// Most recent time this task failure was observed.
  public let lastObservedAt: Date
  /// Most recent known successful announce time for this site on this task.
  public let lastSucceededAt: Date?
  /// Redacted error evidence message.
  public let redactedEvidence: String
  /// Matched dictionary entry identifier, if any.
  public let dictionaryEntryID: String?
  /// True when another tracker on this torrent announced successfully.
  public let hasHealthyTracker: Bool
  /// True when this torrent is explicitly removed and has no healthy alternate tracker.
  public var isRemovalCandidateEligible: Bool {
    cause.canQualifyForRemovalReview && !hasHealthyTracker
  }

  /// Creates a tracker failure task record.
  public init(
    serverID: UUID,
    serverName: String,
    torrentID: TorrentID,
    torrentName: String,
    site: String,
    cause: TrackerFailureCause,
    firstObservedAt: Date,
    lastObservedAt: Date,
    lastSucceededAt: Date?,
    redactedEvidence: String,
    dictionaryEntryID: String?,
    hasHealthyTracker: Bool
  ) {
    self.id = ID(serverID: serverID, torrentID: torrentID, site: site, cause: cause)
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.torrentID = torrentID
    self.torrentName = SensitiveTextRedactor.redactSensitiveText(torrentName)
    self.site = site
    self.cause = cause
    self.firstObservedAt = firstObservedAt
    self.lastObservedAt = lastObservedAt
    self.lastSucceededAt = lastSucceededAt
    self.redactedEvidence = SensitiveTextRedactor.redactSensitiveText(redactedEvidence)
    self.dictionaryEntryID = dictionaryEntryID
    self.hasHealthyTracker = hasHealthyTracker
  }
}

/// Grouped persistent tracker failure incident across affected tasks on one server and site.
public struct TrackerFailureGroup: Identifiable, Equatable, Sendable {
  /// Stable group identifier composed of server, site, and cause.
  public let id: TrackerFailureGroupKey
  /// Owning server profile identifier.
  public let serverID: UUID
  /// Redacted owning server profile name.
  public let serverName: String
  /// Normalized tracker host representing the site.
  public let site: String
  /// Classified failure cause shared by all tasks in this group.
  public let cause: TrackerFailureCause
  /// Site outage versus per-task exception classification.
  public let incidentKind: TrackerFailureIncidentKind
  /// Earliest observation timestamp across active tasks in this group.
  public let firstObservedAt: Date
  /// Latest observation timestamp across active tasks in this group.
  public let lastObservedAt: Date
  /// Latest known successful announce timestamp for this site across tasks.
  public let lastSucceededAt: Date?
  /// Number of unique torrents currently affected by this group.
  public let affectedCount: Int
  /// Redacted representative error evidence for display.
  public let redactedEvidence: String
  /// Ordered recommended actions for resolving this group.
  public let recommendedActions: [TrackerFailureAction]
  /// Active failing tasks belonging to this group.
  public let tasks: [TrackerFailureTaskRecord]

  /// Tasks in this group eligible for task-only removal candidate review.
  public var removalCandidateTasks: [TrackerFailureTaskRecord] {
    tasks.filter(\.isRemovalCandidateEligible)
  }

  /// Creates a grouped tracker failure incident.
  public init(
    id: TrackerFailureGroupKey,
    serverID: UUID,
    serverName: String,
    site: String,
    cause: TrackerFailureCause,
    incidentKind: TrackerFailureIncidentKind,
    firstObservedAt: Date,
    lastObservedAt: Date,
    lastSucceededAt: Date?,
    affectedCount: Int,
    redactedEvidence: String,
    recommendedActions: [TrackerFailureAction],
    tasks: [TrackerFailureTaskRecord]
  ) {
    self.id = id
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.site = site
    self.cause = cause
    self.incidentKind = incidentKind
    self.firstObservedAt = firstObservedAt
    self.lastObservedAt = lastObservedAt
    self.lastSucceededAt = lastSucceededAt
    self.affectedCount = affectedCount
    self.redactedEvidence = SensitiveTextRedactor.redactSensitiveText(redactedEvidence)
    self.recommendedActions = recommendedActions
    self.tasks = tasks
  }
}

/// Snapshot of active grouped failures and incidents resolved on the most recent observation.
public struct TrackerFailureIncidentSnapshot: Equatable, Sendable {
  /// Active grouped failures ordered with site outages first.
  public let groups: [TrackerFailureGroup]
  /// Group keys that transitioned from active to resolved during the latest observation.
  public let resolvedGroupKeys: [TrackerFailureGroupKey]
  /// Timestamp when this snapshot was evaluated.
  public let evaluatedAt: Date

  /// Creates a tracker failure incident snapshot.
  public init(
    groups: [TrackerFailureGroup],
    resolvedGroupKeys: [TrackerFailureGroupKey],
    evaluatedAt: Date
  ) {
    self.groups = groups
    self.resolvedGroupKeys = resolvedGroupKeys
    self.evaluatedAt = evaluatedAt
  }

  /// Empty incident snapshot with no active or resolved failures.
  public static let empty = TrackerFailureIncidentSnapshot(
    groups: [],
    resolvedGroupKeys: [],
    evaluatedAt: .distantPast
  )
}

/// Stateful observer grouping persistent tracker failures and resolving recovered outages.
public struct TrackerFailureTracker: Sendable {
  private struct TaskHistory: Sendable {
    var firstObservedAt: Date
    var lastObservedAt: Date
    var lastSucceededAt: Date?
  }

  private struct SiteSuccessKey: Hashable, Sendable {
    let serverID: UUID
    let torrentID: TorrentID
    let site: String
  }

  /// Minimum affected task count before an outage-eligible cause becomes a site outage.
  public let siteOutageThreshold: Int
  private var activeHistory: [TrackerFailureTaskRecord.ID: TaskHistory] = [:]
  private var lastSuccessBySite: [SiteSuccessKey: Date] = [:]
  private var activeGroupKeys: Set<TrackerFailureGroupKey> = []

  /// Creates a tracker failure tracker with a configurable outage threshold.
  public init(siteOutageThreshold: Int = 3) {
    self.siteOutageThreshold = max(2, siteOutageThreshold)
  }

  /// Resets all tracked observation history.
  public mutating func reset() {
    activeHistory.removeAll()
    lastSuccessBySite.removeAll()
    activeGroupKeys.removeAll()
  }

  /// Returns true when two torrent snapshots contribute identical tracker-failure evidence.
  public static func evidenceMatches(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    guard lhs.id == rhs.id,
      lhs.name == rhs.name,
      lhs.error == rhs.error,
      lhs.errorString == rhs.errorString,
      lhs.primaryTrackerHost == rhs.primaryTrackerHost,
      lhs.trackerStats.count == rhs.trackerStats.count
    else {
      return false
    }
    for (left, right) in zip(lhs.trackerStats, rhs.trackerStats) {
      let bothHealthy =
        left.hasAnnounced && left.lastAnnounceSucceeded
        && right.hasAnnounced && right.lastAnnounceSucceeded
      guard left.hasAnnounced == right.hasAnnounced,
        left.lastAnnounceSucceeded == right.lastAnnounceSucceeded,
        bothHealthy || left.lastAnnounceTime == right.lastAnnounceTime,
        left.lastAnnounceResult == right.lastAnnounceResult,
        left.host == right.host,
        left.announce == right.announce
      else {
        return false
      }
    }
    return true
  }

  /// Updates the last-success timestamp for a single healthy tracker stat.
  public mutating func recordHealthyAnnounce(
    serverID: UUID,
    torrentID: TorrentID,
    primaryTrackerHost: String?,
    stat: TrackerStat,
    observedAt: Date
  ) {
    guard stat.hasAnnounced && stat.lastAnnounceSucceeded else { return }
    let host = normalizedSite(stat.displayHost, fallback: primaryTrackerHost)
    let successKey = SiteSuccessKey(
      serverID: serverID,
      torrentID: torrentID,
      site: host
    )
    let announceDate =
      stat.lastAnnounceTime > 0
      ? Date(timeIntervalSince1970: stat.lastAnnounceTime)
      : observedAt
    if let existing = lastSuccessBySite[successKey] {
      if announceDate > existing {
        lastSuccessBySite[successKey] = announceDate
      }
    } else {
      lastSuccessBySite[successKey] = announceDate
    }
  }

  /// Updates last-success timestamps for one torrent's healthy trackers without rebuilding groups.
  public mutating func recordHealthyAnnounces(
    serverID: UUID,
    torrent: Torrent,
    observedAt: Date,
    onlyMissingAnnounceTime: Bool = false
  ) {
    for stat in torrent.trackerStats where stat.hasAnnounced && stat.lastAnnounceSucceeded {
      if onlyMissingAnnounceTime && stat.lastAnnounceTime > 0 {
        continue
      }
      recordHealthyAnnounce(
        serverID: serverID,
        torrentID: torrent.id,
        primaryTrackerHost: torrent.primaryTrackerHost,
        stat: stat,
        observedAt: observedAt
      )
    }
  }

  /// Evaluates an observation batch and updates active groups only for observed servers.
  public mutating func recordObservation(
    inputs: [TrackerFailureTaskInput],
    observedServerIDs: Set<UUID>? = nil,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale,
    now: Date = Date()
  ) -> TrackerFailureIncidentSnapshot {
    let scopedServerIDs = observedServerIDs ?? Set(inputs.map(\.serverID))
    var nextHistory = activeHistory.filter { !scopedServerIDs.contains($0.key.serverID) }
    var recordsByGroup: [TrackerFailureGroupKey: [TrackerFailureTaskRecord]] = [:]

    for input in inputs {
      let torrent = input.torrent
      let healthyTrackerExists = torrent.trackerStats.contains { stat in
        stat.hasAnnounced && stat.lastAnnounceSucceeded
      }

      // Record successful announces so later failures display accurate last-success timestamps.
      for stat in torrent.trackerStats where stat.hasAnnounced && stat.lastAnnounceSucceeded {
        let host = normalizedSite(stat.displayHost, fallback: torrent.primaryTrackerHost)
        let successKey = SiteSuccessKey(
          serverID: input.serverID,
          torrentID: torrent.id,
          site: host
        )
        let announceDate =
          stat.lastAnnounceTime > 0
          ? Date(timeIntervalSince1970: stat.lastAnnounceTime)
          : input.observedAt
        if let existing = lastSuccessBySite[successKey] {
          if announceDate > existing {
            lastSuccessBySite[successKey] = announceDate
          }
        } else {
          lastSuccessBySite[successKey] = announceDate
        }
      }

      let failingStats = torrent.trackerStats.filter { stat in
        stat.hasAnnounced && !stat.lastAnnounceSucceeded
      }
      let canFallBackToTorrentError = torrent.trackerStats.count <= 1 && torrent.error != 3

      if !failingStats.isEmpty {
        for stat in failingStats {
          let site = normalizedSite(stat.displayHost, fallback: torrent.primaryTrackerHost)
          let rawMessage = stat.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
          let effectiveRaw: String
          if !rawMessage.isEmpty {
            effectiveRaw = rawMessage
          } else if canFallBackToTorrentError {
            effectiveRaw = torrent.trimmedErrorString
          } else {
            effectiveRaw = ""
          }
          let diagnosis = dictionary.diagnose(rawError: effectiveRaw, locale: locale)
          let cause = TrackerFailureCause.classify(
            diagnosis: diagnosis,
            torrentErrorCode: 0
          )
          let redacted = SensitiveTextRedactor.redactSensitiveText(
            effectiveRaw.isEmpty ? cause.localizedTitle : effectiveRaw
          )
          let successKey = SiteSuccessKey(
            serverID: input.serverID,
            torrentID: torrent.id,
            site: site
          )
          let recordID = TrackerFailureTaskRecord.ID(
            serverID: input.serverID,
            torrentID: torrent.id,
            site: site,
            cause: cause
          )
          let previous = activeHistory[recordID]
          let firstSeen = previous?.firstObservedAt ?? input.observedAt
          let lastSuccess = lastSuccessBySite[successKey] ?? previous?.lastSucceededAt
          nextHistory[recordID] = TaskHistory(
            firstObservedAt: firstSeen,
            lastObservedAt: input.observedAt,
            lastSucceededAt: lastSuccess
          )

          let record = TrackerFailureTaskRecord(
            serverID: input.serverID,
            serverName: input.serverName,
            torrentID: torrent.id,
            torrentName: torrent.name,
            site: site,
            cause: cause,
            firstObservedAt: firstSeen,
            lastObservedAt: input.observedAt,
            lastSucceededAt: lastSuccess,
            redactedEvidence: redacted,
            dictionaryEntryID: diagnosis?.entryID,
            hasHealthyTracker: healthyTrackerExists
          )
          let groupKey = TrackerFailureGroupKey(
            serverID: input.serverID,
            site: site,
            cause: cause
          )
          recordsByGroup[groupKey, default: []].append(record)
        }
      }

      // Emit local data errors independently of failing tracker announces.
      if torrent.error == 3
        || (failingStats.isEmpty && (torrent.error != 0 || torrent.hasTrackerAnnounceError))
      {
        let site = normalizedSite(nil, fallback: torrent.primaryTrackerHost)
        let rawMessage = torrent.trimmedErrorString
        let diagnosis = dictionary.diagnose(rawError: rawMessage, locale: locale)
        let cause: TrackerFailureCause =
          torrent.error == 3
          ? .missingLocalData
          : TrackerFailureCause.classify(
            diagnosis: diagnosis,
            torrentErrorCode: torrent.error
          )
        let redacted = SensitiveTextRedactor.redactSensitiveText(
          rawMessage.isEmpty ? (torrent.displayErrorMessage ?? cause.localizedTitle) : rawMessage
        )
        let successKey = SiteSuccessKey(
          serverID: input.serverID,
          torrentID: torrent.id,
          site: site
        )
        let recordID = TrackerFailureTaskRecord.ID(
          serverID: input.serverID,
          torrentID: torrent.id,
          site: site,
          cause: cause
        )
        let previous = activeHistory[recordID]
        let firstSeen = previous?.firstObservedAt ?? input.observedAt
        let lastSuccess = lastSuccessBySite[successKey] ?? previous?.lastSucceededAt
        nextHistory[recordID] = TaskHistory(
          firstObservedAt: firstSeen,
          lastObservedAt: input.observedAt,
          lastSucceededAt: lastSuccess
        )

        let record = TrackerFailureTaskRecord(
          serverID: input.serverID,
          serverName: input.serverName,
          torrentID: torrent.id,
          torrentName: torrent.name,
          site: site,
          cause: cause,
          firstObservedAt: firstSeen,
          lastObservedAt: input.observedAt,
          lastSucceededAt: lastSuccess,
          redactedEvidence: redacted,
          dictionaryEntryID: diagnosis?.entryID,
          hasHealthyTracker: healthyTrackerExists
        )
        let groupKey = TrackerFailureGroupKey(
          serverID: input.serverID,
          site: site,
          cause: cause
        )
        recordsByGroup[groupKey, default: []].append(record)
      }
    }

    activeHistory = nextHistory

    var groups: [TrackerFailureGroup] = []
    groups.reserveCapacity(recordsByGroup.count)

    for (key, rawTasks) in recordsByGroup {
      let dedupedTasks = deduplicateTasks(rawTasks)
      guard let firstTask = dedupedTasks.first else { continue }
      let affectedCount = dedupedTasks.count
      let incidentKind: TrackerFailureIncidentKind =
        key.cause.isOutageEligible && affectedCount >= siteOutageThreshold
        ? .siteOutage
        : .perTaskException
      let firstObserved = dedupedTasks.map(\.firstObservedAt).min() ?? now
      let lastObserved = dedupedTasks.map(\.lastObservedAt).max() ?? now
      let lastSuccess = dedupedTasks.compactMap(\.lastSucceededAt).max()
      let hasRemovalCandidate = dedupedTasks.contains(where: \.isRemovalCandidateEligible)
      let actions = recommendedActions(
        for: key.cause,
        hasRemovalCandidate: hasRemovalCandidate
      )

      groups.append(
        TrackerFailureGroup(
          id: key,
          serverID: key.serverID,
          serverName: firstTask.serverName,
          site: key.site,
          cause: key.cause,
          incidentKind: incidentKind,
          firstObservedAt: firstObserved,
          lastObservedAt: lastObserved,
          lastSucceededAt: lastSuccess,
          affectedCount: affectedCount,
          redactedEvidence: firstTask.redactedEvidence,
          recommendedActions: actions,
          tasks: dedupedTasks
        )
      )
    }

    groups.sort { lhs, rhs in
      if lhs.incidentKind != rhs.incidentKind {
        return lhs.incidentKind == .siteOutage
      }
      if lhs.affectedCount != rhs.affectedCount {
        return lhs.affectedCount > rhs.affectedCount
      }
      if lhs.site != rhs.site {
        return lhs.site < rhs.site
      }
      return lhs.cause.rawValue < rhs.cause.rawValue
    }

    let scopedPreviousKeys = activeGroupKeys.filter { scopedServerIDs.contains($0.serverID) }
    let nextScopedKeys = Set(groups.map(\.id))
    let resolved = Array(scopedPreviousKeys.subtracting(nextScopedKeys)).sorted { lhs, rhs in
      if lhs.site != rhs.site { return lhs.site < rhs.site }
      if lhs.cause != rhs.cause { return lhs.cause.rawValue < rhs.cause.rawValue }
      return lhs.serverID.uuidString < rhs.serverID.uuidString
    }
    activeGroupKeys =
      activeGroupKeys
      .filter { !scopedServerIDs.contains($0.serverID) }
      .union(nextScopedKeys)

    return TrackerFailureIncidentSnapshot(
      groups: groups,
      resolvedGroupKeys: resolved,
      evaluatedAt: now
    )
  }

  private func normalizedSite(_ host: String?, fallback: String?) -> String {
    let candidate = (host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    let resolved =
      candidate.isEmpty
      ? (fallback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
      : candidate
    return resolved.isEmpty ? "unknown" : resolved.lowercased()
  }

  private func deduplicateTasks(_ tasks: [TrackerFailureTaskRecord]) -> [TrackerFailureTaskRecord] {
    var byID: [TrackerFailureTaskRecord.ID: TrackerFailureTaskRecord] = [:]
    byID.reserveCapacity(tasks.count)
    for task in tasks {
      if let existing = byID[task.id] {
        // Keep the strictest record if multiple failing trackers on the same site hit one task.
        if existing.lastObservedAt <= task.lastObservedAt {
          byID[task.id] = task
        }
      } else {
        byID[task.id] = task
      }
    }
    return byID.values.sorted { lhs, rhs in
      let order = lhs.torrentName.localizedCaseInsensitiveCompare(rhs.torrentName)
      if order != .orderedSame { return order == .orderedAscending }
      return lhs.torrentID < rhs.torrentID
    }
  }

  private func recommendedActions(
    for cause: TrackerFailureCause,
    hasRemovalCandidate: Bool
  ) -> [TrackerFailureAction] {
    switch cause {
    case .explicitRemoval:
      var actions: [TrackerFailureAction] = [.retryWithCooldown, .openTrackerReplaceSheet]
      if hasRemovalCandidate {
        actions.append(.reviewRemovalCandidates)
      }
      return actions
    case .passkeyOrAuthRejection, .clientRejection:
      return [.openTrackerReplaceSheet, .retryWithCooldown]
    case .temporaryTransportFailure:
      return [.retryWithCooldown]
    case .missingLocalData:
      return [.inspectLocalData, .retryWithCooldown]
    case .policyOrLimit:
      return [.checkSitePolicy, .retryWithCooldown]
    case .unknown:
      return [.retryWithCooldown]
    }
  }
}

// MARK: - Task-Only Removal Review & #383 Recovery Coverage

/// Verified backup coverage status for a task considered for task-only removal.
public enum TrackerCleanupRecoveryCoverageStatus: Equatable, Hashable, Sendable {
  /// Task has a verified embedded original copy matching the archive manifest SHA-256.
  case verifiedArchiveCopy(sha256Hex: String)
  /// Task appears only as inventory metadata without a validated original copy.
  case inventoryOnlyNeedsOriginal
  /// No archive record exists for this task.
  case missingCopy
  /// Task lacks a canonical v1 or v2 infohash required to verify backup coverage.
  case unresolvedIdentity

  /// True only when a validated, independently confirmed original file is embedded in an archive.
  public var hasVerifiedOriginalCopy: Bool {
    if case .verifiedArchiveCopy = self {
      return true
    }
    return false
  }

  /// Localized badge label explaining recovery coverage.
  public var localizedLabel: String {
    switch self {
    case .verifiedArchiveCopy:
      return L10n.string("Verified Archive Copy")
    case .inventoryOnlyNeedsOriginal:
      return L10n.string("Inventory Only (Needs Original)")
    case .missingCopy:
      return L10n.string("No Verified Copy")
    case .unresolvedIdentity:
      return L10n.string("Unresolved Identity")
    }
  }
}

/// Evaluates whether a task has a verified #383 original metadata archive copy.
public enum TrackerCleanupRecoveryCoverage: Sendable {
  /// Determines strict recovery coverage without treating live tasks or inventory rows as copies.
  public static func evaluate(
    torrentID: TorrentID,
    archiveRecords: [TaskMetadataRecord],
    verifiedEmbeddedSHAs: Set<String>
  ) -> TrackerCleanupRecoveryCoverageStatus {
    guard !torrentID.isFallbackTransmissionID, torrentID.isCanonicalInfoHash else {
      return .unresolvedIdentity
    }
    let normalizedID = TorrentID.normalize(torrentID.rawValue)
    let matching = archiveRecords.filter {
      TorrentID.normalize($0.taskID) == normalizedID
    }
    guard !matching.isEmpty else {
      return .missingCopy
    }
    for record in matching {
      guard record.status == .validatedOriginal,
        record.confirmation == .independentlyConfirmed,
        let sha = record.embeddedOriginalSHA256,
        !sha.isEmpty,
        verifiedEmbeddedSHAs.contains(sha)
      else {
        continue
      }
      return .verifiedArchiveCopy(sha256Hex: sha)
    }
    return .inventoryOnlyNeedsOriginal
  }
}

/// Structured reason a task was skipped or blocked during task-only cleanup removal.
public enum TrackerCleanupSkipReason: Equatable, Hashable, Sendable {
  /// Failure recovered before confirmation so the task must not be removed.
  case recoveredBeforeConfirmation
  /// Hit & Run protection blocks removal.
  case hitAndRunProtected
  /// Hit & Run evidence could not be verified safely.
  case hitAndRunUnverified
  /// Server profile, connection token, or generation changed.
  case serverChanged
  /// Task is no longer present on the server.
  case torrentMissing
  /// Task lacks a unique canonical v1 or v2 infohash required for cleanup.
  case unresolvedIdentity
  /// Live task identity changed since preview.
  case identityChanged
  /// User chose to retain this task instead of removing it.
  case userRetained
  /// Archive creation was cancelled, blocking advancement to removal.
  case archiveCancelled
  /// Failure cause does not establish that the torrent was removed by the tracker.
  case notExplicitRemoval
  /// Torrent still has a healthy alternate tracker.
  case hasHealthyTracker
  /// Local #338 batch log write failed before dispatch.
  case loggingFailed
  /// Server rejected or failed to confirm the removal request.
  case rpcError(category: BatchFailureCategory)

  /// Allowlisted failure category recorded in the #338 batch operation log.
  public var failureCategory: BatchFailureCategory {
    switch self {
    case .recoveredBeforeConfirmation, .userRetained, .notExplicitRemoval, .hasHealthyTracker:
      return .noChange
    case .hitAndRunProtected:
      return .hitAndRunProtected
    case .hitAndRunUnverified, .unresolvedIdentity:
      return .unverifiedTarget
    case .serverChanged, .identityChanged:
      return .staleTarget
    case .torrentMissing:
      return .missingItem
    case .archiveCancelled:
      return .cancelled
    case .loggingFailed:
      return .loggingFailed
    case .rpcError(let category):
      return category
    }
  }

  /// Localized human-readable explanation safe for display.
  public var localizedDescription: String {
    switch self {
    case .recoveredBeforeConfirmation:
      return L10n.string("Tracker recovered before confirmation")
    case .hitAndRunProtected:
      return L10n.string("Protected by Hit & Run rules")
    case .hitAndRunUnverified:
      return L10n.string("H&R evidence unavailable")
    case .serverChanged:
      return L10n.string("Server connection changed")
    case .torrentMissing:
      return L10n.string("Task is no longer on server")
    case .unresolvedIdentity:
      return L10n.string("Unresolved Identity")
    case .identityChanged:
      return L10n.string("Task identity changed")
    case .userRetained:
      return L10n.string("Retained by user")
    case .archiveCancelled:
      return L10n.string("Archive creation was cancelled")
    case .notExplicitRemoval:
      return L10n.string("Error does not prove tracker removal")
    case .hasHealthyTracker:
      return L10n.string("Torrent still has a healthy tracker")
    case .loggingFailed:
      return L10n.string("Could not record outcome locally")
    case .rpcError(let category):
      return category.localizedDescription
    }
  }
}

/// Preview entry for a single task inside a task-only cleanup removal review.
public struct TrackerCleanupRemovalItem: Identifiable, Equatable, Sendable {
  /// Stable composite row identifier.
  public struct ID: Hashable, Sendable {
    /// Owning server profile identifier.
    public let serverID: UUID
    /// Canonical torrent identifier.
    public let torrentID: TorrentID

    /// Creates a cleanup removal item identifier.
    public init(serverID: UUID, torrentID: TorrentID) {
      self.serverID = serverID
      self.torrentID = torrentID
    }
  }

  /// Stable identifier for this preview item.
  public let id: ID
  /// Owning server profile identifier.
  public let serverID: UUID
  /// Redacted owning server profile name.
  public let serverName: String
  /// Connection token frozen at preview time.
  public let connectionToken: String
  /// Connection generation frozen at preview time.
  public let connectionGeneration: UInt64
  /// Canonical torrent identifier.
  public let torrentID: TorrentID
  /// Redacted display name of the torrent.
  public let torrentName: String
  /// Normalized failing site host.
  public let site: String
  /// Classified failure cause observed at preview time.
  public let cause: TrackerFailureCause
  /// Verified #383 recovery coverage status for this task.
  public let recoveryCoverage: TrackerCleanupRecoveryCoverageStatus
  /// True when shared payload or cross-seed siblings were detected.
  public let hasSharedPayloadWarning: Bool
  /// Non-nil when this task is blocked from removal during preview or refresh.
  public let skipReason: TrackerCleanupSkipReason?

  /// True when this task can be confirmed for task-only removal.
  public var canRemoveTaskOnly: Bool {
    skipReason == nil
  }

  /// Creates a task-only cleanup removal preview item.
  public init(
    serverID: UUID,
    serverName: String,
    connectionToken: String,
    connectionGeneration: UInt64,
    torrentID: TorrentID,
    torrentName: String,
    site: String,
    cause: TrackerFailureCause,
    recoveryCoverage: TrackerCleanupRecoveryCoverageStatus,
    hasSharedPayloadWarning: Bool,
    skipReason: TrackerCleanupSkipReason?
  ) {
    self.id = ID(serverID: serverID, torrentID: torrentID)
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.connectionToken = connectionToken
    self.connectionGeneration = connectionGeneration
    self.torrentID = torrentID
    self.torrentName = SensitiveTextRedactor.redactSensitiveText(torrentName)
    self.site = site
    self.cause = cause
    self.recoveryCoverage = recoveryCoverage
    self.hasSharedPayloadWarning = hasSharedPayloadWarning
    self.skipReason = skipReason
  }
}

/// Frozen preview for task-only removal review where files are always retained.
public struct TrackerCleanupRemovalPreview: Equatable, Sendable {
  /// Always false in tracker cleanup flows so downloaded data is never deleted.
  public let deleteLocalData: Bool = false
  /// Preview items grouped across one or more servers.
  public let items: [TrackerCleanupRemovalItem]
  /// True when shared payload inspection was incomplete or cancelled.
  public let collisionProbeDidFail: Bool
  /// Timestamp when this preview was built.
  public let preparedAt: Date

  /// Number of tasks currently eligible for task-only removal.
  public var eligibleCount: Int {
    items.filter(\.canRemoveTaskOnly).count
  }

  /// Number of eligible tasks lacking a verified archive copy.
  public var missingCoverageCount: Int {
    items.filter { $0.canRemoveTaskOnly && !$0.recoveryCoverage.hasVerifiedOriginalCopy }.count
  }

  /// True when at least one task can be confirmed for task-only removal.
  public var canConfirm: Bool {
    eligibleCount > 0
  }

  /// Creates a task-only cleanup removal preview.
  public init(
    items: [TrackerCleanupRemovalItem],
    collisionProbeDidFail: Bool = false,
    preparedAt: Date = Date()
  ) {
    self.items = items
    self.collisionProbeDidFail = collisionProbeDidFail
    self.preparedAt = preparedAt
  }
}

/// Per-item execution outcome produced by task-only cleanup removal.
public struct TrackerCleanupItemOutcome: Identifiable, Equatable, Sendable {
  /// Stable item identifier matching the preview item.
  public let id: TrackerCleanupRemovalItem.ID
  /// Owning server profile identifier.
  public let serverID: UUID
  /// Canonical torrent identifier.
  public let torrentID: TorrentID
  /// Redacted display name of the torrent for readable results.
  public let torrentName: String
  /// Recorded #338 batch outcome status.
  public let status: BatchOutcomeStatus
  /// Optional reason explaining why the task was skipped or failed.
  public let skipReason: TrackerCleanupSkipReason?

  /// Creates a per-item cleanup outcome.
  public init(
    id: TrackerCleanupRemovalItem.ID,
    serverID: UUID,
    torrentID: TorrentID,
    torrentName: String = "",
    status: BatchOutcomeStatus,
    skipReason: TrackerCleanupSkipReason? = nil
  ) {
    self.id = id
    self.serverID = serverID
    self.torrentID = torrentID
    self.torrentName = SensitiveTextRedactor.redactSensitiveText(torrentName)
    self.status = status
    self.skipReason = skipReason
  }
}

/// Final summary for a task-only cleanup removal execution.
public struct TrackerCleanupRemovalResult: Equatable, Sendable {
  /// Always false in tracker cleanup flows so downloaded data is never deleted.
  public let deleteLocalData: Bool = false
  /// True when archive cancellation halted the workflow before any removal ran.
  public let wasCancelledBeforeRemoval: Bool
  /// Per-item outcomes recorded via the batch operation log.
  public let outcomes: [TrackerCleanupItemOutcome]

  /// Count of tasks confirmed removed from daemon task lists.
  public var confirmedCount: Int {
    outcomes.filter { $0.status == .confirmed }.count
  }

  /// Count of tasks skipped without dispatch.
  public var skippedCount: Int {
    outcomes.filter { $0.status == .skipped }.count
  }

  /// Count of tasks whose removal failed before confirmation.
  public var failedCount: Int {
    outcomes.filter { $0.status == .failed }.count
  }

  /// Count of tasks with unknown outcome requiring reconciliation without auto-retry.
  public var unknownCount: Int {
    outcomes.filter { $0.status == .unknown }.count
  }

  /// Creates a task-only cleanup removal result.
  public init(wasCancelledBeforeRemoval: Bool, outcomes: [TrackerCleanupItemOutcome]) {
    self.wasCancelledBeforeRemoval = wasCancelledBeforeRemoval
    self.outcomes = outcomes
  }
}

/// Pure policy helpers for validating and partitioning task-only cleanup removal batches.
public enum TrackerCleanupRemovalPolicy: Sendable {
  /// Returns whether a torrent identifier is a canonical v1 or v2 infohash.
  public static func hasCanonicalIdentity(_ id: TorrentID) -> Bool {
    !id.isFallbackTransmissionID && id.isCanonicalInfoHash
  }

  /// Evaluates whether a single candidate can proceed to task-only removal.
  public static func evaluateSkipReason(
    task: TrackerFailureTaskRecord,
    liveTorrent: Torrent?,
    expectedConnectionToken: String,
    liveConnectionToken: String,
    expectedGeneration: UInt64,
    liveGeneration: UInt64,
    isStillFailing: Bool,
    hitAndRunProtected: Bool,
    hitAndRunVerified: Bool,
    isUserRetained: Bool,
    archiveWasCancelled: Bool,
    hasUniqueLiveIdentity: Bool = true
  ) -> TrackerCleanupSkipReason? {
    if archiveWasCancelled {
      return .archiveCancelled
    }
    if isUserRetained {
      return .userRetained
    }
    guard expectedConnectionToken == liveConnectionToken, expectedGeneration == liveGeneration
    else {
      return .serverChanged
    }
    guard let liveTorrent else {
      return .torrentMissing
    }
    guard hasCanonicalIdentity(task.torrentID),
      hasCanonicalIdentity(liveTorrent.id),
      hasUniqueLiveIdentity
    else {
      return .unresolvedIdentity
    }
    guard liveTorrent.id == task.torrentID else {
      return .identityChanged
    }
    guard task.cause.canQualifyForRemovalReview else {
      return .notExplicitRemoval
    }
    guard !task.hasHealthyTracker else {
      return .hasHealthyTracker
    }
    guard isStillFailing else {
      return .recoveredBeforeConfirmation
    }
    guard hitAndRunVerified else {
      return .hitAndRunUnverified
    }
    if hitAndRunProtected {
      return .hitAndRunProtected
    }
    return nil
  }

  /// Returns whether a recorded outcome is eligible for automatic retry.
  public static func shouldAutoRetry(outcome: TrackerCleanupItemOutcome) -> Bool {
    _ = outcome
    return false
  }
}
