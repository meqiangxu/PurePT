import Darwin
import Foundation

/// Validation errors for tracker announce URLs.
public enum TrackerURLValidationError: LocalizedError, Equatable, Sendable {
  /// Tracker URL string was empty.
  case empty
  /// Tracker URL contained whitespace or newlines.
  case containsWhitespace
  /// Tracker URL used an unsupported scheme.
  case unsupportedScheme
  /// Tracker URL lacked a valid host.
  case missingHost
  /// Tracker URL could not be parsed.
  case invalidFormat
  /// Tracker URL already exists on the torrent.
  case duplicateURL

  /// Localized human-readable validation error message.
  public var errorDescription: String? {
    switch self {
    case .empty:
      return L10n.string("Tracker URL cannot be empty.")
    case .containsWhitespace:
      return L10n.string("Tracker URL cannot contain spaces or line breaks.")
    case .unsupportedScheme:
      return L10n.string("Tracker URL must use http://, https://, udp://, ws://, or wss://.")
    case .missingHost:
      return L10n.string("Tracker URL must include a valid host.")
    case .invalidFormat:
      return L10n.string("Invalid tracker URL format.")
    case .duplicateURL:
      return L10n.string("This tracker URL already exists on this torrent.")
    }
  }
}

/// Validates and normalizes BitTorrent tracker announce URLs.
public enum TrackerURLValidator: Sendable {
  /// Schemes accepted for Transmission tracker announce URLs.
  public static let supportedSchemes: Set<String> = ["http", "https", "udp", "ws", "wss"]

  // Swift String equality folds Unicode spellings that encode to different request URLs.
  static func identityBytes(_ raw: String) -> Data {
    Data(raw.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
  }

  /// Validates and trims `raw`, returning a normalized announce URL or validation error.
  public static func normalizeAndValidate(
    _ raw: String
  ) -> Result<String, TrackerURLValidationError> {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .failure(.empty)
    }
    guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
      return .failure(.containsWhitespace)
    }
    guard let components = URLComponents(string: trimmed) else {
      return .failure(.invalidFormat)
    }
    guard let scheme = components.scheme?.lowercased(),
      !scheme.isEmpty,
      supportedSchemes.contains(scheme)
    else {
      return .failure(.unsupportedScheme)
    }
    guard trimmed.lowercased().hasPrefix("\(scheme)://") else {
      return .failure(.invalidFormat)
    }
    if components.path.hasPrefix("//") {
      return .failure(.invalidFormat)
    }

    let authorityStart = trimmed.index(trimmed.startIndex, offsetBy: scheme.count + 3)
    let afterScheme = trimmed[authorityStart...]
    let authorityEnd =
      afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
      ?? afterScheme.endIndex
    let authority = afterScheme[..<authorityEnd]
    let hostPort: Substring
    if let atIndex = authority.lastIndex(of: "@") {
      hostPort = authority[authority.index(after: atIndex)...]
    } else {
      hostPort = authority
    }
    guard !hostPort.isEmpty else {
      return .failure(.missingHost)
    }

    if let hostPortError = validateHostPort(hostPort) {
      return .failure(hostPortError)
    }

