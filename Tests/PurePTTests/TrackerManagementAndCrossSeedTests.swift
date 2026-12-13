import Foundation
import Testing

@testable import PurePT

private final class TrackerMockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let method: String
    let argumentsData: Data

    func argumentsObject() throws -> [String: Any] {
      (try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any]) ?? [:]
    }
  }

  typealias Handler = @Sendable (String, [String: Any], Int) throws -> (Data, Int)

  private let lock = NSLock()
  private var recordedCalls: [RecordedCall] = []
  private var handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var calls: [RecordedCall] {
    lock.withLock { recordedCalls }
  }

  func setHandler(_ newHandler: @escaping Handler) {
    lock.withLock { handler = newHandler }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
      ?? [:]
    let method = bodyObj["method"] as? String ?? ""
    let arguments = bodyObj["arguments"] as? [String: Any] ?? [:]
    let argsData = (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data()

    let (callIndex, currentHandler): (Int, Handler) = lock.withLock {
      let idx = recordedCalls.count
      recordedCalls.append(RecordedCall(method: method, argumentsData: argsData))
      return (idx, handler)
    }

    let (responseData, statusCode) = try currentHandler(method, arguments, callIndex)
    guard let url = request.url,
      let httpResponse = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (responseData, httpResponse)
  }
}

private func makeTestProfile(name: String = "Test Server", port: Int = 9091) -> ServerProfile {
  ServerProfile(name: name, host: "127.0.0.1", port: port)
}

private func makeTestTorrent(
  id: Int,
  name: String = "Ubuntu.24.04.ISO",
  status: TorrentStatus = .seed,
  percentDone: Double = 1.0,
  totalSize: Int64 = 1_048_576,
  leftUntilDone: Int64 = 0,
  downloadDir: String = "/Volumes/Data/Torrents",
  doneDate: TimeInterval = 1_700_000_000,
  trackers: [TrackerStat] = []
) -> Torrent {
  Torrent(
    id: id,
    name: name,
    status: status,
    percentDone: percentDone,
    totalSize: totalSize,
    leftUntilDone: leftUntilDone,
    rateDownload: 0,
    rateUpload: 0,
    uploadRatio: 1.5,
    uploadedEver: totalSize,
    downloadedEver: totalSize,
    eta: -1,
    error: 0,
    errorString: "",
    downloadDir: downloadDir,
    addedDate: 1_700_000_000,
    trackerStats: trackers,
    doneDate: doneDate
  )
}

private func makeTrackerStat(
  id: Int,
  announce: String,
  tier: Int = 0
) -> TrackerStat {
  TrackerStat(id: id, announce: announce, tier: tier)
}

private func makeTorrentMetadata(
  name: String = "Ubuntu.24.04.ISO",
  totalSize: Int64 = 1_048_576,
  announceURL: String? = "https://tracker-b.example.org/announce?passkey=secretB",
  trackerHost: String? = "tracker-b.example.org"
) -> TorrentFileMetadata {
  TorrentFileMetadata(
    sourceURL: nil,
    name: name,
    totalSize: totalSize,
    fileCount: 1,
    files: [TorrentParsedFile(index: 0, pathComponents: [name], length: totalSize)],
    announceURL: announceURL,
    trackerHost: trackerHost,
    isPrivate: true,
    torrentFileBytes: 512,
    metainfoBase64: "ZDEwOmZha2VfdG9ycmVudGU="
  )
}

