import AppKit
import PurePTCore
import SwiftUI

/// Pure editing helpers for `TrackersSettingsTab` to keep validation and parsing testable.
enum TrackerProfileEditorPolicy: Sendable {
  // A comma after a query or fragment may be part of a nested URL. Require an
  // explicit separator instead of displaying its contents or a partial match.
  static func hasAmbiguousURLList(_ value: String) -> Bool {
    value.range(
      of: #"[?#][^\s]*,(?=[a-zA-Z][a-zA-Z0-9+.-]*://|[^\s,]*[.:][^\s,]+)"#,
      options: .regularExpression
    ) != nil
  }

  static func hostInput(_ value: String) -> (text: String, rejected: Bool) {
    guard value.contains(where: { "/?#@".contains($0) }) else { return (value, false) }
    let host = TrackerHostRule.redactedDisplayInput(value)
    return (host, host.isEmpty)
  }

  static func canConfirmDestination(_ destination: TrackerDestinationResolution) -> Bool {
    !destination.serverStatus.isMissing && !destination.directoryStatus.isMissingPreset
  }

  static func canToggleUnattendedRouting(
    draft: TrackerProfile,
    destination: TrackerDestinationResolution
  ) -> Bool {
    draft.unattendedRoutingEnabled || destination.canEnableUnattendedRouting
  }

  static func clearRoutingHold(in draft: TrackerProfile) -> TrackerProfile {
    var updated = draft
    updated.routingHoldReasons = []
    updated.unattendedRoutingEnabled = false
    return updated
  }

  static func setUnattendedRouting(
    _ enabled: Bool,
    in draft: TrackerProfile,
    destination: TrackerDestinationResolution
  ) -> TrackerProfile {
    var updated = draft
    updated.unattendedRoutingEnabled = enabled ? destination.canEnableUnattendedRouting : false
    return updated
  }

  static func selectServer(
    _ serverID: UUID?,
    in draft: TrackerProfile
  ) -> TrackerProfile {
    var updated = draft
    if updated.serverID != serverID {
      updated.serverID = serverID
      updated.unattendedRoutingEnabled = false
      if serverID == nil {
        updated.downloadDirectoryPreset = nil
      }
    }
    return updated
  }

  static func selectDirectoryPreset(
    _ preset: String?,
    in draft: TrackerProfile
  ) -> TrackerProfile {
    var updated = draft
    let normalized = TrackerProfile.normalizePresetPath(preset)
    if updated.downloadDirectoryPreset != normalized {
      updated.downloadDirectoryPreset = normalized
      updated.unattendedRoutingEnabled = false
    }
    return updated
  }

  static func parseLabelsText(_ text: String) -> [String] {
    let rawParts = text.components(separatedBy: CharacterSet(charactersIn: ",;\n\r"))
    return TrackerProfile.normalizeLabels(rawParts)
  }

  static func formatLabelsText(_ labels: [String]) -> String {
    labels.joined(separator: ", ")
  }

  static func hasUnsavedChanges(
    draft: TrackerProfile,
    saved: TrackerProfile?,
    labelsText: String,
    pendingHostText: String
  ) -> Bool {
    if !pendingHostText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return true
    }
    var normalizedDraft = draft
    normalizedDraft.labels = parseLabelsText(labelsText)
    guard let saved else {
      return !normalizedDraft.displayName.isEmpty
        || !normalizedDraft.hostRules.isEmpty
        || normalizedDraft.serverID != nil
        || normalizedDraft.downloadDirectoryPreset != nil
        || !normalizedDraft.labels.isEmpty
        || normalizedDraft.pausedPreference != .inherit
        || normalizedDraft.linkedHitAndRunOverrideID != nil
        || normalizedDraft.unattendedRoutingEnabled
    }
    return normalizedDraft != saved
  }

  static func makeDraft(
    from draft: TrackerProfile,
    labelsText: String
  ) -> TrackerProfile {
    var updated = draft
    updated.displayName = TrackerProfile.sanitizeDisplayName(draft.displayName)
    updated.labels = parseLabelsText(labelsText)
    updated.downloadDirectoryPreset = TrackerProfile.normalizePresetPath(
      draft.downloadDirectoryPreset
    )
    return updated
  }

  static func parseAndAppendHostRule(
    rawInput: String,
    matchKind: TrackerHostMatchKind,
    to rules: [TrackerHostRule]
  ) -> Result<[TrackerHostRule], TrackerProfileValidationError> {
    let parsed = TrackerHostRule.parse(
      rawInput, explicitMatchKind: matchKind == .domainSuffix ? .domainSuffix : nil
    )
    switch parsed {
    case .failure(let error):
      return .failure(.invalidHostRule(error))
    case .success(let rule):
      if rules.contains(rule) {
        return .failure(.duplicateHostInProfile(rule))
      }
      var updated = rules
      updated.append(rule)
      return .success(updated)
    }
  }
}

