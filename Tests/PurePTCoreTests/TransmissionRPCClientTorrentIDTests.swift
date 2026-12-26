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

extension TransmissionRPCClientTorrentIDTests {
  @Test("hasUnresolvedIdentityChanges detects numeric ID reuse and hash reassignment")
  func testHasUnresolvedIdentityChangesBranches() async throws {
    let hashA = "1111111111111111111111111111111111111111"
    let hashB = "2222222222222222222222222222222222222222"
    let step = StepCounter()

    let transport = CoreMockRPCTransport { _, _, _, _ in
      let current = step.next()
      let payload: [String: Any]
      switch current {
      case 1:
        // Initial sync: id 10 -> hashA
        payload = [
          "result": "success",
          "arguments": [
            "torrents": [
              [
                "id": 10,
                "hashString": hashA,
                "name": "A",
                "status": 6,
                "percentDone": 1.0,
                "rateDownload": 0,
                "rateUpload": 0,
                "totalSize": 100,
                "uploadRatio": 1.0,
                "addedDate": 100,
                "downloadDir": "/downloads",
                "error": 0,
                "errorString": "",
                "eta": -1,
                "peersConnected": 0,
                "peersSendingToUs": 0,
                "peersGettingFromUs": 0,
              ]
            ]
          ],
        ]
      case 2:
        // Numeric wire ID 10 reused by hashB without 10 in removed -> unresolved
        payload = [
          "result": "success",
          "arguments": [
            "torrents": [
              [
                "id": 10,
                "hashString": hashB,
                "name": "B",
                "status": 6,
                "percentDone": 1.0,
                "rateDownload": 0,
                "rateUpload": 0,
                "totalSize": 100,
                "uploadRatio": 1.0,
                "addedDate": 100,
                "downloadDir": "/downloads",
                "error": 0,
                "errorString": "",
                "eta": -1,
                "peersConnected": 0,
                "peersSendingToUs": 0,
                "peersGettingFromUs": 0,
              ]
            ],
            "removed": [],
          ],
        ]
      case 3:
        // Same hashB reassigned to numeric wire ID 20 without 10 in removed -> unresolved
        payload = [
          "result": "success",
          "arguments": [
            "torrents": [
              [
                "id": 20,
                "hashString": hashB,
                "name": "B2",
                "status": 6,
                "percentDone": 1.0,
                "rateDownload": 0,
                "rateUpload": 0,
                "totalSize": 100,
                "uploadRatio": 1.0,
                "addedDate": 100,
                "downloadDir": "/downloads",
                "error": 0,
                "errorString": "",
                "eta": -1,
                "peersConnected": 0,
                "peersSendingToUs": 0,
                "peersGettingFromUs": 0,
              ]
            ],
            "removed": [],
          ],
        ]
      default:
        // Same-tick remove (20 in removed) + reuse (20 -> hashA) -> resolved
        payload = [
          "result": "success",
          "arguments": [
            "torrents": [
              [
                "id": 20,
                "hashString": hashA,
                "name": "A2",
                "status": 6,
                "percentDone": 1.0,
                "rateDownload": 0,
                "rateUpload": 0,
                "totalSize": 100,
                "uploadRatio": 1.0,
                "addedDate": 100,
                "downloadDir": "/downloads",
                "error": 0,
                "errorString": "",
                "eta": -1,
                "peersConnected": 0,
                "peersSendingToUs": 0,
                "peersGettingFromUs": 0,
              ]
            ],
            "removed": [20],
          ],
        ]
      }
      let data = try JSONSerialization.data(withJSONObject: payload)
      return (data, makeHTTPResponse())
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: transport
    )
    _ = try await client.getTorrents()
    let deltaReuse = try await client.getRecentlyActiveTorrents()
    #expect(deltaReuse.hasUnresolvedIdentityChanges)

    let deltaReassign = try await client.getRecentlyActiveTorrents()
    #expect(deltaReassign.hasUnresolvedIdentityChanges)

    let deltaSameTick = try await client.getRecentlyActiveTorrents()
    #expect(!deltaSameTick.hasUnresolvedIdentityChanges)
  }