    guard let host = components.host, !host.isEmpty else {
      return .failure(.missingHost)
    }
    if let port = components.port, !(1...65_535).contains(port) {
      return .failure(.invalidFormat)
    }
    guard components.url != nil else {
      return .failure(.invalidFormat)
    }
    return .success(trimmed)
  }

  private static func validateHostPort(_ hostPort: Substring) -> TrackerURLValidationError? {
    if hostPort.hasPrefix("[") {
      guard let closeBracket = hostPort.firstIndex(of: "]") else {
        return .invalidFormat
      }
      let ipv6Literal = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeBracket])
      let remainder = hostPort[hostPort.index(after: closeBracket)...]
      if !remainder.isEmpty {
        guard remainder.hasPrefix(":") else {
          return .invalidFormat
        }
        let portText = remainder.dropFirst()
        guard isValidPortText(portText) else {
          return .invalidFormat
        }
      }
      guard !ipv6Literal.isEmpty, isValidIPv6Address(ipv6Literal) else {
        return .missingHost
      }
      return nil
    }

    guard !hostPort.contains("["), !hostPort.contains("]") else {
      return .invalidFormat
    }

    if let colonIndex = hostPort.firstIndex(of: ":") {
      let rawHost = hostPort[..<colonIndex]
      let portText = hostPort[hostPort.index(after: colonIndex)...]
      guard !rawHost.isEmpty else {
        return .missingHost
      }
      guard isValidPortText(portText) else {
        return .invalidFormat
      }
      return isValidHost(String(rawHost)) ? nil : .missingHost
    }

    return isValidHost(String(hostPort)) ? nil : .missingHost
  }

  private static func isValidPortText(_ portText: Substring) -> Bool {
    guard !portText.isEmpty, portText.allSatisfy(isASCIIDigit), let port = Int(portText) else {
      return false
    }
    return (1...65_535).contains(port)
  }

  private static func isValidHost(_ host: String) -> Bool {
    guard !host.isEmpty, host.count <= 253, !host.hasPrefix("."), !host.hasSuffix(".") else {
      return false
    }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    for label in labels {
      guard (1...63).contains(label.count),
        !label.hasPrefix("-"),
        !label.hasSuffix("-"),
        label.allSatisfy(isValidHostLabelChar)
      else {
        return false
      }
    }
    if let lastLabel = labels.last, lastLabel.allSatisfy(isASCIIDigit) {
      return isValidIPv4Address(host)
    }
    return true
  }

  private static func isASCIIDigit(_ character: Character) -> Bool {
    guard let ascii = character.asciiValue else { return false }
    return ascii >= 48 && ascii <= 57
  }

  private static func isValidHostLabelChar(_ character: Character) -> Bool {
    guard let ascii = character.asciiValue else { return false }
    let isLower = ascii >= 97 && ascii <= 122
    let isUpper = ascii >= 65 && ascii <= 90
    let isDigit = ascii >= 48 && ascii <= 57
    return isLower || isUpper || isDigit || ascii == 45
  }

  private static func isValidIPv4Address(_ host: String) -> Bool {
    var addr = in_addr()
    return host.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
  }

  private static func isValidIPv6Address(_ host: String) -> Bool {
    var addr = in6_addr()
    return host.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
  }

  /// Validates a newline-separated tracker list string accepted by Transmission RPC v17+.
  public static func validateTrackerList(_ trackerList: String) throws {
    guard !trackerList.isEmpty else { return }
    let lines = trackerList.split(separator: "\n", omittingEmptySubsequences: false)
    for rawLine in lines {
      let line = String(rawLine)
      if line.isEmpty {
        continue
      }
      if line.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
        throw TrackerURLValidationError.containsWhitespace
      }
      if case .failure(let error) = normalizeAndValidate(line) {
        throw error
      }
    }
  }
}

/// Replacement entry pairing a daemon tracker ID with a new announce URL.
public struct TorrentTrackerReplacement: Equatable, Hashable, Sendable {
  /// Backend tracker identifier.
  public let id: Int
  /// Replacement announce URL.
  public let announce: String
  /// Optional expected original announce URL to prevent positional drift across refreshes.
  public let expectedAnnounce: String?

  /// Creates a `TorrentTrackerReplacement`.
  public init(id: Int, announce: String, expectedAnnounce: String? = nil) {
    self.id = id
    self.announce = announce
    self.expectedAnnounce = expectedAnnounce
  }
}

/// Tracker mutation payload for Transmission `torrent-set`.
public struct TorrentTrackerUpdate: Equatable, Sendable {
  /// Announce URLs to add.
  public var trackerAdd: [String]?
  /// Tracker IDs to remove.
  public var trackerRemove: [Int]?
  /// Optional expected original announce URLs keyed by tracker ID to prevent positional drift.
  public var expectedTrackerRemoveURLs: [Int: String]?
  /// Tracker IDs and replacement URLs.
  public var trackerReplace: [TorrentTrackerReplacement]?
  /// Full serialized `trackerList` string (Transmission RPC v17+).
  public var trackerList: String?