struct TrackersSettingsTab: View {
  @Environment(AppState.self) private var appState
  let onDirtyStateChanged: @MainActor (SettingsTabDirtyRegistration?) -> Void

  private enum ProfileSwitch {
    case select(UUID)
    case create
  }

  @State private var pendingSwitch: ProfileSwitch?
  @State private var selectedProfileID: UUID?
  @State private var draft = TrackerProfile(displayName: "", hostRules: [])
  @State private var labelsText = ""
  @State private var pendingHostText = ""
  @State private var rejectedHostPaste = false
  @State private var ambiguousPreview = false
  @State private var pendingHostMatchKind: TrackerHostMatchKind = .exact
  @State private var validationErrorMessage: String?
  @State private var previewInput = ""
  @State private var isRecoveryRestoreSheetPresented = false
  @State private var isResetUnreadableAlertPresented = false

  private var savedProfile: TrackerProfile? {
    guard let selectedProfileID else { return nil }
    return appState.trackerProfiles.first(where: { $0.id == selectedProfileID })
  }

  private var isDirty: Bool {
    rejectedHostPaste
      || TrackerProfileEditorPolicy.hasUnsavedChanges(
        draft: draft,
        saved: savedProfile,
        labelsText: labelsText,
        pendingHostText: pendingHostText
      )
  }

  private var selectedDraftServer: ServerProfile? {
    guard let serverID = draft.serverID else { return nil }
    return appState.profiles.first(where: { $0.id == serverID })
  }

  private var draftDestination: TrackerDestinationResolution {
    let candidate = TrackerProfileEditorPolicy.makeDraft(from: draft, labelsText: labelsText)
    return TrackerProfileResolver.resolveDestination(
      for: candidate,
      servers: appState.profiles,
      sessionDownloadDirsByServerID: appState.sessionDownloadDirsByServerID
    )
  }

  private var draftHitAndRun: TrackerProfileHitAndRunResolution {
    let candidate = TrackerProfileEditorPolicy.makeDraft(from: draft, labelsText: labelsText)
    return TrackerProfileResolver.resolveHitAndRun(for: candidate, policy: appState.hitAndRunPolicy)
  }

  private var availableDirectoryPresets: [String] {
    guard let server = selectedDraftServer else { return [] }
    var result: [String] = []
    var seen = Set<String>()
    for preset in server.downloadDirPresets {
      if let normalized = DownloadDirectoryCatalog.normalizePath(preset),
        seen.insert(normalized).inserted
      {
        result.append(normalized)
      }
    }
    return result
  }

  // Strip pasted URLs before the field can display any credentials or passkeys.
  private var hostInput: Binding<String> {
    Binding(
      get: { pendingHostText },
      set: { value in
        let input = TrackerProfileEditorPolicy.hostInput(value)
        pendingHostText = input.text
        rejectedHostPaste = input.rejected
        validationErrorMessage = nil
      }
    )
  }

