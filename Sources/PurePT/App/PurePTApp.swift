import AppKit
import PurePTCore
import SwiftUI

@main
struct PurePTApp: App {
  @NSApplicationDelegateAdaptor(PurePTAppDelegate.self) private var appDelegate
  @State private var appState: AppState

  init() {
    let launchConfig = AppLaunchConfiguration.from()
    let state = AppState.makeForLaunch(deferInteractiveStartup: !launchConfig.isSmokeTest)
    _appState = State(initialValue: state)
    PurePTAppDelegate.bindAppState(state, launchConfig: launchConfig)
    if !launchConfig.isSmokeTest {
      PurePTIntentLiveBridge.shared.register(state)
      PurePTAppShortcuts.updateAppShortcutParameters()
    }
  }

  var body: some Scene {
    Window("PurePT", id: "main") {
      ContentView()
        .id(appState.languageMode)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .onAppear {
          if appState.isInteractiveSessionActive {
            appState.syncAppearance()
          }
          configureAppDelegateHandlers()
        }
        .onOpenURL { url in
          appDelegate.handleIncomingURL(url, fallbackAppState: appState)
        }
    }
    .defaultSize(width: 1080, height: 680)
    .commands {
      CommandGroup(after: .appInfo) {
        Button("Check for Updates...") {
          Task { await appState.checkForUpdates(presentSheet: true) }
        }
        .disabled(!appState.canCheckForUpdates)
      }

      CommandGroup(replacing: .newItem) {
        Button("Create Torrent...") {
          appState.openCreateTorrentSheet()
        }
        .keyboardShortcut("n", modifiers: .command)
        .disabled(appState.isAnyModalSheetPresented)

        Button("Add Torrent...") {
          appState.openAddTorrentSheet()
        }
        .keyboardShortcut("o", modifiers: .command)
        .disabled(appState.isAnyModalSheetPresented)
      }

      CommandGroup(after: .textEditing) {
        Button("Search Torrents") {
          appState.requestSearchFieldFocus()
        }
        .keyboardShortcut("f", modifiers: .command)
        .disabled(appState.isAnyModalSheetPresented)

        Button("Quick Switcher...") {
          appState.toggleQuickSwitcher()
        }
        .keyboardShortcut("k", modifiers: .command)
        .disabled(appState.isAnyModalSheetPresented && !appState.isQuickSwitcherPresented)

        Button(L10n.string("Ask PurePT...")) {
          appState.toggleAskPurePTSheet()
        }
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .disabled(appState.isAnyModalSheetPresented && !appState.isAskPurePTSheetPresented)

        Button(L10n.string("Operation History...")) {
          appState.openBatchHistorySheet()
        }
        .disabled(appState.isAnyModalSheetPresented && !appState.isBatchHistorySheetPresented)
      }

      CommandGroup(after: .sidebar) {
        Button(
          appState.isInspectorPresented
            ? L10n.string("Hide Inspector")
            : L10n.string("Show Inspector")
        ) {
          appState.isInspectorPresented.toggle()
        }
        .keyboardShortcut("i", modifiers: .command)

        Divider()

        Button("Cards View") {
          appState.torrentViewMode = .cards
        }
        .keyboardShortcut("1", modifiers: .command)

        Button("Compact Table View") {
          appState.torrentViewMode = .compactTable
        }
        .keyboardShortcut("2", modifiers: .command)

        Toggle(
          "Compact Card Density",
          isOn: Binding(
            get: { appState.cardDensity == .compact },
            set: { appState.cardDensity = $0 ? .compact : .comfortable }
          )
        )
        .disabled(appState.torrentViewMode != .cards)

        Button("Reset Table Columns") {
          appState.resetTableColumnCustomization()
        }

        Divider()

        Menu("Appearance") {
          Picker(
            "Appearance",
            selection: Binding(
              get: { appState.appearanceMode },
              set: { appState.appearanceMode = $0 }
            )
          ) {
            ForEach(AppAppearanceMode.allCases) { mode in
              Label(mode.label, systemImage: mode.symbolName).tag(mode)
            }
          }
          .pickerStyle(.inline)
          .labelsHidden()
        }
      }

      TorrentMenuCommands(appState: appState)

      CommandGroup(replacing: .help) {
        Button("Keyboard Shortcuts") {
          appState.toggleKeyboardShortcutsSheet()
        }
        .keyboardShortcut("/", modifiers: .command)
        .disabled(appState.isAnyModalSheetPresented && !appState.isKeyboardShortcutsPresented)

        Divider()

        Button("Report a Bug...") {
          appState.openFeedbackSheet(kind: .bugReport)
        }
        .disabled(appState.isAnyModalSheetPresented && appState.feedbackSheetKind == nil)

        Button("Request a Feature...") {
          appState.openFeedbackSheet(kind: .featureRequest)
        }
        .disabled(appState.isAnyModalSheetPresented && appState.feedbackSheetKind == nil)

        Divider()

        Button("Copy Sanitized Diagnostics") {
          appState.copySanitizedDiagnostics()
        }
      }
    }

    Settings {
      SettingsView()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .onAppear {
          if appState.isInteractiveSessionActive {
            appState.syncAppearance()
          }
        }
    }

    Window("Seeding Statistics", id: "statistics") {
      SeedingStatisticsView()
        .id(appState.languageMode)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .onAppear {
          if appState.isInteractiveSessionActive {
            appState.syncAppearance()
          }
        }
    }
    .defaultSize(width: 860, height: 640)
    .keyboardShortcut("s", modifiers: [.command, .shift])

    MenuBarExtra {
      MenuBarView()
        .id(appState.languageMode)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    } label: {
      MenuBarLabelView()
        .id(appState.languageMode)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .onAppear {
          configureAppDelegateHandlers()
        }
    }
    .menuBarExtraStyle(.window)
  }

