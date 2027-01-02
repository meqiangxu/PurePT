import PurePTCore
import SwiftUI

/// SwiftUI confirmation sheet hosted inside `PurePTShareExtension`.
struct ShareExtensionRootView: View {
  private static let openAppURL = URL(string: "purept://open")

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.openURL) private var openURL

  let coordinator: MobileShareExtensionCoordinator
  let onCancel: () -> Void
  let onComplete: () -> Void

  @State private var destinationText: String = ""
  @State private var labelsText: String = ""
  @State private var maskedLabels: String?
  @State private var maskedDestination: String?
  @State private var syncedPreviewKey: String?
  @State private var openAppFailed = false

  private var importCoordinator: MobileTorrentImportCoordinator? {
    coordinator.importCoordinator
  }

  private var selectedProfile: ServerProfile? {
    coordinator.selectedServer?.profile
  }

  private var currentSecrets: [String] {
    guard let password = selectedProfile?.password, !password.isEmpty else { return [] }
    return [password]
  }

  private var preferredScheme: ColorScheme? {
    switch coordinator.appearanceModeRawValue {
    case "light": return .light
    case "dark": return .dark
    default: return nil
    }
  }

  var body: some View {
    NavigationStack {
      Form {
        switch coordinator.phase {
        case .loading:
          loadingSection
        case .proRequired(let reason):
          proRequiredSections(reason)
        case .configurationUnavailable(let error):
          configurationErrorSection(error)
        case .invalidInput(let failure):
          invalidInputSection(failure)
        case .ready:
          readyContent
        }
      }
      .disabled(coordinator.isSubmitting)
      .navigationTitle(L10n.string("Send to PurePT"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(cancelButtonTitle) {
            if coordinator.isCompleted {
              onComplete()
            } else {
              coordinator.cancel()
              onCancel()
            }
          }
          .disabled(coordinator.isSubmitting)
        }
        if coordinator.phase == .ready,
          let importCoordinator,
          case .preview(let preview) = importCoordinator.state
        {
          ToolbarItem(placement: .confirmationAction) {
            Button(L10n.string("Add")) {
              Task {
                await coordinator.submit()
              }
            }
            .fontWeight(.semibold)
            .disabled(coordinator.isSubmitting || coordinator.isCompleted || !canSubmit(preview))
          }
        }
      }
    }
    .preferredColorScheme(preferredScheme)
    .environment(\.locale, coordinator.languageMode.effectiveLocale)
    .interactiveDismissDisabled(coordinator.isSubmitting)
    .onChange(of: previewSyncToken, initial: true) { _, _ in
      syncEditableFieldsFromPreview()
    }
    .task {
      await coordinator.load()
    }
  }

  private var cancelButtonTitle: String {
    if coordinator.isCompleted {
      return L10n.string("Done")
    }
    switch coordinator.phase {
    case .proRequired, .configurationUnavailable, .invalidInput:
      return L10n.string("Close")
    case .loading, .ready:
      return L10n.string("Cancel")
    }
  }

  private var previewSyncToken: String {
    guard let serverID = coordinator.selectedServer?.id,
      let importCoordinator,
      case .preview(let preview) = importCoordinator.state
    else {
      return ""
    }
    return
      "\(serverID.uuidString):\(coordinator.prepareGeneration):\(preview.prepared.submissionKey)"
  }

  private var loadingSection: some View {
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
  private func proRequiredSections(_ reason: MobileShareProGateReason) -> some View {
    Section {
      VStack(alignment: .leading, spacing: 10) {
        Label(reason.title, systemImage: "lock.fill")
          .font(.headline)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        Text(reason.explanation)
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
        Text(reason.manualImportGuidance)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.vertical, 4)
    }

    Section {
      if let url = Self.openAppURL {
        Button {
          openAppFailed = false
          openURL(url) { accepted in
            if accepted {
              onComplete()
            } else {
              openAppFailed = true
            }
          }
        } label: {
          Label(L10n.string("Open PurePT"), systemImage: "arrow.up.forward.app")
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .mobilePrimaryProminentButton()
      }
      if openAppFailed {
        Text(L10n.string("Open PurePT directly from the Home Screen to continue."))
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func configurationErrorSection(
    _ error: MobileShareExtensionCoordinator.ConfigurationError
  ) -> some View {
    Group {
      Section {
        Label(
          error.errorDescription ?? L10n.string("Configuration Unavailable"),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.callout)
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
      }
      if let url = Self.openAppURL {
        Section {
          Button {
            openAppFailed = false
            openURL(url) { accepted in
              if accepted {
                onComplete()
              } else {
                openAppFailed = true
              }
            }
          } label: {
            Label(L10n.string("Open PurePT"), systemImage: "arrow.up.forward.app")
              .frame(maxWidth: .infinity, alignment: .center)
          }
          .mobilePrimaryProminentButton()
          if openAppFailed {
            Text(L10n.string("Open PurePT directly from the Home Screen to continue."))
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
  }

  private func invalidInputSection(_ failure: MobileShareInputFailure) -> some View {
    Section {
      VStack(alignment: .leading, spacing: 8) {
        Label(L10n.string("Unsupported Share Item"), systemImage: "doc.questionmark")
          .font(.headline)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        Text(failure.errorDescription ?? L10n.string("No supported torrent input was found."))
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.vertical, 4)
    }
  }

  @ViewBuilder
  private var readyContent: some View {
    if let importCoordinator {
      switch importCoordinator.state {
      case .idle, .preparing:
        loadingSection
      case .preview(let preview):
        previewSections(preview, importCoordinator: importCoordinator)
      case .submitting(let preview):
        Section {
          HStack(spacing: 12) {
            ProgressView()
            Text(L10n.format("Adding %@...", preview.prepared.displayName))
              .foregroundStyle(.secondary)
          }
          .padding(.vertical, 8)
        }
      case .completed(let outcome):
        outcomeSection(outcome)
      case .failed(let error):
        failedSection(error)
      }
    } else {
      loadingSection
    }
  }

  @ViewBuilder
  private func previewSections(
    _ preview: MobileImportPreview,
    importCoordinator: MobileTorrentImportCoordinator
  ) -> some View {
    if let lastError = importCoordinator.lastError {
      Section {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            lastError.errorDescription ?? L10n.string("Import could not be submitted."),
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.footnote)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)

          if case .ptSafeModeBlocked = lastError, preview.startImmediately {
            Button(L10n.string("Switch to Start Paused")) {
              importCoordinator.updateStartImmediately(false)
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
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          Text(existing.redactedName)
            .font(.caption.weight(.medium))
          Text(existing.explanation)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
      }
    }

    if !coordinator.credentialFailedServers.isEmpty {
      Section {
        Label(
          L10n.string(
            "Some saved servers are hidden because their Keychain passwords could not be read."
          ),
          systemImage: "key.slash"
        )
        .font(.caption)
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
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
      if coordinator.availableServers.count > 1, let currentID = coordinator.selectedServer?.id {
        Picker(
          L10n.string("Destination"),
          selection: Binding(
            get: { currentID },
            set: { nextID in
              Task {
                await coordinator.selectServer(id: nextID)
              }
            }
          )
        ) {
          ForEach(coordinator.availableServers) { server in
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
        MobileLabeledStatusValue(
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

        if case .unavailable = preview.safetyReport.ptSafeAssessment.state {
          Button(L10n.string("Retry Connection")) {
            Task {
              await coordinator.retryPrepare()
            }
          }
          .font(.caption)
        }
      }
    }

    if let profile = selectedProfile {
      Section(L10n.string("Remote Destination")) {
        let requestedPreset: String? = {
          if case .missingPreset(let requested, _) = preview.autoClassification.presetStatus {
            return requested
          }
          return nil
        }()
        let liveSuggestions = DownloadDirectoryCatalog.buildSuggestions(
          sessionDownloadDir: preview.directorySuggestions.first {
            $0.source == .daemonDefault
          }?.path,
          savedPresets: profile.downloadDirPresets,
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
          serverProfile: profile,
          suggestions: liveSuggestions,
          hasProAccess: true,
          missingPresetNotice: preview.autoClassification.missingPresetNotice.map {
            displayText($0)
          }
        )
        MobileDirectoryPresetPicker(
          model: pickerModel,
          destinationText: Binding(
            get: { destinationText },
            set: { newValue in
              maskedDestination = nil
              destinationText = newValue
              importCoordinator.updateDestinationDir(newValue)
            }
          ),
          maskedPlaceholder: maskedDestination,
          usesCategoryRouting: preview.usesCategoryRouting,
          ruleRequestedPreset: requestedPreset,
          secrets: currentSecrets,
          onSelectPath: { path in
            showDestination(path)
            importCoordinator.updateDestinationDir(path)
          },
          onResetToDefault: {
            showDestination(nil)
            importCoordinator.updateDestinationDir(nil)
          }
        )
      }

      categoryAndLabelsSection(preview, profile: profile, importCoordinator: importCoordinator)
    }

    Section(L10n.string("Start State")) {
      Toggle(
        L10n.string("Start Immediately"),
        isOn: Binding(
          get: { preview.startImmediately },
          set: { importCoordinator.updateStartImmediately($0) }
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
      fileSelectionSection(
        metadata: metadata,
        preview: preview,
        importCoordinator: importCoordinator
      )
    }
  }

  private func categoryAndLabelsSection(
    _ preview: MobileImportPreview,
    profile: ServerProfile,
    importCoordinator: MobileTorrentImportCoordinator
  ) -> some View {
    Section(L10n.string("Category & Labels")) {
      if let ruleName = preview.autoClassification.winningRuleName {
        LabeledContent(L10n.string("Matched Rule"), value: displayText(ruleName))
          .font(.caption)
      }

      let displayNotices = preview.autoClassification.notices.filter {
        $0 != preview.autoClassification.missingPresetNotice
      }
      ForEach(displayNotices, id: \.self) { notice in
        Label(displayText(notice), systemImage: "info.circle.fill")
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
              importCoordinator.updateCategory(newValue.isEmpty ? nil : newValue)
              if case .preview(let updated) = importCoordinator.state,
                !updated.isDestinationOverridden
              {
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
          value: preview.selectedCategory.map { displayText($0) }
            ?? L10n.string("Not supported (use labels)")
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        if preview.selectedCategory != nil {
          Button(L10n.string("Clear")) {
            importCoordinator.updateCategory(nil)
            if case .preview(let updated) = importCoordinator.state,
              !updated.isDestinationOverridden
            {
              showDestination(updated.destinationDir)
            }
          }
          .font(.caption)
        }
      }

      if preview.autoClassification.supportsLabels {
        if let maskedLabels {
          LabeledContent(L10n.string("Labels (comma-separated)"), value: maskedLabels)
          Button(L10n.string("Clear")) {
            self.maskedLabels = nil
            importCoordinator.updateLabels([])
          }
        } else {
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
                importCoordinator.updateLabels(parsed)
              }
            )
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.callout)
        }
      } else {
        Text(L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"))
          .font(.caption)
        if !preview.selectedLabels.isEmpty {
          LabeledContent(
            L10n.string("Labels (comma-separated)"),
            value: preview.selectedLabels.map(displayText).joined(separator: ", ")
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          Button(L10n.string("Clear")) {
            maskedLabels = nil
            labelsText = ""
            importCoordinator.updateLabels([])
          }
          .font(.caption)
        }
      }
    }
  }

  private func fileSelectionSection(
    metadata: TorrentFileMetadata,
    preview: MobileImportPreview,
    importCoordinator: MobileTorrentImportCoordinator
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
            importCoordinator.updateFileSelection(next)
          }
          .buttonStyle(.borderless)
          .font(.caption)

          Button(L10n.string("None")) {
            var next = preview.fileSelection
            next.deselectAll()
            importCoordinator.updateFileSelection(next)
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
        fileRow(file: file, preview: preview, importCoordinator: importCoordinator)
      }
    } header: {
      Text(L10n.string("Files & Priorities"))
    }
  }

  private func fileRow(
    file: TorrentParsedFile,
    preview: MobileImportPreview,
    importCoordinator: MobileTorrentImportCoordinator
  ) -> some View {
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
          importCoordinator.updateFileSelection(next)
        } label: {
          Image(systemName: isWanted ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isWanted ? Color.accentColor : .secondary)
            .font(.title3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(safePath)
        .accessibilityValue(isWanted ? L10n.string("Selected") : L10n.string("Skipped"))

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
              importCoordinator.updateFileSelection(next)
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

  @ViewBuilder
  private func outcomeSection(_ outcome: MobileImportSubmissionOutcome) -> some View {
    switch outcome {
    case .added(let result, let warningMessage):
      Section {
        Label(L10n.string("Transfer Added"), systemImage: "checkmark.circle.fill")
          .font(.headline)
          .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
        Text(displayText(result.name))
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
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        Text(displayText(existing.name))
          .font(.callout)
        Text(explanation)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    case .unconfirmedUpload:
      Section {
        Label(
          L10n.string("Could not verify the new transfer."),
          systemImage: "questionmark.circle"
        )
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        Text(L10n.string("Refresh Transfers before retrying. File settings were left unchanged."))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    case .uncertainAfterConnectionLoss(_, let explanation):
      Section {
        Label(L10n.string("Connection Interrupted"), systemImage: "wifi.exclamationmark")
          .font(.headline)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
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

  private func failedSection(_ error: MobileImportValidationError) -> some View {
    Section {
      Label(
        error.errorDescription ?? L10n.string("Import failed."),
        systemImage: "exclamationmark.triangle.fill"
      )
      .font(.callout)
      .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
      Button(L10n.string("Retry Connection")) {
        Task {
          await coordinator.retryPrepare()
        }
      }
    }
  }

  private func canSubmit(_ preview: MobileImportPreview) -> Bool {
    if let metadata = preview.prepared.metadata, preview.prepared.supportsFileSelection {
      return preview.fileSelection.hasSelectedPayloadFile(allFiles: metadata.files)
    }
    return true
  }

  private func displayText(_ text: String) -> String {
    MobileTorrentImporter.displayText(text, secrets: currentSecrets)
  }

  private func showDestination(_ raw: String?) {
    let path = raw ?? ""
    let safe = displayText(path)
    maskedDestination = safe == path ? nil : safe
    destinationText = safe == path ? path : ""
  }

  private func syncEditableFieldsFromPreview() {
    let token = previewSyncToken
    guard !token.isEmpty, token != syncedPreviewKey else { return }
    guard let importCoordinator, case .preview(let preview) = importCoordinator.state else {
      return
    }
    syncedPreviewKey = token
    showDestination(preview.destinationDir)
    let raw = preview.selectedLabels.joined(separator: ", ")
    let safe = preview.selectedLabels.map(displayText).joined(separator: ", ")
    maskedLabels = safe == raw ? nil : safe
    labelsText = safe == raw ? raw : ""
  }
}
