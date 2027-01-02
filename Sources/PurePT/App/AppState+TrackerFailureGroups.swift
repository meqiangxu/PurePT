import Foundation
import PurePTCore

extension AppState {
  // MARK: - Grouped Persistent Tracker Failures (#345)

  var isTrackerFailureGroupsSheetPresented: Bool {
    get { fleetBridge.isTrackerFailureGroupsSheetPresented }
    set { fleetBridge.isTrackerFailureGroupsSheetPresented = newValue }
  }

  var activeTrackerFailureSnapshot: TrackerFailureIncidentSnapshot {
    fleetBridge.activeTrackerFailureSnapshot
  }

  var activeTrackerCleanupPreview: TrackerCleanupRemovalPreview? {
    fleetBridge.activeTrackerCleanupPreview
  }

  var activeTrackerCleanupResult: TrackerCleanupRemovalResult? {
    fleetBridge.activeTrackerCleanupResult
  }

  var isTrackerCleanupRunning: Bool {
    fleetBridge.isTrackerCleanupRunning
  }

  /// Refreshes grouped persistent tracker failures for the active server without clearing others.
  @discardableResult
  func refreshTrackerFailureGroups(now: Date? = nil) -> TrackerFailureIncidentSnapshot {
    let referenceNow = now ?? nowProvider()
    let profile = selectedProfile
    let locale = L10n.currentLocale
    let inputs = torrents.map { torrent in
      TrackerFailureTaskInput(
        serverID: profile.id,
        serverName: profile.name,
        torrent: torrent,
        observedAt: referenceNow
      )
    }
    let snapshot = fleetBridge.trackerFailureTracker.recordObservation(
      inputs: inputs,
      observedServerIDs: [profile.id],
      dictionary: TrackerErrorDictionary.shared,
      locale: locale,
      now: referenceNow
    )
    fleetBridge.lastTrackerFailureProfileID = profile.id
    fleetBridge.lastTrackerFailureProfileName = profile.name
    fleetBridge.lastTrackerFailureConnectionEpoch = connectionEpoch
    fleetBridge.lastTrackerFailureLocale = locale
    fleetBridge.lastSkippedTrackerFailureObservedAt = nil
    fleetBridge.trackerFailureEvidenceDirty = false
    fleetBridge.trackerFailureRebuildCountForTesting += 1
    fleetBridge.activeTrackerFailureSnapshot = snapshot
    return snapshot
  }

  /// Refreshes tracker failure groups only when evidence, scope, locale, or sheet state changes.
  @discardableResult
  func refreshTrackerFailureGroupsIfNeeded(now: Date? = nil) -> TrackerFailureIncidentSnapshot {
    let referenceNow = now ?? nowProvider()
    let profile = selectedProfile
    let locale = L10n.currentLocale
    let scopeChanged =
      fleetBridge.lastTrackerFailureProfileID != profile.id
      || fleetBridge.lastTrackerFailureProfileName != profile.name
      || fleetBridge.lastTrackerFailureConnectionEpoch != connectionEpoch
      || fleetBridge.lastTrackerFailureLocale != locale
    if scopeChanged {
      fleetBridge.lastSkippedTrackerFailureObservedAt = nil
    }
    let needsRefresh =
      fleetBridge.trackerFailureEvidenceDirty
      || fleetBridge.isTrackerFailureGroupsSheetPresented
      || scopeChanged
    guard needsRefresh else {
      if let existing = fleetBridge.lastSkippedTrackerFailureObservedAt {
        if referenceNow > existing {
          fleetBridge.lastSkippedTrackerFailureObservedAt = referenceNow
        }
      } else {
        fleetBridge.lastSkippedTrackerFailureObservedAt = referenceNow
      }
      return fleetBridge.activeTrackerFailureSnapshot
    }
    return refreshTrackerFailureGroups(now: referenceNow)
  }