private func torrentJSONString(
  id: Int,
  name: String,
  downloadDir: String,
  trackers: [(id: Int, announce: String, tier: Int)]
) throws -> String {
  let trackerObjs: [[String: Any]] = trackers.map { item in
    [
      "id": item.id,
      "announce": item.announce,
      "scrape": "",
      "host": "",
      "tier": item.tier,
      "lastAnnounceSucceeded": true,
      "lastAnnounceResult": "Success",
      "lastAnnounceTime": 1_700_000_000,
      "lastAnnouncePeerCount": 5,
      "nextAnnounceTime": 1_700_001_800,
      "seederCount": 10,
      "leecherCount": 2,
      "downloadCount": 50,
      "hasAnnounced": true,
      "announceState": 1,
    ]
  }
  let torrentObj: [String: Any] = [
    "id": id,
    "name": name,
    "status": 6,
    "percentDone": 1.0,
    "totalSize": 1_048_576,
    "leftUntilDone": 0,
    "rateDownload": 0,
    "rateUpload": 0,
    "uploadRatio": 1.0,
    "uploadedEver": 1_048_576,
    "downloadedEver": 1_048_576,
    "eta": -1,
    "error": 0,
    "errorString": "",
    "downloadDir": downloadDir,
    "addedDate": 1_700_000_000,
    "trackerStats": trackerObjs,
    "labels": [],
    "hashString": "deadbeef\(id)",
    "isPrivate": true,
    "sizeWhenDone": 1_048_576,
    "recheckProgress": 0,
    "peersConnected": 0,
    "peersSendingToUs": 0,
    "peersGettingFromUs": 0,
    "secondsSeeding": 3600,
    "secondsDownloading": 120,
    "doneDate": 1_700_000_100,
    "activityDate": 1_700_000_200,
    "seedRatioLimit": 2.0,
    "seedRatioMode": 0,
    "seedIdleLimit": 30,
    "seedIdleMode": 0,
    "downloadLimit": 0,
    "downloadLimited": false,
    "uploadLimit": 0,
    "uploadLimited": false,
    "honorsSessionLimits": true,
    "bandwidthPriority": 0,
    "queuePosition": 0,
  ]
  let data = try JSONSerialization.data(withJSONObject: [torrentObj])
  return String(decoding: data, as: UTF8.self)
}

@Suite("Tracker Management & Cross-Seed Matching")
struct TrackerManagementAndCrossSeedTests {

  // MARK: - RPC Payload & Validation

  @Test("torrent-set encodes trackerAdd, trackerRemove, and alternating trackerReplace pairs")
  func testRPCTrackerMutationsPayloadEncoding() async throws {
    let transport = TrackerMockTransport { _, _, _ in
      (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
    }
    let client = TransmissionRPCClient(profile: makeTestProfile(), transport: transport)

    try await client.setTorrentTrackers(
      ids: [7],
      update: TorrentTrackerUpdate(
        trackerAdd: [
          "https://tracker-a.example.org/announce?passkey=abc",
          "https://tracker-a.example.org/announce?passkey=abc",
          "udp://tracker-b.example.org:6969/announce",
        ],
        trackerRemove: [5, 2, 5],
        trackerReplace: [
          TorrentTrackerReplacement(
            id: 0, announce: "https://new1.example.org/announce?passkey=k1"),
          TorrentTrackerReplacement(
            id: 2, announce: "https://new2.example.org/announce?passkey=k2"),
        ]
      )
    )

    let calls = transport.calls
    #expect(calls.count == 1)
    #expect(calls[0].method == "torrent-set")
    let args = try calls[0].argumentsObject()
    #expect(args["ids"] as? [Int] == [7])
    #expect(
      args["trackerAdd"] as? [String] == [
        "https://tracker-a.example.org/announce?passkey=abc",
        "udp://tracker-b.example.org:6969/announce",
      ]
    )
    #expect(args["trackerRemove"] as? [Int] == [2, 5])

    let replaceArray = try #require(args["trackerReplace"] as? [Any])
    #expect(replaceArray.count == 4)
    #expect(replaceArray[0] as? Int == 0)
    #expect(replaceArray[1] as? String == "https://new1.example.org/announce?passkey=k1")
    #expect(replaceArray[2] as? Int == 2)
    #expect(replaceArray[3] as? String == "https://new2.example.org/announce?passkey=k2")
    #expect(args["trackerList"] == nil)
  }

