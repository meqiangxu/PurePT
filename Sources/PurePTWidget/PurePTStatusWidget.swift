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

  /// WidgetKit timeline provider reading redacted snapshots from `WidgetSnapshotStore`.
  public struct PurePTStatusTimelineProvider: TimelineProvider {
    private let snapshotStore: WidgetSnapshotStore
    private let refreshIntervalSeconds: TimeInterval

    /// Creates a timeline provider backed by `snapshotStore`.
    public init(
      snapshotStore: WidgetSnapshotStore = WidgetSnapshotStore(),
      refreshIntervalSeconds: TimeInterval = 300
    ) {
      self.snapshotStore = snapshotStore
      self.refreshIntervalSeconds = max(60, refreshIntervalSeconds)
    }

    /// Returns a safe placeholder entry for WidgetKit previews.
    public func placeholder(in context: Context) -> PurePTWidgetEntry {
      PurePTWidgetEntry(date: Date(), snapshot: .placeholder, isPlaceholder: true)
    }

    /// Loads the current snapshot synchronously for gallery previews.
    public func getSnapshot(
      in context: Context,
      completion: @escaping @Sendable (PurePTWidgetEntry) -> Void
    ) {
      let loaded = snapshotStore.load()
      let entry = PurePTWidgetEntry(
        date: Date(),
        snapshot: loaded ?? .placeholder,
        isPlaceholder: loaded == nil
      )
      completion(entry)
    }

    /// Produces a 5-minute refresh timeline from the persisted snapshot.
    public func getTimeline(
      in context: Context,
      completion: @escaping @Sendable (Timeline<PurePTWidgetEntry>) -> Void
    ) {
      let now = Date()
      let loaded = snapshotStore.load()
      let entry = PurePTWidgetEntry(
        date: now,
        snapshot: loaded ?? .placeholder,
        isPlaceholder: loaded == nil
      )
      let nextRefresh = now.addingTimeInterval(refreshIntervalSeconds)
      completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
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

    private var deepLinkURL: URL? {
      if entry.snapshot.errorTorrentCount > 0 {
        return URL(string: "purept://errors")
      }
      return URL(string: "purept://open")
    }

    /// Widget body adapted for small, medium, and large sizes.
    public var body: some View {
      Group {
        switch family {
        case .systemSmall:
          smallBody
        case .systemMedium:
          mediumBody
        default:
          largeBody
        }
      }
      .padding(12)
      .widgetURL(deepLinkURL)
      .containerBackground(.fill.tertiary, for: .widget)
    }

    private var headerRow: some View {
      HStack(spacing: 6) {
        Text(entry.snapshot.serverName)
          .font(.caption.weight(.semibold))
          .lineLimit(1)
        Spacer(minLength: 4)
        statusBadgeRow
      }
    }

    private var statusBadgeRow: some View {
      HStack(spacing: 4) {
        if entry.snapshot.isTurtleModeEnabled {
          Image(systemName: "tortoise.fill")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
        Image(systemName: entry.snapshot.isPTSafe ? "lock.shield.fill" : "exclamationmark.shield")
          .font(.caption2)
          .foregroundStyle(entry.snapshot.isPTSafe ? .green : .red)
      }
    }

    private var speedBlock: some View {
      VStack(alignment: .leading, spacing: 3) {
        Label(
          Formatters.speed(entry.snapshot.uploadSpeedBytesPerSecond),
          systemImage: "arrow.up.circle.fill"
        )
        .font(.subheadline.monospacedDigit().weight(.semibold))
        .foregroundStyle(.green)
        .lineLimit(1)

        Label(
          Formatters.speed(entry.snapshot.downloadSpeedBytesPerSecond),
          systemImage: "arrow.down.circle.fill"
        )
        .font(.subheadline.monospacedDigit().weight(.semibold))
        .foregroundStyle(.blue)
        .lineLimit(1)
      }
    }

    private var errorPill: some View {
      HStack(spacing: 4) {
        Image(systemName: "exclamationmark.triangle.fill")
        Text("\(entry.snapshot.errorTorrentCount)")
          .monospacedDigit()
      }
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(
        entry.snapshot.errorTorrentCount > 0
          ? Color.red.opacity(0.18) : Color.secondary.opacity(0.1)
      )
      .foregroundStyle(entry.snapshot.errorTorrentCount > 0 ? .red : .secondary)
      .clipShape(Capsule())
    }

    private var smallBody: some View {
      VStack(alignment: .leading, spacing: 8) {
        headerRow
        speedBlock
        Spacer(minLength: 0)
        HStack {
          Text("\(entry.snapshot.seedingTorrentCount) seeding")
            .font(.caption2)
            .foregroundStyle(.secondary)
          Spacer()
          if entry.snapshot.errorTorrentCount > 0 {
            errorPill
          }
        }
      }
    }

    private var mediumBody: some View {
      VStack(alignment: .leading, spacing: 8) {
        headerRow
        HStack(alignment: .top, spacing: 12) {
          VStack(alignment: .leading, spacing: 6) {
            speedBlock
            HStack(spacing: 6) {
              Text(
                "\(entry.snapshot.seedingTorrentCount) seed · "
                  + "\(entry.snapshot.totalTorrentCount) total"
              )
              .font(.caption2)
              .foregroundStyle(.secondary)
              if entry.snapshot.errorTorrentCount > 0 {
                errorPill
              }
            }
          }
          Divider()
          timerListView(limit: 2)
        }
      }
    }

    private var largeBody: some View {
      VStack(alignment: .leading, spacing: 10) {
        headerRow
        HStack {
          speedBlock
          Spacer()
          VStack(alignment: .trailing, spacing: 4) {
            Text(
              "\(entry.snapshot.activeTorrentCount) active · "
                + "\(entry.snapshot.seedingTorrentCount) seeding"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if entry.snapshot.errorTorrentCount > 0 {
              errorPill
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
        timerListView(limit: 5)
        Spacer(minLength: 0)
      }
    }

    private func timerListView(limit: Int) -> some View {
      let timers = Array(entry.snapshot.topHitAndRunTimers.prefix(limit))
      return VStack(alignment: .leading, spacing: 4) {
        Text("H&R Countdowns (\(entry.snapshot.protectedHitAndRunCount))")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)

        if timers.isEmpty {
          Text("No active H&R timers")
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
    public static let kind = "com.purept.app.status-widget"

    /// Creates the widget configuration.
    public init() {}

    /// WidgetKit configuration.
    public var body: some WidgetConfiguration {
      StaticConfiguration(kind: Self.kind, provider: PurePTStatusTimelineProvider()) { entry in
        PurePTStatusWidgetView(entry: entry)
      }
      .configurationDisplayName("PurePT Status")
      .description("Live speeds, PT Safe Mode status, error counts, and H&R countdowns.")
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
