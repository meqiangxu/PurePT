import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - Notices

  func showNotice(_ message: String, style: ActionNotice.Style) {
    let redactedMessage = SensitiveTextRedactor.redactSensitiveText(message)
    noticeDismissTask?.cancel()
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if reduceMotion {
      actionNotice = ActionNotice(message: redactedMessage, style: style)
    } else {
      withAnimation(.easeOut(duration: 0.2)) {
        actionNotice = ActionNotice(message: redactedMessage, style: style)
      }
    }
    noticeDismissTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      guard !Task.isCancelled, let self else { return }
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        self.actionNotice = nil
      } else {
        withAnimation(.easeIn(duration: 0.2)) {
          self.actionNotice = nil
        }
      }
    }
  }

  // MARK: - Persistence & Lifecycle Helpers

  static func loadProfiles(
    from userDefaults: UserDefaults,
    credentialStore: any CredentialStoring
  ) -> ProfileLoadResult {
    PurePTStore(userDefaults: userDefaults, credentialStore: credentialStore)
      .loadProfilesWithCredentials()
  }

  func syncCredentialStore(
    for profile: ServerProfile,
    clearStoredPasswordIfEmpty: Bool,
    allowACLReset: Bool = false,
    retryOnFailure: Bool = true
  ) -> CredentialSaveStatus {
    if profile.password.isEmpty
      && serverCredentialFailures[profile.id] != nil
      && !clearStoredPasswordIfEmpty
      && (!retryOnFailure || !pendingCredentialSaveIDs.contains(profile.id))
    {
      // Keeping the password on a new endpoint supersedes a prior pending clear.
      pendingCredentialSaveIDs.remove(profile.id)
      return .skippedUnchangedDueToLoadFailure
    }
    do {
      if allowACLReset && !profile.password.isEmpty {
        try credentialStore.replacePassword(profile.password, for: profile.id)
      } else {
        try credentialStore.savePassword(profile.password, for: profile.id)
      }
      pendingCredentialMigrationIDs.remove(profile.id)
      pendingCredentialSaveIDs.remove(profile.id)
      serverCredentialFailures.removeValue(forKey: profile.id)
      return .saved
    } catch {
      // Retries read the installed profile. A discarded draft would retry its
      // unreadable password placeholder instead, deleting the original item.
      if retryOnFailure {
        pendingCredentialSaveIDs.insert(profile.id)
      }
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to save RPC credential to Keychain: \(errorDesc, privacy: .public)"
      )
      showNotice(
        L10n.format("Could not save RPC password to Keychain: %@", errorDesc),
        style: .error
      )
      return .failed(errorDesc)
    }
  }

  func deleteCredentialFromStore(for profileID: UUID) {
    pendingCredentialMigrationIDs.remove(profileID)
    pendingCredentialSaveIDs.remove(profileID)
    pendingServerPasswordReplacementIDs.remove(profileID)
    serverCredentialFailures.removeValue(forKey: profileID)
    do {
      try credentialStore.deletePassword(for: profileID)
    } catch {
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to delete RPC credential from Keychain: \(errorDesc, privacy: .public)"
      )
    }
  }

  func retryPendingCredentialSavesInternal() {
    guard !pendingCredentialSaveIDs.isEmpty else { return }
    for profile in profiles where pendingCredentialSaveIDs.contains(profile.id) {
      do {
        try credentialStore.savePassword(profile.password, for: profile.id)
        pendingCredentialSaveIDs.remove(profile.id)
        pendingCredentialMigrationIDs.remove(profile.id)
        serverCredentialFailures.removeValue(forKey: profile.id)
        if !profile.password.isEmpty,
          pendingServerPasswordReplacementIDs.remove(profile.id) != nil
        {
          clearRestoredServerPasswordReentry(for: profile.id)
        } else if profile.password.isEmpty {
          pendingServerPasswordReplacementIDs.remove(profile.id)
        }
      } catch {
        let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        Self.logger.debug(
          "Retry saving RPC credential to Keychain failed: \(errorDesc, privacy: .public)"
        )
      }
    }
  }

  func persistProfiles() {
    if !suppressPendingCredentialRetryInPersist && !pendingCredentialSaveIDs.isEmpty {
      retryPendingCredentialSavesInternal()
    }

    if !suppressPendingCredentialRetryInPersist && !pendingCredentialMigrationIDs.isEmpty {
      for profile in profiles where pendingCredentialMigrationIDs.contains(profile.id) {
        guard !profile.password.isEmpty else {
          pendingCredentialMigrationIDs.remove(profile.id)
          continue
        }
        if (try? credentialStore.savePassword(profile.password, for: profile.id)) != nil {
          pendingCredentialMigrationIDs.remove(profile.id)
        }
      }
    }

    do {
      try profileStore.saveProfiles(profiles, pendingMigrationIDs: pendingCredentialMigrationIDs)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to save server profiles: \(errorDesc, privacy: .public)")
      showNotice(
        L10n.format("Could not save server profiles: %@", errorDesc),
        style: .error
      )
      return
    }

    if backgroundAutomationEnabled {
      PurePTAppShortcuts.updateAppShortcutParameters()
    }
  }

  static func loadHitAndRunPolicy(from userDefaults: UserDefaults) -> HitAndRunPolicy {
    PurePTStore(userDefaults: userDefaults).loadHitAndRunPolicy()
  }

  func persistHitAndRunPolicy() {
    do {
      try profileStore.saveHitAndRunPolicy(hitAndRunPolicy)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to save Hit & Run policy: \(errorDesc, privacy: .public)")
      showNotice(
        L10n.format("Could not save Hit & Run policy: %@", errorDesc),
        style: .error
      )
    }
  }

  var hasActiveTrackerOverrides: Bool {
    hitAndRunPolicy.trackerOverrides.contains { $0.rule.hasActiveTargets }
  }

  /// An unreadable profile list can hide a linked rule even on a public or unprobed torrent.
  func canVerifyTrackerProtection(for targets: @autoclosure () -> [Torrent]) -> Bool {
    guard trackerProfilesUnreadable, hitAndRunPolicy.isEnabled, hasActiveTrackerOverrides,
      targets().contains(where: {
        $0.allTrackerHosts.isEmpty
          || !$0.hasTrackerStatsTelemetry
          || hitAndRunPolicy.matchedOverride(for: $0.allTrackerHosts) == nil
      })
    else { return true }
    showNotice(
      L10n.string(
        "Cannot verify H&R protection. Restore tracker profiles before pausing or removing."
      ), style: .error
    )
    return false
  }

  @discardableResult
  func persistTrackerProfiles(_ updated: [TrackerProfile]) -> TrackerProfileValidationError? {
    do {
      try profileStore.saveTrackerProfiles(updated)
      trackerProfilesUnreadable = false
      trackerProfiles = updated
      return nil
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to save tracker profiles: \(errorDesc, privacy: .public)")
      let failure = TrackerProfileValidationError.persistenceFailed(errorDesc)
      showNotice(failure.localizedDescription, style: .error)
      return failure
    }
  }

  /// Preserves unreadable tracker profile data and installs a validated replacement.
  @discardableResult
  func recoverUnreadableTrackerProfiles(
    replacingWith replacement: [TrackerProfile] = []
  ) -> TrackerProfileValidationError? {
    do {
      try profileStore.replaceUnreadableTrackerProfiles(with: replacement)
      trackerProfilesUnreadable = false
      trackerProfiles = replacement
      showNotice(
        L10n.string(
          "Unreadable tracker profile data was preserved and replaced."
        ),
        style: .success
      )
      return nil
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error(
        "Failed to recover unreadable tracker profiles: \(errorDesc, privacy: .public)"
      )
      let failure = TrackerProfileValidationError.persistenceFailed(errorDesc)
      showNotice(failure.localizedDescription, style: .error)
      return failure
    }
  }

  static func loadReclaimCriteria(from userDefaults: UserDefaults) -> ReclaimCriteria {
    guard let data = userDefaults.data(forKey: Keys.reclaimCriteria),
      let decoded = try? JSONDecoder().decode(ReclaimCriteria.self, from: data)
    else {
      return ReclaimCriteria()
    }
    return decoded
  }

  func persistReclaimCriteria() {
    if let data = try? JSONEncoder().encode(reclaimCriteria) {
      userDefaults.set(data, forKey: Keys.reclaimCriteria)
    }
  }

  static func loadWatchFolderSettings(
    from userDefaults: UserDefaults
  ) -> WatchFolderSettings {
    guard let data = userDefaults.data(forKey: Keys.watchFolderSettings),
      let decoded = try? JSONDecoder().decode(WatchFolderSettings.self, from: data)
    else {
      return WatchFolderSettings()
    }
    return decoded
  }

  func persistWatchFolderSettings() {
    if let data = try? JSONEncoder().encode(watchFolderSettings) {
      userDefaults.set(data, forKey: Keys.watchFolderSettings)
    }
  }

  static func loadNotificationSettings(
    from userDefaults: UserDefaults
  ) -> NotificationSettings {
    guard let data = userDefaults.data(forKey: Keys.notificationSettings),
      let decoded = try? JSONDecoder().decode(NotificationSettings.self, from: data)
    else {
      return NotificationSettings()
    }
    return decoded
  }

  var dockTilePresentation: DockTilePresentation {
    DockTilePresentation.build(
      mode: dockBadgeMode,
      isConnected: connectionState.isConnected,
      torrents: torrents,
      totalDownloadSpeed: totalDownloadSpeed
    )
  }

  func syncDockTile() {
    dockTileUpdater.apply(dockTilePresentation)
  }

  func resetDockTile() {
    dockTileUpdater.reset()
  }

  func persistNotificationSettings() {
    if let data = try? JSONEncoder().encode(notificationSettings) {
      userDefaults.set(data, forKey: Keys.notificationSettings)
    }
  }

  static func loadPushNotificationSettings(
    from userDefaults: UserDefaults
  ) -> PushNotificationSettings {
    guard let data = userDefaults.data(forKey: Keys.pushNotificationSettings),
      let decoded = try? JSONDecoder().decode(PushNotificationSettings.self, from: data)
    else {
      return PushNotificationSettings()
    }
    return decoded
  }

  static func loadTrackerQuotaAlertPolicy(
    from userDefaults: UserDefaults
  ) -> TrackerQuotaAlertPolicy {
    guard let data = userDefaults.data(forKey: Keys.trackerQuotaAlertPolicy),
      let decoded = try? JSONDecoder().decode(TrackerQuotaAlertPolicy.self, from: data)
    else {
      return TrackerQuotaAlertPolicy()
    }
    return decoded
  }

  func persistPushNotificationSettings() {
    if let data = try? JSONEncoder().encode(pushNotificationSettings) {
      userDefaults.set(data, forKey: Keys.pushNotificationSettings)
    }
  }

  func persistTrackerQuotaAlertPolicy() {
    if let data = try? JSONEncoder().encode(trackerQuotaAlertPolicy) {
      userDefaults.set(data, forKey: Keys.trackerQuotaAlertPolicy)
    }
  }

  static let logger = Logger(subsystem: "com.purept.app", category: "AppState")

  static func loadTableColumnCustomization(
    from userDefaults: UserDefaults
  ) -> TableColumnCustomization<Torrent> {
    guard let data = userDefaults.data(forKey: Keys.tableColumnCustomization) else {
      return TableColumnCustomization<Torrent>()
    }
    do {
      return try JSONDecoder().decode(TableColumnCustomization<Torrent>.self, from: data)
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      logger.error("Failed to decode table column customization: \(detail, privacy: .public)")
      return TableColumnCustomization<Torrent>()
    }
  }

  func persistTableColumnCustomization() {
    do {
      let data = try JSONEncoder().encode(tableColumnCustomization)
      userDefaults.set(data, forKey: Keys.tableColumnCustomization)
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error("Failed to encode table column customization: \(detail, privacy: .public)")
    }
  }

  struct CategoryGroupsCacheState: Equatable {
    let supportsCategories: Bool
    let serverCategories: [TorrentCategory]
  }

  struct DerivedTorrentSummary {
    let activeCount: Int
    let downloadingCount: Int
    let seedingCount: Int
    let pausedCount: Int
    let errorCount: Int
    let trackerGroups: [TrackerGroup]
    let labelGroups: [LabelGroup]
    let knownLabels: [String]
    let discoveredDownloadDirs: [DiscoveredDownloadDirectory]
  }

  enum InFlightActionKey: Hashable {
    case startStop(TorrentID)
    case startStopAll
    case bandwidth(TorrentID)
    case queue(TorrentID)
    case queueAll
    case fileWanted(torrentID: TorrentID, fileIndex: Int)
    case filePriority(torrentID: TorrentID, fileIndex: Int)

    var torrentID: TorrentID? {
      switch self {
      case .startStop(let id), .bandwidth(let id), .queue(let id):
        return id
      case .fileWanted(let torrentID, _), .filePriority(let torrentID, _):
        return torrentID
      case .startStopAll, .queueAll:
        return nil
      }
    }
  }

  var hasActiveStartStopAction: Bool {
    inFlightActionKeys.contains { key in
      switch key {
      case .startStop, .startStopAll:
        return true
      case .bandwidth, .queue, .queueAll, .fileWanted, .filePriority:
        return false
      }
    }
  }

  struct OptimisticTorrentOverlay {
    var status: TorrentStatus?
    var rateDownload: Int64?
    var rateUpload: Int64?
    var eta: Int64?
    var bandwidthUpdate: TorrentBandwidthUpdate?
    var queuePosition: Int?

    var isEmpty: Bool {
      status == nil
        && rateDownload == nil
        && rateUpload == nil
        && eta == nil
        && bandwidthUpdate == nil
        && queuePosition == nil
    }

    func applying(to torrent: Torrent) -> Torrent {
      torrent.updatingOptimisticFields(
        status: status,
        rateDownload: rateDownload,
        rateUpload: rateUpload,
        eta: eta,
        downloadLimited: bandwidthUpdate?.downloadLimited,
        downloadLimit: bandwidthUpdate?.downloadLimit,
        uploadLimited: bandwidthUpdate?.uploadLimited,
        uploadLimit: bandwidthUpdate?.uploadLimit,
        honorsSessionLimits: bandwidthUpdate?.honorsSessionLimits,
        bandwidthPriority: bandwidthUpdate?.bandwidthPriority,
        queuePosition: queuePosition
      )
    }
  }

  func invalidateFilteredTorrentsCache() {
    cachedFilteredTorrents = nil
    cachedFilteredTorrentIDSet = nil
    cachedSelectedTorrents = nil
    invalidateSelectedLabelsCache()
  }

  private struct ReclaimChange: Equatable {
    static let none = ReclaimChange()
    static let payload = ReclaimChange(
      invalidatesReport: true,
      invalidatesPayload: true,
      invalidatesRemovalSafety: true
    )

    var invalidatesReport: Bool = false
    var invalidatesPayload: Bool = false
    var invalidatesRemovalSafety: Bool = false

    mutating func include(_ torrent: Torrent, previous: Torrent?) {
      if invalidatesPayload && invalidatesReport && invalidatesRemovalSafety { return }
      guard let previous, SeedingReclaimer.payloadGroupingFieldsMatch(previous, torrent) else {
        self = .payload
        return
      }
      if !invalidatesRemovalSafety
        && !AppState.removalSafetyMetadataMatches(previous, torrent)
      {
        invalidatesRemovalSafety = true
      }
      if !invalidatesReport && !SeedingReclaimer.reclaimRelevantFieldsMatch(previous, torrent) {
        invalidatesReport = true
      }
    }
  }

  nonisolated private static func removalSafetyMetadataMatches(
    _ lhs: Torrent,
    _ rhs: Torrent
  ) -> Bool {
    lhs.transmissionID == rhs.transmissionID
      && lhs.addedDate.bitPattern == rhs.addedDate.bitPattern
      && lhs.totalSize == rhs.totalSize
  }

  private func invalidateReclaimCaches(for change: ReclaimChange) {
    guard change != .none else { return }
    if change.invalidatesRemovalSafety {
      removalSafetyRevision &+= 1
      if pendingRemoval != nil || isDiskReclaimerPresented {
        removalSafetyFingerprintRecomputeCountForTesting += 1
        cachedRemovalSafetyFingerprint = (
          removalSafetyRevision,
          RemovalSafetyKey.PayloadFingerprint(torrents: untrackedTorrents)
        )
      } else {
        cachedRemovalSafetyFingerprint = nil
      }
    }
    if change.invalidatesPayload {
      activePayloadGrouping?.cancel()
      activePayloadGrouping = nil
      cachedPayloadGroups = nil
      payloadGroupingRevision &+= 1
    }
    if change.invalidatesReport {
      cachedReclaimReport = nil
      cancelActiveReclaimReportBuild()
      reclaimInputsRevision &+= 1
    }
  }

  private static func directoryInputsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.downloadDir == rhs.downloadDir && lhs.addedDate == rhs.addedDate
  }

  func rebuildTorrentIndexesAndDerivedCaches(previous: [Torrent]) {
    var change: ReclaimChange =
      previous.count == torrents.count && torrentsByID.count == previous.count ? .none : .payload
    var index: [TorrentID: Torrent] = [:]
    index.reserveCapacity(torrents.count)
    // Compare rows during indexing. A hash alone may identify multiple Transmission rows.
    var reuseDirectories = previous.count == torrents.count
    var reuseCategories = previous.count == torrents.count
    var reuseTrackerFailureEvidence =
      previous.count == torrents.count && torrentsByID.count == previous.count
    for (offset, torrent) in torrents.enumerated() {
      index[torrent.id] = torrent
      if change != .payload {
        change.include(torrent, previous: torrentsByID[torrent.id])
        if !change.invalidatesRemovalSafety && previous[offset].id != torrent.id {
          change.invalidatesRemovalSafety = true
        }
      }
      if reuseDirectories && !Self.directoryInputsMatch(previous[offset], torrent) {
        reuseDirectories = false
      }
      if reuseCategories && previous[offset].category != torrent.category {
        reuseCategories = false
      }
      let prevTorrent: Torrent? =
        previous.count == torrents.count ? previous[offset] : torrentsByID[torrent.id]
      if let prevTorrent {
        let matchesTrackerEvidence = TrackerFailureTracker.evidenceMatches(prevTorrent, torrent)
        syncHealthyTrackerSuccessIfNeeded(
          previous: prevTorrent,
          current: torrent,
          evidenceMatches: matchesTrackerEvidence
        )
        if reuseTrackerFailureEvidence && !matchesTrackerEvidence {
          reuseTrackerFailureEvidence = false
        }
      }
    }
    if !reuseTrackerFailureEvidence {
      fleetBridge.trackerFailureEvidenceDirty = true
    }
    untrackedTorrents = torrents
    invalidateReclaimCaches(for: index.count == torrents.count ? change : .payload)
    torrentsByID = index
    torrentDeltaIdentityIndex = TorrentDeltaIdentityIndex(torrents: torrents)
    torrentSearchIndex.invalidate()
    cachedDerivedSummary = nil
    cachedSeedingAggregation = nil
    cachedSeedingAnalytics = nil
    invalidateActiveFleetSummaries()
    fleetBridge.invalidateActiveFleetDisambiguators()
    invalidateFilteredTorrentsCache()
    rebuildHitAndRunEvaluations()
    selectionObservationStore.prune(retaining: { torrentsByID[$0] != nil })
    syncStructuralSummaryCaches(
      reuseDirectories: reuseDirectories,
      reuseCategories: reuseCategories
    )
    syncFleetTelemetryCaches()
    fleetSearchRevision &+= 1
    fleetBrowserRevision &+= 1
  }

  private static func derivedSummaryContributionMatches(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.isActive == rhs.isActive
      && lhs.status.isDownloadingGroup == rhs.status.isDownloadingGroup
      && lhs.status.isSeedingGroup == rhs.status.isSeedingGroup
      && lhs.status.isPaused == rhs.status.isPaused
      && lhs.hasError == rhs.hasError
      && lhs.hasTrackerAnnounceError == rhs.hasTrackerAnnounceError
      && lhs.primaryTrackerHost == rhs.primaryTrackerHost
      && lhs.labels == rhs.labels
  }

  private static func fleetSearchRelevantFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    TorrentSearchIndex.searchableFieldsMatch(lhs, rhs)
      && lhs.status == rhs.status
      && lhs.hasError == rhs.hasError
      && lhs.error == rhs.error
      && lhs.errorString == rhs.errorString
  }

  private static func fleetBrowserStructuralFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.fleetBrowserStructuralFieldsMatch(rhs)
  }

  private static func fleetBrowserVolatileFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.fleetBrowserVolatileFieldsMatch(rhs)
  }

  private func matchesSidebarFilterKey(_ previous: Torrent, _ next: Torrent) -> Bool {
    switch sidebarFilter {
    case .status(.all):
      return true
    case .status(.hitAndRun):
      // Checked via applyIncrementalHitAndRunUpdate to avoid duplicate policy evaluation.
      return true
    case .status(let filter):
      return filter.matches(previous, policy: hitAndRunPolicy, trackerProfiles: trackerProfiles)
        == filter.matches(next, policy: hitAndRunPolicy, trackerProfiles: trackerProfiles)
    case .tracker(let host):
      let prevMatches = previous.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
      let nextMatches = next.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
      return prevMatches == nextMatches
    case .category(let category):
      return previous.hasCategory(category) == next.hasCategory(category)
    case .uncategorized:
      return previous.isUncategorized == next.isUncategorized
    case .label(let label):
      return previous.hasLabel(label) == next.hasLabel(label)
    }
  }

  private static let maxSparseReorderChangedRows = 64

  @discardableResult
  private func refreshCachedFilteredTorrentsValues(changedTorrents: [Torrent]) -> Int? {
    cachedSelectedTorrents = nil
    guard !changedTorrents.isEmpty else { return nil }
    guard var refreshed = cachedFilteredTorrents else {
      if !selectedTorrentIDs.isEmpty {
        invalidateSelectedLabelsCache()
      }
      return nil
    }
    if changedTorrents.count == 1, let single = changedTorrents.first,
      let cachedIDSet = cachedFilteredTorrentIDSet,
      !cachedIDSet.contains(single.id)
    {
      return nil
    }
    cachedFilteredTorrents = nil
    let checkSelectedLabels = !selectedTorrentIDs.isEmpty
    var selectedLabelsDidChange = false
    var singleUpdatedIndex: Int?
    if changedTorrents.count == 1, let single = changedTorrents.first {
      if let index = refreshed.firstIndex(where: { $0.id == single.id }) {
        if checkSelectedLabels && selectedTorrentIDs.contains(single.id)
          && refreshed[index].labels != single.labels
        {
          selectedLabelsDidChange = true
        }
        refreshed[index] = single
        singleUpdatedIndex = index
      }
    } else if changedTorrents.count >= refreshed.count / 2 {
      for index in refreshed.indices {
        if let updated = torrentsByID[refreshed[index].id] {
          if checkSelectedLabels && !selectedLabelsDidChange
            && selectedTorrentIDs.contains(updated.id)
            && refreshed[index].labels != updated.labels
          {
            selectedLabelsDidChange = true
          }
          refreshed[index] = updated
        }
      }
    } else {
      var changedByID: [TorrentID: Torrent] = [:]
      changedByID.reserveCapacity(changedTorrents.count)
      let cachedIDSet = cachedFilteredTorrentIDSet
      for torrent in changedTorrents {
        if let cachedIDSet, !cachedIDSet.contains(torrent.id) {
          continue
        }
        changedByID[torrent.id] = torrent
      }
      if !changedByID.isEmpty {
        for index in refreshed.indices {
          if let updated = changedByID[refreshed[index].id] {
            if checkSelectedLabels && !selectedLabelsDidChange
              && selectedTorrentIDs.contains(updated.id)
              && refreshed[index].labels != updated.labels
            {
              selectedLabelsDidChange = true
            }
            refreshed[index] = updated
          }
        }
      }
    }
    cachedFilteredTorrents = refreshed
    if selectedLabelsDidChange {
      invalidateSelectedLabelsCache()
    }
    return singleUpdatedIndex
  }

  /// Incrementally reorders `cachedFilteredTorrents` when a small number of visible rows changed
  /// sort keys without any membership changes.
  ///
  /// Returns `false` when the cache is unavailable, ambiguous, or exceeds the sparse threshold so
  /// the caller falls back cleanly to a full invalidation and sort.
  private func reorderCachedFilteredTorrents(
    changedTorrents: [Torrent],
    sortKeyChangedIDs: [TorrentID],
    comparator: TorrentSortComparator
  ) -> Bool {
    guard !sortKeyChangedIDs.isEmpty,
      let existingCount = cachedFilteredTorrents?.count,
      let cachedIDSetCount = cachedFilteredTorrentIDSet?.count,
      existingCount == cachedIDSetCount,
      sortKeyChangedIDs.count <= Self.maxSparseReorderChangedRows,
      sortKeyChangedIDs.count * 8 <= existingCount
    else {
      return false
    }

    let singleUpdatedIndex = refreshCachedFilteredTorrentsValues(changedTorrents: changedTorrents)
    guard var refreshed = cachedFilteredTorrents else { return false }
    cachedFilteredTorrents = nil

    if sortKeyChangedIDs.count == 1, let movedID = sortKeyChangedIDs.first {
      let oldIndex: Int
      if let singleUpdatedIndex,
        singleUpdatedIndex < refreshed.count,
        refreshed[singleUpdatedIndex].id == movedID
      {
        oldIndex = singleUpdatedIndex
      } else if let found = refreshed.firstIndex(where: { $0.id == movedID }) {
        oldIndex = found
      } else {
        cachedFilteredTorrents = refreshed
        return false
      }
      let moved = refreshed[oldIndex]
      let leftOK =
        oldIndex == 0 || comparator.compare(refreshed[oldIndex - 1], moved) != .orderedDescending
      let rightOK =
        oldIndex == refreshed.count - 1
        || comparator.compare(moved, refreshed[oldIndex + 1]) != .orderedDescending
      if !(leftOK && rightOK) {
        let targetIndex: Int
        if oldIndex > 0 && comparator.compare(moved, refreshed[oldIndex - 1]) == .orderedAscending {
          var lo = 0
          var hi = oldIndex
          while lo < hi {
            let mid = lo + (hi - lo) / 2
            if comparator.compare(refreshed[mid], moved) == .orderedAscending {
              lo = mid + 1
            } else {
              hi = mid
            }
          }
          targetIndex = lo
        } else {
          var lo = oldIndex + 1
          var hi = refreshed.count
          while lo < hi {
            let mid = lo + (hi - lo) / 2
            if comparator.compare(refreshed[mid], moved) == .orderedAscending {
              lo = mid + 1
            } else {
              hi = mid
            }
          }
          targetIndex = lo - 1
        }
        if targetIndex < oldIndex {
          refreshed.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let movedValue = (base + oldIndex).move()
            (base + targetIndex + 1).moveInitialize(
              from: base + targetIndex,
              count: oldIndex - targetIndex
            )
            (base + targetIndex).initialize(to: movedValue)
          }
        } else if targetIndex > oldIndex {
          refreshed.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let movedValue = (base + oldIndex).move()
            (base + oldIndex).moveInitialize(
              from: base + oldIndex + 1,
              count: targetIndex - oldIndex
            )
            (base + targetIndex).initialize(to: movedValue)
          }
        }
      }
      cachedFilteredTorrents = refreshed
      filteredTorrentsSparseReorderCountForTesting += 1
      return true
    }

    let movedIDSet = Set(sortKeyChangedIDs)
    var stable: [Torrent] = []
    stable.reserveCapacity(max(0, refreshed.count - movedIDSet.count))
    var moved: [Torrent] = []
    moved.reserveCapacity(movedIDSet.count)
    for torrent in refreshed {
      if movedIDSet.contains(torrent.id) {
        moved.append(torrent)
      } else {
        stable.append(torrent)
      }
    }
    guard moved.count == movedIDSet.count else {
      cachedFilteredTorrents = nil
      return false
    }
    moved.sort { comparator.compare($0, $1) == .orderedAscending }
    var merged: [Torrent] = []
    merged.reserveCapacity(refreshed.count)
    var stableIndex = 0
    var movedIndex = 0
    while stableIndex < stable.count && movedIndex < moved.count {
      if comparator.compare(stable[stableIndex], moved[movedIndex]) != .orderedDescending {
        merged.append(stable[stableIndex])
        stableIndex += 1
      } else {
        merged.append(moved[movedIndex])
        movedIndex += 1
      }
    }
    if stableIndex < stable.count {
      merged.append(contentsOf: stable[stableIndex...])
    }
    if movedIndex < moved.count {
      merged.append(contentsOf: moved[movedIndex...])
    }
    cachedFilteredTorrents = merged
    filteredTorrentsSparseReorderCountForTesting += 1
    return true
  }

  func applyDeltaTorrents(
    _ merged: [Torrent],
    changedTorrents: [Torrent],
    removedIDs: [TorrentID],
    reboundIdentityIndex: TorrentDeltaIdentityIndex? = nil
  ) {
    let previousCount = torrents.count
    let hadDuplicateTorrentIDs = torrentsByID.count != previousCount
    let reboundIndex: TorrentDeltaIdentityIndex?
    if let reboundIdentityIndex, reboundIdentityIndex.matches(merged) {
      reboundIndex = reboundIdentityIndex
    } else {
      let previousTorrents = torrents
      reboundIndex = torrentDeltaIdentityIndex?.rebindingAfterInPlaceUpdates(
        from: previousTorrents,
        to: merged,
        changedTorrents: changedTorrents,
        removedIDs: removedIDs
      )
    }
    suppressTorrentsDidSetRebuild = true
    torrents = merged
    suppressTorrentsDidSetRebuild = false
    // An equal full sync skips didSet, so restore the fast path on the structural tick.
    torrentDeltaIdentityIndex = reboundIndex ?? TorrentDeltaIdentityIndex(torrents: merged)

    let currentLocaleID = L10n.currentLocale
    let hasSearchQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let shouldUpdateSearchIndex = torrentSearchIndex.isBuilt
    // Distinct Transmission rows can share a hash, so ID-based refresh needs a unique index.
    let hasUniqueIndexAndStableCount =
      removedIDs.isEmpty
      && torrentsByID.count == previousCount
      && previousCount == merged.count
    var canPreserveFilteredCache =
      cachedFilteredTorrents != nil
      && cachedFilteredTorrentIDSet != nil
      && hasUniqueIndexAndStableCount
      && (!hasSearchQuery
        || (shouldUpdateSearchIndex && torrentSearchIndex.localeIdentifier == currentLocaleID))
    var canPreserveDerivedSummary = cachedDerivedSummary != nil && hasUniqueIndexAndStableCount
    let activeComparator = TorrentSortComparator(
      column: sortOption,
      order: sortAscending ? .forward : .reverse
    )
    let cachedVisibleIDSet = canPreserveFilteredCache ? cachedFilteredTorrentIDSet : nil
    let isSortFrozen = isLiveSortOrderFrozen
    var sortKeyChangedVisibleIDs: [TorrentID] = []
    var seenSortKeyChangedIDs: Set<TorrentID> = []

    var fleetSearchRelevantChanged = !removedIDs.isEmpty
    var fleetBrowserStructuralChanged = !removedIDs.isEmpty
    var fleetBrowserVolatileChanged = false
    var fleetBrowserVolatileChangedIDs: [TorrentID] = []
    var reclaimChange: ReclaimChange =
      removedIDs.isEmpty && !hadDuplicateTorrentIDs ? .none : .payload
    var activityChanged = false
    var reuseDirectories = hasUniqueIndexAndStableCount
    var reuseCategories = hasUniqueIndexAndStableCount
    var trackerFailureEvidenceChanged =
      !removedIDs.isEmpty || hadDuplicateTorrentIDs || previousCount != merged.count
    var searchableUpdated: [Torrent] = []
    if shouldUpdateSearchIndex {
      searchableUpdated.reserveCapacity(changedTorrents.count)
    }

    let removedIDSet = removedIDs.isEmpty ? Set<TorrentID>() : Set(removedIDs)
    var seedingAnalyticsChanged = hadDuplicateTorrentIDs
    var canIncrementallyUpdateSeedingAnalytics =
      cachedSeedingAggregation != nil
      && cachedSeedingAggregation?.locale == currentLocaleID
      && !hadDuplicateTorrentIDs
      && torrentsByID.count == previousCount
      && previousCount - removedIDSet.count == merged.count
    var seedingDeltas: [(previous: Torrent, current: Torrent)] = []
    var seenDeltaIDs: Set<TorrentID> = []
    var removedSeedingTorrents: [Torrent] = []
    if !removedIDSet.isEmpty {
      if canIncrementallyUpdateSeedingAnalytics {
        removedSeedingTorrents.reserveCapacity(removedIDSet.count)
      }
      for id in removedIDSet {
        if let previous = torrentsByID[id] {
          seedingAnalyticsChanged = true
          if canIncrementallyUpdateSeedingAnalytics {
            removedSeedingTorrents.append(previous)
          }
        } else {
          canIncrementallyUpdateSeedingAnalytics = false
        }
      }
    }

    for torrent in changedTorrents {
      if canIncrementallyUpdateSeedingAnalytics
        && (removedIDSet.contains(torrent.id) || !seenDeltaIDs.insert(torrent.id).inserted)
      {
        canIncrementallyUpdateSeedingAnalytics = false
      }
      guard let previous = torrentsByID[torrent.id] else {
        reuseDirectories = false
        reuseCategories = false
        trackerFailureEvidenceChanged = true
        fleetSearchRelevantChanged = true
        reclaimChange = .payload
        canPreserveFilteredCache = false
        canPreserveDerivedSummary = false
        seedingAnalyticsChanged = true
        canIncrementallyUpdateSeedingAnalytics = false
        if shouldUpdateSearchIndex {
          searchableUpdated.append(torrent)
        }
        continue
      }
      if reuseCategories && previous.category != torrent.category {
        reuseCategories = false
      }
      let matchesTrackerEvidence = TrackerFailureTracker.evidenceMatches(previous, torrent)
      syncHealthyTrackerSuccessIfNeeded(
        previous: previous,
        current: torrent,
        evidenceMatches: matchesTrackerEvidence
      )
      if !trackerFailureEvidenceChanged && !matchesTrackerEvidence {
        trackerFailureEvidenceChanged = true
      }
      if !SeedingAnalyticsBuilder.aggregationContributionMatches(previous, torrent) {
        seedingAnalyticsChanged = true
        if canIncrementallyUpdateSeedingAnalytics {
          seedingDeltas.append((previous: previous, current: torrent))
        }
      }
      reclaimChange.include(torrent, previous: previous)
      if reuseDirectories && !Self.directoryInputsMatch(previous, torrent) {
        reuseDirectories = false
        // The derived summary also contains the discovered download directories.
        canPreserveDerivedSummary = false
      }
      if !fleetSearchRelevantChanged && !Self.fleetSearchRelevantFieldsMatch(previous, torrent) {
        fleetSearchRelevantChanged = true
      }
      if !fleetBrowserStructuralChanged
        && !Self.fleetBrowserStructuralFieldsMatch(previous, torrent)
      {
        fleetBrowserStructuralChanged = true
      }
      if !Self.fleetBrowserVolatileFieldsMatch(previous, torrent) {
        fleetBrowserVolatileChanged = true
        fleetBrowserVolatileChangedIDs.append(torrent.id)
      }
      if canPreserveDerivedSummary && !Self.derivedSummaryContributionMatches(previous, torrent) {
        canPreserveDerivedSummary = false
      }
      if previous.isActive != torrent.isActive {
        activityChanged = true
      }
      let searchableMatch =
        (shouldUpdateSearchIndex || (canPreserveFilteredCache && hasSearchQuery))
        ? TorrentSearchIndex.searchableFieldsMatch(previous, torrent)
        : true
      if shouldUpdateSearchIndex && !searchableMatch {
        searchableUpdated.append(torrent)
      }
      if canPreserveFilteredCache {
        let filterUnchanged: Bool
        if case .status(.hitAndRun) = sidebarFilter {
          if let previousEval = hitAndRunEvaluationsByID[torrent.id],
            previousEval.secondsSeeding == max(0, previous.secondsSeeding),
            previousEval.currentRatio.bitPattern == previous.uploadRatio.bitPattern
          {
            filterUnchanged = true
          } else {
            filterUnchanged = false
          }
        } else {
          filterUnchanged = matchesSidebarFilterKey(previous, torrent)
        }
        if !filterUnchanged || (hasSearchQuery && !searchableMatch) {
          canPreserveFilteredCache = false
        } else if !isSortFrozen,
          let cachedVisibleIDSet,
          cachedVisibleIDSet.contains(torrent.id),
          !activeComparator.sortKeyMatches(previous, torrent)
        {
          if sortKeyChangedVisibleIDs.count < Self.maxSparseReorderChangedRows {
            if seenSortKeyChangedIDs.insert(torrent.id).inserted {
              sortKeyChangedVisibleIDs.append(torrent.id)
            }
          } else {
            canPreserveFilteredCache = false
          }
        }
      }
    }

    for id in removedIDs {
      torrentsByID.removeValue(forKey: id)
    }
    if shouldUpdateSearchIndex {
      torrentSearchIndex.applyDelta(
        allTorrents: merged,
        updated: searchableUpdated,
        removedIDs: removedIDs,
        localeIdentifier: currentLocaleID
      )
    }
    for torrent in changedTorrents {
      torrentsByID[torrent.id] = torrent
    }
    let hrProtectedChanged = applyIncrementalHitAndRunUpdate(
      updated: changedTorrents,
      removedIDs: removedIDs
    )
    if case .status(.hitAndRun) = sidebarFilter, hrProtectedChanged {
      canPreserveFilteredCache = false
    }
    if !removedIDs.isEmpty {
      selectionObservationStore.prune(removedIDs: removedIDs)
    }
    if trackerFailureEvidenceChanged {
      fleetBridge.trackerFailureEvidenceDirty = true
    }
    if !canPreserveDerivedSummary {
      cachedDerivedSummary = nil
    }
    invalidateReclaimCaches(for: torrentsByID.count == merged.count ? reclaimChange : .payload)
    if seedingAnalyticsChanged {
      if canIncrementallyUpdateSeedingAnalytics,
        let cachedAgg = cachedSeedingAggregation,
        let updatedAgg = SeedingAnalyticsBuilder.updating(
          aggregation: cachedAgg.aggregation,
          deltas: seedingDeltas,
          removed: removedSeedingTorrents
        )
      {
        cachedSeedingAggregation = CachedSeedingAggregation(
          locale: cachedAgg.locale,
          aggregation: updatedAgg
        )
        seedingAnalyticsIncrementalUpdateCountForTesting += 1
      } else {
        cachedSeedingAggregation = nil
      }
      cachedSeedingAnalytics = nil
    }
    invalidateActiveFleetSummaries()
    if canPreserveFilteredCache {
      if !sortKeyChangedVisibleIDs.isEmpty {
        if !reorderCachedFilteredTorrents(
          changedTorrents: changedTorrents,
          sortKeyChangedIDs: sortKeyChangedVisibleIDs,
          comparator: activeComparator
        ) {
          invalidateFilteredTorrentsCache()
        }
      } else {
        refreshCachedFilteredTorrentsValues(changedTorrents: changedTorrents)
      }
    } else {
      invalidateFilteredTorrentsCache()
    }
    syncStructuralSummaryCaches(
      reuseDirectories: reuseDirectories,
      reuseCategories: reuseCategories
    )
    syncFleetTelemetryCaches()
    if fleetSearchRelevantChanged {
      fleetSearchRevision &+= 1
      fleetBrowserRevision &+= 1
      fleetBridge.invalidateActiveFleetDisambiguators()
    } else if fleetBrowserStructuralChanged {
      fleetBrowserRevision &+= 1
      fleetBridge.invalidateActiveFleetDisambiguators()
      if activityChanged {
        fleetActivityRevision &+= 1
      }
    } else {
      if fleetBrowserVolatileChanged {
        fleetBridge.recordPendingFleetRateChanges(
          fleetBrowserVolatileChangedIDs,
          totalTorrentCount: merged.count
        )
        fleetBrowserRateRevision &+= 1
      }
      if activityChanged {
        fleetActivityRevision &+= 1
      }
    }
  }

  internal func applyDeltaTorrentsForTesting(
    _ merged: [Torrent],
    changedTorrents: [Torrent],
    removedIDs: [TorrentID] = []
  ) {
    applyDeltaTorrents(merged, changedTorrents: changedTorrents, removedIDs: removedIDs)
  }

  func syncStructuralSummaryCaches(
    reuseDirectories: Bool = false,
    reuseCategories: Bool = true
  ) {
    let summary = resolvedDerivedSummary(reuseDirectories: reuseDirectories)
    let nextFilterCounts = SidebarFilterCounts(
      all: torrents.count,
      active: summary.activeCount,
      downloading: summary.downloadingCount,
      seeding: summary.seedingCount,
      hitAndRun: cachedProtectedTorrentCount,
      paused: summary.pausedCount,
      errors: summary.errorCount
    )
    if nextFilterCounts != filterCounts {
      filterCounts = nextFilterCounts
    }
    if summary.trackerGroups != trackerGroups {
      trackerGroups = summary.trackerGroups
    }
    if summary.labelGroups != labelGroups {
      labelGroups = summary.labelGroups
    }
    if summary.knownLabels != knownLabels {
      knownLabels = summary.knownLabels
    }
    if summary.discoveredDownloadDirs != discoveredDownloadDirs {
      discoveredDownloadDirs = summary.discoveredDownloadDirs
    }
    syncCategoryGroupsIfNeeded(reuseCategories: reuseCategories)
    let nextHasAny = !torrents.isEmpty
    if nextHasAny != hasAnyTorrents {
      hasAnyTorrents = nextHasAny
    }
    syncSelectionAndFilterSummaryCaches()
  }

  func syncSelectionAndFilterSummaryCaches() {
    let currentLocaleID = L10n.currentLocale
    if torrentSearchIndex.isBuilt && torrentSearchIndex.localeIdentifier != currentLocaleID {
      torrentSearchIndex.invalidate()
    }
    let locale = Locale(identifier: currentLocaleID)
    let preparedQuery = TorrentSearchIndex.prepareQuery(searchQuery, locale: locale)

    let needsVisibilityScanForFiltered = cachedFilteredTorrents == nil && !preparedQuery.isEmpty
    let needsVisibilityScanForSelection =
      !selectedTorrentIDs.isEmpty
      && cachedFilteredTorrentIDSet == nil
      && !preparedQuery.isEmpty
    if needsVisibilityScanForFiltered || needsVisibilityScanForSelection {
      torrentSearchIndex.ensureBuilt(
        torrents: torrents,
        localeIdentifier: currentLocaleID
      )
    }

    func isVisible(_ torrent: Torrent) -> Bool {
      guard matchesSidebarFilter(torrent) else { return false }
      guard !preparedQuery.isEmpty else { return true }
      return torrentSearchIndex.matches(torrent: torrent, preparedQuery: preparedQuery)
    }

    let nextHasFiltered: Bool
    if let cached = cachedFilteredTorrents {
      nextHasFiltered = !cached.isEmpty
    } else if preparedQuery.isEmpty
      && hitAndRunForecastFilterIDs == nil
      && askPurePTFilterState == nil
    {
      switch sidebarFilter {
      case .status(let filter):
        nextHasFiltered = filterCounts.count(for: filter) > 0
      case .tracker, .category, .uncategorized, .label:
        nextHasFiltered = torrents.contains { matchesSidebarFilter($0) }
      }
    } else {
      nextHasFiltered = torrents.contains(where: isVisible)
    }
    if nextHasFiltered != hasFilteredTorrents {
      hasFilteredTorrents = nextHasFiltered
    }

    var visibleSelectedCount = 0
    var allPaused = true
    if !selectedTorrentIDs.isEmpty {
      let cachedIDSet = cachedFilteredTorrentIDSet
      for id in selectedTorrentIDs {
        guard let torrent = torrentsByID[id] else { continue }
        let visible = cachedIDSet?.contains(id) ?? isVisible(torrent)
        guard visible else { continue }
        visibleSelectedCount += 1
        if !torrent.status.isPaused {
          allPaused = false
        }
      }
    }
    let nextHasSelected = visibleSelectedCount > 0
    let nextAllSelectedPaused = nextHasSelected && allPaused
    if nextHasSelected != hasSelectedTorrents {
      hasSelectedTorrents = nextHasSelected
    }
    if nextAllSelectedPaused != allSelectedTorrentsPaused {
      allSelectedTorrentsPaused = nextAllSelectedPaused
    }
  }

  func applyOptimisticTorrentUpdates(_ updatedByID: [TorrentID: Torrent]) {
    guard !updatedByID.isEmpty else { return }
    var nextTorrents: [Torrent] = []
    nextTorrents.reserveCapacity(torrents.count)
    var changedTorrents: [Torrent] = []
    for existing in torrents {
      if let updated = updatedByID[existing.id], updated != existing {
        nextTorrents.append(updated)
        changedTorrents.append(updated)
      } else {
        nextTorrents.append(existing)
      }
    }
    guard !changedTorrents.isEmpty else { return }
    applyDeltaTorrents(
      nextTorrents,
      changedTorrents: changedTorrents,
      removedIDs: []
    )
    reconcileInspectedSelection()
  }

  private func resolvedDerivedSummary(reuseDirectories: Bool) -> DerivedTorrentSummary {
    _ = torrents
    if let cached = cachedDerivedSummary {
      return cached
    }

    var activeCount = 0
    var downloadingCount = 0
    var seedingCount = 0
    var pausedCount = 0
    var errorCount = 0
    var countsByHost: [String: (total: Int, errors: Int)] = [:]
    var countsByLabelKey: [String: (displayName: String, count: Int)] = [:]
    var directoryStats: [String: (count: Int, latestAddedDate: TimeInterval)] = [:]

    for torrent in torrents {
      if torrent.isActive { activeCount += 1 }
      if torrent.status.isDownloadingGroup { downloadingCount += 1 }
      if torrent.status.isSeedingGroup { seedingCount += 1 }
      if torrent.status.isPaused { pausedCount += 1 }
      if torrent.hasError { errorCount += 1 }

      if let host = torrent.primaryTrackerHost, !host.isEmpty {
        var entry = countsByHost[host] ?? (total: 0, errors: 0)
        entry.total += 1
        if torrent.hasTrackerAnnounceError {
          entry.errors += 1
        }
        countsByHost[host] = entry
      }

      var seenForTorrent = Set<String>()
      for label in torrent.labels {
        let key = label.lowercased()
        guard seenForTorrent.insert(key).inserted else { continue }
        if var existing = countsByLabelKey[key] {
          if label < existing.displayName {
            existing.displayName = label
          }
          existing.count += 1
          countsByLabelKey[key] = existing
        } else {
          countsByLabelKey[key] = (displayName: label, count: 1)
        }
      }

      if !reuseDirectories,
        let dirPath = DownloadDirectoryCatalog.normalizePath(torrent.downloadDir)
      {
        let addedDate = torrent.addedDate.isFinite ? torrent.addedDate : 0
        if var existing = directoryStats[dirPath] {
          existing.count += 1
          existing.latestAddedDate = max(existing.latestAddedDate, addedDate)
          directoryStats[dirPath] = existing
        } else {
          directoryStats[dirPath] = (count: 1, latestAddedDate: addedDate)
        }
      }
    }

    let trackerGroups = countsByHost.map { host, entry in
      TrackerGroup(host: host, torrentCount: entry.total, errorCount: entry.errors)
    }
    .sorted { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }

    let labelGroups = countsByLabelKey.values
      .map { LabelGroup(name: $0.displayName, torrentCount: $0.count) }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

    let directories: [DiscoveredDownloadDirectory]
    if reuseDirectories {
      directories = discoveredDownloadDirs
    } else {
      directorySummaryRecomputeCountForTesting += 1
      directories = DownloadDirectoryCatalog.sortedDiscoveredDirectories(from: directoryStats)
    }

    let summary = DerivedTorrentSummary(
      activeCount: activeCount,
      downloadingCount: downloadingCount,
      seedingCount: seedingCount,
      pausedCount: pausedCount,
      errorCount: errorCount,
      trackerGroups: trackerGroups,
      labelGroups: labelGroups,
      knownLabels: labelGroups.map(\.name),
      discoveredDownloadDirs: directories
    )
    cachedDerivedSummary = summary
    derivedSummaryRecomputeCountForTesting += 1
    return summary
  }

  func clearInFlightActionsAndOverlays() {
    inFlightActionKeys.removeAll()
    activeOptimisticTorrentOverlays.removeAll()
    activeOptimisticFileWanted.removeAll()
    activeOptimisticFilePriority.removeAll()
    if !pendingActionTorrentIDs.isEmpty {
      pendingActionTorrentIDs = []
    }
  }

  func syncPendingActionTorrentIDs() {
    var nextIDs = Set<TorrentID>()
    for key in inFlightActionKeys {
      if let id = key.torrentID {
        nextIDs.insert(id)
      }
    }
    if pendingActionTorrentIDs != nextIDs {
      pendingActionTorrentIDs = nextIDs
    }
  }

  func applyingOptimisticOverlays(to incoming: [Torrent]) -> [Torrent] {
    guard !activeOptimisticTorrentOverlays.isEmpty else { return incoming }
    return incoming.map { torrent in
      guard let overlay = activeOptimisticTorrentOverlays[torrent.id] else {
        return torrent
      }
      return overlay.applying(to: torrent)
    }
  }

  func clearStartStopOptimisticState(for ids: [TorrentID], keys: [InFlightActionKey]) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    for id in ids {
      guard var overlay = activeOptimisticTorrentOverlays[id] else { continue }
      overlay.status = nil
      overlay.rateDownload = nil
      overlay.rateUpload = nil
      overlay.eta = nil
      if overlay.isEmpty {
        activeOptimisticTorrentOverlays.removeValue(forKey: id)
      } else {
        activeOptimisticTorrentOverlays[id] = overlay
      }
    }
    syncPendingActionTorrentIDs()
  }

  func rollbackStatusFields(from snapshotsByID: [TorrentID: Torrent]) {
    var reverted: [TorrentID: Torrent] = [:]
    for (id, snapshot) in snapshotsByID {
      guard let current = torrentsByID[id] else { continue }
      reverted[id] = current.updatingOptimisticFields(
        status: snapshot.status,
        rateDownload: snapshot.rateDownload,
        rateUpload: snapshot.rateUpload,
        eta: snapshot.eta
      )
    }
    applyOptimisticTorrentUpdates(reverted)
  }

  func clearBandwidthOptimisticState(for ids: [TorrentID], keys: [InFlightActionKey]) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    for id in ids {
      guard var overlay = activeOptimisticTorrentOverlays[id] else { continue }
      overlay.bandwidthUpdate = nil
      if overlay.isEmpty {
        activeOptimisticTorrentOverlays.removeValue(forKey: id)
      } else {
        activeOptimisticTorrentOverlays[id] = overlay
      }
    }
    syncPendingActionTorrentIDs()
  }

  func rollbackBandwidthFields(from snapshotsByID: [TorrentID: Torrent]) {
    var reverted: [TorrentID: Torrent] = [:]
    for (id, snapshot) in snapshotsByID {
      guard let current = torrentsByID[id] else { continue }
      reverted[id] = current.updatingOptimisticFields(
        downloadLimited: snapshot.downloadLimited,
        downloadLimit: snapshot.downloadLimit,
        uploadLimited: snapshot.uploadLimited,
        uploadLimit: snapshot.uploadLimit,
        honorsSessionLimits: snapshot.honorsSessionLimits,
        bandwidthPriority: snapshot.bandwidthPriority
      )
    }
    applyOptimisticTorrentUpdates(reverted)
  }

  func clearQueueOptimisticState(for ids: [TorrentID], keys: [InFlightActionKey]) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    for id in ids {
      guard var overlay = activeOptimisticTorrentOverlays[id] else { continue }
      overlay.queuePosition = nil
      if overlay.isEmpty {
        activeOptimisticTorrentOverlays.removeValue(forKey: id)
      } else {
        activeOptimisticTorrentOverlays[id] = overlay
      }
    }
    syncPendingActionTorrentIDs()
  }

  func rollbackQueuePositions(_ oldPositionsByID: [TorrentID: Int]) {
    var reverted: [TorrentID: Torrent] = [:]
    for (id, oldPosition) in oldPositionsByID {
      guard let current = torrentsByID[id] else { continue }
      reverted[id] = current.updatingOptimisticFields(queuePosition: oldPosition)
    }
    applyOptimisticTorrentUpdates(reverted)
  }

  func hasMatchingCachedFileStats(for torrentID: TorrentID) -> Bool {
    guard selectedTorrentFilesID == torrentID else { return false }
    if let liveTorrent = torrentsByID[torrentID] {
      return selectedTorrentFilesIdentityKey == liveTorrent.stableIdentityKey
    }
    return true
  }

  func snapshotFileWanted(torrentID: TorrentID, indices: [Int]) -> [Int: Bool] {
    let sourceStats: [TorrentFileStat]
    if hasMatchingCachedFileStats(for: torrentID), !selectedTorrentFileStats.isEmpty {
      sourceStats = selectedTorrentFileStats
    } else {
      sourceStats = torrentsByID[torrentID]?.fileStats ?? []
    }
    var snapshot: [Int: Bool] = [:]
    for index in indices {
      snapshot[index] = index < sourceStats.count ? sourceStats[index].wanted : true
    }
    return snapshot
  }

  func snapshotFilePriority(torrentID: TorrentID, indices: [Int]) -> [Int: Int] {
    let sourceStats: [TorrentFileStat]
    if hasMatchingCachedFileStats(for: torrentID), !selectedTorrentFileStats.isEmpty {
      sourceStats = selectedTorrentFileStats
    } else {
      sourceStats = torrentsByID[torrentID]?.fileStats ?? []
    }
    var snapshot: [Int: Int] = [:]
    for index in indices {
      snapshot[index] = index < sourceStats.count ? sourceStats[index].priority : 0
    }
    return snapshot
  }

  func clearFileWantedOptimisticState(
    torrentID: TorrentID,
    indices: [Int],
    keys: [InFlightActionKey]
  ) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    if var map = activeOptimisticFileWanted[torrentID] {
      for index in indices {
        map.removeValue(forKey: index)
      }
      if map.isEmpty {
        activeOptimisticFileWanted.removeValue(forKey: torrentID)
      } else {
        activeOptimisticFileWanted[torrentID] = map
      }
    }
    syncPendingActionTorrentIDs()
  }

  func clearFilePriorityOptimisticState(
    torrentID: TorrentID,
    indices: [Int],
    keys: [InFlightActionKey]
  ) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    if var map = activeOptimisticFilePriority[torrentID] {
      for index in indices {
        map.removeValue(forKey: index)
      }
      if map.isEmpty {
        activeOptimisticFilePriority.removeValue(forKey: torrentID)
      } else {
        activeOptimisticFilePriority[torrentID] = map
      }
    }
    syncPendingActionTorrentIDs()
  }

  func applyingOptimisticFileOverrides(
    to fileStats: [TorrentFileStat],
    torrentID: TorrentID
  ) -> [TorrentFileStat] {
    let wantedMap = activeOptimisticFileWanted[torrentID] ?? [:]
    let priorityMap = activeOptimisticFilePriority[torrentID] ?? [:]
    guard !wantedMap.isEmpty || !priorityMap.isEmpty else { return fileStats }
    return fileStats.enumerated().map { index, stat in
      let wanted = wantedMap[index]
      let priority = priorityMap[index]
      guard wanted != nil || priority != nil else { return stat }
      return stat.updating(wanted: wanted, priority: priority)
    }
  }

  func applyOptimisticFileStats(
    torrentID: TorrentID,
    wantedUpdates: [Int: Bool],
    priorityUpdates: [Int: Int]
  ) {
    guard !wantedUpdates.isEmpty || !priorityUpdates.isEmpty else { return }
    let maxUpdatedIndex = max(
      wantedUpdates.keys.max() ?? -1,
      priorityUpdates.keys.max() ?? -1
    )

    if hasMatchingCachedFileStats(for: torrentID) {
      var stats = selectedTorrentFileStats
      let targetCount = max(stats.count, max(selectedTorrentFiles.count, maxUpdatedIndex + 1))
      while stats.count < targetCount {
        let index = stats.count
        let bytesCompleted =
          index < selectedTorrentFiles.count ? selectedTorrentFiles[index].bytesCompleted : 0
        stats.append(TorrentFileStat(bytesCompleted: bytesCompleted))
      }
      for index in 0..<stats.count {
        let wanted = wantedUpdates[index]
        let priority = priorityUpdates[index]
        if wanted != nil || priority != nil {
          stats[index] = stats[index].updating(wanted: wanted, priority: priority)
        }
      }
      if selectedTorrentFileStats != stats {
        selectedTorrentFileStats = stats
      }
    }

    if let currentTorrent = torrentsByID[torrentID], !currentTorrent.fileStats.isEmpty {
      var stats = currentTorrent.fileStats
      let targetCount = max(stats.count, maxUpdatedIndex + 1)
      while stats.count < targetCount {
        stats.append(TorrentFileStat())
      }
      for index in 0..<stats.count {
        let wanted = wantedUpdates[index]
        let priority = priorityUpdates[index]
        if wanted != nil || priority != nil {
          stats[index] = stats[index].updating(wanted: wanted, priority: priority)
        }
      }
      applyOptimisticTorrentUpdates([
        torrentID: currentTorrent.updatingOptimisticFields(fileStats: stats)
      ])
    }
  }

  func rebuildHitAndRunEvaluations() {
    var evaluations: [TorrentID: HitAndRunEvaluation] = [:]
    evaluations.reserveCapacity(torrents.count)
    var protectedCount = 0
    var warningChanged = torrents.count != hitAndRunEvaluationsByID.count
    for torrent in torrents {
      let evaluation = hitAndRunPolicy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
      if !warningChanged {
        let previous = hitAndRunEvaluationsByID[torrent.id]
        if previous == nil
          || previous?.isProtected != evaluation.isProtected
          || previous?.requiresRemovalWarning != evaluation.requiresRemovalWarning
        {
          warningChanged = true
        }
      }
      evaluations[torrent.id] = evaluation
      if evaluation.isProtected {
        protectedCount += 1
      }
    }
    hitAndRunEvaluationsByID = evaluations
    if cachedProtectedTorrentCount != protectedCount {
      cachedProtectedTorrentCount = protectedCount
    }
    if warningChanged {
      hitAndRunWarningRevision &+= 1
    }
  }

  @discardableResult
  private func applyIncrementalHitAndRunUpdate(
    updated: [Torrent],
    removedIDs: [TorrentID]
  ) -> Bool {
    untrackedTorrents = torrents
    guard !updated.isEmpty || !removedIDs.isEmpty else { return false }
    var protectedCount = cachedProtectedTorrentCount
    var protectedStatusChanged = !removedIDs.isEmpty
    var warningChanged = !removedIDs.isEmpty
    for id in removedIDs {
      if let removedEval = hitAndRunEvaluationsByID.removeValue(forKey: id),
        removedEval.isProtected
      {
        protectedCount -= 1
      }
    }
    for torrent in updated {
      let previousEval = hitAndRunEvaluationsByID[torrent.id]
      let oldWasProtected = previousEval?.isProtected ?? false
      let oldRequiredWarning = previousEval?.requiresRemovalWarning ?? false
      let newEval = hitAndRunPolicy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
      hitAndRunEvaluationsByID[torrent.id] = newEval
      if previousEval == nil || oldWasProtected != newEval.isProtected {
        protectedStatusChanged = true
      }
      if previousEval == nil
        || oldWasProtected != newEval.isProtected
        || oldRequiredWarning != newEval.requiresRemovalWarning
      {
        warningChanged = true
      }
      if oldWasProtected != newEval.isProtected {
        protectedCount += newEval.isProtected ? 1 : -1
      }
    }
    let clampedCount = max(0, protectedCount)
    if cachedProtectedTorrentCount != clampedCount {
      cachedProtectedTorrentCount = clampedCount
    }
    if warningChanged {
      hitAndRunWarningRevision &+= 1
    }
    return protectedStatusChanged
  }

  func handleApplicationDidBecomeActive() async {
    let wasInactive = !isAppActive
    let wasOccluded = isUIOccluded
    isAppActive = true
    enqueueFleetControl { monitor in
      await monitor.setPausedInBackground(false)
    }
    guard wasInactive else { return }
    clearExpiredRemindLaterIfNeeded()
    if pausePollingInBackground {
      await refresh(forceSessionFetch: true, forceFullSync: true)
    } else if wasOccluded && !isUIOccluded && (isPollingDesired || pollingTask != nil) {
      refreshNow()
    } else if isDeltaSyncAgeExceeded(at: nowProvider()) {
      if isPollingDesired || pollingTask != nil {
        refreshNow()
      } else if connectionState.isConnected {
        await refresh(forceSessionFetch: true, forceFullSync: true)
      }
    }
    if hasAttemptedLaunchUpdateCheck {
      await performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
    }
  }

  func handleSystemDidWake() async {
    hasCompletedFullTorrentSync = false
    deltaTicksSinceFullSync = 0
    pendingForceFullSync = true
    pendingForceSessionFetch = true
    if isPollingDesired || pollingTask != nil {
      refreshNow()
    } else if !pausePollingInBackground || isAppActive {
      await refresh(forceSessionFetch: true, forceFullSync: true)
    }
  }

  func installApplicationLifecycleObservers() {
    let center = NotificationCenter.default
    let becomeActive = center.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        await self?.handleApplicationDidBecomeActive()
      }
    }
    let resignActive = center.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.isAppActive = false
        if self.pausePollingInBackground {
          self.enqueueFleetControl { monitor in
            await monitor.setPausedInBackground(true)
          }
        }
      }
    }
    let didHide = center.addObserver(
      forName: NSApplication.didHideNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.isWindowOccluded = true
      }
    }
    let didUnhide = center.addObserver(
      forName: NSApplication.didUnhideNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.updateWindowOcclusionState(triggerRefreshIfVisible: true)
      }
    }
    let occlusionChanged = center.addObserver(
      forName: NSWindow.didChangeOcclusionStateNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.updateWindowOcclusionState(triggerRefreshIfVisible: true)
      }
    }
    let windowClosed = center.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.updateWindowOcclusionState(triggerRefreshIfVisible: false)
      }
    }
    lifecycleObserverBag.replace(with: [
      becomeActive, resignActive, didHide, didUnhide, occlusionChanged, windowClosed,
    ])
    let didWake = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        await self?.handleSystemDidWake()
      }
    }
    workspaceObserverBag.replace(with: [didWake])
  }

  private func updateWindowOcclusionState(triggerRefreshIfVisible: Bool) {
    guard let app = NSApp else { return }
    let wasOccluded = isUIOccluded
    let userWindows = app.windows.filter { $0.level == .normal && $0.canBecomeMain }
    let allOccluded = userWindows.allSatisfy { window in
      !window.isVisible || !window.occlusionState.contains(.visible)
    }
    isWindowOccluded = allOccluded
    if triggerRefreshIfVisible && wasOccluded && !isUIOccluded
      && (isPollingDesired || pollingTask != nil)
    {
      refreshNow()
    }
  }

  func recordThroughputSample(at timestamp: Date) {
    let minSampleInterval = 0.5 * max(0.5, pollingInterval)
    globalThroughputHistory.record(
      at: timestamp,
      uploadSpeed: totalUploadSpeed,
      downloadSpeed: totalDownloadSpeed,
      minInterval: minSampleInterval
    )

    if let inspectedID = inspectedTorrentHistoryID,
      let inspectedTorrent = torrentsByID[inspectedID],
      inspectedTorrentHistoryIdentityKey == inspectedTorrent.stableIdentityKey
    {
      inspectedTorrentThroughputHistory.record(
        at: timestamp,
        uploadSpeed: inspectedTorrent.rateUpload,
        downloadSpeed: inspectedTorrent.rateDownload,
        minInterval: minSampleInterval
      )
    }
  }

  func syncInspectedTorrentHistorySelection() {
    let singleID = selectedTorrentID
    let singleIdentityKey = singleID.flatMap { torrentsByID[$0]?.stableIdentityKey }
    guard
      singleID != inspectedTorrentHistoryID
        || singleIdentityKey != inspectedTorrentHistoryIdentityKey
    else {
      return
    }

    inspectedTorrentHistoryID = singleID
    inspectedTorrentHistoryIdentityKey = singleIdentityKey
    inspectedTorrentThroughputHistory.reset()

    if let singleID,
      connectionState.isConnected,
      let torrent = torrentsByID[singleID]
    {
      inspectedTorrentThroughputHistory.append(
        timestamp: lastUpdatedAt ?? nowProvider(),
        uploadSpeed: torrent.rateUpload,
        downloadSpeed: torrent.rateDownload
      )
    }
  }

}
