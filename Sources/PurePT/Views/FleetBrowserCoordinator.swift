import Foundation
import Observation
import PurePTCore

/// Request key identifying when the cross-server browser dataset must be rebuilt.
struct FleetBrowserDatasetKey: Equatable, Sendable {
  let browserRevision: UInt64
  let searchRevision: UInt64
  let localeIdentifier: String
  let hitAndRunPolicy: HitAndRunPolicy
  let trackerProfilesRevision: UInt64
  let availabilityBucket: Int64

  @MainActor
  static func current(in state: AppState, now: Date) -> Self {
    let bucket = Int64((now.timeIntervalSince1970 / 15.0).rounded(.down))
    return Self(
      browserRevision: state.fleetBrowserRevision,
      searchRevision: state.fleetSearchRevision,
      localeIdentifier: L10n.currentLocale,
      hitAndRunPolicy: state.hitAndRunPolicy,
      trackerProfilesRevision: state.trackerProfilesRevision,
      availabilityBucket: bucket
    )
  }
}

/// Coordinates off-main-actor indexing, filtering, sorting, and rate patching for the fleet table.
@MainActor
@Observable
final class FleetBrowserCoordinator {
  typealias BuildRunner =
    @Sendable (AppState.FleetBrowserBuildInput, FleetBrowserFilter) async -> (
      dataset: FleetBrowserDataset,
      rows: [FleetBrowserRow],
      builtActiveSummaries: [FleetTorrentSummary]?
    )?
  typealias FilterRunner =
    @Sendable (FleetBrowserDataset, FleetBrowserFilter) async -> [FleetBrowserRow]?

  @ObservationIgnored private var visibleRowsStorage: [FleetBrowserRow] = []
  var rows: [FleetBrowserRow] {
    access(keyPath: \.rows)
    return visibleRowsStorage
  }
  private(set) var facets: FleetBrowserFacets = .empty
  private(set) var availabilityCounts: FleetBrowserAvailabilityCounts = .empty
  private(set) var isLoading: Bool = false
  private(set) var lastDatasetKey: FleetBrowserDatasetKey?
  private(set) var buildCountForTesting: Int = 0
  private(set) var filterCountForTesting: Int = 0
  private(set) var ratePatchCountForTesting: Int = 0
  @ObservationIgnored private(set) var visibleIndexRebuildCountForTesting: Int = 0

  var selection: Set<FleetRowID> = [] {
    didSet {
      guard selection != oldValue else { return }
      recordFallbackNames(for: selection)
    }
  }

  @ObservationIgnored private var dataset: FleetBrowserDataset = .empty
  @ObservationIgnored private var visibleRowIndexByID: [FleetRowID: Int] = [:]
  @ObservationIgnored private var selectedFallbackNames: [FleetRowID: String] = [:]
  @ObservationIgnored private var latestBuildGeneration: UInt64 = 0
  @ObservationIgnored private var latestFilterGeneration: UInt64 = 0
  @ObservationIgnored private var committedDatasetVersion: UInt64 = 0
  @ObservationIgnored private var rateDatasetVersion: UInt64 = 0
  @ObservationIgnored private var isApplyingPrunedSelection: Bool = false
  @ObservationIgnored private var lastEvaluatedQuery: String = ""
  @ObservationIgnored private var lastEvaluatedFilter: FleetBrowserFilter?
  @ObservationIgnored private var pendingFilter: FleetBrowserFilter?
  @ObservationIgnored private var pendingBuildRatePatches: [FleetRowID: FleetBrowserRatePatch] = [:]
  @ObservationIgnored private var isSortOrderFrozen: Bool = false
  @ObservationIgnored private var needsPendingResort: Bool = false

  private static let defaultSearchDebounceNanoseconds: UInt64 = 90_000_000
  private static let maxRebuildRefilterAttempts = 3
  private static let maxRateRefilterAttempts = 3
  private static let syncResortRowThreshold = 2_000

  /// Returns selected rows that are currently visible in `rows`, excluding filtered-out IDs.
  var visibleSelectedRows: [FleetBrowserRow] {
    guard !selection.isEmpty else { return [] }
    return rows.filter { selection.contains($0.id) }
  }

