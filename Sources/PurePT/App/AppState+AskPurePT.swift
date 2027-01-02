import Foundation
import PurePTCore
import PurePTFoundationModels

extension AppState {
  // MARK: - Ask PurePT Mac (#397)

  /// Opens the Ask PurePT sheet when no other modal sheet is active.
  func openAskPurePTSheet() {
    guard !isAnyModalSheetPresented || isAskPurePTSheetPresented else { return }
    askPurePT.refreshModelAvailability()
    askPurePT.syncLiveAuthorization()
    isAskPurePTSheetPresented = true
  }

  /// Toggles the Ask PurePT sheet from keyboard shortcuts or menus.
  func toggleAskPurePTSheet() {
    if isAskPurePTSheetPresented {
      dismissAskPurePTSheet()
    } else {
      openAskPurePTSheet()
    }
  }

  /// Dismisses the Ask PurePT sheet and cancels any in-flight query.
  func dismissAskPurePTSheet() {
    askPurePT.cancelActiveQuery()
    isAskPurePTSheetPresented = false
  }

  /// Captures the current main-window navigation state for back navigation.
  func captureAskPurePTNavigationSnapshot() -> AskPurePTNavigationSnapshot {
    AskPurePTNavigationSnapshot(
      selectedProfileID: selectedProfileID,
      sidebarFilter: sidebarFilter,
      searchQuery: searchQuery,
      torrentViewMode: torrentViewMode,
      selectedTorrentIDs: selectedTorrentIDs,
      lastInspectedTorrentID: lastInspectedTorrentID,
      isInspectorPresented: isInspectorPresented,
      isFleetOverviewActive: isFleetOverviewActive,
      hitAndRunForecastFilterBucket: hitAndRunForecastFilterBucket,
      hitAndRunForecastFilterIDs: hitAndRunForecastFilterIDs
    )
  }

  /// Opens a single linked task or server target using local opaque reference resolution.
  @discardableResult
  func openAskPurePTLink(_ target: AskPurePTLinkedTarget) async -> Bool {
    if target.destination == .serverOverview || target.destination == .liveStatus {
      do {
        let serverID = try await askPurePT.resolveServerReference(target.opaqueRef)
        guard profilesByID[serverID] != nil || profiles.contains(where: { $0.id == serverID })
        else {
          askPurePT.statusNotice = L10n.string(
            "This server is no longer available in your configured profiles."
          )
          return false
        }
        isAskPurePTSheetPresented = false
        pendingAskPurePTNavigation = nil
        selectProfile(serverID)
        return true
      } catch {
        askPurePT.statusNotice = SensitiveTextRedactor.redactSensitiveText(
          error.localizedDescription
        )
        return false
      }
    }

    do {
      let resolved = try await askPurePT.resolveTaskReference(target.opaqueRef)
      guard let rawTorrentID = resolved.torrentID,
        let torrentID = TorrentID(validating: rawTorrentID)
      else {
        askPurePT.statusNotice = L10n.string(
          "This task reference could not be mapped to a valid identifier."
        )
        return false
      }

      if resolved.serverID != selectedProfileID {
        guard
          profilesByID[resolved.serverID] != nil
            || profiles.contains(where: { $0.id == resolved.serverID })
        else {
          askPurePT.statusNotice = L10n.string(
            "The server owning this task is no longer available."
          )
          return false
        }
        let snapshot = captureAskPurePTNavigationSnapshot()
        isAskPurePTSheetPresented = false
        selectProfile(resolved.serverID)
        // Queue post-sync inspection bound to the new server's connection epoch.
        pendingAskPurePTNavigation = .inspectTask(
          serverID: resolved.serverID,
          torrentID: torrentID,
          title: SensitiveTextRedactor.redactSensitiveText(target.displayTitle),
          connectionEpoch: connectionEpoch,
          previousSnapshot: snapshot
        )
        consumePendingAskPurePTNavigationIfReady()
        return true
      }

      // Never select a different row if the task moved or disappeared.
      guard torrentsByID[torrentID] != nil else {
        let message = L10n.string(
          "This task is no longer available on this server. No other task was selected."
        )
        askPurePT.statusNotice = message
        showNotice(message, style: .warning)
        return false
      }

      let snapshot = captureAskPurePTNavigationSnapshot()
      isAskPurePTSheetPresented = false
      pendingAskPurePTNavigation = nil
      applyAskPurePTInspectorJump(
        torrentID: torrentID,
        title: target.displayTitle,
        observedAt: nil,
        previousSnapshot: snapshot
      )
      return true
    } catch {
      let message = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      askPurePT.statusNotice = message
      showNotice(message, style: .warning)
      return false
    }
  }

