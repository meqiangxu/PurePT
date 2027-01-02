import PurePTCore
import SwiftUI

/// Multi-server combined transfer browser backed by `MobileFleetTransferCoordinator`.
struct CombinedTransferBrowserView<ScopeMenu: View>: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let coordinator: MobileFleetTransferCoordinator
  let canInspectTask: Bool
  let onInspectTask: (ScopedTorrentID) -> Void
  let onAddTransfer: () -> Void
  let onAddServer: () -> Void
  let onError: (String) -> Void
  let hasBatchAccess: Bool
  let onRequestBatchPro: (() -> Void)?
  let onRequestBatchAction: ((MobileBatchAction, [MobileBatchTarget]) -> Void)?
  @ViewBuilder let scopeMenu: () -> ScopeMenu

  @State private var isSelecting = false
  @State private var selection = CombinedTransferSelection()

  init(
    coordinator: MobileFleetTransferCoordinator,
    canInspectTask: Bool,
    onInspectTask: @escaping (ScopedTorrentID) -> Void,
    onAddTransfer: @escaping () -> Void,
    onAddServer: @escaping () -> Void,
    onError: @escaping (String) -> Void,
    hasBatchAccess: Bool = false,
    onRequestBatchPro: (() -> Void)? = nil,
    onRequestBatchAction: ((MobileBatchAction, [MobileBatchTarget]) -> Void)? = nil,
    @ViewBuilder scopeMenu: @escaping () -> ScopeMenu
  ) {
    self.coordinator = coordinator
    self.canInspectTask = canInspectTask
    self.onInspectTask = onInspectTask
    self.onAddTransfer = onAddTransfer
    self.onAddServer = onAddServer
    self.onError = onError
    self.hasBatchAccess = hasBatchAccess
    self.onRequestBatchPro = onRequestBatchPro
    self.onRequestBatchAction = onRequestBatchAction
    self.scopeMenu = scopeMenu
  }

  private var searchBinding: Binding<String> {
    Binding(
      get: { coordinator.searchQuery },
      set: { coordinator.setSearchQuery($0) }
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      combinedStatusBar
      List {
        VStack(spacing: 0) {
          serverHealthStrip
          if !coordinator.offlineServers.isEmpty {
            offlineServersBanner
          }
          if coordinator.hasUnsafeServer {
            unsafeServersBanner
          }
          filterBar
          if coordinator.hasIncompleteErrorInspection {
            incompleteErrorInspectionBanner
          }
        }
        .listRowInsets(EdgeInsets())
        .buttonStyle(.borderless)

        contentView
      }
      .listStyle(.plain)
      .refreshable {
        await coordinator.refreshAll(forceSessionFetch: true)
      }
    }
    .navigationTitle(L10n.string("All Servers"))
    .searchable(
      text: searchBinding,
      prompt: L10n.string("Search name, server, tracker, label, or error")
    )
    .toolbar {
      ToolbarItem(placement: .topBarLeading) {
        HStack(spacing: 12) {
          scopeMenu()
          Button {
            Task {
              await coordinator.refreshAll(forceSessionFetch: true)
            }
          } label: {
            Label(L10n.string("Refresh"), systemImage: "arrow.clockwise")
          }
          .disabled(coordinator.isRefreshing)
        }
      }
      ToolbarItem(placement: .primaryAction) {
        HStack(spacing: 12) {
          if onRequestBatchAction != nil {
            Button(isSelecting ? L10n.string("Done") : L10n.string("Select")) {
              if isSelecting {
                isSelecting = false
                selection.removeAll()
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
            .disabled(!coordinator.serverStates.contains(where: \.canPoll))
          }
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      if isSelecting {
        batchActionBar
      }
    }
    .onChange(of: hasBatchAccess) { _, allowed in
      if !allowed && isSelecting {
        isSelecting = false
        selection.removeAll()
      }
    }
    .onChange(of: coordinator.visibleRowsVersion) { _, _ in
      guard isSelecting, !selection.isEmpty else { return }
      selection.prune(to: coordinator.visibleRows)
    }
  }

  private var combinedStatusBar: some View {
    TimelineView(.periodic(from: .now, by: 5)) { context in
      let summary = coordinator.aggregateSummary
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
        HStack(spacing: 6) {
          // Reserve the spinner's intrinsic slot so toggling refresh never shifts online counts.
          ProgressView()
            .controlSize(.small)
            .hidden()
            .accessibilityHidden(true)
            .overlay {
              if coordinator.isRefreshing {
                ProgressView()
                  .controlSize(.small)
                  .accessibilityLabel(L10n.string("Refreshing transfers"))
              }
            }
          Label(
            L10n.format(
              "%lld/%lld online",
              summary.connectedServerCount,
              summary.totalServerCount
            ),
            systemImage: summary.offlineServerCount > 0
              ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
          )
          .font(.caption2.monospacedDigit().weight(.semibold))
          .foregroundStyle(
            summary.offlineServerCount > 0
              ? MobileTheme.warningForeground.color(for: colorScheme)
              : MobileTheme.successForeground.color(for: colorScheme)
          )
        }

        if !dynamicTypeSize.isAccessibilitySize {
          Spacer(minLength: 4)
        }

        HStack(spacing: 10) {
          Label(Formatters.compactSpeed(summary.totalDownloadSpeed), systemImage: "arrow.down")
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(
              summary.totalDownloadSpeed > 0
                ? MobileTheme.infoForeground.color(for: colorScheme) : .secondary
            )
          Label(Formatters.compactSpeed(summary.totalUploadSpeed), systemImage: "arrow.up")
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(
              summary.totalUploadSpeed > 0
                ? MobileTheme.successForeground.color(for: colorScheme) : .secondary
            )
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 6)
      .onChange(of: context.date, initial: true) { _, newDate in
        coordinator.evaluateFreshness(referenceDate: newDate)
      }
    }
  }

  private var serverHealthStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        serverChip(
          title: L10n.string("All Servers"),
          badge: nil,
          symbol: "square.stack.3d.up.fill",
          tint: .primary,
          isStale: !coordinator.staleServers.isEmpty,
          isSelected: coordinator.serverFilterID == nil,
          action: { coordinator.setServerFilter(nil) }
        )

        ForEach(coordinator.serverStates) { server in
          serverChip(
            title: server.profileName,
            badge: server.engine.shortBadge,
            symbol: healthSymbol(for: server),
            tint: healthColor(for: server),
            isStale: server.isStale,
            isSelected: coordinator.serverFilterID == server.id,
            action: {
              let next = coordinator.serverFilterID == server.id ? nil : server.id
              coordinator.setServerFilter(next)
            }
          )
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 6)
    }
  }

  private func serverChip(
    title: String,
    badge: String?,
    symbol: String,
    tint: Color,
    isStale: Bool,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    let fillColor =
      isSelected
      ? MobileTheme.activeFilterFill.color(for: colorScheme)
      : MobileTheme.inactiveFilterSurface.color(for: colorScheme)
    let textColor =
      isSelected ? MobileTheme.activeFilterForeground.color(for: colorScheme) : Color.primary
    let borderColor =
      isSelected
      ? MobileTheme.activeFilterFill.color(for: colorScheme)
      : MobileTheme.inactiveFilterBorder.color(for: colorScheme)

    return Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.caption2)
          .foregroundStyle(isSelected ? textColor : tint)
          .accessibilityHidden(true)
        Text(title)
          .font(.caption.weight(isSelected ? .semibold : .regular))
          .lineLimit(1)
        if let badge {
          Text(badge)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
              isSelected ? Color.white.opacity(0.24) : Color.secondary.opacity(0.16),
              in: Capsule()
            )
        }
        if isStale && badge != nil {
          Text(L10n.string("Stale"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(
              isSelected ? textColor : MobileTheme.warningForeground.color(for: colorScheme)
            )
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(fillColor, in: Capsule())
      .overlay(Capsule().strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1))
      .foregroundStyle(textColor)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
  }

  private var offlineServersBanner: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(coordinator.offlineServers) { server in
        MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Label(
              L10n.format("%@ is offline", server.profileName),
              systemImage: "wifi.exclamationmark"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            if let message = server.credentialLoadWarning ?? server.lastErrorMessage {
              Text(message)
                .font(.caption2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if server.isStale && server.totalTorrentCount > 0 {
              Text(L10n.string("Showing last known results marked stale."))
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
          if !dynamicTypeSize.isAccessibilitySize {
            Spacer(minLength: 4)
          }
          if server.canPoll {
            Button(L10n.string("Retry")) {
              Task {
                await coordinator.refreshServer(id: server.id, forceSessionFetch: true)
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(server.isPolling)
          }
        }
      }
    }
    .padding(10)
    .background(
      MobileTheme.warningSurface.color(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 10)
    )
    .padding(.horizontal)
    .padding(.bottom, 8)
  }

  private var incompleteErrorInspectionBanner: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(coordinator.incompleteErrorInspectionServers) { server in
        MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Label(
              L10n.format("Tracker check incomplete on %@", server.profileName),
              systemImage: "exclamationmark.triangle"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            Text(L10n.string("Some secondary tracker errors may not be shown."))
              .font(.caption2)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if !dynamicTypeSize.isAccessibilitySize {
            Spacer(minLength: 4)
          }
          if server.canPoll {
            Button(L10n.string("Retry")) {
              Task {
                await coordinator.refreshServer(id: server.id, forceSessionFetch: false)
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(server.isPolling)
          }
        }
      }
    }
    .padding(10)
    .background(
      MobileTheme.warningSurface.color(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 10)
    )
    .padding(.horizontal)
    .padding(.bottom, 8)
  }

  private var unsafeServersBanner: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(coordinator.unsafeServers) { server in
        MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Label(
              L10n.format("PT Safe Mode disabled on %@", server.profileName),
              systemImage: "exclamationmark.shield.fill"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            Text(verbatim: "\(server.engine.shortBadge) · \(server.redactedEndpoint)")
              .font(.caption2.monospaced())
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            if !server.unsafeProtocols.isEmpty {
              Text(server.unsafeProtocols.joined(separator: ", "))
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
          if !dynamicTypeSize.isAccessibilitySize {
            Spacer(minLength: 4)
          }
          Button(L10n.string("Enforce")) {
            Task {
              if let errorMessage = await coordinator.enforcePTSafeMode(for: server.id) {
                onError(errorMessage)
              }
            }
          }
          .mobileWarningProminentButton()
          .controlSize(.mini)
          .accessibilityValue(Text(server.redactedEndpoint))
          .disabled(coordinator.enforcingServerIDs.contains(server.id))
        }
      }
    }
    .padding(10)
    .background(
      MobileTheme.warningSurface.color(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 10)
    )
    .padding(.horizontal)
    .padding(.bottom, 8)
  }

  private var filterBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(TorrentFilter.mobileCombinedCases) { filter in
          let isActive = coordinator.activeFilter == filter
          let count = coordinator.filterCounts[filter] ?? 0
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
            coordinator.setFilter(filter)
          } label: {
            HStack(spacing: 4) {
              Image(systemName: filter.symbolName)
                .font(.caption)
                .accessibilityHidden(true)
              Text(filter.localizedTitle)
                .font(.caption.weight(isActive ? .semibold : .regular))
              Text(Formatters.count(count))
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
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: isActive ? 1.5 : 1))
            .foregroundStyle(textColor)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(isActive ? [.isSelected] : [])
        }
      }
      .padding(.horizontal)
      .padding(.bottom, 8)
    }
  }

  @ViewBuilder
  private var contentView: some View {
    switch coordinator.viewState {
    case .inactive, .noServers:
      ContentUnavailableView {
        Label(L10n.string("No Server Configured"), systemImage: "server.rack")
      } description: {
        Text(L10n.string("Add a Transmission or qBittorrent server to view combined transfers."))
      } actions: {
        Button(L10n.string("Add Server"), action: onAddServer)
          .mobilePrimaryProminentButton()
      }

    case .loading:
      let copy = CombinedTransferStateCopy.resolve(
        viewState: coordinator.viewState,
        filteredServer: coordinator.filteredServerState
      )
      VStack(spacing: 12) {
        ProgressView()
        Text(copy.description)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity)

    case .empty:
      let filteredServer = coordinator.filteredServerState
      let copy = CombinedTransferStateCopy.resolve(
        viewState: coordinator.viewState,
        filteredServer: filteredServer
      )
      ContentUnavailableView {
        Label(copy.title, systemImage: "tray")
      } description: {
        Text(copy.description)
      } actions: {
        if copy.showsAction {
          Button(L10n.string("Refresh")) {
            refreshCurrentScope(filteredServer)
          }
          .mobilePrimaryProminentButton()
          .disabled(copy.isActionDisabled)
        }
      }

    case .noResults(let totalCount):
      let copy = CombinedTransferStateCopy.resolve(
        viewState: .noResults(totalCount: totalCount),
        filteredServer: coordinator.filteredServerState
      )
      ContentUnavailableView {
        Label(copy.title, systemImage: "line.3.horizontal.decrease.circle")
      } description: {
        Text(copy.description)
      } actions: {
        Button(L10n.string("Clear Filters")) {
          coordinator.clearFiltersAndSearch()
        }
        .mobilePrimaryProminentButton()
      }

    case .allOffline(let message):
      let filteredServer = coordinator.filteredServerState
      let copy = CombinedTransferStateCopy.resolve(
        viewState: .allOffline(message: message),
        filteredServer: filteredServer
      )
      ContentUnavailableView {
        Label(copy.title, systemImage: "wifi.exclamationmark")
      } description: {
        Text(copy.description)
      } actions: {
        if copy.showsAction {
          Button(L10n.string("Retry")) {
            refreshCurrentScope(filteredServer)
          }
          .mobilePrimaryProminentButton()
          .disabled(copy.isActionDisabled)
        }
      }

    case .populated:
      ForEach(coordinator.visibleRows) { row in
        let isSelected =
          isSelecting
          ? selection.contains(row)
          : (coordinator.selectedScopedID == row.scopedID && !row.isIdentityAmbiguous)
        Button {
          if isSelecting {
            selection.toggle(row)
          } else {
            guard canInspectTask, !row.isIdentityAmbiguous else { return }
            onInspectTask(row.scopedID)
          }
        } label: {
          HStack(spacing: 10) {
            if isSelecting {
              Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .font(.title3)
            }
            CombinedTransferRowView(row: row, isSelected: isSelected)
          }
        }
        .buttonStyle(.plain)
        .disabled(!isSelecting && (!canInspectTask || row.isIdentityAmbiguous))
        .listRowBackground(
          isSelected
            ? MobileTheme.selectedRowSurface.color(for: colorScheme)
            : Color.clear
        )
      }
    }
  }

  private var batchActionBar: some View {
    let eligibleRows = selection.actionEligibleRows(in: coordinator.visibleRows)
    let ambiguousCount = selection.ambiguousSelectedCount(in: coordinator.visibleRows)
    let actionsDisabled = eligibleRows.isEmpty || ambiguousCount > 0
    let allSelected = selection.isAllSelected(in: coordinator.visibleRows)

    return VStack(spacing: 8) {
      HStack {
        Text(L10n.format("%lld selected", selection.count))
          .font(.caption.weight(.semibold))
        Spacer()
        Button(
          allSelected
            ? L10n.string("Clear")
            : L10n.string("Select All")
        ) {
          selection.toggleSelectAll(in: coordinator.visibleRows)
        }
        .font(.caption)
      }
      if ambiguousCount > 0 {
        Label(
          L10n.string("Actions disabled for duplicate task identities."),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption2)
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        .frame(maxWidth: .infinity, alignment: .leading)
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
      .disabled(actionsDisabled)
    }
    .padding(.horizontal)
    .padding(.vertical, 10)
    .background(.bar)
  }

  private func refreshCurrentScope(_ filteredServer: CombinedServerState?) {
    Task {
      if let filteredServer {
        await coordinator.refreshServer(id: filteredServer.id, forceSessionFetch: true)
      } else {
        await coordinator.refreshAll(forceSessionFetch: true)
      }
    }
  }

  private func triggerBatch(_ action: MobileBatchAction) {
    guard let onRequestBatchAction, !selection.isEmpty else { return }
    guard selection.ambiguousSelectedCount(in: coordinator.visibleRows) == 0 else { return }
    let targets = selection.actionEligibleRows(in: coordinator.visibleRows).map { row in
      MobileBatchTarget(
        serverID: row.serverID,
        torrentID: row.torrentID,
        name: row.name,
        observedStatus: row.status
      )
    }
    guard !targets.isEmpty else { return }
    isSelecting = false
    selection.removeAll()
    onRequestBatchAction(action, targets)
  }

  private func healthSymbol(for server: CombinedServerState) -> String {
    if !server.canPoll || server.health == .error {
      return "wifi.exclamationmark"
    }
    switch server.health {
    case .healthy:
      return "checkmark.circle.fill"
    case .warning:
      return "exclamationmark.triangle.fill"
    case .connecting:
      return "arrow.triangle.2.circlepath"
    case .error:
      return "wifi.exclamationmark"
    case .unmonitored:
      return "circle.dashed"
    }
  }

  private func healthColor(for server: CombinedServerState) -> Color {
    if !server.canPoll || server.health == .error {
      return MobileTheme.dangerForeground.color(for: colorScheme)
    }
    switch server.health {
    case .healthy:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .warning:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .connecting, .unmonitored:
      return .secondary
    case .error:
      return MobileTheme.dangerForeground.color(for: colorScheme)
    }
  }
}