  /// Credits healthy-only announce updates and pre-failure skipped timestamps incrementally.
  func syncHealthyTrackerSuccessIfNeeded(
    previous: Torrent,
    current: Torrent,
    evidenceMatches: Bool
  ) {
    let profileID = selectedProfile.id
    guard fleetBridge.lastTrackerFailureProfileID == profileID,
      fleetBridge.lastTrackerFailureConnectionEpoch == connectionEpoch
    else {
      return
    }
    if !evidenceMatches, let skippedAt = fleetBridge.lastSkippedTrackerFailureObservedAt {
      fleetBridge.trackerFailureTracker.recordHealthyAnnounces(
        serverID: profileID,
        torrent: previous,
        observedAt: skippedAt,
        onlyMissingAnnounceTime: true
      )
    }
    guard previous.trackerStats.count == current.trackerStats.count else { return }
    for (left, right) in zip(previous.trackerStats, current.trackerStats) {
      if right.hasAnnounced && right.lastAnnounceSucceeded
        && right.lastAnnounceTime > 0
        && (left.lastAnnounceTime != right.lastAnnounceTime
          || !left.hasAnnounced
          || !left.lastAnnounceSucceeded)
      {
        fleetBridge.trackerFailureTracker.recordHealthyAnnounce(
          serverID: profileID,
          torrentID: current.id,
          primaryTrackerHost: current.primaryTrackerHost,
          stat: right,
          observedAt: Date(timeIntervalSince1970: right.lastAnnounceTime)
        )
      }
    }
  }

  /// Opens the grouped tracker failures sheet and refreshes current failure evidence.
  func openTrackerFailureGroupsSheet() {
    guard !isAnyModalSheetPresented || fleetBridge.isTrackerFailureGroupsSheetPresented else {
      return
    }
    refreshTrackerFailureGroups()
    fleetBridge.activeTrackerCleanupPreview = nil
    fleetBridge.activeTrackerCleanupResult = nil
    fleetBridge.activeTrackerCleanupArchiveValidation = nil
    fleetBridge.activeTrackerCleanupArchiveWasCancelled = false
    fleetBridge.isTrackerFailureGroupsSheetPresented = true
  }

  /// Dismisses the grouped tracker failures sheet when no cleanup execution is running.
  func dismissTrackerFailureGroupsSheet() {
    guard !fleetBridge.isTrackerCleanupRunning else { return }
    fleetBridge.isTrackerFailureGroupsSheetPresented = false
    fleetBridge.activeTrackerCleanupPreview = nil
    fleetBridge.activeTrackerCleanupResult = nil
    fleetBridge.activeTrackerCleanupArchiveValidation = nil
    fleetBridge.activeTrackerCleanupArchiveWasCancelled = false
  }

  /// Retries tasks in a failure group while reserving cooldowns atomically.
  func retryTrackerFailureGroup(_ group: TrackerFailureGroup) async {
    let epoch = connectionEpoch
    let profileID = selectedProfile.id
    guard group.serverID == profileID else {
      showNotice(
        L10n.string("Switch to the owning server to retry these tracker failures."),
        style: .info
      )
      return
    }
    let targets = group.tasks.compactMap { task in
      torrentsByID[task.torrentID]
    }
    guard !targets.isEmpty else { return }
    await performReservedTrackerRetry(
      serverID: profileID,
      epoch: epoch,
      targets: targets,
      emptyNotice: L10n.string("All selected tasks are currently in reannounce cooldown.")
    )
  }

  /// Retries a single failing task while reserving its cooldown atomically.
  func retrySingleTrackerFailure(serverID: UUID, torrentID: TorrentID) async {
    let epoch = connectionEpoch
    let profileID = selectedProfile.id
    guard serverID == profileID, let torrent = torrentsByID[torrentID] else {
      return
    }
    await performReservedTrackerRetry(
      serverID: profileID,
      epoch: epoch,
      targets: [torrent],
      emptyNotice: L10n.string("This task is currently in reannounce cooldown.")
    )
  }

