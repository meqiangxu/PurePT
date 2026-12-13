import AppKit
import SwiftUI

@MainActor
final class PurePTAppDelegate: NSObject, NSApplicationDelegate {
  private static weak var boundAppState: AppState?
  private static var boundLaunchConfig: AppLaunchConfiguration?

  var onOpenURLs: (([URL]) -> Void)?
  var onWillTerminate: (@MainActor () -> Void)?
  private var isHeadlessBackgroundSession = false
  private var receivedOpenURLs = false

  static func bindAppState(_ appState: AppState, launchConfig: AppLaunchConfiguration) {
    boundAppState = appState
    boundLaunchConfig = launchConfig
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let launchConfig = Self.boundLaunchConfig ?? AppLaunchConfiguration.from()
    if launchConfig.isSmokeTest {
      NSApp.setActivationPolicy(.regular)
      NSApp.appearance = nil
      return
    }

    L10n.setLanguageMode(AppLanguageMode.loadPersisted(from: .standard))

    let isAppBundle = Bundle.main.bundleURL.pathExtension == "app"
    let launchIsDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
    let activationPolicy = NSApp.activationPolicy()
    let isAppActive = NSApp.isActive

    if AppLaunchConfiguration.isHeadlessBackgroundLaunch(
      isAppBundle: isAppBundle,
      isSmokeTest: false,
      activationPolicy: activationPolicy,
      launchIsDefault: launchIsDefault,
      isAppActive: isAppActive,
      hasPendingOpenURLs: receivedOpenURLs
    ) {
      isHeadlessBackgroundSession = true
      for window in NSApp.windows where window.canBecomeMain {
        window.orderOut(nil)
      }
      return
    }

    if AppLaunchConfiguration.shouldSetRegularActivationPolicyOnLaunch(
      isAppBundle: isAppBundle,
      isSmokeTest: false,
      activationPolicy: activationPolicy,
      launchIsDefault: launchIsDefault,
      isAppActive: isAppActive,
      hasPendingOpenURLs: receivedOpenURLs
    ) {
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.appearance = AppAppearanceMode.loadPersisted(from: .standard).nsAppearance
    Self.boundAppState?.activateInteractiveSessionIfNeeded()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    receivedOpenURLs = true
    promoteToInteractiveGUIIfNeeded()
    if let onOpenURLs {
      onOpenURLs(urls)
    } else if let appState = Self.boundAppState {
      for url in urls {
        appState.handleIncomingURL(url)
      }
    }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    promoteToInteractiveGUIIfNeeded()
    return true
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    promoteToInteractiveGUIIfNeeded()
  }

  func applicationWillTerminate(_ notification: Notification) {
    onWillTerminate?()
  }

  func handleIncomingURL(_ url: URL, fallbackAppState: AppState? = nil) {
    receivedOpenURLs = true
    promoteToInteractiveGUIIfNeeded()
    (Self.boundAppState ?? fallbackAppState)?.handleIncomingURL(url)
  }

  func promoteToInteractiveGUIIfNeeded() {
    guard isHeadlessBackgroundSession else { return }
    isHeadlessBackgroundSession = false
    if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.appearance = AppAppearanceMode.loadPersisted(from: .standard).nsAppearance
    Self.boundAppState?.activateInteractiveSessionIfNeeded()
    for window in NSApp.windows where window.canBecomeMain {
      window.makeKeyAndOrderFront(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
  }
}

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
    WindowGroup("PurePT", id: "main") {
      ContentView()
        .id(appState.languageMode)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .onAppear {
          if appState.isInteractiveSessionActive {
            appState.syncAppearance()
          }
          appDelegate.onOpenURLs = { urls in
            Task { @MainActor in
              for url in urls {
                appState.handleIncomingURL(url)
              }
            }
          }
          appDelegate.onWillTerminate = {
            appState.resetDockTile()
          }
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
        .disabled(appState.updateCheckState == .checking)
      }

      CommandGroup(replacing: .newItem) {
        Button("Add Torrent...") {
          appState.openAddTorrentSheet()
        }
        .keyboardShortcut("o", modifiers: .command)
      }

      CommandGroup(after: .textEditing) {
        Button("Search Torrents") {
          appState.requestSearchFieldFocus()
        }
        .keyboardShortcut("f", modifiers: .command)
        .disabled(appState.isAnyModalSheetPresented)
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

      CommandMenu("Torrent") {
        let isModalSheetActive = appState.isAnyModalSheetPresented
        let selected = appState.selectedTorrents
        let hasSelection = !selected.isEmpty
        let allSelectedPaused = hasSelection && selected.allSatisfy { $0.status.isPaused }

        Button(
          allSelectedPaused
            ? L10n.string("Resume Selected")
            : L10n.string("Pause Selected")
        ) {
          Task { await appState.toggleStartPauseSelected() }
        }
        .keyboardShortcut("p", modifiers: .command)
        .disabled(!hasSelection || isModalSheetActive)

        Button("Reannounce to Tracker") {
          Task { await appState.reannounceTorrents(selected) }
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(!hasSelection || isModalSheetActive)

        Button("Verify Local Data") {
          Task { await appState.verifyTorrents(selected) }
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        .disabled(!hasSelection || isModalSheetActive)

        Button("Assign Labels...") {
          appState.openLabelEditor(for: selected)
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(!hasSelection || isModalSheetActive || !appState.supportsLabels)

        Button("Move Data...") {
          appState.openMoveDataSheet(for: selected)
        }
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .disabled(!hasSelection || isModalSheetActive)

        Menu("Bandwidth Priority") {
          ForEach(TorrentBandwidthPriority.allCases.reversed()) { priority in
            Button(priority.label) {
              Task { await appState.setBandwidthPriority(priority, for: selected) }
            }
          }
        }
        .disabled(!hasSelection || isModalSheetActive)

        Menu("Queue") {
          ForEach(TorrentQueueAction.allCases) { action in
            Button(action.label) {
              Task { await appState.moveTorrentsInQueue(selected, action: action) }
            }
          }
        }
        .disabled(!hasSelection || isModalSheetActive)

        Button("Remove Selected...") {
          appState.requestRemoveTorrents(selected)
        }
        .keyboardShortcut(.delete, modifiers: .command)
        .disabled(!hasSelection || isModalSheetActive)

        Divider()

        Button("Select All in Current View") {
          appState.selectAllFilteredTorrents()
        }
        .disabled(appState.filteredTorrents.isEmpty || isModalSheetActive)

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

        Button("Request a Feature...") {
          appState.openFeedbackSheet(kind: .featureRequest)
        }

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
    }
    .menuBarExtraStyle(.window)
  }
}
