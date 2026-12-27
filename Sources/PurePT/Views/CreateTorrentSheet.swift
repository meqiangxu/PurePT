import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct CreateTorrentAutoSeedOrigin: Equatable, Sendable {
  let profileID: UUID
  let connectionEpoch: Int

  func matches(
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool
  ) -> Bool {
    isConnected && profileID == activeProfileID && connectionEpoch == activeConnectionEpoch
  }
}

enum CreateTorrentAutoSeedOutcome: Equatable, Sendable {
  case added
  case aborted(String)
}

enum CreateTorrentSheetPolicy: Sendable {
  @MainActor
  private final class RejectionBox {
    var notice: String?
  }

  static func canAutoSeed(
    origin: CreateTorrentAutoSeedOrigin,
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool
  ) -> Bool {
    origin.matches(
      activeProfileID: activeProfileID,
      activeConnectionEpoch: activeConnectionEpoch,
      isConnected: isConnected
    )
  }

  static func autoSeedAbortedNotice(
    origin: CreateTorrentAutoSeedOrigin,
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool
  ) -> String? {
    if origin.profileID != activeProfileID || origin.connectionEpoch != activeConnectionEpoch {
      return L10n.string("Server profile changed while the RPC request was in flight.")
    }
    if !isConnected {
      return L10n.string("Daemon Disconnected")
    }
    return nil
  }

  @MainActor
  static func performAutoSeed(
    appState: AppState,
    origin: CreateTorrentAutoSeedOrigin,
    metainfoBase64Provider: @Sendable () async -> String,
    downloadDir: String?,
    paused: Bool
  ) async -> CreateTorrentAutoSeedOutcome {
    if let notice = autoSeedAbortedNotice(
      origin: origin,
      activeProfileID: appState.selectedProfileID,
      activeConnectionEpoch: appState.connectionEpoch,
      isConnected: appState.connectionState.isConnected
    ) {
      return .aborted(notice)
    }

    let metainfoBase64 = await metainfoBase64Provider()
    if let notice = autoSeedAbortedNotice(
      origin: origin,
      activeProfileID: appState.selectedProfileID,
      activeConnectionEpoch: appState.connectionEpoch,
      isConnected: appState.connectionState.isConnected
    ) {
      return .aborted(notice)
    }

    let rejection = RejectionBox()
    let isOriginCurrent: @MainActor @Sendable () -> Bool = { [weak appState] in
      guard let appState else {
        rejection.notice = L10n.string(
          "Server profile changed while the RPC request was in flight."
        )
        return false
      }
      if let notice = autoSeedAbortedNotice(
        origin: origin,
        activeProfileID: appState.selectedProfileID,
        activeConnectionEpoch: appState.connectionEpoch,
        isConnected: appState.connectionState.isConnected
      ) {
        rejection.notice = notice
        return false
      }
      return true
    }

    do {
      _ = try await appState.addTorrent(
        metainfoBase64: metainfoBase64,
        downloadDir: downloadDir,
        paused: paused,
        canSubmit: isOriginCurrent,
        isCurrent: isOriginCurrent
      )
      return .added
    } catch {
      if let notice = rejection.notice {
        return .aborted(SensitiveTextRedactor.redactSensitiveText(notice))
      }
      if error is CancellationError {
        let notice =
          autoSeedAbortedNotice(
            origin: origin,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected
          ) ?? TorrentCreationError.cancelled.errorDescription ?? error.localizedDescription
        return .aborted(SensitiveTextRedactor.redactSensitiveText(notice))
      }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .aborted(SensitiveTextRedactor.redactSensitiveText(detail))
    }
  }

  static func defaultSeedingDirectory(
    for sourceURL: URL,
    profile: ServerProfile,
    sessionDownloadDir: String?
  ) -> String {
    let parentURL = sourceURL.deletingLastPathComponent()
    if let mapped = LocalFilePathResolver.reverseMapLocalDirectory(parentURL, profile: profile) {
      return mapped
    }
    if profile.isLocal {
      return parentURL.standardizedFileURL.path
    }
    _ = sessionDownloadDir
    return ""
  }

  static func redactedAnnounceAfterSave(_ rawAnnounce: String) -> String {
    let trimmed = rawAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return SensitiveTextRedactor.redactTrackerURL(trimmed)
  }

