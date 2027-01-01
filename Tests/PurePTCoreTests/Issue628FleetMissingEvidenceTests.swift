import Foundation
import Testing

@testable import PurePTCore

private final class Issue628MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [(path: String, body: String)] = []
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let path = request.url?.path ?? ""
    let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
    lock.withLock { recordedRequests.append((path: path, body: body)) }
    return try await handler(request)
  }

  func requests(pathSuffix: String) -> [(path: String, body: String)] {
    lock.withLock { recordedRequests.filter { $0.path.hasSuffix(pathSuffix) } }
  }

  func transmissionMethods() -> [String] {
    lock.withLock {
      recordedRequests.compactMap { entry in
        guard let data = entry.body.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let method = obj["method"] as? String
        else {
          return nil
        }
        return method
      }
    }
  }

  func transmissionMutationIDs(method: String) -> [Int] {
    lock.withLock {
      recordedRequests.flatMap { entry -> [Int] in
        guard let data = entry.body.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          obj["method"] as? String == method,
          let args = obj["arguments"] as? [String: Any],
          let ids = args["ids"] as? [Int]
        else {
          return []
        }
        return ids
      }
    }
  }
}

private func makeIssue628Hash(_ index: Int) -> TorrentID {
  let raw = String(format: "%040x", index)
  return TorrentID(validating: raw) ?? .fallback(transmissionID: index)
}

private func makeIssue628JSON(
  url: URL,
  object: Any,
  statusCode: Int = 200,
  headers: [String: String] = [:]
) throws -> (Data, HTTPURLResponse) {
  var allHeaders = ["Content-Type": "application/json"]
  for (key, value) in headers {
    allHeaders[key] = value
  }
  let data = try JSONSerialization.data(withJSONObject: object)
  let response = try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: allHeaders
    )
  )
  return (data, response)
}

private func makeIssue628Profile(engine: EngineKind, name: String) -> ServerProfile {
  ServerProfile(
    name: name,
    host: "127.0.0.1",
    port: engine == .transmission ? 9091 : 8080,
    rpcPath: engine == .transmission ? "/transmission/rpc" : "/api/v2",
    useHTTPS: false,
    username: "",
    password: "",
    engine: engine
  )
}

private func makeIssue628Target(
  profile: ServerProfile,
  id: TorrentID,
  name: String,
  status: TorrentStatus,
  hrState: FleetHitAndRunState? = nil
) -> FleetBatchTarget {
  FleetBatchTarget(
    rowID: FleetRowID(serverID: profile.id, connectionGeneration: 1, torrentID: id),
    serverID: profile.id,
    connectionToken: profile.fleetConnectionToken,
    connectionGeneration: 1,
    torrentID: id,
    fallbackExpectedName: nil,
    displayName: name,
    observedStatus: status,
    observedHitAndRunState: hrState,
    observedAvailability: .live
  )
}

private func makeIssue628Dependencies(
  profile: ServerProfile,
  backend: any TorrentBackend,
  logStore: InMemoryBatchOperationLogStore
) -> FleetBatchDependencies {
  FleetBatchDependencies(
    resolveServer: { id in
      guard id == profile.id else { return nil }
      return FleetBatchResolvedServer(
        profile: profile,
        connectionGeneration: 1,
        isAvailable: true,
        backend: backend
      )
    },
    logStore: logStore,
    rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
    nowProvider: { Date(timeIntervalSince1970: 1_700_000_500) }
  )
}

private func makeIssue628Preview(
  action: FleetBatchActionKind,
  profile: ServerProfile,
  targets: [FleetBatchTarget],
  policy: HitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
) -> FleetBatchPreview {
  let context = FleetBatchServerPreviewContext(
    profile: profile,
    connectionGeneration: 1,
    availability: .live,
    isPTSafe: true,
    unsafeProtocols: []
  )
  return FleetBatchExecutor.buildPreview(
    action: action,
    targets: targets,
    servers: [profile.id: context],
    hitAndRunPolicy: policy,
    ptSafeModeEnabled: false,
    now: Date(timeIntervalSince1970: 1_700_000_500)
  )
}

private func makeIssue628HRPolicy(
  minSeedHours: Double? = 72,
  targetRatio: Double? = 1.0,
  privateTorrentsOnly: Bool = true,
  overrides: [TrackerHitAndRunOverride] = []
) -> HitAndRunPolicy {
  HitAndRunPolicy(
    isEnabled: true,
    defaultRule: HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: minSeedHours,
      targetRatio: targetRatio,
      conditionMode: .either
    ),
    privateTorrentsOnly: privateTorrentsOnly,
    trackerOverrides: overrides
  )
}

private func makeTransmissionTorrent(
  hash: TorrentID,
  numericID: Int,
  name: String,
  status: Int? = 6,
  percentDone: Double? = 1.0,
  totalSize: Int64? = 1024,
  sizeWhenDone: Int64? = 1024,
  leftUntilDone: Int64? = 0,
  secondsSeeding: Int64? = 400_000,
  uploadRatio: Double? = 2.0,
  isPrivate: Bool? = true,
  includeTrackerStats: Bool = true,
  trackerHost: String = "tracker.example"
) -> [String: Any] {
  var row: [String: Any] = [
    "id": numericID,
    "hashString": hash.rawValue,
    "name": name,
    "rateDownload": 0,
    "rateUpload": 0,
    "uploadedEver": 2048,
    "downloadedEver": 1024,
    "eta": -1,
    "error": 0,
    "errorString": "",
    "downloadDir": "/downloads",
    "addedDate": 1_700_000_000,
    "labels": [],
    "doneDate": 0,
  ]
  if let status { row["status"] = status }
  if let percentDone { row["percentDone"] = percentDone }
  if let totalSize { row["totalSize"] = totalSize }
  if let sizeWhenDone { row["sizeWhenDone"] = sizeWhenDone }
  if let leftUntilDone { row["leftUntilDone"] = leftUntilDone }
  if let secondsSeeding { row["secondsSeeding"] = secondsSeeding }
  if let uploadRatio { row["uploadRatio"] = uploadRatio }
  if let isPrivate { row["isPrivate"] = isPrivate }
  if includeTrackerStats {
    row["trackerStats"] = [
      [
        "id": 1,
        "tier": 0,
        "announce": "https://\(trackerHost)/announce",
        "host": trackerHost,
        "lastAnnounceSucceeded": true,
        "hasAnnounced": true,
        "lastAnnounceResult": "Success",
        "seederCount": 1,
        "leecherCount": 0,
      ]
    ]
  }
  return row
}

