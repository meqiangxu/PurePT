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

  func finishWatchFolderSheetAdd(for sourceURL: URL?, fromWatchFolder: Bool) {
    guard fromWatchFolder,
      watchFolderSettings.moveToTrashAfterImport,
      let sourceURL
    else {
      return
    }
    Task { @MainActor [weak self] in
      await self?.moveWatchedTorrentToTrashOffMainActor(sourceURL)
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
      return
    }
    guard watchFolderSettings.isEnabled else {
      watchFolderGeneration += 1
      watchFolderMonitor.stop()
      lastConfiguredWatchFolderPath = nil
      watchFolderStatus = .inactive
      queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
      pendingWatchImports.removeAll()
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
      }
      return
    }

    watchFolderGeneration += 1
    let generation = watchFolderGeneration
    lastConfiguredWatchFolderPath = folderURL.path
    queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
    pendingWatchImports.removeAll()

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
  }

  func handleWatchFolderDiscovered(files: [WatchFolderMonitor.ScannedTorrentFile]) async {
    guard !restoreSafetyHold.holdWatchFolder else { return }
    guard watchFolderSettings.isEnabled, !files.isEmpty else { return }

    switch watchFolderSettings.importMode {
    case .openAddSheet:
      enqueueTorrentFileURLs(files.map(\.url), fromWatchFolder: true)

    case .autoAdd:
      // Bind the entire discovery batch before the first suspension. A repeat event
      // for a pending file must never transfer ownership to another profile.
      let profile = selectedProfile
      for file in files {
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
    let count = pendingWatchImports.count
    pendingWatchImports.removeAll { pending in
      guard let profile = profilesByID[pending.profileID] else { return true }
      return !pending.matches(profile)
    }
    if pendingWatchImports.count < count {
      showNotice(
        L10n.string("Watch folder imports canceled after a server change. Files kept in place."),
        style: .warning
      )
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
      let parsed = try await Task.detached(priority: .utility) { () -> TorrentFileMetadata? in
        guard WatchFolderMonitor.statRegularFileSignature(at: standardized) == pending.signature
        else { return nil }
        let result = try TorrentFileParser.parse(url: standardized)
        guard WatchFolderMonitor.statRegularFileSignature(at: standardized) == pending.signature
        else { return nil }
        return result
      }.value
      guard let parsed else {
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
      pendingWatchImports.removeAll { $0.id == pending.id }
      showNotice(
        L10n.format(
          "Watch folder held %@: %@",
          standardized.lastPathComponent,
          hold.reason.localizedDescription
        ),
        style: .warning
      )
      return false
    case .ready(let plan):
      routingPlan = plan
    }

    if !routingPlan.routesAwayFromFallbackServer && !isDaemonVerifiedPTSafeForAutoAdd {
      if allowFallbackEnforcement {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true)
        guard !Task.isCancelled, isCurrent() else { return false }
      }
      guard connectionState.isConnected, isDaemonVerifiedPTSafeForAutoAdd else {
        if allowFallbackEnforcement {
          showNotice(
            connectionState.isConnected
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
        return connectionState.isConnected
      }
    }

    var blockedBySafeMode = false
    let canSubmit: TorrentAddCheck = { @MainActor in
      guard isCurrent() else {
        blockedBySafeMode = false
        return false
      }
      if !routingPlan.routesAwayFromFallbackServer {
        guard self.connectionState.isConnected else {
          blockedBySafeMode = false
          return false
        }
        guard self.isDaemonVerifiedPTSafeForAutoAdd else {
          blockedBySafeMode = true
          return false
        }
      }
      blockedBySafeMode = false
      return true
    }

    do {
      _ = try await addTorrentRouted(
        plan: routingPlan,
        metainfoBase64: metadata.metainfoBase64,
        showSafetyWarning: false,
        canSubmit: canSubmit,
        isCurrent: isCurrent
      )
      guard isCurrent() else { return false }
      pendingWatchImports.removeAll { $0.id == pending.id }
      if watchFolderSettings.moveToTrashAfterImport {
        await moveWatchedTorrentToTrashOffMainActor(standardized, expected: pending.signature)
      }
      return false
    } catch {
      guard isCurrent() else { return false }
      if error is PTSafeModeGuardError || (error is CancellationError && blockedBySafeMode) {
        showNotice(
          L10n.format(
            "Watch folder held %@ until PT Safe Mode is verified",
            standardized.lastPathComponent
          ),
          style: .warning
        )
        return !routingPlan.routesAwayFromFallbackServer
      }
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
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
    _ url: URL, expected: WatchFolderMonitor.FileSignature? = nil
  ) async {
    let trashHandler = trashFileHandler
    let trashError: Error? = await Task.detached(priority: .utility) {
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      if let expected, WatchFolderMonitor.statRegularFileSignature(at: url) != expected {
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
