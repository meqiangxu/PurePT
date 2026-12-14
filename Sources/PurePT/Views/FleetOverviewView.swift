import PurePTCore
import SwiftUI

/// Unified multi-server fleet overview with aggregate telemetry, server health cards,
/// and cross-server torrent search.
struct FleetOverviewView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @State private var searchText = ""
  @State private var selectedServerID: UUID?
  @State private var errorsOnly = false

  private var aggregate: FleetAggregateSummary {
    appState.fleetAggregate
  }

  private var searchMatches: [FleetSearchMatch] {
    appState.searchFleet(
      query: searchText,
      serverFilterID: selectedServerID,
      errorsOnly: errorsOnly,
      limit: 80
    )
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        headerBar
        aggregateSummaryRow
        serversSection
        crossServerSearchSection
      }
      .padding(20)
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }

  private var headerBar: some View {
    HStack(alignment: .center, spacing: 12) {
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
    }
  }

  private var aggregateSummaryRow: some View {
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
  }

  private var serversSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Servers")
        .font(.headline)

      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 270, maximum: 420), spacing: 12)],
        spacing: 12
      ) {
        ForEach(appState.fleetSnapshots) { snapshot in
          serverCard(snapshot)
        }
      }
    }
  }

  private func serverCard(_ snapshot: FleetServerSnapshot) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 8) {
        Circle()
          .fill(healthColor(snapshot.health))
          .frame(width: 9, height: 9)

        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text(snapshot.profileName)
              .font(.headline)
              .lineLimit(1)
            if snapshot.isSelected {
              Text("Active")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                .foregroundStyle(Color.accentColor)
            }
          }
          Text(snapshot.displayAddress)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

        Spacer()

        if snapshot.isConnected, let isPTSafe = snapshot.isPTSafe {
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

      if !snapshot.isMonitoringEnabled && !snapshot.isSelected {
        Text("Background monitoring is off for this server.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else if snapshot.isConnected {
        HStack(spacing: 12) {
          Text("↓ \(Formatters.speed(snapshot.downloadSpeed))")
            .foregroundStyle(ThroughputPalette.download(for: colorScheme))
          Text("↑ \(Formatters.speed(snapshot.uploadSpeed))")
            .foregroundStyle(ThroughputPalette.upload(for: colorScheme))
          Spacer()
          Text(
            L10n.format(
              "%lld/%lld active",
              snapshot.activeTorrentCount,
              snapshot.totalTorrentCount
            )
          )
          .foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
      } else if let errorMessage = snapshot.lastErrorMessage, !errorMessage.isEmpty {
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
        if !snapshot.isSelected && !snapshot.isMonitoringEnabled {
          Button("Enable Monitoring") {
            appState.setFleetMonitoringEnabled(true, for: snapshot.id)
          }
          .controlSize(.small)
        } else if snapshot.isConnected && snapshot.isPTSafe == false {
          Button("Lock PT Safe") {
            Task { await appState.enforceFleetPTSafeMode(for: snapshot.id) }
          }
          .controlSize(.small)
          .tint(.orange)
        }

        if snapshot.errorTorrentCount > 0 {
          Button(L10n.format("%lld Errors", snapshot.errorTorrentCount)) {
            appState.openServerErrors(for: snapshot.id)
          }
          .controlSize(.small)
          .tint(.red)
        }

        Spacer()

        Button(snapshot.isSelected ? L10n.string("Show Torrents") : L10n.string("Open Server")) {
          if snapshot.isSelected {
            appState.isFleetOverviewActive = false
          } else {
            appState.selectProfile(snapshot.id)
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
          snapshot.isSelected
            ? Color.accentColor.opacity(0.45)
            : ThemePalette.cardBorder(for: colorScheme),
          lineWidth: 1
        )
    )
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

        Toggle("Errors Only", isOn: $errorsOnly)
          .toggleStyle(.checkbox)
      }

      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
        TextField("Search torrents by name, tracker, label, or error...", text: $searchText)
          .textFieldStyle(.plain)
        if !searchText.isEmpty {
          Button {
            searchText = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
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

      if searchMatches.isEmpty {
        Text("No matching torrents in monitored servers.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .padding(.vertical, 12)
      } else {
        LazyVStack(spacing: 6) {
          ForEach(searchMatches) { match in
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
