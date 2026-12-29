import PurePTCore
import SwiftUI

/// Isolated freshness and aggregate throughput readout to keep 1.5s poll ticks lightweight.
private struct TransferFreshnessHeaderView: View {
  let browser: RemoteTransferBrowser

  var body: some View {
    TimelineView(.periodic(from: .now, by: browser.retryDeadline == nil ? 5 : 1)) { context in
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
      Text(L10n.string("Connecting..."))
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
      Label(L10n.string("Stale"), systemImage: "exclamationmark.triangle.fill")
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

        if let seconds = browser.retrySecondsRemaining(at: now) {
          Text(L10n.format("Retrying in %lld s", seconds))
            .font(.caption2.monospacedDigit())
        }

        if let lastUpdated {
          let relative = Formatters.compactRelativeDate(
            lastUpdated.timeIntervalSince1970,
            now: now
          )
          Text(L10n.format("Last updated %@", relative))
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      Spacer(minLength: 8)

      Button(L10n.string("Retry")) {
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
    case .refreshFailed(let message, _, _):
      return message
    case .pausedInBackground:
      return L10n.string("Updates paused while inactive. Refreshing...")
    case .agedOut:
      return L10n.string("Transfer status may be outdated.")
    }
  }
}

/// Searchable, filterable remote transfer browser for iPhone and iPad.
struct TransferBrowserView: View {
  let browser: RemoteTransferBrowser
  let ptSafeAssessment: PTSafeModeAssessment
  let onAddServer: () -> Void
  let onAddTransfer: () -> Void
  let onOpenServerSettings: () -> Void
  let onOpenSafety: () -> Void
  let onEnforcePTSafeMode: () -> Void
  let canInspectTask: Bool
  let onInspectTask: (TorrentID) -> Void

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
        if !ptSafeAssessment.isVerified {
          ptSafeBanner
        }
        filterBar
        Divider()
      }

      contentView
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .navigationTitle(L10n.string("Transfers"))
    .searchable(
      text: searchBinding,
      prompt: L10n.string("Search name, tracker, label, or error")
    )
    .toolbar {
      if browser.serverProfile != nil {
        ToolbarItem(placement: .primaryAction) {
          Button(action: onAddTransfer) {
            Label(L10n.string("Add Transfer"), systemImage: "plus")
          }
        }
        ToolbarItem(placement: .topBarLeading) {
          Button {
            Task {
              await browser.refreshNow(forceFullSync: true)
            }
          } label: {
            Label(L10n.string("Refresh"), systemImage: "arrow.clockwise")
          }
          .disabled(browser.isRefreshing)
        }
      }
    }
  }

  private var ptSafeBanner: some View {
    let isUnsafe = ptSafeAssessment.isUnsafe
    let tint: Color = isUnsafe ? .orange : .secondary
    return HStack(spacing: 8) {
      Image(systemName: ptSafeAssessment.symbolName)
        .foregroundStyle(tint)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        Text(ptSafeAssessment.badgeTitle)
          .font(.caption.weight(.semibold))
          .foregroundStyle(isUnsafe ? .orange : .primary)
        Text(ptSafeAssessment.explanation)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }

      Spacer(minLength: 4)

      if ptSafeAssessment.canEnforce {
        Button(L10n.string("Enforce"), action: onEnforcePTSafeMode)
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .controlSize(.mini)
      } else {
        Button(L10n.string("Review"), action: onOpenSafety)
          .buttonStyle(.bordered)
          .controlSize(.mini)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    .padding(.horizontal)
    .padding(.bottom, 8)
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
        Label(L10n.string("No Server Configured"), systemImage: "server.rack")
      } description: {
        Text(
          L10n.string(
            "Add a Transmission or qBittorrent server to browse and filter remote transfers."))
      } actions: {
        Button(L10n.string("Add Server"), action: onAddServer)
          .buttonStyle(.borderedProminent)
      }

    case .configurationUnavailable(let message):
      ContentUnavailableView {
        Label(
          L10n.string("Server Attention Required"), systemImage: "exclamationmark.triangle.fill")
      } description: {
        Text(message)
      } actions: {
        Button(L10n.string("Review Server"), action: onOpenServerSettings)
          .buttonStyle(.borderedProminent)
      }

    case .loading:
      VStack(spacing: 12) {
        ProgressView()
        Text(L10n.string("Loading transfers..."))
          .font(.footnote)
          .foregroundStyle(.secondary)
      }

    case .empty:
      ContentUnavailableView {
        Label(L10n.string("No Transfers"), systemImage: "tray")
      } description: {
        Text(L10n.string("This server currently has no transfers."))
      } actions: {
        Button(L10n.string("Add Transfer"), action: onAddTransfer)
          .buttonStyle(.borderedProminent)
        Button(L10n.string("Refresh")) {
          Task {
            await browser.refreshNow(forceFullSync: true)
          }
        }
        .buttonStyle(.bordered)
      }

    case .noResults(let totalCount):
      ContentUnavailableView {
        Label(
          L10n.string("No Matching Transfers"), systemImage: "line.3.horizontal.decrease.circle")
      } description: {
        Text(
          L10n.format(
            "No transfers match the active filter or search (%lld total on server).", totalCount))
      } actions: {
        Button(L10n.string("Clear Filters")) {
          browser.clearFiltersAndSearch()
        }
        .buttonStyle(.borderedProminent)
      }

    case .failed(let message):
      ContentUnavailableView {
        Label(L10n.string("Unable to Load Transfers"), systemImage: "wifi.exclamationmark")
      } description: {
        Text(message)
      } actions: {
        Button(L10n.string("Retry")) {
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
          guard canInspectTask else { return }
          onInspectTask(row.id)
        }
        .disabled(!canInspectTask)
      }
      .listStyle(.plain)
      .refreshable {
        await browser.refreshNow(forceFullSync: true)
      }
    }
  }
}