  /// Opens the native compact table filtered to exact locally resolved task IDs.
  @discardableResult
  func openAskPurePTFilteredTable(for turn: AskPurePTTurn) async -> Bool {
    let candidates = turn.taskTargets
    guard !candidates.isEmpty else {
      askPurePT.statusNotice = L10n.string("No linked tasks are available to filter.")
      return false
    }

    var idsByServer: [UUID: Set<TorrentID>] = [:]
    var serverNames: [UUID: String] = [:]
    for target in candidates {
      guard let resolved = try? await askPurePT.resolveTaskReference(target.opaqueRef),
        let rawID = resolved.torrentID,
        let torrentID = TorrentID(validating: rawID)
      else {
        continue
      }
      idsByServer[resolved.serverID, default: []].insert(torrentID)
      serverNames[resolved.serverID] = target.serverName
    }

    guard !idsByServer.isEmpty else {
      let message = L10n.string(
        "Referenced tasks could not be resolved. No other tasks were selected."
      )
      askPurePT.statusNotice = message
      showNotice(message, style: .warning)
      return false
    }

    let targetServerID: UUID
    if idsByServer[selectedProfileID] != nil {
      targetServerID = selectedProfileID
    } else if let soleServer = idsByServer.keys.first, idsByServer.count == 1 {
      targetServerID = soleServer
    } else if let firstAvailable = idsByServer.keys
      .sorted(by: { $0.uuidString < $1.uuidString })
      .first(where: { serverID in
        profilesByID[serverID] != nil || profiles.contains(where: { $0.id == serverID })
      })
    {
      targetServerID = firstAvailable
    } else {
      let message = L10n.string(
        "None of the matched tasks are currently available on this server. "
          + "No other tasks were selected."
      )
      askPurePT.statusNotice = message
      showNotice(message, style: .warning)
      return false
    }

    let excludedEntries =
      idsByServer
      .filter { $0.key != targetServerID }
      .sorted { $0.key.uuidString < $1.key.uuidString }
      .map { serverID, ids in
        let rawName = serverNames[serverID] ?? L10n.string("Unavailable Server")
        let safeName = SensitiveTextRedactor.redactSensitiveText(rawName)
        return "\(safeName) (\(ids.count))"
      }
    let excludedNotice: String? =
      excludedEntries.isEmpty
      ? nil
      : L10n.format(
        "Showing current server only; excluded: %@",
        excludedEntries.joined(separator: ", ")
      )

    let targetIDs = idsByServer[targetServerID] ?? []
    let safeTitle = SensitiveTextRedactor.redactSensitiveText(turn.question)

    if targetServerID != selectedProfileID {
      guard
        profilesByID[targetServerID] != nil
          || profiles.contains(where: { $0.id == targetServerID })
      else {
        let message = L10n.string("The server owning this task is no longer available.")
        askPurePT.statusNotice = message
        showNotice(message, style: .warning)
        return false
      }
      let snapshot = captureAskPurePTNavigationSnapshot()
      isAskPurePTSheetPresented = false
      selectProfile(targetServerID)
      pendingAskPurePTNavigation = .filteredTable(
        serverID: targetServerID,
        torrentIDs: targetIDs,
        title: safeTitle,
        observedAt: turn.observedAt,
        excludedNotice: excludedNotice,
        connectionEpoch: connectionEpoch,
        previousSnapshot: snapshot
      )
      consumePendingAskPurePTNavigationIfReady()
      return true
    }

    let liveMatchedIDs = targetIDs.filter { torrentsByID[$0] != nil }
    guard !liveMatchedIDs.isEmpty else {
      let message = L10n.string(
        "None of the matched tasks are currently available on this server. "
          + "No other tasks were selected."
      )
      askPurePT.statusNotice = message
      showNotice(message, style: .warning)
      return false
    }

    let snapshot = captureAskPurePTNavigationSnapshot()
    isAskPurePTSheetPresented = false
    pendingAskPurePTNavigation = nil
    applyAskPurePTFilteredTable(
      serverID: targetServerID,
      torrentIDs: liveMatchedIDs,
      title: safeTitle,
      observedAt: turn.observedAt,
      excludedNotice: excludedNotice,
      previousSnapshot: snapshot
    )
    return true
  }

