import Foundation
import Testing

@testable import PurePTCore

private final class Issue312MockTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest, Data?) async throws -> (Data, URLResponse)

  private let lock = NSLock()
  private let handler: Handler
  private var recordedRequests: [URLRequest] = []
  private var recordedBodies: [Data?] = []

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody
    lock.withLock {
      recordedRequests.append(request)
      recordedBodies.append(body)
    }
    return try await handler(request, body)
  }

  func requestPaths() -> [String] {
    lock.withLock { recordedRequests.compactMap { $0.url?.path } }
  }

  func requestBodies() -> [Data?] {
    lock.withLock { recordedBodies }
  }
}

private func makeIssue312HTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
  HTTPURLResponse(
    url: url,
    statusCode: statusCode,
    httpVersion: "HTTP/1.1",
    headerFields: ["Content-Type": "application/json"]
  ) ?? HTTPURLResponse()
}

private func makeIssue312JSONResponse(url: URL, json: String) -> (Data, URLResponse) {
  (Data(json.utf8), makeIssue312HTTPResponse(url: url))
}

private func makeIssue312QBitProfile() -> ServerProfile {
  ServerProfile(
    name: "qBittorrent Test",
    host: "127.0.0.1",
    port: 8080,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeIssue312TransmissionProfile() -> ServerProfile {
  ServerProfile(
    name: "Transmission Test",
    host: "127.0.0.1",
    port: 9091,
    rpcPath: "/transmission/rpc",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .transmission
  )
}

private final class LockedStringValue: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: String

  init(_ initial: String) {
    self.storage = initial
  }

  var value: String {
    get { lock.withLock { storage } }
    set { lock.withLock { storage = newValue } }
  }
}

private final class LockedInt64Value: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Int64

  init(_ initial: Int64) {
    self.storage = initial
  }

  var value: Int64 {
    get { lock.withLock { storage } }
    set { lock.withLock { storage = newValue } }
  }
}

@Suite("Issue #312: qBittorrent free space verification")
struct Issue312FreeSpaceTests {
  @Test("Cold cache returns unknown space for distinct path without calling sync/maindata")
  func coldCacheDistinctPathReturnsUnknown() async throws {
    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(url: url, json: #"{"save_path":"/volA/downloads"}"#)
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeIssue312JSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":987654321}}"#
        )
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    let result = try await backend.getFreeSpace(path: "/volB/movies")

    #expect(result.path == "/volB/movies")
    #expect(!result.hasKnownFreeSpace)
    #expect(result.sizeBytes == -1)
    #expect(result.hasSufficientSpace(for: 1_000_000_000_000))
    #expect(result.shortfallBytes(for: 1_000_000_000_000) == 0)
    #expect(!transport.requestPaths().contains { $0.hasSuffix("/sync/maindata") })
  }

  @Test("Warm cache reports default-volume space only for matching normalized save path")
  func warmCacheDistinctAndSubdirectoryPathsReturnUnknown() async throws {
    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(url: url, json: #"{"save_path":"/volA/downloads"}"#)
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeIssue312JSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":987654321}}"#
        )
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    let otherVolume = try await backend.getFreeSpace(path: "/volB/movies")
    #expect(!otherVolume.hasKnownFreeSpace)
    #expect(otherVolume.sizeBytes == -1)
    #expect(otherVolume.shortfallBytes(for: 2_000_000_000) == 0)

    let subdirectory = try await backend.getFreeSpace(path: "/volA/downloads/subdir")
    #expect(!subdirectory.hasKnownFreeSpace)
    #expect(subdirectory.sizeBytes == -1)

    let exact = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(exact.hasKnownFreeSpace)
    #expect(exact.sizeBytes == 987_654_321)

    let trailingSlash = try await backend.getFreeSpace(path: "/volA/downloads/")
    #expect(trailingSlash.hasKnownFreeSpace)
    #expect(trailingSlash.sizeBytes == 987_654_321)
  }

