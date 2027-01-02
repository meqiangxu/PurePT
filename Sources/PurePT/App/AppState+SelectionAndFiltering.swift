import AppKit
import Foundation
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - Computed Properties

  func syncAppearance() {
    appearanceApplier.apply(appearanceMode)
  }

  func syncLanguage(syncAppleLanguages: Bool = false) {
    languageApplier.apply(languageMode, syncAppleLanguages: syncAppleLanguages)
  }

  var selectedProfile: ServerProfile {
    profiles.first(where: { $0.id == selectedProfileID }) ?? profiles.first ?? .defaultLocal
  }

  func isActionInFlight(for torrentID: TorrentID) -> Bool {
    pendingActionTorrentIDs.contains(torrentID)
  }

  func torrent(withID id: TorrentID) -> Torrent? {
    _ = torrents
    return torrentsByID[id]
  }

  func torrent(withID id: TorrentID, transmissionID: Int?) -> Torrent? {
    guard let indexed = torrent(withID: id) else { return nil }
    if indexed.transmissionID == transmissionID { return indexed }
    // Distinct Transmission entries can share the same hash-based ID.
    return torrents.first { $0.id == id && $0.transmissionID == transmissionID }
  }

  /// Non-observing lookup backed by `torrentsByID` and the untracked copy-on-write snapshot.
  func torrentSnapshot(withID id: TorrentID, transmissionID: Int?) -> Torrent? {
    guard let indexed = torrentsByID[id] else { return nil }
    if indexed.transmissionID == transmissionID { return indexed }
    // Distinct Transmission entries can share the same hash-based ID.
    return untrackedTorrents.first { $0.id == id && $0.transmissionID == transmissionID }
  }

  var isLiveSortOrderFrozen: Bool {
    sortOption.isLiveVolatile && (isTorrentListHovered || isTorrentContextMenuOpen)
  }

  func setTorrentListHovered(_ hovering: Bool) {
    guard isTorrentListHovered != hovering else { return }
    isTorrentListHovered = hovering
    updateFrozenSortOrder(forceRecompute: false)
  }

  func setTorrentContextMenuOpen(_ open: Bool) {
    guard isTorrentContextMenuOpen != open else { return }
    isTorrentContextMenuOpen = open
    updateFrozenSortOrder(forceRecompute: false)
  }

  func updateFrozenSortOrder(forceRecompute: Bool) {
    if isLiveSortOrderFrozen {
      if forceRecompute || frozenTorrentOrderKeys == nil {
        if !forceRecompute, let cached = cachedFilteredTorrents {
          frozenTorrentOrderKeys = cached.map(FrozenTorrentRowKey.init)
        } else {
          frozenTorrentOrderKeys = computeSortedFilteredTorrents().map(FrozenTorrentRowKey.init)
        }
      }
    } else if frozenTorrentOrderKeys != nil {
      frozenTorrentOrderKeys = nil
      invalidateFilteredTorrentsCache()
    }
  }

  func prepareCardContextMenu(for torrentID: TorrentID) {
    setTorrentContextMenuOpen(true)
    contextMenuHighlightedTorrentID = torrentID
    if !selectedTorrentIDs.contains(torrentID) {
      selectSingleTorrent(torrentID)
    }
  }

  func endCardContextMenu() {
    contextMenuHighlightedTorrentID = nil
    setTorrentContextMenuOpen(false)
  }

  func requestSearchFieldFocus() {
    guard !isAnyModalSheetPresented else { return }
    searchFocusRequestID += 1
  }

  @discardableResult
  func dismissSearchField() -> Bool {
    guard isSearchFieldFocused || !searchQuery.isEmpty else { return false }
    searchQuery = ""
    isSearchFieldFocused = false
    searchDismissGeneration += 1
    return true
  }

  @discardableResult
  func toggleInspectorForSelection() -> Bool {
    guard !isAnyModalSheetPresented, !selectedTorrents.isEmpty else { return false }
    isInspectorPresented.toggle()
    return true
  }

  func toggleTrackerFilter(_ host: String) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(host)
    guard !normalized.isEmpty else { return }
    if case .tracker(let activeHost) = sidebarFilter,
      activeHost.caseInsensitiveCompare(normalized) == .orderedSame
    {
      sidebarFilter = .status(.all)
    } else {
      sidebarFilter = .tracker(normalized)
    }
  }

  func toggleLabelFilter(_ label: String) {
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(label), !normalized.isEmpty
    else {
      return
    }
    if case .label(let activeLabel) = sidebarFilter,
      activeLabel.caseInsensitiveCompare(normalized) == .orderedSame
    {
      sidebarFilter = .status(.all)
    } else {
      sidebarFilter = .label(normalized)
    }
  }

  func updateProfilePaths(
    id: UUID,
    downloadDirPresets: [String],
    remotePathMappings: [RemotePathMapping]
  ) {
    guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
    profiles[index].downloadDirPresets = downloadDirPresets
    profiles[index].remotePathMappings = remotePathMappings
    persistProfiles()
  }

  var filteredTorrents: [Torrent] {
    _ = torrents
    _ = sidebarFilter
    _ = hitAndRunForecastFilterBucket
    _ = hitAndRunForecastFilterIDs
    _ = askPurePTFilterState
    _ = searchQuery
    _ = sortOption
    _ = sortAscending
    _ = hitAndRunPolicy
    _ = trackerProfiles
    let isFrozen = isLiveSortOrderFrozen
    if let cached = cachedFilteredTorrents {
      return cached
    }
    if isFrozen, let frozenKeys = frozenTorrentOrderKeys {
      return computeFrozenFilteredTorrents(using: frozenKeys)
    }
    return computeSortedFilteredTorrents()
  }

  private func computeFrozenFilteredTorrents(
    using frozenKeys: [FrozenTorrentRowKey]
  ) -> [Torrent] {
    let filtered = computeFilteredTorrents()
    var firstIndexByKey: [FrozenTorrentRowKey: Int] = [:]
    firstIndexByKey.reserveCapacity(filtered.count)
    var overflowIndicesByKey: [FrozenTorrentRowKey: [Int]] = [:]
    for (index, torrent) in filtered.enumerated() {
      let key = FrozenTorrentRowKey(torrent)
      if firstIndexByKey[key] == nil {
        firstIndexByKey[key] = index
      } else {
        overflowIndicesByKey[key, default: []].append(index)
      }
    }

    var overflowOffsets: [FrozenTorrentRowKey: Int] = [:]
    var ordered: [Torrent] = []
    ordered.reserveCapacity(filtered.count)
    var consumed = [Bool](repeating: false, count: filtered.count)

    for key in frozenKeys {
      if let firstIndex = firstIndexByKey.removeValue(forKey: key) {
        consumed[firstIndex] = true
        ordered.append(filtered[firstIndex])
      } else if let overflow = overflowIndicesByKey[key] {
        let offset = overflowOffsets[key, default: 0]
        if offset < overflow.count {
          let index = overflow[offset]
          overflowOffsets[key] = offset + 1
          consumed[index] = true
          ordered.append(filtered[index])
        }
      }
    }

    var newlyMatching: [Torrent] = []
    for (index, torrent) in filtered.enumerated() where !consumed[index] {
      newlyMatching.append(torrent)
    }
    if !newlyMatching.isEmpty {
      let comparator = TorrentSortComparator(
        column: sortOption,
        order: sortAscending ? .forward : .reverse
      )
      newlyMatching.sort { lhs, rhs in
        let result = comparator.compare(lhs, rhs)
        if result != .orderedSame {
          return result == .orderedAscending
        }
        if lhs.transmissionID == rhs.transmissionID {
          return false
        }
        guard let lhsTxID = lhs.transmissionID else { return true }
        guard let rhsTxID = rhs.transmissionID else { return false }
        return lhsTxID < rhsTxID
      }
      ordered.append(contentsOf: newlyMatching)
    }
    cachedFilteredTorrents = ordered
    cachedFilteredTorrentIDSet = Set(ordered.map(\.id))
    filteredTorrentsRecomputeCountForTesting += 1
    return ordered
  }

  func matchesSidebarFilter(_ torrent: Torrent) -> Bool {
    if let forecastIDs = hitAndRunForecastFilterIDs, !forecastIDs.contains(torrent.id) {
      return false
    }
    if let askState = askPurePTFilterState,
      askState.serverID == selectedProfileID,
      !askState.torrentIDs.contains(torrent.id)
    {
      return false
    }
    switch sidebarFilter {
    case .status(.hitAndRun):
      return hitAndRunEvaluation(for: torrent).isProtected
    case .status(let filter):
      return filter.matches(torrent, policy: hitAndRunPolicy, trackerProfiles: trackerProfiles)
    case .tracker(let host):
      return torrent.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
    case .category(let category):
      return torrent.hasCategory(category)
    case .uncategorized:
      return torrent.isUncategorized
    case .label(let label):
      return torrent.hasLabel(label)
    }
  }

  private func computeFilteredTorrents() -> [Torrent] {
    let currentLocaleID = L10n.currentLocale
    let locale = Locale(identifier: currentLocaleID)
    let preparedQuery = TorrentSearchIndex.prepareQuery(searchQuery, locale: locale)
    if !preparedQuery.isEmpty {
      torrentSearchIndex.ensureBuilt(
        torrents: torrents,
        localeIdentifier: currentLocaleID
      )
    }

    return torrents.filter { torrent in
      guard matchesSidebarFilter(torrent) else { return false }
      guard !preparedQuery.isEmpty else { return true }
      return torrentSearchIndex.matches(torrent: torrent, preparedQuery: preparedQuery)
    }
  }

  private func computeSortedFilteredTorrents() -> [Torrent] {
    let comparator = TorrentSortComparator(
      column: sortOption,
      order: sortAscending ? .forward : .reverse
    )
    let sorted = computeFilteredTorrents().sorted(using: comparator)
    cachedFilteredTorrents = sorted
    cachedFilteredTorrentIDSet = Set(sorted.map(\.id))
    filteredTorrentsRecomputeCountForTesting += 1
    return sorted
  }

  private func filteredTorrentIDSet(
    using precomputedFiltered: [Torrent]? = nil
  ) -> Set<TorrentID> {
    if let cached = cachedFilteredTorrentIDSet {
      return cached
    }
    let visible = precomputedFiltered ?? filteredTorrents
    if let cached = cachedFilteredTorrentIDSet {
      return cached
    }
    return Set(visible.map(\.id))
  }

  var visibleFilteredTorrentIDs: Set<TorrentID> {
    _ = torrents
    _ = sidebarFilter
    _ = hitAndRunForecastFilterBucket
    _ = hitAndRunForecastFilterIDs
    _ = askPurePTFilterState
    _ = searchQuery
    _ = sortOption
    _ = sortAscending
    _ = hitAndRunPolicy
    _ = trackerProfiles
    _ = isLiveSortOrderFrozen
    return filteredTorrentIDSet()
  }

  var selectedTorrents: [Torrent] {
    _ = selectedTorrentIDs
    guard !selectedTorrentIDs.isEmpty else { return [] }
    _ = torrents
    _ = sidebarFilter
    _ = hitAndRunForecastFilterBucket
    _ = hitAndRunForecastFilterIDs
    _ = askPurePTFilterState
    _ = searchQuery
    _ = sortOption
    _ = sortAscending
    _ = hitAndRunPolicy
    _ = trackerProfiles
    _ = isLiveSortOrderFrozen
    if let cached = cachedSelectedTorrents {
      return cached
    }
    let filtered = filteredTorrents
    if selectedTorrentIDs.count == 1, let singleID = selectedTorrentIDs.first {
      if filteredTorrentIDSet(using: filtered).contains(singleID),
        let match = torrentsByID[singleID]
      {
        let result = [match]
        cachedSelectedTorrents = result
        return result
      }
      cachedSelectedTorrents = []
      return []
    }
    let result = filtered.filter { selectedTorrentIDs.contains($0.id) }
    cachedSelectedTorrents = result
    return result
  }

  /// Cached single-pass label membership index for the currently selected visible torrents.
  ///
  /// Tracks only `selectedLabelsRevision` when `cachedSelectedTorrents` is warm or the index is
  /// cached, so speed-only delta ticks do not rebuild it or invalidate label-menu observers.
  var selectedTorrentsLabelIndex: BatchLabelIndex {
    _ = selectedLabelsRevision
    if let cached = cachedSelectedLabelIndex {
      return cached
    }
    let targets = cachedSelectedTorrents ?? selectedTorrents
    let index = BatchLabelIndex(targets: targets)
    cachedSelectedLabelIndex = index
    return index
  }

  var selectedTorrent: Torrent? {
    let visible = selectedTorrents
    let base = visible.count == 1 ? visible.first : nil
    guard let base else { return nil }
    let identityKey = base.stableIdentityKey
    let hasCachedFiles =
      selectedTorrentFilesID == base.id
      && selectedTorrentFilesIdentityKey == identityKey
      && !selectedTorrentFiles.isEmpty
    let hasCachedPeers =
      selectedTorrentPeersIdentityKey == identityKey
      && !selectedTorrentPeers.isEmpty
    let resolvedFiles = hasCachedFiles && base.files.isEmpty ? selectedTorrentFiles : base.files
    let resolvedFileStats =
      hasCachedFiles && base.fileStats.isEmpty ? selectedTorrentFileStats : base.fileStats
    let resolvedPeers = hasCachedPeers && base.peers.isEmpty ? selectedTorrentPeers : base.peers
    if hasCachedFiles || (hasCachedPeers && base.peers.isEmpty) {
      return base.withInspectorDetails(
        files: resolvedFiles,
        fileStats: resolvedFileStats,
        peers: resolvedPeers
      )
    }
    return base
  }

  func cachedPieceMap(for torrent: Torrent) -> TorrentPieceMap? {
    guard let selectedTorrentPieceMap,
      selectedTorrentPieceMap.torrentID == torrent.id,
      selectedTorrentPieceMapIdentityKey == torrent.stableIdentityKey
    else {
      return nil
    }
    return selectedTorrentPieceMap
  }

  var isAnyModalSheetPresented: Bool {
    isOnboardingPresented
      || isAddTorrentSheetPresented
      || pendingRemoval != nil
      || pendingPauseConfirmation != nil
      || isLabelEditorPresented
      || isCategoryManagerPresented
      || isMoveDataSheetPresented
      || isDiskReclaimerPresented
      || isHitAndRunForecastPresented
      || isAskPurePTSheetPresented
      || isCreateTorrentSheetPresented
      || isKeychainRecoverySheetPresented
      || isRSSManagerPresented
      || trackerEditorRequest != nil
      || isBatchTrackerReplaceSheetPresented
      || isBatchHistorySheetPresented
      || fleetBridge.isFleetBatchSheetPresented
      || fleetBridge.isMultiServerImportSheetPresented
      || fleetBridge.isTrackerFailureGroupsSheetPresented
      || isUpdateSheetPresented
      || isKeyboardShortcutsPresented
      || feedbackSheetKind != nil
      || isQuickSwitcherPresented
  }

  var moveDataTargetTorrents: [Torrent] {
    guard !moveDataTargetIDs.isEmpty else { return [] }
    let visible = filteredTorrents.filter { moveDataTargetIDs.contains($0.id) }
    if visible.count == moveDataTargetIDs.count {
      return visible
    }
    return torrents.filter { moveDataTargetIDs.contains($0.id) }
  }

  var batchTrackerReplaceTargetTorrents: [Torrent] {
    guard !batchTrackerReplaceTargetIDs.isEmpty else { return [] }
    let visible = filteredTorrents.filter { batchTrackerReplaceTargetIDs.contains($0.id) }
    if visible.count == batchTrackerReplaceTargetIDs.count {
      return visible
    }
    return torrents.filter { batchTrackerReplaceTargetIDs.contains($0.id) }
  }

  var isTurtleModeEnabled: Bool {
    sessionConfig?.altSpeedEnabled ?? false
  }

  var labelEditorTargetTorrents: [Torrent] {
    guard !labelEditorTargetIDs.isEmpty else { return [] }
    let visible = filteredTorrents.filter { labelEditorTargetIDs.contains($0.id) }
    if visible.count == labelEditorTargetIDs.count {
      return visible
    }
    return torrents.filter { labelEditorTargetIDs.contains($0.id) }
  }

  var supportsLabels: Bool {
    sessionConfig?.supportsLabels ?? true
  }

  var supportsLabelsOnAdd: Bool {
    sessionConfig?.supportsLabelsOnAdd ?? true
  }

  var supportsTrackerList: Bool {
    sessionConfig?.supportsTrackerList ?? false
  }

  var supportsLocationChangeWithoutMove: Bool {
    selectedProfile.engine.capabilities.supportsLocationChangeWithoutMove
  }

  func bumpRefreshGenerationForTesting() {
    refreshGeneration += 1
  }

  func labelMembership(_ label: String, in targets: [Torrent]) -> BatchLabelMembership {
    guard !targets.isEmpty else { return .none }
    let matchCount = targets.reduce(0) { $0 + ($1.hasLabel(label) ? 1 : 0) }
    if matchCount == 0 { return .none }
    if matchCount == targets.count { return .all }
    return .partial
  }

  func priorityMembership(
    _ priority: TorrentBandwidthPriority,
    in targets: [Torrent]
  ) -> BatchLabelMembership {
    guard !targets.isEmpty else { return .none }
    let matchCount = targets.reduce(0) { $0 + ($1.bandwidthPriority == priority ? 1 : 0) }
    if matchCount == 0 { return .none }
    if matchCount == targets.count { return .all }
    return .partial
  }

  func selectSingleTorrent(_ id: TorrentID) {
    selectedTorrentIDs = [id]
    selectionAnchorID = id
    selectionFocusID = id
  }

  func updateTableSelection(_ newSelection: Set<TorrentID>) {
    let previousSelection = selectedTorrentIDs
    selectedTorrentIDs = newSelection

    guard !newSelection.isEmpty else {
      selectionAnchorID = nil
      selectionFocusID = nil
      return
    }

    if newSelection.count == 1, let singleID = newSelection.first {
      selectionAnchorID = singleID
      selectionFocusID = singleID
      return
    }

    let orderedIDs = filteredTorrents.map(\.id)
    let addedIDs = newSelection.subtracting(previousSelection)
    if addedIDs.count == 1, let addedID = addedIDs.first {
      if let anchor = selectionAnchorID, newSelection.contains(anchor) {
        selectionFocusID = addedID
      } else {
        selectionAnchorID = addedID
        selectionFocusID = addedID
      }
      return
    }

    if !addedIDs.isEmpty,
      let anchor = selectionAnchorID,
      newSelection.contains(anchor)
    {
      var anchorIndex: Int?
      var minAddedIndex: Int?
      var maxAddedIndex: Int?
      for (index, id) in orderedIDs.enumerated() {
        if id == anchor {
          anchorIndex = index
        }
        if addedIDs.contains(id) {
          if minAddedIndex == nil {
            minAddedIndex = index
          }
          maxAddedIndex = index
        }
      }
      if let anchorIndex, let minAddedIndex, let maxAddedIndex {
        let distMin = abs(minAddedIndex - anchorIndex)
        let distMax = abs(maxAddedIndex - anchorIndex)
        let farthestIndex = distMax > distMin ? maxAddedIndex : minAddedIndex
        selectionFocusID = orderedIDs[farthestIndex]
        return
      }
    }

    if let anchor = selectionAnchorID, !newSelection.contains(anchor) {
      selectionAnchorID =
        orderedIDs.first(where: { newSelection.contains($0) }) ?? newSelection.first
    } else if selectionAnchorID == nil {
      selectionAnchorID =
        orderedIDs.first(where: { newSelection.contains($0) }) ?? newSelection.first
    }

    if let focus = selectionFocusID, !newSelection.contains(focus) {
      selectionFocusID =
        orderedIDs.last(where: { newSelection.contains($0) }) ?? newSelection.first
    } else if selectionFocusID == nil {
      selectionFocusID =
        orderedIDs.last(where: { newSelection.contains($0) }) ?? newSelection.first
    }
  }

  func handleTorrentSelectionClick(
    torrentID: TorrentID,
    isCommandPressed: Bool,
    isShiftPressed: Bool
  ) {
    let orderedIDs = filteredTorrents.map(\.id)
    if isShiftPressed,
      let anchorID = selectionAnchorID,
      let anchorIndex = orderedIDs.firstIndex(of: anchorID),
      let clickedIndex = orderedIDs.firstIndex(of: torrentID)
    {
      let lower = min(anchorIndex, clickedIndex)
      let upper = max(anchorIndex, clickedIndex)
      let rangeIDs = Set(orderedIDs[lower...upper])
      if isCommandPressed {
        selectedTorrentIDs.formUnion(rangeIDs)
      } else {
        selectedTorrentIDs = rangeIDs
      }
      selectionFocusID = torrentID
      return
    }

    if isCommandPressed {
      if selectedTorrentIDs.contains(torrentID) {
        selectedTorrentIDs.remove(torrentID)
        if selectionAnchorID == torrentID {
          selectionAnchorID = orderedIDs.first { selectedTorrentIDs.contains($0) }
        }
        if selectionFocusID == torrentID {
          selectionFocusID = orderedIDs.first { selectedTorrentIDs.contains($0) }
        }
      } else {
        selectedTorrentIDs.insert(torrentID)
        selectionAnchorID = torrentID
        selectionFocusID = torrentID
      }
      return
    }

    selectedTorrentIDs = [torrentID]
    selectionAnchorID = torrentID
    selectionFocusID = torrentID
  }

  func selectAllFilteredTorrents() {
    let orderedIDs = filteredTorrents.map(\.id)
    selectedTorrentIDs = Set(orderedIDs)
    if let anchor = selectionAnchorID, selectedTorrentIDs.contains(anchor) {
      if selectionFocusID == nil || !(selectionFocusID.map(selectedTorrentIDs.contains) ?? false) {
        selectionFocusID = orderedIDs.last
      }
      return
    }
    selectionAnchorID = orderedIDs.first
    selectionFocusID = orderedIDs.last
  }

  func clearSelection() {
    selectedTorrentIDs = []
    selectionAnchorID = nil
    selectionFocusID = nil
    setKeyboardScrollTarget(nil)
  }

  func setKeyboardScrollTarget(_ torrentID: TorrentID?) {
    guard let torrentID else {
      keyboardScrollRequest = nil
      return
    }
    keyboardScrollToken &+= 1
    keyboardScrollRequest = KeyboardScrollRequest(
      torrentID: torrentID,
      token: keyboardScrollToken
    )
  }

  @discardableResult
  func moveSelection(
    _ direction: SelectionMoveDirection,
    extendSelection: Bool = false
  ) -> TorrentID? {
    let orderedIDs = filteredTorrents.map(\.id)
    guard !orderedIDs.isEmpty else { return nil }

    if selectedTorrents.isEmpty {
      guard let targetID = (direction == .down ? orderedIDs.first : orderedIDs.last) else {
        return nil
      }
      selectedTorrentIDs = [targetID]
      selectionAnchorID = targetID
      selectionFocusID = targetID
      setKeyboardScrollTarget(targetID)
      return targetID
    }

    let currentIndex: Int
    if let focusID = selectionFocusID, let idx = orderedIDs.firstIndex(of: focusID) {
      currentIndex = idx
    } else if let anchorID = selectionAnchorID, let idx = orderedIDs.firstIndex(of: anchorID) {
      currentIndex = idx
    } else if direction == .down,
      let idx = orderedIDs.firstIndex(where: { selectedTorrentIDs.contains($0) })
    {
      currentIndex = idx
    } else if let idx = orderedIDs.lastIndex(where: { selectedTorrentIDs.contains($0) }) {
      currentIndex = idx
    } else {
      currentIndex = 0
    }

    let delta = direction == .down ? 1 : -1
    let nextIndex = min(max(0, currentIndex + delta), orderedIDs.count - 1)
    let targetID = orderedIDs[nextIndex]

    if extendSelection {
      let anchorID: TorrentID
      if let existingAnchor = selectionAnchorID, orderedIDs.contains(existingAnchor) {
        anchorID = existingAnchor
      } else {
        anchorID = orderedIDs[currentIndex]
      }
      let anchorIndex = orderedIDs.firstIndex(of: anchorID) ?? currentIndex
      let lower = min(anchorIndex, nextIndex)
      let upper = max(anchorIndex, nextIndex)
      selectedTorrentIDs = Set(orderedIDs[lower...upper])
      selectionAnchorID = anchorID
      selectionFocusID = targetID
    } else {
      selectedTorrentIDs = [targetID]
      selectionAnchorID = targetID
      selectionFocusID = targetID
    }

    setKeyboardScrollTarget(targetID)
    return targetID
  }

  func contextMenuTargetTorrents(for torrent: Torrent) -> [Torrent] {
    if selectedTorrentIDs.contains(torrent.id), selectedTorrents.count > 1 {
      return selectedTorrents
    }
    return [torrent]
  }

  func contextMenuTargets(forSelectionIDs ids: Set<TorrentID>) -> [Torrent] {
    guard !ids.isEmpty else { return [] }
    if ids.count == 1,
      let singleID = ids.first,
      selectedTorrentIDs.contains(singleID),
      selectedTorrents.count > 1
    {
      return selectedTorrents
    }
    return filteredTorrents.filter { ids.contains($0.id) }
  }

  func resetTableColumnCustomization() {
    tableColumnCustomization = TableColumnCustomization<Torrent>()
    userDefaults.removeObject(forKey: Keys.tableColumnCustomization)
  }

  func registerMainWindowOpener(_ opener: @escaping @MainActor () -> Void) {
    mainWindowOpener = opener
  }

  func requestMainWindowFocus() {
    mainWindowOpener?()
    if SystemNotificationDeliverer.isRunningInAppBundle, !isAppActive {
      NSApp?.activate(ignoringOtherApps: true)
    }
  }

  func setMainWindowOpen(_ isOpen: Bool) {
    if isOpen {
      guard !isMainWindowOpen else { return }
      isMainWindowOpen = true
      flushPendingMainWindowSheetIfNeeded()
    } else {
      guard isMainWindowOpen else { return }
      isMainWindowOpen = false
      resetModalSheetPresentationState()
    }
  }

  func handleModalSheetDismissed() {
    flushPendingMainWindowSheetIfNeeded()
  }

  private func resetModalSheetPresentationState() {
    isOnboardingPresented = false
    isAddTorrentSheetPresented = false
    pendingTorrentFileURL = nil
    pendingMagnetURL = nil
    pendingAddTorrentPrefill = nil
    pendingTorrentFromWatchFolder = false
    isLabelEditorPresented = false
    labelEditorTargetIDs = []
    isMoveDataSheetPresented = false
    moveDataTargetIDs = []
    isDiskReclaimerPresented = false
    isHitAndRunForecastPresented = false
    isAskPurePTSheetPresented = false
    isCreateTorrentSheetPresented = false
    isKeychainRecoverySheetPresented = false
    isRSSManagerPresented = false
    trackerEditorRequest = nil
    isBatchTrackerReplaceSheetPresented = false
    batchTrackerReplaceTargetIDs = []
    isBatchHistorySheetPresented = false
    fleetBridge.isFleetBatchSheetPresented = false
    if !fleetBridge.isFleetBatchRunning {
      fleetBridge.activeFleetBatchPreview = nil
      fleetBridge.activeFleetBatchResult = nil
      fleetBridge.fleetBatchRetryBlockedMessage = nil
    }
    fleetBridge.fleetBatchPrepareGeneration &+= 1
    fleetBridge.fleetBatchReconcileGeneration &+= 1
    fleetBridge.isFleetBatchReconciling = false
    fleetBridge.isMultiServerImportSheetPresented = false
    if !fleetBridge.isMultiServerImportExecuting {
      cancelAllMultiServerImportProbes()
      clearMultiServerImportState()
    }
    isUpdateSheetPresented = false
    isKeyboardShortcutsPresented = false
    feedbackSheetKind = nil
    pendingRemoval = nil
    pendingPauseConfirmation = nil
    isQuickSwitcherPresented = false
  }

  func flushPendingMainWindowSheetIfNeeded() {
    guard isMainWindowOpen, !isAnyModalSheetPresented else { return }
    if let pending = pendingMainWindowSheet {
      pendingMainWindowSheet = nil
      presentDeferredSheet(pending)
      return
    }
    presentNextQueuedAddTorrentIfNeeded()
  }

  private func presentDeferredSheet(_ sheet: PendingMainWindowSheet) {
    switch sheet {
    case .addTorrent:
      openAddTorrentSheet()
    case .onboarding:
      openOnboardingWizard()
    case .updateCheck:
      presentAvailableUpdateSheet()
    case .keyboardShortcuts:
      openKeyboardShortcutsSheet()
    case .feedback(let kind):
      openFeedbackSheet(kind: kind)
    case .labelEditor(let targetIDs):
      guard ensureLabelsSupported(), !targetIDs.isEmpty else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      labelEditorTargetIDs = targetIDs
      isLabelEditorPresented = true
    case .moveData(let targetIDs):
      guard !targetIDs.isEmpty else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      moveDataTargetIDs = targetIDs
      isMoveDataSheetPresented = true
    case .diskReclaimer:
      openDiskReclaimerSheet()
    case .createTorrent:
      openCreateTorrentSheet()
    case .rssManager:
      openRSSManagerSheet()
    case .trackerEditor(let request):
      guard isTrackerEditorRequestValid(request) else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      trackerEditorRequest = request
    case .batchTrackerReplace(let targetIDs):
      guard !targetIDs.isEmpty else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      batchTrackerReplaceTargetIDs = targetIDs
      isBatchTrackerReplaceSheetPresented = true
    case .batchHistory:
      openBatchHistorySheet()
    case .trackerFailureGroups:
      openTrackerFailureGroupsSheet()
    case .hitAndRunForecast:
      openHitAndRunForecastSheet()
    case .fleetBatchAction:
      if fleetBridge.activeFleetBatchPreview != nil || fleetBridge.activeFleetBatchResult != nil {
        fleetBridge.isFleetBatchSheetPresented = true
        requestMainWindowFocus()
      } else {
        presentNextQueuedAddTorrentIfNeeded()
      }
    case .multiServerImportReview:
      if fleetBridge.multiServerImportSource != nil
        || fleetBridge.multiServerImportPlan != nil
        || fleetBridge.multiServerImportResult != nil
      {
        fleetBridge.isMultiServerImportSheetPresented = true
        requestMainWindowFocus()
      } else {
        presentNextQueuedAddTorrentIfNeeded()
      }
    case .removal(let request):
      pendingRemoval = request
    case .pauseConfirmation(let confirmation):
      pendingPauseConfirmation = confirmation
    case .quickSwitcher:
      openQuickSwitcher()
    }
  }

  func openQuickSwitcher() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .quickSwitcher
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isQuickSwitcherPresented else { return }
    isQuickSwitcherPresented = true
    requestMainWindowFocus()
  }

  func toggleQuickSwitcher() {
    if isQuickSwitcherPresented {
      isQuickSwitcherPresented = false
    } else {
      openQuickSwitcher()
    }
  }

  func openLabelEditor(for targets: [Torrent]) {
    guard ensureLabelsSupported(), !targets.isEmpty else { return }
    let targetIDs = Set(targets.map(\.id))
    if !isMainWindowOpen {
      pendingMainWindowSheet = .labelEditor(targetIDs)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isLabelEditorPresented else { return }
    labelEditorTargetIDs = targetIDs
    isLabelEditorPresented = true
    requestMainWindowFocus()
  }

  func openMoveDataSheet(for targets: [Torrent]) {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let targetIDs = Set(uniqueTargets.map(\.id))
    if !isMainWindowOpen {
      pendingMainWindowSheet = .moveData(targetIDs)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isMoveDataSheetPresented else { return }
    moveDataTargetIDs = targetIDs
    isMoveDataSheetPresented = true
    requestMainWindowFocus()
  }

  func openDiskReclaimerSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .diskReclaimer
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isDiskReclaimerPresented else { return }
    isDiskReclaimerPresented = true
    requestMainWindowFocus()
  }

  func openCreateTorrentSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .createTorrent
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isCreateTorrentSheetPresented else { return }
    isCreateTorrentSheetPresented = true
    requestMainWindowFocus()
  }

  func openRSSManagerSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .rssManager
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isRSSManagerPresented else { return }
    isRSSManagerPresented = true
    requestMainWindowFocus()
  }

  func openAddTrackerEditor(for torrent: Torrent) {
    let request = TrackerEditorRequest.add(
      torrentID: torrent.id,
      torrentIdentityKey: torrent.stableIdentityKey
    )
    if !isMainWindowOpen {
      pendingMainWindowSheet = .trackerEditor(request)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || trackerEditorRequest != nil else { return }
    trackerEditorRequest = request
    requestMainWindowFocus()
  }

  func openEditTrackerEditor(for torrent: Torrent, tracker: TrackerStat) {
    let request = TrackerEditorRequest.edit(
      torrentID: torrent.id,
      torrentIdentityKey: torrent.stableIdentityKey,
      trackerID: tracker.id,
      expectedAnnounce: tracker.announce
    )
    if !isMainWindowOpen {
      pendingMainWindowSheet = .trackerEditor(request)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || trackerEditorRequest != nil else { return }
    trackerEditorRequest = request
    requestMainWindowFocus()
  }

  func openBatchTrackerReplaceSheet(for targets: [Torrent]) {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let targetIDs = Set(uniqueTargets.map(\.id))
    if !isMainWindowOpen {
      pendingMainWindowSheet = .batchTrackerReplace(targetIDs)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isBatchTrackerReplaceSheetPresented else { return }
    batchTrackerReplaceTargetIDs = targetIDs
    isBatchTrackerReplaceSheetPresented = true
    requestMainWindowFocus()
  }

  func isTrackerEditorRequestValid(_ request: TrackerEditorRequest) -> Bool {
    guard
      let torrent = torrentsByID[request.torrentID],
      torrent.stableIdentityKey == request.torrentIdentityKey
    else {
      return false
    }
    switch request {
    case .add:
      return true
    case .edit(_, _, let trackerID, let expectedAnnounce):
      let expectedTrimmed = expectedAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
      return torrent.trackerStats.contains(where: {
        $0.id == trackerID
          && $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == expectedTrimmed
      })
    }
  }

  func reconcileInspectedSelection() {
    let newSingleID = selectedTorrentID
    let newIdentityKey = newSingleID.flatMap { torrentsByID[$0]?.stableIdentityKey }
    guard newSingleID != lastInspectedTorrentID || newIdentityKey != lastInspectedTorrentIdentityKey
    else {
      return
    }
    lastInspectedTorrentID = newSingleID
    lastInspectedTorrentIdentityKey = newIdentityKey
    cancelInFlightInspectorDetailsRefresh()
    clearInspectorDetailCaches()
    syncInspectedTorrentHistorySelection()
    if isInspectorPresented, newSingleID != nil {
      scheduleSelectedTorrentInspectorDetailsRefresh()
    }
  }

  func clearInspectorDetailCaches() {
    selectedTorrentFiles = []
    selectedTorrentFileStats = []
    selectedTorrentFilesID = nil
    selectedTorrentFilesIdentityKey = nil
    selectedTorrentFilesLastRefreshedAt = nil
    selectedTorrentPeers = []
    selectedTorrentPeersIdentityKey = nil
    selectedTorrentPieceMap = nil
    selectedTorrentPieceMapIdentityKey = nil
  }

  func clearKeyboardScrollTargetIfHidden() {
    guard let scrollTarget = keyboardScrollTargetID else { return }
    let visibleIDs = Set(filteredTorrents.map(\.id))
    if !visibleIDs.contains(scrollTarget) {
      setKeyboardScrollTarget(nil)
    }
  }

  var errorCount: Int {
    filterCounts.errors
  }

  var activeCount: Int {
    filterCounts.active
  }

  var protectedTorrentCount: Int {
    filterCounts.hitAndRun
  }

  var knownTrackerHosts: [String] {
    var seen = Set<String>()
    for torrent in torrents {
      for host in torrent.allTrackerHosts where !host.isEmpty {
        seen.insert(host)
      }
    }
    for override in hitAndRunPolicy.trackerOverrides where !override.trackerHost.isEmpty {
      seen.insert(override.trackerHost)
    }
    for profile in trackerProfiles {
      for rule in profile.hostRules where !rule.host.isEmpty {
        seen.insert(rule.host)
      }
    }
    return seen.sorted()
  }

  func hitAndRunEvaluation(for torrent: Torrent) -> HitAndRunEvaluation {
    _ = hitAndRunPolicy
    _ = trackerProfiles
    if let cached = hitAndRunEvaluationsByID[torrent.id],
      cached.secondsSeeding == max(0, torrent.secondsSeeding),
      cached.currentRatio.bitPattern == torrent.uploadRatio.bitPattern
    {
      return cached
    }
    return hitAndRunPolicy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
  }

  @discardableResult
  func upsertTrackerOverride(_ override: TrackerHitAndRunOverride) -> Bool {
    let normalized = TrackerHitAndRunOverride.normalizeHost(override.trackerHost)
    guard !normalized.isEmpty else { return false }
    var updatedOverride = override
    updatedOverride.trackerHost = normalized

    var list = hitAndRunPolicy.trackerOverrides
    if let existing = list.first(where: { $0.trackerHost == normalized }),
      existing.id != override.id
    {
      if !list.contains(where: { $0.id == override.id }) {
        // Adding the same host updates the rule without invalidating its links.
        updatedOverride = TrackerHitAndRunOverride(
          id: existing.id, trackerHost: normalized, rule: override.rule
        )
      } else if trackerProfiles.contains(where: { $0.linkedHitAndRunOverrideID == existing.id }) {
        showNotice(
          L10n.string("This host has a linked H&R rule. Edit that rule directly."), style: .error
        )
        return false
      }
    }
    let rawInsertIndex =
      list.firstIndex(where: { $0.id == updatedOverride.id })
      ?? list.firstIndex(where: { $0.trackerHost == normalized })
      ?? list.endIndex
    let removedBeforeInsert =
      list.prefix(rawInsertIndex)
      .filter { $0.id == updatedOverride.id || $0.trackerHost == normalized }
      .count
    list.removeAll { $0.id == updatedOverride.id || $0.trackerHost == normalized }
    let targetIndex = min(max(0, rawInsertIndex - removedBeforeInsert), list.endIndex)
    list.insert(updatedOverride, at: targetIndex)
    hitAndRunPolicy.trackerOverrides = list
    return true
  }

  func removeTrackerOverride(id: UUID) {
    hitAndRunPolicy.trackerOverrides.removeAll { $0.id == id }
  }

  /// Known session download directories keyed by server profile ID for destination checks.
  var sessionDownloadDirsByServerID: [UUID: String] {
    guard let downloadDir = sessionConfig?.downloadDir,
      let normalized = DownloadDirectoryCatalog.normalizePath(downloadDir)
    else {
      return [:]
    }
    return [selectedProfileID: normalized]
  }

  @discardableResult
  func upsertTrackerProfile(
    _ profile: TrackerProfile,
    confirmProtectionChange: (String) -> Bool = { _ in false }
  ) -> Result<TrackerProfile, TrackerProfileValidationError> {
    let validation = TrackerProfileValidator.validate(
      profile,
      existingProfiles: trackerProfiles,
      servers: profiles,
      sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
    )
    guard case .success(let sanitized) = validation else {
      return validation
    }
    let displaced = TrackerProfileValidator.displacedProtections(
      by: sanitized, existingProfiles: trackerProfiles, policy: hitAndRunPolicy
    )
    if !displaced.isEmpty {
      let warning = TrackerProfileValidationError.weakerAliasProtection(displaced)
      guard confirmProtectionChange(warning.localizedDescription) else {
        return .failure(warning)
      }
    }
    var updated = trackerProfiles
    if let index = updated.firstIndex(where: { $0.id == sanitized.id }) {
      updated[index] = sanitized
    } else {
      updated.append(sanitized)
    }
    if let failure = persistTrackerProfiles(updated) {
      return .failure(failure)
    }
    return .success(sanitized)
  }

  @discardableResult
  func removeTrackerProfile(id: UUID) -> Bool {
    persistTrackerProfiles(trackerProfiles.filter { $0.id != id }) == nil
  }

  func holdChangedTrackerDestinations(previousServers: [ServerProfile]) {
    guard !trackerProfiles.isEmpty else { return }
    var updated = trackerProfiles
    for index in updated.indices {
      guard let id = updated[index].serverID,
        let old = previousServers.first(where: { $0.id == id }),
        !profiles.contains(where: { $0.id == id && $0.matchesEndpoint(of: old) })
      else { continue }
      updated[index].unattendedRoutingEnabled = false
      if !updated[index].routingHoldReasons.contains(.unresolvedDestination) {
        updated[index].routingHoldReasons.append(.unresolvedDestination)
      }
    }
    if updated != trackerProfiles {
      persistTrackerProfiles(updated)
    }
  }

  func resolveTrackerPreview(rawTrackers: [String]) -> TrackerResolutionResult {
    TrackerProfileResolver.resolve(
      rawTrackers: rawTrackers,
      profiles: trackerProfiles,
      servers: profiles,
      hitAndRunPolicy: hitAndRunPolicy,
      sessionDownloadDirsByServerID: sessionDownloadDirsByServerID
    )
  }

  var isPTSafe: Bool? {
    guard connectionState.isConnected else { return nil }
    return sessionConfig?.isPTSafe
  }

  var unsafeProtocols: [String] {
    sessionConfig?.unsafeProtocols ?? []
  }

  var downloadDirPresetsForActiveServer: [String] {
    var result: [String] = []
    var seen = Set<String>()

    if let daemonDir = sessionConfig?.downloadDir, !daemonDir.isEmpty {
      if seen.insert(daemonDir).inserted {
        result.append(daemonDir)
      }
    }
    for preset in selectedProfile.downloadDirPresets {
      let trimmed = preset.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, seen.insert(trimmed).inserted {
        result.append(trimmed)
      }
    }
    return result
  }

  struct DirectorySuggestionInputs: Equatable {
    let defaultPath: String?
    let presets: [String]
    let directories: [DiscoveredDownloadDirectory]
  }

  var downloadDirSuggestionsForActiveServer: [DownloadDirectorySuggestion] {
    // Read all observable inputs even on cache hits so an open picker stays subscribed.
    let inputs = DirectorySuggestionInputs(
      defaultPath: sessionConfig?.downloadDir,
      presets: selectedProfile.downloadDirPresets,
      directories: discoveredDownloadDirs
    )
    if let cachedDirectorySuggestions, cachedDirectorySuggestions.inputs == inputs {
      return cachedDirectorySuggestions.values
    }
    directorySuggestionsRecomputeCountForTesting += 1
    let suggestions = DownloadDirectoryCatalog.buildSuggestions(
      sessionDownloadDir: inputs.defaultPath,
      savedPresets: inputs.presets,
      discovered: inputs.directories
    )
    cachedDirectorySuggestions = (inputs, suggestions)
    return suggestions
  }

  func isSavedDownloadDirPreset(_ path: String) -> Bool {
    DownloadDirectoryCatalog.isSavedPresetOrDefault(
      path,
      sessionDownloadDir: sessionConfig?.downloadDir,
      savedPresets: selectedProfile.downloadDirPresets
    )
  }

  func count(for filter: TorrentFilter) -> Int {
    filterCounts.count(for: filter)
  }

}