private func makeQBitTorrent(
  hash: TorrentID,
  name: String,
  state: String? = "uploading",
  progress: Double? = 1.0,
  size: Int64? = 1024,
  totalSize: Int64? = 1024,
  amountLeft: Int64? = 0,
  seedingTime: Int64? = 400_000,
  ratio: Double? = 2.0,
  tracker: String = "https://tracker.example/announce",
  trackersCount: Int = 1,
  isPrivate: Bool? = true
) -> [String: Any] {
  var row: [String: Any] = [
    "hash": hash.rawValue,
    "name": name,
    "dlspeed": 0,
    "upspeed": 0,
    "uploaded": 2048,
    "downloaded": 1024,
    "eta": 8_640_000,
    "save_path": "/downloads",
    "added_on": 1_700_000_000,
    "tracker": tracker,
    "trackers_count": trackersCount,
  ]
  if let state { row["state"] = state }
  if let progress { row["progress"] = progress }
  if let size { row["size"] = size }
  if let totalSize { row["total_size"] = totalSize }
  if let amountLeft { row["amount_left"] = amountLeft }
  if let seedingTime { row["seeding_time"] = seedingTime }
  if let ratio { row["ratio"] = ratio }
  if let isPrivate { row["private"] = isPrivate }
  return row
}

private func makeIssue628JSONData(_ object: Any) -> Data {
  (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
}

private func makeIssue628JSONString(_ object: Any) -> String {
  String(decoding: makeIssue628JSONData(object), as: UTF8.self)
}

private func makeTransmissionTransport(
  rowsByHash: [String: [String: Any]]
) -> Issue628MockTransport {
  let serializedRows = rowsByHash.mapValues(makeIssue628JSONString)
  return Issue628MockTransport { request in
    let url = try #require(request.url)
    let body = request.httpBody ?? Data()
    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = obj["method"] as? String ?? ""
    switch method {
    case "session-get":
      return try makeIssue628JSON(
        url: url,
        object: [
          "result": "success",
          "arguments": [
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
          ],
        ]
      )
    case "torrent-get":
      let args = obj["arguments"] as? [String: Any] ?? [:]
      let requestedIDs = args["ids"] as? [String]
      let rowStrings: [String]
      if let requestedIDs {
        rowStrings = requestedIDs.compactMap { serializedRows[$0] }
      } else {
        rowStrings = serializedRows.keys.sorted().compactMap { serializedRows[$0] }
      }
      let json =
        #"{"result":"success","arguments":{"torrents":["#
        + rowStrings.joined(separator: ",")
        + "]}}"
      let response = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"]
        )
      )
      return (Data(json.utf8), response)
    default:
      return try makeIssue628JSON(url: url, object: ["result": "success", "arguments": [:]])
    }
  }
}

private func makeQBitTransport(
  rowsByHash: [String: [String: Any]],
  propertiesByHash: [String: [String: Any]] = [:],
  trackersByHash: [String: [[String: Any]]] = [:]
) -> Issue628MockTransport {
  let serializedRows = rowsByHash.mapValues(makeIssue628JSONString)
  let serializedProps = propertiesByHash.mapValues(makeIssue628JSONData)
  let serializedTrackers = trackersByHash.mapValues(makeIssue628JSONData)
  let defaultProps = makeIssue628JSONData([
    "save_path": "/downloads",
    "is_private": true,
  ])
  let defaultTrackers = makeIssue628JSONData([
    [
      "url": "https://tracker.example/announce",
      "status": 2,
      "num_seeds": 1,
      "num_peers": 0,
    ]
  ])
  return Issue628MockTransport { request in
    let url = try #require(request.url)
    let path = url.path
    if path.hasSuffix("/auth/login") {
      let resp = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Set-Cookie": "SID=issue628; Path=/; HttpOnly"]
        )
      )
      return (Data("Ok.".utf8), resp)
    }
    if path.hasSuffix("/app/webapiVersion") {
      let resp = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
      )
      return (Data("2.11.4".utf8), resp)
    }
    if path.hasSuffix("/torrents/info") {
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let hashesParam = components?.queryItems?.first(where: { $0.name == "hashes" })?.value
      let rowStrings: [String]
      if let hashesParam {
        let wanted = Set(hashesParam.split(separator: "|").map(String.init))
        rowStrings = serializedRows.filter { wanted.contains($0.key) }.map(\.value)
      } else {
        rowStrings = serializedRows.keys.sorted().compactMap { serializedRows[$0] }
      }
      let json = "[" + rowStrings.joined(separator: ",") + "]"
      let resp = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"]
        )
      )
      return (Data(json.utf8), resp)
    }
    if path.hasSuffix("/torrents/properties") {
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let hash = components?.queryItems?.first(where: { $0.name == "hash" })?.value ?? ""
      let data = serializedProps[hash] ?? defaultProps
      let resp = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"]
        )
      )
      return (data, resp)
    }
    if path.hasSuffix("/torrents/trackers") {
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let hash = components?.queryItems?.first(where: { $0.name == "hash" })?.value ?? ""
      let data = serializedTrackers[hash] ?? defaultTrackers
      let resp = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"]
        )
      )
      return (data, resp)
    }
    let resp = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )
    return (Data("".utf8), resp)
  }
}

private func outcome(
  for id: TorrentID,
  in report: FleetBatchExecutionResult
) -> FleetBatchItemOutcome? {
  report.serverResults.flatMap(\.outcomes).first { $0.torrentID == id }
}

private func qBitMutationHashes(
  in transport: Issue628MockTransport,
  pathSuffix: String
) -> [String] {
  transport.requests(pathSuffix: pathSuffix).flatMap { entry -> [String] in
    guard let range = entry.body.range(of: "hashes=") else { return [] }
    let value =
      String(entry.body[range.upperBound...])
      .split(separator: "&", maxSplits: 1)
      .first
      .map(String.init) ?? ""
    let decoded = value.removingPercentEncoding ?? value
    return decoded.split(separator: "|").map(String.init)
  }
}