  /// Creates a `TorrentTrackerUpdate`.
  public init(
    trackerAdd: [String]? = nil,
    trackerRemove: [Int]? = nil,
    expectedTrackerRemoveURLs: [Int: String]? = nil,
    trackerReplace: [TorrentTrackerReplacement]? = nil,
    trackerList: String? = nil
  ) {
    self.trackerAdd = trackerAdd
    self.trackerRemove = trackerRemove
    self.expectedTrackerRemoveURLs = expectedTrackerRemoveURLs
    self.trackerReplace = trackerReplace
    self.trackerList = trackerList
  }

  /// True when both `trackerList` and legacy add/remove/replace fields are present.
  public var hasMixedListAndLegacy: Bool {
    trackerList != nil
      && (trackerAdd != nil || trackerRemove != nil || trackerReplace != nil)
  }

  /// True when at least one legacy add/remove/replace mutation is non-empty.
  public var hasLegacyMutations: Bool {
    !(trackerAdd?.isEmpty ?? true)
      || !(trackerRemove?.isEmpty ?? true)
      || !(trackerReplace?.isEmpty ?? true)
  }

  /// True when any tracker change is specified.
  public var hasAnyUpdate: Bool {
    trackerList != nil || hasLegacyMutations
  }
}

/// Planned `trackerList` and legacy fallback update for a single tracker edit.
public struct TrackerMutationPlan: Equatable, Sendable {
  /// Full serialized `trackerList` for modern Transmission daemons.
  public let trackerList: String
  /// Equivalent legacy `trackerAdd`/`trackerRemove`/`trackerReplace` payload.
  public let legacyUpdate: TorrentTrackerUpdate
  /// True when the planned edit produces no actual change.
  public let isNoOp: Bool

  /// Creates a `TrackerMutationPlan`.
  public init(trackerList: String, legacyUpdate: TorrentTrackerUpdate, isNoOp: Bool) {
    self.trackerList = trackerList
    self.legacyUpdate = legacyUpdate
    self.isNoOp = isNoOp
  }
}

/// Pure planners for serializing and editing per-torrent tracker lists.
public enum TrackerListBuilder: Sendable {
  /// Serializes `trackers` into Transmission's tier-grouped `trackerList` format.
  public static func serializeTrackerList(from trackers: [TrackerStat]) -> String {
    let sorted = trackers.enumerated().sorted { lhs, rhs in
      if lhs.element.tier != rhs.element.tier {
        return lhs.element.tier < rhs.element.tier
      }
      return lhs.offset < rhs.offset
    }.map(\.element)

    var tierGroups: [[String]] = []
    var currentTier: Int?
    var currentURLs: [String] = []
    var seenURLs = Set<String>()

    for tracker in sorted {
      let url = tracker.announce.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !url.isEmpty, seenURLs.insert(url).inserted else { continue }
      if currentTier == tracker.tier {
        currentURLs.append(url)
      } else {
        if !currentURLs.isEmpty {
          tierGroups.append(currentURLs)
        }
        currentTier = tracker.tier
        currentURLs = [url]
      }
    }
    if !currentURLs.isEmpty {
      tierGroups.append(currentURLs)
    }

    return tierGroups.map { $0.joined(separator: "\n") }.joined(separator: "\n\n")
  }

  /// Plans adding `announce` to `existing` trackers.
  public static func planAdd(
    announce: String,
    to existing: [TrackerStat]
  ) throws -> TrackerMutationPlan {
    let normalized = try validatedURL(announce)
    let hasDuplicate = existing.contains {
      $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
    }
    if hasDuplicate {
      throw TrackerURLValidationError.duplicateURL
    }
    let existingList = serializeTrackerList(from: existing)
    let trackerList = existingList.isEmpty ? normalized : "\(existingList)\n\n\(normalized)"
    return TrackerMutationPlan(
      trackerList: trackerList,
      legacyUpdate: TorrentTrackerUpdate(trackerAdd: [normalized]),
      isNoOp: false
    )
  }