/// Scope-aware localized copy and action state for non-populated combined view states.
struct CombinedTransferStateCopy: Equatable {
  let title: String
  let description: String
  let showsAction: Bool
  let isActionDisabled: Bool

  static func resolve(
    viewState: CombinedTransferViewState,
    filteredServer: CombinedServerState?
  ) -> CombinedTransferStateCopy {
    switch viewState {
    case .loading:
      let description: String
      if let filteredServer {
        description = L10n.format("Loading transfers from %@...", filteredServer.profileName)
      } else {
        description = L10n.string("Loading transfers...")
      }
      return CombinedTransferStateCopy(
        title: "",
        description: description,
        showsAction: false,
        isActionDisabled: false
      )

    case .empty:
      let description: String
      if let filteredServer {
        description = L10n.format("No transfers were reported by %@.", filteredServer.profileName)
      } else {
        description = L10n.string("No transfers were reported by your connected servers.")
      }
      return CombinedTransferStateCopy(
        title: L10n.string("No Transfers"),
        description: description,
        showsAction: filteredServer?.canPoll ?? true,
        isActionDisabled: filteredServer?.isPolling ?? false
      )

    case .noResults(let totalCount):
      let description: String
      if let filteredServer {
        description = L10n.format(
          "No transfers match the active filter or search (%lld total on %@).",
          totalCount,
          filteredServer.profileName
        )
      } else {
        description = L10n.format(
          "No transfers match the active filter or search (%lld total across servers).",
          totalCount
        )
      }
      return CombinedTransferStateCopy(
        title: L10n.string("No Matching Transfers"),
        description: description,
        showsAction: true,
        isActionDisabled: false
      )

    case .allOffline(let message):
      let title: String
      if let filteredServer {
        title = L10n.format("%@ is offline", filteredServer.profileName)
      } else {
        title = L10n.string("All Servers Offline")
      }
      return CombinedTransferStateCopy(
        title: title,
        description: message,
        showsAction: filteredServer?.canPoll ?? true,
        isActionDisabled: filteredServer?.isPolling ?? false
      )

    case .inactive, .noServers, .populated:
      return CombinedTransferStateCopy(
        title: "",
        description: "",
        showsAction: false,
        isActionDisabled: false
      )
    }
  }
}