@Suite("Issue #628: Reject Fleet mutations when fresh status or H&R evidence is missing")
struct Issue628FleetMissingEvidenceTests {
  // MARK: - Transmission Status Evidence

  @Test("Transmission skips resume, pause, and verify when fresh status is missing or unknown")
  func transmissionSkipsMissingOrUnknownStatusAcrossChunks() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx Status")
    let missingID = makeIssue628Hash(1)
    let validID = makeIssue628Hash(2)
    let unknownID = makeIssue628Hash(3)

    let cases: [(FleetBatchActionKind, TorrentStatus, Int, String)] = [
      (.resume, .stopped, 0, "torrent-start"),
      (.pause, .seed, 6, "torrent-stop"),
      (.verify, .seed, 6, "torrent-verify"),
    ]

    for (action, previewStatus, validWireStatus, rpcMethod) in cases {
      let rows: [String: [String: Any]] = [
        missingID.rawValue: makeTransmissionTorrent(
          hash: missingID, numericID: 1, name: "Missing", status: nil
        ),
        validID.rawValue: makeTransmissionTorrent(
          hash: validID, numericID: 2, name: "Valid", status: validWireStatus
        ),
        unknownID.rawValue: makeTransmissionTorrent(
          hash: unknownID, numericID: 3, name: "Unknown", status: 99
        ),
      ]
      let transport = makeTransmissionTransport(rowsByHash: rows)
      let backend = TransmissionRPCClient(profile: profile, transport: transport)
      let targets = [
        makeIssue628Target(profile: profile, id: missingID, name: "Missing", status: previewStatus),
        makeIssue628Target(profile: profile, id: validID, name: "Valid", status: previewStatus),
        makeIssue628Target(profile: profile, id: unknownID, name: "Unknown", status: previewStatus),
      ]
      let preview = makeIssue628Preview(action: action, profile: profile, targets: targets)
      let report = await FleetBatchExecutor.execute(
        preview: preview,
        config: FleetBatchExecutionConfig(
          maxChunkSizePerRequest: 1,
          ptSafeModeEnabled: false,
          hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
        ),
        dependencies: makeIssue628Dependencies(
          profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
        )
      )

      let missingOutcome = try #require(outcome(for: missingID, in: report))
      let validOutcome = try #require(outcome(for: validID, in: report))
      let unknownOutcome = try #require(outcome(for: unknownID, in: report))
      #expect(missingOutcome.status == .skipped)
      #expect(missingOutcome.skipReason == .unverifiedTarget)
      #expect(validOutcome.status == .confirmed)
      #expect(unknownOutcome.status == .skipped)
      #expect(unknownOutcome.skipReason == .unverifiedTarget)
      #expect(transport.transmissionMutationIDs(method: rpcMethod) == [2])
    }
  }

  // MARK: - qBittorrent Status Evidence

  @Test("qBittorrent skips resume, pause, and verify when fresh state is missing or unknown")
  func qbittorrentSkipsMissingOrUnknownStatusAcrossChunks() async throws {
    let profile = makeIssue628Profile(engine: .qbittorrent, name: "qBit Status")
    let missingID = makeIssue628Hash(11)
    let validID = makeIssue628Hash(12)
    let unknownID = makeIssue628Hash(13)

    let cases: [(FleetBatchActionKind, TorrentStatus, String, String)] = [
      (.resume, .stopped, "stoppedUP", "/torrents/start"),
      (.pause, .seed, "uploading", "/torrents/stop"),
      (.verify, .seed, "uploading", "/torrents/recheck"),
    ]

    for (action, previewStatus, validState, pathSuffix) in cases {
      let rows: [String: [String: Any]] = [
        missingID.rawValue: makeQBitTorrent(
          hash: missingID, name: "Missing", state: nil
        ),
        validID.rawValue: makeQBitTorrent(
          hash: validID, name: "Valid", state: validState
        ),
        unknownID.rawValue: makeQBitTorrent(
          hash: unknownID, name: "Unknown", state: "futureUnknownState"
        ),
      ]
      let transport = makeQBitTransport(rowsByHash: rows)
      let backend = QBittorrentBackend(profile: profile, transport: transport)
      let targets = [
        makeIssue628Target(profile: profile, id: missingID, name: "Missing", status: previewStatus),
        makeIssue628Target(profile: profile, id: validID, name: "Valid", status: previewStatus),
        makeIssue628Target(profile: profile, id: unknownID, name: "Unknown", status: previewStatus),
      ]
      let preview = makeIssue628Preview(action: action, profile: profile, targets: targets)
      let report = await FleetBatchExecutor.execute(
        preview: preview,
        config: FleetBatchExecutionConfig(
          maxChunkSizePerRequest: 1,
          ptSafeModeEnabled: false,
          hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
        ),
        dependencies: makeIssue628Dependencies(
          profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
        )
      )

      let missingOutcome = try #require(outcome(for: missingID, in: report))
      let validOutcome = try #require(outcome(for: validID, in: report))
      let unknownOutcome = try #require(outcome(for: unknownID, in: report))
      #expect(missingOutcome.status == .skipped)
      #expect(missingOutcome.skipReason == .unverifiedTarget)
      #expect(validOutcome.status == .confirmed)
      #expect(unknownOutcome.status == .skipped)
      #expect(unknownOutcome.skipReason == .unverifiedTarget)
      #expect(qBitMutationHashes(in: transport, pathSuffix: pathSuffix) == [validID.rawValue])
    }
  }

  // MARK: - Transmission H&R Evidence

  @Test("Transmission pause skips missing H&R fields in first and later chunks")
  func transmissionPauseSkipsIncompleteHREvidenceAcrossChunks() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx HR")
    let missingCompletionID = makeIssue628Hash(21)
    let validSatisfiedID = makeIssue628Hash(22)
    let missingProgressID = makeIssue628Hash(23)
    let zeroSizeSeedingID = makeIssue628Hash(24)
    let missingSeedingID = makeIssue628Hash(25)
    let missingRatioID = makeIssue628Hash(26)

    let rows: [String: [String: Any]] = [
      missingCompletionID.rawValue: makeTransmissionTorrent(
        hash: missingCompletionID,
        numericID: 21,
        name: "NoCompletion",
        status: 4,
        percentDone: 0.5,
        totalSize: nil,
        sizeWhenDone: nil,
        leftUntilDone: nil
      ),
      validSatisfiedID.rawValue: makeTransmissionTorrent(
        hash: validSatisfiedID, numericID: 22, name: "ValidSatisfied", status: 6
      ),
      missingProgressID.rawValue: makeTransmissionTorrent(
        hash: missingProgressID, numericID: 23, name: "NoProgress", status: 4, percentDone: nil
      ),
      zeroSizeSeedingID.rawValue: makeTransmissionTorrent(
        hash: zeroSizeSeedingID,
        numericID: 24,
        name: "ZeroSizeSeeding",
        status: 6,
        percentDone: 1.0,
        totalSize: 0,
        sizeWhenDone: 0,
        leftUntilDone: 0
      ),
      missingSeedingID.rawValue: makeTransmissionTorrent(
        hash: missingSeedingID,
        numericID: 25,
        name: "NoSeedingTime",
        status: 6,
        secondsSeeding: nil
      ),
      missingRatioID.rawValue: makeTransmissionTorrent(
        hash: missingRatioID, numericID: 26, name: "NoRatio", status: 6, uploadRatio: nil
      ),
    ]
    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let transport = makeTransmissionTransport(rowsByHash: rows)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let targets = [
      makeIssue628Target(
        profile: profile, id: missingCompletionID, name: "NoCompletion", status: .download,
        hrState: .pendingCompletion
      ),
      makeIssue628Target(
        profile: profile, id: validSatisfiedID, name: "ValidSatisfied", status: .seed,
        hrState: .satisfied
      ),
      makeIssue628Target(
        profile: profile, id: missingProgressID, name: "NoProgress", status: .download,
        hrState: .pendingCompletion
      ),
      makeIssue628Target(
        profile: profile, id: zeroSizeSeedingID, name: "ZeroSizeSeeding", status: .seed,
        hrState: .satisfied
      ),
      makeIssue628Target(
        profile: profile, id: missingSeedingID, name: "NoSeedingTime", status: .seed,
        hrState: .satisfied
      ),
      makeIssue628Target(
        profile: profile, id: missingRatioID, name: "NoRatio", status: .seed,
        hrState: .satisfied
      ),
    ]
    let preview = makeIssue628Preview(
      action: .pause, profile: profile, targets: targets, policy: policy
    )
    let report = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
      )
    )

    let unverifiedIDs = [
      missingCompletionID, missingProgressID, zeroSizeSeedingID, missingSeedingID, missingRatioID,
    ]
    for id in unverifiedIDs {
      let item = try #require(outcome(for: id, in: report))
      #expect(item.status == .skipped)
      #expect(item.skipReason == .hitAndRunUnverified)
    }
    #expect(outcome(for: validSatisfiedID, in: report)?.status == .confirmed)
    #expect(transport.transmissionMutationIDs(method: "torrent-stop") == [22])
  }

  @Test("Transmission pause skips missing trackerStats when tracker overrides are configured")
  func transmissionPauseSkipsMissingTrackersForOverrides() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx Override")
    let missingTrackersID = makeIssue628Hash(27)
    let validID = makeIssue628Hash(28)

    let override = TrackerHitAndRunOverride(
      trackerHost: "tracker.example",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 72, targetRatio: 1.0)
    )
    let policy = makeIssue628HRPolicy(
      minSeedHours: nil,
      targetRatio: nil,
      privateTorrentsOnly: false,
      overrides: [override]
    )
    let rows: [String: [String: Any]] = [
      missingTrackersID.rawValue: makeTransmissionTorrent(
        hash: missingTrackersID,
        numericID: 27,
        name: "NoTrackers",
        status: 6,
        secondsSeeding: 100,
        uploadRatio: 0.1,
        includeTrackerStats: false
      ),
      validID.rawValue: makeTransmissionTorrent(
        hash: validID,
        numericID: 28,
        name: "Valid",
        status: 6,
        secondsSeeding: 400_000,
        uploadRatio: 2.0,
        includeTrackerStats: true
      ),
    ]
    let transport = makeTransmissionTransport(rowsByHash: rows)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let targets = [
      makeIssue628Target(
        profile: profile, id: missingTrackersID, name: "NoTrackers", status: .seed),
      makeIssue628Target(profile: profile, id: validID, name: "Valid", status: .seed),
    ]
    let preview = makeIssue628Preview(
      action: .pause, profile: profile, targets: targets, policy: policy
    )
    let report = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
      )
    )

    let missingOutcome = try #require(outcome(for: missingTrackersID, in: report))
    #expect(missingOutcome.status == .skipped)
    #expect(missingOutcome.skipReason == .hitAndRunUnverified)
    #expect(outcome(for: validID, in: report)?.status == .confirmed)
    #expect(transport.transmissionMutationIDs(method: "torrent-stop") == [28])
  }

  @Test("Transmission pause fails closed when isPrivate is omitted")
  func transmissionPauseFailsClosedOnMissingPrivacy() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx Privacy")
    let protectedUnknownPrivacyID = makeIssue628Hash(29)
    let missingCompletionID = makeIssue628Hash(30)
    let explicitPublicID = makeIssue628Hash(31)

    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let rows: [String: [String: Any]] = [
      protectedUnknownPrivacyID.rawValue: makeTransmissionTorrent(
        hash: protectedUnknownPrivacyID,
        numericID: 29,
        name: "UnknownPrivacyLowSeed",
        status: 6,
        secondsSeeding: 60,
        uploadRatio: 0.1,
        isPrivate: nil
      ),
      missingCompletionID.rawValue: makeTransmissionTorrent(
        hash: missingCompletionID,
        numericID: 30,
        name: "UnknownPrivacyNoCompletion",
        status: 4,
        percentDone: 0.5,
        totalSize: nil,
        sizeWhenDone: nil,
        leftUntilDone: nil,
        isPrivate: nil
      ),
      explicitPublicID.rawValue: makeTransmissionTorrent(
        hash: explicitPublicID,
        numericID: 31,
        name: "ExplicitPublic",
        status: 6,
        percentDone: nil,
        totalSize: nil,
        sizeWhenDone: nil,
        leftUntilDone: nil,
        secondsSeeding: nil,
        uploadRatio: nil,
        isPrivate: false
      ),
    ]
    let transport = makeTransmissionTransport(rowsByHash: rows)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let targets = [
      makeIssue628Target(
        profile: profile, id: protectedUnknownPrivacyID, name: "UnknownPrivacyLowSeed",
        status: .seed
      ),
      makeIssue628Target(
        profile: profile, id: missingCompletionID, name: "UnknownPrivacyNoCompletion",
        status: .download
      ),
      makeIssue628Target(
        profile: profile, id: explicitPublicID, name: "ExplicitPublic", status: .seed
      ),
    ]
    let preview = makeIssue628Preview(
      action: .pause, profile: profile, targets: targets, policy: policy
    )
    let report = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
      )
    )

    let protectedOutcome = try #require(outcome(for: protectedUnknownPrivacyID, in: report))
    #expect(protectedOutcome.status == .skipped)
    if case .hitAndRunProtected = protectedOutcome.skipReason {
      // Expected fail-closed protection.
    } else {
      let reasonText = String(describing: protectedOutcome.skipReason)
      Issue.record("Expected hitAndRunProtected, got \(reasonText)")
    }
    let unverifiedOutcome = try #require(outcome(for: missingCompletionID, in: report))
    #expect(unverifiedOutcome.status == .skipped)
    #expect(unverifiedOutcome.skipReason == .hitAndRunUnverified)
    #expect(outcome(for: explicitPublicID, in: report)?.status == .confirmed)
    #expect(transport.transmissionMutationIDs(method: "torrent-stop") == [31])
  }

  // MARK: - qBittorrent H&R Evidence

  @Test("qBittorrent pause skips missing H&R fields in first and later chunks")
  func qbittorrentPauseSkipsIncompleteHREvidenceAcrossChunks() async throws {
    let profile = makeIssue628Profile(engine: .qbittorrent, name: "qBit HR")
    let missingCompletionID = makeIssue628Hash(41)
    let validSatisfiedID = makeIssue628Hash(42)
    let missingProgressID = makeIssue628Hash(43)
    let zeroSizeSeedingID = makeIssue628Hash(44)
    let missingSeedingID = makeIssue628Hash(45)
    let missingRatioID = makeIssue628Hash(46)

    let rows: [String: [String: Any]] = [
      missingCompletionID.rawValue: makeQBitTorrent(
        hash: missingCompletionID,
        name: "NoCompletion",
        state: "downloading",
        progress: 0.5,
        size: nil,
        totalSize: nil,
        amountLeft: nil
      ),
      validSatisfiedID.rawValue: makeQBitTorrent(
        hash: validSatisfiedID, name: "ValidSatisfied", state: "uploading"
      ),
      missingProgressID.rawValue: makeQBitTorrent(
        hash: missingProgressID, name: "NoProgress", state: "downloading", progress: nil
      ),
      zeroSizeSeedingID.rawValue: makeQBitTorrent(
        hash: zeroSizeSeedingID,
        name: "ZeroSizeSeeding",
        state: "uploading",
        progress: 1.0,
        size: 0,
        totalSize: 0,
        amountLeft: 0
      ),
      missingSeedingID.rawValue: makeQBitTorrent(
        hash: missingSeedingID, name: "NoSeedingTime", state: "uploading", seedingTime: nil
      ),
      missingRatioID.rawValue: makeQBitTorrent(
        hash: missingRatioID, name: "NoRatio", state: "uploading", ratio: nil
      ),
    ]
    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let transport = makeQBitTransport(rowsByHash: rows)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = [
      makeIssue628Target(
        profile: profile, id: missingCompletionID, name: "NoCompletion", status: .download,
        hrState: .pendingCompletion
      ),
      makeIssue628Target(
        profile: profile, id: validSatisfiedID, name: "ValidSatisfied", status: .seed,
        hrState: .satisfied
      ),
      makeIssue628Target(
        profile: profile, id: missingProgressID, name: "NoProgress", status: .download,
        hrState: .pendingCompletion
      ),
      makeIssue628Target(
        profile: profile, id: zeroSizeSeedingID, name: "ZeroSizeSeeding", status: .seed,
        hrState: .satisfied
      ),
      makeIssue628Target(
        profile: profile, id: missingSeedingID, name: "NoSeedingTime", status: .seed,
        hrState: .satisfied
      ),
      makeIssue628Target(
        profile: profile, id: missingRatioID, name: "NoRatio", status: .seed,
        hrState: .satisfied
      ),
    ]
    let preview = makeIssue628Preview(
      action: .pause, profile: profile, targets: targets, policy: policy
    )
    let report = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
      )
    )

    let unverifiedIDs = [
      missingCompletionID, missingProgressID, zeroSizeSeedingID, missingSeedingID, missingRatioID,
    ]
    for id in unverifiedIDs {
      let item = try #require(outcome(for: id, in: report))
      #expect(item.status == .skipped)
      #expect(item.skipReason == .hitAndRunUnverified)
    }
    #expect(outcome(for: validSatisfiedID, in: report)?.status == .confirmed)
    #expect(
      qBitMutationHashes(in: transport, pathSuffix: "/torrents/stop") == [validSatisfiedID.rawValue]
    )
  }

  @Test("Retry preview clears observedStatus when live status telemetry is missing")
  func retryPreviewDoesNotSynthesizeStoppedStatus() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx Retry")
    let failedID = makeIssue628Hash(51)
    let record = BatchOperationRecord(
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .resume,
      items: [
        BatchOperationItem(torrentID: failedID, status: .failed, failureCategory: .timeout)
      ]
    )
    let rows: [String: [String: Any]] = [
      failedID.rawValue: makeTransmissionTorrent(
        hash: failedID, numericID: 51, name: "NoStatus", status: nil
      )
    ]
    let transport = makeTransmissionTransport(rowsByHash: rows)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )
    guard case .ready(let preview) = outcome else {
      Issue.record("Expected ready preview, got \(outcome)")
      return
    }
    #expect(preview.serverGroups.first?.items.first?.target.observedStatus == nil)
  }

  @Test("Non-finite progress marks telemetry.progress false in qBittorrent snapshot")
  func nonFiniteQBitProgressMarksTelemetryUnavailable() throws {
    let hash = makeIssue628Hash(61)
    let data = try JSONSerialization.data(
      withJSONObject: makeQBitTorrent(hash: hash, name: "NaNProgress", state: "downloading")
    )
    let patch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: data)
    var snapshot = QBittorrentTorrentSnapshot(hash: hash.rawValue, patch: patch)
    snapshot.progress = .nan
    let torrent = snapshot.toTorrent()
    #expect(torrent.telemetry.progress == false)
    #expect(torrent.percentDone == 0)
  }

  // MARK: - Negative Completion & Zero-Size Positive-Progress Guards

  @Test("Transmission pause skips negative completion and zero-size positive progress")
  func transmissionPauseSkipsNegativeAndContradictoryCompletion() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx Neg")
    let negSizeID = makeIssue628Hash(71)
    let negLeftID = makeIssue628Hash(72)
    let zeroSizeMidProgressID = makeIssue628Hash(73)
    let metadataDownloadID = makeIssue628Hash(74)

    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let rows: [String: [String: Any]] = [
      negSizeID.rawValue: makeTransmissionTorrent(
        hash: negSizeID,
        numericID: 71,
        name: "NegSizeWhenDone",
        status: 6,
        percentDone: 1.0,
        totalSize: 1024,
        sizeWhenDone: -1,
        leftUntilDone: 0,
        secondsSeeding: 60,
        uploadRatio: 0.1
      ),
      negLeftID.rawValue: makeTransmissionTorrent(
        hash: negLeftID,
        numericID: 72,
        name: "NegLeftUntilDone",
        status: 6,
        percentDone: 1.0,
        totalSize: 1024,
        sizeWhenDone: 1024,
        leftUntilDone: -1,
        secondsSeeding: 60,
        uploadRatio: 0.1
      ),
      zeroSizeMidProgressID.rawValue: makeTransmissionTorrent(
        hash: zeroSizeMidProgressID,
        numericID: 73,
        name: "ZeroSizeMidProgress",
        status: 4,
        percentDone: 0.5,
        totalSize: 0,
        sizeWhenDone: 0,
        leftUntilDone: 0,
        secondsSeeding: 60,
        uploadRatio: 0.1
      ),
      metadataDownloadID.rawValue: makeTransmissionTorrent(
        hash: metadataDownloadID,
        numericID: 74,
        name: "MetadataDownload",
        status: 4,
        percentDone: 0.0,
        totalSize: 0,
        sizeWhenDone: 0,
        leftUntilDone: 0,
        secondsSeeding: 0,
        uploadRatio: 0.0
      ),
    ]
    let transport = makeTransmissionTransport(rowsByHash: rows)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let targets = [
      makeIssue628Target(profile: profile, id: negSizeID, name: "NegSizeWhenDone", status: .seed),
      makeIssue628Target(profile: profile, id: negLeftID, name: "NegLeftUntilDone", status: .seed),
      makeIssue628Target(
        profile: profile, id: zeroSizeMidProgressID, name: "ZeroSizeMidProgress", status: .download
      ),
      makeIssue628Target(
        profile: profile, id: metadataDownloadID, name: "MetadataDownload", status: .download
      ),
    ]
    let preview = makeIssue628Preview(
      action: .pause, profile: profile, targets: targets, policy: policy
    )
    let report = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
      )
    )

    for id in [negSizeID, negLeftID, zeroSizeMidProgressID] {
      let item = try #require(outcome(for: id, in: report))
      #expect(item.status == .skipped)
      #expect(item.skipReason == .hitAndRunUnverified)
    }
    #expect(outcome(for: metadataDownloadID, in: report)?.status == .confirmed)
    #expect(transport.transmissionMutationIDs(method: "torrent-stop") == [74])
  }

  @Test("qBittorrent pause skips negative completion and zero-size positive progress")
  func qbittorrentPauseSkipsNegativeAndContradictoryCompletion() async throws {
    let profile = makeIssue628Profile(engine: .qbittorrent, name: "qBit Neg")
    let negSizeID = makeIssue628Hash(81)
    let negLeftID = makeIssue628Hash(82)
    let zeroSizeMidProgressID = makeIssue628Hash(83)
    let metadataDownloadID = makeIssue628Hash(84)

    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let rows: [String: [String: Any]] = [
      negSizeID.rawValue: makeQBitTorrent(
        hash: negSizeID,
        name: "NegSize",
        state: "uploading",
        progress: 1.0,
        size: -1,
        totalSize: 1024,
        amountLeft: 0,
        seedingTime: 60,
        ratio: 0.1
      ),
      negLeftID.rawValue: makeQBitTorrent(
        hash: negLeftID,
        name: "NegAmountLeft",
        state: "uploading",
        progress: 1.0,
        size: 1024,
        totalSize: 1024,
        amountLeft: -1,
        seedingTime: 60,
        ratio: 0.1
      ),
      zeroSizeMidProgressID.rawValue: makeQBitTorrent(
        hash: zeroSizeMidProgressID,
        name: "ZeroSizeMidProgress",
        state: "downloading",
        progress: 0.5,
        size: 0,
        totalSize: 0,
        amountLeft: 0,
        seedingTime: 60,
        ratio: 0.1
      ),
      metadataDownloadID.rawValue: makeQBitTorrent(
        hash: metadataDownloadID,
        name: "MetadataDownload",
        state: "downloading",
        progress: 0.0,
        size: 0,
        totalSize: 0,
        amountLeft: 0,
        seedingTime: 0,
        ratio: 0.0
      ),
    ]
    let transport = makeQBitTransport(rowsByHash: rows)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = [
      makeIssue628Target(profile: profile, id: negSizeID, name: "NegSize", status: .seed),
      makeIssue628Target(profile: profile, id: negLeftID, name: "NegAmountLeft", status: .seed),
      makeIssue628Target(
        profile: profile, id: zeroSizeMidProgressID, name: "ZeroSizeMidProgress", status: .download
      ),
      makeIssue628Target(
        profile: profile, id: metadataDownloadID, name: "MetadataDownload", status: .download
      ),
    ]
    let preview = makeIssue628Preview(
      action: .pause, profile: profile, targets: targets, policy: policy
    )
    let report = await FleetBatchExecutor.execute(
      preview: preview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: backend, logStore: InMemoryBatchOperationLogStore()
      )
    )

    for id in [negSizeID, negLeftID, zeroSizeMidProgressID] {
      let item = try #require(outcome(for: id, in: report))
      #expect(item.status == .skipped)
      #expect(item.skipReason == .hitAndRunUnverified)
    }
    #expect(outcome(for: metadataDownloadID, in: report)?.status == .confirmed)
    #expect(
      qBitMutationHashes(in: transport, pathSuffix: "/torrents/stop")
        == [metadataDownloadID.rawValue]
    )
  }

  @Test("qBittorrent delta apply clears hasAmountLeft when amount_left becomes negative")
  func qbittorrentDeltaApplyRejectsNegativeAmountLeft() throws {
    let hash = makeIssue628Hash(85)
    let initialData = try JSONSerialization.data(
      withJSONObject: makeQBitTorrent(hash: hash, name: "DeltaNeg", state: "uploading")
    )
    let initialPatch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: initialData)
    var snapshot = QBittorrentTorrentSnapshot(hash: hash.rawValue, patch: initialPatch)
    #expect(snapshot.toTorrent().telemetry.completion == true)

    let deltaData = Data(#"{"amount_left": -1}"#.utf8)
    let deltaPatch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: deltaData)
    snapshot.apply(deltaPatch)
    #expect(snapshot.hasAmountLeft == false)
    #expect(snapshot.toTorrent().telemetry.completion == false)
  }

  // MARK: - Stateful Later-Chunk (chunkStart > 0) Revalidation

  @Test("Transmission chunk 2 revalidation skips missing status and H&R evidence")
  func transmissionLaterChunkRevalidationSkipsIncompleteEvidence() async throws {
    let profile = makeIssue628Profile(engine: .transmission, name: "Tx Chunk2")
    let firstID = makeIssue628Hash(91)
    let secondID = makeIssue628Hash(92)

    // 1) Resume: initial fetch returns both stopped; chunk 2 fetch omits status for item 2.
    let resumeFetchCount = Issue628Counter()
    let resumeInitial = [
      makeIssue628JSONString(
        makeTransmissionTorrent(hash: firstID, numericID: 91, name: "First", status: 0)
      ),
      makeIssue628JSONString(
        makeTransmissionTorrent(hash: secondID, numericID: 92, name: "Second", status: 0)
      ),
    ]
    let resumeChunk2Second = makeIssue628JSONString(
      makeTransmissionTorrent(hash: secondID, numericID: 92, name: "Second", status: nil)
    )
    let resumeTransport = Issue628MockTransport { request in
      let url = try #require(request.url)
      let body = request.httpBody ?? Data()
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      if obj["method"] as? String == "torrent-get" {
        let count = resumeFetchCount.incrementAndGet()
        let rows = count == 1 ? resumeInitial : [resumeChunk2Second]
        let json =
          #"{"result":"success","arguments":{"torrents":["#
          + rows.joined(separator: ",") + "]}}"
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (Data(json.utf8), resp)
      }
      return try makeIssue628JSON(url: url, object: ["result": "success", "arguments": [:]])
    }
    let resumeBackend = TransmissionRPCClient(profile: profile, transport: resumeTransport)
    let resumePreview = makeIssue628Preview(
      action: .resume,
      profile: profile,
      targets: [
        makeIssue628Target(profile: profile, id: firstID, name: "First", status: .stopped),
        makeIssue628Target(profile: profile, id: secondID, name: "Second", status: .stopped),
      ]
    )
    let resumeReport = await FleetBatchExecutor.execute(
      preview: resumePreview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: resumeBackend, logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(resumeFetchCount.value >= 2)
    #expect(outcome(for: firstID, in: resumeReport)?.status == .confirmed)
    let secondResume = try #require(outcome(for: secondID, in: resumeReport))
    #expect(secondResume.status == .skipped)
    #expect(secondResume.skipReason == .unverifiedTarget)
    #expect(resumeTransport.transmissionMutationIDs(method: "torrent-start") == [91])

    // 2) Pause with H&R: initial fetch returns both complete; chunk 2 omits completion fields.
    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let pauseFetchCount = Issue628Counter()
    let pauseInitial = [
      makeIssue628JSONString(
        makeTransmissionTorrent(hash: firstID, numericID: 91, name: "First", status: 6)
      ),
      makeIssue628JSONString(
        makeTransmissionTorrent(hash: secondID, numericID: 92, name: "Second", status: 6)
      ),
    ]
    let pauseChunk2Second = makeIssue628JSONString(
      makeTransmissionTorrent(
        hash: secondID,
        numericID: 92,
        name: "Second",
        status: 4,
        percentDone: 0.5,
        totalSize: nil,
        sizeWhenDone: nil,
        leftUntilDone: nil
      )
    )
    let pauseTransport = Issue628MockTransport { request in
      let url = try #require(request.url)
      let body = request.httpBody ?? Data()
      let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      if obj["method"] as? String == "torrent-get" {
        let count = pauseFetchCount.incrementAndGet()
        let rows = count == 1 ? pauseInitial : [pauseChunk2Second]
        let json =
          #"{"result":"success","arguments":{"torrents":["#
          + rows.joined(separator: ",") + "]}}"
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (Data(json.utf8), resp)
      }
      return try makeIssue628JSON(url: url, object: ["result": "success", "arguments": [:]])
    }
    let pauseBackend = TransmissionRPCClient(profile: profile, transport: pauseTransport)
    let pausePreview = makeIssue628Preview(
      action: .pause,
      profile: profile,
      targets: [
        makeIssue628Target(profile: profile, id: firstID, name: "First", status: .seed),
        makeIssue628Target(profile: profile, id: secondID, name: "Second", status: .seed),
      ],
      policy: policy
    )
    let pauseReport = await FleetBatchExecutor.execute(
      preview: pausePreview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: pauseBackend, logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(pauseFetchCount.value >= 2)
    #expect(outcome(for: firstID, in: pauseReport)?.status == .confirmed)
    let secondPause = try #require(outcome(for: secondID, in: pauseReport))
    #expect(secondPause.status == .skipped)
    #expect(secondPause.skipReason == .hitAndRunUnverified)
    #expect(pauseTransport.transmissionMutationIDs(method: "torrent-stop") == [91])
  }

  @Test("qBittorrent chunk 2 revalidation skips unknown state and H&R evidence")
  func qbittorrentLaterChunkRevalidationSkipsIncompleteEvidence() async throws {
    let profile = makeIssue628Profile(engine: .qbittorrent, name: "qBit Chunk2")
    let firstID = makeIssue628Hash(93)
    let secondID = makeIssue628Hash(94)

    let defaultProps = makeIssue628JSONData(["save_path": "/downloads", "is_private": true])
    let defaultTrackers = makeIssue628JSONData([
      ["url": "https://tracker.example/announce", "status": 2, "num_seeds": 1, "num_peers": 0]
    ])

    // 1) Resume: initial fetch returns both stopped; chunk 2 returns unknown state for item 2.
    let resumeFetchCount = Issue628Counter()
    let resumeInitial = [
      makeIssue628JSONString(makeQBitTorrent(hash: firstID, name: "First", state: "stoppedUP")),
      makeIssue628JSONString(makeQBitTorrent(hash: secondID, name: "Second", state: "stoppedUP")),
    ]
    let resumeChunk2Second = makeIssue628JSONString(
      makeQBitTorrent(hash: secondID, name: "Second", state: "futureUnknownState")
    )
    let resumeTransport = Issue628MockTransport { request in
      let url = try #require(request.url)
      let path = url.path
      if path.hasSuffix("/auth/login") {
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "SID=issue628c2; Path=/; HttpOnly"]
          )
        )
        return (Data("Ok.".utf8), resp)
      }
      if path.hasSuffix("/app/webapiVersion") {
        let resp = try #require(
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        )
        return (Data("2.11.4".utf8), resp)
      }
      if path.hasSuffix("/torrents/info") {
        let count = resumeFetchCount.incrementAndGet()
        let rows = count == 1 ? resumeInitial : [resumeChunk2Second]
        let json = "[" + rows.joined(separator: ",") + "]"
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (Data(json.utf8), resp)
      }
      if path.hasSuffix("/torrents/properties") {
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (defaultProps, resp)
      }
      if path.hasSuffix("/torrents/trackers") {
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (defaultTrackers, resp)
      }
      let resp = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
      )
      return (Data("".utf8), resp)
    }
    let resumeBackend = QBittorrentBackend(profile: profile, transport: resumeTransport)
    let resumePreview = makeIssue628Preview(
      action: .resume,
      profile: profile,
      targets: [
        makeIssue628Target(profile: profile, id: firstID, name: "First", status: .stopped),
        makeIssue628Target(profile: profile, id: secondID, name: "Second", status: .stopped),
      ]
    )
    let resumeReport = await FleetBatchExecutor.execute(
      preview: resumePreview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: resumeBackend, logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(resumeFetchCount.value >= 2)
    #expect(outcome(for: firstID, in: resumeReport)?.status == .confirmed)
    let secondResume = try #require(outcome(for: secondID, in: resumeReport))
    #expect(secondResume.status == .skipped)
    #expect(secondResume.skipReason == .unverifiedTarget)
    #expect(
      qBitMutationHashes(in: resumeTransport, pathSuffix: "/torrents/start") == [firstID.rawValue]
    )

    // 2) Pause with H&R: initial fetch returns both complete; chunk 2 omits completion fields.
    let policy = makeIssue628HRPolicy(minSeedHours: 72, targetRatio: 1.0)
    let pauseFetchCount = Issue628Counter()
    let pauseInitial = [
      makeIssue628JSONString(makeQBitTorrent(hash: firstID, name: "First", state: "uploading")),
      makeIssue628JSONString(makeQBitTorrent(hash: secondID, name: "Second", state: "uploading")),
    ]
    let pauseChunk2Second = makeIssue628JSONString(
      makeQBitTorrent(
        hash: secondID,
        name: "Second",
        state: "downloading",
        progress: 0.5,
        size: nil,
        totalSize: nil,
        amountLeft: nil
      )
    )
    let pauseTransport = Issue628MockTransport { request in
      let url = try #require(request.url)
      let path = url.path
      if path.hasSuffix("/auth/login") {
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "SID=issue628c2p; Path=/; HttpOnly"]
          )
        )
        return (Data("Ok.".utf8), resp)
      }
      if path.hasSuffix("/app/webapiVersion") {
        let resp = try #require(
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        )
        return (Data("2.11.4".utf8), resp)
      }
      if path.hasSuffix("/torrents/info") {
        let count = pauseFetchCount.incrementAndGet()
        let rows = count == 1 ? pauseInitial : [pauseChunk2Second]
        let json = "[" + rows.joined(separator: ",") + "]"
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (Data(json.utf8), resp)
      }
      if path.hasSuffix("/torrents/properties") {
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (defaultProps, resp)
      }
      if path.hasSuffix("/torrents/trackers") {
        let resp = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
          )
        )
        return (defaultTrackers, resp)
      }
      let resp = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
      )
      return (Data("".utf8), resp)
    }
    let pauseBackend = QBittorrentBackend(profile: profile, transport: pauseTransport)
    let pausePreview = makeIssue628Preview(
      action: .pause,
      profile: profile,
      targets: [
        makeIssue628Target(profile: profile, id: firstID, name: "First", status: .seed),
        makeIssue628Target(profile: profile, id: secondID, name: "Second", status: .seed),
      ],
      policy: policy
    )
    let pauseReport = await FleetBatchExecutor.execute(
      preview: pausePreview,
      config: FleetBatchExecutionConfig(
        maxChunkSizePerRequest: 1,
        ptSafeModeEnabled: false,
        hitAndRunPolicy: policy
      ),
      dependencies: makeIssue628Dependencies(
        profile: profile, backend: pauseBackend, logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(pauseFetchCount.value >= 2)
    #expect(outcome(for: firstID, in: pauseReport)?.status == .confirmed)
    let secondPause = try #require(outcome(for: secondID, in: pauseReport))
    #expect(secondPause.status == .skipped)
    #expect(secondPause.skipReason == .hitAndRunUnverified)
    #expect(
      qBitMutationHashes(in: pauseTransport, pathSuffix: "/torrents/stop") == [firstID.rawValue]
    )
  }
}

private final class Issue628Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = 0

  var value: Int {
    lock.withLock { storage }
  }

  func incrementAndGet() -> Int {
    lock.withLock {
      storage += 1
      return storage
    }
  }
}
