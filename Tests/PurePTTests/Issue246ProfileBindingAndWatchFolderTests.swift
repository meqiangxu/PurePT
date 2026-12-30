import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

extension TransmissionRPCClient {
  fileprivate func switchProfileAtEntry(to replacement: ServerProfile, before mutation: String) {
    let original = profileSnapshot
    beforeSendForTesting = { client, method in
      guard method == mutation else { return }
      let expected = BackendProfileBinding(
        backendID: UInt(bitPattern: ObjectIdentifier(client)),
        expectedProfileID: original.profile.id,
        expectedEpoch: original.epoch
      )
      #expect(BackendProfileBinding.current == expected)
      client.updateProfile(replacement)
    }
  }
}

private final class RecordingTrashBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [URL] = []

  func record(_ url: URL) {
    lock.withLock { items.append(url) }
  }

  var urls: [URL] {
    lock.withLock { items }
  }
}

private final class Issue246TransmissionTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var sessionID = "sid-initial"
  private var gatesByMethod: [String: BoundedRequestGate] = [:]
  private var return409OnceForAdd = false
  private var sessionConfigJSON: String

  init(ptSafe: Bool = true) {
    self.sessionConfigJSON = Self.makeSessionJSON(ptSafe: ptSafe)
  }

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  func resetCalls() {
    lock.withLock { calls.removeAll() }
  }

  func setGate(_ gate: BoundedRequestGate?, forMethod method: String) {
    lock.withLock { gatesByMethod[method] = gate }
  }

  func setReturn409OnceForAdd(_ value: Bool) {
    lock.withLock { return409OnceForAdd = value }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let host = url.host ?? "unknown"
    var method = "unknown"
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let rawMethod = json["method"] as? String
    {
      method = rawMethod
    }

    let (gate, currentSID, should409) = lock.withLock { () -> (BoundedRequestGate?, String, Bool) in
      calls.append(RecordedCall(host: host, method: method))
      let existingGate = gatesByMethod[method]
      if existingGate != nil {
        gatesByMethod[method] = nil
      }
      var trigger409 = false
      if method == "torrent-add" && return409OnceForAdd {
        return409OnceForAdd = false
        sessionID = "sid-rotated"
        trigger409 = true
      }
      return (existingGate, sessionID, trigger409)
    }

    if let gate {
      try await gate.enterAndWait()
    }

    if should409 {
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: 409,
          httpVersion: nil,
          headerFields: ["X-Transmission-Session-Id": currentSID]
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (Data(), response)
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["X-Transmission-Session-Id": currentSID]
      )
    else {
      throw URLError(.badServerResponse)
    }

    let body: String
    switch method {
    case "session-get":
      body = "{\"result\":\"success\",\"arguments\":\(sessionConfigJSON)}"
    case "session-stats":
      body = """
        {"result":"success","arguments":{
          "activeTorrentCount":0,"pausedTorrentCount":0,"torrentCount":0,
          "downloadSpeed":0,"uploadSpeed":0
        }}
        """
    case "torrent-get":
      body = "{\"result\":\"success\",\"arguments\":{\"torrents\":[],\"removed\":[]}}"
    case "torrent-add":
      body = """
        {"result":"success","arguments":{"torrent-added":{
          "id":7,"name":"Added.mkv","hashString":"0123456789abcdef0123456789abcdef01234567"
        }}}
        """
    default:
      body = "{\"result\":\"success\",\"arguments\":{}}"
    }
    return (Data(body.utf8), response)
  }

  private static func makeSessionJSON(ptSafe: Bool) -> String {
    let flag = ptSafe ? "false" : "true"
    return """
      {
        "dht-enabled":\(flag),
        "pex-enabled":\(flag),
        "lpd-enabled":\(flag),
        "download-dir":"/downloads",
        "incomplete-dir":"/incomplete",
        "incomplete-dir-enabled":false,
        "speed-limit-down":1000,
        "speed-limit-down-enabled":false,
        "speed-limit-up":500,
        "speed-limit-up-enabled":false,
        "alt-speed-down":200,
        "alt-speed-up":100,
        "alt-speed-enabled":false,
        "alt-speed-time-enabled":false,
        "alt-speed-time-begin":0,
        "alt-speed-time-end":0,
        "alt-speed-time-day":0,
        "peer-port":51413,
        "peer-port-random-on-start":false,
        "port-forwarding-enabled":false,
        "peer-limit-global":200,
        "peer-limit-per-torrent":50,
        "encryption":"preferred",
        "utp-enabled":false,
        "seedRatioLimit":2.0,
        "seedRatioLimited":false,
        "seedIdleLimit":30,
        "seedIdleLimited":false,
        "download-queue-enabled":false,
        "download-queue-size":5,
        "seed-queue-enabled":false,
        "seed-queue-size":5,
        "version":"4.0.5"
      }
      """
  }
}

