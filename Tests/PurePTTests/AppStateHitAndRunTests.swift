import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class HitAndRunMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []
  private var torrentsPayloadJSON: Data

  init(torrentsJSON: String) {
    self.torrentsPayloadJSON = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
    )
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let torrentsData = lock.withLock { () -> Data in
      recordedCalls.append((method: method, arguments: arguments))
      return torrentsPayloadJSON
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      return (torrentsData, okResponse)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 2,
            "downloadSpeed": 0,
            "pausedTorrentCount": 1,
            "torrentCount": 4,
            "uploadSpeed": 1024,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 4,
              "sessionCount": 1,
              "secondsActive": 100
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 4,
              "sessionCount": 1,
              "secondsActive": 100
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/Volumes/PT/Media",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413,
            "seedRatioLimit": 2.0,
            "seedRatioLimited": false,
            "idle-seeding-limit": 30,
            "idle-seeding-limit-enabled": false
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

private actor TrackerRequestGate {
  private let entered: AsyncStream<Void>.Continuation
  private let release: AsyncStream<Void>
  private var didWait = false

  init(entered: AsyncStream<Void>.Continuation, release: AsyncStream<Void>) {
    self.entered = entered
    self.release = release
  }

  func wait() async {
    guard !didWait else { return }
    didWait = true
    entered.yield()
    for await _ in release {
      return
    }
  }
}

private final class UnreadableQBittorrentTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedPaths: [String] = []
  private var mainDataJSON: String
  private var torrentsInfoJSON: String
  private var trackersByHashJSON: [String: String]
  private var onTrackersRequest: (@Sendable (String) async -> Void)?

  init(
    mainDataJSON: String,
    torrentsInfoJSON: String,
    trackersByHashJSON: [String: String] = [:],
    onTrackersRequest: (@Sendable (String) async -> Void)? = nil
  ) {
    self.mainDataJSON = mainDataJSON
    self.torrentsInfoJSON = torrentsInfoJSON
    self.trackersByHashJSON = trackersByHashJSON
    self.onTrackersRequest = onTrackersRequest
  }

  var paths: [String] {
    lock.withLock { recordedPaths }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path
    let (mainData, info, trackersMap, hook) = lock.withLock {
      recordedPaths.append(path)
      return (mainDataJSON, torrentsInfoJSON, trackersByHashJSON, onTrackersRequest)
    }
    func ok(_ data: Data = Data(), headers: [String: String] = [:]) throws -> (Data, URLResponse) {
      let resp = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
      )
      return (data, resp)
    }
    if path.hasSuffix("/auth/login") {
      return try ok(Data("Ok.".utf8), headers: ["Set-Cookie": "SID=test; Path=/"])
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try ok(Data("2.11.0".utf8))
    }
    if path.hasSuffix("/app/version") {
      return try ok(Data("v5.0.3".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      return try ok(
        Data(#"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#.utf8)
      )
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try ok(Data("0".utf8))
    }
    if path.hasSuffix("/transfer/info") {
      return try ok(
        Data(#"{"dl_info_speed":0,"up_info_speed":0,"connection_status":"connected"}"#.utf8)
      )
    }
    if path.hasSuffix("/sync/maindata") {
      return try ok(Data(mainData.utf8))
    }
    if path.hasSuffix("/torrents/info") {
      return try ok(Data(info.utf8))
    }
    if path.hasSuffix("/torrents/trackers") {
      let hash =
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "hash" }?.value?.lowercased() ?? ""
      if let hook {
        await hook(hash)
      }
      guard let json = trackersMap[hash] else {
        let resp = try #require(
          HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)
        )
        return (Data("missing".utf8), resp)
      }
      return try ok(Data(json.utf8))
    }
    if path.hasSuffix("/torrents/properties") {
      return try ok(Data(#"{"is_private":true}"#.utf8))
    }
    return try ok()
  }
}

@Suite("AppState Hit & Run Guardrails Tests")
@MainActor
struct AppStateHitAndRunTests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "hitAndRun")
  }

  private static let sampleTorrentsJSON = """
    [
      {
        "id": 1,
        "name": "Protected.Movie.2026",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 10000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 512000,
        "uploadRatio": 0.30,
        "uploadedEver": 3000000000,
        "downloadedEver": 10000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1733000000,
        "isPrivate": true,
        "secondsSeeding": 36000,
        "doneDate": 1733005000,
        "seedRatioLimit": 2.0,
        "seedRatioMode": 0,
        "seedIdleLimit": 30,
        "seedIdleMode": 0,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://tracker.example.com/announce?passkey=secret with spaces",
            "host": "",
            "tier": 0
          }
        ]
      },
      {
        "id": 2,
        "name": "Cleared.Archive.2025",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 5000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 128000,
        "uploadRatio": 1.85,
        "uploadedEver": 9250000000,
        "downloadedEver": 5000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1732000000,
        "isPrivate": true,
        "secondsSeeding": 360000,
        "doneDate": 1732005000,
        "seedRatioLimit": 2.0,
        "seedRatioMode": 2,
        "seedIdleLimit": 30,
        "seedIdleMode": 2,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://tracker.example.com/announce?passkey=secret",
            "host": "https://tracker.example.com:443",
            "tier": 0
          }
        ]
      },
      {
        "id": 3,
        "name": "Already.Paused.Protected",
        "status": 0,
        "percentDone": 1.0,
        "totalSize": 4000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 0.10,
        "uploadedEver": 400000000,
        "downloadedEver": 4000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1732500000,
        "isPrivate": true,
        "secondsSeeding": 7200,
        "doneDate": 1732505000,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://tracker.example.com/announce?passkey=secret",
            "host": "https://tracker.example.com:443",
            "tier": 0
          }
        ]
      },
      {
        "id": 4,
        "name": "ZeroByte.Queued.Private",
        "status": 3,
        "percentDone": 0.0,
        "totalSize": 8000000000,
        "leftUntilDone": 8000000000,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": -1.0,
        "uploadedEver": 0,
        "downloadedEver": 0,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1733100000,
        "isPrivate": true,
        "secondsSeeding": 0,
        "doneDate": 0,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://unparseable.example.org/announce?passkey=never leak me",
            "host": "https://unparseable.example.org/announce?passkey=never leak me",
            "tier": 0
          }
        ]
      }
    ]
    """

  @Test("Policy persists, filters H&R Protected, sorts Seeding Time, and redacts knownTrackerHosts")
  func testPersistenceFilteringSortingAndHostRedaction() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    #expect(state.torrents.count == 4)
    #expect(state.protectedTorrentCount == 2)
    #expect(state.count(for: .hitAndRun) == 2)

    // knownTrackerHosts extracts clean domains and never leaks passkey/query characters
    let hosts = state.knownTrackerHosts
    #expect(hosts == ["tracker.example.com", "unparseable.example.org"])
    for host in hosts {
      #expect(!host.contains("passkey"))
      #expect(!host.contains("/"))
      #expect(!host.contains("?"))
      #expect(!host.contains("="))
    }

    state.selectedFilter = .hitAndRun
    #expect(
      Set(state.filteredTorrents.map(\.id))
        == Set([.fallback(transmissionID: 1), .fallback(transmissionID: 3)])
    )

    state.selectedFilter = .all
    state.sortOption = .seedingTime
    state.sortAscending = false
    #expect(
      state.filteredTorrents.map(\.id) == [
        .fallback(transmissionID: 2),
        .fallback(transmissionID: 1),
        .fallback(transmissionID: 3),
        .fallback(transmissionID: 4),
      ]
    )

    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        trackerHost: "strict.example.org",
        rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
      )
    )

    let reloaded = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(reloaded.hitAndRunPolicy.confirmBeforePausingProtected)
    #expect(reloaded.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(reloaded.hitAndRunPolicy.trackerOverrides.first?.trackerHost == "strict.example.org")
  }

  @Test("upsertTrackerOverride deduplicates IDs and hosts when renaming in either array order")
  func testUpsertTrackerOverrideCollisionInBothOrders() throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: "[]")
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let idA = UUID()
    let idB = UUID()

    // Order 1: [A(alpha), B(beta)] -> edit A's host to beta
    state.hitAndRunPolicy.trackerOverrides = [
      TrackerHitAndRunOverride(id: idA, trackerHost: "alpha.example.org", rule: .defaultPTRule),
      TrackerHitAndRunOverride(id: idB, trackerHost: "beta.example.org", rule: .defaultPTRule),
    ]
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        id: idA,
        trackerHost: "beta.example.org",
        rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
      )
    )
    #expect(state.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].id == idA)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].trackerHost == "beta.example.org")

    // Order 2: [B(beta), A(alpha)] -> edit A's host to beta
    state.hitAndRunPolicy.trackerOverrides = [
      TrackerHitAndRunOverride(id: idB, trackerHost: "beta.example.org", rule: .defaultPTRule),
      TrackerHitAndRunOverride(id: idA, trackerHost: "alpha.example.org", rule: .defaultPTRule),
    ]
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        id: idA,
        trackerHost: "beta.example.org",
        rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 120, targetRatio: nil)
      )
    )
    #expect(state.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].id == idA)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].trackerHost == "beta.example.org")
    #expect(state.hitAndRunPolicy.trackerOverrides[0].rule.minimumSeedHours == 120)
  }

  @Test(
    "Removal guardrail warns on protected torrents but skips 0-byte incomplete when confirm off")
  func testRemovalGuardrailProtectedVsZeroByteIncomplete() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    state.confirmBeforeDelete = false

    // Protected torrent forces sheet
    let protectedTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 1) })
    )
    state.requestRemoveTorrent(protectedTorrent)
    #expect(state.torrentPendingRemoval?.id == .fallback(transmissionID: 1))
    state.torrentPendingRemoval = nil

    // 0-byte incomplete torrent does NOT force warning sheet when confirmBeforeDelete == false
    let zeroByteTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 4) })
    )
    state.requestRemoveTorrent(zeroByteTorrent)
    #expect(state.torrentPendingRemoval == nil)
  }

  @Test("Unreadable tracker links cannot silently bypass pause and removal protection")
  func unreadableTrackerLinks() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true, defaultRule: HitAndRunRule(isEnabled: false),
      trackerOverrides: [TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)]
    )
    let target = try #require(state.torrents.first { $0.id == .fallback(transmissionID: 1) })
    await state.pauseNonProtectedTorrents(from: [target])
    #expect(state.actionNotice?.style == .error)
    await state.pauseTorrents([target])
    await state.pauseAllTorrents()
    await state.removeTorrents([target], deleteLocalData: false)
    #expect(state.actionNotice?.style == .error)
    #expect(!transport.calls.contains { ["torrent-stop", "torrent-remove"].contains($0.method) })

    state.hitAndRunPolicy.isEnabled = false
    await state.pauseNonProtectedTorrents(from: [target])
    #expect(transport.calls.contains { $0.method == "torrent-stop" })

    // Cold qBittorrent stopped torrent with empty primary tracker and trackers_count > 0.
    let (qbDefaults, qbSuite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: qbDefaults, suiteName: qbSuite) }
    qbDefaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)

    let stoppedHash = "0123456789abcdef0123456789abcdef01234567"
    let negativeCountHash = "1111222233334444555566667777888899990000"
    let hiddenAliasHash = "fedcba9876543210fedcba9876543210fedcba98"
    let stoppedJSON = """
      {
        "hash": "\(stoppedHash)",
        "name": "Stopped.Unprobed.2026",
        "state": "stoppedUP",
        "progress": 1.0,
        "total_size": 10000000000,
        "amount_left": 0,
        "dlspeed": 0,
        "upspeed": 0,
        "ratio": 1.2,
        "uploaded": 12000000000,
        "downloaded": 10000000000,
        "eta": -1,
        "save_path": "/downloads",
        "added_on": 1700000000,
        "completion_on": 1700001000,
        "last_activity": 1700002000,
        "seeding_time": 3600,
        "tracker": "",
        "trackers_count": 1,
        "is_private": true
      }
      """
    let negativeCountJSON = """
      {
        "hash": "\(negativeCountHash)",
        "name": "Stopped.NegativeCount.2026",
        "state": "stoppedUP",
        "progress": 1.0,
        "total_size": 10000000000,
        "amount_left": 0,
        "dlspeed": 0,
        "upspeed": 0,
        "ratio": 1.2,
        "uploaded": 12000000000,
        "downloaded": 10000000000,
        "eta": -1,
        "save_path": "/downloads",
        "added_on": 1700000000,
        "completion_on": 1700001000,
        "last_activity": 1700002000,
        "seeding_time": 3600,
        "tracker": "",
        "trackers_count": -1,
        "is_private": true
      }
      """
    let hiddenAliasJSON = """
      {
        "hash": "\(hiddenAliasHash)",
        "name": "Exempt.Working.Hidden.Alias.2026",
        "state": "stalledUP",
        "progress": 1.0,
        "total_size": 10000000000,
        "amount_left": 0,
        "dlspeed": 0,
        "upspeed": 0,
        "ratio": 1.2,
        "uploaded": 12000000000,
        "downloaded": 10000000000,
        "eta": -1,
        "save_path": "/downloads",
        "added_on": 1700000000,
        "completion_on": 1700001000,
        "last_activity": 1700002000,
        "seeding_time": 3600,
        "tracker": "https://exempt.test/announce",
        "trackers_count": 2,
        "is_private": true
      }
      """
    let qbTransport = UnreadableQBittorrentTransport(
      mainDataJSON: """
        {
          "rid": 1,
          "full_update": true,
          "server_state": { "dl_info_speed": 0, "up_info_speed": 0 },
          "torrents": {
            "\(stoppedHash)": \(stoppedJSON),
            "\(negativeCountHash)": \(negativeCountJSON),
            "\(hiddenAliasHash)": \(hiddenAliasJSON)
          }
        }
        """,
      torrentsInfoJSON: "[\(stoppedJSON), \(negativeCountJSON), \(hiddenAliasJSON)]",
      trackersByHashJSON: [
        hiddenAliasHash: """
        [
          {"url":"https://alias.test/announce","tier":0,"status":4,"num_seeds":0,"num_peers":0},
          {"url":"https://exempt.test/announce","tier":1,"status":2,"num_seeds":5,"num_peers":1}
        ]
        """
      ]
    )
    let qbProfile = ServerProfile(
      name: "qB", host: "192.168.1.31", port: 8080, engine: .qbittorrent
    )
    let qbState = AppState(
      profiles: [qbProfile],
      selectedProfileID: qbProfile.id,
      transport: qbTransport,
      userDefaults: qbDefaults,
      autoStartPolling: false
    )
    await qbState.refresh(forceSessionFetch: true)

    qbState.confirmBeforeDelete = false
    qbState.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(isEnabled: false),
      trackerOverrides: [
        TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule),
        TrackerHitAndRunOverride(
          trackerHost: "exempt.test", rule: HitAndRunRule(isEnabled: false)
        ),
      ]
    )
    let stoppedID = try #require(TorrentID(validating: stoppedHash))
    let stoppedTorrent = try #require(qbState.torrentsByID[stoppedID])
    #expect(stoppedTorrent.allTrackerHosts.isEmpty)
    #expect(!stoppedTorrent.hasTrackerStatsTelemetry)
    let negativeCountID = try #require(TorrentID(validating: negativeCountHash))
    let negativeCountTorrent = try #require(qbState.torrentsByID[negativeCountID])
    #expect(negativeCountTorrent.allTrackerHosts.isEmpty)
    #expect(!negativeCountTorrent.hasTrackerStatsTelemetry)
    #expect(qbState.needsLinkedTrackerDetails)

    // Direct removal requests and commands must block when tracker hosts are unknown.
    qbState.actionNotice = nil
    qbState.requestRemoveTorrent(stoppedTorrent)
    #expect(qbState.pendingRemoval == nil)
    #expect(qbState.actionNotice?.style == .error)

    qbState.actionNotice = nil
    await qbState.removeTorrents([stoppedTorrent], deleteLocalData: false)
    #expect(qbState.actionNotice?.style == .error)

    // Reclaimer removal paths must also block the stopped unprobed torrent.
    let reclaimCriteria = ReclaimCriteria(
      minInactiveDays: 0,
      minSizeBytes: 0,
      minSeeders: 0,
      includeUnknownSeederCount: true,
      minRatio: 0
    )
    let reclaimReport = qbState.reclaimReport(criteria: reclaimCriteria)
    #expect(reclaimReport.candidates.contains { $0.id == stoppedID })
    qbState.actionNotice = nil
    #expect(qbState.makeReclaimRemovalRequest(for: [stoppedID], in: reclaimReport) == nil)
    #expect(qbState.actionNotice?.style == .error)

    qbState.actionNotice = nil
    #expect(await qbState.prepareReclaimRemovalRequest(for: [stoppedID], in: reclaimReport) == nil)
    #expect(qbState.actionNotice?.style == .error)

    let reclaimRequest = PendingRemovalRequest(
      torrentIDs: [stoppedID],
      defaultDeleteLocalData: false,
      reclaimConnectionEpoch: qbState.connectionEpoch
    )
    qbState.actionNotice = nil
    #expect(!(await qbState.canConfirmReclaimRemoval(reclaimRequest)))
    #expect(qbState.actionNotice?.style == .error)

    // Working exempt tracker hiding an unmatched tier-0 alias must be probed and blocked.
    let hiddenAliasID = try #require(TorrentID(validating: hiddenAliasHash))
    let hiddenAliasTorrent = try #require(qbState.torrentsByID[hiddenAliasID])
    qbState.actionNotice = nil
    await qbState.removeTorrents([hiddenAliasTorrent], deleteLocalData: false)
    #expect(qbTransport.paths.contains { $0.hasSuffix("/torrents/trackers") })
    #expect(qbState.torrentsByID[hiddenAliasID]?.allTrackerHosts == ["alias.test", "exempt.test"])
    #expect(qbState.actionNotice?.style == .error)
    #expect(!qbTransport.paths.contains { $0.hasSuffix("/torrents/delete") })
  }

  @Test("verifiedTrackerTargets upgrades unprobed tracker telemetry and never downgrades live")
  func verifiedTrackerTargetsTelemetryUpgrade() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let stoppedHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let stoppedJSON = """
      {
        "hash": "\(stoppedHash)",
        "name": "Stopped.Upgrade.2026",
        "state": "stoppedUP",
        "progress": 1.0,
        "total_size": 10000000000,
        "amount_left": 0,
        "dlspeed": 0,
        "upspeed": 0,
        "ratio": 1.2,
        "uploaded": 12000000000,
        "downloaded": 10000000000,
        "eta": -1,
        "save_path": "/downloads",
        "added_on": 1700000000,
        "completion_on": 1700001000,
        "last_activity": 1700002000,
        "seeding_time": 3600,
        "tracker": "",
        "trackers_count": 1,
        "is_private": true
      }
      """
    let trackersJSON = """
      [{"url":"https://main.test/announce","tier":0,"status":2,"num_seeds":3,"num_peers":0}]
      """
    let enteredTrackers = AsyncStream<Void>.makeStream()
    let releaseTrackers = AsyncStream<Void>.makeStream()
    let gate = TrackerRequestGate(
      entered: enteredTrackers.continuation, release: releaseTrackers.stream
    )
    let transport = UnreadableQBittorrentTransport(
      mainDataJSON: """
        {
          "rid": 1,
          "full_update": true,
          "server_state": { "dl_info_speed": 0, "up_info_speed": 0 },
          "torrents": { "\(stoppedHash)": \(stoppedJSON) }
        }
        """,
      torrentsInfoJSON: "[\(stoppedJSON)]",
      trackersByHashJSON: [stoppedHash: trackersJSON],
      onTrackersRequest: { _ in
        await gate.wait()
      }
    )
    let profile = ServerProfile(
      name: "qB", host: "192.168.1.32", port: 8080, engine: .qbittorrent
    )
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let override = TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(isEnabled: false),
      trackerOverrides: [override]
    )
    state.trackerProfiles = [
      TrackerProfile(
        displayName: "Main",
        hostRules: [TrackerHostRule(host: "main.test")],
        linkedHitAndRunOverrideID: override.id
      )
    ]
    await state.refresh(forceSessionFetch: true)

    let id = try #require(TorrentID(validating: stoppedHash))
    let unprobed = try #require(state.torrentsByID[id])
    #expect(!unprobed.hasTrackerStatsTelemetry)

    // Upgrade unprobed stopped torrent after verified /torrents/trackers fetch.
    let task = Task { await state.verifiedTrackerTargets([unprobed], epoch: state.connectionEpoch) }
    var enteredIterator = enteredTrackers.stream.makeAsyncIterator()
    _ = await enteredIterator.next()
    releaseTrackers.continuation.finish()
    let verified = try #require(await task.value)
    #expect(verified.first?.hasTrackerStatsTelemetry == true)
    #expect(verified.first?.allTrackerHosts == ["main.test"])
    #expect(state.torrentsByID[id]?.hasTrackerStatsTelemetry == true)

    // A stale unprobed target cannot downgrade live.hasTrackerStatsTelemetry from true to false.
    let liveVerified = try #require(state.torrentsByID[id])
    #expect(liveVerified.hasTrackerStatsTelemetry)
    let merged = liveVerified.mergingVerifiedTrackerDetails(from: unprobed)
    #expect(merged.hasTrackerStatsTelemetry)

    // Also verify removeTorrents preserves the unreadable-link error notice on reclaim failure.
    let (defaults2, suite2) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults2, suiteName: suite2) }
    defaults2.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    let reclaimTransport = UnreadableQBittorrentTransport(
      mainDataJSON: """
        {
          "rid": 1,
          "full_update": true,
          "server_state": { "dl_info_speed": 0, "up_info_speed": 0 },
          "torrents": { "\(stoppedHash)": \(stoppedJSON) }
        }
        """,
      torrentsInfoJSON: "[\(stoppedJSON)]",
      trackersByHashJSON: [stoppedHash: trackersJSON]
    )
    let state2 = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: reclaimTransport,
      userDefaults: defaults2,
      autoStartPolling: false
    )
    await state2.refresh(forceSessionFetch: true)
    state2.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(isEnabled: false),
      trackerOverrides: [override]
    )
    let unprobed2 = try #require(state2.torrentsByID[id])
    let request = PendingRemovalRequest(
      torrentIDs: [id],
      defaultDeleteLocalData: false,
      reclaimConnectionEpoch: state2.connectionEpoch
    )
    let key = state2.removalSafetyKey(for: request)
    await state2.removeTorrents([unprobed2], deleteLocalData: false, verifiedKey: key)
    #expect(state2.actionNotice?.style == .error)
    #expect(
      state2.actionNotice?.message
        == L10n.string(
          "Cannot verify H&R protection. Restore tracker profiles before pausing or removing."
        )
    )
  }

  @Test("Pause guardrail counts only running protected torrents and bypass sends nil ids")
  func testPauseGuardrailToastConfirmationAndBypass() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let protectedTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 1) })
    )

    // Default mode: stops immediately with warning toast
    await state.toggleStartPause(for: protectedTorrent)
    #expect(state.pendingPauseConfirmation == nil)
    #expect(state.actionNotice?.style == .warning)

    let stopCountAfterDefault = transport.calls.filter { $0.method == "torrent-stop" }.count

    // Confirmation mode: id=1 is running & protected, id=3 is ALREADY paused & protected -> count 1
    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    await state.pauseAllTorrents()
    #expect(state.pendingPauseConfirmation == .all)
    #expect(state.resolvePauseConfirmation(.all).protectedTargets.count == 1)
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.count == stopCountAfterDefault)

    // pauseNonProtectedTorrents stops running non-protected ids [2, 4], skipping running id=1
    state.pendingPauseConfirmation = nil
    await state.pauseNonProtectedTorrents()
    let nonProtectedCall = try #require(
      transport.calls.last(where: { $0.method == "torrent-stop" })
    )
    #expect(Set(nonProtectedCall.arguments["ids"] as? [Int] ?? []) == Set([2, 4]))

    // pauseAllTorrents(bypassHitAndRunConfirmation: true) sends torrent-stop with nil ids
    await state.pauseAllTorrents(bypassHitAndRunConfirmation: true)
    let bypassCall = try #require(transport.calls.last(where: { $0.method == "torrent-stop" }))
    #expect(bypassCall.arguments["ids"] == nil)
    #expect(state.actionNotice?.message.contains("1 H&R-protected torrent") == true)
  }

  @Test("updateTorrentSeedingLimits sends torrent-set and updates notice")
  func testUpdateTorrentSeedingLimits() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let protectedTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 1) })
    )
    await state.updateTorrentSeedingLimits(
      for: protectedTorrent,
      update: TorrentSeedingLimitsUpdate(
        seedRatioMode: .unlimited,
        seedIdleMode: .unlimited
      )
    )

    let setCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(setCall.arguments["ids"] as? [Int] == [1])
    #expect(setCall.arguments["seedRatioMode"] as? Int == 2)
    #expect(setCall.arguments["seedIdleMode"] as? Int == 2)
    #expect(state.actionNotice?.style == .success)
  }
}
