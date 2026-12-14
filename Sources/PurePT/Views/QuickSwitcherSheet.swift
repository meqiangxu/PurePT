import PurePTCore
import SwiftUI

/// Spotlight-style `⌘K` Quick Switcher for jumping to any server or torrent across the fleet.
struct QuickSwitcherSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @FocusState private var isSearchFocused: Bool

  @State private var query = ""
  @State private var serverFilterID: UUID?
  @State private var errorsOnly = false
  @State private var highlightedIndex = 0

  private enum QuickSwitcherEntry: Identifiable, Equatable {
    case fleetOverview
    case server(FleetServerSnapshot)
    case torrent(FleetSearchMatch)

    var id: String {
      switch self {
      case .fleetOverview:
        return "fleet-overview"
      case .server(let snapshot):
        return "server-\(snapshot.id.uuidString)"
      case .torrent(let match):
        return "torrent-\(match.id)"
      }
    }
  }

  private var trimmedQuery: String {
    query.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var matchingServers: [FleetServerSnapshot] {
    guard !errorsOnly, serverFilterID == nil else { return [] }
    let snapshots = appState.fleetSnapshots
    guard !trimmedQuery.isEmpty else {
      return snapshots
    }
    let lowered = trimmedQuery.lowercased()
    return snapshots.filter {
      $0.profileName.lowercased().contains(lowered)
        || $0.displayAddress.lowercased().contains(lowered)
    }
  }

  private var matchingTorrents: [FleetSearchMatch] {
    appState.searchFleet(
      query: query,
      serverFilterID: serverFilterID,
      errorsOnly: errorsOnly,
      limit: 50
    )
  }

  private var entries: [QuickSwitcherEntry] {
    var result: [QuickSwitcherEntry] = []
    if appState.profiles.count > 1 && !errorsOnly && serverFilterID == nil
      && trimmedQuery.isEmpty
    {
      result.append(.fleetOverview)
    }
    result.append(contentsOf: matchingServers.map(QuickSwitcherEntry.server))
    result.append(contentsOf: matchingTorrents.map(QuickSwitcherEntry.torrent))
    return result
  }

  var body: some View {
    VStack(spacing: 0) {
      searchBar
      Divider()
      filterBar
      Divider()
      resultsList
      Divider()
      footerBar
    }
    .frame(minWidth: 580, idealWidth: 640, minHeight: 420, idealHeight: 500)
    .onAppear {
      isSearchFocused = true
      highlightedIndex = 0
    }
    .onChange(of: entries.count) { _, newCount in
      if newCount == 0 {
        highlightedIndex = 0
      } else if highlightedIndex >= newCount {
        highlightedIndex = newCount - 1
      }
    }
    .onKeyPress(.upArrow) {
      moveHighlight(delta: -1)
      return .handled
    }
    .onKeyPress(.downArrow) {
      moveHighlight(delta: 1)
      return .handled
    }
    .onKeyPress(.return) {
      activateHighlightedEntry()
      return .handled
    }
    .onKeyPress(.escape) {
      dismiss()
      return .handled
    }
  }

  private var searchBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(.secondary)

      TextField("Jump to server or search torrents across fleet...", text: $query)
        .textFieldStyle(.plain)
        .font(.system(size: 15))
        .focused($isSearchFocused)

      if !query.isEmpty {
        Button {
          query = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
  }

  private var filterBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        filterPill(
          title: L10n.string("All"),
          isSelected: serverFilterID == nil && !errorsOnly
        ) {
          serverFilterID = nil
          errorsOnly = false
        }

        filterPill(
          title: L10n.string("Errors Only"),
          isSelected: errorsOnly
        ) {
          errorsOnly.toggle()
        }

        if appState.profiles.count > 1 {
          ForEach(appState.profiles) { profile in
            filterPill(
              title: profile.name,
              isSelected: serverFilterID == profile.id
            ) {
              serverFilterID = serverFilterID == profile.id ? nil : profile.id
            }
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
    }
  }

  private func filterPill(
    title: String,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(title)
        .font(.caption.weight(isSelected ? .semibold : .regular))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
          Capsule()
            .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
        )
        .foregroundStyle(isSelected ? Color.accentColor : .primary)
    }
    .buttonStyle(.plain)
  }

  private var resultsList: some View {
    Group {
      if entries.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "magnifyingglass")
            .font(.title2)
            .foregroundStyle(.tertiary)
          Text("No matching servers or torrents")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 4) {
              ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                entryRow(entry, isHighlighted: index == highlightedIndex)
                  .id(entry.id)
                  .onTapGesture {
                    highlightedIndex = index
                    activate(entry)
                  }
              }
            }
            .padding(8)
          }
          .onChange(of: highlightedIndex) { _, newIndex in
            guard entries.indices.contains(newIndex) else { return }
            proxy.scrollTo(entries[newIndex].id, anchor: .center)
          }
        }
      }
    }
  }

  @ViewBuilder
  private func entryRow(_ entry: QuickSwitcherEntry, isHighlighted: Bool) -> some View {
    HStack(spacing: 10) {
      switch entry {
      case .fleetOverview:
        Image(systemName: "square.grid.2x2.fill")
          .foregroundStyle(Color.accentColor)
        VStack(alignment: .leading, spacing: 1) {
          Text("All Servers")
            .font(.body.weight(.medium))
          Text(
            L10n.format(
              "%lld of %lld servers connected",
              appState.fleetAggregate.connectedServerCount,
              appState.fleetAggregate.totalServerCount
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Text("Fleet")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)

      case .server(let snapshot):
        Circle()
          .fill(healthColor(snapshot.health))
          .frame(width: 8, height: 8)
        VStack(alignment: .leading, spacing: 1) {
          Text(snapshot.profileName)
            .font(.body.weight(.medium))
          Text(snapshot.displayAddress)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        Spacer()
        if snapshot.isConnected {
          let down = Formatters.speed(snapshot.downloadSpeed)
          let up = Formatters.speed(snapshot.uploadSpeed)
          Text("↓ \(down)  ↑ \(up)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        } else if !snapshot.isMonitoringEnabled && !snapshot.isSelected {
          Text("Unmonitored")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }

      case .torrent(let match):
        Image(systemName: match.torrent.status.symbolName)
          .foregroundStyle(match.torrent.hasError ? .red : .secondary)
        VStack(alignment: .leading, spacing: 1) {
          Text(match.torrent.name)
            .font(.body.weight(.medium))
            .lineLimit(1)
          HStack(spacing: 6) {
            Text(match.profileName)
              .font(.caption2.weight(.semibold))
            if let host = match.torrent.primaryTrackerHost {
              Text(host)
                .font(.caption2)
            }
            if let error = match.torrent.redactedErrorMessage, !error.isEmpty {
              Text(error)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(1)
            }
          }
          .foregroundStyle(.secondary)
        }
        Spacer()
        Text(Formatters.bytes(match.torrent.totalSize))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(
          isHighlighted
            ? Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16)
            : Color.clear
        )
    )
    .contentShape(Rectangle())
  }

  private var footerBar: some View {
    HStack {
      Text("↑↓ Navigate   ↩ Open   Esc Close")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      Button("Close") {
        dismiss()
      }
      .controlSize(.small)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  private func moveHighlight(delta: Int) {
    guard !entries.isEmpty else { return }
    highlightedIndex = (highlightedIndex + delta + entries.count) % entries.count
  }

  private func activateHighlightedEntry() {
    guard entries.indices.contains(highlightedIndex) else { return }
    activate(entries[highlightedIndex])
  }

  private func activate(_ entry: QuickSwitcherEntry) {
    switch entry {
    case .fleetOverview:
      dismiss()
      appState.openFleetOverview()
    case .server(let snapshot):
      dismiss()
      appState.selectProfile(snapshot.id)
    case .torrent(let match):
      dismiss()
      appState.jumpToFleetTorrent(profileID: match.profileID, torrentID: match.torrent.id)
    }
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
