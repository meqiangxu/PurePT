import PurePTCore
import SwiftUI
import UIKit

/// Adaptive iPhone and iPad shell supporting single-server setup, appearance/language settings,
/// remote transfer browsing, inline/pushed task inspection, and `PurePTCore` diagnostics.
struct MobileShellView: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  @State private var navigation: MobileShellNavigationState
  @State private var editorPresentation: ServerEditorPresentation?
  @State private var isAddTorrentPresented = false
  @State private var presetEditorServerID: UUID?
  @State private var isAutoRulesPresented = false
  @State private var removalActiveID: UUID?
  @State private var removalTarget: SavedServerState?
  @State private var inspectorOwner: MobileShellModel.InspectorOwner
  @State private var isDetailOnlyVisible: Bool?

  let model: MobileShellModel

  init(model: MobileShellModel) {
    self.model = model
    _navigation = State(initialValue: MobileShellNavigationState())
    _inspectorOwner = State(initialValue: MobileShellModel.InspectorOwner())
  }

  init(
    model: MobileShellModel,
    navigation: MobileShellNavigationState,
    inspectorOwner: MobileShellModel.InspectorOwner
  ) {
    self.model = model
    _navigation = State(initialValue: navigation)
    _inspectorOwner = State(initialValue: inspectorOwner)
  }

  private var isPad: Bool {
    UIDevice.current.userInterfaceIdiom == .pad
  }

  private var layoutMode: MobileShellLayoutMode {
    MobileShellLayoutMode.resolve(isPad: isPad, horizontalSizeClass: horizontalSizeClass)
  }

  private var askLayoutMode: MobileAskPurePTLayoutMode {
    MobileAskPurePTLayoutMode.resolve(isPad: isPad, horizontalSizeClass: horizontalSizeClass)
  }

  private var compactAskSheetBinding: Binding<Bool> {
    Binding(
      get: { askLayoutMode == .compactSheet && model.askController.isPresented },
      set: { presented in
        if !presented && askLayoutMode == .compactSheet {
          model.askController.clearActionError()
          model.askController.isPresented = false
        }
      }
    )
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

  private var ownedTask: ScopedTorrentID? {
    model.inspectorOwner === inspectorOwner ? model.inspectedTask : nil
  }

  private var compactTaskBinding: Binding<ScopedTorrentID?> {
    Binding(
      get: { layoutMode == .tabs ? ownedTask : nil },
      set: { newTask in
        if let newTask {
          openTask(serverID: newTask.serverID, torrentID: newTask.torrentID)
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
      ServerEditorSheet(
        presentation: presentation,
        model: model,
        onOpenProOptions: {
          navigation.presentProUpgrade(for: .multipleServers)
        }
      )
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
    .sheet(isPresented: compactAskSheetBinding) {
      NavigationStack {
        MobileAskPurePTView(
          controller: model.askController,
          layoutMode: .compactSheet,
          onPerformAction: { action in
            handleAskPurePTAction(action)
          },
          onRequestUpgrade: {
            model.askController.isPresented = false
            navigation.presentProUpgrade()
          },
          onClose: {
            model.askController.isPresented = false
          }
        )
      }
    }
    .sheet(isPresented: $isAddTorrentPresented) {
      let destinations = model.availableImportServers
      if let initialServer = destinations.first(where: { $0.id == model.activeServerID })
        ?? destinations.first
      {
        AddTorrentSheet(
          availableServers: destinations,
          initialServer: initialServer,
          makeCoordinator: { targetProfile in
            model.makeImportCoordinator(for: targetProfile)
          },
          hasProAccess: model.hasProAccess,
          liveProAccessProvider: { model.hasProAccess },
          livePresetsProvider: { serverID in
            model.savedServers.first { $0.id == serverID }?.profile.downloadDirPresets ?? []
          },
          presetSheetContent: { serverID in
            ServerDirectoryPresetsView(serverID: serverID, model: model)
          },
          proSheetContent: { feature in
            MobileProUpgradeSheet(model: model, triggerFeature: feature)
          },
          onCompleted: { targetProfile, outcome in
            switch outcome {
            case .added, .uncertainAfterConnectionLoss, .unconfirmedUpload:
              Task {
                if model.isCombinedViewActive {
                  await model.fleetCoordinator.refreshServer(
                    id: targetProfile.id,
                    forceSessionFetch: true
                  )
                } else if model.activeServerID == targetProfile.id {
                  await model.transferBrowser.refreshNow(forceFullSync: true)
                }
              }
            case .duplicate, .cancelled:
              break
            }
          }
        )
      }
    }
    .sheet(
      isPresented: Binding(
        get: { presetEditorServerID != nil },
        set: { presented in
          if !presented {
            presetEditorServerID = nil
          }
        }
      )
    ) {
      if let serverID = presetEditorServerID {
        ServerDirectoryPresetsView(serverID: serverID, model: model)
      }
    }
    .sheet(isPresented: $isAutoRulesPresented) {
      AutoCategoryRulesView(model: model)
    }
    .sheet(
      isPresented: Binding(
        get: { model.batchCoordinator.state != .idle },
        set: { presented in
          if !presented {
            model.batchCoordinator.cancel()
          }
        }
      )
    ) {
      BatchActionConfirmationSheet(coordinator: model.batchCoordinator)
    }
    .confirmationDialog(
      removalTarget.map { L10n.format("Remove %@?", $0.redactedName) }
        ?? L10n.string("Remove Saved Server?"),
      isPresented: Binding(
        get: { removalTarget != nil },
        set: { if !$0 { removalTarget = nil } }
      ),
      titleVisibility: .visible,
      presenting: removalTarget
    ) { target in
      Button(L10n.string("Remove Server & Credentials"), role: .destructive) {
        model.removeSavedServer(confirmedID: target.id, expectedActiveID: removalActiveID)
      }
      Button(L10n.string("Cancel"), role: .cancel) {}
    } message: { target in
      Text(
        L10n.format(
          "Removes %@ (%@) and deletes only its stored password from this device's Keychain.",
          target.redactedName,
          target.redactedEndpoint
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
    .onChange(of: ownedTask) { _, task in
      navigation.selectTask(task)
    }
    .onChange(of: model.transferBrowser.selectedTorrentID) { _, selectedID in
      guard !model.isCombinedViewActive,
        model.taskController.removalConfirmation == nil,
        !model.taskController.didRemoveInspectedTask
      else { return }
      if selectedID == nil && navigation.inspectedTask != nil {
        closeInspectedTask(in: layoutMode)
      }
    }
    .onChange(of: model.fleetCoordinator.selectedScopedID) { _, selectedScoped in
      guard model.isCombinedViewActive,
        model.taskController.removalConfirmation == nil,
        !model.taskController.didRemoveInspectedTask
      else { return }
      if selectedScoped == nil && navigation.inspectedTask != nil {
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
      .navigationSplitViewStyle(.balanced)
    } else {
      NavigationSplitView(columnVisibility: $navigation.sectionColumnVisibility) {
        sidebarList
      } detail: {
        NavigationStack {
          detailContent(for: navigation.activeSection)
        }
      }
      .navigationSplitViewStyle(.balanced)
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
              .navigationDestination(item: compactTaskBinding) { task in
                if task == ownedTask {
                  TaskDetailView(
                    controller: model.taskController,
                    presentationStyle: .pushed,
                    onRemovalSheetDismissed: { reconcileRemoval(of: task.torrentID) }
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
    if let task = navigation.inspectedTask, task == ownedTask {
      TaskDetailView(
        controller: model.taskController,
        presentationStyle: .inline,
        onRemovalSheetDismissed: { reconcileRemoval(of: task.torrentID) }
      )
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Done")) {
            closeInspectedTask(in: layoutMode)
          }
          .disabled(model.taskController.isCommandPending)
        }
      }
    } else if askLayoutMode == .sideBySide && model.askController.isPresented {
      MobileAskPurePTView(
        controller: model.askController,
        layoutMode: .sideBySide,
        onPerformAction: { action in
          handleAskPurePTAction(action)
        },
        onRequestUpgrade: {
          navigation.presentProUpgrade()
        },
        onClose: {
          model.askController.isPresented = false
        }
      )
    } else {
      splitTaskDetailPlaceholder
    }
  }

  private var detailConfigurationError: String? {
    model.storeLoadError
      ?? (model.isCombinedViewActive ? nil : model.savedServer?.credentialLoadWarning)
  }

  @ViewBuilder
  private var splitTaskDetailPlaceholder: some View {
    let detailOnly = isDetailOnlyVisible == true
    let showRevealAction = navigation.shouldOfferShowTransfersAction || detailOnly
    let showSetupPrompt = navigation.shouldShowDetailSetupPrompt(
      isDetailOnlyVisible: isDetailOnlyVisible
    )
    Group {
      switch MobileDetailPlaceholderState.resolve(
        hasSavedServers: !model.savedServers.isEmpty,
        configurationError: detailConfigurationError
      ) {
      case .noServer:
        if showSetupPrompt {
          ContentUnavailableView {
            Label(L10n.string("No Server Configured"), systemImage: "server.rack")
          } description: {
            Text(
              L10n.string(
                "Add a Transmission or qBittorrent server to browse and filter remote transfers."
              )
            )
          } actions: {
            Button(L10n.string("Add Server")) {
              handleAddServerTap()
            }
            .mobilePrimaryProminentButton()
          }
          .background(
            MobileSetupPromptProbeView(
              heading: L10n.string("No Server Configured"),
              actionTitle: L10n.string("Add Server")
            )
          )
        } else {
          // Transfer column already renders the setup prompt; keep the detail pane clear so
          // portrait overlay and side-by-side iPad layouts do not show a clipped duplicate.
          Color.clear
            .accessibilityHidden(true)
        }

      case .serverAttention(let message):
        ContentUnavailableView {
          Label(
            L10n.string("Server Attention Required"),
            systemImage: "exclamationmark.triangle.fill"
          )
        } description: {
          Text(message)
        } actions: {
          Button(L10n.string("Review Server")) {
            navigation.selectSection(.server)
          }
          .mobilePrimaryProminentButton()
        }

      case .selectTransfer:
        ContentUnavailableView {
          Label(L10n.string("Select a Transfer"), systemImage: "arrow.up.arrow.down.circle")
        } description: {
          Text(
            L10n.string(
              "Choose a transfer from the list to inspect details, trackers, files, and controls."
            )
          )
        } actions: {
          if showRevealAction {
            Button(L10n.string("Show Transfers")) {
              navigation.showTransferList(isContentActuallyHidden: detailOnly)
            }
            .mobilePrimaryProminentButton()
          }
        }
      }
    }
    .background(
      SplitViewDisplayModeObserver(
        observationKey: navigation.columnVisibility
      ) { isDetailOnly in
        if isDetailOnlyVisible != isDetailOnly {
          isDetailOnlyVisible = isDetailOnly
        }
      }
    )
    .onChange(of: navigation.columnVisibility) { _, _ in
      isDetailOnlyVisible = nil
    }
    .onDisappear {
      isDetailOnlyVisible = nil
    }
    .navigationTitle(L10n.string("Task Details"))
    .navigationBarTitleDisplayMode(.inline)
  }

  @ViewBuilder
  private var transferBrowserContent: some View {
    if model.isCombinedViewActive {
      CombinedTransferBrowserView(
        coordinator: model.fleetCoordinator,
        canInspectTask: model.canInspectTask(for: inspectorOwner),
        onInspectTask: { scopedID in
          openTask(serverID: scopedID.serverID, torrentID: scopedID.torrentID)
        },
        onAddTransfer: {
          if !model.availableImportServers.isEmpty {
            isAddTorrentPresented = true
          }
        },
        onAddServer: {
          handleAddServerTap()
        },
        onError: { message in
          model.reportActionError(message)
        },
        hasBatchAccess: model.hasProAccess,
        onRequestBatchPro: {
          navigation.presentProUpgrade(for: .directoryPresetsAndBatchActions)
        },
        onRequestBatchAction: { action, targets in
          if !model.requestBatchAction(action, targets: targets) {
            navigation.presentProUpgrade(for: .directoryPresetsAndBatchActions)
          }
        },
        scopeMenu: {
          serverScopeMenu
        }
      )
    } else {
      TransferBrowserView(
        browser: model.transferBrowser,
        ptSafeAssessment: model.ptSafeAssessment,
        onAddServer: {
          handleAddServerTap()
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
          if let activeID = model.savedServer?.id {
            openTask(serverID: activeID, torrentID: torrentID)
          }
        },
        hasBatchAccess: model.hasProAccess,
        onRequestBatchPro: {
          navigation.presentProUpgrade(for: .directoryPresetsAndBatchActions)
        },
        onRequestBatchAction: { action, targets in
          if !model.requestBatchAction(action, targets: targets) {
            navigation.presentProUpgrade(for: .directoryPresetsAndBatchActions)
          }
        },
        showsScopeMenu: model.savedServers.count > 1 || model.hasProAccess,
        scopeMenu: {
          serverScopeMenu
        }
      )
    }
  }

  private var serverScopeMenu: some View {
    Menu {
      Button {
        if navigation.requestProFeature(
          .combinedTransferView, entitlement: model.proEntitlement.snapshot)
        {
          model.switchToCombinedView()
        }
      } label: {
        Label(
          model.hasProAccess
            ? L10n.string("All Servers")
            : L10n.string("All Servers (Pro)"),
          systemImage: model.isCombinedViewActive ? "checkmark" : "square.stack.3d.up"
        )
      }
      Divider()
      ForEach(model.savedServers) { server in
        let isSelected = !model.isCombinedViewActive && model.activeServerID == server.id
        Button {
          if model.hasProAccess || model.needsFreeServerSelection || isSelected {
            model.switchToServer(id: server.id)
          } else {
            navigation.presentProUpgrade(for: .multipleServers)
          }
        } label: {
          Label(
            "\(server.redactedName) (\(server.profile.engine.shortBadge))",
            systemImage: isSelected ? "checkmark" : "server.rack"
          )
        }
      }
      Divider()
      Button {
        openAskPurePTEntry()
      } label: {
        Label(
          model.hasProAccess
            ? L10n.string("Ask PurePT")
            : L10n.string("Ask PurePT (Pro)"),
          systemImage: "sparkles"
        )
      }
      .disabled(
        model.isSideBySideAskBlocked(layoutMode: askLayoutMode, owner: inspectorOwner)
      )
      Divider()
      Button {
        handleAddServerTap()
      } label: {
        Label(L10n.string("Add Server"), systemImage: "plus.circle")
      }
    } label: {
      Label(
        L10n.string("Switch Server"),
        systemImage: model.isCombinedViewActive ? "square.stack.3d.up.fill" : "server.rack"
      )
    }
  }

  private func handleAddServerTap() {
    if model.savedServers.isEmpty
      || navigation.requestProFeature(.multipleServers, entitlement: model.proEntitlement.snapshot)
    {
      editorPresentation = .add
    }
  }

  private func openAskPurePTEntry() {
    model.openAskPurePT(
      askLayoutMode: askLayoutMode,
      navigation: navigation,
      owner: inspectorOwner
    )
  }

  private func handleAskPurePTAction(_ action: MobileAskPurePTCardAction) {
    model.askController.clearActionError()
    let handled = model.applyAskPurePTAction(
      action,
      navigation: navigation,
      owner: inspectorOwner
    )
    if handled {
      if askLayoutMode == .compactSheet {
        model.askController.isPresented = false
      }
    } else if askLayoutMode == .compactSheet, let error = model.lastActionError {
      // Root `.alert` is suppressed while the compact sheet is presented; mirror inline.
      model.askController.setActionError(error)
      model.clearLastActionError()
    }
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
        autoRulesSection
        externalAISection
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

  private func openTask(serverID: UUID, torrentID: TorrentID) {
    guard model.inspectTask(serverID: serverID, torrentID: torrentID, owner: inspectorOwner)
    else { return }
    navigation.selectTask(ScopedTorrentID(serverID: serverID, torrentID: torrentID))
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

  private var autoRulesSection: some View {
    Section {
      Button {
        if navigation.requestProFeature(
          .directoryPresetsAndBatchActions,
          entitlement: model.proEntitlement.snapshot
        ) {
          isAutoRulesPresented = true
        }
      } label: {
        LabeledContent {
          Text(Formatters.count(model.autoCategoryRules.count))
            .foregroundStyle(.secondary)
        } label: {
          Label(
            model.hasProAccess
              ? L10n.string("Auto Category & Label Rules")
              : L10n.string("Auto Category & Label Rules (Pro)"),
            systemImage: "tag.circle"
          )
        }
      }
    } header: {
      Text(L10n.string("Automation"))
    } footer: {
      Text(
        L10n.string(
          "Configure rules to preview categories, labels, and directory presets before adding "
            + "transfers."
        )
      )
    }
  }

  private var externalAISection: some View {
    Section {
      Button {
        openAskPurePTEntry()
      } label: {
        Label(
          model.hasProAccess
            ? L10n.string("Ask PurePT")
            : L10n.string("Ask PurePT (Pro)"),
          systemImage: "sparkles"
        )
      }
      .disabled(
        model.isSideBySideAskBlocked(layoutMode: askLayoutMode, owner: inspectorOwner)
      )
      if model.hasProAccess {
        NavigationLink {
          ExternalAIProviderSettingsView(
            hasProAccess: model.hasProAccess,
            configStore: model.externalAIConfigStore,
            credentialStore: model.externalAICredentialStore,
            httpTransport: model.externalAIHTTPTransport,
            onOpenProOptions: { navigation.presentProUpgrade() }
          )
        } label: {
          Label(L10n.string("External AI Providers"), systemImage: "cpu")
        }
      } else {
        Button {
          navigation.presentProUpgrade()
        } label: {
          Label(L10n.string("External AI Providers (Pro)"), systemImage: "cpu")
        }
      }
    } header: {
      Text(L10n.string("Ask PurePT"))
    } footer: {
      Text(
        L10n.string(
          "Opt-in Ollama or OpenAI-compatible models are off by default and require explicit "
            + "approval before sharing minimized, redacted data."
        )
      )
    }
  }

  private var mobileProSection: some View {
    Section {
      LabeledContent(L10n.string("Status")) {
        MobileLabeledStatusValue(mobileProStatusLabel, systemImage: mobileProStatusSymbol)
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
          model.hasProAccess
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
            model.purchaseState.isRevoked
              ? L10n.string("Pro Access Revoked — Profiles Retained")
              : L10n.string("Multiple Servers Retained"),
            systemImage: "checkmark.shield.fill"
          )
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          Text(
            L10n.string(
              "All saved server profiles and Keychain credentials are preserved. Choose one "
                + "active Free server below, or restore Pro without reconfiguring."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          Button(L10n.string("View Mobile Pro Options")) {
            navigation.presentProUpgrade(for: .multipleServers)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
        .padding(.vertical, 4)
      }
    }

    if !model.savedServers.isEmpty {
      if model.hasProAccess {
        Section(L10n.string("Transfer Scope")) {
          Button {
            model.switchToCombinedView()
            navigation.selectSection(.transfers)
          } label: {
            Label(
              L10n.string("Open Combined View"),
              systemImage: model.isCombinedViewActive
                ? "checkmark.circle.fill" : "square.stack.3d.up"
            )
          }
        }
      }

      ForEach(model.savedServers) { server in
        let isActive = server.id == model.activeServerID
        let testState = model.serverTestState(for: server.id)

        Section {
          LabeledContent(L10n.string("Engine"), value: server.profile.engine.displayName)
          LabeledContent(L10n.string("Endpoint")) {
            Text(server.redactedEndpoint)
              .font(.caption.monospaced())
              .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
              .textSelection(.enabled)
          }
          LabeledContent(
            L10n.string("Network"),
            value: ServerEndpointScope.classify(host: server.profile.host).displayLabel
          )
          LabeledContent(
            L10n.string("Username"),
            value: server.profile.username.isEmpty ? L10n.string("None") : server.profile.username
          )
          LabeledContent(L10n.string("Keychain")) {
            MobileLabeledStatusValue(
              server.hasStoredPassword
                ? L10n.string("Password Stored") : L10n.string("No Password"),
              systemImage: server.hasStoredPassword ? "key.fill" : "key"
            )
            .foregroundStyle(
              server.hasStoredPassword
                ? MobileTheme.successForeground.color(for: colorScheme) : .secondary
            )
          }
          if let warning = server.credentialLoadWarning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }

          if model.needsFreeServerSelection || (!isActive && model.hasProAccess) {
            Button {
              if model.switchToServer(id: server.id) {
                navigation.selectSection(.transfers)
              }
            } label: {
              Label(
                model.hasProAccess
                  ? L10n.string("Switch to This Server")
                  : L10n.string("Use as Active Free Server"),
                systemImage: "arrow.right.circle"
              )
            }
          }

          Button {
            Task {
              await model.testServerConnection(id: server.id)
            }
          } label: {
            Label(L10n.string("Test Connection"), systemImage: "network")
          }
          .disabled(testState == .testing)

          switch testState {
          case .idle:
            EmptyView()
          case .testing:
            HStack(spacing: 8) {
              ProgressView()
              Text(L10n.string("Testing connection..."))
                .foregroundStyle(.secondary)
            }
          case .succeeded(let summary):
            LabeledContent(L10n.string("Status")) {
              MobileLabeledStatusValue(
                L10n.string("Connected"),
                systemImage: "checkmark.circle.fill"
              )
              .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
            }
            LabeledContent(L10n.string("Version"), value: summary.daemonVersion)
            LabeledContent(L10n.string("PT Safe")) {
              MobileLabeledStatusValue(
                summary.ptSafeAssessment.badgeTitle,
                systemImage: summary.ptSafeAssessment.symbolName
              )
              .foregroundStyle(
                summary.ptSafeAssessment.isVerified
                  ? MobileTheme.successForeground.color(for: colorScheme)
                  : (summary.ptSafeAssessment.isUnsafe
                    ? MobileTheme.warningForeground.color(for: colorScheme) : .secondary)
              )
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
                  await model.testServerConnection(id: server.id)
                }
              },
              onEditServer: {
                editorPresentation = .edit(server)
              },
              onEditCredentials: {
                editorPresentation = .edit(server)
              }
            )
          }

          Button {
            if navigation.requestProFeature(
              .directoryPresetsAndBatchActions,
              entitlement: model.proEntitlement.snapshot
            ) {
              presetEditorServerID = server.id
            }
          } label: {
            LabeledContent {
              Text(Formatters.count(server.profile.downloadDirPresets.count))
                .foregroundStyle(.secondary)
            } label: {
              Label(
                model.hasProAccess
                  ? L10n.string("Directory Presets")
                  : L10n.string("Directory Presets (Pro)"),
                systemImage: "folder.badge.gearshape"
              )
            }
          }
          Button {
            editorPresentation = .edit(server)
          } label: {
            Label(L10n.string("Edit Server"), systemImage: "pencil")
          }
          Button {
            editorPresentation = .replace(server)
          } label: {
            Label(L10n.string("Replace Server"), systemImage: "arrow.triangle.2.circlepath")
          }
          Button(role: .destructive) {
            removalActiveID = model.activeServerID
            removalTarget = server
          } label: {
            Label(L10n.string("Remove Server"), systemImage: "trash")
              .fixedSize(horizontal: false, vertical: true)
          }
        } header: {
          HStack {
            Text(server.redactedName)
            Spacer()
            if isActive {
              Text(
                model.hasProAccess
                  ? L10n.string("Active")
                  : L10n.string("Active Free")
              )
              .font(.caption2.weight(.semibold))
              .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
            }
          }
        }
      }

      Section {
        Button {
          handleAddServerTap()
        } label: {
          Label(
            model.hasProAccess
              ? L10n.string("Add Another Server")
              : L10n.string("Add Another Server (Pro)"),
            systemImage: "plus.circle.fill"
          )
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

  private func diagnosticsDaemonColor(
    for status: MobileShellModel.DiagnosticsPTSafeStatus
  ) -> Color {
    if status.isDaemonVerified {
      return MobileTheme.successForeground.color(for: colorScheme)
    }
    if status.isDaemonUnsafe {
      return MobileTheme.warningForeground.color(for: colorScheme)
    }
    return .secondary
  }

  private var foundationSection: some View {
    let status = model.diagnosticsPTSafeStatus
    return Section(L10n.string("Diagnostics")) {
      LabeledContent(L10n.string("Version"), value: model.appVersion)
      LabeledContent(L10n.string("Platform"), value: model.operatingSystemName)
      LabeledContent(L10n.string("PT Safe Mode")) {
        MobileLabeledStatusValue(
          status.policyLabel,
          systemImage: status.policySymbolName
        )
        .foregroundStyle(
          status.policyEnabled
            ? MobileTheme.successForeground.color(for: colorScheme)
            : MobileTheme.warningForeground.color(for: colorScheme)
        )
      }
      LabeledContent(L10n.string("Daemon PT Safe")) {
        MobileLabeledStatusValue(
          status.daemonBadgeTitle,
          systemImage: status.daemonSymbolName
        )
        .foregroundStyle(diagnosticsDaemonColor(for: status))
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
          MobileLabeledStatusValue(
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
    MobileLabeledStatusValue(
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

/// Observes the enclosing `UISplitViewController` display mode so the detail placeholder can
/// offer a reveal action whenever the system hides the other columns.
private struct SplitViewDisplayModeObserver: UIViewControllerRepresentable {
  let observationKey: NavigationSplitViewVisibility
  let onDetailOnlyChange: @MainActor (Bool) -> Void

  func makeUIViewController(context: Context) -> ObserverController {
    let controller = ObserverController()
    controller.observationKey = observationKey
    controller.onDetailOnlyChange = onDetailOnlyChange
    return controller
  }

  func updateUIViewController(_ uiViewController: ObserverController, context: Context) {
    uiViewController.onDetailOnlyChange = onDetailOnlyChange
    if uiViewController.observationKey != observationKey {
      uiViewController.observationKey = observationKey
      uiViewController.resetLastReported()
    }
    uiViewController.reportCurrentMode()
  }

  final class ObserverController: UIViewController {
    var observationKey: NavigationSplitViewVisibility = .automatic
    var onDetailOnlyChange: (@MainActor (Bool) -> Void)?
    private var lastReported: Bool?

    override func didMove(toParent parent: UIViewController?) {
      super.didMove(toParent: parent)
      resetLastReported()
      reportCurrentMode()
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      resetLastReported()
      reportCurrentMode()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      reportCurrentMode()
    }

    func resetLastReported() {
      lastReported = nil
    }

    func reportCurrentMode() {
      guard let splitVC = splitViewController else { return }
      let isDetailOnly = splitVC.displayMode == .secondaryOnly
      guard lastReported != isDetailOnly else { return }
      lastReported = isDetailOnly
      let callback = onDetailOnlyChange
      DispatchQueue.main.async {
        callback?(isDetailOnly)
      }
    }
  }
}

final class MobileSetupPromptProbeUIView: UIView {
  var heading: String
  var actionTitle: String

  init(heading: String, actionTitle: String) {
    self.heading = heading
    self.actionTitle = actionTitle
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    accessibilityElementsHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}

struct MobileSetupPromptProbeView: UIViewRepresentable {
  let heading: String
  let actionTitle: String

  func makeUIView(context: Context) -> MobileSetupPromptProbeUIView {
    MobileSetupPromptProbeUIView(heading: heading, actionTitle: actionTitle)
  }

  func updateUIView(_ uiView: MobileSetupPromptProbeUIView, context: Context) {
    uiView.heading = heading
    uiView.actionTitle = actionTitle
  }
}
