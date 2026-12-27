import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class AsyncGate: @unchecked Sendable {
  struct TimeoutError: Error, LocalizedError {
    var errorDescription: String? { "Timed out waiting for gate entry." }
  }

  private let lock = NSLock()
  private var entered = false
  private var released = false
  private var enterWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func waitForEntry(timeout: Duration = .seconds(5)) async throws {
    let waiterID = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      self?.resumeWaiter(id: waiterID, result: .failure(TimeoutError()))
    }
    defer { timeoutTask.cancel() }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let shouldResumeImmediately = lock.withLock { () -> Bool in
          if entered { return true }
          enterWaiters[waiterID] = continuation
          return false
        }
        if shouldResumeImmediately {
          continuation.resume()
        }
      }
    } onCancel: { [weak self] in
      self?.resumeWaiter(id: waiterID, result: .failure(CancellationError()))
    }
  }

  private func resumeWaiter(id: UUID, result: Result<Void, any Error>) {
    let waiter = lock.withLock { enterWaiters.removeValue(forKey: id) }
    waiter?.resume(with: result)
  }

  func enterAndWaitForRelease() async {
    await withCheckedContinuation { continuation in
      let shouldResumeImmediately = lock.withLock { () -> Bool in
        entered = true
        let waiters = Array(enterWaiters.values)
        enterWaiters.removeAll()
        for waiter in waiters {
          waiter.resume()
        }
        if released { return true }
        releaseWaiters.append(continuation)
        return false
      }
      if shouldResumeImmediately {
        continuation.resume()
      }
    }
  }

  func release() {
    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      released = true
      let pending = releaseWaiters
      releaseWaiters.removeAll()
      return pending
    }
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private final class Issue247MockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
    let ids: [Int]?
    let downloadDir: String?
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var torrentsByHost: [String: String]
  private var failSessionForHosts: Set<String> = []
  private var gatesByMethod: [String: AsyncGate] = [:]

  init(torrentsByHost: [String: String]) {
    self.torrentsByHost = torrentsByHost
  }

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  func resetCalls() {
    lock.withLock { calls.removeAll() }
  }

  func setGate(_ gate: AsyncGate?, forMethod method: String) {
    lock.withLock { gatesByMethod[method] = gate }
  }

  func setTorrentsJSON(_ json: String, forHost host: String) {
    lock.withLock { torrentsByHost[host] = json }
  }

  func setFailSession(_ fail: Bool, forHost host: String) {
    lock.withLock {
      if fail {
        failSessionForHosts.insert(host)
      } else {
        failSessionForHosts.remove(host)
      }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let host = url.host ?? "unknown"
    let payload =
      (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
    let method = payload?["method"] as? String ?? "unknown"
    let arguments = payload?["arguments"] as? [String: Any]
    let ids = arguments?["ids"] as? [Int]
    let downloadDir = arguments?["download-dir"] as? String

    let (gate, shouldFail, torrentsJSON) = lock.withLock { () -> (AsyncGate?, Bool, String) in
      calls.append(
        RecordedCall(host: host, method: method, ids: ids, downloadDir: downloadDir)
      )
      let pendingGate = gatesByMethod.removeValue(forKey: method)
      return (pendingGate, failSessionForHosts.contains(host), torrentsByHost[host] ?? "[]")
    }

    if let gate {
      await gate.enterAndWaitForRelease()
    }

    if shouldFail && (method == "torrent-get" || method == "session-get") {
      throw URLError(.cannotConnectToHost)
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["X-Transmission-Session-Id": "sid-247"]
      )
    else {
      throw URLError(.badServerResponse)
    }

    let body: String
    switch method {
    case "session-get":
      body = """
        {"result":"success","arguments":{
          "version":"4.0.6","rpc-version":17,"download-dir":"/downloads",
          "dht-enabled":false,"pex-enabled":false,"lpd-enabled":false,
          "speed-limit-down-enabled":false,"speed-limit-down":1000,
          "speed-limit-up-enabled":false,"speed-limit-up":500,
          "alt-speed-enabled":false,"alt-speed-down":50,"alt-speed-up":50,
          "seedRatioLimited":false,"seedRatioLimit":2.0,
          "idle-seeding-limit-enabled":false,"idle-seeding-limit":30
        }}
        """
    case "session-stats":
      body = """
        {"result":"success","arguments":{
          "activeTorrentCount":0,"pausedTorrentCount":0,"torrentCount":0,
          "downloadSpeed":0,"uploadSpeed":0
        }}
        """
    case "torrent-get":
      body = "{\"result\":\"success\",\"arguments\":{\"torrents\":\(torrentsJSON),\"removed\":[]}}"
    case "torrent-add":
      body = """
        {"result":"success","arguments":{"torrent-added":{
          "id":42,"name":"Created.mkv","hashString":"0123456789abcdef0123456789abcdef01234567"
        }}}
        """
    default:
      body = "{\"result\":\"success\",\"arguments\":{}}"
    }
    return (Data(body.utf8), response)
  }
}

@Suite("Issue #247 Inspector draft ownership and CreateTorrent auto-seed guards")
@MainActor
struct Issue247DraftAndAutoSeedGuardTests {
  private static func makeDefaults(_ suffix: String) throws -> (
    defaults: UserDefaults, suiteName: String
  ) {
    try TestUserDefaults.makeIsolated(scope: "issue247-\(suffix)")
  }

  private static func torrentJSON(id: Int, hash: String, name: String) -> String {
    """
    {
      "id":\(id),"hashString":"\(hash)","name":"\(name)","status":6,
      "totalSize":1024,"leftUntilDone":0,"percentDone":1.0,
      "rateDownload":0,"rateUpload":0,"uploadRatio":1.0,
      "uploadedEver":1024,"downloadedEver":1024,"eta":-1,
      "error":0,"errorString":"","downloadDir":"/downloads","addedDate":1700000000,
      "doneDate":1700000100,"isPrivate":true,"seedRatioMode":0,"seedRatioLimit":2.0,
      "seedIdleMode":0,"seedIdleLimit":30,"downloadLimited":false,"downloadLimit":100,
      "uploadLimited":false,"uploadLimit":100,"honorsSessionLimits":true,
      "bandwidthPriority":0,"queuePosition":0,"labels":[],"trackerStats":[]
    }
    """
  }

  private static func makeMinimalMetainfoBase64(name: String) -> String {
    let nameBytes = Array(name.utf8)
    var data = Data()
    data.append(
      contentsOf: Array("d8:announce25:https://pt.example/ann?a4:infod6:lengthi1024e4:name".utf8))
    data.append(contentsOf: Array("\(nameBytes.count):".utf8))
    data.append(contentsOf: nameBytes)
    data.append(contentsOf: Array("12:piece lengthi16384e6:pieces20:".utf8))
    data.append(contentsOf: [UInt8](repeating: 0xAA, count: 20))
    data.append(contentsOf: Array("7:privatei1eee".utf8))
    return data.base64EncodedString()
  }

  @Test("InspectorDraftOwnershipPolicy binds drafts to profile, epoch, connection, and membership")
  func inspectorDraftOwnershipPolicyChecksOrigin() {
    let profileA = UUID()
    let profileB = UUID()
    let id1 = TorrentID("1111111111111111111111111111111111111111")
    let id2 = TorrentID("2222222222222222222222222222222222222222")
    let ownerA = InspectorDraftOwner(profileID: profileA, connectionEpoch: 3, torrentID: id1)

    // Matching origin allows commit and same-server switch commit.
    #expect(
      InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: ownerA,
        expectedTorrentID: id1,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        torrentExists: true,
        isSaving: false
      )
    )
    #expect(
      InspectorDraftOwnershipPolicy.shouldCommitPendingLimitsOnSwitch(
        previousOwner: ownerA,
        previousTorrentID: id1,
        nextTorrentID: id2,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        previousTorrentExists: true,
        isSaving: false
      )
    )
    #expect(
      InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
        previousOwner: ownerA,
        previousTorrentID: id1,
        nextTorrentID: id2,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        previousTorrentExists: true,
        isSaving: false
      )
    )

    // Reject nil owner, profile switch, epoch bump (A -> B -> A), disconnect, missing torrent.
    #expect(
      !InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: nil,
        expectedTorrentID: id1,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        torrentExists: true,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: ownerA,
        expectedTorrentID: id1,
        activeProfileID: profileB,
        activeConnectionEpoch: 4,
        isConnected: true,
        torrentExists: true,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: ownerA,
        expectedTorrentID: id1,
        activeProfileID: profileA,
        activeConnectionEpoch: 5,
        isConnected: true,
        torrentExists: true,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: ownerA,
        expectedTorrentID: id1,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: false,
        torrentExists: true,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: ownerA,
        expectedTorrentID: id1,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        torrentExists: false,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canCommitDraft(
        owner: ownerA,
        expectedTorrentID: id1,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        torrentExists: true,
        isSaving: true
      )
    )

    // Same infohash across server switch must not commit pending drafts.
    #expect(
      !InspectorDraftOwnershipPolicy.shouldCommitPendingLimitsOnSwitch(
        previousOwner: ownerA,
        previousTorrentID: id1,
        nextTorrentID: id1,
        activeProfileID: profileB,
        activeConnectionEpoch: 4,
        isConnected: true,
        previousTorrentExists: true,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
        previousOwner: ownerA,
        previousTorrentID: id1,
        nextTorrentID: id2,
        activeProfileID: profileA,
        activeConnectionEpoch: 3,
        isConnected: true,
        previousTorrentExists: false,
        isSaving: false
      )
    )
    #expect(
      !InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        owner: ownerA,
        targetTorrentID: id1,
        selectedTorrentID: id1,
        activeProfileID: profileB,
        activeConnectionEpoch: 4,
        isConnected: true,
        torrentExists: true,
        isSaving: false
      )
    )
  }

  @Test("updateTorrentSeedingLimits blocks stale profile, epoch, disconnect, and missing torrent")
  func seedingLimitsGuardBlocksCrossServerAndMissingTargets() async throws {
    let (defaults, suite) = try Self.makeDefaults("limits-guard")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let sharedHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let sharedJSON = "[\(Self.torrentJSON(id: 1, hash: sharedHash, name: "CrossSeed.mkv"))]"
    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue247MockTransport(torrentsByHost: [
      "a.example.org": sharedJSON,
      "b.example.org": sharedJSON,
    ])
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let originEpoch = state.connectionEpoch
    let target = try #require(state.torrent(withID: TorrentID(sharedHash)))

    // 1. Disconnected guard.
    transport.setFailSession(true, forHost: "a.example.org")
    await state.refresh(forceSessionFetch: false)
    #expect(!state.connectionState.isConnected)
    transport.resetCalls()
    state.actionNotice = nil
    await state.updateTorrentSeedingLimits(
      for: target,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 5.0),
      expectedProfileID: profileA.id,
      expectedEpoch: originEpoch
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)

    transport.setFailSession(false, forHost: "a.example.org")
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    // 2. Profile switch to Server B that also carries the same cross-seeded infohash.
    state.selectProfile(profileB.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.selectedProfileID == profileB.id)
    #expect(state.torrent(withID: TorrentID(sharedHash)) != nil)

    transport.resetCalls()
    state.actionNotice = nil
    await state.updateTorrentSeedingLimits(
      for: target,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 5.0),
      expectedProfileID: profileA.id,
      expectedEpoch: originEpoch
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)

    // 3. Round-trip back to Server A: profileID matches again, epoch does not.
    state.selectProfile(profileA.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.selectedProfileID == profileA.id)
    #expect(state.connectionEpoch != originEpoch)

    transport.resetCalls()
    state.actionNotice = nil
    await state.updateTorrentSeedingLimits(
      for: target,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 5.0),
      expectedProfileID: profileA.id,
      expectedEpoch: originEpoch
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)

    // 4. Missing torrent on same connected server.
    let currentEpoch = state.connectionEpoch
    transport.setTorrentsJSON("[]", forHost: "a.example.org")
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.torrent(withID: TorrentID(sharedHash)) == nil)

    transport.resetCalls()
    state.actionNotice = nil
    await state.updateTorrentSeedingLimits(
      for: target,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 5.0),
      expectedProfileID: profileA.id,
      expectedEpoch: currentEpoch
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)

    // 5. Valid matching origin and present torrent still dispatches.
    transport.setTorrentsJSON(sharedJSON, forHost: "a.example.org")
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    transport.resetCalls()
    await state.updateTorrentSeedingLimits(
      for: target,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0),
      expectedProfileID: profileA.id,
      expectedEpoch: state.connectionEpoch
    )
    let setCalls = transport.recordedCalls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 1)
    #expect(setCalls.first?.host == "a.example.org")
  }

  @Test("updateTorrentBandwidth blocks stale origin, missing target, and filters batch removals")
  func bandwidthGuardBlocksCrossServerAndFiltersMissingTargets() async throws {
    let (defaults, suite) = try Self.makeDefaults("bandwidth-guard")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let hash1 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let hash2 = "cccccccccccccccccccccccccccccccccccccccc"
    let jsonA =
      "[\(Self.torrentJSON(id: 1, hash: hash1, name: "Keep.mkv")),"
      + "\(Self.torrentJSON(id: 2, hash: hash2, name: "Removed.mkv"))]"
    let jsonB = "[\(Self.torrentJSON(id: 1, hash: hash1, name: "Keep.mkv"))]"
    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue247MockTransport(torrentsByHost: [
      "a.example.org": jsonA,
      "b.example.org": jsonB,
    ])
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let originEpoch = state.connectionEpoch
    let keep = try #require(state.torrent(withID: TorrentID(hash1)))
    let removed = try #require(state.torrent(withID: TorrentID(hash2)))

    // Switch to Server B which also has hash1.
    state.selectProfile(profileB.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    transport.resetCalls()
    state.actionNotice = nil
    await state.updateTorrentBandwidth(
      for: [keep],
      update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: 250),
      expectedProfileID: profileA.id,
      expectedEpoch: originEpoch
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)
    #expect(state.torrent(withID: TorrentID(hash1))?.uploadLimited == false)

    // Batch update on Server A after hash2 disappeared sends only hash1.
    state.selectProfile(profileA.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    transport.setTorrentsJSON(jsonB, forHost: "a.example.org")
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    transport.resetCalls()
    await state.updateTorrentBandwidth(
      for: [keep, removed],
      update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: 300),
      expectedProfileID: profileA.id,
      expectedEpoch: state.connectionEpoch
    )
    let setCalls = transport.recordedCalls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 1)
    #expect(setCalls.first?.ids == [1])

    // Single removed torrent sends no RPC and no notice.
    transport.resetCalls()
    state.actionNotice = nil
    await state.updateTorrentBandwidth(
      for: [removed],
      update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: 300),
      expectedProfileID: profileA.id,
      expectedEpoch: state.connectionEpoch
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)
  }

  @Test("CreateTorrentSheet auto-seed aborts when profile switches during hashing")
  func createTorrentAutoSeedAbortsOnProfileSwitch() async throws {
    let (defaults, suite) = try Self.makeDefaults("create-switch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue247MockTransport(torrentsByHost: [
      "a.example.org": "[]",
      "b.example.org": "[]",
    ])
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let origin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    let metainfo = Self.makeMinimalMetainfoBase64(name: "SecretRelease.mkv")
    let gate = AsyncGate()
    transport.resetCalls()

    let autoSeedTask = Task {
      await CreateTorrentSheetPolicy.performAutoSeed(
        appState: state,
        origin: origin,
        metainfoBase64Provider: {
          await gate.enterAndWaitForRelease()
          return metainfo
        },
        downloadDir: "/srv/server-a-data",
        paused: true
      )
    }

    try await gate.waitForEntry()
    state.selectProfile(profileB.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    gate.release()

    let outcome = await autoSeedTask.value
    #expect(
      outcome
        == .aborted(L10n.string("Server profile changed while the RPC request was in flight."))
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)
  }

  @Test("CreateTorrentSheet auto-seed aborts on A -> B -> A round-trip and disconnect")
  func createTorrentAutoSeedAbortsOnRoundTripAndDisconnect() async throws {
    let (defaults, suite) = try Self.makeDefaults("create-roundtrip")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue247MockTransport(torrentsByHost: [
      "a.example.org": "[]",
      "b.example.org": "[]",
    ])
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let origin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    let metainfo = Self.makeMinimalMetainfoBase64(name: "RoundTrip.mkv")
    let gate = AsyncGate()
    transport.resetCalls()

    // Round-trip A -> B -> A advances connectionEpoch while profileID matches A again.
    let roundTripTask = Task {
      await CreateTorrentSheetPolicy.performAutoSeed(
        appState: state,
        origin: origin,
        metainfoBase64Provider: {
          await gate.enterAndWaitForRelease()
          return metainfo
        },
        downloadDir: "/srv/server-a-data",
        paused: true
      )
    }

    try await gate.waitForEntry()
    state.selectProfile(profileB.id)
    state.selectProfile(profileA.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    gate.release()

    let roundTripOutcome = await roundTripTask.value
    #expect(
      roundTripOutcome
        == .aborted(L10n.string("Server profile changed while the RPC request was in flight."))
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)

    // Disconnect on same profile/epoch aborts cleanly.
    let connectedOrigin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    let disconnectGate = AsyncGate()
    let disconnectTask = Task {
      await CreateTorrentSheetPolicy.performAutoSeed(
        appState: state,
        origin: connectedOrigin,
        metainfoBase64Provider: {
          await disconnectGate.enterAndWaitForRelease()
          return metainfo
        },
        downloadDir: "/srv/server-a-data",
        paused: true
      )
    }

    try await disconnectGate.waitForEntry()
    transport.setFailSession(true, forHost: "a.example.org")
    await state.refresh(forceSessionFetch: false)
    disconnectGate.release()

    let disconnectOutcome = await disconnectTask.value
    #expect(disconnectOutcome == .aborted(L10n.string("Daemon Disconnected")))
    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)

    // Matching origin on connected Server A still succeeds.
    transport.setFailSession(false, forHost: "a.example.org")
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let validOrigin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    transport.resetCalls()
    let successOutcome = await CreateTorrentSheetPolicy.performAutoSeed(
      appState: state,
      origin: validOrigin,
      metainfoBase64Provider: { metainfo },
      downloadDir: "/srv/server-a-data",
      paused: true
    )
    #expect(successOutcome == .added)
    let addCalls = transport.recordedCalls.filter { $0.method == "torrent-add" }
    #expect(addCalls.count == 1)
    #expect(addCalls.first?.host == "a.example.org")
    #expect(addCalls.first?.downloadDir == "/srv/server-a-data")
  }

  @Test("CreateTorrentSheet auto-seed rejects mid-flight addTorrent changes and cancellation")
  func createTorrentAutoSeedRejectsMidFlightAddTorrentAndCancellation() async throws {
    let (defaults, suite) = try Self.makeDefaults("create-midflight")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue247MockTransport(torrentsByHost: [
      "a.example.org": "[]",
      "b.example.org": "[]",
    ])
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let metainfo = Self.makeMinimalMetainfoBase64(name: "MidFlight.mkv")

    // 1. Mid-flight disconnect during session-get exercises isOriginCurrent + RejectionBox.
    let disconnectGate = AsyncGate()
    defer { disconnectGate.release() }
    transport.setGate(disconnectGate, forMethod: "session-get")
    transport.resetCalls()
    let disconnectOrigin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    let disconnectTask = Task {
      await CreateTorrentSheetPolicy.performAutoSeed(
        appState: state,
        origin: disconnectOrigin,
        metainfoBase64Provider: { metainfo },
        downloadDir: "/srv/server-a-data",
        paused: false
      )
    }
    try await disconnectGate.waitForEntry()
    state.connectionState = .disconnected("offline")
    disconnectGate.release()

    let disconnectOutcome = await disconnectTask.value
    #expect(disconnectOutcome == .aborted(L10n.string("Daemon Disconnected")))
    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)

    // 2. Mid-flight profile switch during session-get aborts without sending torrent-add.
    state.connectionState = .connected
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let switchGate = AsyncGate()
    defer { switchGate.release() }
    transport.setGate(switchGate, forMethod: "session-get")
    transport.resetCalls()
    let switchOrigin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    let switchTask = Task {
      await CreateTorrentSheetPolicy.performAutoSeed(
        appState: state,
        origin: switchOrigin,
        metainfoBase64Provider: { metainfo },
        downloadDir: "/srv/server-a-data",
        paused: false
      )
    }
    try await switchGate.waitForEntry()
    state.selectProfile(profileB.id)
    switchGate.release()

    let switchOutcome = await switchTask.value
    #expect(
      switchOutcome
        == .aborted(L10n.string("Server profile changed while the RPC request was in flight."))
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)

    // 3. Direct task cancellation during addTorrent reports localized cancellation message.
    state.selectProfile(profileA.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let cancelGate = AsyncGate()
    defer { cancelGate.release() }
    transport.setGate(cancelGate, forMethod: "session-get")
    transport.resetCalls()
    let cancelOrigin = CreateTorrentAutoSeedOrigin(
      profileID: state.selectedProfileID,
      connectionEpoch: state.connectionEpoch
    )
    let cancelTask = Task {
      await CreateTorrentSheetPolicy.performAutoSeed(
        appState: state,
        origin: cancelOrigin,
        metainfoBase64Provider: { metainfo },
        downloadDir: "/srv/server-a-data",
        paused: false
      )
    }
    try await cancelGate.waitForEntry()
    cancelTask.cancel()
    cancelGate.release()

    let cancelOutcome = await cancelTask.value
    let expectedCancel = try #require(TorrentCreationError.cancelled.errorDescription)
    #expect(cancelOutcome == .aborted(expectedCancel))
    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)
  }
}
