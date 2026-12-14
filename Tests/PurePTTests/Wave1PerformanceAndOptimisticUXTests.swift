import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Wave1MockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let method: String
    let ids: [Int]?
    let idsString: String?
    let fields: [String]
    let arguments: [String: String]
  }

  private let lock = NSLock()
  private var recordedRequests: [RecordedRequest] = []
  private var torrentsJSON: String
  private var deltaTorrentsJSON: String = "[]"
  private var deltaRemovedIDs: [Int] = []
  private var useCustomDelta: Bool = false
  private var inspectorFilesJSON: String = "[]"
  private var inspectorFileStatsJSON: String = "[]"
  private var inspectorPeersJSON: String = "[]"
  private var inspectorPiecesBase64: String?
  private var inspectorPieceCount: Int = 0
  private var inspectorPieceSize: Int64 = 0
  private var sessionStatsJSON: String
  private var sessionJSON: String
  private var failMethods: Set<String> = []
  private var failOnceMethods: Set<String> = []
  private var pendingGateMethods: Set<String> = []
  private var parkedGateContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var startedWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var customRawResponseByMethod: [String: String] = [:]

  init(
    torrentsJSON: String = "[]",
    sessionStatsJSON: String? = nil,
    sessionJSON: String? = nil
  ) {
    self.torrentsJSON = torrentsJSON
    self.sessionStatsJSON =
      sessionStatsJSON
        ?? """
        {
          "activeTorrentCount":1,"downloadSpeed":1024,"pausedTorrentCount":0,
          "torrentCount":1,"uploadSpeed":2048
        }
        """
    self.sessionJSON =
      sessionJSON
        ?? """
        {
          "version":"4.0.6","rpc-version":17,"download-dir":"/downloads",
          "dht-enabled":false,"pex-enabled":false,"lpd-enabled":false,"peer-port":51413,
          "speed-limit-down-enabled":false,"speed-limit-down":5000,
          "speed-limit-up-enabled":false,"speed-limit-up":2000,
          "alt-speed-enabled":false,"alt-speed-down":500,"alt-speed-up":250
        }
        """
  }

  var requests: [RecordedRequest] {
    lock.withLock { recordedRequests }
  }

  func resetRequests() {
    lock.withLock { recordedRequests.removeAll() }
  }

  func setTorrentsJSON(_ json: String) {
    lock.withLock {
      torrentsJSON = json
    }
  }

  func setTorrentCount(_ count: Int) {
    lock.withLock {
      sessionStatsJSON = """
        {
          "activeTorrentCount":\(count),"downloadSpeed":1024,"pausedTorrentCount":0,
          "torrentCount":\(count),"uploadSpeed":2048
        }
        """
    }
  }

  func setDeltaResponse(torrentsJSON: String, removedIDs: [Int] = []) {
    lock.withLock {
      useCustomDelta = true
      deltaTorrentsJSON = torrentsJSON
      deltaRemovedIDs = removedIDs
    }
  }

  func setInspectorDetails(
    filesJSON: String = "[]",
    fileStatsJSON: String = "[]",
    peersJSON: String = "[]",
    piecesBase64: String? = nil,
    pieceCount: Int = 0,
    pieceSize: Int64 = 0
  ) {
    lock.withLock {
      inspectorFilesJSON = filesJSON
      inspectorFileStatsJSON = fileStatsJSON
      inspectorPeersJSON = peersJSON
      inspectorPiecesBase64 = piecesBase64
      inspectorPieceCount = pieceCount
      inspectorPieceSize = pieceSize
    }
  }

  func setFailMethods(_ methods: Set<String>) {
    lock.withLock { failMethods = methods }
  }

  func setFailOnceMethods(_ methods: Set<String>) {
    lock.withLock { failOnceMethods = methods }
  }

  func setCustomRawResponse(method: String, json: String) {
    lock.withLock { customRawResponseByMethod[method] = json }
  }

  func enableGate(for method: String) {
    _ = lock.withLock {
      pendingGateMethods.insert(method)
    }
  }

  func waitUntilStarted(method: String) async {
    await withCheckedContinuation { continuation in
      lock.withLock {
        if !(parkedGateContinuations[method]?.isEmpty ?? true) {
          continuation.resume()
        } else {
          startedWaiters[method, default: []].append(continuation)
        }
      }
    }
  }

  func releaseGate(for method: String) {
    let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
      pendingGateMethods.remove(method)
      return parkedGateContinuations.removeValue(forKey: method) ?? []
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]
    let fields = arguments["fields"] as? [String] ?? []
    let ids = arguments["ids"] as? [Int]
    let idsString = arguments["ids"] as? String
    var stringArgs: [String: String] = [:]
    for (key, value) in arguments {
      stringArgs[key] = "\(value)"
    }

    let shouldGateThisCall: Bool = lock.withLock {
      recordedRequests.append(
        RecordedRequest(
          method: method,
          ids: ids,
          idsString: idsString,
          fields: fields,
          arguments: stringArgs
        )
      )
      return pendingGateMethods.remove(method) != nil
    }

    if shouldGateThisCall {
      await withCheckedContinuation { continuation in
        let startNotifications: [CheckedContinuation<Void, Never>] = lock.withLock {
          parkedGateContinuations[method, default: []].append(continuation)
          return startedWaiters.removeValue(forKey: method) ?? []
        }
        for waiter in startNotifications {
          waiter.resume()
        }
      }
    }

    let responsePayload = lock.withLock { () -> String in
      if let custom = customRawResponseByMethod[method] {
        return custom
      }
      if failMethods.contains(method) || failOnceMethods.remove(method) != nil {
        return #"{"result":"simulated rpc failure"}"#
      }

      switch method {
      case "session-get":
        return #"{"result":"success","arguments":\#(sessionJSON)}"#
      case "session-stats":
        return #"{"result":"success","arguments":\#(sessionStatsJSON)}"#
      case "torrent-get":
        if idsString == "recently-active" {
          if useCustomDelta {
            let removedJSON = deltaRemovedIDs.map(String.init).joined(separator: ",")
            return """
              {
                "result":"success",
                "arguments":{"torrents":\(deltaTorrentsJSON),"removed":[\(removedJSON)]}
              }
              """
          }
          return #"{"result":"success","arguments":{"torrents":[],"removed":[]}}"#
        }
        if let ids, ids.count == 1,
          let parsed = try? JSONSerialization.jsonObject(with: Data(torrentsJSON.utf8))
            as? [[String: Any]],
          var target = parsed.first(where: { ($0["id"] as? Int) == ids[0] })
        {
          if fields.contains("files"),
            let filesObj = try? JSONSerialization.jsonObject(with: Data(inspectorFilesJSON.utf8))
          {
            target["files"] = filesObj
          }
          if fields.contains("fileStats"),
            let statsObj = try? JSONSerialization.jsonObject(
              with: Data(inspectorFileStatsJSON.utf8)
            )
          {
            target["fileStats"] = statsObj
          }
          if fields.contains("peers"),
            let peersObj = try? JSONSerialization.jsonObject(with: Data(inspectorPeersJSON.utf8))
          {
            target["peers"] = peersObj
          }
          if fields.contains("pieces"), let piecesBase64 = inspectorPiecesBase64 {
            target["pieces"] = piecesBase64
            target["pieceCount"] = inspectorPieceCount
            target["pieceSize"] = inspectorPieceSize
          }
          if let data = try? JSONSerialization.data(withJSONObject: [target]),
            let encoded = String(data: data, encoding: .utf8)
          {
            return #"{"result":"success","arguments":{"torrents":\#(encoded)}}"#
          }
        }
        return #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#
      case "port-test":
        return #"{"result":"success","arguments":{"port-is-open":true}}"#
      case "torrent-set":
        if var statsArray = try? JSONSerialization.jsonObject(
          with: Data(inspectorFileStatsJSON.utf8)
        ) as? [[String: Any]] {
          if let unwanted = arguments["files-unwanted"] as? [Int] {
            for idx in unwanted where idx >= 0 && idx < statsArray.count {
              statsArray[idx]["wanted"] = false
            }
          }
          if let wanted = arguments["files-wanted"] as? [Int] {
            for idx in wanted where idx >= 0 && idx < statsArray.count {
              statsArray[idx]["wanted"] = true
            }
          }
          if let updatedData = try? JSONSerialization.data(withJSONObject: statsArray),
            let updatedString = String(data: updatedData, encoding: .utf8)
          {
            inspectorFileStatsJSON = updatedString
          }
        }
        return #"{"result":"success","arguments":{}}"#
      default:
        return #"{"result":"success","arguments":{}}"#
      }
    }

    guard let fallbackURL = URL(string: "http://127.0.0.1:9091/transmission/rpc"),
      let http = HTTPURLResponse(
        url: request.url ?? fallbackURL,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data(responsePayload.utf8), http)
  }
}

