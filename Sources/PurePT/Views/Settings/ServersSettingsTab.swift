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

struct ServerProfilePasswordDraftState: Equatable, Sendable {
  private(set) var originalPassword: String = ""
  private(set) var didConfirmPendingReentryEdit: Bool = false
  var didRequestClearStoredPassword: Bool = false

  mutating func load(password: String) {
    originalPassword = password
    didConfirmPendingReentryEdit = false
    didRequestClearStoredPassword = false
  }

  mutating func applyRecoveredPassword(_ password: String) {
    originalPassword = password
    didConfirmPendingReentryEdit = false
  }

  mutating func recordEdit(
    newValue: String,
    hasPendingRestoredPasswordReentry: Bool
  ) {
    if hasPendingRestoredPasswordReentry {
      didConfirmPendingReentryEdit = true
    }
    if !newValue.isEmpty {
      didRequestClearStoredPassword = false
    }
  }

  mutating func handlePendingReentryChange() {
    didConfirmPendingReentryEdit = false
  }

  mutating func recordSaveResult(
    _ status: CredentialSaveStatus,
    installedPassword: String?
  ) {
    if let installedPassword {
      originalPassword = installedPassword
    }
    if !status.isFailure {
      didRequestClearStoredPassword = false
    }
    if status == .saved {
      didConfirmPendingReentryEdit = false
    }
  }

  func hasPasswordEdit(draftPassword: String) -> Bool {
    draftPassword != originalPassword
      || (didConfirmPendingReentryEdit && !draftPassword.isEmpty)
  }

  func confirmsRestoredPasswordReentry(
    draftPassword: String,
    hasPendingRestoredPasswordReentry: Bool
  ) -> Bool {
    hasPendingRestoredPasswordReentry
      && !draftPassword.isEmpty
      && hasPasswordEdit(draftPassword: draftPassword)
  }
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
    didRequestClearStoredPassword: Bool,
    hasPendingRestoredPasswordConfirmation: Bool = false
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
    return hasPendingCredentialSave
      || didRequestClearStoredPassword
      || hasPendingRestoredPasswordConfirmation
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
    from saved: ServerProfile?,
    originalPassword: String = "",
    clearRequested: Bool = false,
    passwordEdited: Bool = false
  ) -> ServerProfile {
    guard let saved else { return draft }
    var merged = draft
    // Recovery in the main window can replace a blank Settings placeholder.
    if !clearRequested && !passwordEdited && draft.password == originalPassword {
      merged.password = saved.password
    }
    merged.downloadDirPresets = saved.downloadDirPresets
    merged.remotePathMappings = saved.remotePathMappings
    merged.alternativeEndpoints = saved.alternativeEndpoints
    merged.activeEndpointID = saved.activeEndpointID
    return merged
  }

  static func credentialConfirmationReason(
    draft: ServerProfile,
    saved: ServerProfile?,
    keepingUnreadablePassword: Bool = false
  ) -> CredentialConfirmationReason? {
    guard let saved else { return nil }
    let hasPassword = !draft.password.isEmpty || keepingUnreadablePassword
    let trimmedDraftUser = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedSavedUser = saved.username.trimmingCharacters(in: .whitespacesAndNewlines)
    let usernameBecameEmpty = !trimmedSavedUser.isEmpty && trimmedDraftUser.isEmpty
    let passwordAddedWithoutUser = trimmedDraftUser.isEmpty && draft.password != saved.password
    if (usernameBecameEmpty || passwordAddedWithoutUser) && hasPassword {
      return .usernameClearedWithPassword
    }

    let normalizedDraftHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let normalizedSavedHost = saved.host.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if normalizedDraftHost != normalizedSavedHost
      && hasPassword
      && draft.password == saved.password
    {
      return .hostChanged(oldHost: saved.host, newHost: draft.host)
    }

    if saved.useHTTPS && !draft.useHTTPS && hasPassword && !draft.isLocal {
      return .downgradedToPlaintextHTTP(host: draft.host)
    }

    return nil
  }
}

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

struct ServersSettingsTab: View {
  @Environment(AppState.self) private var appState

  var onDirtyStateChanged: ((SettingsTabDirtyRegistration) -> Void)? = nil

  @State private var editingProfileID: UUID?
  @State private var draftProfile: ServerProfile = .defaultLocal
  @State private var draftPortText: String = "9091"
  @State private var passwordDraftState = ServerProfilePasswordDraftState()
  @State private var newPresetPath: String = ""
  @State private var newRemotePrefix: String = ""
  @State private var newLocalMountPrefix: String = ""
  @State private var isTestingConnection = false
  @State private var testStatusMessage: String?
  @State private var testSucceeded: Bool?
  @State private var pendingSwitchAction: PendingServerSwitchAction?
  @State private var pendingCredentialConfirmation: PendingCredentialSaveConfirmation?
  @State private var isConnectExistingSheetPresented = false

  private var passwordEditedInDraft: Bool {
    passwordDraftState.hasPasswordEdit(draftPassword: draftProfile.password)
  }

  private var hasPendingServerCredentialReentry: Bool {
    appState.hasPendingServerCredentialReentry(for: draftProfile.id)
  }

  private var hasPendingRestoredPasswordConfirmation: Bool {
    passwordDraftState.confirmsRestoredPasswordReentry(
      draftPassword: draftProfile.password,
      hasPendingRestoredPasswordReentry: hasPendingServerCredentialReentry
    )
  }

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
      didRequestClearStoredPassword: passwordDraftState.didRequestClearStoredPassword,
      hasPendingRestoredPasswordConfirmation: hasPendingRestoredPasswordConfirmation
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

