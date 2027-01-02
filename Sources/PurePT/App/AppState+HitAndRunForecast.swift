import Foundation
import PurePTCore

extension AppState {
  /// Builds the current local Hit & Run forecast snapshot across active and monitored servers.
  func buildHitAndRunForecastSnapshot(
    now: Date? = nil,
    calendar: Calendar = .autoupdatingCurrent,
    stalenessThreshold: TimeInterval = HitAndRunForecastPlanner.defaultStalenessThreshold
  ) -> HitAndRunForecastSnapshot {
    let referenceNow = now ?? nowProvider()
    let profile = selectedProfile
    let observedAt = lastSuccessfulSyncAt
    let isStale = !connectionState.isConnected || observedAt == nil

    let reclaimableByID = verifiedReclaimableBytesByTorrentID(for: profile.id)
    var inputs: [HitAndRunForecastTaskInput] = torrents.map { torrent in
      HitAndRunForecastTaskInput(
        torrent: torrent,
        serverID: profile.id,
        serverName: profile.name,
        observedAt: observedAt,
        isTelemetryStale: isStale,
        reclaimableBytes: reclaimableByID[torrent.id]
      )
    }

    var activeSnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      precomputedEvaluations: torrentsByID.count == torrents.count
        ? hitAndRunEvaluationsByID : nil,
      now: referenceNow,
      calendar: calendar,
      stalenessThreshold: stalenessThreshold
    )

    let backgroundInputs = backgroundServerForecastInputs(excluding: profile.id)
    guard !backgroundInputs.isEmpty else {
      return activeSnapshot
    }

