import Foundation
import PurePTCore

/// Incrementally maintained case-folded search cache over a torrent's searchable fields.
struct TorrentSearchIndex: Sendable {
  static let fieldSeparator: Character = "\u{0000}"

  private var entriesByID: [TorrentID: String] = [:]
  private(set) var localeIdentifier: String
  private(set) var isBuilt: Bool = false

  internal private(set) var fullRebuildCountForTesting: Int = 0
  internal private(set) var incrementalUpdateCountForTesting: Int = 0

  internal var count: Int {
    entriesByID.count
  }

  init(localeIdentifier: String = L10n.currentLocale) {
    self.localeIdentifier = localeIdentifier
  }

  static func normalize(_ text: String, locale: Locale) -> String {
    text.folding(options: .caseInsensitive, locale: locale)
  }

  static func normalizeQuery(_ rawQuery: String, locale: Locale) -> String {
    normalize(rawQuery.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
  }

  static func searchableFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.name == rhs.name
      && lhs.downloadDir == rhs.downloadDir
      && lhs.error == rhs.error
      && lhs.errorString == rhs.errorString
      && lhs.labels == rhs.labels
      && lhs.primaryTrackerHost == rhs.primaryTrackerHost
      && lhs.trackerStats.count == rhs.trackerStats.count
      && zip(lhs.trackerStats, rhs.trackerStats).allSatisfy { left, right in
        left.hasAnnounced == right.hasAnnounced
          && left.lastAnnounceSucceeded == right.lastAnnounceSucceeded
          && left.lastAnnounceResult == right.lastAnnounceResult
          && left.displayHost == right.displayHost
      }
  }

  static func makeIndexedText(for torrent: Torrent, locale: Locale) -> String {
    let separator = String(fieldSeparator)
    var segments: [String] = []
    segments.reserveCapacity(4 + torrent.labels.count)

    func appendNormalized(_ raw: String) {
      let folded = normalize(raw, locale: locale)
        .replacingOccurrences(of: separator, with: "")
      if !folded.isEmpty {
        segments.append(folded)
      }
    }

    appendNormalized(torrent.name)
    appendNormalized(torrent.downloadDir)
    // Index only the redacted display error message so passkeys never enter the search index.
    if let displayError = torrent.displayErrorMessage {
      appendNormalized(displayError)
    }
    if let host = torrent.primaryTrackerHost {
      appendNormalized(host)
    }
    for label in torrent.labels {
      appendNormalized(label)
    }

    return segments.joined(separator: separator)
  }

  mutating func invalidate() {
    entriesByID.removeAll(keepingCapacity: false)
    isBuilt = false
  }

  mutating func rebuild(from torrents: [Torrent], localeIdentifier: String) {
    let locale = Locale(identifier: localeIdentifier)
    var nextEntries: [TorrentID: String] = [:]
    nextEntries.reserveCapacity(torrents.count)
    for torrent in torrents {
      nextEntries[torrent.id] = Self.makeIndexedText(for: torrent, locale: locale)
    }
    entriesByID = nextEntries
    self.localeIdentifier = localeIdentifier
    isBuilt = true
    fullRebuildCountForTesting += 1
  }

  mutating func ensureBuilt(torrents: [Torrent], localeIdentifier: String) {
    guard !isBuilt || self.localeIdentifier != localeIdentifier else { return }
    rebuild(from: torrents, localeIdentifier: localeIdentifier)
  }

  mutating func applyDelta(
    allTorrents: [Torrent],
    updated: [Torrent],
    removedIDs: [TorrentID],
    localeIdentifier: String
  ) {
    guard isBuilt else { return }
    if self.localeIdentifier != localeIdentifier {
      rebuild(from: allTorrents, localeIdentifier: localeIdentifier)
      return
    }
    for id in removedIDs {
      entriesByID.removeValue(forKey: id)
    }
    let locale = Locale(identifier: localeIdentifier)
    for torrent in updated {
      entriesByID[torrent.id] = Self.makeIndexedText(for: torrent, locale: locale)
    }
    if !updated.isEmpty || !removedIDs.isEmpty {
      incrementalUpdateCountForTesting += 1
    }
  }

  func matches(
    torrent: Torrent,
    normalizedQuery: String,
    rawTrimmedQuery: String,
    locale: Locale
  ) -> Bool {
    guard !normalizedQuery.isEmpty else { return true }

    if normalizedQuery.contains(Self.fieldSeparator) {
      return Self.matchesRawPerField(torrent: torrent, query: rawTrimmedQuery)
    }

    let indexedText =
      entriesByID[torrent.id] ?? Self.makeIndexedText(for: torrent, locale: locale)
    return indexedText.contains(normalizedQuery)
  }

  private static func matchesRawPerField(torrent: Torrent, query: String) -> Bool {
    if torrent.name.localizedCaseInsensitiveContains(query) { return true }
    if torrent.downloadDir.localizedCaseInsensitiveContains(query) { return true }
    if let displayError = torrent.displayErrorMessage,
      displayError.localizedCaseInsensitiveContains(query)
    {
      return true
    }
    if let host = torrent.primaryTrackerHost, host.localizedCaseInsensitiveContains(query) {
      return true
    }
    return torrent.labels.contains { $0.localizedCaseInsensitiveContains(query) }
  }
}

/// Coalesces rapid search keystrokes while committing clears and submits synchronously.
@MainActor
final class SearchInputDebouncer {
  static let defaultDebounceNanoseconds: UInt64 = 100_000_000

  private let debounceNanoseconds: UInt64
  private var pendingTask: Task<Void, Never>?
  private var latestDraft: String = ""
  private(set) var lastCommittedValue: String?

  internal var hasPendingCommit: Bool {
    pendingTask != nil
  }

  init(debounceNanoseconds: UInt64 = defaultDebounceNanoseconds) {
    self.debounceNanoseconds = debounceNanoseconds
  }

  func schedule(_ draft: String, onCommit: @escaping @MainActor (String) -> Void) {
    latestDraft = draft
    pendingTask?.cancel()
    pendingTask = nil

    if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      lastCommittedValue = draft
      onCommit(draft)
      return
    }

    let delay = debounceNanoseconds
    pendingTask = Task { @MainActor [weak self] in
      if delay > 0 {
        try? await Task.sleep(nanoseconds: delay)
      }
      guard !Task.isCancelled, let self else { return }
      self.pendingTask = nil
      self.lastCommittedValue = draft
      onCommit(draft)
    }
  }

  func flush(onCommit: @escaping @MainActor (String) -> Void) {
    pendingTask?.cancel()
    pendingTask = nil
    lastCommittedValue = latestDraft
    onCommit(latestDraft)
  }

  func consumeCommittedEcho(_ value: String) -> Bool {
    guard lastCommittedValue == value else { return false }
    lastCommittedValue = nil
    return true
  }

  func syncExternal(_ value: String) {
    pendingTask?.cancel()
    pendingTask = nil
    latestDraft = value
    lastCommittedValue = nil
  }

  func cancel() {
    pendingTask?.cancel()
    pendingTask = nil
  }
}
