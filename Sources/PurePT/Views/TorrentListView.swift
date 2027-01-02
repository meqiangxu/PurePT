import AppKit
import PurePTCore
import SwiftUI

enum CardClickAction: Equatable, Sendable {
  case openInspector
  case updateSelection(isCommandPressed: Bool, isShiftPressed: Bool)
}

enum CardClickResolver {
  static func resolve(
    clickCount: Int,
    isCommandPressed: Bool,
    isShiftPressed: Bool
  ) -> CardClickAction {
    if clickCount >= 2, !isCommandPressed, !isShiftPressed {
      return .openInspector
    }
    return .updateSelection(isCommandPressed: isCommandPressed, isShiftPressed: isShiftPressed)
  }
}

struct CardClickSnapshot: Equatable {
  let torrentID: TorrentID
  let clickCount: Int
  let modifierFlags: NSEvent.ModifierFlags
  let timestamp: TimeInterval
}

@MainActor
final class CardClickTracker {
  private var latestSnapshot: CardClickSnapshot?

  func record(_ snapshot: CardClickSnapshot) {
    latestSnapshot = snapshot
  }

  func consume(for torrentID: TorrentID) -> CardClickSnapshot? {
    guard let snapshot = latestSnapshot else { return nil }
    latestSnapshot = nil
    guard snapshot.torrentID == torrentID else { return nil }
    return snapshot
  }
}

private struct TorrentSelectionCountPill: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    let count = appState.selectedTorrents.count
    if count > 1 {
      HStack(spacing: 4) {
        Text(L10n.format("%lld selected", count))
          .font(.system(size: 11, weight: .semibold).monospacedDigit())
        Button {
          appState.clearSelection()
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 10.5))
        }
        .buttonStyle(.plain)
        .help("Clear selection")
        .accessibilityLabel(L10n.string("Clear selection"))
      }
      .padding(.horizontal, 7)
      .padding(.vertical, 2)
      .background(Capsule().fill(Color.accentColor.opacity(0.14)))
      .foregroundStyle(Color.accentColor)
    }
  }
}

private struct TorrentCardRowContainer: View {
  let torrent: Torrent
  let hitAndRunEvaluation: HitAndRunEvaluation
  let selectionState: TorrentRowSelectionState
  let isContextMenuTargeted: Bool
  let density: CardDensity
  let activeSidebarFilter: SidebarFilter
  let onToggleStartPause: () -> Void
  let onReannounce: () -> Void
  var onFilterTracker: ((String) -> Void)? = nil
  var onFilterLabel: ((String) -> Void)? = nil
  var onSelect: (() -> Void)? = nil

  var body: some View {
    TorrentRowView(
      torrent: torrent,
      hitAndRunEvaluation: hitAndRunEvaluation,
      isSelected: selectionState.isSelected,
      isContextMenuTargeted: isContextMenuTargeted,
      density: density,
      activeSidebarFilter: activeSidebarFilter,
      onToggleStartPause: onToggleStartPause,
      onReannounce: onReannounce,
      onFilterTracker: onFilterTracker,
      onFilterLabel: onFilterLabel,
      onSelect: onSelect
    )
    .equatable()
  }
}

