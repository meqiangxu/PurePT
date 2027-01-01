import PurePTCore
import SwiftUI

/// Task identity scoping Overview cross-server search to the active Overview tab.
struct FleetOverviewSearchTaskKey: Equatable, Sendable {
  let request: QuickSwitcherRequestKey
  let tab: FleetOverviewTab
  let isActive: Bool

  var isSearchEligible: Bool {
    isActive && tab == .overview
  }

  @MainActor
  static func current(
    in state: AppState,
    query: String,
    serverFilterID: UUID?,
    errorsOnly: Bool
  ) -> Self {
    Self(
      request: .current(
        in: state,
        query: query,
        serverFilterID: serverFilterID,
        errorsOnly: errorsOnly
      ),
      tab: state.fleetOverviewTab,
      isActive: state.isFleetOverviewActive
    )
  }
}

/// Unified multi-server fleet overview with aggregate telemetry, server health cards,
/// and cross-server torrent search.
struct FleetOverviewView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @State private var searchText = ""
  @State private var selectedServerID: UUID?
  @State private var errorsOnly = false
  @State private var searchCoordinator = QuickSwitcherSearchCoordinator()

  nonisolated static let searchResultLimit = 80
  nonisolated static let searchDebounceNanoseconds: UInt64 = 100_000_000

  private var searchTaskKey: FleetOverviewSearchTaskKey {
    .current(
      in: appState,
      query: searchText,
      serverFilterID: selectedServerID,
      errorsOnly: errorsOnly
    )
  }

  private var cachedSearchMatches: [FleetSearchMatch] {
    searchCoordinator.entries.compactMap { entry in
      if case .torrent(let match) = entry { return match }
      return nil
    }
  }

  nonisolated static func computeTorrentMatches(
    key: QuickSwitcherRequestKey,
    input: AppState.FleetSearchInput,
    limit: Int = searchResultLimit
  ) -> QuickSwitcherSearchResult? {
    guard !Task.isCancelled else { return nil }
    guard let built = AppState.buildFleetSnapshots(from: input) else { return nil }
    guard !Task.isCancelled else { return nil }
    let locale = Locale(identifier: input.localeIdentifier)
    let matchingTorrents = FleetSearchEngine.search(
      query: key.query,
      in: built.snapshots,
      serverFilterID: key.serverFilterID,
      errorsOnly: key.errorsOnly,
      limit: limit,
      locale: locale
    )
    guard !Task.isCancelled else { return nil }
    return QuickSwitcherSearchResult(
      entries: matchingTorrents.map(QuickSwitcherEntry.torrent),
      aggregate: input.aggregate,
      builtActiveSummaries: built.builtActiveSummaries
    )
  }

  static func performFleetSearch(
    coordinator: QuickSwitcherSearchCoordinator,
    key: QuickSwitcherRequestKey,
    appState: AppState,
    debounceNanoseconds: UInt64 = searchDebounceNanoseconds,
    isCurrent: @escaping () -> Bool,
    runner: QuickSwitcherSearchCoordinator.SearchRunner? = nil
  ) async {
    let effectiveRunner: QuickSwitcherSearchCoordinator.SearchRunner =
      runner ?? { requestKey, input in
        let worker = Task.detached(priority: .userInitiated) {
          computeTorrentMatches(key: requestKey, input: input, limit: searchResultLimit)
        }
        return await withTaskCancellationHandler {
          await worker.value
        } onCancel: {
          worker.cancel()
        }
      }
    await coordinator.performSearch(
      key: key,
      makeInput: { appState.makeFleetSearchInput(serverFilterID: key.serverFilterID) },
      debounceNanoseconds: debounceNanoseconds,
      isCurrent: isCurrent,
      onBuiltActiveSummaries: { summaries, revision, summariesGeneration, profileID in
        appState.cacheActiveFleetSummariesIfCurrent(
          summaries,
          revision: revision,
          summariesGeneration: summariesGeneration,
          profileID: profileID
        )
      },
      runner: effectiveRunner
    )
  }

  @MainActor
  static func performFleetSearchTask(
    taskKey: FleetOverviewSearchTaskKey,
    coordinator: QuickSwitcherSearchCoordinator,
    appState: AppState,
    debounceNanoseconds: UInt64 = searchDebounceNanoseconds,
    currentTaskKey: @escaping () -> FleetOverviewSearchTaskKey,
    runner: QuickSwitcherSearchCoordinator.SearchRunner? = nil
  ) async {
    let liveKey = currentTaskKey()
    guard taskKey.isSearchEligible, liveKey.isSearchEligible, liveKey == taskKey else { return }
    await performFleetSearch(
      coordinator: coordinator,
      key: taskKey.request,
      appState: appState,
      debounceNanoseconds: debounceNanoseconds,
      isCurrent: {
        let latest = currentTaskKey()
        return latest.isSearchEligible && latest == taskKey
      },
      runner: runner
    )
  }

  var body: some View {
    @Bindable var state = appState
    let aggregate = appState.fleetAggregate
    let telemetryList = appState.fleetTelemetryList

    VStack(spacing: 0) {
      if appState.fleetOverviewTab == .torrents {
        headerBar(aggregate: aggregate)
          .padding(.horizontal, 20)
          .padding(.top, 16)
          .padding(.bottom, 12)
        Divider()
        FleetBrowserTableView()
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 18) {
            headerBar(aggregate: aggregate)
            aggregateSummaryRow(aggregate: aggregate)
            serversSection(telemetryList: telemetryList)
            crossServerSearchSection
          }
          .padding(20)
        }
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: searchTaskKey) { [taskKey = searchTaskKey] in
      await Self.performFleetSearchTask(
        taskKey: taskKey,
        coordinator: searchCoordinator,
        appState: appState,
        currentTaskKey: { searchTaskKey }
      )
    }
    .onChange(of: appState.profiles) { _, newProfiles in
      if let selectedServerID, !newProfiles.contains(where: { $0.id == selectedServerID }) {
        self.selectedServerID = nil
      }
    }
  }

  private func headerBar(aggregate: FleetAggregateSummary) -> some View {
    @Bindable var state = appState
    return HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Fleet Overview")
          .font(.title2.weight(.semibold))
        Text(
          L10n.format(
            "%lld of %lld servers connected (%lld monitored)",
            aggregate.connectedServerCount,
            aggregate.totalServerCount,
            aggregate.monitoredServerCount
          )
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
      }

      Spacer()

      Picker(L10n.string("Fleet View"), selection: $state.fleetOverviewTab) {
        Text(L10n.string("Overview")).tag(FleetOverviewTab.overview)
        Text(L10n.string("All Torrents")).tag(FleetOverviewTab.torrents)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .frame(width: 190)
      .accessibilityLabel(L10n.string("Fleet view mode"))

      Button {
        appState.openQuickSwitcher()
      } label: {
        Label("Quick Switcher", systemImage: "magnifyingglass")
      }
      .help("Quick Switcher (⌘K)")

      Button {
        Task { await appState.refreshFleetNow() }
      } label: {
        if appState.isRefreshingFleet {
          ProgressView()
            .controlSize(.small)
        } else {
          Label("Refresh Fleet", systemImage: "arrow.clockwise")
        }
      }
      .disabled(appState.isRefreshingFleet)
      .accessibilityLabel(L10n.string("Refresh Fleet"))
    }
  }

  private func aggregateSummaryRow(aggregate: FleetAggregateSummary) -> some View {
    LazyVGrid(
      columns: [GridItem(.adaptive(minimum: 180, maximum: 280), spacing: 12)],
      spacing: 12
    ) {
      summaryCard(
        title: L10n.string("Fleet Throughput"),
        value: "↓ \(Formatters.speed(aggregate.totalDownloadSpeed))",
        subtitle: "↑ \(Formatters.speed(aggregate.totalUploadSpeed))",
        symbolName: "arrow.up.arrow.down.circle.fill",
        tint: .accentColor
      )

      summaryCard(
        title: L10n.string("Connected Servers"),
        value: "\(aggregate.connectedServerCount) / \(aggregate.totalServerCount)",
        subtitle: aggregate.offlineServerCount > 0
          ? L10n.format("%lld offline", aggregate.offlineServerCount)
          : L10n.string("All monitored online"),
        symbolName: "server.rack",
        tint: aggregate.offlineServerCount > 0 ? .red : .green
      )

      summaryCard(
        title: L10n.string("Fleet Torrents"),
        value: "\(aggregate.activeTorrentCount)",
        subtitle: L10n.format("%lld total across connected", aggregate.totalTorrentCount),
        symbolName: "arrow.triangle.2.circlepath.circle.fill",
        tint: .blue
      )

      summaryCard(
        title: L10n.string("Safety & Errors"),
        value: "\(aggregate.errorTorrentCount)",
        subtitle: aggregate.unsafeServerCount > 0
          ? L10n.format("%lld server(s) PT unsafe", aggregate.unsafeServerCount)
          : L10n.string("All connected PT Safe"),
        symbolName: aggregate.unsafeServerCount > 0
          ? "exclamationmark.shield.fill"
          : "checkmark.shield.fill",
        tint: (aggregate.unsafeServerCount > 0 || aggregate.errorTorrentCount > 0)
          ? .orange : .green
      )
    }
  }

  private func summaryCard(
    title: String,
    value: String,
    subtitle: String,
    symbolName: String,
    tint: Color
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: symbolName)
          .foregroundStyle(tint)
          .accessibilityHidden(true)
        Text(title)
          .font(.caption.weight(.medium))
          .foregroundStyle(.secondary)
      }
      Text(value)
        .font(.title3.weight(.semibold).monospacedDigit())
        .lineLimit(1)
      Text(subtitle)
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(ThemePalette.cardFill(for: colorScheme))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 1)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(title)
    .accessibilityValue("\(value), \(subtitle)")
  }

  private func serversSection(telemetryList: [FleetServerTelemetry]) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Servers")
        .font(.headline)

      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 270, maximum: 420), spacing: 12)],
        spacing: 12
      ) {
        ForEach(telemetryList) { telemetry in
          serverCard(telemetry)
        }
      }
    }
  }

  private func serverCard(_ telemetry: FleetServerTelemetry) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 8) {
        Circle()
          .fill(healthColor(telemetry.health))
          .frame(width: 9, height: 9)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text(telemetry.profileName)
              .font(.headline)
              .lineLimit(1)
            if telemetry.engine == .qbittorrent {
              Text(telemetry.engine.shortBadge)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.14)))
                .foregroundStyle(.secondary)
            }
            if telemetry.isSelected {
              Text("Active")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                .foregroundStyle(Color.accentColor)
            }
          }
          Text(telemetry.displayAddress)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

        Spacer()

        if telemetry.isConnected, let isPTSafe = telemetry.isPTSafe {
          if isPTSafe {
            Label("PT Safe", systemImage: "checkmark.shield.fill")
              .font(.caption2.weight(.medium))
              .foregroundStyle(.green)
          } else {
            Label("PT Warning", systemImage: "exclamationmark.shield.fill")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.orange)
          }
        }
      }

      if !telemetry.isMonitoringEnabled && !telemetry.isSelected {
        Text("Background monitoring is off for this server.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else if telemetry.isConnected {
        HStack(spacing: 12) {
          Text("↓ \(Formatters.speed(telemetry.downloadSpeed))")
            .foregroundStyle(ThroughputPalette.download(for: colorScheme))
          Text("↑ \(Formatters.speed(telemetry.uploadSpeed))")
            .foregroundStyle(ThroughputPalette.upload(for: colorScheme))
          Spacer()
          Text(
            L10n.format(
              "%lld/%lld active",
              telemetry.activeTorrentCount,
              telemetry.totalTorrentCount
            )
          )
          .foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
      } else if let errorMessage = telemetry.lastErrorMessage, !errorMessage.isEmpty {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
          .lineLimit(2)
      } else {
        Text("Connecting...")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      HStack(spacing: 8) {
        if !telemetry.isSelected && !telemetry.isMonitoringEnabled {
          Button("Enable Monitoring") {
            appState.setFleetMonitoringEnabled(true, for: telemetry.id)
          }
          .controlSize(.small)
        } else if telemetry.isConnected && telemetry.isPTSafe == false {
          Button("Lock PT Safe") {
            Task { await appState.enforceFleetPTSafeMode(for: telemetry.id) }
          }
          .controlSize(.small)
          .tint(.orange)
        }

        if telemetry.errorTorrentCount > 0 {
          Button(L10n.format("%lld Errors", telemetry.errorTorrentCount)) {
            appState.openServerErrors(for: telemetry.id)
          }
          .controlSize(.small)
          .tint(.red)
        }

        Spacer()

        Button(telemetry.isSelected ? L10n.string("Show Torrents") : L10n.string("Open Server")) {
          if telemetry.isSelected {
            appState.cancelPendingFleetBrowserRowOpen()
            appState.isFleetOverviewActive = false
          } else {
            appState.selectProfile(telemetry.id)
          }
        }
        .controlSize(.small)
      }
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(ThemePalette.cardFill(for: colorScheme))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(
          telemetry.isSelected
            ? Color.accentColor.opacity(0.45)
            : ThemePalette.cardBorder(for: colorScheme),
          lineWidth: 1
        )
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel(telemetry.profileName)
    .accessibilityValue(AccessibilityFormatter.fleetServerStatusValue(telemetry: telemetry))
  }

  private var crossServerSearchSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Text("Cross-Server Search")
          .font(.headline)

        Spacer()

        Picker("Server", selection: $selectedServerID) {
          Text("All Servers").tag(UUID?.none)
          ForEach(appState.profiles) { profile in
            Text(profile.name).tag(UUID?.some(profile.id))
          }
        }
        .labelsHidden()
        .frame(maxWidth: 180)
        .accessibilityLabel(L10n.string("Filter by server"))

        Toggle("Errors Only", isOn: $errorsOnly)
          .toggleStyle(.checkbox)

        Button {
          appState.fleetOverviewTab = .torrents
        } label: {
          Label(L10n.string("Browse in Table"), systemImage: "tablecells")
        }
        .controlSize(.small)
        .accessibilityHint(L10n.string("Opens the sortable cross-server torrent table"))
      }

      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        TextField("Search torrents by name, tracker, label, or error...", text: $searchText)
          .textFieldStyle(.plain)
          .accessibilityLabel(L10n.string("Search torrents across servers"))
        if !searchText.isEmpty {
          Button {
            searchText = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(L10n.string("Clear search"))
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(Color(nsColor: .textBackgroundColor))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 1)
      )

      if cachedSearchMatches.isEmpty {
        Text("No matching torrents in monitored servers.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .padding(.vertical, 12)
      } else {
        LazyVStack(spacing: 6) {
          ForEach(cachedSearchMatches) { match in
            searchMatchRow(match)
          }
        }
      }
    }
  }

  private func searchMatchRow(_ match: FleetSearchMatch) -> some View {
    Button {
      appState.jumpToFleetTorrent(profileID: match.profileID, torrentID: match.torrent.id)
    } label: {
      HStack(spacing: 10) {
        Image(systemName: match.torrent.status.symbolName)
          .foregroundStyle(match.torrent.hasError ? .red : .secondary)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(match.torrent.name)
              .font(.body.weight(.medium))
              .lineLimit(1)

            Text(match.profileName)
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 1.5)
              .background(Capsule().fill(Color.secondary.opacity(0.14)))
              .foregroundStyle(.secondary)

            if let host = match.torrent.primaryTrackerHost {
              Text(host)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
          }

          if let error = match.torrent.redactedErrorMessage, !error.isEmpty {
            Text(error)
              .font(.caption)
              .foregroundStyle(.red)
              .lineLimit(1)
          }
        }

        Spacer()

        HStack(spacing: 10) {
          if match.torrent.rateDownload > 0 {
            Text("↓ \(Formatters.speed(match.torrent.rateDownload))")
              .foregroundStyle(ThroughputPalette.download(for: colorScheme))
          }
          if match.torrent.rateUpload > 0 {
            Text("↑ \(Formatters.speed(match.torrent.rateUpload))")
              .foregroundStyle(ThroughputPalette.upload(for: colorScheme))
          }
          Text(Formatters.bytes(match.torrent.totalSize))
            .foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(ThemePalette.cardFill(for: colorScheme))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(match.torrent.name), \(match.profileName)")
    .accessibilityHint(L10n.string("Opens torrent in server view"))
  }

  private func healthColor(_ health: FleetHealthStatus) -> Color {
    switch health {
    case .unmonitored: return Color.secondary.opacity(0.4)
    case .connecting: return .orange
    case .healthy: return .green
    case .warning: return .orange
    case .error: return .red
    }
  }
}