  static func validateAnnounceInput(_ rawAnnounce: String) -> String? {
    let trimmed = rawAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.localizedCaseInsensitiveContains("REDACTED") {
      return L10n.string("Re-enter the announce URL; the saved passkey was redacted.")
    }
    switch TrackerURLValidator.normalizeAndValidate(trimmed) {
    case .success:
      return nil
    case .failure(let error):
      return error.errorDescription ?? error.localizedDescription
    }
  }
}

struct CreateTorrentSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var selectedSourceURL: URL?
  @State private var inventory: TorrentSourceInventory?
  @State private var isScanningSource: Bool = false
  @State private var scanTask: Task<Void, Never>?
  @State private var scanGeneration: Int = 0

  @State private var excludeHiddenFiles: Bool = true
  @State private var announceURLInput: String = ""
  @State private var pieceSizeOption: TorrentPieceSizeOption = .auto
  @State private var isPrivate: Bool = true
  @State private var sourceTagInput: String = ""
  @State private var commentInput: String = ""

  @State private var addToPurePTAfterCreation: Bool = false
  @State private var seedingDirectory: String = ""
  @State private var startSeedingPaused: Bool = false
  @State private var isEnforcingPTSafeMode: Bool = false

  @State private var isCreatingTorrent: Bool = false
  @State private var creationProgress: TorrentCreationProgress?
  @State private var creationTask: Task<Void, Never>?

  @State private var completionResult: TorrentCreationResult?
  @State private var savedTorrentURL: URL?
  @State private var seedingErrorMessage: String?
  @State private var didAddForSeeding: Bool = false
  @State private var errorMessage: String?
  @State private var isDropTargeted: Bool = false

  private var isBusy: Bool {
    isScanningSource || isCreatingTorrent
  }

  private var announceValidationError: String? {
    CreateTorrentSheetPolicy.validateAnnounceInput(announceURLInput)
  }

  private var resolvedPieceLength: Int? {
    guard let inventory else { return nil }
    return pieceSizeOption.resolvedPieceLength(forTotalSize: inventory.totalSize)
  }

  private var estimatedPieceCount: Int {
    guard let inventory, let resolvedPieceLength else { return 0 }
    return inventory.pieceCount(forPieceLength: resolvedPieceLength)
  }

  private var isBlockedByPTSafeMode: Bool {
    guard addToPurePTAfterCreation else { return false }
    return AddTorrentPTSafePolicy.isUnpausedAddBlocked(
      ptSafeModeEnabled: appState.ptSafeModeEnabled,
      startPaused: startSeedingPaused,
      isPTSafe: appState.isPTSafe
    )
  }

  private var canCreateTorrent: Bool {
    inventory != nil
      && !isBusy
      && announceValidationError == nil
      && !isBlockedByPTSafeMode
      && (!addToPurePTAfterCreation || appState.connectionState.isConnected)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      headerSection

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          sourceSelectionSection
          if let inventory {
            inventorySummaryCard(inventory)
          }
          metadataSection
          seedingSection
          if let creationProgress, isCreatingTorrent {
            hashingProgressCard(creationProgress)
          }
          if let completionResult {
            completionBanner(completionResult)
          }
          if let errorMessage {
            errorBanner(errorMessage)
          }
        }
        .padding(.vertical, 2)
      }

      footerButtons
    }
    .padding(20)
    .frame(width: 580)
    .frame(maxHeight: 680)
    .onDisappear {
      scanTask?.cancel()
      scanTask = nil
      creationTask?.cancel()
      creationTask = nil
    }
  }

  private var headerSection: some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text("Create Private Torrent")
          .font(.title3.weight(.semibold))
        Text("Generate a BEP 27 compliant .torrent file with streaming SHA-1 hashing.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
    }
  }

  private var sourceSelectionSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Source Payload")
        .font(.headline)

      HStack(spacing: 8) {
        Button("Choose File...") {
          chooseSource(canChooseDirectories: false)
        }
        .disabled(isBusy)

        Button("Choose Folder...") {
          chooseSource(canChooseDirectories: true)
        }
        .disabled(isBusy)

        Spacer()

        if isScanningSource {
          ProgressView()
            .controlSize(.small)
          Text("Scanning payload...")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      Toggle("Exclude hidden files & .DS_Store", isOn: $excludeHiddenFiles)
        .disabled(isBusy)
        .onChange(of: excludeHiddenFiles) { _, _ in
          if let selectedSourceURL {
            scanSourceURL(selectedSourceURL)
          }
        }

      if inventory == nil && !isScanningSource {
        RoundedRectangle(cornerRadius: 8)
          .strokeBorder(
            isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
          )
          .frame(height: 52)
          .overlay {
            Label(
              "Drop a file or folder here, or use the buttons above.",
              systemImage: "doc.badge.plus"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
      }
    }
    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
      handleDroppedSource(providers)
    }
  }

  private func inventorySummaryCard(_ inventory: TorrentSourceInventory) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Image(systemName: inventory.isDirectory ? "folder.fill" : "doc.fill")
          .foregroundStyle(.secondary)
        Text(inventory.name)
          .font(.subheadline.weight(.medium))
          .lineLimit(1)
        Spacer()
        Text(Formatters.bytes(inventory.totalSize))
          .font(.subheadline.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      HStack(spacing: 12) {
        Text(L10n.format("%lld files", Int64(inventory.entries.count)))
          .font(.caption)
          .foregroundStyle(.secondary)

        if inventory.skippedItemCount > 0 {
          Text(
            L10n.format(
              "%lld hidden or symlink items skipped",
              Int64(inventory.skippedItemCount)
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        Spacer()

        if let resolvedPieceLength {
          Text(
            L10n.format(
              "%lld pieces (%@)",
              Int64(estimatedPieceCount),
              Formatters.compactBytes(Int64(resolvedPieceLength))
            )
          )
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        }
      }
    }
    .padding(10)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private var metadataSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Tracker & Metadata")
        .font(.headline)

      VStack(alignment: .leading, spacing: 4) {
        Text("Announce URL (Optional)")
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField("https://tracker.example.org/announce?passkey=...", text: $announceURLInput)
          .textFieldStyle(.roundedBorder)
          .disabled(isBusy)

        if let announceValidationError {
          Text(announceValidationError)
            .font(.caption)
            .foregroundStyle(.red)
        } else {
          Text("Passkeys are never saved to preferences and are redacted after creation.")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Piece Size")
            .font(.caption)
            .foregroundStyle(.secondary)
          Picker("Piece Size", selection: $pieceSizeOption) {
            ForEach(TorrentPieceSizeOption.allCases) { option in
              if option == .auto, let inventory {
                let rec = TorrentPieceSizeOption.recommendedPieceLength(
                  forTotalSize: inventory.totalSize
                )
                Text(L10n.format("Auto (%@)", Formatters.compactBytes(Int64(rec))))
                  .tag(option)
              } else {
                Text(option.displayLabel).tag(option)
              }
            }
          }
          .labelsHidden()
          .disabled(isBusy)
        }

        VStack(alignment: .leading, spacing: 4) {
          Text("Source Tag (info.source)")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField("Optional tracker tag", text: $sourceTagInput)
            .textFieldStyle(.roundedBorder)
            .disabled(isBusy)
        }
      }

      VStack(alignment: .leading, spacing: 4) {
        Text("Comment (Optional)")
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField("Optional comment", text: $commentInput)
          .textFieldStyle(.roundedBorder)
          .disabled(isBusy)
      }

      Toggle("Private torrent (private=1)", isOn: $isPrivate)
        .disabled(isBusy)

      if !isPrivate {
        Label(
          """
          Disabling private=1 allows DHT/PEX peer discovery. \
          Most private trackers reject non-private torrents.
          """,
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
      }
    }
  }

  private var seedingSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Toggle("Add to PurePT for immediate seeding after creation", isOn: $addToPurePTAfterCreation)
        .disabled(isBusy)

      if addToPurePTAfterCreation {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Target Server:")
              .font(.caption)
              .foregroundStyle(.secondary)
            Text(appState.selectedProfile.name)
              .font(.caption.weight(.medium))
            Spacer()
            if !appState.connectionState.isConnected {
              Text("Disconnected")
                .font(.caption)
                .foregroundStyle(.red)
            }
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Seeding Parent Directory")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField("/path/to/parent/directory", text: $seedingDirectory)
              .textFieldStyle(.roundedBorder)
              .disabled(isBusy)
            if seedingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              && !appState.selectedProfile.isLocal
            {
              Text("Enter the daemon-side parent directory path.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }

          Toggle("Add in paused state", isOn: $startSeedingPaused)
            .disabled(isBusy)

          if isBlockedByPTSafeMode {
            HStack(alignment: .top, spacing: 8) {
              Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.orange)
              VStack(alignment: .leading, spacing: 4) {
                Text("PT Safe Mode Guard Active")
                  .font(.caption.weight(.semibold))
                Text(
                  """
                  Unpaused seeding is blocked until DHT, PEX, and LPD are verified \
                  disabled on this daemon.
                  """
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                Button(
                  isEnforcingPTSafeMode
                    ? L10n.string("Enforcing PT Safe Mode...")
                    : L10n.string("Enforce PT Safe Mode Now")
                ) {
                  Task {
                    isEnforcingPTSafeMode = true
                    defer { isEnforcingPTSafeMode = false }
                    await appState.enforcePTSafeModeIfNeeded(announceIfChanged: true)
                  }
                }
                .controlSize(.small)
                .disabled(isEnforcingPTSafeMode || !appState.connectionState.isConnected)
              }
            }
            .padding(8)
            .background(Color.orange.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
          }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
      }
    }
  }

  private func hashingProgressCard(_ progress: TorrentCreationProgress) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      ProgressView(value: progress.fractionCompleted)
      HStack {
        Text(
          L10n.format(
            "Hashing piece %lld of %lld",
            Int64(progress.completedPieces),
            Int64(progress.totalPieces)
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        Spacer()
        Text(
          L10n.format(
            "%@ / %@",
            Formatters.bytes(progress.hashedBytes),
            Formatters.bytes(progress.totalBytes)
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
      }
    }
    .padding(10)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private func completionBanner(_ result: TorrentCreationResult) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("Torrent Created", systemImage: "checkmark.circle.fill")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.green)
        Spacer()
        if let savedTorrentURL {
          Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([savedTorrentURL])
          }
          .controlSize(.small)
        }
        Button("Copy Infohash") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(result.infoHash, forType: .string)
        }
        .controlSize(.small)
      }

      if let savedTorrentURL {
        Text(savedTorrentURL.lastPathComponent)
          .font(.caption.weight(.medium))
      }

      Text(L10n.format("Infohash: %@", result.infoHash))
        .font(.caption.monospaced())
        .textSelection(.enabled)

      if let redactedAnnounce = result.redactedAnnounceURL {
        Text(L10n.format("Announce: %@", redactedAnnounce))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if didAddForSeeding {
        Text("Added to PurePT for seeding.")
          .font(.caption)
          .foregroundStyle(.green)
      } else if let seedingErrorMessage {
        Text(seedingErrorMessage)
          .font(.caption)
          .foregroundStyle(.orange)
      }
    }
    .padding(10)
    .background(Color.green.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private func errorBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.octagon.fill")
        .foregroundStyle(.red)
      Text(message)
        .font(.caption)
        .foregroundStyle(.red)
        .textSelection(.enabled)
    }
    .padding(10)
    .background(Color.red.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private var footerButtons: some View {
    HStack {
      if isCreatingTorrent {
        Button("Cancel Hashing") {
          creationTask?.cancel()
        }
      }
      Spacer()
      Button("Close") {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)

      Button("Create .torrent...") {
        beginTorrentCreation()
      }
      .buttonStyle(.borderedProminent)
      .disabled(!canCreateTorrent)
    }
  }

  private func chooseSource(canChooseDirectories: Bool) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = !canChooseDirectories
    panel.canChooseDirectories = canChooseDirectories
    panel.allowsMultipleSelection = false
    panel.prompt = L10n.string("Select")
    if panel.runModal() == .OK, let url = panel.url {
      scanSourceURL(url)
    }
  }

  private func handleDroppedSource(_ providers: [NSItemProvider]) -> Bool {
    guard !isBusy, let provider = providers.first else { return false }
    guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
      return false
    }
    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
      let droppedURL: URL?
      if let data = item as? Data {
        droppedURL = URL(dataRepresentation: data, relativeTo: nil)
      } else if let url = item as? URL {
        droppedURL = url
      } else {
        droppedURL = nil
      }
      guard let droppedURL else { return }
      Task { @MainActor in
        scanSourceURL(droppedURL)
      }
    }
    return true
  }

  private func scanSourceURL(_ url: URL) {
    scanTask?.cancel()
    scanGeneration += 1
    let generation = scanGeneration
    selectedSourceURL = url
    inventory = nil
    completionResult = nil
    savedTorrentURL = nil
    seedingErrorMessage = nil
    didAddForSeeding = false
    errorMessage = nil
    isScanningSource = true

    let excludeHidden = excludeHiddenFiles
    scanTask = Task {
      do {
        let scanned = try await TorrentCreator.scanSource(
          at: url,
          excludeHiddenFiles: excludeHidden
        )
        guard !Task.isCancelled, generation == scanGeneration else { return }
        inventory = scanned
        seedingDirectory = CreateTorrentSheetPolicy.defaultSeedingDirectory(
          for: scanned.rootURL,
          profile: appState.selectedProfile,
          sessionDownloadDir: appState.sessionConfig?.downloadDir
        )
      } catch is CancellationError {
        // Ignore cancelled scan
      } catch {
        guard generation == scanGeneration else { return }
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        errorMessage = SensitiveTextRedactor.redactSensitiveText(detail)
      }
      if generation == scanGeneration {
        isScanningSource = false
      }
    }
  }

  private func beginTorrentCreation() {
    guard let inventory else { return }
    let rawAnnounce = announceURLInput
    let options = TorrentCreationOptions(
      inventory: inventory,
      announceURL: rawAnnounce,
      pieceSizeOption: pieceSizeOption,
      isPrivate: isPrivate,
      sourceTag: sourceTagInput,
      comment: commentInput,
      createdBy: "PurePT/\(appState.currentAppVersion)"
    )
    let shouldAddForSeeding = addToPurePTAfterCreation
    let autoSeedOrigin = CreateTorrentAutoSeedOrigin(
      profileID: appState.selectedProfileID,
      connectionEpoch: appState.connectionEpoch
    )
    let targetSeedingDir = seedingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
    let paused = startSeedingPaused

    let savePanel = NSSavePanel()
    savePanel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
    savePanel.nameFieldStringValue = "\(inventory.name).torrent"
    savePanel.prompt = L10n.string("Save")

    guard savePanel.runModal() == .OK, let destinationURL = savePanel.url else {
      return
    }

    errorMessage = nil
    completionResult = nil
    savedTorrentURL = nil
    seedingErrorMessage = nil
    didAddForSeeding = false
    isCreatingTorrent = true
    creationProgress = TorrentCreationProgress(
      completedPieces: 0,
      totalPieces: estimatedPieceCount,
      hashedBytes: 0,
      totalBytes: inventory.totalSize
    )

    creationTask = Task {
      do {
        let result = try await TorrentCreator.createTorrent(options: options) { progress in
          Task { @MainActor in
            creationProgress = progress
          }
        }
        try Task.checkCancellation()
        try await TorrentCreator.writeTorrentAsync(result, to: destinationURL)

        // Immediately redact raw passkey from UI state after save.
        announceURLInput = CreateTorrentSheetPolicy.redactedAnnounceAfterSave(rawAnnounce)
        savedTorrentURL = destinationURL
        completionResult = result

        if shouldAddForSeeding {
          let outcome = await CreateTorrentSheetPolicy.performAutoSeed(
            appState: appState,
            origin: autoSeedOrigin,
            metainfoBase64Provider: {
              await Task.detached(priority: .userInitiated) {
                result.metainfoBase64
              }.value
            },
            downloadDir: targetSeedingDir.isEmpty ? nil : targetSeedingDir,
            paused: paused
          )
          switch outcome {
          case .added:
            didAddForSeeding = true
          case .aborted(let message):
            seedingErrorMessage = message
          }
        }
      } catch is CancellationError {
        errorMessage = TorrentCreationError.cancelled.errorDescription
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        errorMessage = SensitiveTextRedactor.redactSensitiveText(detail)
      }
      isCreatingTorrent = false
      creationProgress = nil
    }
  }
}
