import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

/// Manual task metadata backup capture, offline validation, and original recovery sheet.
struct TaskMetadataArchiveSheet: View {
  /// Presentation mode selecting which workflow tab opens initially.
  enum Mode: String, CaseIterable, Identifiable {
    case capture
    case recover

    var id: String { rawValue }

    var label: String {
      switch self {
      case .capture:
        return L10n.string("Capture Backup")
      case .recover:
        return L10n.string("Inspect & Recover Offline")
      }
    }
  }

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var mode: Mode
  @State private var scopeSelectionOnly = false
  @State private var includeValidatedOriginals = true
  @State private var metadataFolderURL: URL?
  @State private var explicitFileURLs: [URL] = []
  @State private var capturePassword = ""
  @State private var confirmCapturePassword = ""
  @State private var isCapturing = false
  @State private var captureErrorMessage: String?
  @State private var createdRecord: TaskMetadataArchiveStorage.IndexRecord?

  @State private var archiveURL: URL?
  @State private var unlockPassword = ""
  @State private var isValidating = false
  @State private var offlineValidation: TaskArchiveOfflineValidation?
  @State private var unlockErrorMessage: String?
  @State private var selectedRecoveryTaskIDs: Set<String> = []
  @State private var destinationURL: URL?
  @State private var acknowledgePlaintextCredentials = false
  @State private var isRecovering = false
  @State private var recoveryErrorMessage: String?
  @State private var recoveryResult: TaskOriginalRecoveryResult?

  private let onUseForCleanup: ((TaskArchiveOfflineValidation) -> Void)?
  private let onCancel: (() -> Void)?