  /// Plans replacing `trackerID` with `newAnnounce`.
  public static func planReplace(
    trackerID: Int,
    expectedAnnounce: String? = nil,
    newAnnounce: String,
    in existing: [TrackerStat]
  ) throws -> TrackerMutationPlan {
    let normalized = try validatedURL(newAnnounce)
    guard let target = existing.first(where: { $0.id == trackerID }) else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker not found on this torrent.")
      )
    }
    if let expectedAnnounce,
      TrackerURLValidator.identityBytes(target.announce)
        != TrackerURLValidator.identityBytes(expectedAnnounce)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker is no longer available on this torrent.")
      )
    }
    if target.announce.trimmingCharacters(in: .whitespacesAndNewlines) == normalized {
      return TrackerMutationPlan(
        trackerList: serializeTrackerList(from: existing),
        legacyUpdate: TorrentTrackerUpdate(),
        isNoOp: true
      )
    }
    let hasDuplicate = existing.contains {
      $0.id != trackerID
        && $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
    }
    if hasDuplicate {
      throw TrackerURLValidationError.duplicateURL
    }
    let updatedTrackers = existing.map { tracker -> TrackerStat in
      guard tracker.id == trackerID else { return tracker }
      return TrackerStat(
        id: tracker.id,
        announce: normalized,
        scrape: tracker.scrape,
        host: tracker.host,
        tier: tracker.tier,
        lastAnnounceSucceeded: tracker.lastAnnounceSucceeded,
        lastAnnounceResult: tracker.lastAnnounceResult,
        lastAnnounceTime: tracker.lastAnnounceTime,
        lastAnnouncePeerCount: tracker.lastAnnouncePeerCount,
        nextAnnounceTime: tracker.nextAnnounceTime,
        seederCount: tracker.seederCount,
        leecherCount: tracker.leecherCount,
        downloadCount: tracker.downloadCount,
        hasAnnounced: tracker.hasAnnounced,
        announceState: tracker.announceState
      )
    }
    return TrackerMutationPlan(
      trackerList: serializeTrackerList(from: updatedTrackers),
      legacyUpdate: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(
            id: trackerID,
            announce: normalized,
            expectedAnnounce: target.announce
          )
        ]
      ),
      isNoOp: false
    )
  }

  /// Plans removing `trackerID` from `existing` trackers.
  public static func planRemove(
    trackerID: Int,
    expectedAnnounce: String? = nil,
    from existing: [TrackerStat]
  ) throws -> TrackerMutationPlan {
    guard let target = existing.first(where: { $0.id == trackerID }) else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker not found on this torrent.")
      )
    }
    if let expectedAnnounce,
      TrackerURLValidator.identityBytes(target.announce)
        != TrackerURLValidator.identityBytes(expectedAnnounce)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker is no longer available on this torrent.")
      )
    }
    let remaining = existing.filter { $0.id != trackerID }
    return TrackerMutationPlan(
      trackerList: serializeTrackerList(from: remaining),
      legacyUpdate: TorrentTrackerUpdate(
        trackerRemove: [trackerID],
        expectedTrackerRemoveURLs: [trackerID: target.announce]
      ),
      isNoOp: false
    )
  }

  private static func validatedURL(_ raw: String) throws -> String {
    switch TrackerURLValidator.normalizeAndValidate(raw) {
    case .success(let normalized):
      return normalized
    case .failure(let error):
      throw error
    }
  }
}

/// Preview and execution plan for batch find/replace across torrent tracker URLs.
public struct BatchTrackerReplacePreview: Equatable, Sendable {
  /// Single matched tracker row in the batch preview.
  public struct Entry: Identifiable, Equatable, Sendable {
    /// Unique identifier combining `torrentID` and `trackerID`.
    public var id: String { "\(torrentID)-\(trackerID)" }
    /// Canonical identifier of the matched torrent.
    public let torrentID: TorrentID
    /// Display name of the matched torrent.
    public let torrentName: String
    /// Backend tracker identifier within the torrent.
    public let trackerID: Int
    /// Original raw announce URL.
    public let originalAnnounce: String
    /// Proposed replacement announce URL.
    public let updatedAnnounce: String
    /// Passkey-redacted original announce URL.
    public let redactedOriginal: String
    /// Passkey-redacted proposed announce URL.
    public let redactedUpdated: String
    /// Validation error message if the replacement URL is invalid.
    public let validationError: String?
    /// True when redaction hides the difference between original and updated URLs.
    public let isSameRedactedPreview: Bool

