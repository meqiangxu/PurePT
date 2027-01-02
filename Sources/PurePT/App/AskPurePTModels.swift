import Foundation
import PurePTCore
import PurePTFoundationModels

/// User-selected server scope for an Ask PurePT Mac conversation.
enum AskPurePTScopeChoice: Equatable, Hashable, Sendable {
  /// Target only the currently selected server profile.
  case activeServer
  /// Target every configured and authorized server profile.
  case allAuthorized
  /// Target a specific server profile by identifier.
  case server(UUID)
}

/// Captured main-window view state restored when navigating back from Ask PurePT.
struct AskPurePTNavigationSnapshot: Equatable, Sendable {
  /// Selected server profile identifier before jumping.
  let selectedProfileID: UUID
  /// Active sidebar filter before jumping.
  let sidebarFilter: SidebarFilter
  /// Active search text before jumping.
  let searchQuery: String
  /// Active torrent list layout mode before jumping.
  let torrentViewMode: TorrentViewMode
  /// Selected torrent identifiers before jumping.
  let selectedTorrentIDs: Set<TorrentID>
  /// Last inspected torrent identifier before jumping.
  let lastInspectedTorrentID: TorrentID?
  /// Whether the inspector panel was open before jumping.
  let isInspectorPresented: Bool
  /// Whether the fleet overview screen was active before jumping.
  let isFleetOverviewActive: Bool
  /// Active Hit & Run forecast bucket filter before jumping, if any.
  let hitAndRunForecastFilterBucket: HitAndRunForecastBucket?
  /// Active Hit & Run forecast filtered IDs before jumping, if any.
  let hitAndRunForecastFilterIDs: Set<TorrentID>?
}

/// Active native table filter applied from an Ask PurePT result.
struct AskPurePTFilterState: Equatable, Sendable {
  /// Human-readable description of the applied filter.
  let title: String
  /// Server profile owning the filtered task IDs.
  let serverID: UUID
  /// Exact canonical torrent IDs mapped from the Ask PurePT answer.
  let torrentIDs: Set<TorrentID>
  /// Observation timestamp carried from the source answer.
  let observedAt: Date?
  /// Previous main-window view snapshot used for back navigation.
  let previousSnapshot: AskPurePTNavigationSnapshot
}

/// Deferred Ask PurePT navigation action completed after a server switch finishes syncing.
enum PendingAskPurePTNavigation: Equatable, Sendable {
  /// Open the inspector for a specific task once the owning server finishes syncing.
  case inspectTask(
    serverID: UUID,
    torrentID: TorrentID,
    title: String,
    connectionEpoch: Int,
    previousSnapshot: AskPurePTNavigationSnapshot
  )
  /// Apply a filtered compact table once the target server finishes syncing.
  case filteredTable(
    serverID: UUID,
    torrentIDs: Set<TorrentID>,
    title: String,
    observedAt: Date?,
    excludedNotice: String?,
    connectionEpoch: Int,
    previousSnapshot: AskPurePTNavigationSnapshot
  )
  /// Restore a previous view snapshot after switching back to its server.
  case restoreSnapshot(
    AskPurePTNavigationSnapshot,
    connectionEpoch: Int
  )

  /// Server profile identifier targeted by this deferred navigation action.
  var serverID: UUID {
    switch self {
    case .inspectTask(let serverID, _, _, _, _):
      return serverID
    case .filteredTable(let serverID, _, _, _, _, _, _):
      return serverID
    case .restoreSnapshot(let snapshot, _):
      return snapshot.selectedProfileID
    }
  }

  /// Connection epoch captured when the server switch started.
  var connectionEpoch: Int {
    switch self {
    case .inspectTask(_, _, _, let epoch, _):
      return epoch
    case .filteredTable(_, _, _, _, _, let epoch, _):
      return epoch
    case .restoreSnapshot(_, let epoch):
      return epoch
    }
  }
}

/// Review-only navigation target linked to a locally resolved opaque reference.
struct AskPurePTLinkedTarget: Identifiable, Equatable, Hashable, Sendable {
  /// Opaque local reference token safe for display and lookup.
  let opaqueRef: String
  /// Native review destination kind.
  let destination: AskPurePTNavigationReference.Destination
  /// Owning server profile identifier.
  let serverID: UUID
  /// Redacted display name of the owning server.
  let serverName: String
  /// Canonical task identifier when targeting a single torrent.
  let torrentID: String?
  /// Redacted primary display title for the row.
  let displayTitle: String
  /// Redacted secondary metadata line for the row.
  let subtitle: String
  /// Normalized status label when available.
  let statusTag: String?
  /// True when the target reports an error.
  let hasError: Bool