  @Test("fallback(transmissionID:) resolves in mutations and getTorrentFileLists")
  func testFallbackTransmissionIDResolution() async throws {
    let hash = "3333333333333333333333333333333333333333"
    let transport = CoreMockRPCTransport { _, _, method, _ in
      let payload: [String: Any]
      if method == "torrent-get" {
        payload = [
          "result": "success",
          "arguments": [
            "torrents": [
              [
                "id": 42,
                "files": [
                  ["name": "a.bin", "length": 100, "bytesCompleted": 50]
                ],
              ]
            ]
          ],
        ]
      } else {
        payload = ["result": "success", "arguments": [:]]
      }
      let data = try JSONSerialization.data(withJSONObject: payload)
      return (data, makeHTTPResponse())
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: transport
    )
    let fallbackID = TorrentID.fallback(transmissionID: 42)
    try await client.stopTorrents(ids: [fallbackID])
    let wireStopIDs = transport.calls.last?.arguments["ids"]?.value as? [Int]
    #expect(wireStopIDs == [42])

    // Unmapped file list lacking hashString resolves to .fallback(transmissionID: 42)
    let unmappedFiles = try await client.getTorrentFileLists(ids: [fallbackID])
    #expect(unmappedFiles[fallbackID]?.count == 1)

    // Mapped hash resolves response lacking hashString to canonical hash
    let mappedTransport = CoreMockRPCTransport { _, _, method, args in
      let payload: [String: Any]
      if method == "torrent-get" {
        if let fields = args["fields"] as? [String], fields.contains("files") {
          payload = [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 77,
                  "files": [["name": "b.bin", "length": 200, "bytesCompleted": 200]],
                ]
              ]
            ],
          ]
        } else {
          payload = [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 77,
                  "hashString": hash,
                  "name": "Mapped",
                  "status": 6,
                  "percentDone": 1.0,
                  "rateDownload": 0,
                  "rateUpload": 0,
                  "totalSize": 200,
                  "uploadRatio": 1.0,
                  "addedDate": 100,
                  "downloadDir": "/downloads",
                  "error": 0,
                  "errorString": "",
                  "eta": -1,
                  "peersConnected": 0,
                  "peersSendingToUs": 0,
                  "peersGettingFromUs": 0,
                ]
              ]
            ],
          ]
        }
      } else {
        payload = ["result": "success", "arguments": [:]]
      }
      let data = try JSONSerialization.data(withJSONObject: payload)
      return (data, makeHTTPResponse())
    }

    let mappedClient = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: mappedTransport
    )
    _ = try await mappedClient.getTorrents()
    let mappedFiles = try await mappedClient.getTorrentFileLists(ids: [TorrentID(hash)])
    #expect(mappedFiles[TorrentID(hash)]?.count == 1)
  }
}

private final class StepCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func next() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }
}

private final class SessionRotationTestTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest, String?) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest, String?) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let sentSID = request.value(forHTTPHeaderField: "X-Transmission-Session-Id")
    return try await handler(request, sentSID)
  }
}

private final class RecordedRequestsBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [(method: String, arguments: [String: Any])] = []

  func record(_ request: URLRequest) {
    guard
      let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let method = json["method"] as? String
    else {
      return
    }
    let arguments = json["arguments"] as? [String: Any] ?? [:]
    lock.withLock {
      storage.append((method: method, arguments: arguments))
    }
  }

  var lastRemoveIDs: [Any]? {
    lock.withLock {
      storage.last(where: { $0.method == "torrent-remove" })?.arguments["ids"] as? [Any]
    }
  }

  var lastStopIDs: [Any]? {
    lock.withLock {
      storage.last(where: { $0.method == "torrent-stop" })?.arguments["ids"] as? [Any]
    }
  }
}

extension TransmissionRPCClientTorrentIDTests {
  private func makeTorrentJSON(id: Int, hash: String, name: String) -> String {
    """
    {
      "id": \(id),
      "hashString": "\(hash)",
      "name": "\(name)",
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
    }
    """
  }