private final class Issue246QBitTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var return403OnceForAdd = false
  private var addGate: BoundedRequestGate?
  private var loginCount = 0

  var recordedPaths: [String] {
    lock.withLock { paths }
  }

  func resetPaths() {
    lock.withLock { paths.removeAll() }
  }

  func configureAddRetryGate(_ gate: BoundedRequestGate) {
    lock.withLock {
      return403OnceForAdd = true
      addGate = gate
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path
    let (gate, trigger403, cookieValue) = lock.withLock {
      () -> (BoundedRequestGate?, Bool, String?) in
      paths.append(path)
      if path.hasSuffix("/auth/login") {
        loginCount += 1
        return (nil, false, "SID=qbt-sid-\(loginCount); Path=/; HttpOnly")
      }
      if path.hasSuffix("/torrents/add") && return403OnceForAdd {
        return403OnceForAdd = false
        let existingGate = addGate
        addGate = nil
        return (existingGate, true, nil)
      }
      return (nil, false, nil)
    }

    if let gate {
      try await gate.enterAndWait()
    }

    if trigger403 {
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: 403,
          httpVersion: nil,
          headerFields: nil
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (Data("Forbidden".utf8), response)
    }

    var headers: [String: String] = [:]
    if let cookieValue {
      headers["Set-Cookie"] = cookieValue
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }

    let body: String
    if path.hasSuffix("/auth/login") {
      body = "Ok."
    } else if path.hasSuffix("/app/webapiVersion") {
      body = "2.11.0"
    } else if path.hasSuffix("/app/version") {
      body = "v5.0.0"
    } else if path.hasSuffix("/app/preferences") {
      body = """
        {
          "dht":false,"pex":false,"lsd":false,
          "save_path":"/downloads","temp_path_enabled":false,"temp_path":"/incomplete",
          "dl_limit":0,"up_limit":0,"alt_dl_limit":0,"alt_up_limit":0,
          "scheduler_enabled":false,"listen_port":51413,"random_port":false,"upnp":false,
          "max_connec":200,"max_connec_per_torrent":50,"encryption":0,"bittorrent_protocol":1,
          "max_ratio_enabled":false,"max_ratio":2.0,
          "max_seeding_time_enabled":false,"max_seeding_time":60,
          "queueing_enabled":false,"max_active_downloads":5,"max_active_uploads":5
        }
        """
    } else if path.hasSuffix("/transfer/speedLimitsMode") {
      body = "0"
    } else if path.hasSuffix("/sync/maindata") {
      body = """
        {"rid":1,"full_update":true,"torrents":{},"server_state":{
          "dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0
        }}
        """
    } else if path.hasSuffix("/torrents/add") {
      body = "Ok."
    } else {
      body = "{}"
    }
    return (Data(body.utf8), response)
  }
}

private func makeMinimalTorrentData(name: String) -> Data {
  let infoDict =
    "d6:lengthi1024e4:name\(name.utf8.count):\(name)12:piece lengthi16384e6:pieces20:"
  var data = Data("d4:info\(infoDict)".utf8)
  data.append(Data(repeating: 0x01, count: 20))
  data.append(Data("ee".utf8))
  return data
}