  init(
    initialMode: Mode = .capture,
    onUseForCleanup: ((TaskArchiveOfflineValidation) -> Void)? = nil,
    onCancel: (() -> Void)? = nil
  ) {
    _mode = State(initialValue: initialMode)
    self.onUseForCleanup = onUseForCleanup
    self.onCancel = onCancel
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      header
      Picker("", selection: $mode) {
        ForEach(Mode.allCases) { item in
          Text(item.label).tag(item)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()

      Divider()

      Group {
        switch mode {
        case .capture:
          captureTab
        case .recover:
          recoverTab
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

      Divider()
      footer
    }
    .padding(16)
    .frame(minWidth: 640, minHeight: 520)
    .onAppear {
      if archiveURL == nil {
        archiveURL = appState.taskArchiveStorage.activeArchiveURL()
      }
    }
  }

  private var header: some View {
    HStack(spacing: 10) {
      Image(systemName: "externaldrive.badge.checkmark")
        .font(.title2)
        .foregroundStyle(.tint)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(L10n.string("Task Metadata Backup & Offline Recovery"))
          .font(.headline)
        Text(
          L10n.string(
            "Read-only encrypted archive for manual NAS migration or recovery. "
              + "Never modifies daemon tasks."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
    }
  }

  private var activeScope: TaskArchiveCaptureScope {
    if scopeSelectionOnly && !appState.selectedTorrentIDs.isEmpty {
      return .selection(appState.selectedTorrentIDs.map(\.rawValue).sorted())
    }
    return .server
  }

  private var captureTab: some View {
    let preview = appState.previewTaskMetadataCapture(
      scope: activeScope,
      includeValidatedOriginals: includeValidatedOriginals
    )
    return ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if !appState.selectedTorrentIDs.isEmpty {
          Toggle(
            L10n.format(
              "Capture selected tasks only (%lld)",
              Int64(appState.selectedTorrentIDs.count)
            ),
            isOn: $scopeSelectionOnly
          )
        }

        Toggle(
          L10n.string("Include validated original .torrent files when available"),
          isOn: $includeValidatedOriginals
        )

        if includeValidatedOriginals {
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
              Button(L10n.string("Choose Metadata Folder…")) {
                chooseMetadataFolder()
              }
              .controlSize(.small)
              Button(L10n.string("Add .torrent Files…")) {
                chooseExplicitTorrentFiles()
              }
              .controlSize(.small)
              if metadataFolderURL != nil || !explicitFileURLs.isEmpty {
                Button(L10n.string("Clear Sources")) {
                  metadataFolderURL = nil
                  explicitFileURLs = []
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
              }
            }
            if let metadataFolderURL {
              Text(metadataFolderURL.path)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            if !explicitFileURLs.isEmpty {
              Text(
                L10n.format(
                  "%lld explicit .torrent file(s) selected",
                  Int64(explicitFileURLs.count)
                )
              )
              .font(.caption2)
              .foregroundStyle(.secondary)
            }
            Text(
              L10n.string(
                "Only explicitly selected local folders and .torrent files are scanned."
              )
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
          }
        }

        VStack(alignment: .leading, spacing: 4) {
          Text(
            L10n.format(
              "Preview: %lld task(s) from %@ (%@)",
              Int64(preview.expectedTaskCount),
              preview.sourceEngine,
              preview.scope.summaryLabel
            )
          )
          .font(.subheadline.weight(.medium))

          ForEach(preview.warnings, id: \.self) { warning in
            Text(warningDescription(warning))
              .font(.caption2)
              .foregroundStyle(.orange)
          }
          if !preview.locationHints.isEmpty {
            Text(L10n.string("Typical read-only metadata locations:"))
              .font(.caption2.weight(.medium))
              .foregroundStyle(.secondary)
              .padding(.top, 2)
            ForEach(preview.locationHints, id: \.self) { hint in
              Text("• \(hint)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

        if let createdRecord {
          VStack(alignment: .leading, spacing: 4) {
            Label(
              L10n.string("Verified archive generation created"),
              systemImage: "checkmark.circle.fill"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.green)
            Text(countsSummary(createdRecord.counts))
              .font(.caption)
              .foregroundStyle(.secondary)
            Text(createdRecord.activeFilename)
              .font(.caption2.monospaced())
              .foregroundStyle(.secondary)
          }
        } else {
          VStack(alignment: .leading, spacing: 8) {
            SecureField(L10n.string("Archive password"), text: $capturePassword)
              .textFieldStyle(.roundedBorder)
            SecureField(L10n.string("Confirm archive password"), text: $confirmCapturePassword)
              .textFieldStyle(.roundedBorder)
          }
        }

        if let captureErrorMessage {
          Text(captureErrorMessage)
            .font(.caption)
            .foregroundStyle(.red)
        }
      }
    }
  }

  private var recoverTab: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text(archiveURL?.lastPathComponent ?? L10n.string("No task archive selected"))
            .font(.caption.monospaced())
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer()
          Button(L10n.string("Choose Archive…")) {
            chooseArchiveFile()
          }
          .controlSize(.small)
          .disabled(isValidating || isRecovering)
        }

        HStack(spacing: 8) {
          SecureField(L10n.string("Archive password"), text: $unlockPassword)
            .textFieldStyle(.roundedBorder)
          Button(L10n.string("Validate Offline")) {
            Task { await validateOffline() }
          }
          .buttonStyle(.borderedProminent)
          .disabled(archiveURL == nil || unlockPassword.isEmpty || isValidating)
        }

        if let unlockErrorMessage {
          Text(unlockErrorMessage)
            .font(.caption)
            .foregroundStyle(.red)
        }

        if let validation = offlineValidation {
          validationSection(validation)
        }

        if let recoveryErrorMessage {
          Text(recoveryErrorMessage)
            .font(.caption)
            .foregroundStyle(.red)
        }

        if let recoveryResult {
          VStack(alignment: .leading, spacing: 4) {
            Label(
              L10n.format(
                "Recovered %lld original .torrent file(s)",
                Int64(recoveryResult.recoveredFiles.count)
              ),
              systemImage: "checkmark.circle.fill"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.green)
            ForEach(recoveryResult.warnings, id: \.self) { warning in
              Text(warningDescription(warning))
                .font(.caption2)
                .foregroundStyle(.orange)
            }
          }
        }
      }
    }
  }

  private func validationSection(_ validation: TaskArchiveOfflineValidation) -> some View {
    let payload = validation.payload
    let isWatchFolder =
      destinationURL.map { appState.isWatchFolderRecoveryDestination($0) } ?? false
    return VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        Label(
          L10n.format(
            "Offline validation passed (%@)",
            payload.isComplete ? L10n.string("complete") : L10n.string("incomplete")
          ),
          systemImage: "checkmark.shield.fill"
        )
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(payload.isComplete ? .green : .orange)
        Text(countsSummary(payload.counts))
          .font(.caption)
          .foregroundStyle(.secondary)
        ForEach(validation.warnings, id: \.self) { warning in
          Text(warningDescription(warning))
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

      VStack(alignment: .leading, spacing: 6) {
        Text(L10n.string("Select validated originals to recover"))
          .font(.caption.weight(.semibold))
        ForEach(payload.tasks, id: \.taskID) { record in
          HStack(spacing: 8) {
            if record.status == .validatedOriginal {
              Toggle(
                "",
                isOn: Binding(
                  get: { selectedRecoveryTaskIDs.contains(record.taskID) },
                  set: { isOn in
                    if isOn {
                      selectedRecoveryTaskIDs.insert(record.taskID)
                    } else {
                      selectedRecoveryTaskIDs.remove(record.taskID)
                    }
                  }
                )
              )
              .labelsHidden()
            } else {
              Image(systemName: "doc.text")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            Text(record.name)
              .font(.caption)
              .lineLimit(1)
            Spacer()
            Text(record.status.rawValue)
              .font(.caption2)
              .foregroundStyle(record.status == .validatedOriginal ? .green : .secondary)
          }
        }
      }

      HStack {
        Text(destinationURL?.path ?? L10n.string("No recovery folder selected"))
          .font(.caption.monospaced())
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer()
        Button(L10n.string("Choose Recovery Folder…")) {
          chooseRecoveryFolder()
        }
        .controlSize(.small)
      }

      if isWatchFolder {
        Label(
          L10n.string(
            "Recovery into a configured watch folder is blocked to avoid auto-importing "
              + "plaintext .torrent files."
          ),
          systemImage: "hand.raised.fill"
        )
        .font(.caption)
        .foregroundStyle(.red)
      }

      Toggle(
        L10n.string(
          "I understand recovered .torrent files may contain plaintext private tracker credentials."
        ),
        isOn: $acknowledgePlaintextCredentials
      )
      .font(.caption)

      HStack(spacing: 8) {
        Button(L10n.string("Recover Selected Originals")) {
          Task { await recoverSelected(from: validation) }
        }
        .buttonStyle(.borderedProminent)
        .disabled(
          selectedRecoveryTaskIDs.isEmpty
            || destinationURL == nil
            || isWatchFolder
            || !acknowledgePlaintextCredentials
            || isRecovering
        )

        if let onUseForCleanup {
          Button(L10n.string("Use for Cleanup Review")) {
            onUseForCleanup(validation)
            dismiss()
          }
          .buttonStyle(.bordered)
        }
      }
    }
  }

  private var footer: some View {
    HStack {
      Button(L10n.string("Cancel")) {
        onCancel?()
        dismiss()
      }
      .keyboardShortcut(.cancelAction)

      Spacer()

      if mode == .capture && createdRecord == nil {
        Button(L10n.string("Create Verified Archive")) {
          Task { await createArchive() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(
          capturePassword.isEmpty
            || capturePassword != confirmCapturePassword
            || isCapturing
        )
      } else if let onUseForCleanup {
        Button(L10n.string("Use for Cleanup Review")) {
          if let offlineValidation {
            onUseForCleanup(offlineValidation)
            dismiss()
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(offlineValidation == nil || isValidating || isRecovering)
      } else {
        Button(L10n.string("Done")) {
          dismiss()
        }
        .buttonStyle(.borderedProminent)
      }
    }
  }

  private func createArchive() async {
    captureErrorMessage = nil
    guard capturePassword == confirmCapturePassword else {
      captureErrorMessage = L10n.string("Passwords do not match.")
      return
    }
    let snapshot = appState.makeTaskMetadataCaptureSnapshot(scope: activeScope)
    isCapturing = true
    defer { isCapturing = false }

    var resolvedEntries: [TaskResolvedEntry] = []
    if includeValidatedOriginals, metadataFolderURL != nil || !explicitFileURLs.isEmpty {
      let resolveResult = await appState.resolveTaskMetadataOriginals(
        for: snapshot.tasks,
        metadataFolderURL: metadataFolderURL,
        explicitFileURLs: explicitFileURLs
      )
      switch resolveResult {
      case .success(let entries):
        resolvedEntries = entries
      case .failure(let error):
        captureErrorMessage = error.errorDescription ?? error.localizedDescription
        return
      }
    }

    let result = await appState.captureTaskMetadataArchive(
      scope: snapshot.scope,
      includeValidatedOriginals: includeValidatedOriginals,
      password: capturePassword,
      resolvedEntries: resolvedEntries,
      snapshot: snapshot
    )
    switch result {
    case .success(let record):
      createdRecord = record
      selectArchiveURL(appState.taskArchiveStorage.activeArchiveURL())
    case .failure(let error):
      captureErrorMessage = error.errorDescription ?? error.localizedDescription
    }
  }

  private func validateOffline() async {
    unlockErrorMessage = nil
    recoveryErrorMessage = nil
    recoveryResult = nil
    offlineValidation = nil
    selectedRecoveryTaskIDs = []
    isValidating = true
    defer { isValidating = false }

    let result = await appState.openTaskMetadataArchiveOffline(
      at: archiveURL,
      password: unlockPassword
    )
    switch result {
    case .success(let validation):
      offlineValidation = validation
    case .failure(let error):
      unlockErrorMessage = error.errorDescription ?? error.localizedDescription
    }
  }

  private func recoverSelected(from validation: TaskArchiveOfflineValidation) async {
    guard let destinationURL else { return }
    recoveryErrorMessage = nil
    recoveryResult = nil
    isRecovering = true
    defer { isRecovering = false }

    let result = await appState.recoverTaskArchiveOriginals(
      from: validation,
      taskIDs: selectedRecoveryTaskIDs,
      destinationDirectory: destinationURL,
      acknowledgePlaintextCredentials: acknowledgePlaintextCredentials
    )
    switch result {
    case .success(let recovered):
      recoveryResult = recovered
    case .failure(let error):
      recoveryErrorMessage = error.errorDescription ?? error.localizedDescription
    }
  }

  private func chooseMetadataFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK {
      metadataFolderURL = panel.url
    }
  }

  private func chooseExplicitTorrentFiles() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
    if panel.runModal() == .OK {
      explicitFileURLs = panel.urls
    }
  }

  private func selectArchiveURL(_ url: URL?) {
    archiveURL = url
    offlineValidation = nil
    selectedRecoveryTaskIDs = []
    unlockErrorMessage = nil
    recoveryErrorMessage = nil
    recoveryResult = nil
  }

  private func chooseArchiveFile() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = [
      UTType(filenameExtension: TaskMetadataArchiveStorage.archiveExtension) ?? .data
    ]
    if panel.runModal() == .OK, let url = panel.url {
      selectArchiveURL(url)
    }
  }

  private func chooseRecoveryFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    if panel.runModal() == .OK, let url = panel.url {
      if url != destinationURL {
        destinationURL = url
        recoveryErrorMessage = nil
        recoveryResult = nil
      }
    }
  }

  private func countsSummary(_ counts: TaskArchiveCounts) -> String {
    L10n.format(
      "%lld selected · %lld validated original(s) · %lld inventory-only · "
        + "%lld conflict · %lld skipped",
      Int64(counts.selectedCount),
      Int64(counts.validatedOriginalsCount),
      Int64(counts.inventoryOnlyCount),
      Int64(counts.conflictCount),
      Int64(counts.skippedCount)
    )
  }

  private func warningDescription(_ warning: TaskArchiveWarning) -> String {
    switch warning {
    case .originalsMayContainCredentials:
      return L10n.string(
        "Warning: Embedded original .torrent files may contain private tracker credentials."
      )
    case .plaintextCredentialsOnDisk:
      return L10n.string(
        "Warning: Recovered .torrent files were written in plaintext to the chosen folder."
      )
    case .autoImportOrCloudSyncedDestination:
      return L10n.string(
        "Warning: Destination looks cloud-synced or auto-imported. Verify file privacy."
      )
    case .incompleteSourceCapture:
      return L10n.string("Warning: Source capture was marked incomplete.")
    case .archiveDoesNotProveRestore:
      return L10n.string(
        "Note: An archive proves only its contents, not live daemon state or tracker acceptance."
      )
    }
  }
}