private struct TorrentSearchFieldView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @State private var draftQuery: String = ""
  @State private var debouncer = SearchInputDebouncer()
  @FocusState private var isSearchFocused: Bool

  var body: some View {
    HStack(spacing: 5) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)

      TextField("Filter by name, tracker, label...", text: searchTextBinding)
        .textFieldStyle(.plain)
        .font(.system(size: 12))
        .frame(width: 195)
        .focused($isSearchFocused)
        .onSubmit {
          debouncer.flush { committed in
            if appState.searchQuery != committed {
              appState.searchQuery = committed
            }
          }
          isSearchFocused = false
          NSApp.keyWindow?.makeFirstResponder(nil)
        }

      if !draftQuery.isEmpty {
        Button {
          debouncer.syncExternal("")
          draftQuery = ""
          if !appState.searchQuery.isEmpty {
            appState.searchQuery = ""
          }
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Clear search")
        .accessibilityLabel(L10n.string("Clear search"))
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 5)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(ThemePalette.cardFill(for: colorScheme))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
    .onAppear {
      draftQuery = appState.searchQuery
      debouncer.syncExternal(appState.searchQuery)
    }
    .onDisappear {
      if debouncer.hasPendingCommit {
        debouncer.flush { committed in
          if appState.searchQuery != committed {
            appState.searchQuery = committed
          }
        }
      } else {
        debouncer.cancel()
      }
    }
    .onChange(of: appState.searchQuery) { _, newValue in
      if debouncer.consumeCommittedEcho(newValue) {
        return
      }
      debouncer.syncExternal(newValue)
      if draftQuery != newValue {
        draftQuery = newValue
      }
    }
    .onChange(of: appState.searchDismissGeneration) { _, _ in
      debouncer.syncExternal("")
      if !draftQuery.isEmpty {
        draftQuery = ""
      }
    }
    .onChange(of: isSearchFocused) { _, focused in
      if appState.isSearchFieldFocused != focused {
        appState.isSearchFieldFocused = focused
      }
    }
    .onChange(of: appState.isSearchFieldFocused) { _, focused in
      if isSearchFocused != focused {
        isSearchFocused = focused
      }
    }
    .onChange(of: appState.searchFocusRequestID) { _, _ in
      isSearchFocused = true
      DispatchQueue.main.async {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil)
      }
    }
  }

  private var searchTextBinding: Binding<String> {
    Binding(
      get: { draftQuery },
      set: { newValue in
        draftQuery = newValue
        debouncer.schedule(newValue) { committed in
          if appState.searchQuery != committed {
            appState.searchQuery = committed
          }
        }
      }
    )
  }
}

