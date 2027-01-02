import Foundation
import Observation

/// Lightweight, preformatted display snapshot for a single transfer row.
///
/// Explicitly distinguishes unavailable/missing telemetry (`nil` formatted as `"—"`) from
/// genuine zero values (`0.0%`, `0 B/s`, `0.00`, `Done`).
public struct TransferRowPresentation: Equatable, Identifiable, Sendable {
  /// Canonical torrent identifier.
  public let id: TorrentID
  /// Display name with a non-empty fallback when the daemon omits one.
  public let name: String
  /// Current torrent lifecycle status.
  public let status: TorrentStatus
  /// Localized status label.
  public let stateLabel: String
  /// SF Symbol name representing `status` or error state.
  public let stateSymbolName: String
  /// True when the torrent reports a local or tracker error.
  public let hasError: Bool
  /// Passkey-redacted error summary when `hasError` is true.
  public let redactedErrorMessage: String?
  /// Completion fraction in `0...1`, or `nil` when total size and metadata are not yet known.
  public let progress: Double?
  /// Formatted completion percentage, or a dash when unavailable.
  public let progressText: String
  /// Current download speed in bytes/sec (`0` is a genuine zero rate).
  public let rateDownload: Int64
  /// Current upload speed in bytes/sec (`0` is a genuine zero rate).
  public let rateUpload: Int64
  /// Formatted download rate, or a dash when unavailable.
  public let downloadRateText: String
  /// Formatted upload rate, or a dash when unavailable.
  public let uploadRateText: String
  /// Share ratio (`nil` when unavailable, `.infinity` when infinite, `0.0` when genuinely zero).
  public let ratio: Double?
  /// Formatted share ratio, or a dash when unavailable.
  public let ratioText: String
  /// Remaining ETA in seconds (`nil` when unavailable/unknown, `0` when done).
  public let etaSeconds: Int64?
  /// Formatted remaining time, or a dash when unavailable.
  public let etaText: String
  /// True when the torrent has a known positive effective size (or all files explicitly unwanted).
  public let isSizeKnown: Bool
  /// Formatted selected size, or a dash when metadata is unavailable.
  public let sizeText: String
  /// Primary tracker host when available.
  public let primaryTrackerHost: String?
  /// Unix timestamp when the torrent was added (used for stable ordering).
  public let addedDate: TimeInterval
  /// Local Hit & Run evaluation for this transfer under the active policy.
  public let hitAndRunEvaluation: HitAndRunEvaluation

  fileprivate static func displayName(for torrent: Torrent, locale: String) -> String {
    let title = SensitiveTextRedactor.redactTorrentSourceName(torrent.name, isTransferTitle: true)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard torrent.telemetry.name, !title.isEmpty else {
      return L10n.string("Untitled Torrent", locale: locale)
    }
    return title
  }

  private static func sameDouble(_ lhs: Double, _ rhs: Double) -> Bool {
    lhs == rhs || (lhs.isNaN && rhs.isNaN)
  }

  private static func isMetadataSizeMissing(
    for torrent: Torrent,
    hasAllFilesUnwanted: Bool
  ) -> Bool {
    torrent.totalSize == 0
      && torrent.sizeWhenDone == 0
      && !hasAllFilesUnwanted
      && torrent.status != .check
      && torrent.percentDone == 0
  }

  private static func hasSameHitAndRunInputs(
    _ lhs: Torrent,
    _ rhs: Torrent,
    lhsAllFilesUnwanted: Bool,
    rhsAllFilesUnwanted: Bool
  ) -> Bool {
    lhs.isPrivate == rhs.isPrivate
      && lhs.isPrivateUnknown == rhs.isPrivateUnknown
      && lhs.allTrackerHosts == rhs.allTrackerHosts
      && lhs.secondsSeeding == rhs.secondsSeeding
      && sameDouble(lhs.uploadRatio, rhs.uploadRatio)
      && lhs.downloadedEver == rhs.downloadedEver
      && lhsAllFilesUnwanted == rhsAllFilesUnwanted
      && lhs.sizeWhenDone == rhs.sizeWhenDone
      && lhs.totalSize == rhs.totalSize
      && lhs.leftUntilDone == rhs.leftUntilDone
      && lhs.doneDate == rhs.doneDate
      && lhs.status == rhs.status
      && sameDouble(lhs.percentDone, rhs.percentDone)
  }

  private static func hasSameErrorInputs(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.error == rhs.error
      && lhs.errorString == rhs.errorString
      && lhs.trackerStats == rhs.trackerStats
  }

  fileprivate static func reusing(
    previous: TransferRowPresentation?,
    previousTorrent: Torrent?,
    torrent: Torrent,
    hitAndRunPolicy: HitAndRunPolicy,
    previousHitAndRunPolicy: HitAndRunPolicy?,
    locale: String,
    reusedPresentationCount: inout Int
  ) -> TransferRowPresentation {
    guard let previous, let previousTorrent else {
      return TransferRowPresentation(
        torrent: torrent,
        hitAndRunPolicy: hitAndRunPolicy,
        locale: locale
      )
    }

    let samePolicy = previousHitAndRunPolicy == hitAndRunPolicy
    if samePolicy && previousTorrent == torrent {
      reusedPresentationCount += 1
      return previous
    }

    let allFilesUnwanted = torrent.hasAllFilesUnwanted
    let prevAllFilesUnwanted = previousTorrent.hasAllFilesUnwanted
    let metadataSizeMissing = isMetadataSizeMissing(
      for: torrent,
      hasAllFilesUnwanted: allFilesUnwanted
    )
    let prevMetadataSizeMissing = isMetadataSizeMissing(
      for: previousTorrent,
      hasAllFilesUnwanted: prevAllFilesUnwanted
    )

    let sameNameInputs =
      previousTorrent.name == torrent.name
      && previousTorrent.telemetry.name == torrent.telemetry.name
    let name = sameNameInputs ? previous.name : displayName(for: torrent, locale: locale)

    let sameErrorInputs = hasSameErrorInputs(previousTorrent, torrent)
    let hasError = sameErrorInputs ? previous.hasError : torrent.hasError
    let redactedErrorMessage =
      sameErrorInputs ? previous.redactedErrorMessage : torrent.displayErrorMessage

    let sameStatusInputs =
      previousTorrent.status == torrent.status
      && previousTorrent.telemetry.status == torrent.telemetry.status
    let stateLabel =
      sameStatusInputs
      ? previous.stateLabel
      : (torrent.telemetry.status ? torrent.status.label(locale: locale) : "—")
    let stateSymbolName =
      (sameStatusInputs && previous.hasError == hasError)
      ? previous.stateSymbolName
      : (hasError
        ? "exclamationmark.triangle.fill"
        : (torrent.telemetry.status ? torrent.status.symbolName : "questionmark.circle"))

    let effectiveBytes =
      allFilesUnwanted
      ? 0 : (torrent.sizeWhenDone > 0 ? torrent.sizeWhenDone : torrent.totalSize)
    let prevEffectiveBytes =
      prevAllFilesUnwanted
      ? 0
      : (previousTorrent.sizeWhenDone > 0
        ? previousTorrent.sizeWhenDone : previousTorrent.totalSize)
    let isSizeKnown = !metadataSizeMissing
    let sizeText =
      (prevMetadataSizeMissing == metadataSizeMissing && prevEffectiveBytes == effectiveBytes)
      ? previous.sizeText
      : (metadataSizeMissing ? "—" : Formatters.compactBytes(effectiveBytes))

    let metrics = torrent.telemetry
    let prevMetrics = previousTorrent.telemetry
    let hasProgress = torrent.status == .check ? metrics.recheck : metrics.progress
    let prevHasProgress =
      previousTorrent.status == .check ? prevMetrics.recheck : prevMetrics.progress
    let rawProgress = torrent.status == .check ? torrent.recheckProgress : torrent.percentDone
    let prevRawProgress =
      previousTorrent.status == .check
      ? previousTorrent.recheckProgress : previousTorrent.percentDone
    let sameProgressInputs =
      prevMetadataSizeMissing == metadataSizeMissing
      && prevHasProgress == hasProgress
      && previousTorrent.status == torrent.status
      && prevAllFilesUnwanted == allFilesUnwanted
      && sameDouble(prevRawProgress, rawProgress)
    let progress: Double?
    let progressText: String
    if sameProgressInputs {
      progress = previous.progress
      progressText = previous.progressText
    } else if metadataSizeMissing || !hasProgress {
      progress = nil
      progressText = "—"
    } else {
      let displayed: Double
      if !rawProgress.isFinite || (torrent.status != .check && allFilesUnwanted) {
        displayed = 0
      } else {
        displayed = min(max(rawProgress, 0), 1)
      }
      progress = displayed
      progressText = Formatters.percent(displayed)
    }

    let downloadRateText =
      (prevMetrics.download == metrics.download
        && previousTorrent.rateDownload == torrent.rateDownload)
      ? previous.downloadRateText
      : (metrics.download ? Formatters.compactSpeed(torrent.rateDownload) : "—")
    let uploadRateText =
      (prevMetrics.upload == metrics.upload && previousTorrent.rateUpload == torrent.rateUpload)
      ? previous.uploadRateText
      : (metrics.upload ? Formatters.compactSpeed(torrent.rateUpload) : "—")

    let sameRatioInputs =
      prevMetrics.ratio == metrics.ratio
      && sameDouble(previousTorrent.uploadRatio, torrent.uploadRatio)
    let ratio: Double?
    let ratioText: String
    if sameRatioInputs {
      ratio = previous.ratio
      ratioText = previous.ratioText
    } else if torrent.uploadRatio == -2 || torrent.uploadRatio == .infinity {
      ratio = .infinity
      ratioText = "∞"
    } else if !metrics.ratio || torrent.uploadRatio.isNaN || torrent.uploadRatio < 0 {
      ratio = nil
      ratioText = "—"
    } else {
      ratio = torrent.uploadRatio
      ratioText = Formatters.ratio(torrent.uploadRatio)
    }

    let etaSeconds: Int64?
    let etaText: String
    if previousTorrent.eta == torrent.eta {
      etaSeconds = previous.etaSeconds
      etaText = previous.etaText
    } else if torrent.eta < 0 {
      etaSeconds = nil
      etaText = "—"
    } else {
      etaSeconds = torrent.eta
      etaText = Formatters.eta(torrent.eta)
    }

    let evaluation =
      (samePolicy
        && hasSameHitAndRunInputs(
          previousTorrent,
          torrent,
          lhsAllFilesUnwanted: prevAllFilesUnwanted,
          rhsAllFilesUnwanted: allFilesUnwanted
        ))
      ? previous.hitAndRunEvaluation
      : hitAndRunPolicy.evaluate(for: torrent)

    reusedPresentationCount += 1
    return TransferRowPresentation(
      id: torrent.id,
      name: name,
      status: torrent.status,
      stateLabel: stateLabel,
      stateSymbolName: stateSymbolName,
      hasError: hasError,
      redactedErrorMessage: redactedErrorMessage,
      progress: progress,
      progressText: progressText,
      rateDownload: torrent.rateDownload,
      rateUpload: torrent.rateUpload,
      downloadRateText: downloadRateText,
      uploadRateText: uploadRateText,
      ratio: ratio,
      ratioText: ratioText,
      etaSeconds: etaSeconds,
      etaText: etaText,
      isSizeKnown: isSizeKnown,
      sizeText: sizeText,
      primaryTrackerHost: torrent.primaryTrackerHost,
      addedDate: torrent.addedDate,
      hitAndRunEvaluation: evaluation
    )
  }