  /// Restores the main-window view saved before jumping from Ask PurePT.
  func restorePreviousViewFromAskPurePT() {
    guard let state = askPurePTFilterState else { return }
    let snapshot = state.previousSnapshot
    askPurePTFilterState = nil

    if snapshot.selectedProfileID != selectedProfileID {
      guard
        profilesByID[snapshot.selectedProfileID] != nil
          || profiles.contains(where: { $0.id == snapshot.selectedProfileID })
      else {
        applyRestoredAskPurePTSnapshot(snapshot, restoreSelection: false)
        return
      }
      selectProfile(snapshot.selectedProfileID)
      pendingAskPurePTNavigation = .restoreSnapshot(
        snapshot,
        connectionEpoch: connectionEpoch
      )
      consumePendingAskPurePTNavigationIfReady()
      return
    }

    pendingAskPurePTNavigation = nil
    applyRestoredAskPurePTSnapshot(snapshot, restoreSelection: true)
  }

  /// Completes a deferred cross-server Ask PurePT jump or restore after sync finishes.
  func consumePendingAskPurePTNavigationIfReady() {
    guard let pending = pendingAskPurePTNavigation else { return }
    guard pending.serverID == selectedProfileID,
      pending.connectionEpoch == connectionEpoch
    else {
      pendingAskPurePTNavigation = nil
      return
    }
    guard hasCompletedFullTorrentSync || !torrents.isEmpty else {
      return
    }
    pendingAskPurePTNavigation = nil

    switch pending {
    case .inspectTask(_, let torrentID, let title, _, let snapshot):
      guard torrentsByID[torrentID] != nil else {
        let message = L10n.string(
          "This task is no longer available on this server. No other task was selected."
        )
        askPurePT.statusNotice = message
        showNotice(message, style: .warning)
        return
      }
      applyAskPurePTInspectorJump(
        torrentID: torrentID,
        title: title,
        observedAt: nil,
        previousSnapshot: snapshot
      )

    case .filteredTable(
      let serverID,
      let torrentIDs,
      let title,
      let observedAt,
      let excludedNotice,
      _,
      let snapshot
    ):
      let liveMatchedIDs = torrentIDs.filter { torrentsByID[$0] != nil }
      guard !liveMatchedIDs.isEmpty else {
        let message = L10n.string(
          "None of the matched tasks are currently available on this server. "
            + "No other tasks were selected."
        )
        askPurePT.statusNotice = message
        showNotice(message, style: .warning)
        return
      }
      applyAskPurePTFilteredTable(
        serverID: serverID,
        torrentIDs: liveMatchedIDs,
        title: title,
        observedAt: observedAt,
        excludedNotice: excludedNotice,
        previousSnapshot: snapshot
      )

    case .restoreSnapshot(let snapshot, _):
      applyRestoredAskPurePTSnapshot(snapshot, restoreSelection: true)
    }
  }

  /// Clears any active Ask PurePT filtered table state without navigating back.
  func clearAskPurePTFilter() {
    guard askPurePTFilterState != nil else { return }
    askPurePTFilterState = nil
    invalidateFilteredTorrentsCache()
    syncSelectionAndFilterSummaryCaches()
    updateFrozenSortOrder(forceRecompute: true)
    clearKeyboardScrollTargetIfHidden()
    reconcileInspectedSelection()
  }

  /// Opens the Grouped Tracker Failures review sheet after Ask PurePT finishes dismissing.
  func openTrackerFailureGroupsFromAskPurePT() {
    if isAskPurePTSheetPresented {
      pendingMainWindowSheet = .trackerFailureGroups
      dismissAskPurePTSheet()
    } else {
      openTrackerFailureGroupsSheet()
    }
  }

