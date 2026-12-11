import AppKit
import SwiftUI

final class PurePTAppDelegate: NSObject, NSApplicationDelegate {
  var onOpenURLs: (([URL]) -> Void)?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    onOpenURLs?(urls)
  }
}

@main
struct PurePTApp: App {
  @NSApplicationDelegateAdaptor(PurePTAppDelegate.self) private var appDelegate
  @State private var appState = AppState()

  var body: some Scene {
    WindowGroup("PurePT", id: "main") {
      ContentView()
        .environment(appState)
        .onAppear {
          appDelegate.onOpenURLs = { urls in
            Task { @MainActor in
              for url in urls {
                appState.handleIncomingURL(url)
              }
            }
          }
        }
        .onOpenURL { url in
          appState.handleIncomingURL(url)
        }
    }
    .defaultSize(width: 1080, height: 680)
    .commands {
      CommandGroup(replacing: .newItem) {
        Button("Add Torrent...") {
          appState.openAddTorrentSheet()
        }
        .keyboardShortcut("o", modifiers: .command)
      }

      CommandGroup(after: .sidebar) {
        Button(appState.isInspectorPresented ? "Hide Inspector" : "Show Inspector") {
          appState.isInspectorPresented.toggle()
        }
        .keyboardShortcut("i", modifiers: .command)
      }

      CommandMenu("Torrent") {
        let isModalSheetActive =
          appState.pendingPauseConfirmation != nil || appState.torrentPendingRemoval != nil

        Button(
          appState.selectedTorrent?.status.isPaused == true ? "Resume Selected" : "Pause Selected"
        ) {
          Task { await appState.toggleStartPauseSelected() }
        }
        .keyboardShortcut("p", modifiers: .command)
        .disabled(appState.selectedTorrent == nil || isModalSheetActive)

        Button("Reannounce to Tracker") {
          if let selected = appState.selectedTorrent {
            Task { await appState.reannounceTorrent(selected) }
          }
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(appState.selectedTorrent == nil)

        Button("Verify Local Data") {
          if let selected = appState.selectedTorrent {
            Task { await appState.verifyTorrent(selected) }
          }
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        .disabled(appState.selectedTorrent == nil)

        Button("Remove Selected...") {
          if let selected = appState.selectedTorrent {
            appState.requestRemoveTorrent(selected)
          }
        }
        .keyboardShortcut(.delete, modifiers: .command)
        .disabled(appState.selectedTorrent == nil || isModalSheetActive)

        Divider()

        Button("Resume All") {
          Task { await appState.startAllTorrents() }
        }
        .disabled(!appState.connectionState.isConnected || isModalSheetActive)

        Button("Pause All") {
          Task { await appState.pauseAllTorrents() }
        }
        .disabled(!appState.connectionState.isConnected || isModalSheetActive)

        Divider()

        Button("Refresh Now") {
          appState.refreshNow()
        }
        .keyboardShortcut("r", modifiers: .command)
      }
    }

    Settings {
      SettingsView()
        .environment(appState)
    }

    MenuBarExtra {
      MenuBarView()
        .environment(appState)
    } label: {
      MenuBarLabelView()
        .environment(appState)
    }
    .menuBarExtraStyle(.window)
  }
}