  private init(
    id: TorrentID,
    name: String,
    status: TorrentStatus,
    stateLabel: String,
    stateSymbolName: String,
    hasError: Bool,
    redactedErrorMessage: String?,
    progress: Double?,
    progressText: String,
    rateDownload: Int64,
    rateUpload: Int64,
    downloadRateText: String,
    uploadRateText: String,
    ratio: Double?,
    ratioText: String,
    etaSeconds: Int64?,
    etaText: String,
    isSizeKnown: Bool,
    sizeText: String,
    primaryTrackerHost: String?,
    addedDate: TimeInterval,
    hitAndRunEvaluation: HitAndRunEvaluation
  ) {
    self.id = id
    self.name = name
    self.status = status
    self.stateLabel = stateLabel
    self.stateSymbolName = stateSymbolName
    self.hasError = hasError
    self.redactedErrorMessage = redactedErrorMessage
    self.progress = progress
    self.progressText = progressText
    self.rateDownload = rateDownload
    self.rateUpload = rateUpload
    self.downloadRateText = downloadRateText
    self.uploadRateText = uploadRateText
    self.ratio = ratio
    self.ratioText = ratioText
    self.etaSeconds = etaSeconds
    self.etaText = etaText
    self.isSizeKnown = isSizeKnown
    self.sizeText = sizeText
    self.primaryTrackerHost = primaryTrackerHost
    self.addedDate = addedDate
    self.hitAndRunEvaluation = hitAndRunEvaluation
  }

  /// Builds a row presentation from a `Torrent` model value and optional H&R policy.
  public init(torrent: Torrent, hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy()) {
    self.init(torrent: torrent, hitAndRunPolicy: hitAndRunPolicy, locale: L10n.currentLocale)
  }

  fileprivate init(
    torrent: Torrent,
    hitAndRunPolicy: HitAndRunPolicy,
    locale: String
  ) {
    self.id = torrent.id
    self.name = Self.displayName(for: torrent, locale: locale)
    self.status = torrent.status
    self.hasError = torrent.hasError
    self.redactedErrorMessage = torrent.displayErrorMessage
    self.stateLabel = torrent.telemetry.status ? torrent.status.label(locale: locale) : "—"
    self.stateSymbolName =
      torrent.hasError
      ? "exclamationmark.triangle.fill"
      : (torrent.telemetry.status ? torrent.status.symbolName : "questionmark.circle")

    let allFilesUnwanted = torrent.hasAllFilesUnwanted
    let metadataSizeMissing = Self.isMetadataSizeMissing(
      for: torrent,
      hasAllFilesUnwanted: allFilesUnwanted
    )

    self.isSizeKnown = !metadataSizeMissing
    let effectiveBytes =
      allFilesUnwanted
      ? 0 : (torrent.sizeWhenDone > 0 ? torrent.sizeWhenDone : torrent.totalSize)
    self.sizeText = metadataSizeMissing ? "—" : Formatters.compactBytes(effectiveBytes)
    let metrics = torrent.telemetry
    let hasProgress = torrent.status == .check ? metrics.recheck : metrics.progress
    if metadataSizeMissing || !hasProgress {
      self.progress = nil
      self.progressText = "—"
    } else {
      let rawProgress = torrent.status == .check ? torrent.recheckProgress : torrent.percentDone
      let displayed: Double
      if !rawProgress.isFinite || (torrent.status != .check && allFilesUnwanted) {
        displayed = 0
      } else {
        displayed = min(max(rawProgress, 0), 1)
      }
      self.progress = displayed
      self.progressText = Formatters.percent(displayed)
    }

    self.rateDownload = torrent.rateDownload
    self.rateUpload = torrent.rateUpload
    self.downloadRateText = metrics.download ? Formatters.compactSpeed(torrent.rateDownload) : "—"
    self.uploadRateText = metrics.upload ? Formatters.compactSpeed(torrent.rateUpload) : "—"

    if torrent.uploadRatio == -2 || torrent.uploadRatio == .infinity {
      self.ratio = .infinity
      self.ratioText = "∞"
    } else if !metrics.ratio || torrent.uploadRatio.isNaN || torrent.uploadRatio < 0 {
      self.ratio = nil
      self.ratioText = "—"
    } else {
      self.ratio = torrent.uploadRatio
      self.ratioText = Formatters.ratio(torrent.uploadRatio)
    }

    if torrent.eta < 0 {
      self.etaSeconds = nil
      self.etaText = "—"
    } else {
      self.etaSeconds = torrent.eta
      self.etaText = Formatters.eta(torrent.eta)
    }

    self.primaryTrackerHost = torrent.primaryTrackerHost
    self.addedDate = torrent.addedDate
    self.hitAndRunEvaluation = hitAndRunPolicy.evaluate(for: torrent)
  }
}

/// Foreground/background lifecycle phase for mobile transfer polling.
public enum TransferSceneActivity: Equatable, Sendable {
  /// App is active in the foreground and eligible for periodic polling.
  case active
  /// App is temporarily inactive (e.g. app switcher or system overlay); polling pauses.
  case inactive
  /// App is in the background; polling pauses.
  case background
}

/// Reason why previously fetched transfer data is currently considered stale.
public enum TransferStaleReason: Equatable, Sendable {
  /// Most recent refresh failed; polling is backing off.
  case refreshFailed(message: String, consecutiveFailures: Int, nextRetryDelay: TimeInterval?)
  /// Foreground polling paused while inactive or backgrounded; awaiting fresh sync.
  case pausedInBackground
  /// Elapsed time since the last successful refresh exceeded the freshness threshold.
  case agedOut
}

/// Freshness state indicating whether displayed transfer telemetry is current or stale.
public enum TransferFreshnessState: Equatable, Sendable {
  /// No successful sync has completed yet for the current server.
  case initial
  /// Latest sync succeeded at `lastUpdated` and is within freshness bounds.
  case fresh(lastUpdated: Date)
  /// Displayed data may be outdated because of a failure, pause, or elapsed age.
  case stale(lastUpdated: Date?, reason: TransferStaleReason)

  /// True when the state is `.stale`.
  public var isStale: Bool {
    if case .stale = self { return true }
    return false
  }

  /// Most recent successful sync timestamp, if any.
  public var lastUpdatedDate: Date? {
    switch self {
    case .initial:
      return nil
    case .fresh(let date):
      return date
    case .stale(let date, _):
      return date
    }
  }
}

/// High-level content state for the transfer list UI.
public enum TransferListViewState: Equatable, Sendable {
  /// No server profile is configured.
  case noServer
  /// Saved server metadata or Keychain credentials require attention before polling.
  case configurationUnavailable(message: String)
  /// Initial sync is in progress with no cached transfers yet.
  case loading
  /// Initial sync succeeded and the remote server has zero transfers.
  case empty
  /// Remote server has transfers, but active filters or search match none.
  case noResults(totalCount: Int)
  /// One or more filtered transfers are available to display.
  case populated
  /// Initial sync failed with no cached transfers to fall back to.
  case failed(message: String)
}

/// Incrementally maintained case-, diacritic-, and width-insensitive local search index.
///
/// Indexes only redacted display fields so passkeys never enter the search cache.
public struct TransferSearchIndex: Sendable {
  /// Pre-normalized and pre-tokenized query reused across every row in a search pass.
  public struct PreparedQuery: Equatable, Sendable {
    /// Normalized query string.
    public let normalizedQuery: String
    /// Whitespace-separated normalized query tokens (all tokens must match).
    public let tokens: [String]
    /// Locale used for folding.
    public let locale: Locale

    /// True when no searchable tokens exist.
    public var isEmpty: Bool {
      tokens.isEmpty
    }

    /// Empty query matching all transfers.
    public static func empty(locale: Locale) -> PreparedQuery {
      PreparedQuery(normalizedQuery: "", tokens: [], locale: locale)
    }
  }

  private static let fieldSeparator = "\u{0000}"

  private var entriesByID: [TorrentID: String] = [:]
  private(set) var localeIdentifier: String
  private(set) var isBuilt: Bool = false

  /// Creates an empty search index configured for `localeIdentifier`.
  public init(localeIdentifier: String = L10n.currentLocale) {
    self.localeIdentifier = localeIdentifier
  }