    /// Creates a batch tracker preview `Entry`.
    public init(
      torrentID: TorrentID,
      torrentName: String,
      trackerID: Int,
      originalAnnounce: String,
      updatedAnnounce: String,
      redactedOriginal: String,
      redactedUpdated: String,
      validationError: String?,
      isSameRedactedPreview: Bool
    ) {
      self.torrentID = torrentID
      self.torrentName = torrentName
      self.trackerID = trackerID
      self.originalAnnounce = originalAnnounce
      self.updatedAnnounce = updatedAnnounce
      self.redactedOriginal = redactedOriginal
      self.redactedUpdated = redactedUpdated
      self.validationError = validationError
      self.isSameRedactedPreview = isSameRedactedPreview
    }
  }

  /// Planned tracker update for a single torrent.
  public struct TorrentPlan: Identifiable, Equatable, Sendable {
    /// Stable identifier matching `torrentID`.
    public var id: TorrentID { torrentID }
    /// Canonical identifier of the target torrent.
    public let torrentID: TorrentID
    /// Display name of the target torrent.
    public let torrentName: String
    /// Legacy per-tracker replacements for this torrent.
    public let replacements: [TorrentTrackerReplacement]
    /// Full serialized `trackerList` for modern Transmission daemons.
    public let trackerList: String
    /// Number of invalid replacement entries on this torrent.
    public let invalidEntryCount: Int

    /// Creates a `TorrentPlan`.
    public init(
      torrentID: TorrentID,
      torrentName: String,
      replacements: [TorrentTrackerReplacement],
      trackerList: String,
      invalidEntryCount: Int
    ) {
      self.torrentID = torrentID
      self.torrentName = torrentName
      self.replacements = replacements
      self.trackerList = trackerList
      self.invalidEntryCount = invalidEntryCount
    }
  }

  /// Total unique torrents inspected.
  public let totalSelectedTorrents: Int
  /// Number of torrents with at least one matching tracker URL.
  public let matchedTorrentCount: Int
  /// Total matching tracker entries across selected torrents.
  public let matchedTrackerCount: Int
  /// Count of invalid or duplicate replacement entries.
  public let invalidReplacementCount: Int
  /// Flat preview list of all matched tracker replacements.
  public let entries: [Entry]
  /// Per-torrent execution plans.
  public let torrentPlans: [TorrentPlan]

  /// Creates a `BatchTrackerReplacePreview`.
  public init(
    totalSelectedTorrents: Int,
    matchedTorrentCount: Int,
    matchedTrackerCount: Int,
    invalidReplacementCount: Int,
    entries: [Entry],
    torrentPlans: [TorrentPlan]
  ) {
    self.totalSelectedTorrents = totalSelectedTorrents
    self.matchedTorrentCount = matchedTorrentCount
    self.matchedTrackerCount = matchedTrackerCount
    self.invalidReplacementCount = invalidReplacementCount
    self.entries = entries
    self.torrentPlans = torrentPlans
  }

  /// True when at least one tracker matched and zero validation errors remain.
  public var canApply: Bool {
    matchedTrackerCount > 0 && invalidReplacementCount == 0
  }
}

