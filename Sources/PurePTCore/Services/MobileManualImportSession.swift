import Foundation
import Observation

private final class ManualImportTempFilesBox: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []

  func replace(with newURLs: [URL]) {
    let stale = lock.withLock { () -> [URL] in
      let old = urls.filter { !newURLs.contains($0) }
      urls = newURLs
      return old
    }
    MobileImportTempFileCleaner.removeTemporaryFiles(stale)
  }

  func cleanupAll() {
    let removed = lock.withLock { () -> [URL] in
      let snapshot = urls
      urls.removeAll()
      return snapshot
    }
    MobileImportTempFileCleaner.removeTemporaryFiles(removed)
  }

  deinit {
    cleanupAll()
  }
}

/// Reusable manual import session keeping the source, compatible file choices, and paused choice
/// across destination switches while owning any imported temporary files.
@MainActor
@Observable
public final class MobileManualImportSession {
  /// Currently selected target server.
  public private(set) var selectedServer: SavedServerState
  /// Active single-server coordinator bound to `selectedServer`.
  public private(set) var coordinator: MobileTorrentImportCoordinator
  /// Non-owning import input reused when switching destination servers.
  public private(set) var reusableInput: MobileImportInput?
  /// True after a submission reached a terminal outcome.
  public private(set) var hasCompletedSubmission = false
  /// Monotonic counter invalidating stale prepare and copy completions.
  public private(set) var prepareGeneration: UInt64 = 0
  /// Explicit start-immediately preference chosen by the user, if any.
  public private(set) var userStartImmediately: Bool?
  /// Unclamped file wanted and priority choices preserved across server switches.
  public private(set) var preferredFileSelection: MobileImportFileSelection?
  /// Editable remote destination text for the active server preview.
  public private(set) var destinationText: String = ""
  /// Editable comma-separated labels text for the active server preview.
  public private(set) var labelsText: String = ""
  /// Redacted placeholder when the active server destination contains a secret.
  public private(set) var maskedDestination: String?
  /// Redacted client-side validation or file-copy error message.
  public var localValidationError: String?
  /// True while copying a user-picked `.torrent` file into temporary storage.
  public private(set) var isCopyingFile = false
  /// True between starting a server switch re-prepare and entering the coordinator's task.
  public private(set) var isAwaitingPrepare = false

  /// True while a submission RPC is actively running.
  public var isSubmitting: Bool {
    if case .submitting = coordinator.state {
      return true
    }
    return false
  }

  /// True when the sheet has been dismissed and stale async work must be ignored.
  public private(set) var isDismissed = false

  private struct FileSelectionProjection {
    let coordinatorID: ObjectIdentifier
    var fileSelectionRevision: UInt64
    let submissionKey: String
    let supportedPriorityList: [TorrentFilePriority]
    let supportedPrioritySet: Set<TorrentFilePriority>
    var selection: MobileImportFileSelection
    var selectedFileCount: Int
    var selectedBytes: Int64
  }

  private let makeCoordinator: ((ServerProfile) -> MobileTorrentImportCoordinator)?
  private let livePresetsProvider: ((UUID) -> [String])?
  private let tempFilesBox = ManualImportTempFilesBox()
  private var activePrepareTask: Task<Void, Never>?
  private var activeCopyTask: Task<Void, Never>?
  private var fileSelectionProjection: FileSelectionProjection?

  /// Creates a manual import session bound to an initial server and optional coordinator factory.
  public init(
    initialServer: SavedServerState,
    coordinator: MobileTorrentImportCoordinator,
    makeCoordinator: ((ServerProfile) -> MobileTorrentImportCoordinator)? = nil,
    livePresetsProvider: ((UUID) -> [String])? = nil
  ) {
    self.selectedServer = initialServer
    self.coordinator = coordinator
    self.makeCoordinator = makeCoordinator
    self.livePresetsProvider = livePresetsProvider
  }

  /// Marks the owning sheet visible so newly picked inputs can proceed.
  public func markVisible() {
    isDismissed = false
  }

  /// Stores `input` as the reusable source and prepares it against the selected server.
  public func prepareInput(_ input: MobileImportInput) async {
    let (reusable, ownedTempURLs) = Self.detachOwnership(from: input)
    guard !isDismissed, !isSubmitting, !hasCompletedSubmission else {
      MobileImportTempFileCleaner.removeTemporaryFiles(ownedTempURLs)
      return
    }
    activeCopyTask?.cancel()
    activeCopyTask = nil
    isCopyingFile = false
    activePrepareTask?.cancel()
    activePrepareTask = nil
    coordinator.cancel()

    prepareGeneration &+= 1
    let currentGen = prepareGeneration
    tempFilesBox.replace(with: ownedTempURLs)
    reusableInput = reusable
    preferredFileSelection = nil
    fileSelectionProjection = nil
    userStartImmediately = nil
    clearServerSpecificFields()
    isAwaitingPrepare = true

    await prepareCurrentSource(generation: currentGen)
  }

