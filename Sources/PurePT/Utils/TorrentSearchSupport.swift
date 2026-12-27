import Foundation
import PurePTCore

/// Incrementally maintained case-folded search cache over a torrent's searchable fields.
struct TorrentSearchIndex: Sendable {
  /// Pre-normalized and pre-tokenized query reused across every row in a search pass.
  struct PreparedQuery: Sendable {
    let normalizedQuery: String
    let tokens: [String]
    let usesRawPerField: Bool
    let locale: Locale

    var isEmpty: Bool {
      tokens.isEmpty
    }

    static func empty(locale: Locale) -> PreparedQuery {
      PreparedQuery(normalizedQuery: "", tokens: [], usesRawPerField: false, locale: locale)
    }
  }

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
    text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: locale
    )
  }

  static func normalizeQuery(_ rawQuery: String, locale: Locale) -> String {
    normalize(rawQuery.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
  }

  static func prepareQuery(_ rawQuery: String, locale: Locale) -> PreparedQuery {
    let rawTrimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rawTrimmed.isEmpty else {
      return .empty(locale: locale)
    }
    let normalized = normalize(rawTrimmed, locale: locale)
    guard !normalized.isEmpty else {
      return .empty(locale: locale)
    }
    if normalized.contains(fieldSeparator) {
      let tokens =
        rawTrimmed
        .components(separatedBy: .whitespacesAndNewlines)
        .map { normalize($0, locale: locale) }
        .filter { !$0.isEmpty }
      return PreparedQuery(
        normalizedQuery: normalized,
        tokens: tokens,
        usesRawPerField: true,
        locale: locale
      )
    }
    let tokens =
      normalized
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
    return PreparedQuery(
      normalizedQuery: normalized,
      tokens: tokens,
      usesRawPerField: false,
      locale: locale
    )
  }

  static func searchableFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.name == rhs.name
      && lhs.downloadDir == rhs.downloadDir
      && lhs.error == rhs.error
      && lhs.errorString == rhs.errorString
      && lhs.labels == rhs.labels
      && lhs.primaryTrackerHost == rhs.primaryTrackerHost
      && lhs.allTrackerHosts == rhs.allTrackerHosts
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
    segments.reserveCapacity(4 + torrent.allTrackerHosts.count + torrent.labels.count)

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
    for host in torrent.allTrackerHosts {
      appendNormalized(host)
    }
    if let host = torrent.primaryTrackerHost, !torrent.allTrackerHosts.contains(host) {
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

  func matches(torrent: Torrent, preparedQuery: PreparedQuery) -> Bool {
    guard !preparedQuery.isEmpty else { return true }

    if preparedQuery.usesRawPerField {
      return Self.matchesRawPerField(
        torrent: torrent,
        tokens: preparedQuery.tokens,
        locale: preparedQuery.locale
      )
    }

    let indexedText =
      entriesByID[torrent.id] ?? Self.makeIndexedText(for: torrent, locale: preparedQuery.locale)
    return preparedQuery.tokens.allSatisfy { indexedText.contains($0) }
  }

  func matches(
    torrent: Torrent,
    normalizedQuery: String,
    rawTrimmedQuery: String,
    locale: Locale
  ) -> Bool {
    guard !normalizedQuery.isEmpty else { return true }

    let usesRawPerField = normalizedQuery.contains(Self.fieldSeparator)
    let tokens: [String]
    if usesRawPerField {
      tokens =
        rawTrimmedQuery
        .components(separatedBy: .whitespacesAndNewlines)
        .map { Self.normalize($0, locale: locale) }
        .filter { !$0.isEmpty }
    } else {
      tokens =
        normalizedQuery
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
    }
    let preparedQuery = PreparedQuery(
      normalizedQuery: normalizedQuery,
      tokens: tokens,
      usesRawPerField: usesRawPerField,
      locale: locale
    )
    return matches(torrent: torrent, preparedQuery: preparedQuery)
  }

  private static func matchesRawPerField(
    torrent: Torrent,
    tokens: [String],
    locale: Locale
  ) -> Bool {
    guard !tokens.isEmpty else { return true }

    let foldedName = normalize(torrent.name, locale: locale)
    let foldedDir = normalize(torrent.downloadDir, locale: locale)
    let foldedError = torrent.displayErrorMessage.map { normalize($0, locale: locale) } ?? ""
    let foldedHosts = torrent.allTrackerHosts.map { normalize($0, locale: locale) }
    let foldedPrimaryHost = torrent.primaryTrackerHost.map { normalize($0, locale: locale) }
    let foldedLabels = torrent.labels.map { normalize($0, locale: locale) }

    return tokens.allSatisfy { token in
      if foldedName.contains(token) || foldedDir.contains(token) {
        return true
      }
      if !foldedError.isEmpty && foldedError.contains(token) {
        return true
      }
      if foldedHosts.contains(where: { $0.contains(token) }) {
        return true
      }
      if let foldedPrimaryHost, foldedPrimaryHost.contains(token) {
        return true
      }
      return foldedLabels.contains { $0.contains(token) }
    }
  }
}

/// Coalesces rapid search keystrokes while committing clears and submits synchronously.
@MainActor
final class SearchInputDebouncer {
  static let defaultDebounceNanoseconds: UInt64 = 100_000_000

  private let debounceNanoseconds: UInt64
  private let sleepOperation: @Sendable (UInt64) async throws -> Void
  private var pendingTask: Task<Void, Never>?
  private var latestDraft: String = ""
  private(set) var lastCommittedValue: String?

  internal var hasPendingCommit: Bool {
    pendingTask != nil
  }

  init(
    debounceNanoseconds: UInt64 = defaultDebounceNanoseconds,
    sleepOperation: @escaping @Sendable (UInt64) async throws -> Void = {
      try await Task.sleep(nanoseconds: $0)
    }
  ) {
    self.debounceNanoseconds = debounceNanoseconds
    self.sleepOperation = sleepOperation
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
    let sleep = sleepOperation
    pendingTask = Task { @MainActor [weak self] in
      if delay > 0 {
        try? await sleep(delay)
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