/// Computes find/replace previews and grouped RPC batches for tracker URL updates.
public enum BatchTrackerReplacePlanner: Sendable {
  /// Builds a validated preview of tracker URL replacements across `torrents`.
  public static func preview(
    torrents: [Torrent],
    find: String,
    replace: String,
    caseInsensitive: Bool = false
  ) -> BatchTrackerReplacePreview {
    var seenTorrentIDs = Set<TorrentID>()
    let uniqueTorrents = torrents.filter { seenTorrentIDs.insert($0.id).inserted }

    guard !find.isEmpty else {
      return BatchTrackerReplacePreview(
        totalSelectedTorrents: uniqueTorrents.count,
        matchedTorrentCount: 0,
        matchedTrackerCount: 0,
        invalidReplacementCount: 0,
        entries: [],
        torrentPlans: []
      )
    }

    let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
    var entries: [BatchTrackerReplacePreview.Entry] = []
    var plans: [BatchTrackerReplacePreview.TorrentPlan] = []

    for torrent in uniqueTorrents {
      let orderedTrackers = torrent.trackerStats.enumerated().sorted { lhs, rhs in
        if lhs.element.tier != rhs.element.tier {
          return lhs.element.tier < rhs.element.tier
        }
        return lhs.offset < rhs.offset
      }.map(\.element)

      struct CandidateTracker {
        let tracker: TrackerStat
        let isChanged: Bool
        let effectiveURL: String
        var validationError: String?
      }

      var candidates: [CandidateTracker] = []
      candidates.reserveCapacity(orderedTrackers.count)

      for tracker in orderedTrackers {
        let trimmedOriginal = tracker.announce.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawUpdated = tracker.announce.replacingOccurrences(
          of: find,
          with: replace,
          options: options
        )
        if rawUpdated == tracker.announce {
          candidates.append(
            CandidateTracker(
              tracker: tracker,
              isChanged: false,
              effectiveURL: trimmedOriginal,
              validationError: nil
            )
          )
        } else {
          switch TrackerURLValidator.normalizeAndValidate(rawUpdated) {
          case .success(let normalized):
            let isChanged = normalized != trimmedOriginal
            candidates.append(
              CandidateTracker(
                tracker: tracker,
                isChanged: isChanged,
                effectiveURL: normalized,
                validationError: nil
              )
            )
          case .failure(let error):
            candidates.append(
              CandidateTracker(
                tracker: tracker,
                isChanged: true,
                effectiveURL: rawUpdated,
                validationError: error.localizedDescription
              )
            )
          }
        }
      }

      // Detect duplicate URLs produced within the same torrent after replacement.
      var urlCounts: [String: Int] = [:]
      for candidate in candidates
      where candidate.validationError == nil && !candidate.effectiveURL.isEmpty {
        urlCounts[candidate.effectiveURL, default: 0] += 1
      }
      for index in candidates.indices
      where candidates[index].isChanged && candidates[index].validationError == nil {
        if (urlCounts[candidates[index].effectiveURL] ?? 0) > 1 {
          candidates[index].validationError =
            TrackerURLValidationError.duplicateURL.localizedDescription
        }
      }

      var replacements: [TorrentTrackerReplacement] = []
      var updatedTrackers: [TrackerStat] = []
      var torrentInvalidCount = 0

      for candidate in candidates {
        let tracker = candidate.tracker
        if candidate.isChanged {
          let redactedOriginal = SensitiveTextRedactor.redactTrackerURL(tracker.announce)
          let redactedUpdated = SensitiveTextRedactor.redactTrackerURL(candidate.effectiveURL)
          let isSameRedacted = (redactedOriginal == redactedUpdated)
          if candidate.validationError != nil {
            torrentInvalidCount += 1
          }
          entries.append(
            BatchTrackerReplacePreview.Entry(
              torrentID: torrent.id,
              torrentName: torrent.name,
              trackerID: tracker.id,
              originalAnnounce: tracker.announce,
              updatedAnnounce: candidate.effectiveURL,
              redactedOriginal: redactedOriginal,
              redactedUpdated: redactedUpdated,
              validationError: candidate.validationError,
              isSameRedactedPreview: isSameRedacted
            )
          )
          replacements.append(
            TorrentTrackerReplacement(
              id: tracker.id,
              announce: candidate.effectiveURL,
              expectedAnnounce: tracker.announce
            )
          )
          updatedTrackers.append(
            TrackerStat(
              id: tracker.id,
              announce: candidate.effectiveURL,
              scrape: tracker.scrape,
              host: tracker.host,
              tier: tracker.tier,
              lastAnnounceSucceeded: tracker.lastAnnounceSucceeded,
              lastAnnounceResult: tracker.lastAnnounceResult,
              lastAnnounceTime: tracker.lastAnnounceTime,
              lastAnnouncePeerCount: tracker.lastAnnouncePeerCount,
              nextAnnounceTime: tracker.nextAnnounceTime,
              seederCount: tracker.seederCount,
              leecherCount: tracker.leecherCount,
              downloadCount: tracker.downloadCount,
              hasAnnounced: tracker.hasAnnounced,
              announceState: tracker.announceState
            )
          )
        } else {
          updatedTrackers.append(tracker)
        }
      }

      if !replacements.isEmpty {
        let trackerList = TrackerListBuilder.serializeTrackerList(from: updatedTrackers)
        plans.append(
          BatchTrackerReplacePreview.TorrentPlan(
            torrentID: torrent.id,
            torrentName: torrent.name,
            replacements: replacements,
            trackerList: trackerList,
            invalidEntryCount: torrentInvalidCount
          )
        )
      }
    }

    let invalidCount = entries.reduce(0) { $0 + ($1.validationError != nil ? 1 : 0) }
    return BatchTrackerReplacePreview(
      totalSelectedTorrents: uniqueTorrents.count,
      matchedTorrentCount: plans.count,
      matchedTrackerCount: entries.count,
      invalidReplacementCount: invalidCount,
      entries: entries,
      torrentPlans: plans
    )
  }

