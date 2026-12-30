import PurePTCore
import SwiftUI
import UIKit

/// Adaptive iPhone and iPad shell supporting single-server setup, appearance/language settings,
/// remote transfer browsing, inline/pushed task inspection, and `PurePTCore` diagnostics.
struct MobileShellView: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  @State private var navigation = MobileShellNavigationState()
  @State private var editorPresentation: ServerEditorPresentation?
  @State private var isAddTorrentPresented = false
  @State private var removalTarget: UUID?
  @State private var inspectorOwner = MobileShellModel.InspectorOwner()

  let model: MobileShellModel

  private var isPad: Bool {
    UIDevice.current.userInterfaceIdiom == .pad
  }

  private var layoutMode: MobileShellLayoutMode {
    MobileShellLayoutMode.resolve(isPad: isPad, horizontalSizeClass: horizontalSizeClass)
  }

  private var sidebarSelectionBinding: Binding<MobileShellSection?> {
    Binding(
      get: { navigation.activeSection },
      set: { newValue in
        if let newValue {
          navigation.selectSection(newValue)
        }
      }
    )
  }

  private var ownedTaskID: TorrentID? {
    model.inspectorOwner === inspectorOwner ? model.inspectedTorrentID : nil
  }

  private var compactTaskBinding: Binding<TorrentID?> {
    Binding(
      get: { layoutMode == .tabs ? ownedTaskID : nil },
      set: { newID in
        if let newID {
          openTask(newID)
        } else {
          // Only dismiss the inspector when popping inside `.tabs`; expanding to `.splitView`
          // tears down the `TabView` and must preserve the inspected task in the detail column.
          guard layoutMode == .tabs else { return }
          closeInspectedTask(in: .tabs)
        }
      }
    )
  }

  var body: some View {
    Group {
      if layoutMode == .splitView {
        splitViewShell
      } else {
        tabViewShell
      }
    }
    .sheet(item: $editorPresentation) { presentation in
      ServerEditorSheet(presentation: presentation, model: model)
    }
    .sheet(
      isPresented: Binding(
        get: { navigation.isPaywallPresented },
        set: { presented in
          if !presented {
            navigation.dismissProUpgrade()
          }
        }
      )
    ) {
      MobileProUpgradeSheet(model: model, triggerFeature: navigation.paywallTriggerFeature)
    }
    .sheet(isPresented: $isAddTorrentPresented) {
      if let saved = model.savedServer {
        AddTorrentSheet(
          profile: saved.profile,
          redactedEndpoint: saved.redactedEndpoint,
          coordinator: model.makeImportCoordinator(),
          onCompleted: { outcome in
            switch outcome {
            case .added, .uncertainAfterConnectionLoss, .unconfirmedUpload:
              Task {
                await model.transferBrowser.refreshNow(forceFullSync: true)
              }
            case .duplicate, .cancelled:
              break
            }
          }
        )
      }
    }
    .confirmationDialog(
      L10n.string("Remove Saved Server?"),
      isPresented: Binding(
        get: { removalTarget != nil },
        set: { if !$0 { removalTarget = nil } }
      ),
      titleVisibility: .visible,
      presenting: removalTarget
    ) { confirmedID in
      Button(L10n.string("Remove Server & Credentials"), role: .destructive) {
        model.removeSavedServer(confirmedID: confirmedID)
      }
      Button(L10n.string("Cancel"), role: .cancel) {}
    } message: { _ in
      Text(
        L10n.string(
          "This removes the saved server configuration and deletes only its stored password from "
            + "this device's Keychain."
        )
      )
    }
    .alert(
      L10n.string("Action Failed"),
      isPresented: Binding(
        get: { model.lastActionError != nil },
        set: { presented in
          if !presented {
            model.clearLastActionError()
          }
        }
      )
    ) {
      Button(L10n.string("Close"), role: .cancel) {
        model.clearLastActionError()
      }
    } message: {
      Text(model.lastActionError ?? "")
    }
    .onChange(of: ownedTaskID) { _, id in
      navigation.selectTask(id)
    }
    .onChange(of: model.transferBrowser.selectedTorrentID) { _, selectedID in
      guard model.taskController.removalConfirmation == nil,
        !model.taskController.didRemoveInspectedTask
      else { return }
      if selectedID == nil && navigation.inspectedTaskID != nil {
        closeInspectedTask(in: layoutMode)
      }
    }
    .onOpenURL { url in
      if let targetSection = model.handleIncomingURL(
        url, navigation: navigation, owner: inspectorOwner)
      {
        navigation.selectSection(targetSection)
        if targetSection == .transfers && !model.taskController.isCommandPending
          && model.inspectedTorrentID == nil
        {
          navigation.clearInspectedTask()
        }
      }
    }
  }

  @ViewBuilder
  private var splitViewShell: some View {
    if navigation.activeSection == .transfers {
      NavigationSplitView(columnVisibility: $navigation.columnVisibility) {
        sidebarList
      } content: {
        transferBrowserContent
      } detail: {
        NavigationStack {
          splitTaskDetailColumn
        }
      }
    } else {
      NavigationSplitView(columnVisibility: $navigation.columnVisibility) {
        sidebarList
      } detail: {
        NavigationStack {
          detailContent(for: navigation.activeSection)
        }
      }
    }
  }

  private var sidebarList: some View {
    List(MobileShellSection.allCases, selection: sidebarSelectionBinding) { section in
      NavigationLink(value: section) {
        Label(section.title, systemImage: section.systemImage)
      }
      .accessibilityLabel(section.title)
      .accessibilityHint(section.accessibilityHint)
    }
    .navigationTitle("PurePT")
  }

  private var tabViewShell: some View {
    TabView(selection: $navigation.activeSection) {
      ForEach(MobileShellSection.allCases) { section in
        NavigationStack {
          if section == .transfers {
            transferBrowserContent
              .navigationDestination(item: compactTaskBinding) { id in
                if id == ownedTaskID {
                  TaskDetailView(
                    controller: model.taskController,
                    presentationStyle: .pushed,
                    onRemovalSheetDismissed: { reconcileRemoval(of: id) }
                  )
                }
              }
          } else {
            detailContent(for: section)
          }
        }
        .tabItem {
          Label(section.title, systemImage: section.systemImage)
        }
        .accessibilityHint(section.accessibilityHint)
        .tag(section)
      }
    }
  }

  @ViewBuilder
  private var splitTaskDetailColumn: some View {
    if let id = navigation.inspectedTaskID, id == ownedTaskID {
      TaskDetailView(
        controller: model.taskController,
        presentationStyle: .inline,
        onRemovalSheetDismissed: { reconcileRemoval(of: id) }
      )
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Done")) {
            closeInspectedTask(in: layoutMode)
          }
          .disabled(model.taskController.isCommandPending)
        }
      }
    } else {
      ContentUnavailableView {
        Label(L10n.string("Select a Transfer"), systemImage: "arrow.up.arrow.down.circle")
      } description: {
        Text(
          L10n.string(
            "Choose a transfer from the list to inspect details, trackers, files, and controls."
          )
        )
      }
      .navigationTitle(L10n.string("Task Details"))
      .navigationBarTitleDisplayMode(.inline)
    }
  }

  private var transferBrowserContent: some View {
    TransferBrowserView(
      browser: model.transferBrowser,
      ptSafeAssessment: model.ptSafeAssessment,
      onAddServer: {
        editorPresentation = .add
      },
      onAddTransfer: {
        isAddTorrentPresented = true
      },
      onOpenServerSettings: {
        navigation.selectSection(.server)
      },
      onOpenSafety: {
        navigation.selectSection(.safety)
      },
      onEnforcePTSafeMode: {
        Task {
          await model.enforcePTSafeModeNow()
        }
      },
      canInspectTask: model.canInspectTask(for: inspectorOwner),
      onInspectTask: { torrentID in
        openTask(torrentID)
      }
    )
  }

  @ViewBuilder
  private func detailContent(for section: MobileShellSection) -> some View {
    switch section {
    case .transfers:
      transferBrowserContent
    case .safety:
      SafetySettingsView(model: model)
    case .server:
      List {
        serverSection
      }
      .navigationTitle(section.title)
    case .settings:
      List {
        mobileProSection
        appearanceSection
        languageSection
        foundationSection
        sanitizedDiagnosticsSection
        resourcesSection
        stubProbeSection
      }
      .navigationTitle(section.title)
    }
  }

  private func openTask(_ torrentID: TorrentID) {
    guard model.inspectTask(torrentID: torrentID, owner: inspectorOwner) else { return }
    navigation.selectTask(torrentID)
  }

  private func reconcileRemoval(of id: TorrentID) {
    if model.shouldCloseAfterRemovalSheet(for: inspectorOwner, taskID: id) {
      closeInspectedTask(in: layoutMode)
    }
  }

  private func closeInspectedTask(in mode: MobileShellLayoutMode) {
    if mode == .tabs {
      navigation.handleCompactDetailDismiss(in: .tabs)
    } else {
      navigation.clearInspectedTask()
    }
    model.dismissInspector(owner: inspectorOwner)
  }

  private var mobileProSection: some View {
    Section {
      LabeledContent(L10n.string("Status")) {
        Label(mobileProStatusLabel, systemImage: mobileProStatusSymbol)
          .foregroundStyle(mobileProStatusColor)
      }

      if case .unavailable = model.proEntitlement.storeAvailability {
        Text(
          L10n.string(
            "App Store unavailable. Any previously verified Pro access remains active offline."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }

      Button {
        navigation.presentProUpgrade()
      } label: {
        Label(
          model.isProUnlocked
            ? L10n.string("View Pro Status") : L10n.string("Upgrade to Pro"),
          systemImage: "sparkles"
        )
      }

      Button {
        Task {
          await model.proEntitlement.restorePurchases()
        }
      } label: {
        HStack(spacing: 8) {
          if model.proEntitlement.isRestoring {
            ProgressView()
          }
          Text(L10n.string("Restore Purchases"))
        }
      }
      .disabled(model.proEntitlement.isRestoring || model.proEntitlement.isPurchasing)

      if model.proEntitlement.feedback.message != nil {
        MobileProFeedbackLabel(feedback: model.proEntitlement.feedback)
      }
    } header: {
      Text(L10n.string("PurePT Mobile Pro"))
    } footer: {
      Text(
        L10n.string(
          "One-time purchase for iPhone and iPad. Single-server management and all PT safety "
            + "features stay free."
        )
      )
    }
  }

  private var mobileProStatusLabel: String {
    switch model.proEntitlement.snapshot.status {
    case .pro:
      return L10n.string("Pro Unlocked")
    case .pendingApproval:
      return L10n.string("Pending Approval")
    case .revoked:
      return L10n.string("Access Revoked")
    case .free:
      return L10n.string("Free")
    }
  }

  private var mobileProStatusSymbol: String {
    switch model.proEntitlement.snapshot.status {
    case .pro:
      return "checkmark.seal.fill"
    case .pendingApproval:
      return "clock.badge.questionmark"
    case .revoked:
      return "exclamationmark.triangle.fill"
    case .free:
      return "person.crop.circle"
    }
  }

  private var mobileProStatusColor: Color {
    switch model.proEntitlement.snapshot.status {
    case .pro:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .pendingApproval, .revoked:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .free:
      return .secondary
    }
  }

  private var appearanceSection: some View {
    Section {
      Picker(
        L10n.string("Appearance"),
        selection: Binding(
          get: { model.appearanceMode },
          set: { model.setAppearanceMode($0) }
        )
      ) {
        ForEach(MobileAppearanceMode.allCases) { mode in
          Label(mode.label, systemImage: mode.symbolName).tag(mode)
        }
      }
      .accessibilityLabel(L10n.string("Appearance Mode"))

      Text(model.appearanceMode.subtitle)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } header: {
      Text(L10n.string("Appearance"))
    }
  }

  private var languageSection: some View {
    Section {
      Picker(
        L10n.string("Language"),
        selection: Binding(
          get: { model.languageMode },
          set: { model.setLanguageMode($0) }
        )
      ) {
        ForEach(AppLanguageMode.allCases) { mode in
          Text(mode.label).tag(mode)
        }
      }
      .accessibilityLabel(L10n.string("Language"))

      Text(mobileLanguageSubtitle(for: model.languageMode))
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } header: {
      Text(L10n.string("Language"))
    }
  }

  @ViewBuilder
  private var serverSection: some View {
    if let storeLoadError = model.storeLoadError {
      Section(L10n.string("Storage Error")) {
        Label(storeLoadError, systemImage: "exclamationmark.triangle.fill")
          .font(.footnote)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
        Button(L10n.string("Retry Loading Server")) {
          model.reloadSavedServer()
        }
      }
    }

    if model.needsFreeServerSelection {
      Section {
        VStack(alignment: .leading, spacing: 6) {
          Label(
            L10n.format(
              "All %lld Saved Servers Preserved",
              model.savedProfiles.count
            ),
            systemImage: "server.rack"
          )
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          Text(
            L10n.string(
              "Mobile Pro is not currently active. Choose one server below to keep using on "
                + "Free, or restore Pro to switch freely without reconfiguring."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)

        ForEach(model.savedProfiles, id: \.profile.id) { entry in
          Button {
            model.selectSavedServer(id: entry.profile.id)
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(entry.profile.name)
                  .font(.subheadline.weight(.medium))
                  .foregroundStyle(.primary)
                Text(entry.redactedEndpoint)
                  .font(.caption2.monospaced())
                  .foregroundStyle(.secondary)
              }
              Spacer()
              if entry.profile.id == model.savedServer?.profile.id {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
              } else {
                Image(systemName: "circle")
                  .foregroundStyle(.secondary)
              }
            }
          }
        }

        Button {
          navigation.presentProUpgrade(for: .multipleServers)
        } label: {
          Label(L10n.string("Upgrade to Pro"), systemImage: "sparkles")
        }
        Button {
          Task {
            await model.proEntitlement.restorePurchases()
          }
        } label: {
          Label(L10n.string("Restore Purchases"), systemImage: "arrow.clockwise")
        }
        .disabled(model.proEntitlement.isRestoring || model.proEntitlement.isPurchasing)

        if model.proEntitlement.feedback.message != nil {
          MobileProFeedbackLabel(feedback: model.proEntitlement.feedback)
        }
      } header: {
        Text(L10n.string("Choose Active Free Server"))
      }
    } else if model.isProUnlocked && model.savedProfiles.count > 1 {
      Section {
        ForEach(model.savedProfiles, id: \.profile.id) { entry in
          Button {
            model.selectSavedServer(id: entry.profile.id)
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(entry.profile.name)
                  .font(.subheadline.weight(.medium))
                  .foregroundStyle(.primary)
                Text(entry.redactedEndpoint)
                  .font(.caption2.monospaced())
                  .foregroundStyle(.secondary)
              }
              Spacer()
              if entry.profile.id == model.savedServer?.profile.id {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
              }
            }
          }
        }
      } header: {
        Text(L10n.string("Saved Servers"))
      }
    }

    if let saved = model.savedServer {
      Section(L10n.string("Connected Server")) {
        LabeledContent(L10n.string("Name"), value: saved.profile.name)
        LabeledContent(L10n.string("Engine"), value: saved.profile.engine.displayName)
        LabeledContent(L10n.string("Endpoint")) {
          Text(saved.redactedEndpoint)
            .font(.caption.monospaced())
            .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
            .textSelection(.enabled)
        }
        LabeledContent(
          L10n.string("Network"),
          value: ServerEndpointScope.classify(host: saved.profile.host).displayLabel
        )
        LabeledContent(
          L10n.string("Username"),
          value: saved.profile.username.isEmpty ? L10n.string("None") : saved.profile.username
        )
        LabeledContent(L10n.string("Keychain")) {
          Label(
            saved.hasStoredPassword
              ? L10n.string("Password Stored") : L10n.string("No Password"),
            systemImage: saved.hasStoredPassword ? "key.fill" : "key"
          )
          .foregroundStyle(
            saved.hasStoredPassword
              ? MobileTheme.successForeground.color(for: colorScheme) : .secondary
          )
        }
        if let warning = saved.credentialLoadWarning {
          Label(warning, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      Section(L10n.string("Connection Status")) {
        Button {
          Task {
            await model.testSavedServerConnection()
          }
        } label: {
          Label(L10n.string("Test Connection"), systemImage: "network")
        }
        .disabled(model.serverTestState == .testing)

        switch model.serverTestState {
        case .idle:
          Text(L10n.string("Tap Test Connection to verify reachability and credentials."))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        case .testing:
          HStack(spacing: 8) {
            ProgressView()
            Text(L10n.string("Testing connection..."))
              .foregroundStyle(.secondary)
          }
        case .succeeded(let summary):
          LabeledContent(L10n.string("Status")) {
            Label(L10n.string("Connected"), systemImage: "checkmark.circle.fill")
              .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
          }
          LabeledContent(L10n.string("Version"), value: summary.daemonVersion)
          LabeledContent(L10n.string("PT Safe")) {
            Label(
              model.ptSafeAssessment.badgeTitle,
              systemImage: model.ptSafeAssessment.symbolName
            )
            .foregroundStyle(ptSafeColor)
          }
          LabeledContent(
            L10n.string("Active Torrents"),
            value: Formatters.count(summary.activeTorrentCount)
          )
        case .failed(let diagnosis):
          ConnectionDiagnosisCard(
            diagnosis: diagnosis,
            onRetry: {
              Task {
                await model.testSavedServerConnection()
              }
            },
            onEditServer: {
              editorPresentation = .edit(saved)
            },
            onEditCredentials: {
              editorPresentation = .edit(saved)
            }
          )
        }
      }

      Section(L10n.string("Manage Server")) {
        Button {
          if navigation.requestProFeature(
            .multipleServers, entitlement: model.proEntitlement.snapshot)
          {
            editorPresentation = .addAdditional
          }
        } label: {
          Label(L10n.string("Add Another Server"), systemImage: "plus.circle")
        }
        Button {
          editorPresentation = .edit(saved)
        } label: {
          Label(L10n.string("Edit Server"), systemImage: "pencil")
        }
        if model.savedProfiles.count == 1 {
          Button {
            editorPresentation = .replace(saved)
          } label: {
            Label(L10n.string("Replace Server"), systemImage: "arrow.triangle.2.circlepath")
          }
        }
        Button(role: .destructive) {
          removalTarget = saved.profile.id
        } label: {
          Label(L10n.string("Remove Server"), systemImage: "trash")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    } else if model.storeLoadError == nil {
      Section(L10n.string("Direct Server Connection")) {
        VStack(alignment: .leading, spacing: 8) {
          Label(L10n.string("No Server Configured"), systemImage: "server.rack")
            .font(.headline)
          Text(
            L10n.string(
              "Connect directly to one Transmission or qBittorrent server over LAN, Tailscale, "
                + "or an HTTPS reverse proxy. No Mac app, account, or iCloud is required."
            )
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          Button {
            editorPresentation = .add
          } label: {
            Label(L10n.string("Add Server"), systemImage: "plus.circle.fill")
          }
          .mobilePrimaryProminentButton()
          .padding(.top, 4)
        }
        .padding(.vertical, 6)
      }
    }
  }

  private var ptSafeColor: Color {
    if model.ptSafeAssessment.isVerified {
      return MobileTheme.successForeground.color(for: colorScheme)
    }
    if model.ptSafeAssessment.isUnsafe {
      return MobileTheme.warningForeground.color(for: colorScheme)
    }
    return .secondary
  }

  private var foundationSection: some View {
    Section(L10n.string("Diagnostics")) {
      LabeledContent(L10n.string("Version"), value: model.appVersion)
      LabeledContent(L10n.string("Platform"), value: model.operatingSystemName)
      LabeledContent(L10n.string("PT Safe Mode")) {
        Label(
          model.ptSafeModeEnabled ? L10n.string("Enabled") : L10n.string("Disabled"),
          systemImage: model.ptSafeModeEnabled ? "lock.shield.fill" : "exclamationmark.shield"
        )
        .foregroundStyle(
          model.ptSafeModeEnabled
            ? MobileTheme.successForeground.color(for: colorScheme)
            : MobileTheme.warningForeground.color(for: colorScheme)
        )
      }
      LabeledContent(
        L10n.string("Backend Mode"),
        value: model.usesStubBackend
          ? L10n.string("Stub (No Credentials)")
          : L10n.string("Live (Ready)")
      )
    }
  }

  private var sanitizedDiagnosticsSection: some View {
    let summary = model.sanitizedDiagnostics.formattedSummary
    return Section(L10n.string("Sanitized Diagnostics")) {
      Text(summary)
        .font(.caption2.monospaced())
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      Button {
        UIPasteboard.general.string = summary
      } label: {
        Label(L10n.string("Copy Sanitized Diagnostics"), systemImage: "doc.on.doc")
      }
    }
  }

  private var resourcesSection: some View {
    Section(L10n.string("PurePTCore Resources")) {
      LabeledContent(L10n.string("Localization Catalog")) {
        statusBadge(available: model.resourceStatus.catalogFound)
      }
      LabeledContent(L10n.string("Tracker Error Dictionary")) {
        statusBadge(available: model.resourceStatus.trackerDictionaryFound)
      }
      LabeledContent(
        L10n.string("Dictionary Entries"),
        value: Formatters.count(model.resourceStatus.trackerErrorEntryCount)
      )
      LabeledContent(
        L10n.string("Sample Localized Label"),
        value: model.resourceStatus.localizedPTSafeLabel
      )
      Button(L10n.string("Re-check Core Resources")) {
        model.refreshResourceStatus()
      }
    }
  }

  private var stubProbeSection: some View {
    Section(L10n.string("Stubbed Backend Check")) {
      Button {
        Task {
          await model.runStubVerificationProbe()
        }
      } label: {
        Label(L10n.string("Run Stubbed Backend Probe"), systemImage: "network")
      }
      .disabled(model.probeState == .probing)

      switch model.probeState {
      case .idle:
        Text(L10n.string("Runs a local, credential-free backend request through TorrentBackend."))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      case .probing:
        HStack(spacing: 8) {
          ProgressView()
          Text(L10n.string("Probing stubbed backend..."))
            .foregroundStyle(.secondary)
        }
      case .succeeded(let summary):
        LabeledContent(L10n.string("Server"), value: summary.serverName)
        LabeledContent(L10n.string("Engine"), value: summary.engineName)
        LabeledContent(L10n.string("Version"), value: summary.daemonVersion)
        LabeledContent(
          L10n.string("Active Torrents"),
          value: Formatters.count(summary.activeTorrentCount)
        )
        LabeledContent(L10n.string("Daemon PT Safe")) {
          Label(
            summary.isPTSafe ? L10n.string("Yes") : L10n.string("No"),
            systemImage: summary.isPTSafe ? "lock.shield.fill" : "exclamationmark.shield.fill"
          )
          .foregroundStyle(
            summary.isPTSafe
              ? MobileTheme.successForeground.color(for: colorScheme)
              : MobileTheme.warningForeground.color(for: colorScheme)
          )
        }
        if summary.usedStubBackend {
          Text(L10n.string("Verified using StubTorrentBackend (no network credentials used)."))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      case .failed(let message):
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.footnote)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func statusBadge(available: Bool) -> some View {
    Label(
      available ? L10n.string("Found") : L10n.string("Missing"),
      systemImage: available ? "checkmark.circle.fill" : "xmark.circle.fill"
    )
    .foregroundStyle(
      available
        ? MobileTheme.successForeground.color(for: colorScheme)
        : MobileTheme.dangerForeground.color(for: colorScheme)
    )
  }
}
