import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue154MockWidgetReloader: WidgetCenterReloading, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var reloadCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }

  func reloadStatusWidget() {
    lock.lock()
    count += 1
    lock.unlock()
  }
}

private final class Issue154MutableClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ start: Date) {
    self.current = start
  }

  var now: Date {
    lock.lock()
    defer { lock.unlock() }
    return current
  }

  func advance(by seconds: TimeInterval) {
    lock.lock()
    current = current.addingTimeInterval(seconds)
    lock.unlock()
  }
}

private final class Issue154MockRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var uploadSpeed: Int64 = 100_000
  private var secondsSeeding: Int64 = 1_000
  private var errorCode: Int = 0
  private var errorString: String = ""
  private var altSpeedEnabled: Bool = false

  func setState(
    uploadSpeed: Int64,
    secondsSeeding: Int64,
    errorCode: Int = 0,
    errorString: String = "",
    altSpeedEnabled: Bool = false
  ) {
    lock.lock()
    self.uploadSpeed = uploadSpeed
    self.secondsSeeding = secondsSeeding
    self.errorCode = errorCode
    self.errorString = errorString
    self.altSpeedEnabled = altSpeedEnabled
    lock.unlock()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""

    let (up, seeded, errCode, errStr, turtle): (Int64, Int64, Int, String, Bool) = lock.withLock {
      (uploadSpeed, secondsSeeding, errorCode, errorString, altSpeedEnabled)
    }

    let responseDict: [String: Any]
    switch method {
    case "session-get":
      responseDict = [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": turtle,
          "alt-speed-down": 500,
          "alt-speed-up": 200,
          "download-dir": "/downloads",
          "peer-port": 51413,
          "rpc-version": 17,
        ],
      ]
    case "session-stats":
      responseDict = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 1,
          "pausedTorrentCount": 0,
          "torrentCount": 1,
          "downloadSpeed": 0,
          "uploadSpeed": up,
          "cumulative-stats": [
            "uploadedBytes": 1_000_000,
            "downloadedBytes": 500_000,
            "filesAdded": 1,
            "sessionCount": 1,
            "secondsActive": 600,
          ],
          "current-stats": [
            "uploadedBytes": 100_000,
            "downloadedBytes": 0,
            "filesAdded": 0,
            "sessionCount": 1,
            "secondsActive": 60,
          ],
        ],
      ]
    case "torrent-get":
      let torrentObj: [String: Any] = [
        "id": 1,
        "hashString": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "name": "Linux.ISO",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 1_000_000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": up,
        "uploadRatio": 2.0,
        "uploadedEver": 2_000_000,
        "downloadedEver": 1_000_000,
        "secondsSeeding": seeded,
        "eta": -1,
        "error": errCode,
        "errorString": errStr,
        "downloadDir": "/downloads",
        "addedDate": 1_700_000_000,
        "labels": ["linux"],
        "isPrivate": true,
      ]
      responseDict = [
        "result": "success",
        "arguments": [
          "torrents": [torrentObj],
          "removed": [],
        ],
      ]
    case "port-test":
      responseDict = ["result": "success", "arguments": ["port-is-open": true]]
    default:
      responseDict = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: responseDict)
    let url = request.url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc")
    let response = HTTPURLResponse(
      url: url ?? URL(fileURLWithPath: "/"),
      statusCode: 200,
      httpVersion: "HTTP/1.1",
      headerFields: ["X-Transmission-Session-Id": "session-154"]
    )
    return (data, response ?? URLResponse())
  }
}