  @Test("torrent-set encodes trackerList with tier separators and empty string for removal")
  func testRPCTrackerListPayloadEncoding() async throws {
    let transport = TrackerMockTransport { _, _, _ in
      (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
    }
    let client = TransmissionRPCClient(profile: makeTestProfile(), transport: transport)

    let trackers = [
      makeTrackerStat(id: 0, announce: "https://t1-a.example.org/announce", tier: 0),
      makeTrackerStat(id: 1, announce: "https://t1-b.example.org/announce", tier: 0),
      makeTrackerStat(id: 2, announce: "https://t2-a.example.org/announce", tier: 1),
    ]
    let serialized = TrackerListBuilder.serializeTrackerList(from: trackers)
    let expectedSerialized = [
      "https://t1-a.example.org/announce",
      "https://t1-b.example.org/announce",
      "",
      "https://t2-a.example.org/announce",
    ].joined(separator: "\n")
    #expect(serialized == expectedSerialized)

    try await client.setTorrentTrackers(
      ids: [10], update: TorrentTrackerUpdate(trackerList: serialized))
    try await client.setTorrentTrackers(ids: [10], update: TorrentTrackerUpdate(trackerList: ""))

    let calls = transport.calls
    #expect(calls.count == 2)
    #expect((try calls[0].argumentsObject())["trackerList"] as? String == serialized)
    #expect((try calls[1].argumentsObject())["trackerList"] as? String == "")
  }

  @Test("Tracker update validation rejects invalid inputs without leaking passkeys")
  func testTrackerValidationRejectsUnsafeAndInvalidInputs() async {
    let secret = "superSecretPasskey9876543210"
    let invalidCases: [([Int], TorrentTrackerUpdate)] = [
      ([], TorrentTrackerUpdate(trackerAdd: ["https://ok.example.org/announce"])),
      (
        [1],
        TorrentTrackerUpdate(
          trackerAdd: ["https://ok.example.org/announce"],
          trackerList: "https://ok.example.org/announce"
        )
      ),
      ([1], TorrentTrackerUpdate(trackerRemove: [-1])),
      ([1], TorrentTrackerUpdate(trackerRemove: [])),
      ([1], TorrentTrackerUpdate(trackerAdd: [])),
      ([1], TorrentTrackerUpdate(trackerReplace: [])),
      (
        [1],
        TorrentTrackerUpdate(
          trackerReplace: [
            TorrentTrackerReplacement(
              id: -3, announce: "https://ok.example.org/announce?passkey=\(secret)")
          ]
        )
      ),
      ([1], TorrentTrackerUpdate(trackerAdd: ["javascript:alert('\(secret)')"])),
      ([1], TorrentTrackerUpdate(trackerAdd: ["file:///tmp/passkey=\(secret)"])),
      (
        [1],
        TorrentTrackerUpdate(trackerAdd: ["https://ok.example.org/announce?passkey=\(secret) extra"]
        )
      ),
      ([1], TorrentTrackerUpdate(trackerAdd: ["https:///announce?passkey=\(secret)"])),
      (
        [1],
        TorrentTrackerUpdate(trackerList: "ftp://tracker.example.org/announce?passkey=\(secret)")
      ),
    ]

    let transport = TrackerMockTransport { _, _, _ in
      Issue.record("Transport should not be called for invalid tracker updates.")
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
    }
    let client = TransmissionRPCClient(profile: makeTestProfile(), transport: transport)

    for (ids, update) in invalidCases {
      do {
        try await client.setTorrentTrackers(ids: ids, update: update)
        Issue.record("Expected validation error for update: \(update)")
      } catch {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        #expect(!message.contains(secret))
      }
    }
    #expect(transport.calls.isEmpty)
  }

  @Test("updateTorrentTrackers falls back to legacy mutations only on rpcError")
  func testRPCTrackerListGracefulFallback() async throws {
    let transport = TrackerMockTransport { _, args, callIndex in
      if callIndex == 0 {
        #expect(args["trackerList"] != nil)
        return (Data(#"{"result":"invalid argument trackerList","arguments":{}}"#.utf8), 200)
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
    }
    let client = TransmissionRPCClient(profile: makeTestProfile(), transport: transport)

    let fallback = TorrentTrackerUpdate(
      trackerReplace: [
        TorrentTrackerReplacement(id: 0, announce: "https://new.example.org/announce")
      ]
    )
    try await client.updateTorrentTrackers(
      ids: [4],
      trackerList: "https://new.example.org/announce",
      fallbackUpdate: fallback,
      preferTrackerList: true
    )

    let calls = transport.calls
    #expect(calls.count == 2)
    #expect(
      (try calls[0].argumentsObject())["trackerList"] as? String
        == "https://new.example.org/announce")
    #expect((try calls[1].argumentsObject())["trackerReplace"] != nil)

    // Falls back to legacy mutations when untouched tracker in trackerList fails local validation
    let mixedInvalidTrackerList =
      "ftp://legacy-untouched.example.org/announce\n\nhttps://new.example.org/announce"
    try await client.updateTorrentTrackers(
      ids: [4],
      trackerList: mixedInvalidTrackerList,
      fallbackUpdate: fallback,
      preferTrackerList: true
    )
    #expect(transport.calls.count == 3)
    #expect((try transport.calls[2].argumentsObject())["trackerReplace"] != nil)

    // Must NOT fall back on HTTP 401 unauthorized
    transport.setHandler { _, _, _ in
      (Data(), 401)
    }
    await #expect(throws: TransmissionRPCError.unauthorized) {
      try await client.updateTorrentTrackers(
        ids: [4],
        trackerList: "https://new.example.org/announce",
        fallbackUpdate: fallback,
        preferTrackerList: true
      )
    }
    #expect(transport.calls.count == 4)

    // Must NOT fall back on networkError
    transport.setHandler { _, _, _ in
      throw URLError(.cannotConnectToHost)
    }
    do {
      try await client.updateTorrentTrackers(
        ids: [4],
        trackerList: "https://new.example.org/announce",
        fallbackUpdate: fallback,
        preferTrackerList: true
      )
      Issue.record("Expected network error without fallback retry")
    } catch let error as TransmissionRPCError {
      if case .networkError = error {
        // Expected
      } else {
        Issue.record("Expected .networkError, got \(error)")
      }
    }
    #expect(transport.calls.count == 5)
  }

  @Test("SessionConfig.supportsTrackerList reflects RPC v17+ support")
  func testSessionConfigSupportsTrackerList() {
    #expect(!SessionConfig(rpcVersion: 0).supportsTrackerList)
    #expect(!SessionConfig(rpcVersion: 16).supportsTrackerList)
    #expect(SessionConfig(rpcVersion: 17).supportsTrackerList)
    #expect(SessionConfig(rpcVersion: 18).supportsTrackerList)
  }

  // MARK: - TrackerListBuilder & BatchTrackerReplacePlanner

  @Test("TrackerListBuilder handles add, edit, remove, no-op, and duplicate checks")
  func testTrackerListBuilderMutations() throws {
    let existing = [
      makeTrackerStat(id: 10, announce: "https://tier1.example.org/announce", tier: 1),
      makeTrackerStat(id: 5, announce: "https://tier0-a.example.org/announce", tier: 0),
      makeTrackerStat(id: 6, announce: "https://tier0-b.example.org/announce", tier: 0),
    ]

    let addPlan = try TrackerListBuilder.planAdd(
      announce: "  https://added.example.org/announce  ",
      to: existing
    )
    #expect(!addPlan.isNoOp)
    let expectedAfterAdd = [
      "https://tier0-a.example.org/announce",
      "https://tier0-b.example.org/announce",
      "",
      "https://tier1.example.org/announce",
      "",
      "https://added.example.org/announce",
    ].joined(separator: "\n")
    #expect(addPlan.trackerList == expectedAfterAdd)
    #expect(addPlan.legacyUpdate.trackerAdd == ["https://added.example.org/announce"])

    #expect(throws: TrackerURLValidationError.duplicateURL) {
      _ = try TrackerListBuilder.planAdd(
        announce: "https://tier0-a.example.org/announce",
        to: existing
      )
    }

    let editPlan = try TrackerListBuilder.planReplace(
      trackerID: 6,
      newAnnounce: "https://tier0-updated.example.org/announce",
      in: existing
    )
    #expect(!editPlan.isNoOp)
    let expectedAfterEdit = [
      "https://tier0-a.example.org/announce",
      "https://tier0-updated.example.org/announce",
      "",
      "https://tier1.example.org/announce",
    ].joined(separator: "\n")
    #expect(editPlan.trackerList == expectedAfterEdit)
    #expect(
      editPlan.legacyUpdate.trackerReplace == [
        TorrentTrackerReplacement(id: 6, announce: "https://tier0-updated.example.org/announce")
      ]
    )

    let noOpPlan = try TrackerListBuilder.planReplace(
      trackerID: 5,
      newAnnounce: "https://tier0-a.example.org/announce",
      in: existing
    )
    #expect(noOpPlan.isNoOp)
    #expect(!noOpPlan.legacyUpdate.hasAnyUpdate)

    let removeLastPlan = try TrackerListBuilder.planRemove(
      trackerID: 5,
      from: [makeTrackerStat(id: 5, announce: "https://tier0-a.example.org/announce", tier: 0)]
    )
    #expect(removeLastPlan.trackerList == "")
    #expect(removeLastPlan.legacyUpdate.trackerRemove == [5])
  }