  /// Copies a user-selected `.torrent` file into session-owned temporary storage and prepares it.
  @discardableResult
  public func importPickedFile(
    _ result: Result<[URL], Error>,
    copyFile: @escaping @Sendable (URL) throws -> URL = {
      try MobileImportTempFileCleaner.copyToTemporaryFile(from: $0)
    }
  ) -> Task<Void, Never>? {
    switch result {
    case .success(let urls):
      guard let url = urls.first, !isDismissed, !isAwaitingPrepare,
        case .idle = coordinator.state
      else {
        return nil
      }
      isCopyingFile = true
      localValidationError = nil
      activeCopyTask?.cancel()
      prepareGeneration &+= 1
      let copyGen = prepareGeneration
      let password = selectedServer.profile.password
      let task = Task {
        let copyResult: Result<URL, Error> = await withCheckedContinuation { continuation in
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              continuation.resume(returning: .success(try copyFile(url)))
            } catch {
              continuation.resume(returning: .failure(error))
            }
          }
        }
        switch copyResult {
        case .success(let tempURL):
          guard !Task.isCancelled, !self.isDismissed, copyGen == self.prepareGeneration else {
            if copyGen == self.prepareGeneration {
              self.isCopyingFile = false
              self.activeCopyTask = nil
            }
            MobileImportTempFileCleaner.removeTemporaryFiles([tempURL])
            return
          }
          self.isCopyingFile = false
          self.activeCopyTask = nil
          await self.prepareInput(.torrentFile(tempURL, cleanupTemporaryFile: true))
        case .failure(let error):
          guard !Task.isCancelled, !self.isDismissed, copyGen == self.prepareGeneration else {
            if copyGen == self.prepareGeneration {
              self.isCopyingFile = false
              self.activeCopyTask = nil
            }
            return
          }
          self.isCopyingFile = false
          self.activeCopyTask = nil
          self.localValidationError = SafetyRedactor.redactError(error, secrets: [password])
        }
      }
      activeCopyTask = task
      return task
    case .failure(let error):
      localValidationError = SafetyRedactor.redactError(
        error, secrets: [selectedServer.profile.password])
      return nil
    }
  }

  /// Switches to `nextServer` and re-prepares the reusable source when one is active.
  @discardableResult
  public func switchDestination(to nextServer: SavedServerState) -> Task<Void, Never>? {
    guard !isDismissed, !isSubmitting, !hasCompletedSubmission else { return nil }
    if case .completed = coordinator.state { return nil }
    guard nextServer.id != selectedServer.id, let makeCoordinator else { return nil }

    activeCopyTask?.cancel()
    activeCopyTask = nil
    isCopyingFile = false
    activePrepareTask?.cancel()
    activePrepareTask = nil
    coordinator.cancel()

    prepareGeneration &+= 1
    let currentGen = prepareGeneration
    selectedServer = nextServer
    coordinator = makeCoordinator(nextServer.profile)
    fileSelectionProjection = nil
    clearServerSpecificFields()

    guard reusableInput != nil else {
      isAwaitingPrepare = false
      return nil
    }

    isAwaitingPrepare = true
    let task = Task {
      await self.prepareCurrentSource(generation: currentGen)
    }
    activePrepareTask = task
    coordinator.trackTask(task)
    return task
  }

  /// Reconciles live directory presets on the active coordinator preview.
  public func refreshDirectoryPresets(_ presets: [String]) {
    coordinator.refreshDirectoryPresets(presets)
    if case .preview(let preview) = coordinator.state, !preview.isDestinationOverridden {
      showDestination(preview.destinationDir)
    }
  }

  /// Updates the editable destination directory text and coordinator preview.
  public func updateDestinationText(_ newValue: String) {
    maskedDestination = nil
    destinationText = newValue
    coordinator.updateDestinationDir(newValue)
  }

  /// Selects a concrete remote path while redacting secrets for display only.
  public func selectDestinationPath(_ path: String) {
    showDestination(path)
    coordinator.updateDestinationDir(path)
  }

  /// Clears any manual destination override back to the daemon default.
  public func resetDestinationToDefault() {
    showDestination(nil)
    coordinator.updateDestinationDir(nil)
  }

  /// Overrides the category selection on the active server preview.
  public func updateCategory(_ rawCategory: String?) {
    coordinator.updateCategory(rawCategory)
    if case .preview(let updated) = coordinator.state, !updated.isDestinationOverridden {
      showDestination(updated.destinationDir)
    }
  }

  /// Parses comma-separated labels and updates the active server preview.
  public func updateLabelsFromText(_ newValue: String) {
    labelsText = newValue
    let parsed =
      newValue
      .split(separator: ",")
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    coordinator.updateLabels(parsed)
  }

  /// Records the user's explicit start-state choice and applies it to the active preview.
  public func updateStartImmediately(_ start: Bool) {
    userStartImmediately = start
    coordinator.updateStartImmediately(start)
  }

  /// Toggles whether the file at `index` is wanted while preserving other preferred priorities.
  public func setFileWanted(_ wanted: Bool, for index: Int) {
    guard case .preview(let preview) = coordinator.state,
      let payloadIndex = preview.prepared.payloadIndex
    else {
      return
    }
    var projection = resolveFileSelectionProjection(for: preview, payloadIndex: payloadIndex)
    var nextPreferred = preferredFileSelection ?? projection.selection
    preferredFileSelection = nil
    nextPreferred.setWanted(wanted, for: index)
    preferredFileSelection = nextPreferred

    guard payloadIndex.payloadIndices.contains(index) else {
      fileSelectionProjection = projection
      return
    }
    let wasWanted = projection.selection.isWanted(index)
    guard wasWanted != wanted else {
      fileSelectionProjection = projection
      return
    }
    projection.selection.setWanted(wanted, for: index)
    projection.selectedFileCount += wanted ? 1 : -1
    if payloadIndex.totalBytes == Int64.max {
      let totals = payloadIndex.totals(for: projection.selection)
      projection.selectedFileCount = totals.count
      projection.selectedBytes = totals.bytes
    } else {
      let fileLength = payloadIndex.fileLengthsByIndex[index] ?? 0
      projection.selectedBytes =
        wanted
        ? projection.selectedBytes + fileLength
        : max(0, projection.selectedBytes - fileLength)
    }
    let updatedSelection = projection.selection
    let updatedCount = projection.selectedFileCount
    let updatedBytes = projection.selectedBytes
    coordinator.updateFileSelection(
      updatedSelection,
      selectedFileCount: updatedCount,
      selectedBytes: updatedBytes
    )
    projection.fileSelectionRevision = coordinator.fileSelectionRevision
    fileSelectionProjection = projection
  }

  /// Sets the preferred priority for `index` and applies the backend-compatible projection.
  public func setFilePriority(_ priority: TorrentFilePriority, for index: Int) {
    guard case .preview(let preview) = coordinator.state,
      let payloadIndex = preview.prepared.payloadIndex
    else {
      return
    }
    var projection = resolveFileSelectionProjection(for: preview, payloadIndex: payloadIndex)
    var nextPreferred = preferredFileSelection ?? projection.selection
    preferredFileSelection = nil
    nextPreferred.setPriority(priority, for: index)
    preferredFileSelection = nextPreferred

    guard payloadIndex.payloadIndices.contains(index) else {
      fileSelectionProjection = projection
      return
    }
    let projectedPriority =
      projection.supportedPrioritySet.contains(priority) ? priority : .normal
    guard projection.selection.priority(for: index) != projectedPriority else {
      fileSelectionProjection = projection
      return
    }
    projection.selection.setPriority(projectedPriority, for: index)
    let updatedSelection = projection.selection
    let updatedCount = projection.selectedFileCount
    let updatedBytes = projection.selectedBytes
    coordinator.updateFileSelection(
      updatedSelection,
      selectedFileCount: updatedCount,
      selectedBytes: updatedBytes
    )
    projection.fileSelectionRevision = coordinator.fileSelectionRevision
    fileSelectionProjection = projection
  }

  /// Selects all non-padding files while keeping preserved priorities intact.
  public func selectAllFiles() {
    guard case .preview(let preview) = coordinator.state,
      let payloadIndex = preview.prepared.payloadIndex
    else {
      return
    }
    var projection = resolveFileSelectionProjection(for: preview, payloadIndex: payloadIndex)
    var nextPreferred = preferredFileSelection ?? projection.selection
    preferredFileSelection = nil
    nextPreferred.selectAll(payloadIndices: payloadIndex.payloadIndices)
    preferredFileSelection = nextPreferred

    projection.selection.selectAll(payloadIndices: payloadIndex.payloadIndices)
    projection.selectedFileCount = payloadIndex.payloadFiles.count
    projection.selectedBytes = payloadIndex.totalBytes
    let updatedSelection = projection.selection
    let updatedCount = projection.selectedFileCount
    let updatedBytes = projection.selectedBytes
    coordinator.updateFileSelection(
      updatedSelection,
      selectedFileCount: updatedCount,
      selectedBytes: updatedBytes
    )
    projection.fileSelectionRevision = coordinator.fileSelectionRevision
    fileSelectionProjection = projection
  }

  /// Deselects every file in the active torrent.
  public func deselectAllFiles() {
    guard case .preview(let preview) = coordinator.state,
      let payloadIndex = preview.prepared.payloadIndex
    else {
      return
    }
    var projection = resolveFileSelectionProjection(for: preview, payloadIndex: payloadIndex)
    var nextPreferred = preferredFileSelection ?? projection.selection
    preferredFileSelection = nil
    nextPreferred.deselectAll()
    preferredFileSelection = nextPreferred

    projection.selection.deselectAll()
    projection.selectedFileCount = 0
    projection.selectedBytes = 0
    let updatedSelection = projection.selection
    coordinator.updateFileSelection(
      updatedSelection,
      selectedFileCount: 0,
      selectedBytes: 0
    )
    projection.fileSelectionRevision = coordinator.fileSelectionRevision
    fileSelectionProjection = projection
  }

  /// Submits the active preview and removes owned temporary files upon terminal completion.
  @discardableResult
  public func submit() async -> (ServerProfile, MobileImportSubmissionOutcome)? {
    guard !isDismissed, !hasCompletedSubmission else { return nil }
    let targetProfile = selectedServer.profile
    let activeCoordinator = coordinator
    guard let outcome = await activeCoordinator.submit(profile: targetProfile) else {
      return nil
    }
    guard activeCoordinator === coordinator else { return nil }
    hasCompletedSubmission = true
    reusableInput = nil
    preferredFileSelection = nil
    fileSelectionProjection = nil
    userStartImmediately = nil
    tempFilesBox.cleanupAll()
    return (targetProfile, outcome)
  }

  /// Resets the session back to idle and deletes all owned temporary files.
  public func reset() {
    prepareGeneration &+= 1
    isCopyingFile = false
    isAwaitingPrepare = false
    hasCompletedSubmission = false
    activeCopyTask?.cancel()
    activeCopyTask = nil
    activePrepareTask?.cancel()
    activePrepareTask = nil
    coordinator.reset()
    reusableInput = nil
    preferredFileSelection = nil
    fileSelectionProjection = nil
    userStartImmediately = nil
    clearServerSpecificFields()
    tempFilesBox.cleanupAll()
  }

  /// Cancels any active operation and deletes all owned temporary files.
  public func cancel() {
    prepareGeneration &+= 1
    isCopyingFile = false
    isAwaitingPrepare = false
    activeCopyTask?.cancel()
    activeCopyTask = nil
    activePrepareTask?.cancel()
    activePrepareTask = nil
    coordinator.cancel()
    reusableInput = nil
    preferredFileSelection = nil
    fileSelectionProjection = nil
    userStartImmediately = nil
    clearServerSpecificFields()
    tempFilesBox.cleanupAll()
  }

  /// Marks the sheet dismissed, cancels pending work, and cleans up owned temporary files.
  public func dismiss() {
    isDismissed = true
    prepareGeneration &+= 1
    isCopyingFile = false
    isAwaitingPrepare = false
    activeCopyTask?.cancel()
    activeCopyTask = nil
    activePrepareTask?.cancel()
    activePrepareTask = nil
    reusableInput = nil
    preferredFileSelection = nil
    fileSelectionProjection = nil
    userStartImmediately = nil
    if !hasCompletedSubmission {
      coordinator.cancel()
    } else {
      coordinator.cleanupTrackedFiles()
    }
    tempFilesBox.cleanupAll()
  }

  /// Deletes all owned temporary files idempotently.
  public func cleanupTrackedFiles() {
    tempFilesBox.cleanupAll()
  }

  /// Removes temporary files owned by an input that was never passed to `prepareInput`.
  public static func discardUnpreparedInput(_ input: MobileImportInput) {
    let (_, ownedTempURLs) = detachOwnership(from: input)
    MobileImportTempFileCleaner.removeTemporaryFiles(ownedTempURLs)
  }

  /// Displays a redacted version of `raw` without putting redaction placeholders into edits.
  public func showDestination(_ raw: String?) {
    let path = raw ?? ""
    let safe = MobileTorrentImporter.displayText(
      path,
      secrets: [selectedServer.profile.password]
    )
    maskedDestination = safe == path ? nil : safe
    destinationText = safe == path ? path : ""
  }

  private func prepareCurrentSource(generation currentGen: UInt64) async {
    let activeCoordinator = coordinator
    defer {
      if currentGen == prepareGeneration {
        isAwaitingPrepare = false
        if activeCoordinator === coordinator {
          activePrepareTask = nil
        }
      }
    }
    guard let input = reusableInput,
      !isDismissed,
      !Task.isCancelled,
      currentGen == prepareGeneration,
      activeCoordinator === coordinator
    else {
      return
    }
    let targetProfile = selectedServer.profile
    let startChoice = userStartImmediately ?? true
    let savedSelection = preferredFileSelection
    await activeCoordinator.prepare(
      input: input,
      profile: targetProfile,
      startImmediately: startChoice,
      fileSelection: savedSelection
    )
    guard !isDismissed,
      !Task.isCancelled,
      currentGen == prepareGeneration,
      activeCoordinator === coordinator
    else {
      return
    }
    if let livePresets = livePresetsProvider?(selectedServer.id) {
      activeCoordinator.refreshDirectoryPresets(livePresets)
    }
    if case .preview(let preview) = activeCoordinator.state {
      if preview.prepared.payloadIndex != nil {
        seedFileSelectionProjection(for: preview)
      } else {
        fileSelectionProjection = nil
      }
      showDestination(preview.destinationDir)
      labelsText = preview.selectedLabels.joined(separator: ", ")
    } else {
      fileSelectionProjection = nil
    }
  }

  private func seedFileSelectionProjection(for preview: MobileImportPreview) {
    fileSelectionProjection = FileSelectionProjection(
      coordinatorID: ObjectIdentifier(coordinator),
      fileSelectionRevision: coordinator.fileSelectionRevision,
      submissionKey: preview.prepared.submissionKey,
      supportedPriorityList: preview.supportedFilePriorities,
      supportedPrioritySet: Set(preview.supportedFilePriorities),
      selection: preview.fileSelection,
      selectedFileCount: preview.selectedFileCount,
      selectedBytes: preview.selectedBytes
    )
  }

  private func resolveFileSelectionProjection(
    for preview: MobileImportPreview,
    payloadIndex: MobileImportPayloadIndex
  ) -> FileSelectionProjection {
    let coordinatorID = ObjectIdentifier(coordinator)
    let revision = coordinator.fileSelectionRevision
    let submissionKey = preview.prepared.submissionKey
    if let existing = fileSelectionProjection,
      existing.coordinatorID == coordinatorID,
      existing.fileSelectionRevision == revision,
      existing.submissionKey == submissionKey,
      existing.supportedPriorityList == preview.supportedFilePriorities
    {
      fileSelectionProjection = nil
      return existing
    }
    let isExternalUpdate =
      fileSelectionProjection.map {
        $0.coordinatorID == coordinatorID && $0.fileSelectionRevision != revision
      } ?? false
    let sourceSelection =
      isExternalUpdate ? preview.fileSelection : (preferredFileSelection ?? preview.fileSelection)
    let supportedSet = Set(preview.supportedFilePriorities)
    let compatible = sourceSelection.compatible(
      with: payloadIndex.payloadIndices,
      supportedPriorities: supportedSet
    )
    if isExternalUpdate {
      preferredFileSelection = compatible
    }
    let totals = payloadIndex.totals(for: compatible)
    fileSelectionProjection = nil
    return FileSelectionProjection(
      coordinatorID: coordinatorID,
      fileSelectionRevision: revision,
      submissionKey: submissionKey,
      supportedPriorityList: preview.supportedFilePriorities,
      supportedPrioritySet: supportedSet,
      selection: compatible,
      selectedFileCount: totals.count,
      selectedBytes: totals.bytes
    )
  }

  private func clearServerSpecificFields() {
    destinationText = ""
    labelsText = ""
    maskedDestination = nil
    localValidationError = nil
  }

  private static func detachOwnership(
    from input: MobileImportInput
  ) -> (reusable: MobileImportInput, ownedTempFiles: [URL]) {
    switch input {
    case .torrentFile(let url, let cleanupTemporaryFile):
      return (
        .torrentFile(url, cleanupTemporaryFile: false),
        cleanupTemporaryFile ? [url] : []
      )
    case .torrentData(let data, let sourceName, let temporaryFileURL):
      return (
        .torrentData(data, sourceName: sourceName, temporaryFileURL: nil),
        temporaryFileURL.map { [$0] } ?? []
      )
    case .magnetURI(let uri):
      return (.magnetURI(uri), [])
    }
  }
}
