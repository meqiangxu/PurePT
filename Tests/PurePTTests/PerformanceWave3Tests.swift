import Foundation
import Observation
import SwiftUI
import Testing

@testable import PurePT
@testable import PurePTCore

@Suite("Performance Wave 3 Optimizations")
struct PerformanceWave3Tests {
  private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int = 0

    var value: Int {
      lock.lock()
      defer { lock.unlock() }
      return storage
    }

    func increment() {
      lock.lock()
      storage += 1
      lock.unlock()
    }
  }

  private final class MutableDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ date: Date) {
      self.storage = date
    }

    var value: Date {
      get {
        lock.lock()
        defer { lock.unlock() }
        return storage
      }
      set {
        lock.lock()
        storage = newValue
        lock.unlock()
      }
    }
  }

  private func makeTorrent(
    id: Int = 1,
    name: String = "Ubuntu.24.04.iso",
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 10_000_000,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    uploadRatio: Double = 1.5,
    secondsSeeding: Int64 = 10_000,
    error: Int = 0,
    errorString: String = "",
    downloadDir: String = "/downloads",
    trackerStats: [TrackerStat] = [],
    files: [TorrentFile] = [],
    fileStats: [TorrentFileStat] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: status == .seed ? 0 : totalSize / 2,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * uploadRatio),
      downloadedEver: totalSize,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      trackerStats: trackerStats,
      files: files,
      fileStats: fileStats,
      secondsSeeding: secondsSeeding
    )
  }

  @MainActor
  private func makeAppState(
    nowProvider: @escaping @Sendable () -> Date = { Date() }
  ) throws -> (appState: AppState, cleanup: () -> Void) {
    let profile = ServerProfile(name: "Test", host: "127.0.0.1")
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "wave3")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: nowProvider
    )
    return (appState, { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) })
  }

  // MARK: - 1. Disk Reclaimer, Seeding Analytics, and Cross-Seed Caching

  @Test("reclaimReport caches within quantized minute and invalidates on dependencies")
  @MainActor
  func reclaimReportCachingAndInvalidation() throws {
    let baseDate = Date(timeIntervalSince1970: 1_700_000_040)
    let clock = MutableDateBox(baseDate)
    let (appState, cleanup) = try makeAppState(nowProvider: { clock.value })
    defer { cleanup() }

    appState.torrents = [
      makeTorrent(id: 1, name: "Alpha", totalSize: 5_000_000_000)
    ]

    _ = appState.reclaimReport()
    _ = appState.reclaimReport()
    _ = appState.reclaimReport()
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)

    // Still inside the same quantized minute bucket.
    clock.value = baseDate.addingTimeInterval(10)
    _ = appState.reclaimReport()
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)

    // Advancing across a 60s boundary invalidates.
    clock.value = baseDate.addingTimeInterval(65)
    _ = appState.reclaimReport()
    #expect(appState.reclaimReportRecomputeCountForTesting == 2)

    // Explicit `now:` preserves exact-second accuracy without minute quantization.
    let exactReport1 = appState.reclaimReport(now: baseDate)
    let exactReport2 = appState.reclaimReport(now: baseDate.addingTimeInterval(15))
    #expect(exactReport1 == exactReport2)
    #expect(appState.reclaimReportRecomputeCountForTesting == 4)

    // Mutating reclaimCriteria invalidates.
    appState.reclaimCriteria.minSizeBytes = 100
    _ = appState.reclaimReport()
    #expect(appState.reclaimReportRecomputeCountForTesting == 5)

    // Mutating hitAndRunPolicy invalidates.
    appState.hitAndRunPolicy.privateTorrentsOnly.toggle()
    _ = appState.reclaimReport()
    #expect(appState.reclaimReportRecomputeCountForTesting == 6)

    // Mutating torrents invalidates.
    appState.torrents = [
      makeTorrent(id: 1, name: "Alpha", totalSize: 5_000_000_000),
      makeTorrent(id: 2, name: "Beta", totalSize: 2_000_000_000),
    ]
    _ = appState.reclaimReport()
    #expect(appState.reclaimReportRecomputeCountForTesting == 7)
  }

  @Test("seedingAnalytics caches across reads and updates No Tracker host on locale change")
  @MainActor
  func seedingAnalyticsCachingAndLocalization() throws {
    let (appState, cleanup) = try makeAppState()
    defer { cleanup() }

    appState.torrents = [
      makeTorrent(id: 1, name: "NoTrackerTorrent", totalSize: 1_024_000, trackerStats: [])
    ]

    let snapshotEN = L10n.withLanguageMode(.english) {
      let first = appState.seedingAnalytics
      let second = appState.seedingAnalytics
      #expect(first == second)
      return first
    }
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 1)
    #expect(snapshotEN.trackerBreakdown.first?.displayHost == "No Tracker")

    let snapshotZH = L10n.withLanguageMode(.simplifiedChinese) {
      appState.seedingAnalytics
    }
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 2)
    #expect(
      snapshotZH.trackerBreakdown.first?.displayHost == L10n.string("No Tracker", locale: "zh-Hans")
    )

    // Changing sessionStats alone reuses the tracker aggregation without a full rebuild,
    // while updating the assembled snapshot with live session counters.
    appState.sessionStats = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 100,
      pausedTorrentCount: 0,
      torrentCount: 1,
      uploadSpeed: 200
    )
    let snapshotAfterSession = L10n.withLanguageMode(.simplifiedChinese) {
      appState.seedingAnalytics
    }
    #expect(appState.seedingAnalyticsRecomputeCountForTesting == 2)
    #expect(appState.seedingAnalyticsSnapshotCountForTesting == 3)
    #expect(snapshotAfterSession.liveUploadSpeed == 200)
    #expect(snapshotAfterSession.liveDownloadSpeed == 100)
  }

  @Test("CrossSeedMatcher.findCandidates remains exact without reserveCapacity overhead")
  func crossSeedMatcherExactness() {
    let meta = TorrentFileMetadata(
      sourceURL: nil,
      name: "Movie.2025.2160p.mkv",
      totalSize: 50_000_000,
      fileCount: 1,
      files: [
        TorrentParsedFile(index: 0, pathComponents: ["Movie.2025.2160p.mkv"], length: 50_000_000)
      ],
      announceURL: "https://tracker.alpha.org/announce",
      trackerHost: "tracker.alpha.org",
      isPrivate: true,
      torrentFileBytes: 1024,
      metainfoBase64: ""
    )
    let torrents = [
      makeTorrent(
        id: 1,
        name: "Movie.2025.2160p.mkv",
        status: .seed,
        percentDone: 1.0,
        totalSize: 50_000_000,
        downloadDir: "/downloads/movies",
        trackerStats: [
          TrackerStat(id: 1, announce: "https://tracker.beta.org/announce", host: "", tier: 0)
        ]
      ),
      makeTorrent(
        id: 2,
        name: "Other.mkv",
        totalSize: 50_000_000,
        downloadDir: "/downloads/other"
      ),
    ]

    let matches = CrossSeedMatcher.findCandidates(for: meta, in: torrents)
    #expect(matches.count == 1)
    #expect(matches.first?.torrentID == TorrentID("t1"))
    #expect(matches.first?.isDifferentTracker == true)
    #expect(CrossSeedMatcher.findCandidates(for: meta, in: []).isEmpty)
  }

  // MARK: - 2. Live-Sort Freeze Caching

  @Test("Live-sort freeze caches filteredTorrents and selectedTorrents and invalidates on unfreeze")
  @MainActor
  func liveSortFreezeCaching() throws {
    let (appState, cleanup) = try makeAppState()
    defer { cleanup() }

    appState.sortOption = .downloadSpeed
    appState.sortAscending = false
    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    appState.torrents = [
      makeTorrent(id: 1, name: "Slow", status: .download, percentDone: 0.5, rateDownload: 100),
      makeTorrent(id: 2, name: "Fast", status: .download, percentDone: 0.5, rateDownload: 1_000),
    ]
    appState.selectSingleTorrent(id1)

    // Initial read computes once.
    #expect(appState.filteredTorrents.map(\.id) == [id2, id1])
    #expect(appState.filteredTorrentsRecomputeCountForTesting == 1)

    // Entering hover freeze reuses cached order.
    appState.setTorrentListHovered(true)
    #expect(appState.isLiveSortOrderFrozen == true)
    #expect(appState.filteredTorrents.map(\.id) == [id2, id1])
    #expect(appState.filteredTorrentsRecomputeCountForTesting == 1)

    // Updating speeds while frozen preserves frozen order and computes once per poll update.
    appState.torrents = [
      makeTorrent(
        id: 1, name: "SlowNowFast", status: .download, percentDone: 0.6, rateDownload: 5_000),
      makeTorrent(
        id: 2, name: "FastNowSlow", status: .download, percentDone: 0.6, rateDownload: 50),
    ]
    #expect(appState.filteredTorrents.map(\.id) == [id2, id1])
    #expect(appState.filteredTorrents.map(\.id) == [id2, id1])
    #expect(appState.selectedTorrents.map(\.id) == [id1])
    #expect(appState.selectedTorrents.map(\.id) == [id1])
    #expect(appState.visibleFilteredTorrentIDs == Set([id1, id2]))
    #expect(appState.filteredTorrentsRecomputeCountForTesting == 2)

    // Unfreezing invalidates frozen cache and restores live sort order immediately.
    appState.setTorrentListHovered(false)
    #expect(appState.isLiveSortOrderFrozen == false)
    #expect(appState.filteredTorrents.map(\.id) == [id1, id2])
    #expect(appState.filteredTorrentsRecomputeCountForTesting == 3)
  }

  // MARK: - 3. 10k-File Static/Dynamic Split & Capped Local File Scan

  @Test("InspectorFileTreeCacheStore avoids topology/view rebuilds on 10k-file stats updates")
  @MainActor
  func inspectorFileTreeStaticDynamicSplit10k() {
    let fileCount = 10_000
    var files: [TorrentFile] = []
    var fileStats: [TorrentFileStat] = []
    files.reserveCapacity(fileCount)
    fileStats.reserveCapacity(fileCount)

    for index in 0..<fileCount {
      let folder = String(format: "Season_%02d", index / 500)
      let name = String(format: "Release/%@/Episode_%05d.mkv", folder, index)
      files.append(TorrentFile(name: name, length: 1_000, bytesCompleted: 0))
      fileStats.append(TorrentFileStat(bytesCompleted: 0, wanted: true, priority: 0))
    }

    let store = InspectorFileTreeCacheStore()
    let initial = store.resolve(
      identityKey: "hash-10k",
      files: files,
      fileStats: fileStats,
      searchQuery: "",
      expandedDirIDs: ["dir:Release"]
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 1)
    #expect(store.statsBuildCountForTesting == 1)
    #expect(initial.topology.fileCount == fileCount)
    #expect(initial.stats.wantedCount == fileCount)

    // Update fileStats only (progress, wanted, priority) -> zero topology/view rebuilds.
    fileStats[0] = TorrentFileStat(bytesCompleted: 1_000, wanted: false, priority: 1)
    let updatedStats = store.resolve(
      identityKey: "hash-10k",
      files: files,
      fileStats: fileStats,
      searchQuery: "",
      expandedDirIDs: ["dir:Release"]
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 1)
    #expect(store.statsBuildCountForTesting == 2)
    #expect(updatedStats.stats.wantedCount == fileCount - 1)
    #expect(updatedStats.stats.wantedBytes == Int64(fileCount - 1) * 1_000)

    // Search query rebuilds view without rebuilding topology.
    let searched = store.resolve(
      identityKey: "hash-10k",
      files: files,
      fileStats: fileStats,
      searchQuery: "Episode_00000",
      expandedDirIDs: ["dir:Release"]
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 2)
    #expect(searched.matchingIndices == [0])

    // Switching identityKey rebuilds topology.
    _ = store.resolve(
      identityKey: "hash-other",
      files: files,
      fileStats: fileStats,
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
  }

  @Test("InspectorLocalFileScanner caps disk probes at maxNodes")
  func inspectorLocalFileScannerCap() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-scan-cap-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var files: [TorrentFile] = []
    var fileStats: [TorrentFileStat] = []
    for index in 0..<25 {
      let name = "file_\(index).dat"
      let fileURL = tempDir.appendingPathComponent(name)
      try Data("ok".utf8).write(to: fileURL)
      files.append(TorrentFile(name: name, length: 2, bytesCompleted: 2))
      fileStats.append(TorrentFileStat(bytesCompleted: 2, wanted: true, priority: 0))
    }

    let topology = InspectorFileTreeBuilder.buildTopology(from: files)
    let rows = InspectorFileTreeBuilder.flattenedVisibleTopologyRows(
      from: topology.roots,
      expandedDirectoryIDs: []
    )
    let stats = InspectorFileTreeBuilder.computeStats(
      for: topology.roots,
      files: files,
      fileStats: fileStats,
      matchingIndices: topology.allIndices
    )

    let capped = InspectorLocalFileScanner.scan(
      rows: rows,
      metricsByNodeID: stats.metricsByNodeID,
      baseDirectory: tempDir,
      maxNodes: 10
    )
    #expect(capped.probedNodeCount == 10)
    #expect(capped.truncated == true)
    #expect(capped.urls.count == 10)
  }

  // MARK: - 4. L10n Lazy Resolution & Locale Change Invalidation

  @Test("L10n skips system preferred-language resolution unless .system in localized bundle")
  func l10nLazyResolutionAndInvalidation() {
    let center = NotificationCenter()
    let calls = LockedCounter()
    let cache = SystemPreferredLanguageCache(notificationCenter: center) {
      calls.increment()
      return ["zh-Hans-US", "en-US"]
    }
    let runtime = LocalizationRuntime(systemLocaleResolver: { cache.resolvedLocale() })

    // Explicit locale, explicit override, or non-localized bundle -> 0 system resolver calls.
    #expect(runtime.resolvedLocale(explicitLocale: "es", isLocalizedAppBundle: true) == "es")
    #expect(
      runtime.resolvedLocale(overrideMode: .simplifiedChinese, isLocalizedAppBundle: true)
        == "zh-Hans"
    )
    #expect(runtime.resolvedLocale(overrideMode: .system, isLocalizedAppBundle: false) == "en")
    _ = runtime.string("Refresh", overrideMode: .english, isLocalizedAppBundle: true)
    _ = runtime.format(
      "%lld selected", overrideMode: .system, isLocalizedAppBundle: false, arguments: [3])
    #expect(calls.value == 0)

    // .system in localized bundle resolves once and caches.
    #expect(runtime.resolvedLocale(overrideMode: .system, isLocalizedAppBundle: true) == "zh-Hans")
    #expect(runtime.resolvedLocale(overrideMode: .system, isLocalizedAppBundle: true) == "zh-Hans")
    #expect(calls.value == 1)

    // Locale change notification invalidates cache so next lookup re-resolves once.
    center.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
    #expect(runtime.resolvedLocale(overrideMode: .system, isLocalizedAppBundle: true) == "zh-Hans")
    #expect(calls.value == 2)
  }

  // MARK: - 5. Idle-Polling Observation Isolation, Selection Pruning, and Table Tooltip Cache

  @Test("TorrentSelectionObservationStore avoids mutations when no IDs are removed")
  @MainActor
  func selectionObservationStoreZeroChurnPruning() {
    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    let id3 = TorrentID("t3")
    let store = TorrentSelectionObservationStore()
    _ = store.state(for: id1)
    _ = store.state(for: id2)
    store.updateSelection(oldValue: [], newValue: [id1])

    store.prune(removedIDs: [])
    store.prune(validIDs: Set([id1, id2, id3]))
    #expect(store.pruneMutationCountForTesting == 0)

    store.prune(removedIDs: [id2])
    #expect(store.pruneMutationCountForTesting == 1)
  }

  @Test("Warm H&R filter caches observe tracker profile changes")
  @MainActor
  func observeTrackerProfileChanges() throws {
    let (state, cleanup) = try makeAppState()
    defer { cleanup() }
    state.selectedFilter = .hitAndRun
    _ = state.filteredTorrents
    _ = state.visibleFilteredTorrentIDs
    let changes = LockedCounter()
    withObservationTracking {
      _ = state.filteredTorrents
    } onChange: {
      changes.increment()
    }
    withObservationTracking {
      _ = state.visibleFilteredTorrentIDs
    } onChange: {
      changes.increment()
    }
    _ = try state.upsertTrackerProfile(
      TrackerProfile(displayName: "Site", hostRules: [TrackerHostRule(host: "x.test")])
    ).get()
    #expect(changes.value == 2)
  }

  @Test("Idle-polling observation tracking and TorrentTableErrorTooltipCache redaction")
  @MainActor
  func observationIsolationAndTooltipCache() throws {
    let (appState, cleanup) = try makeAppState()
    defer { cleanup() }

    let invalidations = LockedCounter()
    withObservationTracking {
      _ = appState.isInteractiveSessionActive
      _ = appState.filteredTorrents
    } onChange: {
      invalidations.increment()
    }
    // Reading non-mutating state does not fire onChange.
    #expect(invalidations.value == 0)

    let secretURL = "https://tracker.example.com/announce?passkey=TOPSECRET999"
    let errored = makeTorrent(
      id: 42,
      name: "Errored",
      status: .seed,
      error: 2,
      errorString: "Tracker failed for \(secretURL)",
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: secretURL,
          host: "tracker.example.com",
          tier: 0,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Error at \(secretURL)",
          hasAnnounced: true
        )
      ]
    )

    let cache = TorrentTableErrorTooltipCache()
    let t1 = cache.tooltip(for: errored, locale: "en")
    let t2 = cache.tooltip(for: errored, locale: "en")
    let t3 = cache.tooltip(for: errored, locale: "en")
    #expect(t1 != nil)
    #expect(t1 == t2)
    #expect(t2 == t3)
    #expect(t1?.contains("TOPSECRET999") == false)
    #expect(cache.computeCountForTesting == 1)

    // Changing locale invalidates and recomputes once.
    _ = cache.tooltip(for: errored, locale: "zh-Hans")
    #expect(cache.computeCountForTesting == 2)
  }

  @Test("TorrentTableErrorTooltipCache invalidates on multi-tracker message changes")
  @MainActor
  func multiTrackerTooltipCacheInvalidation() {
    let cache = TorrentTableErrorTooltipCache()

    // Case 1: hasError == false, earlier unannounced tracker with non-empty result,
    // later announced tracker whose result changes.
    let unannounced = TrackerStat(
      id: 1,
      announce: "https://t1.example.com/announce",
      host: "t1.example.com",
      tier: 0,
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "Stale unannounced",
      hasAnnounced: false
    )
    let announcedV1 = TrackerStat(
      id: 2,
      announce: "https://t2.example.com/announce",
      host: "t2.example.com",
      tier: 1,
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "Error V1",
      hasAnnounced: true
    )
    let announcedV2 = TrackerStat(
      id: 2,
      announce: "https://t2.example.com/announce",
      host: "t2.example.com",
      tier: 1,
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "Error V2",
      hasAnnounced: true
    )

    let tV1 = makeTorrent(
      id: 99, error: 0, errorString: "", trackerStats: [unannounced, announcedV1])
    let tV2 = makeTorrent(
      id: 99, error: 0, errorString: "", trackerStats: [unannounced, announcedV2])

    #expect(cache.tooltip(for: tV1, locale: "en")?.contains("Error V1") == true)
    #expect(cache.tooltip(for: tV2, locale: "en")?.contains("Error V2") == true)
    #expect(cache.computeCountForTesting == 2)
  }

  @Test("SystemPreferredLanguageCache ignores stale in-flight resolution after invalidate")
  func systemPreferredLanguageCacheGenerationGuard() {
    let center = NotificationCenter()
    let calls = LockedCounter()
    let cache = SystemPreferredLanguageCache(notificationCenter: center) {
      let callIndex = calls.value
      calls.increment()
      if callIndex == 0 {
        // Simulate concurrent invalidation while first resolver is in flight.
        center.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        return ["es-ES"]
      }
      return ["zh-Hans-CN"]
    }

    // First call returns its in-flight result, but must NOT poison the cache.
    #expect(cache.preferredLanguages() == ["es-ES"])
    // Subsequent call must re-resolve to the post-invalidation language list.
    #expect(cache.preferredLanguages() == ["zh-Hans-CN"])
    #expect(calls.value == 2)
  }
}