  @Test(
    "BatchTrackerReplacePlanner builds redacted dry-run previews and detects passkey/domain swaps")
  func testBatchTrackerReplacePlannerPreviewsAndValidation() {
    let oldKey = "oldsecret1234567890"
    let newKey = "newsecret9876543210"
    let t1 = makeTestTorrent(
      id: 1,
      name: "Movie.One",
      trackers: [
        makeTrackerStat(
          id: 0,
          announce: "https://old.tracker.org/announce.php?passkey=\(oldKey)",
          tier: 0
        ),
        makeTrackerStat(
          id: 1,
          announce: "https://other.tracker.org/announce.php?passkey=\(oldKey)",
          tier: 1
        ),
      ]
    )
    let t2 = makeTestTorrent(
      id: 2,
      name: "Movie.Two",
      trackers: [
        makeTrackerStat(
          id: 0,
          announce: "https://old.tracker.org/announce.php?passkey=\(oldKey)",
          tier: 0
        )
      ]
    )
    let t3 = makeTestTorrent(
      id: 3,
      name: "Movie.Three",
      trackers: [
        makeTrackerStat(
          id: 0,
          announce: "https://unrelated.example.net/announce?passkey=keepme1234567890",
          tier: 0
        )
      ]
    )

    // Domain replacement
    let domainPreview = BatchTrackerReplacePlanner.preview(
      torrents: [t1, t2, t3],
      find: "old.tracker.org",
      replace: "new.tracker.org"
    )
    #expect(domainPreview.totalSelectedTorrents == 3)
    #expect(domainPreview.matchedTorrentCount == 2)
    #expect(domainPreview.matchedTrackerCount == 2)
    #expect(domainPreview.invalidReplacementCount == 0)
    #expect(domainPreview.canApply)
    #expect(domainPreview.torrentPlans.count == 2)
    for entry in domainPreview.entries {
      #expect(!entry.redactedOriginal.contains(oldKey))
      #expect(!entry.redactedUpdated.contains(oldKey))
      #expect(entry.redactedOriginal.contains("old.tracker.org"))
      #expect(entry.redactedUpdated.contains("new.tracker.org"))
      #expect(!entry.isSameRedactedPreview)
    }

    // Case-sensitive passkey replacement
    let passkeyNoMatch = BatchTrackerReplacePlanner.preview(
      torrents: [t1, t2],
      find: "passkey=OLDSECRET1234567890",
      replace: "passkey=\(newKey)",
      caseInsensitive: false
    )
    #expect(passkeyNoMatch.matchedTrackerCount == 0)
    #expect(!passkeyNoMatch.canApply)

    let passkeyPreview = BatchTrackerReplacePlanner.preview(
      torrents: [t1, t2, t3],
      find: "passkey=\(oldKey)",
      replace: "passkey=\(newKey)",
      caseInsensitive: false
    )
    #expect(passkeyPreview.matchedTorrentCount == 2)
    #expect(passkeyPreview.matchedTrackerCount == 3)
    #expect(passkeyPreview.canApply)
    for entry in passkeyPreview.entries {
      #expect(!entry.redactedOriginal.contains(oldKey))
      #expect(!entry.redactedOriginal.contains(newKey))
      #expect(!entry.redactedUpdated.contains(oldKey))
      #expect(!entry.redactedUpdated.contains(newKey))
      #expect(entry.redactedOriginal.contains("passkey=REDACTED"))
      #expect(entry.redactedUpdated.contains("passkey=REDACTED"))
      #expect(entry.isSameRedactedPreview)
    }

    // Invalid replacement blocks apply
    let invalidPreview = BatchTrackerReplacePlanner.preview(
      torrents: [t2],
      find: "https://",
      replace: "javascript:"
    )
    #expect(invalidPreview.matchedTrackerCount == 1)
    #expect(invalidPreview.invalidReplacementCount == 1)
    #expect(invalidPreview.entries[0].validationError != nil)
    #expect(!invalidPreview.canApply)

    // availableHosts returns sorted unique hosts without secrets
    let hosts = BatchTrackerReplacePlanner.availableHosts(in: [t1, t2, t3])
    #expect(hosts == ["old.tracker.org", "other.tracker.org", "unrelated.example.net"])

    // Whitespace-only suffix diff after trimming is ignored as a no-op
    let whitespaceOnlyPreview = BatchTrackerReplacePlanner.preview(
      torrents: [t2],
      find: "passkey=\(oldKey)",
      replace: "passkey=\(oldKey) "
    )
    #expect(whitespaceOnlyPreview.matchedTrackerCount == 0)
    #expect(whitespaceOnlyPreview.entries.isEmpty)
    #expect(!whitespaceOnlyPreview.canApply)
  }

