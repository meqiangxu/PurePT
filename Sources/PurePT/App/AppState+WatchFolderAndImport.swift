import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - Drag & Drop / External Open / Watch Folder

  func openAddTorrentSheet(
    fileURL: URL? = nil,
    magnetURL: String? = nil,
    urlPrefill: AddTorrentURLPrefill? = nil,
    fromWatchFolder: Bool = false
  ) {
    if !isMainWindowOpen {
      if let fileURL {
        enqueueUniqueAddTorrentRequest(
          .torrentFile(url: fileURL.standardizedFileURL, fromWatchFolder: fromWatchFolder)
        )
      } else if let urlPrefill {
        enqueueUniqueAddTorrentRequest(.urlPrefill(urlPrefill))
      } else if let magnetURL, !magnetURL.isEmpty {
        enqueueUniqueAddTorrentRequest(.magnet(magnetURL))
      } else {
        pendingMainWindowSheet = .addTorrent
      }
      requestMainWindowFocus()
      return
    }

    if isAnyModalSheetPresented && !isAddTorrentSheetPresented {
      if let fileURL {
        enqueueUniqueAddTorrentRequest(
          .torrentFile(url: fileURL.standardizedFileURL, fromWatchFolder: fromWatchFolder)
        )
      } else if let urlPrefill {
        enqueueUniqueAddTorrentRequest(.urlPrefill(urlPrefill))
      } else if let magnetURL, !magnetURL.isEmpty {
        enqueueUniqueAddTorrentRequest(.magnet(magnetURL))
      }
      return
    }

    pendingTorrentFromWatchFolder = fromWatchFolder
    pendingTorrentFileURL = fileURL
    pendingAddTorrentPrefill = urlPrefill
    pendingMagnetURL = urlPrefill?.sourceURL ?? magnetURL
    isAddTorrentSheetPresented = true
    requestMainWindowFocus()
  }

  @discardableResult
  func finishWatchFolderSheetAdd(
    for sourceURL: URL?,
    fromWatchFolder: Bool,
    expectedSignature: WatchFolderMonitor.FileSignature? = nil
  ) -> Task<Void, Never>? {
    guard fromWatchFolder,
      watchFolderSettings.moveToTrashAfterImport,
      let sourceURL,
      let expectedSignature
    else {
      return nil
    }
    return Task { @MainActor [weak self] in
      await self?.moveWatchedTorrentToTrashOffMainActor(sourceURL, expected: expectedSignature)
    }
  }

  func handleAddTorrentSheetDismissed() {
    guard !isAddTorrentSheetPresented else { return }
    pendingTorrentFileURL = nil
    pendingMagnetURL = nil
    pendingAddTorrentPrefill = nil
    pendingTorrentFromWatchFolder = false
    flushPendingMainWindowSheetIfNeeded()
  }

  func reconcileWatchFolderMonitor(forceRestart: Bool = false) {
    guard isInteractiveSessionActive else { return }
    if restoreSafetyHold.holdWatchFolder {
      watchFolderGeneration += 1
      watchFolderMonitor.stop()
      lastConfiguredWatchFolderPath = nil
      watchFolderStatus = .inactive
      queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
      pendingWatchImports.removeAll()
      heldWatchImports.removeAll()
      return
    }
    guard watchFolderSettings.isEnabled else {
      watchFolderGeneration += 1
      watchFolderMonitor.stop()
      lastConfiguredWatchFolderPath = nil
      watchFolderStatus = .inactive
      queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
      pendingWatchImports.removeAll()
      heldWatchImports.removeAll()
      return
    }

    guard let folderURL = watchFolderSettings.resolvedFolderURL else {
      watchFolderGeneration += 1
      watchFolderMonitor.stop()
      lastConfiguredWatchFolderPath = nil
      watchFolderStatus = .unavailable(
        L10n.string("Choose a folder to watch for .torrent files.")
      )
      pendingWatchImports.removeAll()
      heldWatchImports.removeAll()
      return
    }

    if !forceRestart,
      lastConfiguredWatchFolderPath == folderURL.path,
      watchFolderStatus.isWatching
    {
      if watchFolderSettings.importMode == .autoAdd {
        queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
      } else {
        pendingWatchImports.removeAll()
        heldWatchImports.removeAll()
      }
      return
    }

    let isSameAutoAddFolder =
      lastConfiguredWatchFolderPath == folderURL.path
      && watchFolderSettings.importMode == .autoAdd
    watchFolderGeneration += 1
    let generation = watchFolderGeneration
    lastConfiguredWatchFolderPath = folderURL.path
    queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
    pendingWatchImports.removeAll()
    if !isSameAutoAddFolder {
      heldWatchImports.removeAll()
    }

    watchFolderMonitor.startAsync(
      directoryURL: folderURL,
      onDiscovered: { [weak self] files in
        Task { @MainActor [weak self] in
          guard let self, self.watchFolderGeneration == generation else { return }
          await self.handleWatchFolderDiscovered(files: files)
        }
      },
      onStatusChange: { [weak self] newStatus in
        Task { @MainActor [weak self] in
          guard let self, self.watchFolderGeneration == generation else { return }
          self.watchFolderStatus = newStatus
        }
      }
    )
  }

  func stopWatchFolderMonitor() {
    watchFolderGeneration += 1
    watchFolderMonitor.stop()
    lastConfiguredWatchFolderPath = nil
    watchFolderStatus = .inactive
    queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
    pendingWatchImports.removeAll()
    heldWatchImports.removeAll()
  }

  func handleWatchFolderDiscovered(files: [WatchFolderMonitor.ScannedTorrentFile]) async {
    guard !restoreSafetyHold.holdWatchFolder else { return }
    guard watchFolderSettings.isEnabled, !files.isEmpty else { return }

    switch watchFolderSettings.importMode {
    case .openAddSheet:
      enqueueTorrentFileURLs(files.map(\.url), fromWatchFolder: true)

    case .autoAdd:
      // Bind the entire discovery batch before the first suspension. A repeat event
      // for a pending or held file must never transfer ownership or spam notices.
      let profile = selectedProfile
      for file in files {
        if let heldIndex = heldWatchImports.firstIndex(where: { $0.url.path == file.path }) {
          guard heldWatchImports[heldIndex].signature != file.signature else { continue }
          heldWatchImports.remove(at: heldIndex)
        }
        if let index = pendingWatchImports.firstIndex(where: { $0.url.path == file.path }) {
          guard pendingWatchImports[index].signature != file.signature else { continue }
          pendingWatchImports.remove(at: index)
        }
        pendingWatchImports.append(PendingWatchImport(file: file, profile: profile))
      }
      guard !Task.isCancelled else { return }
      guard connectionState.isConnected else {
        guard let pending = pendingWatchImports.last(where: { $0.matches(profile) }) else { return }
        showNotice(
          L10n.format(
            "Watch folder queued %@ until daemon connects",
            pending.url.lastPathComponent
          ),
          style: .warning
        )
        return
      }
      await flushPendingAutoAddTorrentsIfNeeded()
    }
  }

  func presentNextQueuedWatchFolderTorrentIfNeeded() {
    presentNextQueuedAddTorrentIfNeeded()
  }

  func presentNextQueuedAddTorrentIfNeeded() {
    guard !isAnyModalSheetPresented else { return }
    guard !queuedAddTorrentRequests.isEmpty else { return }
    guard isMainWindowOpen else {
      requestMainWindowFocus()
      return
    }

    while !queuedAddTorrentRequests.isEmpty {
      let nextRequest = queuedAddTorrentRequests.removeFirst()
      switch nextRequest {
      case .torrentFile(let nextURL, let fromWatchFolder):
        guard FileManager.default.fileExists(atPath: nextURL.path) else { continue }
        openAddTorrentSheet(fileURL: nextURL, fromWatchFolder: fromWatchFolder)
        return
      case .magnet(let magnetURL):
        openAddTorrentSheet(magnetURL: magnetURL)
        return
      case .urlPrefill(let prefill):
        openAddTorrentSheet(urlPrefill: prefill)
        return
      }
    }
  }

  func isDuplicateQueuedRequest(_ request: QueuedAddTorrentSource) -> Bool {
    switch request {
    case .torrentFile(let url, _):
      let path = url.standardizedFileURL.path
      if isAddTorrentSheetPresented, pendingTorrentFileURL?.standardizedFileURL.path == path {
        return true
      }
      return queuedAddTorrentRequests.contains { entry in
        if case .torrentFile(let existingURL, _) = entry {
          return existingURL.standardizedFileURL.path == path
        }
        return false
      }
    case .magnet(let magnetURL):
      if isAddTorrentSheetPresented, pendingMagnetURL == magnetURL {
        return true
      }
      return queuedAddTorrentRequests.contains { entry in
        if case .magnet(let existingMagnet) = entry {
          return existingMagnet == magnetURL
        }
        return false
      }
    case .urlPrefill(let prefill):
      if isAddTorrentSheetPresented, pendingAddTorrentPrefill == prefill {
        return true
      }
      return queuedAddTorrentRequests.contains { entry in
        if case .urlPrefill(let existingPrefill) = entry {
          return existingPrefill == prefill
        }
        return false
      }
    }
  }

  private func enqueueUniqueAddTorrentRequest(_ request: QueuedAddTorrentSource) {
    guard !isDuplicateQueuedRequest(request) else { return }
    queuedAddTorrentRequests.append(request)
  }

  func enqueueTorrentFileURLs(_ urls: [URL], fromWatchFolder: Bool) {
    var added: [URL] = []
    for url in urls {
      let standardized = url.standardizedFileURL
      let candidate = QueuedAddTorrentSource.torrentFile(
        url: standardized,
        fromWatchFolder: fromWatchFolder
      )
      guard !isDuplicateQueuedRequest(candidate) else { continue }
      queuedAddTorrentRequests.append(candidate)
      added.append(standardized)
    }
    guard !added.isEmpty else { return }

    if isMainWindowOpen,
      isAddTorrentSheetPresented,
      pendingTorrentFileURL == nil,
      pendingMagnetURL == nil,
      pendingAddTorrentPrefill == nil,
      queuedAddTorrentRequests.count == added.count,
      case .torrentFile(let firstURL, let firstFromWatchFolder) = queuedAddTorrentRequests.first
    {
      queuedAddTorrentRequests.removeFirst()
      openAddTorrentSheet(fileURL: firstURL, fromWatchFolder: firstFromWatchFolder)
      return
    }

    presentNextQueuedAddTorrentIfNeeded()
  }

  var isDaemonVerifiedPTSafeForAutoAdd: Bool {
    !ptSafeModeEnabled || (sessionConfig?.isPTSafe == true)
  }

  func discardInvalidWatchImports() {
    let pendingCount = pendingWatchImports.count
    pendingWatchImports.removeAll { pending in
      guard let profile = profilesByID[pending.profileID] else { return true }
      return !pending.matches(profile)
    }
    let heldCount = heldWatchImports.count
    heldWatchImports.removeAll { held in
      guard let profile = profilesByID[held.profileID] else { return true }
      return !held.matches(profile)
    }
    if pendingWatchImports.count < pendingCount || heldWatchImports.count < heldCount {
      showNotice(
        L10n.string("Watch folder imports canceled after a server change. Files kept in place."),
        style: .warning
      )
    }
  }

  func dismissHeldWatchImport(id: UUID) {
    heldWatchImports.removeAll { $0.id == id }
  }

  func retryAllHeldWatchImports() async {
    guard connectionState.isConnected,
      watchFolderSettings.isEnabled,
      watchFolderSettings.importMode == .autoAdd,
      !restoreSafetyHold.holdWatchFolder
    else { return }
    let epoch = connectionEpoch
    let profile = selectedProfile
    let ids = heldWatchImports.filter { $0.matches(profile) }.map(\.id)
    var canEnforceFallbackSafety = true
    for id in ids {
      guard !Task.isCancelled,
        epoch == connectionEpoch,
        profile.id == selectedProfileID,
        profile.matchesEndpoint(of: selectedProfile),
        connectionState.isConnected,
        watchFolderSettings.isEnabled,
        watchFolderSettings.importMode == .autoAdd,
        !restoreSafetyHold.holdWatchFolder
      else { break }
      let didFailFallbackSafety = await retryHeldWatchImport(
        id: id,
        allowFallbackEnforcement: canEnforceFallbackSafety
      )
      if didFailFallbackSafety {
        canEnforceFallbackSafety = false
      }
    }
  }

  /// Explicitly rechecks a held watch-folder torrent file and its routing plan.
  ///
  /// Returns `true` if fallback-server PT safety verification failed so batch retries avoid
  /// repeatedly enforcing the same unsafe daemon.
  @discardableResult
  func retryHeldWatchImport(id: UUID, allowFallbackEnforcement: Bool = true) async -> Bool {
    guard let held = heldWatchImports.first(where: { $0.id == id }) else { return false }
    guard !activeHeldWatchImportIDs.contains(id) else { return false }
    guard !restoreSafetyHold.holdWatchFolder,
      watchFolderSettings.isEnabled,
      watchFolderSettings.importMode == .autoAdd
    else { return false }
    guard connectionState.isConnected else {
      showNotice(
        L10n.format(
          "Watch folder queued %@ until daemon connects",
          held.url.lastPathComponent
        ),
        style: .warning
      )
      return false
    }
    guard held.matches(selectedProfile) else {
      showNotice(
        L10n.string(
          "Switch back to the originating server to retry this held watch folder import."),
        style: .warning
      )
      return false
    }

    activeHeldWatchImportIDs.insert(id)
    defer { activeHeldWatchImportIDs.remove(id) }

    let epoch = connectionEpoch
    let isCurrent = makeCurrentCheck(for: epoch) { [weak self] in
      guard let self else { return false }
      return held.matches(self.selectedProfile)
        && self.watchFolderSettings.isEnabled
        && self.watchFolderSettings.importMode == .autoAdd
        && !self.restoreSafetyHold.holdWatchFolder
        && self.heldWatchImports.contains {
          $0.id == held.id && $0.signature == held.signature
        }
    }

    let standardized = held.url
    let metadata: TorrentFileMetadata
    do {
      switch try await Self.parseWatchedTorrent(at: standardized, expectedSignature: held.signature)
      {
      case .parsed(let parsed):
        metadata = parsed
      case .missing:
        guard isCurrent() else { return false }
        heldWatchImports.removeAll { $0.id == held.id }
        showNotice(
          L10n.format(
            "Watch folder file is no longer available: %@",
            standardized.lastPathComponent
          ),
          style: .warning
        )
        return false
      case .modified:
        guard isCurrent() else { return false }
        heldWatchImports.removeAll { $0.id == held.id }
        showNotice(
          L10n.format(
            "Watch folder file changed since it was held: %@",
            standardized.lastPathComponent
          ),
          style: .warning
        )
        return false
      }
    } catch {
      guard isCurrent() else { return false }
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      let changed = updateHeldWatchImport(
        id: held.id,
        expectedSignature: held.signature,
        failureMessage: detail
      )
      if changed {
        showNotice(
          L10n.format(
            "Watch folder failed to import %@: %@",
            standardized.lastPathComponent,
            detail
          ),
          style: .error
        )
      }
      return false
    }
    guard isCurrent(), connectionState.isConnected else { return false }

    let routingDecision = resolveImportRouting(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
      defaultPaused: watchFolderSettings.autoAddPaused,
      watchFolderDefaultDir: watchFolderSettings.trimmedAutoAddDownloadDir(for: selectedProfile)
    )
    let routingPlan: ImportRoutingPlan
    switch routingDecision {
    case .held(let newHold):
      let changed = updateHeldWatchImport(
        id: held.id,
        expectedSignature: held.signature,
        hold: newHold,
        failureMessage: nil
      )
      if changed {
        showNotice(
          L10n.format(
            "Watch folder held %@: %@",
            standardized.lastPathComponent,
            newHold.reason.localizedDescription
          ),
          style: .warning
        )
      }
      return false
    case .ready(let plan):
      routingPlan = plan
    }

    let outcome = await submitWatchedTorrent(
      routingPlan: routingPlan,
      metadata: metadata,
      isCurrent: isCurrent,
      allowFallbackEnforcement: allowFallbackEnforcement
    )
    switch outcome {
    case .succeeded:
      guard isCurrent() else { return false }
      heldWatchImports.removeAll { $0.id == held.id }
      if watchFolderSettings.moveToTrashAfterImport {
        await moveWatchedTorrentToTrashOffMainActor(standardized, expected: held.signature)
      }
      return false
    case .routingHeld(let hold):
      guard isCurrent() else { return false }
      let changed = updateHeldWatchImport(
        id: held.id,
        expectedSignature: held.signature,
        hold: hold,
        failureMessage: nil
      )
      if changed {
        showNotice(
          L10n.format(
            "Watch folder held %@: %@",
            standardized.lastPathComponent,
            hold.reason.localizedDescription
          ),
          style: .warning
        )
      }
      return false
    case .stale:
      return false
    case .blockedByPTSafeMode(let routesAwayFromFallback, let isConnected):
      let message =
        isConnected
        ? L10n.string("PT Safe Mode must be verified before retrying.")
        : L10n.format(
          "Watch folder queued %@ until daemon connects",
          standardized.lastPathComponent
        )
      let changed = updateHeldWatchImport(
        id: held.id,
        expectedSignature: held.signature,
        failureMessage: message
      )
      if changed {
        showNotice(
          isConnected
            ? L10n.format(
              "Watch folder held %@ until PT Safe Mode is verified",
              standardized.lastPathComponent
            )
            : message,
          style: .warning
        )
      }
      return isConnected && !routesAwayFromFallback
    case .failed(let error):
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      let changed = updateHeldWatchImport(
        id: held.id,
        expectedSignature: held.signature,
        failureMessage: detail
      )
      if changed {
        showNotice(
          L10n.format(
            "Watch folder failed to import %@: %@",
            standardized.lastPathComponent,
            detail
          ),
          style: .error
        )
      }
      return false
    }
  }

  private enum WatchedTorrentParseResult: Sendable {
    case parsed(TorrentFileMetadata)
    case missing
    case modified
  }

  private enum WatchedTorrentSubmissionOutcome {
    case succeeded
    case routingHeld(ImportRoutingHold)
    case stale
    case blockedByPTSafeMode(routesAwayFromFallback: Bool, isConnected: Bool)
    case failed(Error)
  }

  private static func parseWatchedTorrent(
    at url: URL,
    expectedSignature: WatchFolderMonitor.FileSignature
  ) async throws -> WatchedTorrentParseResult {
    try await Task.detached(priority: .utility) { () -> WatchedTorrentParseResult in
      guard let before = WatchFolderMonitor.statRegularFileSignature(at: url) else {
        return FileManager.default.fileExists(atPath: url.path) ? .modified : .missing
      }
      guard before == expectedSignature else { return .modified }
      let result = try TorrentFileParser.parse(url: url)
      guard let after = WatchFolderMonitor.statRegularFileSignature(at: url) else {
        return FileManager.default.fileExists(atPath: url.path) ? .modified : .missing
      }
      guard after == expectedSignature else { return .modified }
      return .parsed(result)
    }.value
  }

  private func recordHeldWatchImport(for pending: PendingWatchImport, hold: ImportRoutingHold) {
    pendingWatchImports.removeAll { $0.id == pending.id }
    if let existingIndex = heldWatchImports.firstIndex(where: { $0.url.path == pending.url.path }) {
      let existing = heldWatchImports[existingIndex]
      let isUnchanged =
        existing.signature == pending.signature
        && existing.profileID == pending.profileID
        && existing.engine == pending.engine
        && existing.endpoint == pending.endpoint
        && existing.hold == hold
        && existing.failureMessage == nil
      let preservedID = existing.signature == pending.signature ? existing.id : pending.id
      heldWatchImports[existingIndex] = HeldWatchImport(
        id: preservedID,
        pending: pending,
        hold: hold
      )
      if isUnchanged { return }
    } else {
      heldWatchImports.append(HeldWatchImport(pending: pending, hold: hold))
    }
    showNotice(
      L10n.format(
        "Watch folder held %@: %@",
        pending.url.lastPathComponent,
        hold.reason.localizedDescription
      ),
      style: .warning
    )
  }

  @discardableResult
  private func updateHeldWatchImport(
    id: UUID,
    expectedSignature: WatchFolderMonitor.FileSignature,
    hold: ImportRoutingHold? = nil,
    failureMessage: String?
  ) -> Bool {
    guard
      let index = heldWatchImports.firstIndex(where: {
        $0.id == id && $0.signature == expectedSignature
      })
    else { return false }
    let nextHold = hold ?? heldWatchImports[index].hold
    let changed =
      heldWatchImports[index].hold != nextHold
      || heldWatchImports[index].failureMessage != failureMessage
    heldWatchImports[index].hold = nextHold
    heldWatchImports[index].failureMessage = failureMessage
    return changed
  }

  private func submitWatchedTorrent(
    routingPlan: ImportRoutingPlan,
    metadata: TorrentFileMetadata,
    isCurrent: @escaping () -> Bool,
    allowFallbackEnforcement: Bool
  ) async -> WatchedTorrentSubmissionOutcome {
    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(from: metadata)
    var blockedBySafeMode = false
    var invalidatedRouting = false
    var invalidatedHold: ImportRoutingHold?

    @MainActor func checkRoutingPlan() -> Bool {
      guard !invalidatedRouting else { return false }
      guard
        let changedDecision = invalidatedUnattendedRoutingDecision(
          for: routingPlan,
          entryPoint: .watchFolderAutoAdd,
          trackerInputs: trackerInputs,
          defaultPaused: watchFolderSettings.autoAddPaused,
          watchFolderDefaultDir: watchFolderSettings.trimmedAutoAddDownloadDir(for: selectedProfile)
        )
      else {
        return true
      }
      invalidatedRouting = true
      invalidatedHold = changedDecision.hold
      return false
    }

    let safetyCheck: TorrentAddCheck = { @MainActor in
      blockedBySafeMode = false
      guard isCurrent() else { return false }
      return checkRoutingPlan()
    }

    let canSubmit: TorrentAddCheck = { @MainActor in
      blockedBySafeMode = false
      guard isCurrent() else { return false }
      guard checkRoutingPlan() else { return false }
      if !routingPlan.routesAwayFromFallbackServer {
        guard self.connectionState.isConnected else { return false }
        guard self.isDaemonVerifiedPTSafeForAutoAdd else {
          blockedBySafeMode = true
          return false
        }
      }
      return true
    }

    if !routingPlan.routesAwayFromFallbackServer && !isDaemonVerifiedPTSafeForAutoAdd {
      guard checkRoutingPlan() else {
        return invalidatedHold.map { .routingHeld($0) } ?? .stale
      }
      if allowFallbackEnforcement {
        _ = await BackendProfileBinding.withSubmissionCheck(safetyCheck) {
          await enforcePTSafeModeIfNeeded(announceIfChanged: true)
        }
        guard !Task.isCancelled, isCurrent() else { return .stale }
        if invalidatedRouting {
          return invalidatedHold.map { .routingHeld($0) } ?? .stale
        }
        guard checkRoutingPlan() else {
          return invalidatedHold.map { .routingHeld($0) } ?? .stale
        }
      }
      guard connectionState.isConnected, isDaemonVerifiedPTSafeForAutoAdd else {
        return .blockedByPTSafeMode(
          routesAwayFromFallback: routingPlan.routesAwayFromFallbackServer,
          isConnected: connectionState.isConnected
        )
      }
    }

    do {
      _ = try await addTorrentRouted(
        plan: routingPlan,
        metainfoBase64: metadata.metainfoBase64,
        showSafetyWarning: false,
        canEnforceSafety: safetyCheck,
        canSubmit: canSubmit,
        isCurrent: isCurrent
      )
      return .succeeded
    } catch {
      guard isCurrent() else { return .stale }
      if invalidatedRouting {
        return invalidatedHold.map { .routingHeld($0) } ?? .stale
      }
      if error is PTSafeModeGuardError || (error is CancellationError && blockedBySafeMode) {
        return .blockedByPTSafeMode(
          routesAwayFromFallback: routingPlan.routesAwayFromFallbackServer,
          isConnected: connectionState.isConnected
        )
      }
      if Self.isCancellationOrProfileChange(error) {
        return .stale
      }
      return .failed(error)
    }
  }

  func flushPendingAutoAddTorrentsIfNeeded(allowFallbackEnforcement: Bool = true) async {
    guard connectionState.isConnected,
      !isFlushingPendingAutoAdds,
      !pendingWatchImports.isEmpty,
      watchFolderSettings.isEnabled,
      watchFolderSettings.importMode == .autoAdd
    else { return }

    let epoch = connectionEpoch
    let profile = selectedProfile
    isFlushingPendingAutoAdds = true
    defer { isFlushingPendingAutoAdds = false }

    // Keep entries in the queue until completion. Interrupted work and retries
    // retain their destination, and a refresh nested inside addTorrent cannot replay them.
    // Recheck the live queue after each await, but leave failures for the next flush.
    var attempted = Set<UUID>()
    var canEnforceFallbackSafety = allowFallbackEnforcement
    while let pending = pendingWatchImports.first(where: {
      $0.matches(profile) && !attempted.contains($0.id)
    }) {
      attempted.insert(pending.id)
      guard !Task.isCancelled, epoch == connectionEpoch, connectionState.isConnected else { break }
      let didFailFallbackSafety = await autoImportWatchedTorrent(
        pending,
        epoch: epoch,
        allowFallbackEnforcement: canEnforceFallbackSafety
      )
      if didFailFallbackSafety {
        canEnforceFallbackSafety = false
      }
    }
  }

  /// Imports a single queued watch-folder torrent.
  ///
  /// Returns `true` if fallback-server PT safety verification failed so the current flush avoids
  /// hammering that unsafe server repeatedly.
  private func autoImportWatchedTorrent(
    _ pending: PendingWatchImport,
    epoch: Int,
    allowFallbackEnforcement: Bool
  ) async -> Bool {
    let isCurrent = makeCurrentCheck(for: epoch) { [weak self] in
      guard let self else { return false }
      return pending.matches(self.selectedProfile)
        && self.watchFolderSettings.isEnabled && self.watchFolderSettings.importMode == .autoAdd
        && self.pendingWatchImports.contains { $0.id == pending.id }
    }

    guard isCurrent() else { return false }
    let standardized = pending.url
    let metadata: TorrentFileMetadata
    do {
      guard
        case .parsed(let parsed) = try await Self.parseWatchedTorrent(
          at: standardized,
          expectedSignature: pending.signature
        )
      else {
        pendingWatchImports.removeAll { $0.id == pending.id }
        return false
      }
      metadata = parsed
    } catch {
      guard isCurrent() else { return false }
      pendingWatchImports.removeAll { $0.id == pending.id }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      showNotice(
        L10n.format(
          "Watch folder failed to import %@: %@",
          standardized.lastPathComponent,
          detail
        ),
        style: .error
      )
      return false
    }
    guard isCurrent(), connectionState.isConnected else { return false }

    let routingDecision = resolveImportRouting(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
      defaultPaused: watchFolderSettings.autoAddPaused,
      watchFolderDefaultDir: watchFolderSettings.trimmedAutoAddDownloadDir(for: selectedProfile)
    )
    let routingPlan: ImportRoutingPlan
    switch routingDecision {
    case .held(let hold):
      recordHeldWatchImport(for: pending, hold: hold)
      return false
    case .ready(let plan):
      routingPlan = plan
    }

    let outcome = await submitWatchedTorrent(
      routingPlan: routingPlan,
      metadata: metadata,
      isCurrent: isCurrent,
      allowFallbackEnforcement: allowFallbackEnforcement
    )
    switch outcome {
    case .succeeded:
      guard isCurrent() else { return false }
      pendingWatchImports.removeAll { $0.id == pending.id }
      if watchFolderSettings.moveToTrashAfterImport {
        await moveWatchedTorrentToTrashOffMainActor(standardized, expected: pending.signature)
      }
      return false
    case .routingHeld(let hold):
      guard isCurrent() else { return false }
      recordHeldWatchImport(for: pending, hold: hold)
      return false
    case .stale:
      return false
    case .blockedByPTSafeMode(let routesAwayFromFallback, let isConnected):
      if allowFallbackEnforcement {
        showNotice(
          isConnected
            ? L10n.format(
              "Watch folder held %@ until PT Safe Mode is verified",
              standardized.lastPathComponent
            )
            : L10n.format(
              "Watch folder queued %@ until daemon connects",
              standardized.lastPathComponent
            ),
          style: .warning
        )
      }
      return isConnected && !routesAwayFromFallback
    case .failed(let error):
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      if Self.isTransientWatchFolderError(error), pending.retries < 3,
        let index = pendingWatchImports.firstIndex(where: { $0.id == pending.id })
      {
        pendingWatchImports[index].retries += 1
        showNotice(
          L10n.format(
            "Watch folder will retry %@: %@",
            standardized.lastPathComponent,
            detail
          ),
          style: .warning
        )
        return false
      }
      pendingWatchImports.removeAll { $0.id == pending.id }
      showNotice(
        L10n.format(
          "Watch folder failed to import %@: %@",
          standardized.lastPathComponent,
          detail
        ),
        style: .error
      )
      return false
    }
  }

  private static func isTransientWatchFolderError(_ error: Error) -> Bool {
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .networkError, .missingSessionID:
        return true
      case .httpError(let statusCode, _):
        return statusCode == 408 || statusCode == 409 || statusCode == 429 || statusCode >= 500
      case .invalidURL, .invalidArgument, .unauthorized, .forbidden, .rpcError, .encodingError,
        .decodingError, .profileChanged, .addedTorrentFileSelectionFailed:
        return false
      }
    }
    return (error as NSError).domain == NSURLErrorDomain
  }

  private func moveWatchedTorrentToTrashOffMainActor(
    _ url: URL, expected: WatchFolderMonitor.FileSignature?
  ) async {
    let trashHandler = trashFileHandler
    let trashError: Error? = await Task.detached(priority: .utility) {
      guard let expected else { return nil }
      guard WatchFolderMonitor.statRegularFileSignature(at: url) == expected else {
        return nil
      }
      do {
        try trashHandler(url)
        return nil
      } catch {
        return error
      }
    }.value

    if let trashError {
      showNotice(
        L10n.format(
          "Imported torrent, but could not move %@ to Trash: %@",
          url.lastPathComponent,
          trashError.localizedDescription
        ),
        style: .warning
      )
    }
  }

}