private final class LockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Value

  init(_ value: Value) {
    self.storage = value
  }

  var value: Value {
    get { lock.withLock { storage } }
    set { lock.withLock { storage = newValue } }
  }
}

private func makeWave1Defaults() throws -> (defaults: UserDefaults, suiteName: String) {
  try TestUserDefaults.makeIsolated(scope: "wave1")
}

private func makeSampleTorrent(
  id: Int,
  name: String = "Ubuntu ISO",
  status: TorrentStatus = .seed,
  rateDownload: Int64 = 0,
  rateUpload: Int64 = 1024,
  eta: Int64 = -1,
  uploadRatio: Double = 0.5,
  secondsSeeding: Int64 = 600,
  queuePosition: Int = 0,
  labels: [String] = ["linux"],
  trackerHost: String = "tracker.example.org",
  trackerError: Bool = false,
  fileStats: [TorrentFileStat] = []
) -> Torrent {
  let tracker = TrackerStat(
    id: id * 10,
    announce: "https://\(trackerHost)/announce?passkey=supersecretkey123",
    lastAnnounceSucceeded: !trackerError,
    lastAnnounceResult: trackerError
      ? "Error at https://\(trackerHost)/announce?passkey=supersecretkey123"
      : "Success",
    hasAnnounced: true
  )
  return Torrent(
    id: TorrentID("t\(id)"),
    transmissionID: id,
    name: name,
    status: status,
    percentDone: status == .download ? 0.5 : 1.0,
    totalSize: 1_000_000,
    leftUntilDone: status == .download ? 500_000 : 0,
    rateDownload: rateDownload,
    rateUpload: rateUpload,
    uploadRatio: uploadRatio,
    uploadedEver: 500_000,
    downloadedEver: 1_000_000,
    eta: eta,
    error: trackerError ? 2 : 0,
    errorString: trackerError
      ? "Tracker failure passkey=supersecretkey123" : "",
    downloadDir: "/downloads",
    addedDate: TimeInterval(1_700_000_000 + id),
    trackerStats: [tracker],
    fileStats: fileStats,
    labels: labels,
    queuePosition: queuePosition
  )
}

