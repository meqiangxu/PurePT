import PurePTCore
import SwiftUI

/// Keep freshness evaluation and compact warnings visible even when the list header scrolls away.
private struct TransferStatusBar: View {
  @Environment(\.colorScheme) private var colorScheme

  let browser: RemoteTransferBrowser
  let ptSafeAssessment: PTSafeModeAssessment
  let activeServerName: String?
  let activeServerBadge: String?

  var body: some View {
    TimelineView(.periodic(from: .now, by: 5)) { context in
      HStack(spacing: 8) {
        if browser.isRefreshing {
          ProgressView()
            .controlSize(.small)
            .accessibilityLabel(L10n.string("Refreshing transfers"))
        }
        freshnessBadge(now: context.date)
          .layoutPriority(1)
        if let activeServerName, !activeServerName.isEmpty {
          HStack(spacing: 4) {
            Text(activeServerName)
              .lineLimit(1)
            if let activeServerBadge {
              Text(activeServerBadge)
                .font(.caption2.weight(.bold))
            }
          }
          .font(.caption2.weight(.medium))
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.secondary.opacity(0.14), in: Capsule())
        }
        Spacer(minLength: 0)
        if !ptSafeAssessment.isVerified {
          ViewThatFits(in: .horizontal) {
            Label(ptSafeAssessment.badgeTitle, systemImage: ptSafeAssessment.symbolName)
              .fixedSize()
            Image(systemName: ptSafeAssessment.symbolName)
              .accessibilityLabel(ptSafeAssessment.badgeTitle)
          }
          .font(.caption2.weight(.semibold))
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 4)
      .onChange(of: context.date, initial: true) { _, newDate in
        browser.evaluateFreshness(referenceDate: newDate)
      }
    }
  }

  @ViewBuilder
  private func freshnessBadge(now: Date) -> some View {
    switch browser.freshnessState {
    case .initial:
      Label(L10n.string("Connecting..."), systemImage: "arrow.triangle.2.circlepath")
        .font(.caption2)
        .foregroundStyle(.secondary)
    case .fresh(let updatedAt):
      let relative = Formatters.compactRelativeDate(updatedAt.timeIntervalSince1970, now: now)
      Label(relative, systemImage: "checkmark.circle.fill")
        .font(.caption2.weight(.medium))
        .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
        .accessibilityLabel(L10n.format("Live, updated %@", relative))
    case .stale:
      Label(L10n.string("Stale"), systemImage: "exclamationmark.triangle.fill")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
    }
  }
}