  private func performReservedTrackerRetry(
    serverID: UUID,
    epoch: Int,
    targets: [Torrent],
    emptyNotice: String
  ) async {
    let now = nowProvider()
    let reservation: ReannounceBatchReservation
    do {
      reservation = try await fleetReannounceRateLimiter.reserveBatch(
        profileID: serverID,
        torrentIDs: targets.map(\.id),
        now: now
      )
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(detail, style: .warning)
      return
    }

    guard !reservation.allowed.isEmpty else {
      showNotice(emptyNotice, style: .info)
      return
    }

    guard epoch == connectionEpoch, selectedProfile.id == serverID else {
      await fleetReannounceRateLimiter.releaseReservation(reservation)
      return
    }

    let allowedSet = Set(reservation.allowed)
    let allowedTargets = targets.filter { allowedSet.contains($0.id) }
    guard !allowedTargets.isEmpty else {
      await fleetReannounceRateLimiter.releaseReservation(reservation)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch),
      epoch == connectionEpoch,
      selectedProfile.id == serverID
    else {
      await fleetReannounceRateLimiter.releaseReservation(reservation)
      return
    }

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.reannounceTorrents(ids: allowedTargets.map(\.id))
      }
      // Once RPC succeeded, commit reservation even if the user switched servers afterward.
      await fleetReannounceRateLimiter.commitReservation(
        reservation,
        now: nowProvider()
      )
    } catch {
      let classified = Self.classifyBatchOutcome(for: error)
      if classified.status == .unknown {
        await fleetReannounceRateLimiter.commitReservation(
          reservation,
          now: nowProvider()
        )
      } else {
        await fleetReannounceRateLimiter.releaseReservation(reservation)
      }
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(detail, style: .warning)
    }
  }

  /// Opens the existing batch tracker replacement sheet for eligible active-server tasks.
  func openTrackerReplacement(for group: TrackerFailureGroup) {
    guard group.serverID == selectedProfile.id else {
      showNotice(
        L10n.string("Switch to the owning server to replace tracker URLs."),
        style: .info
      )
      return
    }
    let targets = group.tasks.compactMap { torrentsByID[$0.torrentID] }
    guard !targets.isEmpty else { return }
    fleetBridge.isTrackerFailureGroupsSheetPresented = false
    openBatchTrackerReplaceSheet(for: targets)
  }

  /// Marks archive preparation as cancelled so cleanup review stops before any removal.
  func markTrackerCleanupArchiveCancelled() {
    fleetBridge.activeTrackerCleanupArchiveWasCancelled = true
  }

  /// Attaches or clears a verified offline archive generation for cleanup review.
  @discardableResult
  func applyTrackerCleanupArchiveValidation(
    _ validation: TaskArchiveOfflineValidation?,
    for group: TrackerFailureGroup
  ) async -> TrackerCleanupRemovalPreview {
    guard group.serverID == selectedProfile.id else {
      return await prepareTrackerCleanupRemovalPreview(for: group)
    }
    fleetBridge.activeTrackerCleanupArchiveValidation = validation
    if validation != nil {
      fleetBridge.activeTrackerCleanupArchiveWasCancelled = false
    }
    return await prepareTrackerCleanupRemovalPreview(
      for: group,
      archiveValidation: validation
    )
  }

  /// Builds a fresh task-only removal preview using H&R, collision, and archive coverage checks.
  @discardableResult
  func prepareTrackerCleanupRemovalPreview(
    for group: TrackerFailureGroup,
    archiveRecords: [TaskMetadataRecord] = [],
    verifiedEmbeddedSHAs: Set<String> = [],
    archiveValidation: TaskArchiveOfflineValidation? = nil,
    archiveWasCancelled: Bool = false
  ) async -> TrackerCleanupRemovalPreview {
    let effectiveValidation =
      archiveValidation ?? fleetBridge.activeTrackerCleanupArchiveValidation
    let effectiveRecords: [TaskMetadataRecord]
    let effectiveVerifiedSHAs: Set<String>
    if !archiveRecords.isEmpty || !verifiedEmbeddedSHAs.isEmpty {
      effectiveRecords = archiveRecords
      effectiveVerifiedSHAs = verifiedEmbeddedSHAs
    } else if let effectiveValidation {
      let inputs = verifiedArchiveCoverageInputs(from: effectiveValidation)
      effectiveRecords = inputs.records
      effectiveVerifiedSHAs = inputs.verifiedEmbeddedSHAs
    } else {
      effectiveRecords = []
      effectiveVerifiedSHAs = []
    }
    let effectiveArchiveCancelled =
      archiveWasCancelled || fleetBridge.activeTrackerCleanupArchiveWasCancelled
    syncFleetConnectionGenerations()
    let now = nowProvider()
    let epoch = connectionEpoch
    let profile = selectedProfile
    let effectiveProfile = effectiveConnectionProfile(for: profile)
    let token = effectiveProfile.fleetConnectionToken
    let generation = fleetConnectionGeneration(for: profile.id)
    let refreshed = refreshTrackerFailureGroups(now: now)
    let activeFailingKeys = Set(
      refreshed.groups
        .first(where: { $0.id == group.id })?
        .tasks
        .filter(\.isRemovalCandidateEligible)
        .map(\.id) ?? []
    )

    let previewIDCounts = Dictionary(torrents.map { ($0.id, 1) }, uniquingKeysWith: +)
    let candidateTorrents = group.tasks.compactMap { task -> Torrent? in
      guard task.serverID == profile.id,
        TrackerCleanupRemovalPolicy.hasCanonicalIdentity(task.torrentID),
        previewIDCounts[task.torrentID] == 1
      else {
        return nil
      }
      return torrentsByID[task.torrentID]
    }
    let fileFetchResult: CollisionFileFetchResult
    if connectionState.isConnected, !candidateTorrents.isEmpty {
      fileFetchResult = await fetchCandidateFilesForCollisionCheck(targets: candidateTorrents)
    } else if !candidateTorrents.isEmpty {
      fileFetchResult = CollisionFileFetchResult(
        filesByTorrentID: [:],
        status: .disconnected,
        requestedCandidateCount: candidateTorrents.count,
        truncatedSiblings: false
      )
    } else {
      fileFetchResult = CollisionFileFetchResult(
        filesByTorrentID: [:],
        status: .skippedNoCandidates,
        requestedCandidateCount: 0,
        truncatedSiblings: false
      )
    }
    let staleAfterFileFetch = epoch != connectionEpoch || selectedProfile.id != profile.id
    let collisionReportOpt: CrossSeedCollisionReport?
    if staleAfterFileFetch {
      collisionReportOpt = nil
    } else {
      collisionReportOpt = await detectCrossSeedCollisionsOffMainActor(
        for: candidateTorrents,
        extraFilesByTorrentID: fileFetchResult.filesByTorrentID
      )
    }
    let staleAfterCollision = epoch != connectionEpoch || selectedProfile.id != profile.id
    if staleAfterFileFetch || staleAfterCollision {
      return TrackerCleanupRemovalPreview(
        items: [],
        collisionProbeDidFail: true,
        preparedAt: now
      )
    }
    let collisionProbeDidFail = fileFetchResult.didFailClosed || collisionReportOpt == nil
    let collidingTargetIDs = Set(
      (collisionReportOpt?.collisions ?? []).flatMap(\.affectedTargetIDs)
    )

    let liveIDCountsAfterCollision = Dictionary(torrents.map { ($0.id, 1) }, uniquingKeysWith: +)
    let items: [TrackerCleanupRemovalItem] = group.tasks.map { task in
      let hasUniqueLiveIdentity =
        previewIDCounts[task.torrentID] == 1
        && liveIDCountsAfterCollision[task.torrentID] == 1
      let liveTorrent = task.serverID == profile.id ? torrentsByID[task.torrentID] : nil
      let isStillFailing = activeFailingKeys.contains(task.id)
      let hrVerified = isHitAndRunVerified(for: liveTorrent)
      let hrProtected = isHitAndRunProtected(for: liveTorrent)
      let coverage = TrackerCleanupRecoveryCoverage.evaluate(
        torrentID: task.torrentID,
        archiveRecords: effectiveRecords,
        verifiedEmbeddedSHAs: effectiveVerifiedSHAs
      )
      let skipReason = TrackerCleanupRemovalPolicy.evaluateSkipReason(
        task: task,
        liveTorrent: liveTorrent,
        expectedConnectionToken: token,
        liveConnectionToken: task.serverID == profile.id ? token : "",
        expectedGeneration: generation,
        liveGeneration: task.serverID == profile.id ? generation : generation &+ 1,
        isStillFailing: isStillFailing,
        hitAndRunProtected: hrProtected,
        hitAndRunVerified: hrVerified,
        isUserRetained: false,
        archiveWasCancelled: effectiveArchiveCancelled,
        hasUniqueLiveIdentity: hasUniqueLiveIdentity
      )

      return TrackerCleanupRemovalItem(
        serverID: task.serverID,
        serverName: task.serverName,
        connectionToken: token,
        connectionGeneration: generation,
        torrentID: task.torrentID,
        torrentName: task.torrentName,
        site: task.site,
        cause: task.cause,
        recoveryCoverage: coverage,
        hasSharedPayloadWarning: collidingTargetIDs.contains(task.torrentID),
        skipReason: skipReason
      )
    }

    let preview = TrackerCleanupRemovalPreview(
      items: items,
      collisionProbeDidFail: collisionProbeDidFail,
      preparedAt: now
    )
    fleetBridge.activeTrackerCleanupPreview = preview
    fleetBridge.activeTrackerCleanupResult = nil
    return preview
  }

  /// Executes task-only removal while keeping downloaded files and a single batch log record.
  @discardableResult
  func executeTrackerCleanupTaskOnlyRemoval(
    preview: TrackerCleanupRemovalPreview,
    retainedTaskIDs: Set<TrackerCleanupRemovalItem.ID> = [],
    confirmedTaskIDs: Set<TrackerCleanupRemovalItem.ID>? = nil,
    archiveWasCancelled: Bool = false
  ) async -> TrackerCleanupRemovalResult {
    // Freeze the exact IDs that were eligible and selected at confirmation time.
    let eligibleSelectedIDs = Set(
      preview.items.compactMap { item -> TrackerCleanupRemovalItem.ID? in
        guard item.canRemoveTaskOnly, !retainedTaskIDs.contains(item.id) else {
          return nil
        }
        return item.id
      }
    )
    let frozenSelectedIDs: Set<TrackerCleanupRemovalItem.ID>
    if let confirmedTaskIDs {
      frozenSelectedIDs = eligibleSelectedIDs.intersection(confirmedTaskIDs)
    } else {
      frozenSelectedIDs = eligibleSelectedIDs
    }

    // Cancelling archive creation must never advance to removal.
    let effectiveArchiveCancelled =
      archiveWasCancelled || fleetBridge.activeTrackerCleanupArchiveWasCancelled
    if effectiveArchiveCancelled {
      let outcomes = preview.items.map { item in
        TrackerCleanupItemOutcome(
          id: item.id,
          serverID: item.serverID,
          torrentID: item.torrentID,
          torrentName: item.torrentName,
          status: .skipped,
          skipReason: .archiveCancelled
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: true,
        outcomes: outcomes
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }

    guard !fleetBridge.isTrackerCleanupRunning else {
      return TrackerCleanupRemovalResult(wasCancelledBeforeRemoval: true, outcomes: [])
    }

    fleetBridge.isTrackerCleanupRunning = true
    defer { fleetBridge.isTrackerCleanupRunning = false }

    let epoch = connectionEpoch
    let profile = selectedProfile
    guard connectionState.isConnected else {
      let skipped = preview.items.map { item in
        TrackerCleanupItemOutcome(
          id: item.id,
          serverID: item.serverID,
          torrentID: item.torrentID,
          torrentName: item.torrentName,
          status: .skipped,
          skipReason: .rpcError(category: .serverUnavailable)
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: skipped
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }
    let refreshedOK = await performRefresh(
      forceSessionFetch: false,
      forceFullSync: true,
      isManual: false
    )
    guard refreshedOK, epoch == connectionEpoch, selectedProfile.id == profile.id else {
      let reason: TrackerCleanupSkipReason =
        (epoch != connectionEpoch || selectedProfile.id != profile.id)
        ? .serverChanged
        : .rpcError(category: .serverUnavailable)
      let skipped = preview.items.map { item in
        TrackerCleanupItemOutcome(
          id: item.id,
          serverID: item.serverID,
          torrentID: item.torrentID,
          torrentName: item.torrentName,
          status: .skipped,
          skipReason: reason
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: skipped
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }

    syncFleetConnectionGenerations()
    let preProbeRefreshGeneration = refreshGeneration
    let trackerEvidence = await refreshQBitTrackerEvidenceForCleanup(
      preview: preview,
      retainedTaskIDs: retainedTaskIDs,
      frozenSelectedIDs: frozenSelectedIDs,
      profileID: profile.id,
      epoch: epoch,
      expectedRefreshGeneration: preProbeRefreshGeneration
    )
    guard !trackerEvidence.serverChanged,
      epoch == connectionEpoch,
      selectedProfile.id == profile.id
    else {
      let skipped = preview.items.map { item in
        TrackerCleanupItemOutcome(
          id: item.id,
          serverID: item.serverID,
          torrentID: item.torrentID,
          torrentName: item.torrentName,
          status: .skipped,
          skipReason: .serverChanged
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: skipped
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }
    if trackerEvidence.staleRefresh || refreshGeneration != preProbeRefreshGeneration {
      let skipped = preview.items.map { item in
        TrackerCleanupItemOutcome(
          id: item.id,
          serverID: item.serverID,
          torrentID: item.torrentID,
          torrentName: item.torrentName,
          status: .skipped,
          skipReason: .rpcError(category: .staleTarget)
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: skipped
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }
    if !trackerEvidence.verifiedByID.isEmpty {
      let verifiedByID = trackerEvidence.verifiedByID
      refreshGeneration += 1
      torrents = torrents.map { verifiedByID[$0.id] ?? $0 }
    }
    let now = nowProvider()
    let refreshed = refreshTrackerFailureGroups(now: now)
    let effectiveProfile = effectiveConnectionProfile(for: profile)
    let liveToken = effectiveProfile.fleetConnectionToken
    let liveGeneration = fleetConnectionGeneration(for: profile.id)

    let stillEligibleKeys = Set(
      refreshed.groups.flatMap { group in
        group.tasks
          .filter(\.isRemovalCandidateEligible)
          .map(\.id)
      }
    )

    let liveIDCounts = Dictionary(torrents.map { ($0.id, 1) }, uniquingKeysWith: +)
    let previewItemIDCounts = Dictionary(
      preview.items
        .filter { $0.serverID == profile.id }
        .map { ($0.torrentID, 1) },
      uniquingKeysWith: +
    )
    var outcomes: [TrackerCleanupItemOutcome] = []
    var toRemove: [(item: TrackerCleanupRemovalItem, torrent: Torrent)] = []

    for item in preview.items {
      if let previewSkipReason = item.skipReason {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: item.id,
            serverID: item.serverID,
            torrentID: item.torrentID,
            torrentName: item.torrentName,
            status: .skipped,
            skipReason: previewSkipReason
          )
        )
        continue
      }
      let isRetained = retainedTaskIDs.contains(item.id) || !frozenSelectedIDs.contains(item.id)
      if isRetained {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: item.id,
            serverID: item.serverID,
            torrentID: item.torrentID,
            torrentName: item.torrentName,
            status: .skipped,
            skipReason: .userRetained
          )
        )
        continue
      }
      if let evidenceSkipReason = trackerEvidence.skipReasonsByID[item.id] {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: item.id,
            serverID: item.serverID,
            torrentID: item.torrentID,
            torrentName: item.torrentName,
            status: .skipped,
            skipReason: evidenceSkipReason
          )
        )
        continue
      }

      let hasUniqueLiveIdentity =
        liveIDCounts[item.torrentID] == 1 && previewItemIDCounts[item.torrentID] == 1
      let liveTorrent = item.serverID == profile.id ? torrentsByID[item.torrentID] : nil
      let hrVerified = isHitAndRunVerified(for: liveTorrent)
      let hrProtected = isHitAndRunProtected(for: liveTorrent)

      let exactTaskID = TrackerFailureTaskRecord.ID(
        serverID: item.serverID,
        torrentID: item.torrentID,
        site: item.site,
        cause: item.cause
      )
      let syntheticTask = TrackerFailureTaskRecord(
        serverID: item.serverID,
        serverName: item.serverName,
        torrentID: item.torrentID,
        torrentName: item.torrentName,
        site: item.site,
        cause: item.cause,
        firstObservedAt: preview.preparedAt,
        lastObservedAt: now,
        lastSucceededAt: nil,
        redactedEvidence: "",
        dictionaryEntryID: nil,
        hasHealthyTracker: false
      )

      let skipReason = TrackerCleanupRemovalPolicy.evaluateSkipReason(
        task: syntheticTask,
        liveTorrent: liveTorrent,
        expectedConnectionToken: item.connectionToken,
        liveConnectionToken: item.serverID == profile.id ? liveToken : "",
        expectedGeneration: item.connectionGeneration,
        liveGeneration: item.serverID == profile.id ? liveGeneration : liveGeneration &+ 1,
        isStillFailing: stillEligibleKeys.contains(exactTaskID),
        hitAndRunProtected: hrProtected,
        hitAndRunVerified: hrVerified,
        isUserRetained: false,
        archiveWasCancelled: effectiveArchiveCancelled,
        hasUniqueLiveIdentity: hasUniqueLiveIdentity
      )

      if let skipReason {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: item.id,
            serverID: item.serverID,
            torrentID: item.torrentID,
            torrentName: item.torrentName,
            status: .skipped,
            skipReason: skipReason
          )
        )
      } else if let liveTorrent {
        toRemove.append((item: item, torrent: liveTorrent))
      }
    }

    guard !toRemove.isEmpty else {
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: outcomes
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }

    // Record a single write-ahead #338 batch intent before dispatching bound task-only removal.
    let batchItems = toRemove.map { entry in
      BatchOperationItem(
        torrentID: entry.torrent.id,
        torrentIdentityKey: entry.torrent.stableIdentityKey,
        status: .requested,
        wasLocalDataDeletionRequested: false,
        updatedAt: now
      )
    }
    guard
      let batchRecord = recordBatchIntent(
        profile: profile,
        kind: .removal,
        items: batchItems
      )
    else {
      for entry in toRemove {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: entry.item.id,
            serverID: entry.item.serverID,
            torrentID: entry.item.torrentID,
            torrentName: entry.item.torrentName,
            status: .failed,
            skipReason: .loggingFailed
          )
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: outcomes
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }

    let ids = toRemove.map(\.torrent.id)
    let idSet = Set(ids)
    guard await syncClientProfileIfNeeded(for: epoch),
      epoch == connectionEpoch,
      selectedProfile.id == profile.id
    else {
      let updates = Self.uniformBatchItemUpdates(
        for: batchRecord,
        status: .skipped,
        failureCategory: .profileChanged
      )
      updateBatchItems(recordID: batchRecord.id, updates: updates)
      for entry in toRemove {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: entry.item.id,
            serverID: entry.item.serverID,
            torrentID: entry.item.torrentID,
            torrentName: entry.item.torrentName,
            status: .skipped,
            skipReason: .serverChanged
          )
        )
      }
      let result = TrackerCleanupRemovalResult(
        wasCancelledBeforeRemoval: false,
        outcomes: outcomes
      )
      fleetBridge.activeTrackerCleanupResult = result
      return result
    }
    do {
      // Always retain downloaded files and avoid double batch logging via removeTorrents.
      try await withBoundClient(for: epoch) { client in
        try await client.removeTorrents(ids: ids, deleteLocalData: false)
      }
      let updates = Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
      updateBatchItems(recordID: batchRecord.id, updates: updates)
      for entry in toRemove {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: entry.item.id,
            serverID: entry.item.serverID,
            torrentID: entry.item.torrentID,
            torrentName: entry.item.torrentName,
            status: .confirmed
          )
        )
      }
      if epoch == connectionEpoch, selectedProfile.id == profile.id {
        refreshGeneration += 1
        torrents.removeAll { idSet.contains($0.id) }
        notificationTracker.removeTorrents(toRemove.map(\.torrent))
        pushEventTracker.removeTorrents(toRemove.map(\.torrent))
        selectedTorrentIDs.subtract(idSet)
        refreshTrackerFailureGroups(now: nowProvider())
      }
    } catch {
      let classified = Self.classifyBatchOutcome(for: error)
      let updates = Self.uniformBatchItemUpdates(
        for: batchRecord,
        status: classified.status,
        failureCategory: classified.failureCategory
      )
      updateBatchItems(recordID: batchRecord.id, updates: updates)
      for entry in toRemove {
        outcomes.append(
          TrackerCleanupItemOutcome(
            id: entry.item.id,
            serverID: entry.item.serverID,
            torrentID: entry.item.torrentID,
            torrentName: entry.item.torrentName,
            status: classified.status,
            skipReason: .rpcError(category: classified.failureCategory)
          )
        )
      }
    }

    let result = TrackerCleanupRemovalResult(
      wasCancelledBeforeRemoval: false,
      outcomes: outcomes
    )
    fleetBridge.activeTrackerCleanupResult = result
    return result
  }

  private struct TrackerEvidenceRefreshResult {
    var verifiedByID: [TorrentID: Torrent] = [:]
    var skipReasonsByID: [TrackerCleanupRemovalItem.ID: TrackerCleanupSkipReason] = [:]
    var serverChanged = false
    var staleRefresh = false
  }

  /// Fetches fresh, complete per-target tracker responses for qBittorrent cleanup candidates.
  private func refreshQBitTrackerEvidenceForCleanup(
    preview: TrackerCleanupRemovalPreview,
    retainedTaskIDs: Set<TrackerCleanupRemovalItem.ID>,
    frozenSelectedIDs: Set<TrackerCleanupRemovalItem.ID>,
    profileID: UUID,
    epoch: Int,
    expectedRefreshGeneration: UInt64
  ) async -> TrackerEvidenceRefreshResult {
    guard client.engineKind == .qbittorrent else {
      return TrackerEvidenceRefreshResult()
    }
    let candidates = preview.items.compactMap {
      item -> (item: TrackerCleanupRemovalItem, torrent: Torrent)? in
      guard item.skipReason == nil,
        !retainedTaskIDs.contains(item.id),
        frozenSelectedIDs.contains(item.id),
        item.serverID == profileID,
        TrackerCleanupRemovalPolicy.hasCanonicalIdentity(item.torrentID),
        let liveTorrent = torrentsByID[item.torrentID]
      else {
        return nil
      }
      return (item: item, torrent: liveTorrent)
    }
    guard !candidates.isEmpty else {
      return TrackerEvidenceRefreshResult()
    }
    guard await syncClientProfileIfNeeded(for: epoch),
      epoch == connectionEpoch,
      selectedProfile.id == profileID
    else {
      return TrackerEvidenceRefreshResult(serverChanged: true)
    }
    guard refreshGeneration == expectedRefreshGeneration else {
      return TrackerEvidenceRefreshResult(staleRefresh: true)
    }

    var result = TrackerEvidenceRefreshResult()
    for candidate in candidates {
      guard epoch == connectionEpoch, selectedProfile.id == profileID else {
        return TrackerEvidenceRefreshResult(serverChanged: true)
      }
      guard refreshGeneration == expectedRefreshGeneration else {
        return TrackerEvidenceRefreshResult(staleRefresh: true)
      }
      do {
        let verified = try await withBoundClient(for: epoch) { boundClient in
          try await DaemonSafetyOperations.loadFreshTorrentsWithTrackers(
            [candidate.torrent],
            using: boundClient,
            includePaused: true
          )
        }
        guard epoch == connectionEpoch, selectedProfile.id == profileID else {
          return TrackerEvidenceRefreshResult(serverChanged: true)
        }
        guard refreshGeneration == expectedRefreshGeneration else {
          return TrackerEvidenceRefreshResult(staleRefresh: true)
        }
        if let fresh = verified.first, verified.count == 1, fresh.id == candidate.torrent.id {
          result.verifiedByID[fresh.id] = fresh
        } else {
          result.skipReasonsByID[candidate.item.id] = .rpcError(category: .unverifiedTarget)
        }
      } catch TransmissionRPCError.profileChanged {
        return TrackerEvidenceRefreshResult(serverChanged: true)
      } catch {
        if epoch != connectionEpoch || selectedProfile.id != profileID {
          return TrackerEvidenceRefreshResult(serverChanged: true)
        }
        if refreshGeneration != expectedRefreshGeneration {
          return TrackerEvidenceRefreshResult(staleRefresh: true)
        }
        let classified = Self.classifyBatchOutcome(for: error)
        result.skipReasonsByID[candidate.item.id] = .rpcError(
          category: classified.failureCategory
        )
      }
    }
    return result
  }

  private func isHitAndRunVerified(for torrent: Torrent?) -> Bool {
    guard let torrent else { return false }
    return FleetBatchExecutor.hasSufficientHitAndRunEvidence(
      for: torrent,
      policy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      trackerProfilesUnreadable: trackerProfilesUnreadable,
      hasActiveTrackerOverrides: hasActiveTrackerOverrides
    )
  }

  private func isHitAndRunProtected(for torrent: Torrent?) -> Bool {
    guard let torrent else { return false }
    let eval =
      hitAndRunEvaluationsByID[torrent.id]
      ?? hitAndRunPolicy.evaluate(
        for: torrent,
        trackerProfiles: trackerProfiles
      )
    return eval.requiresRemovalWarning
  }
}
