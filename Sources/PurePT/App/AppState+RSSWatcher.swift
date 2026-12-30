import AppKit
import CryptoKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

struct RSSFeedSourceVerification: Equatable, Sendable {
  let redactedURLPreview: String
  let fingerprint: String

  var shortFingerprint: String {
    String(fingerprint.prefix(12))
  }
}

extension AppState {
  // MARK: - RSS Watcher

  var isRSSSchedulerRunning: Bool {
    rssPollingTask != nil && !(rssPollingTask?.isCancelled ?? true)
  }

  var canPollAllEnabledRSSFeeds: Bool {
    hasCompletedInitialRSSLoad
      && !restoreSafetyHold.isProfileHeld(selectedProfileID)
      && !isPollingAllRSSFeeds
      && rssFeeds.contains { $0.isEnabled && !restoreSafetyHold.isRSSFeedHeld($0.id) }
  }

  func canPollRSSFeed(id: UUID) -> Bool {
    hasCompletedInitialRSSLoad
      && !restoreSafetyHold.isProfileHeld(selectedProfileID)
      && !inFlightRSSFeedIDs.contains(id)
      && !restoreSafetyHold.isRSSFeedHeld(id)
  }

  func waitForInitialRSSLoad() async {
    await rssLoadTask?.value
  }

  func setRSSBeforeWriteHookForTesting(_ hook: (@Sendable () -> Void)?) {
    rssFeedStore.setBeforeWriteHookForTesting(hook)
  }

  func completePreLoadMutationsBeforeFlush() {
    guard let initialRSSLoad, hasPendingRSSSave else { return }
    rssLoadTask?.cancel()
    applyInitialRSSLoadResult(initialRSSLoad.wait())
  }

  func startInitialRSSLoad(gate: (@Sendable () async -> Void)? = nil) {
    let load = rssFeedStore.startLoadingFeeds()
    initialRSSLoad = load
    rssLoadTask = Task { @MainActor [weak self] in
      if let gate {
        await gate()
      }
      guard !Task.isCancelled else { return }
      let loaded = await load.value()
      guard !Task.isCancelled else { return }
      self?.applyInitialRSSLoadResult(loaded)
    }
  }

  private func applyInitialRSSLoadResult(_ loaded: RSSFeedLoadResult) {
    guard !hasCompletedInitialRSSLoad else { return }
    // A re-add supersedes the credential deletion but must still remove all old rows.
    let deletedIDs = deletedBeforeInitialRSSLoad
    let localFeeds = rssFeeds
    let loadedIDs = Set(loaded.feeds.map(\.id))
    let didDeleteLoadedFeed = !deletedIDs.isDisjoint(with: loadedIDs)
    // Drop pre-load deletions for IDs that did not exist in the loaded archive so Keychain is not
    // touched unnecessarily and corrupt/unreadable files are never overwritten with [].
    for deletedID in deletedIDs
    where !loadedIDs.contains(deletedID) && pendingRSSURLChanges[deletedID]?.pendingURL == nil {
      pendingRSSURLChanges.removeValue(forKey: deletedID)
    }
    var merged = loaded.feeds.filter { !deletedIDs.contains($0.id) }
    for localFeed in localFeeds {
      if let existingIndex = merged.firstIndex(where: { $0.id == localFeed.id }) {
        merged[existingIndex] = localFeed
      } else {
        merged.append(localFeed)
      }
    }
    rssFeeds = merged
    deletedBeforeInitialRSSLoad.removeAll()
    hasCompletedInitialRSSLoad = true
    initialRSSLoad = nil
    rssLoadTask = nil

    if !restoreSafetyHold.holdAllAfterCorruptState && loaded.loadErrorMessage == nil {
      let activeIDs = Set(merged.map(\.id)).union(pendingRSSURLChanges.keys)
      let orphanedReentryIDs = restoreSafetyHold.pendingRSSFeedURLReentryIDs.subtracting(activeIDs)
      for id in orphanedReentryIDs {
        clearRestoredRSSFeedHold(for: id)
      }
      let orphanedHeldIDs = restoreSafetyHold.heldRSSFeedIDs.subtracting(activeIDs)
      if !orphanedHeldIDs.isEmpty {
        restoreSafetyHold.heldRSSFeedIDs.subtract(orphanedHeldIDs)
        restoreSafetyHold.save(to: userDefaults)
      }
    }

    if let loadError = loaded.loadErrorMessage {
      showNotice(loadError, style: .warning)
    }
    let needsPersist = !localFeeds.isEmpty || didDeleteLoadedFeed
    if needsPersist {
      persistRSSFeeds()
    } else if pendingRSSURLChanges.isEmpty && lastRSSPersistErrorMessage == nil {
      hasPendingRSSSave = false
    }
  }

