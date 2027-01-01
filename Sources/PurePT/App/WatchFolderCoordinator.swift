import Foundation
import Observation
import PurePTCore

/// Isolates watch-folder monitoring and pending add-torrent state from live transfer polling.
@Observable
@MainActor
final class WatchFolderCoordinator {
  var watchFolderSettings: WatchFolderSettings
  var watchFolderStatus: WatchFolderStatus = .inactive
  var isAddTorrentSheetPresented: Bool = false
  var pendingTorrentFileURL: URL?
  var pendingTorrentFromWatchFolder: Bool = false
  @ObservationIgnored var pendingMultiServerWatchFolderSourceURL: URL?
  @ObservationIgnored var pendingMultiServerWatchFolderSourceSignature:
    WatchFolderMonitor.FileSignature?
  @ObservationIgnored var lastMultiServerWatchFolderCleanupTask: Task<Void, Never>?
  var pendingMagnetURL: String?
  var pendingAddTorrentPrefill: AddTorrentURLPrefill?
  var heldWatchImports: [HeldWatchImport] = []
  var activeHeldWatchImportIDs: Set<UUID> = []

  @ObservationIgnored let watchFolderMonitor: WatchFolderMonitor
  @ObservationIgnored var queuedAddTorrentRequests: [QueuedAddTorrentSource] = []
  @ObservationIgnored var pendingWatchImports: [PendingWatchImport] = []
  @ObservationIgnored var isFlushingPendingAutoAdds: Bool = false
  @ObservationIgnored var watchFolderGeneration: Int = 0
  @ObservationIgnored var lastConfiguredWatchFolderPath: String?

  init(
    watchFolderSettings: WatchFolderSettings,
    watchFolderMonitor: WatchFolderMonitor
  ) {
    self.watchFolderSettings = watchFolderSettings
    self.watchFolderMonitor = watchFolderMonitor
  }

  /// Hook invoked on server switch; queued imports revalidate against profile and epoch checks.
  func resetForServerSwitch() {
    // Queued requests and watch imports are intentionally preserved across transient switches
    // until discardInvalidWatchImports() or submission guards prune invalid targets.
  }
}
