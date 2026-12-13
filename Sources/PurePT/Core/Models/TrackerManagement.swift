import Darwin
import Foundation

enum TrackerURLValidationError: LocalizedError, Equatable, Sendable {
  case empty
  case containsWhitespace
  case unsupportedScheme
  case missingHost
  case invalidFormat
  case duplicateURL

  var errorDescription: String? {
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

enum TrackerURLValidator: Sendable {
  static let supportedSchemes: Set<String> = ["http", "https", "udp", "ws", "wss"]

  static func normalizeAndValidate(_ raw: String) -> Result<String, TrackerURLValidationError> {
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

  static func validateTrackerList(_ trackerList: String) throws {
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

struct TorrentTrackerReplacement: Equatable, Hashable, Sendable {
  let id: Int
  let announce: String
}

struct TorrentTrackerUpdate: Equatable, Sendable {
  var trackerAdd: [String]?
  var trackerRemove: [Int]?
  var trackerReplace: [TorrentTrackerReplacement]?
  var trackerList: String?

  init(
    trackerAdd: [String]? = nil,
    trackerRemove: [Int]? = nil,
    trackerReplace: [TorrentTrackerReplacement]? = nil,
    trackerList: String? = nil
  ) {
    self.trackerAdd = trackerAdd
    self.trackerRemove = trackerRemove
    self.trackerReplace = trackerReplace
    self.trackerList = trackerList
  }

  var hasMixedListAndLegacy: Bool {
    trackerList != nil
      && (trackerAdd != nil || trackerRemove != nil || trackerReplace != nil)
  }

  var hasLegacyMutations: Bool {
    !(trackerAdd?.isEmpty ?? true)
      || !(trackerRemove?.isEmpty ?? true)
      || !(trackerReplace?.isEmpty ?? true)
  }

  var hasAnyUpdate: Bool {
    trackerList != nil || hasLegacyMutations
  }
}

struct TrackerMutationPlan: Equatable, Sendable {
  let trackerList: String
  let legacyUpdate: TorrentTrackerUpdate
  let isNoOp: Bool
}

enum TrackerListBuilder: Sendable {
  static func serializeTrackerList(from trackers: [TrackerStat]) -> String {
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

  static func planAdd(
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

  static func planReplace(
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
      target.announce.trimmingCharacters(in: .whitespacesAndNewlines)
        != expectedAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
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
        trackerReplace: [TorrentTrackerReplacement(id: trackerID, announce: normalized)]
      ),
      isNoOp: false
    )
  }

  static func planRemove(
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
      target.announce.trimmingCharacters(in: .whitespacesAndNewlines)
        != expectedAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker is no longer available on this torrent.")
      )
    }
    let remaining = existing.filter { $0.id != trackerID }
    return TrackerMutationPlan(
      trackerList: serializeTrackerList(from: remaining),
      legacyUpdate: TorrentTrackerUpdate(trackerRemove: [trackerID]),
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

struct BatchTrackerReplacePreview: Equatable, Sendable {
  struct Entry: Identifiable, Equatable, Sendable {
    var id: String { "\(torrentID)-\(trackerID)" }
    let torrentID: Int
    let torrentName: String
    let trackerID: Int
    let originalAnnounce: String
    let updatedAnnounce: String
    let redactedOriginal: String
    let redactedUpdated: String
    let validationError: String?
    let isSameRedactedPreview: Bool
  }

  struct TorrentPlan: Identifiable, Equatable, Sendable {
    var id: Int { torrentID }
    let torrentID: Int
    let torrentName: String
    let replacements: [TorrentTrackerReplacement]
    let trackerList: String
    let invalidEntryCount: Int
  }

  let totalSelectedTorrents: Int
  let matchedTorrentCount: Int
  let matchedTrackerCount: Int
  let invalidReplacementCount: Int
  let entries: [Entry]
  let torrentPlans: [TorrentPlan]

  var canApply: Bool {
    matchedTrackerCount > 0 && invalidReplacementCount == 0
  }
}

enum BatchTrackerReplacePlanner: Sendable {
  static func preview(
    torrents: [Torrent],
    find: String,
    replace: String,
    caseInsensitive: Bool = false
  ) -> BatchTrackerReplacePreview {
    var seenTorrentIDs = Set<Int>()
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
            TorrentTrackerReplacement(id: tracker.id, announce: candidate.effectiveURL)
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

  static func availableHosts(in torrents: [Torrent]) -> [String] {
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

  struct TrackerListGroup: Equatable, Sendable {
    let trackerList: String
    let plans: [BatchTrackerReplacePreview.TorrentPlan]
  }

  static func groupedPlansByTrackerList(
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

struct BatchTrackerReplaceOutcome: Equatable, Sendable {
  let updatedTorrentCount: Int
  let updatedTrackerCount: Int
  let failedTorrentCount: Int
  let firstErrorMessage: String?
}