  private static func validateRSSEncodable(_ feeds: [RSSFeed]) -> (any Error)? {
    for feed in feeds {
      if let lastFetchedAt = feed.lastFetchedAt,
        !lastFetchedAt.timeIntervalSinceReferenceDate.isFinite
      {
        return EncodingError.invalidValue(
          lastFetchedAt,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "RSS feed lastFetchedAt must be a finite date."
          )
        )
      }
    }
    return nil
  }

  @discardableResult
  private func persistRSSFeeds(rollBackStateOnSyncFailure: Bool = false) -> Bool {
    let previousGeneration = rssPersistGeneration
    let previousHasPending = hasPendingRSSSave
    let generation = previousGeneration &+ 1
    rssPersistGeneration = generation
    hasPendingRSSSave = true
    do {
      let snapshot = rssFeeds
      if let error = Self.validateRSSEncodable(snapshot) {
        throw error
      }
      guard hasCompletedInitialRSSLoad else { return true }
      // The coalescing writer needs the full set of outstanding changes for this snapshot.
      pendingRSSWriteGeneration = generation
      try rssFeedStore.enqueueSaveFeeds(snapshot, urlChanges: pendingRSSURLChanges) {
        [weak self] result in
        if Thread.isMainThread {
          MainActor.assumeIsolated {
            self?.handleRSSPersistCompletion(result, generation: generation)
          }
        } else {
          Task { @MainActor [weak self] in
            self?.handleRSSPersistCompletion(result, generation: generation)
          }
        }
      }
      return true
    } catch {
      if pendingRSSWriteGeneration == generation {
        pendingRSSWriteGeneration = nil
      }
      if rollBackStateOnSyncFailure {
        rssPersistGeneration = previousGeneration
        hasPendingRSSSave = previousHasPending
        showNotice(
          L10n.format(
            "Could not save RSS feeds: %@",
            SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          ),
          style: .error
        )
      } else {
        recordRSSPersistFailure(error)
      }
      return false
    }
  }

  func handleRSSPersistCompletion(
    _ result: Result<Void, any Error>,
    generation: UInt64
  ) {
    for (id, change) in pendingRSSURLChanges where change.isExplicitReplacement {
      if change.isCommitted {
        rssCredentialFailures.removeValue(forKey: id)
      } else if let error = change.replacementError {
        rssCredentialFailures[id] =
          KeychainAccessFailure.classify(error)
          ?? KeychainAccessFailure(kind: .other, redactedMessage: redactedRSSErrorMessage(error))
        if let index = rssFeeds.firstIndex(where: { $0.id == id }) {
          change.restoreSource(in: &rssFeeds[index])
        }
        pendingRSSURLChanges.removeValue(forKey: id)
      }
    }
    for (id, change) in pendingRSSURLChanges {
      if change.isCommitted && change.writesFeedURL {
        clearRestoredRSSFeedHold(for: id)
      } else if change.isCommitted || change.isMetadataPublished,
        !change.writesFeedURL,
        !rssFeeds.contains(where: { $0.id == id })
      {
        clearRestoredRSSFeedHold(for: id)
      }
    }
    pendingRSSURLChanges = pendingRSSURLChanges.filter { !$0.value.isCommitted }
    guard pendingRSSWriteGeneration == generation else { return }
    pendingRSSWriteGeneration = nil
    guard generation == rssPersistGeneration else { return }
    switch result {
    case .success:
      hasPendingRSSSave = false
      lastRSSPersistErrorMessage = nil
    case .failure(let error):
      recordRSSPersistFailure(error)
    }
  }

  private func recordRSSPersistFailure(_ error: any Error) {
    let redactedDetail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    lastRSSPersistErrorMessage = redactedDetail
    hasPendingRSSSave = true
    showNotice(
      L10n.format("Could not save RSS feeds: %@", redactedDetail),
      style: .error
    )
  }

  @discardableResult
  func retryRSSFeedSave() -> Bool {
    // Give a denied ordinary write one new attempt without resetting an older
    // snapshot or replaying a cancelled explicit replacement.
    for (id, edit) in pendingRSSURLChanges
    where !edit.isExplicitReplacement && edit.replacementError != nil {
      if let url = edit.pendingURL {
        pendingRSSURLChanges[id] = RSSFeedStore.URLChange(replacement: url)
      }
    }
    return persistRSSFeeds()
  }

  private static let rssCredentialQueryKeys: Set<String> = [
    "passkey", "torrent_pass", "authkey", "dlkey", "passhash", "downhash",
  ]

  /// Returns `true` only when `newURL` identifies the same RSS feed source as `previousURL`.
  ///
  /// Ignores value changes exclusively on a narrow allowlist of credential query parameters and
  /// fails closed (`false`) when `previousURL` is missing or either URL cannot be parsed.
  private static func isSameRSSFeedSource(previousURL: String?, newURL: String) -> Bool {
    guard let previousURL,
      let oldComponents = URLComponents(string: previousURL),
      let newComponents = URLComponents(string: newURL)
    else { return false }
    guard oldComponents.scheme?.lowercased() == newComponents.scheme?.lowercased(),
      oldComponents.user == newComponents.user,
      oldComponents.password == newComponents.password,
      oldComponents.host?.lowercased() == newComponents.host?.lowercased(),
      oldComponents.port == newComponents.port,
      oldComponents.percentEncodedPath == newComponents.percentEncodedPath,
      oldComponents.percentEncodedFragment == newComponents.percentEncodedFragment
    else { return false }
    let mask: ([URLQueryItem]?) -> [URLQueryItem]? = { items in
      items?.map { item in
        if rssCredentialQueryKeys.contains(item.name.lowercased()) {
          return URLQueryItem(name: item.name, value: "")
        }
        return item
      }
    }
    return mask(oldComponents.queryItems) == mask(newComponents.queryItems)
  }

  @discardableResult
  func saveRSSFeed(_ feed: RSSFeed, rawURL: String?) -> Bool {
    var updated = feed
    updated.pollIntervalMinutes = RSSFeed.clampPollInterval(feed.pollIntervalMinutes)

    let trimmedURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let existingIndex = rssFeeds.firstIndex(where: { $0.id == updated.id })
    let previousFeed = existingIndex.map { rssFeeds[$0] }
    let previousURLRevision = rssFeedURLRevisions[updated.id]
    let previousPreviewItems = rssPreviewItemsByFeedID[updated.id]
    let previousURLChange = pendingRSSURLChanges[updated.id]
    var wasExplicitReplacement = !trimmedURL.isEmpty && rssCredentialFailures[updated.id] != nil
    if wasExplicitReplacement && previousURLChange?.isExplicitReplacement == true {
      return false
    }

    if !trimmedURL.isEmpty {
      switch RSSFeedStore.validateFeedURL(trimmedURL) {
      case .success:
        let currentURL: String?
        if wasExplicitReplacement {
          currentURL = nil
        } else if let pending = previousURLChange?.pendingURL {
          currentURL = pending
        } else if existingIndex != nil {
          do {
            currentURL = try rssFeedStore.loadFeedURL(for: updated.id)
            rssCredentialFailures.removeValue(forKey: updated.id)
          } catch {
            let failure = KeychainAccessFailure.classify(error)
            if let failure {
              rssCredentialFailures[updated.id] = failure
            }
            showNotice(
              L10n.format(
                "Could not read RSS feed URL from Keychain: %@",
                SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
              ),
              style: .warning
            )
            // Keep the draft in the editor. A queued ordinary change would read the
            // denied item again on every sibling save, even after a cancelled prompt.
            guard failure?.kind == .invalidData else { return false }
            wasExplicitReplacement = true
            currentURL = nil
          }
        } else {
          currentURL = nil
        }
        // Canonically equivalent strings can produce different percent-encoded requests.
        let urlChanged =
          existingIndex == nil || currentURL?.utf8.elementsEqual(trimmedURL.utf8) != true
        let sourceChanged =
          existingIndex != nil && urlChanged
          && !Self.isSameRSSFeedSource(previousURL: currentURL, newURL: trimmedURL)
        updated.redactedURLPreview = SensitiveTextRedactor.redactTrackerURL(trimmedURL)
        pendingRSSURLChanges[updated.id] = RSSFeedStore.URLChange(
          replacement: trimmedURL,
          isExplicitReplacement: wasExplicitReplacement,
          previousFeed: wasExplicitReplacement ? previousFeed : nil
        )
        if urlChanged {
          rssFeedURLRevisions[updated.id] = UUID()
          rssPreviewItemsByFeedID.removeValue(forKey: updated.id)
        }
        if sourceChanged {
          updated.seenItemKeys = []
          updated.hasCompletedInitialBaseline = false
          updated.lastFetchedAt = nil
          updated.lastErrorMessage = nil
        } else if existingIndex != nil,
          restoreSafetyHold.hasPendingRSSFeedURLReentry(updated.id)
        {
          // Always re-baseline after replacing a restored feed's URL while keeping seen keys.
          updated.hasCompletedInitialBaseline = false
          updated.lastFetchedAt = nil
          updated.lastErrorMessage = nil
        }
      case .failure(let validationError):
        let detail = validationError.errorDescription ?? validationError.localizedDescription
        showNotice(
          SensitiveTextRedactor.redactSensitiveText(detail),
          style: .error
        )
        return false
      }
    } else if existingIndex == nil {
      showNotice(
        RSSFeedURLValidationError.emptyURL.errorDescription ?? "RSS feed URL cannot be empty.",
        style: .error
      )
      return false
    } else if let existingIndex {
      updated.redactedURLPreview = rssFeeds[existingIndex].redactedURLPreview
    }

    let trimmedName = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedName.isEmpty {
      if let host = URL(string: trimmedURL)?.host, !host.isEmpty {
        updated.name = host
      } else if !updated.redactedURLPreview.isEmpty {
        updated.name = updated.redactedURLPreview
      } else {
        updated.name = L10n.string("RSS Feed")
      }
    } else {
      updated.name = trimmedName
    }

    if let existingIndex {
      rssFeeds[existingIndex] = updated
    } else {
      rssFeeds.append(updated)
    }
    guard persistRSSFeeds(rollBackStateOnSyncFailure: true) else {
      if let existingIndex, let previousFeed {
        rssFeeds[existingIndex] = previousFeed
      } else {
        rssFeeds.removeAll { $0.id == updated.id }
      }
      rssFeedURLRevisions[updated.id] = previousURLRevision
      rssPreviewItemsByFeedID[updated.id] = previousPreviewItems
      pendingRSSURLChanges[updated.id] = previousURLChange
      return false
    }
    return true
  }

  /// Performs one user-initiated Keychain read for an RSS feed URL.
  @discardableResult
  func retryRSSFeedCredentialAccess(for feedID: UUID) -> Bool {
    guard rssFeeds.contains(where: { $0.id == feedID }),
      pendingRSSURLChanges[feedID]?.isExplicitReplacement != true
    else { return false }
    do {
      guard let url = try rssFeedStore.loadFeedURL(for: feedID),
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw RSSFeedStoreError.missingFeedURL }
      rssCredentialFailures.removeValue(forKey: feedID)
      if let index = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[index].lastErrorMessage = nil
        persistRSSFeeds()
      }
      return true
    } catch {
      let failure =
        KeychainAccessFailure.classify(error)
        ?? KeychainAccessFailure(
          kind: .other,
          status: nil,
          redactedMessage: redactedRSSErrorMessage(error)
        )
      rssCredentialFailures[feedID] = failure
      if let index = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[index].lastErrorMessage = failure.redactedMessage
        persistRSSFeeds()
      }
      showNotice(failure.redactedMessage, style: .error)
      return false
    }
  }

  func deleteRSSFeed(id: UUID) {
    guard !hasCompletedInitialRSSLoad || rssFeeds.contains(where: { $0.id == id }) else { return }
    let previousFailure = rssCredentialFailures.removeValue(forKey: id)
    // A decoded list can contain multiple rows sharing this credential.
    let previousFeeds = rssFeeds
    rssFeeds.removeAll { $0.id == id }
    let previousRevision = rssFeedURLRevisions.removeValue(forKey: id)
    let previousPreview = rssPreviewItemsByFeedID.removeValue(forKey: id)
    let wasInFlight = inFlightRSSFeedIDs.remove(id) != nil
    let previousURLChange = pendingRSSURLChanges[id]
    pendingRSSURLChanges[id] = RSSFeedStore.URLChange(replacement: nil)

    guard persistRSSFeeds(rollBackStateOnSyncFailure: true) else {
      rssFeeds = previousFeeds
      rssCredentialFailures[id] = previousFailure
      if let previousRevision {
        rssFeedURLRevisions[id] = previousRevision
      }
      if let previousPreview {
        rssPreviewItemsByFeedID[id] = previousPreview
      }
      if wasInFlight {
        inFlightRSSFeedIDs.insert(id)
      }
      pendingRSSURLChanges[id] = previousURLChange
      return
    }
    if !hasCompletedInitialRSSLoad {
      deletedBeforeInitialRSSLoad.insert(id)
    }
  }

  func clearRestoredRSSFeedHold(for id: UUID) {
    guard !restoreSafetyHold.holdAllAfterCorruptState else { return }
    let removedHold = restoreSafetyHold.heldRSSFeedIDs.remove(id) != nil
    let beforeCount = restoreSafetyHold.credentialsRequiringReentry.count
    restoreSafetyHold.credentialsRequiringReentry.removeAll {
      $0.kind == .rssFeedURL && $0.targetID == id
    }
    if removedHold || restoreSafetyHold.credentialsRequiringReentry.count != beforeCount {
      restoreSafetyHold.save(to: userDefaults)
    }
  }

  /// Reads the saved local Keychain RSS URL and returns a redacted preview and SHA-256 digest.
  func loadRSSFeedSourceVerification(for feedID: UUID) throws -> RSSFeedSourceVerification {
    guard rssFeeds.contains(where: { $0.id == feedID }) else {
      throw RSSFeedStoreError.missingFeedURL
    }
    guard let rawURL = try rssFeedStore.loadFeedURL(for: feedID) else {
      throw RSSFeedStoreError.missingFeedURL
    }
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw RSSFeedStoreError.missingFeedURL
    }
    switch RSSFeedStore.validateFeedURL(trimmed) {
    case .success:
      let digest = SHA256.hash(data: Data(trimmed.utf8))
      let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
      return RSSFeedSourceVerification(
        redactedURLPreview: SensitiveTextRedactor.redactTrackerURL(trimmed),
        fingerprint: fingerprint
      )
    case .failure(let validationError):
      throw RSSFeedStoreError.invalidURL(validationError)
    }
  }

  /// Explicitly approves the saved local Keychain RSS source if its digest still matches.
  @discardableResult
  func confirmRestoredRSSFeedSource(id: UUID, expectedFingerprint: String) -> Bool {
    guard !restoreSafetyHold.holdAllAfterCorruptState,
      rssFeeds.contains(where: { $0.id == id }),
      pendingRSSURLChanges[id]?.pendingURL == nil,
      pendingRSSURLChanges[id]?.isExplicitReplacement != true,
      !expectedFingerprint.isEmpty
    else { return false }
    do {
      let current = try loadRSSFeedSourceVerification(for: id)
      guard current.fingerprint == expectedFingerprint else {
        showNotice(
          L10n.string(
            "The stored RSS feed URL changed before confirmation. Inspect it again."
          ),
          style: .warning
        )
        return false
      }
    } catch {
      showNotice(redactedRSSErrorMessage(error), style: .error)
      return false
    }
    clearRestoredRSSFeedHold(for: id)
    return true
  }

  func hasPendingRSSURLReplacement(for feedID: UUID) -> Bool {
    pendingRSSURLChanges[feedID]?.pendingURL != nil
  }

  func loadRSSFeedURL(for feedID: UUID) -> String? {
    if let pending = pendingRSSURLChanges[feedID]?.pendingURL {
      return pending
    }
    do {
      return try rssFeedStore.loadFeedURL(for: feedID)
    } catch {
      showNotice(
        L10n.format(
          "Could not read RSS feed URL from Keychain: %@",
          SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        ),
        style: .error
      )
      return nil
    }
  }

  @discardableResult
  func saveRSSRule(_ rule: RSSFilterRule, forFeedID feedID: UUID) -> Bool {
    if let validationError = RSSRuleEngine.validateRule(rule) {
      showNotice(
        validationError.errorDescription ?? validationError.localizedDescription,
        style: .error
      )
      return false
    }
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return false }

    var normalized = rule
    normalized.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if let dir = rule.downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
      normalized.downloadDir = dir
    } else {
      normalized.downloadDir = nil
    }
    normalized.labels = TorrentLabelUtility.normalizeList(rule.labels)

    let previousRules = rssFeeds[feedIndex].rules
    if let ruleIndex = rssFeeds[feedIndex].rules.firstIndex(where: { $0.id == normalized.id }) {
      rssFeeds[feedIndex].rules[ruleIndex] = normalized
    } else {
      rssFeeds[feedIndex].rules.append(normalized)
    }
    guard persistRSSFeeds(rollBackStateOnSyncFailure: true) else {
      if let currentIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[currentIndex].rules = previousRules
      }
      return false
    }
    return true
  }

  func deleteRSSRule(id ruleID: UUID, fromFeedID feedID: UUID) {
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return }
    rssFeeds[feedIndex].rules.removeAll { $0.id == ruleID }
    persistRSSFeeds()
  }

  func moveRSSRule(id ruleID: UUID, offset: Int, inFeedID feedID: UUID) {
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return }
    var rules = rssFeeds[feedIndex].rules
    guard let currentIndex = rules.firstIndex(where: { $0.id == ruleID }) else { return }
    let targetIndex = min(max(0, currentIndex + offset), rules.count - 1)
    guard targetIndex != currentIndex else { return }
    let rule = rules.remove(at: currentIndex)
    rules.insert(rule, at: targetIndex)
    rssFeeds[feedIndex].rules = rules
    persistRSSFeeds()
  }

  func markAllRSSItemsSeen(forFeedID feedID: UUID) {
    guard !restoreSafetyHold.isRSSFeedHeld(feedID),
      let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }),
      let items = rssPreviewItemsByFeedID[feedID],
      !items.isEmpty
    else {
      return
    }
    rssFeeds[feedIndex].markSeenKeys(items.map(\.id))
    rssFeeds[feedIndex].hasCompletedInitialBaseline = true
    persistRSSFeeds()
  }

  func clearRSSPreviewCache() {
    rssPreviewItemsByFeedID.removeAll()
  }

  func rssItemEvaluations(forFeedID feedID: UUID) -> [RSSItemEvaluation] {
    guard let feed = rssFeeds.first(where: { $0.id == feedID }) else { return [] }
    let items = rssPreviewItemsByFeedID[feedID] ?? []
    return RSSRuleEngine.evaluateItems(
      items,
      rules: feed.rules,
      seenKeys: Set(feed.seenItemKeys)
    )
  }

  @discardableResult
  func testFetchRSSFeed(id feedID: UUID) async -> [RSSFeedItem] {
    guard !inFlightRSSFeedIDs.contains(feedID),
      !restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID),
      pendingRSSURLChanges[feedID]?.isExplicitReplacement != true
    else {
      return rssPreviewItemsByFeedID[feedID] ?? []
    }
    inFlightRSSFeedIDs.insert(feedID)
    defer { inFlightRSSFeedIDs.remove(feedID) }

    let urlRevision = rssFeedURLRevisions[feedID]
    do {
      let parsed = try await fetchParsedRSSFeed(id: feedID)
      guard urlRevision == rssFeedURLRevisions[feedID] else { return [] }
      rssCredentialFailures.removeValue(forKey: feedID)
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssPreviewItemsByFeedID[feedID] = parsed.items
        rssFeeds[feedIndex].lastFetchedAt = nowProvider()
        rssFeeds[feedIndex].lastErrorMessage = nil
        persistRSSFeeds()
      }
      return parsed.items
    } catch {
      guard urlRevision == rssFeedURLRevisions[feedID] else { return [] }
      if let failure = KeychainAccessFailure.classify(error) {
        rssCredentialFailures[feedID] = failure
      }
      let detail = redactedRSSErrorMessage(error)
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[feedIndex].lastErrorMessage = detail
        persistRSSFeeds()
      }
      showNotice(detail, style: .error)
      return rssPreviewItemsByFeedID[feedID] ?? []
    }
  }

  @MainActor
  final class RSSCompiledRuleCache {
    private(set) var cachedRules: [RSSFilterRule]?
    private(set) var cachedCompiled: [CompiledRSSRule] = []
    private(set) var compileCountForTesting = 0

    func cachedCompiledRules(for rules: [RSSFilterRule]) -> [CompiledRSSRule]? {
      cachedRules == rules ? cachedCompiled : nil
    }

    func compiledRules(for rules: [RSSFilterRule]) -> [CompiledRSSRule] {
      if let existing = cachedCompiledRules(for: rules) {
        return existing
      }
      let compiled = RSSRuleEngine.compileRules(rules)
      cachedRules = rules
      cachedCompiled = compiled
      compileCountForTesting += 1
      return compiled
    }

    func update(rules: [RSSFilterRule], compiled: [CompiledRSSRule]) {
      cachedRules = rules
      cachedCompiled = compiled
      compileCountForTesting += 1
    }
  }

  static func evaluateRSSItemsOffMainActor(
    items: [RSSFeedItem],
    rules: [RSSFilterRule],
    seenKeys: Set<String>,
    onEvaluated: (@Sendable () -> Void)? = nil
  ) async -> (evaluations: [RSSItemEvaluation], compiledRules: [CompiledRSSRule]) {
    let work = Task.detached(priority: .userInitiated) {
      onEvaluated?()
      let compiled = RSSRuleEngine.compileRules(rules)
      let evaluations = RSSRuleEngine.evaluateItems(
        items,
        compiledRules: compiled,
        seenKeys: seenKeys
      )
      return (evaluations, compiled)
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  static func resolveRSSCurrentRuleOffMainActor(
    for item: RSSFeedItem,
    rules: [RSSFilterRule],
    cachedCompiled: [CompiledRSSRule]?,
    onEvaluated: (@Sendable () -> Void)? = nil
  ) async -> (winner: RSSFilterRule?, compiledRules: [CompiledRSSRule]) {
    let work = Task.detached(priority: .userInitiated) {
      onEvaluated?()
      let compiled = cachedCompiled ?? RSSRuleEngine.compileRules(rules)
      let winner = RSSRuleEngine.firstMatchingRule(for: item, inCompiled: compiled)
      return (winner, compiled)
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  private enum RSSCurrentRuleCheck {
    case staleFeed
    case revoked
    case matched(RSSFilterRule, RSSFeed)
  }

  private static func ruleMatchesOriginalOptions(
    _ winner: RSSFilterRule,
    original: RSSFilterRule
  ) -> Bool {
    winner.id == original.id
      && winner.downloadDir == original.downloadDir
      && winner.labels == original.labels
      && winner.addPaused == original.addPaused
  }

  private struct RSSImport {
    let profile: ServerProfile
    let epoch: Int
    let feed: RSSFeed
    let urlRevision: UUID?
    let isManual: Bool
    let compiledRuleCache = RSSCompiledRuleCache()

    @MainActor
    func currentRule(
      for item: RSSFeedItem, matching original: RSSFilterRule, in currentFeed: RSSFeed
    ) -> RSSFilterRule? {
      guard currentFeed.rules != feed.rules else { return original }
      // A rename is harmless if the same rule still wins with the same add options.
      let compiled = compiledRuleCache.compiledRules(for: currentFeed.rules)
      guard let winner = RSSRuleEngine.firstMatchingRule(for: item, inCompiled: compiled),
        AppState.ruleMatchesOriginalOptions(winner, original: original)
      else { return nil }
      return winner
    }
  }

  private func currentRuleOffMainActor(
    for item: RSSFeedItem,
    matching original: RSSFilterRule,
    source: RSSImport
  ) async -> RSSCurrentRuleCheck {
    while true {
      guard let feed = currentRSSFeed(for: source) else { return .staleFeed }
      guard feed.rules != source.feed.rules else { return .matched(original, feed) }
      let rulesSnapshot = feed.rules
      let cachedCompiled = source.compiledRuleCache.cachedCompiledRules(for: rulesSnapshot)
      let (winner, compiled) = await Self.resolveRSSCurrentRuleOffMainActor(
        for: item,
        rules: rulesSnapshot,
        cachedCompiled: cachedCompiled
      )
      if cachedCompiled == nil,
        source.compiledRuleCache.cachedCompiledRules(for: rulesSnapshot) == nil
      {
        source.compiledRuleCache.update(rules: rulesSnapshot, compiled: compiled)
      }
      guard let recheckedFeed = currentRSSFeed(for: source) else { return .staleFeed }
      if recheckedFeed.rules != rulesSnapshot {
        continue
      }
      guard let winner, Self.ruleMatchesOriginalOptions(winner, original: original) else {
        return .revoked
      }
      return .matched(winner, recheckedFeed)
    }
  }

  private func isCurrentRSSConnection(profile: ServerProfile, epoch: Int) -> Bool {
    !Task.isCancelled && connectionEpoch == epoch && selectedProfileID == profile.id
      && selectedProfile.matchesEndpoint(of: profile)
  }

  private func currentRSSFeed(for source: RSSImport) -> RSSFeed? {
    guard !restoreSafetyHold.isRSSFeedHeld(source.feed.id),
      !restoreSafetyHold.isProfileHeld(source.profile.id),
      isCurrentRSSConnection(profile: source.profile, epoch: source.epoch),
      let feed = rssFeeds.first(where: { $0.id == source.feed.id }),
      rssFeedURLRevisions[feed.id] == source.urlRevision,
      // Only polls that started with scheduling enabled depend on it staying enabled.
      source.isManual || !source.feed.isEnabled || feed.isEnabled
    else { return nil }
    return feed
  }

  @discardableResult
  func pollRSSFeed(id feedID: UUID, enabledOnly: Bool = false) async -> RSSFeedPollResult? {
    guard canPollRSSFeed(id: feedID),
      pendingRSSURLChanges[feedID]?.isExplicitReplacement != true
    else { return nil }
    // A one-off Poll & Auto-Add still uses the feed's rules when scheduling is off.
    guard let initialFeed = rssFeeds.first(where: { $0.id == feedID }),
      !enabledOnly || initialFeed.isEnabled
    else { return nil }
    let source = RSSImport(
      profile: selectedProfile, epoch: connectionEpoch, feed: initialFeed,
      urlRevision: rssFeedURLRevisions[feedID], isManual: false
    )
    inFlightRSSFeedIDs.insert(feedID)
    defer { inFlightRSSFeedIDs.remove(feedID) }

    let parsed: RSSParsedFeed
    do {
      parsed = try await fetchParsedRSSFeed(id: feedID)
      guard currentRSSFeed(for: source) != nil else { return nil }
      rssCredentialFailures.removeValue(forKey: feedID)
      if isRSSManagerPresented {
        rssPreviewItemsByFeedID[feedID] = parsed.items
      }
    } catch {
      guard currentRSSFeed(for: source) != nil else { return nil }
      if let failure = KeychainAccessFailure.classify(error) {
        rssCredentialFailures[feedID] = failure
      }
      let detail = redactedRSSErrorMessage(error)
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[feedIndex].lastErrorMessage = detail
        persistRSSFeeds()
      }
      showNotice(detail, style: .error)
      return nil
    }

    // Mark All Seen can complete the baseline while the feed request is in flight.
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return nil }
    if !rssFeeds[feedIndex].hasCompletedInitialBaseline {
      rssFeeds[feedIndex].markSeenKeys(parsed.items.map(\.id))
      rssFeeds[feedIndex].hasCompletedInitialBaseline = true
      rssFeeds[feedIndex].lastFetchedAt = nowProvider()
      rssFeeds[feedIndex].lastErrorMessage = nil
      persistRSSFeeds()
      return RSSFeedPollResult(
        feedID: feedID,
        fetchedCount: parsed.items.count,
        matchedCount: 0,
        addedCount: 0,
        duplicateCount: 0,
        blockedCount: 0,
        failedCount: 0
      )
    }

    let initialRules = initialFeed.rules
    let seenKeys = Set(rssFeeds[feedIndex].seenItemKeys)
    let (evaluations, initialCompiledRules) = await Self.evaluateRSSItemsOffMainActor(
      items: parsed.items,
      rules: initialRules,
      seenKeys: seenKeys
    )
    source.compiledRuleCache.update(rules: initialRules, compiled: initialCompiledRules)
    guard currentRSSFeed(for: source) != nil else { return nil }

    var matchedCount = 0
    var hadRevokedMatch = false
    var addedCount = 0
    var addedOnSelectedServerCount = 0
    var duplicateCount = 0
    var blockedCount = 0
    var failedCount = 0
    var heldForUnreadableTrackerProfiles = false
    var lastItemError: String?
    var notificationPayloads: [AppNotificationPayload] = []

    for evaluation in evaluations {
      guard !evaluation.isSeen, let rule = evaluation.matchedRule else {
        guard currentRSSFeed(for: source) != nil else { return nil }
        continue
      }
      let preCheck = await currentRuleOffMainActor(
        for: evaluation.item, matching: rule, source: source
      )
      switch preCheck {
      case .staleFeed:
        return nil
      case .revoked:
        continue
      case .matched:
        break
      }

      let outcome = await addRSSItem(
        source: source, item: evaluation.item, rule: rule
      )
      let postCheck = await currentRuleOffMainActor(
        for: evaluation.item, matching: rule, source: source
      )
      let winner: RSSFilterRule
      let updatedFeed: RSSFeed
      switch postCheck {
      case .staleFeed:
        return nil
      case .revoked:
        hadRevokedMatch = true
        continue
      case .matched(let matchedRule, let matchedFeed):
        winner = matchedRule
        updatedFeed = matchedFeed
      }
      matchedCount += 1
      switch outcome {
      case .obsolete:
        continue
      case .added(let torrentName, let onSelectedServer):
        addedCount += 1
        if onSelectedServer {
          addedOnSelectedServerCount += 1
        }
        if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
          rssFeeds[feedIndex].recordSeenKey(evaluation.item.id)
        }
        if let payload = NotificationEventTracker.rssAutoAddedPayload(
          torrentName: torrentName,
          feedName: updatedFeed.name,
          ruleName: winner.name,
          settings: notificationSettings
        ) {
          notificationPayloads.append(payload)
        }
      case .duplicate:
        duplicateCount += 1
        if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
          rssFeeds[feedIndex].recordSeenKey(evaluation.item.id)
        }
      case .disconnected(let detail):
        lastItemError = detail
      case .blockedByPTSafeMode(let detail):
        blockedCount += 1
        lastItemError = detail
      case .failed(let detail):
        failedCount += 1
        lastItemError = detail
      case .heldForUnreadableProfiles(let detail):
        failedCount += 1
        heldForUnreadableTrackerProfiles = true
        lastItemError = detail
      }
    }

    // Preserve the empty result for a fully revoked poll without losing other matches.
    guard currentRSSFeed(for: source) != nil, !hadRevokedMatch || matchedCount > 0 else {
      return nil
    }

    if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
      rssFeeds[feedIndex].lastFetchedAt = nowProvider()
      rssFeeds[feedIndex].lastErrorMessage = lastItemError
      persistRSSFeeds()
    }

    if addedOnSelectedServerCount > 0 {
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
    }

    if blockedCount > 0 {
      showNotice(
        L10n.format("RSS held %lld item(s) until PT Safe Mode is verified.", Int64(blockedCount)),
        style: .warning
      )
    }

    if heldForUnreadableTrackerProfiles {
      showNotice(
        ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription,
        style: .warning
      )
    }

    if !notificationPayloads.isEmpty {
      await deliverNotifications(notificationPayloads)
    }

    return RSSFeedPollResult(
      feedID: feedID,
      fetchedCount: parsed.items.count,
      matchedCount: matchedCount,
      addedCount: addedCount,
      duplicateCount: duplicateCount,
      blockedCount: blockedCount,
      failedCount: failedCount
    )
  }

  func pollAllEnabledRSSFeeds(dueOnly: Bool = false) async {
    guard canPollAllEnabledRSSFeeds else { return }
    let initialProfile = selectedProfile
    let initialEpoch = connectionEpoch
    isPollingAllRSSFeeds = true
    defer { isPollingAllRSSFeeds = false }

    let now = nowProvider()
    let targetFeedIDs = rssFeeds.compactMap { feed -> UUID? in
      guard feed.isEnabled, !restoreSafetyHold.isRSSFeedHeld(feed.id) else { return nil }
      if dueOnly, rssCredentialFailures[feed.id] != nil {
        return nil
      }
      if dueOnly, let lastFetchedAt = feed.lastFetchedAt {
        let interval = TimeInterval(RSSFeed.clampPollInterval(feed.pollIntervalMinutes) * 60)
        if now.timeIntervalSince(lastFetchedAt) < interval {
          return nil
        }
      }
      return feed.id
    }

    for feedID in targetFeedIDs {
      guard isCurrentRSSConnection(profile: initialProfile, epoch: initialEpoch) else { break }
      // A preview can be denied while an earlier feed is awaiting its response.
      if dueOnly, rssCredentialFailures[feedID] != nil { continue }
      _ = await pollRSSFeed(id: feedID, enabledOnly: true)
    }
  }

  @discardableResult
  func addRSSItemNow(
    feedID: UUID,
    item: RSSFeedItem,
    matchedRule: RSSFilterRule?
  ) async -> Bool {
    guard let feed = rssFeeds.first(where: { $0.id == feedID }) else { return false }
    let source = RSSImport(
      profile: selectedProfile, epoch: connectionEpoch, feed: feed,
      urlRevision: rssFeedURLRevisions[feedID], isManual: true
    )
    let outcome = await addRSSItem(source: source, item: item, rule: matchedRule)
    guard currentRSSFeed(for: source) != nil else { return false }
    switch outcome {
    case .obsolete:
      return false
    case .added, .duplicate:
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[feedIndex].recordSeenKey(item.id)
        persistRSSFeeds()
      }
      return true
    case .disconnected(let detail), .blockedByPTSafeMode(let detail), .failed(let detail),
      .heldForUnreadableProfiles(let detail):
      showNotice(detail, style: .warning)
      return false
    }
  }

  private enum RSSAddItemOutcome {
    case obsolete
    case added(torrentName: String, onSelectedServer: Bool)
    case duplicate
    case disconnected(String)
    case blockedByPTSafeMode(String)
    case failed(String)
    case heldForUnreadableProfiles(String)
  }

  private func addRSSItem(
    source: RSSImport,
    item: RSSFeedItem,
    rule: RSSFilterRule?
  ) async -> RSSAddItemOutcome {
    @MainActor func currentFeedForItem() -> RSSFeed? {
      guard let feed = currentRSSFeed(for: source) else { return nil }
      if source.isManual { return feed }
      guard let rule, source.currentRule(for: item, matching: rule, in: feed) != nil else {
        return nil
      }
      return feed
    }

    // Seen state gates new attempts, but must not interrupt finalization of an accepted add.
    @MainActor func isCurrent() -> Bool {
      currentFeedForItem() != nil
    }

    let paused = rule?.addPaused ?? false
    @MainActor func preparationFailure() -> RSSAddItemOutcome? {
      guard let feed = currentFeedForItem(),
        source.isManual || !feed.seenItemKeys.contains(item.id)
      else { return .obsolete }
      guard connectionState.isConnected else {
        return .disconnected(
          L10n.format(
            "RSS skipped %@ because daemon is disconnected.",
            SensitiveTextRedactor.redactSensitiveText(item.title)
          )
        )
      }
      return nil
    }

    func blockedBySafeMode() -> RSSAddItemOutcome {
      .blockedByPTSafeMode(
        L10n.format(
          "RSS held %@ until PT Safe Mode is verified.",
          SensitiveTextRedactor.redactSensitiveText(item.title)
        )
      )
    }

    let trimmedDir = rule?.downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicitRuleDir = (trimmedDir?.isEmpty == false) ? trimmedDir : nil
    let ruleLabels = rule?.labels ?? []
    let explicitRulePaused: Bool? = (rule?.addPaused == true) ? true : nil
    let routingEntryPoint: ImportRoutingEntryPoint = source.isManual ? .rssManualAdd : .rssAutoAdd

    func heldOutcome(for hold: ImportRoutingHold?) -> RSSAddItemOutcome {
      let detail =
        hold?.reason.localizedDescription
        ?? L10n.string("Import held for review.")
      let message = L10n.format(
        "RSS held %@ (%@): %@",
        SensitiveTextRedactor.redactSensitiveText(item.title),
        SensitiveTextRedactor.redactSensitiveText(source.feed.name),
        detail
      )
      if hold?.reason == .unreadableTrackerProfiles {
        return .heldForUnreadableProfiles(message)
      }
      return .failed(message)
    }

    @MainActor func routingInvalidationOutcome(
      for plan: ImportRoutingPlan,
      trackerInputs: [String]
    ) -> RSSAddItemOutcome? {
      guard !source.isManual else { return nil }
      guard
        let changedDecision = invalidatedUnattendedRoutingDecision(
          for: plan,
          entryPoint: routingEntryPoint,
          trackerInputs: trackerInputs,
          explicitDownloadDir: explicitRuleDir,
          explicitLabels: ruleLabels,
          explicitPaused: explicitRulePaused,
          defaultPaused: paused
        )
      else {
        return nil
      }
      if let hold = changedDecision.hold {
        return heldOutcome(for: hold)
      }
      return .obsolete
    }

    // Both backends throw CancellationError/profileChanged on a rejected attempt. Keep the reason
    // from that attempt even if the connection changes again before the error reaches us.
    var rejection: RSSAddItemOutcome?
    func makeBoundSafetyCheck(
      for plan: ImportRoutingPlan,
      trackerInputs: [String]
    ) -> TorrentAddCheck {
      { @MainActor in
        guard rejection == nil else { return false }
        rejection = preparationFailure()
        if rejection == nil,
          let invalid = routingInvalidationOutcome(for: plan, trackerInputs: trackerInputs)
        {
          rejection = invalid
        }
        return rejection == nil
      }
    }

    func makeBoundCanSubmit(
      for plan: ImportRoutingPlan,
      trackerInputs: [String]
    ) -> TorrentAddCheck {
      { @MainActor in
        guard rejection == nil else { return false }
        rejection = preparationFailure()
        if rejection == nil,
          let invalid = routingInvalidationOutcome(for: plan, trackerInputs: trackerInputs)
        {
          rejection = invalid
        }
        if rejection == nil, !plan.routesAwayFromFallbackServer, !plan.paused,
          !self.isDaemonVerifiedPTSafeForAutoAdd
        {
          rejection = blockedBySafeMode()
        }
        return rejection == nil
      }
    }

    func recheckRuleOffMainActor() async -> RSSAddItemOutcome? {
      guard !source.isManual, let rule else { return nil }
      switch await currentRuleOffMainActor(for: item, matching: rule, source: source) {
      case .matched:
        return nil
      case .staleFeed, .revoked:
        return .obsolete
      }
    }

    func verifyTargetSafetyIfNeeded(
      for plan: ImportRoutingPlan,
      trackerInputs: [String]
    ) async -> RSSAddItemOutcome? {
      guard !source.isManual, !plan.paused, ptSafeModeEnabled,
        !plan.routesAwayFromFallbackServer
      else { return nil }
      if let invalid = routingInvalidationOutcome(for: plan, trackerInputs: trackerInputs) {
        return invalid
      }
      if sessionConfig?.isPTSafe != true {
        let safetyCheck = makeBoundSafetyCheck(for: plan, trackerInputs: trackerInputs)
        _ = await BackendProfileBinding.withSubmissionCheck(safetyCheck) {
          await enforcePTSafeModeIfNeeded(announceIfChanged: false)
        }
        if Task.isCancelled { return rejection ?? .obsolete }
        if let rejection { return rejection }
        if let obsolete = await recheckRuleOffMainActor() { return obsolete }
        if let failure = preparationFailure() { return failure }
        if let invalid = routingInvalidationOutcome(for: plan, trackerInputs: trackerInputs) {
          return invalid
        }
      }
      guard isDaemonVerifiedPTSafeForAutoAdd else { return blockedBySafeMode() }
      return nil
    }

    if let failure = preparationFailure() { return failure }

    guard let rawDownloadURL = item.downloadURL,
      let downloadURL = URL(string: rawDownloadURL),
      let scheme = downloadURL.scheme?.lowercased(),
      scheme == "http" || scheme == "https" || scheme == "magnet"
    else {
      return .failed(
        L10n.format(
          "RSS item has no valid download URL: %@",
          SensitiveTextRedactor.redactSensitiveText(item.title)
        )
      )
    }

    if !source.isManual && trackerProfilesUnreadable {
      let routingDecision = resolveImportRouting(
        entryPoint: routingEntryPoint,
        explicitDownloadDir: explicitRuleDir,
        explicitLabels: ruleLabels,
        explicitPaused: explicitRulePaused,
        defaultPaused: paused
      )
      if case .held(let hold) = routingDecision {
        return heldOutcome(for: hold)
      }
    }

    do {
      let result: AddTorrentResult
      let addedOnSelectedServer: Bool
      if scheme == "magnet" {
        let trackerInputs = ImportRoutingResolver.extractTrackerHosts(fromSource: rawDownloadURL)
        let routingDecision = resolveImportRouting(
          entryPoint: routingEntryPoint,
          trackerInputs: trackerInputs,
          explicitDownloadDir: explicitRuleDir,
          explicitLabels: ruleLabels,
          explicitPaused: explicitRulePaused,
          defaultPaused: paused
        )
        guard case .ready(let plan) = routingDecision else {
          return heldOutcome(for: routingDecision.hold)
        }
        if let failure = await verifyTargetSafetyIfNeeded(for: plan, trackerInputs: trackerInputs) {
          return failure
        }
        addedOnSelectedServer = !plan.routesAwayFromFallbackServer
        result = try await addTorrentRouted(
          plan: plan,
          filenameOrMagnet: rawDownloadURL,
          refreshAfterAdd: source.isManual,
          showSafetyWarning: false,
          canEnforceSafety: makeBoundSafetyCheck(for: plan, trackerInputs: trackerInputs),
          canSubmit: makeBoundCanSubmit(for: plan, trackerInputs: trackerInputs),
          isCurrent: isCurrent
        )
      } else {
        let metadata = try await rssFeedFetcher.downloadTorrentMetadata(url: downloadURL)
        if let obsolete = await recheckRuleOffMainActor() { return obsolete }
        if let failure = preparationFailure() { return failure }
        let trackerInputs = ImportRoutingResolver.extractTrackerHosts(from: metadata)
        let routingDecision = resolveImportRouting(
          entryPoint: routingEntryPoint,
          trackerInputs: trackerInputs,
          explicitDownloadDir: explicitRuleDir,
          explicitLabels: ruleLabels,
          explicitPaused: explicitRulePaused,
          defaultPaused: paused
        )
        guard case .ready(let plan) = routingDecision else {
          return heldOutcome(for: routingDecision.hold)
        }
        if let failure = await verifyTargetSafetyIfNeeded(for: plan, trackerInputs: trackerInputs) {
          return failure
        }
        addedOnSelectedServer = !plan.routesAwayFromFallbackServer
        result = try await addTorrentRouted(
          plan: plan,
          metainfoBase64: metadata.metainfoBase64,
          refreshAfterAdd: source.isManual,
          showSafetyWarning: false,
          canEnforceSafety: makeBoundSafetyCheck(for: plan, trackerInputs: trackerInputs),
          canSubmit: makeBoundCanSubmit(for: plan, trackerInputs: trackerInputs),
          isCurrent: isCurrent
        )
      }
      return result.isDuplicate
        ? .duplicate
        : .added(
          torrentName: SensitiveTextRedactor.redactSensitiveText(result.name),
          onSelectedServer: addedOnSelectedServer
        )
    } catch is CancellationError {
      return rejection ?? .obsolete
    } catch is PTSafeModeGuardError {
      return rejection ?? preparationFailure() ?? blockedBySafeMode()
    } catch TransmissionRPCError.profileChanged {
      if let outcome = rejection ?? preparationFailure() {
        return outcome
      }
      let detail = redactedRSSErrorMessage(TransmissionRPCError.profileChanged)
      return .failed(
        L10n.format(
          "RSS failed to add %@ (%@): %@",
          SensitiveTextRedactor.redactSensitiveText(item.title),
          SensitiveTextRedactor.redactSensitiveText(source.feed.name),
          detail
        )
      )
    } catch {
      let detail = redactedRSSErrorMessage(error)
      return .failed(
        L10n.format(
          "RSS failed to add %@ (%@): %@",
          SensitiveTextRedactor.redactSensitiveText(item.title),
          SensitiveTextRedactor.redactSensitiveText(source.feed.name),
          detail
        )
      )
    }
  }

  private func fetchParsedRSSFeed(id feedID: UUID) async throws -> RSSParsedFeed {
    let storedURL: String?
    if let pending = pendingRSSURLChanges[feedID]?.pendingURL {
      storedURL = pending
    } else {
      storedURL = try rssFeedStore.loadFeedURL(for: feedID)
    }
    guard let rawURL = storedURL,
      !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw RSSFeedStoreError.missingFeedURL
    }
    switch RSSFeedStore.validateFeedURL(rawURL) {
    case .success(let url):
      return try await rssFeedFetcher.fetchFeed(url: url)
    case .failure(let validationError):
      throw RSSFeedStoreError.invalidURL(validationError)
    }
  }

  private func redactedRSSErrorMessage(_ error: Error) -> String {
    let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }

  func startRSSPollingScheduler() {
    rssPollingTask?.cancel()
    rssPollingTask = Task { [weak self] in
      if let self {
        await self.waitForInitialRSSLoad()
      }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(60))
        guard !Task.isCancelled, let self else { break }
        await self.pollAllEnabledRSSFeeds(dueOnly: true)
      }
    }
  }

}