  @MainActor
  private func configureAppDelegateHandlers() {
    appDelegate.onOpenURLs = { urls in
      appState.handleIncomingURLs(urls)
    }
    appDelegate.onWillTerminate = {
      appState.flushTransferHistory()
      appState.resetDockTile()
    }
    appDelegate.onReopen = {
      if !appState.isMainWindowOpen {
        appState.requestMainWindowFocus()
      }
    }
  }
}

/// Isolated Torrent menu commands that observe only value-checked structural summaries,
/// preventing 1–2s speed poll ticks from invalidating the root `Scene` body.
private struct TorrentMenuCommands: Commands {
  let appState: AppState

  var body: some Commands {
    CommandMenu("Torrent") {
      let isModalSheetActive = appState.isAnyModalSheetPresented
      let isFleetOverview = appState.isFleetOverviewActive
      let hasSelection = appState.hasSelectedTorrents
      let isSelectionActionDisabled = !hasSelection || isModalSheetActive || isFleetOverview
      let allSelectedPaused = appState.allSelectedTorrentsPaused

      Button(
        allSelectedPaused
          ? L10n.string("Resume Selected")
          : L10n.string("Pause Selected")
      ) {
        Task { await appState.toggleStartPauseSelected() }
      }
      .keyboardShortcut("p", modifiers: .command)
      .disabled(isSelectionActionDisabled)

      Button("Reannounce to Tracker") {
        let targets = appState.selectedTorrents
        Task { await appState.reannounceTorrents(targets) }
      }
      .keyboardShortcut("r", modifiers: [.command, .shift])
      .disabled(isSelectionActionDisabled)

      Button("Verify Local Data") {
        let targets = appState.selectedTorrents
        Task { await appState.verifyTorrents(targets) }
      }
      .keyboardShortcut("v", modifiers: [.command, .shift])
      .disabled(isSelectionActionDisabled)

      Button("Assign Labels...") {
        appState.openLabelEditor(for: appState.selectedTorrents)
      }
      .keyboardShortcut("l", modifiers: [.command, .shift])
      .disabled(isSelectionActionDisabled || !appState.supportsLabels)

      Button("Move Data...") {
        appState.openMoveDataSheet(for: appState.selectedTorrents)
      }
      .keyboardShortcut("m", modifiers: [.command, .shift])
      .disabled(isSelectionActionDisabled)

      Button("Batch Replace Tracker URL...") {
        appState.openBatchTrackerReplaceSheet(for: appState.selectedTorrents)
      }
      .disabled(isSelectionActionDisabled)

      Menu("Bandwidth Priority") {
        ForEach(TorrentBandwidthPriority.allCases.reversed()) { priority in
          Button(priority.label) {
            let targets = appState.selectedTorrents
            Task { await appState.setBandwidthPriority(priority, for: targets) }
          }
        }
      }
      .disabled(
        isSelectionActionDisabled
          || !appState.backendCapabilities.supportsTorrentBandwidthPriority
      )

      Menu("Queue") {
        ForEach(TorrentQueueAction.allCases) { action in
          Button(action.label) {
            let targets = appState.selectedTorrents
            Task { await appState.moveTorrentsInQueue(targets, action: action) }
          }
        }
      }
      .disabled(isSelectionActionDisabled)

      Button("Remove Selected...") {
        appState.requestRemoveTorrents(appState.selectedTorrents)
      }
      .keyboardShortcut(.delete, modifiers: .command)
      .disabled(isSelectionActionDisabled)

      Divider()

      Button("Disk Reclaimer...") {
        appState.openDiskReclaimerSheet()
      }
      .disabled(
        isModalSheetActive
          || (!appState.connectionState.isConnected && !appState.hasAnyTorrents)
      )

      Button("RSS Watcher...") {
        appState.openRSSManagerSheet()
      }
      .disabled(isModalSheetActive)

      Divider()

      Button("Select All in Current View") {
        appState.selectAllFilteredTorrents()
      }
      .disabled(!appState.hasFilteredTorrents || isModalSheetActive || isFleetOverview)

      Button("Deselect All") {
        appState.clearSelection()
      }
      .disabled(!hasSelection)

      Divider()

      Button("Resume All") {
        Task { await appState.startAllTorrents() }
      }
      .disabled(!appState.connectionState.isConnected || isModalSheetActive)

      Button("Pause All") {
        Task { await appState.pauseAllTorrents() }
      }
      .disabled(!appState.connectionState.isConnected || isModalSheetActive)

      Button(
        appState.isTurtleModeEnabled
          ? L10n.string("Disable Turtle Mode (Alt-Speed)")
          : L10n.string("Enable Turtle Mode (Alt-Speed)")
      ) {
        Task { await appState.toggleTurtleMode() }
      }
      .keyboardShortcut("t", modifiers: [.command, .shift])
      .disabled(!appState.connectionState.isConnected || appState.isUpdatingGlobalBandwidth)

      Divider()

      Button("Refresh Now") {
        appState.refreshNow()
      }
      .keyboardShortcut("r", modifiers: .command)
    }
  }
}