  private func makeDeltaPayload(torrents: [String], removed: [Int]? = nil) -> Data {
    let removedField: String
    if let removed {
      let joined = removed.map(String.init).joined(separator: ",")
      removedField = ", \"removed\": [\(joined)]"
    } else {
      removedField = ""
    }
    return Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrents": [\(torrents.joined(separator: ","))]\(removedField)
        }
      }
      """.utf8
    )
  }

  @Test("Late S1 200 OK after S1->S2 rotation + S2 sync cannot poison ID maps or mutations")
  func testPreRotation200DoesNotPoisonPostRotationIDMaps() async throws {
    let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let hashC = "cccccccccccccccccccccccccccccccccccccccc"
    let idA = TorrentID(hashA)
    let idB = TorrentID(hashB)
    let idC = TorrentID(hashC)

    let activeSession = LockedBox("S1")
    let staleGate = AsyncGate()
    let shouldHoldNextS1 = LockedBox(false)
    let staleResponse = LockedBox(Data())
    let recorded = RecordedRequestsBox()

    let s2SyncPayload = makeDeltaPayload(torrents: [
      makeTorrentJSON(id: 5, hash: hashB, name: "B-S2"),
      makeTorrentJSON(id: 12, hash: hashA, name: "A-S2"),
    ])
    let s1InitialPayload = makeDeltaPayload(torrents: [
      makeTorrentJSON(id: 5, hash: hashA, name: "A-S1"),
      makeTorrentJSON(id: 8, hash: hashB, name: "B-S1"),
    ])

    let transport = SessionRotationTestTransport { request, sentSID in
      recorded.record(request)
      let currentSID = activeSession.value
      if sentSID == "S1" && shouldHoldNextS1.value {
        shouldHoldNextS1.set(false)
        await staleGate.enterAndWait()
        return (staleResponse.value, makeHTTPResponse())
      }
      if sentSID != currentSID {
        return (
          Data(),
          makeHTTPResponse(statusCode: 409, headers: ["X-Transmission-Session-Id": currentSID])
        )
      }
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let method = json["method"] as? String,
        method != "torrent-get"
      {
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), makeHTTPResponse())
      }
      if currentSID == "S1" {
        return (s1InitialPayload, makeHTTPResponse())
      }
      return (s2SyncPayload, makeHTTPResponse())
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: transport
    )

    // Bootstrap S1: hashA -> 5, hashB -> 8.
    _ = try await client.getTorrentDelta(target: .all)
    #expect(await client.cachedTransmissionID(for: idA) == 5)
    #expect(await client.cachedTransmissionID(for: idB) == 8)

    func runStaleS1Cycle<T: Sendable>(
      nextSession: String,
      payload: Data,
      operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
      await staleGate.reset()
      staleResponse.set(payload)
      shouldHoldNextS1.set(true)
      let task = Task { try await operation() }
      await staleGate.waitUntilEntered()
      activeSession.set(nextSession)
      // Trigger 409 rotation and full sync under the new session.
      _ = try await client.getTorrentDelta(target: .all)
      #expect(await client.cachedTorrentID(for: 5) == idB)
      #expect(await client.cachedTransmissionID(for: idA) == 12)
      #expect(await client.cachedTransmissionID(for: idB) == 5)
      await staleGate.open()
      let result = try await task.value
      // Post-rotation ID map must remain completely intact.
      #expect(await client.cachedTorrentID(for: 5) == idB)
      #expect(await client.cachedTorrentID(for: 12) == idA)
      #expect(await client.cachedTransmissionID(for: idA) == 12)
      #expect(await client.cachedTransmissionID(for: idB) == 5)
      #expect(await client.cachedTransmissionID(for: idC) == nil)
      return result
    }

    // 1. Stale getTorrentDelta(.ids) returning hashA -> 5 must not poison S2 or redirect remove.
    let staleIDsDelta = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: makeDeltaPayload(torrents: [makeTorrentJSON(id: 5, hash: hashA, name: "A-S1")])
    ) {
      try await client.getTorrentDelta(target: .ids([idA]))
    }
    #expect(staleIDsDelta.hasUnresolvedIdentityChanges)
    #expect(staleIDsDelta.torrents.isEmpty)
    try await client.removeTorrents(ids: [idA], deleteLocalData: true)
    #expect(recorded.lastRemoveIDs as? [Int] == [12])

    // Helper resets back to S1 before next S1->S2 scenario.
    func resetToS1() async throws {
      activeSession.set("S1")
      _ = try await client.getTorrentDelta(target: .all)
      #expect(await client.cachedTransmissionID(for: idA) == 5)
      #expect(await client.cachedTransmissionID(for: idB) == 8)
    }

    // 2. Stale getTorrentDelta(.all) must not clear or overwrite S2 map.
    try await resetToS1()
    let staleAllDelta = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: makeDeltaPayload(torrents: [makeTorrentJSON(id: 5, hash: hashA, name: "A-S1")])
    ) {
      try await client.getTorrentDelta(target: .all)
    }
    #expect(staleAllDelta.hasUnresolvedIdentityChanges)
    #expect(staleAllDelta.torrents.isEmpty)

    // 3. Stale getTorrentDelta(.recentlyActive) must not remove hashB or overwrite id 5.
    try await resetToS1()
    let staleRecentDelta = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: makeDeltaPayload(
        torrents: [makeTorrentJSON(id: 5, hash: hashA, name: "A-S1")],
        removed: [5]
      )
    ) {
      try await client.getTorrentDelta(target: .recentlyActive)
    }
    #expect(staleRecentDelta.hasUnresolvedIdentityChanges)
    #expect(staleRecentDelta.torrents.isEmpty)
    #expect(staleRecentDelta.removedIDs.isEmpty)

    // 4a. Stale getTorrentFileLists (with hashString) must discard and leave S2 intact.
    try await resetToS1()
    let staleFilesWithHash = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrents": [{
            "id": 5,
            "hashString": "\(hashA)",
            "files": [{"name": "stale.mkv", "length": 100, "bytesCompleted": 100}]
          }]
        }
      }
      """.utf8
    )
    let filesResult = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: staleFilesWithHash
    ) {
      try await client.getTorrentFileLists(ids: [idA])
    }
    #expect(filesResult.isEmpty)

    // 4b. Stale getTorrentFileLists (without hashString) must discard without reading S2 map.
    try await resetToS1()
    let staleFilesNoHash = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrents": [{
            "id": 5,
            "files": [{"name": "stale-no-hash.mkv", "length": 100, "bytesCompleted": 100}]
          }]
        }
      }
      """.utf8
    )
    let noHashFilesResult = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: staleFilesNoHash
    ) {
      try await client.getTorrentFileLists(ids: [idA])
    }
    #expect(noHashFilesResult.isEmpty)

    // 5a. Stale addTorrent(metainfoBase64:) must not poison S2 map or redirect stop.
    try await resetToS1()
    let staleAddPayload = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrent-added": {
            "id": 5,
            "name": "C-S1",
            "hashString": "\(hashC)"
          }
        }
      }
      """.utf8
    )
    let addedMetainfo = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: staleAddPayload
    ) {
      try await client.addTorrent(metainfoBase64: "ZHVtbXk=")
    }
    #expect(addedMetainfo.id == idC)
    try await client.stopTorrents(ids: [addedMetainfo.id])
    #expect(recorded.lastStopIDs as? [String] == [hashC])

    // 5b. Stale addTorrent(filenameOrMagnet:) must not poison S2 map or redirect stop.
    try await resetToS1()
    let addedMagnet = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: staleAddPayload
    ) {
      try await client.addTorrent(filenameOrMagnet: "magnet:?xt=urn:btih:\(hashC)")
    }
    #expect(addedMagnet.id == idC)
    try await client.stopTorrents(ids: [addedMagnet.id])
    #expect(recorded.lastStopIDs as? [String] == [hashC])

    // 5c. Stale addTorrent lacking canonical hashString throws instead of returning fallback ID.
    let staleBadHashAdd = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrent-added": {
            "id": 5,
            "name": "BadHash-S1",
            "hashString": "not-a-valid-hash"
          }
        }
      }
      """.utf8
    )
    try await resetToS1()
    do {
      _ = try await runStaleS1Cycle(
        nextSession: "S2",
        payload: staleBadHashAdd
      ) {
        try await client.addTorrent(metainfoBase64: "ZHVtbXk=")
      }
      Issue.record("Expected decodingError for stale metainfo addTorrent with invalid hashString")
    } catch TransmissionRPCError.decodingError {
      // Expected.
    }

    try await resetToS1()
    do {
      _ = try await runStaleS1Cycle(
        nextSession: "S2",
        payload: staleBadHashAdd
      ) {
        try await client.addTorrent(filenameOrMagnet: "magnet:?xt=urn:btih:\(hashC)")
      }
      Issue.record("Expected decodingError for stale magnet addTorrent with invalid hashString")
    } catch TransmissionRPCError.decodingError {
      // Expected.
    }

    // 6. getTorrents() retries on stale S1 response and returns fresh S2 torrents.
    try await resetToS1()
    let retriedTorrents = try await runStaleS1Cycle(
      nextSession: "S2",
      payload: makeDeltaPayload(torrents: [makeTorrentJSON(id: 5, hash: hashA, name: "A-S1")])
    ) {
      try await client.getTorrents()
    }
    #expect(retriedTorrents.count == 2)
    #expect(retriedTorrents.first(where: { $0.id == idA })?.transmissionID == 12)
    #expect(retriedTorrents.first(where: { $0.id == idB })?.transmissionID == 5)

    // 7. getTorrents(ids: [.fallback]) does not retry numeric fallback IDs across rotation.
    try await resetToS1()
    do {
      _ = try await runStaleS1Cycle(
        nextSession: "S2",
        payload: makeDeltaPayload(torrents: [makeTorrentJSON(id: 5, hash: hashA, name: "A-S1")])
      ) {
        try await client.getTorrents(ids: [.fallback(transmissionID: 5)])
      }
      Issue.record("Expected networkError for fallback ID getTorrents across session rotation")
    } catch TransmissionRPCError.networkError {
      // Expected.
    }
  }

  @Test("ABA session rotation (S1->S2->S1) and clearSessionID guard stale 200 OK responses")
  func testABARotationAndClearSessionIDRejectStale200() async throws {
    let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let idA = TorrentID(hashA)
    let idB = TorrentID(hashB)

    let activeSession = LockedBox("S1")
    let staleGate = AsyncGate()
    let holdNextS1 = LockedBox(false)
    let s1StalePayload = makeDeltaPayload(torrents: [
      makeTorrentJSON(id: 5, hash: hashA, name: "A-S1")
    ])
    let currentPayload = LockedBox(
      makeDeltaPayload(torrents: [
        makeTorrentJSON(id: 5, hash: hashA, name: "A-S1"),
        makeTorrentJSON(id: 8, hash: hashB, name: "B-S1"),
      ])
    )

    let transport = SessionRotationTestTransport { _, sentSID in
      if sentSID == "S1" && holdNextS1.value {
        holdNextS1.set(false)
        await staleGate.enterAndWait()
        return (s1StalePayload, makeHTTPResponse())
      }
      let currentSID = activeSession.value
      if sentSID != currentSID {
        return (
          Data(),
          makeHTTPResponse(statusCode: 409, headers: ["X-Transmission-Session-Id": currentSID])
        )
      }
      return (currentPayload.value, makeHTTPResponse())
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: transport
    )

    // Bootstrap S1: hashA -> 5, hashB -> 8.
    _ = try await client.getTorrentDelta(target: .all)

    // ABA rotation: S1 -> S2 -> S1 (with reassigned IDs: hashB -> 5, hashA -> 12).
    holdNextS1.set(true)
    let abaTask = Task { try await client.getTorrentDelta(target: .ids([idA])) }
    await staleGate.waitUntilEntered()

    activeSession.set("S2")
    _ = try await client.getTorrentDelta(target: .all)

    activeSession.set("S1")
    currentPayload.set(
      makeDeltaPayload(torrents: [
        makeTorrentJSON(id: 5, hash: hashB, name: "B-S1-new"),
        makeTorrentJSON(id: 12, hash: hashA, name: "A-S1-new"),
      ])
    )
    _ = try await client.getTorrentDelta(target: .all)
    #expect(await client.currentSessionID == "S1")
    #expect(await client.sessionIDRotationCount == 3)

    await staleGate.open()
    let abaResult = try await abaTask.value
    #expect(abaResult.hasUnresolvedIdentityChanges)
    #expect(abaResult.torrents.isEmpty)
    #expect(await client.cachedTorrentID(for: 5) == idB)
    #expect(await client.cachedTransmissionID(for: idA) == 12)

    // clearSessionID while S1 request is in flight must prevent stale 200 from populating cache.
    await staleGate.reset()
    holdNextS1.set(true)
    let clearTask = Task { try await client.getTorrentDelta(target: .ids([idA])) }
    await staleGate.waitUntilEntered()
    await client.clearSessionID()
    await staleGate.open()
    let clearResult = try await clearTask.value
    #expect(clearResult.hasUnresolvedIdentityChanges)
    #expect(clearResult.torrents.isEmpty)
    #expect(await client.cachedTorrentID(for: 5) == nil)
    #expect(await client.cachedTransmissionID(for: idA) == nil)
  }

  @Test("clearSessionID guards in-flight nil-SID 200 OK and preserves cold-start handshake barrier")
  func testClearSessionIDDuringNilSIDAndHandshakeBarrier() async throws {
    let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let idA = TorrentID(hashA)
    let stalePayload = makeDeltaPayload(torrents: [
      makeTorrentJSON(id: 5, hash: hashA, name: "A-pre-clear")
    ])

    // Part A: sentSessionID == nil + clearSessionID() in flight (no 409) must be rejected.
    let nilGate = AsyncGate()
    let nilTransport = SessionRotationTestTransport { _, _ in
      await nilGate.enterAndWait()
      return (stalePayload, makeHTTPResponse())
    }
    let nilClient = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: nilTransport
    )
    let nilTask = Task { try await nilClient.getTorrentDelta(target: .all) }
    await nilGate.waitUntilEntered()
    await nilClient.clearSessionID()
    await nilGate.open()
    let nilResult = try await nilTask.value
    #expect(nilResult.hasUnresolvedIdentityChanges)
    #expect(nilResult.torrents.isEmpty)
    #expect(await nilClient.cachedTorrentID(for: 5) == nil)
    #expect(await nilClient.cachedTransmissionID(for: idA) == nil)

    // Part B: late S1 200 OK after clearSessionID() must not bypass cold-start coalescing.
    let activeSession = LockedBox("S1")
    let staleGate = AsyncGate()
    let handshakeGate = AsyncGate()
    let holdS1 = LockedBox(false)
    let holdFirstNil = LockedBox(false)
    let nilSIDAttempts = LockedBox(0)
    let s2Payload = makeDeltaPayload(torrents: [
      makeTorrentJSON(id: 12, hash: hashA, name: "A-S2")
    ])

    let barrierTransport = SessionRotationTestTransport { _, sentSID in
      if sentSID == "S1" && holdS1.value {
        holdS1.set(false)
        await staleGate.enterAndWait()
        return (stalePayload, makeHTTPResponse())
      }
      if sentSID == nil {
        nilSIDAttempts.set(nilSIDAttempts.value + 1)
        if holdFirstNil.value {
          holdFirstNil.set(false)
          await handshakeGate.enterAndWait()
        }
        return (
          Data(),
          makeHTTPResponse(
            statusCode: 409,
            headers: ["X-Transmission-Session-Id": activeSession.value]
          )
        )
      }
      if sentSID != activeSession.value {
        return (
          Data(),
          makeHTTPResponse(
            statusCode: 409,
            headers: ["X-Transmission-Session-Id": activeSession.value]
          )
        )
      }
      return (s2Payload, makeHTTPResponse())
    }

    let barrierClient = TransmissionRPCClient(
      profile: ServerProfile(name: "Test", host: "127.0.0.1", port: 9091),
      transport: barrierTransport
    )
    // Establish S1, hold an S1 request, clear session ID, then release late S1 200 OK.
    _ = try await barrierClient.getTorrentDelta(target: .all)
    let initialNilCount = nilSIDAttempts.value
    holdS1.set(true)
    let lateS1Task = Task { try await barrierClient.getTorrentDelta(target: .ids([idA])) }
    await staleGate.waitUntilEntered()
    await barrierClient.clearSessionID()
    activeSession.set("S2")
    await staleGate.open()
    let lateS1Result = try await lateS1Task.value
    #expect(lateS1Result.hasUnresolvedIdentityChanges)
    #expect(await barrierClient.currentSessionID == nil)

    // Two concurrent requests after clearSessionID must coalesce on a single nil-SID 409.
    holdFirstNil.set(true)
    let firstTask = Task { try await barrierClient.getTorrentDelta(target: .all) }
    await handshakeGate.waitUntilEntered()
    let secondTask = Task { try await barrierClient.getTorrentDelta(target: .all) }
    // Give secondTask a scheduling turn to wait on the cold-start handshake barrier.
    await Task.yield()
    await handshakeGate.open()
    _ = try await firstTask.value
    _ = try await secondTask.value
    // Only the single leader nil-SID attempt should have been sent after clearSessionID.
    #expect(nilSIDAttempts.value - initialNilCount == 1)
  }
}