  /// Returns sorted unique normalized tracker hosts found across `torrents`.
  public static func availableHosts(in torrents: [Torrent]) -> [String] {
    var hosts = Set<String>()
    for torrent in torrents {
      for host in torrent.allTrackerHosts {
        let normalized = TrackerHitAndRunOverride.normalizeHost(host)
        if !normalized.isEmpty {
          hosts.insert(normalized)
        }
      }
    }
    return hosts.sorted()
  }

  /// Group of torrent plans sharing the same resulting `trackerList`.
  public struct TrackerListGroup: Equatable, Sendable {
    /// Shared serialized `trackerList`.
    public let trackerList: String
    /// Torrent plans sharing `trackerList`.
    public let plans: [BatchTrackerReplacePreview.TorrentPlan]

    /// Creates a `TrackerListGroup`.
    public init(trackerList: String, plans: [BatchTrackerReplacePreview.TorrentPlan]) {
      self.trackerList = trackerList
      self.plans = plans
    }
  }

  /// Groups torrent plans by identical resulting `trackerList` for batched RPC calls.
  public static func groupedPlansByTrackerList(
    _ plans: [BatchTrackerReplacePreview.TorrentPlan]
  ) -> [TrackerListGroup] {
    var groupOrder: [String] = []
    var plansByTrackerList: [String: [BatchTrackerReplacePreview.TorrentPlan]] = [:]
    for plan in plans {
      if plansByTrackerList[plan.trackerList] == nil {
        groupOrder.append(plan.trackerList)
      }
      plansByTrackerList[plan.trackerList, default: []].append(plan)
    }
    return groupOrder.map { trackerList in
      TrackerListGroup(trackerList: trackerList, plans: plansByTrackerList[trackerList] ?? [])
    }
  }
}

/// Summary of an applied batch tracker replacement operation.
public struct BatchTrackerReplaceOutcome: Equatable, Sendable {
  /// Number of torrents successfully updated.
  public let updatedTorrentCount: Int
  /// Total number of tracker entries modified.
  public let updatedTrackerCount: Int
  /// Number of torrents that failed to update.
  public let failedTorrentCount: Int
  /// First redacted error message encountered, if any.
  public let firstErrorMessage: String?

  /// Creates a `BatchTrackerReplaceOutcome`.
  public init(
    updatedTorrentCount: Int,
    updatedTrackerCount: Int,
    failedTorrentCount: Int,
    firstErrorMessage: String?
  ) {
    self.updatedTorrentCount = updatedTorrentCount
    self.updatedTrackerCount = updatedTrackerCount
    self.failedTorrentCount = failedTorrentCount
    self.firstErrorMessage = firstErrorMessage
  }
}
