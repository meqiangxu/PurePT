import PurePTCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Reusable in-app sheet for manually adding `.torrent` files or `magnet:` links with preview,
/// PT safeguards, remote destination entry, file selection, and per-file priorities.
///
/// Designed without any purchase gate so Free users can add remote transfers directly, and
/// structured around `MobileTorrentImportCoordinator` for reuse in the Pro Share Extension.
struct AddTorrentSheet<PresetSheet: View, ProSheet: View>: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var selectedServer: SavedServerState
  @State private var coordinator: MobileTorrentImportCoordinator
  @State private var sourceMode: SourceMode = .magnet
  @State private var magnetText: String = ""
  @State private var destinationText: String = ""
  @State private var labelsText: String = ""
  @State private var maskedDestination: String?
  @State private var isCopyingFile = false
  @State private var isFileImporterPresented = false
  @State private var localValidationError: String?
  @State private var didCompleteAdd = false
  @State private var pendingImportTask: Task<Void, Never>?
  @State private var isSheetVisible = false
  @State private var nestedPresetServerID: UUID?
  @State private var nestedProFeature: MobileProFeature?

  let availableServers: [SavedServerState]
  let makeCoordinator: ((ServerProfile) -> MobileTorrentImportCoordinator)?
  let initialInput: MobileImportInput?
  let hasProAccess: Bool
  let liveProAccessProvider: (() -> Bool)?
  let livePresetsProvider: ((UUID) -> [String])?
  let onManagePresets: ((UUID) -> Void)?
  let onRequestPro: ((MobileProFeature) -> Void)?
  let presetSheetContent: ((UUID) -> PresetSheet)?
  let proSheetContent: ((MobileProFeature) -> ProSheet)?
  let onCompleted: ((ServerProfile, MobileImportSubmissionOutcome) -> Void)?

  private var profile: ServerProfile {
    selectedServer.profile
  }

  private var effectiveProAccess: Bool {
    liveProAccessProvider?() ?? hasProAccess
  }

  private var profileWithLivePresets: ServerProfile {
    var copy = selectedServer.profile
    if let livePresets = livePresetsProvider?(selectedServer.id) {
      copy.downloadDirPresets = livePresets
    }
    return copy
  }

  private var redactedEndpoint: String {
    selectedServer.redactedEndpoint
  }

  enum SourceMode: String, CaseIterable, Identifiable {
    case magnet
    case file

    var id: String { rawValue }

    var title: String {
      switch self {
      case .magnet: return L10n.string("Magnet Link")
      case .file: return L10n.string(".torrent File")
      }
    }
  }

  private static var torrentContentTypes: [UTType] {
    var types: [UTType] = []
    if let torrentType = UTType(filenameExtension: "torrent") {
      types.append(torrentType)
    }
    types.append(.data)
    return types
  }

  init(
    profile: ServerProfile,
    redactedEndpoint: String,
    coordinator: MobileTorrentImportCoordinator,
    initialInput: MobileImportInput? = nil,
    hasProAccess: Bool = false,
    liveProAccessProvider: (() -> Bool)? = nil,
    livePresetsProvider: ((UUID) -> [String])? = nil,
    onManagePresets: ((UUID) -> Void)? = nil,
    onRequestPro: ((MobileProFeature) -> Void)? = nil,
    presetSheetContent: ((UUID) -> PresetSheet)? = nil,
    proSheetContent: ((MobileProFeature) -> ProSheet)? = nil,
    onCompleted: ((MobileImportSubmissionOutcome) -> Void)? = nil
  ) {
    let server = SavedServerState(
      profile: profile,
      hasStoredPassword: !profile.password.isEmpty,
      redactedEndpoint: redactedEndpoint
    )
    self.availableServers = [server]
    self.makeCoordinator = nil
    self._selectedServer = State(initialValue: server)
    self._coordinator = State(initialValue: coordinator)
    self.initialInput = initialInput
    self.hasProAccess = hasProAccess
    self.liveProAccessProvider = liveProAccessProvider
    self.livePresetsProvider = livePresetsProvider
    self.onManagePresets = onManagePresets
    self.onRequestPro = onRequestPro
    self.presetSheetContent = presetSheetContent
    self.proSheetContent = proSheetContent
    self.onCompleted = onCompleted.map { handler in { _, outcome in handler(outcome) } }
  }

  init(
    availableServers: [SavedServerState],
    initialServer: SavedServerState,
    makeCoordinator: @escaping (ServerProfile) -> MobileTorrentImportCoordinator,
    initialInput: MobileImportInput? = nil,
    hasProAccess: Bool = false,
    liveProAccessProvider: (() -> Bool)? = nil,
    livePresetsProvider: ((UUID) -> [String])? = nil,
    onManagePresets: ((UUID) -> Void)? = nil,
    onRequestPro: ((MobileProFeature) -> Void)? = nil,
    presetSheetContent: ((UUID) -> PresetSheet)? = nil,
    proSheetContent: ((MobileProFeature) -> ProSheet)? = nil,
    onCompleted: ((ServerProfile, MobileImportSubmissionOutcome) -> Void)? = nil
  ) {
    self.availableServers = availableServers
    self.makeCoordinator = makeCoordinator
    self._selectedServer = State(initialValue: initialServer)
    self._coordinator = State(initialValue: makeCoordinator(initialServer.profile))
    self.initialInput = initialInput
    self.hasProAccess = hasProAccess
    self.liveProAccessProvider = liveProAccessProvider
    self.livePresetsProvider = livePresetsProvider
    self.onManagePresets = onManagePresets
    self.onRequestPro = onRequestPro
    self.presetSheetContent = presetSheetContent
    self.proSheetContent = proSheetContent
    self.onCompleted = onCompleted
  }

  var body: some View {
    NavigationStack {
      Form {
        switch coordinator.state {
        case .idle:
          if isCopyingFile {
            preparingSection
          } else {
            sourceInputSection
          }
        case .preparing:
          preparingSection
        case .preview(let preview):
          previewSections(preview)
        case .submitting(let preview):
          submittingSection(preview)
        case .completed(let outcome):
          outcomeSection(outcome)
        case .failed(let error):
          errorSection(error)
        }
      }
      .navigationTitle(L10n.string("Add Transfer"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(cancelButtonTitle) {
            coordinator.cancel()
            dismiss()
          }
          .disabled(isSubmitting)
        }
        if case .preview(let preview) = coordinator.state {
          ToolbarItem(placement: .confirmationAction) {
            Button(L10n.string("Add")) {
              Task {
                await submitPreview()
              }
            }
            .fontWeight(.semibold)
            .disabled(!canSubmit(preview))
          }
        }
      }
      .fileImporter(
        isPresented: $isFileImporterPresented,
        allowedContentTypes: Self.torrentContentTypes,
        allowsMultipleSelection: false
      ) { result in
        handleFileImport(result)
      }
      .task {
        isSheetVisible = true
        if let initialInput {
          await prepareInput(initialInput)
        }
      }
      .interactiveDismissDisabled(isSubmitting)
      .onChange(of: profileWithLivePresets.downloadDirPresets) { _, presets in
        coordinator.refreshDirectoryPresets(presets)
        if case .preview(let preview) = coordinator.state, !preview.isDestinationOverridden {
          showDestination(preview.destinationDir)
        }
      }
      .onChange(of: shouldDismissInvalidDestination, initial: true) { _, invalid in
        guard invalid else { return }
        coordinator.cancel()
        dismiss()
      }
      .onDisappear {
        isSheetVisible = false
        pendingImportTask?.cancel()
        pendingImportTask = nil
        if !didCompleteAdd {
          coordinator.cancel()
        } else {
          coordinator.cleanupTrackedFiles()
        }
      }
      .sheet(
        isPresented: Binding(
          get: { nestedPresetServerID != nil },
          set: { presented in
            if !presented {
              nestedPresetServerID = nil
            }
          }
        )
      ) {
        if let serverID = nestedPresetServerID, let presetSheetContent {
          presetSheetContent(serverID)
        }
      }
      .sheet(
        isPresented: Binding(
          get: { nestedProFeature != nil },
          set: { presented in
            if !presented {
              nestedProFeature = nil
            }
          }
        )
      ) {
        if let feature = nestedProFeature, let proSheetContent {
          proSheetContent(feature)
        }
      }
    }
  }

  private var shouldDismissInvalidDestination: Bool {
    // Preserve the outcome if a request has already been sent.
    if isSubmitting || didCompleteAdd { return false }
    if case .completed = coordinator.state { return false }
    let stillAvailable = availableServers.contains {
      $0.id == selectedServer.id && $0.credentialLoadWarning == nil
    }
    return !stillAvailable || !coordinator.isDestinationCurrent(profile)
  }

  private var isSubmitting: Bool {
    if case .submitting = coordinator.state {
      return true
    }
    return false
  }

  private var cancelButtonTitle: String {
    if case .completed = coordinator.state {
      return L10n.string("Done")
    }
    return L10n.string("Cancel")
  }

  private var sourceInputSection: some View {
    Group {
      Section {
        Picker(L10n.string("Source"), selection: $sourceMode) {
          ForEach(SourceMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .pickerStyle(.segmented)
      }

      Section(L10n.string("Target Server")) {
        if availableServers.count > 1, makeCoordinator != nil {
          Picker(
            L10n.string("Destination"),
            selection: Binding(
              get: { selectedServer.id },
              set: { switchDestinationServer(to: $0) }
            )
          ) {
            ForEach(availableServers) { server in
              Text("\(displayText(server.profile.name)) (\(server.profile.engine.shortBadge))")
                .tag(server.id)
            }
          }
        } else {
          LabeledContent(L10n.string("Name"), value: displayText(profile.name))
        }
        LabeledContent(L10n.string("Engine"), value: profile.engine.displayName)
        LabeledContent(L10n.string("Endpoint")) {
          Text(redactedEndpoint)
            .font(.caption.monospaced())
            .multilineTextAlignment(.trailing)
        }
      }

      if sourceMode == .magnet {
        Section(L10n.string("Magnet URI")) {
          TextField(
            "magnet:?xt=urn:btih:...",
            text: $magnetText,
            axis: .vertical
          )
          .lineLimit(3...6)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.callout.monospaced())

          MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center) {
            Button {
              if let pasted = UIPasteboard.general.string {
                magnetText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                localValidationError = nil
              }
            } label: {
              Label(L10n.string("Paste"), systemImage: "doc.on.clipboard")
            }

            if !dynamicTypeSize.isAccessibilitySize {
              Spacer()
            }

            Button(L10n.string("Preview Magnet")) {
              Task {
                await prepareInput(.magnetURI(magnetText))
              }
            }
            .mobilePrimaryProminentButton()
            .disabled(magnetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
        }
      } else {
        Section(L10n.string("Select .torrent File")) {
          Button {
            localValidationError = nil
            isFileImporterPresented = true
          } label: {
            Label(L10n.string("Choose .torrent File"), systemImage: "doc.badge.plus")
          }
          .mobilePrimaryProminentButton()
        }
      }

      if let localValidationError {
        Section {
          Label(localValidationError, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.red)
        }
      }
    }
  }

  private var preparingSection: some View {
    Section {
      HStack(spacing: 12) {
        ProgressView()
        Text(L10n.string("Validating input and checking PT Safe Mode..."))
          .foregroundStyle(.secondary)
      }
      .padding(.vertical, 8)
    }
  }

  @ViewBuilder
  private func previewSections(_ preview: MobileImportPreview) -> some View {
    if let lastError = coordinator.lastError {
      Section {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            lastError.errorDescription ?? L10n.string("Import could not be submitted."),
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.footnote)
          .foregroundStyle(.red)

          if case .ptSafeModeBlocked = lastError, preview.startImmediately {
            Button(L10n.string("Switch to Start Paused")) {
              coordinator.updateStartImmediately(false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
      }
    }

    if let existing = preview.existingTaskMatch {
      Section {
        VStack(alignment: .leading, spacing: 4) {
          Label(L10n.string("Already on Server"), systemImage: "doc.on.doc.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.orange)
          Text(existing.redactedName)
            .font(.caption.weight(.medium))
          Text(existing.explanation)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
      }
    }

    Section(L10n.string("Preview")) {
      LabeledContent(L10n.string("Title")) {
        Text(preview.prepared.displayName)
          .multilineTextAlignment(.trailing)
      }
      if let hash = preview.prepared.infoHash {
        LabeledContent(L10n.string("Info Hash")) {
          Text(String(hash.prefix(12)))
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
        }
      }
      if let fileCount = preview.safetyReport.preview.fileCount {
        LabeledContent(L10n.string("Files"), value: Formatters.count(fileCount))
      }
      if let totalBytes = preview.safetyReport.preview.totalSizeBytes {
        LabeledContent(L10n.string("Size"), value: Formatters.compactBytes(totalBytes))
      }
      if let isPrivate = preview.safetyReport.preview.isPrivate {
        LabeledContent(
          L10n.string("Privacy"),
          value: isPrivate ? L10n.string("Private") : L10n.string("Public")
        )
      }
      if !preview.safetyReport.preview.trackerHosts.isEmpty {
        LabeledContent(L10n.string("Trackers")) {
          Text(preview.safetyReport.preview.trackerHosts.joined(separator: ", "))
            .font(.caption)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(.secondary)
        }
      }
      if let ruleSummary = preview.safetyReport.preview.hitAndRunRuleSummary {
        LabeledContent(L10n.string("H&R Policy")) {
          Text(ruleSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }

    Section(L10n.string("Target Server & Safety")) {
      if availableServers.count > 1, makeCoordinator != nil {
        Picker(
          L10n.string("Destination"),
          selection: Binding(
            get: { selectedServer.id },
            set: { switchDestinationServer(to: $0) }
          )
        ) {
          ForEach(availableServers) { server in
            Text("\(displayText(server.profile.name)) (\(server.profile.engine.shortBadge))")
              .tag(server.id)
          }
        }
      }
      LabeledContent(L10n.string("Server"), value: preview.safetyReport.serverName)
      LabeledContent(L10n.string("Engine"), value: preview.safetyReport.engine.displayName)
      LabeledContent(L10n.string("Endpoint")) {
        Text(preview.safetyReport.preview.redactedEndpoint)
          .font(.caption.monospaced())
          .multilineTextAlignment(.trailing)
      }
      LabeledContent(L10n.string("PT Safe Mode")) {
        let verified = preview.safetyReport.ptSafeAssessment.isVerified
        Label(
          preview.safetyReport.ptSafeAssessment.badgeTitle,
          systemImage: preview.safetyReport.ptSafeAssessment.symbolName
        )
        .foregroundStyle(
          verified
            ? MobileTheme.successForeground.color(for: colorScheme)
            : MobileTheme.warningForeground.color(for: colorScheme)
        )
      }
      if !preview.safetyReport.ptSafeAssessment.isVerified {
        Label(
          preview.safetyReport.ptSafeAssessment.explanation,
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
      }
    }

    Section(L10n.string("Remote Destination")) {
      let missingPresetNotice = preview.autoClassification.missingPresetNotice.map {
        DirectoryPresetDraft.display($0, servers: availableServers)
      }
      let requestedPreset: String? = {
        if case .missingPreset(let requested, _) = preview.autoClassification.presetStatus {
          return requested
        }
        return nil
      }()
      let currentProfile = profileWithLivePresets
      let liveSuggestions = DownloadDirectoryCatalog.buildSuggestions(
        sessionDownloadDir: preview.directorySuggestions.first {
          $0.source == .daemonDefault
        }?.path,
        savedPresets: currentProfile.downloadDirPresets,
        discovered: preview.directorySuggestions.compactMap { suggestion in
          suggestion.source == .discovered
            ? DiscoveredDownloadDirectory(
              path: suggestion.path,
              torrentCount: suggestion.torrentCount,
              latestAddedDate: suggestion.latestAddedDate
            )
            : nil
        }
      )
      let pickerModel = MobileDirectoryPresetPickerModel(
        serverProfile: currentProfile,
        suggestions: liveSuggestions,
        hasProAccess: effectiveProAccess,
        missingPresetNotice: missingPresetNotice
      )
      let managePresetsHandler: (() -> Void)? =
        presetSheetContent != nil
        ? { nestedPresetServerID = selectedServer.id }
        : onManagePresets.map { handler in { handler(selectedServer.id) } }
      let requestProHandler: (() -> Void)? =
        proSheetContent != nil
        ? { nestedProFeature = .directoryPresetsAndBatchActions }
        : onRequestPro.map { handler in { handler(.directoryPresetsAndBatchActions) } }
      MobileDirectoryPresetPicker(
        model: pickerModel,
        destinationText: Binding(
          get: { destinationText },
          set: { newValue in
            maskedDestination = nil
            destinationText = newValue
            coordinator.updateDestinationDir(newValue)
          }
        ),
        maskedPlaceholder: maskedDestination,
        usesCategoryRouting: preview.usesCategoryRouting,
        ruleRequestedPreset: requestedPreset,
        secrets: [profile.password],
        onSelectPath: { path in
          showDestination(path)
          coordinator.updateDestinationDir(path)
        },
        onResetToDefault: {
          showDestination(nil)
          coordinator.updateDestinationDir(nil)
        },
        onManagePresets: managePresetsHandler,
        onRequestPro: requestProHandler
      )
    }

    categoryAndLabelsSection(preview)

    Section(L10n.string("Start State")) {
      Toggle(
        L10n.string("Start Immediately"),
        isOn: Binding(
          get: { preview.startImmediately },
          set: { coordinator.updateStartImmediately($0) }
        )
      )
      if !preview.startImmediately {
        Text(
          L10n.string("The transfer will be added paused so no announce occurs until you start it.")
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }

    if let notice = preview.capabilitiesNotice {
      Section(L10n.string("Availability")) {
        Label(notice, systemImage: "info.circle")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }

    if let metadata = preview.prepared.metadata, preview.prepared.supportsFileSelection {
      fileSelectionSection(metadata: metadata, preview: preview)
    }

    Section {
      Button(L10n.string("Choose Different Source")) {
        coordinator.reset()
        localValidationError = nil
      }
      .foregroundStyle(.secondary)
    }
  }

  private func fileSelectionSection(
    metadata: TorrentFileMetadata,
    preview: MobileImportPreview
  ) -> some View {
    let payloadFiles = metadata.files.filter { !$0.isPadding }
    let selectedCount = preview.fileSelection.selectedFileCount(allFiles: metadata.files)
    let selectedBytes = preview.fileSelection.selectedBytes(allFiles: metadata.files)

    return Section {
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
        Text(
          L10n.format(
            "%lld of %lld selected (%@)",
            selectedCount,
            payloadFiles.count,
            Formatters.compactBytes(selectedBytes)
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        if !dynamicTypeSize.isAccessibilitySize {
          Spacer()
        }

        HStack(spacing: 12) {
          Button(L10n.string("All")) {
            var next = preview.fileSelection
            next.selectAll(files: metadata.files)
            coordinator.updateFileSelection(next)
          }
          .buttonStyle(.borderless)
          .font(.caption)

          Button(L10n.string("None")) {
            var next = preview.fileSelection
            next.deselectAll()
            coordinator.updateFileSelection(next)
          }
          .buttonStyle(.borderless)
          .font(.caption)
        }
      }

      if preview.prepared.paddingExcludedCount > 0 {
        Text(
          L10n.plural(
            preview.prepared.paddingExcludedCount,
            singular: "%lld padding file excluded automatically.",
            plural: "%lld padding files excluded automatically."
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }

      ForEach(payloadFiles) { file in
        fileRow(file: file, preview: preview)
      }
    } header: {
      Text(L10n.string("Files & Priorities"))
    }
  }

  private func fileRow(file: TorrentParsedFile, preview: MobileImportPreview) -> some View {
    let isWanted = preview.fileSelection.isWanted(file.index)
    let currentPriority = preview.fileSelection.priority(for: file.index)

    let safePath = displayText(file.relativePath)
    return MobileAdaptiveStack(
      horizontalAlignment: .leading,
      verticalAlignment: .center,
      spacing: 10
    ) {
      HStack(spacing: 10) {
        Button {
          var next = preview.fileSelection
          next.setWanted(!isWanted, for: file.index)
          coordinator.updateFileSelection(next)
        } label: {
          Image(systemName: isWanted ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isWanted ? Color.accentColor : .secondary)
            .font(.title3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(safePath)
        .accessibilityValue(isWanted ? L10n.string("Selected") : L10n.string("Skipped"))
        .accessibilityHint(
          isWanted
            ? L10n.string("Double tap to skip this file.")
            : L10n.string("Double tap to include this file.")
        )

        VStack(alignment: .leading, spacing: 2) {
          Text(safePath)
            .font(.caption)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(isWanted ? .primary : .secondary)
          Text(Formatters.compactBytes(file.length))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }

      if !dynamicTypeSize.isAccessibilitySize {
        Spacer(minLength: 4)
      }

      if isWanted && preview.supportedFilePriorities.count > 1 {
        Picker(
          L10n.format("Priority for %@", safePath),
          selection: Binding(
            get: { currentPriority },
            set: { newPriority in
              var next = preview.fileSelection
              next.setPriority(newPriority, for: file.index)
              coordinator.updateFileSelection(next)
            }
          )
        ) {
          ForEach(preview.supportedFilePriorities) { priority in
            Text(priority.label).tag(priority)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .accessibilityLabel(L10n.format("Priority for %@", safePath))
      }
    }
  }

  private func submittingSection(_ preview: MobileImportPreview) -> some View {
    Section {
      HStack(spacing: 12) {
        ProgressView()
        Text(L10n.format("Adding %@...", preview.prepared.displayName))
          .foregroundStyle(.secondary)
      }
      .padding(.vertical, 8)
    }
  }

  @ViewBuilder
  private func outcomeSection(_ outcome: MobileImportSubmissionOutcome) -> some View {
    switch outcome {
    case .added(let result, let warningMessage):
      Section {
        Label(L10n.string("Transfer Added"), systemImage: "checkmark.circle.fill")
          .font(.headline)
          .foregroundStyle(.green)
        Text(SensitiveTextRedactor.redactSensitiveText(result.name))
          .font(.callout)
        if let warningMessage {
          Text(warningMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    case .duplicate(let existing, let explanation):
      Section {
        Label(L10n.string("Already on Server"), systemImage: "doc.on.doc.fill")
          .font(.headline)
          .foregroundStyle(.orange)
        Text(SensitiveTextRedactor.redactSensitiveText(existing.name))
          .font(.callout)
        Text(explanation)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    case .unconfirmedUpload:
      Section {
        Label(
          L10n.string("Could not verify the new transfer."), systemImage: "questionmark.circle"
        )
        .foregroundStyle(.orange)
        Text(L10n.string("Refresh Transfers before retrying. File settings were left unchanged."))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    case .uncertainAfterConnectionLoss(_, let explanation):
      Section {
        Label(L10n.string("Connection Interrupted"), systemImage: "wifi.exclamationmark")
          .font(.headline)
          .foregroundStyle(.orange)
        Text(explanation)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    case .cancelled:
      Section {
        Label(L10n.string("Import Cancelled"), systemImage: "xmark.circle")
          .font(.headline)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func errorSection(_ error: MobileImportValidationError) -> some View {
    Section {
      Label(
        error.errorDescription ?? L10n.string("Import failed."),
        systemImage: "exclamationmark.triangle.fill"
      )
      .font(.callout)
      .foregroundStyle(.red)
      Button(L10n.string("Try Again")) {
        coordinator.reset()
        localValidationError = nil
      }
    }
  }

  private func canSubmit(_ preview: MobileImportPreview) -> Bool {
    if let metadata = preview.prepared.metadata, preview.prepared.supportsFileSelection {
      return preview.fileSelection.hasSelectedPayloadFile(allFiles: metadata.files)
    }
    return true
  }

  private func handleFileImport(_ result: Result<[URL], Error>) {
    switch result {
    case .success(let urls):
      guard let url = urls.first, isSheetVisible, case .idle = coordinator.state else { return }
      isCopyingFile = true
      localValidationError = nil
      pendingImportTask?.cancel()
      let password = profile.password
      pendingImportTask = Task {
        defer { isCopyingFile = false }
        let copyResult: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
          do {
            return .success(try MobileImportTempFileCleaner.copyToTemporaryFile(from: url))
          } catch {
            return .failure(error)
          }
        }.value
        switch copyResult {
        case .success(let tempURL):
          guard !Task.isCancelled && isSheetVisible else {
            MobileImportTempFileCleaner.removeTemporaryFiles([tempURL])
            return
          }
          await prepareInput(.torrentFile(tempURL, cleanupTemporaryFile: true))
        case .failure(let error):
          guard !Task.isCancelled && isSheetVisible else { return }
          localValidationError = SafetyRedactor.redactError(error, secrets: [password])
        }
      }
      coordinator.trackTask(pendingImportTask)
    case .failure(let error):
      localValidationError = SafetyRedactor.redactError(error, secrets: [profile.password])
    }
  }

  private func displayText(_ text: String) -> String {
    MobileTorrentImporter.displayText(text, secrets: [profile.password])
  }

  // Never allow edits to a redaction placeholder to become a remote path.
  private func showDestination(_ raw: String?) {
    let path = raw ?? ""
    let safe = displayText(path)
    maskedDestination = safe == path ? nil : safe
    destinationText = safe == path ? path : ""
  }

  private func categoryAndLabelsSection(_ preview: MobileImportPreview) -> some View {
    Section(L10n.string("Category & Labels")) {
      if let ruleName = preview.autoClassification.winningRuleName {
        LabeledContent(
          L10n.string("Matched Rule"),
          value: DirectoryPresetDraft.display(ruleName, servers: availableServers)
        )
        .font(.caption)
      }

      let displayNotices = preview.autoClassification.notices.filter {
        $0 != preview.autoClassification.missingPresetNotice
      }
      ForEach(displayNotices, id: \.self) { notice in
        Label(
          DirectoryPresetDraft.display(notice, servers: availableServers),
          systemImage: "info.circle.fill"
        )
        .font(.caption)
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
      }

      if profile.capabilities.supportsCategories {
        Picker(
          L10n.string("Category"),
          selection: Binding(
            get: { preview.selectedCategory ?? "" },
            set: { newValue in
              coordinator.updateCategory(newValue.isEmpty ? nil : newValue)
              if case .preview(let updated) = coordinator.state, !updated.isDestinationOverridden {
                showDestination(updated.destinationDir)
              }
            }
          )
        ) {
          Text(L10n.string("Uncategorized")).tag("")
          ForEach(preview.autoClassification.availableCategories) { category in
            Text(displayText(category.name)).tag(category.name)
          }
          if let selected = preview.selectedCategory,
            !preview.autoClassification.availableCategories.contains(where: {
              $0.name == selected
            })
          {
            Text(displayText(selected)).tag(selected)
          }
        }
      } else {
        LabeledContent(
          L10n.string("Category"),
          value: L10n.string("Not supported (use labels)")
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      if preview.autoClassification.supportsLabels {
        TextField(
          L10n.string("Labels (comma-separated)"),
          text: Binding(
            get: { labelsText },
            set: { newValue in
              labelsText = newValue
              let parsed =
                newValue
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
              coordinator.updateLabels(parsed)
            }
          )
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.callout)
      } else {
        Text(L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"))
          .font(.caption)
      }
    }
  }

  private func prepareInput(_ input: MobileImportInput) async {
    await coordinator.prepare(input: input, profile: profile)
    coordinator.refreshDirectoryPresets(profileWithLivePresets.downloadDirPresets)
    if case .preview(let preview) = coordinator.state {
      showDestination(preview.destinationDir)
      labelsText = preview.selectedLabels.joined(separator: ", ")
    }
  }

  private func switchDestinationServer(to serverID: UUID) {
    guard serverID != selectedServer.id,
      let next = availableServers.first(where: { $0.id == serverID }),
      let makeCoordinator
    else {
      return
    }
    pendingImportTask?.cancel()
    pendingImportTask = nil
    coordinator.cancel()
    selectedServer = next
    destinationText = ""
    labelsText = ""
    maskedDestination = nil
    localValidationError = nil
    coordinator = makeCoordinator(next.profile)
  }

  private func submitPreview() async {
    let targetProfile = profile
    guard let outcome = await coordinator.submit(profile: targetProfile) else { return }
    didCompleteAdd = true
    onCompleted?(targetProfile, outcome)
  }
}