  /// Returns the selected row only when it is currently visible in `rows`.
  func visibleRow(for id: FleetRowID) -> FleetBrowserRow? {
    guard let visibleIndex = visibleRowIndexByID[id],
      visibleRowsStorage.indices.contains(visibleIndex)
    else { return nil }
    return visibleRowsStorage[visibleIndex]
  }

  func row(for id: FleetRowID) -> FleetBrowserRow? {
    guard let index = dataset.rowIndexByID[id] else { return nil }
    return dataset.rows[index]
  }

  /// Records a filter change requested before the initial dataset build commits.
  func recordPendingFilter(_ filter: FleetBrowserFilter) {
    pendingFilter = filter
    latestFilterGeneration &+= 1
  }

  func rebuild(
    key: FleetBrowserDatasetKey,
    makeInput: () -> AppState.FleetBrowserBuildInput,
    filter: FleetBrowserFilter,
    currentFilter: (() -> FleetBrowserFilter)? = nil,
    isCurrent: () -> Bool = { true },
    onBuiltActiveSummaries: (([FleetTorrentSummary], UInt64, UInt64, UUID) -> Void)? = nil,
    consumePendingRatePatches: (() -> [FleetBrowserRatePatch])? = nil,
    onCommitted: (() -> Void)? = nil,
    runner: BuildRunner? = nil,
    filterRunner: FilterRunner? = nil
  ) async {
    guard !Task.isCancelled, isCurrent() else { return }
    latestBuildGeneration &+= 1
    let buildGen = latestBuildGeneration
    let initialFilterGen = latestFilterGeneration
    pendingFilter = nil
    pendingBuildRatePatches.removeAll(keepingCapacity: true)
    let input = makeInput()
    isLoading = true

    let result:
      (
        dataset: FleetBrowserDataset,
        rows: [FleetBrowserRow],
        builtActiveSummaries: [FleetTorrentSummary]?
      )?
    if let runner {
      result = await runner(input, filter)
    } else {
      typealias BuildOutput = (
        dataset: FleetBrowserDataset,
        rows: [FleetBrowserRow],
        builtActiveSummaries: [FleetTorrentSummary]?
      )?
      let worker = Task.detached(priority: .userInitiated) { () -> BuildOutput in
        guard let built = AppState.buildFleetBrowserDataset(from: input) else { return nil }
        let locale = Locale(identifier: input.localeIdentifier)
        guard
          let filtered = FleetBrowserEngine.filterAndSort(
            dataset: built.dataset,
            filter: filter,
            locale: locale
          )
        else {
          return nil
        }
        return (built.dataset, filtered, built.builtActiveSummaries)
      }
      result = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
    }

    guard !Task.isCancelled,
      buildGen == latestBuildGeneration,
      isCurrent()
    else {
      if buildGen == latestBuildGeneration {
        isLoading = false
        pendingFilter = nil
        pendingBuildRatePatches.removeAll(keepingCapacity: true)
      }
      return
    }

    guard let result else {
      isLoading = false
      pendingFilter = nil
      pendingBuildRatePatches.removeAll(keepingCapacity: true)
      return
    }

    var finalDataset = result.dataset
    var finalRows = result.rows
    var appliedFilter = filter
    var observedFilterGen = initialFilterGen
    var attempts = 0
    var lastFailedFilter: FleetBrowserFilter?
    var deferredRefilter: FleetBrowserFilter?
    var appliedAnyRatePatch = false
    var needsRateReconcile = false
    let locale = Locale(identifier: input.localeIdentifier)

    // Reconcile any filter changes and rate patches that arrived while the build ran (including
    // edits made before the initial dataset existed).
    while true {
      if let extraPatches = consumePendingRatePatches?(), !extraPatches.isEmpty {
        bufferPendingBuildRatePatches(extraPatches)
      }
      if !pendingBuildRatePatches.isEmpty {
        let pendingPatches = drainPendingBuildRatePatches()
        let patchResult = finalDataset.applyRatePatchesWithActivity(pendingPatches)
        if !patchResult.changedIDs.isEmpty {
          appliedAnyRatePatch = true
          let membershipChanged =
            appliedFilter.activity == .active
            && (patchResult.anyBecameActive || patchResult.anyBecameInactive)
          if membershipChanged || appliedFilter.sortColumn.isLiveVolatile {
            needsRateReconcile = true
          } else {
            finalRows = Self.refreshingRows(finalRows, from: finalDataset)
          }
        }
      }

      let candidateFilter = currentFilter?() ?? pendingFilter
      let filterGenChanged = latestFilterGeneration != observedFilterGen
      let filterChanged = candidateFilter.map { $0 != appliedFilter } ?? false
      guard filterGenChanged || filterChanged || needsRateReconcile else {
        break
      }
      observedFilterGen = latestFilterGeneration
      let nextFilter: FleetBrowserFilter
      if let candidateFilter, candidateFilter != appliedFilter {
        nextFilter = candidateFilter
      } else if needsRateReconcile {
        nextFilter = appliedFilter
      } else {
        continue
      }
      if nextFilter == lastFailedFilter && !needsRateReconcile {
        break
      }
      if attempts >= Self.maxRebuildRefilterAttempts {
        if needsRateReconcile && finalDataset.rows.count <= Self.syncResortRowThreshold {
          let recomputed = FleetBrowserEngine.filterAndSort(
            dataset: finalDataset,
            filter: nextFilter,
            locale: locale
          )
          guard !Task.isCancelled, buildGen == latestBuildGeneration, isCurrent() else {
            if buildGen == latestBuildGeneration {
              isLoading = false
              pendingFilter = nil
              pendingBuildRatePatches.removeAll(keepingCapacity: true)
            }
            return
          }
          if let recomputed {
            finalRows = recomputed
            appliedFilter = nextFilter
            needsRateReconcile = false
            lastFailedFilter = nil
            continue
          }
        }
        deferredRefilter = nextFilter
        break
      }
      attempts += 1
      let recomputed: [FleetBrowserRow]?
      if filterRunner == nil && finalDataset.rows.count <= Self.syncResortRowThreshold
        && needsRateReconcile && nextFilter == appliedFilter
      {
        recomputed = FleetBrowserEngine.filterAndSort(
          dataset: finalDataset,
          filter: nextFilter,
          locale: locale
        )
      } else {
        recomputed = await Self.runFilter(
          dataset: finalDataset,
          filter: nextFilter,
          locale: locale,
          runner: filterRunner
        )
      }
      guard !Task.isCancelled, buildGen == latestBuildGeneration, isCurrent() else {
        if buildGen == latestBuildGeneration {
          isLoading = false
          pendingFilter = nil
          pendingBuildRatePatches.removeAll(keepingCapacity: true)
        }
        return
      }
      if let recomputed {
        finalRows = recomputed
        appliedFilter = nextFilter
        needsRateReconcile = false
        lastFailedFilter = nil
      } else {
        lastFailedFilter = nextFilter
        if needsRateReconcile {
          finalRows = Self.refreshingRows(finalRows, from: finalDataset)
          if appliedFilter.activity == .active {
            finalRows.removeAll { !$0.summary.isActive }
          }
          deferredRefilter = appliedFilter
          needsRateReconcile = false
          break
        }
      }
    }

    isLoading = false
    pendingFilter = nil
    pendingBuildRatePatches.removeAll(keepingCapacity: true)
    if let builtSummaries = result.builtActiveSummaries {
      onBuiltActiveSummaries?(
        builtSummaries,
        input.revision,
        input.summariesGeneration,
        input.activeProfileID
      )
    }

    let sortSpecChanged = hasSortSpecChanged(for: appliedFilter)
    let preserveFrozenOrder = lastDatasetKey != nil && isSortOrderFrozen && !sortSpecChanged
    dataset = finalDataset
    committedDatasetVersion &+= 1
    if appliedAnyRatePatch {
      ratePatchCountForTesting += 1
      rateDatasetVersion &+= 1
    }
    facets = finalDataset.facets
    availabilityCounts = finalDataset.availabilityCounts
    lastEvaluatedFilter = appliedFilter
    lastEvaluatedQuery = appliedFilter.query
    lastDatasetKey = key
    if preserveFrozenOrder {
      let merged = Self.preservingOrder(of: rows, with: finalRows)
      needsPendingResort = merged.orderDiffers || appliedFilter.sortColumn.isLiveVolatile
      setVisibleRows(merged.rows)
    } else {
      needsPendingResort = false
      setVisibleRows(finalRows)
    }
    buildCountForTesting += 1
    applyPrunedSelection(against: finalDataset)
    onCommitted?()

    if let deferredRefilter {
      let capturedBuildGen = latestBuildGeneration
      let capturedDatasetVersion = committedDatasetVersion
      let capturedRateVersion = rateDatasetVersion
      latestFilterGeneration &+= 1
      let capturedFilterGen = latestFilterGeneration
      let capturedDataset = finalDataset
      Task { @MainActor [weak self] in
        guard let self else { return }
        let recomputed = await Self.runFilter(
          dataset: capturedDataset,
          filter: deferredRefilter,
          locale: locale,
          runner: filterRunner
        )
        guard !Task.isCancelled,
          capturedBuildGen == self.latestBuildGeneration,
          capturedFilterGen == self.latestFilterGeneration,
          capturedDatasetVersion == self.committedDatasetVersion,
          let recomputed
        else {
          return
        }
        guard
          let finalDeferred = await self.reconcileWithLatestRates(
            initialResult: recomputed,
            startRateVersion: capturedRateVersion,
            filter: deferredRefilter,
            filterGen: capturedFilterGen,
            buildGen: capturedBuildGen,
            datasetVersion: capturedDatasetVersion,
            isCurrent: { true },
            runner: filterRunner
          )
        else {
          return
        }
        let sortSpecChanged = self.hasSortSpecChanged(for: deferredRefilter)
        let preserveFrozenOrder =
          self.lastDatasetKey != nil && self.isSortOrderFrozen && !sortSpecChanged
        self.lastEvaluatedFilter = deferredRefilter
        self.lastEvaluatedQuery = deferredRefilter.query
        if preserveFrozenOrder {
          let merged = Self.preservingOrder(of: self.rows, with: finalDeferred)
          self.needsPendingResort =
            merged.orderDiffers || deferredRefilter.sortColumn.isLiveVolatile
          self.setVisibleRows(merged.rows)
        } else {
          self.needsPendingResort = false
          self.setVisibleRows(finalDeferred)
        }
      }
    }
  }

