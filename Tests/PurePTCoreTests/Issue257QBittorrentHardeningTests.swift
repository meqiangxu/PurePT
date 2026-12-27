import Foundation
import Testing

@testable import PurePTCore

private func makeIssue257Profile(port: Int = 8080) -> ServerProfile {
  ServerProfile(
    name: "Issue 257 Test",
    host: "127.0.0.1",
    port: port,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeIssue257Hash(index: Int) -> String {
  String(format: "%040x", index)
}

private func makeIssue257HTTPResponse(url: URL, statusCode: Int = 200) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
  )
}

private func makeIssue257JSONResponse(
  url: URL,
  json: String,
  statusCode: Int = 200
) throws -> (Data, HTTPURLResponse) {
  (Data(json.utf8), try makeIssue257HTTPResponse(url: url, statusCode: statusCode))
}

private struct Issue257GateTimeoutError: Error {}

private final class Issue257Signal: @unchecked Sendable {
  private let lock = NSLock()
  private var signaled = false
  private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

  func signal() {
    let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
      signaled = true
      let list = Array(waiters.values)
      waiters.removeAll()
      return list
    }
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait(timeout: Duration = .seconds(10)) async throws {
    let waiterID = UUID()
    let alreadySignaled = lock.withLock { signaled }
    if alreadySignaled { return }

    let timeoutTask = Task {
      try? await Task.sleep(for: timeout)
      let expired = self.lock.withLock { self.waiters.removeValue(forKey: waiterID) }
      expired?.resume(throwing: Issue257GateTimeoutError())
    }
    defer { timeoutTask.cancel() }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let resumeNow = lock.withLock { () -> Bool in
          if signaled { return true }
          waiters[waiterID] = continuation
          return false
        }
        if resumeNow {
          continuation.resume()
        }
      }
    } onCancel: {
      let cancelled = lock.withLock { waiters.removeValue(forKey: waiterID) }
      cancelled?.resume(throwing: CancellationError())
    }
  }
}

private final class Issue257Gate: @unchecked Sendable {
  private let enteredSignal = Issue257Signal()
  private let releaseSignal = Issue257Signal()

  func arriveAndWait() async throws {
    enteredSignal.signal()
    try await releaseSignal.wait()
  }

  func waitUntilEntered(timeout: Duration = .seconds(10)) async throws {
    try await enteredSignal.wait(timeout: timeout)
  }

  func open() {
    releaseSignal.signal()
  }
}

private struct RecordedRequest: Sendable {
  let method: String
  let path: String
  let query: String
  let body: String
}

private final class Issue257MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [RecordedRequest] = []
  private let handler: @Sendable (URLRequest, [RecordedRequest]) async throws -> (Data, URLResponse)

  init(
    handler:
      @escaping @Sendable (URLRequest, [RecordedRequest]) async throws -> (Data, URLResponse)
  ) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let entry = RecordedRequest(
      method: request.httpMethod ?? "GET",
      path: url.path,
      query: url.query ?? "",
      body: request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    )
    let snapshot = lock.withLock { () -> [RecordedRequest] in
      recordedRequests.append(entry)
      return recordedRequests
    }
    return try await handler(request, snapshot)
  }

  func requests() -> [RecordedRequest] {
    lock.withLock { recordedRequests }
  }
}

private func parseHashChunks(from requests: [RecordedRequest]) -> [[String]] {
  requests.compactMap { req -> [String]? in
    guard req.method == "GET", req.path.hasSuffix("/torrents/info") else { return nil }
    var components = URLComponents()
    components.percentEncodedQuery = req.query
    guard
      let value = components.queryItems?.first(where: { $0.name == "hashes" })?.value,
      !value.isEmpty
    else {
      return nil
    }
    return value.split(separator: "|").map(String.init)
  }
}

private func parseFormFields(_ body: String) -> [String: String] {
  var components = URLComponents()
  components.percentEncodedQuery = body
  var result: [String: String] = [:]
  for item in components.queryItems ?? [] {
    result[item.name] = item.value ?? ""
  }
  return result
}

private final class Issue257ModeState: @unchecked Sendable {
  private let lock = NSLock()
  private var mode: String
  private var sequence: [String] = []

  init(initialMode: String = "0") {
    self.mode = initialMode
  }

  func recordAndGetMode() -> String {
    lock.withLock {
      sequence.append("GET")
      return mode
    }
  }

