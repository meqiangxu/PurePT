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

  private(set) var rows: [FleetBrowserRow] = []
  private(set) var facets: FleetBrowserFacets = .empty
  private(set) var availabilityCounts: FleetBrowserAvailabilityCounts = .empty
  private(set) var isLoading: Bool = false
  private(set) var lastDatasetKey: FleetBrowserDatasetKey?
  private(set) var buildCountForTesting: Int = 0
  private(set) var filterCountForTesting: Int = 0
  private(set) var ratePatchCountForTesting: Int = 0

  var selection: Set<FleetRowID> = [] {
    didSet {
      guard selection != oldValue else { return }
      recordFallbackNames(for: selection)
    }
  }

  @ObservationIgnored private var dataset: FleetBrowserDataset = .empty
  @ObservationIgnored private var visibleRowIDs: Set<FleetRowID> = []
  @ObservationIgnored private var selectedFallbackNames: [FleetRowID: String] = [:]
  @ObservationIgnored private var latestBuildGeneration: UInt64 = 0
  @ObservationIgnored private var latestFilterGeneration: UInt64 = 0
  @ObservationIgnored private var committedDatasetVersion: UInt64 = 0
  @ObservationIgnored private var isApplyingPrunedSelection: Bool = false
  @ObservationIgnored private var lastEvaluatedQuery: String = ""

  private static let defaultSearchDebounceNanoseconds: UInt64 = 90_000_000
  private static let maxRebuildRefilterAttempts = 3

  /// Returns selected rows that are currently visible in `rows`, excluding filtered-out IDs.
  var visibleSelectedRows: [FleetBrowserRow] {
    guard !selection.isEmpty else { return [] }
    return rows.filter { selection.contains($0.id) }
  }

  /// Returns the selected row only when it is currently visible in `rows`.
  func visibleRow(for id: FleetRowID) -> FleetBrowserRow? {
    guard visibleRowIDs.contains(id), let index = dataset.rowIndexByID[id] else { return nil }
    return dataset.rows[index]
  }

  func row(for id: FleetRowID) -> FleetBrowserRow? {
    guard let index = dataset.rowIndexByID[id] else { return nil }
    return dataset.rows[index]
  }

  func rebuild(
    key: FleetBrowserDatasetKey,
    makeInput: () -> AppState.FleetBrowserBuildInput,
    filter: FleetBrowserFilter,
    currentFilter: (() -> FleetBrowserFilter)? = nil,
    isCurrent: () -> Bool = { true },
    onBuiltActiveSummaries: (([FleetTorrentSummary], UInt64, UInt64, UUID) -> Void)? = nil,
    runner: BuildRunner? = nil,
    filterRunner: FilterRunner? = nil
  ) async {
    guard !Task.isCancelled, isCurrent() else { return }
    latestBuildGeneration &+= 1
    let buildGen = latestBuildGeneration
    let initialFilterGen = latestFilterGeneration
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
      }
      return
    }

    guard let result else {
      isLoading = false
      return
    }

    var finalRows = result.rows
    var appliedFilter = filter
    var observedFilterGen = initialFilterGen
    var attempts = 0

    // If a refilter started while this build ran, re-filter the new dataset with the latest
    // filter so rows stay consistent with both the new dataset and active UI filter.
    while latestFilterGeneration != observedFilterGen,
      attempts < Self.maxRebuildRefilterAttempts
    {
      attempts += 1
      observedFilterGen = latestFilterGeneration
      let nextFilter = currentFilter?() ?? filter
      let newDataset = result.dataset
      let locale = Locale(identifier: input.localeIdentifier)
      let recomputed: [FleetBrowserRow]?
      if let filterRunner {
        recomputed = await filterRunner(newDataset, nextFilter)
      } else {
        let worker = Task.detached(priority: .userInitiated) {
          FleetBrowserEngine.filterAndSort(
            dataset: newDataset,
            filter: nextFilter,
            locale: locale
          )
        }
        recomputed = await withTaskCancellationHandler {
          await worker.value
        } onCancel: {
          worker.cancel()
        }
      }
      guard !Task.isCancelled, buildGen == latestBuildGeneration, isCurrent() else {
        if buildGen == latestBuildGeneration {
          isLoading = false
        }
        return
      }
      if let recomputed {
        finalRows = recomputed
        appliedFilter = nextFilter
      }
    }

    isLoading = false
    if let builtSummaries = result.builtActiveSummaries {
      onBuiltActiveSummaries?(
        builtSummaries,
        input.revision,
        input.summariesGeneration,
        input.activeProfileID
      )
    }

    dataset = result.dataset
    committedDatasetVersion &+= 1
    facets = result.dataset.facets
    availabilityCounts = result.dataset.availabilityCounts
    setVisibleRows(finalRows)
    lastDatasetKey = key
    lastEvaluatedQuery = appliedFilter.query
    buildCountForTesting += 1
    applyPrunedSelection(against: result.dataset)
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

    lastEvaluatedQuery = filter.query
    setVisibleRows(filtered)
    filterCountForTesting += 1
  }

  /// Applies volatile rate updates in place while preserving hover-frozen order and live totals.
  func applyRatePatches(
    _ patches: [FleetBrowserRatePatch],
    filter: FleetBrowserFilter,
    freezeSortOrder: Bool
  ) {
    guard !patches.isEmpty else { return }
    let (nextDataset, changedIDs) = dataset.updatingRates(patches)
    guard !changedIDs.isEmpty else { return }
    dataset = nextDataset
    availabilityCounts = nextDataset.availabilityCounts
    ratePatchCountForTesting += 1

    let changedSet = Set(changedIDs)
    let needsResort =
      filter.activity == .active || (filter.sortColumn.isLiveVolatile && !freezeSortOrder)
    if needsResort && nextDataset.rows.count <= 2_000 {
      if let resorted = FleetBrowserEngine.filterAndSort(dataset: nextDataset, filter: filter) {
        setVisibleRows(resorted)
      }
      return
    }

    var updatedVisible = rows
    for index in updatedVisible.indices {
      let rowID = updatedVisible[index].id
      if changedSet.contains(rowID), let dataIndex = nextDataset.rowIndexByID[rowID] {
        updatedVisible[index] = nextDataset.rows[dataIndex]
      }
    }
    setVisibleRows(updatedVisible)

    if needsResort {
      let capturedBuildGen = latestBuildGeneration
      latestFilterGeneration &+= 1
      let capturedFilterGen = latestFilterGeneration
      let capturedFilter = filter
      Task { @MainActor [weak self] in
        let worker = Task.detached(priority: .userInitiated) {
          FleetBrowserEngine.filterAndSort(dataset: nextDataset, filter: capturedFilter)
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
          let resorted
        else {
          return
        }
        self.setVisibleRows(resorted)
      }
    }
  }

  private func setVisibleRows(_ newRows: [FleetBrowserRow]) {
    rows = newRows
    visibleRowIDs = Set(newRows.map(\.id))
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