  @Test("Changed default save path invalidates old path and refreshes space for new path")
  func changedDefaultSavePathRefreshesFreeSpace() async throws {
    let currentSavePath = LockedStringValue("/volA/downloads")
    let currentFreeBytes = LockedInt64Value(111_111_111)
    let maindataCount = LockedInt64Value(0)

    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(
          url: url,
          json: "{\"save_path\":\"\(currentSavePath.value)\"}"
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        maindataCount.value += 1
        let free = currentFreeBytes.value
        let json = """
          {"rid":1,"full_update":true,"server_state":{"free_space_on_disk":\(free)}}
          """
        return makeIssue312JSONResponse(url: url, json: json)
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    #expect(maindataCount.value == 1)

    let initialVolA = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(initialVolA.sizeBytes == 111_111_111)
    #expect(maindataCount.value == 2)

    let cachedVolA = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(cachedVolA.sizeBytes == 111_111_111)
    #expect(maindataCount.value == 2)

    // Switch default save path externally on the daemon.
    currentSavePath.value = "/volB/storage"
    currentFreeBytes.value = 222_222_222

    let staleVolA = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(!staleVolA.hasKnownFreeSpace)
    #expect(staleVolA.sizeBytes == -1)

    let refreshedVolB = try await backend.getFreeSpace(path: "/volB/storage")
    #expect(refreshedVolB.hasKnownFreeSpace)
    #expect(refreshedVolB.sizeBytes == 222_222_222)
    #expect(maindataCount.value == 3)

    // Subsequent call for the new default path reuses the refreshed cache.
    let cachedVolB = try await backend.getFreeSpace(path: "/volB/storage")
    #expect(cachedVolB.sizeBytes == 222_222_222)
    #expect(maindataCount.value == 3)
  }

  @Test("Missing or empty save_path fails closed with unknown free space")
  func missingOrEmptySavePathFailsClosed() async throws {
    let prefsJSON = LockedStringValue("{}")
    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(url: url, json: prefsJSON.value)
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeIssue312JSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":987654321}}"#
        )
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    let missing = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(!missing.hasKnownFreeSpace)
    #expect(missing.sizeBytes == -1)

    prefsJSON.value = #"{"save_path":"   "}"#
    let empty = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(!empty.hasKnownFreeSpace)
    #expect(empty.sizeBytes == -1)
  }