  /// Normalizes `text` using case-, diacritic-, and width-insensitive folding.
  public static func normalize(_ text: String, locale: Locale) -> String {
    text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: locale
    )
  }

  /// Prepares a raw user search string into normalized tokens.
  public static func prepareQuery(_ rawQuery: String, locale: Locale) -> PreparedQuery {
    let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .empty(locale: locale)
    }
    let normalized = normalize(trimmed, locale: locale)
    guard !normalized.isEmpty else {
      return .empty(locale: locale)
    }
    let tokens =
      normalized
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
    return PreparedQuery(normalizedQuery: normalized, tokens: tokens, locale: locale)
  }

  /// Builds the concatenated searchable text for `torrent` using only redacted display fields.
  public static func makeIndexedText(for torrent: Torrent, locale: Locale) -> String {
    var segments: [String] = []
    segments.reserveCapacity(4 + torrent.allTrackerHosts.count + torrent.labels.count)

    func appendNormalized(_ raw: String) {
      let folded = normalize(raw, locale: locale)
        .replacingOccurrences(of: fieldSeparator, with: "")
      if !folded.isEmpty {
        segments.append(folded)
      }
    }

    appendNormalized(TransferRowPresentation.displayName(for: torrent, locale: locale.identifier))
    appendNormalized(SensitiveTextRedactor.redactSensitiveText(torrent.downloadDir))
    if let displayError = torrent.displayErrorMessage {
      appendNormalized(displayError)
    }
    for host in torrent.allTrackerHosts {
      appendNormalized(host)
    }
    if let primaryHost = torrent.primaryTrackerHost,
      !torrent.allTrackerHosts.contains(primaryHost)
    {
      appendNormalized(primaryHost)
    }
    for label in torrent.labels {
      appendNormalized(SensitiveTextRedactor.redactSensitiveText(label))
    }

    return segments.joined(separator: fieldSeparator)
  }

  /// Clears all cached search entries.
  public mutating func invalidate() {
    entriesByID.removeAll(keepingCapacity: false)
    isBuilt = false
  }

  /// Rebuilds the entire index from `torrents`.
  public mutating func rebuild(from torrents: [Torrent], localeIdentifier: String) {
    let locale = Locale(identifier: localeIdentifier)
    var next: [TorrentID: String] = [:]
    next.reserveCapacity(torrents.count)
    for torrent in torrents {
      next[torrent.id] = Self.makeIndexedText(for: torrent, locale: locale)
    }
    entriesByID = next
    self.localeIdentifier = localeIdentifier
    isBuilt = true
  }

  /// Builds a complete index from `torrents`, returning `nil` if cancelled.
  static func build(
    from torrents: [Torrent],
    localeIdentifier: String,
    respectCancellation: Bool
  ) -> TransferSearchIndex? {
    let locale = Locale(identifier: localeIdentifier)
    var next: [TorrentID: String] = [:]
    next.reserveCapacity(torrents.count)
    for (index, torrent) in torrents.enumerated() {
      if respectCancellation, index & 63 == 0, Task.isCancelled {
        return nil
      }
      next[torrent.id] = Self.makeIndexedText(for: torrent, locale: locale)
    }
    var index = TransferSearchIndex(localeIdentifier: localeIdentifier)
    index.entriesByID = next
    index.isBuilt = true
    return index
  }

  /// Ensures the index is populated for `localeIdentifier`.
  public mutating func ensureBuilt(torrents: [Torrent], localeIdentifier: String) {
    guard !isBuilt || self.localeIdentifier != localeIdentifier else { return }
    rebuild(from: torrents, localeIdentifier: localeIdentifier)
  }

  /// Incrementally updates cached search text for changed and removed torrents.
  public mutating func applyDelta(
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
  }

  /// Returns true when every token in `preparedQuery` appears in the searchable text of `torrent`.
  public func matches(torrent: Torrent, preparedQuery: PreparedQuery) -> Bool {
    guard !preparedQuery.isEmpty else { return true }
    let indexedText =
      entriesByID[torrent.id] ?? Self.makeIndexedText(for: torrent, locale: preparedQuery.locale)
    return preparedQuery.tokens.allSatisfy { indexedText.contains($0) }
  }
}

/// Coordinates remote transfer browsing, local search/filtering, incremental delta sync,
/// out-of-order response rejection, and lifecycle-aware polling with backoff.
@MainActor
@Observable
public final class RemoteTransferBrowser {
  /// Default elapsed duration (in seconds) after which an unrefreshed snapshot becomes stale.
  public nonisolated static let defaultStaleThreshold: TimeInterval = 30.0
  /// Maximum bounded full-sync retries when a backend reports unresolved identity changes.
  private static let maxUnresolvedIdentityRetries: Int = 2

  /// Currently configured server profile, or `nil` when no server is connected.
  public private(set) var serverProfile: ServerProfile?
  /// All torrents currently known from the remote server.
  public private(set) var torrents: [Torrent] = []
  /// Filtered, sorted, preformatted rows ready for lazy list rendering.
  public private(set) var visibleRows: [TransferRowPresentation] = []
  /// Per-filter transfer counts computed over `torrents`.
  public private(set) var filterCounts: [TorrentFilter: Int] = [:]
  /// Active status filter (preserved across refreshes).
  public private(set) var activeFilter: TorrentFilter = .all
  /// Active local search query (preserved across refreshes).
  public private(set) var searchQuery: String = ""
  /// Currently selected transfer ID (preserved across refreshes unless removed from server).
  public private(set) var selectedTorrentID: TorrentID?
  /// High-level content state for the transfer browser view.
  public private(set) var viewState: TransferListViewState = .noServer
  /// Freshness state indicating whether displayed telemetry is current or stale.
  public private(set) var freshnessState: TransferFreshnessState = .initial
  /// A new session invalidates any assessment obtained from the previous daemon.
  @ObservationIgnored public var onSessionChange: (() -> Void)?
  /// Called when the latest server refresh fails, so consumers can invalidate safety state.
  @ObservationIgnored public var onRefreshFailure: (() -> Void)?
  /// True while at least one fetch is currently in flight.
  public private(set) var isRefreshing: Bool = false
  /// True while the redacted search index is being built off the main actor.
  public private(set) var isSearchIndexing: Bool = false
  /// Aggregate download speed in bytes/sec across the server, or nil when unavailable.
  public private(set) var aggregateDownloadSpeed: Int64?
  /// Aggregate upload speed in bytes/sec across the server, or nil when unavailable.
  public private(set) var aggregateUploadSpeed: Int64?
  /// Current app scene activity controlling foreground polling.
  public private(set) var sceneActivity: TransferSceneActivity = .active
  /// Deadline of the active retry sleep, cleared when polling starts or is cancelled.
  public private(set) var retryDeadline: Date?
  /// Adaptive backoff policy tracking consecutive poll failures.
  public private(set) var backoffPolicy = PollingBackoffPolicy()
  /// Number of currently executing polling loops (invariant: always `0` or `1`).
  public private(set) var activePollingLoopCount: Int = 0
  /// Total number of polling loop cycles executed (for diagnostics and tests).
  public private(set) var pollingCycleCount: Int = 0

  /// Active local Hit & Run policy applied to row badges and the H&R filter.
  public private(set) var hitAndRunPolicy: HitAndRunPolicy

  private let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  private let basePollingInterval: TimeInterval
  private let staleThreshold: TimeInterval
  private let now: @Sendable () -> Date
  private let sleepOperation: @Sendable (TimeInterval) async throws -> Void

  private var activeBackend: (any TorrentBackend)?
  private var identityIndex: TorrentDeltaIdentityIndex?
  private var summedDownloadSpeed: Int64?
  private var summedUploadSpeed: Int64?
  private var presentationsByID: [TorrentID: TransferRowPresentation] = [:]
  private var presentationsLocaleID: String = L10n.currentLocale
  private var presentationsHitAndRunPolicy: HitAndRunPolicy
  private var localizationEpoch: UInt64 = 0
  private var searchIndex = TransferSearchIndex()
  private var searchIndexGeneration: UInt64 = 0
  private var searchIndexBuildLocale: String?
  private var searchIndexBuildGeneration: UInt64?
  private var searchIndexBuildServerGeneration: UInt64?
  private var pendingSearchIndexUpdates: [TorrentID: Torrent] = [:]
  private var pendingSearchIndexRemovals: Set<TorrentID> = []
  @ObservationIgnored private var searchIndexBuildTask: Task<Void, Never>?
  @ObservationIgnored private var fullSyncPrepareWorkers:
    [UUID: Task<PreparedFullSyncSnapshot?, Never>] = [:]
  @ObservationIgnored
  var searchIndexBuilderForTesting:
    (@Sendable ([Torrent], String, AppLanguageMode) async -> TransferSearchIndex?)?
  @ObservationIgnored
  var fullSyncPreparationHookForTesting: (@Sendable (String, Int) async -> Void)?
  @ObservationIgnored private(set) var lastFullSyncReusedPresentationCountForTesting: Int = 0
  @ObservationIgnored private(set) var lastFullSyncPrepareCountForTesting: Int = 0
  @ObservationIgnored private(set) var searchIndexBuildCountForTesting: Int = 0
  @ObservationIgnored private(set) var searchIndexIncrementalUpdateCountForTesting: Int = 0
  var isSearchIndexBuiltForTesting: Bool { searchIndex.isBuilt }
  var searchIndexBuildTaskForTesting: Task<Void, Never>? { searchIndexBuildTask }
  private var hasCompletedInitialFullSync: Bool = false
  private var needsFullSync: Bool = false
  private var needsErrorTrackerInspection: Bool = false
  private var errorInspectionFailed: Bool = false
  private var lastSyncedSession: BackendSessionSyncState?
  private var deltasSinceFullSync = 0
  private var lastUpdated: Date?
  private var lastInitialFailureMessage: String?
  private var localizedFailure: LocalizedFailure?

  // Keep only app-authored failure categories. Never cache raw server errors or credentials.
  private enum LocalizedFailure {
    case sessionChanged, profileChanged, forbidden, unauthorized, missingSessionID

    func message(for profile: ServerProfile) -> String {
      switch self {
      case .sessionChanged:
        return L10n.string("Server session changed while syncing. Please retry.")
      case .profileChanged:
        return TransmissionRPCError.profileChanged.localizedDescription
      case .forbidden:
        let diagnosis = ServerConnectionErrorClassifier.classify(
          error: TransmissionRPCError.forbidden, rawTransportError: nil, profile: profile)
        return ([diagnosis.message] + diagnosis.recoverySteps.prefix(1)).joined(separator: " ")
      case .unauthorized:
        return TransmissionRPCError.unauthorized.localizedDescription
      case .missingSessionID:
        return TransmissionRPCError.missingSessionID.localizedDescription
      }
    }
  }

  private var serverGeneration: UInt64 = 0
  private var requestSequence: UInt64 = 0
  private var lastAppliedSequence: UInt64 = 0
  private var lastAppliedFullSyncSequence: UInt64 = 0
  private var activeFetchCount: Int = 0
  private var manualRefreshes: [UUID: Task<Void, Never>] = [:]
  private var errorInspectionTaskID: UUID?
  private var errorInspectionTask: Task<Void, Never>?

  /// True while an automatic error-tracker inspection refresh is queued or in flight.
  public var isAwaitingErrorInspectionRefresh: Bool {
    errorInspectionTask != nil
  }

  @ObservationIgnored private var pollingLoopTask: Task<Void, Never>?
  private var pollingLoopToken: UInt64 = 0
  private var activePollingLoopTokens: Set<UInt64> = []
  private var inFlightPeriodicFetchTask: Task<Void, Never>?

