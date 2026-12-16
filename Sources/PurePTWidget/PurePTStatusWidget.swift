#if canImport(WidgetKit) && canImport(SwiftUI)
  import Foundation
  import PurePTCore
  import SwiftUI
  import WidgetKit

  /// Timeline entry carrying a privacy-safe `WidgetStatusSnapshot`.
  public struct PurePTWidgetEntry: TimelineEntry, Sendable {
    /// Scheduled timeline date for this entry.
    public let date: Date
    /// Redacted daemon status and H&R countdown snapshot.
    public let snapshot: WidgetStatusSnapshot
    /// True when rendering placeholder data without a live snapshot on disk.
    public let isPlaceholder: Bool

    /// Creates a `PurePTWidgetEntry`.
    public init(date: Date, snapshot: WidgetStatusSnapshot, isPlaceholder: Bool = false) {
      self.date = date
      self.snapshot = snapshot
      self.isPlaceholder = isPlaceholder
    }
  }

  /// Derived localized strings, accessibility labels, and deep link for a widget snapshot.
  public struct PurePTWidgetPresentation: Equatable, Sendable {
    /// True when the daemon is offline or unreachable.
    public let isOffline: Bool
    /// Deep-link target opened when clicking the widget (`purept://errors` or `purept://open`).
    public let deepLinkURL: URL?
    /// Accessibility label for the security or offline status badge.
    public let statusBadgeLabel: String
    /// Accessibility label for the Turtle Mode badge when connected and active.
    public let turtleBadgeLabel: String?
    /// Localized offline title shown when disconnected.
    public let offlineTitleText: String
    /// Localized offline detail or redacted connection error shown when disconnected.
    public let offlineDetailText: String
    /// Formatted upload speed string.
    public let uploadSpeedText: String
    /// Formatted download speed string.
    public let downloadSpeedText: String
    /// Accessibility label for the upload speed readout.
    public let uploadAccessibilityLabel: String
    /// Accessibility label for the download speed readout.
    public let downloadAccessibilityLabel: String
    /// Accessibility label for the error count pill when errors exist.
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

    /// Computes localized presentation strings and accessibility labels for `snapshot`.
    public init(snapshot: WidgetStatusSnapshot) {
      let offline = !snapshot.isConnected
      self.isOffline = offline
      if !offline && snapshot.errorTorrentCount > 0 {
        self.deepLinkURL = URL(string: "purept://errors")
      } else {
        self.deepLinkURL = URL(string: "purept://open")
      }

      if offline {
        self.statusBadgeLabel = L10n.string("Disconnected")
        self.turtleBadgeLabel = nil
      } else {
        self.turtleBadgeLabel =
          snapshot.isTurtleModeEnabled ? L10n.string("Turtle Mode Active") : nil
        if snapshot.isPTSafe {
          self.statusBadgeLabel = L10n.string("PT Safe")
        } else if !snapshot.unsafeProtocols.isEmpty {
          self.statusBadgeLabel = L10n.format(
            "Unsafe: %@",
            snapshot.unsafeProtocols.joined(separator: ", ")
          )
        } else {
          self.statusBadgeLabel = L10n.string("PT Unsafe")
        }
      }

      self.offlineTitleText = L10n.string("Offline")
      if let errorSummary = snapshot.redactedErrorSummary, !errorSummary.isEmpty {
        self.offlineDetailText = errorSummary
      } else {
        self.offlineDetailText = L10n.string("Open PurePT to reconnect")
      }

      let upSpeed = Formatters.speed(snapshot.uploadSpeedBytesPerSecond)
      let downSpeed = Formatters.speed(snapshot.downloadSpeedBytesPerSecond)
      self.uploadSpeedText = upSpeed
      self.downloadSpeedText = downSpeed
      self.uploadAccessibilityLabel = L10n.format("Upload speed %@", upSpeed)
      self.downloadAccessibilityLabel = L10n.format("Download speed %@", downSpeed)

      if !offline && snapshot.errorTorrentCount > 0 {
        self.errorPillAccessibilityLabel = L10n.format(
          "%lld torrent errors",
          Int64(snapshot.errorTorrentCount)
        )
      } else {
        self.errorPillAccessibilityLabel = nil
      }

      self.smallSummaryText = L10n.format(
        "%lld seeding",
        Int64(snapshot.seedingTorrentCount)
      )
      self.mediumSummaryText = L10n.format(
        "%lld seed · %lld total",
        Int64(snapshot.seedingTorrentCount),
        Int64(snapshot.totalTorrentCount)
      )
      self.largeSummaryText = L10n.format(
        "%lld active · %lld seeding",
        Int64(snapshot.activeTorrentCount),
        Int64(snapshot.seedingTorrentCount)
      )
      self.timerHeaderText = L10n.format(
        "H&R Countdowns (%lld)",
        Int64(snapshot.protectedHitAndRunCount)
      )
      self.emptyTimersText = L10n.string("No active H&R timers")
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
      refreshIntervalSeconds: TimeInterval = 300
    ) {
      self.snapshotStore = snapshotStore
      self.refreshIntervalSeconds = Self.sanitizedRefreshInterval(refreshIntervalSeconds)
    }

    /// Returns a safe placeholder entry at `date` without reading disk.
    public func makePlaceholderEntry(at date: Date = Date()) -> PurePTWidgetEntry {
      PurePTWidgetEntry(date: date, snapshot: .placeholder, isPlaceholder: true)
    }

    /// Loads the persisted snapshot from `snapshotStore`, falling back to `.placeholder`.
    public func makeEntry(at date: Date = Date()) -> PurePTWidgetEntry {
      let loaded = snapshotStore.load()
      return PurePTWidgetEntry(
        date: date,
        snapshot: loaded ?? .placeholder,
        isPlaceholder: loaded == nil
      )
    }

    /// Computes the next timeline reload date relative to `date`.
    public func nextRefreshDate(from date: Date = Date()) -> Date {
      date.addingTimeInterval(refreshIntervalSeconds)
    }

    /// Builds a single-entry timeline scheduled to reload after `refreshIntervalSeconds`.
    public func makeTimeline(at date: Date = Date()) -> Timeline<PurePTWidgetEntry> {
      let entry = makeEntry(at: date)
      return Timeline(entries: [entry], policy: .after(nextRefreshDate(from: date)))
    }

    /// Returns a safe placeholder entry for WidgetKit previews.
    public func placeholder(in context: Context) -> PurePTWidgetEntry {
      makePlaceholderEntry()
    }

    /// Loads the current snapshot synchronously for gallery previews.
    public func getSnapshot(
      in context: Context,
      completion: @escaping @Sendable (PurePTWidgetEntry) -> Void
    ) {
      completion(makeEntry())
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

    /// Localized presentation model derived from `entry.snapshot`.
    public var presentation: PurePTWidgetPresentation {
      PurePTWidgetPresentation(snapshot: entry.snapshot)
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
        Text(entry.snapshot.serverName)
          .font(.caption.weight(.semibold))
          .lineLimit(1)
        Spacer(minLength: 4)
        statusBadgeRow(ui)
      }
    }

    private func statusBadgeRow(_ ui: PurePTWidgetPresentation) -> some View {
      HStack(spacing: 4) {
        if ui.isOffline {
          Image(systemName: "wifi.slash")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel(ui.statusBadgeLabel)
        } else {
          if let turtleLabel = ui.turtleBadgeLabel {
            Image(systemName: "tortoise.fill")
              .font(.caption2)
              .foregroundStyle(.orange)
              .accessibilityLabel(turtleLabel)
          }
          Image(
            systemName: entry.snapshot.isPTSafe ? "lock.shield.fill" : "exclamationmark.shield"
          )
          .font(.caption2)
          .foregroundStyle(entry.snapshot.isPTSafe ? .green : .red)
          .accessibilityLabel(ui.statusBadgeLabel)
        }
      }
    }

    private func disconnectedBody(
      _ ui: PurePTWidgetPresentation,
      lineLimit: Int
    ) -> some View {
      VStack(alignment: .leading, spacing: 8) {
        headerRow(ui)
        Label(ui.offlineTitleText, systemImage: "wifi.slash")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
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

    private func errorPill(_ ui: PurePTWidgetPresentation) -> some View {
      HStack(spacing: 4) {
        Image(systemName: "exclamationmark.triangle.fill")
        Text("\(entry.snapshot.errorTorrentCount)")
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
      if ui.isOffline {
        disconnectedBody(ui, lineLimit: 2)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          headerRow(ui)
          speedBlock(ui)
          Spacer(minLength: 0)
          HStack {
            Text(ui.smallSummaryText)
              .font(.caption2)
              .foregroundStyle(.secondary)
            Spacer()
            if entry.snapshot.errorTorrentCount > 0 {
              errorPill(ui)
            }
          }
        }
      }
    }

    @ViewBuilder
    private func mediumBody(_ ui: PurePTWidgetPresentation) -> some View {
      if ui.isOffline {
        disconnectedBody(ui, lineLimit: 3)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          headerRow(ui)
          HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
              speedBlock(ui)
              HStack(spacing: 6) {
                Text(ui.mediumSummaryText)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                if entry.snapshot.errorTorrentCount > 0 {
                  errorPill(ui)
                }
              }
            }
            Divider()
            timerListView(ui, limit: 2)
          }
        }
      }
    }

    @ViewBuilder
    private func largeBody(_ ui: PurePTWidgetPresentation) -> some View {
      if ui.isOffline {
        disconnectedBody(ui, lineLimit: 4)
      } else {
        VStack(alignment: .leading, spacing: 10) {
          headerRow(ui)
          HStack {
            speedBlock(ui)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
              Text(ui.largeSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
              if entry.snapshot.errorTorrentCount > 0 {
                errorPill(ui)
              }
            }
          }

          if let errorSummary = entry.snapshot.redactedErrorSummary, !errorSummary.isEmpty {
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
          timerListView(ui, limit: 5)
          Spacer(minLength: 0)
        }
      }
    }

    private func timerListView(_ ui: PurePTWidgetPresentation, limit: Int) -> some View {
      let timers = Array(entry.snapshot.topHitAndRunTimers.prefix(limit))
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