@Suite("Issue #154 Performance, Widget Throttle & Caching Tests")
struct Issue154PerformanceAndWidgetThrottleTests {
  @Test(
    "Widget snapshot throttles speed-only polls (5s disk / 60s reload) and reloads on change"
  )
  @MainActor
  func widgetSnapshotThrottleAndDecoupledReload() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue154-widget-throttle")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue154-widget-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let clock = Issue154MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue154MockRPCTransport()
    transport.setState(uploadSpeed: 100_000, secondsSeeding: 1_000)

    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now },
      widgetSnapshotStore: store,
      widgetCenterReloader: reloader
    )

    // Initial connect refresh: structural transition (wasDisconnected) -> immediate write & reload.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 100_000)

    // 2s later, speed-only delta tick: MUST be throttled (no disk write or WidgetCenter reload).
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 222_000, secondsSeeding: 1_002)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 100_000)

    // 6s later (8s total): disk write runs (≥5s), but WidgetCenter reload stays throttled (<60s).
    clock.advance(by: 6)
    transport.setState(uploadSpeed: 333_000, secondsSeeding: 1_008)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 333_000)
    #expect(reloader.reloadCount == 1)

    // 61s later: speed-only tick now triggers both disk write and WidgetCenter reload (≥60s).
    clock.advance(by: 61)
    transport.setState(uploadSpeed: 444_000, secondsSeeding: 1_069)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 444_000)
    #expect(reloader.reloadCount == 2)

    // 1s later, structural state change (Turtle Mode enabled): immediate write & immediate reload!
    clock.advance(by: 1)
    transport.setState(uploadSpeed: 444_000, secondsSeeding: 1_070, altSpeedEnabled: true)
    await state.refresh(forceSessionFetch: true, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.isTurtleModeEnabled == true)
    #expect(reloader.reloadCount == 3)
  }

  @Test("Speed-only delta ticks do not bump fleetSearchRevision and preserve structural summaries")
  @MainActor
  func speedOnlyDeltaPreservesFleetRevisionAndSummaries() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue154-fleet-rev")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue154MockRPCTransport()
    transport.setState(uploadSpeed: 100_000, secondsSeeding: 1_000)

    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.hasAnyTorrents)
    #expect(state.hasFilteredTorrents)
    #expect(!state.hasSelectedTorrents)
    let revisionAfterInitial = state.fleetSearchRevision

    // Speed-only delta update: fleetSearchRevision must stay unchanged.
    transport.setState(uploadSpeed: 900_000, secondsSeeding: 1_002)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    #expect(state.fleetSearchRevision == revisionAfterInitial)
    #expect(state.filterCounts.seeding == 1)

    // Error state change: fleetSearchRevision must increment.
    transport.setState(
      uploadSpeed: 0,
      secondsSeeding: 1_004,
      errorCode: 2,
      errorString: "Tracker unreachable"
    )
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    #expect(state.fleetSearchRevision == revisionAfterInitial &+ 1)
    #expect(state.filterCounts.errors == 1)
  }

  @Test(
    "TorrentRowPresentation caches redacted error banners and diagnoses by error and locale"
  )
  func torrentRowPresentationCaching() {
    let cache = TorrentRowPresentation.ErrorPresentationCache()
    let torrent = Torrent(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      name: "Linux.ISO",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 2,
      errorString:
        "Unregistered torrent https://tracker.example.org/announce?passkey=secret1234567890",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      isPrivate: true,
      secondsSeeding: 1_000
    )
    let unrelatedTorrent = Torrent(
      id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
      name: "Other.ISO",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 2,
      errorString: "Unrelated parallel cache entry",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      isPrivate: true,
      secondsSeeding: 500
    )

    var englishBanner: String?
    L10n.withLanguageMode(.english) {
      let firstBanner = TorrentRowPresentation.errorBannerText(for: torrent, cache: cache)
      let secondBanner = TorrentRowPresentation.errorBannerText(for: torrent, cache: cache)
      englishBanner = firstBanner
      #expect(firstBanner == secondBanner)
      #expect(firstBanner?.contains("secret1234567890") == false)
      #expect(cache.bannerCount == 1)

      // Populating the shared cache must not perturb the isolated cache.
      _ = TorrentRowPresentation.errorBannerText(for: unrelatedTorrent)
      #expect(cache.bannerCount == 1)

      let firstDiag = TorrentRowPresentation.errorDiagnosis(for: torrent, cache: cache)
      let secondDiag = TorrentRowPresentation.errorDiagnosis(for: torrent, cache: cache)
      #expect(firstDiag == secondDiag)
      #expect(cache.diagnosisCount == 1)
    }

    // Different locale adds a separate cache entry rather than returning wrong-locale text.
    L10n.withLanguageMode(.simplifiedChinese) {
      let chineseBanner = TorrentRowPresentation.errorBannerText(for: torrent, cache: cache)
      #expect(chineseBanner?.contains("secret1234567890") == false)
      #expect(chineseBanner != englishBanner)
      #expect(cache.bannerCount == 2)
    }
  }

  @Test("Widget snapshot burst publishes coalesce to latest-only and preserve reload flag")
  @MainActor
  func widgetSnapshotBurstCoalescingAndCancellationSafety() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue154-widget-coalesce"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue154-coalesce-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let clock = Issue154MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let transport = Issue154MockRPCTransport()
    transport.setState(uploadSpeed: 100_000, secondsSeeding: 1_000)

    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now },
      widgetSnapshotStore: store,
      widgetCenterReloader: reloader
    )

    // Seed initial connected state.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    func makeStats(uploadSpeed: Int64) -> SessionStats {
      SessionStats(
        activeTorrentCount: 1,
        downloadSpeed: 0,
        pausedTorrentCount: 0,
        torrentCount: 1,
        uploadSpeed: uploadSpeed,
        cumulativeStats: UsageStats(
          uploadedBytes: 0,
          downloadedBytes: 0,
          filesAdded: 0,
          sessionCount: 1,
          secondsActive: 60
        ),
        currentStats: UsageStats(
          uploadedBytes: 0,
          downloadedBytes: 0,
          filesAdded: 0,
          sessionCount: 1,
          secondsActive: 60
        )
      )
    }

    // Enqueue a structural publish (shouldReloadWidget = true), then immediately supersede it
    // with a non-reloading disk-only publish before the worker drains.
    clock.advance(by: 10)
    state.sessionStats = makeStats(uploadSpeed: 555_000)
    state.publishWidgetSnapshotIfNeeded(forceImmediate: true)

    clock.advance(by: 10)
    state.sessionStats = makeStats(uploadSpeed: 777_000)
    state.publishWidgetSnapshotIfNeeded(forceImmediate: false)

    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 777_000)
    // Reload flag from the first burst job must be preserved across coalescing.
    #expect(reloader.reloadCount >= 2)

    // Cancel in-flight work and immediately schedule a replacement publish; the cancelled
    // task must not clobber the replacement task handle or overwrite the newer snapshot.
    clock.advance(by: 10)
    state.sessionStats = makeStats(uploadSpeed: 111_000)
    state.publishWidgetSnapshotIfNeeded(forceImmediate: true)
    state.cancelPendingWidgetSnapshotWrites()

    clock.advance(by: 10)
    state.sessionStats = makeStats(uploadSpeed: 999_000)
    state.publishWidgetSnapshotIfNeeded(forceImmediate: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 999_000)
  }

  @Test("Summary caches stay accurate across multi-token search, selection, and language switches")
  @MainActor
  func summaryCacheParityWithMultiTokenSearchAndLanguageMode() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue154-summary-parity"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let id1 = TorrentID("1111111111111111111111111111111111111111")
    let id2 = TorrentID("2222222222222222222222222222222222222222")
    let t1 = Torrent(
      id: id1,
      name: "Ubuntu 24.04 Desktop ISO",
      status: .stopped,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/Media/Linux",
      addedDate: 1_700_000_000,
      labels: ["linux"],
      isPrivate: true,
      secondsSeeding: 100
    )
    let t2 = Torrent(
      id: id2,
      name: "Debian Netinst",
      status: .seed,
      percentDone: 1.0,
      totalSize: 500_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 50_000,
      uploadRatio: 2.0,
      uploadedEver: 1_000_000,
      downloadedEver: 500_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/Media/BSD",
      addedDate: 1_700_000_000,
      labels: ["debian"],
      isPrivate: true,
      secondsSeeding: 200
    )

    // Full replacement (leaves torrentSearchIndex unbuilt) + multi-token AND query.
    state.torrents = [t1, t2]
    state.selectedTorrentIDs = [id1]
    state.searchQuery = "ubuntu iso"

    #expect(state.hasFilteredTorrents)
    #expect(state.hasSelectedTorrents)
    #expect(state.allSelectedTorrentsPaused)
    #expect(state.filteredTorrents.map(\.id) == [id1])

    // Multi-token query that matches downloadDir + name when index is unbuilt after full sync.
    state.torrents = [t1, t2]
    state.searchQuery = "media ubuntu"
    #expect(state.hasFilteredTorrents)
    #expect(state.hasSelectedTorrents)

    // Switching languageMode invalidates search index and keeps summary flags consistent.
    state.languageMode = .simplifiedChinese
    #expect(state.hasFilteredTorrents)
    #expect(state.hasSelectedTorrents)
    #expect(state.allSelectedTorrentsPaused)

    // Non-matching multi-token query clears visibility flags.
    state.searchQuery = "ubuntu bsd"
    #expect(!state.hasFilteredTorrents)
    #expect(!state.hasSelectedTorrents)
    #expect(!state.allSelectedTorrentsPaused)
  }
}