  var id: String { opaqueRef }
}

/// Local presentation of a single server status row including safety and H&R timers.
struct AskPurePTLiveStatusPresentation: Identifiable, Equatable, Sendable {
  /// Opaque reference identifying this server.
  let opaqueRef: String
  /// Server profile identifier.
  let serverID: UUID
  /// Redacted server name.
  let serverName: String
  /// Backend engine kind.
  let engine: EngineKind
  /// Per-server query availability state.
  let availability: MobileQueryAvailability
  /// Observation timestamp recorded for this server.
  let observedAt: Date
  /// Fail-closed PT Safe Mode status.
  let ptSafetyStatus: MobilePTSafetyStatus
  /// Names of enabled unsafe discovery protocols.
  let unsafeProtocols: [String]
  /// Whether Turtle Mode is currently enabled.
  let isTurtleModeEnabled: Bool
  /// Aggregate upload rate in bytes per second.
  let uploadSpeedBytesPerSecond: Int64
  /// Aggregate download rate in bytes per second.
  let downloadSpeedBytesPerSecond: Int64
  /// Active task count.
  let activeTaskCount: Int
  /// Seeding task count.
  let seedingTaskCount: Int
  /// Paused task count.
  let pausedTaskCount: Int
  /// Total task count.
  let totalTaskCount: Int
  /// Error task count.
  let errorTaskCount: Int
  /// Whether active local H&R rules were known and evaluable.
  let hitAndRunRuleStatus: MobileHitAndRunRuleStatus
  /// Count of H&R-protected tasks, or nil when rules are unknown.
  let protectedHitAndRunCount: Int?
  /// Closest H&R countdown timers sorted by remaining time.
  let topHitAndRunTimers: [WidgetHitAndRunTimer]

  var id: String { opaqueRef }
}

/// Local presentation distinguishing verified error evidence from likely cause notes.
struct AskPurePTErrorGroupPresentation: Identifiable, Equatable, Sendable {
  /// Deterministic group key.
  let groupKey: String
  /// True when the group matched a verified tracker error dictionary entry.
  let isVerifiedDictionaryMatch: Bool
  /// Redacted group title.
  let title: String
  /// Verified category when matched.
  let category: String?
  /// Likely cause explanation derived from the dictionary or heuristics.
  let likelyCauseExplanation: String?
  /// Recommended follow-up action.
  let recommendedAction: String?
  /// Number of affected tasks in this group.
  let affectedTaskCount: Int
  /// Sample tasks linked via opaque local references.
  let sampleTargets: [AskPurePTLinkedTarget]

  var id: String { groupKey }
}

/// Local read-only detail payload rendered exclusively inside PurePT.
enum AskPurePTLocalDetailSnapshot: Equatable, Sendable {
  /// Authorized server summaries.
  case servers([AskPurePTLinkedTarget])
  /// Live transfer, PT Safe Mode, and H&R countdown statuses.
  case liveStatus([AskPurePTLiveStatusPresentation])
  /// Filtered task rows with opaque local references.
  case tasks([AskPurePTLinkedTarget])
  /// Grouped tracker and local error diagnostics.
  case diagnostics([AskPurePTErrorGroupPresentation])
  /// Reclaim candidate rows with opaque local references.
  case reclaim([AskPurePTLinkedTarget])
}

/// Single conversation turn recorded in the Ask PurePT Mac panel.
struct AskPurePTTurn: Identifiable, Equatable, Sendable {
  /// Unique turn identifier.
  let id: UUID
  /// Sanitized user question or filter label.
  let question: String
  /// Timestamp when this turn finished.
  let createdAt: Date
  /// Guarded session response containing provenance, facts, and untrusted text.
  let response: AskPurePTSessionResponse
  /// Strictly local read-only details never shared with any model.
  let localDetail: AskPurePTLocalDetailSnapshot?
  /// Server failures observed during a multi-server query.
  let serverFailures: [AskPurePTServerFailure]
  /// Optional redacted notice when a query was cancelled or failed.
  let notice: String?

