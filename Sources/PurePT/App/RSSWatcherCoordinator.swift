import Foundation
import Observation
import PurePTCore

/// Isolates RSS watcher state and background feed tasks from high-frequency torrent polling.
@Observable
@MainActor
final class RSSWatcherCoordinator {
  var isRSSManagerPresented: Bool = false
  var rssFeeds: [RSSFeed] = []
  var hasCompletedInitialRSSLoad: Bool = false
  var hasPendingRSSSave: Bool = false
  var lastRSSPersistErrorMessage: String?
  var rssPreviewItemsByFeedID: [UUID: [RSSFeedItem]] = [:]
  var inFlightRSSFeedIDs: Set<UUID> = []
  var isPollingAllRSSFeeds: Bool = false
  var pendingRSSURLChanges: [UUID: RSSFeedStore.URLChange] = [:]
  var rssCredentialFailures: [UUID: KeychainAccessFailure] = [:]

  @ObservationIgnored let rssFeedStore: RSSFeedStore
  @ObservationIgnored let rssFeedFetcher: RSSFeedFetcher
  @ObservationIgnored var rssPollingTask: Task<Void, Never>?
  @ObservationIgnored var rssLoadTask: Task<Void, Never>?
  @ObservationIgnored var initialRSSLoad: RSSFeedStore.PendingLoad?
  @ObservationIgnored var deletedBeforeInitialRSSLoad: Set<UUID> = []
  // Distinguish credential-only URL changes without retaining secrets in import snapshots.
  @ObservationIgnored var rssFeedURLRevisions: [UUID: UUID] = [:]
  @ObservationIgnored var rssPersistGeneration: UInt64 = 0
  @ObservationIgnored var pendingRSSWriteGeneration: UInt64?

  init(rssFeedStore: RSSFeedStore, rssFeedFetcher: RSSFeedFetcher) {
    self.rssFeedStore = rssFeedStore
    self.rssFeedFetcher = rssFeedFetcher
  }

  /// Hook invoked on server switch; RSS feeds are global and retain their loaded state.
  func resetForServerSwitch() {
    // No server-scoped ephemeral state is cleared on switch; in-flight imports revalidate via
    // ProfileBoundRPCExecutor and their profile/epoch guards.
  }
}