/// Server-scoped row rendered inside the combined multi-server transfer list.
struct CombinedTransferRowView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let row: CombinedTransferRowPresentation
  let isSelected: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text(row.serverName)
          .font(.caption2.weight(.semibold))
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.secondary.opacity(0.14), in: Capsule())
        Text(row.engine.shortBadge)
          .font(.caption2.weight(.bold))
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .background(Color.secondary.opacity(0.1), in: Capsule())
        if row.isServerStale {
          Label(L10n.string("Stale"), systemImage: "clock.badge.exclamationmark")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        }
        if row.isIdentityAmbiguous {
          Label(
            row.summary.transmissionID.map { "#\($0)" } ?? L10n.string("Duplicate"),
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.caption2.weight(.semibold))
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        }
        Spacer(minLength: 4)
        if isSelected {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(MobileTheme.infoForeground.color(for: colorScheme))
            .accessibilityHidden(true)
        }
      }

      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: row.stateSymbolName)
          .foregroundStyle(statusColor)
          .accessibilityHidden(true)
        Text(row.name)
          .font(.subheadline.weight(.semibold))
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
          .foregroundStyle(row.isServerStale ? .secondary : .primary)
      }

      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
        ProgressView(value: row.progress, total: 1.0)
          .tint(row.isServerStale ? .secondary : statusColor)
        Text(row.progressText)
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      // Use fixed pairs so rate changes never decide how many lines to show.
      VStack(alignment: .leading, spacing: 4) {
        MobileAdaptiveStack(spacing: dynamicTypeSize.isAccessibilitySize ? 4 : 8) {
          Text(row.stateLabel)
            .font(.caption.weight(.medium))
            .foregroundStyle(row.isServerStale ? .secondary : statusColor)
          if !dynamicTypeSize.isAccessibilitySize {
            Spacer(minLength: 4)
          }
          Text(row.sizeText)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .layoutPriority(1)
        }
        MobileAdaptiveStack(spacing: dynamicTypeSize.isAccessibilitySize ? 4 : 10) {
          Text("↓ \(row.downloadRateText)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(row.rateDownload > 0 && !row.isServerStale ? .primary : .secondary)
          Text("↑ \(row.uploadRateText)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(row.rateUpload > 0 && !row.isServerStale ? .primary : .secondary)
        }
      }
      .lineLimit(1, reservesSpace: true)
      .minimumScaleFactor(0.8)

      if row.hasError, let errorMessage = row.redactedErrorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
      }
    }
    .padding(.vertical, 4)
    .contentShape(Rectangle())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(row.serverName), \(row.name)")
    .accessibilityValue(
      [
        row.stateLabel,
        row.progressText,
        row.isServerStale ? L10n.string("Stale") : nil,
        L10n.format("Download speed %@", row.downloadRateText),
        L10n.format("Upload speed %@", row.uploadRateText),
        row.redactedErrorMessage,
      ]
      .compactMap { $0 }
      .joined(separator: ", ")
    )
    .accessibilityHint(
      row.isIdentityAmbiguous
        ? L10n.string("Actions disabled for duplicate task identities.")
        : L10n.string("Double tap to inspect details and controls.")
    )
  }

  private var statusColor: Color {
    if row.hasError {
      return MobileTheme.dangerForeground.color(for: colorScheme)
    }
    switch row.status {
    case .download, .downloadWait:
      return MobileTheme.infoForeground.color(for: colorScheme)
    case .seed, .seedWait:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .check, .checkWait:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .stopped:
      return .secondary
    }
  }
}