    inputs.append(contentsOf: backgroundInputs)
    let backgroundSnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: backgroundInputs,
      policy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      now: referenceNow,
      calendar: calendar,
      stalenessThreshold: stalenessThreshold
    )

    // Merge active (precomputed) and background snapshots without recomputing active evaluations.
    let mergedGroups = HitAndRunForecastBucket.allCases.map { bucket in
      let activeItems = activeSnapshot.group(for: bucket)?.items ?? []
      let backgroundItems = backgroundSnapshot.group(for: bucket)?.items ?? []
      let combined = (activeItems + backgroundItems).sorted { lhs, rhs in
        switch (lhs.projectedDate, rhs.projectedDate) {
        case (let lhsDate?, let rhsDate?) where lhsDate != rhsDate:
          return lhsDate < rhsDate
        case (.some, .none):
          return true
        case (.none, .some):
          return false
        default:
          break
        }
        if lhs.remainingSeedSeconds != rhs.remainingSeedSeconds {
          return lhs.remainingSeedSeconds < rhs.remainingSeedSeconds
        }
        let nameOrder = lhs.torrentName.localizedCaseInsensitiveCompare(rhs.torrentName)
        if nameOrder != .orderedSame {
          return nameOrder == .orderedAscending
        }
        return lhs.id < rhs.id
      }
      return HitAndRunForecastGroup(bucket: bucket, items: combined)
    }

    activeSnapshot = HitAndRunForecastSnapshot(
      generatedAt: referenceNow,
      timeZoneIdentifier: calendar.timeZone.identifier,
      isPolicyEnabled: hitAndRunPolicy.isEnabled,
      stalenessThreshold: activeSnapshot.stalenessThreshold,
      groups: mergedGroups
    )
    return activeSnapshot
  }

  /// Opens the local Hit & Run forecast sheet when no other modal sheet is active.
  func openHitAndRunForecastSheet() {
    guard !isAnyModalSheetPresented || isHitAndRunForecastPresented else { return }
    isHitAndRunForecastPresented = true
  }

  /// Dismisses the local Hit & Run forecast sheet.
  func dismissHitAndRunForecastSheet() {
    isHitAndRunForecastPresented = false
  }

  /// Filters the main torrent list to tasks belonging to the requested forecast bucket.
  func applyHitAndRunForecastFilter(
    for bucket: HitAndRunForecastBucket,
    snapshot: HitAndRunForecastSnapshot? = nil
  ) {
    let current = snapshot ?? buildHitAndRunForecastSnapshot()
    let ids = current.filteredTorrentIDs(for: bucket, serverID: selectedProfile.id)
    isHitAndRunForecastPresented = false
    isFleetOverviewActive = false
    isApplyingHitAndRunForecastFilter = true
    defer { isApplyingHitAndRunForecastFilter = false }
    if !searchQuery.isEmpty {
      searchQuery = ""
    }
    hitAndRunForecastFilterBucket = bucket
    hitAndRunForecastFilterIDs = ids
    sidebarFilter = .status(.all)
    invalidateFilteredTorrentsCache()
    syncSelectionAndFilterSummaryCaches()
    updateFrozenSortOrder(forceRecompute: true)
    clearKeyboardScrollTargetIfHidden()
    reconcileInspectedSelection()
  }

  /// Clears any active Hit & Run forecast group filter on the torrent list.
  func clearHitAndRunForecastFilter() {
    guard hitAndRunForecastFilterBucket != nil || hitAndRunForecastFilterIDs != nil else {
      return
    }
    hitAndRunForecastFilterBucket = nil
    hitAndRunForecastFilterIDs = nil
    invalidateFilteredTorrentsCache()
    syncSelectionAndFilterSummaryCaches()
    updateFrozenSortOrder(forceRecompute: true)
    clearKeyboardScrollTargetIfHidden()
    reconcileInspectedSelection()
  }

  func verifiedReclaimableBytesByTorrentID(for profileID: UUID) -> [TorrentID: Int64] {
    guard let cached = cachedReclaimReport,
      cached.key.profileID == profileID,
      cached.key.connectionEpoch == connectionEpoch,
      cached.key.payloadGroupingRevision == payloadGroupingRevision,
      cached.key.hitAndRunPolicy == hitAndRunPolicy,
      cached.key.reclaimInputsRevision == reclaimInputsRevision
    else {
      return [:]
    }

    // Build payload-group member counts so cross-seed siblings sharing data remain unverified.
    var sharedMemberIDs: Set<TorrentID> = []
    for members in cached.report.payloadGroupFootprints.values where members.count > 1 {
      sharedMemberIDs.formUnion(members.keys)
    }

    var map: [TorrentID: Int64] = [:]
    map.reserveCapacity(cached.report.lockedHitAndRun.count)
    for locked in cached.report.lockedHitAndRun {
      if sharedMemberIDs.contains(locked.id) {
        continue
      }
      map[locked.id] = max(0, locked.reclaimableBytes)
    }
    return map
  }

  private func backgroundServerForecastInputs(
    excluding activeProfileID: UUID
  ) -> [HitAndRunForecastTaskInput] {
    var results: [HitAndRunForecastTaskInput] = []
    for profile in profiles where profile.id != activeProfileID && profile.fleetMonitoringEnabled {
      guard let snapshot = backgroundFleetSnapshots[profile.id] else { continue }
      let isServerStale = !snapshot.isConnected || snapshot.lastUpdatedAt == nil
      for summary in snapshot.torrentSummaries {
        let fleetState = FleetHitAndRunEvaluator.evaluate(
          summary: summary,
          policy: hitAndRunPolicy,
          trackerProfiles: trackerProfiles
        )
        guard fleetState != .notApplicable && fleetState != .satisfied else {
          continue
        }
        let hasMissingForecastMetrics =
          summary.secondsSeeding == nil || summary.uploadRatio == nil
        let proxy = makeTorrentProxy(from: summary)
        results.append(
          HitAndRunForecastTaskInput(
            torrent: proxy,
            serverID: profile.id,
            serverName: profile.name,
            observedAt: snapshot.lastUpdatedAt,
            isTelemetryStale: isServerStale,
            hasUnavailableSnapshot: fleetState == .unknown || hasMissingForecastMetrics,
            reclaimableBytes: nil
          )
        )
      }
    }
    return results
  }

  private func makeTorrentProxy(from summary: FleetTorrentSummary) -> Torrent {
    let trackers = summary.allTrackerHosts.enumerated().map { index, host in
      TrackerStat(id: index, announce: "", host: host)
    }
    let ratio = summary.uploadRatio ?? 0
    let isComplete = summary.isCompleted ?? (summary.percentDone >= 1.0)
    let leftUntilDone: Int64 = isComplete ? 0 : max(1, summary.totalSize)
    let downloadedEver: Int64 =
      isComplete ? max(0, summary.totalSize) : max(0, summary.totalSize / 2)
    return Torrent(
      id: summary.id,
      transmissionID: summary.transmissionID,
      name: summary.name,
      status: summary.status,
      percentDone: summary.percentDone,
      totalSize: summary.totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: summary.rateDownload,
      rateUpload: summary.rateUpload,
      uploadRatio: ratio,
      uploadedEver: summary.uploadedEver ?? 0,
      downloadedEver: downloadedEver,
      eta: -1,
      error: summary.hasError ? 1 : 0,
      errorString: summary.redactedErrorMessage ?? "",
      downloadDir: summary.downloadDir ?? "",
      addedDate: summary.addedDate ?? 0,
      trackerStats: trackers,
      labels: summary.labels,
      category: summary.category,
      isPrivate: summary.isPrivate ?? false,
      isPrivateUnknown: summary.isPrivate == nil,
      secondsSeeding: summary.secondsSeeding ?? 0
    )
  }
}
