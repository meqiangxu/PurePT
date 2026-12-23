#if canImport(WidgetKit) && canImport(SwiftUI)
  import Foundation
  import PurePTCore
  import SwiftUI
  import WidgetKit

  /// Reason a persisted widget snapshot cannot be displayed as live daemon status.
  public enum PurePTWidgetUnavailableReason: Equatable, Sendable {
    /// No snapshot file exists on disk yet.
    case missing
    /// The snapshot file could not be read or decoded cleanly.
    case corrupt
    /// The snapshot file declares an unsupported schema version.
    case unsupportedVersion
  }

  /// State carried by a `PurePTWidgetEntry`.
  public enum PurePTWidgetEntryState: Equatable, Sendable {
    /// Sample snapshot reserved exclusively for WidgetKit previews.
    case previewPlaceholder
    /// No usable snapshot exists on disk; no safety claim may be displayed.
    case unavailable(PurePTWidgetUnavailableReason)
    /// Valid snapshot evaluated as fresh at `entry.date`.
    case live(WidgetStatusSnapshot)
    /// Valid snapshot whose `updatedAt` timestamp is expired, invalid, or future-skewed.
    case stale(WidgetStatusSnapshot)
  }

  /// Visual badge category for the widget header row.
  public enum PurePTWidgetBadgeState: Equatable, Sendable {
    /// Fresh connected daemon verified PT Safe.
    case safe
    /// Fresh connected daemon with unsafe peer discovery enabled.
    case unsafe
    /// Disconnected daemon snapshot (fresh or stale).
    case offline
    /// Connected snapshot whose data is stale or has an invalid timestamp.
    case stale
    /// Missing, corrupt, or unsupported snapshot data.
    case unavailable
  }

  /// Timeline entry carrying a privacy-safe widget state and optional `WidgetStatusSnapshot`.
  public struct PurePTWidgetEntry: TimelineEntry, Sendable {
    /// Scheduled timeline date for this entry.
    public let date: Date
    /// Redacted daemon status snapshot when available (or sample data for previews only).
    public let snapshot: WidgetStatusSnapshot?
    /// True only when rendering WidgetKit preview sample data.
    public let isPlaceholder: Bool
    /// Explicit entry state governing badge safety and stale/unavailable presentation.
    public let state: PurePTWidgetEntryState

    /// Creates a `PurePTWidgetEntry` with an explicit `PurePTWidgetEntryState`.
    public init(date: Date, state: PurePTWidgetEntryState) {
      self.date = date
      self.state = state
      switch state {
      case .previewPlaceholder:
        self.snapshot = .placeholder
        self.isPlaceholder = true
      case .unavailable:
        self.snapshot = nil
        self.isPlaceholder = false
      case .live(let snapshot), .stale(let snapshot):
        self.snapshot = snapshot
        self.isPlaceholder = false
      }
    }

    /// Creates a `PurePTWidgetEntry` from `snapshot`, evaluating freshness at `date` when live.
    public init(
      date: Date,
      snapshot: WidgetStatusSnapshot,
      isPlaceholder: Bool = false,
      staleAfterSeconds: TimeInterval = WidgetStatusSnapshot.defaultStaleAfterSeconds
    ) {
      self.date = date
      self.snapshot = snapshot
      self.isPlaceholder = isPlaceholder
      if isPlaceholder {
        self.state = .previewPlaceholder
      } else {
        switch snapshot.freshness(at: date, staleAfter: staleAfterSeconds) {
        case .fresh:
          self.state = .live(snapshot)
        case .stale:
          self.state = .stale(snapshot)
        }
      }
    }
  }

  /// Derived localized strings, accessibility labels, and deep link for a widget entry.
  public struct PurePTWidgetPresentation: Equatable, Sendable {
    /// Header badge state governing icon and safety claims.
    public let badgeState: PurePTWidgetBadgeState
    /// True when rendering preview-only placeholder sample data.
    public let isPreviewPlaceholder: Bool
    /// True when no usable snapshot exists on disk.
    public let isUnavailable: Bool
    /// True when the snapshot is expired, invalid, or future-skewed.
    public let isStale: Bool
    /// True when the daemon is offline or unreachable.
    public let isOffline: Bool
    /// The server name shown in the header, defaulting to PurePT when unavailable.
    public let serverName: String
    /// Deep-link target opened when clicking the widget (`purept://errors` or `purept://open`).
    public let deepLinkURL: URL?
    /// Accessibility label for the security, offline, stale, or unavailable badge.
    public let statusBadgeLabel: String
    /// Accessibility label for the Turtle Mode badge when live, connected, and active.
    public let turtleBadgeLabel: String?
    /// Localized unavailable title shown when no usable snapshot exists.
    public let unavailableTitleText: String
    /// Localized unavailable detail describing how to recover.
    public let unavailableDetailText: String
    /// SF Symbol name shown for unavailable entries.
    public let unavailableSystemImage: String
    /// Localized stale title shown when a connected snapshot expires.
    public let staleTitleText: String
    /// Localized stale detail text shown when a connected snapshot expires.
    public let staleDetailText: String
    /// Localized offline title shown when disconnected.
    public let offlineTitleText: String
    /// Localized offline detail or redacted connection error shown when disconnected.
    public let offlineDetailText: String
    /// Localized last-update timestamp text, or `nil` for unavailable/preview entries.
    public let lastUpdatedText: String?
    /// The formatted upload speed, or a dash when unavailable or stale.
    public let uploadSpeedText: String
    /// The formatted download speed, or a dash when unavailable or stale.
    public let downloadSpeedText: String
    /// Accessibility label for the upload speed readout.
    public let uploadAccessibilityLabel: String
    /// Accessibility label for the download speed readout.
    public let downloadAccessibilityLabel: String
    /// Accessibility label for the error count pill when live errors exist.
    public let errorPillAccessibilityLabel: String?
    /// Localized summary string for the small widget footer.
    public let smallSummaryText: String
    /// Localized summary string for the medium widget footer.
    public let mediumSummaryText: String
    /// Localized summary string for the large widget header stats.
    public let largeSummaryText: String
    /// Localized section header for H&R countdowns.
    public let timerHeaderText: String
    /// Localized empty state text when no H&R timers are active.
    public let emptyTimersText: String

    /// Computes localized presentation strings and accessibility labels for `entry`.
    public init(entry: PurePTWidgetEntry) {
      switch entry.state {
      case .unavailable:
        self.unavailableTitleText = Self.unavailableTitle(for: entry.state)
        self.unavailableDetailText = Self.unavailableDetail(for: entry.state)
        self.unavailableSystemImage = Self.unavailableIcon(for: entry.state)
        self.staleTitleText = L10n.string("Data stale")
        self.staleDetailText = L10n.string("Open PurePT to refresh")
        self.offlineTitleText = L10n.string("Offline")
        self.emptyTimersText = L10n.string("No active H&R timers")
        self.badgeState = .unavailable
        self.isPreviewPlaceholder = false
        self.isUnavailable = true
        self.isStale = false
        self.isOffline = false
        self.serverName = "PurePT"
        self.deepLinkURL = URL(string: "purept://open")
        self.statusBadgeLabel = L10n.string("Unavailable")
        self.turtleBadgeLabel = nil
        self.offlineDetailText = L10n.string("Open PurePT to reconnect")
        self.lastUpdatedText = nil
        self.uploadSpeedText = "—"
        self.downloadSpeedText = "—"
        self.uploadAccessibilityLabel = L10n.string("Upload speed unavailable")
        self.downloadAccessibilityLabel = L10n.string("Download speed unavailable")
        self.errorPillAccessibilityLabel = nil
        self.smallSummaryText = L10n.string("Unavailable")
        self.mediumSummaryText = L10n.string("Unavailable")
        self.largeSummaryText = L10n.string("Unavailable")
        self.timerHeaderText = L10n.format("H&R Countdowns (%lld)", Int64(0))

      case .stale(let snapshot):
        self.unavailableTitleText = Self.unavailableTitle(for: entry.state)
        self.unavailableDetailText = Self.unavailableDetail(for: entry.state)
        self.unavailableSystemImage = Self.unavailableIcon(for: entry.state)
        self.staleTitleText = L10n.string("Data stale")
        self.staleDetailText = L10n.string("Open PurePT to refresh")
        self.offlineTitleText = L10n.string("Offline")
        self.emptyTimersText = L10n.string("No active H&R timers")
        let offline = !snapshot.isConnected
        self.isPreviewPlaceholder = false
        self.isUnavailable = false
        self.isStale = true
        self.isOffline = offline
        self.serverName = snapshot.serverName
        self.deepLinkURL = URL(string: "purept://open")
        self.turtleBadgeLabel = nil
        self.errorPillAccessibilityLabel = nil
        self.lastUpdatedText = Self.formattedLastUpdated(
          snapshot.updatedAt,
          relativeTo: entry.date
        )
        if offline {
          self.badgeState = .offline
          self.statusBadgeLabel = L10n.string("Offline · Stale")
        } else {
          self.badgeState = .stale
          self.statusBadgeLabel = L10n.string("Stale")
        }
        if let errorSummary = snapshot.redactedErrorSummary, !errorSummary.isEmpty {
          self.offlineDetailText = errorSummary
        } else {
          self.offlineDetailText = L10n.string("Open PurePT to reconnect")
        }
        self.uploadSpeedText = "—"
        self.downloadSpeedText = "—"
        self.uploadAccessibilityLabel = L10n.string("Upload speed stale")
        self.downloadAccessibilityLabel = L10n.string("Download speed stale")
        self.smallSummaryText = self.statusBadgeLabel
        self.mediumSummaryText = self.statusBadgeLabel
        self.largeSummaryText = self.statusBadgeLabel
        self.timerHeaderText = L10n.format("H&R Countdowns (%lld)", Int64(0))

      case .previewPlaceholder:
        let snapshot = entry.snapshot ?? .placeholder
        self = Self.makeLiveOrPreview(
          snapshot: snapshot,
          referenceDate: entry.date,
          isPreviewPlaceholder: true
        )

      case .live(let snapshot):
        self = Self.makeLiveOrPreview(
          snapshot: snapshot,
          referenceDate: entry.date,
          isPreviewPlaceholder: false
        )
      }
    }

    /// Computes localized presentation strings for `snapshot`, evaluating freshness at `date`.
    public init(
      snapshot: WidgetStatusSnapshot,
      at date: Date = Date(),
      staleAfterSeconds: TimeInterval = WidgetStatusSnapshot.defaultStaleAfterSeconds
    ) {
      let entry = PurePTWidgetEntry(
        date: date,
        snapshot: snapshot,
        isPlaceholder: false,
        staleAfterSeconds: staleAfterSeconds
      )
      self.init(entry: entry)
    }

    private init(
      badgeState: PurePTWidgetBadgeState,
      isPreviewPlaceholder: Bool,
      isUnavailable: Bool,
      isStale: Bool,
      isOffline: Bool,
      serverName: String,
      deepLinkURL: URL?,
      statusBadgeLabel: String,
      turtleBadgeLabel: String?,
      unavailableTitleText: String,
      unavailableDetailText: String,
      unavailableSystemImage: String,
      staleTitleText: String,
      staleDetailText: String,
      offlineTitleText: String,
      offlineDetailText: String,
      lastUpdatedText: String?,
      uploadSpeedText: String,
      downloadSpeedText: String,
      uploadAccessibilityLabel: String,
      downloadAccessibilityLabel: String,
      errorPillAccessibilityLabel: String?,
      smallSummaryText: String,
      mediumSummaryText: String,
      largeSummaryText: String,
      timerHeaderText: String,
      emptyTimersText: String
    ) {
      self.badgeState = badgeState
      self.isPreviewPlaceholder = isPreviewPlaceholder
      self.isUnavailable = isUnavailable
      self.isStale = isStale
      self.isOffline = isOffline
      self.serverName = serverName
      self.deepLinkURL = deepLinkURL
      self.statusBadgeLabel = statusBadgeLabel
      self.turtleBadgeLabel = turtleBadgeLabel
      self.unavailableTitleText = unavailableTitleText
      self.unavailableDetailText = unavailableDetailText
      self.unavailableSystemImage = unavailableSystemImage
      self.staleTitleText = staleTitleText
      self.staleDetailText = staleDetailText
      self.offlineTitleText = offlineTitleText
      self.offlineDetailText = offlineDetailText
      self.lastUpdatedText = lastUpdatedText
      self.uploadSpeedText = uploadSpeedText
      self.downloadSpeedText = downloadSpeedText
      self.uploadAccessibilityLabel = uploadAccessibilityLabel
      self.downloadAccessibilityLabel = downloadAccessibilityLabel
      self.errorPillAccessibilityLabel = errorPillAccessibilityLabel
      self.smallSummaryText = smallSummaryText
      self.mediumSummaryText = mediumSummaryText
      self.largeSummaryText = largeSummaryText
      self.timerHeaderText = timerHeaderText
      self.emptyTimersText = emptyTimersText
    }

    private static func makeLiveOrPreview(
      snapshot: WidgetStatusSnapshot,
      referenceDate: Date,
      isPreviewPlaceholder: Bool
    ) -> PurePTWidgetPresentation {
      let offline = !snapshot.isConnected
      let deepLinkURL: URL? =
        (!offline && snapshot.errorTorrentCount > 0)
        ? URL(string: "purept://errors")
        : URL(string: "purept://open")

      let badgeState: PurePTWidgetBadgeState
      let statusBadgeLabel: String
      let turtleBadgeLabel: String?
      if offline {
        badgeState = .offline
        statusBadgeLabel = L10n.string("Disconnected")
        turtleBadgeLabel = nil
      } else {
        turtleBadgeLabel =
          snapshot.isTurtleModeEnabled ? L10n.string("Turtle Mode Active") : nil
        if snapshot.isPTSafe {
          badgeState = .safe
          statusBadgeLabel = L10n.string("PT Safe")
        } else {
          badgeState = .unsafe
          if !snapshot.unsafeProtocols.isEmpty {
            statusBadgeLabel = L10n.format(
              "Unsafe: %@",
              snapshot.unsafeProtocols.joined(separator: ", ")
            )
          } else {
            statusBadgeLabel = L10n.string("PT Unsafe")
          }
        }
      }

      let offlineDetailText: String
      if let errorSummary = snapshot.redactedErrorSummary, !errorSummary.isEmpty {
        offlineDetailText = errorSummary
      } else {
        offlineDetailText = L10n.string("Open PurePT to reconnect")
      }

      let upSpeed = Formatters.speed(snapshot.uploadSpeedBytesPerSecond)
      let downSpeed = Formatters.speed(snapshot.downloadSpeedBytesPerSecond)
      let errorPillLabel: String? =
        (!offline && snapshot.errorTorrentCount > 0)
        ? L10n.format("%lld torrent errors", Int64(snapshot.errorTorrentCount))
        : nil

      let lastUpdatedText: String? =
        isPreviewPlaceholder
        ? nil
        : formattedLastUpdated(snapshot.updatedAt, relativeTo: referenceDate)

      return PurePTWidgetPresentation(
        badgeState: badgeState,
        isPreviewPlaceholder: isPreviewPlaceholder,
        isUnavailable: false,
        isStale: false,
        isOffline: offline,
        serverName: snapshot.serverName,
        deepLinkURL: deepLinkURL,
        statusBadgeLabel: statusBadgeLabel,
        turtleBadgeLabel: turtleBadgeLabel,
        unavailableTitleText: L10n.string("Status unavailable"),
        unavailableDetailText: L10n.string("Open PurePT to start syncing"),
        unavailableSystemImage: "questionmark.circle",
        staleTitleText: L10n.string("Data stale"),
        staleDetailText: L10n.string("Open PurePT to refresh"),
        offlineTitleText: L10n.string("Offline"),
        offlineDetailText: offlineDetailText,
        lastUpdatedText: lastUpdatedText,
        uploadSpeedText: upSpeed,
        downloadSpeedText: downSpeed,
        uploadAccessibilityLabel: L10n.format("Upload speed %@", upSpeed),
        downloadAccessibilityLabel: L10n.format("Download speed %@", downSpeed),
        errorPillAccessibilityLabel: errorPillLabel,
        smallSummaryText: L10n.format("%lld seeding", Int64(snapshot.seedingTorrentCount)),
        mediumSummaryText: L10n.format(
          "%lld seed · %lld total",
          Int64(snapshot.seedingTorrentCount),
          Int64(snapshot.totalTorrentCount)
        ),
        largeSummaryText: L10n.format(
          "%lld active · %lld seeding",
          Int64(snapshot.activeTorrentCount),
          Int64(snapshot.seedingTorrentCount)
        ),
        timerHeaderText: L10n.format(
          "H&R Countdowns (%lld)",
          Int64(snapshot.protectedHitAndRunCount)
        ),
        emptyTimersText: L10n.string("No active H&R timers")
      )
    }

    private static func unavailableTitle(for state: PurePTWidgetEntryState) -> String {
      switch state {
      case .unavailable(.missing):
        return L10n.string("No status data")
      case .unavailable(.unsupportedVersion):
        return L10n.string("Update required")
      case .unavailable(.corrupt), .previewPlaceholder, .live, .stale:
        return L10n.string("Status unavailable")
      }
    }

    private static func unavailableDetail(for state: PurePTWidgetEntryState) -> String {
      switch state {
      case .unavailable(.missing):
        return L10n.string("Open PurePT to start syncing")
      case .unavailable(.unsupportedVersion):
        return L10n.string("Snapshot format is unsupported. Open PurePT to update.")
      case .unavailable(.corrupt):
        return L10n.string("Snapshot data is unreadable. Open PurePT to refresh.")
      case .previewPlaceholder, .live, .stale:
        return L10n.string("Open PurePT to start syncing")
      }
    }

    private static func unavailableIcon(for state: PurePTWidgetEntryState) -> String {
      switch state {
      case .unavailable(.corrupt), .unavailable(.unsupportedVersion):
        return "exclamationmark.circle"
      case .unavailable(.missing), .previewPlaceholder, .live, .stale:
        return "questionmark.circle"
      }
    }

    private static func formattedLastUpdated(_ updatedAt: Date, relativeTo now: Date) -> String {
      let updatedTimestamp = updatedAt.timeIntervalSince1970
      let nowTimestamp = now.timeIntervalSince1970
      guard updatedTimestamp.isFinite, updatedTimestamp > 0, nowTimestamp.isFinite else {
        return L10n.string("Updated —")
      }
      let elapsed = nowTimestamp - updatedTimestamp
      guard elapsed.isFinite, elapsed >= -WidgetStatusSnapshot.maximumFutureSkewSeconds else {
        return L10n.string("Updated —")
      }
      // WidgetKit can keep an entry on screen for minutes without recomputing its text.
      let style = Date.FormatStyle(date: .numeric, time: .shortened)
        .locale(Locale(identifier: L10n.currentLocale))
      return L10n.format("Updated %@", updatedAt.formatted(style))
    }
  }

  /// WidgetKit timeline provider reading redacted snapshots from `WidgetSnapshotStore`.
  public struct PurePTStatusTimelineProvider: TimelineProvider {
    /// Default timeline refresh interval in seconds (`5` minutes).
    public static let defaultRefreshIntervalSeconds: TimeInterval = 300
    /// Minimum permitted timeline refresh interval in seconds (`1` minute).
    public static let minimumRefreshIntervalSeconds: TimeInterval = 60
    /// Maximum permitted timeline refresh interval in seconds (`24` hours).
    public static let maximumRefreshIntervalSeconds: TimeInterval = 86_400

    private let snapshotStore: WidgetSnapshotStore
    /// Sanitized timeline refresh interval in seconds.
    public let refreshIntervalSeconds: TimeInterval
    /// Sanitized snapshot freshness window in seconds.
    public let staleAfterSeconds: TimeInterval

    /// Clamps `interval` to a finite refresh range (`60s...86400s`), falling back to `300s`.
    public static func sanitizedRefreshInterval(_ interval: TimeInterval) -> TimeInterval {
      guard interval.isFinite else {
        return defaultRefreshIntervalSeconds
      }
      return min(max(interval, minimumRefreshIntervalSeconds), maximumRefreshIntervalSeconds)
    }

    /// Creates a timeline provider backed by `snapshotStore`.
    public init(
      snapshotStore: WidgetSnapshotStore = WidgetSnapshotStore(),
      refreshIntervalSeconds: TimeInterval = 300,
      staleAfterSeconds: TimeInterval = WidgetStatusSnapshot.defaultStaleAfterSeconds
    ) {
      self.snapshotStore = snapshotStore
      self.refreshIntervalSeconds = Self.sanitizedRefreshInterval(refreshIntervalSeconds)
      self.staleAfterSeconds = WidgetStatusSnapshot.sanitizedStaleAfterInterval(staleAfterSeconds)
    }

    /// Returns sample placeholder data reserved exclusively for WidgetKit previews.
    public func makePlaceholderEntry(at date: Date = Date()) -> PurePTWidgetEntry {
      PurePTWidgetEntry(date: date, state: .previewPlaceholder)
    }

    /// Loads the persisted snapshot from `snapshotStore`, returning unavailable or stale states
    /// instead of preview sample data when missing, corrupt, unsupported, or expired.
    public func makeEntry(at date: Date = Date()) -> PurePTWidgetEntry {
      do {
        guard
          let (loaded, freshness) = try snapshotStore.loadForTimeline(
            at: date, staleAfter: staleAfterSeconds
          )
        else {
          return PurePTWidgetEntry(date: date, state: .unavailable(.missing))
        }
        switch freshness {
        case .fresh:
          return PurePTWidgetEntry(date: date, state: .live(loaded))
        case .stale:
          return PurePTWidgetEntry(date: date, state: .stale(loaded))
        }
      } catch WidgetSnapshotStoreError.unsupportedSchemaVersion {
        return PurePTWidgetEntry(date: date, state: .unavailable(.unsupportedVersion))
      } catch {
        return PurePTWidgetEntry(date: date, state: .unavailable(.corrupt))
      }
    }

    /// Loads a snapshot entry for `getSnapshot(in:completion:)`, reserving sample data for
    /// gallery previews when no snapshot file exists yet.
    public func makeSnapshotEntry(isPreview: Bool, at date: Date = Date()) -> PurePTWidgetEntry {
      let entry = makeEntry(at: date)
      if isPreview, case .unavailable(.missing) = entry.state {
        return makePlaceholderEntry(at: date)
      }
      return entry
    }

    /// Computes the next timeline reload date relative to `date`.
    public func nextRefreshDate(from date: Date = Date()) -> Date {
      date.addingTimeInterval(refreshIntervalSeconds)
    }

    /// Builds a timeline from `snapshotStore`, appending an expiration entry when a fresh
    /// snapshot is loaded so the PT Safe badge expires even if no new file arrives.
    public func makeTimeline(at date: Date = Date()) -> Timeline<PurePTWidgetEntry> {
      let entry = makeEntry(at: date)
      let defaultReloadDate = nextRefreshDate(from: date)
      if case .live(let snapshot) = entry.state,
        let expirationDate = snapshot.staleExpirationDate(
          relativeTo: date,
          staleAfter: staleAfterSeconds
        )
      {
        let staleEntry = PurePTWidgetEntry(date: expirationDate, state: .stale(snapshot))
        return Timeline(
          entries: [entry, staleEntry],
          policy: .after(min(defaultReloadDate, expirationDate))
        )
      }
      return Timeline(entries: [entry], policy: .after(defaultReloadDate))
    }

    /// Returns a safe placeholder entry for WidgetKit previews.
    public func placeholder(in context: Context) -> PurePTWidgetEntry {
      makePlaceholderEntry()
    }

    /// Loads the current snapshot synchronously (reserving sample data for missing previews).
    public func getSnapshot(
      in context: Context,
      completion: @escaping @Sendable (PurePTWidgetEntry) -> Void
    ) {
      completion(makeSnapshotEntry(isPreview: context.isPreview))
    }

    /// Produces a refresh timeline from the persisted snapshot.
    public func getTimeline(
      in context: Context,
      completion: @escaping @Sendable (Timeline<PurePTWidgetEntry>) -> Void
    ) {
      completion(makeTimeline())
    }
  }

  /// SwiftUI view rendering PurePT speeds, PT safety, error pills, and H&R countdowns.
  public struct PurePTStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family

    /// Current widget timeline entry.
    public let entry: PurePTWidgetEntry

    /// Creates a status widget view for `entry`.
    public init(entry: PurePTWidgetEntry) {
      self.entry = entry
    }

    /// Localized presentation model derived from `entry`.
    public var presentation: PurePTWidgetPresentation {
      PurePTWidgetPresentation(entry: entry)
    }

    /// Widget body adapted for small, medium, and large sizes.
    public var body: some View {
      let ui = presentation
      Group {
        switch family {
        case .systemSmall:
          smallBody(ui)
        case .systemMedium:
          mediumBody(ui)
        default:
          largeBody(ui)
        }
      }
      .widgetURL(ui.deepLinkURL)
      .containerBackground(.fill.tertiary, for: .widget)
    }

    private func headerRow(_ ui: PurePTWidgetPresentation) -> some View {
      HStack(spacing: 6) {
        Text(ui.serverName)
          .font(.caption.weight(.semibold))
          .lineLimit(1)
        Spacer(minLength: 4)
        statusBadgeRow(ui)
      }
    }

    private func statusBadgeRow(_ ui: PurePTWidgetPresentation) -> some View {
      HStack(spacing: 4) {
        switch ui.badgeState {
        case .unavailable:
          Image(systemName: ui.unavailableSystemImage)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel(ui.statusBadgeLabel)
        case .stale:
          Image(systemName: "clock.badge.exclamationmark")
            .font(.caption2)
            .foregroundStyle(.orange)
            .accessibilityLabel(ui.statusBadgeLabel)
        case .offline:
          if ui.isStale {
            Image(systemName: "clock.badge.exclamationmark")
              .font(.caption2)
              .foregroundStyle(.orange)
          }
          Image(systemName: "wifi.slash")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel(ui.statusBadgeLabel)
        case .safe:
          if let turtleLabel = ui.turtleBadgeLabel {
            Image(systemName: "tortoise.fill")
              .font(.caption2)
              .foregroundStyle(.orange)
              .accessibilityLabel(turtleLabel)
          }
          Image(systemName: "lock.shield.fill")
            .font(.caption2)
            .foregroundStyle(.green)
            .accessibilityLabel(ui.statusBadgeLabel)
        case .unsafe:
          if let turtleLabel = ui.turtleBadgeLabel {
            Image(systemName: "tortoise.fill")
              .font(.caption2)
              .foregroundStyle(.orange)
              .accessibilityLabel(turtleLabel)
          }
          Image(systemName: "exclamationmark.shield")
            .font(.caption2)
            .foregroundStyle(.red)
            .accessibilityLabel(ui.statusBadgeLabel)
        }
      }
    }

    private func unavailableBody(
      _ ui: PurePTWidgetPresentation,
      lineLimit: Int
    ) -> some View {
      VStack(alignment: .leading, spacing: 8) {
        headerRow(ui)
        Label(ui.unavailableTitleText, systemImage: ui.unavailableSystemImage)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Text(ui.unavailableDetailText)
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(lineLimit)
        Spacer(minLength: 0)
      }
    }

    private func staleBody(
      _ ui: PurePTWidgetPresentation,
      lineLimit: Int
    ) -> some View {
      VStack(alignment: .leading, spacing: 6) {
        headerRow(ui)
        Label(ui.staleTitleText, systemImage: "clock.badge.exclamationmark")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.orange)
          .lineLimit(1)
        if let lastUpdatedText = ui.lastUpdatedText {
          Text(lastUpdatedText)
            .font(.caption2)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Text(ui.staleDetailText)
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(lineLimit)
        Spacer(minLength: 0)
      }
    }

    private func disconnectedBody(
      _ ui: PurePTWidgetPresentation,
      lineLimit: Int
    ) -> some View {
      VStack(alignment: .leading, spacing: 6) {
        headerRow(ui)
        Label(ui.offlineTitleText, systemImage: "wifi.slash")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        if let lastUpdatedText = ui.lastUpdatedText {
          Text(lastUpdatedText)
            .font(.caption2)
            .minimumScaleFactor(0.7)
            .foregroundStyle(ui.isStale ? Color.orange : Color.secondary)
            .lineLimit(1)
        }
        Text(ui.offlineDetailText)
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(lineLimit)
        Spacer(minLength: 0)
      }
    }

    private func speedBlock(_ ui: PurePTWidgetPresentation) -> some View {
      VStack(alignment: .leading, spacing: 3) {
        Label(ui.uploadSpeedText, systemImage: "arrow.up.circle.fill")
          .font(.subheadline.monospacedDigit().weight(.semibold))
          .foregroundStyle(.green)
          .lineLimit(1)
          .accessibilityLabel(ui.uploadAccessibilityLabel)

        Label(ui.downloadSpeedText, systemImage: "arrow.down.circle.fill")
          .font(.subheadline.monospacedDigit().weight(.semibold))
          .foregroundStyle(.blue)
          .lineLimit(1)
          .accessibilityLabel(ui.downloadAccessibilityLabel)
      }
    }

    private func errorPill(_ ui: PurePTWidgetPresentation, count: Int) -> some View {
      HStack(spacing: 4) {
        Image(systemName: "exclamationmark.triangle.fill")
        Text("\(count)")
          .monospacedDigit()
      }
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color.red.opacity(0.18))
      .foregroundStyle(.red)
      .clipShape(Capsule())
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(ui.errorPillAccessibilityLabel ?? "")
    }

    @ViewBuilder
    private func smallBody(_ ui: PurePTWidgetPresentation) -> some View {
      if ui.isUnavailable {
        unavailableBody(ui, lineLimit: 2)
      } else if ui.isOffline {
        disconnectedBody(ui, lineLimit: 2)
      } else if ui.isStale {
        staleBody(ui, lineLimit: 2)
      } else if let snapshot = entry.snapshot {
        VStack(alignment: .leading, spacing: 6) {
          headerRow(ui)
          speedBlock(ui)
          Spacer(minLength: 0)
          if let lastUpdatedText = ui.lastUpdatedText {
            Text(lastUpdatedText)
              .font(.caption2)
              .minimumScaleFactor(0.7)
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }
          HStack {
            Text(ui.smallSummaryText)
              .font(.caption2)
              .foregroundStyle(.secondary)
            Spacer()
            if snapshot.errorTorrentCount > 0 {
              errorPill(ui, count: snapshot.errorTorrentCount)
            }
          }
        }
      } else {
        unavailableBody(ui, lineLimit: 2)
      }
    }

    @ViewBuilder
    private func mediumBody(_ ui: PurePTWidgetPresentation) -> some View {
      if ui.isUnavailable {
        unavailableBody(ui, lineLimit: 3)
      } else if ui.isOffline {
        disconnectedBody(ui, lineLimit: 3)
      } else if ui.isStale {
        staleBody(ui, lineLimit: 3)
      } else if let snapshot = entry.snapshot {
        VStack(alignment: .leading, spacing: 8) {
          headerRow(ui)
          HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
              speedBlock(ui)
              HStack(spacing: 6) {
                Text(ui.mediumSummaryText)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                if snapshot.errorTorrentCount > 0 {
                  errorPill(ui, count: snapshot.errorTorrentCount)
                }
              }
              if let lastUpdatedText = ui.lastUpdatedText {
                Text(lastUpdatedText)
                  .font(.caption2)
                  .minimumScaleFactor(0.7)
                  .foregroundStyle(.tertiary)
                  .lineLimit(1)
              }
            }
            Divider()
            timerListView(ui, snapshot: snapshot, limit: 2)
          }
        }
      } else {
        unavailableBody(ui, lineLimit: 3)
      }
    }

    @ViewBuilder
    private func largeBody(_ ui: PurePTWidgetPresentation) -> some View {
      if ui.isUnavailable {
        unavailableBody(ui, lineLimit: 4)
      } else if ui.isOffline {
        disconnectedBody(ui, lineLimit: 4)
      } else if ui.isStale {
        staleBody(ui, lineLimit: 4)
      } else if let snapshot = entry.snapshot {
        VStack(alignment: .leading, spacing: 10) {
          headerRow(ui)
          HStack {
            speedBlock(ui)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
              Text(ui.largeSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
              if let lastUpdatedText = ui.lastUpdatedText {
                Text(lastUpdatedText)
                  .font(.caption2)
                  .minimumScaleFactor(0.7)
                  .foregroundStyle(.tertiary)
                  .lineLimit(1)
              }
              if snapshot.errorTorrentCount > 0 {
                errorPill(ui, count: snapshot.errorTorrentCount)
              }
            }
          }

          if let errorSummary = snapshot.redactedErrorSummary, !errorSummary.isEmpty {
            Text(errorSummary)
              .font(.caption2)
              .foregroundStyle(.red)
              .lineLimit(2)
              .padding(6)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(Color.red.opacity(0.1))
              .clipShape(RoundedRectangle(cornerRadius: 6))
          }

          Divider()
          timerListView(ui, snapshot: snapshot, limit: 5)
          Spacer(minLength: 0)
        }
      } else {
        unavailableBody(ui, lineLimit: 4)
      }
    }

    private func timerListView(
      _ ui: PurePTWidgetPresentation,
      snapshot: WidgetStatusSnapshot,
      limit: Int
    ) -> some View {
      let timers = Array(snapshot.topHitAndRunTimers.prefix(limit))
      return VStack(alignment: .leading, spacing: 4) {
        Text(ui.timerHeaderText)
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)

        if timers.isEmpty {
          Text(ui.emptyTimersText)
            .font(.caption2)
            .foregroundStyle(.tertiary)
        } else {
          ForEach(timers) { timer in
            HStack(spacing: 4) {
              Text(timer.torrentName)
                .font(.caption2)
                .lineLimit(1)
              Spacer(minLength: 4)
              Text(timer.remainingSummary)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
        }
      }
    }
  }

  /// WidgetKit configuration declaring the PurePT desktop status & H&R countdown widget.
  public struct PurePTStatusWidget: Widget {
    /// Stable WidgetKit kind identifier.
    public static let kind = WidgetStatusSnapshot.widgetKind

    /// Creates the widget configuration.
    public init() {}

    /// WidgetKit configuration.
    public var body: some WidgetConfiguration {
      StaticConfiguration(kind: Self.kind, provider: PurePTStatusTimelineProvider()) { entry in
        PurePTStatusWidgetView(entry: entry)
      }
      .configurationDisplayName(LocalizedStringKey("PurePT Status"))
      .description(
        LocalizedStringKey(
          "Live speeds, PT Safe Mode status, error counts, and H&R countdowns."
        )
      )
      .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
  }

  /// Widget bundle exposing `PurePTStatusWidget` (wrapped by `@main` in signed `.appex` builds).
  public struct PurePTWidgetBundle: WidgetBundle {
    /// Creates the widget bundle.
    public init() {}

    /// Included widgets.
    public var body: some Widget {
      PurePTStatusWidget()
    }
  }
#endif