@Suite("Wave 1 Performance & Optimistic UX Tests")
struct Wave1PerformanceAndOptimisticUXTests {

  @Test("TorrentDeltaMerger returns didChange == false on empty and no-op deltas")
  func deltaMergerZeroChurn() {
    let t1 = makeSampleTorrent(id: 1, name: "Alpha")
    let t2 = makeSampleTorrent(id: 2, name: "Beta")

    let empty = TorrentDeltaMerger.mergeWithDiff(current: [t1, t2], updated: [], removedIDs: [])
    #expect(!empty.didChange)
    #expect(empty.torrents == [t1, t2])
    #expect(empty.changedTorrents.isEmpty)
    #expect(empty.actuallyRemovedIDs.isEmpty)

    let identical = TorrentDeltaMerger.mergeWithDiff(
      current: [t1, t2],
      updated: [t1],
      removedIDs: [TorrentID("t999")]
    )
    #expect(!identical.didChange)
    #expect(identical.torrents == [t1, t2])

    let t1Modified = makeSampleTorrent(id: 1, name: "Alpha", rateUpload: 4096)
    let modified = TorrentDeltaMerger.mergeWithDiff(
      current: [t1, t2],
      updated: [t1Modified],
      removedIDs: [TorrentID("t2")]
    )
    #expect(modified.didChange)
    #expect(modified.torrents == [t1Modified])
    #expect(modified.changedTorrents == [t1Modified])
    #expect(modified.actuallyRemovedIDs == [TorrentID("t2")])
  }

  @Test(
    "NotificationEventTracker.processTorrentDelta handles idle, completion, and redacted errors")
  func notificationTrackerIncrementalDelta() {
    var tracker = NotificationEventTracker()
    let settings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )

