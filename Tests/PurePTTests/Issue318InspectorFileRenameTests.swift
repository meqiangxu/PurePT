import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue318ControlledClock: @unchecked Sendable {
  private let lock = NSLock()
  private var currentDate: Date

  init(_ date: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
    currentDate = date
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

private final class Issue318AppStateTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var middleFileName: String = "old.mp4"
  private var recordedFileRequests: [Bool] = []
  private var handler:
    @Sendable (URLRequest, String, inout [Bool]) throws -> (Data, HTTPURLResponse)

  init(
    handler:
      @escaping @Sendable (URLRequest, String, inout [Bool]) throws -> (Data, HTTPURLResponse)
  ) {
    self.handler = handler
  }

  func setMiddleFileName(_ name: String) {
    lock.withLock { middleFileName = name }
  }

  func takeRecordedFileRequests() -> [Bool] {
    lock.withLock {
      let copy = recordedFileRequests
      recordedFileRequests = []
      return copy
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try lock.withLock {
      try handler(request, middleFileName, &recordedFileRequests)
    }
  }
}

private func makeIssue318AppHTTPResponse(
  url: URL,
  statusCode: Int = 200,
  headers: [String: String] = [:]
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
  )
}

@Suite("Issue 318 AppState Inspector File Rename Tests")
struct Issue318InspectorFileRenameAppStateTests {
  @Test("AppState reuses qBittorrent file paths returned alongside stats before interval elapses")
  @MainActor
  func qbittorrentStatsPollUpdatesRenamedFilePathsImmediately() async throws {
    let hash = "0123456789abcdef0123456789abcdef01234567"
    let clock = Issue318ControlledClock()
    let transport = Issue318AppStateTransport { request, middleName, fileRequests in
      let url = try #require(request.url)
      let path = url.path
      if path.hasSuffix("/api/v2/auth/login") {
        return (
          Data("Ok.".utf8),
          try makeIssue318AppHTTPResponse(url: url, headers: ["Set-Cookie": "SID=sid-318; Path=/"])
        )
      }
      if path.hasSuffix("/api/v2/app/preferences") {
        let payload = #"{"save_path":"/downloads","dht":false,"pex":false,"lsd":false}"#
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/transfer/speedLimitsMode") {
        return (Data("0".utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/app/version") {
        return (Data("v5.0.3".utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/app/webapiVersion") {
        return (Data("2.11.0".utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/transfer/info") {
        let payload = #"{"dl_info_speed":0,"up_info_speed":0,"connection_status":"connected"}"#
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/sync/maindata") {
        let payload = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(hash)": {
                "name": "Sample",
                "size": 126,
                "progress": 0.5,
                "state": "downloading",
                "save_path": "/downloads"
              }
            },
            "server_state": {}
          }
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/info") {
        let payload = """
          [
            {
              "hash": "\(hash)",
              "name": "Sample",
              "size": 126,
              "progress": 0.5,
              "state": "downloading",
              "save_path": "/downloads"
            }
          ]
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/files") {
        fileRequests.append(true)
        let payload = """
          [
            {"index": 0, "name": "A", "size": 42, "progress": 1.0, "priority": 1},
            {"index": 1, "name": "\(middleName)", "size": 42, "progress": 0.5, "priority": 1},
            {"index": 2, "name": "Z", "size": 42, "progress": 0.0, "priority": 0}
          ]
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/trackers") {
        return (Data("[]".utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/properties") {
        let payload =
          #"{"save_path":"/downloads","piece_size":64,"pieces_num":2,"is_private":true}"#
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/sync/torrentPeers") {
        return (Data("{\"peers\":{}}".utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/pieceStates") {
        return (Data("[2,2]".utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      return (Data("{}".utf8), try makeIssue318AppHTTPResponse(url: url))
    }

    let profile = ServerProfile(
      name: "qBit-App-318",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue318-qbit")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )
    defer { state.stopPolling() }

    _ = await state.refresh()
    #expect(state.connectionState.isConnected)
    let id = TorrentID(hash)
    state.isInspectorPresented = true
    state.selectedTorrentIDs = [id]
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "old.mp4", "Z"])

    // Advance only 2s (< inspectorFilePathRefreshInterval), rename middle file on daemon.
    let initialRefreshTime = try #require(state.selectedTorrentFilesLastRefreshedAt)
    clock.advance(by: 2)
    transport.setMiddleFileName("renamed.mp4")
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "renamed.mp4", "Z"])
    let updatedRefreshTime = try #require(state.selectedTorrentFilesLastRefreshedAt)
    #expect(updatedRefreshTime == initialRefreshTime.addingTimeInterval(2))
  }

  @Test("AppState refreshes Transmission file paths once refresh interval elapses")
  @MainActor
  func transmissionInspectorPeriodicallyRefreshesFilePaths() async throws {
    let hash = "abcdef0123456789abcdef0123456789abcdef01"
    let clock = Issue318ControlledClock()
    let transport = Issue318AppStateTransport { request, middleName, fileRequests in
      let url = try #require(request.url)
      let body = request.httpBody ?? Data()
      let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let method = json["method"] as? String ?? ""
      let args = json["arguments"] as? [String: Any] ?? [:]

      if method == "session-get" {
        let payload = """
          {
            "result": "success",
            "arguments": {
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false
            }
          }
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if method == "session-stats" {
        let payload = """
          {
            "result": "success",
            "arguments": {
              "activeTorrentCount": 1,
              "pausedTorrentCount": 0,
              "torrentCount": 1,
              "downloadSpeed": 0,
              "uploadSpeed": 0
            }
          }
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if method == "torrent-get" {
        let fields = args["fields"] as? [String] ?? []
        let wantsFiles = fields.contains("files")
        let wantsStats = fields.contains("fileStats")
        if wantsStats || wantsFiles {
          fileRequests.append(wantsFiles)
        }
        var torrentObj: [String: Any] = [
          "id": 1,
          "hashString": hash,
          "name": "Sample",
          "totalSize": 126,
          "percentDone": 0.5,
          "status": 4,
          "downloadDir": "/downloads",
        ]
        if wantsFiles {
          torrentObj["files"] = [
            ["name": "A", "length": 42, "bytesCompleted": 42],
            ["name": middleName, "length": 42, "bytesCompleted": 21],
            ["name": "Z", "length": 42, "bytesCompleted": 0],
          ]
        }
        if wantsStats {
          torrentObj["fileStats"] = [
            ["bytesCompleted": 42, "wanted": true, "priority": 0],
            ["bytesCompleted": 21, "wanted": true, "priority": 0],
            ["bytesCompleted": 0, "wanted": false, "priority": 0],
          ]
        }
        let response: [String: Any] = [
          "result": "success",
          "arguments": ["torrents": [torrentObj]],
        ]
        let data = try JSONSerialization.data(withJSONObject: response)
        return (data, try makeIssue318AppHTTPResponse(url: url))
      }
      return (
        Data("{\"result\":\"success\",\"arguments\":{}}".utf8),
        try makeIssue318AppHTTPResponse(url: url)
      )
    }

    let profile = ServerProfile(
      name: "TR-App-318",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .transmission
    )
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue318-tr")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )
    defer { state.stopPolling() }

    _ = await state.refresh()
    #expect(state.connectionState.isConnected)
    let id = TorrentID(hash)
    state.isInspectorPresented = true
    state.selectedTorrentIDs = [id]
    _ = transport.takeRecordedFileRequests()

    // Initial inspector load requests static files.
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(transport.takeRecordedFileRequests() == [true])
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "old.mp4", "Z"])

    // Rename on daemon and poll before interval elapses -> stats-only (no static files request).
    clock.advance(by: 5)
    transport.setMiddleFileName("renamed.mp4")
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(transport.takeRecordedFileRequests() == [false])
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "old.mp4", "Z"])

    // Advance past inspectorFilePathRefreshInterval -> requests static files and updates path.
    clock.advance(by: AppState.inspectorFilePathRefreshInterval)
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(transport.takeRecordedFileRequests() == [true])
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "renamed.mp4", "Z"])
  }

  @Test("Paused idle poll skips before interval and wakes on expiry or backward clock jump")
  @MainActor
  func pausedIdlePollWakesOnPathRefreshIntervalAndClockRollback() async throws {
    let hash = "fedcba9876543210fedcba9876543210fedcba98"
    let clock = Issue318ControlledClock()
    let transport = Issue318AppStateTransport { request, middleName, fileRequests in
      let url = try #require(request.url)
      let body = request.httpBody ?? Data()
      let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let method = json["method"] as? String ?? ""
      let args = json["arguments"] as? [String: Any] ?? [:]

      if method == "session-get" {
        let payload = """
          {
            "result": "success",
            "arguments": {
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false
            }
          }
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if method == "session-stats" {
        let payload = """
          {
            "result": "success",
            "arguments": {
              "activeTorrentCount": 0,
              "pausedTorrentCount": 1,
              "torrentCount": 1,
              "downloadSpeed": 0,
              "uploadSpeed": 0
            }
          }
          """
        return (Data(payload.utf8), try makeIssue318AppHTTPResponse(url: url))
      }
      if method == "torrent-get" {
        let fields = args["fields"] as? [String] ?? []
        let wantsFiles = fields.contains("files")
        let wantsStats = fields.contains("fileStats")
        let wantsPieces = fields.contains("pieces")
        let wantsPeers = fields.contains("peers")
        if wantsStats || wantsFiles {
          fileRequests.append(wantsFiles)
        }
        var torrentObj: [String: Any] = [
          "id": 7,
          "hashString": hash,
          "name": "PausedSample",
          "totalSize": 126,
          "percentDone": 1.0,
          "leftUntilDone": 0,
          "status": 0,
          "peersConnected": 0,
          "downloadDir": "/downloads",
        ]
        if wantsFiles {
          torrentObj["files"] = [
            ["name": "A", "length": 42, "bytesCompleted": 42],
            ["name": middleName, "length": 42, "bytesCompleted": 42],
            ["name": "Z", "length": 42, "bytesCompleted": 42],
          ]
        }
        if wantsStats {
          torrentObj["fileStats"] = [
            ["bytesCompleted": 42, "wanted": true, "priority": 0],
            ["bytesCompleted": 42, "wanted": true, "priority": 0],
            ["bytesCompleted": 42, "wanted": true, "priority": 0],
          ]
        }
        if wantsPeers {
          torrentObj["peers"] = []
        }
        if wantsPieces {
          torrentObj["pieces"] = Data([0xC0]).base64EncodedString()
          torrentObj["pieceCount"] = 2
          torrentObj["pieceSize"] = 64
        }
        let isDelta = args["ids"] as? String == "recently-active"
        let arguments: [String: Any] =
          isDelta
          ? ["torrents": [], "removed": []]
          : ["torrents": [torrentObj]]
        let response: [String: Any] = ["result": "success", "arguments": arguments]
        let data = try JSONSerialization.data(withJSONObject: response)
        return (data, try makeIssue318AppHTTPResponse(url: url))
      }
      return (
        Data("{\"result\":\"success\",\"arguments\":{}}".utf8),
        try makeIssue318AppHTTPResponse(url: url)
      )
    }

    let profile = ServerProfile(
      name: "TR-Idle-318",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .transmission
    )
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue318-idle")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )
    defer { state.stopPolling() }

    _ = await state.refresh()
    #expect(state.connectionState.isConnected)
    let id = TorrentID(hash)
    state.isInspectorPresented = true
    state.selectedTorrentIDs = [id]
    _ = transport.takeRecordedFileRequests()

    // Initial inspector fetch populates files, stats, peers, and piece map.
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(transport.takeRecordedFileRequests() == [true])
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "old.mp4", "Z"])

    // Unchanged idle delta before interval elapses skips inspector detail refresh.
    clock.advance(by: 5)
    transport.setMiddleFileName("renamed-idle.mp4")
    _ = await state.refresh()
    #expect(transport.takeRecordedFileRequests().isEmpty)
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "old.mp4", "Z"])

    // Once interval elapses, idle poll wakes up and fetches updated file paths.
    clock.advance(by: AppState.inspectorFilePathRefreshInterval)
    _ = await state.refresh()
    #expect(transport.takeRecordedFileRequests() == [true])
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "renamed-idle.mp4", "Z"])

    // Backward clock jump (elapsed < 0) also wakes up and refreshes file paths.
    clock.advance(by: -5)
    transport.setMiddleFileName("renamed-rollback.mp4")
    _ = await state.refresh()
    #expect(transport.takeRecordedFileRequests() == [true])
    #expect(state.selectedTorrentFiles.map(\.name) == ["A", "renamed-rollback.mp4", "Z"])
  }

  @Test("localFilesKey and hardlinkInspectionKey invalidate on middle-file rename")
  @MainActor
  func inspectorKeysInvalidateOnMiddleFileRename() throws {
    let hash = "1111111111111111111111111111111111111111"
    let profile = ServerProfile(
      name: "Local-318",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .transmission
    )
    let torrentJSON = """
      {
        "id": "\(hash)",
        "hashString": "\(hash)",
        "name": "Sample",
        "status": 0,
        "percentDone": 1.0,
        "totalSize": 126,
        "leftUntilDone": 0,
        "downloadDir": "/downloads"
      }
      """
    let torrent = try JSONDecoder().decode(Torrent.self, from: Data(torrentJSON.utf8))
    let oldFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 42),
      TorrentFile(name: "old.mp4", length: 42, bytesCompleted: 42),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 42),
    ]
    let renamedFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 42),
      TorrentFile(name: "renamed.mp4", length: 42, bytesCompleted: 42),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 42),
    ]
    let store = InspectorFileTreeCacheStore()
    let oldSnapshot = store.resolve(
      identityKey: torrent.stableIdentityKey,
      files: oldFiles,
      fileStats: [],
      searchQuery: "",
      expandedDirIDs: []
    )
    let oldLocalKey = TorrentInspectorView.makeLocalFilesKey(
      for: torrent,
      visibleRows: oldSnapshot.visibleRows,
      metricsByNodeID: oldSnapshot.stats.metricsByNodeID,
      profile: profile,
      selectedTab: .files,
      isInspectorPresented: true
    )
    let oldHardlinkKey = TorrentInspectorView.makeHardlinkInspectionKey(
      for: torrent,
      selectedTorrentFilesID: torrent.id,
      selectedTorrentFilesIdentityKey: torrent.stableIdentityKey,
      selectedTorrentFiles: oldFiles,
      profile: profile,
      isInspectorPresented: true
    )

    let renamedSnapshot = store.resolve(
      identityKey: torrent.stableIdentityKey,
      files: renamedFiles,
      fileStats: [],
      searchQuery: "",
      expandedDirIDs: []
    )
    let renamedLocalKey = TorrentInspectorView.makeLocalFilesKey(
      for: torrent,
      visibleRows: renamedSnapshot.visibleRows,
      metricsByNodeID: renamedSnapshot.stats.metricsByNodeID,
      profile: profile,
      selectedTab: .files,
      isInspectorPresented: true
    )
    let renamedHardlinkKey = TorrentInspectorView.makeHardlinkInspectionKey(
      for: torrent,
      selectedTorrentFilesID: torrent.id,
      selectedTorrentFilesIdentityKey: torrent.stableIdentityKey,
      selectedTorrentFiles: renamedFiles,
      profile: profile,
      isInspectorPresented: true
    )

    #expect(oldSnapshot.visibleRows.map(\.id) == renamedSnapshot.visibleRows.map(\.id))
    #expect(oldLocalKey != renamedLocalKey)
    #expect(oldHardlinkKey != renamedHardlinkKey)
  }
}
