import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct ConnectExistingServerSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  private enum Mode: String, CaseIterable, Identifiable {
    case singleServer
    case connectionList

    var id: String { rawValue }

    var title: String {
      switch self {
      case .singleServer:
        return L10n.string("Single Server")
      case .connectionList:
        return L10n.string("Connection List (JSON)")
      }
    }
  }

  private enum RowCredentialMode: String, CaseIterable, Identifiable {
    case none
    case enter
    case cancelled

    var id: String { rawValue }

    var title: String {
      switch self {
      case .none:
        return L10n.string("No Auth")
      case .enter:
        return L10n.string("Enter Credentials")
      case .cancelled:
        return L10n.string("Cancel Credentials")
      }
    }
  }

  private struct RowUIState {
    var action: ServerConnectionRowAction
    var isConfirmed: Bool
    var credentialMode: RowCredentialMode
    var username: String
    var password: String
  }

  // Single-server mode state
  @State private var mode: Mode = .singleServer
  @State private var singleDraft = ServerEndpointDraft()
  @State private var singlePresetInput = ""
  @State private var singlePresets: [String] = []
  @State private var singleResult: ServerConnectionImportRowResult?
  @State private var singleProbeResult: ImportedConnectionProbeResult?
  @State private var isProbingSingle = false
  @State private var singlePresetError: String?

  // Multi-server JSON connection list state
  @State private var selectedFileName: String?
  @State private var jsonText = ""
  @State private var preview: ServerConnectionImportPreview?
  @State private var rowStates: [Int: RowUIState] = [:]
  @State private var importResult: ServerConnectionImportResult?
  @State private var probeResultsByRow: [Int: ImportedConnectionProbeResult] = [:]
  @State private var probingRows: Set<Int> = []
  @State private var didCopyExample = false
  @State private var loadErrorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      headerView

      Picker(L10n.string("Import Mode"), selection: $mode) {
        ForEach(Mode.allCases) { item in
          Text(item.title).tag(item)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .disabled(importResult != nil || singleResult?.savedProfileID != nil)

      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          switch mode {
          case .singleServer:
            singleServerContent
          case .connectionList:
            connectionListContent
          }
        }
        .padding(.vertical, 2)
      }
      .frame(maxHeight: 420)

      Divider()
      footerView
    }
    .padding(20)
    .frame(width: 640)
  }

  // MARK: - Header

  private var headerView: some View {
    HStack(spacing: 12) {
      Image(systemName: "server.rack")
        .font(.title2)
        .foregroundStyle(.tint)
      VStack(alignment: .leading, spacing: 2) {
        Text(L10n.string("Connect to an Existing Server"))
          .font(.headline)
        Text(
          L10n.string(
            "Connect without importing or modifying torrents. Active server, monitoring, and "
              + "automation stay unchanged."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
    }
  }

  // MARK: - Single Server Mode

  private var singleServerContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let result = singleResult {
        singleSavedSummary(result)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          SingleServerEditorFields(
            draft: $singleDraft,
            newPresetPath: $singlePresetInput,
            downloadDirPresets: $singlePresets,
            presetError: $singlePresetError
          )
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
      }
    }
  }

  private func singleSavedSummary(_ result: ServerConnectionImportRowResult) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      outcomeRow(result: result)

      if let profileID = result.savedProfileID {
        HStack {
          Button {
            Task {
              isProbingSingle = true
              defer { isProbingSingle = false }
              singleProbeResult = await appState.probeImportedConnection(for: profileID)
            }
          } label: {
            if isProbingSingle {
              ProgressView().controlSize(.small)
            } else {
              Label(L10n.string("Test Connection"), systemImage: "bolt.horizontal")
            }
          }
          .buttonStyle(.bordered)
          .disabled(isProbingSingle)
          Spacer()
        }

        if let singleProbeResult {
          probeResultBadge(singleProbeResult)
        }
      }
    }
    .padding(12)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  // MARK: - Connection List Mode

  private var connectionListContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let importResult {
        importResultsView(importResult)
      } else if let preview {
        previewView(preview)
      } else {
        sourceInputView
      }
    }
  }

  private var sourceInputView: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Button {
          chooseJSONFile()
        } label: {
          Label(L10n.string("Choose JSON File…"), systemImage: "doc.badge.plus")
        }
        .buttonStyle(.bordered)

        if let selectedFileName {
          Text(selectedFileName)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        Spacer()

        Button(L10n.string("Load Example")) {
          selectedFileName = nil
          jsonText = ServerConnectionListImporter.syntheticExampleJSON
          loadErrorMessage = nil
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button(didCopyExample ? L10n.string("Copied") : L10n.string("Copy Example")) {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(
            ServerConnectionListImporter.syntheticExampleJSON,
            forType: .string
          )
          didCopyExample = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      TextEditor(text: $jsonText)
        .font(.system(size: 11.5, design: .monospaced))
        .frame(height: 180)
        .overlay(
          RoundedRectangle(cornerRadius: 6)
            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )

      if let loadErrorMessage {
        Label(loadErrorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
      }

      acceptedFieldsSummaryCard
    }
  }

  private var acceptedFieldsSummaryCard: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(L10n.string("Accepted Fields (schemaVersion: 1)"))
        .font(.caption.weight(.semibold))
      Text(
        L10n.string(
          "connections[]: engine (transmission or qbittorrent), name, endpoint (full http/https "
            + "URL including any proxy path), and optional downloadDirPresets."
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
      Text(
        L10n.string(
          "Embedded passwords, usernames, cookies, session data, tokens, and task lists are "
            + "rejected. Credentials are entered inside PurePT and saved in Keychain."
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
      Text(
        L10n.string(
          "Preview runs completely offline. For full PurePT settings restore, use Restore "
            + "Settings from Backup."
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private func previewView(_ preview: ServerConnectionImportPreview) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        statusPill(L10n.format("New: %lld", Int64(preview.newCount)), color: .green)
        statusPill(
          L10n.format("Already Present: %lld", Int64(preview.alreadyPresentCount)),
          color: .secondary
        )
        statusPill(
          L10n.format("Possible Alias: %lld", Int64(preview.possibleAliasCount)),
          color: .orange
        )
        statusPill(L10n.format("Invalid: %lld", Int64(preview.invalidCount)), color: .red)
        Spacer()
        Button(L10n.string("Edit JSON")) {
          self.preview = nil
          rowStates = [:]
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if !preview.globalErrors.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(preview.globalErrors) { error in
            Text("\(error.field): \(error.message)")
              .font(.caption)
              .foregroundStyle(.red)
          }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      }

      if preview.rows.isEmpty {
        Text(L10n.string("No connection entries were found in this list."))
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.vertical, 12)
      } else {
        ForEach(preview.rows) { row in
          previewRowCard(row)
        }
      }

      Text(
        L10n.string(
          "Adding a second profile for a daemon never migrates its data. Unapproved alias "
            + "endpoints never share stored credentials across origins."
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  private func previewRowCard(_ row: ServerConnectionPreviewRow) -> some View {
    let stateBinding = rowStateBinding(for: row)
    let state = stateBinding.wrappedValue
    let aliasTargets = sameEngineProfiles(for: row.candidate?.engine)

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        if canConfigureRow(row) {
          Toggle(
            "",
            isOn: Binding(
              get: { state.isConfirmed && state.action != .skip },
              set: { checked in
                var updated = state
                updated.isConfirmed = checked
                if checked && updated.action == .skip {
                  updated.action = .addAsNewProfile
                }
                rowStates[row.rowIndex] = updated
              }
            )
          )
          .labelsHidden()
          .toggleStyle(.checkbox)
        }

        Text(row.displayName)
          .font(.subheadline.weight(.semibold))
        if let engine = row.candidate?.engine {
          statusPill(engine.shortBadge, color: .accentColor)
        }
        classificationBadge(row.classification)
        Spacer()
      }

      if let candidate = row.candidate {
        Text(candidate.redactedEndpoint)
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)

        if !candidate.downloadDirPresets.isEmpty {
          Text(
            L10n.format(
              "Presets: %@",
              candidate.downloadDirPresets.joined(separator: ", ")
            )
          )
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
        }
      }

      classificationDetail(row.classification)

      if !row.errors.isEmpty {
        VStack(alignment: .leading, spacing: 2) {
          ForEach(row.errors) { error in
            Text("\(error.field): \(error.message)")
              .font(.caption2)
              .foregroundStyle(.red)
          }
        }
      }

      if canConfigureRow(row) {
        HStack(spacing: 10) {
          Text(L10n.string("Action"))
            .font(.caption)
            .foregroundStyle(.secondary)
          Picker(
            L10n.string("Action"),
            selection: Binding(
              get: { state.action },
              set: { nextAction in
                var updated = state
                updated.action = nextAction
                updated.isConfirmed = nextAction != .skip
                rowStates[row.rowIndex] = updated
              }
            )
          ) {
            Text(L10n.string("Skip")).tag(ServerConnectionRowAction.skip)
            Text(L10n.string("Add as New Profile")).tag(ServerConnectionRowAction.addAsNewProfile)
            ForEach(aliasTargets) { target in
              Text(L10n.format("Add as Alias of %@", target.name))
                .tag(ServerConnectionRowAction.addAsAlias(targetProfileID: target.id))
            }
          }
          .labelsHidden()
          .frame(maxWidth: 320)
          Spacer()
        }

        if state.action == .addAsNewProfile && state.isConfirmed {
          VStack(alignment: .leading, spacing: 6) {
            Picker(
              L10n.string("Credentials"),
              selection: Binding(
                get: { state.credentialMode },
                set: { nextMode in
                  var updated = state
                  updated.credentialMode = nextMode
                  rowStates[row.rowIndex] = updated
                }
              )
            ) {
              ForEach(RowCredentialMode.allCases) { credMode in
                Text(credMode.title).tag(credMode)
              }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch state.credentialMode {
            case .none:
              Text(L10n.string("No credentials will be stored for this profile."))
                .font(.caption2)
                .foregroundStyle(.secondary)
            case .enter:
              HStack(spacing: 8) {
                TextField(
                  L10n.string("Username"),
                  text: Binding(
                    get: { state.username },
                    set: { value in
                      var updated = state
                      updated.username = value
                      rowStates[row.rowIndex] = updated
                    }
                  )
                )
                .textFieldStyle(.roundedBorder)
                SecureField(
                  L10n.string("Password (Keychain)"),
                  text: Binding(
                    get: { state.password },
                    set: { value in
                      var updated = state
                      updated.password = value
                      rowStates[row.rowIndex] = updated
                    }
                  )
                )
                .textFieldStyle(.roundedBorder)
              }
            case .cancelled:
              Text(L10n.string("Credential entry cancelled — this row will not be saved."))
                .font(.caption2)
                .foregroundStyle(.orange)
            }
          }
          .padding(8)
          .background(Color(nsColor: .windowBackgroundColor))
          .clipShape(RoundedRectangle(cornerRadius: 6))
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private func importResultsView(_ result: ServerConnectionImportResult) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        statusPill(
          L10n.format("Saved Profiles: %lld", Int64(result.savedProfileCount)),
          color: .green
        )
        statusPill(
          L10n.format("Saved Aliases: %lld", Int64(result.savedAliasCount)),
          color: .blue
        )
        statusPill(
          L10n.format("Cancelled: %lld", Int64(result.cancelledCount)),
          color: .orange
        )
        statusPill(
          L10n.format("Failed: %lld", Int64(result.failedCount)),
          color: .red
        )
        Spacer()
      }

      ForEach(result.rows) { row in
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .top) {
            outcomeRow(result: row)
            Spacer()
            if let profileID = row.savedProfileID {
              Button {
                Task {
                  probingRows.insert(row.rowIndex)
                  defer { probingRows.remove(row.rowIndex) }
                  let probe = await appState.probeImportedConnection(
                    for: profileID,
                    aliasEndpointID: row.savedAliasEndpointID
                  )
                  probeResultsByRow[row.rowIndex] = probe
                }
              } label: {
                if probingRows.contains(row.rowIndex) {
                  ProgressView().controlSize(.small)
                } else {
                  Text(L10n.string("Test Connection"))
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(probingRows.contains(row.rowIndex))
            }
          }
          if let probe = probeResultsByRow[row.rowIndex] {
            probeResultBadge(probe)
          }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
      }
    }
  }

  // MARK: - Footer

  private var footerView: some View {
    HStack {
      Button(isFinished ? L10n.string("Done") : L10n.string("Cancel")) {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)

      Spacer()

      switch mode {
      case .singleServer:
        if singleResult == nil {
          Button(L10n.string("Save Connection")) {
            saveSingleServer()
          }
          .buttonStyle(.borderedProminent)
          .disabled(!canSaveSingleServer)
        }
      case .connectionList:
        if importResult == nil {
          if preview == nil {
            Button(L10n.string("Preview Offline")) {
              runOfflinePreview()
            }
            .buttonStyle(.borderedProminent)
            .disabled(jsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          } else {
            Button(L10n.format("Save Confirmed (%lld)", Int64(confirmedImportCount))) {
              commitConfirmedImports()
            }
            .buttonStyle(.borderedProminent)
            .disabled(confirmedImportCount == 0 || preview?.globalErrors.isEmpty == false)
          }
        }
      }
    }
  }

  // MARK: - Helpers

  private var isFinished: Bool {
    importResult != nil || singleResult?.savedProfileID != nil
  }

  private var canSaveSingleServer: Bool {
    (try? singleDraft.normalized()) != nil
  }

  private var confirmedImportCount: Int {
    guard let preview else { return 0 }
    return preview.rows.filter { row in
      guard canConfigureRow(row), let state = rowStates[row.rowIndex] else { return false }
      return state.isConfirmed && state.action != .skip
    }.count
  }

  private func canConfigureRow(_ row: ServerConnectionPreviewRow) -> Bool {
    switch row.classification {
    case .new, .possibleAlias:
      return row.candidate != nil
    case .alreadyPresent, .invalid:
      return false
    }
  }

  private func sameEngineProfiles(for engine: EngineKind?) -> [ServerProfile] {
    guard let engine else { return [] }
    return appState.profiles.filter { $0.engine == engine }
  }

  private func rowStateBinding(for row: ServerConnectionPreviewRow) -> Binding<RowUIState> {
    Binding(
      get: {
        rowStates[row.rowIndex]
          ?? RowUIState(
            action: row.defaultAction,
            isConfirmed: row.classification == .new,
            credentialMode: .none,
            username: "",
            password: ""
          )
      },
      set: { rowStates[row.rowIndex] = $0 }
    )
  }

  static func preparePresetsForSave(
    pendingInput: String,
    existingPresets: [String]
  ) -> Result<[String], ServerConnectionListImporter.DirectoryPresetValidationError> {
    var validated: [String] = []
    for rawPreset in existingPresets {
      switch SingleServerEditorFields.appendValidatedPreset(rawPreset, to: &validated) {
      case .success:
        continue
      case .failure(let error):
        return .failure(error)
      }
    }
    let trimmedPending = pendingInput.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedPending.isEmpty {
      switch SingleServerEditorFields.appendValidatedPreset(pendingInput, to: &validated) {
      case .success:
        break
      case .failure(let error):
        return .failure(error)
      }
    }
    return .success(validated)
  }

  private func saveSingleServer() {
    switch Self.preparePresetsForSave(
      pendingInput: singlePresetInput,
      existingPresets: singlePresets
    ) {
    case .success(let validatedPresets):
      singlePresets = validatedPresets
      singlePresetInput = ""
      singlePresetError = nil
      singleResult = appState.connectSingleExistingServer(
        draft: singleDraft,
        downloadDirPresets: validatedPresets
      )
    case .failure(let error):
      singlePresetError =
        error.errorDescription ?? L10n.string("Directory preset must be an absolute path.")
    }
  }

  private func chooseJSONFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      let maxBytes = ServerConnectionListImporter.maxPayloadBytes
      let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
      if data.count > maxBytes {
        loadErrorMessage = L10n.string("The selected file exceeds the 2 MB size limit.")
        return
      }
      guard let text = String(data: data, encoding: .utf8) else {
        loadErrorMessage = L10n.string("The selected file is not valid UTF-8 text.")
        return
      }
      selectedFileName = url.lastPathComponent
      jsonText = text
      loadErrorMessage = nil
    } catch {
      loadErrorMessage = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    }
  }

  private func runOfflinePreview() {
    let generated = ServerConnectionListImporter.preview(
      jsonText: jsonText,
      existingProfiles: appState.profiles
    )
    var initialStates: [Int: RowUIState] = [:]
    for row in generated.rows {
      initialStates[row.rowIndex] = RowUIState(
        action: row.defaultAction,
        isConfirmed: row.classification == .new,
        credentialMode: .none,
        username: "",
        password: ""
      )
    }
    rowStates = initialStates
    preview = generated
  }

  private func commitConfirmedImports() {
    guard let preview else { return }
    var decisions: [Int: ServerConnectionRowDecision] = [:]
    for row in preview.rows {
      guard canConfigureRow(row),
        let state = rowStates[row.rowIndex],
        state.isConfirmed,
        state.action != .skip
      else {
        decisions[row.rowIndex] = ServerConnectionRowDecision(action: .skip)
        continue
      }
      let credDecision: ServerConnectionCredentialDecision
      switch state.credentialMode {
      case .none:
        credDecision = .none
      case .enter:
        credDecision = .entered(username: state.username, password: state.password)
      case .cancelled:
        credDecision = .cancelled
      }
      decisions[row.rowIndex] = ServerConnectionRowDecision(
        action: state.action,
        credentialDecision: credDecision
      )
    }
    importResult = appState.importConnectionList(preview: preview, decisions: decisions)
  }

  private func statusPill(_ text: String, color: Color) -> some View {
    Text(text)
      .font(.system(size: 10, weight: .semibold))
      .foregroundStyle(color)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.14), in: Capsule())
  }

  @ViewBuilder
  private func classificationBadge(_ classification: ServerConnectionClassification) -> some View {
    switch classification {
    case .new:
      statusPill(L10n.string("New"), color: .green)
    case .alreadyPresent:
      statusPill(L10n.string("Already Present"), color: .secondary)
    case .possibleAlias:
      statusPill(L10n.string("Possible Alias"), color: .orange)
    case .invalid:
      statusPill(L10n.string("Invalid"), color: .red)
    }
  }

  @ViewBuilder
  private func classificationDetail(_ classification: ServerConnectionClassification) -> some View {
    switch classification {
    case .new:
      EmptyView()
    case .alreadyPresent(_, let name, let dupRow, let isAlt):
      if let dupRow {
        Text(L10n.format("Duplicate of entry %lld in this list.", Int64(dupRow + 1)))
          .font(.caption2)
          .foregroundStyle(.secondary)
      } else if let name {
        Text(
          isAlt
            ? L10n.format("Already configured as an alternative address on %@.", name)
            : L10n.format("Already configured as %@.", name)
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    case .possibleAlias(let matches):
      ForEach(matches) { match in
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.format("Matches %@: %@", match.profileName, match.reason))
            .font(.caption2)
            .foregroundStyle(.orange)
          if match.isHTTPSDowngrade {
            Text(
              L10n.string(
                "Warning: this address uses plaintext HTTP while the existing profile uses HTTPS."
              )
            )
            .font(.caption2)
            .foregroundStyle(.red)
          }
        }
      }
    case .invalid:
      EmptyView()
    }
  }

  private func outcomeRow(result: ServerConnectionImportRowResult) -> some View {
    let (label, color): (String, Color) = {
      switch result.outcome {
      case .savedNewProfile:
        return (L10n.string("Saved as new profile"), .green)
      case .savedAlias:
        return (L10n.string("Saved as unapproved alias"), .blue)
      case .skipped:
        return (L10n.string("Skipped"), .secondary)
      case .skippedAlreadyPresent:
        return (L10n.string("Already present (skipped)"), .secondary)
      case .skippedCredentialsCancelled:
        return (L10n.string("Skipped (credentials cancelled)"), .orange)
      case .skippedInvalid:
        return (L10n.string("Rejected (invalid)"), .red)
      case .failed(let reason):
        return (L10n.format("Failed: %@", reason), .red)
      }
    }()

    return VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 6) {
        Text(result.displayName)
          .font(.subheadline.weight(.semibold))
        statusPill(label, color: color)
      }
      if let endpoint = result.redactedEndpoint {
        Text(endpoint)
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
    }
  }

  private func probeResultBadge(_ probe: ImportedConnectionProbeResult) -> some View {
    HStack(spacing: 6) {
      Image(
        systemName: probe.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
      )
      .foregroundStyle(probe.succeeded ? .green : .red)
      Text(probe.summaryText)
        .font(.caption2)
        .foregroundStyle(probe.succeeded ? .green : .red)
    }
  }
}
