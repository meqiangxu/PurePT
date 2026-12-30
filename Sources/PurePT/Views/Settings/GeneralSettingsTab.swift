import AppKit
import PurePTCore
import SwiftUI

struct GeneralSettingsTab: View {
  @Environment(AppState.self) private var appState
  @Environment(\.openWindow) private var openWindow

  @State private var settingsFeedbackKind: FeedbackReportKind?
  @State private var didCopyDiagnostics: Bool = false
  @State private var copyDiagnosticsErrorMessage: String?
  @State private var copyFeedbackResetTask: Task<Void, Never>?

  private let intervals: [Double] = [1.0, 1.5, 2.0, 3.0, 5.0]

  var body: some View {
    @Bindable var state = appState

    Form {
      Section("Appearance") {
        Picker("Appearance", selection: $state.appearanceMode) {
          ForEach(AppAppearanceMode.allCases) { mode in
            Label(mode.label, systemImage: mode.symbolName).tag(mode)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel(L10n.string("Appearance Mode"))

        Text(appState.appearanceMode.subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Section("Language") {
        Picker("Language", selection: $state.languageMode) {
          ForEach(AppLanguageMode.allCases) { mode in
            Text(mode.label).tag(mode)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel(L10n.string("Language"))

        Text(appState.languageMode.subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)

        Text(
          "Applies immediately to PurePT windows. System menu bar items update on next launch."
        )
        .font(.caption2)
        .foregroundStyle(.tertiary)
      }

      Section("Polling & Performance") {
        Picker("Refresh Interval", selection: $state.pollingInterval) {
          ForEach(intervals, id: \.self) { value in
            Text(
              value == 1.5
                ? L10n.string("1.5 seconds (Default)")
                : L10n.format("%@ seconds", String(format: "%.1f", value))
            )
            .tag(value)
          }
        }

        Toggle(
          "Pause polling when PurePT is in the background", isOn: $state.pausePollingInBackground)

        Picker(
          "Fleet Polling Interval",
          selection: Binding(
            get: { appState.fleetPollingInterval },
            set: { appState.fleetPollingInterval = $0 }
          )
        ) {
          Text("5s").tag(5.0)
          Text("12s (Default)").tag(12.0)
          Text("30s").tag(30.0)
          Text("60s").tag(60.0)
        }
      }

      Section("Menu Bar & Charts") {
        Picker("Menu Bar Style", selection: $state.menuBarDisplayMode) {
          ForEach(MenuBarDisplayMode.allCases) { mode in
            Text(mode.label).tag(mode)
          }
        }

        Text(appState.menuBarDisplayMode.subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)

        Toggle(
          "Show throughput sparkline in sidebar footer",
          isOn: $state.isSidebarSparklineExpanded
        )
      }

      Section("Torrent List & Dock Icon") {
        Picker("List View Mode", selection: $state.torrentViewMode) {
          ForEach(TorrentViewMode.allCases) { mode in
            Text(mode.label).tag(mode)
          }
        }

        Picker("Card Density", selection: $state.cardDensity) {
          ForEach(CardDensity.allCases) { density in
            Text(density.label).tag(density)
          }
        }

        Picker("Dock Icon Badge", selection: $state.dockBadgeMode) {
          ForEach(DockBadgeMode.allCases) { mode in
            Text(mode.label).tag(mode)
          }
        }

        Text(appState.dockBadgeMode.subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)

        HStack {
          Text("Table Columns")
          Spacer()
          Button("Reset Table Column Layout") {
            appState.resetTableColumnCustomization()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }

      Section("Safety") {
        Toggle("Confirm before removing torrents", isOn: $state.confirmBeforeDelete)
      }

      Section(L10n.string("Operation History")) {
        HStack {
          Text(
            L10n.format(
              "%lld records retained",
              appState.batchOperationRecords.count
            )
          )
          .font(.callout)
          Spacer()
          if appState.pendingBatchReconciliationCount > 0 {
            Text(
              L10n.format(
                "%lld pending",
                appState.pendingBatchReconciliationCount
              )
            )
            .font(.caption)
            .foregroundStyle(.orange)
          }
          Button(L10n.string("Open History…")) {
            appState.openBatchHistorySheet()
          }
          .controlSize(.small)
        }

        Picker(
          L10n.string("Max Entries"),
          selection: Binding(
            get: { appState.batchHistoryRetention.maxRecords },
            set: { newValue in
              var policy = appState.batchHistoryRetention
              policy.maxRecords = newValue
              appState.updateBatchHistoryRetention(policy)
            }
          )
        ) {
          Text(L10n.format("%lld entries", 50)).tag(50)
          Text(L10n.format("%lld entries", 200)).tag(200)
          Text(L10n.format("%lld entries", 500)).tag(500)
          Text(L10n.format("%lld entries", 1_000)).tag(1_000)
        }

        Picker(
          L10n.string("Keep For"),
          selection: Binding(
            get: { appState.batchHistoryRetention.maxAgeDays },
            set: { newValue in
              var policy = appState.batchHistoryRetention
              policy.maxAgeDays = newValue
              appState.updateBatchHistoryRetention(policy)
            }
          )
        ) {
          Text(L10n.format("%lld days", 7)).tag(7)
          Text(L10n.format("%lld days", 30)).tag(30)
          Text(L10n.format("%lld days", 90)).tag(90)
          Text(L10n.format("%lld days", 365)).tag(365)
        }

        Text(
          L10n.string(
            "Bounded local log of batch outcomes. Raw RPC data, paths, URLs, tokens, "
              + "credentials, and torrent names are excluded."
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }

      BackupSettingsSection()

      Section("Startup & Setup") {
        Toggle(
          "Launch PurePT at Login",
          isOn: Binding(
            get: { appState.isLaunchAtLoginEnabled },
            set: { enabled in appState.setLaunchAtLogin(enabled) }
          )
        )
        .disabled(appState.launchAtLoginStatus == .unavailable)

        Text(appState.launchAtLoginStatus.summary)
          .font(.caption)
          .foregroundStyle(.secondary)

        if appState.launchAtLoginStatus == .requiresApproval {
          Button("Open Login Items Settings") {
            appState.openSystemSettingsLoginItems()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        HStack {
          Text("Onboarding")
          Spacer()
          Button("Run Setup Wizard...") {
            appState.openOnboardingWizard()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }

      Section("Watch Folder") {
        Toggle(isOn: $state.watchFolderSettings.isEnabled) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Watch folder for new .torrent files")
              .font(.headline)
            Text(
              L10n.string(
                "Automatically detects newly downloaded .torrent files without re-importing "
                  + "existing files in the folder."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }

        HStack(spacing: 8) {
          TextField("~/Downloads", text: $state.watchFolderSettings.folderPath)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
          Button("Choose...") {
            chooseWatchFolder()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if appState.watchFolderSettings.isEnabled {
          watchFolderStatusRow

          Picker("On New .torrent", selection: $state.watchFolderSettings.importMode) {
            ForEach(WatchFolderImportMode.allCases) { mode in
              Text(mode.label).tag(mode)
            }
          }

          if appState.watchFolderSettings.importMode == .autoAdd {
            if appState.trackerProfilesUnreadable {
              Label(
                ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription,
                systemImage: "exclamationmark.triangle.fill"
              )
              .font(.caption)
              .foregroundStyle(.red)
            }
            let profile = appState.selectedProfile
            HStack(spacing: 8) {
              TextField(
                "Daemon default directory",
                text: Binding(
                  get: { appState.watchFolderSettings.autoAddDirectory(for: profile) },
                  set: { appState.watchFolderSettings.setAutoAddDirectory($0, for: profile) }
                )
              )
              .textFieldStyle(.roundedBorder)
              .font(.system(size: 12, design: .monospaced))

              let suggestions = appState.downloadDirSuggestionsForActiveServer
              if !suggestions.isEmpty {
                Menu("Preset") {
                  DownloadDirectoryMenuContent(
                    suggestions: suggestions,
                    includeDaemonDefaultReset: true,
                    onResetToDefault: {
                      appState.watchFolderSettings.setAutoAddDirectory("", for: profile)
                    }
                  ) { selected in
                    appState.watchFolderSettings.setAutoAddDirectory(
                      selected.path, for: profile, discovered: selected.source == .discovered)
                  }
                }
                .controlSize(.small)
              }

              if appState.selectedProfile.isLocal {
                Button("Browse...") {
                  chooseAutoAddDirectory()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
            }

            Toggle(
              "Auto-add torrents in paused state",
              isOn: $state.watchFolderSettings.autoAddPaused
            )
          }

          Toggle(
            "Move imported .torrent files to Trash",
            isOn: $state.watchFolderSettings.moveToTrashAfterImport
          )

          if appState.watchFolderSettings.importMode == .autoAdd,
            !appState.heldWatchImports.isEmpty
          {
            heldWatchImportsSection
          }
        }
      }

      Section("macOS Notifications") {
        Toggle(isOn: $state.notificationSettings.isEnabled) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Enable native macOS notifications")
              .font(.headline)
            Text("Deliver macOS Notification Center alerts for key background torrent events.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        if appState.notificationSettings.isEnabled {
          Toggle(
            "Download Completed",
            isOn: $state.notificationSettings.notifyOnDownloadCompleted
          )
          Toggle(
            "Tracker Error Detected",
            isOn: $state.notificationSettings.notifyOnTrackerError
          )
          Toggle(
            "Daemon Disconnected",
            isOn: $state.notificationSettings.notifyOnDaemonDisconnected
          )
          Toggle(
            "RSS Rule Auto-Added Torrent",
            isOn: $state.notificationSettings.notifyOnRSSAutoAdd
          )
          Toggle(
            "Tracker Ratio & Quota Alerts",
            isOn: $state.notificationSettings.notifyOnQuotaAlert
          )

          notificationAuthorizationRow
        }
      }

      PushNotificationSettingsSection()

      if appState.selectedProfile.isLocalTransmission {
        Section("Local Transmission Daemon") {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(appState.localDaemonStatus.summary)
                .font(.callout)
              Text(DaemonManager.installCommand)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
            Spacer()
            Button("Recheck") {
              Task { await appState.checkLocalDaemonStatus() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
      }

      Section("About & Updates") {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text("PurePT")
              .font(.callout.weight(.medium))
            Text(
              L10n.format(
                "Current version: %@ (build %@)",
                appState.currentAppVersion,
                appState.currentAppBuildNumber
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 60)) { context in
              Text(Formatters.lastCheckedDescription(appState.lastUpdateCheckAt, now: context.date))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          Spacer()
          Button("Check for Updates...") {
            Task { await appState.checkForUpdates(presentSheet: true) }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(!appState.canCheckForUpdates)
        }

        Toggle("Automatically check for updates", isOn: $state.autoCheckForUpdates)

        Picker("Check Frequency", selection: $state.updateCheckFrequency) {
          ForEach(UpdateCheckFrequency.allCases) { frequency in
            Text(frequency.label).tag(frequency)
          }
        }
        .disabled(!appState.autoCheckForUpdates)

        Text(
          appState.isUsingInAppUpdater
            ? L10n.string(
              "Automatic in-app updates with EdDSA signature verification are enabled."
            )
            : L10n.string(
              "Uses GitHub Releases in browser when signed in-app updates are unavailable."
            )
        )
        .font(.caption)
        .foregroundStyle(.secondary)

        if !appState.isUsingInAppUpdater, let skipped = appState.skippedUpdateVersion {
          HStack {
            Text(L10n.format("Skipped version: v%@", skipped))
              .font(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            Button("Clear") {
              appState.clearSkippedUpdateVersion()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          }
        }

        HStack(alignment: .center, spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Feedback & Support")
              .font(.callout.weight(.medium))
            Text("Preview sanitized diagnostics and open a pre-filled GitHub issue.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button(didCopyDiagnostics ? L10n.string("Copied") : L10n.string("Copy Diagnostics")) {
            copyFeedbackResetTask?.cancel()
            if appState.copySanitizedDiagnostics() {
              copyDiagnosticsErrorMessage = nil
              didCopyDiagnostics = true
              copyFeedbackResetTask = Task {
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled else { return }
                didCopyDiagnostics = false
              }
            } else {
              didCopyDiagnostics = false
              copyDiagnosticsErrorMessage = L10n.string(
                "Could not copy diagnostics to the clipboard."
              )
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button("Report Bug / Send Feedback...") {
            settingsFeedbackKind = .bugReport
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if let copyDiagnosticsErrorMessage {
          Label(copyDiagnosticsErrorMessage, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
        }
      }
    }
    .formStyle(.grouped)
    .onChange(of: appState.selectedProfileID) { _, _ in
      copyFeedbackResetTask?.cancel()
      didCopyDiagnostics = false
      copyDiagnosticsErrorMessage = nil
    }
    .onDisappear {
      copyFeedbackResetTask?.cancel()
    }
    .sheet(item: $settingsFeedbackKind) { kind in
      FeedbackReportSheet(initialKind: kind)
        .id(kind)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .onAppear {
      appState.registerMainWindowOpener {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
      }
      Task { await appState.refreshNotificationAuthorizationState() }
    }
  }

  @ViewBuilder
  private var watchFolderStatusRow: some View {
    switch appState.watchFolderStatus {
    case .watching(let path):
      Label(L10n.format("Watching %@", path), systemImage: "checkmark.circle.fill")
        .font(.caption)
        .foregroundStyle(.green)
        .lineLimit(2)
    case .unavailable(let reason):
      HStack(spacing: 8) {
        Label(reason, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.orange)
          .lineLimit(2)
        Spacer()
        Button("Retry") {
          appState.reconcileWatchFolderMonitor(forceRestart: true)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }
    case .inactive:
      EmptyView()
    }
  }

  private var heldWatchImportsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(
          L10n.format("Held watch folder imports (%lld)", appState.heldWatchImports.count),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(.orange)
        Spacer()
        if appState.heldWatchImports.count > 1 {
          Button("Retry All") {
            Task { await appState.retryAllHeldWatchImports() }
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(
            !appState.connectionState.isConnected
              || !appState.heldWatchImports.contains { $0.matches(appState.selectedProfile) }
          )
        }
      }

      ForEach(appState.heldWatchImports) { entry in
        let isRetrying = appState.activeHeldWatchImportIDs.contains(entry.id)
        let matchesActiveServer = entry.matches(appState.selectedProfile)
        VStack(alignment: .leading, spacing: 4) {
          HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              Text(entry.url.lastPathComponent)
                .font(.caption.weight(.medium))
                .lineLimit(1)
              Text(entry.displayReason)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(3)
              if !matchesActiveServer {
                Text(
                  L10n.string(
                    "Switch back to the originating server to retry this held watch folder import."
                  )
                )
                .font(.caption2)
                .foregroundStyle(.orange)
              }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
              Button("Retry") {
                Task { await appState.retryHeldWatchImport(id: entry.id) }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(isRetrying || !appState.connectionState.isConnected || !matchesActiveServer)

              Button("Dismiss") {
                appState.dismissHeldWatchImport(id: entry.id)
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
            }
          }
        }
        .padding(.vertical, 2)
      }
    }
    .padding(.top, 4)
  }

  @ViewBuilder
  private var notificationAuthorizationRow: some View {
    switch appState.notificationAuthorizationState {
    case .authorized:
      Label("Notification permissions granted.", systemImage: "checkmark.circle.fill")
        .font(.caption)
        .foregroundStyle(.green)
    case .denied:
      HStack(spacing: 8) {
        Label(
          "Notifications are blocked in macOS System Settings.",
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
        Spacer()
        Button("Open Settings") {
          openNotificationSystemSettings()
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }
    case .notDetermined:
      HStack(spacing: 8) {
        Text("Notification permission has not been granted yet.")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Button("Allow Notifications") {
          Task { _ = await appState.requestNotificationAuthorization() }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }
    case .unavailable:
      Text("Native notifications require launching the packaged PurePT.app bundle.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func chooseWatchFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L10n.string("Watch Folder")
    if let existingURL = appState.watchFolderSettings.resolvedFolderURL {
      panel.directoryURL = existingURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      appState.watchFolderSettings.folderPath = url.path
    }
  }

  private func chooseAutoAddDirectory() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L10n.string("Choose Folder")
    let profile = appState.selectedProfile
    if let existing = appState.watchFolderSettings.trimmedAutoAddDownloadDir(for: profile),
      let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(existing)
    {
      panel.directoryURL = directoryURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      appState.watchFolderSettings.setAutoAddDirectory(url.path, for: profile, discovered: false)
    }
  }

  private func openNotificationSystemSettings() {
    guard
      let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    else {
      return
    }
    NSWorkspace.shared.open(url)
  }
}