  private var previewBinding: Binding<String> {
    Binding(
      get: { previewInput },
      set: { value in
        if value.contains(where: { "/?#@".contains($0) }) {
          ambiguousPreview = TrackerProfileEditorPolicy.hasAmbiguousURLList(value)
          previewInput =
            ambiguousPreview
            ? "" : TrackerProfileResolver.normalizeInputHosts([value]).joined(separator: ", ")
        } else {
          ambiguousPreview = false
          previewInput = value
        }
      }
    )
  }

  private var previewResult: TrackerResolutionResult {
    appState.resolveTrackerPreview(rawTrackers: [previewInput])
  }

  var body: some View {
    HSplitView {
      profileListColumn
        .frame(minWidth: 190, idealWidth: 210, maxWidth: 240)

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if appState.trackerProfilesUnreadable {
            VStack(alignment: .leading, spacing: 8) {
              Label(
                ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription,
                systemImage: "exclamationmark.triangle.fill"
              )
              .font(.caption)
              .foregroundStyle(.red)
              HStack(spacing: 8) {
                Button(L10n.string("Restore from Backup…")) {
                  isRecoveryRestoreSheetPresented = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(L10n.string("Preserve & Reset…"), role: .destructive) {
                  isResetUnreadableAlertPresented = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
          }
          editorSection
          previewSection
        }
        .padding(16)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onAppear {
      if selectedProfileID == nil, let first = appState.trackerProfiles.first {
        loadProfile(first)
      }
      publishDirtyState()
    }
    .onChange(of: isDirty) { _, _ in
      publishDirtyState()
    }
    .onChange(of: draft.displayName) { _, _ in
      publishDirtyState()
    }
    .onDisappear {
      onDirtyStateChanged(nil)
    }
    .alert(
      L10n.string("Unsaved Tracker Profile Changes"),
      isPresented: Binding(
        get: { pendingSwitch != nil },
        set: { if !$0 { pendingSwitch = nil } }
      ),
      presenting: pendingSwitch
    ) { action in
      Button(L10n.string("Save & Switch")) {
        if commitSave() { switchProfile(action) }
      }
      Button(L10n.string("Discard Changes"), role: .destructive) {
        switchProfile(action)
      }
      Button(L10n.string("Cancel"), role: .cancel) {}
    }
    .onChange(of: savedProfile?.routingHoldReasons) { _, holds in
      if let holds, !holds.isEmpty {
        draft.routingHoldReasons = holds
        draft.unattendedRoutingEnabled = false
      }
    }
    .sheet(isPresented: $isRecoveryRestoreSheetPresented) {
      SettingsRestoreSheet(
        isFromOnboarding: false,
        allowUnreadableTrackerProfilesRecovery: true
      )
    }
    .alert(
      L10n.string("Reset Unreadable Tracker Profiles?"),
      isPresented: $isResetUnreadableAlertPresented
    ) {
      Button(L10n.string("Preserve & Reset"), role: .destructive) {
        if appState.recoverUnreadableTrackerProfiles(replacingWith: []) == nil {
          startNewProfile()
        }
      }
      Button(L10n.string("Cancel"), role: .cancel) {}
    } message: {
      Text(
        L10n.string(
          "PurePT will preserve a copy of the unreadable data before replacing it with an empty "
            + "tracker profile list so you can save new profiles and resume unattended imports."
        )
      )
    }
  }

  private var profileListColumn: some View {
    VStack(spacing: 0) {
      List(selection: profileSelectionBinding) {
        ForEach(appState.trackerProfiles) { profile in
          let dest = TrackerProfileResolver.resolveDestination(
            for: profile,
            servers: appState.profiles,
            sessionDownloadDirsByServerID: appState.sessionDownloadDirsByServerID
          )
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
              Text(profile.displayName)
                .fontWeight(.medium)
                .lineLimit(1)
              if dest.isUnresolved {
                Image(systemName: "exclamationmark.triangle.fill")
                  .font(.caption2)
                  .foregroundStyle(.orange)
              }
            }
            if let primary = profile.primaryHostRule {
              Text(primary.displayPattern)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
          .padding(.vertical, 2)
          .tag(profile.id)
        }
      }
      .listStyle(.sidebar)

      Divider()

      HStack(spacing: 6) {
        Button {
          requestSwitch(.create)
        } label: {
          Image(systemName: "plus")
        }
        .help(L10n.string("New Tracker Profile"))

        Button {
          deleteSelectedProfile()
        } label: {
          Image(systemName: "minus")
        }
        .disabled(savedProfile == nil)
        .help(L10n.string("Delete Tracker Profile"))

        Spacer()
      }
      .padding(8)
    }
  }

  private var profileSelectionBinding: Binding<UUID?> {
    Binding(
      get: { selectedProfileID },
      set: { newID in
        guard let newID, newID != selectedProfileID else { return }
        requestSwitch(.select(newID))
      }
    )
  }

  private func requestSwitch(_ action: ProfileSwitch) {
    if isDirty {
      pendingSwitch = action
    } else {
      switchProfile(action)
    }
  }

  private func switchProfile(_ action: ProfileSwitch) {
    switch action {
    case .create:
      startNewProfile()
    case .select(let id):
      if let profile = appState.trackerProfiles.first(where: { $0.id == id }) {
        loadProfile(profile)
      }
    }
  }

  private var editorSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(
          savedProfile == nil
            ? L10n.string("New Tracker Profile")
            : L10n.string("Edit Tracker Profile")
        )
        .font(.headline)
        Spacer()
        if draftDestination.isUnresolved {
          Label(L10n.string("Unresolved"), systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
        }
      }

      if let validationErrorMessage {
        Text(validationErrorMessage)
          .font(.caption)
          .foregroundStyle(.red)
      }

      TextField(L10n.string("Display Name"), text: $draft.displayName)
        .textFieldStyle(.roundedBorder)

      hostRulesEditor
      destinationEditor

      TextField(L10n.string("Default Labels (comma-separated)"), text: $labelsText)
        .textFieldStyle(.roundedBorder)

      Picker(L10n.string("Paused Preference"), selection: $draft.pausedPreference) {
        ForEach(TrackerPausedPreference.allCases) { option in
          Text(option.localizedLabel).tag(option)
        }
      }

      hitAndRunSection

      if draft.hasRoutingHold {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(draft.routingHoldReasons, id: \.self) { reason in
            Label(reason.localizedDescription, systemImage: "hand.raised.fill")
              .font(.caption)
              .foregroundStyle(.orange)
          }
          if TrackerProfileEditorPolicy.canConfirmDestination(draftDestination) {
            Button(L10n.string("Confirm Destination & Clear Hold")) {
              draft = TrackerProfileEditorPolicy.clearRoutingHold(in: draft)
            }
            .controlSize(.small)
          }
        }
        .padding(8)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
      }

      unattendedRoutingSection

      HStack {
        Button(L10n.string("Save Profile")) {
          _ = commitSave()
        }
        .buttonStyle(.borderedProminent)
        .disabled(rejectedHostPaste || (!isDirty && savedProfile != nil))

        Button(L10n.string("Cancel")) {
          discardChanges()
        }
        .disabled(!isDirty)

        Spacer()

        if savedProfile != nil {
          Button(L10n.string("Delete"), role: .destructive) {
            deleteSelectedProfile()
          }
        }
      }
    }
    .padding(12)
    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
  }

  private var hostRulesEditor: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(L10n.string("Hosts & Domain Aliases"))
        .font(.subheadline.weight(.medium))

      HStack(spacing: 6) {
        TextField(L10n.string("tracker.example.org or *.example.org"), text: hostInput)
          .textFieldStyle(.roundedBorder)

        Picker("", selection: $pendingHostMatchKind) {
          ForEach(TrackerHostMatchKind.allCases) { kind in
            Text(kind.shortLabel).tag(kind)
          }
        }
        .labelsHidden()
        .frame(width: 145)

        if !appState.knownTrackerHosts.isEmpty {
          Menu(L10n.string("Pick Host")) {
            ForEach(appState.knownTrackerHosts, id: \.self) { host in
              Button(host) {
                rejectedHostPaste = false
                pendingHostText = host
              }
            }
          }
        }

        Button(L10n.string("Add")) {
          addPendingHostRule()
        }
        .disabled(pendingHostText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      if rejectedHostPaste {
        HStack {
          Text(L10n.string("Invalid tracker URL format."))
            .foregroundStyle(.red)
          Button(L10n.string("Clear")) { rejectedHostPaste = false }
        }
      }

      if !draft.hostRules.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(draft.hostRules.enumerated()), id: \.element) { index, rule in
            HStack(spacing: 6) {
              Text(rule.displayPattern)
                .font(.system(.caption, design: .monospaced))
              Text(index == 0 ? L10n.string("Primary") : rule.matchKind.shortLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
              Spacer()
              Button {
                draft.hostRules.remove(at: index)
                validationErrorMessage = nil
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
            }
          }
        }
        .padding(.vertical, 2)
      }
    }
  }

