import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  func currentReclaimReportRequestKey(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) -> ReclaimReportRequestKey {
    let effectiveCriteria = criteria ?? reclaimCriteria
    let effectiveNow: Date
    if let now {
      effectiveNow = now
    } else {
      _ = relativeDateReferenceMinute
      effectiveNow = Self.quantizedMinuteDate(nowProvider())
    }
    return ReclaimReportRequestKey(
      profileID: selectedProfileID,
      connectionEpoch: connectionEpoch,
      payloadGroupingRevision: payloadGroupingRevision,
      reclaimInputsRevision: reclaimInputsRevision,
      criteria: effectiveCriteria,
      hitAndRunPolicy: hitAndRunPolicy,
      referenceNow: effectiveNow
    )
  }

  func cachedReclaimReportIfFresh(for key: ReclaimReportRequestKey) -> ReclaimReport? {
    if let cached = cachedReclaimReport, cached.key == key {
      return cached.report
    }
    return nil
  }

  func cachedReclaimReportIfFresh(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) -> ReclaimReport? {
    cachedReclaimReportIfFresh(for: currentReclaimReportRequestKey(criteria: criteria, now: now))
  }

  func cancelActiveReclaimReportBuild() {
    guard let existing = activeReclaimBuild else { return }
    activeReclaimBuild = nil
    existing.task.cancel()
    reclaimReportCancelCountForTesting += 1
  }

  private func reusablePayloadGroups(
    for key: ReclaimReportRequestKey
  ) -> [TorrentID: TorrentID]? {
    guard let cached = cachedPayloadGroups,
      cached.profileID == key.profileID,
      cached.connectionEpoch == key.connectionEpoch,
      cached.revision == key.payloadGroupingRevision
    else {
      return nil
    }
    return cached.groupsByTorrentID
  }

  // Grouping belongs to the payload revision. Report-only changes can supersede the
  // evaluation while its replacement still needs the same in-flight grouping.
  private func sharedPayloadGrouping() -> PayloadGroupingTask {
    if let activePayloadGrouping { return activePayloadGrouping }
    let snapshot = torrents
    let hook = payloadGroupingHookForTesting
    let task = PayloadGroupingTask.detached(priority: .userInitiated) {
      await hook?()
      return try? PayloadCollisionDetector.payloadGroups(
        for: snapshot,
        checkCancellation: { try Task.checkCancellation() }
      )
    }
    activePayloadGrouping = task
    return task
  }

  /// Share tracker inspection across report rebuilds caused by ordinary progress updates.
  private func refreshReclaimTrackers() async -> Bool {
    let epoch = connectionEpoch
    if let snapshot = removalReclaimer.trackerSnapshot, snapshot.epoch == epoch,
      snapshot.expires > nowProvider(), snapshot.hosts == torrentsByID.mapValues(\.allTrackerHosts)
    {
      return true
    }
    if let active = removalReclaimer.trackerRefresh, active.epoch == epoch {
      let success = await active.task.value
      guard connectionEpoch == epoch, !Task.isCancelled else { return false }
      // A replacement report can join a scan started before a torrent was added.
      // Only reuse the result if it covered the current inventory.
      if active.ids != Set(torrentsByID.keys) {
        return await refreshReclaimTrackers()
      }
      return success
    }

    // A view task can be cancelled on the next poll. Keep this shared request alive
    // independently, but cancel it when leaving the server.
    let ids = Set(torrentsByID.keys)
    let task = Task { @MainActor [weak self] in
      guard let self else { return false }
      defer {
        if self.removalReclaimer.trackerRefresh?.epoch == epoch {
          self.removalReclaimer.trackerRefresh = nil
        }
      }
      guard await self.verifiedTrackerTargets(self.torrents, epoch: epoch) != nil,
        self.connectionEpoch == epoch, ids == Set(self.torrentsByID.keys),
        !Task.isCancelled
      else { return false }
      // Match qBittorrent's one-minute tracker cache. Actual removals always fetch again.
      self.removalReclaimer.trackerSnapshot = (
        epoch, self.torrentsByID.mapValues(\.allTrackerHosts),
        self.nowProvider().addingTimeInterval(60)
      )
      return true
    }
    removalReclaimer.trackerRefresh = (epoch, ids, task)
    let success = await task.value
    return success && connectionEpoch == epoch && !Task.isCancelled
  }

  func loadReclaimReport(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) async -> ReclaimReport? {
    if needsLinkedTrackerDetails,
      cachedReclaimReportIfFresh(criteria: criteria, now: now) == nil,
      !(await refreshReclaimTrackers())
    {
      return nil
    }
    let usesLiveClock = (now == nil)
    let requestKey = currentReclaimReportRequestKey(criteria: criteria, now: now)
    if usesLiveClock, relativeDateReferenceMinute != requestKey.referenceNow {
      // Keep observable minute key in sync if clock rolled over between view body and task start.
      relativeDateReferenceMinute = requestKey.referenceNow
    }
    if let cached = cachedReclaimReport, cached.key == requestKey {
      return cached.report
    }

    let buildToken: UInt64
    let buildTask: Task<ReclaimBuildOutput, Never>
    if let existing = activeReclaimBuild, existing.key == requestKey {
      buildToken = existing.token
      buildTask = existing.task
      reclaimReportCoalesceCountForTesting += 1
    } else {
      cancelActiveReclaimReportBuild()
      nextReclaimBuildToken &+= 1
      let newToken = nextReclaimBuildToken
      let torrentsSnapshot = torrents
      let policySnapshot = hitAndRunPolicy
      let trackerProfilesSnapshot = trackerProfiles
      let hrEvaluationsSnapshot = hitAndRunEvaluationsByID
      let existingGroups = reusablePayloadGroups(for: requestKey)
      let testHook = reclaimReportBuildHookForTesting
      let grouping = existingGroups == nil && testHook == nil ? sharedPayloadGrouping() : nil
      let newTask = Task.detached(priority: .userInitiated) { () -> ReclaimBuildOutput in
        if let testHook {
          let report = await testHook(
            requestKey, torrentsSnapshot, policySnapshot, hrEvaluationsSnapshot, existingGroups
          )
          return ReclaimBuildOutput(
            report: Task.isCancelled ? nil : report,
            payloadGroups: existingGroups,
            didBuildPayloadGroups: false
          )
        }
        let didBuildGroups = existingGroups == nil
        let groups: [TorrentID: TorrentID]
        if let existingGroups {
          groups = existingGroups
        } else if let built = await grouping?.value {
          groups = built
        } else {
          return ReclaimBuildOutput(report: nil, payloadGroups: nil, didBuildPayloadGroups: false)
        }
        guard !Task.isCancelled else {
          return ReclaimBuildOutput(
            report: nil,
            payloadGroups: groups,
            didBuildPayloadGroups: didBuildGroups
          )
        }
        do {
          let report = try SeedingReclaimer.evaluate(
            torrents: torrentsSnapshot,
            hitAndRunPolicy: policySnapshot,
            criteria: requestKey.criteria,
            now: requestKey.referenceNow,
            hitAndRunEvaluationsByID: hrEvaluationsSnapshot,
            precomputedPayloadGroups: groups,
            trackerProfiles: trackerProfilesSnapshot,
            checkCancellation: { try Task.checkCancellation() }
          )
          return ReclaimBuildOutput(
            report: report,
            payloadGroups: groups,
            didBuildPayloadGroups: didBuildGroups
          )
        } catch {
          return ReclaimBuildOutput(
            report: nil,
            payloadGroups: groups,
            didBuildPayloadGroups: didBuildGroups
          )
        }
      }
      activeReclaimBuild = ActiveReclaimReportBuild(
        token: newToken,
        key: requestKey,
        task: newTask
      )
      buildToken = newToken
      buildTask = newTask
    }

    let output = await buildTask.value
    let latestKey = currentReclaimReportRequestKey(
      criteria: requestKey.criteria,
      now: usesLiveClock ? nil : requestKey.referenceNow
    )

    // Preserve valid payload groups if payload inputs haven't changed even if report became stale.
    if output.didBuildPayloadGroups,
      let builtGroups = output.payloadGroups,
      latestKey.profileID == requestKey.profileID,
      latestKey.connectionEpoch == requestKey.connectionEpoch,
      latestKey.payloadGroupingRevision == requestKey.payloadGroupingRevision
    {
      activePayloadGrouping = nil
      let alreadyCached =
        cachedPayloadGroups?.profileID == requestKey.profileID
        && cachedPayloadGroups?.connectionEpoch == requestKey.connectionEpoch
        && cachedPayloadGroups?.revision == requestKey.payloadGroupingRevision
      if !alreadyCached {
        cachedPayloadGroups = CachedPayloadGroups(
          profileID: requestKey.profileID,
          connectionEpoch: requestKey.connectionEpoch,
          revision: requestKey.payloadGroupingRevision,
          groupsByTorrentID: builtGroups
        )
        payloadGroupsRebuildCountForTesting += 1
      }
    }

    if usesLiveClock,
      latestKey.referenceNow != requestKey.referenceNow,
      relativeDateReferenceMinute != latestKey.referenceNow
    {
      // Keep observable minute key in sync so views re-run even when polling is paused/offline.
      relativeDateReferenceMinute = latestKey.referenceNow
    }

    guard !Task.isCancelled, latestKey == requestKey else {
      if activeReclaimBuild?.token == buildToken, latestKey != requestKey {
        activeReclaimBuild = nil
      }
      reclaimReportStaleRejectCountForTesting += 1
      return nil
    }

    if let cached = cachedReclaimReport, cached.key == requestKey {
      if activeReclaimBuild?.token == buildToken {
        activeReclaimBuild = nil
      }
      return cached.report
    }

    guard activeReclaimBuild?.token == buildToken, let report = output.report else {
      if activeReclaimBuild?.token == buildToken {
        activeReclaimBuild = nil
      }
      reclaimReportStaleRejectCountForTesting += 1
      return nil
    }

    activeReclaimBuild = nil
    cachedReclaimReport = CachedReclaimReport(
      key: requestKey,
      report: report
    )
    reclaimReportRecomputeCountForTesting += 1
    return report
  }

  func reclaimReport(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) -> ReclaimReport {
    _ = torrents
    _ = hitAndRunPolicy
    _ = reclaimCriteria

    let requestKey = currentReclaimReportRequestKey(criteria: criteria, now: now)
    if let cached = cachedReclaimReport, cached.key == requestKey {
      return cached.report
    }

    let groups: [TorrentID: TorrentID]
    if let existingGroups = reusablePayloadGroups(for: requestKey) {
      groups = existingGroups
    } else {
      let built = PayloadCollisionDetector.payloadGroups(for: torrents)
      cachedPayloadGroups = CachedPayloadGroups(
        profileID: requestKey.profileID,
        connectionEpoch: requestKey.connectionEpoch,
        revision: requestKey.payloadGroupingRevision,
        groupsByTorrentID: built
      )
      payloadGroupsRebuildCountForTesting += 1
      groups = built
    }

    let report = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: hitAndRunPolicy,
      criteria: requestKey.criteria,
      now: requestKey.referenceNow,
      hitAndRunEvaluationsByID: hitAndRunEvaluationsByID,
      precomputedPayloadGroups: groups,
      trackerProfiles: trackerProfiles
    )
    cachedReclaimReport = CachedReclaimReport(
      key: requestKey,
      report: report
    )
    reclaimReportRecomputeCountForTesting += 1
    return report
  }

  func makeReclaimRemovalRequest(
    for candidateIDs: Set<TorrentID>,
    in report: ReclaimReport
  ) -> PendingRemovalRequest? {
    let orderedIDs = report.candidates.map(\.id).filter { candidateIDs.contains($0) }
    guard !orderedIDs.isEmpty else { return nil }
    let liveTargets = orderedIDs.compactMap { torrentsByID[$0] }
    guard liveTargets.count == orderedIDs.count else { return nil }
    guard canVerifyTrackerProtection(for: liveTargets) else { return nil }
    let requiresWarning = liveTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    let hasCollisions = crossSeedCollisions(for: liveTargets).hasCollisions
    let defaultDeleteLocalData: Bool
    if requiresWarning || hasCollisions {
      defaultDeleteLocalData = false
    } else {
      let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: liveTargets, allTorrents: torrents
      )
      defaultDeleteLocalData = !selection.truncatedSiblings
    }
    return PendingRemovalRequest(
      torrentIDs: liveTargets.map(\.id),
      defaultDeleteLocalData: defaultDeleteLocalData,
      reclaimConnectionEpoch: connectionEpoch
    )
  }

  /// Offloads candidate file-inspection selection from `@MainActor` when preparing a
  /// reclaim removal request, revalidating epoch and live targets before returning.
  func prepareReclaimRemovalRequest(
    for candidateIDs: Set<TorrentID>,
    in report: ReclaimReport
  ) async -> PendingRemovalRequest? {
    let orderedIDs = report.candidates.map(\.id).filter { candidateIDs.contains($0) }
    guard !orderedIDs.isEmpty else { return nil }
    let liveTargets = orderedIDs.compactMap { torrentsByID[$0] }
    guard liveTargets.count == orderedIDs.count else { return nil }
    guard canVerifyTrackerProtection(for: liveTargets) else { return nil }
    let epoch = connectionEpoch
    let payloadRevision = payloadGroupingRevision
    let requiresWarning = liveTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    let hasCollisions = crossSeedCollisions(for: liveTargets).hasCollisions
    if requiresWarning || hasCollisions {
      return PendingRemovalRequest(
        torrentIDs: liveTargets.map(\.id),
        defaultDeleteLocalData: false,
        reclaimConnectionEpoch: epoch
      )
    }
    let snapshotTorrents = torrents
    let work = Task.detached(priority: .userInitiated) {
      try? PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: liveTargets,
        allTorrents: snapshotTorrents,
        checkCancellation: { try Task.checkCancellation() }
      )
    }
    let selection = await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    guard !Task.isCancelled, connectionEpoch == epoch, payloadGroupingRevision == payloadRevision,
      let selection
    else { return nil }
    let currentTargets = orderedIDs.compactMap { torrentsByID[$0] }
    guard currentTargets.count == orderedIDs.count else { return nil }
    guard canVerifyTrackerProtection(for: currentTargets) else { return nil }
    let stillRequiresWarning = currentTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    let stillHasCollisions = crossSeedCollisions(for: currentTargets).hasCollisions
    return PendingRemovalRequest(
      torrentIDs: currentTargets.map(\.id),
      defaultDeleteLocalData: !stillRequiresWarning && !stillHasCollisions
        && !selection.truncatedSiblings,
      reclaimConnectionEpoch: epoch
    )
  }

  func liveReclaimSelection(
    _ selected: Set<TorrentID>, from key: ReclaimReportRequestKey?
  ) -> Set<TorrentID> {
    guard key?.connectionEpoch == connectionEpoch, key?.profileID == selectedProfileID else {
      return []
    }
    return selected.filter { torrentsByID[$0] != nil }
  }

  func canConfirmReclaimRemoval(_ request: PendingRemovalRequest) async -> Bool {
    guard canVerifyTrackerProtection(for: liveTorrents(for: request)),
      request.reclaimConnectionEpoch == connectionEpoch,
      hasAllRemovalTargets(for: request),
      await loadReclaimReport() != nil,
      request.reclaimConnectionEpoch == connectionEpoch,
      hasAllRemovalTargets(for: request),
      canVerifyTrackerProtection(for: liveTorrents(for: request)),
      let report = cachedReclaimReportIfFresh()
    else { return false }
    return Set(request.torrentIDs).isSubset(of: report.candidates.lazy.map(\.id))
  }

  // MARK: - Deletion & Hardlink Safety

  private func currentRemovalSafetyFingerprint() -> RemovalSafetyKey.PayloadFingerprint {
    let revision = removalSafetyRevision
    if let cached = cachedRemovalSafetyFingerprint, cached.revision == revision {
      return cached.fingerprint
    }
    removalSafetyFingerprintRecomputeCountForTesting += 1
    let fingerprint = RemovalSafetyKey.PayloadFingerprint(torrents: untrackedTorrents)
    cachedRemovalSafetyFingerprint = (revision, fingerprint)
    return fingerprint
  }

  func removalSafetyKey(for request: PendingRemovalRequest) -> RemovalSafetyKey {
    let profile = selectedProfile
    // Track structural and H&R warning revisions without observing `torrents` on speed ticks.
    _ = payloadGroupingRevision
    _ = hitAndRunWarningRevision
    return RemovalSafetyKey(
      request: request,
      epoch: connectionEpoch,
      profileID: profile.id,
      engine: profile.engine,
      endpoint: profile.normalizedEndpointKey,
      isConnected: connectionState.isConnected,
      isLocal: profile.isLocal,
      mappings: profile.remotePathMappings,
      payloadFingerprint: currentRemovalSafetyFingerprint(),
      inspectorID: selectedTorrentFilesID,
      inspectorIdentityKey: selectedTorrentFilesIdentityKey,
      inspectorPaths: selectedTorrentFiles.map(\.name),
      requiresWarning: liveTorrents(for: request).contains {
        hitAndRunEvaluation(for: $0).requiresRemovalWarning
      }
    )
  }

  func removalReclaimEstimateKey(
    for groups: RemovalReclaimGroups,
    liveKey: RemovalReclaimGroupingKey
  ) -> RemovalReclaimEstimateKey? {
    _ = reclaimInputsRevision
    _ = removalSafetyRevision
    guard groups.key == liveKey else { return nil }
    var bytes: [Int64] = []
    bytes.reserveCapacity(groups.members.count)
    for member in groups.members {
      guard untrackedTorrents.indices.contains(member.index),
        untrackedTorrents[member.index].id == member.id
      else { return nil }
      bytes.append(max(0, untrackedTorrents[member.index].completedBytes))
    }
    return RemovalReclaimEstimateKey(groups: groups, completedBytes: bytes)
  }

  func mergedCollisionFiles(
    extraFilesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> [TorrentID: [TorrentFile]] {
    var mergedFiles = extraFilesByTorrentID
    if let cachedID = selectedTorrentFilesID,
      !selectedTorrentFiles.isEmpty,
      let selected = torrentsByID[cachedID], selected.files.isEmpty,
      selected.stableIdentityKey == selectedTorrentFilesIdentityKey,
      mergedFiles[cachedID] == nil
    {
      mergedFiles[cachedID] = selectedTorrentFiles
    }
    return mergedFiles
  }

  func crossSeedCollisions(
    for targets: [Torrent],
    extraFilesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> CrossSeedCollisionReport {
    PayloadCollisionDetector.detectCollisions(
      targets: targets,
      allTorrents: torrents,
      filesByTorrentID: mergedCollisionFiles(extraFilesByTorrentID: extraFilesByTorrentID)
    )
  }

  func detectCrossSeedCollisionsOffMainActor(
    for targets: [Torrent],
    extraFilesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) async -> CrossSeedCollisionReport? {
    let mergedFiles = mergedCollisionFiles(extraFilesByTorrentID: extraFilesByTorrentID)
    let allTorrents = torrents
    let work = Task.detached(priority: .userInitiated) {
      try PayloadCollisionDetector.detectCollisions(
        targets: targets,
        allTorrents: allTorrents,
        filesByTorrentID: mergedFiles,
        checkCancellation: Task.checkCancellation
      )
    }
    return await withTaskCancellationHandler {
      try? await work.value
    } onCancel: {
      work.cancel()
    }
  }

  func fetchCandidateFilesForCollisionCheck(targets: [Torrent]) async -> CollisionFileFetchResult {
    let epoch = connectionEpoch
    let snapshotTorrents = torrents
    let work = Task.detached(priority: .userInitiated) {
      try? PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: targets,
        allTorrents: snapshotTorrents,
        checkCancellation: { try Task.checkCancellation() }
      )
    }
    let selection = await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    let candidateIDs = selection?.allIDs ?? []
    let truncatedSiblings = selection?.truncatedSiblings ?? false
    func result(
      _ status: CollisionFileFetchResult.Status,
      files: [TorrentID: [TorrentFile]] = [:]
    ) -> CollisionFileFetchResult {
      CollisionFileFetchResult(
        filesByTorrentID: files,
        status: status,
        requestedCandidateCount: candidateIDs.count,
        truncatedSiblings: truncatedSiblings
      )
    }
    guard !Task.isCancelled, epoch == connectionEpoch, let selection else {
      return result(.staleEpoch)
    }
    guard !selection.hasUninspectablePaths else { return result(.incomplete) }
    guard !candidateIDs.isEmpty else { return result(.skippedNoCandidates) }
    guard connectionState.isConnected else { return result(.disconnected) }
    guard await syncClientProfileIfNeeded(for: epoch) else { return result(.staleEpoch) }
    let chunkSize = 200
    var aggregated: [TorrentID: [TorrentFile]] = [:]
    do {
      for start in stride(from: 0, to: candidateIDs.count, by: chunkSize) {
        guard !Task.isCancelled, epoch == connectionEpoch else { return result(.staleEpoch) }
        guard connectionState.isConnected else { return result(.disconnected) }
        let chunk = Array(candidateIDs[start...].prefix(chunkSize))
        let fetched = try await withBoundClient(for: epoch) { client in
          try await client.getTorrentFileLists(ids: chunk)
        }
        guard !Task.isCancelled, epoch == connectionEpoch else { return result(.staleEpoch) }
        guard connectionState.isConnected else { return result(.disconnected) }
        for id in chunk {
          let matchingTorrents = torrents.filter { $0.id == id }
          guard let files = fetched[id],
            !matchingTorrents.isEmpty,
            matchingTorrents.allSatisfy({
              PayloadCollisionDetector.canInspectFiles(files, downloadDir: $0.downloadDir)
            })
          else {
            return result(.incomplete, files: aggregated)
          }
          aggregated[id] = files
        }
      }
      return result(.succeeded, files: aggregated)
    } catch {
      if Task.isCancelled || epoch != connectionEpoch || Self.isCancellationOrProfileChange(error) {
        return result(.staleEpoch)
      }
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.warning(
        "Failed to fetch candidate torrent files for collision check: \(detail, privacy: .public)"
      )
      return result(.failed(detail))
    }
  }

  func inspectHardlinks(
    for torrent: Torrent,
    files: [TorrentFile]? = nil
  ) async -> HardlinkInspectionSummary {
    let resolvedFiles: [TorrentFile]?
    if let files, !files.isEmpty {
      resolvedFiles = files
    } else if selectedTorrentFilesID == torrent.id,
      selectedTorrentFilesIdentityKey == torrent.stableIdentityKey,
      !selectedTorrentFiles.isEmpty
    {
      resolvedFiles = selectedTorrentFiles
    } else if !torrent.files.isEmpty {
      resolvedFiles = torrent.files
    } else {
      resolvedFiles = nil
    }
    return await HardlinkDetector.inspectTorrent(
      torrent,
      files: resolvedFiles,
      profile: selectedProfile
    )
  }

  func inspectHardlinks(
    for torrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) async -> BatchHardlinkInspectionSummary {
    var mergedFiles = filesByTorrentID
    if let cachedID = selectedTorrentFilesID,
      !selectedTorrentFiles.isEmpty,
      let selected = torrentsByID[cachedID], selected.files.isEmpty,
      selected.stableIdentityKey == selectedTorrentFilesIdentityKey,
      mergedFiles[cachedID] == nil
    {
      mergedFiles[cachedID] = selectedTorrentFiles
    }
    return await HardlinkDetector.inspectBatch(
      torrents: torrents,
      filesByTorrentID: mergedFiles,
      profile: selectedProfile
    )
  }

  func openLocalFileWithDefaultApp(_ fileURL: URL) async {
    if case .failure(let error) = await localFileOpener.openWithDefaultApp(fileURL) {
      showNotice(error.localizedDescription, style: .error)
    }
  }

  func openLocalFileInIINA(_ fileURL: URL) async {
    if case .failure(let error) = await localFileOpener.openInIINA(fileURL) {
      showNotice(error.localizedDescription, style: .error)
    }
  }

  func revealLocalURLInFinder(_ url: URL) async {
    if case .failure(let error) = await localFileOpener.revealInFinder(url) {
      showNotice(error.localizedDescription, style: .warning)
    }
  }

  func openTorrentRootWithDefaultApp(_ url: URL) async {
    let path = url.path
    let probe = await Task.detached(priority: .userInitiated) { () -> (exists: Bool, isDir: Bool) in
      var isDir: ObjCBool = false
      let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
      return (exists, isDir.boolValue)
    }.value

    guard probe.exists else {
      let message =
        LocalFileOpenError.fileNotFound(url.lastPathComponent).errorDescription
        ?? L10n.string(
          "Local path is not accessible. Check that the folder or remote mount is available."
        )
      showNotice(message, style: .warning)
      return
    }
    if probe.isDir {
      await revealLocalURLInFinder(url)
    } else {
      await openLocalFileWithDefaultApp(url)
    }
  }

  func revealTorrentInFinder(_ torrent: Torrent) async {
    guard let location = resolveTorrentRootLocation(for: torrent) else {
      showNotice(
        L10n.string(
          "Local path is not accessible. Check that the folder or remote mount is available."
        ),
        style: .warning
      )
      return
    }

    let targetPath = location.targetURL?.path
    let basePath = location.baseDirectory.path
    let resolvedTarget: URL? = await Task.detached(priority: .userInitiated) {
      if let targetPath, FileManager.default.fileExists(atPath: targetPath) {
        return URL(fileURLWithPath: targetPath)
      }
      if FileManager.default.fileExists(atPath: basePath) {
        return URL(fileURLWithPath: basePath)
      }
      return nil
    }.value

    if let resolvedTarget {
      await revealLocalURLInFinder(resolvedTarget)
      return
    }

    showNotice(
      L10n.string(
        "Local path is not accessible. Check that the folder or remote mount is available."
      ),
      style: .warning
    )
  }

}
