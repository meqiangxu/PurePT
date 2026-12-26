import Foundation
import PurePTCore
import Testing

@testable import PurePT

extension AppState {
  func handleWatchFolderDiscovered(_ urls: [URL]) async {
    let files = urls.map(\.standardizedFileURL).compactMap {
      url -> WatchFolderMonitor.ScannedTorrentFile? in
      guard let signature = WatchFolderMonitor.statRegularFileSignature(at: url) else { return nil }
      return .init(url: url, path: url.path, signature: signature)
    }
    await handleWatchFolderDiscovered(files: files)
  }
}

private final class ControlledClock: @unchecked Sendable {
  private let lock = NSLock()
  private var currentDate: Date

  init(_ date: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
    self.currentDate = date
  }

  func now() -> Date {
    lock.withLock { currentDate }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock {
      currentDate = currentDate.addingTimeInterval(seconds)
    }
  }
}

private final class RecordingNotificationDeliverer: UserNotificationDelivering, @unchecked Sendable
{
  private let lock = NSLock()
  private var deliveredPayloads: [AppNotificationPayload] = []

  var delivered: [AppNotificationPayload] {
    lock.withLock { deliveredPayloads }
  }

  func authorizationStatus() async -> NotificationAuthorizationState {
    .authorized
  }

  func requestAuthorization() async throws -> Bool {
    true
  }

  func deliver(_ payload: AppNotificationPayload) async throws {
    lock.withLock {
      deliveredPayloads.append(payload)
    }
  }
}