  func refilter(
    filter: FleetBrowserFilter,
    debounceNanoseconds: UInt64 = defaultSearchDebounceNanoseconds,
    isCurrent: () -> Bool = { true },
    runner: FilterRunner? = nil
  ) async {
    guard !Task.isCancelled, isCurrent() else { return }
    latestFilterGeneration &+= 1
    let filterGen = latestFilterGeneration
    let startBuildGen = latestBuildGeneration

    let queryChanged = filter.query != lastEvaluatedQuery
    let trimmed = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
    if queryChanged && !trimmed.isEmpty && debounceNanoseconds > 0 {
      try? await Task.sleep(nanoseconds: debounceNanoseconds)
      guard !Task.isCancelled,
        filterGen == latestFilterGeneration,
        startBuildGen == latestBuildGeneration,
        isCurrent()
      else {
        return
      }
    }
    let startDatasetVersion = committedDatasetVersion
    let startRateVersion = rateDatasetVersion
    let snapshotDataset = dataset

    let filtered: [FleetBrowserRow]?
    if let runner {
      filtered = await runner(snapshotDataset, filter)
    } else {
      let worker = Task.detached(priority: .userInitiated) {
        FleetBrowserEngine.filterAndSort(dataset: snapshotDataset, filter: filter)
      }
      filtered = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
    }

    guard !Task.isCancelled,
      filterGen == latestFilterGeneration,
      startBuildGen == latestBuildGeneration,
      startDatasetVersion == committedDatasetVersion,
      isCurrent(),
      let filtered
    else {
      return
    }

    guard
      let finalRows = await reconcileWithLatestRates(
        initialResult: filtered,
        startRateVersion: startRateVersion,
        filter: filter,
        filterGen: filterGen,
        buildGen: startBuildGen,
        datasetVersion: startDatasetVersion,
        isCurrent: isCurrent,
        runner: runner
      )
    else {
      return
    }

    let sortSpecChanged = hasSortSpecChanged(for: filter)
    let preserveFrozenOrder =
      !sortSpecChanged
      && isSortOrderFrozen
      && (needsPendingResort || startRateVersion != rateDatasetVersion)
    lastEvaluatedFilter = filter
    lastEvaluatedQuery = filter.query
    if preserveFrozenOrder {
      let merged = Self.preservingOrder(of: rows, with: finalRows)
      setVisibleRows(merged.rows)
      needsPendingResort = merged.orderDiffers || filter.sortColumn.isLiveVolatile
    } else {
      needsPendingResort = false
      setVisibleRows(finalRows)
    }
    filterCountForTesting += 1
  }

