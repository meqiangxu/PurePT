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
    newAnnounce: String,
    in existing: [TrackerStat]
  ) throws -> TrackerMutationPlan {
    let normalized = try validatedURL(newAnnounce)
    guard let target = existing.first(where: { $0.id == trackerID }) else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker not found on this torrent.")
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
    from existing: [TrackerStat]
  ) throws -> TrackerMutationPlan {
    guard existing.contains(where: { $0.id == trackerID }) else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker not found on this torrent.")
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
}

struct BatchTrackerReplaceOutcome: Equatable, Sendable {
  let updatedTorrentCount: Int
  let updatedTrackerCount: Int
  let failedTorrentCount: Int
  let firstErrorMessage: String?
}
