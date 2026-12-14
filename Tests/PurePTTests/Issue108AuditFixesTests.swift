import AppKit
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue108MockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let url: URL?
    let method: String
    let timeoutInterval: TimeInterval
  }

  private let lock = NSLock()
  private var recorded: [RecordedRequest] = []
  private var torrentsByID: [Int: [String: Any]]
  var altSpeedEnabled: Bool = false
  var altSpeedDown: Int = 50
  var altSpeedUp: Int = 50
  var onTorrentSetDelayNanoseconds: UInt64 = 0

  init(torrents: [[String: Any]] = []) {
    var map: [Int: [String: Any]] = [:]
    for item in torrents {
      if let id = item["id"] as? Int {
        map[id] = item
      }
    }
    self.torrentsByID = map
  }

  var requests: [RecordedRequest] {
    lock.withLock { recorded }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let arguments = json["arguments"] as? [String: Any] ?? [:]

    lock.withLock {
      recorded.append(
        RecordedRequest(
          url: request.url,
          method: method,
          timeoutInterval: request.timeoutInterval
        )
      )
    }

    if method == "torrent-set", onTorrentSetDelayNanoseconds > 0 {
      try await Task.sleep(nanoseconds: onTorrentSetDelayNanoseconds)
    }

    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )

    let payload: Data
    switch method {
    case "session-get":
      let sessionObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "version": "4.0.5",
          "download-dir": "/data",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "peer-port": 51413,
          "alt-speed-enabled": altSpeedEnabled,
          "alt-speed-down": altSpeedDown,
          "alt-speed-up": altSpeedUp,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: sessionObj)
    case "session-stats":
      let statsObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "pausedTorrentCount": 0,
          "torrentCount": torrentsByID.count,
          "downloadSpeed": 0,
          "uploadSpeed": 0,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: statsObj)
    case "free-space":
      let spaceObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "path": arguments["path"] as? String ?? "/data",
          "size-bytes": 1_000_000_000,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: spaceObj)
    case "torrent-set":
      if let ids = arguments["ids"] as? [Int], let labels = arguments["labels"] as? [String] {
        lock.withLock {
          for id in ids {
            if var entry = torrentsByID[id] {
              entry["labels"] = labels
              torrentsByID[id] = entry
            }
          }
        }
      }
      payload = try JSONSerialization.data(withJSONObject: ["result": "success", "arguments": [:]])
    case "torrent-get":
      let list = lock.withLock {
        Array(torrentsByID.values).sorted {
          ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0)
        }
      }
      payload = try JSONSerialization.data(
        withJSONObject: ["result": "success", "arguments": ["torrents": list]]
      )
    case "torrent-add":
      payload = try JSONSerialization.data(
        withJSONObject: [
          "result": "success",
          "arguments": [
            "torrent-added": [
              "id": 99,
              "name": "Watched.Torrent",
              "hashString": "0123456789abcdef0123456789abcdef01234567",
            ]
          ],
        ]
      )
    default:
      payload = try JSONSerialization.data(withJSONObject: ["result": "success", "arguments": [:]])
    }

    return (payload, response)
  }
}

private final class DummyWindowDelegate: NSObject, NSWindowDelegate {
  var shouldCloseResult: Bool = true
  var shouldCloseCallCount: Int = 0

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    shouldCloseCallCount += 1
    return shouldCloseResult
  }
}

private final class ThreadCapture: @unchecked Sendable {
  private let lock = NSLock()
  private var captured: Bool?

  func record(_ value: Bool) {
    lock.withLock { captured = value }
  }

  var value: Bool? {
    lock.withLock { captured }
  }
}

private final class URLCapture: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []

  func append(_ newURLs: [URL]) {
    lock.withLock { urls.append(contentsOf: newURLs) }
  }

  var count: Int {
    lock.withLock { urls.count }
  }
}