  @Test("Missing server_state on default-path refresh clears stale path and returns unknown")
  func missingServerStateOnRefreshReturnsUnknown() async throws {
    let currentSavePath = LockedStringValue("/volA/downloads")
    let includeServerState = LockedInt64Value(1)

    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(
          url: url,
          json: "{\"save_path\":\"\(currentSavePath.value)\"}"
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        if includeServerState.value == 1 {
          return makeIssue312JSONResponse(
            url: url,
            json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":111}}"#
          )
        }
        return makeIssue312JSONResponse(url: url, json: #"{"rid":1,"full_update":true}"#)
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    let first = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(first.sizeBytes == 111)

    currentSavePath.value = "/volB/storage"
    includeServerState.value = 0
    let unknown = try await backend.getFreeSpace(path: "/volB/storage")
    #expect(!unknown.hasKnownFreeSpace)
    #expect(unknown.sizeBytes == -1)
  }

  @Test("Transmission getFreeSpace remains path-specific for distinct destinations")
  func transmissionRemainsPathSpecific() async throws {
    let transport = Issue312MockTransport { request, body in
      let url = try #require(request.url)
      let payload = try #require(body)
      let object = try #require(
        try JSONSerialization.jsonObject(with: payload) as? [String: Any]
      )
      #expect(object["method"] as? String == "free-space")
      let args = try #require(object["arguments"] as? [String: Any])
      let path = try #require(args["path"] as? String)
      let freeBytes: Int64 = path == "/volA/downloads" ? 555_000_000 : 12_000_000
      let response = """
        {"result":"success","arguments":{"path":"\(path)","size-bytes":\(freeBytes)}}
        """
      return makeIssue312JSONResponse(url: url, json: response)
    }

    let client = TransmissionRPCClient(
      profile: makeIssue312TransmissionProfile(),
      transport: transport
    )
    let volA = try await client.getFreeSpace(path: "/volA/downloads")
    let volB = try await client.getFreeSpace(path: "/volB/movies")

    #expect(volA.path == "/volA/downloads")
    #expect(volA.sizeBytes == 555_000_000)
    #expect(volB.path == "/volB/movies")
    #expect(volB.sizeBytes == 12_000_000)
    #expect(transport.requestBodies().count == 2)
  }

  @Test("PushNotificationEventTracker ignores unknown FreeSpaceResult")
  func pushEventTrackerIgnoresUnknownFreeSpace() {
    var tracker = PushNotificationEventTracker()
    let settings = PushNotificationSettings(
      isEnabled: true,
      channels: [PushChannelConfig(name: "Hook", kind: .genericWebhook)],
      triggers: PushEventTriggers(lowDiskSpaceThresholdGB: 20),
      cooldownMinutes: 15
    )

    let unknown = FreeSpaceResult(path: "/volB/movies", sizeBytes: -1)
    let event = tracker.recordDiskFreeSpace(
      unknown,
      serverID: UUID(),
      profileName: "qBittorrent",
      settings: settings
    )
    #expect(event == nil)
  }

  @Test("setSession downloadDir round-trip invalidates cached free space for previous path")
  func setSessionRoundTripInvalidatesFreeSpaceCache() async throws {
    let currentSavePath = LockedStringValue("/volA/downloads")
    let currentFreeBytes = LockedInt64Value(111_000_000)
    let maindataCount = LockedInt64Value(0)

    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(
          url: url,
          json: "{\"save_path\":\"\(currentSavePath.value)\"}"
        )
      }
      if url.path.hasSuffix("/app/setPreferences") {
        return (Data("Ok.".utf8), makeIssue312HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/sync/maindata") {
        maindataCount.value += 1
        let free = currentFreeBytes.value
        let json = """
          {"rid":1,"full_update":true,"server_state":{"free_space_on_disk":\(free)}}
          """
        return makeIssue312JSONResponse(url: url, json: json)
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    let initialA = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(initialA.sizeBytes == 111_000_000)
    #expect(maindataCount.value == 2)

    currentSavePath.value = "/volB/storage"
    currentFreeBytes.value = 999_000_000
    try await backend.setSession(SessionUpdate(downloadDir: "/volB/storage"))
    _ = try await backend.getTorrentDelta(target: .all)
    #expect(maindataCount.value == 3)

    // Switch back to /volA before maindata reflects /volA again.
    currentSavePath.value = "/volA/downloads"
    try await backend.setSession(SessionUpdate(downloadDir: "/volA/downloads"))
    currentFreeBytes.value = 111_000_000
    let refreshedA = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(refreshedA.sizeBytes == 111_000_000)
    #expect(maindataCount.value == 4)
  }

  @Test("getFreeSpace refreshes when sync/maindata updates free_space during app/preferences")
  func concurrentSyncInvalidatesFastPath() async throws {
    let gateArmed = LockedInt64Value(0)
    let enteredPrefs = AsyncGate()
    let releasePrefs = AsyncGate()
    let maindataCount = LockedInt64Value(0)

    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        if gateArmed.value == 1 {
          await enteredPrefs.signal()
          await releasePrefs.wait()
        }
        return makeIssue312JSONResponse(url: url, json: #"{"save_path":"/volA/downloads"}"#)
      }
      if url.path.hasSuffix("/sync/maindata") {
        maindataCount.value += 1
        let free: Int64
        switch maindataCount.value {
        case 1: free = 100
        case 2: free = 200
        case 3: free = 999
        default: free = 300
        }
        let json = """
          {"rid":1,"full_update":true,"server_state":{"free_space_on_disk":\(free)}}
          """
        return makeIssue312JSONResponse(url: url, json: json)
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    #expect(maindataCount.value == 1)

    // Warm cache.freeSpaceSavePath so the next probe would hit the fast path if revision matched.
    let warmed = try await backend.getFreeSpace(path: "/volA/downloads")
    #expect(warmed.sizeBytes == 200)
    #expect(maindataCount.value == 2)

    gateArmed.value = 1
    let probeTask = Task {
      try await backend.getFreeSpace(path: "/volA/downloads")
    }
    await enteredPrefs.wait()

    // Concurrent sync/maindata advances freeSpaceRevision before preferences returns.
    _ = try await backend.getTorrentDelta(target: .all)
    #expect(maindataCount.value == 3)
    await releasePrefs.signal()

    let result = try await probeTask.value
    #expect(result.sizeBytes == 300)
    #expect(maindataCount.value == 4)
  }

  @Test("Overlapping getFreeSpace returns unknown after setSession changes save_path")
  func overlappingGetFreeSpaceAbortsOnSetSession() async throws {
    let enteredPrefs = AsyncGate()
    let releasePrefs = AsyncGate()

    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        await enteredPrefs.signal()
        await releasePrefs.wait()
        return makeIssue312JSONResponse(url: url, json: #"{"save_path":"/volA/downloads"}"#)
      }
      if url.path.hasSuffix("/app/setPreferences") {
        return (Data("Ok.".utf8), makeIssue312HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeIssue312JSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":111}}"#
        )
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    let probeTask = Task {
      try await backend.getFreeSpace(path: "/volA/downloads")
    }
    await enteredPrefs.wait()
    try await backend.setSession(SessionUpdate(downloadDir: "/volB/storage"))
    await releasePrefs.signal()

    let result = try await probeTask.value
    #expect(!result.hasKnownFreeSpace)
    #expect(result.sizeBytes == -1)
  }

  @Test("Stale missing server_state response does not clear newer getFreeSpace cache entry")
  func staleMissingServerStateDoesNotClobberNewerCache() async throws {
    let volAEnteredMaindata = AsyncGate()
    let releaseVolAMaindata = AsyncGate()
    let currentSavePath = LockedStringValue("/volA/downloads")
    let volAMaindataDone = LockedInt64Value(0)
    let maindataCalls = LockedInt64Value(0)

    let transport = Issue312MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeIssue312JSONResponse(
          url: url,
          json: "{\"save_path\":\"\(currentSavePath.value)\"}"
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        maindataCalls.value += 1
        let callIndex = maindataCalls.value
        if callIndex == 1 {
          return makeIssue312JSONResponse(
            url: url,
            json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":100}}"#
          )
        }
        if volAMaindataDone.value == 0 {
          volAMaindataDone.value = 1
          await volAEnteredMaindata.signal()
          await releaseVolAMaindata.wait()
          return makeIssue312JSONResponse(url: url, json: #"{"rid":1,"full_update":true}"#)
        }
        return makeIssue312JSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":222}}"#
        )
      }
      return makeIssue312JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue312QBitProfile(),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    let staleTask = Task {
      try await backend.getFreeSpace(path: "/volA/downloads")
    }
    await volAEnteredMaindata.wait()

    currentSavePath.value = "/volB/storage"
    let freshVolB = try await backend.getFreeSpace(path: "/volB/storage")
    #expect(freshVolB.sizeBytes == 222)
    let callsAfterVolB = maindataCalls.value

    await releaseVolAMaindata.signal()
    let staleVolA = try await staleTask.value
    #expect(!staleVolA.hasKnownFreeSpace)

    // /volB cache entry must still be intact (no extra sync/maindata call).
    let cachedVolB = try await backend.getFreeSpace(path: "/volB/storage")
    #expect(cachedVolB.sizeBytes == 222)
    #expect(maindataCalls.value == callsAfterVolB)
  }
}

private actor AsyncGate {
  private var isSignaled = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func signal() {
    isSignaled = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    guard !isSignaled else { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}