  // MARK: - AppState Tracker Mutations & Sheet Lifecycle

  @Test("AppState mutates trackers, redacts notices on success/failure, and clears stale sheets")
  @MainActor
  func testAppStateTrackerMutationsAndSheetLifecycle() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "trackerAppState")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let oldSecret = "oldKeySecret1234567890"
    let newSecret = "newKeySecret0987654321"
    let addedSecret = "addedSecret5555555555"

    let initialT1 = try torrentJSONString(
      id: 1,
      name: "Alpha.Release",
      downloadDir: "/downloads",
      trackers: [(0, "https://alpha.example.org/announce?passkey=\(oldSecret)", 0)]
    )
    let initialT2 = try torrentJSONString(
      id: 2,
      name: "Beta.Release",
      downloadDir: "/downloads",
      trackers: [(0, "https://alpha.example.org/announce?passkey=\(oldSecret)", 0)]
    )
    let bothJSON =
      "[" + String(initialT1.dropFirst().dropLast()) + ","
      + String(initialT2.dropFirst().dropLast()) + "]"

    let transport = TrackerMockTransport { method, args, _ in
      switch method {
      case "session-get":
        let session: [String: Any] = [
          "version": "4.0.6",
          "rpc-version": 17,
          "download-dir": "/downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ]
        let payload: [String: Any] = ["result": "success", "arguments": session]
        return (try JSONSerialization.data(withJSONObject: payload), 200)
      case "torrent-get":
        return (Data(#"{"result":"success","arguments":{"torrents":\#(bothJSON)}}"#.utf8), 200)
      case "torrent-set":
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
      default:
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
      }
    }

    let profileA = makeTestProfile(name: "Server A", port: 9091)
    let profileB = makeTestProfile(name: "Server B", port: 9092)
    let appState = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.supportsTrackerList)
    #expect(appState.torrents.count == 2)

    let firstTorrent = try #require(appState.torrents.first(where: { $0.id == 1 }))
    try await appState.addTracker(
      announce: "https://backup.example.org/announce?passkey=\(addedSecret)",
      to: firstTorrent
    )
    let addNotice = try #require(appState.actionNotice)
    #expect(addNotice.style == .success)
    #expect(!addNotice.message.contains(addedSecret))
    #expect(addNotice.message.contains("REDACTED"))

    try await appState.replaceTracker(
      trackerID: 0,
      newAnnounce: "https://alpha.example.org/announce?passkey=\(newSecret)",
      in: firstTorrent
    )
    let replaceNotice = try #require(appState.actionNotice)
    #expect(replaceNotice.style == .success)
    #expect(!replaceNotice.message.contains(newSecret))
    #expect(replaceNotice.message.contains("REDACTED"))

    await appState.removeTracker(trackerID: 0, from: firstTorrent)
    let removeNotice = try #require(appState.actionNotice)
    #expect(removeNotice.style == .success)
    #expect(!removeNotice.message.contains(oldSecret))

    // Failure redacts passkey echoed by daemon in rpcError
    transport.setHandler { method, _, _ in
      if method == "torrent-set" {
        let rejectURL = "https://alpha.example.org/announce?passkey=\(newSecret)"
        return (
          Data(#"{"result":"reject \#(rejectURL)","arguments":{}}"#.utf8),
          200
        )
      }
      return (Data(#"{"result":"success","arguments":{"torrents":\#(bothJSON)}}"#.utf8), 200)
    }

    do {
      try await appState.replaceTracker(
        trackerID: 0,
        newAnnounce: "https://alpha.example.org/announce?passkey=\(newSecret)",
        in: firstTorrent
      )
      Issue.record("Expected rpcError when daemon rejects tracker update")
    } catch {
      let errMsg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      #expect(!errMsg.contains(newSecret))
    }
    let failNotice = try #require(appState.actionNotice)
    #expect(failNotice.style == .error)
    #expect(!failNotice.message.contains(newSecret))

    // Partial batch failure
    transport.setHandler { method, args, _ in
      switch method {
      case "torrent-set":
        let ids = args["ids"] as? [Int] ?? []
        if ids == [2] {
          return (
            Data(#"{"result":"failed for passkey=\#(newSecret)","arguments":{}}"#.utf8),
            200
          )
        }
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
      case "torrent-get":
        return (Data(#"{"result":"success","arguments":{"torrents":\#(bothJSON)}}"#.utf8), 200)
      default:
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
      }
    }

    let batchPreview = BatchTrackerReplacePlanner.preview(
      torrents: appState.torrents,
      find: "passkey=\(oldSecret)",
      replace: "passkey=\(newSecret)"
    )
    let outcome = await appState.applyBatchTrackerReplacement(batchPreview)
    #expect(outcome.updatedTorrentCount == 1)
    #expect(outcome.updatedTrackerCount == 1)
    #expect(outcome.failedTorrentCount == 1)
    let firstBatchErr = try #require(outcome.firstErrorMessage)
    #expect(!firstBatchErr.contains(newSecret))
    #expect(appState.actionNotice?.style == .warning)
    #expect(!(appState.actionNotice?.message.contains(newSecret) ?? true))

    // Sheet pruning when target torrent disappears
    appState.openEditTrackerEditor(
      for: firstTorrent,
      tracker: try #require(firstTorrent.trackerStats.first)
    )
    #expect(appState.trackerEditorRequest != nil)
    #expect(appState.isAnyModalSheetPresented)

    transport.setHandler { method, _, _ in
      if method == "torrent-get" {
        return (Data(#"{"result":"success","arguments":{"torrents":\#(initialT2)}}"#.utf8), 200)
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), 200)
    }
    await appState.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(appState.trackerEditorRequest == nil)

    // Batch sheet cleared on server switch
    let secondTorrent = try #require(appState.torrents.first(where: { $0.id == 2 }))
    appState.openBatchTrackerReplaceSheet(for: [secondTorrent])
    #expect(appState.isBatchTrackerReplaceSheetPresented)
    #expect(appState.batchTrackerReplaceTargetIDs == [2])

    appState.selectProfile(profileB.id)
    #expect(!appState.isBatchTrackerReplaceSheetPresented)
    #expect(appState.batchTrackerReplaceTargetIDs.isEmpty)
    #expect(appState.trackerEditorRequest == nil)
  }

  // MARK: - CrossSeedMatcher

  @Test("CrossSeedMatcher matches name/size, ranks candidates, and deduplicates folders")
  func testCrossSeedMatcherRankingAndDeduplication() {
    let incoming = makeTorrentMetadata(
      name: "  ubuntu.24.04.iso ",
      totalSize: 1_048_576,
      trackerHost: "tracker-b.example.org"
    )

    let emptyDirTorrent = makeTestTorrent(
      id: 1,
      name: "Ubuntu.24.04.ISO",
      totalSize: 1_048_576,
      downloadDir: "   "
    )
    let wrongSizeTorrent = makeTestTorrent(
      id: 2,
      name: "Ubuntu.24.04.ISO",
      totalSize: 2_000_000,
      downloadDir: "/Volumes/WrongSize"
    )
    let incompleteHigherPct = makeTestTorrent(
      id: 3,
      name: "Ubuntu.24.04.ISO",
      status: .download,
      percentDone: 0.75,
      leftUntilDone: 262_144,
      downloadDir: "/Volumes/Incomplete/",
      doneDate: 0,
      trackers: [makeTrackerStat(id: 0, announce: "https://tracker-b.example.org/announce")]
    )
    let completeSameTracker = makeTestTorrent(
      id: 4,
      name: "Ubuntu.24.04.ISO",
      status: .seed,
      percentDone: 1.0,
      leftUntilDone: 0,
      downloadDir: "/Volumes/SeedSame",
      trackers: [makeTrackerStat(id: 0, announce: "https://tracker-b.example.org/announce")]
    )
    let completeDifferentTracker = makeTestTorrent(
      id: 5,
      name: "Ubuntu.24.04.ISO",
      status: .seed,
      percentDone: 1.0,
      leftUntilDone: 0,
      downloadDir: "/Volumes/SeedSame/",
      trackers: [makeTrackerStat(id: 0, announce: "https://tracker-a.example.org/announce")]
    )
    let completeDifferentFolder = makeTestTorrent(
      id: 6,
      name: "UBUNTU.24.04.ISO",
      status: .seed,
      percentDone: 1.0,
      leftUntilDone: 0,
      downloadDir: "/Volumes/SeedOther",
      trackers: [makeTrackerStat(id: 0, announce: "https://tracker-a.example.org/announce")]
    )

    let candidates = CrossSeedMatcher.findCandidates(
      for: incoming,
      in: [
        emptyDirTorrent,
        wrongSizeTorrent,
        incompleteHigherPct,
        completeSameTracker,
        completeDifferentTracker,
        completeDifferentFolder,
      ]
    )

    // Deduplicated by normalized downloadDir: SeedSame, SeedOther, Incomplete
    #expect(candidates.count == 3)
    #expect(candidates[0].torrentID == 5)
    #expect(candidates[0].isCompleted)
    #expect(candidates[0].isDifferentTracker)
    #expect(candidates[1].torrentID == 6)
    #expect(candidates[2].torrentID == 3)
    #expect(!candidates[2].isCompleted)

    // Zero-size metadata never matches
    let zeroSizeMeta = makeTorrentMetadata(name: "Empty", totalSize: 0)
    #expect(
      CrossSeedMatcher.findCandidates(for: zeroSizeMeta, in: [completeDifferentFolder]).isEmpty)
  }

  // MARK: - Localization

  @Test("Tracker management and cross-seed strings resolve cleanly in es and zh-Hans")
  func testTrackerAndCrossSeedLocalization() {
    L10n.withLanguageMode(.spanish) {
      #expect(L10n.string("Add Tracker") == "Agregar tracker")
      #expect(L10n.string("Batch Replace Tracker URL") == "Reemplazar URL de tracker por lotes")
      #expect(L10n.string("Possible Cross-Seed Match") == "Posible coincidencia de cross-seed")
      #expect(
        L10n.string("Use Existing Folder & Add Paused")
          == "Usar carpeta existente y agregar pausado"
      )
      #expect(
        L10n.string("Redacted secret / passkey changed")
          == "Secreto / passkey censurado modificado"
      )
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(L10n.string("Add Tracker") == "添加 Tracker")
      #expect(L10n.string("Batch Replace Tracker URL") == "批量替换 Tracker 地址")
      #expect(L10n.string("Possible Cross-Seed Match") == "发现可能的辅种匹配")
      #expect(L10n.string("Use Existing Folder & Add Paused") == "使用已有目录并暂停添加")
      #expect(L10n.string("Redacted secret / passkey changed") == "已脱敏的密钥 / Passkey 已更改")
    }
  }
}
