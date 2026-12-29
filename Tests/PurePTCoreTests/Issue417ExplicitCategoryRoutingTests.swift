import Foundation
import Testing

@testable import PurePTCore

private struct Issue417RecordedAddCall: Equatable, Sendable {
  enum Kind: String, Sendable {
    case legacyMetainfo
    case legacyMagnetOrURL
    case categoryMetainfo
    case categoryMagnetOrURL
  }

  let profileID: UUID
  let kind: Kind
  let downloadDir: String?
  let paused: Bool
  let labels: [String]
  let category: String?
  let autoManaged: Bool?
}

private final class Issue417CallRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [Issue417RecordedAddCall] = []

  func append(_ call: Issue417RecordedAddCall) {
    lock.withLock { storage.append(call) }
  }

  var calls: [Issue417RecordedAddCall] {
    lock.withLock { storage }
  }
}

private final class Issue417MemoryCredentials: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [UUID: String] = [:]

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.withLock { storage[profileID] }
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.withLock { storage[profileID] = password }
  }

  func deletePassword(for profileID: UUID) throws {
    lock.withLock { storage[profileID] = nil }
  }
}

private actor Issue417RecordingBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private let recorder: Issue417CallRecorder

  init(profile: ServerProfile, recorder: Issue417CallRecorder) {
    self.engineKind = profile.engine
    self.profile = profile
    self.recorder = recorder
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "issue417-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
  }

  func clearSession() {}

  func getSession() async throws -> SessionConfig {
    SessionConfig(
      version: engineKind == .qbittorrent ? "v5.0.3" : "4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}
  func getSessionStats() async throws -> SessionStats { SessionStats() }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }
  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: SessionStats(), summaries: [])
  }
  func portTest() async throws -> Bool { true }
  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    FreeSpaceResult(path: path, sizeBytes: 1_000_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] { [] }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
  }

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    recorder.append(
      Issue417RecordedAddCall(
        profileID: profile.id,
        kind: .legacyMetainfo,
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        category: nil,
        autoManaged: nil
      )
    )
    return AddTorrentResult(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      transmissionID: 1,
      name: "RecordedTorrent",
      hashString: "0123456789abcdef0123456789abcdef01234567",
      isDuplicate: false
    )
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    recorder.append(
      Issue417RecordedAddCall(
        profileID: profile.id,
        kind: .legacyMagnetOrURL,
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        category: nil,
        autoManaged: nil
      )
    )
    return AddTorrentResult(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      transmissionID: 1,
      name: "RecordedMagnet",
      hashString: "0123456789abcdef0123456789abcdef01234567",
      isDuplicate: false
    )
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    recorder.append(
      Issue417RecordedAddCall(
        profileID: profile.id,
        kind: .categoryMetainfo,
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        category: category,
        autoManaged: autoManaged
      )
    )
    return AddTorrentResult(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      transmissionID: 0,
      name: "RecordedTorrent",
      hashString: "0123456789abcdef0123456789abcdef01234567",
      isDuplicate: false
    )
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    recorder.append(
      Issue417RecordedAddCall(
        profileID: profile.id,
        kind: .categoryMagnetOrURL,
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        category: category,
        autoManaged: autoManaged
      )
    )
    return AddTorrentResult(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      transmissionID: 0,
      name: "RecordedMagnet",
      hashString: "0123456789abcdef0123456789abcdef01234567",
      isDuplicate: false
    )
  }

  func startTorrents(ids: [TorrentID]?) async throws {}
  func stopTorrents(ids: [TorrentID]?) async throws {}
  func verifyTorrents(ids: [TorrentID]) async throws {}
  func reannounceTorrents(ids: [TorrentID]) async throws {}
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {}
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {}
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {}
}

@Suite("Issue #417 Explicit qBittorrent Category Routing in CLI and Core")
struct Issue417ExplicitCategoryRoutingTests {
  private static func makeMagnet(trackerHost: String = "tracker.q.example") -> String {
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2F\(trackerHost)%2Fannounce"
  }

