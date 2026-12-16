import AppKit
import PurePTCore
import SwiftUI

enum ServerProfileValidationError: Equatable, Sendable {
  case emptyHost
  case invalidPort
  case invalidRPCURL

  var localizedMessage: String {
    switch self {
    case .emptyHost:
      return L10n.string("Host cannot be empty.")
    case .invalidPort:
      return L10n.string("Port must be a number between 1 and 65535.")
    case .invalidRPCURL:
      return L10n.string("Host or RPC path does not form a valid URL.")
    }
  }
}

enum PendingPathInputResult: Equatable, Sendable {
  case committed(profile: ServerProfile, didConsumePreset: Bool, didConsumeMapping: Bool)
  case incompleteMapping
  case invalidMappingPath
}

enum CredentialConfirmationReason: Equatable, Sendable {
  case hostChanged(oldHost: String, newHost: String)
  case downgradedToPlaintextHTTP(host: String)
  case usernameClearedWithPassword
}

enum ServerProfileDraftPolicy {
  static func hasUnsavedChanges(draft: ServerProfile, saved: ServerProfile?) -> Bool {
    guard let saved else { return false }
    return draft != saved
  }

  static func hasUnsavedChanges(
    draft: ServerProfile,
    saved: ServerProfile?,
    portText: String,
    pendingPresetPath: String,
    pendingRemotePrefix: String,
    pendingLocalMountPrefix: String,
    hasPendingCredentialSave: Bool,
    didRequestClearStoredPassword: Bool
  ) -> Bool {
    guard let saved else { return false }
    if draft != saved {
      return true
    }
    if parsePort(portText) != saved.port {
      return true
    }
    if hasPendingPathInputs(
      presetPath: pendingPresetPath,
      remotePrefix: pendingRemotePrefix,
      localMountPrefix: pendingLocalMountPrefix
    ) {
      return true
    }
    return hasPendingCredentialSave || didRequestClearStoredPassword
  }

  static func hasConnectionFieldChanges(draft: ServerProfile, saved: ServerProfile) -> Bool {
    draft.name != saved.name
      || draft.engine != saved.engine
      || draft.host != saved.host
      || draft.port != saved.port
      || draft.rpcPath != saved.rpcPath
      || draft.useHTTPS != saved.useHTTPS
      || draft.username != saved.username
      || draft.password != saved.password
  }

  static func parsePort(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let port = Int(trimmed), (1...65535).contains(port) else {
      return nil
    }
    return port
  }

  static func validate(
    _ profile: ServerProfile,
    portText: String? = nil
  ) -> ServerProfileValidationError? {
    let trimmedHost = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedHost.isEmpty else {
      return .emptyHost
    }

    var candidate = profile
    candidate.host = trimmedHost
    if let portText {
      guard let parsedPort = parsePort(portText) else {
        return .invalidPort
      }
      candidate.port = parsedPort
    } else if !(1...65535).contains(candidate.port) {
      return .invalidPort
    }

    guard candidate.rpcURL != nil else {
      return .invalidRPCURL
    }
    return nil
  }

  static func normalizedForSave(_ profile: ServerProfile) -> ServerProfile {
    var normalized = profile
    let trimmedHost = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedPath = profile.rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    normalized.host = trimmedHost
    normalized.name = trimmedName.isEmpty ? trimmedHost : trimmedName
    normalized.rpcPath = trimmedPath.isEmpty ? profile.engine.defaultRPCPath : trimmedPath
    normalized.username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
    return normalized
  }

  static func applyingEngineChange(
    to profile: ServerProfile,
    portText: String,
    newEngine: EngineKind
  ) -> (profile: ServerProfile, portText: String) {
    let previousEngine = profile.engine
    guard previousEngine != newEngine else {
      return (profile, portText)
    }

    var updated = profile
    updated.engine = newEngine

    var updatedPortText = portText
    let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedPort.isEmpty || parsePort(trimmedPort) == previousEngine.defaultPort {
      updated.port = newEngine.defaultPort
      updatedPortText = String(newEngine.defaultPort)
    }

    let trimmedPath = profile.rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedPath.isEmpty || trimmedPath == previousEngine.defaultRPCPath {
      updated.rpcPath = newEngine.defaultRPCPath
    }

    return (updated, updatedPortText)
  }

  static func hasPendingPathInputs(
    presetPath: String,
    remotePrefix: String,
    localMountPrefix: String
  ) -> Bool {
    !presetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !remotePrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !localMountPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  static func applyPendingPathInputs(
    to profile: ServerProfile,
    pendingPresetPath: String,
    pendingRemotePrefix: String,
    pendingLocalMountPrefix: String
  ) -> PendingPathInputResult {
    var updated = profile
    var didConsumePreset = false
    var didConsumeMapping = false

    let trimmedPreset = pendingPresetPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedPreset.isEmpty {
      if !updated.downloadDirPresets.contains(trimmedPreset) {
        updated.downloadDirPresets.append(trimmedPreset)
      }
      didConsumePreset = true
    }

    let trimmedRemote = pendingRemotePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedLocal = pendingLocalMountPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedRemote.isEmpty || !trimmedLocal.isEmpty {
      guard !trimmedRemote.isEmpty && !trimmedLocal.isEmpty else {
        return .incompleteMapping
      }
      guard
        let normalizedRemote = LocalFilePathResolver.normalizePOSIXPath(trimmedRemote),
        let normalizedLocal = LocalFilePathResolver.normalizePOSIXPath(trimmedLocal)
      else {
        return .invalidMappingPath
      }

      if let existingIndex = updated.remotePathMappings.firstIndex(where: {
        LocalFilePathResolver.normalizePOSIXPath($0.remotePrefix) == normalizedRemote
      }) {
        updated.remotePathMappings[existingIndex].remotePrefix = normalizedRemote
        updated.remotePathMappings[existingIndex].localMountPrefix = normalizedLocal
      } else {
        updated.remotePathMappings.append(
          RemotePathMapping(remotePrefix: normalizedRemote, localMountPrefix: normalizedLocal)
        )
      }
      didConsumeMapping = true
    }

    return .committed(
      profile: updated,
      didConsumePreset: didConsumePreset,
      didConsumeMapping: didConsumeMapping
    )
  }

  static func syncExternalPaths(
    into draft: ServerProfile,
    from saved: ServerProfile?
  ) -> ServerProfile {
    guard let saved else { return draft }
    var merged = draft
    merged.downloadDirPresets = saved.downloadDirPresets
    merged.remotePathMappings = saved.remotePathMappings
    return merged
  }

  static func credentialConfirmationReason(
    draft: ServerProfile,
    saved: ServerProfile?
  ) -> CredentialConfirmationReason? {
    guard let saved else { return nil }
    let trimmedDraftUser = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedSavedUser = saved.username.trimmingCharacters(in: .whitespacesAndNewlines)
    let usernameBecameEmpty = !trimmedSavedUser.isEmpty && trimmedDraftUser.isEmpty
    let passwordAddedWithoutUser = trimmedDraftUser.isEmpty && draft.password != saved.password
    if (usernameBecameEmpty || passwordAddedWithoutUser) && !draft.password.isEmpty {
      return .usernameClearedWithPassword
    }

    let normalizedDraftHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let normalizedSavedHost = saved.host.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if normalizedDraftHost != normalizedSavedHost
      && !draft.password.isEmpty
      && draft.password == saved.password
    {
      return .hostChanged(oldHost: saved.host, newHost: draft.host)
    }

    if saved.useHTTPS && !draft.useHTTPS && !draft.password.isEmpty && !draft.isLocal {
      return .downgradedToPlaintextHTTP(host: draft.host)
    }

    return nil
  }
}

@MainActor
struct SettingsTabDirtyRegistration {
  let isDirty: Bool
  let subjectName: String
  let commit: (@escaping @MainActor () -> Void) -> Void
  let discard: () -> Void
}

enum PendingSettingsNavigation: Equatable {
  case switchTab(SettingsTab)
  case closeWindow
}

@MainActor
final class SettingsWindowCloseDelegate: NSObject, NSWindowDelegate {
  nonisolated(unsafe) weak var originalDelegate: (any NSWindowDelegate)?
  var shouldAllowClose: () -> Bool = { true }
  var allowNextClose: Bool = false

  override func responds(to aSelector: Selector!) -> Bool {
    if super.responds(to: aSelector) {
      return true
    }
    return originalDelegate?.responds(to: aSelector) ?? false
  }

  override func forwardingTarget(for aSelector: Selector!) -> Any? {
    if super.responds(to: aSelector) {
      return nil
    }
    return originalDelegate
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if allowNextClose {
      allowNextClose = false
      return originalDelegate?.windowShouldClose?(sender) ?? true
    }
    if !shouldAllowClose() {
      return false
    }
    return originalDelegate?.windowShouldClose?(sender) ?? true
  }

  func allowNextCloseAndClose(_ window: NSWindow?) {
    guard let window else {
      allowNextClose = false
      return
    }
    allowNextClose = true
    window.performClose(nil)
  }
}

struct SettingsView: View {
  @Environment(AppState.self) private var appState
  @State private var dirtyRegistrations: [SettingsTab: SettingsTabDirtyRegistration] = [:]
  @State private var pendingUnsavedNavigation: PendingSettingsNavigation?
  @State private var settingsWindow: NSWindow?
  @State private var closeDelegate = SettingsWindowCloseDelegate()

  private var activeDirtyRegistration: SettingsTabDirtyRegistration? {
    guard let reg = dirtyRegistrations[appState.selectedSettingsTab], reg.isDirty else {
      return nil
    }
    return reg
  }

  private var isActiveTabDirty: Bool {
    activeDirtyRegistration != nil
  }

  private var unsavedAlertTitle: String {
    switch appState.selectedSettingsTab {
    case .servers:
      return L10n.string("Unsaved Server Changes")
    case .daemon:
      return L10n.string("Unsaved Daemon Settings")
    case .bandwidth:
      return L10n.string("Unsaved Bandwidth Settings")
    default:
      return L10n.string("Unsaved Changes")
    }
  }

  private var unsavedSaveButtonTitle: String {
    switch pendingUnsavedNavigation {
    case .closeWindow:
      return L10n.string("Save & Close")
    case .switchTab, nil:
      return L10n.string("Save & Switch")
    }
  }

  private var unsavedAlertMessage: String {
    let subject = activeDirtyRegistration?.subjectName ?? appState.selectedProfile.name
    let resolvedSubject = subject.isEmpty ? appState.selectedProfile.name : subject
    switch pendingUnsavedNavigation {
    case .closeWindow:
      return L10n.format(
        "You have unsaved changes to %@. Would you like to save them before closing?",
        resolvedSubject
      )
    case .switchTab, nil:
      return L10n.format(
        "You have unsaved changes to %@. Would you like to save them before switching?",
        resolvedSubject
      )
    }
  }

  var body: some View {
    let languageMode = appState.languageMode

    TabView(selection: tabSelectionBinding) {
      settingsTabItem(.servers, languageMode: languageMode) {
        ServersSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.servers] = registration
          }
        )
      }

      settingsTabItem(.daemon, languageMode: languageMode) {
        DaemonSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.daemon] = registration
          }
        )
      }

      settingsTabItem(.bandwidth, languageMode: languageMode) {
        BandwidthSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.bandwidth] = registration
          }
        )
      }

      settingsTabItem(.ptSafety, languageMode: languageMode) {
        PTSafetySettingsTab()
      }

      settingsTabItem(.general, languageMode: languageMode) {
        GeneralSettingsTab()
      }
    }
    .frame(width: 660, height: 580)
    .background(
      SettingsWindowAccessor(
        closeDelegate: closeDelegate,
        shouldAllowClose: {
          if !appState.isSmokeIsolatedForTesting && isActiveTabDirty {
            pendingUnsavedNavigation = .closeWindow
            return false
          }
          return true
        },
        onWindowResolved: { window in
          if settingsWindow !== window {
            settingsWindow = window
          }
          window?.isDocumentEdited = isActiveTabDirty
        }
      )
    )
    .onChange(of: isActiveTabDirty) { _, isDirty in
      settingsWindow?.isDocumentEdited = isDirty
    }
    .onChange(of: appState.selectedSettingsTab) { _, _ in
      settingsWindow?.isDocumentEdited = isActiveTabDirty
    }
    .alert(
      unsavedAlertTitle,
      isPresented: Binding(
        get: { pendingUnsavedNavigation != nil },
        set: { isPresented in
          if !isPresented {
            pendingUnsavedNavigation = nil
          }
        }
      )
    ) {
      Button(unsavedSaveButtonTitle) {
        guard let registration = activeDirtyRegistration else {
          pendingUnsavedNavigation = nil
          return
        }
        let navigation = pendingUnsavedNavigation
        pendingUnsavedNavigation = nil
        registration.commit {
          executeNavigation(navigation)
        }
      }
      Button(L10n.string("Discard Changes"), role: .destructive) {
        let navigation = pendingUnsavedNavigation
        pendingUnsavedNavigation = nil
        activeDirtyRegistration?.discard()
        executeNavigation(navigation)
      }
      Button(L10n.string("Cancel"), role: .cancel) {
        pendingUnsavedNavigation = nil
      }
    } message: {
      Text(unsavedAlertMessage)
    }
  }

  private func executeNavigation(_ navigation: PendingSettingsNavigation?) {
    switch navigation {
    case .switchTab(let target):
      appState.selectedSettingsTab = target
    case .closeWindow:
      closeDelegate.allowNextCloseAndClose(settingsWindow)
    case nil:
      break
    }
  }

  private var tabSelectionBinding: Binding<SettingsTab> {
    Binding(
      get: { appState.selectedSettingsTab },
      set: { newTab in
        guard newTab != appState.selectedSettingsTab else { return }
        if isActiveTabDirty {
          pendingUnsavedNavigation = .switchTab(newTab)
          return
        }
        appState.selectedSettingsTab = newTab
      }
    )
  }

  private func settingsTabItem<Content: View>(
    _ tab: SettingsTab,
    languageMode: AppLanguageMode,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    LocalizedSettingsTabContent(languageMode: languageMode, content: content)
      .environment(appState)
      .tabItem {
        Label(tab.localizedTitle(for: languageMode), systemImage: tab.symbolName)
      }
      .tag(tab)
  }
}