struct TorrentListView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.openSettings) private var openSettings
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var copiedInstallCommand = false
  @State private var cardFrameRegistry = CardFrameRegistry()
  @State private var cardClickTracker = CardClickTracker()
  @State private var cardMouseMonitor: Any?

  var body: some View {
    VStack(spacing: 0) {
      listHeaderBar

      if let bucket = appState.hitAndRunForecastFilterBucket {
        Divider()
        HStack(spacing: 8) {
          Image(systemName: bucket.symbolName)
            .font(.system(size: 11.5))
            .foregroundStyle(Color.accentColor)
          Text(L10n.format("H&R Forecast: %@", bucket.localizedTitle))
            .font(.caption.weight(.medium))
          Spacer()
          Button("Clear") {
            appState.clearHitAndRunForecastFilter()
          }
          .buttonStyle(.link)
          .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08))
      }

      if let askState = appState.askPurePTFilterState {
        Divider()
        HStack(spacing: 8) {
          Image(systemName: "sparkles.rectangle.stack")
            .font(.system(size: 11.5))
            .foregroundStyle(Color.accentColor)
            .accessibilityHidden(true)
          Text(
            L10n.format(
              "Ask PurePT: %@ (%lld)",
              askState.title,
              askState.torrentIDs.count
            )
          )
          .font(.caption.weight(.medium))
          .lineLimit(1)
          Spacer()
          Button(L10n.string("Back")) {
            appState.restorePreviousViewFromAskPurePT()
          }
          .buttonStyle(.link)
          .font(.caption)
          Button(L10n.string("Clear")) {
            appState.clearAskPurePTFilter()
          }
          .buttonStyle(.link)
          .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08))
      }

      Divider()

      Group {
        switch appState.connectionState {
        case .connecting where appState.torrents.isEmpty:
          connectingStateView
        case .disconnected(let errorMessage):
          disconnectedStateView(errorMessage: errorMessage)
        default:
          if appState.torrents.isEmpty {
            emptyDaemonStateView
          } else if appState.filteredTorrents.isEmpty {
            emptyFilterStateView
          } else {
            switch appState.torrentViewMode {
            case .cards:
              torrentScrollList
            case .compactTable:
              TorrentTableView { targets in
                torrentContextMenu(forTargets: targets)
              }
            }
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) {
      _ in
      appState.setTorrentContextMenuOpen(true)
    }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
      appState.endCardContextMenu()
    }
    .onAppear {
      installCardMouseMonitor()
    }
    .onDisappear {
      removeCardMouseMonitor()
      appState.setTorrentListHovered(false)
      appState.endCardContextMenu()
    }
  }

  private var listHeaderBar: some View {
    @Bindable var state = appState

    return HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
          if case .tracker = appState.sidebarFilter {
            Image(systemName: "globe")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(.secondary)
          } else if case .category = appState.sidebarFilter {
            Image(systemName: "folder.fill")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(Color.accentColor)
          } else if case .uncategorized = appState.sidebarFilter {
            Image(systemName: "folder")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.secondary)
          } else if case .label(let activeLabel) = appState.sidebarFilter {
            Image(systemName: "tag.fill")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(LabelPalette.tint(for: activeLabel, colorScheme: colorScheme))
          }

          Text(appState.sidebarFilter.title)
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)

          Text("\(appState.filteredTorrents.count)")
            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.07)))

          TorrentSelectionCountPill()
        }

        if appState.connectionState.isConnected {
          Text("\(appState.selectedProfile.name) · \(appState.selectedProfile.displayAddress)")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
      }

      Spacer()

      if appState.errorCount > 0 && appState.sidebarFilter != .status(.errors) {
        Button {
          appState.sidebarFilter = .status(.errors)
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 10.5))
            let errorLabel =
              appState.errorCount == 1
              ? L10n.format("%lld Tracker Error", appState.errorCount)
              : L10n.format("%lld Tracker Errors", appState.errorCount)
            Text(errorLabel)
              .font(.system(size: 11, weight: .semibold).monospacedDigit())
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Capsule().fill(Color.red.opacity(0.14)))
          .foregroundStyle(.red)
        }
        .buttonStyle(.plain)
      }

      // Inline compact search field
      TorrentSearchFieldView()

      if appState.torrentViewMode == .cards {
        Picker("Card Density", selection: $state.cardDensity) {
          ForEach(CardDensity.allCases) { density in
            Image(systemName: density.symbolName)
              .tag(density)
              .help(L10n.format("%@ Cards — %@", density.label, density.subtitle))
              .accessibilityLabel(density.label)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 68)
        .help(L10n.format("Card Density (%@)", appState.cardDensity.label))
        .accessibilityLabel("Card Density")
        .accessibilityValue(appState.cardDensity.label)
      }

      // Sort menu
      Menu {
        ForEach(TorrentSortOption.allCases) { option in
          Button {
            if appState.sortOption == option {
              appState.sortAscending.toggle()
            } else {
              appState.sortOption = option
              appState.sortAscending = option.defaultAscending
            }
          } label: {
            HStack {
              Text(option.localizedTitle)
              if appState.sortOption == option {
                Image(systemName: appState.sortAscending ? "chevron.up" : "chevron.down")
              }
            }
          }
        }

        Divider()

        Button {
          appState.sortAscending.toggle()
        } label: {
          Label(
            appState.sortAscending
              ? L10n.string("Order: Ascending") : L10n.string("Order: Descending"),
            systemImage: appState.sortAscending ? "arrow.up" : "arrow.down"
          )
        }
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "arrow.up.arrow.down")
            .font(.system(size: 11))
          Text(appState.sortOption.localizedTitle)
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(ThemePalette.cardFill(for: colorScheme))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
        )
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }

  private var torrentScrollList: some View {
    let isCompact = appState.cardDensity == .compact

    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: isCompact ? 5 : 8) {
          ForEach(appState.filteredTorrents) { torrent in
            TorrentCardRowContainer(
              torrent: torrent,
              hitAndRunEvaluation: appState.hitAndRunEvaluation(for: torrent),
              selectionState: appState.rowSelectionState(for: torrent.id),
              isContextMenuTargeted: appState.contextMenuHighlightedTorrentID == torrent.id,
              density: appState.cardDensity,
              activeSidebarFilter: appState.sidebarFilter,
              onToggleStartPause: {
                Task { await appState.toggleStartPause(for: torrent) }
              },
              onReannounce: {
                Task { await appState.reannounceTorrent(torrent) }
              },
              onFilterTracker: { host in
                appState.toggleTrackerFilter(host)
              },
              onFilterLabel: { label in
                appState.toggleLabelFilter(label)
              },
              onSelect: {
                appState.selectSingleTorrent(torrent.id)
              }
            )
            .background(CardHitTargetView(torrentID: torrent.id, registry: cardFrameRegistry))
            .id(torrent.id)
            .onTapGesture {
              handleCardTap(for: torrent.id)
            }
            .contextMenu {
              torrentContextMenu(forTargets: appState.contextMenuTargetTorrents(for: torrent))
            }
          }
        }
        .padding(isCompact ? 10 : 14)
      }
      .onChange(of: appState.keyboardScrollRequest) { _, request in
        guard let request else { return }
        withAnimation(MotionPolicy.scrollAnimation(reduceMotion: reduceMotion)) {
          proxy.scrollTo(request.torrentID)
        }
      }
      .onHover { hovering in
        appState.setTorrentListHovered(hovering)
      }
      .onDisappear {
        appState.setTorrentListHovered(false)
      }
    }
  }

  private func handleCardTap(for torrentID: TorrentID) {
    clearStaleTableFirstResponder()
    let snapshot = cardClickTracker.consume(for: torrentID)
    let fallbackEvent = NSApp?.currentEvent
    let fallbackFlags: NSEvent.ModifierFlags
    let fallbackClickCount: Int
    if let fallbackEvent,
      fallbackEvent.type == .leftMouseDown || fallbackEvent.type == .leftMouseUp
        || fallbackEvent.type == .leftMouseDragged
    {
      fallbackFlags = fallbackEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
      fallbackClickCount = max(1, fallbackEvent.clickCount)
    } else {
      fallbackFlags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
      fallbackClickCount = 1
    }

    let flags = snapshot?.modifierFlags ?? fallbackFlags
    let clickCount = snapshot?.clickCount ?? fallbackClickCount
    let action = CardClickResolver.resolve(
      clickCount: clickCount,
      isCommandPressed: flags.contains(.command),
      isShiftPressed: flags.contains(.shift)
    )
    switch action {
    case .openInspector:
      appState.selectSingleTorrent(torrentID)
      appState.isInspectorPresented = true
    case .updateSelection(let isCommandPressed, let isShiftPressed):
      appState.handleTorrentSelectionClick(
        torrentID: torrentID,
        isCommandPressed: isCommandPressed,
        isShiftPressed: isShiftPressed
      )
    }
  }

  private func clearStaleTableFirstResponder() {
    guard let window = NSApp?.keyWindow, !(window.firstResponder is NSTextView) else {
      return
    }
    if window.firstResponder is NSTableView {
      window.makeFirstResponder(nil)
    }
  }

  @ViewBuilder
  private func torrentContextMenu(forTargets targets: [Torrent]) -> some View {
    if targets.count > 1 {
      let pausedCount = targets.filter { $0.status.isPaused }.count
      let runningCount = targets.count - pausedCount

      if pausedCount > 0 {
        Button {
          Task { await appState.startTorrents(targets) }
        } label: {
          Label(L10n.format("Resume %lld Torrents", pausedCount), systemImage: "play.fill")
        }
      }

      if runningCount > 0 {
        Button {
          Task { await appState.pauseTorrents(targets) }
        } label: {
          Label(L10n.format("Pause %lld Torrents", runningCount), systemImage: "pause.fill")
        }
      }

      Button {
        Task { await appState.reannounceTorrents(targets) }
      } label: {
        Label(
          L10n.format("Reannounce %lld Torrents", targets.count),
          systemImage: "antenna.radiowaves.left.and.right"
        )
      }

      Button {
        Task { await appState.verifyTorrents(targets) }
      } label: {
        Label(L10n.format("Verify %lld Torrents", targets.count), systemImage: "checkmark.seal")
      }

      labelsContextSubmenu(for: targets)

      Button {
        appState.openMoveDataSheet(for: targets)
      } label: {
        Label(
          L10n.format("Move Data for %lld Torrents...", targets.count),
          systemImage: "folder.badge.gearshape"
        )
      }

      Button {
        appState.openBatchTrackerReplaceSheet(for: targets)
      } label: {
        Label("Batch Replace Tracker URL...", systemImage: "arrow.triangle.2.circlepath")
      }

      if appState.backendCapabilities.supportsTorrentBandwidthPriority {
        priorityContextSubmenu(for: targets)
      }
      queueContextSubmenu(for: targets)

      Divider()

      Button {
        appState.isInspectorPresented = true
      } label: {
        Label("Inspect Selection Summary", systemImage: "sidebar.right")
      }

      Button {
        copyToPasteboard(targets.map(\.name).joined(separator: "\n"))
      } label: {
        Label(L10n.format("Copy %lld Titles", targets.count), systemImage: "doc.on.doc")
      }

      Divider()

      Button(role: .destructive) {
        appState.requestRemoveTorrents(targets)
      } label: {
        Label(L10n.format("Remove %lld Torrents...", targets.count), systemImage: "trash")
      }
    } else if let torrent = targets.first {
      Button {
        Task { await appState.toggleStartPause(for: torrent) }
      } label: {
        Label(
          torrent.status.isPaused ? L10n.string("Resume") : L10n.string("Pause"),
          systemImage: torrent.status.isPaused ? "play.fill" : "pause.fill"
        )
      }

      Button {
        Task { await appState.reannounceTorrent(torrent) }
      } label: {
        Label("Reannounce to Tracker", systemImage: "antenna.radiowaves.left.and.right")
      }

      Button {
        Task { await appState.verifyTorrent(torrent) }
      } label: {
        Label("Verify Local Data", systemImage: "checkmark.seal")
      }

      labelsContextSubmenu(for: [torrent])

      Button {
        appState.openMoveDataSheet(for: [torrent])
      } label: {
        Label("Move Data...", systemImage: "folder.badge.gearshape")
      }

      if !torrent.trackerStats.isEmpty {
        Button {
          appState.openBatchTrackerReplaceSheet(for: [torrent])
        } label: {
          Label("Replace Tracker URL...", systemImage: "arrow.triangle.2.circlepath")
        }
      }

      if appState.backendCapabilities.supportsTorrentBandwidthPriority {
        priorityContextSubmenu(for: [torrent])
      }
      queueContextSubmenu(for: [torrent])

      Divider()

      Button {
        appState.selectSingleTorrent(torrent.id)
        appState.isInspectorPresented = true
      } label: {
        Label("Inspect Details", systemImage: "sidebar.right")
      }

      if let rootLocation = appState.resolveTorrentRootLocation(for: torrent) {
        if torrent.isCompleted, let targetURL = rootLocation.targetURL {
          if appState.isIINAInstalled {
            Button {
              Task { await appState.openLocalFileInIINA(targetURL) }
            } label: {
              Label("Open in IINA", systemImage: "play.circle")
            }
          }

          Button {
            Task { await appState.openTorrentRootWithDefaultApp(targetURL) }
          } label: {
            Label("Open with Default App", systemImage: "arrow.up.forward.app")
          }
        }

        Button {
          Task { await appState.revealTorrentInFinder(torrent) }
        } label: {
          Label("Reveal in Finder", systemImage: "folder")
        }
      }

      Button {
        copyToPasteboard(torrent.name)
      } label: {
        Label("Copy Title", systemImage: "doc.on.doc")
      }

      if !torrent.downloadDir.isEmpty {
        Button {
          copyToPasteboard(torrent.downloadDir)
        } label: {
          Label("Copy Save Path", systemImage: "folder.badge.gearshape")
        }
      }

      Divider()

      Button(role: .destructive) {
        appState.requestRemoveTorrent(torrent)
      } label: {
        Label("Remove Torrent...", systemImage: "trash")
      }
    }
  }

  private func labelsContextSubmenu(for targets: [Torrent]) -> some View {
    TorrentLabelsMenuView(targets: targets, titleKey: "Assign Label")
  }

  private func priorityContextSubmenu(for targets: [Torrent]) -> some View {
    Menu {
      ForEach(TorrentBandwidthPriority.allCases.reversed()) { priority in
        let membership = appState.priorityMembership(priority, in: targets)
        Button {
          Task { await appState.setBandwidthPriority(priority, for: targets) }
        } label: {
          switch membership {
          case .all:
            Label(priority.label, systemImage: "checkmark")
          case .partial:
            Label(priority.label, systemImage: "minus")
          case .none:
            Text(priority.label)
          }
        }
      }
    } label: {
      Label("Bandwidth Priority", systemImage: "speedometer")
    }
  }

  private func queueContextSubmenu(for targets: [Torrent]) -> some View {
    Menu {
      ForEach(TorrentQueueAction.allCases) { action in
        Button {
          Task { await appState.moveTorrentsInQueue(targets, action: action) }
        } label: {
          Label(action.label, systemImage: action.symbolName)
        }
      }
    } label: {
      Label("Queue", systemImage: "list.number")
    }
  }

  private var connectingStateView: some View {
    VStack(spacing: 12) {
      ProgressView()
        .controlSize(.regular)
      Text(L10n.format("Connecting to %@...", appState.selectedProfile.name))
        .font(.headline)
      Text(appState.selectedProfile.displayAddress)
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func disconnectedStateView(errorMessage: String) -> some View {
    ScrollView {
      VStack(spacing: 20) {
        VStack(spacing: 10) {
          Image(systemName: "bolt.horizontal.circle")
            .font(.system(size: 42, weight: .light))
            .foregroundStyle(.secondary)

          Text(DaemonBrandingFormatter.disconnectedTitle(engine: appState.selectedProfile.engine))
            .font(.title3.weight(.semibold))

          Text(errorMessage)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)
        }

        HStack(spacing: 10) {
          Button {
            appState.refreshNow()
          } label: {
            Label("Retry Connection", systemImage: "arrow.clockwise")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.large)

          if appState.selectedProfile.isLocalTransmission,
            case .installedNotRunning = appState.localDaemonStatus
          {
            Button {
              Task { await appState.startLocalDaemonViaBrew() }
            } label: {
              if appState.isStartingLocalDaemon {
                ProgressView()
                  .controlSize(.small)
              } else {
                Label("Start Local Daemon", systemImage: "play.fill")
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(appState.isStartingLocalDaemon)
          }

          Button {
            openSettings()
          } label: {
            Label("Server Settings", systemImage: "gearshape")
          }
          .buttonStyle(.bordered)
          .controlSize(.large)

          Button {
            appState.openOnboardingWizard()
          } label: {
            Label(L10n.string("Setup Wizard"), systemImage: "wand.and.stars")
          }
          .buttonStyle(.bordered)
          .controlSize(.large)
        }

        if let backoff = appState.currentBackoffDelay {
          Text(
            L10n.format(
              "Retrying automatically in %.1fs (exponential backoff)...",
              backoff
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        if appState.selectedProfile.isLocalTransmission {
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
              Image(systemName: "terminal")
                .foregroundStyle(.secondary)
              Text("Quick Local Setup (macOS Homebrew)")
                .font(.subheadline.weight(.semibold))
              Spacer()
              Text(appState.localDaemonStatus.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Text(
              L10n.string(
                "PurePT communicates with transmission-daemon on 127.0.0.1:9091 for 100% "
                  + "tracker whitelist compliance. Run this in Terminal:"
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
              Text(DaemonManager.installCommand)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.primary)

              Spacer()

              Button {
                copyToPasteboard(DaemonManager.installCommand)
                copiedInstallCommand = true
                Task {
                  try? await Task.sleep(nanoseconds: 2_000_000_000)
                  copiedInstallCommand = false
                }
              } label: {
                Label(
                  copiedInstallCommand ? L10n.string("Copied") : L10n.string("Copy"),
                  systemImage: copiedInstallCommand ? "checkmark" : "doc.on.doc"
                )
                .font(.caption.weight(.medium))
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .accessibilityLabel(L10n.string("Copy Homebrew install command"))
            }
            .padding(10)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
            )
          }
          .padding(16)
          .frame(maxWidth: 560)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(ThemePalette.cardFill(for: colorScheme))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
          )
        }
      }
      .padding(32)
      .frame(maxWidth: .infinity)
    }
  }

  private var emptyDaemonStateView: some View {
    VStack(spacing: 14) {
      Image(systemName: "arrow.down.doc")
        .font(.system(size: 38, weight: .light))
        .foregroundStyle(.secondary)

      Text("No Torrents Yet")
        .font(.title3.weight(.semibold))

      Text("Drop a .torrent file onto this window or click Add Torrent (⌘O) to get started.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 380)

      Button {
        appState.openAddTorrentSheet()
      } label: {
        Label("Add Torrent...", systemImage: "plus")
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .padding(.top, 4)
    }
    .padding(32)
  }

  private var emptyFilterStateView: some View {
    VStack(spacing: 12) {
      Image(systemName: "line.3.horizontal.decrease.circle")
        .font(.system(size: 34, weight: .light))
        .foregroundStyle(.secondary)

      Text("No Matching Torrents")
        .font(.headline)

      Text("Try clearing your search query or switching filter categories.")
        .font(.callout)
        .foregroundStyle(.secondary)

      Button("Show All Torrents") {
        appState.clearHitAndRunForecastFilter()
        appState.searchQuery = ""
        appState.sidebarFilter = .status(.all)
      }
      .buttonStyle(.bordered)
    }
    .padding(32)
  }

  private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  private func installCardMouseMonitor() {
    guard cardMouseMonitor == nil else { return }
    cardMouseMonitor = NSEvent.addLocalMonitorForEvents(
      matching: [.rightMouseDown, .leftMouseDown]
    ) { event in
      guard appState.torrentViewMode == .cards,
        !appState.isAnyModalSheetPresented,
        let eventWindow = event.window,
        !eventWindow.isSheet
      else {
        return event
      }
      let isContextClick =
        event.type == .rightMouseDown
        || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
      if isContextClick {
        if let torrentID = cardFrameRegistry.torrentID(
          at: event.locationInWindow,
          in: eventWindow
        ) {
          appState.prepareCardContextMenu(for: torrentID)
        }
        return event
      }
      if event.type == .leftMouseDown,
        let torrentID = cardFrameRegistry.torrentID(
          at: event.locationInWindow,
          in: eventWindow
        )
      {
        cardClickTracker.record(
          CardClickSnapshot(
            torrentID: torrentID,
            clickCount: max(1, event.clickCount),
            modifierFlags: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
            timestamp: event.timestamp
          )
        )
      }
      return event
    }
  }

  private func removeCardMouseMonitor() {
    if let monitor = cardMouseMonitor {
      NSEvent.removeMonitor(monitor)
      cardMouseMonitor = nil
    }
  }
}

@MainActor
private final class CardFrameRegistry {
  private final class WeakBox {
    weak var view: NSView?
    var torrentID: TorrentID

    init(view: NSView, torrentID: TorrentID) {
      self.view = view
      self.torrentID = torrentID
    }
  }

  private var entries: [ObjectIdentifier: WeakBox] = [:]

  func register(view: NSView, torrentID: TorrentID) {
    let key = ObjectIdentifier(view)
    if let existing = entries[key] {
      existing.torrentID = torrentID
    } else {
      entries[key] = WeakBox(view: view, torrentID: torrentID)
    }
  }

  func unregister(view: NSView) {
    entries.removeValue(forKey: ObjectIdentifier(view))
  }

  func torrentID(at windowPoint: NSPoint, in window: NSWindow) -> TorrentID? {
    var staleKeys: [ObjectIdentifier] = []
    defer {
      for key in staleKeys {
        entries.removeValue(forKey: key)
      }
    }

    for (key, box) in entries {
      guard let view = box.view else {
        staleKeys.append(key)
        continue
      }
      guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
      let visibleRect = view.visibleRect
      guard !visibleRect.isEmpty else { continue }
      let localPoint = view.convert(windowPoint, from: nil)
      if visibleRect.contains(localPoint) {
        return box.torrentID
      }
    }
    return nil
  }
}

private struct CardHitTargetView: NSViewRepresentable {
  let torrentID: TorrentID
  let registry: CardFrameRegistry

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    registry.register(view: view, torrentID: torrentID)
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    registry.register(view: nsView, torrentID: torrentID)
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
    // Cleanup happens naturally via weak reference or stale pruning.
  }
}