/// Scrollable rates, detailed warnings and retry controls.
private struct TransferFreshnessHeaderView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let browser: RemoteTransferBrowser

  var body: some View {
    TimelineView(.periodic(from: .now, by: browser.retryDeadline == nil ? 5 : 1)) { context in
      VStack(alignment: .leading, spacing: 6) {
        MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 10)
        {
          Label(
            browser.aggregateDownloadSpeed.map(Formatters.compactSpeed) ?? "—",
            systemImage: "arrow.down"
          )
          .font(.caption.monospacedDigit().weight(.medium))
          .foregroundStyle(
            (browser.aggregateDownloadSpeed ?? 0) > 0
              ? MobileTheme.infoForeground.color(for: colorScheme)
              : .secondary
          )
          .accessibilityLabel(
            L10n.format(
              "Download speed %@",
              browser.aggregateDownloadSpeed.map(Formatters.compactSpeed) ?? "—"
            )
          )

          Label(
            browser.aggregateUploadSpeed.map(Formatters.compactSpeed) ?? "—",
            systemImage: "arrow.up"
          )
          .font(.caption.monospacedDigit().weight(.medium))
          .foregroundStyle(
            (browser.aggregateUploadSpeed ?? 0) > 0
              ? MobileTheme.successForeground.color(for: colorScheme)
              : .secondary
          )
          .accessibilityLabel(
            L10n.format(
              "Upload speed %@",
              browser.aggregateUploadSpeed.map(Formatters.compactSpeed) ?? "—"
            )
          )
        }

        if case .stale(let lastUpdated, let reason) = browser.freshnessState {
          staleBanner(lastUpdated: lastUpdated, reason: reason, now: context.date)
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
    }
  }

  @ViewBuilder
  private func staleBanner(lastUpdated: Date?, reason: TransferStaleReason, now: Date) -> some View
  {
    MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Label(staleDescription(for: reason), systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)

        if let seconds = browser.retrySecondsRemaining(at: now) {
          Text(L10n.format("Retrying in %lld s", seconds))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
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

      if !dynamicTypeSize.isAccessibilitySize {
        Spacer(minLength: 8)
      }

      Button(L10n.string("Retry")) {
        Task {
          await browser.retry()
        }
      }
      .buttonStyle(.bordered)
      .controlSize(dynamicTypeSize.isAccessibilitySize ? .regular : .small)
      .disabled(browser.isRefreshing)
    }
    .padding(10)
    .background(
      MobileTheme.warningSurface.color(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 10)
    )
    .accessibilityElement(children: .contain)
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
struct TransferBrowserView<ScopeMenu: View>: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let browser: RemoteTransferBrowser
  let ptSafeAssessment: PTSafeModeAssessment
  let onAddServer: () -> Void
  let onAddTransfer: () -> Void
  let onOpenServerSettings: () -> Void
  let onOpenSafety: () -> Void
  let onEnforcePTSafeMode: () -> Void
  let canInspectTask: Bool
  let onInspectTask: (TorrentID) -> Void
  let showsScopeMenu: Bool
  @ViewBuilder let scopeMenu: () -> ScopeMenu

  init(
    browser: RemoteTransferBrowser,
    ptSafeAssessment: PTSafeModeAssessment,
    onAddServer: @escaping () -> Void,
    onAddTransfer: @escaping () -> Void,
    onOpenServerSettings: @escaping () -> Void,
    onOpenSafety: @escaping () -> Void,
    onEnforcePTSafeMode: @escaping () -> Void,
    canInspectTask: Bool,
    onInspectTask: @escaping (TorrentID) -> Void,
    showsScopeMenu: Bool = false,
    @ViewBuilder scopeMenu: @escaping () -> ScopeMenu = { EmptyView() }
  ) {
    self.browser = browser
    self.ptSafeAssessment = ptSafeAssessment
    self.onAddServer = onAddServer
    self.onAddTransfer = onAddTransfer
    self.onOpenServerSettings = onOpenServerSettings
    self.onOpenSafety = onOpenSafety
    self.onEnforcePTSafeMode = onEnforcePTSafeMode
    self.canInspectTask = canInspectTask
    self.onInspectTask = onInspectTask
    self.showsScopeMenu = showsScopeMenu
    self.scopeMenu = scopeMenu
  }

  private var searchBinding: Binding<String> {
    Binding(
      get: { browser.searchQuery },
      set: { browser.setSearchQuery($0) }
    )
  }

  var body: some View {
    Group {
      if browser.serverProfile != nil {
        VStack(spacing: 0) {
          TransferStatusBar(
            browser: browser,
            ptSafeAssessment: ptSafeAssessment,
            activeServerName: browser.serverProfile?.redactedDisplayName,
            activeServerBadge: browser.serverProfile?.engine.shortBadge
          )
          List {
            VStack(spacing: 0) {
              TransferFreshnessHeaderView(browser: browser)
              if !ptSafeAssessment.isVerified {
                ptSafeBanner
              }
              filterBar
            }
            .listRowInsets(EdgeInsets())
            .buttonStyle(.borderless)

            contentView
          }
          .listStyle(.plain)
          .refreshable {
            await browser.refreshNow(forceFullSync: true)
          }
        }
      } else {
        contentView
      }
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
          HStack(spacing: 12) {
            if showsScopeMenu {
              scopeMenu()
            }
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
  }

  private var ptSafeBanner: some View {
    let isUnsafe = ptSafeAssessment.isUnsafe
    let foreground: Color =
      isUnsafe ? MobileTheme.warningForeground.color(for: colorScheme) : .primary
    let surface: Color =
      isUnsafe
      ? MobileTheme.warningSurface.color(for: colorScheme)
      : MobileTheme.inactiveFilterSurface.color(for: colorScheme)

    return MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .top, spacing: 8) {
      Image(systemName: ptSafeAssessment.symbolName)
        .foregroundStyle(foreground)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        Text(ptSafeAssessment.badgeTitle)
          .font(.caption.weight(.semibold))
          .foregroundStyle(foreground)
          .fixedSize(horizontal: false, vertical: true)
        Text(ptSafeAssessment.explanation)
          .font(.caption2)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }

      if !dynamicTypeSize.isAccessibilitySize {
        Spacer(minLength: 4)
      }

      if ptSafeAssessment.canEnforce {
        Button(L10n.string("Enforce"), action: onEnforcePTSafeMode)
          .mobileWarningProminentButton()
          .controlSize(dynamicTypeSize.isAccessibilitySize ? .regular : .mini)
      } else {
        Button(L10n.string("Review"), action: onOpenSafety)
          .buttonStyle(.bordered)
          .controlSize(dynamicTypeSize.isAccessibilitySize ? .regular : .mini)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(surface, in: RoundedRectangle(cornerRadius: 10))
    .padding(.horizontal)
    .padding(.bottom, 8)
    .accessibilityElement(children: .contain)
  }

  private var filterBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(TorrentFilter.mobileCases) { filter in
          let isActive = browser.activeFilter == filter
          let count = browser.filterCounts[filter] ?? 0
          let formattedCount = Formatters.count(count)
          let fillColor =
            isActive
            ? MobileTheme.activeFilterFill.color(for: colorScheme)
            : MobileTheme.inactiveFilterSurface.color(for: colorScheme)
          let textColor =
            isActive
            ? MobileTheme.activeFilterForeground.color(for: colorScheme)
            : Color.primary
          let borderColor =
            isActive
            ? MobileTheme.activeFilterFill.color(for: colorScheme)
            : MobileTheme.inactiveFilterBorder.color(for: colorScheme)

          Button {
            browser.setFilter(filter)
          } label: {
            HStack(spacing: 4) {
              Image(systemName: filter.symbolName)
                .font(.caption)
                .accessibilityHidden(true)
              Text(filter.localizedTitle)
                .font(.caption.weight(isActive ? .semibold : .regular))
              Text(formattedCount)
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                  isActive ? Color.white.opacity(0.24) : Color.secondary.opacity(0.18),
                  in: Capsule()
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(fillColor, in: Capsule())
            .overlay(
              Capsule().strokeBorder(borderColor, lineWidth: isActive ? 1.5 : 1)
            )
            .foregroundStyle(textColor)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(filter.localizedTitle)
          .accessibilityValue(
            L10n.plural(
              count,
              singular: "%lld transfer",
              plural: "%lld transfers"
            )
          )
          .accessibilityAddTraits(isActive ? [.isSelected] : [])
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
          .mobilePrimaryProminentButton()
      }

    case .configurationUnavailable(let message):
      ContentUnavailableView {
        Label(
          L10n.string("Server Attention Required"), systemImage: "exclamationmark.triangle.fill")
      } description: {
        Text(message)
      } actions: {
        Button(L10n.string("Review Server"), action: onOpenServerSettings)
          .mobilePrimaryProminentButton()
      }

    case .loading:
      VStack(spacing: 12) {
        ProgressView()
        Text(L10n.string("Loading transfers..."))
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity)

    case .empty:
      ContentUnavailableView {
        Label(L10n.string("No Transfers"), systemImage: "tray")
      } description: {
        Text(L10n.string("This server currently has no transfers."))
      } actions: {
        Button(L10n.string("Add Transfer"), action: onAddTransfer)
          .mobilePrimaryProminentButton()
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
        .mobilePrimaryProminentButton()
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
        .mobilePrimaryProminentButton()
        .disabled(browser.isRefreshing)
      }

    case .populated:
      ForEach(browser.visibleRows) { row in
        let isSelected = browser.selectedTorrentID == row.id
        Button {
          guard canInspectTask else { return }
          onInspectTask(row.id)
        } label: {
          TransferRowView(row: row, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .disabled(!canInspectTask)
        .listRowBackground(
          isSelected
            ? MobileTheme.selectedRowSurface.color(for: colorScheme)
            : Color.clear
        )
      }
    }
  }
}