  /// Opens the Hit & Run Forecast review sheet after Ask PurePT finishes dismissing.
  func openHitAndRunForecastFromAskPurePT() {
    if isAskPurePTSheetPresented {
      pendingMainWindowSheet = .hitAndRunForecast
      dismissAskPurePTSheet()
    } else {
      openHitAndRunForecastSheet()
    }
  }

  private func applyAskPurePTFilteredTable(
    serverID: UUID,
    torrentIDs: Set<TorrentID>,
    title: String,
    observedAt: Date?,
    excludedNotice: String?,
    previousSnapshot: AskPurePTNavigationSnapshot
  ) {
    isFleetOverviewActive = false
    isApplyingAskPurePTFilter = true
    defer { isApplyingAskPurePTFilter = false }

    if !searchQuery.isEmpty {
      searchQuery = ""
    }
    hitAndRunForecastFilterBucket = nil
    hitAndRunForecastFilterIDs = nil
    askPurePTFilterState = AskPurePTFilterState(
      title: title,
      serverID: serverID,
      torrentIDs: torrentIDs,
      observedAt: observedAt,
      previousSnapshot: previousSnapshot
    )
    torrentViewMode = .compactTable
    sidebarFilter = .status(.all)
    invalidateFilteredTorrentsCache()
    syncSelectionAndFilterSummaryCaches()
    updateFrozenSortOrder(forceRecompute: true)
    clearKeyboardScrollTargetIfHidden()
    reconcileInspectedSelection()
    if let excludedNotice {
      showNotice(excludedNotice, style: .info)
    }
  }

  private func applyRestoredAskPurePTSnapshot(
    _ snapshot: AskPurePTNavigationSnapshot,
    restoreSelection: Bool
  ) {
    isApplyingAskPurePTFilter = true
    defer { isApplyingAskPurePTFilter = false }

    isFleetOverviewActive = snapshot.isFleetOverviewActive
    torrentViewMode = snapshot.torrentViewMode
    searchQuery = snapshot.searchQuery
    hitAndRunForecastFilterBucket = snapshot.hitAndRunForecastFilterBucket
    hitAndRunForecastFilterIDs = snapshot.hitAndRunForecastFilterIDs
    sidebarFilter = snapshot.sidebarFilter
    invalidateFilteredTorrentsCache()
    syncSelectionAndFilterSummaryCaches()
    updateFrozenSortOrder(forceRecompute: true)

    if restoreSelection {
      let validSelection = snapshot.selectedTorrentIDs.filter { torrentsByID[$0] != nil }
      selectedTorrentIDs = validSelection
      if let inspected = snapshot.lastInspectedTorrentID, torrentsByID[inspected] != nil {
        lastInspectedTorrentID = inspected
        isInspectorPresented = snapshot.isInspectorPresented
      } else {
        isInspectorPresented = false
      }
    } else {
      selectedTorrentIDs = []
      isInspectorPresented = false
    }
    clearKeyboardScrollTargetIfHidden()
    reconcileInspectedSelection()
  }

  private func applyAskPurePTInspectorJump(
    torrentID: TorrentID,
    title: String,
    observedAt: Date?,
    previousSnapshot: AskPurePTNavigationSnapshot
  ) {
    isFleetOverviewActive = false
    isApplyingAskPurePTFilter = true
    defer { isApplyingAskPurePTFilter = false }
    askPurePTFilterState = AskPurePTFilterState(
      title: SensitiveTextRedactor.redactSensitiveText(title),
      serverID: selectedProfileID,
      torrentIDs: [torrentID],
      observedAt: observedAt,
      previousSnapshot: previousSnapshot
    )
    if !searchQuery.isEmpty {
      searchQuery = ""
    }
    hitAndRunForecastFilterBucket = nil
    hitAndRunForecastFilterIDs = nil
    sidebarFilter = .status(.all)
    invalidateFilteredTorrentsCache()
    syncSelectionAndFilterSummaryCaches()
    updateFrozenSortOrder(forceRecompute: true)
    selectedTorrentIDs = [torrentID]
    lastInspectedTorrentID = torrentID
    lastInspectedTorrentIdentityKey = torrentsByID[torrentID]?.stableIdentityKey
    isInspectorPresented = true
  }
}