/// Shields a Settings tab subtree from leaking `.id(languageMode)` to `TabView`.
///
/// Wrapping the tab content in a non-flattening `VStack` keeps distinct toolbar
/// item identities in macOS `Settings` while rebuilding inner controls on language change.
private struct LocalizedSettingsTabContent<Content: View>: View {
  let languageMode: AppLanguageMode
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(spacing: 0) {
      content()
        .id(languageMode)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

// MARK: - Servers Tab

private enum PendingServerSwitchAction: Identifiable {
  case selectProfile(UUID)
  case addNewProfile

  var id: String {
    switch self {
    case .selectProfile(let id):
      return "select-\(id.uuidString)"
    case .addNewProfile:
      return "add-new"
    }
  }
}

private struct PendingCredentialSaveConfirmation: Identifiable {
  let id = UUID()
  let reason: CredentialConfirmationReason
  let profile: ServerProfile
  let didConsumePreset: Bool
  let didConsumeMapping: Bool
  let clearStoredPasswordIfEmpty: Bool
  let postSaveAction: (() -> Void)?
}

private struct ServersSettingsTab: View {
  @Environment(AppState.self) private var appState

  var onDirtyStateChanged: ((SettingsTabDirtyRegistration) -> Void)? = nil

  @State private var editingProfileID: UUID?
  @State private var draftProfile: ServerProfile = .defaultLocal
  @State private var draftPortText: String = "9091"
  @State private var passwordEditedInDraft: Bool = false
  @State private var didRequestClearStoredPassword: Bool = false
  @State private var newPresetPath: String = ""
  @State private var newRemotePrefix: String = ""
  @State private var newLocalMountPrefix: String = ""
  @State private var isTestingConnection = false
  @State private var testStatusMessage: String?
  @State private var testSucceeded: Bool?
  @State private var pendingSwitchAction: PendingServerSwitchAction?
  @State private var pendingCredentialConfirmation: PendingCredentialSaveConfirmation?

  private var savedProfile: ServerProfile? {
    appState.profiles.first(where: { $0.id == draftProfile.id })
  }

  private var validationError: ServerProfileValidationError? {
    ServerProfileDraftPolicy.validate(draftProfile, portText: draftPortText)
  }

  private var hasUnsavedChanges: Bool {
    ServerProfileDraftPolicy.hasUnsavedChanges(
      draft: draftProfile,
      saved: savedProfile,
      portText: draftPortText,
      pendingPresetPath: newPresetPath,
      pendingRemotePrefix: newRemotePrefix,
      pendingLocalMountPrefix: newLocalMountPrefix,
      hasPendingCredentialSave: appState.hasPendingCredentialSave(for: draftProfile.id),
      didRequestClearStoredPassword: didRequestClearStoredPassword
    )
  }

  var body: some View {
    HStack(spacing: 0) {
      // Left profile list
      VStack(spacing: 0) {
        List(selection: profileSelectionBinding) {
          ForEach(appState.profiles) { profile in
            HStack(spacing: 8) {
              Circle()
                .fill(
                  profile.id == appState.selectedProfileID
                    ? Color.accentColor : Color.secondary.opacity(0.3)
                )
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                  Text(profile.name)
                    .font(.system(size: 12.5, weight: .medium))
                  if profile.id == draftProfile.id && hasUnsavedChanges {
                    Circle()
                      .fill(Color.orange)
                      .frame(width: 6, height: 6)
                      .help(L10n.string("Unsaved changes"))
                  }
                }
                HStack(spacing: 4) {
                  Text(profile.engine.shortBadge)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                      Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                  Text(profile.displayAddress)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
              }
              Spacer()
            }
            .tag(profile.id)
            .accessibilityElement(children: .combine)
            .accessibilityValue(
              profile.id == appState.selectedProfileID
                ? L10n.string("Active") : L10n.string("Inactive")
            )
          }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)

        Divider()

        HStack(spacing: 4) {
          Button {
            if hasUnsavedChanges {
              pendingSwitchAction = .addNewProfile
            } else {
              createAndSelectNewProfile()
            }
          } label: {
            Image(systemName: "plus")
          }
          .buttonStyle(.borderless)
          .help("Add Server Profile")
          .accessibilityLabel(L10n.string("Add Server Profile"))

          Button {
            if let id = editingProfileID {
              appState.deleteProfile(id)
              editingProfileID = appState.selectedProfileID
              loadDraft(for: appState.selectedProfileID)
            }
          } label: {
            Image(systemName: "minus")
          }
          .buttonStyle(.borderless)
          .disabled(appState.profiles.count <= 1)
          .help("Delete Selected Server Profile")
          .accessibilityLabel(L10n.string("Delete Selected Server Profile"))

          Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
      }
      .frame(width: 195)
      .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))

      Divider()

      // Right profile editor
      VStack(spacing: 0) {
        Form {
          Section("Connection") {
            Picker(
              "Engine",
              selection: Binding(
                get: { draftProfile.engine },
                set: { newEngine in
                  let result = ServerProfileDraftPolicy.applyingEngineChange(
                    to: draftProfile,
                    portText: draftPortText,
                    newEngine: newEngine
                  )
                  draftProfile = result.profile
                  draftPortText = result.portText
                }
              )
            ) {
              ForEach(EngineKind.allCases) { engine in
                Text(engine.displayName).tag(engine)
              }
            }
            TextField("Profile Name", text: $draftProfile.name)
            TextField("Host", text: $draftProfile.host)
            TextField("Port", text: $draftPortText)
              .onChange(of: draftPortText) { _, newValue in
                if let parsedPort = ServerProfileDraftPolicy.parsePort(newValue) {
                  draftProfile.port = parsedPort
                }
              }
            TextField(
              draftProfile.engine == .transmission ? "RPC Path" : "API Path",
              text: $draftProfile.rpcPath
            )
            Toggle("Use HTTPS", isOn: $draftProfile.useHTTPS)
            if let validationError {
              Label(
                validationError.localizedMessage,
                systemImage: "exclamationmark.triangle.fill"
              )
              .font(.caption)
              .foregroundStyle(.red)
            }
          }

          Section("Fleet Monitoring") {
            Toggle("Enable Background Fleet Monitoring", isOn: $draftProfile.fleetMonitoringEnabled)
            Text(
              L10n.string(
                "Opt in to poll this server in the background for Fleet Overview and "
                  + "Quick Switcher (⌘K) when another server is active."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }

          Section("Authentication (Optional)") {
            TextField("Username", text: $draftProfile.username)
            SecureField("Password", text: $draftProfile.password)
              .onChange(of: draftProfile.password) { _, newValue in
                if newValue != (savedProfile?.password ?? "") {
                  passwordEditedInDraft = true
                }
              }
            Label(
              "Password is stored securely in macOS Keychain, never in UserDefaults.",
              systemImage: "key.fill"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if appState.hasFailedCredentialLoad(for: draftProfile.id)
              && draftProfile.password.isEmpty
            {
              if didRequestClearStoredPassword {
                Text("Stored Keychain password will be cleared when you save.")
                  .font(.caption)
                  .foregroundStyle(.orange)
              } else {
                HStack(spacing: 8) {
                  Text(
                    L10n.string(
                      "Existing Keychain password could not be loaded. Save preserves it unless "
                        + "cleared."
                    )
                  )
                  .font(.caption)
                  .foregroundStyle(.orange)
                  Spacer()
                  Button("Clear Stored Password", role: .destructive) {
                    didRequestClearStoredPassword = true
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                }
              }
            }

            if appState.hasPendingCredentialSave(for: draftProfile.id) {
              Label(
                "Password has not yet been saved to macOS Keychain. Save again to retry.",
                systemImage: "exclamationmark.triangle.fill"
              )
              .font(.caption)
              .foregroundStyle(.red)
            }
          }

          Section("Download Directory Presets") {
            HStack(spacing: 8) {
              TextField("", text: $newPresetPath, prompt: Text("/Volumes/PT/Movies"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .accessibilityLabel(L10n.string("Download directory preset path"))
                .onSubmit {
                  addDownloadDirPresetDraft()
                }
              Button("Add") {
                addDownloadDirPresetDraft()
              }
              .buttonStyle(.bordered)
              .disabled(newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            ForEach(draftProfile.downloadDirPresets, id: \.self) { preset in
              HStack {
                Text(preset)
                  .font(.system(size: 12, design: .monospaced))
                  .lineLimit(1)
                  .truncationMode(.middle)
                Spacer()
                Button {
                  draftProfile.downloadDirPresets.removeAll { $0 == preset }
                  persistDraftPathsImmediately()
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove preset path")
                .accessibilityLabel(L10n.format("Remove preset %@", preset))
              }
            }
          }

          if !draftProfile.isLocal || !draftProfile.remotePathMappings.isEmpty {
            Section("Remote Path Mappings (Optional)") {
              Text(
                L10n.string(
                  "Map remote daemon paths (e.g. /volume1/Media) to local SMB/NFS mounts "
                    + "(e.g. /Volumes/Media) to enable Open in IINA, Default App, and "
                    + "Reveal in Finder."
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)

              VStack(alignment: .leading, spacing: 6) {
                TextField(
                  "Remote Path Prefix",
                  text: $newRemotePrefix,
                  prompt: Text("/volume1/Media")
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))

                HStack(spacing: 6) {
                  TextField(
                    "Local Mount Path",
                    text: $newLocalMountPrefix,
                    prompt: Text("/Volumes/Media")
                  )
                  .textFieldStyle(.roundedBorder)
                  .font(.system(size: 12, design: .monospaced))
                  .onSubmit {
                    addRemotePathMapping()
                  }

                  Button {
                    chooseLocalMountFolder()
                  } label: {
                    Image(systemName: "folder")
                  }
                  .buttonStyle(.bordered)
                  .help("Choose Local Mount Folder")
                  .accessibilityLabel(L10n.string("Choose Local Mount Folder"))

                  Button("Add") {
                    addRemotePathMapping()
                  }
                  .buttonStyle(.bordered)
                  .disabled(!canAddRemotePathMapping)
                }

                if hasInvalidMappingInput {
                  Text(
                    L10n.string(
                      "Both paths must be absolute POSIX paths starting with / and "
                        + "cannot contain '..'."
                    )
                  )
                  .font(.caption2)
                  .foregroundStyle(.orange)
                } else if hasIncompleteMappingInput {
                  Text("Enter both Remote Path Prefix and Local Mount Path before saving.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                }
              }

              ForEach(draftProfile.remotePathMappings) { mapping in
                HStack(spacing: 6) {
                  Text("\(mapping.remotePrefix) → \(mapping.localMountPrefix)")
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer()
                  Button {
                    draftProfile.remotePathMappings.removeAll { $0.id == mapping.id }
                    persistDraftPathsImmediately()
                  } label: {
                    Image(systemName: "xmark.circle.fill")
                      .foregroundStyle(.secondary)
                  }
                  .buttonStyle(.plain)
                  .help("Remove path mapping")
                  .accessibilityLabel(
                    L10n.format("Remove path mapping %@", mapping.remotePrefix)
                  )
                }
              }
            }
          }
        }
        .formStyle(.grouped)

        if let testStatusMessage {
          Divider()
          HStack(spacing: 6) {
            Image(
              systemName: (testSucceeded == true)
                ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle((testSucceeded == true) ? .green : .red)
            Text(testStatusMessage)
              .font(.caption)
              .foregroundStyle((testSucceeded == true) ? .green : .red)
            Spacer()
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
        }

        Divider()

        HStack(spacing: 8) {
          Button {
            Task { await runConnectionTest() }
          } label: {
            if isTestingConnection {
              ProgressView()
                .controlSize(.small)
            } else {
              Text("Test Connection")
            }
          }
          .buttonStyle(.bordered)
          .disabled(isTestingConnection || validationError != nil)

          if hasUnsavedChanges {
            Text("Unsaved changes")
              .font(.caption.weight(.medium))
              .foregroundStyle(.orange)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(Capsule().fill(Color.orange.opacity(0.14)))

            Button("Revert") {
              if let id = editingProfileID {
                loadDraft(for: id)
              }
            }
            .buttonStyle(.bordered)
          }

          Spacer()

          if draftProfile.id != appState.selectedProfileID {
            Button("Save & Connect") {
              let targetID = draftProfile.id
              _ = attemptSaveDraftProfile {
                appState.selectProfile(targetID)
              }
            }
            .buttonStyle(.bordered)
            .disabled(validationError != nil)
          }

          Button("Save Changes") {
            _ = attemptSaveDraftProfile(postSaveAction: nil)
          }
          .buttonStyle(.borderedProminent)
          .disabled(!hasUnsavedChanges || validationError != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
      }
    }
    .onAppear {
      editingProfileID = appState.selectedProfileID
      loadDraft(for: appState.selectedProfileID)
      notifyDirtyState()
    }
    .onChange(of: editingProfileID) { _, newID in
      if let newID, newID != draftProfile.id {
        loadDraft(for: newID)
      }
      notifyDirtyState()
    }
    .onChange(of: savedProfile?.downloadDirPresets) { _, newPresets in
      if let newPresets, newPresets != draftProfile.downloadDirPresets {
        draftProfile.downloadDirPresets = newPresets
      }
    }
    .onChange(of: savedProfile?.remotePathMappings) { _, newMappings in
      if let newMappings, newMappings != draftProfile.remotePathMappings {
        draftProfile.remotePathMappings = newMappings
      }
    }
    .onChange(of: hasUnsavedChanges) { _, _ in
      notifyDirtyState()
    }
    .alert(
      L10n.string("Unsaved Server Changes"),
      isPresented: Binding(
        get: { pendingSwitchAction != nil },
        set: { isPresented in
          if !isPresented {
            pendingSwitchAction = nil
          }
        }
      )
    ) {
      Button(L10n.string("Save & Switch")) {
        let action = pendingSwitchAction
        pendingSwitchAction = nil
        _ = attemptSaveDraftProfile {
          executeSwitchAction(action)
        }
      }
      Button(L10n.string("Discard Changes"), role: .destructive) {
        performPendingSwitchAction()
      }
      Button(L10n.string("Cancel"), role: .cancel) {
        pendingSwitchAction = nil
      }
    } message: {
      Text(
        L10n.format(
          "You have unsaved changes to %@. Would you like to save them before switching?",
          draftProfile.name
        )
      )
    }
    .alert(
      credentialConfirmationTitle(for: pendingCredentialConfirmation?.reason),
      isPresented: Binding(
        get: { pendingCredentialConfirmation != nil },
        set: { isPresented in
          if !isPresented {
            pendingCredentialConfirmation = nil
          }
        }
      )
    ) {
      if let confirmation = pendingCredentialConfirmation {
        Button(L10n.string("Clear Password & Save"), role: .destructive) {
          var cleared = confirmation.profile
          cleared.password = ""
          pendingCredentialConfirmation = nil
          _ = commitValidatedProfile(
            cleared,
            didConsumePreset: confirmation.didConsumePreset,
            didConsumeMapping: confirmation.didConsumeMapping,
            clearStoredPasswordIfEmpty: true,
            postSaveAction: confirmation.postSaveAction
          )
        }
        if confirmation.reason != .usernameClearedWithPassword {
          Button(L10n.string("Keep Password & Save")) {
            pendingCredentialConfirmation = nil
            _ = commitValidatedProfile(
              confirmation.profile,
              didConsumePreset: confirmation.didConsumePreset,
              didConsumeMapping: confirmation.didConsumeMapping,
              clearStoredPasswordIfEmpty: confirmation.clearStoredPasswordIfEmpty,
              postSaveAction: confirmation.postSaveAction
            )
          }
        }
        Button(L10n.string("Cancel"), role: .cancel) {
          pendingCredentialConfirmation = nil
        }
      }
    } message: {
      if let confirmation = pendingCredentialConfirmation {
        Text(credentialConfirmationMessage(for: confirmation.reason))
      }
    }
  }

  private var profileSelectionBinding: Binding<UUID?> {
    Binding(
      get: { editingProfileID },
      set: { newID in
        guard let newID, newID != editingProfileID else { return }
        if hasUnsavedChanges {
          pendingSwitchAction = .selectProfile(newID)
          return
        }
        editingProfileID = newID
        loadDraft(for: newID)
      }
    )
  }

  private func createAndSelectNewProfile() {
    let newProfile = ServerProfile(
      name: "Remote Mac mini",
      host: "192.168.1.100",
      port: 9091
    )
    appState.addProfile(newProfile, selectImmediately: false)
    editingProfileID = newProfile.id
    loadDraft(for: newProfile.id)
  }

  private func performPendingSwitchAction() {
    let action = pendingSwitchAction
    pendingSwitchAction = nil
    executeSwitchAction(action)
  }

  private func executeSwitchAction(_ action: PendingServerSwitchAction?) {
    guard let action else { return }
    switch action {
    case .selectProfile(let id):
      editingProfileID = id
      loadDraft(for: id)
    case .addNewProfile:
      createAndSelectNewProfile()
    }
  }

  private func attemptSaveDraftProfile(postSaveAction: (() -> Void)?) -> Bool {
    if let validationError {
      testSucceeded = false
      testStatusMessage = validationError.localizedMessage
      return false
    }

    var prepared = draftProfile
    if let parsedPort = ServerProfileDraftPolicy.parsePort(draftPortText) {
      prepared.port = parsedPort
    }
    prepared = ServerProfileDraftPolicy.syncExternalPaths(into: prepared, from: savedProfile)

    let didConsumePreset: Bool
    let didConsumeMapping: Bool
    switch ServerProfileDraftPolicy.applyPendingPathInputs(
      to: prepared,
      pendingPresetPath: newPresetPath,
      pendingRemotePrefix: newRemotePrefix,
      pendingLocalMountPrefix: newLocalMountPrefix
    ) {
    case .committed(let withPaths, let presetConsumed, let mappingConsumed):
      prepared = withPaths
      didConsumePreset = presetConsumed
      didConsumeMapping = mappingConsumed
    case .incompleteMapping:
      testSucceeded = false
      testStatusMessage = L10n.string(
        "Enter both Remote Path Prefix and Local Mount Path before saving."
      )
      return false
    case .invalidMappingPath:
      testSucceeded = false
      testStatusMessage = L10n.string(
        "Both paths must be absolute POSIX paths starting with / and cannot contain '..'."
      )
      return false
    }

    let normalized = ServerProfileDraftPolicy.normalizedForSave(prepared)
    let clearStoredPasswordIfEmpty = passwordEditedInDraft || didRequestClearStoredPassword

    if let reason = ServerProfileDraftPolicy.credentialConfirmationReason(
      draft: normalized,
      saved: savedProfile
    ) {
      pendingCredentialConfirmation = PendingCredentialSaveConfirmation(
        reason: reason,
        profile: normalized,
        didConsumePreset: didConsumePreset,
        didConsumeMapping: didConsumeMapping,
        clearStoredPasswordIfEmpty: clearStoredPasswordIfEmpty,
        postSaveAction: postSaveAction
      )
      return false
    }

    return commitValidatedProfile(
      normalized,
      didConsumePreset: didConsumePreset,
      didConsumeMapping: didConsumeMapping,
      clearStoredPasswordIfEmpty: clearStoredPasswordIfEmpty,
      postSaveAction: postSaveAction
    )
  }

  @discardableResult
  private func commitValidatedProfile(
    _ profile: ServerProfile,
    didConsumePreset: Bool,
    didConsumeMapping: Bool,
    clearStoredPasswordIfEmpty: Bool,
    postSaveAction: (() -> Void)?
  ) -> Bool {
    let status = appState.updateProfile(
      profile,
      clearStoredPasswordIfEmpty: clearStoredPasswordIfEmpty
    )
    if didConsumePreset {
      newPresetPath = ""
    }
    if didConsumeMapping {
      newRemotePrefix = ""
      newLocalMountPrefix = ""
    }
    draftProfile = profile
    draftPortText = "\(profile.port)"

    if status.isFailure {
      notifyDirtyState()
      testSucceeded = false
      testStatusMessage = L10n.format(
        "Could not save password to Keychain: %@",
        SensitiveTextRedactor.redactSensitiveText(status.errorMessage ?? "")
      )
      return false
    }

    passwordEditedInDraft = false
    didRequestClearStoredPassword = false
    notifyDirtyState()

    testSucceeded = true
    testStatusMessage = L10n.format("Saved %@", profile.name)
    postSaveAction?()
    return true
  }

  private func credentialConfirmationTitle(for reason: CredentialConfirmationReason?) -> String {
    switch reason {
    case .hostChanged:
      return L10n.string("Host Changed")
    case .downgradedToPlaintextHTTP:
      return L10n.string("Switched to Unencrypted HTTP")
    case .usernameClearedWithPassword:
      return L10n.string("Username Cleared")
    case nil:
      return ""
    }
  }

  private func credentialConfirmationMessage(for reason: CredentialConfirmationReason) -> String {
    switch reason {
    case .hostChanged(let oldHost, let newHost):
      return L10n.format(
        "You changed the host from %@ to %@. Keep the existing password or clear it before saving?",
        oldHost,
        newHost
      )
    case .downgradedToPlaintextHTTP(let host):
      return L10n.format(
        "HTTPS is now disabled for %@. Credentials will be sent without TLS encryption. Keep the "
          + "existing password or clear it?",
        host
      )
    case .usernameClearedWithPassword:
      return L10n.string(
        "Username is empty while a password is still present. Clear the stored password before "
          + "saving?"
      )
    }
  }

  private func persistDraftPathsImmediately() {
    appState.updateProfilePaths(
      id: draftProfile.id,
      downloadDirPresets: draftProfile.downloadDirPresets,
      remotePathMappings: draftProfile.remotePathMappings
    )
    notifyDirtyState()
  }

  private func notifyDirtyState() {
    onDirtyStateChanged?(
      SettingsTabDirtyRegistration(
        isDirty: hasUnsavedChanges,
        subjectName: draftProfile.name,
        commit: { postSaveAction in
          _ = attemptSaveDraftProfile(postSaveAction: postSaveAction)
        },
        discard: {
          if let id = editingProfileID {
            loadDraft(for: id)
          }
        }
      )
    )
  }

  private func loadDraft(for id: UUID) {
    if let profile = appState.profiles.first(where: { $0.id == id }) {
      draftProfile = profile
      draftPortText = "\(profile.port)"
      passwordEditedInDraft = false
      didRequestClearStoredPassword = false
      pendingCredentialConfirmation = nil
      newPresetPath = ""
      newRemotePrefix = ""
      newLocalMountPrefix = ""
      testStatusMessage = nil
      testSucceeded = nil
    }
  }

  private func addDownloadDirPresetDraft() {
    let trimmed = newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if !draftProfile.downloadDirPresets.contains(trimmed) {
      draftProfile.downloadDirPresets.append(trimmed)
      persistDraftPathsImmediately()
    }
    newPresetPath = ""
  }

  private var trimmedRemotePrefix: String {
    newRemotePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var trimmedLocalMountPrefix: String {
    newLocalMountPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var canAddRemotePathMapping: Bool {
    LocalFilePathResolver.normalizePOSIXPath(trimmedRemotePrefix, expandTilde: false) != nil
      && LocalFilePathResolver.normalizePOSIXPath(trimmedLocalMountPrefix, expandTilde: true)
        != nil
  }

  private var hasIncompleteMappingInput: Bool {
    trimmedRemotePrefix.isEmpty != trimmedLocalMountPrefix.isEmpty
  }

  private var hasInvalidMappingInput: Bool {
    let remoteInvalid =
      !trimmedRemotePrefix.isEmpty
      && LocalFilePathResolver.normalizePOSIXPath(trimmedRemotePrefix, expandTilde: false) == nil
    let localInvalid =
      !trimmedLocalMountPrefix.isEmpty
      && LocalFilePathResolver.normalizePOSIXPath(trimmedLocalMountPrefix, expandTilde: true) == nil
    return remoteInvalid || localInvalid
  }

  private func addRemotePathMapping() {
    guard
      let normalizedRemote = LocalFilePathResolver.normalizePOSIXPath(
        trimmedRemotePrefix,
        expandTilde: false
      ),
      let normalizedLocal = LocalFilePathResolver.normalizePOSIXPath(
        trimmedLocalMountPrefix,
        expandTilde: true
      )
    else {
      return
    }

    if let existingIndex = draftProfile.remotePathMappings.firstIndex(where: {
      LocalFilePathResolver.normalizePOSIXPath($0.remotePrefix, expandTilde: false)
        == normalizedRemote
    }) {
      draftProfile.remotePathMappings[existingIndex].remotePrefix = normalizedRemote
      draftProfile.remotePathMappings[existingIndex].localMountPrefix = normalizedLocal
    } else {
      draftProfile.remotePathMappings.append(
        RemotePathMapping(remotePrefix: normalizedRemote, localMountPrefix: normalizedLocal)
      )
    }

    newRemotePrefix = ""
    newLocalMountPrefix = ""
    persistDraftPathsImmediately()
  }

  private func chooseLocalMountFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = L10n.string("Choose Folder")
    if let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(trimmedLocalMountPrefix) {
      panel.directoryURL = directoryURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      newLocalMountPrefix = url.path
    }
  }

  private func runConnectionTest() async {
    if let validationError {
      testSucceeded = false
      testStatusMessage = validationError.localizedMessage
      return
    }

    isTestingConnection = true
    testStatusMessage = nil
    testSucceeded = nil
    defer { isTestingConnection = false }

    let candidate = ServerProfileDraftPolicy.normalizedForSave(draftProfile)
    let result = await appState.testConnection(for: candidate)
    switch result {
    case .success(let config):
      testSucceeded = true
      let safety =
        config.isPTSafe
        ? L10n.string("PT Safe")
        : L10n.format("Unsafe: %@", config.unsafeProtocols.joined(separator: ", "))
      testStatusMessage = L10n.format(
        "Connected · %@ %@ · %@",
        candidate.engine.displayName,
        config.version,
        safety
      )
    case .failure(let error):
      testSucceeded = false
      testStatusMessage = SensitiveTextRedactor.redactSensitiveText(
        error.errorDescription ?? L10n.string("Connection failed.")
      )
    }
  }
}

// MARK: - Daemon Tab

enum DaemonSettingsValidationPolicy: Sendable {
  static let peerPortRange = SessionUpdate.peerPortRange
  static let peerLimitRange = SessionUpdate.peerLimitRange
  static let queueSizeRange = SessionUpdate.queueSizeRange
  static let cacheSizeMBRange = SessionUpdate.cacheSizeMBRange

  static func normalizePath(_ text: String) -> String? {
    guard !text.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) else {
      return nil
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  static func parsePeerPort(_ text: String) -> Int? {
    parseInt(text, in: peerPortRange)
  }

  static func parsePeerLimit(_ text: String) -> Int? {
    parseInt(text, in: peerLimitRange)
  }

  static func parseQueueSize(_ text: String) -> Int? {
    parseInt(text, in: queueSizeRange)
  }

  static func parseCacheSizeMB(_ text: String) -> Int? {
    parseInt(text, in: cacheSizeMBRange)
  }

  static func draftQueueSizeText(for size: Int) -> String {
    size >= 1 ? "\(size)" : ""
  }

  static func isValid(
    downloadDir: String,
    incompleteDirEnabled: Bool,
    incompleteDir: String,
    peerPortRandomOnStart: Bool,
    peerPortText: String,
    peerLimitGlobalText: String,
    peerLimitPerTorrentText: String,
    downloadQueueEnabled: Bool,
    downloadQueueSizeText: String,
    seedQueueEnabled: Bool,
    seedQueueSizeText: String,
    cacheSizeMBText: String
  ) -> Bool {
    guard normalizePath(downloadDir) != nil,
      parsePeerLimit(peerLimitGlobalText) != nil,
      parsePeerLimit(peerLimitPerTorrentText) != nil,
      parseCacheSizeMB(cacheSizeMBText) != nil
    else {
      return false
    }
    if incompleteDirEnabled && normalizePath(incompleteDir) == nil {
      return false
    }
    if !peerPortRandomOnStart && parsePeerPort(peerPortText) == nil {
      return false
    }
    if downloadQueueEnabled && parseQueueSize(downloadQueueSizeText) == nil {
      return false
    }
    if seedQueueEnabled && parseQueueSize(seedQueueSizeText) == nil {
      return false
    }
    return true
  }

  static func buildSessionUpdate(
    downloadDir: String,
    incompleteDirEnabled: Bool,
    incompleteDir: String,
    renamePartialFiles: Bool,
    peerPortRandomOnStart: Bool,
    peerPortText: String,
    portForwardingEnabled: Bool,
    utpEnabled: Bool,
    encryption: PeerEncryptionMode,
    peerLimitGlobalText: String,
    peerLimitPerTorrentText: String,
    downloadQueueEnabled: Bool,
    downloadQueueSizeText: String,
    seedQueueEnabled: Bool,
    seedQueueSizeText: String,
    cacheSizeMBText: String
  ) -> SessionUpdate? {
    guard
      isValid(
        downloadDir: downloadDir,
        incompleteDirEnabled: incompleteDirEnabled,
        incompleteDir: incompleteDir,
        peerPortRandomOnStart: peerPortRandomOnStart,
        peerPortText: peerPortText,
        peerLimitGlobalText: peerLimitGlobalText,
        peerLimitPerTorrentText: peerLimitPerTorrentText,
        downloadQueueEnabled: downloadQueueEnabled,
        downloadQueueSizeText: downloadQueueSizeText,
        seedQueueEnabled: seedQueueEnabled,
        seedQueueSizeText: seedQueueSizeText,
        cacheSizeMBText: cacheSizeMBText
      ),
      let normalizedDownloadDir = normalizePath(downloadDir),
      let globalLimit = parsePeerLimit(peerLimitGlobalText),
      let perTorrentLimit = parsePeerLimit(peerLimitPerTorrentText),
      let cacheSizeMB = parseCacheSizeMB(cacheSizeMBText)
    else {
      return nil
    }

    let resolvedPeerPort = peerPortRandomOnStart ? nil : parsePeerPort(peerPortText)
    let resolvedIncompleteDir = normalizePath(incompleteDir)
    let resolvedDownloadQueueSize = parseQueueSize(downloadQueueSizeText)
    let resolvedSeedQueueSize = parseQueueSize(seedQueueSizeText)

    return SessionUpdate(
      downloadDir: normalizedDownloadDir,
      peerPort: resolvedPeerPort,
      peerPortRandomOnStart: peerPortRandomOnStart,
      portForwardingEnabled: portForwardingEnabled,
      utpEnabled: utpEnabled,
      encryption: encryption,
      peerLimitGlobal: globalLimit,
      peerLimitPerTorrent: perTorrentLimit,
      downloadQueueEnabled: downloadQueueEnabled,
      downloadQueueSize: resolvedDownloadQueueSize,
      seedQueueEnabled: seedQueueEnabled,
      seedQueueSize: resolvedSeedQueueSize,
      incompleteDirEnabled: incompleteDirEnabled,
      incompleteDir: resolvedIncompleteDir,
      renamePartialFiles: renamePartialFiles,
      cacheSizeMB: cacheSizeMB
    )
  }

  private static func parseInt(_ text: String, in range: ClosedRange<Int>) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), range.contains(value) else { return nil }
    return value
  }
}

struct DaemonSettingsDraft: Equatable, Sendable {
  var downloadDir: String
  var incompleteDirEnabled: Bool
  var incompleteDir: String
  var renamePartialFiles: Bool
  var peerPortText: String
  var peerPortRandomOnStart: Bool
  var portForwardingEnabled: Bool
  var utpEnabled: Bool
  var encryption: PeerEncryptionMode
  var peerLimitGlobalText: String
  var peerLimitPerTorrentText: String
  var downloadQueueEnabled: Bool
  var downloadQueueSizeText: String
  var seedQueueEnabled: Bool
  var seedQueueSizeText: String
  var cacheSizeMBText: String

  init(
    downloadDir: String,
    incompleteDirEnabled: Bool,
    incompleteDir: String,
    renamePartialFiles: Bool,
    peerPortText: String,
    peerPortRandomOnStart: Bool,
    portForwardingEnabled: Bool,
    utpEnabled: Bool,
    encryption: PeerEncryptionMode,
    peerLimitGlobalText: String,
    peerLimitPerTorrentText: String,
    downloadQueueEnabled: Bool,
    downloadQueueSizeText: String,
    seedQueueEnabled: Bool,
    seedQueueSizeText: String,
    cacheSizeMBText: String
  ) {
    self.downloadDir = downloadDir
    self.incompleteDirEnabled = incompleteDirEnabled
    self.incompleteDir = incompleteDir
    self.renamePartialFiles = renamePartialFiles
    self.peerPortText = peerPortText
    self.peerPortRandomOnStart = peerPortRandomOnStart
    self.portForwardingEnabled = portForwardingEnabled
    self.utpEnabled = utpEnabled
    self.encryption = encryption
    self.peerLimitGlobalText = peerLimitGlobalText
    self.peerLimitPerTorrentText = peerLimitPerTorrentText
    self.downloadQueueEnabled = downloadQueueEnabled
    self.downloadQueueSizeText = downloadQueueSizeText
    self.seedQueueEnabled = seedQueueEnabled
    self.seedQueueSizeText = seedQueueSizeText
    self.cacheSizeMBText = cacheSizeMBText
  }

  init(from config: SessionConfig) {
    self.downloadDir = config.downloadDir
    self.incompleteDirEnabled = config.incompleteDirEnabled
    self.incompleteDir = config.incompleteDir
    self.renamePartialFiles = config.renamePartialFiles
    self.peerPortText = "\(config.peerPort)"
    self.peerPortRandomOnStart = config.peerPortRandomOnStart
    self.portForwardingEnabled = config.portForwardingEnabled
    self.utpEnabled = config.utpEnabled
    self.encryption = config.encryption
    self.peerLimitGlobalText = "\(config.peerLimitGlobal)"
    self.peerLimitPerTorrentText = "\(config.peerLimitPerTorrent)"
    self.downloadQueueEnabled = config.downloadQueueEnabled
    self.downloadQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.downloadQueueSize
    )
    self.seedQueueEnabled = config.seedQueueEnabled
    self.seedQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.seedQueueSize
    )
    self.cacheSizeMBText = "\(config.cacheSizeMB)"
  }
}

enum DaemonSettingsDraftPolicy {
  static func hasUnsavedChanges(draft: DaemonSettingsDraft, config: SessionConfig?) -> Bool {
    guard let config else { return false }
    return draft != DaemonSettingsDraft(from: config)
  }

  static func shouldResync(
    lastSyncedProfileID: UUID?,
    currentProfileID: UUID,
    draft: DaemonSettingsDraft,
    lastSyncedDraft: DaemonSettingsDraft?
  ) -> Bool {
    guard let lastSyncedProfileID, let lastSyncedDraft else { return true }
    if lastSyncedProfileID != currentProfileID { return true }
    return draft == lastSyncedDraft
  }
}

private struct DaemonSettingsTab: View {
  private struct ConfigSyncKey: Equatable {
    let profileID: UUID
    let downloadDir: String
    let incompleteDirEnabled: Bool
    let incompleteDir: String
    let renamePartialFiles: Bool
    let peerPort: Int
    let peerPortRandomOnStart: Bool
    let portForwardingEnabled: Bool
    let utpEnabled: Bool
    let encryption: PeerEncryptionMode
    let peerLimitGlobal: Int
    let peerLimitPerTorrent: Int
    let downloadQueueEnabled: Bool
    let downloadQueueSize: Int
    let seedQueueEnabled: Bool
    let seedQueueSize: Int
    let cacheSizeMB: Int
  }

  @Environment(AppState.self) private var appState

  var onDirtyStateChanged: ((SettingsTabDirtyRegistration) -> Void)? = nil

  @State private var lastSyncedProfileID: UUID?
  @State private var lastSyncedDraft: DaemonSettingsDraft?
  @State private var downloadDir: String = ""
  @State private var incompleteDirEnabled: Bool = false
  @State private var incompleteDir: String = ""
  @State private var renamePartialFiles: Bool = true
  @State private var peerPortText: String = "51413"
  @State private var peerPortRandomOnStart: Bool = false
  @State private var portForwardingEnabled: Bool = false
  @State private var utpEnabled: Bool = true
  @State private var encryption: PeerEncryptionMode = .preferred
  @State private var peerLimitGlobalText: String = "200"
  @State private var peerLimitPerTorrentText: String = "50"
  @State private var downloadQueueEnabled: Bool = true
  @State private var downloadQueueSizeText: String = "5"
  @State private var seedQueueEnabled: Bool = false
  @State private var seedQueueSizeText: String = "10"
  @State private var cacheSizeMBText: String = "4"

  var body: some View {
    Form {
      if let config = appState.sessionConfig {
        directoriesSection
        networkAndPortSection(for: config)
        encryptionAndPeerLimitsSection
        queuesAndCacheSection
        actionsFooterSection(for: config)
      } else {
        disconnectedSection
      }
    }
    .formStyle(.grouped)
    .onAppear {
      notifyDirtyState()
    }
    .onChange(of: currentDraft) { _, _ in
      notifyDirtyState()
    }
    .onChange(of: appState.sessionConfig) { _, _ in
      notifyDirtyState()
    }
    .task(id: syncKey) {
      if let config = appState.sessionConfig {
        let profileID = appState.selectedProfileID
        if DaemonSettingsDraftPolicy.shouldResync(
          lastSyncedProfileID: lastSyncedProfileID,
          currentProfileID: profileID,
          draft: currentDraft,
          lastSyncedDraft: lastSyncedDraft
        ) {
          syncDrafts(from: config)
          lastSyncedProfileID = profileID
        }
      } else {
        lastSyncedProfileID = nil
        lastSyncedDraft = nil
      }
      notifyDirtyState()
    }
  }

  private var directoriesSection: some View {
    Section(L10n.format("Directories (%@)", appState.selectedProfile.name)) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Default download directory")
        HStack(spacing: 8) {
          TextField("Default download directory", text: $downloadDir)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .labelsHidden()
            .accessibilityLabel(L10n.string("Default download directory"))

          let presets = appState.downloadDirPresetsForActiveServer
          if !presets.isEmpty {
            Menu("Preset") {
              ForEach(presets, id: \.self) { preset in
                Button(preset) {
                  downloadDir = preset
                }
              }
            }
            .controlSize(.small)
          }

          if appState.selectedProfile.isLocal {
            Button("Browse...") {
              chooseDirectory(initialPath: downloadDir) { selectedPath in
                downloadDir = selectedPath
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }

        if DaemonSettingsValidationPolicy.normalizePath(downloadDir) == nil {
          Text("Enter a valid download directory path.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }

      Toggle("Use separate folder for incomplete downloads", isOn: $incompleteDirEnabled)

      if incompleteDirEnabled {
        VStack(alignment: .leading, spacing: 6) {
          Text("Incomplete downloads directory")
          HStack(spacing: 8) {
            TextField("Incomplete downloads directory", text: $incompleteDir)
              .textFieldStyle(.roundedBorder)
              .font(.system(size: 12, design: .monospaced))
              .labelsHidden()
              .accessibilityLabel(L10n.string("Incomplete downloads directory"))

            if appState.selectedProfile.isLocal {
              Button("Browse...") {
                chooseDirectory(initialPath: incompleteDir) { selectedPath in
                  incompleteDir = selectedPath
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
          }

          if DaemonSettingsValidationPolicy.normalizePath(incompleteDir) == nil {
            Text("Enter a valid incomplete directory path.")
              .font(.caption2)
              .foregroundStyle(.orange)
          }
        }
      }

      Toggle("Append .part to incomplete files", isOn: $renamePartialFiles)
    }
  }

  private func networkAndPortSection(for config: SessionConfig) -> some View {
    Section("Network & Port") {
      HStack(spacing: 10) {
        PortStatusBadge(
          reachability: appState.portReachability,
          peerPort: config.peerPort,
          lastTestedAt: appState.lastPortTestedAt
        )

        Spacer()

        Button("Test Port") {
          Task { await appState.testPortReachability() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(appState.portReachability.isTesting)
      }

      if case .failed(let reason) = appState.portReachability {
        let redactedReason = SensitiveTextRedactor.redactSensitiveText(reason)
        Text(L10n.format("Port check error: %@", redactedReason))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      numericSettingRow(
        titleKey: "Listening Port (peer-port)",
        text: $peerPortText,
        prompt: "1–65535",
        disabled: peerPortRandomOnStart
      )
      if !peerPortRandomOnStart
        && DaemonSettingsValidationPolicy.parsePeerPort(peerPortText) == nil
      {
        Text("Enter a peer port between 1 and 65535.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }

      Toggle(isOn: $peerPortRandomOnStart) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Randomize port on daemon start")
          Text(
            L10n.string(
              "Private trackers prefer a fixed, forwarded port so peers can reconnect reliably "
                + "across restarts."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      Toggle("Enable UPnP / NAT-PMP port forwarding", isOn: $portForwardingEnabled)
      Toggle("Enable uTP (µTP) peer transport", isOn: $utpEnabled)
    }
  }

  private var encryptionAndPeerLimitsSection: some View {
    Section("Encryption & Peer Limits") {
      Picker("Peer Encryption", selection: $encryption) {
        ForEach(PeerEncryptionMode.allCases) { mode in
          Text(mode.label).tag(mode)
        }
      }
      Text(encryption.subtitle)
        .font(.caption)
        .foregroundStyle(.secondary)

      numericSettingRow(
        titleKey: "Global peer limit",
        text: $peerLimitGlobalText,
        prompt: "1–65535"
      )
      if DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitGlobalText) == nil {
        Text("Enter a peer limit between 1 and 65535.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }

      numericSettingRow(
        titleKey: "Per-torrent peer limit",
        text: $peerLimitPerTorrentText,
        prompt: "1–65535"
      )
      if DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitPerTorrentText) == nil {
        Text("Enter a peer limit between 1 and 65535.")
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if let global = DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitGlobalText),
        let perTorrent = DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitPerTorrentText),
        perTorrent > global
      {
        Text(
          L10n.format(
            "Per-torrent limit exceeds the global limit; %@ will cap total connections at the "
              + "global limit.",
            appState.selectedProfile.engine.displayName
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    }
  }

  private var queuesAndCacheSection: some View {
    Section("Queues & Cache") {
      if appState.backendCapabilities.supportsSeparateSeedQueueToggle {
        queueToggleRow(
          titleKey: "Limit active downloads",
          isOn: $downloadQueueEnabled,
          text: $downloadQueueSizeText
        )
        if downloadQueueEnabled
          && DaemonSettingsValidationPolicy.parseQueueSize(downloadQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }

        queueToggleRow(
          titleKey: "Limit active seeds",
          isOn: $seedQueueEnabled,
          text: $seedQueueSizeText
        )
        if seedQueueEnabled
          && DaemonSettingsValidationPolicy.parseQueueSize(seedQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      } else {
        let queueBinding = Binding<Bool>(
          get: { downloadQueueEnabled || seedQueueEnabled },
          set: { enabled in
            downloadQueueEnabled = enabled
            seedQueueEnabled = enabled
          }
        )
        Toggle(L10n.string("Enable torrent queueing"), isOn: queueBinding)

        numericSettingRow(
          titleKey: "Max active downloads",
          text: $downloadQueueSizeText,
          prompt: "1–10000",
          disabled: !queueBinding.wrappedValue
        )
        if queueBinding.wrappedValue
          && DaemonSettingsValidationPolicy.parseQueueSize(downloadQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }

        numericSettingRow(
          titleKey: "Max active seeds",
          text: $seedQueueSizeText,
          prompt: "1–10000",
          disabled: !queueBinding.wrappedValue
        )
        if queueBinding.wrappedValue
          && DaemonSettingsValidationPolicy.parseQueueSize(seedQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }

      numericSettingRow(
        titleKey: "Disk cache size",
        text: $cacheSizeMBText,
        prompt: "0–4096",
        unit: "MB"
      )
      if DaemonSettingsValidationPolicy.parseCacheSizeMB(cacheSizeMBText) == nil {
        Text("Enter a disk cache size between 0 and 4096 MB.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
    }
  }

  private func actionsFooterSection(for config: SessionConfig) -> some View {
    Section {
      HStack {
        Text(footerSummary(for: config))
          .font(.caption)
          .foregroundStyle(.secondary)

        if hasUnsavedChanges {
          Text("Unsaved changes")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(.orange.opacity(0.16)))
            .foregroundStyle(.orange)
        }

        Spacer()

        Button("Reset") {
          syncDrafts(from: config)
          lastSyncedProfileID = appState.selectedProfileID
          notifyDirtyState()
        }
        .buttonStyle(.bordered)
        .disabled(!hasUnsavedChanges || appState.isUpdatingDaemonSettings)

        Button("Apply Daemon Settings") {
          Task { _ = await applyChanges() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!isInputValid || appState.isUpdatingDaemonSettings)
      }
    }
  }

  private var disconnectedSection: some View {
    Section("Daemon & Network") {
      Text(
        L10n.format(
          "Connect to a %@ daemon to view and configure directories, peer port, "
            + "encryption, queues, and disk cache.",
          appState.selectedProfile.engine.displayName
        )
      )
      .font(.callout)
      .foregroundStyle(.secondary)
    }
  }

  private func numericSettingRow(
    titleKey: String,
    text: Binding<String>,
    prompt: String,
    unit: String? = nil,
    disabled: Bool = false
  ) -> some View {
    HStack(spacing: 10) {
      Text(L10n.string(titleKey))
      Spacer()
      TextField("", text: text, prompt: Text(verbatim: prompt))
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
        .disabled(disabled)
        .accessibilityLabel(L10n.string(titleKey))
      if let unit {
        Text(verbatim: unit)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func queueToggleRow(
    titleKey: String,
    isOn: Binding<Bool>,
    text: Binding<String>
  ) -> some View {
    HStack(spacing: 10) {
      Toggle(L10n.string(titleKey), isOn: isOn)
      Spacer()
      TextField("", text: text, prompt: Text(verbatim: "1–10000"))
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
        .disabled(!isOn.wrappedValue)
        .accessibilityLabel(L10n.string(titleKey))
    }
  }

  private func footerSummary(for config: SessionConfig) -> String {
    if config.version.isEmpty {
      return L10n.string("DHT/PEX/LPD locked in PT Safety")
    }
    return L10n.format(
      "%@ %@ · DHT/PEX/LPD locked in PT Safety",
      appState.selectedProfile.engine.displayName,
      config.version
    )
  }

  private func chooseDirectory(initialPath: String, onSelect: (String) -> Void) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L10n.string("Choose Folder")
    let trimmed = initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty,
      let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(trimmed)
    {
      panel.directoryURL = directoryURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      onSelect(url.path)
    }
  }

  private var syncKey: ConfigSyncKey? {
    guard let config = appState.sessionConfig else { return nil }
    return ConfigSyncKey(
      profileID: appState.selectedProfileID,
      downloadDir: config.downloadDir,
      incompleteDirEnabled: config.incompleteDirEnabled,
      incompleteDir: config.incompleteDir,
      renamePartialFiles: config.renamePartialFiles,
      peerPort: config.peerPort,
      peerPortRandomOnStart: config.peerPortRandomOnStart,
      portForwardingEnabled: config.portForwardingEnabled,
      utpEnabled: config.utpEnabled,
      encryption: config.encryption,
      peerLimitGlobal: config.peerLimitGlobal,
      peerLimitPerTorrent: config.peerLimitPerTorrent,
      downloadQueueEnabled: config.downloadQueueEnabled,
      downloadQueueSize: config.downloadQueueSize,
      seedQueueEnabled: config.seedQueueEnabled,
      seedQueueSize: config.seedQueueSize,
      cacheSizeMB: config.cacheSizeMB
    )
  }

  private var isInputValid: Bool {
    DaemonSettingsValidationPolicy.isValid(
      downloadDir: downloadDir,
      incompleteDirEnabled: incompleteDirEnabled,
      incompleteDir: incompleteDir,
      peerPortRandomOnStart: peerPortRandomOnStart,
      peerPortText: peerPortText,
      peerLimitGlobalText: peerLimitGlobalText,
      peerLimitPerTorrentText: peerLimitPerTorrentText,
      downloadQueueEnabled: downloadQueueEnabled,
      downloadQueueSizeText: downloadQueueSizeText,
      seedQueueEnabled: seedQueueEnabled,
      seedQueueSizeText: seedQueueSizeText,
      cacheSizeMBText: cacheSizeMBText
    )
  }

  private var currentDraft: DaemonSettingsDraft {
    DaemonSettingsDraft(
      downloadDir: downloadDir,
      incompleteDirEnabled: incompleteDirEnabled,
      incompleteDir: incompleteDir,
      renamePartialFiles: renamePartialFiles,
      peerPortText: peerPortText,
      peerPortRandomOnStart: peerPortRandomOnStart,
      portForwardingEnabled: portForwardingEnabled,
      utpEnabled: utpEnabled,
      encryption: encryption,
      peerLimitGlobalText: peerLimitGlobalText,
      peerLimitPerTorrentText: peerLimitPerTorrentText,
      downloadQueueEnabled: downloadQueueEnabled,
      downloadQueueSizeText: downloadQueueSizeText,
      seedQueueEnabled: seedQueueEnabled,
      seedQueueSizeText: seedQueueSizeText,
      cacheSizeMBText: cacheSizeMBText
    )
  }

  private var hasUnsavedChanges: Bool {
    DaemonSettingsDraftPolicy.hasUnsavedChanges(
      draft: currentDraft,
      config: appState.sessionConfig
    )
  }

  private func notifyDirtyState() {
    onDirtyStateChanged?(
      SettingsTabDirtyRegistration(
        isDirty: hasUnsavedChanges,
        subjectName: appState.selectedProfile.name,
        commit: { postSaveAction in
          Task {
            if await applyChanges() {
              postSaveAction()
            }
          }
        },
        discard: {
          if let config = appState.sessionConfig {
            syncDrafts(from: config)
            lastSyncedProfileID = appState.selectedProfileID
          }
          notifyDirtyState()
        }
      )
    )
  }

  private func syncDrafts(from config: SessionConfig) {
    downloadDir = config.downloadDir
    incompleteDirEnabled = config.incompleteDirEnabled
    incompleteDir = config.incompleteDir
    renamePartialFiles = config.renamePartialFiles
    peerPortText = "\(config.peerPort)"
    peerPortRandomOnStart = config.peerPortRandomOnStart
    portForwardingEnabled = config.portForwardingEnabled
    utpEnabled = config.utpEnabled
    encryption = config.encryption
    peerLimitGlobalText = "\(config.peerLimitGlobal)"
    peerLimitPerTorrentText = "\(config.peerLimitPerTorrent)"
    downloadQueueEnabled = config.downloadQueueEnabled
    downloadQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.downloadQueueSize
    )
    seedQueueEnabled = config.seedQueueEnabled
    seedQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.seedQueueSize
    )
    cacheSizeMBText = "\(config.cacheSizeMB)"
    lastSyncedDraft = DaemonSettingsDraft(from: config)
  }

  private func applyChanges() async -> Bool {
    guard
      let update = DaemonSettingsValidationPolicy.buildSessionUpdate(
        downloadDir: downloadDir,
        incompleteDirEnabled: incompleteDirEnabled,
        incompleteDir: incompleteDir,
        renamePartialFiles: renamePartialFiles,
        peerPortRandomOnStart: peerPortRandomOnStart,
        peerPortText: peerPortText,
        portForwardingEnabled: portForwardingEnabled,
        utpEnabled: utpEnabled,
        encryption: encryption,
        peerLimitGlobalText: peerLimitGlobalText,
        peerLimitPerTorrentText: peerLimitPerTorrentText,
        downloadQueueEnabled: downloadQueueEnabled,
        downloadQueueSizeText: downloadQueueSizeText,
        seedQueueEnabled: seedQueueEnabled,
        seedQueueSizeText: seedQueueSizeText,
        cacheSizeMBText: cacheSizeMBText
      )
    else {
      return false
    }
    let succeeded = await appState.updateDaemonSettings(update)
    if succeeded, let config = appState.sessionConfig {
      syncDrafts(from: config)
      lastSyncedProfileID = appState.selectedProfileID
      notifyDirtyState()
    }
    return succeeded
  }
}

// MARK: - Bandwidth Tab

struct BandwidthSettingsDraft: Equatable, Sendable {
  var speedLimitDownEnabled: Bool
  var speedLimitDownText: String
  var speedLimitUpEnabled: Bool
  var speedLimitUpText: String
  var altSpeedEnabled: Bool
  var altSpeedDownText: String
  var altSpeedUpText: String
  var altSpeedTimeEnabled: Bool
  var beginHour: Int
  var beginMinute: Int
  var endHour: Int
  var endMinute: Int
  var scheduleDays: AltSpeedScheduleDays

  init(
    speedLimitDownEnabled: Bool,
    speedLimitDownText: String,
    speedLimitUpEnabled: Bool,
    speedLimitUpText: String,
    altSpeedEnabled: Bool,
    altSpeedDownText: String,
    altSpeedUpText: String,
    altSpeedTimeEnabled: Bool,
    beginHour: Int,
    beginMinute: Int,
    endHour: Int,
    endMinute: Int,
    scheduleDays: AltSpeedScheduleDays
  ) {
    self.speedLimitDownEnabled = speedLimitDownEnabled
    self.speedLimitDownText = speedLimitDownText
    self.speedLimitUpEnabled = speedLimitUpEnabled
    self.speedLimitUpText = speedLimitUpText
    self.altSpeedEnabled = altSpeedEnabled
    self.altSpeedDownText = altSpeedDownText
    self.altSpeedUpText = altSpeedUpText
    self.altSpeedTimeEnabled = altSpeedTimeEnabled
    self.beginHour = beginHour
    self.beginMinute = beginMinute
    self.endHour = endHour
    self.endMinute = endMinute
    self.scheduleDays = scheduleDays
  }

  init(from config: SessionConfig) {
    self.speedLimitDownEnabled = config.speedLimitDownEnabled
    self.speedLimitDownText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitDown)
    self.speedLimitUpEnabled = config.speedLimitUpEnabled
    self.speedLimitUpText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitUp)
    self.altSpeedEnabled = config.altSpeedEnabled
    self.altSpeedDownText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedDown)
    self.altSpeedUpText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedUp)
    self.altSpeedTimeEnabled = config.altSpeedTimeEnabled
    self.beginHour = config.altSpeedTimeBegin / 60
    self.beginMinute = config.altSpeedTimeBegin % 60
    self.endHour = config.altSpeedTimeEnd / 60
    self.endMinute = config.altSpeedTimeEnd % 60
    self.scheduleDays = config.altSpeedScheduleDays
  }
}

enum BandwidthSettingsDraftPolicy {
  static func hasUnsavedChanges(draft: BandwidthSettingsDraft, config: SessionConfig?) -> Bool {
    guard let config else { return false }
    return draft != BandwidthSettingsDraft(from: config)
  }

  static func shouldResync(
    lastSyncedProfileID: UUID?,
    currentProfileID: UUID,
    draft: BandwidthSettingsDraft,
    lastSyncedDraft: BandwidthSettingsDraft?
  ) -> Bool {
    guard let lastSyncedProfileID, let lastSyncedDraft else { return true }
    if lastSyncedProfileID != currentProfileID { return true }
    return draft == lastSyncedDraft
  }
}

private struct BandwidthSettingsTab: View {
  private struct ConfigSyncKey: Equatable {
    let profileID: UUID
    let speedLimitDownEnabled: Bool
    let speedLimitDown: Int
    let speedLimitUpEnabled: Bool
    let speedLimitUp: Int
    let altSpeedEnabled: Bool
    let altSpeedDown: Int
    let altSpeedUp: Int
    let altSpeedTimeEnabled: Bool
    let altSpeedTimeBegin: Int
    let altSpeedTimeEnd: Int
    let altSpeedTimeDay: Int
  }

  @Environment(AppState.self) private var appState

  var onDirtyStateChanged: ((SettingsTabDirtyRegistration) -> Void)? = nil

  @State private var lastSyncedProfileID: UUID?
  @State private var lastSyncedDraft: BandwidthSettingsDraft?
  @State private var speedLimitDownEnabled: Bool = false
  @State private var speedLimitDownText: String = ""
  @State private var speedLimitUpEnabled: Bool = false
  @State private var speedLimitUpText: String = ""
  @State private var altSpeedEnabled: Bool = false
  @State private var altSpeedDownText: String = "50"
  @State private var altSpeedUpText: String = "50"
  @State private var altSpeedTimeEnabled: Bool = false
  @State private var beginHour: Int = 9
  @State private var beginMinute: Int = 0
  @State private var endHour: Int = 17
  @State private var endMinute: Int = 0
  @State private var scheduleDays: AltSpeedScheduleDays = .everyDay

  private let minuteSteps: [Int] = [0, 15, 30, 45]

  var body: some View {
    Form {
      if let config = appState.sessionConfig {
        globalSpeedLimitsSection
        turtleModeSection
        scheduledTurtleModeSection
        applyActionsSection(for: config)
      } else {
        disconnectedSection
      }
    }
    .formStyle(.grouped)
    .onAppear {
      notifyDirtyState()
    }
    .onChange(of: currentDraft) { _, _ in
      notifyDirtyState()
    }
    .onChange(of: appState.sessionConfig) { _, _ in
      notifyDirtyState()
    }
    .task(id: syncKey) {
      if let config = appState.sessionConfig {
        let profileID = appState.selectedProfileID
        if BandwidthSettingsDraftPolicy.shouldResync(
          lastSyncedProfileID: lastSyncedProfileID,
          currentProfileID: profileID,
          draft: currentDraft,
          lastSyncedDraft: lastSyncedDraft
        ) {
          syncDrafts(from: config)
          lastSyncedProfileID = profileID
        }
      } else {
        lastSyncedProfileID = nil
        lastSyncedDraft = nil
      }
      notifyDirtyState()
    }
  }

  private var globalSpeedLimitsSection: some View {
    Section(L10n.format("Global Speed Limits (%@)", appState.selectedProfile.name)) {
      speedLimitToggleRow(
        title: "Limit global download speed",
        isOn: $speedLimitDownEnabled,
        text: $speedLimitDownText
      )
      if speedLimitDownEnabled
        && GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitDownText) == nil
      {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
      speedLimitToggleRow(
        title: "Limit global upload speed",
        isOn: $speedLimitUpEnabled,
        text: $speedLimitUpText
      )
      if speedLimitUpEnabled
        && GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitUpText) == nil
      {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
    }
  }

  private var turtleModeSection: some View {
    let description = L10n.string(
      "Temporarily cap global speeds during calls or gaming without pausing active seeding."
    )
    return Section("Turtle Mode (Alternative Speed Limits)") {
      Toggle(isOn: $altSpeedEnabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Enable Turtle Mode now")
            .font(.headline)
          Text(description)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      speedLimitFieldRow(title: "Alternative download limit", text: $altSpeedDownText)
      if GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedDownText) == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
      speedLimitFieldRow(title: "Alternative upload limit", text: $altSpeedUpText)
      if GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedUpText) == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
    }
  }

  private var scheduledTurtleModeSection: some View {
    Section("Scheduled Turtle Mode") {
      Toggle("Automatically switch Turtle Mode on a schedule", isOn: $altSpeedTimeEnabled)

      if altSpeedTimeEnabled {
        scheduleTimeWindowRow
        scheduleDaysPicker
      }
    }
  }

  private var scheduleTimeWindowRow: some View {
    HStack(spacing: 12) {
      Text("From")
        .frame(width: 44, alignment: .leading)
      timePickerRow(hour: $beginHour, minute: $beginMinute)
      Spacer()
      Text("To")
        .frame(width: 24, alignment: .leading)
      timePickerRow(hour: $endHour, minute: $endMinute)
    }
  }

  @ViewBuilder
  private var scheduleDaysPicker: some View {
    if appState.backendCapabilities.supportsArbitraryTurtleScheduleDays {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Active Days")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Button("Every Day") { scheduleDays = .everyDay }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          Button("Weekdays") { scheduleDays = .weekdays }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          Button("Weekends") { scheduleDays = .weekends }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }

        HStack(spacing: 6) {
          ForEach(AltSpeedScheduleDays.orderedDays, id: \.shortName) { entry in
            scheduleDayButton(day: entry.day, shortName: entry.shortName)
          }
        }

        if scheduleDays.masked.isEmpty {
          Text("Select at least one day for scheduled Turtle Mode to activate.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }
    } else {
      Picker(
        "Active Days",
        selection: Binding(
          get: { TurtleSchedulePreset.nearest(for: scheduleDays) },
          set: { scheduleDays = $0.scheduleDays }
        )
      ) {
        ForEach(TurtleSchedulePreset.allCases) { preset in
          Text(L10n.string(preset.localizationKey)).tag(preset)
        }
      }
    }
  }

  private func scheduleDayButton(day: AltSpeedScheduleDays, shortName: String) -> some View {
    let selected = scheduleDays.contains(day)
    let fillColor: Color = selected ? Color.teal.opacity(0.18) : Color.primary.opacity(0.06)
    let borderColor: Color = selected ? Color.teal.opacity(0.5) : Color.clear
    let labelColor: Color = selected ? Color.teal : Color.secondary

    return Button {
      if selected {
        scheduleDays.remove(day)
      } else {
        scheduleDays.insert(day)
      }
    } label: {
      Text(L10n.string(shortName))
        .font(.caption.weight(.semibold))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(fillColor)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(borderColor, lineWidth: 0.75)
        )
        .foregroundStyle(labelColor)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(L10n.string(shortName))
    .accessibilityValue(selected ? L10n.string("Selected") : L10n.string("Unselected"))
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func applyActionsSection(for config: SessionConfig) -> some View {
    Section {
      HStack {
        Text(activeCapsSummary(for: config))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)

        if hasUnsavedChanges {
          Text("Unsaved changes")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(.orange.opacity(0.16)))
            .foregroundStyle(.orange)
        }

        Spacer()

        Button("Reset") {
          syncDrafts(from: config)
          lastSyncedProfileID = appState.selectedProfileID
          notifyDirtyState()
        }
        .buttonStyle(.bordered)
        .disabled(!hasUnsavedChanges || appState.isUpdatingGlobalBandwidth)

        Button("Apply Bandwidth Settings") {
          Task { _ = await applyChanges() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!isInputValid || appState.isUpdatingGlobalBandwidth)
      }
    }
  }

  private var disconnectedSection: some View {
    let message = L10n.format(
      "Connect to a %@ daemon to view and configure global speed limits and "
        + "scheduled Turtle Mode.",
      appState.selectedProfile.engine.displayName
    )
    return Section("Bandwidth & Turtle Mode") {
      Text(message)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
  }

  private func speedLimitToggleRow(
    title: String,
    isOn: Binding<Bool>,
    text: Binding<String>
  ) -> some View {
    HStack(spacing: 10) {
      Toggle(L10n.string(title), isOn: isOn)
      Spacer()
      TextField("KB/s", text: text)
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
        .disabled(!isOn.wrappedValue)
      Text("KB/s")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func speedLimitFieldRow(title: String, text: Binding<String>) -> some View {
    HStack(spacing: 10) {
      Text(L10n.string(title))
      Spacer()
      TextField("KB/s", text: text)
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
      Text("KB/s")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func activeCapsSummary(for config: SessionConfig) -> String {
    let downCap =
      config.effectiveDownloadCapKBps.map(Formatters.speedLimitKBps)
      ?? L10n.string("Unlimited")
    let upCap =
      config.effectiveUploadCapKBps.map(Formatters.speedLimitKBps)
      ?? L10n.string("Unlimited")
    return L10n.format("Active caps: ↓ %@ · ↑ %@", downCap, upCap)
  }

  private func timePickerRow(hour: Binding<Int>, minute: Binding<Int>) -> some View {
    let availableMinutes = Array(Set(minuteSteps + [minute.wrappedValue])).sorted()
    return HStack(spacing: 4) {
      Picker("Hour", selection: hour) {
        ForEach(0..<24, id: \.self) { h in
          Text(String(format: "%02d", h)).tag(h)
        }
      }
      .labelsHidden()
      .frame(width: 64)
      .accessibilityLabel(L10n.string("Hour"))

      Text(":")
        .font(.callout.monospacedDigit())
        .accessibilityHidden(true)

      Picker("Minute", selection: minute) {
        ForEach(availableMinutes, id: \.self) { m in
          Text(String(format: "%02d", m)).tag(m)
        }
      }
      .labelsHidden()
      .frame(width: 64)
      .accessibilityLabel(L10n.string("Minute"))
    }
  }

  private var syncKey: ConfigSyncKey? {
    guard let config = appState.sessionConfig else { return nil }
    return ConfigSyncKey(
      profileID: appState.selectedProfileID,
      speedLimitDownEnabled: config.speedLimitDownEnabled,
      speedLimitDown: config.speedLimitDown,
      speedLimitUpEnabled: config.speedLimitUpEnabled,
      speedLimitUp: config.speedLimitUp,
      altSpeedEnabled: config.altSpeedEnabled,
      altSpeedDown: config.altSpeedDown,
      altSpeedUp: config.altSpeedUp,
      altSpeedTimeEnabled: config.altSpeedTimeEnabled,
      altSpeedTimeBegin: config.altSpeedTimeBegin,
      altSpeedTimeEnd: config.altSpeedTimeEnd,
      altSpeedTimeDay: config.altSpeedTimeDay
    )
  }

  private var isInputValid: Bool {
    GlobalBandwidthValidationPolicy.isValid(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDownText: speedLimitDownText,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUpText: speedLimitUpText,
      altSpeedDownText: altSpeedDownText,
      altSpeedUpText: altSpeedUpText,
      altSpeedTimeEnabled: altSpeedTimeEnabled,
      scheduleDays: scheduleDays
    )
  }

  private var currentDraft: BandwidthSettingsDraft {
    BandwidthSettingsDraft(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDownText: speedLimitDownText,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUpText: speedLimitUpText,
      altSpeedEnabled: altSpeedEnabled,
      altSpeedDownText: altSpeedDownText,
      altSpeedUpText: altSpeedUpText,
      altSpeedTimeEnabled: altSpeedTimeEnabled,
      beginHour: beginHour,
      beginMinute: beginMinute,
      endHour: endHour,
      endMinute: endMinute,
      scheduleDays: scheduleDays
    )
  }

  private var hasUnsavedChanges: Bool {
    BandwidthSettingsDraftPolicy.hasUnsavedChanges(
      draft: currentDraft,
      config: appState.sessionConfig
    )
  }

  private func notifyDirtyState() {
    onDirtyStateChanged?(
      SettingsTabDirtyRegistration(
        isDirty: hasUnsavedChanges,
        subjectName: appState.selectedProfile.name,
        commit: { postSaveAction in
          Task {
            if await applyChanges() {
              postSaveAction()
            }
          }
        },
        discard: {
          if let config = appState.sessionConfig {
            syncDrafts(from: config)
            lastSyncedProfileID = appState.selectedProfileID
          }
          notifyDirtyState()
        }
      )
    )
  }

  private func syncDrafts(from config: SessionConfig) {
    speedLimitDownEnabled = config.speedLimitDownEnabled
    speedLimitDownText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitDown)
    speedLimitUpEnabled = config.speedLimitUpEnabled
    speedLimitUpText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitUp)
    altSpeedEnabled = config.altSpeedEnabled
    altSpeedDownText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedDown)
    altSpeedUpText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedUp)
    altSpeedTimeEnabled = config.altSpeedTimeEnabled
    beginHour = config.altSpeedTimeBegin / 60
    beginMinute = config.altSpeedTimeBegin % 60
    endHour = config.altSpeedTimeEnd / 60
    endMinute = config.altSpeedTimeEnd % 60
    scheduleDays = config.altSpeedScheduleDays
    lastSyncedDraft = BandwidthSettingsDraft(from: config)
  }

  private func applyChanges() async -> Bool {
    guard isInputValid,
      let altDown = GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedDownText),
      let altUp = GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedUpText)
    else {
      return false
    }
    let downLimit = GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitDownText)
    let upLimit = GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitUpText)
    let beginMinutes = (beginHour * 60) + beginMinute
    let endMinutes = (endHour * 60) + endMinute

    let update = SessionUpdate(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDown: downLimit,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUp: upLimit,
      altSpeedEnabled: altSpeedEnabled,
      altSpeedDown: altDown,
      altSpeedUp: altUp,
      altSpeedTimeEnabled: altSpeedTimeEnabled,
      altSpeedTimeBegin: beginMinutes,
      altSpeedTimeEnd: endMinutes,
      altSpeedTimeDay: scheduleDays.masked.rawValue
    )
    let succeeded = await appState.updateGlobalBandwidth(
      update,
      successMessage: L10n.string("Saved global bandwidth and Turtle Mode settings")
    )
    if succeeded, let config = appState.sessionConfig {
      syncDrafts(from: config)
      lastSyncedProfileID = appState.selectedProfileID
      notifyDirtyState()
    }
    return succeeded
  }
}

// MARK: - PT Safety Tab

struct LoadedOverrideEditorState: Equatable, Sendable {
  let hoursChoice: Double
  let customHoursText: String
  let ratioChoice: Double
  let customRatioText: String
}

enum HitAndRunOverrideEditorPolicy: Sendable {
  static let customSentinel: Double = -1.0

  static func formatHoursInput(_ hours: Double) -> String {
    let clamped = min(max(hours, 0), HitAndRunRule.maxSeedHours)
    if clamped.rounded() == clamped {
      return String(format: "%.0f", clamped)
    }
    return String(format: "%.1f", clamped)
  }

  static func formatRatioInput(_ ratio: Double) -> String {
    let clamped = min(max(ratio, 0), HitAndRunRule.maxTargetRatio)
    if abs((clamped * 100).rounded() - (clamped * 100)) < 0.0001 {
      return String(format: "%.2f", clamped)
    }
    return String(clamped)
  }

  static func parseValidHours(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed),
      value.isFinite,
      value > 0,
      value <= HitAndRunRule.maxSeedHours
    else {
      return nil
    }
    return value
  }

  static func parseValidRatio(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed),
      value.isFinite,
      value > 0,
      value <= HitAndRunRule.maxTargetRatio
    else {
      return nil
    }
    return value
  }

  static func loadChoices(
    from rule: HitAndRunRule,
    hourPresets: [Double],
    ratioPresets: [Double]
  ) -> LoadedOverrideEditorState {
    let hours = rule.minimumSeedHours ?? 0
    let hoursChoice: Double
    let customHoursText: String
    if hours <= 0 {
      hoursChoice = 0
      customHoursText = "72"
    } else if let matchedHours = hourPresets.first(where: { abs($0 - hours) < 0.001 }) {
      hoursChoice = matchedHours
      customHoursText = formatHoursInput(matchedHours)
    } else {
      hoursChoice = customSentinel
      customHoursText = formatHoursInput(hours)
    }

    let ratio = rule.targetRatio ?? 0
    let ratioChoice: Double
    let customRatioText: String
    if ratio <= 0 {
      ratioChoice = 0
      customRatioText = "1.00"
    } else if let matchedRatio = ratioPresets.first(where: { abs($0 - ratio) < 0.001 }) {
      ratioChoice = matchedRatio
      customRatioText = String(format: "%.2f", matchedRatio)
    } else {
      ratioChoice = customSentinel
      customRatioText = formatRatioInput(ratio)
    }

    return LoadedOverrideEditorState(
      hoursChoice: hoursChoice,
      customHoursText: customHoursText,
      ratioChoice: ratioChoice,
      customRatioText: customRatioText
    )
  }

  static func resolvedRule(
    isEnabled: Bool,
    hoursChoice: Double,
    customHoursText: String,
    ratioChoice: Double,
    customRatioText: String,
    conditionMode: HitAndRunRule.ConditionMode
  ) -> HitAndRunRule? {
    guard isEnabled else {
      return HitAndRunRule(
        isEnabled: false,
        minimumSeedHours: nil,
        targetRatio: nil,
        conditionMode: conditionMode
      )
    }

    let resolvedHours: Double?
    if hoursChoice < 0 {
      guard let parsed = parseValidHours(customHoursText) else { return nil }
      resolvedHours = parsed
    } else {
      resolvedHours = hoursChoice > 0 ? hoursChoice : nil
    }

    let resolvedRatio: Double?
    if ratioChoice < 0 {
      guard let parsed = parseValidRatio(customRatioText) else { return nil }
      resolvedRatio = parsed
    } else {
      resolvedRatio = ratioChoice > 0 ? ratioChoice : nil
    }

    guard resolvedHours != nil || resolvedRatio != nil else {
      return nil
    }

    return HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: resolvedHours,
      targetRatio: resolvedRatio,
      conditionMode: conditionMode
    )
  }

  static func canSave(
    hostText: String,
    isEnabled: Bool,
    hoursChoice: Double,
    customHoursText: String,
    ratioChoice: Double,
    customRatioText: String
  ) -> Bool {
    guard !TrackerHitAndRunOverride.normalizeHost(hostText).isEmpty else {
      return false
    }
    return resolvedRule(
      isEnabled: isEnabled,
      hoursChoice: hoursChoice,
      customHoursText: customHoursText,
      ratioChoice: ratioChoice,
      customRatioText: customRatioText,
      conditionMode: .either
    ) != nil
  }
}

private struct PTSafetySettingsTab: View {
  private enum CustomRuleField: Hashable {
    case hours
    case ratio
  }

  @Environment(AppState.self) private var appState
  @FocusState private var focusedCustomField: CustomRuleField?

  @State private var customHoursText: String = "72"
  @State private var customRatioText: String = "1.00"
  @State private var isUsingCustomHours: Bool = false
  @State private var isUsingCustomRatio: Bool = false

  @State private var editingOverrideID: UUID?
  @State private var overrideHostText: String = ""
  @State private var overrideEnabled: Bool = true
  @State private var overrideHoursChoice: Double = 120
  @State private var overrideCustomHoursText: String = "72"
  @State private var overrideRatioChoice: Double = 1.0
  @State private var overrideCustomRatioText: String = "1.00"
  @State private var overrideConditionMode: HitAndRunRule.ConditionMode = .either

  private let hourPresets: [Double] = [0, 24, 48, 72, 96, 120, 168, 336]
  private let ratioPresets: [Double] = [0, 0.5, 1.0, 1.5, 2.0]

  var body: some View {
    @Bindable var state = appState

    Form {
      Section {
        Toggle(isOn: $state.ptSafeModeEnabled) {
          VStack(alignment: .leading, spacing: 3) {
            Text("PT Safe Mode (Recommended)")
              .font(.headline)
            Text(
              L10n.string(
                "Automatically enforces PT Safe settings on connect to disable DHT, PEX, and LPD "
                  + "for full compliance with NexusPHP, Gazelle, and UNIT3D private trackers."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
      } header: {
        Text("Compliance Protection")
      }

      Section {
        Toggle(isOn: $state.hitAndRunPolicy.isEnabled) {
          VStack(alignment: .leading, spacing: 3) {
            Text("H&R Seeding Guardrails (Recommended)")
              .font(.headline)
            Text(
              L10n.string(
                "Master switch for tracking per-torrent seeding time and warning before pausing "
                  + "or removing torrents under default or per-tracker H&R rules."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }

        if appState.hitAndRunPolicy.isEnabled {
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Architecture Presets")
              Text("Apply standard NexusPHP, UNIT3D, or Gazelle H&R templates.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            let matchingPreset = HitAndRunPreset.matchingPreset(
              for: appState.hitAndRunPolicy.defaultRule
            )
            Menu(matchingPreset?.title ?? L10n.string("Choose Preset...")) {
              ForEach(HitAndRunPreset.builtInPresets) { preset in
                Button {
                  appState.hitAndRunPolicy.defaultRule = preset.rule
                  syncDefaultCustomFields()
                } label: {
                  if preset.matches(appState.hitAndRunPolicy.defaultRule) {
                    Label(preset.title, systemImage: "checkmark")
                  } else {
                    Text(preset.title)
                  }
                }
              }
            }
            .controlSize(.small)
          }

          Picker("Minimum Seeding Duration", selection: defaultHoursSelectionBinding) {
            ForEach(hourPresets, id: \.self) { hours in
              Text(hoursPresetLabel(hours)).tag(hours)
            }
            Text("Custom...").tag(-1.0)
          }

          if isUsingCustomHours {
            HStack(spacing: 8) {
              Text("Custom Hours (max 87,600)")
                .font(.caption)
                .foregroundStyle(.secondary)
              Spacer()
              TextField("Hours", text: $customHoursText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 80)
                .focused($focusedCustomField, equals: .hours)
                .onSubmit { applyCustomDefaultHours() }
              Button("Apply") {
                applyCustomDefaultHours()
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(parseValidHours(customHoursText) == nil)
            }
          }

          Picker("Target Share Ratio", selection: defaultRatioSelectionBinding) {
            ForEach(ratioPresets, id: \.self) { ratio in
              Text(ratioPresetLabel(ratio)).tag(ratio)
            }
            Text("Custom...").tag(-1.0)
          }

          if isUsingCustomRatio {
            HStack(spacing: 8) {
              Text("Custom Ratio (max 10,000)")
                .font(.caption)
                .foregroundStyle(.secondary)
              Spacer()
              TextField("Ratio", text: $customRatioText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 80)
                .focused($focusedCustomField, equals: .ratio)
                .onSubmit { applyCustomDefaultRatio() }
              Button("Apply") {
                applyCustomDefaultRatio()
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(parseValidRatio(customRatioText) == nil)
            }
          }

          if appState.hitAndRunPolicy.defaultRule.hasBothTargets {
            Picker("Clearance Rule", selection: $state.hitAndRunPolicy.defaultRule.conditionMode) {
              ForEach(HitAndRunRule.ConditionMode.allCases) { mode in
                Text(mode.pickerLabel).tag(mode)
              }
            }
          }

          Toggle(isOn: $state.hitAndRunPolicy.privateTorrentsOnly) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Apply default rule only to private torrents (private=1)")
              Text("Explicit per-tracker host overrides below always apply to matching trackers.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }

          Toggle(isOn: $state.hitAndRunPolicy.confirmBeforePausingProtected) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Confirm before pausing H&R-protected torrents")
              Text(
                L10n.string(
                  "When off, pausing an H&R-protected torrent proceeds immediately with an "
                    + "amber warning toast."
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }

          Toggle(isOn: $state.hitAndRunPolicy.allowExternalPauseOfProtected) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Allow external automation to pause H&R-protected torrents")
              Text(
                L10n.string(
                  "When off, MCP, CLI, and Shortcuts automation always spare H&R-protected "
                    + "torrents even if requested to pause all."
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
        }
      } header: {
        Text("Hit & Run (H&R) Guardrails")
      }

      if appState.hitAndRunPolicy.isEnabled {
        Section("Per-Tracker H&R Overrides") {
          if appState.hitAndRunPolicy.trackerOverrides.isEmpty {
            Text(
              L10n.string(
                "No tracker overrides yet. Add a tracker host below to enforce stricter hours "
                  + "(e.g. 120h / 168h) or exempt a no-H&R tracker."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          } else {
            ForEach(appState.hitAndRunPolicy.trackerOverrides) { item in
              HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                  Text(item.trackerHost)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                  Text(item.rule.summaryLabel)
                    .font(.caption2)
                    .foregroundStyle(item.rule.hasActiveTargets ? .orange : .secondary)
                }

                Spacer()

                Button("Edit") {
                  loadOverrideIntoEditor(item)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button {
                  if editingOverrideID == item.id {
                    resetOverrideEditor()
                  }
                  appState.removeTrackerOverride(id: item.id)
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove tracker override")
                .accessibilityLabel(L10n.format("Remove override for %@", item.trackerHost))
              }
            }
          }

          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
              TextField("tracker.example.com", text: $overrideHostText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))

              if !appState.knownTrackerHosts.isEmpty {
                Menu("Pick Host") {
                  ForEach(appState.knownTrackerHosts, id: \.self) { host in
                    Button(host) {
                      overrideHostText = host
                    }
                  }
                }
                .controlSize(.small)
              }
            }

            Toggle("Enforce H&R rule for this tracker (uncheck to exempt)", isOn: $overrideEnabled)
              .font(.caption)

            if overrideEnabled {
              HStack(spacing: 8) {
                Text("Quick Preset")
                  .font(.caption)
                  .foregroundStyle(.secondary)
                Spacer()
                Menu("Apply Preset") {
                  ForEach(HitAndRunPreset.builtInPresets) { preset in
                    Button(preset.title) {
                      applyPresetToOverrideEditor(preset)
                    }
                  }
                }
                .controlSize(.small)
              }

              HStack(spacing: 10) {
                Picker("Duration", selection: $overrideHoursChoice) {
                  ForEach(hourPresets, id: \.self) { hours in
                    Text(hoursPresetLabel(hours, markDefault: false)).tag(hours)
                  }
                  Text("Custom...").tag(HitAndRunOverrideEditorPolicy.customSentinel)
                }
                .controlSize(.small)

                Picker("Ratio", selection: $overrideRatioChoice) {
                  ForEach(ratioPresets, id: \.self) { ratio in
                    Text(ratioPresetLabel(ratio, markDefault: false)).tag(ratio)
                  }
                  Text("Custom...").tag(HitAndRunOverrideEditorPolicy.customSentinel)
                }
                .controlSize(.small)
              }

              if overrideHoursChoice < 0 {
                VStack(alignment: .leading, spacing: 4) {
                  HStack(spacing: 8) {
                    Text("Custom Hours (max 87,600)")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Hours", text: $overrideCustomHoursText)
                      .textFieldStyle(.roundedBorder)
                      .font(.caption.monospacedDigit())
                      .frame(width: 80)
                  }
                  if HitAndRunOverrideEditorPolicy.parseValidHours(overrideCustomHoursText) == nil {
                    Text("Enter a positive duration up to 87,600 hours.")
                      .font(.caption2)
                      .foregroundStyle(.orange)
                  }
                }
              }

              if overrideRatioChoice < 0 {
                VStack(alignment: .leading, spacing: 4) {
                  HStack(spacing: 8) {
                    Text("Custom Ratio (max 10,000)")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Ratio", text: $overrideCustomRatioText)
                      .textFieldStyle(.roundedBorder)
                      .font(.caption.monospacedDigit())
                      .frame(width: 80)
                  }
                  if HitAndRunOverrideEditorPolicy.parseValidRatio(overrideCustomRatioText) == nil {
                    Text("Enter a positive share ratio up to 10,000.")
                      .font(.caption2)
                      .foregroundStyle(.orange)
                  }
                }
              }

              let previewRule = HitAndRunOverrideEditorPolicy.resolvedRule(
                isEnabled: overrideEnabled,
                hoursChoice: overrideHoursChoice,
                customHoursText: overrideCustomHoursText,
                ratioChoice: overrideRatioChoice,
                customRatioText: overrideCustomRatioText,
                conditionMode: overrideConditionMode
              )
              if previewRule?.hasBothTargets == true {
                Picker("Condition", selection: $overrideConditionMode) {
                  ForEach(HitAndRunRule.ConditionMode.allCases) { mode in
                    Text(mode.shortLabel).tag(mode)
                  }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
              } else if overrideHoursChoice == 0 && overrideRatioChoice == 0 {
                Text(
                  L10n.string(
                    "Set at least a minimum seeding duration or a target share ratio, "
                      + "or uncheck to exempt this tracker."
                  )
                )
                .font(.caption2)
                .foregroundStyle(.orange)
              }
            }

            HStack {
              Spacer()
              if editingOverrideID != nil {
                Button("Cancel") {
                  resetOverrideEditor()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
              Button(
                editingOverrideID == nil
                  ? L10n.string("Add Override") : L10n.string("Save Override")
              ) {
                saveTrackerOverride()
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(
                !HitAndRunOverrideEditorPolicy.canSave(
                  hostText: overrideHostText,
                  isEnabled: overrideEnabled,
                  hoursChoice: overrideHoursChoice,
                  customHoursText: overrideCustomHoursText,
                  ratioChoice: overrideRatioChoice,
                  customRatioText: overrideCustomRatioText
                )
              )
            }
          }
          .padding(.vertical, 4)
        }
      }

      Section(L10n.format("Live Daemon Status (%@)", appState.selectedProfile.name)) {
        if let config = appState.sessionConfig {
          protocolRow(title: "DHT (dht-enabled)", enabled: config.dhtEnabled)
          protocolRow(title: "PEX (pex-enabled)", enabled: config.pexEnabled)
          protocolRow(title: "LPD (lpd-enabled)", enabled: config.lpdEnabled)

          HStack {
            if config.isPTSafe {
              Label(
                "All public peer discovery protocols are disabled.",
                systemImage: "checkmark.shield.fill"
              )
              .font(.caption)
              .foregroundStyle(.green)
            } else {
              Label(
                L10n.format(
                  "Warning: %@ currently enabled!",
                  config.unsafeProtocols.joined(separator: ", ")
                ),
                systemImage: "exclamationmark.shield.fill"
              )
              .font(.caption)
              .foregroundStyle(.orange)
            }

            Spacer()

            Button("Enforce PT Safe Now") {
              Task { await appState.enforcePTSafeModeNow() }
            }
            .buttonStyle(.borderedProminent)
            .tint(config.isPTSafe ? .accentColor : .orange)
            .controlSize(.small)
          }
        } else {
          Text(
            L10n.format(
              "Connect to a %@ daemon to inspect live DHT/PEX/LPD settings.",
              appState.selectedProfile.engine.displayName
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      Section("Peer Port & Connectability") {
        if let config = appState.sessionConfig {
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
              Text("Listening Port (peer-port)")
              Text(
                L10n.format(
                  "Forward TCP/UDP port %lld on your router so private trackers mark your client "
                    + "as Connectable: Yes.",
                  config.peerPort
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }

            Spacer()

            PortStatusBadge(
              reachability: appState.portReachability,
              peerPort: config.peerPort,
              lastTestedAt: appState.lastPortTestedAt
            )

            Button("Test Port") {
              Task { await appState.testPortReachability() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(appState.portReachability.isTesting)
          }

          if case .failed(let reason) = appState.portReachability {
            Text(L10n.format("Port check error: %@", reason))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } else {
          Text(
            L10n.format(
              "Connect to a %@ daemon to test incoming peer-port reachability.",
              appState.selectedProfile.engine.displayName
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
    .onAppear {
      syncDefaultCustomFields()
    }
    .onChange(of: focusedCustomField) { previousField, _ in
      if previousField == .hours {
        applyCustomDefaultHours()
      } else if previousField == .ratio {
        applyCustomDefaultRatio()
      }
    }
    .onDisappear {
      if isUsingCustomHours {
        applyCustomDefaultHours()
      }
      if isUsingCustomRatio {
        applyCustomDefaultRatio()
      }
    }
  }

  private var defaultHoursSelectionBinding: Binding<Double> {
    Binding(
      get: {
        if isUsingCustomHours { return -1.0 }
        let current = appState.hitAndRunPolicy.defaultRule.minimumSeedHours ?? 0
        return hourPresets.contains(current) ? current : -1.0
      },
      set: { newValue in
        if newValue < 0 {
          isUsingCustomHours = true
          let current = appState.hitAndRunPolicy.defaultRule.minimumSeedHours ?? 72
          customHoursText = formatHoursInput(current)
        } else {
          isUsingCustomHours = false
          appState.hitAndRunPolicy.defaultRule.minimumSeedHours = newValue > 0 ? newValue : nil
        }
      }
    )
  }

  private var defaultRatioSelectionBinding: Binding<Double> {
    Binding(
      get: {
        if isUsingCustomRatio { return -1.0 }
        let current = appState.hitAndRunPolicy.defaultRule.targetRatio ?? 0
        return ratioPresets.contains(where: { abs($0 - current) < 0.001 }) ? current : -1.0
      },
      set: { newValue in
        if newValue < 0 {
          isUsingCustomRatio = true
          let current = appState.hitAndRunPolicy.defaultRule.targetRatio ?? 1.0
          customRatioText = String(format: "%.2f", current)
        } else {
          isUsingCustomRatio = false
          appState.hitAndRunPolicy.defaultRule.targetRatio = newValue > 0 ? newValue : nil
        }
      }
    )
  }

  private func syncDefaultCustomFields() {
    let hours = appState.hitAndRunPolicy.defaultRule.minimumSeedHours ?? 0
    isUsingCustomHours = !hourPresets.contains(hours)
    if hours > 0 {
      customHoursText = formatHoursInput(hours)
    }

    let ratio = appState.hitAndRunPolicy.defaultRule.targetRatio ?? 0
    isUsingCustomRatio = !ratioPresets.contains(where: { abs($0 - ratio) < 0.001 })
    if ratio > 0 {
      customRatioText = String(format: "%.2f", ratio)
    }
  }

  private func applyCustomDefaultHours() {
    guard let value = parseValidHours(customHoursText) else { return }
    appState.hitAndRunPolicy.defaultRule.minimumSeedHours = value
    appState.hitAndRunPolicy.defaultRule.isEnabled = true
    isUsingCustomHours = !hourPresets.contains(value)
  }

  private func applyCustomDefaultRatio() {
    guard let value = parseValidRatio(customRatioText) else { return }
    appState.hitAndRunPolicy.defaultRule.targetRatio = value
    appState.hitAndRunPolicy.defaultRule.isEnabled = true
    isUsingCustomRatio = !ratioPresets.contains(where: { abs($0 - value) < 0.001 })
  }

  private func loadOverrideIntoEditor(_ item: TrackerHitAndRunOverride) {
    let loaded = HitAndRunOverrideEditorPolicy.loadChoices(
      from: item.rule,
      hourPresets: hourPresets,
      ratioPresets: ratioPresets
    )
    editingOverrideID = item.id
    overrideHostText = item.trackerHost
    overrideEnabled = item.rule.isEnabled
    overrideHoursChoice = loaded.hoursChoice
    overrideCustomHoursText = loaded.customHoursText
    overrideRatioChoice = loaded.ratioChoice
    overrideCustomRatioText = loaded.customRatioText
    overrideConditionMode = item.rule.conditionMode
  }

  private func applyPresetToOverrideEditor(_ preset: HitAndRunPreset) {
    let loaded = HitAndRunOverrideEditorPolicy.loadChoices(
      from: preset.rule,
      hourPresets: hourPresets,
      ratioPresets: ratioPresets
    )
    overrideEnabled = true
    overrideHoursChoice = loaded.hoursChoice
    overrideCustomHoursText = loaded.customHoursText
    overrideRatioChoice = loaded.ratioChoice
    overrideCustomRatioText = loaded.customRatioText
    overrideConditionMode = preset.rule.conditionMode
  }

  private func saveTrackerOverride() {
    let normalized = TrackerHitAndRunOverride.normalizeHost(overrideHostText)
    guard !normalized.isEmpty,
      let rule = HitAndRunOverrideEditorPolicy.resolvedRule(
        isEnabled: overrideEnabled,
        hoursChoice: overrideHoursChoice,
        customHoursText: overrideCustomHoursText,
        ratioChoice: overrideRatioChoice,
        customRatioText: overrideCustomRatioText,
        conditionMode: overrideConditionMode
      )
    else { return }
    let override = TrackerHitAndRunOverride(
      id: editingOverrideID ?? UUID(),
      trackerHost: normalized,
      rule: rule
    )
    appState.upsertTrackerOverride(override)
    resetOverrideEditor()
  }

  private func resetOverrideEditor() {
    editingOverrideID = nil
    overrideHostText = ""
    overrideEnabled = true
    overrideHoursChoice = 120
    overrideCustomHoursText = "72"
    overrideRatioChoice = 1.0
    overrideCustomRatioText = "1.00"
    overrideConditionMode = .either
  }

  private func hoursPresetLabel(_ hours: Double, markDefault: Bool = true) -> String {
    if hours <= 0 { return L10n.string("Off") }
    if abs(hours - 72) < 0.001 {
      return markDefault
        ? L10n.string("72 hours (Default)") : L10n.string("72 hours (3d)")
    }
    if abs(hours - 120) < 0.001 { return L10n.string("120 hours (5d)") }
    if abs(hours - 168) < 0.001 { return L10n.string("168 hours (7d)") }
    if abs(hours - 336) < 0.001 { return L10n.string("336 hours (14d)") }
    return L10n.format("%@ hours", formatHoursInput(hours))
  }

  private func ratioPresetLabel(_ ratio: Double, markDefault: Bool = true) -> String {
    if ratio <= 0 { return L10n.string("Off") }
    if abs(ratio - 1.0) < 0.001 {
      return markDefault ? L10n.string("1.00 (Default)") : "1.00"
    }
    return Formatters.ratio(ratio)
  }

  private func formatHoursInput(_ hours: Double) -> String {
    HitAndRunOverrideEditorPolicy.formatHoursInput(hours)
  }

  private func parseValidHours(_ text: String) -> Double? {
    HitAndRunOverrideEditorPolicy.parseValidHours(text)
  }

  private func parseValidRatio(_ text: String) -> Double? {
    HitAndRunOverrideEditorPolicy.parseValidRatio(text)
  }

  private func protocolRow(title: String, enabled: Bool) -> some View {
    HStack {
      Text(L10n.string(title))
      Spacer()
      Text(enabled ? L10n.string("Enabled (Risk)") : L10n.string("Disabled (Safe)"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(enabled ? .orange : .green)
    }
  }
}

// MARK: - General Tab

private struct GeneralSettingsTab: View {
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
            HStack(spacing: 8) {
              TextField(
                "Daemon default directory",
                text: $state.watchFolderSettings.autoAddDownloadDir
              )
              .textFieldStyle(.roundedBorder)
              .font(.system(size: 12, design: .monospaced))

              let presets = appState.downloadDirPresetsForActiveServer
              if !presets.isEmpty {
                Menu("Preset") {
                  Button("Daemon Default") {
                    appState.watchFolderSettings.autoAddDownloadDir = ""
                  }
                  Divider()
                  ForEach(presets, id: \.self) { preset in
                    Button(preset) {
                      appState.watchFolderSettings.autoAddDownloadDir = preset
                    }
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
    if let existing = appState.watchFolderSettings.trimmedAutoAddDownloadDir,
      let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(existing)
    {
      panel.directoryURL = directoryURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      appState.watchFolderSettings.autoAddDownloadDir = url.path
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

private struct SettingsWindowAccessor: NSViewRepresentable {
  let closeDelegate: SettingsWindowCloseDelegate
  let shouldAllowClose: () -> Bool
  let onWindowResolved: (NSWindow?) -> Void

  @MainActor
  final class Coordinator {
    weak var attachedWindow: NSWindow?
    let closeDelegate: SettingsWindowCloseDelegate

    init(closeDelegate: SettingsWindowCloseDelegate) {
      self.closeDelegate = closeDelegate
    }

    func attach(to window: NSWindow?, shouldAllowClose: @escaping () -> Bool) {
      closeDelegate.shouldAllowClose = shouldAllowClose
      guard let window else { return }
      if attachedWindow !== window {
        restoreOriginalDelegate()
        attachedWindow = window
      }
      if window.delegate !== closeDelegate {
        closeDelegate.originalDelegate = window.delegate
        window.delegate = closeDelegate
      }
    }

    func restoreOriginalDelegate() {
      if let window = attachedWindow, window.delegate === closeDelegate {
        window.delegate = closeDelegate.originalDelegate
      }
      attachedWindow = nil
    }
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(closeDelegate: closeDelegate)
  }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    DispatchQueue.main.async {
      context.coordinator.attach(to: view.window, shouldAllowClose: shouldAllowClose)
      onWindowResolved(view.window)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    DispatchQueue.main.async {
      context.coordinator.attach(to: nsView.window, shouldAllowClose: shouldAllowClose)
      onWindowResolved(nsView.window)
    }
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.restoreOriginalDelegate()
  }
}