    let downloading = makeSampleTorrent(id: 1, name: "Debian", status: .download)
    let baseline = tracker.processTorrentSnapshot(
      [downloading],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(baseline.isEmpty)
    #expect(tracker.hasBaseline)

    let emptyDelta = tracker.processTorrentDelta(
      updated: [],
      removedIDs: [],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(emptyDelta.isEmpty)

    let completedWithError = makeSampleTorrent(
      id: 1,
      name: "Debian",
      status: .seed,
      trackerError: true
    )
    let events = tracker.processTorrentDelta(
      updated: [completedWithError],
      removedIDs: [],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(events.count == 2)
    #expect(events.contains(where: { $0.category == .downloadCompleted }))
    let errorEvent = events.first(where: { $0.category == .trackerError })
    #expect(errorEvent != nil)
    #expect(errorEvent?.body.contains("passkey=REDACTED") == true)
    #expect(errorEvent?.body.contains("supersecretkey123") == false)
  }

  @MainActor
  @Test("Idle delta polling triggers zero @Observable invalidations and keeps isRefreshing false")
  func idleDeltaZeroObservableInvalidations() async throws {
    let torrentsJSON = """
      [{
        "id":1,"name":"Alpha","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
        "rateDownload":0,"rateUpload":100,"uploadRatio":2.5,"uploadedEver":2500,
        "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
        "addedDate":1700000000,"trackerStats":[],"labels":["linux"],"secondsSeeding":100000
      }]
      """
    let transport = Wave1MockTransport(torrentsJSON: torrentsJSON)
    let profile = ServerProfile.defaultLocal
    let currentNow = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { currentNow.value }
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(!state.isRefreshing)
    #expect(state.torrents.count == 1)

    // Advance 1.5s (< 60s relative date threshold) and perform an idle background delta poll.
    currentNow.value = currentNow.value.addingTimeInterval(1.5)
    let invalidationCount = LockedBox(0)
    withObservationTracking {
      _ = state.torrents
      _ = state.sessionStats
      _ = state.sessionConfig
      _ = state.connectionState
      _ = state.isRefreshing
      _ = state.currentBackoffDelay
      _ = state.lastUpdatedAt
      _ = state.protectedTorrentCount
    } onChange: {
      invalidationCount.value += 1
    }

    await state.refresh(forceSessionFetch: false, isManual: false)
    #expect(invalidationCount.value == 0)
    #expect(!state.isRefreshing)
  }

  @MainActor
  @Test("Incremental H&R delta updates match full rebuild counts")
  func incrementalHitAndRunUpdatesOnDelta() async throws {
    let initialJSON = """
      [{
        "id":1,"name":"Protected","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
        "rateDownload":0,"rateUpload":10,"uploadRatio":0.2,"uploadedEver":200,
        "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
        "addedDate":1700000000,"trackerStats":[],"labels":[],"secondsSeeding":60,"isPrivate":true
      }]
      """
    let transport = Wave1MockTransport(torrentsJSON: initialJSON)
    let profile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.protectedTorrentCount == 1)

    // Delta adds second protected torrent and satisfies ratio on torrent 1.
    let deltaJSON = """
      [
        {
          "id":1,"name":"Protected","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":10,"uploadRatio":1.5,"uploadedEver":1500,
          "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000000,"trackerStats":[],"labels":[],"secondsSeeding":60,"isPrivate":true
        },
        {
          "id":2,"name":"NewProtected","status":6,"percentDone":1.0,
          "totalSize":1000,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":10,"uploadRatio":0.1,"uploadedEver":100,
          "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000001,"trackerStats":[],"labels":[],"secondsSeeding":30,"isPrivate":true
        }
      ]
      """
    transport.setDeltaResponse(torrentsJSON: deltaJSON, removedIDs: [])
    transport.setTorrentCount(2)
    await state.refresh(forceSessionFetch: false)
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    #expect(state.protectedTorrentCount == 1)
    if let t1 = state.torrent(withID: id1), let t2 = state.torrent(withID: id2) {
      #expect(!state.hitAndRunEvaluation(for: t1).isProtected)
      #expect(state.hitAndRunEvaluation(for: t2).isProtected)
    } else {
      Issue.record("Expected both torrents in O(1) lookup index")
    }

    // Delta removes torrent 2.
    transport.setDeltaResponse(torrentsJSON: "[]", removedIDs: [2])
    transport.setTorrentCount(1)
    await state.refresh(forceSessionFetch: false)
    #expect(state.protectedTorrentCount == 0)
    #expect(state.torrent(withID: id2) == nil)
  }

  @MainActor
  @Test("Derived collections cache across selection changes and invalidate only when inputs change")
  func derivedCollectionCaching() throws {
    let profile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: Wave1MockTransport(),
      userDefaults: defaults,
      autoStartPolling: false
    )

    let t1 = makeSampleTorrent(id: 1, name: "Alpha", status: .download, labels: ["linux"])
    let t2 = makeSampleTorrent(id: 2, name: "Beta", status: .seed, labels: ["macos"])
    let t3 = makeSampleTorrent(id: 3, name: "Gamma", status: .stopped, trackerError: true)
    state.torrents = [t1, t2, t3]

    // Multiple reads compute each cache once.
    _ = state.filteredTorrents
    _ = state.filteredTorrents
    _ = state.selectedTorrents
    _ = state.trackerGroups
    _ = state.labelGroups
    _ = state.knownLabels
    _ = state.count(for: .downloading)
    _ = state.count(for: .seeding)
    _ = state.count(for: .paused)
    _ = state.errorCount
    _ = state.activeCount

    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)
    #expect(state.derivedSummaryRecomputeCountForTesting == 1)
    #expect(state.torrent(withID: id2)?.name == "Beta")