  private static func makeServer(
    name: String,
    engine: EngineKind,
    port: Int
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: "127.0.0.1",
      port: port,
      username: "",
      password: "",
      engine: engine
    )
  }

  private static func makeMinimalTorrentFile(announceHost: String = "tracker.q.example") throws
    -> (dir: URL, fileURL: URL)
  {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue417-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("sample.torrent")
    let announce = "https://\(announceHost)/announce"
    let content =
      "d8:announce\(announce.utf8.count):\(announce)"
      + "4:infod6:lengthi1024e4:name4:test12:piece lengthi16384e"
      + "6:pieces20:01234567890123456789ee"
    try Data(content.utf8).write(to: fileURL)
    return (dir, fileURL)
  }

  @Test("ImportRoutingRequest default categoryCapability derives from resolved server engine")
  func defaultCategoryCapabilityFollowsResolvedServer() {
    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let trans = Self.makeServer(name: "T", engine: .transmission, port: 9091)
    let routeToQ = TrackerProfile(
      displayName: "SiteQ",
      hostRules: [TrackerHostRule(host: "tracker.q.example", matchKind: .exact)],
      serverID: qbit.id
    )
    let routeToT = TrackerProfile(
      displayName: "SiteT",
      hostRules: [TrackerHostRule(host: "tracker.t.example", matchKind: .exact)],
      serverID: trans.id
    )

    let directQ = ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: .cli,
        explicitServerQuery: "Q",
        explicitCategory: "Movies",
        fallbackServer: trans,
        servers: [trans, qbit],
        trackerProfiles: [],
        hitAndRunPolicy: HitAndRunPolicy()
      )
    )
    #expect(directQ.plan?.targetServer.id == qbit.id)
    #expect(directQ.plan?.category == "Movies")

    let routedQ = ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: .browserHandoff,
        trackerInputs: ["tracker.q.example"],
        explicitCategory: "Movies",
        fallbackServer: trans,
        servers: [trans, qbit],
        trackerProfiles: [routeToQ],
        hitAndRunPolicy: HitAndRunPolicy()
      )
    )
    #expect(routedQ.plan?.targetServer.id == qbit.id)
    #expect(routedQ.plan?.category == "Movies")

    let directT = ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: .cli,
        explicitServerQuery: "T",
        explicitCategory: "Movies",
        fallbackServer: qbit,
        servers: [qbit, trans],
        trackerProfiles: [],
        hitAndRunPolicy: HitAndRunPolicy()
      )
    )
    #expect(directT.hold?.reason == .missingCategoryCapability(category: "Movies"))

    let routedT = ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: .browserHandoff,
        trackerInputs: ["tracker.t.example"],
        explicitCategory: "Movies",
        fallbackServer: qbit,
        servers: [qbit, trans],
        trackerProfiles: [routeToT],
        hitAndRunPolicy: HitAndRunPolicy()
      )
    )
    #expect(routedT.hold?.reason == .missingCategoryCapability(category: "Movies"))
  }

  @Test("CLI automation forwards explicit category for magnet via category-aware overload")
  func automationServiceForwardsCategoryForMagnet() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-417-magnet")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let trans = Self.makeServer(name: "T", engine: .transmission, port: 9091)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(trans)
    try store.upsertProfile(qbit)
    store.setSelectedProfileID(trans.id)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    let result = try await service.addTorrent(
      server: "Q",
      source: Self.makeMagnet(),
      paused: true,
      category: "  Movies  "
    )
    #expect(result.serverID == qbit.id)
    #expect(
      recorder.calls == [
        Issue417RecordedAddCall(
          profileID: qbit.id,
          kind: .categoryMagnetOrURL,
          downloadDir: nil,
          paused: true,
          labels: [],
          category: "Movies",
          autoManaged: nil
        )
      ]
    )
  }

  @Test("CLI automation forwards explicit category for torrent file via category-aware overload")
  func automationServiceForwardsCategoryForTorrentFile() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-417-file")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }
    let fixture = try Self.makeMinimalTorrentFile()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }

    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let trans = Self.makeServer(name: "T", engine: .transmission, port: 9091)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(trans)
    try store.upsertProfile(qbit)
    store.setSelectedProfileID(trans.id)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    let result = try await service.addTorrent(
      server: "Q",
      source: fixture.fileURL.path,
      paused: true,
      labels: ["4K"],
      category: "Movies"
    )
    #expect(result.serverID == qbit.id)
    #expect(
      recorder.calls == [
        Issue417RecordedAddCall(
          profileID: qbit.id,
          kind: .categoryMetainfo,
          downloadDir: nil,
          paused: true,
          labels: ["4K"],
          category: "Movies",
          autoManaged: nil
        )
      ]
    )
  }

  @Test("Tracker-routed CLI add from Transmission to qBittorrent preserves explicit category")
  func trackerRoutedAddToQBittorrentPreservesCategory() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-417-routed")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let trans = Self.makeServer(name: "T", engine: .transmission, port: 9091)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(trans)
    try store.upsertProfile(qbit)
    store.setSelectedProfileID(trans.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        displayName: "SiteQ",
        hostRules: [TrackerHostRule(host: "tracker.q.example", matchKind: .exact)],
        serverID: qbit.id
      )
    ])

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    let result = try await service.addTorrent(
      source: Self.makeMagnet(trackerHost: "tracker.q.example"),
      paused: true,
      category: "Movies",
      routeByTracker: true
    )
    #expect(result.serverID == qbit.id)
    #expect(recorder.calls.count == 1)
    #expect(recorder.calls.first?.category == "Movies")
    #expect(recorder.calls.first?.kind == .categoryMagnetOrURL)
  }

  @Test("CLI automation holds explicit category targeting Transmission without calling backend")
  func automationServiceHoldsCategoryOnTransmission() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-417-trans-hold")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let trans = Self.makeServer(name: "T", engine: .transmission, port: 9091)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(qbit)
    try store.upsertProfile(trans)
    store.setSelectedProfileID(qbit.id)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    do {
      _ = try await service.addTorrent(
        server: "T",
        source: Self.makeMagnet(),
        paused: true,
        category: "Movies"
      )
      Issue.record("Expected routingHeld for Transmission category request")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld(let detail) = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
      #expect(detail.contains("Movies"))
    }
    #expect(recorder.calls.isEmpty)
  }

  @Test("CLI automation rejects newline-containing category names instead of dropping them")
  func automationServiceRejectsNewlineCategory() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-417-newline")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(qbit)
    store.setSelectedProfileID(qbit.id)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    do {
      _ = try await service.addTorrent(
        server: "Q",
        source: Self.makeMagnet(),
        paused: true,
        category: "Movies\nInjected"
      )
      Issue.record("Expected invalidArguments for newline category name")
    } catch let error as PurePTAutomationError {
      guard case .invalidArguments = error else {
        Issue.record("Expected invalidArguments, got \(error)")
        return
      }
    }
    #expect(recorder.calls.isEmpty)
  }

  @Test("PurePTCLIRunner add --server Q --category Movies forwards category end-to-end")
  func cliRunnerForwardsCategoryToQBittorrent() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-417-cli")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let qbit = Self.makeServer(name: "Q", engine: .qbittorrent, port: 8080)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(qbit)
    store.setSelectedProfileID(qbit.id)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )
    let runner = PurePTCLIRunner(service: service)
    let output = await runner.run(arguments: [
      "add",
      Self.makeMagnet(),
      "--server", "Q",
      "--category", "Movies",
      "--paused",
      "--json",
    ])

    #expect(output.exitCode == 0)
    #expect(recorder.calls.count == 1)
    #expect(recorder.calls.first?.category == "Movies")
    #expect(recorder.calls.first?.kind == .categoryMagnetOrURL)
  }

  @Test(
    "CLI category-only add forwards to qBittorrent B when tracker profiles are malformed"
  )
  func categoryOnlyAddSkipsCorruptTrackerProfiles() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-464-category-corrupt-trackers"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = Self.makeServer(name: "A", engine: .transmission, port: 9091)
    let serverB = Self.makeServer(name: "B", engine: .qbittorrent, port: 8080)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(serverA)
    try store.upsertProfile(serverB)
    store.setSelectedProfileID(serverA.id)
    RestoreSafetyHoldState(heldProfileIDs: [serverA.id]).save(to: isolated.defaults)
    isolated.defaults.set(Data("{invalid".utf8), forKey: AppPersistenceKeys.trackerProfiles)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    let result = try await service.addTorrent(
      server: "B",
      source: Self.makeMagnet(trackerHost: "tracker.example"),
      paused: true,
      category: "Movies"
    )

    #expect(result.serverID == serverB.id)
    #expect(recorder.calls.count == 1)
    #expect(recorder.calls.first?.profileID == serverB.id)
    #expect(recorder.calls.first?.category == "Movies")
    #expect(recorder.calls.first?.kind == .categoryMagnetOrURL)

    let runner = PurePTCLIRunner(service: service)
    let output = await runner.run(arguments: [
      "add",
      Self.makeMagnet(trackerHost: "tracker.example"),
      "--server", "B",
      "--category", "Movies",
      "--paused",
      "--json",
    ])
    #expect(output.exitCode == 0)
    #expect(recorder.calls.count == 2)
    #expect(recorder.calls.last?.profileID == serverB.id)
    #expect(recorder.calls.last?.category == "Movies")
  }

  @Test(
    "CLI category-only add keeps hold and capability checks with malformed tracker profiles"
  )
  func categoryOnlyAddKeepsHoldAndCapabilityChecks() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-464-hold-capability-corrupt-trackers"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverB = Self.makeServer(name: "B", engine: .qbittorrent, port: 8080)
    let serverT = Self.makeServer(name: "T", engine: .transmission, port: 9091)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(serverB)
    try store.upsertProfile(serverT)
    store.setSelectedProfileID(serverB.id)
    RestoreSafetyHoldState(heldProfileIDs: [serverB.id]).save(to: isolated.defaults)
    isolated.defaults.set(Data("{invalid".utf8), forKey: AppPersistenceKeys.trackerProfiles)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    // Held target server B must still fail closed.
    do {
      _ = try await service.addTorrent(
        server: "B",
        source: Self.makeMagnet(),
        paused: true,
        category: "Movies"
      )
      Issue.record("Expected routingHeld for held server B")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld(let detail) = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
      #expect(detail.contains("B"))
    }

    // Unsupported category engine T must still fail closed.
    do {
      _ = try await service.addTorrent(
        server: "T",
        source: Self.makeMagnet(),
        paused: true,
        category: "Movies"
      )
      Issue.record("Expected routingHeld for Transmission server T")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld(let detail) = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
      #expect(detail.contains("Movies"))
    }

    #expect(recorder.calls.isEmpty)
  }

  @Test(
    "CLI opted-in route-by-tracker fails closed when tracker profiles are malformed"
  )
  func routeByTrackerFailsClosedOnCorruptTrackerProfiles() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-464-routed-corrupt-trackers"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverB = Self.makeServer(name: "B", engine: .qbittorrent, port: 8080)
    let store = PurePTStore(
      userDefaults: isolated.defaults,
      credentialStore: Issue417MemoryCredentials()
    )
    try store.upsertProfile(serverB)
    store.setSelectedProfileID(serverB.id)
    isolated.defaults.set(Data("{invalid".utf8), forKey: AppPersistenceKeys.trackerProfiles)

    let recorder = Issue417CallRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        Issue417RecordingBackend(profile: profile, recorder: recorder)
      }
    )

    do {
      _ = try await service.addTorrent(
        server: "B",
        source: Self.makeMagnet(trackerHost: "tracker.example"),
        paused: true,
        category: "Movies",
        routeByTracker: true
      )
      Issue.record("Expected routingHeld when routeByTracker is enabled with corrupt profiles")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld(let detail) = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
      #expect(detail.contains("tracker profiles"))
    }

    let runner = PurePTCLIRunner(service: service)
    let output = await runner.run(arguments: [
      "add",
      Self.makeMagnet(trackerHost: "tracker.example"),
      "--server", "B",
      "--category", "Movies",
      "--route-by-tracker",
      "--paused",
      "--json",
    ])
    #expect(output.exitCode != 0)
    #expect(recorder.calls.isEmpty)
  }
}
