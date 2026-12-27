import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct SeedingStatisticsView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.openWindow) private var openWindow

  @State private var sortOption: TrackerAnalyticsSortOption = .seedingFootprint
  @State private var sortAscending: Bool = false
  @State private var trackerSearchQuery: String = ""
  @State private var isAlertsPopoverPresented: Bool = false

  @State private var cachedReclaimReport: ReclaimReport?
  @State private var cachedReclaimReportKey: AppState.ReclaimReportRequestKey?

  private struct ReclaimRefreshKey: Equatable {
    let reportKey: AppState.ReclaimReportRequestKey
    let isCompletelyEmptyOffline: Bool
  }

  private func reclaimRefreshKey(isCompletelyEmptyOffline: Bool) -> ReclaimRefreshKey {
    ReclaimRefreshKey(
      reportKey: appState.currentReclaimReportRequestKey(),
      isCompletelyEmptyOffline: isCompletelyEmptyOffline
    )
  }

  var body: some View {
    let snapshot = appState.seedingAnalytics
    let hasPersistedHistory =
      !appState.transferHistory.hourlySnapshots.isEmpty
      || !appState.transferHistory.dailySnapshots.isEmpty
    let isCompletelyEmptyOffline =
      !appState.connectionState.isConnected
      && appState.sessionStats == nil
      && !appState.hasAnyTorrents
    let refreshKey = reclaimRefreshKey(isCompletelyEmptyOffline: isCompletelyEmptyOffline)

    VStack(spacing: 0) {
      headerBar(snapshot: snapshot)

      Divider()

      if isCompletelyEmptyOffline && !hasPersistedHistory {
        disconnectedView
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if isCompletelyEmptyOffline {
              offlineHistoryBanner
            } else {
              sessionCardsSection(snapshot: snapshot)
              overviewStripSection(snapshot: snapshot)
              quotaAlertsBannerSection
            }

            TransferHistoryChartSection(
              history: appState.transferHistory,
              liveTrackerHosts: TransferHistoryChartSection.liveTrackerHosts(from: snapshot),
              alertPolicy: appState.trackerQuotaAlertPolicy
            )
            .equatable()

            if !isCompletelyEmptyOffline,
              let reclaimReport = cachedReclaimReport,
              cachedReclaimReportKey?.profileID == refreshKey.reportKey.profileID,
              cachedReclaimReportKey?.connectionEpoch == refreshKey.reportKey.connectionEpoch
            {
              diskReclaimerBannerSection(report: reclaimReport)
              trackerBreakdownSection(snapshot: snapshot)
            } else if !isCompletelyEmptyOffline {
              trackerBreakdownSection(snapshot: snapshot)
            }
          }
          .padding(18)
        }
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: refreshKey) {
      await refreshReclaimReport(for: refreshKey)
    }
    .frame(minWidth: 740, minHeight: 520)
    .onChange(of: sortOption) { _, newOption in
      sortAscending = newOption.defaultAscending
    }
  }

  private func refreshReclaimReport(for key: ReclaimRefreshKey) async {
    if key.isCompletelyEmptyOffline {
      cachedReclaimReport = nil
      cachedReclaimReportKey = nil
      return
    }
    if cachedReclaimReportKey?.profileID != key.reportKey.profileID
      || cachedReclaimReportKey?.connectionEpoch != key.reportKey.connectionEpoch
    {
      cachedReclaimReport = nil
      cachedReclaimReportKey = nil
    }
    if let fresh = appState.cachedReclaimReportIfFresh(for: key.reportKey),
      appState.currentReclaimReportRequestKey() == key.reportKey
    {
      cachedReclaimReport = fresh
      cachedReclaimReportKey = key.reportKey
      return
    }
    guard let report = await appState.loadReclaimReport() else { return }
    guard !Task.isCancelled,
      appState.currentReclaimReportRequestKey() == key.reportKey
    else {
      return
    }
    cachedReclaimReport = report
    cachedReclaimReportKey = key.reportKey
  }

  private func headerBar(snapshot: SeedingAnalyticsSnapshot) -> some View {
    HStack(spacing: 12) {
      HStack(spacing: 10) {
        Image(systemName: "chart.bar.xaxis")
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(.tint)
          .frame(width: 30, height: 30)
          .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))

        VStack(alignment: .leading, spacing: 2) {
          Text("Seeding Statistics")
            .font(.system(size: 15, weight: .semibold))

          HStack(spacing: 6) {
            Circle()
              .fill(connectionStatusColor)
              .frame(width: 7, height: 7)
              .accessibilityLabel(L10n.string("Connection Status"))
              .accessibilityValue(
                AccessibilityFormatter.connectionStatusValue(
                  isActiveProfile: true,
                  isConnected: appState.connectionState.isConnected,
                  isConnecting: appState.connectionState == .connecting
                )
              )
            Text(
              "\(appState.selectedProfile.name) · \(appState.selectedProfile.displayAddress)"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
          }
        }
      }

      Spacer()

      HStack(spacing: 10) {
        HStack(spacing: 4) {
          Image(systemName: "arrow.up")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(.green)
          Text(Formatters.compactSpeed(snapshot.liveUploadSpeed))
            .foregroundStyle(snapshot.liveUploadSpeed > 0 ? Color.primary : Color.secondary)
        }
        Text("·")
          .foregroundStyle(.tertiary)
        HStack(spacing: 4) {
          Image(systemName: "arrow.down")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(.blue)
          Text(Formatters.compactSpeed(snapshot.liveDownloadSpeed))
            .foregroundStyle(snapshot.liveDownloadSpeed > 0 ? Color.primary : Color.secondary)
        }
      }
      .font(.system(size: 11.5, weight: .medium).monospacedDigit())
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(Capsule().fill(Color.primary.opacity(0.06)))

      Button {
        isAlertsPopoverPresented.toggle()
      } label: {
        HStack(spacing: 5) {
          Label("Alerts", systemImage: "bell.badge")
          if appState.trackerQuotaAlertPolicy.isEnabled && !appState.activeQuotaAlerts.isEmpty {
            Text("\(appState.activeQuotaAlerts.count)")
              .font(.system(size: 10, weight: .bold).monospacedDigit())
              .foregroundStyle(.white)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.orange))
          }
        }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .help("Tracker Ratio & Quota Alerts")
      .popover(isPresented: $isAlertsPopoverPresented, arrowEdge: .bottom) {
        quotaAlertSettingsPopover
      }

      Menu {
        Section("Tracker Statistics") {
          Button("Export CSV...") {
            presentExportPanel(scope: .trackerStatistics, format: .csv)
          }
          Button("Export JSON...") {
            presentExportPanel(scope: .trackerStatistics, format: .json)
          }
        }
        Section("Torrent Inventory") {
          Button("Export CSV...") {
            presentExportPanel(scope: .torrentInventory, format: .csv)
          }
          Button("Export JSON...") {
            presentExportPanel(scope: .torrentInventory, format: .json)
          }
        }
      } label: {
        Label("Export", systemImage: "square.and.arrow.up")
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .controlSize(.small)
      .help("Export Seeding Report")

      Button {
        appState.openDiskReclaimerSheet()
      } label: {
        Label("Disk Reclaimer", systemImage: "externaldrive.badge.minus")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(
        appState.isAnyModalSheetPresented
          || (!appState.connectionState.isConnected && !appState.hasAnyTorrents)
      )
      .help("Disk Reclaimer")

      Button {
        appState.refreshNow()
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .help("Refresh Statistics (⌘R)")
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
  }

  private var connectionStatusColor: Color {
    switch appState.connectionState {
    case .connected: return .green
    case .connecting: return .orange
    case .disconnected: return .red
    }
  }

  private var disconnectedView: some View {
    VStack(spacing: 12) {
      Image(systemName: "bolt.horizontal.circle")
        .font(.system(size: 38, weight: .light))
        .foregroundStyle(.secondary)
      Text("Daemon Disconnected")
        .font(.title3.weight(.semibold))
      Text(
        appState.connectionState.errorMessage
          ?? L10n.string(
            "Connect to your torrent daemon to view lifetime and per-tracker analytics."
          )
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .frame(maxWidth: 380)

      Button {
        appState.refreshNow()
      } label: {
        Label("Retry Connection", systemImage: "arrow.clockwise")
      }
      .buttonStyle(.borderedProminent)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(24)
  }

  private var offlineHistoryBanner: some View {
    HStack(spacing: 12) {
      Image(systemName: "bolt.horizontal.circle")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(.orange)
      VStack(alignment: .leading, spacing: 2) {
        Text("Daemon Disconnected")
          .font(.system(size: 13, weight: .semibold))
        Text("Showing locally saved transfer history while offline.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      Button {
        appState.refreshNow()
      } label: {
        Label("Retry Connection", systemImage: "arrow.clockwise")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(12)
    .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
    )
  }

  @ViewBuilder
  private var quotaAlertsBannerSection: some View {
    let alerts = appState.activeQuotaAlerts
    if appState.trackerQuotaAlertPolicy.isEnabled && !alerts.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text(
            alerts.count == 1
              ? L10n.string("1 Quota & Ratio Alert")
              : L10n.format("%lld Quota & Ratio Alerts", alerts.count)
          )
          .font(.system(size: 13.5, weight: .semibold))
          Spacer()
          Button("Configure...") {
            isAlertsPopoverPresented = true
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }

        VStack(spacing: 6) {
          ForEach(alerts.prefix(5)) { alert in
            HStack(spacing: 10) {
              Circle()
                .fill(alert.severity == .critical ? Color.red : Color.orange)
                .frame(width: 7, height: 7)
              VStack(alignment: .leading, spacing: 1) {
                Text(alert.title)
                  .font(.system(size: 12, weight: .semibold))
                  .lineLimit(1)
                Text("\(alert.subtitle) · \(alert.detail)")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              Spacer()
              switch alert.kind {
              case .lowTrackerRatio(let host, _, _, _, _):
                Button("View Tracker") {
                  focusTrackerInMainWindow(host)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
              case .torrentDownloadWithoutUpload(let torrentID, _, _, _, _, _):
                Button("View Torrent") {
                  focusTorrentInMainWindow(torrentID)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
              }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.035)))
          }
        }
      }
      .padding(12)
      .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
      )
    }
  }

  private var quotaAlertSettingsPopover: some View {
    @Bindable var state = appState
    let bytesPerGiB: Int64 = 1_073_741_824

    return VStack(alignment: .leading, spacing: 12) {
      Toggle(
        "Enable Tracker Ratio & Quota Alerts",
        isOn: $state.trackerQuotaAlertPolicy.isEnabled
      )
      .font(.system(size: 13, weight: .semibold))

      Divider()

      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
        GridRow {
          Text("Minimum Tracker Ratio")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(
            "1.0",
            value: Binding(
              get: { state.trackerQuotaAlertPolicy.minTrackerWeightedRatio ?? 1.0 },
              set: { newValue in
                let resolved =
                  newValue.isFinite
                  ? max(0.01, newValue)
                  : TrackerQuotaAlertPolicy.defaultMinTrackerWeightedRatio
                state.trackerQuotaAlertPolicy.minTrackerWeightedRatio = resolved
              }
            ),
            format: .number.precision(.fractionLength(2))
          )
          .textFieldStyle(.roundedBorder)
          .frame(width: 80)
          .disabled(!state.trackerQuotaAlertPolicy.isEnabled)
        }

        GridRow {
          Text("Min Downloaded (GiB)")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(
            "1",
            value: Binding(
              get: {
                Double(state.trackerQuotaAlertPolicy.minTrackerDownloadedBytesForRatioAlert)
                  / Double(bytesPerGiB)
              },
              set: { newValue in
                state.trackerQuotaAlertPolicy.minTrackerDownloadedBytesForRatioAlert =
                  TrackerQuotaAlertPolicy.bytes(fromGiB: newValue)
              }
            ),
            format: .number.precision(.fractionLength(1))
          )
          .textFieldStyle(.roundedBorder)
          .frame(width: 80)
          .disabled(!state.trackerQuotaAlertPolicy.isEnabled)
        }

        GridRow {
          Text("Zero-Upload Limit (GiB)")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(
            "10",
            value: Binding(
              get: {
                Double(
                  state.trackerQuotaAlertPolicy.maxTorrentDownloadWithoutUploadBytes
                    ?? TrackerQuotaAlertPolicy.defaultMaxTorrentDownloadWithoutUploadBytes
                ) / Double(bytesPerGiB)
              },
              set: { newValue in
                state.trackerQuotaAlertPolicy.maxTorrentDownloadWithoutUploadBytes =
                  TrackerQuotaAlertPolicy.bytes(fromGiB: newValue, minimumGiB: 0.1)
              }
            ),
            format: .number.precision(.fractionLength(1))
          )
          .textFieldStyle(.roundedBorder)
          .frame(width: 80)
          .disabled(!state.trackerQuotaAlertPolicy.isEnabled)
        }
      }
    }
    .padding(14)
    .frame(width: 300)
  }

  private func sessionCardsSection(snapshot: SeedingAnalyticsSnapshot) -> some View {
    HStack(alignment: .top, spacing: 12) {
      usageSummaryCard(
        title: "Lifetime Totals",
        subtitle: "Cumulative across all daemon sessions",
        symbol: "infinity.circle.fill",
        tint: .blue,
        metrics: snapshot.cumulative,
        badgeText: snapshot.cumulative.map { metrics in
          let sessionsText =
            metrics.sessionCount == 1
            ? L10n.format("%lld session", metrics.sessionCount)
            : L10n.format("%lld sessions", metrics.sessionCount)
          let filesText =
            metrics.filesAdded == 1
            ? L10n.format("%lld file", metrics.filesAdded)
            : L10n.format("%lld files", metrics.filesAdded)
          return "\(sessionsText) · \(filesText)"
        }
      )

      usageSummaryCard(
        title: "Current Session",
        subtitle: "Since last daemon launch",
        symbol: "clock.arrow.circlepath",
        tint: .green,
        metrics: snapshot.currentSession,
        badgeText: snapshot.currentSession.map { metrics in
          metrics.filesAdded == 1
            ? L10n.format("%lld file added", metrics.filesAdded)
            : L10n.format("%lld files added", metrics.filesAdded)
        }
      )
    }
  }

  private func usageSummaryCard(
    title: String,
    subtitle: String,
    symbol: String,
    tint: Color,
    metrics: UsageSummaryMetrics?,
    badgeText: String?
  ) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 8) {
        Image(systemName: symbol)
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(tint)

        VStack(alignment: .leading, spacing: 1) {
          Text(L10n.string(title))
            .font(.system(size: 13.5, weight: .semibold))
          Text(L10n.string(subtitle))
            .font(.caption2)
            .foregroundStyle(.secondary)
        }

        Spacer()

        if let badgeText {
          Text(badgeText)
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
      }

      if let metrics {
        LazyVGrid(
          columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
          alignment: .leading,
          spacing: 10
        ) {
          cardMetricCell(
            label: "Uploaded",
            value: Formatters.bytes(metrics.uploadedBytes),
            tint: .primary
          )
          cardMetricCell(
            label: "Downloaded",
            value: Formatters.bytes(metrics.downloadedBytes),
            tint: .primary
          )
          cardMetricCell(
            label: "Ratio",
            value: Formatters.ratio(metrics.ratio),
            tint: ratioColor(metrics.ratio)
          )
          cardMetricCell(
            label: "Active Uptime",
            value: Formatters.uptime(metrics.secondsActive),
            tint: .primary
          )
          cardMetricCell(
            label: "Net Buffer",
            value: Formatters.signedBytesDelta(metrics.netBufferBytes),
            tint: bufferColor(metrics.netBufferBytes)
          )
          cardMetricCell(
            label: "Files Added",
            value: "\(metrics.filesAdded)",
            tint: .secondary
          )
        }
      } else {
        HStack(spacing: 8) {
          ProgressView()
            .controlSize(.small)
          Text("Waiting for daemon stats...")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func cardMetricCell(label: String, value: String, tint: Color) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(L10n.string(label))
        .font(.caption2)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 14, weight: .semibold).monospacedDigit())
        .foregroundStyle(tint)
        .lineLimit(1)
    }
  }

  private func overviewStripSection(snapshot: SeedingAnalyticsSnapshot) -> some View {
    HStack(spacing: 10) {
      overviewTile(
        title: "Seeding Footprint",
        value: Formatters.bytes(snapshot.totalSeedingFootprintBytes),
        subtitle: L10n.format(
          "%lld / %lld seeding",
          snapshot.seedingTorrentCount,
          snapshot.totalTorrentCount
        ),
        symbol: "externaldrive.fill",
        tint: .teal
      )
      overviewTile(
        title: "Trackers",
        value: "\(snapshot.knownTrackerCount)",
        subtitle: L10n.format("%lld active transferring", snapshot.activeTorrentCount),
        symbol: "globe",
        tint: .blue
      )
      overviewTile(
        title: "Loaded Uploaded",
        value: Formatters.bytes(snapshot.totalLoadedUploadedBytes),
        subtitle: L10n.format(
          "Weighted ratio %@",
          Formatters.ratio(snapshot.loadedWeightedRatio)
        ),
        symbol: "arrow.up.circle.fill",
        tint: ratioColor(snapshot.loadedWeightedRatio)
      )
      overviewTile(
        title: "Live Upload",
        value: Formatters.compactSpeed(snapshot.liveUploadSpeed),
        subtitle: "↓ \(Formatters.compactSpeed(snapshot.liveDownloadSpeed))",
        symbol: "speedometer",
        tint: snapshot.liveUploadSpeed > 0 ? .green : .secondary
      )
    }
  }

  private func diskReclaimerBannerSection(report: ReclaimReport) -> some View {
    HStack(spacing: 12) {
      Image(systemName: "externaldrive.badge.minus")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(report.candidates.isEmpty ? Color.secondary : Color.accentColor)
        .frame(width: 34, height: 34)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(
              (report.candidates.isEmpty ? Color.secondary : Color.accentColor).opacity(0.12)
            )
        )

      VStack(alignment: .leading, spacing: 2) {
        Text("Disk Reclaimer")
          .font(.system(size: 13.5, weight: .semibold))

        let summaryText =
          report.candidates.count == 1
          ? L10n.format(
            "1 torrent · %@ reclaimable", Formatters.bytes(report.totalReclaimableBytes))
          : L10n.format(
            "%lld torrents · %@ reclaimable",
            report.candidates.count,
            Formatters.bytes(report.totalReclaimableBytes)
          )
        let excludedText = L10n.format(
          "%lld H&R excluded",
          report.exclusions.hitAndRunProtectedCount
        )
        Text("\(summaryText) · \(excludedText)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      Spacer()

      Button("Open Disk Reclaimer...") {
        appState.openDiskReclaimerSheet()
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(
        appState.isAnyModalSheetPresented
          || (!appState.connectionState.isConnected && !appState.hasAnyTorrents)
      )
    }
    .padding(12)
    .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func overviewTile(
    title: String,
    value: String,
    subtitle: String,
    symbol: String,
    tint: Color
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 5) {
        Image(systemName: symbol)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(tint)
        Text(L10n.string(title))
          .font(.caption2.weight(.medium))
          .foregroundStyle(.secondary)
      }
      Text(value)
        .font(.system(size: 15, weight: .semibold).monospacedDigit())
        .lineLimit(1)
      Text(subtitle)
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .padding(11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func trackerBreakdownSection(snapshot: SeedingAnalyticsSnapshot) -> some View {
    let trimmedQuery = trackerSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let sortedRows = snapshot.sortedTrackerBreakdown(by: sortOption, ascending: sortAscending)
    let filteredRows: [TrackerSeedingStats] =
      trimmedQuery.isEmpty
      ? sortedRows
      : sortedRows.filter { $0.displayHost.localizedCaseInsensitiveContains(trimmedQuery) }
    let lowRatioAlertsByHost: [String: TrackerQuotaAlert]
    if appState.trackerQuotaAlertPolicy.isEnabled {
      var byHost: [String: TrackerQuotaAlert] = [:]
      for alert in appState.activeQuotaAlerts {
        if case .lowTrackerRatio(let host, _, _, _, _) = alert.kind {
          byHost[host] = alert
        }
      }
      lowRatioAlertsByHost = byHost
    } else {
      lowRatioAlertsByHost = [:]
    }

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 1) {
          Text("Per-Tracker Seeding Breakdown")
            .font(.system(size: 13.5, weight: .semibold))
          Text("Weighted ratio = sum(uploaded) / sum(downloaded) across loaded torrents")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }

        Spacer()

        TextField("Filter trackers...", text: $trackerSearchQuery)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
          .frame(width: 170)

        Picker("Sort", selection: $sortOption) {
          ForEach(TrackerAnalyticsSortOption.allCases) { option in
            Text(option.localizedTitle).tag(option)
          }
        }
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 130)
        .accessibilityLabel(L10n.string("Sort"))
        .accessibilityValue(sortOption.localizedTitle)

        Button {
          sortAscending.toggle()
        } label: {
          Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
            .font(.system(size: 11, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(sortAscending ? L10n.string("Sort Ascending") : L10n.string("Sort Descending"))
        .accessibilityLabel(
          sortAscending ? L10n.string("Sort Ascending") : L10n.string("Sort Descending")
        )
      }

      VStack(spacing: 0) {
        trackerTableHeader

        Divider()

        if snapshot.trackerBreakdown.isEmpty {
          VStack(spacing: 6) {
            Text("No torrents loaded on this server.")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 28)
        } else if filteredRows.isEmpty {
          VStack(spacing: 8) {
            Text(L10n.format("No trackers match \"%@\".", trimmedQuery))
              .font(.callout)
              .foregroundStyle(.secondary)
            Button("Clear Filter") {
              trackerSearchQuery = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 24)
        } else {
          LazyVStack(spacing: 0) {
            ForEach(Array(filteredRows.enumerated()), id: \.element.id) { index, row in
              trackerRow(
                row,
                lowRatioAlert: row.trackerHost.flatMap { lowRatioAlertsByHost[$0] }
              )
              if index < filteredRows.count - 1 {
                Divider()
                  .padding(.leading, 12)
              }
            }
          }
        }
      }
      .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
      )
    }
  }

  private var trackerTableHeader: some View {
    HStack(spacing: 10) {
      Text("Tracker")
        .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
      Text("Torrents")
        .frame(width: 82, alignment: .trailing)
      Text("Seeding Size")
        .frame(width: 132, alignment: .trailing)
      Text("Uploaded")
        .frame(width: 112, alignment: .trailing)
      Text("Ratio")
        .frame(width: 68, alignment: .trailing)
      Text("Upload Rate")
        .frame(width: 86, alignment: .trailing)
    }
    .font(.caption2.weight(.semibold))
    .foregroundStyle(.secondary)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(Color.primary.opacity(0.03))
  }

  private func trackerRow(
    _ row: TrackerSeedingStats,
    lowRatioAlert: TrackerQuotaAlert?
  ) -> some View {
    HStack(spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: row.isUnknownTracker ? "questionmark.circle" : "globe")
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(row.errorCount > 0 ? Color.red : Color.secondary)

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text(row.displayHost)
              .font(.system(size: 12.5, weight: .semibold))
              .foregroundStyle(row.isUnknownTracker ? Color.secondary : Color.primary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help(row.displayHost)

            if row.errorCount > 0 {
              let tooltip =
                row.errorCount == 1
                ? L10n.format("%lld torrent with announce error", row.errorCount)
                : L10n.format("%lld torrents with announce error", row.errorCount)
              Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
                .help(tooltip)
                .accessibilityLabel(
                  AccessibilityFormatter.trackerErrorDotLabel(errorCount: row.errorCount)
                )
            }

            if let quotaAlert = lowRatioAlert {
              Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(quotaAlert.severity == .critical ? Color.red : Color.orange)
                .help("\(quotaAlert.title) — \(quotaAlert.subtitle)")
                .accessibilityLabel(quotaAlert.title)
            }
          }

          if let host = row.trackerHost {
            Button {
              focusTrackerInMainWindow(host)
            } label: {
              HStack(spacing: 3) {
                Text("Filter in Main Window")
                Image(systemName: "arrow.up.forward.square")
                  .font(.system(size: 9))
              }
              .font(.caption2)
              .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
          } else {
            Text("Unassigned tracker")
              .font(.caption2)
              .foregroundStyle(.tertiary)
          }
        }
      }
      .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

      VStack(alignment: .trailing, spacing: 2) {
        Text("\(row.activeTorrentCount) / \(row.torrentCount)")
          .font(.system(size: 12, weight: .semibold).monospacedDigit())
        Text(L10n.format("%lld seeding", row.seedingTorrentCount))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .frame(width: 82, alignment: .trailing)

      VStack(alignment: .trailing, spacing: 3) {
        Text(Formatters.bytes(row.seedingFootprintBytes))
          .font(.system(size: 12, weight: .semibold).monospacedDigit())

        let trackWidth: CGFloat = 96
        let fillWidth = min(
          trackWidth,
          max(row.seedingShare > 0 ? 4 : 0, trackWidth * row.seedingShare)
        )
        ZStack(alignment: .trailing) {
          Capsule()
            .fill(Color.primary.opacity(0.08))
          Capsule()
            .fill(Color.teal.opacity(0.75))
            .frame(width: fillWidth)
        }
        .frame(width: trackWidth, height: 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.string("Seeding Share"))
        .accessibilityValue(Formatters.percent(row.seedingShare))

        if row.totalSizeBytes > row.seedingFootprintBytes {
          Text(L10n.format("of %@", Formatters.bytes(row.totalSizeBytes)))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }
      .frame(width: 132, alignment: .trailing)

      VStack(alignment: .trailing, spacing: 2) {
        Text(Formatters.bytes(row.uploadedBytes))
          .font(.system(size: 12, weight: .semibold).monospacedDigit())
        Text("↓ \(Formatters.bytes(row.downloadedBytes))")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .frame(width: 112, alignment: .trailing)

      HStack {
        Spacer()
        ratioBadge(row.weightedRatio)
      }
      .frame(width: 68, alignment: .trailing)

      Text(Formatters.compactSpeed(row.uploadRateBytesPerSecond))
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(row.uploadRateBytesPerSecond > 0 ? Color.green : Color.secondary)
        .frame(width: 86, alignment: .trailing)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
  }

  private func ratioBadge(_ ratio: Double) -> some View {
    let tint = ratioColor(ratio)
    return Text(Formatters.ratio(ratio))
      .font(.system(size: 11, weight: .semibold).monospacedDigit())
      .padding(.horizontal, 7)
      .padding(.vertical, 2.5)
      .background(Capsule().fill(tint.opacity(0.14)))
      .foregroundStyle(tint)
  }

  private func ratioColor(_ ratio: Double) -> Color {
    if ratio == -2.0 || ratio.isInfinite || ratio >= 1.0 {
      return .green
    }
    if ratio >= 0 {
      return .orange
    }
    return .secondary
  }

  private func bufferColor(_ delta: Int64) -> Color {
    if delta > 0 { return .green }
    if delta < 0 { return .orange }
    return .secondary
  }

  private func focusTrackerInMainWindow(_ host: String) {
    appState.focusTracker(host)
    openWindow(id: "main")
    NSApp.activate(ignoringOtherApps: true)
  }

  private func focusTorrentInMainWindow(_ torrentID: TorrentID) {
    appState.focusTorrentInMainWindow(torrentID)
    openWindow(id: "main")
    NSApp.activate(ignoringOtherApps: true)
  }

  private func presentExportPanel(scope: SeedingExportScope, format: SeedingExportFormat) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [format.utType]
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = SeedingReportExporter.defaultFileName(
      scope: scope,
      format: format,
      profileName: appState.selectedProfile.name
    )
    let response = panel.runModal()
    guard response == .OK, let url = panel.url else { return }
    Task { @MainActor in
      await appState.exportSeedingReportAsync(scope: scope, format: format, to: url)
    }
  }
}