  private var serverSelectionBinding: Binding<UUID?> {
    Binding(
      get: { draft.serverID },
      set: { serverID in
        draft = TrackerProfileEditorPolicy.selectServer(serverID, in: draft)
      }
    )
  }

  private var directoryPresetBinding: Binding<String?> {
    Binding(
      get: { draft.downloadDirectoryPreset },
      set: { preset in
        draft = TrackerProfileEditorPolicy.selectDirectoryPreset(preset, in: draft)
      }
    )
  }

  private var unattendedRoutingBinding: Binding<Bool> {
    Binding(
      get: { draft.unattendedRoutingEnabled },
      set: { enabled in
        draft = TrackerProfileEditorPolicy.setUnattendedRouting(
          enabled,
          in: draft,
          destination: draftDestination
        )
      }
    )
  }

  private var unattendedRoutingSection: some View {
    let destination = draftDestination
    let canToggle = TrackerProfileEditorPolicy.canToggleUnattendedRouting(
      draft: draft,
      destination: destination
    )
    return VStack(alignment: .leading, spacing: 4) {
      Toggle(
        L10n.string("Allow RSS and Watch Folder auto-add to this destination"),
        isOn: unattendedRoutingBinding
      )
      .disabled(!canToggle)

      if !destination.canEnableUnattendedRouting {
        Label(
          L10n.string(
            "Unattended routing cannot be enabled until the destination is resolved and confirmed."
          ),
          systemImage: "hand.raised.fill"
        )
        .font(.caption)
        .foregroundStyle(draft.unattendedRoutingEnabled ? .orange : .secondary)
      } else {
        Text(
          L10n.string(
            "Off by default and cleared after restore, endpoint changes, or destination edits."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
  }

  private var destinationEditor: some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker(L10n.string("Home Server"), selection: serverSelectionBinding) {
        Text(L10n.string("None (Active Server)")).tag(UUID?.none)
        ForEach(appState.profiles) { server in
          Text(server.name).tag(UUID?.some(server.id))
        }
      }

      if case .missingServer = draftDestination.serverStatus {
        Label(
          L10n.string("The assigned server was deleted. Select a replacement server."),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
      }

      Picker(L10n.string("Directory Preset"), selection: directoryPresetBinding) {
        Text(L10n.string("Server Default Directory")).tag(String?.none)
        ForEach(availableDirectoryPresets, id: \.self) { path in
          Text(path).tag(String?.some(path))
        }
        if case .missingPreset(let missingPath) = draftDestination.directoryStatus {
          Text(L10n.format("%@ (Missing)", missingPath)).tag(String?.some(missingPath))
        }
      }
      .disabled(selectedDraftServer == nil && draft.downloadDirectoryPreset == nil)

      if case .missingPreset(let missingPath) = draftDestination.directoryStatus {
        HStack {
          Label(
            L10n.format("Preset \"%@\" is no longer saved on this server.", missingPath),
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.caption)
          .foregroundStyle(.orange)
          Spacer()
          Button(L10n.string("Reset to Default")) {
            draft = TrackerProfileEditorPolicy.selectDirectoryPreset(nil, in: draft)
          }
          .controlSize(.small)
        }
      }
    }
  }

  private var hitAndRunSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker(L10n.string("Linked H&R Override"), selection: $draft.linkedHitAndRunOverrideID) {
        Text(L10n.string("None (Use Default / Direct Overrides)")).tag(UUID?.none)
        ForEach(appState.hitAndRunPolicy.trackerOverrides) { override in
          Text("\(override.trackerHost) — \(override.rule.summaryLabel)")
            .tag(UUID?.some(override.id))
        }
      }

      HStack(spacing: 6) {
        Image(systemName: draftHitAndRun.hasWarning ? "exclamationmark.triangle.fill" : "shield")
          .foregroundStyle(draftHitAndRun.hasWarning ? .orange : .secondary)
        Text(L10n.format("Effective H&R: %@", draftHitAndRun.summaryLabel))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if draftHitAndRun.missingLinkedOverrideID != nil {
        Label(
          L10n.string("The linked H&R override was deleted. Select a replacement or clear it."),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
      }

      if let defaultConflict = draftHitAndRun.defaultRuleConflict {
        Label(
          L10n.format(
            "Linked rule is weaker than the default H&R rule (%@). "
              + "The default is kept where it applies.",
            defaultConflict.summaryLabel
          ),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
      }

      ForEach(draftHitAndRun.aliasProtectionConflicts, id: \.aliasHost) { conflict in
        Label(
          L10n.format(
            "Alias %@ has existing H&R rule %@ (%@). Linking will not silently relax protection.",
            conflict.aliasHost,
            conflict.existingOverride.trackerHost,
            conflict.existingOverride.rule.summaryLabel
          ),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
      }
    }
  }

  private var previewSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L10n.string("Resolution Preview"))
        .font(.headline)

      TextField(
        L10n.string("Paste announce URLs or tracker hosts (comma or newline separated)"),
        text: previewBinding
      )
      .textFieldStyle(.roundedBorder)

      if ambiguousPreview {
        Label(
          L10n.string("Separate URLs with a newline or a comma followed by a space."),
          systemImage: "exclamationmark.triangle.fill"
        )
        .foregroundStyle(.orange)
      } else {
        previewDetails
      }
    }
    .padding(12)
    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
  }

  @ViewBuilder
  private var previewDetails: some View {
    switch previewResult {
    case .unmatched(let hosts):
      if hosts.isEmpty {
        Text(L10n.string("Enter one or more tracker hosts or announce URLs to preview routing."))
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        Text(
          L10n.format(
            "No profile matched: %@. The active server applies.",
            hosts.joined(separator: ", ")
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

    case .matched(let match):
      VStack(alignment: .leading, spacing: 4) {
        Label(
          L10n.format("Matched Profile: %@", match.profile.displayName),
          systemImage: "checkmark.circle.fill"
        )
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.green)

        Text(
          L10n.format(
            "Host: %@ (rule: %@)",
            match.matchedHost,
            match.matchedRule.displayPattern
          )
        )
        .font(.caption)

        destinationPreview(match.destination)

        Text(L10n.format("Effective H&R: %@", match.hitAndRun.summaryLabel))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

    case .conflict(_, let matches):
      VStack(alignment: .leading, spacing: 4) {
        Label(
          L10n.string("Multiple tracker profiles match. Review required:"),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.orange)

        ForEach(matches, id: \.profile.id) { match in
          Text(
            L10n.format(
              "• %@ via %@ (%@)",
              match.profile.displayName,
              match.matchedHost,
              match.matchedRule.displayPattern
            )
          )
          .font(.caption)
          destinationPreview(match.destination)
        }
      }
    }
  }

  private func destinationPreview(_ destination: TrackerDestinationResolution) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(destinationSummary(destination))
      if destination.isUnresolved {
        Label(L10n.string("Unresolved"), systemImage: "exclamationmark.triangle.fill")
        ForEach(destination.holdReasons, id: \.self) { reason in
          Text(reason.localizedDescription)
        }
      }
    }
    .font(.caption)
    .foregroundStyle(destination.isUnresolved ? .orange : .secondary)
  }

  private func destinationSummary(_ destination: TrackerDestinationResolution) -> String {
    let serverText: String
    switch destination.serverStatus {
    case .unassigned:
      serverText = L10n.string("Active Server")
    case .resolved(let server):
      serverText = server.name
    case .missingServer:
      serverText = L10n.string("Missing Server")
    }
    let dirText: String
    switch destination.directoryStatus {
    case .unavailableNoServer:
      dirText = L10n.string("Default")
    case .serverDefault(let knownPath):
      dirText = knownPath ?? L10n.string("Server Default")
    case .resolvedPreset(let path):
      dirText = path
    case .missingPreset(let path):
      dirText = L10n.format("%@ (Missing)", path)
    }
    return L10n.format("Destination: %@ · %@", serverText, dirText)
  }

  private func loadProfile(_ profile: TrackerProfile) {
    selectedProfileID = profile.id
    draft = profile
    labelsText = TrackerProfileEditorPolicy.formatLabelsText(profile.labels)
    pendingHostText = ""
    rejectedHostPaste = false
    pendingHostMatchKind = .exact
    validationErrorMessage = nil
    publishDirtyState()
  }

  private func startNewProfile() {
    selectedProfileID = nil
    draft = TrackerProfile(displayName: "", hostRules: [])
    labelsText = ""
    pendingHostText = ""
    rejectedHostPaste = false
    pendingHostMatchKind = .exact
    validationErrorMessage = nil
    publishDirtyState()
  }

  private func addPendingHostRule() {
    let result = TrackerProfileEditorPolicy.parseAndAppendHostRule(
      rawInput: pendingHostText,
      matchKind: pendingHostMatchKind,
      to: draft.hostRules
    )
    switch result {
    case .success(let updated):
      draft.hostRules = updated
      pendingHostText = ""
      validationErrorMessage = nil
    case .failure(let error):
      validationErrorMessage = error.errorDescription
    }
  }

  @discardableResult
  private func commitSave() -> Bool {
    guard !rejectedHostPaste else { return false }
    if !pendingHostText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let result = TrackerProfileEditorPolicy.parseAndAppendHostRule(
        rawInput: pendingHostText,
        matchKind: pendingHostMatchKind,
        to: draft.hostRules
      )
      switch result {
      case .success(let updated):
        draft.hostRules = updated
        pendingHostText = ""
      case .failure(let error):
        validationErrorMessage = error.errorDescription
        return false
      }
    }

    let candidate = TrackerProfileEditorPolicy.makeDraft(from: draft, labelsText: labelsText)
    let result = appState.upsertTrackerProfile(candidate) { warning in
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = warning
      alert.addButton(withTitle: L10n.string("Cancel"))
      alert.addButton(withTitle: L10n.string("Save Profile"))
      return alert.runModal() == .alertSecondButtonReturn
    }
    switch result {
    case .success(let saved):
      loadProfile(saved)
      return true
    case .failure(let error):
      validationErrorMessage = error.errorDescription
      return false
    }
  }

  private func discardChanges() {
    if let savedProfile {
      loadProfile(savedProfile)
    } else {
      startNewProfile()
    }
  }

  private func deleteSelectedProfile() {
    guard let id = savedProfile?.id else { return }
    guard appState.removeTrackerProfile(id: id) else { return }
    if let next = appState.trackerProfiles.first {
      loadProfile(next)
    } else {
      startNewProfile()
    }
  }

  private func publishDirtyState() {
    guard isDirty else {
      onDirtyStateChanged(nil)
      return
    }
    let subject = draft.displayName.isEmpty ? L10n.string("Tracker Profile") : draft.displayName
    onDirtyStateChanged(
      SettingsTabDirtyRegistration(
        isDirty: true,
        subjectName: subject,
        commit: { onSuccess in
          if commitSave() {
            onSuccess()
          }
        },
        discard: {
          discardChanges()
        }
      )
    )
  }
}