  /// Observation timestamp carried from the authoritative tool answer.
  var observedAt: Date? { response.observedAt }

  /// True when data is partial, incomplete, stale, truncated, or unavailable.
  var isPartialOrLimited: Bool {
    if response.truncated || !serverFailures.isEmpty {
      return true
    }
    guard let coverage = response.coverage else { return false }
    return coverage == .partial
      || coverage == .incomplete
      || coverage == .stale
      || coverage == .unavailable
  }

  /// Linked task targets available for opening a native filtered table.
  var taskTargets: [AskPurePTLinkedTarget] {
    guard let localDetail else { return [] }
    switch localDetail {
    case .tasks(let rows), .reclaim(let rows):
      return rows.filter { $0.torrentID != nil }
    case .diagnostics(let groups):
      var seen: Set<String> = []
      var targets: [AskPurePTLinkedTarget] = []
      for group in groups {
        for sample in group.sampleTargets where sample.torrentID != nil {
          if seen.insert(sample.opaqueRef).inserted {
            targets.append(sample)
          }
        }
      }
      return targets
    case .servers, .liveStatus:
      return []
    }
  }
}

/// Suggested natural-language question offered in the Ask PurePT Mac view.
struct AskPurePTSuggestedQuestion: Identifiable, Equatable, Sendable {
  /// Stable identifier for SwiftUI rendering and tests.
  let id: String
  /// Localized display label shown on the chip.
  let title: String
  /// Question text submitted when selected.
  let prompt: String

  /// Returns localized starter questions covering status, stalled, errors, and H&R.
  static func defaults(locale: String) -> [AskPurePTSuggestedQuestion] {
    let normalized = L10n.normalizeLocale(locale)
    switch normalized {
    case "zh-Hans":
      return [
        AskPurePTSuggestedQuestion(
          id: "stalled_downloads",
          title: "停滞下载",
          prompt: "这台服务器上哪些下载停滞了？"
        ),
        AskPurePTSuggestedQuestion(
          id: "tracker_errors",
          title: "Tracker 错误",
          prompt: "显示有 Tracker 错误的任务"
        ),
        AskPurePTSuggestedQuestion(
          id: "live_safety",
          title: "状态与安全",
          prompt: "当前实时状态和 PT 安全模式如何？"
        ),
        AskPurePTSuggestedQuestion(
          id: "error_groups",
          title: "错误诊断分组",
          prompt: "按原因分组显示错误诊断"
        ),
        AskPurePTSuggestedQuestion(
          id: "reclaim",
          title: "可回收空间",
          prompt: "有哪些可回收空间候选？"
        ),
      ]
    case "es":
      return [
        AskPurePTSuggestedQuestion(
          id: "stalled_downloads",
          title: "Descargas estancadas",
          prompt: "Which downloads are stalled on this server?"
        ),
        AskPurePTSuggestedQuestion(
          id: "tracker_errors",
          title: "Errores de tracker",
          prompt: "Show tasks with tracker errors"
        ),
        AskPurePTSuggestedQuestion(
          id: "live_safety",
          title: "Estado y seguridad",
          prompt: "Show live status and PT Safe Mode"
        ),
        AskPurePTSuggestedQuestion(
          id: "error_groups",
          title: "Grupos de errores",
          prompt: "Show grouped error diagnostics"
        ),
        AskPurePTSuggestedQuestion(
          id: "reclaim",
          title: "Espacio recuperable",
          prompt: "Show reclaim candidates"
        ),
      ]
    default:
      return [
        AskPurePTSuggestedQuestion(
          id: "stalled_downloads",
          title: "Stalled downloads",
          prompt: "Which downloads are stalled on this server?"
        ),
        AskPurePTSuggestedQuestion(
          id: "tracker_errors",
          title: "Tracker errors",
          prompt: "Show tasks with tracker errors"
        ),
        AskPurePTSuggestedQuestion(
          id: "live_safety",
          title: "Status & safety",
          prompt: "Show live status and PT Safe Mode"
        ),
        AskPurePTSuggestedQuestion(
          id: "error_groups",
          title: "Error groups",
          prompt: "Show grouped error diagnostics"
        ),
        AskPurePTSuggestedQuestion(
          id: "reclaim",
          title: "Reclaim candidates",
          prompt: "Show reclaim candidates"
        ),
      ]
    }
  }
}
