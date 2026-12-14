import Foundation
import PurePTCore
import Testing

@Suite("TransmissionRPCClient TorrentID Mapping & Delta Merger")
struct TransmissionRPCClientTorrentIDTests {
  @Test(
    "RPC client populates TorrentID<->Int map, resolves delta removals, and falls back to hash"
  )
  func testRPCClientMappingAndFallback() async throws {
    let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let hashCold = "cccccccccccccccccccccccccccccccccccccccc"

    let transport = CoreMockRPCTransport { _, request, method, args in
      switch method {
      case "torrent-get":
        let idsArg = args["ids"]
        if let recentlyActive = idsArg as? String, recentlyActive == "recently-active" {
          let json = """
            {
              "result": "success",
              "arguments": {
                "torrents": [
                  {
                    "id": 102, "hashString": "\(hashB)",
                    "name": "B", "status": 6, "totalSize": 200
                  }
                ],
                "removed": [101, 999]
              }
            }
            """
          return (Data(json.utf8), makeHTTPResponse())
        }
        if let requestedIDs = idsArg as? [Any], requestedIDs.isEmpty == false {
          let json = """
            {
              "result": "success",
              "arguments": {
                "torrents": [
                  {
                    "id": 102,
                    "hashString": "\(hashB)",
                    "files": [{ "name": "movie.mkv", "length": 200, "bytesCompleted": 200 }]
                  }
                ]
              }
            }
            """
          return (Data(json.utf8), makeHTTPResponse())
        }
        let json = """
          {
            "result": "success",
            "arguments": {
              "torrents": [
                { "id": 101, "hashString": "\(hashA)", "name": "A", "status": 6, "totalSize": 100 },
                { "id": 102, "hashString": "\(hashB)", "name": "B", "status": 4, "totalSize": 200 }
              ]
            }
          }
          """
        return (Data(json.utf8), makeHTTPResponse())

      case "torrent-add":
        let json = """
          {
            "result": "success",
            "arguments": {
              "torrent-added": {
                "id": 103,
                "hashString": "\(hashCold)",
                "name": "Cold"
              }
            }
          }
          """
        return (Data(json.utf8), makeHTTPResponse())

      default:
        let json = #"{"result": "success", "arguments": {}}"#
        return (Data(json.utf8), makeHTTPResponse())
      }
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: transport
    )

    // Cold call before full sync sends hash string directly over the wire.
    try await client.stopTorrents(ids: [TorrentID(hashCold)])
    // Empty TorrentID rejects immediately as invalidArgument.
    do {
      try await client.stopTorrents(ids: [TorrentID("")])
      Issue.record("Expected invalidArgument error for empty TorrentID")
    } catch TransmissionRPCError.invalidArgument {
      // Expected.
    }

    // Full sync populates bidirectional map.
    let full = try await client.getTorrents()
    #expect(full.map(\.id) == [TorrentID(hashA), TorrentID(hashB)])

    // Mapped mutation sends numeric wire ID [102].
    try await client.startTorrents(ids: [TorrentID(hashB)])

    // File list query sends ["id", "hashString", "files"] and numeric wire ID 102.
    let fileLists = try await client.getTorrentFileLists(ids: [TorrentID(hashB)])
    #expect(fileLists[TorrentID(hashB)]?.first?.name == "movie.mkv")

    // Delta resolves known removed numeric ID 101 -> hashA and maps unknown 999 to fallback.
    let delta = try await client.getRecentlyActiveTorrents()
    #expect(delta.removedIDs == [TorrentID(hashA), .fallback(transmissionID: 999)])
    #expect(!delta.hasUnresolvedIdentityChanges)

    // addTorrent registers mapping immediately so subsequent stopTorrents uses numeric wire ID 103.
    let added = try await client.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:\(hashCold)",
      downloadDir: nil,
      paused: true
    )
    #expect(added.id == TorrentID(hashCold))
    #expect(added.transmissionID == 103)
    try await client.stopTorrents(ids: [TorrentID(hashCold)])

    let calls = transport.calls
    let coldStopIDs = calls[0].arguments["ids"]?.value as? [Any]
    #expect(coldStopIDs as? [String] == [hashCold])

    let mappedStartIDs = calls[2].arguments["ids"]?.value as? [Any]
    #expect(mappedStartIDs as? [Int] == [102])

    let fileListFields = calls[3].arguments["fields"]?.value as? [String]
    #expect(fileListFields == ["id", "hashString", "files"])

