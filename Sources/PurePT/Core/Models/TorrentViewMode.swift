import Foundation
import PurePTCore

/// Presentation layout for the main torrent list.
enum TorrentViewMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case cards
  case compactTable

  var id: String { rawValue }

  var label: String {
    switch self {
    case .cards:
      return L10n.string("Cards")
    case .compactTable:
      return L10n.string("Compact Table")
    }
  }

  var shortLabel: String {
    switch self {
    case .cards:
      return L10n.string("Cards")
    case .compactTable:
      return L10n.string("Table")
    }
  }

  var symbolName: String {
    switch self {
    case .cards:
      return "rectangle.grid.1x2"
    case .compactTable:
      return "tablecells"
    }
  }
}

/// Vertical density for rich torrent cards.
enum CardDensity: String, CaseIterable, Identifiable, Codable, Sendable {
  case comfortable
  case compact

  var id: String { rawValue }

  var label: String {
    switch self {
    case .comfortable:
      return L10n.string("Comfortable")
    case .compact:
      return L10n.string("Compact")
    }
  }

  var subtitle: String {
    switch self {
    case .comfortable:
      return L10n.string(
        "Spacious two-line layout with full labels and inline error banners."
      )
    case .compact:
      return L10n.string(
        "Tighter spacing and single-line banners to fit more cards on screen."
      )
    }
  }

  var symbolName: String {
    switch self {
    case .comfortable:
      return "rectangle.grid.1x2"
    case .compact:
      return "list.bullet.rectangle"
    }
  }
}

/// Active tab in the torrent inspector sidebar.
enum InspectorTab: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
  case overview = "Overview"
  case trackers = "Trackers"
  case files = "Files"
  case peers = "Peers"

  var id: String { rawValue }
}

/// Direction for keyboard arrow selection navigation.
enum SelectionMoveDirection: Equatable, Sendable {
  case up
  case down
}

/// Shared sort comparator used by both Cards mode and SwiftUI Table columns.
struct TorrentSortComparator: SortComparator, Hashable, Sendable {
  let column: TorrentSortOption
  var order: SortOrder

  init(column: TorrentSortOption, order: SortOrder? = nil) {
    self.column = column
    self.order = order ?? (column.defaultAscending ? .forward : .reverse)
  }

  func compare(_ lhs: Torrent, _ rhs: Torrent) -> ComparisonResult {
    if column == .tracker {
      let lhsHost = lhs.primaryTrackerHost ?? ""
      let rhsHost = rhs.primaryTrackerHost ?? ""
      if lhsHost.isEmpty != rhsHost.isEmpty {
        return lhsHost.isEmpty ? .orderedDescending : .orderedAscending
      }
    }

    let baseResult = compareBase(lhs, rhs)
    if baseResult == .orderedSame {
      if lhs.id == rhs.id {
        return .orderedSame
      }
      // Keep tie-breaking deterministic regardless of ascending/descending direction.
      return lhs.id < rhs.id ? .orderedAscending : .orderedDescending
    }

    if order == .forward {
      return baseResult
    }
    return baseResult == .orderedAscending ? .orderedDescending : .orderedAscending
  }

  /// Returns true when `lhs` and `rhs` produce the same sort key for this comparator's column.
  func sortKeyMatches(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    switch column {
    case .name:
      return lhs.name == rhs.name
    case .size:
      return lhs.effectiveTotalBytes == rhs.effectiveTotalBytes
    case .progress:
      return lhs.displayedProgress == rhs.displayedProgress
    case .status:
      return statusSortRank(for: lhs) == statusSortRank(for: rhs)
    case .downloadSpeed:
      return lhs.rateDownload == rhs.rateDownload
    case .uploadSpeed:
      return lhs.rateUpload == rhs.rateUpload
    case .ratio:
      return sortableRatio(lhs.uploadRatio) == sortableRatio(rhs.uploadRatio)
    case .uploaded:
      return lhs.uploadedEver == rhs.uploadedEver
    case .peers:
      return lhs.peersConnected == rhs.peersConnected
        && lhs.peersSendingToUs == rhs.peersSendingToUs
        && lhs.peersGettingFromUs == rhs.peersGettingFromUs
    case .tracker:
      return lhs.primaryTrackerHost == rhs.primaryTrackerHost
    case .addedDate:
      return lhs.addedDate == rhs.addedDate
    case .queuePosition:
      return lhs.queuePosition == rhs.queuePosition
    case .seedingTime:
      return lhs.secondsSeeding == rhs.secondsSeeding
    }
  }

  private func compareBase(_ lhs: Torrent, _ rhs: Torrent) -> ComparisonResult {
    switch column {
    case .name:
      return lhs.name.localizedStandardCompare(rhs.name)
    case .size:
      return compareComparable(lhs.effectiveTotalBytes, rhs.effectiveTotalBytes)
    case .progress:
      return compareComparable(lhs.displayedProgress, rhs.displayedProgress)
    case .status:
      return compareComparable(statusSortRank(for: lhs), statusSortRank(for: rhs))
    case .downloadSpeed:
      return compareComparable(lhs.rateDownload, rhs.rateDownload)
    case .uploadSpeed:
      return compareComparable(lhs.rateUpload, rhs.rateUpload)
    case .ratio:
      return compareComparable(
        sortableRatio(lhs.uploadRatio),
        sortableRatio(rhs.uploadRatio)
      )
    case .uploaded:
      return compareComparable(lhs.uploadedEver, rhs.uploadedEver)
    case .peers:
      let connected = compareComparable(lhs.peersConnected, rhs.peersConnected)
      if connected != .orderedSame {
        return connected
      }
      return compareComparable(
        lhs.peersSendingToUs + lhs.peersGettingFromUs,
        rhs.peersSendingToUs + rhs.peersGettingFromUs
      )
    case .tracker:
      let lhsHost = lhs.primaryTrackerHost ?? ""
      let rhsHost = rhs.primaryTrackerHost ?? ""
      if lhsHost.isEmpty != rhsHost.isEmpty {
        return lhsHost.isEmpty ? .orderedDescending : .orderedAscending
      }
      return lhsHost.localizedCaseInsensitiveCompare(rhsHost)
    case .addedDate:
      return compareComparable(lhs.addedDate, rhs.addedDate)
    case .queuePosition:
      return compareComparable(lhs.queuePosition, rhs.queuePosition)
    case .seedingTime:
      return compareComparable(lhs.secondsSeeding, rhs.secondsSeeding)
    }
  }

  private func statusSortRank(for torrent: Torrent) -> Int {
    if torrent.hasError || torrent.hasTrackerAnnounceError {
      return 0
    }
    switch torrent.status {
    case .download:
      return 1
    case .downloadWait:
      return 2
    case .check:
      return 3
    case .checkWait:
      return 4
    case .seed:
      return 5
    case .seedWait:
      return 6
    case .stopped:
      return 7
    }
  }

  private func sortableRatio(_ ratio: Double) -> Double {
    // Transmission uses -2 for infinite ratio (seeded with 0 downloaded) and -1 for N/A.
    if ratio == -2 || ratio.isInfinite {
      return .infinity
    }
    if ratio < 0 || ratio.isNaN {
      return -Double.greatestFiniteMagnitude
    }
    return ratio
  }

  private func compareComparable<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
    if lhs < rhs {
      return .orderedAscending
    }
    if lhs > rhs {
      return .orderedDescending
    }
    return .orderedSame
  }
}