  /// Creates a `RemoteTransferBrowser`.
  public init(
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend = {
      TorrentBackendFactory.makeBackend(profile: $0)
    },
    initialSceneActivity: TransferSceneActivity = .active,
    basePollingInterval: TimeInterval = PollingBackoffPolicy.defaultPollingInterval,
    staleThreshold: TimeInterval = RemoteTransferBrowser.defaultStaleThreshold,
    now: @escaping @Sendable () -> Date = Date.init,
    sleepOperation: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
      try await Task.sleep(for: .seconds(seconds))
    },
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy()
  ) {
    self.backendFactory = backendFactory
    self.sceneActivity = initialSceneActivity
    self.basePollingInterval = PollingBackoffPolicy.sanitizePollingInterval(basePollingInterval)
    self.staleThreshold = staleThreshold.isFinite && staleThreshold > 0 ? staleThreshold : 30.0
    self.now = now
    self.sleepOperation = sleepOperation
    self.hitAndRunPolicy = hitAndRunPolicy
    self.presentationsHitAndRunPolicy = hitAndRunPolicy
    self.filterCounts = Self.emptyFilterCounts()
  }

  deinit {
    pollingLoopTask?.cancel()
    searchIndexBuildTask?.cancel()
    for worker in fullSyncPrepareWorkers.values { worker.cancel() }
  }

  /// Currently selected transfer presentation, if still present in `torrents`.
  public var selectedPresentation: TransferRowPresentation? {
    guard let selectedTorrentID else { return nil }
    return presentationsByID[selectedTorrentID]
  }

  /// Returns the latest cached `Torrent` snapshot for `id`, if loaded.
  public func torrent(for id: TorrentID) -> Torrent? {
    torrents.first { $0.id == id }
  }

  /// Updates the active local H&R policy and refreshes row badges and filter counts immediately.
  public func updateHitAndRunPolicy(_ policy: HitAndRunPolicy) {
    guard hitAndRunPolicy != policy else { return }
    hitAndRunPolicy = policy
    var nextPresentations: [TorrentID: TransferRowPresentation] = [:]
    nextPresentations.reserveCapacity(torrents.count)
    for torrent in torrents {
      nextPresentations[torrent.id] = TransferRowPresentation(
        torrent: torrent,
        hitAndRunPolicy: policy
      )
    }
    presentationsByID = nextPresentations
    presentationsLocaleID = L10n.currentLocale
    presentationsHitAndRunPolicy = policy
    recomputeFilterCountsAndRates()
    recomputeVisibleRows(didSnapshotOrPresentationChange: true)
  }

  /// Rebuilds cached row presentations and search text for the active `L10n.currentLocale` while
  /// preserving the active filter, search query, and selected transfer.
  public func refreshLocalization() {
    localizationEpoch &+= 1
    if let localizedFailure, let profile = serverProfile,
      case .stale(let date, .refreshFailed(_, let failures, let delay)) = freshnessState
    {
      let message = ServerConnectionErrorClassifier.redact(
        localizedFailure.message(for: profile), secrets: [profile.password])
      freshnessState = .stale(
        lastUpdated: date,
        reason: .refreshFailed(
          message: message, consecutiveFailures: failures, nextRetryDelay: delay)
      )
      if !hasCompletedInitialFullSync {
        lastInitialFailureMessage = message
        if case .failed = viewState { viewState = .failed(message: message) }
      } else if activeFilter == .errors, needsErrorTrackerInspection, errorInspectionFailed,
        case .failed = viewState
      {
        viewState = .failed(message: message)
      }
    }
    let localeID = L10n.currentLocale
    var nextPresentations: [TorrentID: TransferRowPresentation] = [:]
    nextPresentations.reserveCapacity(torrents.count)
    for torrent in torrents {
      nextPresentations[torrent.id] = TransferRowPresentation(
        torrent: torrent,
        hitAndRunPolicy: hitAndRunPolicy
      )
    }
    presentationsByID = nextPresentations
    presentationsLocaleID = localeID
    presentationsHitAndRunPolicy = hitAndRunPolicy
    let indexLocaleMismatch = searchIndex.isBuilt && searchIndex.localeIdentifier != localeID
    let buildLocaleMismatch = searchIndexBuildTask != nil && searchIndexBuildLocale != localeID
    if indexLocaleMismatch || buildLocaleMismatch {
      invalidateSearchIndex()
    }
    recomputeVisibleRows(didSnapshotOrPresentationChange: true)
  }

  /// Updates saved directory presets on the active profile without resetting polling or rows.
  public func updateDirectoryPresets(_ presets: [String]) {
    guard serverProfile != nil else { return }
    serverProfile?.downloadDirPresets = presets
  }

  /// Configures the active server profile, resetting cached data when the server changes.
  ///
  /// Starts foreground polling automatically when `profile` is non-nil and `sceneActivity` is
  /// `.active`.
  public func configureServer(_ profile: ServerProfile?) {
    if profile == serverProfile,
      !(profile == nil && isConfigurationUnavailableState)
    {
      if profile != nil, sceneActivity == .active, pollingLoopTask == nil,
        manualRefreshes.isEmpty
      {
        startPollingLoop(immediateRefresh: !hasCompletedInitialFullSync, forceFullSync: false)
      }
      return
    }

    resetServerState()
    serverProfile = profile

    guard let profile else {
      activeBackend = nil
      viewState = .noServer
      return
    }

    activeBackend = backendFactory(profile)
    viewState = .loading
    if sceneActivity == .active {
      startPollingLoop(immediateRefresh: true, forceFullSync: true)
    }
  }

  /// Stops polling and surfaces a server configuration or Keychain error instead of `.noServer`.
  public func configureUnavailable(message: String) {
    let redacted = SensitiveTextRedactor.redactSensitiveText(message)
    if serverProfile == nil, viewState == .configurationUnavailable(message: redacted) {
      return
    }
    resetServerState()
    serverProfile = nil
    activeBackend = nil
    viewState = .configurationUnavailable(message: redacted)
  }

  private var isConfigurationUnavailableState: Bool {
    if case .configurationUnavailable = viewState { return true }
    return false
  }

  private func invalidateRequests() {
    cancelPollingLoop()
    serverGeneration &+= 1
    requestSequence &+= 1
    lastAppliedSequence = requestSequence
    lastAppliedFullSyncSequence = requestSequence
    activeFetchCount = 0
    errorInspectionTaskID = nil
    errorInspectionTask = nil
    for task in manualRefreshes.values { task.cancel() }
    manualRefreshes.removeAll()
    isRefreshing = false
    cancelInFlightSearchIndexBuild()
    for worker in fullSyncPrepareWorkers.values { worker.cancel() }
    fullSyncPrepareWorkers.removeAll()
  }

  private func resetServerState() {
    invalidateRequests()
    lastSyncedSession = nil
    deltasSinceFullSync = 0
    torrents = []
    visibleRows = []
    presentationsByID = [:]
    presentationsLocaleID = L10n.currentLocale
    presentationsHitAndRunPolicy = hitAndRunPolicy
    identityIndex = nil
    invalidateSearchIndex()
    filterCounts = Self.emptyFilterCounts()
    selectedTorrentID = nil
    hasCompletedInitialFullSync = false
    needsFullSync = false
    needsErrorTrackerInspection = false
    errorInspectionFailed = false
    lastUpdated = nil
    lastInitialFailureMessage = nil
    aggregateDownloadSpeed = nil
    aggregateUploadSpeed = nil
    backoffPolicy.reset()
    localizedFailure = nil
    freshnessState = .initial
  }

  /// Updates the app lifecycle state, pausing polling when inactive/backgrounded and refreshing
  /// immediately on return to `.active`.
  public func setSceneActivity(_ activity: TransferSceneActivity) {
    let previous = sceneActivity
    sceneActivity = activity

    switch activity {
    case .inactive, .background:
      // Manual refreshes can outlive the scene, even when the polling task is cancelled.
      invalidateRequests()
      needsFullSync = true
      if hasCompletedInitialFullSync, case .fresh(let updatedAt) = freshnessState {
        freshnessState = .stale(lastUpdated: updatedAt, reason: .pausedInBackground)
      }

    case .active:
      guard serverProfile != nil, activeBackend != nil else { return }
      guard manualRefreshes.isEmpty else { return }
      if previous != .active {
        // Returning from inactive/background: start a fresh full sync so stateful backends
        // (such as qBittorrent `sync/maindata`) cannot trip on a cancelled prior chain.
        startPollingLoop(immediateRefresh: true, forceFullSync: true)
      } else if pollingLoopTask == nil {
        startPollingLoop(immediateRefresh: !hasCompletedInitialFullSync, forceFullSync: false)
      }
    }
  }

  /// Stops polling and invalidates pending refreshes so teardown cannot restart the loop.
  public func stopPolling() {
    invalidateRequests()
    needsFullSync = true
  }

  /// Updates the active status filter while preserving selection and loaded transfers.
  public func setFilter(_ filter: TorrentFilter) {
    guard activeFilter != filter else { return }
    let wasInspectingErrors = errorInspectionTask != nil
    activeFilter = filter
    if filter == .errors {
      if serverProfile?.engine == .qbittorrent {
        needsFullSync = true
        needsErrorTrackerInspection = true
        errorInspectionFailed = false
      }
      recomputeVisibleRows(didSnapshotOrPresentationChange: true)
      if needsErrorTrackerInspection, sceneActivity == .active,
        hasCompletedInitialFullSync || activeFetchCount > 0
      {
        scheduleErrorInspectionRefresh()
      }
    } else {
      if needsErrorTrackerInspection || errorInspectionFailed || wasInspectingErrors {
        needsErrorTrackerInspection = false
        errorInspectionFailed = false
        cancelErrorInspectionRefresh(restartPollingIfActive: true)
      }
      recomputeVisibleRows(didSnapshotOrPresentationChange: true)
    }
  }

  /// Updates the local search query while preserving filters and selection.
  public func setSearchQuery(_ query: String) {
    guard searchQuery != query else { return }
    searchQuery = query
    recomputeVisibleRows()
  }

  /// Resets both the active filter (to `.all`) and search query (to empty).
  public func clearFiltersAndSearch() {
    let changed = activeFilter != .all || !searchQuery.isEmpty
    let hadErrorInspection =
      needsErrorTrackerInspection || errorInspectionFailed || errorInspectionTask != nil
    activeFilter = .all
    searchQuery = ""
    if hadErrorInspection {
      needsErrorTrackerInspection = false
      errorInspectionFailed = false
      cancelErrorInspectionRefresh(restartPollingIfActive: true)
    }
    if changed {
      recomputeVisibleRows(didSnapshotOrPresentationChange: true)
    }
  }

  /// Selects a transfer by canonical ID, or clears selection when `nil`.
  public func selectTorrent(_ id: TorrentID?) {
    if let id, presentationsByID[id] == nil {
      selectedTorrentID = nil
      return
    }
    selectedTorrentID = id
  }

  /// Evaluates whether the current `.fresh` snapshot has aged beyond `staleThreshold`.
  @discardableResult
  public func evaluateFreshness(referenceDate: Date? = nil) -> TransferFreshnessState {
    let currentTime = referenceDate ?? now()
    if case .fresh(let updatedAt) = freshnessState,
      currentTime.timeIntervalSince(updatedAt) >= staleThreshold
    {
      freshnessState = .stale(lastUpdated: updatedAt, reason: .agedOut)
    }
    return freshnessState
  }

  /// Performs an immediate manual refresh (e.g. pull-to-refresh or retry button).
  ///
  /// Resets any pending failure sleep when foreground polling is active so recovery is immediate.
  /// Pass `coalescePendingErrorInspection: true` only from entry points that do not require a
  /// brand-new post-call snapshot (such as opening the Errors deep link).
  public func refreshNow(
    forceFullSync: Bool = false,
    coalescePendingErrorInspection: Bool = false
  ) async {
    guard serverProfile != nil, activeBackend != nil else { return }
    let expectedGeneration = serverGeneration
    if coalescePendingErrorInspection, forceFullSync, activeFilter == .errors,
      let existingTask = errorInspectionTask
    {
      await existingTask.value
      return
    }
    if sceneActivity == .active {
      // Cancel any sleeping loop so we do not overlap or wait out an old backoff delay.
      cancelPollingLoop()
    }
    // qBittorrent serializes sync requests. Cancel the actual request on suspension so
    // the next foreground refresh can acquire the slot immediately.
    let id = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self, self.serverGeneration == expectedGeneration, !Task.isCancelled else { return }
      await self.performFetch(forceFullSync: forceFullSync)
    }
    manualRefreshes[id] = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    guard expectedGeneration == serverGeneration else { return }
    manualRefreshes.removeValue(forKey: id)
    if serverProfile != nil, sceneActivity == .active, pollingLoopTask == nil,
      manualRefreshes.isEmpty
    {
      startPollingLoop(immediateRefresh: false, forceFullSync: false)
    }
  }

  /// Retries after an initial failure or stale refresh failure.
  public func retry() async {
    await refreshNow(forceFullSync: !hasCompletedInitialFullSync || needsFullSync)
  }

  /// Executes a single fetch cycle directly (used by the polling loop and tests).
  @discardableResult
  public func performFetch(forceFullSync: Bool = false) async -> Bool {
    guard let profile = serverProfile, let backend = activeBackend else {
      return false
    }

    let expectedGeneration = serverGeneration
    activeFetchCount += 1
    isRefreshing = true
    if activeFilter == .errors, needsErrorTrackerInspection {
      errorInspectionFailed = false
      if visibleRows.isEmpty {
        viewState = .loading
      }
    }
    if !hasCompletedInitialFullSync {
      viewState = .loading
    }

    defer {
      if expectedGeneration == serverGeneration {
        activeFetchCount = max(0, activeFetchCount - 1)
        isRefreshing = activeFetchCount > 0
      }
    }

    // Transmission only reports recent changes. Bound the gap and periodically reconcile
    // against a complete list, as in desktop polling.
    let age = lastUpdated.map { now().timeIntervalSince($0) } ?? 0
    let reconcile =
      profile.engine == .transmission
      && (age > 45 || age < 0 || deltasSinceFullSync >= 20)
    var shouldFullSync =
      forceFullSync || !hasCompletedInitialFullSync || needsFullSync || needsErrorTrackerInspection
      || reconcile
    requestSequence &+= 1
    let sequence = requestSequence
    var remainingResyncRetries = Self.maxUnresolvedIdentityRetries

    while true {
      guard expectedGeneration == serverGeneration else {
        return false
      }

      do {
        try Task.checkCancellation()
        let inspectAllErrors = shouldFullSync && activeFilter == .errors
        let response = try await Self.fetchDelta(
          from: backend, shouldFullSync: shouldFullSync,
          resolveTrackers: hitAndRunPolicy.isEnabled && !hitAndRunPolicy.trackerOverrides.isEmpty,
          inspectAllErrors: inspectAllErrors
        )
        let session = await backend.sessionSyncState

        guard expectedGeneration == serverGeneration else {
          return false
        }
        // Drop out-of-order responses that completed after a newer response was already applied.
        guard sequence > lastAppliedSequence else {
          // If an older delta arrived after a newer delta (not after a newer full sync), schedule
          // a full resync so stateful delta backends (e.g. qBittorrent `rid`) cannot lose updates.
          if sequence > lastAppliedFullSyncSequence {
            needsFullSync = true
          }
          return false
        }

        if Task.isCancelled {
          // The backend may have advanced its sync cursor before cancellation reached us.
          needsFullSync = true
          throw CancellationError()
        }

        // Never commit an unresolved or identity-mismatched response; perform a bounded full resync
        // first so we do not wipe rows, drop selection, or mark stale data fresh prematurely.
        let rotated = !shouldFullSync && session != lastSyncedSession
        if rotated || response.hasUnresolvedIdentityChanges {
          needsFullSync = true
          if remainingResyncRetries > 0 {
            remainingResyncRetries -= 1
            shouldFullSync = true
            continue
          }
          recordFetchFailure(
            sequence: sequence,
            localized: .sessionChanged,
            profile: profile
          )
          return false
        }

        if !shouldFullSync {
          let preview = TorrentDeltaMerger.mergeWithDiff(
            current: torrents,
            updated: response.torrents,
            removedIDs: response.removedIDs,
            identityIndex: identityIndex
          )
          if preview.hasIdentityMismatch {
            needsFullSync = true
            if remainingResyncRetries > 0 {
              remainingResyncRetries -= 1
              shouldFullSync = true
              continue
            }
            recordFetchFailure(
              sequence: sequence,
              localized: .sessionChanged,
              profile: profile
            )
            return false
          }
          lastAppliedSequence = sequence
          deltasSinceFullSync += 1
          commitDeltaMerge(preview, response: response)
          return true
        }

        return await prepareAndCommitFullSync(
          response,
          session: session,
          expectedGeneration: expectedGeneration,
          sequence: sequence,
          didInspectAllErrors: inspectAllErrors
        )
      } catch is CancellationError {
        restoreInitialViewStateOnCancelIfNeeded(expectedGeneration: expectedGeneration)
        return false
      } catch let urlError as URLError where urlError.code == .cancelled {
        restoreInitialViewStateOnCancelIfNeeded(expectedGeneration: expectedGeneration)
        return false
      } catch TransmissionRPCError.profileChanged {
        guard expectedGeneration == serverGeneration else {
          return false
        }
        // On qBittorrent, cancelling an in-flight `sync/maindata` chain can surface
        // `profileChanged` even when the profile itself is unchanged. Recover with a resync.
        let snapshot = await backend.profileSnapshot
        guard expectedGeneration == serverGeneration, sequence > lastAppliedSequence else {
          return false
        }
        if snapshot.profile.id == profile.id,
          remainingResyncRetries > 0
        {
          needsFullSync = true
          remainingResyncRetries -= 1
          shouldFullSync = true
          continue
        }
        recordFetchFailure(
          sequence: sequence,
          localized: .profileChanged,
          profile: profile
        )
        return false
      } catch {
        guard expectedGeneration == serverGeneration else {
          return false
        }
        // Ignore stale failures from requests older than the latest applied state.
        guard sequence > lastAppliedSequence else {
          return false
        }

        switch error as? TransmissionRPCError {
        case .forbidden:
          recordFetchFailure(sequence: sequence, localized: .forbidden, profile: profile)
        case .unauthorized:
          recordFetchFailure(sequence: sequence, localized: .unauthorized, profile: profile)
        case .missingSessionID:
          recordFetchFailure(sequence: sequence, localized: .missingSessionID, profile: profile)
        default:
          let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
          recordFetchFailure(sequence: sequence, rawMessage: message, profile: profile)
        }
        return false
      }
    }
  }

  private func restoreInitialViewStateOnCancelIfNeeded(expectedGeneration: UInt64) {
    guard expectedGeneration == serverGeneration, activeFetchCount == 1 else {
      return
    }
    if !hasCompletedInitialFullSync {
      if let failureMessage = lastInitialFailureMessage {
        viewState = .failed(message: failureMessage)
      }
    } else if activeFilter == .errors, needsErrorTrackerInspection,
      case .stale(_, .refreshFailed(let message, _, _)) = freshnessState
    {
      errorInspectionFailed = true
      if visibleRows.isEmpty {
        viewState = .failed(message: message)
      }
    }
    recoverCachedSearchIndexIfNeeded()
  }

  private func recordFetchFailure(
    sequence: UInt64, rawMessage: String = "", localized: LocalizedFailure? = nil,
    profile: ServerProfile
  ) {
    localizedFailure = localized
    lastAppliedSequence = sequence
    needsFullSync = true
    let redacted = ServerConnectionErrorClassifier.redact(
      localized?.message(for: profile) ?? rawMessage,
      secrets: [profile.password]
    )
    onRefreshFailure?()
    backoffPolicy.recordFailure()
    let nextDelay = backoffPolicy.nextDelay(baseInterval: basePollingInterval)
    freshnessState = .stale(
      lastUpdated: lastUpdated,
      reason: .refreshFailed(
        message: redacted,
        consecutiveFailures: backoffPolicy.consecutiveFailures,
        nextRetryDelay: nextDelay
      )
    )
    if !hasCompletedInitialFullSync {
      lastInitialFailureMessage = redacted
      viewState = .failed(message: redacted)
    } else if activeFilter == .errors, needsErrorTrackerInspection {
      errorInspectionFailed = true
      if visibleRows.isEmpty {
        viewState = .failed(message: redacted)
      }
    }
    recoverCachedSearchIndexIfNeeded()
  }

  private nonisolated static func fetchDelta(
    from backend: any TorrentBackend,
    shouldFullSync: Bool, resolveTrackers: Bool, inspectAllErrors: Bool
  ) async throws -> TorrentDeltaResponse {
    let snapshot = await backend.profileSnapshot
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )
    return try await BackendProfileBinding.withBinding(binding) {
      if resolveTrackers || inspectAllErrors, let qb = backend as? QBittorrentBackend {
        return try await qb.performSyncMainData(
          resetToFull: shouldFullSync, resolveTrackers: resolveTrackers,
          inspectAllErrors: inspectAllErrors)
      }
      if shouldFullSync {
        return try await backend.getTorrentDelta(
          target: .all,
          includeFiles: false,
          includeFileStats: nil,
          includePeers: false,
          includePieces: false
        )
      }
      return try await backend.getRecentlyActiveTorrents()
    }
  }

  private struct PreparedFullSyncSnapshot: Sendable {
    let torrents: [Torrent]
    let identityIndex: TorrentDeltaIdentityIndex
    let presentationsByID: [TorrentID: TransferRowPresentation]
    let filterCounts: [TorrentFilter: Int]
    let summedDownloadSpeed: Int64?
    let summedUploadSpeed: Int64?
    let visibleRows: [TransferRowPresentation]?
    let viewState: TransferListViewState?
    let localeID: String
    let languageMode: AppLanguageMode
    let localizationEpoch: UInt64
    let hitAndRunPolicy: HitAndRunPolicy
    let activeFilter: TorrentFilter
    let searchQuery: String
    let needsErrorTrackerInspection: Bool
    let reusedPresentationCount: Int
  }

  private static let maxFullSyncPrepareRetries: Int = 2

  private func prepareAndCommitFullSync(
    _ response: TorrentDeltaResponse,
    session: BackendSessionSyncState,
    expectedGeneration: UInt64,
    sequence: UInt64,
    didInspectAllErrors: Bool
  ) async -> Bool {
    // `fetchDelta` already advanced stateful backend cursors (e.g. qBittorrent `rid`).
    // Mark `needsFullSync = true` before suspending so any cancellation, superseding delta,
    // or retry exhaustion forces a full resync instead of applying a delta on stale rows.
    if expectedGeneration == serverGeneration && sequence > lastAppliedFullSyncSequence {
      needsFullSync = true
    }
    var remainingRetries = Self.maxFullSyncPrepareRetries

    while true {
      guard expectedGeneration == serverGeneration,
        sequence > lastAppliedSequence,
        !Task.isCancelled
      else {
        if Task.isCancelled {
          restoreInitialViewStateOnCancelIfNeeded(expectedGeneration: expectedGeneration)
        }
        return false
      }

      let localeID = L10n.currentLocale
      let languageMode = L10n.languageMode
      let expectedLocalizationEpoch = localizationEpoch
      let policy = hitAndRunPolicy
      let filter = activeFilter
      let query = searchQuery
      let nextNeedsErrorInspection =
        didInspectAllErrors ? false : needsErrorTrackerInspection
      let canReusePrevious = presentationsLocaleID == localeID && !presentationsByID.isEmpty
      let previousTorrents = canReusePrevious ? torrents : []
      let previousPresentations = canReusePrevious ? presentationsByID : [:]
      let previousPolicy = canReusePrevious ? presentationsHitAndRunPolicy : nil
      let hook = fullSyncPreparationHookForTesting
      let snapshotTorrents = response.torrents
      let workerID = UUID()

      lastFullSyncPrepareCountForTesting += 1
      let worker = Task.detached(priority: .userInitiated) { () -> PreparedFullSyncSnapshot? in
        guard !Task.isCancelled else { return nil }
        if let hook {
          await hook(localeID, snapshotTorrents.count)
          guard !Task.isCancelled else { return nil }
        }
        return L10n.withLanguageMode(languageMode) {
          Self.prepareFullSyncSnapshot(
            torrents: snapshotTorrents,
            previousTorrents: previousTorrents,
            previousPresentations: previousPresentations,
            previousHitAndRunPolicy: previousPolicy,
            localeID: localeID,
            languageMode: languageMode,
            localizationEpoch: expectedLocalizationEpoch,
            hitAndRunPolicy: policy,
            activeFilter: filter,
            searchQuery: query,
            needsErrorTrackerInspection: nextNeedsErrorInspection
          )
        }
      }
      fullSyncPrepareWorkers[workerID] = worker

      let prepared = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }

      fullSyncPrepareWorkers.removeValue(forKey: workerID)

      guard expectedGeneration == serverGeneration,
        sequence > lastAppliedSequence,
        !Task.isCancelled,
        let prepared
      else {
        if Task.isCancelled {
          restoreInitialViewStateOnCancelIfNeeded(expectedGeneration: expectedGeneration)
        }
        return false
      }

      let localeChanged =
        L10n.currentLocale != prepared.localeID
        || L10n.languageMode != prepared.languageMode
        || localizationEpoch != prepared.localizationEpoch
      let policyChanged = hitAndRunPolicy != prepared.hitAndRunPolicy
      if localeChanged || policyChanged {
        if remainingRetries > 0 {
          remainingRetries -= 1
          continue
        }
        return false
      }

      lastAppliedSequence = sequence
      lastAppliedFullSyncSequence = sequence
      if let lastSyncedSession, lastSyncedSession != session { onSessionChange?() }
      lastSyncedSession = session
      deltasSinceFullSync = 0
      commitPreparedFullSync(
        prepared,
        response: response,
        didInspectAllErrors: didInspectAllErrors
      )
      return true
    }
  }

  private nonisolated static func prepareFullSyncSnapshot(
    torrents: [Torrent],
    previousTorrents: [Torrent],
    previousPresentations: [TorrentID: TransferRowPresentation],
    previousHitAndRunPolicy: HitAndRunPolicy?,
    localeID: String,
    languageMode: AppLanguageMode,
    localizationEpoch: UInt64,
    hitAndRunPolicy: HitAndRunPolicy,
    activeFilter: TorrentFilter,
    searchQuery: String,
    needsErrorTrackerInspection: Bool
  ) -> PreparedFullSyncSnapshot? {
    var previousTorrentsByID: [TorrentID: Torrent] = [:]
    if !previousPresentations.isEmpty && !previousTorrents.isEmpty {
      previousTorrentsByID.reserveCapacity(previousTorrents.count)
      for (index, torrent) in previousTorrents.enumerated() {
        if index & 63 == 0 && Task.isCancelled {
          return nil
        }
        previousTorrentsByID[torrent.id] = torrent
      }
    }

    let nextIdentityIndex = TorrentDeltaIdentityIndex(torrents: torrents)
    var nextPresentations: [TorrentID: TransferRowPresentation] = [:]
    nextPresentations.reserveCapacity(torrents.count)
    var download: Int64? = 0
    var upload: Int64? = 0
    var counts = emptyFilterCounts()
    counts[.all] = torrents.count
    var reusedCount = 0

    let locale = Locale(identifier: localeID)
    let preparedQuery = TransferSearchIndex.prepareQuery(searchQuery, locale: locale)
    let shouldComputeVisibleRows = preparedQuery.isEmpty
    var matched: [TransferRowPresentation]? = shouldComputeVisibleRows ? [] : nil
    matched?.reserveCapacity(torrents.count)

    for (index, torrent) in torrents.enumerated() {
      if index & 63 == 0 && Task.isCancelled {
        return nil
      }

      let presentation = TransferRowPresentation.reusing(
        previous: previousPresentations[torrent.id],
        previousTorrent: previousTorrentsByID[torrent.id],
        torrent: torrent,
        hitAndRunPolicy: hitAndRunPolicy,
        previousHitAndRunPolicy: previousHitAndRunPolicy,
        locale: localeID,
        reusedPresentationCount: &reusedCount
      )
      nextPresentations[torrent.id] = presentation

      download = torrent.telemetry.download ? download.map { $0 &+ torrent.rateDownload } : nil
      upload = torrent.telemetry.upload ? upload.map { $0 &+ torrent.rateUpload } : nil
      if torrent.isActive {
        counts[.active, default: 0] += 1
      }
      if torrent.status.isDownloadingGroup {
        counts[.downloading, default: 0] += 1
      }
      if torrent.status.isSeedingGroup {
        counts[.seeding, default: 0] += 1
      }
      if presentation.hitAndRunEvaluation.isProtected {
        counts[.hitAndRun, default: 0] += 1
      }
      if torrent.telemetry.status && torrent.status.isPaused {
        counts[.paused, default: 0] += 1
      }
      if presentation.hasError {
        counts[.errors, default: 0] += 1
      }

      if shouldComputeVisibleRows {
        let matchesFilter: Bool
        switch activeFilter {
        case .all:
          matchesFilter = true
        case .active:
          matchesFilter = torrent.isActive
        case .downloading:
          matchesFilter = torrent.status.isDownloadingGroup
        case .seeding:
          matchesFilter = torrent.status.isSeedingGroup
        case .hitAndRun:
          matchesFilter = presentation.hitAndRunEvaluation.isProtected
        case .paused:
          matchesFilter = torrent.telemetry.status && torrent.status.isPaused
        case .errors:
          matchesFilter = presentation.hasError
        }
        if matchesFilter {
          matched?.append(presentation)
        }
      }
    }

    if Task.isCancelled {
      return nil
    }

    let computedViewState: TransferListViewState?
    if var sortedRows = matched {
      sortedRows.sort { lhs, rhs in
        if lhs.addedDate != rhs.addedDate {
          return lhs.addedDate > rhs.addedDate
        }
        let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if nameOrder != .orderedSame {
          return nameOrder == .orderedAscending
        }
        return lhs.id.rawValue < rhs.id.rawValue
      }
      if Task.isCancelled {
        return nil
      }
      matched = sortedRows
      if sortedRows.isEmpty, activeFilter == .errors, needsErrorTrackerInspection {
        computedViewState = .loading
      } else if torrents.isEmpty {
        computedViewState = .empty
      } else if sortedRows.isEmpty {
        computedViewState = .noResults(totalCount: torrents.count)
      } else {
        computedViewState = .populated
      }
    } else {
      computedViewState = nil
    }

    return PreparedFullSyncSnapshot(
      torrents: torrents,
      identityIndex: nextIdentityIndex,
      presentationsByID: nextPresentations,
      filterCounts: counts,
      summedDownloadSpeed: download,
      summedUploadSpeed: upload,
      visibleRows: matched,
      viewState: computedViewState,
      localeID: localeID,
      languageMode: languageMode,
      localizationEpoch: localizationEpoch,
      hitAndRunPolicy: hitAndRunPolicy,
      activeFilter: activeFilter,
      searchQuery: searchQuery,
      needsErrorTrackerInspection: needsErrorTrackerInspection,
      reusedPresentationCount: reusedCount
    )
  }

  private func commitPreparedFullSync(
    _ prepared: PreparedFullSyncSnapshot,
    response: TorrentDeltaResponse,
    didInspectAllErrors: Bool
  ) {
    torrents = prepared.torrents
    identityIndex = prepared.identityIndex
    presentationsByID = prepared.presentationsByID
    presentationsLocaleID = prepared.localeID
    presentationsHitAndRunPolicy = prepared.hitAndRunPolicy
    lastFullSyncReusedPresentationCountForTesting = prepared.reusedPresentationCount
    invalidateSearchIndex()
    if didInspectAllErrors {
      needsErrorTrackerInspection = false
      errorInspectionFailed = false
    }
    hasCompletedInitialFullSync = true
    needsFullSync = needsErrorTrackerInspection
    lastInitialFailureMessage = nil

    if let selectedID = selectedTorrentID, presentationsByID[selectedID] == nil {
      selectedTorrentID = nil
    }

    summedDownloadSpeed = prepared.summedDownloadSpeed
    summedUploadSpeed = prepared.summedUploadSpeed
    filterCounts = prepared.filterCounts

    let rates = response.rateAvailability
    aggregateDownloadSpeed =
      (rates.download ? response.sessionStats?.downloadSpeed : nil) ?? summedDownloadSpeed
    aggregateUploadSpeed =
      (rates.upload ? response.sessionStats?.uploadSpeed : nil) ?? summedUploadSpeed

    backoffPolicy.recordSuccess()
    let updatedAt = now()
    lastUpdated = updatedAt
    localizedFailure = nil
    freshnessState = .fresh(lastUpdated: updatedAt)

    if let preparedRows = prepared.visibleRows,
      let preparedViewState = prepared.viewState,
      activeFilter == prepared.activeFilter,
      searchQuery == prepared.searchQuery,
      needsErrorTrackerInspection == prepared.needsErrorTrackerInspection
    {
      visibleRows = preparedRows
      viewState = preparedViewState
    } else {
      recomputeVisibleRows(didSnapshotOrPresentationChange: true)
    }
  }

  private func commitDeltaMerge(
    _ mergeResult: TorrentDeltaMergeResult,
    response: TorrentDeltaResponse
  ) {
    if mergeResult.didChange {
      torrents = mergeResult.torrents
      identityIndex =
        mergeResult.reboundIdentityIndex ?? TorrentDeltaIdentityIndex(torrents: torrents)
      for removedID in mergeResult.actuallyRemovedIDs {
        presentationsByID.removeValue(forKey: removedID)
      }
      for updated in mergeResult.changedTorrents {
        presentationsByID[updated.id] = TransferRowPresentation(
          torrent: updated,
          hitAndRunPolicy: hitAndRunPolicy
        )
      }
      let localeID = L10n.currentLocale
      if searchIndex.isBuilt, searchIndex.localeIdentifier == localeID {
        searchIndex.applyDelta(
          allTorrents: torrents,
          updated: mergeResult.changedTorrents,
          removedIDs: mergeResult.actuallyRemovedIDs,
          localeIdentifier: localeID
        )
        searchIndexIncrementalUpdateCountForTesting += 1
      } else if searchIndexBuildTask != nil,
        searchIndexBuildServerGeneration == serverGeneration,
        searchIndexBuildLocale == localeID
      {
        bufferSearchIndexDelta(
          updated: mergeResult.changedTorrents,
          removedIDs: mergeResult.actuallyRemovedIDs
        )
      } else {
        invalidateSearchIndex()
      }
    }
    finalizeCommittedSync(didDataChange: mergeResult.didChange, response: response)
  }

  private func finalizeCommittedSync(didDataChange: Bool, response: TorrentDeltaResponse) {
    if let selectedID = selectedTorrentID, presentationsByID[selectedID] == nil {
      selectedTorrentID = nil
    }

    if didDataChange {
      recomputeFilterCountsAndRates()
    }
    let rates = response.rateAvailability
    aggregateDownloadSpeed =
      (rates.download ? response.sessionStats?.downloadSpeed : nil) ?? summedDownloadSpeed
    aggregateUploadSpeed =
      (rates.upload ? response.sessionStats?.uploadSpeed : nil) ?? summedUploadSpeed

    backoffPolicy.recordSuccess()
    let updatedAt = now()
    lastUpdated = updatedAt
    localizedFailure = nil
    freshnessState = .fresh(lastUpdated: updatedAt)

    if didDataChange || viewState == .loading {
      recomputeVisibleRows(didSnapshotOrPresentationChange: didDataChange)
    }
  }

  private func recomputeFilterCountsAndRates() {
    var download: Int64? = 0
    var upload: Int64? = 0
    var counts = Self.emptyFilterCounts()
    counts[.all] = torrents.count
    for torrent in torrents {
      download = torrent.telemetry.download ? download.map { $0 &+ torrent.rateDownload } : nil
      upload = torrent.telemetry.upload ? upload.map { $0 &+ torrent.rateUpload } : nil
      if torrent.isActive {
        counts[.active, default: 0] += 1
      }
      if torrent.status.isDownloadingGroup {
        counts[.downloading, default: 0] += 1
      }
      if torrent.status.isSeedingGroup {
        counts[.seeding, default: 0] += 1
      }
      if hitAndRunPolicy.evaluate(for: torrent).isProtected {
        counts[.hitAndRun, default: 0] += 1
      }
      if torrent.telemetry.status && torrent.status.isPaused {
        counts[.paused, default: 0] += 1
      }
      if torrent.hasError {
        counts[.errors, default: 0] += 1
      }
    }
    summedDownloadSpeed = download
    summedUploadSpeed = upload
    filterCounts = counts
  }

  private func cancelInFlightSearchIndexBuild() {
    searchIndexGeneration &+= 1
    searchIndexBuildTask?.cancel()
    searchIndexBuildTask = nil
    searchIndexBuildLocale = nil
    searchIndexBuildGeneration = nil
    searchIndexBuildServerGeneration = nil
    pendingSearchIndexUpdates.removeAll(keepingCapacity: false)
    pendingSearchIndexRemovals.removeAll(keepingCapacity: false)
    isSearchIndexing = false
  }

  private func isCurrentSearchIndexBuild(
    serverGeneration expectedServerGeneration: UInt64,
    indexGeneration expectedIndexGeneration: UInt64,
    localeID: String
  ) -> Bool {
    serverGeneration == expectedServerGeneration
      && searchIndexGeneration == expectedIndexGeneration
      && searchIndexBuildServerGeneration == expectedServerGeneration
      && searchIndexBuildGeneration == expectedIndexGeneration
      && searchIndexBuildLocale == localeID
  }

  private func clearSearchIndexBuildState() {
    searchIndexBuildTask = nil
    searchIndexBuildLocale = nil
    searchIndexBuildGeneration = nil
    searchIndexBuildServerGeneration = nil
    pendingSearchIndexUpdates.removeAll(keepingCapacity: false)
    pendingSearchIndexRemovals.removeAll(keepingCapacity: false)
    isSearchIndexing = false
  }

  private func recoverCachedSearchIndexIfNeeded() {
    guard serverProfile != nil,
      hasCompletedInitialFullSync,
      !torrents.isEmpty,
      sceneActivity != .background
    else {
      return
    }
    let localeID = L10n.currentLocale
    let locale = Locale(identifier: localeID)
    let preparedQuery = TransferSearchIndex.prepareQuery(searchQuery, locale: locale)
    guard !preparedQuery.isEmpty else { return }
    let needsBuild = !searchIndex.isBuilt || searchIndex.localeIdentifier != localeID
    guard needsBuild else { return }
    recomputeVisibleRows()
  }

  private func bufferSearchIndexDelta(updated: [Torrent], removedIDs: [TorrentID]) {
    for removedID in removedIDs {
      pendingSearchIndexUpdates.removeValue(forKey: removedID)
      pendingSearchIndexRemovals.insert(removedID)
    }
    for torrent in updated {
      pendingSearchIndexRemovals.remove(torrent.id)
      pendingSearchIndexUpdates[torrent.id] = torrent
    }
  }

  private func reconcileVisibleRowsWhileIndexing(didSnapshotOrPresentationChange: Bool) {
    let nextRows: [TransferRowPresentation]
    if activeFilter == .all {
      nextRows = visibleRows.compactMap { presentationsByID[$0.id] }
    } else {
      let torrentsByID = Dictionary(
        torrents.map { ($0.id, $0) },
        uniquingKeysWith: { _, latest in latest }
      )
      nextRows = visibleRows.compactMap { row -> TransferRowPresentation? in
        guard let torrent = torrentsByID[row.id] else { return nil }
        if activeFilter == .paused && !torrent.telemetry.status { return nil }
        guard activeFilter.matches(torrent, policy: hitAndRunPolicy) else { return nil }
        return presentationsByID[row.id]
      }
    }

    if nextRows != visibleRows {
      visibleRows = nextRows
    }

    if nextRows.isEmpty {
      if activeFilter == .errors, needsErrorTrackerInspection, errorInspectionFailed,
        case .stale(_, .refreshFailed(let message, _, _)) = freshnessState
      {
        viewState = .failed(message: message)
      } else if !didSnapshotOrPresentationChange,
        case .noResults(let totalCount) = viewState,
        totalCount == torrents.count
      {
        return
      } else {
        viewState = .loading
      }
    } else if case .noResults = viewState {
      viewState = .populated
    }
  }

  private func invalidateSearchIndex() {
    cancelInFlightSearchIndexBuild()
    searchIndex.invalidate()
  }

  private func scheduleSearchIndexBuildIfNeeded(
    localeID: String,
    languageMode: AppLanguageMode
  ) {
    guard serverProfile != nil, hasCompletedInitialFullSync, !torrents.isEmpty else {
      cancelInFlightSearchIndexBuild()
      return
    }
    if searchIndexBuildTask != nil,
      searchIndexBuildServerGeneration == serverGeneration,
      searchIndexBuildLocale == localeID,
      searchIndexBuildGeneration == searchIndexGeneration
    {
      return
    }

    cancelInFlightSearchIndexBuild()
    let expectedServerGeneration = serverGeneration
    let expectedIndexGeneration = searchIndexGeneration
    let snapshot = torrents
    let customBuilder = searchIndexBuilderForTesting
    searchIndexBuildLocale = localeID
    searchIndexBuildGeneration = expectedIndexGeneration
    searchIndexBuildServerGeneration = expectedServerGeneration
    searchIndexBuildCountForTesting += 1
    isSearchIndexing = true

    let task = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      let worker = Task.detached(priority: .userInitiated) { () -> TransferSearchIndex? in
        guard !Task.isCancelled else { return nil }
        if let customBuilder {
          return await customBuilder(snapshot, localeID, languageMode)
        }
        return L10n.withLanguageMode(languageMode) {
          TransferSearchIndex.build(
            from: snapshot,
            localeIdentifier: localeID,
            respectCancellation: true
          )
        }
      }
      let built = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }

      guard let self,
        !Task.isCancelled,
        self.isCurrentSearchIndexBuild(
          serverGeneration: expectedServerGeneration,
          indexGeneration: expectedIndexGeneration,
          localeID: localeID
        )
      else {
        return
      }

      guard self.serverProfile != nil,
        self.hasCompletedInitialFullSync,
        !self.torrents.isEmpty,
        let built,
        built.isBuilt,
        built.localeIdentifier == localeID
      else {
        self.clearSearchIndexBuildState()
        return
      }

      var finishedIndex = built
      while true {
        guard !Task.isCancelled,
          self.isCurrentSearchIndexBuild(
            serverGeneration: expectedServerGeneration,
            indexGeneration: expectedIndexGeneration,
            localeID: localeID
          )
        else {
          return
        }
        guard
          !self.pendingSearchIndexUpdates.isEmpty
            || !self.pendingSearchIndexRemovals.isEmpty
        else {
          break
        }
        let updates = Array(self.pendingSearchIndexUpdates.values)
        let removals = Array(self.pendingSearchIndexRemovals)
        self.pendingSearchIndexUpdates.removeAll(keepingCapacity: false)
        self.pendingSearchIndexRemovals.removeAll(keepingCapacity: false)
        let currentTorrents = self.torrents
        let currentIndex = finishedIndex
        let deltaWorker = Task.detached(priority: .userInitiated) { () -> TransferSearchIndex in
          var updatedIndex = currentIndex
          L10n.withLanguageMode(languageMode) {
            updatedIndex.applyDelta(
              allTorrents: currentTorrents,
              updated: updates,
              removedIDs: removals,
              localeIdentifier: localeID
            )
          }
          return updatedIndex
        }
        finishedIndex = await withTaskCancellationHandler {
          await deltaWorker.value
        } onCancel: {
          deltaWorker.cancel()
        }
        guard !Task.isCancelled,
          self.isCurrentSearchIndexBuild(
            serverGeneration: expectedServerGeneration,
            indexGeneration: expectedIndexGeneration,
            localeID: localeID
          )
        else {
          return
        }
        self.searchIndexIncrementalUpdateCountForTesting += 1
      }

      guard !Task.isCancelled,
        self.isCurrentSearchIndexBuild(
          serverGeneration: expectedServerGeneration,
          indexGeneration: expectedIndexGeneration,
          localeID: localeID
        )
      else {
        return
      }
      self.clearSearchIndexBuildState()
      self.searchIndex = finishedIndex
      self.recomputeVisibleRows()
    }
    searchIndexBuildTask = task
  }

  private func recomputeVisibleRows(didSnapshotOrPresentationChange: Bool = false) {
    guard serverProfile != nil, hasCompletedInitialFullSync else {
      return
    }

    let localeID = L10n.currentLocale
    let languageMode = L10n.languageMode
    let locale = Locale(identifier: localeID)
    let preparedQuery = TransferSearchIndex.prepareQuery(searchQuery, locale: locale)

    if preparedQuery.isEmpty {
      cancelInFlightSearchIndexBuild()
    } else if torrents.isEmpty {
      invalidateSearchIndex()
    } else if !searchIndex.isBuilt || searchIndex.localeIdentifier != localeID {
      if searchIndex.isBuilt {
        invalidateSearchIndex()
      }
      scheduleSearchIndexBuildIfNeeded(localeID: localeID, languageMode: languageMode)
      reconcileVisibleRowsWhileIndexing(
        didSnapshotOrPresentationChange: didSnapshotOrPresentationChange
      )
      return
    } else if searchIndexBuildTask != nil {
      cancelInFlightSearchIndexBuild()
    }

    var matched: [TransferRowPresentation] = []
    matched.reserveCapacity(torrents.count)
    for torrent in torrents {
      if activeFilter == .paused && !torrent.telemetry.status { continue }
      guard activeFilter.matches(torrent, policy: hitAndRunPolicy) else { continue }
      if !preparedQuery.isEmpty,
        !searchIndex.matches(torrent: torrent, preparedQuery: preparedQuery)
      {
        continue
      }
      let presentation =
        presentationsByID[torrent.id]
        ?? TransferRowPresentation(torrent: torrent, hitAndRunPolicy: hitAndRunPolicy)
      matched.append(presentation)
    }

    matched.sort { lhs, rhs in
      if lhs.addedDate != rhs.addedDate {
        return lhs.addedDate > rhs.addedDate
      }
      let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
      if nameOrder != .orderedSame {
        return nameOrder == .orderedAscending
      }
      return lhs.id.rawValue < rhs.id.rawValue
    }

    visibleRows = matched
    if matched.isEmpty, activeFilter == .errors, needsErrorTrackerInspection {
      if errorInspectionFailed,
        case .stale(_, .refreshFailed(let message, _, _)) = freshnessState
      {
        viewState = .failed(message: message)
      } else {
        viewState = .loading
      }
    } else if torrents.isEmpty {
      viewState = .empty
    } else if matched.isEmpty {
      viewState = .noResults(totalCount: torrents.count)
    } else {
      viewState = .populated
    }
  }

  /// Whole seconds left while waiting for an automatic retry.
  public func retrySecondsRemaining(at date: Date) -> Int? {
    guard let retryDeadline, !isRefreshing, case .stale(_, .refreshFailed) = freshnessState
    else { return nil }
    let remaining = retryDeadline.timeIntervalSince(date)
    guard remaining > 0 else { return nil }
    return Int(exactly: remaining.rounded(.up))
  }

  private func scheduleNextPoll() -> TimeInterval {
    let delay = backoffPolicy.nextDelay(baseInterval: basePollingInterval)
    retryDeadline = backoffPolicy.consecutiveFailures > 0 ? now().addingTimeInterval(delay) : nil
    return delay
  }

  private func startPollingLoop(immediateRefresh: Bool, forceFullSync: Bool) {
    guard sceneActivity == .active, serverProfile != nil, activeBackend != nil else { return }

    // Cancel any existing loop first so repeated lifecycle transitions never multiply polling.
    cancelPollingLoop()

    pollingLoopToken &+= 1
    let token = pollingLoopToken
    let expectedGeneration = serverGeneration
    let sleep = sleepOperation
    activePollingLoopTokens.insert(token)
    activePollingLoopCount = activePollingLoopTokens.count

    pollingLoopTask = Task { @MainActor [weak self] in
      defer {
        if let self {
          self.activePollingLoopTokens.remove(token)
          self.activePollingLoopCount = self.activePollingLoopTokens.count
          if self.pollingLoopToken == token {
            self.retryDeadline = nil
            self.pollingLoopTask = nil
          }
        }
      }

      var shouldRunImmediate = immediateRefresh
      var nextForceFullSync = forceFullSync

      while !Task.isCancelled, self?.pollingLoopToken == token {
        // Hold the browser only for a fetch, never across the next backoff sleep.
        if shouldRunImmediate {
          shouldRunImmediate = false
        } else {
          guard let delay = self?.scheduleNextPoll() else { break }
          do {
            try await sleep(delay)
          } catch {
            break
          }
        }

        guard let self, !Task.isCancelled,
          self.pollingLoopToken == token,
          self.serverGeneration == expectedGeneration,
          self.sceneActivity == .active,
          self.serverProfile != nil
        else { break }

        self.retryDeadline = nil
        self.pollingCycleCount += 1
        let useFullSync = nextForceFullSync
        nextForceFullSync = false

        let fetchTask = Task { @MainActor [weak self] in
          guard let self, self.pollingLoopToken == token, !Task.isCancelled else { return }
          _ = await self.performFetch(forceFullSync: useFullSync)
        }
        self.inFlightPeriodicFetchTask = fetchTask
        await fetchTask.value
        if self.pollingLoopToken == token {
          self.inFlightPeriodicFetchTask = nil
        }
      }
    }
  }

  private func scheduleErrorInspectionRefresh() {
    guard serverProfile != nil, activeBackend != nil, sceneActivity == .active else { return }
    if errorInspectionTask != nil { return }
    let expectedGeneration = serverGeneration
    cancelPollingLoop()
    let id = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self, self.serverGeneration == expectedGeneration else { return }
      if !Task.isCancelled {
        await self.performFetch(forceFullSync: true)
      }
      guard self.serverGeneration == expectedGeneration, self.errorInspectionTaskID == id else {
        return
      }
      self.errorInspectionTask = nil
      self.errorInspectionTaskID = nil
      self.manualRefreshes.removeValue(forKey: id)
      if self.serverProfile != nil, self.sceneActivity == .active,
        self.pollingLoopTask == nil, self.manualRefreshes.isEmpty
      {
        self.startPollingLoop(immediateRefresh: false, forceFullSync: false)
      }
    }
    manualRefreshes[id] = task
    errorInspectionTaskID = id
    errorInspectionTask = task
  }

  private func cancelErrorInspectionRefresh(restartPollingIfActive: Bool) {
    guard let task = errorInspectionTask else { return }
    let id = errorInspectionTaskID
    errorInspectionTask = nil
    errorInspectionTaskID = nil
    if let id {
      manualRefreshes.removeValue(forKey: id)
    }
    task.cancel()
    if restartPollingIfActive, serverProfile != nil, sceneActivity == .active,
      pollingLoopTask == nil, manualRefreshes.isEmpty
    {
      let needsImmediate = !hasCompletedInitialFullSync && backoffPolicy.consecutiveFailures == 0
      startPollingLoop(immediateRefresh: needsImmediate, forceFullSync: needsImmediate)
    }
  }

  private func cancelPollingLoop() {
    retryDeadline = nil
    pollingLoopToken &+= 1
    activePollingLoopTokens.removeAll()
    activePollingLoopCount = 0
    pollingLoopTask?.cancel()
    pollingLoopTask = nil
    inFlightPeriodicFetchTask?.cancel()
    inFlightPeriodicFetchTask = nil
  }

  private nonisolated static func emptyFilterCounts() -> [TorrentFilter: Int] {
    var counts: [TorrentFilter: Int] = [:]
    for filter in TorrentFilter.mobileCases {
      counts[filter] = 0
    }
    return counts
  }
}