    let postAddStopIDs = calls[6].arguments["ids"]?.value as? [Any]
    #expect(postAddStopIDs as? [Int] == [103])
  }

  @Test("updateProfile and HTTP 409 session rotation invalidate numeric ID caches")
  func testCacheInvalidationOnProfileUpdateAnd409() async throws {
    let hashA = "1111111111111111111111111111111111111111"
    let transport = CoreMockRPCTransport { callIndex, _, method, _ in
      if callIndex == 1 {
        return (
          Data(),
          makeHTTPResponse(statusCode: 409, headers: ["X-Transmission-Session-Id": "rotated-2"])
        )
      }
      if method == "torrent-get" {
        let json = """
          {
            "result": "success",
            "arguments": {
              "torrents": [
                { "id": 55, "hashString": "\(hashA)", "name": "A", "status": 6, "totalSize": 10 }
              ]
            }
          }
          """
        return (Data(json.utf8), makeHTTPResponse())
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), makeHTTPResponse())
    }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let client = TransmissionRPCClient(profile: profile, transport: transport)

    _ = try await client.getTorrents()
    // Next call receives HTTP 409 and rotates session ID -> stale numeric cache cleared!
    try await client.stopTorrents(ids: [TorrentID(hashA)])
    // After cache cleared by 409, subsequent call without getTorrents falls back to hash string.
    try await client.reannounceTorrents(ids: [TorrentID(hashA)])

    let calls = transport.calls
    // Call 1 (initial stop) used numeric 55 before seeing 409; Call 2 (retry) + Call 3 use hashA.
    #expect((calls[1].arguments["ids"]?.value as? [Int]) == [55])
    #expect((calls[2].arguments["ids"]?.value as? [String]) == [hashA])
    #expect((calls[3].arguments["ids"]?.value as? [String]) == [hashA])

    // Repopulate and ensure updateProfile also invalidates.
    _ = try await client.getTorrents()
    await client.updateProfile(ServerProfile(name: "Remote", host: "127.0.0.2", port: 9091))
    try await client.verifyTorrents(ids: [TorrentID(hashA)])
    let verifyIDs = transport.calls.last?.arguments["ids"]?.value as? [String]
    #expect(verifyIDs == [hashA])
  }

  private func makeMinimalTorrent(
    id: TorrentID,
    transmissionID: Int,
    name: String,
    totalSize: Int64
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: transmissionID,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: totalSize,
      downloadedEver: totalSize,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000
    )
  }

  @Test("TorrentDeltaMerger merges on TorrentID, supports same-tick re-add, and flags mismatches")
  func testDeltaMergerHashIdentitySemantics() {
    let id1 = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let id2 = TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

    let t1 = makeMinimalTorrent(id: id1, transmissionID: 1, name: "First", totalSize: 100)
    let t2 = makeMinimalTorrent(id: id2, transmissionID: 2, name: "Second", totalSize: 200)

    // Same-tick remove + re-add of id1 with a new transmissionID is a valid replacement.
    let replacedT1 = makeMinimalTorrent(
      id: id1,
      transmissionID: 9,
      name: "First Readded",
      totalSize: 100
    )
    let replacementResult = TorrentDeltaMerger.mergeWithDiff(
      current: [t1, t2],
      updated: [replacedT1],
      removedIDs: [id1]
    )
    #expect(!replacementResult.hasIdentityMismatch)
    #expect(replacementResult.actuallyRemovedIDs.isEmpty)
    #expect(replacementResult.torrents.count == 2)
    #expect(replacementResult.torrents.first(where: { $0.id == id1 })?.transmissionID == 9)

    // Unexpected transmissionID reassignment without removal flags mismatch.
    let hijackedT1 = makeMinimalTorrent(
      id: id1,
      transmissionID: 77,
      name: "Hijacked",
      totalSize: 100
    )
    let mismatchResult = TorrentDeltaMerger.mergeWithDiff(
      current: [t1, t2],
      updated: [hijackedT1],
      removedIDs: []
    )
    #expect(mismatchResult.hasIdentityMismatch)
  }

  @Test("Unmapped canonical hash uses wire hash while non-canonical unmapped ID throws")
  func testUnmappedCanonicalVsNonCanonicalWireResolution() async throws {
    let sha1Hash = "dddddddddddddddddddddddddddddddddddddddd"
    let sha256Hash = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    let transport = CoreMockRPCTransport { _, _, _, _ in
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), makeHTTPResponse())
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: transport
    )

    // (a) Unmapped canonical infohashes (SHA-1 / SHA-256) emit hash strings on the wire.
    try await client.stopTorrents(ids: [TorrentID(sha1Hash), TorrentID(sha256Hash)])
    #expect(transport.calls.count == 1)
    let wireHashes = transport.calls[0].arguments["ids"]?.value as? [String]
    #expect(wireHashes == [sha1Hash, sha256Hash])

    // (b) Unmapped non-canonical TorrentID throws invalidArgument without issuing an RPC call.
    do {
      try await client.stopTorrents(ids: [TorrentID("not-a-valid-infohash")])
      Issue.record("Expected invalidArgument error for unmapped non-canonical TorrentID")
    } catch TransmissionRPCError.invalidArgument {
      // Expected.
    }
    #expect(transport.calls.count == 1)
  }

  @Test("Late 200 OK after updateProfile throws profileChanged and does not poison new ID maps")
  func testLate200AfterProfileSwitchDoesNotPoisonIDMaps() async throws {
    let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let serverA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "127.0.0.2", port: 9091)

    let responseBox = LockedBox(
      Data(
        """
        {
          "result": "success",
          "arguments": {
            "torrents": [{
              "id": 42,
              "hashString": "\(hashA)",
              "name": "Server A Torrent",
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
              "addedDate": 1700000000
            }]
          }
        }
        """.utf8
      )
    )
    let gate = AsyncGate()

    let transport = AsyncDelayedRPCTransport { _ in
      await gate.enterAndWait()
      return (responseBox.value, makeHTTPResponse())
    }
    let client = TransmissionRPCClient(profile: serverA, transport: transport)

    let deltaTask = Task {
      try await client.getTorrentDelta(target: .all)
    }
    await gate.waitUntilEntered()
    await client.updateProfile(serverB)
    await gate.open()

    do {
      _ = try await deltaTask.value
      Issue.record("Expected profileChanged error for late 200 OK in getTorrentDelta")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }

    #expect(await client.cachedTorrentID(for: 42) == nil)
    #expect(await client.cachedTransmissionID(for: TorrentID(hashA)) == nil)

    // Also verify getTorrentFileLists & addTorrent reject late 200 OK after profile switch.
    await gate.reset()
    responseBox.set(
      Data(
        """
        {
          "result": "success",
          "arguments": {
            "torrents": [{
              "id": 77,
              "hashString": "\(hashA)",
              "files": [{"name": "a.bin", "length": 100, "bytesCompleted": 100}]
            }]
          }
        }
        """.utf8
      )
    )
    let filesTask = Task {
      try await client.getTorrentFileLists(ids: [TorrentID(hashB)])
    }
    await gate.waitUntilEntered()
    await client.updateProfile(serverA)
    await gate.open()

    do {
      _ = try await filesTask.value
      Issue.record("Expected profileChanged error for late 200 OK in getTorrentFileLists")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }
    #expect(await client.cachedTorrentID(for: 77) == nil)

    await gate.reset()
    responseBox.set(
      Data(
        """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 99,
              "name": "Added",
              "hashString": "\(hashA)"
            }
          }
        }
        """.utf8
      )
    )
    let addTask = Task {
      try await client.addTorrent(filenameOrMagnet: "magnet:?xt=urn:btih:\(hashA)")
    }
    await gate.waitUntilEntered()
    await client.updateProfile(serverB)
    await gate.open()

    do {
      _ = try await addTask.value
      Issue.record("Expected profileChanged error for late 200 OK in addTorrent")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }
    #expect(await client.cachedTorrentID(for: 99) == nil)
    #expect(await client.cachedTransmissionID(for: TorrentID(hashA)) == nil)
  }
}

private final class LockedBox<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: T

  init(_ value: T) {
    self.storage = value
  }

  var value: T {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func set(_ newValue: T) {
    lock.lock()
    storage = newValue
    lock.unlock()
  }
}

private final class AsyncDelayedRPCTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private actor AsyncGate {
  private var entered = false
  private var isOpen = false
  private var enterWaiter: CheckedContinuation<Void, Never>?
  private var gateWaiter: CheckedContinuation<Void, Never>?

  func enterAndWait() async {
    entered = true
    enterWaiter?.resume()
    enterWaiter = nil
    if !isOpen {
      await withCheckedContinuation { continuation in
        gateWaiter = continuation
      }
    }
  }

  func waitUntilEntered() async {
    if !entered {
      await withCheckedContinuation { continuation in
        enterWaiter = continuation
      }
    }
  }

  func open() {
    isOpen = true
    gateWaiter?.resume()
    gateWaiter = nil
  }

  func reset() {
    entered = false
    isOpen = false
    enterWaiter = nil
    gateWaiter = nil
  }
}