@Suite("Issue #108 Audit Fixes")
struct Issue108AuditFixesTests {
  private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "Issue108AuditFixesTests")
  }

  private func makeTorrent(
    id: Int,
    name: String = "Torrent",
    hash: String = "hash",
    labels: [String] = [],
    trackers: [TrackerStat] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID("\(hash)-\(id)"),
      transmissionID: id,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_024,
      downloadedEver: 1_024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_733_000_000,
      trackerStats: trackers,
      files: [],
      fileStats: [],
      labels: labels,
      hashString: hash,
      isPrivate: true,
      sizeWhenDone: 1_024,
      recheckProgress: 0,
      peersConnected: 0,
      peersSendingToUs: 0,
      peersGettingFromUs: 0,
      peers: [],
      pieces: nil,
      pieceCount: 0,
      pieceSize: 0,
      secondsSeeding: 0,
      secondsDownloading: 0,
      doneDate: 1_733_000_000,
      activityDate: 1_733_000_000,
      seedRatioLimit: 2.0,
      seedRatioMode: .global,
      seedIdleLimit: 30,
      seedIdleMode: .global,
      downloadLimit: 0,
      downloadLimited: false,
      uploadLimit: 0,
      uploadLimited: false,
      honorsSessionLimits: true,
      bandwidthPriority: .normal,
      queuePosition: id
    )
  }

  @MainActor
  @Test("AppState RPC actions after selectProfile route strictly to new server")
  func rpcAfterSelectProfileRoutesToNewServer() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "server-a.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Server B",
      host: "server-b.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
    let transport = Issue108MockTransport()
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    _ = state.addProfile(profileA, selectImmediately: true)
    _ = state.addProfile(profileB, selectImmediately: false)

    state.selectProfile(profileB.id)
    // Call getFreeSpace immediately before profileSwitchTask settles.
    _ = try await state.getFreeSpace(path: "/data")

    let freeSpaceRequests = transport.requests.filter { $0.method == "free-space" }
    #expect(!freeSpaceRequests.isEmpty)
    #expect(freeSpaceRequests.allSatisfy { $0.url?.host == "server-b.local" })
  }

  @MainActor
  @Test("clearStoredPassword followed immediately by selectProfile never reverts client")
  func clearStoredPasswordDoesNotRevertSelectedProfile() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "server-a.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "user",
      password: "secret"
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Server B",
      host: "server-b.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
    let transport = Issue108MockTransport()
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    _ = state.addProfile(profileA, selectImmediately: true)
    _ = state.addProfile(profileB, selectImmediately: false)

    _ = state.clearStoredPassword(for: profileA.id)
    state.selectProfile(profileB.id)

    try await Task.sleep(for: .milliseconds(50))
    _ = try await state.getFreeSpace(path: "/data")

    let freeSpaceRequests = transport.requests.filter { $0.method == "free-space" }
    #expect(freeSpaceRequests.last?.url?.host == "server-b.local")
  }

  @Test("TransmissionRPCClient resource and deleteLocalData timeouts")
  func rpcTimeoutConfiguration() async throws {
    #expect(TransmissionRPCClient.defaultSession.configuration.timeoutIntervalForResource == 120)

    let transport = Issue108MockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    try await client.removeTorrents(ids: [.fallback(transmissionID: 1)], deleteLocalData: true)
    try await client.removeTorrents(ids: [.fallback(transmissionID: 2)], deleteLocalData: false)
    try await client.setLocation(
      ids: [.fallback(transmissionID: 3)], location: "/downloads", move: true)

    let calls = transport.requests
    #expect(calls.count == 3)
    #expect(calls[0].method == "torrent-remove")
    #expect(calls[0].timeoutInterval == 60)
    #expect(calls[1].method == "torrent-remove")
    #expect(calls[1].timeoutInterval == 10)
    #expect(calls[2].method == "torrent-set-location")
    #expect(calls[2].timeoutInterval == 60)
  }

  @MainActor
  @Test("Sheet target properties do not fall back to selectedTorrents")
  func sheetTargetPropertiesDoNotFallbackToSelection() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      transport: Issue108MockTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    let torrent = makeTorrent(id: 42, name: "Selected")
    state.torrents = [torrent]
    state.selectSingleTorrent(TorrentID("hash-42"))

    #expect(state.selectedTorrents.count == 1)
    #expect(state.moveDataTargetTorrents.isEmpty)
    #expect(state.batchTrackerReplaceTargetTorrents.isEmpty)
    #expect(state.labelEditorTargetTorrents.isEmpty)
  }

  @Test("AddTorrentSheetPolicy tracks cross-seed by torrentID and auto-updates default dir")
  func addTorrentSheetPolicyBehavior() {
    let id101 = TorrentID("t101")
    let id202 = TorrentID("t202")
    let candidate1 = CrossSeedCandidate(
      torrentID: id101,
      name: "Movie",
      totalSize: 1_024,
      downloadDir: "/downloads/a",
      primaryTrackerHost: "a.example",
      percentDone: 1.0,
      isCompleted: true,
      isDifferentTracker: true
    )
    let candidate2 = CrossSeedCandidate(
      torrentID: id202,
      name: "Movie",
      totalSize: 1_024,
      downloadDir: "/downloads/b",
      primaryTrackerHost: "b.example",
      percentDone: 1.0,
      isCompleted: true,
      isDifferentTracker: true
    )

    let resolvedReordered = AddTorrentSheetPolicy.resolveCrossSeedCandidate(
      selectedTorrentID: id202,
      candidates: [candidate2, candidate1]
    )
    #expect(resolvedReordered?.torrentID == id202)

    let resolvedRemoved = AddTorrentSheetPolicy.resolveCrossSeedCandidate(
      selectedTorrentID: TorrentID("t999"),
      candidates: [candidate1, candidate2]
    )
    #expect(resolvedRemoved?.torrentID == id101)

    #expect(
      AddTorrentSheetPolicy.defaultDownloadDir(
        sessionDownloadDir: "  ",
        profilePresets: ["/presets/one"]
      ) == "/presets/one"
    )
    #expect(
      AddTorrentSheetPolicy.shouldAutoUpdateDownloadDir(
        currentText: "/presets/one",
        lastAutoFilledDir: "/presets/one"
      )
    )
    #expect(
      !AddTorrentSheetPolicy.shouldAutoUpdateDownloadDir(
        currentText: "/custom/path",
        lastAutoFilledDir: "/presets/one"
      )
    )
  }

  @MainActor
  @Test("Concurrent addLabels calls serialize FIFO without clobbering")
  func concurrentAddLabelsSerialize() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let torrentDict: [String: Any] = [
      "id": 1,
      "name": "Alpha",
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 0,
      "uploadRatio": 1.0,
      "uploadedEver": 1024,
      "downloadedEver": 1024,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/data",
      "addedDate": 1_733_000_000,
      "trackerStats": [],
      "labels": [],
    ]
    let transport = Issue108MockTransport(torrents: [torrentDict])
    transport.onTorrentSetDelayNanoseconds = 20_000_000
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    let target = try #require(state.torrents.first)
    async let first: Void = state.addLabels(["A"], to: [target])
    async let second: Void = state.addLabels(["B"], to: [target])
    _ = await (first, second)

    let finalLabels = state.torrents.first?.labels ?? []
    #expect(Set(finalLabels) == Set(["A", "B"]))
  }

  @MainActor
  @Test("SettingsWindowCloseDelegate blocks dirty close and forwards clean close")
  func settingsWindowCloseDelegateBehavior() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    let original = DummyWindowDelegate()
    let delegate = SettingsWindowCloseDelegate()
    delegate.originalDelegate = original

    var isDirty = true
    delegate.shouldAllowClose = { !isDirty }

    #expect(!delegate.windowShouldClose(window))
    #expect(original.shouldCloseCallCount == 0)

    isDirty = false
    #expect(delegate.windowShouldClose(window))
    #expect(original.shouldCloseCallCount == 1)

    isDirty = true
    delegate.allowNextClose = true
    #expect(delegate.windowShouldClose(window))
    #expect(!delegate.allowNextClose)
    #expect(original.shouldCloseCallCount == 2)
  }

  @Test("DaemonSettingsDraftPolicy and BandwidthSettingsDraftPolicy protect dirty edits")
  func settingsDraftPolicies() {
    let config = SessionConfig()
    let profileA = UUID()
    let profileB = UUID()

    let daemonBaseline = DaemonSettingsDraft(from: config)
    var daemonDraft = daemonBaseline
    #expect(!DaemonSettingsDraftPolicy.hasUnsavedChanges(draft: daemonDraft, config: config))
    // Clean tab resyncs when external sessionConfig updates arrive on the same profile.
    #expect(
      DaemonSettingsDraftPolicy.shouldResync(
        lastSyncedProfileID: profileA,
        currentProfileID: profileA,
        draft: daemonDraft,
        lastSyncedDraft: daemonBaseline
      )
    )
    daemonDraft.peerPortText = "55555"
    #expect(DaemonSettingsDraftPolicy.hasUnsavedChanges(draft: daemonDraft, config: config))
    #expect(
      !DaemonSettingsDraftPolicy.shouldResync(
        lastSyncedProfileID: profileA,
        currentProfileID: profileA,
        draft: daemonDraft,
        lastSyncedDraft: daemonBaseline
      )
    )
    #expect(
      DaemonSettingsDraftPolicy.shouldResync(
        lastSyncedProfileID: profileA,
        currentProfileID: profileB,
        draft: daemonDraft,
        lastSyncedDraft: daemonBaseline
      )
    )

    let bandwidthBaseline = BandwidthSettingsDraft(from: config)
    var bandwidthDraft = bandwidthBaseline
    #expect(!BandwidthSettingsDraftPolicy.hasUnsavedChanges(draft: bandwidthDraft, config: config))
    // Clean tab resyncs when external sessionConfig updates arrive on the same profile.
    #expect(
      BandwidthSettingsDraftPolicy.shouldResync(
        lastSyncedProfileID: profileA,
        currentProfileID: profileA,
        draft: bandwidthDraft,
        lastSyncedDraft: bandwidthBaseline
      )
    )
    bandwidthDraft.altSpeedDownText = "120"
    #expect(BandwidthSettingsDraftPolicy.hasUnsavedChanges(draft: bandwidthDraft, config: config))
    #expect(
      !BandwidthSettingsDraftPolicy.shouldResync(
        lastSyncedProfileID: profileA,
        currentProfileID: profileA,
        draft: bandwidthDraft,
        lastSyncedDraft: bandwidthBaseline
      )
    )
    #expect(
      BandwidthSettingsDraftPolicy.shouldResync(
        lastSyncedProfileID: profileA,
        currentProfileID: profileB,
        draft: bandwidthDraft,
        lastSyncedDraft: bandwidthBaseline
      )
    )
  }

  @Test("InspectorSeedingLimitPolicy validates and detects pending commits")
  func inspectorSeedingLimitPolicy() {
    #expect(InspectorSeedingLimitPolicy.parseNonNegativeRatio("1.50") == 1.5)
    #expect(InspectorSeedingLimitPolicy.parseNonNegativeRatio("-0.1") == nil)
    #expect(InspectorSeedingLimitPolicy.parsePositiveIdleMinutes("45") == 45)
    #expect(InspectorSeedingLimitPolicy.parsePositiveIdleMinutes("0") == nil)

    #expect(
      InspectorSeedingLimitPolicy.autoApplyRatioOnCommit(
        mode: .single,
        draftText: "2.00",
        appliedMode: .single,
        appliedRatio: 2.0
      ) == nil
    )
    #expect(
      InspectorSeedingLimitPolicy.autoApplyRatioOnCommit(
        mode: .single,
        draftText: "2.50",
        appliedMode: .single,
        appliedRatio: 2.0
      ) == 2.5
    )
    #expect(
      InspectorSeedingLimitPolicy.autoApplyIdleOnCommit(
        mode: .single,
        draftText: "60",
        appliedMode: .single,
        appliedMinutes: 30
      ) == 60
    )
  }

  @Test("TrackerListBuilder rejects mismatched expectedAnnounce")
  func trackerListBuilderRejectsMismatchedExpectedAnnounce() {
    let tracker = TrackerStat(
      id: 7,
      announce: "https://tracker.example/announce?passkey=old",
      scrape: "",
      host: "tracker.example",
      tier: 0,
      lastAnnounceSucceeded: true,
      lastAnnounceResult: "",
      lastAnnounceTime: 0,
      lastAnnouncePeerCount: 0,
      nextAnnounceTime: 0,
      seederCount: 0,
      leecherCount: 0,
      downloadCount: 0,
      hasAnnounced: true,
      announceState: 0
    )

    #expect(throws: TransmissionRPCError.self) {
      _ = try TrackerListBuilder.planReplace(
        trackerID: 7,
        expectedAnnounce: "https://tracker.example/announce?passkey=different",
        newAnnounce: "https://tracker.example/announce?passkey=new",
        in: [tracker]
      )
    }

    #expect(throws: TransmissionRPCError.self) {
      _ = try TrackerListBuilder.planRemove(
        trackerID: 7,
        expectedAnnounce: "https://tracker.example/announce?passkey=different",
        from: [tracker]
      )
    }
  }

  @MainActor
  @Test("KeyboardEventPolicy ignores space in NSOutlineView but allows NSTableView")
  func keyboardEventPolicyOutlineView() {
    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSOutlineView()))
    #expect(!KeyboardEventPolicy.shouldIgnoreSpace(for: NSTableView()))
  }

  @MainActor
  @Test("AppState.updateTableSelection syncs anchor and focus IDs")
  func tableSelectionSyncsAnchorAndFocus() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      transport: Issue108MockTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    let id1 = TorrentID("hash-1")
    let id2 = TorrentID("hash-2")
    let id3 = TorrentID("hash-3")
    state.torrents = [
      makeTorrent(id: 1, name: "A"),
      makeTorrent(id: 2, name: "B"),
      makeTorrent(id: 3, name: "C"),
    ]

    state.updateTableSelection([id1])
    #expect(state.selectionAnchorID == id1)
    #expect(state.selectionFocusID == id1)

    state.updateTableSelection([id1, id2, id3])
    #expect(state.selectionAnchorID == id1)
    #expect(state.selectionFocusID == id3)

    state.updateTableSelection([id2])
    #expect(state.selectionAnchorID == id2)
    #expect(state.selectionFocusID == id2)

    state.updateTableSelection([])
    #expect(state.selectionAnchorID == nil)
    #expect(state.selectionFocusID == nil)
  }

  @Test("WatchFolderMonitor handles slow in-place growth beyond maxParseRetries")
  func watchFolderSlowInPlaceWrite() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-SlowWrite-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    final class AttemptCounter: @unchecked Sendable {
      private let lock = NSLock()
      private var count = 0

      func increment() {
        lock.withLock { count += 1 }
      }

      var value: Int {
        lock.withLock { count }
      }
    }

    let fileURL = tempDir.appendingPathComponent("slow.torrent")
    let urlCapture = URLCapture()
    let parseAttempts = AttemptCounter()

    let monitor = WatchFolderMonitor(
      debounceDelay: 0.50,
      retryDelay: 0.50,
      maxParseRetries: 2,
      parseTorrent: { url in
        parseAttempts.increment()
        let data = try Data(contentsOf: url)
        if data.count < 16 {
          throw NSError(domain: "Issue108Test", code: 1)
        }
        return TorrentFileMetadata(
          sourceURL: url,
          name: "slow",
          totalSize: 100,
          fileCount: 0,
          files: [],
          announceURL: nil,
          trackerHost: nil,
          isPrivate: true,
          torrentFileBytes: Int64(data.count),
          metainfoBase64: data.base64EncodedString()
        )
      }
    )

    _ = monitor.start(
      directoryURL: tempDir,
      onDiscovered: { urls in
        urlCapture.append(urls)
      },
      onStatusChange: { _ in }
    )
    defer { monitor.stop() }

    // Write partial chunks across > maxParseRetries (2) intervals deterministically.
    for (index, payload) in ["1234", "12345678", "123456789012"].enumerated() {
      try Data(payload.utf8).write(to: fileURL)
      monitor.triggerManualScanForTesting { urls in
        urlCapture.append(urls)
      }
      let expectedAttempts = index + 1
      try await TestAsyncWait.waitUntil(
        timeoutNanoseconds: 5_000_000_000,
        description: "parse attempt \(expectedAttempts)"
      ) {
        parseAttempts.value >= expectedAttempts
      }
    }

    try Data("1234567890123456".utf8).write(to: fileURL)
    monitor.triggerManualScanForTesting { urls in
      urlCapture.append(urls)
    }

    try await TestAsyncWait.waitUntil(
      timeoutNanoseconds: 5_000_000_000,
      description: "slow.torrent discovery"
    ) {
      urlCapture.count == 1
    }
    #expect(urlCapture.count == 1)
    #expect(parseAttempts.value >= 4)
  }

  @MainActor
  @Test("autoImportWatchedTorrent runs trashFileHandler off the main thread")
  func autoImportRunsOffMainThread() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-OffMain-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let torrentURL = tempDir.appendingPathComponent("sample.torrent")
    let bencoded =
      "d4:infod6:lengthi100e4:name6:sample12:piece lengthi16384e"
      + "6:pieces20:123456789012345678907:privatei1eee"
    try Data(bencoded.utf8).write(to: torrentURL)

    let threadCapture = ThreadCapture()
    let transport = Issue108MockTransport()
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore(),
      trashFileHandler: { url in
        threadCapture.record(Thread.isMainThread)
        try FileManager.default.removeItem(at: url)
      }
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .autoAdd,
      autoAddPaused: true,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([torrentURL])
    try await Task.sleep(for: .milliseconds(100))

    #expect(threadCapture.value == false)
  }

  @Test("HitAndRunRule sub-half-second minimumSeedHours avoids 0/0 NaN")
  func hitAndRunSubHalfSecondNaNGuard() {
    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 0.0001,
      targetRatio: nil,
      conditionMode: .either
    )
    #expect((rule.effectiveMinimumSeedSeconds ?? 0) >= 1)

    let torrent = makeTorrent(id: 1, name: "ZeroSec")
    let policy = HitAndRunPolicy(defaultRule: rule)
    let eval = policy.evaluate(for: torrent)
    #expect(!eval.progress.isNaN)
    #expect(eval.progress >= 0 && eval.progress <= 1)
  }

  @Test("PurePTIntentService.setTurtleMode enforces >= 1 KB/s caps before enabling")
  func intentServiceTurtleModeCapsCheck() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let transport = Issue108MockTransport()
    transport.altSpeedDown = 0
    transport.altSpeedUp = 50
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport }
    )
    // Persist profile into defaults so resolveProfile finds it.
    let data = try JSONEncoder().encode([profile])
    defaults.set(data, forKey: "PurePT.serverProfiles")
    defaults.set(profile.id.uuidString, forKey: "PurePT.selectedProfileID")

    do {
      _ = try await service.setTurtleMode(.enable)
      Issue.record("Expected invalidTurtleModeLimits for .enable")
    } catch let error as PurePTIntentError {
      #expect(error == .invalidTurtleModeLimits)
    }
    do {
      _ = try await service.setTurtleMode(.toggle)
      Issue.record("Expected invalidTurtleModeLimits for .toggle")
    } catch let error as PurePTIntentError {
      #expect(error == .invalidTurtleModeLimits)
    }
    #expect(!transport.requests.contains { $0.method == "session-set" })

    // Disabling should still succeed even when caps are 0.
    let disabled = try await service.setTurtleMode(.disable)
    #expect(!disabled.isEnabled)
  }
}
