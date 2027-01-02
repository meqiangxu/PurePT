import PurePTCore
import SwiftUI

#if DEBUG
  /// Reports resolved layout frames for subviews inside `TransferStatusBar`.
  struct TransferStatusBarFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
      value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
  }
#endif

extension View {
  @ViewBuilder
  fileprivate func reportStatusBarFrame(_ id: String) -> some View {
    #if DEBUG
      background(
        GeometryReader { proxy in
          Color.clear.preference(
            key: TransferStatusBarFramePreferenceKey.self,
            value: [id: proxy.frame(in: .named("transferStatusBar"))]
          )
        }
      )
    #else
      self
    #endif
  }

  @ViewBuilder
  fileprivate func statusBarCoordinateSpace() -> some View {
    #if DEBUG
      coordinateSpace(name: "transferStatusBar")
    #else
      self
    #endif
  }
}

/// Keep freshness evaluation and compact warnings visible even when the list header scrolls away.
struct TransferStatusBar: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let browser: RemoteTransferBrowser
  let ptSafeAssessment: PTSafeModeAssessment
  let activeServerName: String?
  let activeServerBadge: String?

  private var normalizedServerName: String? {
    guard let activeServerName, !activeServerName.isEmpty else { return nil }
    return activeServerName
  }

  private var normalizedServerBadge: String? {
    guard let activeServerBadge, !activeServerBadge.isEmpty else { return nil }
    return activeServerBadge
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 5)) { context in
      Group {
        if dynamicTypeSize.isAccessibilitySize {
          stackedLayout(now: context.date)
        } else {
          ViewThatFits(in: .horizontal) {
            inlineLayout(now: context.date)
            stackedLayout(now: context.date)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal)
      .padding(.vertical, 4)
      .statusBarCoordinateSpace()
      .onChange(of: context.date, initial: true) { _, newDate in
        browser.evaluateFreshness(referenceDate: newDate)
      }
    }
  }

  private func inlineLayout(now: Date) -> some View {
    HStack(spacing: 8) {
      statusPrefix(now: now)
        .fixedSize(horizontal: true, vertical: false)
      if let name = normalizedServerName {
        inlineServerBadge(name: name)
          .fixedSize(horizontal: true, vertical: false)
      }
      Spacer(minLength: 0)
      if !ptSafeAssessment.isVerified {
        ptSafeLabel(allowWrap: false)
          .fixedSize(horizontal: true, vertical: false)
      }
    }
  }

  private func stackedLayout(now: Date) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      statusRow(now: now)
      if let name = normalizedServerName {
        stackedServerBadge(name: name)
      }
    }
  }

  @ViewBuilder
  private func statusRow(now: Date) -> some View {
    if ptSafeAssessment.isVerified {
      statusPrefix(now: now)
        .fixedSize(horizontal: false, vertical: true)
    } else {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          statusPrefix(now: now)
            .fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 0)
          ptSafeLabel(allowWrap: false)
            .fixedSize(horizontal: true, vertical: false)
        }
        HStack(spacing: 8) {
          statusPrefix(now: now)
            .fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 0)
          ptSafeIconOnly
        }
        VStack(alignment: .leading, spacing: 4) {
          statusPrefix(now: now)
            .fixedSize(horizontal: false, vertical: true)
          ptSafeLabel(allowWrap: true)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private func statusPrefix(now: Date) -> some View {
    let isBusy = browser.isRefreshing || browser.isSearchIndexing
    return HStack(spacing: 6) {
      // Reserve the spinner's intrinsic slot so toggling refresh never shifts adjacent badges
      // or flips the status bar between inline and stacked layouts.
      ProgressView()
        .controlSize(.small)
        .hidden()
        .accessibilityHidden(true)
        .overlay {
          if isBusy {
            ProgressView()
              .controlSize(.small)
              .reportStatusBarFrame("refreshing")
              .accessibilityLabel(
                L10n.string(browser.isRefreshing ? "Refreshing transfers" : "Searching transfers")
              )
              .accessibilityIdentifier("transferStatus.refreshing")
          }
        }
      freshnessBadge(now: now)
        .reportStatusBarFrame("freshness")
        .layoutPriority(1)
    }
  }

  private func inlineServerBadge(name: String) -> some View {
    HStack(spacing: 4) {
      Text(name)
        .lineLimit(1)
        .reportStatusBarFrame("serverName")
        .accessibilityIdentifier("transferStatus.serverName")
      if let badge = normalizedServerBadge {
        engineBadgeView(badge)
      }
    }
    .font(.caption2.weight(.medium))
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(Color.secondary.opacity(0.14), in: Capsule())
    .reportStatusBarFrame("serverIdentity")
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("transferStatus.serverIdentity")
  }

  private func stackedServerBadge(name: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(name)
        .font(.caption2.weight(.medium))
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .reportStatusBarFrame("serverName")
        .accessibilityIdentifier("transferStatus.serverName")
      if let badge = normalizedServerBadge {
        engineBadgeView(badge)
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(
      Color.secondary.opacity(0.14),
      in: RoundedRectangle(cornerRadius: 10, style: .continuous)
    )
    .reportStatusBarFrame("serverIdentity")
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("transferStatus.serverIdentity")
  }

  private func engineBadgeView(_ badge: String) -> some View {
    Text(badge)
      .font(.caption2.weight(.bold))
      .lineLimit(1)
      .fixedSize(horizontal: true, vertical: false)
      .layoutPriority(2)
      .reportStatusBarFrame("serverBadge")
      .accessibilityIdentifier("transferStatus.serverBadge")
  }

  private func ptSafeLabel(allowWrap: Bool) -> some View {
    Label(ptSafeAssessment.badgeTitle, systemImage: ptSafeAssessment.symbolName)
      .font(.caption2.weight(.semibold))
      .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
      .multilineTextAlignment(.leading)
      .lineLimit(allowWrap ? nil : 1)
      .reportStatusBarFrame("ptSafe")
      .accessibilityIdentifier("transferStatus.ptSafe")
  }

  private var ptSafeIconOnly: some View {
    Image(systemName: ptSafeAssessment.symbolName)
      .font(.caption2.weight(.semibold))
      .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
      .reportStatusBarFrame("ptSafe")
      .accessibilityLabel(ptSafeAssessment.badgeTitle)
      .accessibilityIdentifier("transferStatus.ptSafe")
  }

  @ViewBuilder
  private func freshnessBadge(now: Date) -> some View {
    switch browser.freshnessState {
    case .initial:
      Label(L10n.string("Connecting..."), systemImage: "arrow.triangle.2.circlepath")
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("transferStatus.freshness")
    case .fresh(let updatedAt):
      let relative = Formatters.compactRelativeDate(updatedAt.timeIntervalSince1970, now: now)
      Label(relative, systemImage: "checkmark.circle.fill")
        .font(.caption2.monospacedDigit().weight(.medium))
        .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
        .accessibilityLabel(L10n.format("Live, updated %@", relative))
        .accessibilityIdentifier("transferStatus.freshness")
    case .stale:
      Label(L10n.string("Stale"), systemImage: "exclamationmark.triangle.fill")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        .accessibilityIdentifier("transferStatus.freshness")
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
  let hasBatchAccess: Bool
  let onRequestBatchPro: (() -> Void)?
  let onRequestBatchAction: ((MobileBatchAction, [MobileBatchTarget]) -> Void)?
  let showsScopeMenu: Bool
  @ViewBuilder let scopeMenu: () -> ScopeMenu

  @State private var isSelecting = false
  @State private var selectedIDs: Set<TorrentID> = []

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
    hasBatchAccess: Bool = false,
    onRequestBatchPro: (() -> Void)? = nil,
    onRequestBatchAction: ((MobileBatchAction, [MobileBatchTarget]) -> Void)? = nil,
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
    self.hasBatchAccess = hasBatchAccess
    self.onRequestBatchPro = onRequestBatchPro
    self.onRequestBatchAction = onRequestBatchAction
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
          HStack(spacing: 12) {
            if onRequestBatchAction != nil {
              Button(isSelecting ? L10n.string("Done") : L10n.string("Select")) {
                if isSelecting {
                  isSelecting = false
                  selectedIDs.removeAll()
                } else if hasBatchAccess {
                  isSelecting = true
                } else {
                  onRequestBatchPro?()
                }
              }
            }
            if !isSelecting {
              Button(action: onAddTransfer) {
                Label(L10n.string("Add Transfer"), systemImage: "plus")
              }
            }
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
    .safeAreaInset(edge: .bottom) {
      if isSelecting, browser.serverProfile != nil {
        batchActionBar
      }
    }
    .onChange(of: hasBatchAccess) { _, allowed in
      if !allowed && isSelecting {
        isSelecting = false
        selectedIDs.removeAll()
      }
    }
    .onChange(of: browser.visibleRows) { _, rows in
      let valid = Set(rows.map(\.id))
      selectedIDs = selectedIDs.intersection(valid)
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
      .background(
        MobileSetupPromptProbeView(
          heading: L10n.string("No Server Configured"),
          actionTitle: L10n.string("Add Server")
        )
      )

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
        let isRowSelected =
          isSelecting ? selectedIDs.contains(row.id) : (browser.selectedTorrentID == row.id)
        Button {
          if isSelecting {
            if selectedIDs.contains(row.id) {
              selectedIDs.remove(row.id)
            } else {
              selectedIDs.insert(row.id)
            }
          } else {
            guard canInspectTask else { return }
            onInspectTask(row.id)
          }
        } label: {
          HStack(spacing: 10) {
            if isSelecting {
              Image(systemName: isRowSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isRowSelected ? Color.accentColor : .secondary)
                .font(.title3)
            }
            TransferRowView(row: row, isSelected: isRowSelected)
          }
        }
        .buttonStyle(.plain)
        .disabled(!isSelecting && !canInspectTask)
        .listRowBackground(
          isRowSelected
            ? MobileTheme.selectedRowSurface.color(for: colorScheme)
            : Color.clear
        )
      }
    }
  }

  private var batchActionBar: some View {
    VStack(spacing: 8) {
      HStack {
        Text(L10n.format("%lld selected", selectedIDs.count))
          .font(.caption.weight(.semibold))
        Spacer()
        Button(
          selectedIDs.count == browser.visibleRows.count && !browser.visibleRows.isEmpty
            ? L10n.string("Clear")
            : L10n.string("Select All")
        ) {
          if selectedIDs.count == browser.visibleRows.count {
            selectedIDs.removeAll()
          } else {
            selectedIDs = Set(browser.visibleRows.map(\.id))
          }
        }
        .font(.caption)
      }
      HStack(spacing: 8) {
        Button {
          triggerBatch(.pause)
        } label: {
          Label(L10n.string("Pause"), systemImage: "pause.fill")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        Button {
          triggerBatch(.resume)
        } label: {
          Label(L10n.string("Resume"), systemImage: "play.fill")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        Button(role: .destructive) {
          triggerBatch(.remove(deleteLocalData: false))
        } label: {
          Label(L10n.string("Remove"), systemImage: "trash")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
      }
      .controlSize(.small)
      .disabled(selectedIDs.isEmpty)
    }
    .padding(.horizontal)
    .padding(.vertical, 10)
    .background(.bar)
  }

  private func triggerBatch(_ action: MobileBatchAction) {
    guard let serverID = browser.serverProfile?.id,
      let onRequestBatchAction,
      !selectedIDs.isEmpty
    else { return }
    let targets = browser.visibleRows.compactMap { row -> MobileBatchTarget? in
      guard selectedIDs.contains(row.id) else { return nil }
      return MobileBatchTarget(
        serverID: serverID,
        torrentID: row.id,
        name: row.name,
        observedStatus: row.status
      )
    }
    guard !targets.isEmpty else { return }
    isSelecting = false
    selectedIDs.removeAll()
    onRequestBatchAction(action, targets)
  }
}