          Button {
            isConnectExistingSheetPresented = true
          } label: {
            Image(systemName: "square.and.arrow.down")
          }
          .buttonStyle(.borderless)
          .help(L10n.string("Connect to an Existing Server…"))
          .accessibilityLabel(L10n.string("Connect to an Existing Server…"))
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

          if let savedProfile {
            ServerEndpointsSection(profile: savedProfile)
          }

          Section("Authentication (Optional)") {
            TextField("Username", text: $draftProfile.username)
            SecureField(
              "Password",
              text: Binding(
                get: { draftProfile.password },
                set: { newValue in
                  draftProfile.password = newValue
                  passwordDraftState.recordEdit(
                    newValue: newValue,
                    hasPendingRestoredPasswordReentry: hasPendingServerCredentialReentry
                  )
                }
              )
            )
            Label(
              "Password is stored securely in macOS Keychain, never in UserDefaults.",
              systemImage: "key.fill"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if let failure = appState.serverCredentialFailures[draftProfile.id],
              draftProfile.password.isEmpty
            {
              if passwordDraftState.didRequestClearStoredPassword {
                Text("Stored Keychain password will be cleared when you save.")
                  .font(.caption)
                  .foregroundStyle(.orange)
              } else {
                VStack(alignment: .leading, spacing: 6) {
                  Text(failure.redactedMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
                  HStack(spacing: 8) {
                    Text(
                      L10n.string(
                        "Existing Keychain password could not be loaded. Save preserves it unless "
                          + "cleared or replaced."
                      )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.string("Retry Keychain Access")) {
                      if appState.retryServerCredentialAccess(for: draftProfile.id) {
                        if let refreshed = appState.profiles.first(where: {
                          $0.id == draftProfile.id
                        }) {
                          draftProfile.password = refreshed.password
                          passwordDraftState.applyRecoveredPassword(refreshed.password)
                        }
                      }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Clear Stored Password", role: .destructive) {
                      passwordDraftState.didRequestClearStoredPassword = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                  }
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
    .onChange(of: savedProfile?.alternativeEndpoints) { _, newEndpoints in
      if let newEndpoints, newEndpoints != draftProfile.alternativeEndpoints {
        draftProfile.alternativeEndpoints = newEndpoints
      }
    }
    .onChange(of: savedProfile?.activeEndpointID) { _, newActiveID in
      if newActiveID != draftProfile.activeEndpointID {
        draftProfile.activeEndpointID = newActiveID
      }
    }
    .onChange(of: hasUnsavedChanges) { _, _ in
      notifyDirtyState()
    }
    .onChange(of: hasPendingServerCredentialReentry) { _, _ in
      passwordDraftState.handlePendingReentryChange()
    }
    .sheet(isPresented: $isConnectExistingSheetPresented) {
      ConnectExistingServerSheet()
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
    prepared = ServerProfileDraftPolicy.syncExternalPaths(
      into: prepared,
      from: savedProfile,
      originalPassword: passwordDraftState.originalPassword,
      clearRequested: passwordDraftState.didRequestClearStoredPassword,
      passwordEdited: passwordEditedInDraft
    )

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
    let clearStoredPasswordIfEmpty =
      passwordDraftState.didRequestClearStoredPassword
      || (passwordEditedInDraft && !appState.hasFailedCredentialLoad(for: normalized.id))

    if let reason = ServerProfileDraftPolicy.credentialConfirmationReason(
      draft: normalized,
      saved: savedProfile,
      keepingUnreadablePassword: normalized.password.isEmpty && !clearStoredPasswordIfEmpty
        && appState.hasFailedCredentialLoad(for: normalized.id)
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
    var profile = profile
    let passwordEdited = passwordEditedInDraft
    // Recovery may complete in the main window while the confirmation is open.
    if !clearStoredPasswordIfEmpty && !passwordEdited, let savedProfile {
      profile.password = savedProfile.password
    }
    let isReplacement =
      appState.hasFailedCredentialLoad(for: profile.id)
      && passwordEdited && !profile.password.isEmpty
    let confirmsReentry = passwordDraftState.confirmsRestoredPasswordReentry(
      draftPassword: draftProfile.password,
      hasPendingRestoredPasswordReentry: appState.hasPendingServerCredentialReentry(
        for: profile.id
      )
    )
    let status = appState.updateProfile(
      profile,
      clearStoredPasswordIfEmpty: clearStoredPasswordIfEmpty,
      explicitlyReplacePassword: isReplacement,
      confirmRestoredPasswordReentry: confirmsReentry && !profile.password.isEmpty
    )
    // A failed recovery leaves the saved profile untouched. Keep the path inputs
    // until the next attempt has actually installed their metadata.
    let didInstallDraft = !status.isFailure || savedProfile == profile
    if didInstallDraft {
      if didConsumePreset { newPresetPath = "" }
      if didConsumeMapping {
        newRemotePrefix = ""
        newLocalMountPrefix = ""
      }
      draftProfile = profile
      draftPortText = "\(profile.port)"
    }
    passwordDraftState.recordSaveResult(
      status,
      installedPassword: didInstallDraft ? profile.password : nil
    )

    if status.isFailure {
      notifyDirtyState()
      testSucceeded = false
      testStatusMessage = L10n.format(
        "Could not save password to Keychain: %@",
        SensitiveTextRedactor.redactSensitiveText(status.errorMessage ?? "")
      )
      return false
    }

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
      passwordDraftState.load(password: profile.password)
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
