import Foundation

/// Status-based filter criteria for the torrent list.
public enum TorrentFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
  /// Show all torrents.
  case all = "All"
  /// Show torrents actively transferring data.
  case active = "Active"
  /// Show downloading, queued-to-download, and verifying torrents.
  case downloading = "Downloading"
  /// Show seeding and queued-to-seed torrents.
  case seeding = "Seeding"
  /// Show torrents currently protected by Hit & Run rules.
  case hitAndRun = "H&R Protected"
  /// Show paused torrents.
  case paused = "Paused"
  /// Show torrents reporting local or tracker errors.
  case errors = "Errors"

  /// Core status filters surfaced on iPhone and iPad.
  public static let mobileCases: [TorrentFilter] = [
    .all,
    .active,
    .downloading,
    .seeding,
    .hitAndRun,
    .paused,
    .errors,
  ]

  /// Stable identifier matching the raw localization key.
  public var id: String { rawValue }

  /// Localized display title for this filter.
  public var localizedTitle: String {
    L10n.string(rawValue)
  }

  /// SF Symbol name representing this filter.
  public var symbolName: String {
    switch self {
    case .all: return "tray.full"
    case .active: return "bolt.fill"
    case .downloading: return "arrow.down.circle"
    case .seeding: return "arrow.up.circle"
    case .hitAndRun: return "clock.badge.exclamationmark"
    case .paused: return "pause.circle"
    case .errors: return "exclamationmark.triangle"
    }
  }

  /// Returns true when `torrent` satisfies this filter under `policy`.
  public func matches(
    _ torrent: Torrent,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = []
  ) -> Bool {
    switch self {
    case .all:
      return true
    case .active:
      return torrent.isActive
    case .downloading:
      return torrent.status.isDownloadingGroup
    case .seeding:
      return torrent.status.isSeedingGroup
    case .hitAndRun:
      return policy.evaluate(for: torrent, trackerProfiles: trackerProfiles).isProtected
    case .paused:
      return torrent.status.isPaused
    case .errors:
      return torrent.hasError
    }
  }
}

/// Sort key options for ordering the torrent list or table.
public enum TorrentSortOption: String, CaseIterable, Identifiable, Hashable, Sendable {
  /// Sort by date added.
  case addedDate = "Added Date"
  /// Sort alphabetically by torrent name.
  case name = "Name"
  /// Sort by total size.
  case size = "Size"
  /// Sort by completion fraction.
  case progress = "Progress"
  /// Sort by lifecycle status.
  case status = "Status"
  /// Sort by current download rate.
  case downloadSpeed = "Download Speed"
  /// Sort by current upload rate.
  case uploadSpeed = "Upload Speed"
  /// Sort by share ratio.
  case ratio = "Share Ratio"
  /// Sort by lifetime uploaded bytes.
  case uploaded = "Uploaded"
  /// Sort by connected peer count.
  case peers = "Peers"
  /// Sort by primary tracker host.
  case tracker = "Tracker"
  /// Sort by daemon queue position.
  case queuePosition = "Queue Order"
  /// Sort by cumulative seeding duration.
  case seedingTime = "Seeding Time"

  /// Stable identifier matching the raw localization key.
  public var id: String { rawValue }

  /// Localized display title for this sort option.
  public var localizedTitle: String {
    L10n.string(rawValue)
  }

  /// Default sort direction (`true` for ascending) when selecting this option.
  public var defaultAscending: Bool {
    switch self {
    case .name, .status, .tracker, .queuePosition:
      return true
    case .addedDate, .size, .progress, .downloadSpeed, .uploadSpeed, .ratio, .uploaded, .peers,
      .seedingTime:
      return false
    }
  }

  /// True when the sort key changes frequently during live transfer updates.
  public var isLiveVolatile: Bool {
    switch self {
    case .downloadSpeed, .uploadSpeed, .peers, .progress, .ratio, .uploaded, .seedingTime:
      return true
    case .addedDate, .name, .size, .status, .tracker, .queuePosition:
      return false
    }
  }
}

/// Sidebar selection scope across status, tracker host, or user label.
public enum SidebarFilter: Hashable, Sendable {
  /// Filter by lifecycle status.
  case status(TorrentFilter)
  /// Filter by tracker host.
  case tracker(String)
  /// Filter by user-assigned label.
  case label(String)

