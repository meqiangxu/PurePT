import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue66MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []
  private var torrentsPayloadJSON: Data
  private var deltaPayloadJSON: Data
  private var detailedTorrentsByID: [Int: [String: Any]] = [:]
  private var sessionArguments: [String: Any]
  private var stopError: Error?
  private var stopStartedContinuation: CheckedContinuation<Void, Never>?
  private var stopReleaseContinuation: CheckedContinuation<Void, Never>?
  private var shouldHoldTorrentStop: Bool = false

  init(
    torrentsJSON: String,
    sessionOverrides: [String: Any] = [:]
  ) {
    let fullData = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
    )
    self.torrentsPayloadJSON = fullData
    self.deltaPayloadJSON = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON),"removed":[]}}"#.utf8
    )
    var session: [String: Any] = [
      "rpc-version": 17,
      "version": "4.0.5",
      "download-dir": "/Volumes/Storage/PT",
      "dht-enabled": false,
      "pex-enabled": false,
      "lpd-enabled": false,
      "peer-port": 51413,
      "speed-limit-down-enabled": false,
      "speed-limit-down": 1024,
      "speed-limit-up-enabled": false,
      "speed-limit-up": 512,
      "alt-speed-enabled": false,
      "alt-speed-down": 200,
      "alt-speed-up": 100,
      "alt-speed-time-enabled": false,
      "alt-speed-time-begin": 540,
      "alt-speed-time-end": 1020,
      "alt-speed-time-day": 127,
      "seedRatioLimited": false,
      "seedRatioLimit": 2.0,
      "idle-seeding-limit-enabled": false,
      "idle-seeding-limit": 30,
    ]
    for (key, value) in sessionOverrides {
      session[key] = value
    }
    self.sessionArguments = session
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func resetCalls() {
    lock.withLock {
      recordedCalls.removeAll()
    }
  }

  func setTorrentsJSON(_ torrentsJSON: String, removedIDs: [Int] = []) {
    lock.withLock {
      torrentsPayloadJSON = Data(
        #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
      )
      let removedJSON = removedIDs.map(String.init).joined(separator: ",")
      let deltaString =
        "{\"result\":\"success\",\"arguments\":"
        + "{\"torrents\":\(torrentsJSON),\"removed\":[\(removedJSON)]}}"
      deltaPayloadJSON = Data(deltaString.utf8)
    }
  }

  func holdNextTorrentStop(error: Error? = nil) {
    lock.withLock {
      shouldHoldTorrentStop = true
      stopError = error
    }
  }

  func waitForTorrentStopStart() async {
    await withCheckedContinuation { continuation in
      let alreadyWaiting = lock.withLock { () -> Bool in
        if stopReleaseContinuation != nil {
          return true
        }
        stopStartedContinuation = continuation
        return false
      }
      if alreadyWaiting {
        continuation.resume()
      }
    }
  }

  func releaseHeldTorrentStop() {
    let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      shouldHoldTorrentStop = false
      let c = stopReleaseContinuation
      stopReleaseContinuation = nil
      return c
    }
    cont?.resume()
  }

  func setDetailedTorrent(_ dict: [String: Any], for id: Int) {
    lock.withLock {
      detailedTorrentsByID[id] = dict
    }
  }

  func updateSessionArguments(_ updates: [String: Any]) {
    lock.withLock {
      for (key, value) in updates {
        sessionArguments[key] = value
      }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let (torrentsData, deltaData, detailDicts, currentSession, holdStop) = lock.withLock {
      recordedCalls.append((method: method, arguments: arguments))
      return (
        torrentsPayloadJSON,
        deltaPayloadJSON,
        detailedTorrentsByID,
        sessionArguments,
        method == "torrent-stop" && shouldHoldTorrentStop
      )
    }

    if holdStop {
      await withCheckedContinuation { continuation in
        let started = lock.withLock { () -> CheckedContinuation<Void, Never>? in
          stopReleaseContinuation = continuation
          let s = stopStartedContinuation
          stopStartedContinuation = nil
          return s
        }
        started?.resume()
      }
      if let err = lock.withLock({ () -> Error? in
        let e = stopError
        stopError = nil
        return e
      }) {
        throw err
      }
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      if let ids = arguments["ids"] as? [Int], ids.count == 1, let id = ids.first,
        let detail = detailDicts[id]
      {
        let payload: [String: Any] = [
          "result": "success",
          "arguments": ["torrents": [detail]],
        ]
        return (try JSONSerialization.data(withJSONObject: payload), okResponse)
      }
      if (arguments["ids"] as? String) == "recently-active" {
        return (deltaData, okResponse)
      }
      return (torrentsData, okResponse)
    case "session-get":
      let payload: [String: Any] = [
        "result": "success",
        "arguments": currentSession,
      ]
      return (try JSONSerialization.data(withJSONObject: payload), okResponse)
    case "session-set":
      lock.withLock {
        for (key, value) in arguments {
          sessionArguments[key] = value
        }
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 2,
            "downloadSpeed": 2048,
            "pausedTorrentCount": 0,
            "torrentCount": 2,
            "uploadSpeed": 1024,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 2,
              "sessionCount": 1,
              "secondsActive": 100
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 2,
              "sessionCount": 1,
              "secondsActive": 100
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Issue #66 Safety, Selection & Validation Tests")
struct Issue66SafetyAndStateTests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue66")
    return (isolated.defaults, isolated.suiteName)
  }

  private static func makeTorrent(
    id: Int = 1,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 10_000_000_000,
    leftUntilDone: Int64 = 0,
    uploadRatio: Double = 0.25,
    isPrivate: Bool = true,
    trackerStats: [TrackerStat] = [],
    secondsSeeding: Int64 = 3_600,
    doneDate: TimeInterval = 1_733_000_000
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: "Release.\(id)",
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: 0,
      downloadedEver: max(0, totalSize - leftUntilDone),
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/Storage/PT",
      addedDate: 1_732_990_000,
      trackerStats: trackerStats,
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding,
      doneDate: doneDate
    )
  }

  // MARK: - Workstream 1: Inspector Draft Ownership & Probe Policies

  @Test("InspectorDraftOwnershipPolicy rejects stale selection and concurrent save")
  func testInspectorDraftOwnershipPolicy() {
    let id2 = TorrentID.fallback(transmissionID: 2)
    let id3 = TorrentID.fallback(transmissionID: 3)
    #expect(
      InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: id2,
        selectedTorrentID: id2,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: id2,
        selectedTorrentID: id3,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: id2,
        selectedTorrentID: nil,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: id2,
        selectedTorrentID: id2,
        isSaving: true
      )
    )

    let id1 = TorrentID.fallback(transmissionID: 1)
    // Prevents A -> B -> C rapid-switch cross-torrent commit
    #expect(
      !InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
        previousTorrentID: id2,
        nextTorrentID: id3,
        draftOwnerTorrentID: id1,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
        previousTorrentID: id2,
        nextTorrentID: id2,
        draftOwnerTorrentID: id2,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
        previousTorrentID: id1,
        nextTorrentID: id3,
        draftOwnerTorrentID: id1,
        isSaving: true
      )
    )
    #expect(
      InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
        previousTorrentID: id1,
        nextTorrentID: id3,
        draftOwnerTorrentID: id1,
        isSaving: false
      )
    )
  }

  @Test("InspectorProbePolicy suspends free-space and local-file probes when collapsed")
  func testInspectorProbePolicy() {
    #expect(
      !InspectorProbePolicy.shouldLoadFreeSpace(
        isInspectorPresented: false,
        isConnected: true,
        trimmedPath: "/Volumes/Storage/PT"
      )
    )
    #expect(
      !InspectorProbePolicy.shouldLoadFreeSpace(
        isInspectorPresented: true,
        isConnected: false,
        trimmedPath: "/Volumes/Storage/PT"
      )
    )
    #expect(
      !InspectorProbePolicy.shouldLoadFreeSpace(
        isInspectorPresented: true,
        isConnected: true,
        trimmedPath: ""
      )
    )
    #expect(
      InspectorProbePolicy.shouldLoadFreeSpace(
        isInspectorPresented: true,
        isConnected: true,
        trimmedPath: "/Volumes/Storage/PT"
      )
    )

    #expect(
      !InspectorProbePolicy.shouldScanLocalFiles(
        isInspectorPresented: false,
        selectedTab: .files,
        hasLocalBaseDirectory: true
      )
    )
    #expect(
      !InspectorProbePolicy.shouldScanLocalFiles(
        isInspectorPresented: true,
        selectedTab: .overview,
        hasLocalBaseDirectory: true
      )
    )
    #expect(
      !InspectorProbePolicy.shouldScanLocalFiles(
        isInspectorPresented: true,
        selectedTab: .files,
        hasLocalBaseDirectory: false
      )
    )
    #expect(
      InspectorProbePolicy.shouldScanLocalFiles(
        isInspectorPresented: true,
        selectedTab: .files,
        hasLocalBaseDirectory: true
      )
    )
  }

  // MARK: - Workstream 2: Live Confirmation Resolution, Refresh Pruning & MoveDataPolicy

  @Test("Live confirmation resolution prevents pausing newly completed H&R torrent")
  @MainActor
  func testStaleConfirmationRaceAndLiveResolution() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let initialTorrentsJSON = """
      [
        {
          "id": 1,
          "name": "Protected.Seed",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 2000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.2,
          "uploadedEver": 400,
          "downloadedEver": 2000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 600,
          "doneDate": 1733000100,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        },
        {
          "id": 2,
          "name": "Almost.Done.Download",
          "status": 4,
          "percentDone": 0.999,
          "totalSize": 2000,
          "leftUntilDone": 2,
          "rateDownload": 1000,
          "rateUpload": 0,
          "uploadRatio": 0.1,
          "uploadedEver": 200,
          "downloadedEver": 1998,
          "eta": 1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 0,
          "doneDate": 0,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        }
      ]
      """

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = Issue66MockTransport(torrentsJSON: initialTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    await state.refresh(forceSessionFetch: true)

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let staleT1 = try #require(state.torrents.first(where: { $0.id == id1 }))
    let staleT2 = try #require(state.torrents.first(where: { $0.id == id2 }))
    await state.pauseTorrents([staleT1, staleT2])
    let pending = try #require(state.pendingPauseConfirmation)
    #expect(pending == .batch(torrentIDs: [id1, id2]))
    #expect(state.resolvePauseConfirmation(pending).protectedTargets.map(\.id) == [id1])
    #expect(state.resolvePauseConfirmation(pending).nonProtectedTargets.map(\.id) == [id2])

    // Torrent 2 finishes downloading before user clicks "Pause Non-H&R Only"
    let completedTorrentsJSON = """
      [
        {
          "id": 1,
          "name": "Protected.Seed",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 2000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.2,
          "uploadedEver": 400,
          "downloadedEver": 2000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 620,
          "doneDate": 1733000100,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        },
        {
          "id": 2,
          "name": "Almost.Done.Download",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 2000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.1,
          "uploadedEver": 200,
          "downloadedEver": 2000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 10,
          "doneDate": 1733000200,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        }
      ]
      """
    transport.setTorrentsJSON(completedTorrentsJSON)
    await state.refresh(forceSessionFetch: false)

    let liveResolved = state.resolvePauseConfirmation(pending)
    #expect(liveResolved.protectedTargets.map(\.id) == [id1, id2])
    #expect(liveResolved.nonProtectedTargets.isEmpty)

    // Calling pauseNonProtectedTorrents with stale snapshots must send ZERO torrent-stop RPCs
    transport.resetCalls()
    await state.pauseNonProtectedTorrents(from: [staleT1, staleT2])
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.isEmpty)
  }

  @Test("Refresh prunes deleted or externally paused torrents from confirmation sheets")
  @MainActor
  func testRefreshPrunesConfirmationRequests() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let twoTorrentsJSON = """
      [
        {
          "id": 1,
          "name": "Torrent.One",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 2000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.2,
          "uploadedEver": 400,
          "downloadedEver": 2000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 600,
          "doneDate": 1733000100,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        },
        {
          "id": 2,
          "name": "Torrent.Two",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 2000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.2,
          "uploadedEver": 400,
          "downloadedEver": 2000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 600,
          "doneDate": 1733000100,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        }
      ]
      """

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = Issue66MockTransport(torrentsJSON: twoTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    await state.refresh(forceSessionFetch: true)

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let t1 = try #require(state.torrents.first(where: { $0.id == id1 }))
    let t2 = try #require(state.torrents.first(where: { $0.id == id2 }))

    // Test pause confirmation pruning on external removal/pause (one modal sheet at a time).
    await state.pauseTorrents([t1, t2])
    #expect(state.pendingPauseConfirmation == .batch(torrentIDs: [id1, id2]))

    // Torrent 2 is removed externally, Torrent 1 pauses externally
    let onePausedJSON = """
      [
        {
          "id": 1,
          "name": "Torrent.One",
          "status": 0,
          "percentDone": 1.0,
          "totalSize": 2000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.2,
          "uploadedEver": 400,
          "downloadedEver": 2000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 600,
          "doneDate": 1733000100,
          "trackerStats": [{"id": 0, "announce": "https://pt.example.com/announce", "tier": 0}]
        }
      ]
      """
    transport.setTorrentsJSON(onePausedJSON, removedIDs: [2])
    await state.refresh(forceSessionFetch: false)
    #expect(state.pendingPauseConfirmation == nil)

    // An unchanged refresh keeps the batch. Losing even one target cancels it.
    transport.setTorrentsJSON(twoTorrentsJSON)
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    let restoredT1 = try #require(state.torrents.first(where: { $0.id == id1 }))
    let restoredT2 = try #require(state.torrents.first(where: { $0.id == id2 }))
    state.requestRemoveTorrents([restoredT1, restoredT2])
    let original = try #require(state.pendingRemoval)
    try #require(original.torrentIDs == [id1, id2])
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.pendingRemoval == original)

    transport.setTorrentsJSON(onePausedJSON, removedIDs: [2])
    await state.refresh(forceSessionFetch: false)

    #expect(state.torrents.map(\.id) == [id1])
    #expect(state.pendingRemoval == nil)

    // A new single-target request also expires if its target disappears.
    state.requestRemoveTorrents(state.torrents)
    try #require(state.pendingRemoval?.torrentIDs == [id1])
    transport.setTorrentsJSON("[]", removedIDs: [1])
    await state.refresh(forceSessionFetch: false)
    #expect(state.pendingRemoval == nil)
  }

  @Test("MoveDataPolicy rejects unchanged and empty paths while supporting mixed batches")
  func testMoveDataPolicy() {
    #expect(MoveDataPolicy.normalizedPath("  /Volumes/Storage/PT/  ") == "/Volumes/Storage/PT")
    #expect(MoveDataPolicy.normalizedPath("D:\\PT\\Movies\\") == "D:\\PT\\Movies")
    #expect(MoveDataPolicy.normalizedPath("C:\\") == "C:\\")
    #expect(MoveDataPolicy.normalizedPath("/volume1/PT\r\nbad") == "")
    #expect(MoveDataPolicy.normalizedPath("/") == "/")
    #expect(MoveDataPolicy.normalizedPath("   ") == "")

    #expect(
      MoveDataPolicy.isUnchangedDestination(
        "D:\\PT\\Movies",
        currentDownloadDirs: ["D:\\PT\\Movies\\"]
      )
    )
    #expect(
      !MoveDataPolicy.canSubmit(
        destinationPath: "D:\\PT\\Movies",
        currentDownloadDirs: ["D:\\PT\\Movies\\"]
      )
    )
    #expect(
      !MoveDataPolicy.canSubmit(
        destinationPath: "/volume1/PT\r\nbad",
        currentDownloadDirs: ["/Volumes/Storage/PT"]
      )
    )

    #expect(
      !MoveDataPolicy.canSubmit(
        destinationPath: "/Volumes/Storage/PT",
        currentDownloadDirs: ["/Volumes/Storage/PT"]
      )
    )
    #expect(
      !MoveDataPolicy.canSubmit(
        destinationPath: "/Volumes/Storage/PT/",
        currentDownloadDirs: ["/Volumes/Storage/PT", "/Volumes/Storage/PT/"]
      )
    )
    #expect(
      !MoveDataPolicy.canSubmit(
        destinationPath: "   ",
        currentDownloadDirs: ["/Volumes/Storage/PT"]
      )
    )
    #expect(
      !MoveDataPolicy.canSubmit(
        destinationPath: "/Volumes/Storage/New",
        currentDownloadDirs: []
      )
    )

    // Mixed-directory batch targeting one existing directory moves the other torrent(s)
    #expect(
      MoveDataPolicy.canSubmit(
        destinationPath: "/Volumes/Storage/PT",
        currentDownloadDirs: ["/Volumes/Storage/PT", "/Volumes/Storage/Temp"]
      )
    )
    #expect(
      MoveDataPolicy.canSubmit(
        destinationPath: "/Volumes/Storage/New",
        currentDownloadDirs: ["/Volumes/Storage/PT"]
      )
    )
  }

  // MARK: - Workstream 3: Global Bandwidth & Schedule Validation

  @Test(
    "TransmissionRPCClient.setSession rejects 0 KB/s active caps and empty active schedule days")
  func testRPCClientRejectsZeroKBpsAndEmptyScheduleDays() async throws {
    let transport = Issue66MockTransport(torrentsJSON: "[]")
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let client = TransmissionRPCClient(profile: profile, transport: transport)

    await #expect(throws: TransmissionRPCError.self) {
      try await client.setSession(SessionUpdate(speedLimitDownEnabled: true, speedLimitDown: 0))
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setSession(SessionUpdate(speedLimitUpEnabled: true, speedLimitUp: 0))
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setSession(SessionUpdate(altSpeedDown: 0))
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setSession(SessionUpdate(altSpeedUp: 0))
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setSession(SessionUpdate(altSpeedTimeEnabled: true, altSpeedTimeDay: 0))
    }

    // Disabled global limits or disabled schedules still allow 0 without stalling transfers
    try await client.setSession(SessionUpdate(speedLimitDownEnabled: false, speedLimitDown: 0))
    try await client.setSession(SessionUpdate(altSpeedTimeEnabled: false, altSpeedTimeDay: 0))
    #expect(transport.calls.filter { $0.method == "session-set" }.count == 2)
  }

  @Test("AppState blocks 0 KB/s global updates, 0 KB/s Turtle Mode, and keeps PT Safe Mode")
  @MainActor
  func testAppStateBandwidthAndTurtleValidation() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = Issue66MockTransport(
      torrentsJSON: "[]",
      sessionOverrides: [
        "alt-speed-down": 0,
        "alt-speed-up": 50,
      ]
    )
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)
    transport.resetCalls()

    // Enabling Turtle Mode when daemon altSpeedDown == 0 is blocked with error notice
    await state.setTurtleModeEnabled(true)
    #expect(state.actionNotice?.style == .error)
    #expect(transport.calls.filter { $0.method == "session-set" }.isEmpty)

    // Invalid 0 KB/s global bandwidth update is rejected before network call
    let rejected = await state.updateGlobalBandwidth(
      SessionUpdate(
        dhtEnabled: true,
        speedLimitDownEnabled: true,
        speedLimitDown: 0
      )
    )
    #expect(!rejected)
    #expect(state.actionNotice?.style == .error)
    #expect(transport.calls.filter { $0.method == "session-set" }.isEmpty)

    // Valid update strips dht/pex/lpd and succeeds
    let accepted = await state.updateGlobalBandwidth(
      SessionUpdate(
        dhtEnabled: true,
        pexEnabled: true,
        lpdEnabled: true,
        speedLimitDownEnabled: true,
        speedLimitDown: 512,
        altSpeedDown: 120,
        altSpeedUp: 60,
        altSpeedTimeEnabled: true,
        altSpeedTimeDay: AltSpeedScheduleDays.weekdays.rawValue
      )
    )
    #expect(accepted)
    let setCall = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(setCall.arguments["dht-enabled"] == nil)
    #expect(setCall.arguments["pex-enabled"] == nil)
    #expect(setCall.arguments["lpd-enabled"] == nil)
    #expect(state.sessionConfig?.isPTSafe == true)
  }

  @Test("GlobalBandwidthValidationPolicy validates >= 1 KB/s, draft formatting, and schedule days")
  func testGlobalBandwidthValidationPolicy() {
    #expect(GlobalBandwidthValidationPolicy.parsePositiveKBps("0") == nil)
    #expect(GlobalBandwidthValidationPolicy.parsePositiveKBps(" -5 ") == nil)
    #expect(GlobalBandwidthValidationPolicy.parsePositiveKBps("abc") == nil)
    #expect(GlobalBandwidthValidationPolicy.parsePositiveKBps(" 250 ") == 250)

    #expect(GlobalBandwidthValidationPolicy.draftText(for: 0) == "")
    #expect(GlobalBandwidthValidationPolicy.draftText(for: 500) == "500")

    #expect(
      GlobalBandwidthValidationPolicy.isValid(
        speedLimitDownEnabled: false,
        speedLimitDownText: "",
        speedLimitUpEnabled: false,
        speedLimitUpText: "0",
        altSpeedDownText: "100",
        altSpeedUpText: "50",
        altSpeedTimeEnabled: false,
        scheduleDays: []
      )
    )
    #expect(
      !GlobalBandwidthValidationPolicy.isValid(
        speedLimitDownEnabled: true,
        speedLimitDownText: "0",
        speedLimitUpEnabled: false,
        speedLimitUpText: "",
        altSpeedDownText: "100",
        altSpeedUpText: "50",
        altSpeedTimeEnabled: false,
        scheduleDays: .everyDay
      )
    )
    #expect(
      !GlobalBandwidthValidationPolicy.isValid(
        speedLimitDownEnabled: false,
        speedLimitDownText: "",
        speedLimitUpEnabled: false,
        speedLimitUpText: "",
        altSpeedDownText: "0",
        altSpeedUpText: "50",
        altSpeedTimeEnabled: false,
        scheduleDays: .everyDay
      )
    )
    #expect(
      !GlobalBandwidthValidationPolicy.isValid(
        speedLimitDownEnabled: false,
        speedLimitDownText: "",
        speedLimitUpEnabled: false,
        speedLimitUpText: "",
        altSpeedDownText: "100",
        altSpeedUpText: "50",
        altSpeedTimeEnabled: true,
        scheduleDays: []
      )
    )
  }

  // MARK: - Workstream 4: Dynamic Filter Transitions & Live-Sort Freeze Selection

  @Test("Dynamic completion under Downloading filter reconciles Inspector from 2 to 1")
  @MainActor
  func testDynamicCompletionReconcilesInspectorFromTwoToOne() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let downloadingBothJSON = """
      [
        {
          "id": 1,
          "name": "Download.One",
          "status": 4,
          "percentDone": 0.5,
          "totalSize": 4000,
          "leftUntilDone": 2000,
          "rateDownload": 1000,
          "rateUpload": 0,
          "uploadRatio": 0.0,
          "uploadedEver": 0,
          "downloadedEver": 2000,
          "eta": 2,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 0,
          "doneDate": 0
        },
        {
          "id": 2,
          "name": "Download.Two",
          "status": 4,
          "percentDone": 0.9,
          "totalSize": 4000,
          "leftUntilDone": 400,
          "rateDownload": 1000,
          "rateUpload": 0,
          "uploadRatio": 0.0,
          "uploadedEver": 0,
          "downloadedEver": 3600,
          "eta": 1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 0,
          "doneDate": 0
        }
      ]
      """

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = Issue66MockTransport(torrentsJSON: downloadingBothJSON)
    transport.setDetailedTorrent(
      [
        "id": 1,
        "name": "Download.One",
        "status": 4,
        "percentDone": 0.5,
        "totalSize": 4000,
        "leftUntilDone": 2000,
        "rateDownload": 1000,
        "rateUpload": 0,
        "uploadRatio": 0.0,
        "uploadedEver": 0,
        "downloadedEver": 2000,
        "eta": 2,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/Storage/PT",
        "addedDate": 1_733_000_000,
        "isPrivate": true,
        "secondsSeeding": 0,
        "doneDate": 0,
        "pieceCount": 4,
        "pieceSize": 1000,
        "pieces": Data([0b1100_0000]).base64EncodedString(),
        "files": [["name": "movie.mkv", "length": 4000, "bytesCompleted": 2000]],
        "fileStats": [["wanted": true, "priority": 0, "bytesCompleted": 2000]],
        "peers": [
          [
            "address": "10.0.0.2",
            "port": 51413,
            "clientName": "qBittorrent",
            "progress": 0.8,
            "rateToClient": 1000,
            "rateToPeer": 0,
            "isEncrypted": true,
          ]
        ],
      ],
      for: 1
    )

    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.sidebarFilter = .status(.downloading)
    state.isInspectorPresented = true
    await state.refresh(forceSessionFetch: true)

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    state.selectedTorrentIDs = [id1, id2]
    #expect(state.selectedTorrentID == nil)

    // Torrent 2 finishes downloading and leaves .downloading filter
    let oneDownloadingJSON = """
      [
        {
          "id": 1,
          "name": "Download.One",
          "status": 4,
          "percentDone": 0.6,
          "totalSize": 4000,
          "leftUntilDone": 1600,
          "rateDownload": 1200,
          "rateUpload": 0,
          "uploadRatio": 0.0,
          "uploadedEver": 0,
          "downloadedEver": 2400,
          "eta": 2,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 0,
          "doneDate": 0
        },
        {
          "id": 2,
          "name": "Download.Two",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 4000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 500,
          "uploadRatio": 0.1,
          "uploadedEver": 400,
          "downloadedEver": 4000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 1,
          "doneDate": 1733000500
        }
      ]
      """
    transport.setTorrentsJSON(oneDownloadingJSON)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedTorrents.map(\.id) == [id1])
    #expect(state.selectedTorrentID == id1)
    #expect(state.selectedTorrent?.id == id1)
    #expect(state.inspectedTorrentHistoryID == id1)
    #expect(state.inspectedTorrentThroughputHistory.count >= 1)
    #expect(state.selectedTorrentFiles.count == 1)
    #expect(state.selectedTorrentPeers.count == 1)
    #expect(state.selectedTorrentPieceMap?.torrentID == id1)
  }

  @Test("H&R policy edit, optimistic pause, and live-sort freeze keep Inspector selection accurate")
  @MainActor
  func testPolicyEditOptimisticPauseAndLiveSortFreezeSelection() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let torrentsJSON = """
      [
        {
          "id": 1,
          "name": "Seed.Short",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 4000,
          "leftUntilDone": 0,
          "rateDownload": 1500,
          "rateUpload": 100,
          "uploadRatio": 0.2,
          "uploadedEver": 800,
          "downloadedEver": 4000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 3600,
          "doneDate": 1733000100
        },
        {
          "id": 2,
          "name": "Seed.Long",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 4000,
          "leftUntilDone": 0,
          "rateDownload": 500,
          "rateUpload": 100,
          "uploadRatio": 0.2,
          "uploadedEver": 800,
          "downloadedEver": 4000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1733000000,
          "isPrivate": true,
          "secondsSeeding": 180000,
          "doneDate": 1733000100
        }
      ]
      """

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = Issue66MockTransport(torrentsJSON: torrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.isInspectorPresented = true
    await state.refresh(forceSessionFetch: true)

    // 1. Live-sort freeze with volatile sortOption preserves single selected torrent across refresh
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    state.sortOption = .downloadSpeed
    state.selectedTorrentIDs = [id1]
    state.setTorrentListHovered(true)
    #expect(state.isLiveSortOrderFrozen)
    await state.refresh(forceSessionFetch: false)
    #expect(state.selectedTorrents.map(\.id) == [id1])
    #expect(state.selectedTorrentID == id1)
    state.setTorrentListHovered(false)

    // 2. Editing hitAndRunPolicy while in .hitAndRun reconciles 2 -> 1
    state.sidebarFilter = .status(.hitAndRun)
    state.selectedTorrentIDs = [id1, id2]
    #expect(state.selectedTorrentID == nil)

    state.hitAndRunPolicy.defaultRule.minimumSeedHours = 24
    #expect(state.selectedTorrents.map(\.id) == [id1])
    #expect(state.selectedTorrentID == id1)
    #expect(state.inspectedTorrentHistoryID == id1)

    // 3. Optimistic pause under .seeding reconciles 2 -> 1 immediately and rolls back on failure
    state.sidebarFilter = .status(.seeding)
    state.hitAndRunPolicy.confirmBeforePausingProtected = false
    state.selectedTorrentIDs = [id1, id2]
    let t2 = try #require(state.torrents.first(where: { $0.id == id2 }))
    transport.holdNextTorrentStop(error: URLError(.cannotConnectToHost))
    let pauseTask = Task {
      await state.pauseTorrents([t2])
    }
    await transport.waitForTorrentStopStart()
    #expect(state.selectedTorrents.map(\.id) == [id1])
    #expect(state.selectedTorrentID == id1)
    #expect(state.inspectedTorrentHistoryID == id1)

    transport.releaseHeldTorrentStop()
    await pauseTask.value
    // Rollback restores torrent 2 to .seed and reconciles back to multi-selection
    #expect(state.selectedTorrents.map(\.id) == [id1, id2])
    #expect(state.selectedTorrentID == nil)
  }

  // MARK: - Workstream 5: Multi-Tracker H&R Precedence, Editor Policy & Ratio Precision

  @Test("Multi-tracker H&R override respects tier order and prevents exempt backup bypass")
  func testMultiTrackerOverridePrecedence() {
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "alpha.example.org",
          rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 120, targetRatio: 1.0)
        ),
        TrackerHitAndRunOverride(
          trackerHost: "backup.free.net",
          rule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil)
        ),
        TrackerHitAndRunOverride(
          trackerHost: "free.example.net",
          rule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil)
        ),
      ]
    )

    // Case 1: Tier 0 subdomain matches suffix override (120h); Tier 1 has exact exempt override
    let subPrimary = Self.makeTorrent(
      trackerStats: [
        TrackerStat(id: 0, announce: "https://ipv6.alpha.example.org/announce", tier: 0),
        TrackerStat(id: 1, announce: "https://backup.free.net/announce", tier: 1),
      ],
      secondsSeeding: 80 * 3_600
    )
    let eval1 = policy.evaluate(for: subPrimary)
    #expect(eval1.status == .protected)
    #expect(eval1.matchedTrackerHost == "alpha.example.org")
    #expect(eval1.requiredSeedSeconds == Int64(120 * 3_600))

    // Case 2: Out-of-order trackerStats still sorts tier 0 ahead of tier 1
    let outOfOrder = Self.makeTorrent(
      trackerStats: [
        TrackerStat(id: 0, announce: "https://backup.free.net/announce", tier: 1),
        TrackerStat(id: 1, announce: "https://ipv6.alpha.example.org/announce", tier: 0),
      ],
      secondsSeeding: 80 * 3_600
    )
    #expect(outOfOrder.allTrackerHosts == ["ipv6.alpha.example.org", "backup.free.net"])
    let eval2 = policy.evaluate(for: outOfOrder)
    #expect(eval2.status == .protected)
    #expect(eval2.matchedTrackerHost == "alpha.example.org")

    // Case 3: Tier 0 private tracker (no override) + Tier 1 exempt stays protected by default
    let strictPrimaryWithExemptBackup = Self.makeTorrent(
      trackerStats: [
        TrackerStat(id: 0, announce: "https://strict-pt.example.com/announce", tier: 0),
        TrackerStat(id: 1, announce: "https://backup.free.net/announce", tier: 1),
      ],
      secondsSeeding: 3_600
    )
    let eval3 = policy.evaluate(for: strictPrimaryWithExemptBackup)
    #expect(eval3.status == .protected)
    #expect(eval3.matchedTrackerHost == nil)
    #expect(eval3.requiredSeedSeconds == Int64(72 * 3_600))

    // Case 4: Tier 0 primary has explicit exempt override -> remains exempt
    let exemptPrimary = Self.makeTorrent(
      trackerStats: [
        TrackerStat(id: 0, announce: "https://free.example.net/announce", tier: 0),
        TrackerStat(id: 1, announce: "https://other.example.org/announce", tier: 1),
      ],
      secondsSeeding: 600
    )
    #expect(policy.evaluate(for: exemptPrimary).status == .notApplicable)
  }

  @Test("HitAndRunOverrideEditorPolicy blocks targetless enabled rules and preserves custom edits")
  func testOverrideEditorPolicy() {
    let hourPresets: [Double] = [0, 24, 48, 72, 96, 120, 168, 336]
    let ratioPresets: [Double] = [0, 0.5, 1.0, 1.5, 2.0]

    // Targetless enabled override is rejected
    #expect(
      HitAndRunOverrideEditorPolicy.resolvedRule(
        isEnabled: true,
        hoursChoice: 0,
        customHoursText: "",
        ratioChoice: 0,
        customRatioText: "",
        conditionMode: .either
      ) == nil
    )
    #expect(
      !HitAndRunOverrideEditorPolicy.canSave(
        hostText: "tracker.example.org",
        isEnabled: true,
        hoursChoice: 0,
        customHoursText: "",
        ratioChoice: 0,
        customRatioText: ""
      )
    )

    // Exempt override (isEnabled == false) is allowed
    let exempt = HitAndRunOverrideEditorPolicy.resolvedRule(
      isEnabled: false,
      hoursChoice: 0,
      customHoursText: "",
      ratioChoice: 0,
      customRatioText: "",
      conditionMode: .either
    )
    #expect(exempt?.isEnabled == false)
    #expect(exempt?.hasActiveTargets == false)

    // Custom non-preset values (60h, 240h, ratio 1.25) round-trip without snapping to 72 / 1.0
    for customHours in [60.0, 240.0] {
      let rule = HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: customHours,
        targetRatio: 1.25,
        conditionMode: .both
      )
      let loaded = HitAndRunOverrideEditorPolicy.loadChoices(
        from: rule,
        hourPresets: hourPresets,
        ratioPresets: ratioPresets
      )
      #expect(loaded.hoursChoice == HitAndRunOverrideEditorPolicy.customSentinel)
      #expect(loaded.customHoursText == "\(Int(customHours))")
      #expect(loaded.ratioChoice == HitAndRunOverrideEditorPolicy.customSentinel)
      #expect(loaded.customRatioText == "1.25")

      let saved = HitAndRunOverrideEditorPolicy.resolvedRule(
        isEnabled: true,
        hoursChoice: loaded.hoursChoice,
        customHoursText: loaded.customHoursText,
        ratioChoice: loaded.ratioChoice,
        customRatioText: loaded.customRatioText,
        conditionMode: .both
      )
      #expect(saved == rule)
    }

    // Out-of-range / non-numeric custom inputs are rejected
    #expect(HitAndRunOverrideEditorPolicy.parseValidHours("0") == nil)
    #expect(HitAndRunOverrideEditorPolicy.parseValidHours("90000") == nil)
    #expect(HitAndRunOverrideEditorPolicy.parseValidHours("abc") == nil)
    #expect(HitAndRunOverrideEditorPolicy.parseValidRatio("0") == nil)
    #expect(HitAndRunOverrideEditorPolicy.parseValidRatio("10001") == nil)
    #expect(HitAndRunOverrideEditorPolicy.parseValidRatio("nan") == nil)
  }

  @Test("Ratio precision escalates near target so protected torrents never display 1.00 or +0.00")
  func testRatioDisplayPrecisionNearTarget() {
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(isEnabled: true, minimumSeedHours: 72, targetRatio: 1.0)
    )

    // 0.996 vs 1.00 -> 3 decimals
    let nearThree = Self.makeTorrent(uploadRatio: 0.996, secondsSeeding: 3_600)
    let evalThree = policy.evaluate(for: nearThree)
    #expect(evalThree.status == .protected)
    #expect(!evalThree.isRatioMet)
    #expect(evalThree.formattedCurrentRatio == "0.996")
    #expect(evalThree.formattedRemainingRatioDelta == "0.004")
    #expect(evalThree.detailedRemainingDescription.contains("+0.004"))
    #expect(!evalThree.detailedRemainingDescription.contains("+0.00 "))
    #expect(evalThree.tooltipText.contains("Ratio 0.996"))
    #expect(!evalThree.tooltipText.contains("Ratio 1.00"))

    // 0.9996 vs 1.00 -> 4 decimals
    let nearFour = Self.makeTorrent(uploadRatio: 0.9996, secondsSeeding: 3_600)
    let evalFour = policy.evaluate(for: nearFour)
    #expect(evalFour.status == .protected)
    #expect(!evalFour.isRatioMet)
    #expect(evalFour.formattedCurrentRatio == "0.9996")
    #expect(evalFour.formattedRemainingRatioDelta == "0.0004")
    #expect(evalFour.detailedRemainingDescription.contains("+0.0004"))
    #expect(evalFour.tooltipText.contains("Ratio 0.9996"))

    // 0.25 vs 1.00 -> standard 2 decimals
    let normal = Self.makeTorrent(uploadRatio: 0.25, secondsSeeding: 3_600)
    let evalNormal = policy.evaluate(for: normal)
    #expect(evalNormal.formattedCurrentRatio == "0.25")
    #expect(evalNormal.formattedRemainingRatioDelta == "0.75")
  }
}