private func makeSampleTorrent() -> Torrent {
  Torrent(
    id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
    name: "Sample.mkv",
    status: .seed,
    percentDone: 1.0,
    totalSize: 1024,
    leftUntilDone: 0,
    rateDownload: 0,
    rateUpload: 0,
    uploadRatio: 1.5,
    uploadedEver: 1536,
    downloadedEver: 1024,
    eta: -1,
    error: 0,
    errorString: "",
    downloadDir: "/downloads",
    addedDate: 1_700_000_000,
    trackerStats: [],
    peersConnected: 0,
    peersSendingToUs: 0,
    peersGettingFromUs: 0,
    doneDate: 1_700_000_100,
    activityDate: 1_700_000_200
  )
}

@MainActor
@Suite("Issue #246 — Profile binding on AppState mutations & Watch Folder revocation guards")
struct Issue246ProfileBindingAndWatchFolderTests {
  private func makeDefaults(
    _ label: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "issue246-\(label)")
  }

  private func makeTempTorrentFile(name: String) throws -> (dir: URL, file: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue246-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("\(name).torrent")
    try makeMinimalTorrentData(name: name).write(to: file)
    return (dir, file)
  }

  private func makeConnectedTransmissionState(
    defaults: UserDefaults,
    profiles: [ServerProfile],
    transport: Issue246TransmissionTransport,
    trashed: RecordingTrashBox
  ) async -> AppState {
    let state = AppState(
      profiles: profiles,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in trashed.record(url) }
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    return state
  }

  @Test("Same-engine profile switch racing addTorrent at actor entry throws profileChanged")
  func sameEngineProfileSwitchRacesAddTorrent() async throws {
    let (defaults, suite) = try makeDefaults("add-race")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profileA, profileB],
      transport: transport,
      trashed: trashed
    )

    let txClient = try #require(state.activeClientForTesting as? TransmissionRPCClient)
    transport.resetCalls()
    await txClient.switchProfileAtEntry(to: profileB, before: "torrent-add")

    let metainfo = makeMinimalTorrentData(name: "Race.mkv").base64EncodedString()
    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await state.addTorrent(
        metainfoBase64: metainfo,
        downloadDir: "/downloads",
        paused: true
      )
    }

    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)
  }

  @Test("Same-engine profile switch racing removeTorrents(deleteLocalData: true) sends no RPC")
  func sameEngineProfileSwitchRacesRemoveTorrents() async throws {
    let (defaults, suite) = try makeDefaults("remove-race")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profileA, profileB],
      transport: transport,
      trashed: trashed
    )

    let txClient = try #require(state.activeClientForTesting as? TransmissionRPCClient)
    transport.resetCalls()
    state.actionNotice = nil
    await txClient.switchProfileAtEntry(to: profileB, before: "torrent-remove")

    await state.removeTorrents([makeSampleTorrent()], deleteLocalData: true)

    #expect(transport.recordedCalls.filter { $0.method == "torrent-remove" }.isEmpty)
    #expect(state.actionNotice == nil)
  }

  @Test("Same-engine profile switch racing moveTorrents throws profileChanged")
  func sameEngineProfileSwitchRacesMoveTorrents() async throws {
    let (defaults, suite) = try makeDefaults("move-race")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profileA, profileB],
      transport: transport,
      trashed: trashed
    )

    let txClient = try #require(state.activeClientForTesting as? TransmissionRPCClient)
    let target = makeSampleTorrent()
    transport.resetCalls()
    await txClient.switchProfileAtEntry(to: profileB, before: "torrent-set-location")
    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await state.moveTorrents([target], to: "/moved", move: true)
    }
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set-location" }.isEmpty)
  }

  @Test("Same-engine profile switch racing updateTorrentSeedingLimits blocks redirect")
  func sameEngineProfileSwitchRacesSeedingLimits() async throws {
    let (defaults, suite) = try makeDefaults("limits-race")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profileA, profileB],
      transport: transport,
      trashed: trashed
    )

    let target = makeSampleTorrent()
    state.torrents = [target]
    let txClient = try #require(state.activeClientForTesting as? TransmissionRPCClient)
    transport.resetCalls()
    state.actionNotice = nil
    await txClient.switchProfileAtEntry(to: profileB, before: "torrent-set")
    await state.updateTorrentSeedingLimits(
      for: target,
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .unlimited)
    )
    #expect(transport.recordedCalls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice == nil)
  }

  @Test("Stale external profile drift self-heals on next mutation instead of wedging epoch")
  func staleProfileDriftSelfHealsOnNextMutation() async throws {
    let (defaults, suite) = try makeDefaults("drift-heal")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profileA, profileB],
      transport: transport,
      trashed: trashed
    )

    let txClient = try #require(state.activeClientForTesting as? TransmissionRPCClient)
    let metainfo = makeMinimalTorrentData(name: "Healed.mkv").base64EncodedString()

    // Case 1: Late updateProfile reverted backend to profileB.
    await txClient.updateProfile(profileB)
    transport.resetCalls()
    let firstResult = try await state.addTorrent(
      metainfoBase64: metainfo,
      downloadDir: "/downloads",
      paused: true,
      refreshAfterAdd: false
    )
    #expect(firstResult.name == "Added.mkv")
    let firstAddCalls = transport.recordedCalls.filter { $0.method == "torrent-add" }
    #expect(firstAddCalls.count == 1)
    #expect(firstAddCalls.first?.host == "a.example.org")

    // Case 2: Profile reverted and restored externally (same ID, bumped client profileEpoch).
    await txClient.updateProfile(profileB)
    await txClient.updateProfile(profileA)
    transport.resetCalls()
    let secondResult = try await state.addTorrent(
      metainfoBase64: metainfo,
      downloadDir: "/downloads",
      paused: true,
      refreshAfterAdd: false
    )
    #expect(secondResult.name == "Added.mkv")
    let secondAddCalls = transport.recordedCalls.filter { $0.method == "torrent-add" }
    #expect(secondAddCalls.count == 1)
    #expect(secondAddCalls.first?.host == "a.example.org")
  }

  @Test(
    "Watch Folder aborts before submission when revoked mid-prepareTorrentAdd",
    arguments: [false, true]
  )
  func watchFolderRevokedMidPrepareTorrentAdd(changeModeInsteadOfDisable: Bool) async throws {
    let (defaults, suite) = try makeDefaults(
      changeModeInsteadOfDisable ? "wf-prepare-mode" : "wf-prepare-disable"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (dir, file) = try makeTempTorrentFile(name: "PrepareRace")
    defer { try? FileManager.default.removeItem(at: dir) }

    let profile = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profile],
      transport: transport,
      trashed: trashed
    )

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let sessionGate = BoundedRequestGate(operation: "prepare:session-get")
    transport.resetCalls()
    transport.setGate(sessionGate, forMethod: "session-get")
    state.actionNotice = nil

    let watchTask = Task { await state.handleWatchFolderDiscovered([file]) }
    do {
      try await sessionGate.waitUntilEntered()
    } catch {
      watchTask.cancel()
      throw error
    }

    if changeModeInsteadOfDisable {
      state.watchFolderSettings.importMode = .openAddSheet
    } else {
      state.watchFolderSettings.isEnabled = false
    }
    await sessionGate.release()
    await watchTask.value

    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.isEmpty)
    #expect(trashed.urls.isEmpty)
    #expect(state.actionNotice == nil)
  }

  @Test("Watch Folder aborts HTTP 409 retry when importMode changes mid-retry")
  func watchFolderAborts409RetryOnImportModeChange() async throws {
    let (defaults, suite) = try makeDefaults("wf-409-mode")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (dir, file) = try makeTempTorrentFile(name: "Retry409")
    defer { try? FileManager.default.removeItem(at: dir) }

    let profile = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profile],
      transport: transport,
      trashed: trashed
    )

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: true,
      moveToTrashAfterImport: true
    )

    let addGate = BoundedRequestGate(operation: "retry409:torrent-add")
    transport.resetCalls()
    transport.setReturn409OnceForAdd(true)
    transport.setGate(addGate, forMethod: "torrent-add")
    state.actionNotice = nil

    let watchTask = Task { await state.handleWatchFolderDiscovered([file]) }
    do {
      try await addGate.waitUntilEntered()
    } catch {
      watchTask.cancel()
      throw error
    }

    state.watchFolderSettings.importMode = .openAddSheet
    await addGate.release()
    await watchTask.value

    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.count == 1)
    #expect(trashed.urls.isEmpty)
    #expect(state.actionNotice == nil)
  }

  @Test("Watch Folder holds pending import when PT Safe Mode becomes unsafe mid-409 retry")
  func watchFolderHolds409RetryWhenPTSafeModeLost() async throws {
    let (defaults, suite) = try makeDefaults("wf-409-unsafe")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (dir, file) = try makeTempTorrentFile(name: "UnsafeRetry409")
    defer { try? FileManager.default.removeItem(at: dir) }

    let profile = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let transport = Issue246TransmissionTransport()
    let trashed = RecordingTrashBox()
    let state = await makeConnectedTransmissionState(
      defaults: defaults,
      profiles: [profile],
      transport: transport,
      trashed: trashed
    )

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: true,
      moveToTrashAfterImport: true
    )

    let addGate = BoundedRequestGate(operation: "unsafe409:torrent-add")
    transport.resetCalls()
    transport.setReturn409OnceForAdd(true)
    transport.setGate(addGate, forMethod: "torrent-add")
    state.actionNotice = nil

    let watchTask = Task { await state.handleWatchFolderDiscovered([file]) }
    do {
      try await addGate.waitUntilEntered()
    } catch {
      watchTask.cancel()
      throw error
    }

    let unsafeConfig = SessionConfig(
      downloadDir: state.sessionConfig?.downloadDir ?? "/downloads",
      dhtEnabled: true,
      pexEnabled: false,
      lpdEnabled: false
    )
    state.applyExternalSessionConfig(unsafeConfig)
    await addGate.release()
    await watchTask.value

    #expect(transport.recordedCalls.filter { $0.method == "torrent-add" }.count == 1)
    #expect(trashed.urls.isEmpty)
    let expectedNotice = L10n.format(
      "Watch folder held %@ until PT Safe Mode is verified",
      file.lastPathComponent
    )
    #expect(state.actionNotice?.message == expectedNotice)
    #expect(state.actionNotice?.style == .warning)
  }

  @Test("Watch Folder aborts qBittorrent HTTP 403 retry when disabled mid-retry")
  func watchFolderAbortsQBit403RetryWhenDisabled() async throws {
    let (defaults, suite) = try makeDefaults("wf-qbit-403")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (dir, file) = try makeTempTorrentFile(name: "QBitRetry403")
    defer { try? FileManager.default.removeItem(at: dir) }

    let profile = ServerProfile(
      name: "qBit A",
      host: "qbit-a.example.org",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = Issue246QBitTransport()
    let trashed = RecordingTrashBox()
    let state = AppState(
      profiles: [profile],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in trashed.record(url) }
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(state.connectionState.isConnected)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: true,
      moveToTrashAfterImport: true
    )

    let addGate = BoundedRequestGate(operation: "qbit403:torrents/add")
    transport.resetPaths()
    transport.configureAddRetryGate(addGate)
    state.actionNotice = nil

    let watchTask = Task { await state.handleWatchFolderDiscovered([file]) }
    do {
      try await addGate.waitUntilEntered()
    } catch {
      watchTask.cancel()
      throw error
    }

    state.watchFolderSettings.isEnabled = false
    await addGate.release()
    await watchTask.value

    #expect(transport.recordedPaths.filter { $0.hasSuffix("/torrents/add") }.count == 1)
    #expect(trashed.urls.isEmpty)
    #expect(state.actionNotice == nil)
  }
}