  /// Display title for the selected sidebar item.
  public var title: String {
    switch self {
    case .status(let filter):
      return filter.localizedTitle
    case .tracker(let host):
      return host
    case .label(let label):
      return label
    }
  }

  /// SF Symbol name representing the sidebar category.
  public var symbolName: String {
    switch self {
    case .status(let filter):
      return filter.symbolName
    case .tracker:
      return "globe"
    case .label:
      return "tag.fill"
    }
  }

  /// True when the sidebar filter shows all torrents.
  public var isAllStatus: Bool {
    self == .status(.all)
  }
}

/// Aggregated torrent count and error summary for a single tracker host.
public struct TrackerGroup: Identifiable, Equatable, Hashable, Sendable {
  /// Normalized tracker host name.
  public let host: String
  /// Number of torrents using this tracker.
  public let torrentCount: Int
  /// Number of torrents reporting errors on this tracker.
  public let errorCount: Int

  /// Creates a tracker sidebar group.
  public init(host: String, torrentCount: Int, errorCount: Int) {
    self.host = host
    self.torrentCount = torrentCount
    self.errorCount = errorCount
  }

  /// Stable identifier matching `host`.
  public var id: String { host }
  /// True when at least one torrent in this group has an error.
  public var hasError: Bool { errorCount > 0 }
}

/// Aggregated torrent count for a user label in the sidebar.
public struct LabelGroup: Identifiable, Equatable, Hashable, Sendable {
  /// Display label name.
  public let name: String
  /// Number of torrents carrying this label.
  public let torrentCount: Int

  /// Creates a label sidebar group.
  public init(name: String, torrentCount: Int) {
    self.name = name
    self.torrentCount = torrentCount
  }

  /// Case-insensitive stable identifier for the label.
  public var id: String { name.lowercased() }
}

/// Helpers for normalizing, parsing, merging, and coloring torrent labels.
public enum TorrentLabelUtility {
  /// Suggested default labels offered in the label editor.
  public static let suggestedLabels: [String] = [
    "Movies",
    "TV",
    "Music",
    "Cross-Seed",
    "4K",
  ]

  /// Normalizes a single label string, rejecting empty values or commas (disallowed by
  /// Transmission RPC).
  public static func normalizeSingleLabel(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(",") else { return nil }
    return trimmed
  }

  /// Splits user-entered comma- or newline-delimited label input into deduplicated, valid labels.
  public static func parseInput(_ input: String) -> [String] {
    let separators = CharacterSet(charactersIn: ",\n\r")
    let rawTokens = input.components(separatedBy: separators)
    return normalizeList(rawTokens)
  }

  /// Trims, drops empty or comma-containing labels, and deduplicates case-insensitively while
  /// preserving first-seen order and casing.
  public static func normalizeList(_ rawLabels: [String]) -> [String] {
    var seenKeys = Set<String>()
    var result: [String] = []
    for raw in rawLabels {
      guard let normalized = normalizeSingleLabel(raw) else { continue }
      let key = normalized.lowercased()
      if seenKeys.insert(key).inserted {
        result.append(normalized)
      }
    }
    return result
  }

  /// Returns an updated label array with `adding` merged into `existing` without duplicates.
  public static func merging(existing: [String], adding: [String]) -> [String] {
    normalizeList(existing + adding)
  }

  /// Returns an updated label array with `label` removed using case-insensitive matching.
  public static func removing(_ label: String, from existing: [String]) -> [String] {
    let targetKey = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !targetKey.isEmpty else { return normalizeList(existing) }
    return normalizeList(existing).filter { $0.lowercased() != targetKey }
  }

  /// Deterministic palette index (0..<paletteCount) derived from a stable FNV-1a hash of the
  /// lowercased label so label chip colors remain consistent across launches.
  public static func stableColorIndex(for label: String, paletteCount: Int) -> Int {
    guard paletteCount > 0 else { return 0 }
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in label.lowercased().utf8 {
      hash ^= UInt64(byte)
      hash &*= 1_099_511_628_211
    }
    return Int(hash % UInt64(paletteCount))
  }
}
