import PurePTCore
import SwiftUI

/// Isolated freshness and aggregate throughput readout to keep 1.5s poll ticks lightweight.
private struct TransferFreshnessHeaderView: View {
  let browser: RemoteTransferBrowser

  var body: some View {
    TimelineView(.periodic(from: .now, by: 5)) { context in
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 12) {
          Label(
            browser.aggregateDownloadSpeed.map(Formatters.compactSpeed) ?? "—",
            systemImage: "arrow.down"
          )
          .font(.caption.monospacedDigit().weight(.medium))
          .foregroundStyle((browser.aggregateDownloadSpeed ?? 0) > 0 ? .blue : .secondary)

          Label(
            browser.aggregateUploadSpeed.map(Formatters.compactSpeed) ?? "—",
            systemImage: "arrow.up"
          )
          .font(.caption.monospacedDigit().weight(.medium))
          .foregroundStyle((browser.aggregateUploadSpeed ?? 0) > 0 ? .green : .secondary)

          Spacer()

          if browser.isRefreshing {
            ProgressView()
              .controlSize(.small)
          }

          freshnessBadge(now: context.date)
        }

        if case .stale(let lastUpdated, let reason) = browser.freshnessState {
          staleBanner(lastUpdated: lastUpdated, reason: reason, now: context.date)
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
      .onChange(of: context.date) { _, newDate in
        browser.evaluateFreshness(referenceDate: newDate)
      }
    }
  }

  @ViewBuilder
  private func freshnessBadge(now: Date) -> some View {
    switch browser.freshnessState {
    case .initial:
      Text("Connecting...")
        .font(.caption2)
        .foregroundStyle(.secondary)
    case .fresh(let updatedAt):
      HStack(spacing: 4) {
        Circle()
          .fill(.green)
          .frame(width: 7, height: 7)
        Text(Formatters.compactRelativeDate(updatedAt.timeIntervalSince1970, now: now))
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    case .stale:
      Label("Stale", systemImage: "exclamationmark.triangle.fill")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.orange)
    }
  }

  @ViewBuilder
  private func staleBanner(lastUpdated: Date?, reason: TransferStaleReason, now: Date) -> some View
  {
    HStack(alignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(staleDescription(for: reason))
          .font(.caption)
          .foregroundStyle(.primary)
          .lineLimit(2)

        if let lastUpdated {
          let relative = Formatters.compactRelativeDate(
            lastUpdated.timeIntervalSince1970,
            now: now
          )
          Text("Last updated \(relative)")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      Spacer(minLength: 8)

      Button("Retry") {
        Task {
          await browser.retry()
        }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(browser.isRefreshing)
    }
    .padding(10)
    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
  }

  private func staleDescription(for reason: TransferStaleReason) -> String {
    switch reason {
    case .refreshFailed(let message, _, let nextRetryDelay):
      if let delay = nextRetryDelay {
        return "\(message) (retrying in \(Int(delay.rounded()))s)"
      }
      return message
    case .pausedInBackground:
      return "Updates paused while inactive. Refreshing..."
    case .agedOut:
      return "Transfer status may be outdated."
    }
  }
}

/// Searchable, filterable remote transfer browser for iPhone and iPad.
struct TransferBrowserView: View {
  let browser: RemoteTransferBrowser
  let onAddServer: () -> Void
  let onOpenServerSettings: () -> Void

  private var searchBinding: Binding<String> {
    Binding(
      get: { browser.searchQuery },
      set: { browser.setSearchQuery($0) }
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      if browser.serverProfile != nil {
        TransferFreshnessHeaderView(browser: browser)
        filterBar
        Divider()
      }

      contentView
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .navigationTitle("Transfers")
    .searchable(
      text: searchBinding,
      prompt: "Search name, tracker, label, or error"
    )
    .toolbar {
      if browser.serverProfile != nil {
        ToolbarItem(placement: .primaryAction) {
          Button {
            Task {
              await browser.refreshNow(forceFullSync: true)
            }
          } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
          }
          .disabled(browser.isRefreshing)
        }
      }
    }
  }

  private var filterBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(TorrentFilter.mobileCases) { filter in
          let isActive = browser.activeFilter == filter
          let count = browser.filterCounts[filter] ?? 0
          Button {
            browser.setFilter(filter)
          } label: {
            HStack(spacing: 4) {
              Image(systemName: filter.symbolName)
                .font(.caption)
              Text(filter.localizedTitle)
                .font(.caption.weight(isActive ? .semibold : .regular))
              Text("\(count)")
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                  isActive ? Color.white.opacity(0.22) : Color.secondary.opacity(0.15),
                  in: Capsule()
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
              isActive ? Color.accentColor : Color.secondary.opacity(0.12),
              in: Capsule()
            )
            .foregroundStyle(isActive ? .white : .primary)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal)
      .padding(.bottom, 8)
    }
  }

  @ViewBuilder
  private var contentView: some View {
    switch browser.viewState {
    case .noServer:
      ContentUnavailableView {
        Label("No Server Configured", systemImage: "server.rack")
      } description: {
        Text("Add a Transmission or qBittorrent server to browse and filter remote transfers.")
      } actions: {
        Button("Add Server", action: onAddServer)
          .buttonStyle(.borderedProminent)
      }

    case .configurationUnavailable(let message):
      ContentUnavailableView {
        Label("Server Attention Required", systemImage: "exclamationmark.triangle.fill")
      } description: {
        Text(message)
      } actions: {
        Button("Review Server", action: onOpenServerSettings)
          .buttonStyle(.borderedProminent)
      }

    case .loading:
      VStack(spacing: 12) {
        ProgressView()
        Text("Loading transfers...")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }

    case .empty:
      ContentUnavailableView {
        Label("No Transfers", systemImage: "tray")
      } description: {
        Text("This server currently has no transfers.")
      } actions: {
        Button("Refresh") {
          Task {
            await browser.refreshNow(forceFullSync: true)
          }
        }
        .buttonStyle(.bordered)
      }

    case .noResults(let totalCount):
      ContentUnavailableView {
        Label("No Matching Transfers", systemImage: "line.3.horizontal.decrease.circle")
      } description: {
        Text("No transfers match the active filter or search (\(totalCount) total on server).")
      } actions: {
        Button("Clear Filters") {
          browser.clearFiltersAndSearch()
        }
        .buttonStyle(.borderedProminent)
      }

    case .failed(let message):
      ContentUnavailableView {
        Label("Unable to Load Transfers", systemImage: "wifi.exclamationmark")
      } description: {
        Text(message)
      } actions: {
        Button("Retry") {
          Task {
            await browser.retry()
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(browser.isRefreshing)
      }

    case .populated:
      List(browser.visibleRows) { row in
        TransferRowView(
          row: row,
          isSelected: browser.selectedTorrentID == row.id
        )
        .onTapGesture {
          let nextID: TorrentID? = browser.selectedTorrentID == row.id ? nil : row.id
          browser.selectTorrent(nextID)
        }
      }
      .listStyle(.plain)
      .refreshable {
        await browser.refreshNow(forceFullSync: true)
      }
    }
  }
}