private final class ConcurrencyMockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let host: String
    let port: Int
    let method: String
    let ids: [Int]?
    let idsString: String?
    let fields: [String]
    let argumentsJSON: String
  }

  struct ServerDataset: Sendable {
    var sessionID: String = "sess-1"
    var torrentsJSON: String = "[]"
    var deltaTorrentsJSON: String = "[]"
    var deltaRemovedIDs: [Int] = []
    var useCustomDelta: Bool = false
    var onFullResponse: (@MainActor @Sendable () async -> Void)?
    var torrentCount: Int = 0
    var rpcVersion: Int = 17
    var dhtEnabled: Bool = false
    var pexEnabled: Bool = false
    var lpdEnabled: Bool = false
    var speedLimitDown: Int = 5000
    var speedLimitUp: Int = 2000
    var inspectorFilesJSON: String = "[]"
    var inspectorFileStatsJSON: String = "[]"
    var inspectorPeersJSON: String = "[]"
    var inspectorPiecesBase64: String?
    var inspectorPieceCount: Int = 0
    var inspectorPieceSize: Int64 = 0
    var inspectorHashString: String?
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var datasetsByHost: [String: ServerDataset] = [:]
  private var gatesByKey: [String: BoundedRequestGate] = [:]
  private var simulatedErrorByKey: [String: Error] = [:]
  private var failOnceMethods: Set<String> = []
  private var rotations: [String: (sessionID: String, fullListingOnly: Bool)] = [:]

  init(datasetsByHost: [String: ServerDataset] = [:]) {
    self.datasetsByHost = datasetsByHost
  }

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  func resetCalls() {
    lock.withLock { calls.removeAll() }
  }

  func updateDataset(for host: String, _ mutate: (inout ServerDataset) -> Void) {
    lock.withLock {
      var dataset = datasetsByHost[host] ?? ServerDataset()
      mutate(&dataset)
      datasetsByHost[host] = dataset
    }
  }

  func setGate(_ gate: BoundedRequestGate?, forKey key: String) {
    lock.withLock {
      gatesByKey[key] = gate
    }
  }

  func setSimulatedError(_ error: Error?, forKey key: String) {
    lock.withLock {
      simulatedErrorByKey[key] = error
    }
  }

  func triggerSessionRotation(
    for host: String, nextSessionID: String, fullListingOnly: Bool = false
  ) {
    lock.withLock {
      rotations[host] = (nextSessionID, fullListingOnly)
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let host = request.url?.host ?? "127.0.0.1"
    let port = request.url?.port ?? 9091
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]
    let fields = arguments["fields"] as? [String] ?? []
    let ids = arguments["ids"] as? [Int]
    let idsString = arguments["ids"] as? String
    let argsData = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
    let argsJSON = String(data: argsData, encoding: .utf8) ?? "{}"

    let (gate, simulatedError) = lock.withLock { () -> (BoundedRequestGate?, Error?) in
      calls.append(
        RecordedCall(
          host: host,
          port: port,
          method: method,
          ids: ids,
          idsString: idsString,
          fields: fields,
          argumentsJSON: argsJSON
        )
      )
      let hostMethodKey = "\(host):\(method)"
      let resolvedGate = gatesByKey[hostMethodKey] ?? gatesByKey[method]
      let resolvedError = simulatedErrorByKey[hostMethodKey] ?? simulatedErrorByKey[method]
      return (resolvedGate, resolvedError)
    }

    if let gate {
      await gate.enterAndWaitIgnoringCancellation()
    }
    try Task.checkCancellation()

    if let simulatedError {
      throw simulatedError
    }

    let sentSessionID = request.value(forHTTPHeaderField: "X-Transmission-Session-Id")
    var onFullResponse: (@MainActor @Sendable () async -> Void)?
    let responseTuple: (Int, String, [String: String]?) = lock.withLock {
      var dataset = datasetsByHost[host] ?? ServerDataset()
      let isFullListing = method == "torrent-get" && ids == nil && idsString == nil
      if let rotation = rotations[host], !rotation.fullListingOnly || isFullListing {
        rotations[host] = nil
        let rotated = rotation.sessionID
        dataset.sessionID = rotated
        datasetsByHost[host] = dataset
        return (409, "", ["X-Transmission-Session-Id": rotated])
      }
      if sentSessionID != dataset.sessionID {
        return (409, "", ["X-Transmission-Session-Id": dataset.sessionID])
      }

      if failOnceMethods.remove(method) != nil {
        return (200, #"{"result":"simulated failure"}"#, nil)
      }

      switch method {
      case "session-get":
        let json = """
          {
            "result": "success",
            "arguments": {
              "version": "4.0.6",
              "rpc-version": \(dataset.rpcVersion),
              "download-dir": "/downloads",
              "dht-enabled": \(dataset.dhtEnabled),
              "pex-enabled": \(dataset.pexEnabled),
              "lpd-enabled": \(dataset.lpdEnabled),
              "peer-port": 51413,
              "speed-limit-down-enabled": false,
              "speed-limit-down": \(dataset.speedLimitDown),
              "speed-limit-up-enabled": false,
              "speed-limit-up": \(dataset.speedLimitUp)
            }
          }
          """
        return (200, json, nil)

      case "session-set":
        if let dht = arguments["dht-enabled"] as? Bool { dataset.dhtEnabled = dht }
        if let pex = arguments["pex-enabled"] as? Bool { dataset.pexEnabled = pex }
        if let lpd = arguments["lpd-enabled"] as? Bool { dataset.lpdEnabled = lpd }
        if let down = arguments["speed-limit-down"] as? Int { dataset.speedLimitDown = down }
        if let up = arguments["speed-limit-up"] as? Int { dataset.speedLimitUp = up }
        datasetsByHost[host] = dataset
        return (200, #"{"result":"success","arguments":{}}"#, nil)

      case "session-stats":
        let json = """
          {
            "result": "success",
            "arguments": {
              "activeTorrentCount": \(dataset.torrentCount),
              "downloadSpeed": 1024,
              "pausedTorrentCount": 0,
              "torrentCount": \(dataset.torrentCount),
              "uploadSpeed": 2048
            }
          }
          """
        return (200, json, nil)

      case "torrent-get":
        if idsString == "recently-active" {
          if dataset.useCustomDelta {
            let removed = dataset.deltaRemovedIDs.map(String.init).joined(separator: ",")
            let json = """
              {
                "result": "success",
                "arguments": {"torrents": \(dataset.deltaTorrentsJSON), "removed": [\(removed)]}
              }
              """
            return (200, json, nil)
          }
          return (200, #"{"result":"success","arguments":{"torrents":[],"removed":[]}}"#, nil)
        }
        if let ids, ids.count == 1,
          let parsed = try? JSONSerialization.jsonObject(
            with: Data(dataset.torrentsJSON.utf8)
          ) as? [[String: Any]],
          var target = parsed.first(where: { ($0["id"] as? Int) == ids[0] })
        {
          if let hashOverride = dataset.inspectorHashString {
            target["hashString"] = hashOverride
          }
          if fields.contains("files"),
            let filesObj = try? JSONSerialization.jsonObject(
              with: Data(dataset.inspectorFilesJSON.utf8)
            )
          {
            target["files"] = filesObj
          }
          if fields.contains("fileStats"),
            let statsObj = try? JSONSerialization.jsonObject(
              with: Data(dataset.inspectorFileStatsJSON.utf8)
            )
          {
            target["fileStats"] = statsObj
          }
          if fields.contains("peers"),
            let peersObj = try? JSONSerialization.jsonObject(
              with: Data(dataset.inspectorPeersJSON.utf8)
            )
          {
            target["peers"] = peersObj
          }
          if fields.contains("pieces"), let piecesBase64 = dataset.inspectorPiecesBase64 {
            target["pieces"] = piecesBase64
            target["pieceCount"] = dataset.inspectorPieceCount
            target["pieceSize"] = dataset.inspectorPieceSize
          }
          if let encodedData = try? JSONSerialization.data(withJSONObject: [target]),
            let encoded = String(data: encodedData, encoding: .utf8)
          {
            return (200, #"{"result":"success","arguments":{"torrents":\#(encoded)}}"#, nil)
          }
        }
        if isFullListing {
          onFullResponse = dataset.onFullResponse
        }
        return (
          200,
          #"{"result":"success","arguments":{"torrents":\#(dataset.torrentsJSON)}}"#,
          nil
        )

      case "torrent-add":
        let json = """
          {
            "result": "success",
            "arguments": {
              "torrent-added": {"id": 42, "name": "Added.ISO", "hashString": "hash-added-42"}
            }
          }
          """
        return (200, json, nil)

      default:
        return (200, #"{"result":"success","arguments":{}}"#, nil)
      }
    }

    guard let fallbackURL = URL(string: "http://\(host):\(port)/transmission/rpc"),
      let response = HTTPURLResponse(
        url: request.url ?? fallbackURL,
        statusCode: responseTuple.0,
        httpVersion: "HTTP/1.1",
        headerFields: responseTuple.2
      )
    else {
      throw URLError(.badServerResponse)
    }
    // Let a newer refresh run only after the older response is immutable and the lock is free.
    await onFullResponse?()
    return (Data(responseTuple.1.utf8), response)
  }
}

private func makeConcurrencyDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
  try TestUserDefaults.makeIsolated(scope: "concurrency")
}

private func makeTorrentJSON(
  id: Int,
  name: String,
  hashString: String,
  status: Int = 6,
  percentDone: Double = 1.0,
  leftUntilDone: Int64 = 0,
  downloadedEver: Int64 = 1_000,
  rateDownload: Int64 = 0,
  rateUpload: Int64 = 100,
  labels: [String] = []
) -> String {
  let encodedLabels = labels.map { "\"\($0)\"" }.joined(separator: ",")
  return """
    {
      "id": \(id),
      "name": "\(name)",
      "status": \(status),
      "percentDone": \(percentDone),
      "totalSize": 1000,
      "leftUntilDone": \(leftUntilDone),
      "rateDownload": \(rateDownload),
      "rateUpload": \(rateUpload),
      "uploadRatio": 1.0,
      "uploadedEver": 1000,
      "downloadedEver": \(downloadedEver),
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1760000000,
      "trackerStats": [],
      "labels": [\(encodedLabels)],
      "hashString": "\(hashString)",
      "pieceCount": 8,
      "pieceSize": 16384
    }
    """
}

private func makeTorrentModel(
  id: Int,
  name: String,
  hashString: String,
  status: TorrentStatus = .seed,
  leftUntilDone: Int64 = 0,
  downloadedEver: Int64 = 1_000,
  rateDownload: Int64 = 0,
  rateUpload: Int64 = 100,
  error: Int = 0,
  errorString: String = ""
) -> Torrent {
  let canonicalID =
    hashString.isEmpty ? TorrentID.fallback(transmissionID: id) : TorrentID(hashString)
  return Torrent(
    id: canonicalID,
    transmissionID: id,
    name: name,
    status: status,
    percentDone: leftUntilDone == 0 ? 1.0 : 0.5,
    totalSize: 1_000,
    leftUntilDone: leftUntilDone,
    rateDownload: rateDownload,
    rateUpload: rateUpload,
    uploadRatio: 1.0,
    uploadedEver: 1_000,
    downloadedEver: downloadedEver,
    eta: -1,
    error: error,
    errorString: errorString,
    downloadDir: "/downloads",
    addedDate: 1_760_000_000,
    hashString: hashString,
    doneDate: leftUntilDone == 0 ? 1_760_000_010 : 0
  )
}

@Suite("AppState Concurrency, Profile Switch, and Delta Resync Tests")
@MainActor
struct AppStateConcurrencyAndDeltaResyncTests {

  @Test("Profile switch cancels pollingTask, syncs client before polling, and drops late replies")
  func profileSwitchPollingRaceAndLateResponse() async throws {
    let torrentA = makeTorrentJSON(id: 1, name: "ServerA.ISO", hashString: "hash-a")
    let torrentB = makeTorrentJSON(id: 9, name: "ServerB.ISO", hashString: "hash-b")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "server-a.local": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-a",
          torrentsJSON: "[\(torrentA)]",
          torrentCount: 1,
          speedLimitDown: 1111
        ),
        "server-b.local": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-b",
          torrentsJSON: "[\(torrentB)]",
          torrentCount: 1,
          speedLimitDown: 2222
        ),
      ]
    )

    let profileA = ServerProfile(name: "Server A", host: "server-a.local", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "server-b.local", port: 9092)
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }

    let gateA = BoundedRequestGate(operation: "server-a.local:torrent-get")
    transport.setGate(gateA, forKey: "server-a.local:torrent-get")

    state.startPolling()
    try await waitForRequests(gateA)

    // Switch to Server B while Server A's pollingTask torrent-get is suspended.
    state.selectProfile(profileB.id)
    #expect(state.torrents.isEmpty)

    // Wait for Server B's full sync to complete cleanly while Server A is still parked.
    for _ in 0..<40 where state.torrents.map(\.name) != ["ServerB.ISO"] {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state.torrents.map(\.name) == ["ServerB.ISO"])
    #expect(state.sessionConfig?.speedLimitDown == 2222)

    // Release Server A's late response and ensure it cannot overwrite Server B.
    let callsBeforeRelease = transport.recordedCalls.count
    await gateA.release()
    try? await Task.sleep(nanoseconds: 30_000_000)

    #expect(state.selectedProfileID == profileB.id)
    #expect(state.torrents.map(\.name) == ["ServerB.ISO"])
    #expect(state.sessionConfig?.speedLimitDown == 2222)
    let postSwitchCalls = transport.recordedCalls.dropFirst(callsBeforeRelease)
    #expect(postSwitchCalls.allSatisfy { $0.host == "server-b.local" })
  }

  @Test("Active updateProfile endpoint edit clears stale UI state and discards in-flight details")
  func activeProfileEndpointEditClearsState() async throws {
    let t1 = makeTorrentJSON(id: 1, name: "OldServer.ISO", hashString: "hash-old")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "old.local": ConcurrencyMockTransport.ServerDataset(
          torrentsJSON: "[\(t1)]",
          torrentCount: 1,
          inspectorFilesJSON: #"[{"name":"movie.mkv","length":1000,"bytesCompleted":1000}]"#,
          inspectorFileStatsJSON: #"[{"bytesCompleted":1000,"wanted":true,"priority":0}]"#,
          inspectorPeersJSON: #"[{"address":"10.0.0.5","port":51413,"clientName":"Seed"}]"#,
          inspectorPiecesBase64: Data([0xFF]).base64EncodedString(),
          inspectorPieceCount: 8,
          inspectorPieceSize: 16384
        )
      ]
    )

    let profile = ServerProfile(name: "Primary", host: "old.local", port: 9091)
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    state.selectSingleTorrent(TorrentID("hash-old"))
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: true)
    #expect(!state.selectedTorrentFiles.isEmpty)
    #expect(!state.selectedTorrentPeers.isEmpty)
    #expect(state.selectedTorrentPieceMap != nil)

    if let torrent = state.torrent(withID: TorrentID("hash-old")) {
      state.pendingRemoval = PendingRemovalRequest(torrentIDs: [torrent.id])
      state.pendingPauseConfirmation = .single(torrentID: torrent.id)
      state.openLabelEditor(for: [torrent])
      state.openMoveDataSheet(for: [torrent])
    }

    // Gate a new inspector detail request on old.local before editing endpoint.
    let detailGate = BoundedRequestGate(operation: "old.local:torrent-get")
    transport.setGate(detailGate, forKey: "old.local:torrent-get")
    let staleInspectorTask = Task {
      await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: true)
    }
    try await waitForRequests(detailGate, onFailure: staleInspectorTask.cancel)

    var edited = profile
    edited.host = "new.local"
    edited.port = 9099
    state.updateProfile(edited)

    #expect(state.torrents.isEmpty)
    #expect(state.selectedTorrentIDs.isEmpty)
    #expect(state.pendingRemoval == nil)
    #expect(state.pendingPauseConfirmation == nil)
    #expect(state.labelEditorTargetIDs.isEmpty)
    #expect(!state.isLabelEditorPresented)
    #expect(state.moveDataTargetIDs.isEmpty)
    #expect(!state.isMoveDataSheetPresented)
    #expect(state.selectedTorrentFiles.isEmpty)
    #expect(state.selectedTorrentPeers.isEmpty)
    #expect(state.selectedTorrentPieceMap == nil)

    await detailGate.release()
    await staleInspectorTask.value
    #expect(state.selectedTorrentFiles.isEmpty)
    #expect(state.selectedTorrentPeers.isEmpty)
    #expect(state.selectedTorrentPieceMap == nil)
  }

  @Test("Post-await epoch and sessionConfigGeneration guards protect mutations across switches")
  func postAwaitEpochAndSessionConfigGuards() async throws {
    let t1 = makeTorrentJSON(id: 1, name: "Item1", hashString: "h1", labels: ["a"])
    let t2 = makeTorrentJSON(id: 2, name: "Item2", hashString: "h2", labels: ["b"])
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "host-a.local": ConcurrencyMockTransport.ServerDataset(
          torrentsJSON: "[\(t1),\(t2)]",
          torrentCount: 2,
          rpcVersion: 16,
          dhtEnabled: true,
          speedLimitDown: 1000
        ),
        "host-b.local": ConcurrencyMockTransport.ServerDataset(
          torrentsJSON: "[\(t1),\(t2)]",
          torrentCount: 2,
          rpcVersion: 17,
          dhtEnabled: false,
          speedLimitDown: 4444
        ),
      ]
    )

    let profileA = ServerProfile(name: "A", host: "host-a.local", port: 9091)
    let profileB = ServerProfile(name: "B", host: "host-b.local", port: 9092)
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.ptSafeModeEnabled = false
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    guard let item1 = state.torrent(withID: TorrentID("h1")),
      let item2 = state.torrent(withID: TorrentID("h2"))
    else {
      Issue.record("Missing initial torrents")
      return
    }

    // 1. Gate removeTorrents on host-a, switch to host-b -> item1 must not be removed on B.
    let removeGate = BoundedRequestGate(operation: "host-a.local:torrent-remove")
    transport.setGate(removeGate, forKey: "host-a.local:torrent-remove")
    let removeTask = Task {
      await state.removeTorrents([item1], deleteLocalData: false)
    }
    try await waitForRequests(removeGate, onFailure: removeTask.cancel)
    state.selectProfile(profileB.id)
    for _ in 0..<40 where state.torrents.count != 2 {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state.torrents.count == 2)
    await removeGate.release()
    await removeTask.value
    #expect(state.torrents.count == 2)

    // 2. Gate applyGroupedLabelUpdates (2 groups) across profile switch -> second group never sent.
    transport.resetCalls()
    let labelGate = BoundedRequestGate(operation: "host-b.local:torrent-set")
    transport.setGate(labelGate, forKey: "host-b.local:torrent-set")
    let groupTask = Task {
      await state.addLabels(["shared"], to: [item1, item2])
    }
    try await waitForRequests(labelGate, onFailure: groupTask.cancel)
    state.selectProfile(profileA.id)
    for _ in 0..<40 where !state.connectionState.isConnected || state.torrents.count != 2 {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    await labelGate.release()
    await groupTask.value
    let labelSetCallsOnB = transport.recordedCalls.filter {
      $0.host == "host-b.local" && $0.method == "torrent-set"
    }
    #expect(labelSetCallsOnB.count == 1)

    // 3. Gate addTorrent on RPC v16 (pending labels) -> switch profile -> no label RPC on new host.
    transport.resetCalls()
    let addGate = BoundedRequestGate(operation: "host-a.local:torrent-add")
    transport.setGate(addGate, forKey: "host-a.local:torrent-add")
    let addTask = Task {
      try? await state.addTorrent(
        filenameOrMagnet: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
        downloadDir: "/downloads",
        paused: false,
        labels: ["movies"]
      )
    }
    try await waitForRequests(addGate, onFailure: addTask.cancel)
    state.selectProfile(profileB.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    await addGate.release()
    _ = await addTask.value
    let setCallsAfterAddSwitch = transport.recordedCalls.filter { $0.method == "torrent-set" }
    #expect(setCallsAfterAddSwitch.isEmpty)

    // 4. Stale refresh() session-get cannot overwrite sessionConfig after enforcePTSafeModeNow().
    state.selectProfile(profileA.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state.sessionConfig?.dhtEnabled == true)

    let sessionGetGate = BoundedRequestGate(operation: "host-a.local:session-get")
    transport.setGate(sessionGetGate, forKey: "host-a.local:session-get")
    let staleRefreshTask = Task {
      await state.refresh(forceSessionFetch: true, forceFullSync: true)
    }
    try await waitForRequests(sessionGetGate, onFailure: staleRefreshTask.cancel)

    // Unblock session-get only for enforcePTSafeModeNow? Let's release after setting safe mode
    // via a second gate-free updateGlobalBandwidth to bump sessionConfigGeneration mid-refresh.
    transport.setGate(nil, forKey: "host-a.local:session-get")
    let bandwidthTask = Task {
      await state.updateGlobalBandwidth(SessionUpdate(speedLimitDown: 3333))
    }
    // Let bandwidthTask complete while staleRefreshTask hasn't committed yet.
    _ = await bandwidthTask.value
    #expect(state.sessionConfig?.speedLimitDown == 3333)
    await sessionGetGate.release()
    await staleRefreshTask.value
    // Note: if staleRefreshTask resumed after bandwidthTask updated host-a dataset to 3333,
    // verify sessionConfigGeneration prevented reverting if dataset had stale 1000.
    // Specifically test direct stale response preservation:
    transport.updateDataset(for: "host-a.local") {
      $0.dhtEnabled = true
      $0.speedLimitDown = 1000
    }
    let staleGate = BoundedRequestGate(operation: "host-a.local:session-get (stale)")
    transport.setGate(staleGate, forKey: "host-a.local:session-get")
    let r1 = Task { await state.refresh(forceSessionFetch: true, forceFullSync: true) }
    try await waitForRequests(staleGate, onFailure: r1.cancel)
    transport.setGate(nil, forKey: "host-a.local:session-get")
    // Force PT Safe Mode now while r1's session-get is still parked on stale dhtEnabled = true.
    await state.enforcePTSafeModeNow()
    #expect(state.sessionConfig?.dhtEnabled == false)
    await staleGate.release()
    await r1.value
    #expect(state.sessionConfig?.dhtEnabled == false)
  }

  @Test("Silent HTTP 409 rotation forces immediate full torrent-get, session-get, and PT Safe Mode")
  func silent409SessionRotationForcesFullResyncAndPTSafeMode() async throws {
    let t1 = makeTorrentJSON(id: 1, name: "Alpha", hashString: "hash-alpha")
    let t2 = makeTorrentJSON(id: 2, name: "Beta", hashString: "hash-beta")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(t1),\(t2)]",
          torrentCount: 2,
          dhtEnabled: false
        )
      ]
    )
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    // Tick 1: cold start handshake -> sess-1.
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.torrents.map(\.name) == ["Alpha", "Beta"])
    #expect(state.isPTSafe == true)

    // Simulate daemon restart: reassigned IDs (Beta=1, Alpha=2), unsafe DHT enabled, HTTP 409.
    let swapped1 = makeTorrentJSON(id: 1, name: "Beta", hashString: "hash-beta")
    let swapped2 = makeTorrentJSON(id: 2, name: "Alpha", hashString: "hash-alpha")
    transport.updateDataset(for: "127.0.0.1") {
      $0.torrentsJSON = "[\(swapped1),\(swapped2)]"
      $0.deltaTorrentsJSON = "[\(swapped1)]"
      $0.useCustomDelta = true
      $0.dhtEnabled = true
    }
    transport.triggerSessionRotation(for: "127.0.0.1", nextSessionID: "sess-2")
    transport.resetCalls()

    // Tick 2: background delta tick detects 409 rotation -> immediately escalates to full sync +
    // session-get + PT Safe Mode enforcement on the same tick.
    await state.refresh(forceSessionFetch: false)

    let calls = transport.recordedCalls
    #expect(calls.contains { $0.method == "torrent-get" && $0.idsString == nil && $0.ids == nil })
    #expect(calls.contains { $0.method == "session-get" })
    #expect(calls.contains { $0.method == "session-set" })
    #expect(state.isPTSafe == true)
    #expect(state.torrents.first(where: { $0.id == TorrentID("hash-beta") })?.name == "Beta")
    #expect(state.torrents.first(where: { $0.id == TorrentID("hash-alpha") })?.name == "Alpha")

    // Pre-refresh rotation (e.g. from updateGlobalBandwidth before next poll) also skips delta
    // immediately on the next refresh().
    transport.triggerSessionRotation(for: "127.0.0.1", nextSessionID: "sess-3")
    _ = await state.updateGlobalBandwidth(SessionUpdate(speedLimitDown: 4000))
    transport.resetCalls()
    await state.refresh(forceSessionFetch: false)
    let tick3TorrentGets = transport.recordedCalls.filter { $0.method == "torrent-get" }
    #expect(tick3TorrentGets.contains { $0.idsString == nil && $0.ids == nil })
    #expect(tick3TorrentGets.allSatisfy { $0.idsString != "recently-active" })
  }

  @Test(
    "Delta staleness (>45s), didBecomeActive, didWake, count mismatch, and hash mismatch resync")
  func deltaStalenessLifecycleAndMismatchResync() async throws {
    let clock = ControlledClock()
    let t1 = makeTorrentJSON(id: 1, name: "Alpha", hashString: "hash-alpha")
    let t2 = makeTorrentJSON(id: 2, name: "Beta", hashString: "hash-beta")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(t1),\(t2)]",
          torrentCount: 2
        )
      ]
    )
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    // 1. Advance clock > 45s -> forces full torrent-get + session-get.
    clock.advance(by: 46)
    transport.resetCalls()
    await state.refresh(forceSessionFetch: false)
    #expect(transport.recordedCalls.contains { $0.method == "torrent-get" && $0.idsString == nil })
    #expect(transport.recordedCalls.contains { $0.method == "session-get" })

    // 2. handleApplicationDidBecomeActive with pausePollingInBackground forces full sync.
    state.pausePollingInBackground = true
    state.isAppActive = false
    transport.resetCalls()
    await state.handleApplicationDidBecomeActive()
    #expect(transport.recordedCalls.contains { $0.method == "torrent-get" && $0.idsString == nil })
    #expect(transport.recordedCalls.contains { $0.method == "session-get" })

    // 3. handleSystemDidWake forces full sync.
    transport.resetCalls()
    await state.handleSystemDidWake()
    #expect(transport.recordedCalls.contains { $0.method == "torrent-get" && $0.idsString == nil })
    #expect(transport.recordedCalls.contains { $0.method == "session-get" })

    // 4. torrentCount mismatch in delta escalates to full sync.
    transport.updateDataset(for: "127.0.0.1") {
      $0.useCustomDelta = true
      $0.deltaTorrentsJSON = "[]"
      $0.deltaRemovedIDs = [2]
      $0.torrentCount = 2  // Mismatches merged count (1) -> triggers full resync.
    }
    transport.resetCalls()
    await state.refresh(forceSessionFetch: false)
    #expect(transport.recordedCalls.contains { $0.method == "torrent-get" && $0.idsString == nil })
    #expect(state.torrents.count == 2)

    // 5. Same ID with different hashString in delta escalates to full sync without corruption.
    let wrongHashT1 = makeTorrentJSON(id: 1, name: "WrongHash", hashString: "hash-different")
    transport.updateDataset(for: "127.0.0.1") {
      $0.useCustomDelta = true
      $0.deltaTorrentsJSON = "[\(wrongHashT1)]"
      $0.deltaRemovedIDs = []
      $0.torrentCount = 2
    }
    transport.resetCalls()
    await state.refresh(forceSessionFetch: false)
    #expect(transport.recordedCalls.contains { $0.method == "torrent-get" && $0.idsString == nil })
    #expect(
      state.torrents.first(where: { $0.id == TorrentID("hash-alpha") })?.hashString == "hash-alpha"
    )
  }

  @Test("TorrentDeltaMerger flags same-ID different-hash and duplicate-hash ID shifts")
  func torrentDeltaMergerIdentityMismatchDetection() {
    let m1 = makeTorrentModel(id: 1, name: "A", hashString: "hash-a")
    let m2 = makeTorrentModel(id: 2, name: "B", hashString: "hash-b")

    let sameIDDifferentHash = makeTorrentModel(id: 1, name: "C", hashString: "hash-c")
    let result1 = TorrentDeltaMerger.mergeWithDiff(
      current: [m1, m2],
      updated: [sameIDDifferentHash],
      removedIDs: []
    )
    #expect(result1.hasIdentityMismatch)

    // Duplicate hash across different IDs (e.g. daemon reassigned hash-a to id 3 without
    // tombstones).
    let reassignedHash = makeTorrentModel(id: 3, name: "A", hashString: "HASH-A")
    let result2 = TorrentDeltaMerger.mergeWithDiff(
      current: [m1, m2],
      updated: [reassignedHash],
      removedIDs: []
    )
    #expect(result2.hasIdentityMismatch)

    // Legitimate replacement when old ID is in removedIDs is NOT a mismatch.
    let result3 = TorrentDeltaMerger.mergeWithDiff(
      current: [m1, m2],
      updated: [reassignedHash],
      removedIDs: [TorrentID("hash-a")]
    )
    #expect(!result3.hasIdentityMismatch)
  }

  @Test("Task and URLError cancellations never disconnect, increment backoff, or fire alerts")
  func cancellationDoesNotDisconnectOrNotify() async throws {
    let deliverer = RecordingNotificationDeliverer()
    let t1 = makeTorrentJSON(id: 1, name: "Alpha", hashString: "hash-alpha")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(t1)]",
          torrentCount: 1
        )
      ]
    )

    // Direct RPC client verification for URLError(.cancelled) -> CancellationError.
    let rpcClient = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    transport.setSimulatedError(URLError(.cancelled), forKey: "session-get")
    await #expect(throws: CancellationError.self) {
      _ = try await rpcClient.getSession()
    }
    transport.setSimulatedError(nil, forKey: "session-get")

    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: deliverer
    )
    state.notificationSettings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )
    defer { state.stopPolling() }

    let pollGate = BoundedRequestGate(operation: "torrent-get (poll)")
    state.startPolling()
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state.connectionState.isConnected)
    #expect(state.sessionConfig != nil)

    // Gate next polling refresh and cancel it via refreshNow(), then via stopPolling().
    transport.setGate(pollGate, forKey: "torrent-get")
    let refreshTask = Task {
      await state.refresh(forceSessionFetch: false, isManual: true)
    }
    try await waitForRequests(pollGate, onFailure: refreshTask.cancel)
    refreshTask.cancel()
    await pollGate.release()
    await refreshTask.value

    #expect(state.connectionState.isConnected)
    #expect(state.currentBackoffDelay == nil)
    #expect(state.sessionConfig != nil)
    #expect(state.sessionStats != nil)
    #expect(!state.isRefreshing)
    #expect(deliverer.delivered.isEmpty)

    // Also verify refreshNow() cancelling an in-flight pollingTask refresh stays connected.
    let slowGate = BoundedRequestGate(operation: "torrent-get (slow)")
    transport.setGate(slowGate, forKey: "torrent-get")
    state.pollingInterval = 0.5
    state.startPolling(initialManualRefresh: false)
    try await waitForRequests(slowGate)
    transport.setGate(nil, forKey: "torrent-get")
    state.refreshNow()
    await slowGate.release()
    try? await Task.sleep(nanoseconds: 30_000_000)

    #expect(state.connectionState.isConnected)
    #expect(state.currentBackoffDelay == nil)
    #expect(deliverer.delivered.isEmpty)
  }

  @Test("Overlapping refresh cannot resurrect deleted torrents or lose sticky forced resync")
  func overlappingRefreshCannotResurrectDeletedTorrents() async throws {
    let t1 = makeTorrentJSON(id: 1, name: "Keep", hashString: "hash-1")
    let t2 = makeTorrentJSON(id: 2, name: "DeleteMe", hashString: "hash-2")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(t1),\(t2)]",
          torrentCount: 2
        )
      ]
    )
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.torrents.map(\.id) == [TorrentID("hash-1"), TorrentID("hash-2")])

    // Gate slow full sync R1 returning [1, 2].
    let r1Gate = BoundedRequestGate(operation: "torrent-get (r1)")
    transport.setGate(r1Gate, forKey: "torrent-get")
    let r1Task = Task {
      await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    }
    try await waitForRequests(r1Gate, onFailure: r1Task.cancel)

    // Meanwhile delete torrent 2 (updating backend mock to [1] as well).
    transport.setGate(nil, forKey: "torrent-get")
    transport.updateDataset(for: "127.0.0.1") {
      $0.torrentsJSON = "[\(t1)]"
      $0.torrentCount = 1
    }
    if let target2 = state.torrent(withID: TorrentID("hash-2")) {
      await state.removeTorrents([target2], deleteLocalData: false)
    }
    #expect(state.torrents.map(\.id) == [TorrentID("hash-1")])

    // Release slow R1 returning [1, 2] -> must NOT resurrect torrent 2.
    await r1Gate.release()
    await r1Task.value
    #expect(state.torrents.map(\.id) == [TorrentID("hash-1")])
    #expect(!state.isRefreshing)

    // Verify sticky pendingForceFullSync survives when a delta refresh supersedes a full sync.
    let stickyGate = BoundedRequestGate(operation: "torrent-get (sticky)")
    transport.setGate(stickyGate, forKey: "torrent-get")
    let forcedTask = Task {
      await state.refresh(forceSessionFetch: true, forceFullSync: true)
    }
    try await waitForRequests(stickyGate, onFailure: forcedTask.cancel)
    transport.setGate(nil, forKey: "torrent-get")
    transport.resetCalls()
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await stickyGate.release()
    await forcedTask.value

    let supersedingCalls = transport.recordedCalls.filter { $0.method == "torrent-get" }
    #expect(supersedingCalls.contains { $0.idsString == nil })
  }

  @Test("Notification tracker handles ID swaps, 1-tick completions, and local verify suppression")
  func notificationTrackerIdentityAndVerifyRules() {
    var tracker = NotificationEventTracker()
    let settings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )

    let completedErrored = makeTorrentModel(
      id: 1,
      name: "AlreadyDone",
      hashString: "hash-done",
      status: .seed,
      leftUntilDone: 0,
      downloadedEver: 5_000,
      error: 2,
      errorString: "Old tracker error"
    )
    let downloading = makeTorrentModel(
      id: 2,
      name: "InProgress",
      hashString: "hash-dl",
      status: .download,
      leftUntilDone: 500,
      downloadedEver: 500
    )

    _ = tracker.processTorrentSnapshot(
      [completedErrored, downloading],
      profileName: "Seedbox",
      settings: settings
    )

    // Daemon restarts and swaps IDs (AlreadyDone is now id=2, InProgress is now id=1).
    let completedSwapped = makeTorrentModel(
      id: 2,
      name: "AlreadyDone",
      hashString: "hash-done",
      status: .seed,
      leftUntilDone: 0,
      downloadedEver: 5_000,
      error: 2,
      errorString: "Old tracker error"
    )
    let downloadingSwapped = makeTorrentModel(
      id: 1,
      name: "InProgress",
      hashString: "hash-dl",
      status: .download,
      leftUntilDone: 400,
      downloadedEver: 600
    )
    let swapEvents = tracker.processTorrentSnapshot(
      [completedSwapped, downloadingSwapped],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(swapEvents.isEmpty)

    // Fast torrent added and completed within 1 tick (previous == nil, downloadedEver > 0).
    let fastCompleted = makeTorrentModel(
      id: 3,
      name: "FastRelease",
      hashString: "hash-fast",
      status: .seed,
      leftUntilDone: 0,
      downloadedEver: 1_000
    )
    let fastEvents = tracker.processTorrentDelta(
      updated: [fastCompleted],
      removedIDs: [],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(fastEvents.count == 1)
    #expect(fastEvents.first?.category == .downloadCompleted)

    // Cross-seed verification completing within 1 tick (downloadedEver == 0) must NOT fire.
    let crossSeedNew = makeTorrentModel(
      id: 4,
      name: "CrossSeed.New",
      hashString: "hash-cross-1",
      status: .seed,
      leftUntilDone: 0,
      downloadedEver: 0
    )
    let crossSeedNewEvents = tracker.processTorrentDelta(
      updated: [crossSeedNew],
      removedIDs: [],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(crossSeedNewEvents.isEmpty)

    // Cross-seed starting paused/verifying and finishing between ticks (downloadedEver == 0) -> 0.
    let crossSeedPaused = makeTorrentModel(
      id: 5,
      name: "CrossSeed.Paused",
      hashString: "hash-cross-2",
      status: .stopped,
      leftUntilDone: 500,
      downloadedEver: 0
    )
    _ = tracker.processTorrentDelta(
      updated: [crossSeedPaused],
      removedIDs: [],
      profileName: "Seedbox",
      settings: settings
    )
    let crossSeedDone = makeTorrentModel(
      id: 5,
      name: "CrossSeed.Paused",
      hashString: "hash-cross-2",
      status: .seed,
      leftUntilDone: 0,
      downloadedEver: 0
    )
    let crossSeedDoneEvents = tracker.processTorrentDelta(
      updated: [crossSeedDone],
      removedIDs: [],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(crossSeedDoneEvents.isEmpty)
  }

  @Test("Inspector caches reject stale hash swaps and global speeds return 0 while disconnected")
  func inspectorIdentityCachesAndDisconnectedSpeeds() async throws {
    let t1 = makeTorrentJSON(
      id: 1,
      name: "Original",
      hashString: "hash-original",
      rateDownload: 12_345,
      rateUpload: 6_789
    )
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(t1)]",
          torrentCount: 1,
          inspectorFilesJSON: #"[{"name":"orig.mkv","length":1000,"bytesCompleted":1000}]"#,
          inspectorFileStatsJSON: #"[{"bytesCompleted":1000,"wanted":true,"priority":0}]"#,
          inspectorPeersJSON: #"[{"address":"10.0.0.8","port":51413,"clientName":"PeerA"}]"#,
          inspectorPiecesBase64: Data([0xFF]).base64EncodedString(),
          inspectorPieceCount: 8,
          inspectorPieceSize: 16384
        )
      ]
    )

    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    state.selectSingleTorrent(TorrentID("hash-original"))
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: true)

    #expect(state.selectedTorrent?.files.count == 1)
    #expect(state.selectedTorrent?.peers.count == 1)
    #expect(state.selectedTorrent.flatMap { state.cachedPieceMap(for: $0) } != nil)
    #expect(state.inspectedTorrentHistoryIdentityKey == "hash:hash-original")

    // Gate a stale inspector detail fetch for hash-original while ID 1 swaps to hash-replacement.
    let detailGate = BoundedRequestGate(operation: "torrent-get (detail)")
    transport.updateDataset(for: "127.0.0.1") {
      $0.inspectorHashString = "hash-original"
    }
    transport.setGate(detailGate, forKey: "torrent-get")
    let staleInspectorTask = Task {
      await state.refreshSelectedTorrentInspectorDetails(
        forcePiecesFetch: true,
        forceFileStatsFetch: true
      )
    }
    try await waitForRequests(detailGate, onFailure: staleInspectorTask.cancel)

    // Daemon restarts and ID 1 now belongs to a different torrent hash.
    transport.setGate(nil, forKey: "torrent-get")
    let t1Swapped = makeTorrentJSON(
      id: 1,
      name: "Replacement",
      hashString: "hash-replacement",
      rateDownload: 4_000,
      rateUpload: 2_000
    )
    transport.updateDataset(for: "127.0.0.1") {
      $0.torrentsJSON = "[\(t1Swapped)]"
      $0.inspectorHashString = "hash-replacement"
      $0.inspectorFilesJSON = #"[{"name":"new.mkv","length":2000,"bytesCompleted":2000}]"#
      $0.inspectorPeersJSON = "[]"
    }
    transport.triggerSessionRotation(for: "127.0.0.1", nextSessionID: "sess-2")
    await state.refresh(forceSessionFetch: false)

    // Hash-based selection never silently hijacks onto a recycled numeric ID,
    // and old files/peers/pieceMap must NOT graft onto Replacement.
    #expect(state.selectedTorrent == nil)
    #expect(state.selectedTorrentFiles.isEmpty)
    #expect(state.selectedTorrentPeers.isEmpty)
    #expect(state.selectedTorrentPieceMap == nil)
    #expect(state.inspectedTorrentHistoryIdentityKey == nil)

    let replacement = try #require(state.torrent(withID: TorrentID("hash-replacement")))
    #expect(replacement.files.isEmpty)
    #expect(replacement.peers.isEmpty)
    #expect(state.cachedPieceMap(for: replacement) == nil)

    await detailGate.release()
    await staleInspectorTask.value
    #expect(state.selectedTorrent == nil)
    #expect(state.torrent(withID: TorrentID("hash-replacement"))?.files.isEmpty == true)

    // Disconnect -> global speeds must immediately read 0 even though torrents retain last rates.
    transport.setSimulatedError(URLError(.cannotConnectToHost), forKey: "torrent-get")
    await state.refresh(forceSessionFetch: false)
    #expect(!state.connectionState.isConnected)
    #expect(state.torrents.first?.rateDownload == 4_000)
    #expect(state.totalDownloadSpeed == 0)
    #expect(state.totalUploadSpeed == 0)
  }

  @Test("WatchFolder auto-add flush and single-RPC actions guard post-await epoch")
  func watchFolderFlushAndSingleRPCGuards() async throws {
    let t1 = makeTorrentJSON(id: 1, name: "Alpha", hashString: "hash-a")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "host-a.local": ConcurrencyMockTransport.ServerDataset(
          torrentsJSON: "[\(t1)]",
          torrentCount: 1
        ),
        "host-b.local": ConcurrencyMockTransport.ServerDataset(
          torrentsJSON: "[\(t1)]",
          torrentCount: 1
        ),
      ]
    )

    let profileA = ServerProfile(name: "A", host: "host-a.local", port: 9091)
    let profileB = ServerProfile(name: "B", host: "host-b.local", port: 9092)
    let trashedFiles = LockedURLBox()
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in
        trashedFiles.append(url)
      }
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    guard let item1 = state.torrent(withID: TorrentID("hash-a")) else {
      Issue.record("Missing torrent 1")
      return
    }

    // Verify, setLabels, and updateTorrentSeedingLimits suppress stale post-switch notices.
    let verifyGate = BoundedRequestGate(operation: "host-a.local:torrent-verify")
    transport.setGate(verifyGate, forKey: "host-a.local:torrent-verify")
    let verifyTask = Task { await state.verifyTorrents([item1]) }
    try await waitForRequests(verifyGate, onFailure: verifyTask.cancel)
    state.selectProfile(profileB.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    state.actionNotice = nil
    await verifyGate.release()
    await verifyTask.value
    #expect(state.actionNotice == nil)

    // Gate setLabels and updateTorrentSeedingLimits on host-b while switching back to host-a.
    let setGate = BoundedRequestGate(operation: "host-b.local:torrent-set (labels)")
    transport.setGate(setGate, forKey: "host-b.local:torrent-set")
    let labelsTask = Task { await state.setLabels(["tag"], for: [item1]) }
    try await waitForRequests(setGate, onFailure: labelsTask.cancel)
    state.selectProfile(profileA.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    state.actionNotice = nil
    await setGate.release()
    await labelsTask.value
    #expect(state.actionNotice == nil)

    let limitsGate = BoundedRequestGate(operation: "host-b.local:torrent-set (limits)")
    transport.setGate(limitsGate, forKey: "host-b.local:torrent-set")
    state.selectProfile(profileB.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    let limitsTask = Task {
      await state.updateTorrentSeedingLimits(
        for: item1,
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .unlimited)
      )
    }
    try await waitForRequests(limitsGate, onFailure: limitsTask.cancel)
    state.selectProfile(profileA.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    state.actionNotice = nil
    await limitsGate.release()
    await limitsTask.value
    #expect(state.actionNotice == nil)

    // Watch folder auto-add multi-file loop stops cleanly on profile switch without trashing file
    // or sending second file on stale loop.
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Concurrency-Watch-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file1 = tempDir.appendingPathComponent("first.torrent")
    let file2 = tempDir.appendingPathComponent("second.torrent")
    try makeMinimalTorrentData(name: "First.mkv").write(to: file1)
    try makeMinimalTorrentData(name: "Second.mkv").write(to: file2)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .autoAdd,
      autoAddPaused: true,
      moveToTrashAfterImport: true
    )

    let addGate = BoundedRequestGate(operation: "host-a.local:torrent-add (watch)")
    transport.resetCalls()
    transport.setGate(addGate, forKey: "host-a.local:torrent-add")
    let watchTask = Task { await state.handleWatchFolderDiscovered([file1, file2]) }
    try await waitForRequests(addGate, onFailure: watchTask.cancel)
    state.selectProfile(profileB.id)
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    await addGate.release()
    await watchTask.value

    let addCalls = transport.recordedCalls.filter {
      $0.method == "torrent-add"
    }
    #expect(addCalls.count == 1)
    #expect(addCalls.first?.host == "host-a.local")
    #expect(trashedFiles.urls.isEmpty)
  }

  @Test("Watch Folder does not send a discovered destination to a different server")
  func watchFolderDiscoveredDirectoryIsolation() async throws {
    let (defaults, suite) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("new.torrent")
    try makeMinimalTorrentData(name: "New.mkv").write(to: file)
    let a = ServerProfile(name: "A", host: "a.example.org", port: 9091)
    let b = ServerProfile(name: "B", host: "b.example.org", port: 9092)
    let row = makeTorrentJSON(id: 1, name: "One", hashString: "hash-a")
      .replacingOccurrences(of: "/downloads", with: "/a/private")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [a.host: .init(torrentsJSON: "[\(row)]", torrentCount: 1)])
    let state = AppState(
      profiles: [a, b], selectedProfileID: a.id, transport: transport,
      userDefaults: defaults, autoStartPolling: false, deferInteractiveStartup: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true, folderPath: directory.path, importMode: .autoAdd, autoAddPaused: true)
    await state.refresh(forceSessionFetch: true)
    let discovered = try #require(
      state.downloadDirSuggestionsForActiveServer.first { $0.source == .discovered })
    state.watchFolderSettings.setAutoAddDirectory(
      discovered.path, for: a, discovered: discovered.source == .discovered)
    #expect(state.watchFolderSettings.autoAddDirectory(for: a) == "/a/private")
    state.selectProfile(b.id)
    await state.refresh(forceSessionFetch: true)
    #expect(state.watchFolderSettings.autoAddDirectory(for: state.selectedProfile).isEmpty)
    await state.handleWatchFolderDiscovered([file])
    let add = try #require(transport.recordedCalls.last { $0.method == "torrent-add" })
    #expect(add.host == b.host)
    let args =
      try JSONSerialization.jsonObject(with: Data(add.argumentsJSON.utf8)) as? [String: Any]
    #expect(args?["download-dir"] as? String == "/downloads")

    let restored = AppState(
      profiles: [a, b], selectedProfileID: b.id, transport: transport, userDefaults: defaults,
      autoStartPolling: false, deferInteractiveStartup: true)
    #expect(restored.watchFolderSettings.autoAddDirectory(for: b).isEmpty)
    restored.selectProfile(a.id)
    #expect(restored.watchFolderSettings.autoAddDirectory(for: a) == "/a/private")
    await restored.refresh(forceSessionFetch: true)
    await restored.handleWatchFolderDiscovered([file])
    let resumed = try #require(transport.recordedCalls.last { $0.method == "torrent-add" })
    #expect(resumed.host == a.host)
    let resumedArgs =
      try JSONSerialization.jsonObject(
        with: Data(resumed.argumentsJSON.utf8)) as? [String: Any]
    #expect(resumedArgs?["download-dir"] as? String == "/a/private")

    var edited = a
    edited.host = "elsewhere.example.org"
    #expect(restored.watchFolderSettings.autoAddDirectory(for: edited).isEmpty)
    restored.watchFolderSettings.setAutoAddDirectory("/a/private/tv", for: a)
    #expect(restored.watchFolderSettings.autoAddDirectory(for: b).isEmpty)
    restored.watchFolderSettings.setAutoAddDirectory("", for: a)
    restored.watchFolderSettings.setAutoAddDirectory("/manual", for: a)
    #expect(restored.watchFolderSettings.autoAddDirectory(for: a) == "/manual")
    #expect(restored.watchFolderSettings.autoAddDirectory(for: b) == "/manual")
  }

  enum WatchFolderChange: CaseIterable {
    case replacement, duringAdd, staleFile
    case switchServer, editEndpoint, deleteProfile, switchDuringFlush, switchAfterTimeout
  }

  @Test(
    "Deferred watch imports and retries stay on their original server",
    arguments: WatchFolderChange.allCases)
  func watchFolderDestination(_ change: WatchFolderChange) async throws {
    let (defaults, suite) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = ["first", "second"].map { directory.appendingPathComponent($0 + ".torrent") }
    for file in files {
      try makeMinimalTorrentData(name: file.lastPathComponent).write(to: file)
    }
    let a = ServerProfile(name: "A", host: "a.example.org", port: 9091)
    let b = ServerProfile(name: "B", host: "b.example.org", port: 9092)
    let transport = ConcurrencyMockTransport()
    let trashed = LockedURLBox()
    let state = AppState(
      profiles: [a, b], selectedProfileID: a.id, transport: transport,
      userDefaults: defaults, autoStartPolling: false, deferInteractiveStartup: true,
      trashFileHandler: { trashed.append($0) }
    )
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true, folderPath: directory.path, importMode: .autoAdd,
      autoAddPaused: true, moveToTrashAfterImport: true
    )
    state.connectionState = .disconnected("Offline")
    await state.handleWatchFolderDiscovered(files)
    func adds() -> [ConcurrencyMockTransport.RecordedCall] {
      transport.recordedCalls.filter { $0.method == "torrent-add" }
    }
    #expect(adds().isEmpty)
    #expect(trashed.urls.isEmpty)

    switch change {
    case .replacement:
      state.selectProfile(b.id)
      await state.refresh(forceSessionFetch: true)
      await state.handleWatchFolderDiscovered(files)
      #expect(adds().isEmpty)
      try makeMinimalTorrentData(name: "Replacement.mkv").write(to: files[0], options: .atomic)
      await state.handleWatchFolderDiscovered([files[0]])
      #expect(adds().map(\.host) == [b.host])
      state.selectProfile(a.id)
      await state.refresh(forceSessionFetch: true)
      #expect(adds().map(\.host) == [b.host, a.host])
      #expect(trashed.urls == files.map(\.standardizedFileURL))
      return
    case .staleFile:
      try makeMinimalTorrentData(name: "Replacement.mkv").write(to: files[0], options: .atomic)
      await state.refresh(forceSessionFetch: true)
      #expect(adds().count == 1)
      #expect(trashed.urls == [files[1].standardizedFileURL])
      return
    case .duringAdd:
      let gate = BoundedRequestGate(operation: "a.example.org:torrent-add (replace)")
      transport.setGate(gate, forKey: "a.example.org:torrent-add")
      let flush = Task { await state.refresh(forceSessionFetch: true) }
      try await waitForRequests(gate, onFailure: flush.cancel)
      try makeMinimalTorrentData(name: "Replacement.mkv").write(to: files[0], options: .atomic)
      let third = directory.appendingPathComponent("third.torrent")
      try makeMinimalTorrentData(name: "Third.mkv").write(to: third)
      await state.handleWatchFolderDiscovered([third])
      await gate.release()
      await flush.value
      #expect(adds().count == 3)
      #expect(trashed.urls == [files[1], third].map(\.standardizedFileURL))
      return
    case .switchDuringFlush:
      let gate = BoundedRequestGate(operation: "a.example.org:torrent-add (switch)")
      transport.setGate(gate, forKey: "a.example.org:torrent-add")
      let flush = Task { await state.refresh(forceSessionFetch: true) }
      try await waitForRequests(gate, onFailure: flush.cancel)
      state.selectProfile(b.id)
      await state.refresh(forceSessionFetch: true)
      await gate.release()
      await flush.value
      #expect(adds().count == 1)
    case .switchAfterTimeout:
      transport.setSimulatedError(URLError(.timedOut), forKey: "torrent-add")
      await state.refresh(forceSessionFetch: true)
      #expect(adds().count == files.count)
      transport.setSimulatedError(nil, forKey: "torrent-add")
      state.selectProfile(b.id)
    case .editEndpoint:
      var edited = a
      edited.port += 10
      state.updateProfile(edited)
    case .deleteProfile:
      state.deleteProfile(a.id)
    case .switchServer:
      state.selectProfile(b.id)
    }
    transport.resetCalls()
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.connectionState.isConnected)
    #expect(adds().isEmpty)
    #expect(trashed.urls.isEmpty)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

    if change == .editEndpoint || change == .deleteProfile {
      // Restoring the profile must not resurrect discarded imports.
      state.updateProfile(a)
      state.selectProfile(a.id)
      await state.refresh(forceSessionFetch: true)
      #expect(adds().isEmpty)
      #expect(trashed.urls.isEmpty)
    } else {
      state.selectProfile(a.id)
      await state.refresh(forceSessionFetch: true)
      #expect(adds().map(\.host) == [a.host, a.host])
      #expect(trashed.urls.map(\.lastPathComponent) == files.map(\.lastPathComponent))
    }
  }

  @Test("Switching to local profile during active polling still checks local daemon status")
  func localProfileSwitchDuringActivePollingChecksDaemonStatus() async throws {
    let t1 = makeTorrentJSON(id: 1, name: "Alpha", hashString: "hash-a")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "remote.local": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-r",
          torrentsJSON: "[\(t1)]",
          torrentCount: 1
        ),
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-l",
          torrentsJSON: "[\(t1)]",
          torrentCount: 1
        ),
      ]
    )

    let remoteProfile = ServerProfile(name: "Remote", host: "remote.local", port: 9091)
    let localProfile = ServerProfile.defaultLocal
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [remoteProfile, localProfile],
      selectedProfileID: remoteProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }

    state.startPolling()
    for _ in 0..<40 where !state.connectionState.isConnected {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state.localDaemonStatus == .unknown)

    state.selectProfile(localProfile.id)
    for _ in 0..<80 where state.localDaemonStatus == .unknown {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state.localDaemonStatus != .unknown)
  }

  @Test("Committed lifecycle notifications survive refreshGeneration bump during PT enforcement")
  func committedNotificationsSurviveRefreshGenerationBump() async throws {
    let deliverer = RecordingNotificationDeliverer()
    let downloading = makeTorrentJSON(
      id: 1,
      name: "Movie.ISO",
      hashString: "hash-movie",
      status: 4,
      percentDone: 0.5,
      leftUntilDone: 500,
      downloadedEver: 500
    )
    let completed = makeTorrentJSON(
      id: 1,
      name: "Movie.ISO",
      hashString: "hash-movie",
      status: 6,
      percentDone: 1.0,
      leftUntilDone: 0,
      downloadedEver: 1_000
    )
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(downloading)]",
          torrentCount: 1,
          dhtEnabled: false
        )
      ]
    )

    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: deliverer
    )
    state.notificationSettings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(deliverer.delivered.isEmpty)

    // Tick 2 completes the download AND reports unsafe DHT, triggering enforcePTSafeModeIfNeeded.
    let setSessionGate = BoundedRequestGate(operation: "127.0.0.1:session-set")
    transport.updateDataset(for: "127.0.0.1") {
      $0.torrentsJSON = "[\(completed)]"
      $0.deltaTorrentsJSON = "[\(completed)]"
      $0.useCustomDelta = true
      $0.dhtEnabled = true
    }
    transport.setGate(setSessionGate, forKey: "127.0.0.1:session-set")

    let tick2Task = Task {
      await state.refresh(forceSessionFetch: true, forceFullSync: false)
    }
    try await waitForRequests(setSessionGate, onFailure: tick2Task.cancel)

    // Concurrent refresh bumps refreshGeneration while tick2Task is awaiting session-set.
    transport.setGate(nil, forKey: "127.0.0.1:session-set")
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    await setSessionGate.release()
    await tick2Task.value

    #expect(deliverer.delivered.contains { $0.category == .downloadCompleted })
  }

  @Test("All three full refresh paths commit equivalent state for changed and unchanged rows")
  func allThreeFullRefreshPathsCommitEquivalentStateAndCounters() async throws {
    enum FullPath: CaseIterable {
      case normalFull
      case fullRetryAfterRotation
      case deltaFallbackToFull
    }

    struct NormalizedCommitSnapshot: Equatable {
      let torrentIDs: [TorrentID]
      let betaPercentDone: Double?
      let sessionStats: SessionStats?
      let isPTSafe: Bool?
      let deltaTicksSinceFullSync: Int
      let pollTickDelta: Int
      let derivedRecomputeDelta: Int
      let updatedAtChanged: Bool
      let pendingForceFullSync: Bool
      let pendingForceSessionFetch: Bool
    }

    let alpha = makeTorrentJSON(id: 1, name: "Alpha", hashString: "hash-alpha")
    let betaInitial = makeTorrentJSON(id: 2, name: "Beta", hashString: "hash-beta")
    let betaUpdated = makeTorrentJSON(
      id: 2,
      name: "Beta",
      hashString: "hash-beta",
      percentDone: 0.75,
      leftUntilDone: 250,
      downloadedEver: 750
    )

    for shouldChangeRows in [false, true] {
      let initialJSON = "[\(alpha),\(betaInitial)]"
      let targetJSON = shouldChangeRows ? "[\(alpha),\(betaUpdated)]" : initialJSON
      let expectedPercentDone = shouldChangeRows ? 0.75 : 1.0
      var snapshotsByPath: [FullPath: NormalizedCommitSnapshot] = [:]

      for path in FullPath.allCases {
        let clock = ControlledClock()
        let transport = ConcurrencyMockTransport(
          datasetsByHost: [
            "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
              sessionID: "sess-1",
              torrentsJSON: initialJSON,
              torrentCount: 2,
              dhtEnabled: false
            )
          ]
        )
        let (defaults, suiteName) = try makeConcurrencyDefaults()
        defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
        let state = AppState(
          profiles: [.defaultLocal],
          transport: transport,
          userDefaults: defaults,
          autoStartPolling: false,
          nowProvider: { clock.now() }
        )

        // Warm up with an initial full sync.
        await state.refresh(forceSessionFetch: true, forceFullSync: true)
        #expect(state.torrents.count == 2)
        #expect(state.isPTSafe == true)
        #expect(state.deltaTicksSinceFullSyncForTesting == 0)

        // Advance one delta tick so deltaTicksSinceFullSync is non-zero before the full path.
        transport.updateDataset(for: "127.0.0.1") {
          $0.useCustomDelta = true
          $0.deltaTorrentsJSON = "[]"
          $0.deltaRemovedIDs = []
        }
        await state.refresh(forceSessionFetch: false)
        #expect(state.deltaTicksSinceFullSyncForTesting == 1)

        transport.updateDataset(for: "127.0.0.1") {
          $0.torrentsJSON = targetJSON
          $0.torrentCount = 2
          $0.dhtEnabled = false
        }
        transport.resetCalls()

        let previousUpdatedAt = state.lastUpdatedAt
        let previousPollTickCount = state.pollTickCountForTesting
        let previousDerivedRecomputeCount = state.derivedSummaryRecomputeCountForTesting
        clock.advance(by: 5)

        switch path {
        case .normalFull:
          await state.refresh(forceSessionFetch: true, forceFullSync: true)
          let torrentGets = transport.recordedCalls.filter { $0.method == "torrent-get" }
          #expect(torrentGets.count == 1)
          #expect(torrentGets.allSatisfy { $0.idsString == nil && $0.ids == nil })

        case .fullRetryAfterRotation:
          // Count successful full responses, excluding the transport's HTTP 409 retries.
          var fullResponses = 0
          transport.updateDataset(for: "127.0.0.1") {
            $0.onFullResponse = { fullResponses += 1 }
          }
          // A delayed background port-test must not consume the rotation.
          transport.triggerSessionRotation(
            for: "127.0.0.1", nextSessionID: "sess-2", fullListingOnly: true
          )
          await state.refresh(forceSessionFetch: true, forceFullSync: true)
          #expect(fullResponses == 2)
          #expect(transport.recordedCalls.filter { $0.method == "session-get" }.count >= 2)

        case .deltaFallbackToFull:
          // Keep torrentCount == 2 throughout to avoid any race with concurrent session-stats.
          // Removing id=2 in delta yields count 1 != 2, triggering fetchFullResyncBundle.
          transport.updateDataset(for: "127.0.0.1") {
            $0.useCustomDelta = true
            $0.deltaTorrentsJSON = "[]"
            $0.deltaRemovedIDs = [2]
            $0.torrentCount = 2
          }
          await state.refresh(forceSessionFetch: false, forceFullSync: false)
          let torrentGets = transport.recordedCalls.filter { $0.method == "torrent-get" }
          #expect(torrentGets.contains { $0.idsString == "recently-active" })
          #expect(torrentGets.contains { $0.idsString == nil && $0.ids == nil })
        }

        let snapshot = NormalizedCommitSnapshot(
          torrentIDs: state.torrents.map(\.id),
          betaPercentDone: state.torrents.first(where: { $0.id == TorrentID("hash-beta") })?
            .percentDone,
          sessionStats: state.sessionStats,
          isPTSafe: state.isPTSafe,
          deltaTicksSinceFullSync: state.deltaTicksSinceFullSyncForTesting,
          pollTickDelta: state.pollTickCountForTesting - previousPollTickCount,
          derivedRecomputeDelta: state.derivedSummaryRecomputeCountForTesting
            - previousDerivedRecomputeCount,
          updatedAtChanged: state.lastUpdatedAt != previousUpdatedAt,
          pendingForceFullSync: state.pendingForceFullSyncForTesting,
          pendingForceSessionFetch: state.pendingForceSessionFetchForTesting
        )
        snapshotsByPath[path] = snapshot

        #expect(snapshot.torrentIDs.count == 2)
        #expect(snapshot.betaPercentDone == expectedPercentDone)
        #expect(snapshot.isPTSafe == true)
        #expect(snapshot.deltaTicksSinceFullSync == 0)
        #expect(snapshot.pollTickDelta == 1)
        #expect(snapshot.pendingForceFullSync == false)
        #expect(snapshot.pendingForceSessionFetch == false)
        if shouldChangeRows {
          #expect(snapshot.updatedAtChanged == true)
          #expect(snapshot.derivedRecomputeDelta > 0)
        } else {
          #expect(snapshot.updatedAtChanged == false)
          #expect(snapshot.derivedRecomputeDelta == 0)
        }

        // Next poll must use delta and increment deltaTicksSinceFullSync to 1.
        transport.updateDataset(for: "127.0.0.1") {
          $0.useCustomDelta = true
          $0.deltaTorrentsJSON = "[]"
          $0.deltaRemovedIDs = []
          $0.torrentCount = 2
        }
        transport.resetCalls()
        await state.refresh(forceSessionFetch: false)
        let followUpGets = transport.recordedCalls.filter { $0.method == "torrent-get" }
        #expect(followUpGets.count == 1)
        #expect(followUpGets.first?.idsString == "recently-active")
        #expect(state.deltaTicksSinceFullSyncForTesting == 1)
      }

      #expect(snapshotsByPath[.normalFull] == snapshotsByPath[.fullRetryAfterRotation])
      #expect(snapshotsByPath[.normalFull] == snapshotsByPath[.deltaFallbackToFull])
    }
  }

  @Test("Superseded full resync cannot publish stale torrents over a newer refresh")
  func supersededFullResyncCannotPublish() async throws {
    let clock = ControlledClock()
    let staleTorrent = makeTorrentJSON(id: 1, name: "Stale", hashString: "hash-stale")
    let freshTorrent = makeTorrentJSON(id: 1, name: "Fresh", hashString: "hash-fresh")
    let transport = ConcurrencyMockTransport(
      datasetsByHost: [
        "127.0.0.1": ConcurrencyMockTransport.ServerDataset(
          sessionID: "sess-1",
          torrentsJSON: "[\(staleTorrent)]",
          torrentCount: 1,
          dhtEnabled: false
        )
      ]
    )
    let (defaults, suiteName) = try makeConcurrencyDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.torrents.map(\.name) == ["Stale"])

    // Force delta fallback to full resync (delta removes id=1 while torrentCount stays 1).
    transport.updateDataset(for: "127.0.0.1") {
      $0.useCustomDelta = true
      $0.deltaTorrentsJSON = "[]"
      $0.deltaRemovedIDs = [1]
      $0.torrentCount = 1
    }
    transport.resetCalls()

    var winner: (stats: SessionStats?, updatedAt: Date?, pollTickCount: Int)?
    defer { transport.updateDataset(for: "127.0.0.1") { $0.onFullResponse = nil } }
    transport.updateDataset(for: "127.0.0.1") { dataset in
      dataset.onFullResponse = {
        // The fallback already holds Stale. Complete the newer refresh before returning it.
        transport.updateDataset(for: "127.0.0.1") {
          $0.onFullResponse = nil
          $0.torrentsJSON = "[\(freshTorrent)]"
          $0.useCustomDelta = false
          $0.deltaRemovedIDs = []
        }
        clock.advance(by: 5)
        await state.refresh(forceSessionFetch: true, forceFullSync: true)
        #expect(state.torrents.map(\.name) == ["Fresh"])
        #expect(state.deltaTicksSinceFullSyncForTesting == 0)
        winner = (state.sessionStats, state.lastUpdatedAt, state.pollTickCountForTesting)
      }
    }

    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    #expect(transport.recordedCalls.contains { $0.idsString == "recently-active" })
    #expect(transport.recordedCalls.filter { $0.method == "session-get" }.count == 2)
    let committed = try #require(winner, "Expected a full response after the delta mismatch")
    #expect(state.torrents.map(\.name) == ["Fresh"])
    #expect(state.sessionStats == committed.stats)
    #expect(state.lastUpdatedAt == committed.updatedAt)
    #expect(state.pollTickCountForTesting == committed.pollTickCount)
    #expect(state.deltaTicksSinceFullSyncForTesting == 0)
  }
}

private final class LockedURLBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [URL] = []

  var urls: [URL] {
    lock.withLock { items }
  }

  func append(_ url: URL) {
    lock.withLock { items.append(url) }
  }
}

private func makeMinimalTorrentData(name: String) -> Data {
  func bencode(_ value: String) -> String {
    "\(value.utf8.count):\(value)"
  }
  let announce = "https://tracker.example.com/announce"
  let info =
    "d\(bencode("length"))i4096e\(bencode("name"))\(bencode(name))\(bencode("private"))i1ee"
  return Data("d\(bencode("announce"))\(bencode(announce))\(bencode("info"))\(info)e".utf8)
}