  /// Updates whether volatile row sorting is frozen and applies any pending sort on exit.
  func setSortOrderFrozen(_ frozen: Bool, filter: FleetBrowserFilter) {
    isSortOrderFrozen = frozen
    if !frozen {
      applyPendingResortIfNeeded(filter: filter)
    }
  }

  /// Applies volatile rate updates in place while preserving hover-frozen order and live totals.
  func applyRatePatches(
    _ patches: [FleetBrowserRatePatch],
    filter: FleetBrowserFilter,
    freezeSortOrder: Bool
  ) {
    guard !patches.isEmpty else { return }
    if isLoading {
      bufferPendingBuildRatePatches(patches)
    }
    let result = dataset.applyRatePatchesWithActivity(patches)
    let changedIDs = result.changedIDs
    guard !changedIDs.isEmpty else { return }
    availabilityCounts = dataset.availabilityCounts
    ratePatchCountForTesting += 1
    rateDatasetVersion &+= 1

    let anyBecameActive = filter.activity == .active && result.anyBecameActive
    let anyBecameInactive = filter.activity == .active && result.anyBecameInactive
    let membershipChanged = anyBecameActive || anyBecameInactive
    let hasVolatileSort = filter.sortColumn.isLiveVolatile

    // When unfrozen, resort if active membership changed or the sort column is live-volatile.
    if !freezeSortOrder {
      let needsResort = membershipChanged || hasVolatileSort
      if needsResort && dataset.rows.count <= Self.syncResortRowThreshold {
        if let resorted = FleetBrowserEngine.filterAndSort(
          dataset: dataset,
          filter: filter,
          locale: Locale(identifier: dataset.localeIdentifier)
        ) {
          needsPendingResort = false
          setVisibleRows(resorted)
        }
        return
      }

      patchVisibleRowsInPlace(for: changedIDs, removeInactiveVisible: false)

      if needsResort {
        scheduleAsyncPatchFilter(dataset: dataset, filter: filter, frozenAtStart: false)
      }
      return
    }

    // Frozen path: separate membership updates from volatile ordering so surviving rows stay put.
    patchVisibleRowsInPlace(for: changedIDs, removeInactiveVisible: anyBecameInactive)
    if hasVolatileSort {
      needsPendingResort = true
    }

    if anyBecameActive {
      guard dataset.rows.count <= Self.syncResortRowThreshold else {
        needsPendingResort = true
        scheduleAsyncPatchFilter(dataset: dataset, filter: filter, frozenAtStart: true)
        return
      }
      if let filtered = FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: filter,
        locale: Locale(identifier: dataset.localeIdentifier)
      ) {
        let merged = Self.preservingOrder(of: visibleRowsStorage, with: filtered)
        setVisibleRows(merged.rows)
        if merged.orderDiffers {
          needsPendingResort = true
        }
        return
      }
    }
  }

  private func applyPendingResortIfNeeded(filter: FleetBrowserFilter) {
    guard needsPendingResort else { return }
    guard lastDatasetKey != nil else {
      needsPendingResort = false
      return
    }
    let currentDataset = dataset
    let locale = Locale(identifier: currentDataset.localeIdentifier)
    if currentDataset.rows.count <= Self.syncResortRowThreshold {
      needsPendingResort = false
      latestFilterGeneration &+= 1
      if let resorted = FleetBrowserEngine.filterAndSort(
        dataset: currentDataset,
        filter: filter,
        locale: locale
      ) {
        lastEvaluatedFilter = filter
        lastEvaluatedQuery = filter.query
        setVisibleRows(resorted)
      }
      return
    }

    let capturedBuildGen = latestBuildGeneration
    let capturedDatasetVersion = committedDatasetVersion
    latestFilterGeneration &+= 1
    let capturedFilterGen = latestFilterGeneration
    let capturedFilter = filter
    Task { @MainActor [weak self] in
      let worker = Task.detached(priority: .userInitiated) {
        FleetBrowserEngine.filterAndSort(
          dataset: currentDataset,
          filter: capturedFilter,
          locale: locale
        )
      }
      let resorted = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard let self,
        !Task.isCancelled,
        capturedBuildGen == self.latestBuildGeneration,
        capturedFilterGen == self.latestFilterGeneration,
        capturedDatasetVersion == self.committedDatasetVersion,
        let resorted
      else {
        return
      }
      self.applyAsyncFilteredRows(
        resorted,
        filter: capturedFilter,
        capturedRateVersion: nil,
        preserveIfFrozen: self.isSortOrderFrozen
      )
    }
  }

  private func scheduleAsyncPatchFilter(
    dataset nextDataset: FleetBrowserDataset,
    filter: FleetBrowserFilter,
    frozenAtStart: Bool
  ) {
    let capturedBuildGen = latestBuildGeneration
    let capturedDatasetVersion = committedDatasetVersion
    let capturedRateVersion = rateDatasetVersion
    latestFilterGeneration &+= 1
    let capturedFilterGen = latestFilterGeneration
    let capturedFilter = filter
    let locale = Locale(identifier: nextDataset.localeIdentifier)
    Task { @MainActor [weak self] in
      let worker = Task.detached(priority: .userInitiated) {
        FleetBrowserEngine.filterAndSort(
          dataset: nextDataset,
          filter: capturedFilter,
          locale: locale
        )
      }
      let resorted = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard let self,
        !Task.isCancelled,
        capturedBuildGen == self.latestBuildGeneration,
        capturedFilterGen == self.latestFilterGeneration,
        capturedDatasetVersion == self.committedDatasetVersion,
        let resorted
      else {
        return
      }
      self.applyAsyncFilteredRows(
        resorted,
        filter: capturedFilter,
        capturedRateVersion: capturedRateVersion,
        preserveIfFrozen: self.isSortOrderFrozen || (frozenAtStart && self.needsPendingResort)
      )
    }
  }

  private func bufferPendingBuildRatePatches(_ patches: [FleetBrowserRatePatch]) {
    for patch in patches {
      if let existing = pendingBuildRatePatches[patch.rowID] {
        pendingBuildRatePatches[patch.rowID] = Self.mergingRatePatch(
          existing: existing,
          incoming: patch
        )
      } else {
        pendingBuildRatePatches[patch.rowID] = patch
      }
    }
  }

  private func drainPendingBuildRatePatches() -> [FleetBrowserRatePatch] {
    let drained = Array(pendingBuildRatePatches.values)
    pendingBuildRatePatches.removeAll(keepingCapacity: true)
    return drained
  }

  private static func mergingRatePatch(
    existing: FleetBrowserRatePatch,
    incoming: FleetBrowserRatePatch
  ) -> FleetBrowserRatePatch {
    let mergedPeersConnected: Int?? =
      if let incomingPeers = incoming.peersConnected {
        .some(incomingPeers)
      } else {
        existing.peersConnected
      }
    return FleetBrowserRatePatch(
      rowID: incoming.rowID,
      rateDownload: incoming.rateDownload,
      rateUpload: incoming.rateUpload,
      percentDone: incoming.percentDone ?? existing.percentDone,
      peersConnected: mergedPeersConnected
    )
  }

  private func hasSortSpecChanged(for filter: FleetBrowserFilter) -> Bool {
    lastEvaluatedFilter.map {
      $0.sortColumn != filter.sortColumn || $0.sortAscending != filter.sortAscending
    } ?? true
  }

  private func applyAsyncFilteredRows(
    _ resorted: [FleetBrowserRow],
    filter: FleetBrowserFilter,
    capturedRateVersion: UInt64?,
    preserveIfFrozen: Bool
  ) {
    let sortSpecChanged = hasSortSpecChanged(for: filter)
    if preserveIfFrozen && !sortSpecChanged {
      var refreshed = Self.refreshingRows(resorted, from: dataset)
      if filter.activity == .active {
        refreshed.removeAll { !$0.summary.isActive }
      }
      lastEvaluatedFilter = filter
      lastEvaluatedQuery = filter.query
      let merged = Self.preservingOrder(of: rows, with: refreshed)
      setVisibleRows(merged.rows)
      needsPendingResort = merged.orderDiffers || filter.sortColumn.isLiveVolatile
      return
    }

    if let capturedRateVersion,
      filter.sortColumn.isLiveVolatile,
      capturedRateVersion != rateDatasetVersion
    {
      return
    }

    var refreshed = Self.refreshingRows(resorted, from: dataset)
    if filter.activity == .active {
      refreshed.removeAll { !$0.summary.isActive }
    }
    lastEvaluatedFilter = filter
    lastEvaluatedQuery = filter.query
    needsPendingResort = false
    setVisibleRows(refreshed)
  }

  private static func preservingOrder(
    of existingRows: [FleetBrowserRow],
    with candidateRows: [FleetBrowserRow]
  ) -> (rows: [FleetBrowserRow], orderDiffers: Bool) {
    var candidateByID: [FleetRowID: FleetBrowserRow] = [:]
    candidateByID.reserveCapacity(candidateRows.count)
    for row in candidateRows {
      candidateByID[row.id] = row
    }

    var merged: [FleetBrowserRow] = []
    merged.reserveCapacity(candidateRows.count)
    var emittedIDs = Set<FleetRowID>()
    emittedIDs.reserveCapacity(candidateRows.count)

    for existing in existingRows {
      if let updated = candidateByID[existing.id] {
        merged.append(updated)
        emittedIDs.insert(existing.id)
      }
    }

    for candidate in candidateRows where !emittedIDs.contains(candidate.id) {
      merged.append(candidate)
    }

    let orderDiffers =
      merged.count != candidateRows.count
      || zip(merged, candidateRows).contains { $0.id != $1.id }
    return (merged, orderDiffers)
  }

  private func reconcileWithLatestRates(
    initialResult: [FleetBrowserRow],
    startRateVersion: UInt64,
    filter: FleetBrowserFilter,
    filterGen: UInt64,
    buildGen: UInt64,
    datasetVersion: UInt64,
    isCurrent: () -> Bool,
    runner: FilterRunner?
  ) async -> [FleetBrowserRow]? {
    var currentResult = initialResult
    var observedRateVersion = startRateVersion
    var attempts = 0

    while observedRateVersion != rateDatasetVersion {
      if !Self.filterDependsOnLiveRates(filter) {
        return Self.refreshingRows(currentResult, from: dataset)
      }
      if attempts >= Self.maxRateRefilterAttempts {
        if dataset.rows.count <= Self.syncResortRowThreshold {
          return FleetBrowserEngine.filterAndSort(
            dataset: dataset,
            filter: filter,
            locale: Locale(identifier: dataset.localeIdentifier)
          )
        }
        if filter.activity != .active {
          return Self.refreshingRows(currentResult, from: dataset)
        }
        return nil
      }
      attempts += 1
      observedRateVersion = rateDatasetVersion
      let latestDataset = dataset
      let latestLocale = Locale(identifier: latestDataset.localeIdentifier)
      let recomputed = await Self.runFilter(
        dataset: latestDataset,
        filter: filter,
        locale: latestLocale,
        runner: runner
      )
      guard !Task.isCancelled,
        filterGen == latestFilterGeneration,
        buildGen == latestBuildGeneration,
        datasetVersion == committedDatasetVersion,
        isCurrent(),
        let recomputed
      else {
        return nil
      }
      currentResult = recomputed
    }
    return currentResult
  }

  private static func filterDependsOnLiveRates(_ filter: FleetBrowserFilter) -> Bool {
    filter.activity == .active || filter.sortColumn.isLiveVolatile
  }

  private static func refreshingRows(
    _ rows: [FleetBrowserRow],
    from dataset: FleetBrowserDataset
  ) -> [FleetBrowserRow] {
    rows.map { row in
      guard let index = dataset.rowIndexByID[row.id] else { return row }
      return dataset.rows[index]
    }
  }

  private static func runFilter(
    dataset: FleetBrowserDataset,
    filter: FleetBrowserFilter,
    locale: Locale,
    runner: FilterRunner?
  ) async -> [FleetBrowserRow]? {
    if let runner {
      return await runner(dataset, filter)
    }
    let worker = Task.detached(priority: .userInitiated) {
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: filter,
        locale: locale
      )
    }
    return await withTaskCancellationHandler {
      await worker.value
    } onCancel: {
      worker.cancel()
    }
  }

  @discardableResult
  private func patchVisibleRowsInPlace(
    for changedIDs: [FleetRowID],
    removeInactiveVisible: Bool
  ) -> Bool {
    guard
      let firstVisiblePos = changedIDs.firstIndex(where: {
        visibleRowIndexByID[$0] != nil && dataset.rowIndexByID[$0] != nil
      })
    else {
      return false
    }
    var removedAny = false
    withMutation(keyPath: \.rows) {
      for rowID in changedIDs[firstVisiblePos...] {
        guard let visibleIndex = visibleRowIndexByID[rowID],
          let dataIndex = dataset.rowIndexByID[rowID]
        else { continue }
        let updated = dataset.rows[dataIndex]
        if removeInactiveVisible && !updated.summary.isActive {
          removedAny = true
        }
        visibleRowsStorage[visibleIndex] = updated
      }
      if removedAny {
        visibleRowsStorage.removeAll { !$0.summary.isActive }
        rebuildVisibleRowIndex()
      }
    }
    return true
  }

  private func rebuildVisibleRowIndex() {
    var indexByID: [FleetRowID: Int] = [:]
    indexByID.reserveCapacity(visibleRowsStorage.count)
    for (index, row) in visibleRowsStorage.enumerated() {
      indexByID[row.id] = index
    }
    visibleRowIndexByID = indexByID
    visibleIndexRebuildCountForTesting += 1
  }

  private func setVisibleRows(_ newRows: [FleetBrowserRow]) {
    withMutation(keyPath: \.rows) {
      visibleRowsStorage = newRows
      rebuildVisibleRowIndex()
    }
  }

  private func recordFallbackNames(for newSelection: Set<FleetRowID>) {
    guard !isApplyingPrunedSelection else { return }
    var nextNames: [FleetRowID: String] = [:]
    for id in newSelection where id.torrentID.isFallbackTransmissionID {
      if let index = dataset.rowIndexByID[id] {
        nextNames[id] = dataset.rows[index].summary.name
      } else if let existing = selectedFallbackNames[id] {
        nextNames[id] = existing
      }
    }
    selectedFallbackNames = nextNames
  }

  private func applyPrunedSelection(against newDataset: FleetBrowserDataset) {
    let pruned = FleetBrowserEngine.pruneSelection(
      selection,
      fallbackNames: selectedFallbackNames,
      dataset: newDataset
    )
    selectedFallbackNames = pruned.fallbackNames
    if pruned.selection != selection {
      isApplyingPrunedSelection = true
      selection = pruned.selection
      isApplyingPrunedSelection = false
    }
  }
}