  func recordAndToggle() {
    lock.withLock {
      sequence.append("POST")
      mode = (mode == "0") ? "1" : "0"
    }
  }

  func currentMode() -> String {
    lock.withLock { mode }
  }

  func events() -> [String] {
    lock.withLock { sequence }
  }
}

private final class Issue257BackendBox: @unchecked Sendable {
  private let lock = NSLock()
  private var backend: QBittorrentBackend?

  func set(_ value: QBittorrentBackend?) {
    lock.withLock { backend = value }
  }

  func get() -> QBittorrentBackend? {
    lock.withLock { backend }
  }
}

@Suite("Issue #257 qBittorrent backend hardening")
struct Issue257QBittorrentHardeningTests {
  @Test("setTorrentLabels rejects invalid labels before any RPC mutation")
  func setTorrentLabelsRejectsInvalidLabels() async throws {
    let hash = makeIssue257Hash(index: 1)
    let id = try #require(TorrentID(validating: hash))
    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let json = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(hash)": {
                "name": "Existing",
                "state": "uploading",
                "progress": 1.0,
                "size": 1000,
                "tags": "existing, keep"
              }
            }
          }
          """
        return try makeIssue257JSONResponse(url: url, json: json)
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue257JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"Existing","tags":"existing, keep"}]"#
        )
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)
    let baselineCount = transport.requests().count

    await L10n.withLanguageMode(.english) {
      let invalidInputs: [([String], String)] = [
        (["Movies,TV"], "Labels cannot contain commas."),
        (["Valid", "Bad,Label"], "Labels cannot contain commas."),
        (["   "], "Label cannot be empty."),
        ([""], "Label cannot be empty."),
        (["Valid", "\t\n"], "Label cannot be empty."),
      ]
      for (labels, expectedMessage) in invalidInputs {
        await #expect(
          throws: TransmissionRPCError.invalidArgument(expectedMessage)
        ) {
          try await backend.setTorrentLabels(ids: [id], labels: labels)
        }
      }
    }

    let afterInvalid = Array(transport.requests().dropFirst(baselineCount))
    #expect(afterInvalid.isEmpty)

    // Empty array remains valid and clears existing tags (matching TransmissionRPCClient).
    try await backend.setTorrentLabels(ids: [id], labels: [])
    let afterClear = Array(transport.requests().dropFirst(baselineCount))
    #expect(afterClear.count == 1)
    #expect(afterClear[0].path.hasSuffix("/torrents/removeTags"))
    let removeFields = parseFormFields(afterClear[0].body)
    #expect(removeFields["tags"] == "existing,keep")
  }

  @Test("setTorrentLabels trims and deduplicates valid labels case-insensitively")
  func setTorrentLabelsNormalizesValidLabels() async throws {
    let hash = makeIssue257Hash(index: 2)
    let id = try #require(TorrentID(validating: hash))
    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue257JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"Sample","tags":"old, 4k"}]"#
        )
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
    try await backend.setTorrentLabels(ids: [id], labels: [" Movies ", "4K", "movies"])

    let requests = transport.requests()
    let removeReq = try #require(requests.first { $0.path.hasSuffix("/torrents/removeTags") })
    let addReq = try #require(requests.first { $0.path.hasSuffix("/torrents/addTags") })
    #expect(parseFormFields(removeReq.body)["tags"] == "4k,old")
    #expect(parseFormFields(addReq.body)["tags"] == "4K,Movies")
  }

  @Test("setTorrentLabels chunks >100 unique uncached hashes across torrents/info GETs")
  func setTorrentLabelsChunksHashes() async throws {
    let ids = try (1...225).map { try #require(TorrentID(validating: makeIssue257Hash(index: $0))) }
    let idsWithDuplicates = ids + Array(ids.prefix(10))
    let hash5 = makeIssue257Hash(index: 5)
    let hash150 = makeIssue257Hash(index: 150)
    let hash220 = makeIssue257Hash(index: 220)

    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        var components = URLComponents()
        components.percentEncodedQuery = url.query
        let requested = Set(
          (components.queryItems?.first(where: { $0.name == "hashes" })?.value ?? "")
            .split(separator: "|")
            .map(String.init)
        )
        var items: [String] = []
        for (hash, tag) in [(hash5, "tagA"), (hash150, "tagB"), (hash220, "tagC")]
        where requested.contains(hash) {
          items.append(#"{"hash":"\#(hash)","name":"T","tags":"\#(tag)"}"#)
        }
        return try makeIssue257JSONResponse(url: url, json: "[\(items.joined(separator: ","))]")
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
    try await backend.setTorrentLabels(ids: idsWithDuplicates, labels: ["newTag"])

    let requests = transport.requests()
    let chunks = parseHashChunks(from: requests)
    #expect(chunks.map(\.count) == [100, 100, 25])
    #expect(Set(chunks.flatMap { $0 }) == Set(ids.map(\.rawValue)))

    let removeReq = try #require(requests.first { $0.path.hasSuffix("/torrents/removeTags") })
    let addReq = try #require(requests.first { $0.path.hasSuffix("/torrents/addTags") })
    #expect(parseFormFields(removeReq.body)["tags"] == "tagA,tagB,tagC")
    #expect(parseFormFields(addReq.body)["tags"] == "newTag")
  }

  @Test("fetchInspectorTorrents chunks >100 uncached hashes across torrents/info GETs")
  func fetchInspectorTorrentsChunksHashes() async throws {
    let ids = try (1...225).map { try #require(TorrentID(validating: makeIssue257Hash(index: $0))) }
    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue257JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue257JSONResponse(url: url, json: "{}")
      }
      if url.path.hasSuffix("/torrents/info") {
        var components = URLComponents()
        components.percentEncodedQuery = url.query
        let hashes = (components.queryItems?.first(where: { $0.name == "hashes" })?.value ?? "")
          .split(separator: "|")
          .map(String.init)
        let items = hashes.map { hash in
          #"{"hash":"\#(hash)","name":"Torrent","state":"uploading","size":100,"progress":1.0}"#
        }
        return try makeIssue257JSONResponse(url: url, json: "[\(items.joined(separator: ","))]")
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
    let torrents = try await backend.getTorrents(
      ids: ids,
      includeFiles: false,
      includeFileStats: false,
      includePeers: false,
      includePieces: false
    )

    let chunks = parseHashChunks(from: transport.requests())
    #expect(chunks.map(\.count) == [100, 100, 25])
    #expect(Set(chunks.flatMap { $0 }) == Set(ids.map(\.rawValue)))
    #expect(torrents.count == 225)
  }

  @Test("shareLimitSnapshots chunks >100 uncached hashes across torrents/info GETs")
  func shareLimitSnapshotsChunksHashes() async throws {
    let ids = try (1...225).map { try #require(TorrentID(validating: makeIssue257Hash(index: $0))) }
    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), try makeIssue257HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("5.0.0".utf8), try makeIssue257HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/torrents/info") {
        var components = URLComponents()
        components.percentEncodedQuery = url.query
        let hashes = (components.queryItems?.first(where: { $0.name == "hashes" })?.value ?? "")
          .split(separator: "|")
          .map(String.init)
        let items = hashes.map { hash in
          """
          {"hash":"\(hash)","name":"T","ratio_limit":-2,"seeding_time_limit":-2,\
          "inactive_seeding_time_limit":-2}
          """
        }
        return try makeIssue257JSONResponse(url: url, json: "[\(items.joined(separator: ","))]")
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
    try await backend.setTorrentSeedingLimits(
      ids: ids,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2.5)
    )

    let chunks = parseHashChunks(from: transport.requests())
    #expect(chunks.map(\.count) == [100, 100, 25])
    #expect(Set(chunks.flatMap { $0 }) == Set(ids.map(\.rawValue)))
    #expect(transport.requests().contains { $0.path.hasSuffix("/torrents/setShareLimits") })
  }

  @Test("concurrent setSession altSpeedEnabled=true calls serialize and leave Turtle Mode ON")
  func concurrentAltSpeedEnableSerializes() async throws {
    let modeState = Issue257ModeState(initialMode: "0")
    let firstGetGate = Issue257Gate()
    let secondQueued = Issue257Signal()
    let getCounter = Issue257Counter()

    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        let mode = modeState.recordAndGetMode()
        if getCounter.increment() == 1 {
          try await firstGetGate.arriveAndWait()
        }
        return (Data(mode.utf8), try makeIssue257HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/toggleSpeedLimitsMode") {
        modeState.recordAndToggle()
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(
      profile: makeIssue257Profile(),
      transport: transport,
      beforeRequestSnapshot: nil,
      onAltSpeedUpdateQueued: { secondQueued.signal() },
      retrySleep: { try await Task.sleep(nanoseconds: $0) }
    )

    let task1 = Task {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: true))
    }
    try await firstGetGate.waitUntilEntered()

    let task2 = Task {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: true))
    }
    try await secondQueued.wait()
    firstGetGate.open()

    try await task1.value
    try await task2.value

    #expect(modeState.currentMode() == "1")
    #expect(modeState.events() == ["GET", "POST", "GET"])
  }

  @Test("concurrent opposite altSpeedEnabled updates serialize deterministically")
  func concurrentOppositeAltSpeedUpdatesSerialize() async throws {
    let modeState = Issue257ModeState(initialMode: "0")
    let firstGetGate = Issue257Gate()
    let secondQueued = Issue257Signal()
    let getCounter = Issue257Counter()

    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        let mode = modeState.recordAndGetMode()
        if getCounter.increment() == 1 {
          try await firstGetGate.arriveAndWait()
        }
        return (Data(mode.utf8), try makeIssue257HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/toggleSpeedLimitsMode") {
        modeState.recordAndToggle()
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(
      profile: makeIssue257Profile(),
      transport: transport,
      beforeRequestSnapshot: nil,
      onAltSpeedUpdateQueued: { secondQueued.signal() },
      retrySleep: { try await Task.sleep(nanoseconds: $0) }
    )

    let task1 = Task {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: true))
    }
    try await firstGetGate.waitUntilEntered()

    let task2 = Task {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: false))
    }
    try await secondQueued.wait()
    firstGetGate.open()

    try await task1.value
    try await task2.value

    #expect(modeState.currentMode() == "0")
    #expect(modeState.events() == ["GET", "POST", "GET", "POST"])
  }

  @Test("cancelling a queued altSpeedEnabled update does not deadlock subsequent updates")
  func cancellingQueuedAltSpeedUpdateReleasesSlot() async throws {
    let modeState = Issue257ModeState(initialMode: "0")
    let firstGetGate = Issue257Gate()
    let secondQueued = Issue257Signal()
    let getCounter = Issue257Counter()

    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        let mode = modeState.recordAndGetMode()
        if getCounter.increment() == 1 {
          try await firstGetGate.arriveAndWait()
        }
        return (Data(mode.utf8), try makeIssue257HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/toggleSpeedLimitsMode") {
        modeState.recordAndToggle()
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(
      profile: makeIssue257Profile(),
      transport: transport,
      beforeRequestSnapshot: nil,
      onAltSpeedUpdateQueued: { secondQueued.signal() },
      retrySleep: { try await Task.sleep(nanoseconds: $0) }
    )

    let task1 = Task {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: true))
    }
    try await firstGetGate.waitUntilEntered()

    let cancelledTask = Task {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: false))
    }
    try await secondQueued.wait()
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
      try await cancelledTask.value
    }

    firstGetGate.open()
    try await task1.value
    #expect(modeState.currentMode() == "1")

    try await backend.setSession(SessionUpdate(altSpeedEnabled: false))
    #expect(modeState.currentMode() == "0")
    #expect(modeState.events() == ["GET", "POST", "GET", "POST"])
  }

  @Test("setSession rejects malformed speedLimitsMode bodies without toggling and accepts 0/1")
  func setSessionRejectsMalformedSpeedLimitsMode() async throws {
    let malformedPayloads: [Data] = [
      Data("".utf8),
      Data("   \n".utf8),
      Data("2".utf8),
      Data("true".utf8),
      Data("<html>error passkey=secret123</html>".utf8),
      Data([0xFF, 0xFE]),
    ]

    for payload in malformedPayloads {
      let transport = Issue257MockTransport { request, _ in
        let url = try #require(request.url)
        if url.path.hasSuffix("/transfer/speedLimitsMode") {
          return (payload, try makeIssue257HTTPResponse(url: url))
        }
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)

      do {
        try await backend.setSession(SessionUpdate(altSpeedEnabled: true))
        Issue.record("Expected decodingError for malformed speedLimitsMode payload.")
      } catch let error as TransmissionRPCError {
        guard case .decodingError(let detail) = error else {
          Issue.record("Expected decodingError, got \(error).")
          continue
        }
        #expect(!detail.contains("secret123"))
      }

      #expect(
        !transport.requests().contains { $0.path.hasSuffix("/transfer/toggleSpeedLimitsMode") })
    }

    // Whitespace-padded valid values continue to succeed.
    for (raw, desired, expectToggle) in [("0\n", false, false), (" 1 ", false, true)] {
      let transport = Issue257MockTransport { request, _ in
        let url = try #require(request.url)
        if url.path.hasSuffix("/transfer/speedLimitsMode") {
          return (Data(raw.utf8), try makeIssue257HTTPResponse(url: url))
        }
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
      try await backend.setSession(SessionUpdate(altSpeedEnabled: desired))
      let toggled = transport.requests().contains {
        $0.path.hasSuffix("/transfer/toggleSpeedLimitsMode")
      }
      #expect(toggled == expectToggle)
    }
  }

  @Test("getSession rejects malformed speedLimitsMode bodies and accepts 0/1")
  func getSessionRejectsMalformedSpeedLimitsMode() async throws {
    let malformedPayloads: [Data] = [
      Data("".utf8),
      Data("   \n".utf8),
      Data("2".utf8),
      Data("true".utf8),
      Data("<html>error passkey=secret123</html>".utf8),
      Data([0xFF, 0xFE]),
    ]

    for payload in malformedPayloads {
      let transport = Issue257MockTransport { request, _ in
        let url = try #require(request.url)
        if url.path.hasSuffix("/app/preferences") {
          return try makeIssue257JSONResponse(
            url: url,
            json: #"{"dht": false, "pex": false, "lsd": false, "save_path": "/downloads"}"#
          )
        }
        if url.path.hasSuffix("/transfer/speedLimitsMode") {
          return (payload, try makeIssue257HTTPResponse(url: url))
        }
        if url.path.hasSuffix("/app/webapiVersion") {
          return (Data("2.11.0".utf8), try makeIssue257HTTPResponse(url: url))
        }
        if url.path.hasSuffix("/app/version") {
          return (Data("5.0.0".utf8), try makeIssue257HTTPResponse(url: url))
        }
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)

      do {
        _ = try await backend.getSession()
        Issue.record("Expected decodingError for malformed speedLimitsMode payload.")
      } catch let error as TransmissionRPCError {
        guard case .decodingError(let detail) = error else {
          Issue.record("Expected decodingError, got \(error).")
          continue
        }
        #expect(!detail.contains("secret123"))
      }
    }

    for (raw, expected) in [("0\n", false), (" 1 ", true)] {
      let transport = Issue257MockTransport { request, _ in
        let url = try #require(request.url)
        if url.path.hasSuffix("/app/preferences") {
          return try makeIssue257JSONResponse(
            url: url,
            json: #"{"dht": false, "pex": false, "lsd": false, "save_path": "/downloads"}"#
          )
        }
        if url.path.hasSuffix("/transfer/speedLimitsMode") {
          return (Data(raw.utf8), try makeIssue257HTTPResponse(url: url))
        }
        if url.path.hasSuffix("/app/webapiVersion") {
          return (Data("2.11.0".utf8), try makeIssue257HTTPResponse(url: url))
        }
        if url.path.hasSuffix("/app/version") {
          return (Data("5.0.0".utf8), try makeIssue257HTTPResponse(url: url))
        }
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      let backend = QBittorrentBackend(profile: makeIssue257Profile(), transport: transport)
      let session = try await backend.getSession()
      #expect(session.altSpeedEnabled == expected)
    }
  }

  @Test("setSession aborts altSpeedEnabled toggle when profile changes between GET and POST")
  func setSessionRejectsProfileChangeBeforeToggle() async throws {
    let backendBox = Issue257BackendBox()
    defer { backendBox.set(nil) }
    let profileA = makeIssue257Profile(port: 8080)
    let profileB = makeIssue257Profile(port: 9090)
    let getFinished = Issue257Signal()

    let transport = Issue257MockTransport { request, _ in
      let url = try #require(request.url)
      if url.port == 9090 {
        return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        getFinished.signal()
        return (Data("0".utf8), try makeIssue257HTTPResponse(url: url))
      }
      return (Data("Ok.".utf8), try makeIssue257HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(
      profile: profileA,
      transport: transport,
      beforeRequestSnapshot: { endpoint in
        guard endpoint == "transfer/toggleSpeedLimitsMode" else { return }
        try? await getFinished.wait()
        await backendBox.get()?.updateProfile(profileB)
      },
      retrySleep: { try await Task.sleep(nanoseconds: $0) }
    )
    backendBox.set(backend)

    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await backend.setSession(SessionUpdate(altSpeedEnabled: true))
    }
    #expect(!transport.requests().contains { $0.path.hasSuffix("/transfer/toggleSpeedLimitsMode") })
  }
}

private final class Issue257Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func increment() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }
}
