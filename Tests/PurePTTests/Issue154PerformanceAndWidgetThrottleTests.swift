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
  private var requestGate: Issue171Signal?

  func holdRequests() -> Issue171Signal {
    let gate = Issue171Signal()
    lock.withLock { requestGate = gate }
    return gate
  }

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
    if let gate = lock.withLock({ requestGate }) {
      await gate.wait()
      try Task.checkCancellation()
    }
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

private final class Issue214MatrixMockRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrents: [[String: Any]] = []
  private var removed: [Int] = []

  func setPayload(torrents: [[String: Any]], removed: [Int]) {
    lock.lock()
    self.torrents = torrents
    self.removed = removed
    lock.unlock()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""

    let (currentTorrents, currentRemoved) = lock.withLock { (torrents, removed) }
    let responseDict: [String: Any]
    switch method {
    case "session-get":
      responseDict = [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": false,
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
          "activeTorrentCount": currentTorrents.count,
          "pausedTorrentCount": 0,
          "torrentCount": currentTorrents.count,
          "downloadSpeed": 0,
          "uploadSpeed": 0,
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
      responseDict = [
        "result": "success",
        "arguments": [
          "torrents": currentTorrents,
          "removed": currentRemoved,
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
      headerFields: ["X-Transmission-Session-Id": "session-214"]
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
    #expect(state.derivedSummaryRecomputeCountForTesting == 1)
    #expect(state.filterCounts.active == 1)
    #expect(state.torrents.first?.rateUpload == 100_000)
    let revisionAfterInitial = state.fleetSearchRevision
    let activityAfterInitial = state.fleetActivityRevision
    let directoryBuilds = state.directorySummaryRecomputeCountForTesting

    // Positive-to-positive upload-rate changes (secondsSeeding fixed at 1,000):
    // must keep cached derived summary (no extra rebuilds) and keep fleetSearchRevision unchanged.
    for uploadSpeed: Int64 in [900_000, 900_000, 950_000] {
      transport.setState(uploadSpeed: uploadSpeed, secondsSeeding: 1_000)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)
      #expect(state.fleetSearchRevision == revisionAfterInitial)
      #expect(state.fleetActivityRevision == activityAfterInitial)
      #expect(state.directorySummaryRecomputeCountForTesting == directoryBuilds)
      #expect(state.derivedSummaryRecomputeCountForTesting == 1)
      #expect(state.filterCounts.active == 1)
      #expect(state.filterCounts.seeding == 1)
      #expect(state.torrents.first?.rateUpload == uploadSpeed)
    }

    // Transition from positive upload rate to zero changes isActive -> rebuilds summary once.
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_000)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    #expect(state.fleetSearchRevision == revisionAfterInitial)
    #expect(state.fleetActivityRevision == activityAfterInitial &+ 1)
    #expect(state.directorySummaryRecomputeCountForTesting == directoryBuilds)
    #expect(state.derivedSummaryRecomputeCountForTesting == 2)
    #expect(state.filterCounts.active == 0)
    #expect(state.filterCounts.seeding == 1)
    #expect(state.torrents.first?.rateUpload == 0)

    // Error state change: fleetSearchRevision must increment and summary must rebuild.
    transport.setState(
      uploadSpeed: 0,
      secondsSeeding: 1_004,
      errorCode: 2,
      errorString: "Tracker unreachable"
    )
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    #expect(state.fleetSearchRevision == revisionAfterInitial &+ 1)
    #expect(state.derivedSummaryRecomputeCountForTesting == 3)
    #expect(state.filterCounts.errors == 1)
  }

  @Test(
    "Preserved derived summary still updates displayed rates, H&R evaluations, and selection"
  )
  @MainActor
  func deltaSummaryPreservesRatesHRAndSelection() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue214-hr-selection")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue154MockRPCTransport()
    transport.setState(uploadSpeed: 100_000, secondsSeeding: 1_000)

    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 1,
        targetRatio: 10.0,
        conditionMode: .either
      )
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let initialTorrent = try #require(state.torrents.first)
    state.selectedTorrentIDs = [initialTorrent.id]
    #expect(state.hasSelectedTorrents)
    #expect(!state.allSelectedTorrentsPaused)
    let recomputesAfterInitial = state.derivedSummaryRecomputeCountForTesting
    #expect(recomputesAfterInitial == 2)
    #expect(state.hitAndRunEvaluation(for: initialTorrent).secondsSeeding == 1_000)
    #expect(state.filterCounts.hitAndRun == 1)

    // Advance rate and secondsSeeding past H&R threshold (3,600s) while keeping summary unchanged.
    transport.setState(uploadSpeed: 750_000, secondsSeeding: 4_000)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    let updatedTorrent = try #require(state.torrents.first)
    #expect(state.derivedSummaryRecomputeCountForTesting == recomputesAfterInitial)
    #expect(updatedTorrent.rateUpload == 750_000)
    #expect(state.filteredTorrents.first?.rateUpload == 750_000)
    #expect(state.hitAndRunEvaluation(for: updatedTorrent).secondsSeeding == 4_000)
    #expect(state.filterCounts.hitAndRun == 0)
    #expect(state.hasSelectedTorrents)
    #expect(!state.allSelectedTorrentsPaused)
  }

  @Test(
    "Summary cache invalidates for status, tracker error, host/label casing, membership, duplicates"
  )
  @MainActor
  func deltaSummaryInvalidationMatchesFreshRebuild() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue214-matrix")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    func makeTorrentJSON(
      id: Int = 1,
      hash: String = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: String = "Linux.ISO",
      status: Int = 6,
      rateDownload: Int64 = 0,
      rateUpload: Int64 = 100_000,
      error: Int = 0,
      errorString: String = "",
      trackerHost: String? = "tracker.example.org",
      announceSucceeded: Bool = true,
      labels: [String] = ["linux"]
    ) -> [String: Any] {
      var obj: [String: Any] = [
        "id": id,
        "hashString": hash,
        "name": name,
        "status": status,
        "percentDone": 1.0,
        "totalSize": 1_000_000,
        "leftUntilDone": 0,
        "rateDownload": rateDownload,
        "rateUpload": rateUpload,
        "uploadRatio": 2.0,
        "uploadedEver": 2_000_000,
        "downloadedEver": 1_000_000,
        "secondsSeeding": 1_000,
        "eta": -1,
        "error": error,
        "errorString": errorString,
        "downloadDir": "/downloads",
        "addedDate": 1_700_000_000,
        "labels": labels,
        "isPrivate": true,
      ]
      if let trackerHost {
        let announce = "https://\(trackerHost)/announce"
        obj["trackers"] = [["announce": announce, "id": 0, "tier": 0]]
        obj["trackerStats"] = [
          [
            "announce": announce,
            "host": trackerHost,
            "id": 0,
            "tier": 0,
            "hasAnnounced": true,
            "lastAnnounceSucceeded": announceSucceeded,
            "lastAnnounceResult": announceSucceeded ? "Success" : "Tracker failed",
          ]
        ]
      } else {
        obj["trackers"] = []
        obj["trackerStats"] = []
      }
      return obj
    }

    let transport = Issue214MatrixMockRPCTransport()
    transport.setPayload(torrents: [makeTorrentJSON()], removed: [])

    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    func assertMatchesFreshRebuild(
      _ label: String,
      torrents: [[String: Any]],
      removed: [Int] = []
    ) async throws {
      transport.setPayload(torrents: torrents, removed: removed)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)

      let (freshDefaults, freshSuite) = try TestUserDefaults.makeIsolated(
        scope: "issue214-fresh-\(label)"
      )
      defer { TestUserDefaults.cleanup(defaults: freshDefaults, suiteName: freshSuite) }

      let freshTransport = Issue214MatrixMockRPCTransport()
      freshTransport.setPayload(torrents: torrents, removed: [])
      let freshState = AppState(
        transport: freshTransport,
        userDefaults: freshDefaults,
        autoStartPolling: false
      )
      await freshState.refresh(forceSessionFetch: true, forceFullSync: true)

      #expect(state.filterCounts == freshState.filterCounts, Comment(rawValue: label))
      #expect(state.trackerGroups == freshState.trackerGroups, Comment(rawValue: label))
      #expect(state.labelGroups == freshState.labelGroups, Comment(rawValue: label))
      #expect(state.knownLabels == freshState.knownLabels, Comment(rawValue: label))
    }

    // Status changes: seed -> download, seed -> stopped, seed -> seedWait.
    try await assertMatchesFreshRebuild(
      "status-download",
      torrents: [makeTorrentJSON(status: 4, rateDownload: 50_000, rateUpload: 0)]
    )
    try await assertMatchesFreshRebuild(
      "status-stopped",
      torrents: [makeTorrentJSON(status: 0, rateUpload: 0)]
    )
    try await assertMatchesFreshRebuild(
      "status-seed-wait",
      torrents: [makeTorrentJSON(status: 5, rateUpload: 0)]
    )

    // Tracker announce error via trackerStats with error == 0.
    try await assertMatchesFreshRebuild(
      "tracker-announce-error",
      torrents: [makeTorrentJSON(status: 6, announceSucceeded: false)]
    )
    try await assertMatchesFreshRebuild(
      "tracker-announce-recovered",
      torrents: [makeTorrentJSON(status: 6, announceSucceeded: true)]
    )

    // Host change including casing.
    try await assertMatchesFreshRebuild(
      "host-casing",
      torrents: [makeTorrentJSON(trackerHost: "Tracker.Example.Org")]
    )
    try await assertMatchesFreshRebuild(
      "host-other",
      torrents: [makeTorrentJSON(trackerHost: "other.example.org")]
    )
    try await assertMatchesFreshRebuild(
      "host-nil",
      torrents: [makeTorrentJSON(trackerHost: nil)]
    )
    try await assertMatchesFreshRebuild(
      "host-restored",
      torrents: [makeTorrentJSON(trackerHost: "tracker.example.org")]
    )

    // Label changes including casing and duplicate-case ordering.
    try await assertMatchesFreshRebuild(
      "label-casing",
      torrents: [makeTorrentJSON(labels: ["Linux"])]
    )
    try await assertMatchesFreshRebuild(
      "label-dup-lower-first",
      torrents: [makeTorrentJSON(labels: ["linux", "Linux"])]
    )
    try await assertMatchesFreshRebuild(
      "label-dup-upper-first",
      torrents: [makeTorrentJSON(labels: ["Linux", "linux"])]
    )
    try await assertMatchesFreshRebuild(
      "label-removed",
      torrents: [makeTorrentJSON(labels: [])]
    )

    // Membership changes: add and remove.
    let second = makeTorrentJSON(
      id: 2,
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "BSD.ISO",
      status: 4,
      rateDownload: 120_000,
      rateUpload: 0,
      trackerHost: "bsd.example.org",
      labels: ["bsd"]
    )
    try await assertMatchesFreshRebuild(
      "membership-add",
      torrents: [makeTorrentJSON(labels: ["linux"]), second]
    )
    try await assertMatchesFreshRebuild(
      "membership-remove",
      torrents: [makeTorrentJSON(labels: ["linux"])],
      removed: [2]
    )

    // Duplicate IDs (same hashString across distinct numeric Transmission IDs).
    let duplicateSeed = makeTorrentJSON(
      id: 3,
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Linux.ISO.Dup",
      status: 6,
      rateUpload: 50_000,
      trackerHost: "dup.example.org",
      labels: ["dup"]
    )
    try await assertMatchesFreshRebuild(
      "duplicate-id-add",
      torrents: [makeTorrentJSON(labels: ["linux"]), duplicateSeed]
    )
    let duplicateSeedStopped = makeTorrentJSON(
      id: 3,
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Linux.ISO.Dup",
      status: 0,
      rateUpload: 0,
      trackerHost: "dup.example.org",
      labels: ["dup"]
    )
    try await assertMatchesFreshRebuild(
      "duplicate-id-status-change",
      torrents: [makeTorrentJSON(labels: ["linux"]), duplicateSeedStopped]
    )
    try await assertMatchesFreshRebuild(
      "duplicate-id-collapse",
      torrents: [makeTorrentJSON(labels: ["linux"])],
      removed: [3]
    )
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

  @Test(
    "Final throttled speed drop to zero flushes and reloads on unchanged polls (issue #171)"
  )
  @MainActor
  func widgetSnapshotFlushesFinalSpeedChangeOnUnchangedPolls() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue171-final-speed-flush"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-flush-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let snapshotURL = tempDir.appendingPathComponent("snapshot.json")
    let store = WidgetSnapshotStore(fileURL: snapshotURL)
    let reloader = Issue154MockWidgetReloader()
    let start = Date(timeIntervalSince1970: 1_760_000_000)
    let clock = Issue154MutableClock(start)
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

    func currentInode() throws -> UInt64 {
      let attrs = try FileManager.default.attributesOfItem(atPath: snapshotURL.path)
      let fileNumber = try #require(attrs[.systemFileNumber] as? NSNumber)
      return fileNumber.uint64Value
    }

    var writeTimes: [TimeInterval] = []
    var reloadTimes: [TimeInterval] = []
    var previousReloadCount = 0

    // t=0: initial connected publish at 100,000 B/s.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    var lastInode = try currentInode()
    writeTimes.append(0)
    reloadTimes.append(0)
    previousReloadCount = reloader.reloadCount
    #expect(store.load()?.uploadSpeedBytesPerSecond == 100_000)
    #expect(reloader.reloadCount == 1)

    // t=2: speed drops to 0 B/s; throttled by the 5s write window, retained as dirty.
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_002)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(try currentInode() == lastInode)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 100_000)
    #expect(reloader.reloadCount == 1)
    #expect(state.hasPendingWidgetSnapshotWrite)

    // 40 unchanged successful polls 2 seconds apart (t=4 through t=82).
    for step in 1...40 {
      clock.advance(by: 2)
      let elapsed = clock.now.timeIntervalSince(start)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)
      await state.flushWidgetSnapshotWritesForTesting()

      let inode = try currentInode()
      if inode != lastInode {
        writeTimes.append(elapsed)
        lastInode = inode
      }
      if reloader.reloadCount != previousReloadCount {
        reloadTimes.append(elapsed)
        previousReloadCount = reloader.reloadCount
      }

      if step == 1 {
        // t=4: still within the 5s write throttle.
        #expect(store.load()?.uploadSpeedBytesPerSecond == 100_000)
        #expect(reloader.reloadCount == 1)
      } else if step == 2 {
        // t=6: dirty zero speed flushes to disk, reload stays throttled until t=60.
        #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
        #expect(reloader.reloadCount == 1)
        #expect(!state.hasPendingWidgetSnapshotWrite)
        #expect(state.hasPendingWidgetCenterReload)
      } else if elapsed < 60 {
        #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
        #expect(reloader.reloadCount == 1)
      } else {
        // t=60: reload deadline reached (pollTickCount % 8 == 0 verified session at t=48).
        #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
        #expect(reloader.reloadCount == 2)
        #expect(store.load()?.updatedAt == start.addingTimeInterval(48))
        #expect(!state.hasPendingWidgetCenterReload)
      }
    }

    #expect(clock.now.timeIntervalSince(start) == 82)
    #expect(state.sessionStats?.uploadSpeed == 0)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
    #expect(reloader.reloadCount == 2)
    #expect(writeTimes == [0, 6, 60])
    #expect(reloadTimes == [0, 60])
  }

  @Test(
    "Reload-only deadline fires without violating 5s write throttle while retaining dirty write"
  )
  @MainActor
  func widgetSnapshotReloadOnlyRespectsWriteThrottle() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue171-reload-only"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-reload-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let snapshotURL = tempDir.appendingPathComponent("snapshot.json")
    let store = WidgetSnapshotStore(fileURL: snapshotURL)
    let reloader = Issue154MockWidgetReloader()
    let start = Date(timeIntervalSince1970: 1_760_000_000)
    let clock = Issue154MutableClock(start)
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

    // t=0: initial publish and reload.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    // t=30: quiet intermediate poll keeps delta age within maxDeltaSyncAge (45s).
    clock.advance(by: 30)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    // t=58: speed write persists (reload stays throttled until t=60).
    clock.advance(by: 28)
    transport.setState(uploadSpeed: 25_000, secondsSeeding: 1_058)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 25_000)
    #expect(reloader.reloadCount == 1)
    #expect(state.hasPendingWidgetCenterReload)

    // t=59: another speed change drops to 0 (throttled until t=63).
    clock.advance(by: 1)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_059)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 25_000)
    #expect(state.hasPendingWidgetSnapshotWrite)

    // t=60: reload deadline reached while write is still throttled (2s since t=58).
    clock.advance(by: 1)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 2)
    #expect(!state.hasPendingWidgetCenterReload)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 25_000)
    #expect(state.hasPendingWidgetSnapshotWrite)
    #expect(state.lastWidgetSnapshotPublishedAt == start.addingTimeInterval(58))

    // t=62: still <5s since t=58.
    clock.advance(by: 2)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 25_000)
    #expect(reloader.reloadCount == 2)

    // t=64: >=5s since t=58, dirty zero flushes with pending reload for the next 60s window.
    clock.advance(by: 2)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
    #expect(reloader.reloadCount == 2)
    #expect(!state.hasPendingWidgetSnapshotWrite)
    #expect(state.hasPendingWidgetCenterReload)
  }

  @Test(
    "Structural updates clear pending flags and profile switches discard obsolete widget work"
  )
  @MainActor
  func widgetSnapshotStructuralUpdateAndProfileSwitchDiscardPendingWork() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue171-profile-switch"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-switch-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let start = Date(timeIntervalSince1970: 1_760_000_000)
    let clock = Issue154MutableClock(start)
    let transport = Issue154MockRPCTransport()
    transport.setState(uploadSpeed: 100_000, secondsSeeding: 1_000)

    let p1 = ServerProfile(name: "Box One", host: "127.0.0.1", port: 9091)
    let p2 = ServerProfile(name: "Box Two", host: "10.0.0.2", port: 9091)
    let state = AppState(
      profiles: [p1, p2],
      selectedProfileID: p1.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now },
      widgetSnapshotStore: store,
      widgetCenterReloader: reloader
    )

    // t=0: initial publish for p1.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    // t=2: speed drop is deferred as dirty.
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_002)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(state.hasPendingWidgetSnapshotWrite)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 100_000)

    // t=3: structural change (Turtle Mode) publishes immediately and clears pending dirty flag.
    clock.advance(by: 1)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_003, altSpeedEnabled: true)
    await state.refresh(forceSessionFetch: true, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.isTurtleModeEnabled == true)
    #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
    #expect(reloader.reloadCount == 2)
    #expect(!state.hasPendingWidgetSnapshotWrite)
    #expect(!state.hasPendingWidgetCenterReload)

    // t=5: another deferred speed change, then switch to p2 at t=6.
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 50_000, secondsSeeding: 1_005, altSpeedEnabled: true)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(state.hasPendingWidgetSnapshotWrite)

    clock.advance(by: 1)
    // A profile switch starts a one-shot refresh even with polling disabled.
    let reconnect = transport.holdRequests()
    defer {
      state.stopPolling()
      reconnect.signal()
    }
    state.selectProfile(p2.id)
    #expect(!state.hasPendingWidgetSnapshotWrite)
    #expect(!state.hasPendingWidgetCenterReload)
    await state.flushWidgetSnapshotWritesForTesting()
    let switched = try #require(store.load())
    #expect(switched.serverID == p2.id)
    #expect(switched.serverName == "Box Two")
    #expect(!switched.isConnected)
    #expect(reloader.reloadCount == 3)
  }

  @Test(
    "Deferred write failure suppresses reload during backoff and retries after 15 seconds"
  )
  @MainActor
  func widgetSnapshotDeferredWriteFailureBackoffAndRetry() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue171-deferred-failure"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-fail-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let snapshotURL = tempDir.appendingPathComponent("snapshot.json")
    let store = WidgetSnapshotStore(fileURL: snapshotURL)
    let reloader = Issue154MockWidgetReloader()
    let start = Date(timeIntervalSince1970: 1_760_000_000)
    let clock = Issue154MutableClock(start)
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

    // t=0: initial publish succeeds.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    // t=2: drop to 0 is throttled and retained.
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_002)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(state.hasPendingWidgetSnapshotWrite)

    // Block destination path so the deferred flush at t=6 fails.
    try FileManager.default.removeItem(at: snapshotURL)
    try FileManager.default.createDirectory(at: snapshotURL, withIntermediateDirectories: true)
    clock.advance(by: 4)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)
    #expect(state.lastWidgetSnapshotFailureAt == start.addingTimeInterval(6))
    #expect(!state.hasPendingWidgetCenterReload)
    #expect(!state.hasPendingWidgetSnapshotWrite)

    // Restore writable path; retry remains suppressed before 15s backoff expires (t=16).
    try FileManager.default.removeItem(at: snapshotURL)
    clock.advance(by: 10)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load() == nil)
    #expect(reloader.reloadCount == 1)

    // After 15s backoff (t=21), retry persists 0 and reloads.
    clock.advance(by: 5)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(store.load()?.uploadSpeedBytesPerSecond == 0)
    #expect(reloader.reloadCount == 2)
    #expect(state.lastWidgetSnapshotFailureAt == nil)
  }

  @Test(
    "Profile switch discards pending reload flags and serializes behind in-flight save"
  )
  @MainActor
  func widgetSnapshotProfileSwitchDiscardsReloadFlagsAndSerializesSaves() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue171-profile-serialize"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-ser-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let start = Date(timeIntervalSince1970: 1_760_000_000)
    let clock = Issue154MutableClock(start)
    let transport = Issue154MockRPCTransport()
    transport.setState(uploadSpeed: 100_000, secondsSeeding: 1_000)

    let p1 = ServerProfile(name: "Box One", host: "127.0.0.1", port: 9091)
    let p2 = ServerProfile(name: "Box Two", host: "10.0.0.2", port: 9091)
    let state = AppState(
      profiles: [p1, p2],
      selectedProfileID: p1.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now },
      widgetSnapshotStore: store,
      widgetCenterReloader: reloader
    )

    // 1. Discard hasPendingWidgetCenterReload on profile switch.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    clock.advance(by: 6)
    transport.setState(uploadSpeed: 50_000, secondsSeeding: 1_006)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(state.hasPendingWidgetCenterReload)
    #expect(reloader.reloadCount == 1)

    clock.advance(by: 1)
    let reconnect = transport.holdRequests()
    defer { reconnect.signal() }
    state.selectProfile(p2.id)
    #expect(!state.hasPendingWidgetCenterReload)
    #expect(!state.pendingWidgetReloadOnly)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(try store.loadStrict()?.serverID == p2.id)
    #expect(reloader.reloadCount == 2)

    // 2. Discard pendingWidgetReloadOnly on profile switch before reload-only task executes.
    clock.advance(by: 6)
    transport.setState(uploadSpeed: 20_000, secondsSeeding: 1_013)
    reconnect.signal()
    try await TestAsyncWait.waitUntil(description: "Box Two reconnect") {
      state.connectionState.isConnected
    }
    await state.flushWidgetSnapshotWritesForTesting()
    let p2ReloadBaseline = reloader.reloadCount

    clock.advance(by: 30)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()

    clock.advance(by: 28)
    transport.setState(uploadSpeed: 10_000, secondsSeeding: 1_071)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(state.hasPendingWidgetCenterReload)

    clock.advance(by: 2)
    state.publishWidgetSnapshotIfNeeded(forceImmediate: false, markDirtyIfThrottled: false)
    #expect(state.pendingWidgetReloadOnly)
    #expect(!state.hasPendingWidgetCenterReload)

    // Keep both remaining switches in the connecting state until the saves are checked.
    let remainingReconnects = transport.holdRequests()
    defer {
      state.stopPolling()
      remainingReconnects.signal()
    }
    state.selectProfile(p1.id)
    #expect(!state.pendingWidgetReloadOnly)
    #expect(!state.hasPendingWidgetCenterReload)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(try store.loadStrict()?.serverID == p1.id)
    #expect(reloader.reloadCount == p2ReloadBaseline + 1)

    // 3. Serialize replacement profile write behind an in-flight previous-profile save.
    let enteredFirstSave = Issue171Signal()
    let releaseFirstSave = Issue171Signal()
    let saveOrder = Issue171SavedIDRecorder()
    let p1ID = p1.id
    let p2ID = p2.id

    state.widgetSnapshotSaveOverrideForTesting = { snapshot in
      saveOrder.append(snapshot.serverID)
      if snapshot.serverID == p1ID {
        enteredFirstSave.signal()
        await releaseFirstSave.wait()
      }
      try store.save(snapshot)
    }
    defer { state.widgetSnapshotSaveOverrideForTesting = nil }

    let reloadBeforeRace = reloader.reloadCount
    clock.advance(by: 10)
    state.publishWidgetSnapshotIfNeeded(forceImmediate: true)
    await enteredFirstSave.wait()

    // Switch while p1 is mid-save; p2 must wait until p1 finishes and win on disk.
    state.selectProfile(p2ID)
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(saveOrder.snapshot() == [p1ID])

    releaseFirstSave.signal()
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(saveOrder.snapshot() == [p1ID, p2ID])
    #expect(try store.loadStrict()?.serverID == p2ID)
    #expect(reloader.reloadCount == reloadBeforeRace + 1)
  }

  @Test(
    "Worker-loop pending reload fires after in-flight save succeeds and skips on failure"
  )
  @MainActor
  func widgetSnapshotWorkerLoopPendingReloadSuccessAndFailure() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue171-worker-reload"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-worker-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let start = Date(timeIntervalSince1970: 1_760_000_000)
    let clock = Issue154MutableClock(start)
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
    defer { state.widgetSnapshotSaveOverrideForTesting = nil }

    // t=0: baseline connected write and reload.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 1)

    // Case 1: save succeeds after reload deadline arrives mid-save -> worker triggers reload.
    clock.advance(by: 30)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()

    let successEntered = Issue171Signal()
    let successRelease = Issue171Signal()
    state.widgetSnapshotSaveOverrideForTesting = { snapshot in
      successEntered.signal()
      await successRelease.wait()
      try store.save(snapshot)
    }

    clock.advance(by: 28)  // t=58
    transport.setState(uploadSpeed: 25_000, secondsSeeding: 1_058)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await successEntered.wait()

    clock.advance(by: 2)  // t=60 while t=58 save is still in flight
    state.publishWidgetSnapshotIfNeeded(forceImmediate: false, markDirtyIfThrottled: false)
    #expect(state.hasPendingWidgetCenterReload)
    #expect(reloader.reloadCount == 1)

    successRelease.signal()
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(try store.loadStrict()?.uploadSpeedBytesPerSecond == 25_000)
    #expect(!state.hasPendingWidgetCenterReload)
    #expect(reloader.reloadCount == 2)
    #expect(state.lastWidgetCenterReloadAt == start.addingTimeInterval(60))

    // Case 2: save fails after reload deadline arrives mid-save -> worker skips reload.
    clock.advance(by: 30)  // t=90
    state.widgetSnapshotSaveOverrideForTesting = nil
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await state.flushWidgetSnapshotWritesForTesting()

    let failEntered = Issue171Signal()
    let failRelease = Issue171Signal()
    state.widgetSnapshotSaveOverrideForTesting = { _ in
      failEntered.signal()
      await failRelease.wait()
      throw CocoaError(.fileWriteNoPermission)
    }

    clock.advance(by: 28)  // t=118 (58s since t=60 reload)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_118)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await failEntered.wait()

    clock.advance(by: 2)  // t=120 while t=118 save is still in flight
    state.publishWidgetSnapshotIfNeeded(forceImmediate: false, markDirtyIfThrottled: false)
    #expect(state.hasPendingWidgetCenterReload)
    #expect(reloader.reloadCount == 2)

    // Even after the disk window opens, a quiet poll must leave the reload to the worker.
    clock.advance(by: 4)  // t=124
    await state.refresh()
    #expect(state.pendingWidgetSnapshotJob == nil)
    failRelease.signal()
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(!state.hasPendingWidgetCenterReload)
    #expect(reloader.reloadCount == 2)
    #expect(state.lastWidgetSnapshotFailureAt == start.addingTimeInterval(118))
    #expect(state.lastWidgetSnapshotSignature == nil)
  }

  @Test("A delayed save preserves disk and reload intervals from actual delivery")
  @MainActor
  func widgetSnapshotDelayedReloadRespectsActualInterval() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue171-delayed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-delay-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let clock = Issue154MutableClock(Date(timeIntervalSince1970: 1_760_000_000))
    let transport = Issue154MockRPCTransport()
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now },
      widgetSnapshotStore: store,
      widgetCenterReloader: reloader
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()
    clock.advance(by: 6)
    transport.setState(uploadSpeed: 25_000, secondsSeeding: 1_006)
    await state.refresh()
    await state.flushWidgetSnapshotWritesForTesting()
    clock.advance(by: 24)
    await state.refresh()
    await state.flushWidgetSnapshotWritesForTesting()

    // The quiet t=60 poll queues a save, but WidgetCenter only receives it at t=70.
    let entered = Issue171Signal()
    let release = Issue171Signal()
    state.widgetSnapshotSaveOverrideForTesting = { snapshot in
      entered.signal()
      await release.wait()
      try store.save(snapshot)
    }
    clock.advance(by: 30)
    await state.refresh()
    await entered.wait()

    // A change at t=62 must stay dirty even when the quiet t=68 poll follows.
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 10_000, secondsSeeding: 1_062)
    await state.refresh()
    clock.advance(by: 6)
    await state.refresh()
    #expect(state.pendingWidgetSnapshotJob == nil)
    #expect(state.hasPendingWidgetSnapshotWrite)
    clock.advance(by: 2)
    release.signal()
    await state.flushWidgetSnapshotWritesForTesting()
    state.widgetSnapshotSaveOverrideForTesting = nil
    #expect(reloader.reloadCount == 2)
    #expect(state.lastWidgetCenterReloadAt == clock.now)
    #expect(try store.loadStrict()?.uploadSpeedBytesPerSecond == 25_000)

    // At t=72 only two seconds have elapsed since the write actually completed.
    clock.advance(by: 2)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_072)
    await state.refresh()
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(try store.loadStrict()?.uploadSpeedBytesPerSecond == 25_000)
    #expect(state.hasPendingWidgetSnapshotWrite)

    clock.advance(by: 3)  // t=75, the latest speed is now eligible.
    await state.refresh()
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(try store.loadStrict()?.uploadSpeedBytesPerSecond == 0)
    #expect(!state.hasPendingWidgetSnapshotWrite)
    for interval: TimeInterval in [25, 20] {
      clock.advance(by: interval)
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
    }
    #expect(reloader.reloadCount == 2)  // t=120, only 50s since delivery.
    clock.advance(by: 10)
    await state.refresh()
    await state.flushWidgetSnapshotWritesForTesting()
    #expect(reloader.reloadCount == 3)
  }

  @Test("Speed changes update a queued structural snapshot behind an in-flight save")
  @MainActor
  func widgetSnapshotCoalescesSpeedIntoQueuedStructuralChange() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue171-queued")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue171-queued-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("snapshot.json"))
    let reloader = Issue154MockWidgetReloader()
    let clock = Issue154MutableClock(Date(timeIntervalSince1970: 1_760_000_000))
    let transport = Issue154MockRPCTransport()
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now },
      widgetSnapshotStore: store,
      widgetCenterReloader: reloader
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    await state.flushWidgetSnapshotWritesForTesting()

    let entered = Issue171Signal()
    let release = Issue171Signal()
    state.widgetSnapshotSaveOverrideForTesting = { snapshot in
      entered.signal()
      await release.wait()
      try store.save(snapshot)
    }
    clock.advance(by: 6)
    transport.setState(uploadSpeed: 25_000, secondsSeeding: 1_006)
    await state.refresh()
    await entered.wait()

    clock.advance(by: 1)
    transport.setState(uploadSpeed: 25_000, secondsSeeding: 1_007, altSpeedEnabled: true)
    await state.refresh(forceSessionFetch: true)
    #expect(state.pendingWidgetSnapshotJob?.shouldReloadWidget == true)
    clock.advance(by: 6)
    transport.setState(uploadSpeed: 0, secondsSeeding: 1_013, altSpeedEnabled: true)
    await state.refresh()
    clock.advance(by: 1)
    release.signal()
    await state.flushWidgetSnapshotWritesForTesting()

    let snapshot = try #require(try store.loadStrict())
    #expect(snapshot.isTurtleModeEnabled)
    #expect(snapshot.uploadSpeedBytesPerSecond == 0)
    #expect(reloader.reloadCount == 2)
    #expect(!state.hasPendingWidgetSnapshotWrite)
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

private final class Issue171Signal: @unchecked Sendable {
  private let lock = NSLock()
  private var isSignaled = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func signal() {
    let pendingWaiters: [CheckedContinuation<Void, Never>] = lock.withLock {
      isSignaled = true
      let current = waiters
      waiters.removeAll()
      return current
    }
    for waiter in pendingWaiters {
      waiter.resume()
    }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let resumeImmediately: Bool = lock.withLock {
        if isSignaled {
          return true
        }
        waiters.append(continuation)
        return false
      }
      if resumeImmediately {
        continuation.resume()
      }
    }
  }
}

private final class Issue171SavedIDRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var ids: [UUID] = []

  func append(_ id: UUID) {
    lock.withLock {
      ids.append(id)
    }
  }

  func snapshot() -> [UUID] {
    lock.withLock { ids }
  }
}