    // Selection changes must NOT invalidate filteredTorrents or derivedSummary.
    state.selectedTorrentIDs = [id1]
    _ = state.selectedTorrents
    state.selectedTorrentIDs = [id1, id2]
    _ = state.selectedTorrents
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)
    #expect(state.derivedSummaryRecomputeCountForTesting == 1)

    // Changing searchQuery invalidates filteredTorrents while preserving hidden selection IDs.
    state.searchQuery = "Beta"
    #expect(state.filteredTorrents.map(\.id) == [id2])
    #expect(state.selectedTorrentIDs == [id1, id2])
    #expect(state.selectedTorrents.map(\.id) == [id2])
    #expect(state.filteredTorrentsRecomputeCountForTesting == 2)
    #expect(state.derivedSummaryRecomputeCountForTesting == 1)
  }

  @Test("TransmissionRPCClient single-pass decode handles out-of-order errors and payloads")
  func singlePassRPCDecode() async throws {
    let transport = Wave1MockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    // Non-success result appearing AFTER mismatched/empty arguments must still throw .rpcError.
    transport.setCustomRawResponse(
      method: "session-get",
      json: #"{"arguments":{"unexpected":123},"result":"duplicate torrent"}"#
    )
    do {
      _ = try await client.getSession()
      Issue.record("Expected TransmissionRPCError.rpcError")
    } catch let error as TransmissionRPCError {
      #expect(error == .rpcError(result: "duplicate torrent"))
    }

    // Success with missing arguments on EmptyResponse RPC succeeds.
    transport.setCustomRawResponse(method: "torrent-stop", json: #"{"result":"success"}"#)
    try await client.stopTorrents(ids: [.fallback(transmissionID: 1)])

    // Success with missing arguments on typed response throws decodingError.
    transport.setCustomRawResponse(method: "session-get", json: #"{"result":"success"}"#)
    do {
      _ = try await client.getSession()
      Issue.record("Expected TransmissionRPCError.decodingError")
    } catch let error as TransmissionRPCError {
      if case .decodingError = error {
        // Expected
      } else {
        Issue.record("Expected decodingError, got \(error)")
      }
    }
  }

  @MainActor
  @Test("Inspector caches static files across ticks and retries empty magnet files")
  func inspectorStaticFilesCaching() async throws {
    let torrentsJSON = """
      [
        {
          "id":1,"name":"Packed","status":4,"percentDone":0.5,"totalSize":1000,"leftUntilDone":500,
          "rateDownload":100,"rateUpload":0,"uploadRatio":0.0,"uploadedEver":0,
          "downloadedEver":500,"eta":10,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000000,"trackerStats":[],"labels":[]
        },
        {
          "id":2,"name":"Magnet","status":4,"percentDone":0.0,"totalSize":0,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":0,"uploadRatio":0.0,"uploadedEver":0,
          "downloadedEver":0,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000001,"trackerStats":[],"labels":[]
        }
      ]
      """
    let transport = Wave1MockTransport(torrentsJSON: torrentsJSON)
    transport.setInspectorDetails(
      filesJSON: #"[{"name":"iso/ubuntu.iso","length":1000,"bytesCompleted":500}]"#,
      fileStatsJSON: #"[{"bytesCompleted":500,"wanted":true,"priority":0}]"#
    )
    let profile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    state.selectedTorrentID = id1
    transport.resetRequests()

    await state.refreshSelectedTorrentInspectorDetails()
    let firstCall = transport.requests.first(where: { $0.method == "torrent-get" })
    #expect(firstCall?.fields.contains("files") == true)
    #expect(firstCall?.fields.contains("fileStats") == true)
    #expect(state.selectedTorrentFiles.count == 1)

    // Second tick for same torrent omits "files" while keeping cached entries.
    transport.resetRequests()
    await state.refreshSelectedTorrentInspectorDetails()
    let secondCall = transport.requests.first(where: { $0.method == "torrent-get" })
    #expect(secondCall?.fields.contains("files") == false)
    #expect(secondCall?.fields.contains("fileStats") == true)
    #expect(state.selectedTorrent?.fileEntries.count == 1)

    // Magnet torrent with empty files keeps requesting "files".
    transport.setInspectorDetails(filesJSON: "[]", fileStatsJSON: "[]")
    state.selectedTorrentID = id2
    transport.resetRequests()
    await state.refreshSelectedTorrentInspectorDetails()
    await state.refreshSelectedTorrentInspectorDetails()
    let magnetCalls = transport.requests.filter { $0.method == "torrent-get" }
    #expect(magnetCalls.count == 2)
    #expect(magnetCalls.allSatisfy { $0.fields.contains("files") })
  }

  @MainActor
  @Test(
    "Optimistic pause deduplicates in-flight calls, survives stale poll, and rolls back on error")
  func optimisticPauseDeduplicationAndRollback() async throws {
    let torrentsJSON = """
      [{
        "id":1,"name":"SeedingItem","status":6,"percentDone":1.0,"totalSize":1000,
        "leftUntilDone":0,"rateDownload":0,"rateUpload":512,"uploadRatio":2.0,"uploadedEver":2000,
        "downloadedEver":1000,"eta":42,"error":0,"errorString":"","downloadDir":"/downloads",
        "addedDate":1700000000,"trackerStats":[],"labels":[],"secondsSeeding":50000
      }]
      """
    let transport = Wave1MockTransport(torrentsJSON: torrentsJSON)
    let profile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let id1 = TorrentID.fallback(transmissionID: 1)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    guard let running = state.torrent(withID: id1) else {
      Issue.record("Missing torrent 1")
      return
    }

    // Gate torrent-stop mid-flight and fail it once.
    transport.resetRequests()
    transport.enableGate(for: "torrent-stop")
    transport.setFailOnceMethods(["torrent-stop"])

    let firstTask = Task { @MainActor in
      await state.pauseTorrents([running], bypassHitAndRunConfirmation: true)
    }
    await transport.waitUntilStarted(method: "torrent-stop")

    // Optimistic state is applied immediately before RPC completes.
    #expect(state.torrent(withID: id1)?.status == .stopped)
    #expect(state.torrent(withID: id1)?.rateUpload == 0)
    #expect(state.torrent(withID: id1)?.eta == -1)
    #expect(state.isActionInFlight(for: id1))

    // Concurrent duplicate pause call is deduplicated.
    await state.pauseTorrents([running], bypassHitAndRunConfirmation: true)
    #expect(transport.requests.filter { $0.method == "torrent-stop" }.count == 1)

    // Stale background poll while in flight must NOT overwrite optimistic .stopped status.
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrent(withID: id1)?.status == .stopped)

    // Release gate -> simulated RPC failure -> clean rollback.
    transport.releaseGate(for: "torrent-stop")
    await firstTask.value

    #expect(!state.isActionInFlight(for: id1))
    #expect(state.torrent(withID: id1)?.status == .seed)
    #expect(state.torrent(withID: id1)?.rateUpload == 512)
    #expect(state.torrent(withID: id1)?.eta == 42)
    #expect(state.actionNotice?.style == .error)
  }

  @MainActor
  @Test("H&R confirmation guardrail runs before optimistic pause mutation")
  func hitAndRunConfirmationBeforeOptimisticPause() async throws {
    let torrentsJSON = """
      [{
        "id":1,"name":"ProtectedItem","status":6,"percentDone":1.0,"totalSize":1000,
        "leftUntilDone":0,"rateDownload":0,"rateUpload":512,"uploadRatio":0.1,"uploadedEver":100,
        "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
        "addedDate":1700000000,"trackerStats":[],"labels":[],"secondsSeeding":60,"isPrivate":true
      }]
      """
    let transport = Wave1MockTransport(torrentsJSON: torrentsJSON)
    let profile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.hitAndRunPolicy.confirmBeforePausingProtected = true

    let id1 = TorrentID.fallback(transmissionID: 1)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    guard let protected = state.torrent(withID: id1) else {
      Issue.record("Missing torrent 1")
      return
    }

    await state.pauseTorrents([protected], bypassHitAndRunConfirmation: false)
    #expect(state.pendingPauseConfirmation != nil)
    #expect(state.torrent(withID: id1)?.status == .seed)
    #expect(!state.isActionInFlight(for: id1))
  }

  @MainActor
  @Test("Optimistic file wanted/priority, bandwidth, queue, and profile-switch epoch safety")
  func optimisticFileBandwidthQueueAndProfileSwitch() async throws {
    let torrentsJSON = """
      [
        {
          "id":1,"name":"One","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":100,"uploadRatio":2.0,"uploadedEver":2000,
          "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000000,"trackerStats":[],"labels":[],"queuePosition":0
        },
        {
          "id":2,"name":"Two","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":100,"uploadRatio":2.0,"uploadedEver":2000,
          "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000001,"trackerStats":[],"labels":[],"queuePosition":1
        }
      ]
      """
    let transport = Wave1MockTransport(torrentsJSON: torrentsJSON)
    transport.setInspectorDetails(
      filesJSON: """
        [{"name":"a.bin","length":500,"bytesCompleted":500},
         {"name":"b.bin","length":500,"bytesCompleted":500}]
        """,
      fileStatsJSON: """
        [{"bytesCompleted":500,"wanted":true,"priority":0},
         {"bytesCompleted":500,"wanted":true,"priority":0}]
        """
    )
    let p1 = ServerProfile.defaultLocal
    let p2 = ServerProfile(name: "Remote", host: "10.0.0.2", port: 9091)
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [p1, p2],
      selectedProfileID: p1.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    state.selectedTorrentID = id1
    await state.refreshSelectedTorrentInspectorDetails()

    // Invalid bandwidth update rejects upfront without mutating state or sending RPC.
    transport.resetRequests()
    if let t1 = state.torrent(withID: id1) {
      await state.updateTorrentBandwidth(
        for: [t1],
        update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: 0)
      )
      #expect(transport.requests.filter { $0.method == "torrent-set" }.isEmpty)
      #expect(state.actionNotice?.style == .error)
    }

    // Bandwidth priority optimistic update + error rollback.
    if let t1 = state.torrent(withID: id1) {
      transport.enableGate(for: "torrent-set")
      transport.setFailOnceMethods(["torrent-set"])
      let bwTask = Task { @MainActor in
        await state.setBandwidthPriority(.high, for: [t1])
      }
      await transport.waitUntilStarted(method: "torrent-set")
      #expect(state.torrent(withID: id1)?.bandwidthPriority == .high)
      transport.releaseGate(for: "torrent-set")
      await bwTask.value
      #expect(state.torrent(withID: id1)?.bandwidthPriority == .normal)
    }

    // Queue reorder optimistic update + error rollback.
    state.sortOption = .queuePosition
    state.sortAscending = true
    if let t2 = state.torrent(withID: id2) {
      transport.enableGate(for: "queue-move-top")
      transport.setFailOnceMethods(["queue-move-top"])
      let queueTask = Task { @MainActor in
        await state.moveTorrentsInQueue([t2], action: .moveToTop)
      }
      await transport.waitUntilStarted(method: "queue-move-top")
      #expect(state.filteredTorrents.map(\.id) == [id2, id1])
      transport.releaseGate(for: "queue-move-top")
      await queueTask.value
      #expect(state.filteredTorrents.map(\.id) == [id1, id2])
    }

    // File wanted per-index rollback without clobbering sibling index 1.
    transport.enableGate(for: "torrent-set")
    let fileTask = Task { @MainActor in
      await state.setFilesWanted(torrentID: id1, fileIndices: [0], wanted: false)
    }
    await transport.waitUntilStarted(method: "torrent-set")
    #expect(state.selectedTorrentFileStats[0].wanted == false)
    // Sibling index 1 proceeds independently and succeeds.
    await state.setFilesWanted(torrentID: id1, fileIndices: [1], wanted: false)
    #expect(state.selectedTorrentFileStats[1].wanted == false)
    // Fail index 0 when it wakes from the gate.
    transport.setFailOnceMethods(["torrent-set"])
    transport.releaseGate(for: "torrent-set")
    await fileTask.value
    #expect(state.selectedTorrentFileStats[0].wanted == true)
    #expect(state.selectedTorrentFileStats[1].wanted == false)

    // Profile switch mid-flight clears in-flight state and prevents stale rollback.
    if let t1 = state.torrent(withID: id1) {
      transport.enableGate(for: "torrent-stop")
      transport.setFailOnceMethods(["torrent-stop"])
      let pauseTask = Task { @MainActor in
        await state.pauseTorrents([t1], bypassHitAndRunConfirmation: true)
      }
      await transport.waitUntilStarted(method: "torrent-stop")
      #expect(state.isActionInFlight(for: id1))
      state.selectProfile(p2.id)
      #expect(!state.isActionInFlight(for: id1))
      transport.releaseGate(for: "torrent-stop")
      await pauseTask.value
      #expect(state.selectedProfileID == p2.id)
      #expect(!state.isActionInFlight(for: id1))
    }
  }

  @MainActor
  @Test("Start/pause-all and queue-reorder lock against concurrent overlapping actions")
  func startStopAllAndQueueReorderMutualExclusion() async throws {
    let torrentsJSON = """
      [
        {
          "id":1,"name":"One","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":100,"uploadRatio":2.0,"uploadedEver":2000,
          "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000000,"trackerStats":[],"labels":[],"queuePosition":0
        },
        {
          "id":2,"name":"Two","status":6,"percentDone":1.0,"totalSize":1000,"leftUntilDone":0,
          "rateDownload":0,"rateUpload":100,"uploadRatio":2.0,"uploadedEver":2000,
          "downloadedEver":1000,"eta":-1,"error":0,"errorString":"","downloadDir":"/downloads",
          "addedDate":1700000001,"trackerStats":[],"labels":[],"queuePosition":1
        }
      ]
      """
    let transport = Wave1MockTransport(torrentsJSON: torrentsJSON)
    let profile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeWave1Defaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    guard let t1 = state.torrent(withID: id1), let t2 = state.torrent(withID: id2) else {
      Issue.record("Missing torrents")
      return
    }

    // 1. In-flight pauseTorrents blocks startAllTorrents.
    transport.resetRequests()
    transport.enableGate(for: "torrent-stop")
    let pauseTask = Task { @MainActor in
      await state.pauseTorrents([t1], bypassHitAndRunConfirmation: true)
    }
    await transport.waitUntilStarted(method: "torrent-stop")
    await state.startAllTorrents()
    #expect(transport.requests.filter { $0.method == "torrent-start" }.isEmpty)
    transport.releaseGate(for: "torrent-stop")
    await pauseTask.value

    // 2. In-flight startAllTorrents blocks pauseTorrents.
    transport.resetRequests()
    transport.enableGate(for: "torrent-start")
    let startAllTask = Task { @MainActor in
      await state.startAllTorrents()
    }
    await transport.waitUntilStarted(method: "torrent-start")
    await state.pauseTorrents([t2], bypassHitAndRunConfirmation: true)
    #expect(transport.requests.filter { $0.method == "torrent-stop" }.isEmpty)
    transport.releaseGate(for: "torrent-start")
    await startAllTask.value

    // 3. In-flight moveTorrentsInQueue locks all shifted torrents and blocks concurrent reorder.
    transport.resetRequests()
    transport.enableGate(for: "queue-move-top")
    let queueTask = Task { @MainActor in
      await state.moveTorrentsInQueue([t2], action: .moveToTop)
    }
    await transport.waitUntilStarted(method: "queue-move-top")
    #expect(state.isActionInFlight(for: id1))
    #expect(state.isActionInFlight(for: id2))
    await state.moveTorrentsInQueue([t1], action: .moveToTop)
    #expect(transport.requests.filter { $0.method == "queue-move-top" }.count == 1)
    transport.releaseGate(for: "queue-move-top")
    await queueTask.value
  }
}
