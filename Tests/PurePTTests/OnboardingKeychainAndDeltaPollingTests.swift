import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class MockLaunchAtLoginService: LaunchAtLoginManaging, @unchecked Sendable {
  private let lock = NSLock()
  private var currentStatus: LaunchAtLoginStatus
  private var forcedError: Error?
  private(set) var openSettingsCallCount: Int = 0

  init(initialStatus: LaunchAtLoginStatus = .disabled, forcedError: Error? = nil) {
    self.currentStatus = initialStatus
    self.forcedError = forcedError
  }

  var status: LaunchAtLoginStatus {
    lock.withLock { currentStatus }
  }

  func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
    try lock.withLock {
      if let forcedError {
        throw forcedError
      }
      if currentStatus == .unavailable {
        return .unavailable
      }
      currentStatus = enabled ? .enabled : .disabled
      return currentStatus
    }
  }

  func openSystemSettingsLoginItems() {
    lock.withLock {
      openSettingsCallCount += 1
    }
  }
}

private struct MockLaunchError: LocalizedError {
  var errorDescription: String? { "Simulated launch registration failure" }
}

private final class DeltaMockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let method: String
    let idsKind: String
    let fields: [String]
    let arguments: [String: String]
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var sessionCallsCount: Int = 0
  private var nextSessionSetArgs: [String: Any] = [:]
  private var isPTSafe: Bool = true
  private var currentDownloadDir: String = "/downloads/default"
  private var shouldFailRequests: Bool = false
  private var nextTorrentGetResponseJSON: String =
    #"{"result":"success","arguments":{"torrents":[]}}"#

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  var lastSessionSetArgs: [String: Any] {
    lock.withLock { nextSessionSetArgs }
  }

  func setShouldFail(_ fail: Bool) {
    lock.withLock { shouldFailRequests = fail }
  }

  func setPTSafe(_ safe: Bool) {
    lock.withLock { isPTSafe = safe }
  }

  func setTorrentGetResponseJSON(_ json: String) {
    lock.withLock { nextTorrentGetResponseJSON = json }
  }

  func resetCalls() {
    lock.withLock { calls.removeAll() }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let args = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let idsKind: String
    if let idsStr = args["ids"] as? String {
      idsKind = idsStr
    } else if let idsArr = args["ids"] as? [Int] {
      idsKind = "ids:\(idsArr)"
    } else {
      idsKind = "all"
    }
    let fields = args["fields"] as? [String] ?? []

    let (shouldFail, ptSafe, downloadDir, torrentGetJSON) = lock.withLock {
      () -> (Bool, Bool, String, String) in
      var stringArgs: [String: String] = [:]
      for (key, value) in args {
        stringArgs[key] = "\(value)"
      }
      calls.append(
        RecordedCall(method: method, idsKind: idsKind, fields: fields, arguments: stringArgs)
      )
      if method == "session-set" {
        nextSessionSetArgs = args
        if let dht = args["dht-enabled"] as? Bool,
          let pex = args["pex-enabled"] as? Bool,
          let lpd = args["lpd-enabled"] as? Bool
        {
          isPTSafe = !dht && !pex && !lpd
        }
        if let dir = args["download-dir"] as? String {
          currentDownloadDir = dir
        }
      }
      if method == "session-get" {
        sessionCallsCount += 1
      }
      return (shouldFailRequests, isPTSafe, currentDownloadDir, nextTorrentGetResponseJSON)
    }

    if shouldFail {
      throw URLError(.cannotConnectToHost)
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "session-get":
      let json = """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "\(downloadDir)",
            "dht-enabled": \(!ptSafe),
            "pex-enabled": \(!ptSafe),
            "lpd-enabled": \(!ptSafe),
            "peer-port": 51413
          }
        }
        """
      return (Data(json.utf8), okResponse)
    case "session-set":
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    case "session-stats":
      let json = """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": 1024,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 2048
          }
        }
        """
      return (Data(json.utf8), okResponse)
    case "torrent-get":
      return (Data(torrentGetJSON.utf8), okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Onboarding, Keychain & Delta Polling Tests")
@MainActor
struct OnboardingKeychainAndDeltaPollingTests {
  private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "onboarding")
  }

  private func makeTorrentJSON(
    id: Int,
    name: String = "Release.2026",
    includeFiles: Bool = false
  ) -> String {
    let filesBlock: String
    if includeFiles {
      filesBlock = """
        "files": [{"name": "movie.mkv", "length": 1000000, "bytesCompleted": 500000}],
        "fileStats": [{"bytesCompleted": 500000, "wanted": true, "priority": 0}],
        "peers": [{
          "address": "10.0.0.2",
          "clientName": "qBittorrent",
          "flagStr": "D",
          "progress": 0.5,
          "rateToClient": 100,
          "rateToPeer": 50
        }],
        """
    } else {
      filesBlock = ""
    }
    return """
      {
        "id": \(id),
        "name": "\(name)",
        "status": 4,
        "percentDone": 0.5,
        "totalSize": 1000000,
        "leftUntilDone": 500000,
        "rateDownload": 1000,
        "rateUpload": 500,
        "uploadRatio": 0.5,
        "uploadedEver": 500000,
        "downloadedEver": 500000,
        "eta": 100,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 1733300000,
        \(filesBlock)
        "hashString": "hash\(id)"
      }
      """
  }

  // MARK: - Keychain & Migration Tests

  @Test("ServerProfile encoding omits password while legacy JSON decodes for migration")
  func testServerProfilePasswordOmittedOnEncode() throws {
    let profile = ServerProfile(
      id: UUID(),
      name: "NAS",
      host: "10.0.0.5",
      username: "admin",
      password: "super-secret-password"
    )
    let encoded = try JSONEncoder().encode([profile])
    let jsonString = String(decoding: encoded, as: UTF8.self)
    #expect(!jsonString.contains("super-secret-password"))
    #expect(!jsonString.contains("\"password\""))

    let legacyJSON = """
      [{
        "id": "\(profile.id.uuidString)",
        "name": "NAS",
        "host": "10.0.0.5",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": false,
        "username": "admin",
        "password": "legacy-secret-password",
        "downloadDirPresets": []
      }]
      """
    let decoded = try JSONDecoder().decode([ServerProfile].self, from: Data(legacyJSON.utf8))
    #expect(decoded.count == 1)
    #expect(decoded[0].password == "legacy-secret-password")
  }

  @Test("Launch migration moves legacy passwords to CredentialStoring and scrubs UserDefaults")
  func testLaunchMigrationMovesPasswordsToCredentialStore() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profileID = UUID()
    let legacyJSON = """
      [{
        "id": "\(profileID.uuidString)",
        "name": "Seedbox",
        "host": "seed.example.com",
        "port": 443,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": true,
        "username": "ptuser",
        "password": "migrated-password",
        "downloadDirPresets": []
      }]
      """
    defaults.set(Data(legacyJSON.utf8), forKey: "PurePT.serverProfiles")

    let store = InMemoryCredentialStore()
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )

    #expect(state.profiles.first?.password == "migrated-password")
    #expect(store.snapshot()[profileID] == "migrated-password")

    let scrubbedData = try #require(defaults.data(forKey: "PurePT.serverProfiles"))
    let scrubbedString = String(decoding: scrubbedData, as: UTF8.self)
    #expect(!scrubbedString.contains("migrated-password"))
    #expect(!scrubbedString.contains("\"password\""))

    // Subsequent launch hydrates password from CredentialStoring
    let relaunchedState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )
    #expect(relaunchedState.profiles.first?.password == "migrated-password")
  }

  @Test("Failed Keychain write during migration preserves legacy UserDefaults payload")
  func testFailedMigrationPreservesLegacyPayload() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profileID = UUID()
    let legacyJSON = """
      [{
        "id": "\(profileID.uuidString)",
        "name": "Seedbox",
        "host": "seed.example.com",
        "port": 443,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": true,
        "username": "ptuser",
        "password": "keep-me-safe",
        "downloadDirPresets": []
      }]
      """
    defaults.set(Data(legacyJSON.utf8), forKey: "PurePT.serverProfiles")

    let failingStore = InMemoryCredentialStore(
      forcedSaveError: KeychainCredentialStoreError.unexpectedStatus(-25291)
    )
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: failingStore
    )
    #expect(state.actionNotice?.style == .error)

    // Subsequent profile mutation must NOT drop the unmigrated legacy password
    state.addProfile(
      ServerProfile(name: "Secondary", host: "10.0.0.2"),
      selectImmediately: false
    )

    let preservedData = try #require(defaults.data(forKey: "PurePT.serverProfiles"))
    let preservedString = String(decoding: preservedData, as: UTF8.self)
    #expect(preservedString.contains("keep-me-safe"))

    // Once Keychain is accessible again, next launch migrates and scrubs cleanly
    failingStore.setForcedSaveError(nil)
    let recoveredState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: failingStore
    )
    #expect(recoveredState.profiles.first?.password == "keep-me-safe")
    #expect(failingStore.snapshot()[profileID] == "keep-me-safe")
  }

  @Test("Keychain load failure surfaces notice and does not delete existing secret on rename")
  func testKeychainLoadFailurePreservesItemOnProfileUpdate() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profileID = UUID()
    let storedProfile = ServerProfile(
      id: profileID,
      name: "NAS",
      host: "nas.local",
      username: "admin",
      password: ""
    )
    defaults.set(try JSONEncoder().encode([storedProfile]), forKey: "PurePT.serverProfiles")

    let store = InMemoryCredentialStore(
      initialPasswords: [profileID: "valid-secret"],
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(-25293)
    )
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )
    #expect(state.actionNotice?.style == .error)
    #expect(state.profiles.first?.password.isEmpty == true)

    var renamed = try #require(state.profiles.first)
    renamed.name = "NAS Renamed"
    state.updateProfile(renamed)

    // Existing Keychain item must remain intact
    #expect(store.snapshot()[profileID] == "valid-secret")
  }

  @Test("Profile CRUD keeps CredentialStoring in sync and clears empty passwords")
  func testProfileCRUDSyncsCredentialStore() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = InMemoryCredentialStore()
    let state = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )

    let remote = ServerProfile(
      id: UUID(),
      name: "Remote",
      host: "192.168.1.50",
      username: "user",
      password: "secret-1"
    )
    state.addProfile(remote, selectImmediately: false)
    #expect(store.snapshot()[remote.id] == "secret-1")

    var updated = remote
    updated.password = "secret-2"
    state.updateProfile(updated)
    #expect(store.snapshot()[remote.id] == "secret-2")

    updated.password = ""
    state.updateProfile(updated)
    #expect(store.snapshot()[remote.id] == nil)

    updated.password = "secret-3"
    state.updateProfile(updated)
    #expect(store.snapshot()[remote.id] == "secret-3")

    state.deleteProfile(remote.id)
    #expect(store.snapshot()[remote.id] == nil)
  }

  @Test("applyOnboardingServerProfile updates selected remote profile and preserves presets")
  func testApplyOnboardingServerProfileUpdatesSelectedAndPreservesPresets() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let remoteA = ServerProfile(
      id: UUID(),
      name: "Remote A",
      host: "a.example.com",
      downloadDirPresets: ["/a/movies"]
    )
    let remoteB = ServerProfile(
      id: UUID(),
      name: "Remote B",
      host: "b.example.com",
      downloadDirPresets: ["/b/tv", "/b/music"]
    )
    let state = AppState(
      profiles: [.defaultLocal, remoteA, remoteB],
      selectedProfileID: remoteB.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let editedB = ServerProfile(
      name: "Remote B Updated",
      host: "b2.example.com",
      port: 9092,
      username: "userb",
      password: "pw-b",
      downloadDirPresets: []
    )
    state.applyOnboardingServerProfile(editedB, isRemote: true)

    #expect(state.profiles.count == 3)
    #expect(state.profiles[1].host == "a.example.com")
    #expect(state.profiles[2].id == remoteB.id)
    #expect(state.profiles[2].host == "b2.example.com")
    #expect(state.profiles[2].downloadDirPresets == ["/b/tv", "/b/music"])
  }

  // MARK: - Onboarding & Launch at Login Tests

  @Test("First-run detection skips existing users and presents for fresh installs")
  func testShouldPresentOnboardingOnLaunch() throws {
    let (freshDefaults, freshSuiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: freshDefaults, suiteName: freshSuiteName) }
    #expect(AppState.shouldPresentOnboardingOnLaunch(userDefaults: freshDefaults))

    let (existingDefaults, existingSuiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: existingDefaults, suiteName: existingSuiteName) }
    existingDefaults.set(Data("[]".utf8), forKey: "PurePT.serverProfiles")
    #expect(!AppState.shouldPresentOnboardingOnLaunch(userDefaults: existingDefaults))

    existingDefaults.set(false, forKey: "PurePT.hasCompletedOnboarding")
    #expect(AppState.shouldPresentOnboardingOnLaunch(userDefaults: existingDefaults))

    existingDefaults.set(true, forKey: "PurePT.hasCompletedOnboarding")
    #expect(!AppState.shouldPresentOnboardingOnLaunch(userDefaults: existingDefaults))
  }

  @Test("Onboarding dismissal and modal sheet state")
  func testOnboardingDismissalAndModalState() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let state = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.openOnboardingWizard()
    #expect(state.isOnboardingPresented)
    #expect(state.isAnyModalSheetPresented)

    state.dismissOnboarding()
    state.stopPolling()
    #expect(!state.isOnboardingPresented)
    #expect(state.hasCompletedOnboarding)
    #expect(defaults.bool(forKey: "PurePT.hasCompletedOnboarding"))
  }

  @Test(
    "End-to-end onboarding enforces PT Safe Mode, sets save folder, and enables Launch at Login")
  func testOnboardingEndToEndConfiguration() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let transport = DeltaMockTransport()
    transport.setPTSafe(false)
    let store = InMemoryCredentialStore()
    let launchService = MockLaunchAtLoginService(initialStatus: .disabled)

    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store,
      launchAtLoginService: launchService
    )
    state.openOnboardingWizard()

    let remoteProfile = ServerProfile(
      id: UUID(),
      name: "Seedbox",
      host: "seed.local",
      port: 9091,
      username: "pt",
      password: "onboarding-password"
    )
    let testResult = await state.testConnection(for: remoteProfile)
    if case .success(let config) = testResult {
      #expect(!config.isPTSafe)
    } else {
      Issue.record("Expected testConnection to succeed")
    }

    state.applyOnboardingServerProfile(remoteProfile, isRemote: true)
    #expect(state.selectedProfile.host == "seed.local")
    #expect(store.snapshot()[state.selectedProfile.id] == "onboarding-password")

    let completed = await state.applyOnboardingStep2(
      ptSafeMode: true,
      downloadDir: "/Volumes/Media/PT",
      launchAtLogin: true
    )
    state.stopPolling()

    #expect(completed)
    #expect(state.hasCompletedOnboarding)
    #expect(!state.isOnboardingPresented)
    #expect(state.ptSafeModeEnabled)
    #expect(state.isLaunchAtLoginEnabled)
    #expect(state.selectedProfile.downloadDirPresets.contains("/Volumes/Media/PT"))
    #expect(state.sessionConfig?.isPTSafe == true)
    #expect(state.sessionConfig?.downloadDir == "/Volumes/Media/PT")
  }

  @Test("Offline onboarding completion saves preferences cleanly without blocking")
  func testOfflineOnboardingCompletion() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let transport = DeltaMockTransport()
    transport.setShouldFail(true)
    let launchService = MockLaunchAtLoginService(initialStatus: .requiresApproval)

    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      launchAtLoginService: launchService
    )
    state.openOnboardingWizard()

    let completed = await state.applyOnboardingStep2(
      ptSafeMode: true,
      downloadDir: "/tmp/offline-pt",
      launchAtLogin: false
    )
    state.stopPolling()

    #expect(completed)
    #expect(state.hasCompletedOnboarding)
    #expect(!state.isOnboardingPresented)
    #expect(state.selectedProfile.downloadDirPresets.contains("/tmp/offline-pt"))
    #expect(state.launchAtLoginStatus == .disabled)
  }

  @Test("LaunchAtLoginManaging handles unavailable, requiresApproval, and error states")
  func testLaunchAtLoginServiceTransitions() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let unavailableService = MockLaunchAtLoginService(initialStatus: .unavailable)
    let unavailableState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      launchAtLoginService: unavailableService
    )
    #expect(unavailableState.launchAtLoginStatus == .unavailable)
    #expect(!unavailableState.isLaunchAtLoginEnabled)

    let failingService = MockLaunchAtLoginService(
      initialStatus: .disabled,
      forcedError: MockLaunchError()
    )
    let failingState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      launchAtLoginService: failingService
    )
    let didSucceed = failingState.setLaunchAtLogin(true)
    #expect(!didSucceed)
    #expect(failingState.actionNotice?.style == .error)

    let approvalService = MockLaunchAtLoginService(initialStatus: .requiresApproval)
    let approvalState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      launchAtLoginService: approvalService
    )
    #expect(approvalState.isLaunchAtLoginEnabled)
    approvalState.openSystemSettingsLoginItems()
    #expect(approvalService.openSettingsCallCount == 1)
  }

  // MARK: - Delta RPC Polling, On-Demand Inspector & Backoff Tests

  @Test("TransmissionRPCClient encodes recently-active and omits files from standardTorrentFields")
  func testRPCClientDeltaAndStandardFields() async throws {
    #expect(!TransmissionRPCClient.standardTorrentFields.contains("files"))
    #expect(!TransmissionRPCClient.standardTorrentFields.contains("fileStats"))
    #expect(!TransmissionRPCClient.standardTorrentFields.contains("peers"))
    #expect(!TransmissionRPCClient.standardTorrentFields.contains("pieces"))

    let transport = DeltaMockTransport()
    let t1 = makeTorrentJSON(id: 101, name: "Delta.Torrent")
    transport.setTorrentGetResponseJSON(
      """
      {"result":"success","arguments":{"torrents":[\(t1)],"removed":[55,88]}}
      """
    )

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    let delta = try await client.getRecentlyActiveTorrents()
    #expect(delta.torrents.count == 1)
    #expect(delta.torrents[0].id == TorrentID("hash101"))
    #expect(
      delta.removedIDs == [.fallback(transmissionID: 55), .fallback(transmissionID: 88)]
    )

    let recorded = try #require(transport.recordedCalls.last)
    #expect(recorded.idsKind == "recently-active")
    #expect(!recorded.fields.contains("files"))
    #expect(!recorded.fields.contains("fileStats"))

    // Omitted removed array decodes as empty
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[]}}"#
    )
    let emptyDelta = try await client.getRecentlyActiveTorrents()
    #expect(emptyDelta.torrents.isEmpty)
    #expect(emptyDelta.removedIDs.isEmpty)
  }

  @Test(
    "TorrentDeltaMerger merges updates, appends new, removes deleted, and preserves empty delta")
  func testTorrentDeltaMerger() throws {
    let makeTorrent: (Int, String) throws -> Torrent = { id, name in
      let json = self.makeTorrentJSON(id: id, name: name)
      return try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
    }

    let t1 = try makeTorrent(1, "One")
    let t2 = try makeTorrent(2, "Two")
    let t1Updated = try makeTorrent(1, "One-Updated")
    let t3New = try makeTorrent(3, "Three")

    let merged = TorrentDeltaMerger.merge(
      current: [t1, t2],
      updated: [t1Updated, t3New],
      removedIDs: [TorrentID("hash2"), .fallback(transmissionID: 999)]
    )
    #expect(merged.map(\.id) == [TorrentID("hash1"), TorrentID("hash3")])
    #expect(merged[0].name == "One-Updated")

    let preserved = TorrentDeltaMerger.merge(current: merged, updated: [], removedIDs: [])
    #expect(preserved.map(\.id) == [TorrentID("hash1"), TorrentID("hash3")])
  }

  @Test("AppState delta polling sequence, periodic full resync, and on-demand inspector files")
  func testAppStateDeltaPollingAndOnDemandInspector() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let transport = DeltaMockTransport()
    let t1 = makeTorrentJSON(id: 1, name: "First")
    let t2 = makeTorrentJSON(id: 2, name: "Second")
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1),\#(t2)]}}"#
    )

    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    // Tick 1: initial full sync (no files/fileStats/peers)
    await state.refresh(forceSessionFetch: true)
    #expect(state.torrents.map(\.id) == [TorrentID("hash1"), TorrentID("hash2")])
    let tick1Call = transport.recordedCalls.last { $0.method == "torrent-get" }
    #expect(tick1Call?.idsKind == "all")
    #expect(tick1Call?.fields.contains("files") == false)

    // Tick 2: delta sync updates torrent 1 and removes torrent 2
    transport.resetCalls()
    let t1Updated = makeTorrentJSON(id: 1, name: "First.Updated")
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1Updated)],"removed":[2]}}"#
    )
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.map(\.id) == [TorrentID("hash1")])
    #expect(state.torrents.first?.name == "First.Updated")
    let tick2Call = transport.recordedCalls.last { $0.method == "torrent-get" }
    #expect(tick2Call?.idsKind == "recently-active")

    // Open inspector for torrent 1 -> fetches files, fileStats, peers on-demand
    let t1WithFiles = makeTorrentJSON(id: 1, name: "First.Updated", includeFiles: true)
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1WithFiles)]}}"#
    )
    state.selectedTorrentID = TorrentID("hash1")
    state.isInspectorPresented = true
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(state.selectedTorrent?.files.count == 1)
    #expect(state.selectedTorrent?.peers.count == 1)

    // Subsequent lightweight delta poll preserves cached inspector files
    let t1Light = makeTorrentJSON(id: 1, name: "First.Tick3")
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1Light)]}}"#
    )
    state.isInspectorPresented = false
    await state.refresh(forceSessionFetch: false)
    #expect(state.selectedTorrent?.name == "First.Tick3")
    #expect(state.selectedTorrent?.files.count == 1)

    // Switching selection clears cached files
    state.selectedTorrentID = nil
    #expect(state.selectedTorrentFiles.isEmpty)
    #expect(state.selectedTorrentFilesID == nil)

    // Reaching periodic full resync threshold triggers "all"
    for _ in 0..<(AppState.fullResyncIntervalTicks - 2) {
      await state.refresh(forceSessionFetch: false)
    }
    transport.resetCalls()
    await state.refresh(forceSessionFetch: false)
    let resyncCall = transport.recordedCalls.last { $0.method == "torrent-get" }
    #expect(resyncCall?.idsKind == "all")
  }

  @Test("Closing inspector cancels queued or superseded inspector detail refresh")
  func testClosingInspectorCancelsQueuedDetailRefresh() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let transport = DeltaMockTransport()
    let t1 = makeTorrentJSON(id: 1, name: "First")
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1)]}}"#
    )

    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)
    state.selectedTorrentID = TorrentID("hash1")

    // Opening then immediately closing the inspector cancels the queued background task.
    transport.resetCalls()
    state.isInspectorPresented = true
    state.isInspectorPresented = false
    await Task.yield()
    await state.refresh(forceSessionFetch: false)
    let cancelledDetailCalls = transport.recordedCalls.filter {
      $0.method == "torrent-get" && $0.idsKind == "ids:[1]"
    }
    #expect(cancelledDetailCalls.isEmpty)

    // Direct refresh supersedes the queued task from opening the inspector, so no stale
    // background fetch runs later after closing the inspector.
    transport.resetCalls()
    let t1WithFiles = makeTorrentJSON(id: 1, name: "First.Detailed", includeFiles: true)
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1WithFiles)]}}"#
    )
    state.isInspectorPresented = true
    await state.refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
    #expect(state.selectedTorrent?.files.count == 1)

    let t1Light = makeTorrentJSON(id: 1, name: "First.Light")
    transport.setTorrentGetResponseJSON(
      #"{"result":"success","arguments":{"torrents":[\#(t1Light)]}}"#
    )
    state.isInspectorPresented = false
    await Task.yield()
    await state.refresh(forceSessionFetch: false)
    let detailCalls = transport.recordedCalls.filter {
      $0.method == "torrent-get" && $0.idsKind == "ids:[1]"
    }
    #expect(detailCalls.count == 1)
    #expect(state.selectedTorrent?.name == "First.Light")
    #expect(state.selectedTorrent?.files.count == 1)
  }

  @Test("PollingBackoffPolicy and AppState currentBackoffDelay follow 1.5s -> 3s -> 6s -> 15s")
  func testExponentialBackoffPolicyAndReset() async throws {
    var policy = PollingBackoffPolicy()
    #expect(policy.nextDelay(baseInterval: 1.5) == 1.5)

    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5) == 1.5)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5) == 3.0)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5) == 6.0)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5) == 15.0)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5) == 15.0)

    // Respects larger user-configured baseInterval
    #expect(policy.nextDelay(baseInterval: 20.0) == 20.0)

    policy.recordSuccess()
    #expect(policy.nextDelay(baseInterval: 1.5) == 1.5)

    // AppState integration
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let transport = DeltaMockTransport()
    transport.setShouldFail(true)
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: false)
    #expect(state.currentBackoffDelay == 1.5)
    await state.refresh(forceSessionFetch: false)
    #expect(state.currentBackoffDelay == 3.0)
    await state.refresh(forceSessionFetch: false)
    #expect(state.currentBackoffDelay == 6.0)
    await state.refresh(forceSessionFetch: false)
    #expect(state.currentBackoffDelay == 15.0)

    // Recovery resets backoff
    transport.setShouldFail(false)
    await state.refresh(forceSessionFetch: false)
    #expect(state.currentBackoffDelay == nil)
    #expect(state.connectionState.isConnected)
  }

  @Test("AppLaunchConfiguration isolates smoke-test launches from live defaults and Keychain")
  func testSmokeLaunchConfigurationIsolation() throws {
    let normalConfig = AppLaunchConfiguration.from(environment: [:])
    #expect(!normalConfig.isSmokeTest)
    #expect(normalConfig.smokeDefaultsSuiteName == nil)

    let (smokeDefaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "smoke")
    defer { TestUserDefaults.cleanup(defaults: smokeDefaults, suiteName: suiteName) }

    let envConfig = AppLaunchConfiguration.from(environment: [
      AppLaunchConfiguration.smokeTestEnvKey: "1",
      AppLaunchConfiguration.smokeDefaultsSuiteEnvKey: suiteName,
    ])
    #expect(envConfig.isSmokeTest)
    #expect(envConfig.smokeDefaultsSuiteName == suiteName)

    let smokeState = AppState.makeForLaunch(
      environment: [
        AppLaunchConfiguration.smokeTestEnvKey: "1",
        AppLaunchConfiguration.smokeDefaultsSuiteEnvKey: suiteName,
      ],
      smokeUserDefaults: smokeDefaults
    )
    defer { smokeState.stopPolling() }

    #expect(smokeState.isSmokeIsolatedForTesting)
    #expect(!smokeState.isOnboardingPresented)
    #expect(smokeState.profiles.count == 1)
    #expect(smokeState.selectedProfile.host == "smoke.invalid")
    #expect(smokeState.selectedProfile.port == 0)
    #expect(smokeState.selectedProfile.rpcURL == nil)
    #expect(!smokeState.selectedProfile.isLocal)

    let uniqueMarker = "smoke-only-\(UUID().uuidString)"
    smokeState.profiles[0].name = uniqueMarker
    let persistedData = smokeDefaults.data(forKey: "PurePT.serverProfiles")
    #expect(persistedData != nil)
    if let persistedData {
      let decoded = try JSONDecoder().decode([ServerProfile].self, from: persistedData)
      #expect(decoded.first?.name == uniqueMarker)
    }

    if let standardData = UserDefaults.standard.data(forKey: "PurePT.serverProfiles"),
      let standardString = String(data: standardData, encoding: .utf8)
    {
      #expect(!standardString.contains(uniqueMarker))
    }
  }

  // MARK: - Issue #67 Regression Tests

  @Test("Keychain save failure tracks pending save, avoids UserDefaults leak, and retries")
  func testKeychainSaveFailureTracksPendingAndRetries() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = InMemoryCredentialStore(
      forcedSaveError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let state = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )

    let remote = ServerProfile(
      id: UUID(),
      name: "NAS",
      host: "nas.example.com",
      port: 9091,
      username: "pt",
      password: "never-leak-to-userdefaults"
    )
    let addStatus = state.addProfile(remote, selectImmediately: false)
    #expect(addStatus.isFailure)
    #expect(state.hasPendingCredentialSave(for: remote.id))
    #expect(store.snapshot()[remote.id] == nil)

    let persistedData = try #require(defaults.data(forKey: "PurePT.serverProfiles"))
    let persistedString = String(decoding: persistedData, as: UTF8.self)
    #expect(!persistedString.contains("never-leak-to-userdefaults"))

    var edited = remote
    edited.password = "updated-secret-never-leak"
    let updateStatus = state.updateProfile(edited)
    #expect(updateStatus.isFailure)
    #expect(state.hasPendingCredentialSave(for: remote.id))
    #expect(store.snapshot()[remote.id] == nil)

    let persistedAfterUpdate = try #require(defaults.data(forKey: "PurePT.serverProfiles"))
    let stringAfterUpdate = String(decoding: persistedAfterUpdate, as: UTF8.self)
    #expect(!stringAfterUpdate.contains("updated-secret-never-leak"))

    // Once Keychain recovers, retryPendingCredentialSaves and persistProfiles sync the credential
    store.setForcedSaveError(nil)
    #expect(state.retryPendingCredentialSaves())
    #expect(!state.hasPendingCredentialSave(for: remote.id))
    #expect(store.snapshot()[remote.id] == "updated-secret-never-leak")
  }

  @Test("Intentional password clearing removes Keychain item after load failure")
  func testIntentionalPasswordClearingAfterKeychainLoadFailure() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profileID = UUID()
    let storedProfile = ServerProfile(
      id: profileID,
      name: "NAS",
      host: "nas.local",
      username: "admin",
      password: ""
    )
    defaults.set(try JSONEncoder().encode([storedProfile]), forKey: "PurePT.serverProfiles")

    let store = InMemoryCredentialStore(
      initialPasswords: [profileID: "valid-secret"],
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )
    #expect(state.hasFailedCredentialLoad(for: profileID))

    // Default update preserves item
    var renamed = try #require(state.profiles.first)
    renamed.name = "NAS 2"
    let defaultStatus = state.updateProfile(renamed)
    #expect(defaultStatus == .skippedUnchangedDueToLoadFailure)
    #expect(store.snapshot()[profileID] == "valid-secret")
    #expect(state.hasFailedCredentialLoad(for: profileID))

    // Explicit clearStoredPasswordIfEmpty deletes item
    let explicitStatus = state.updateProfile(renamed, clearStoredPasswordIfEmpty: true)
    #expect(explicitStatus == .saved)
    #expect(store.snapshot()[profileID] == nil)
    #expect(!state.hasFailedCredentialLoad(for: profileID))

    // Also verify clearStoredPassword(for:) directly
    let secondID = UUID()
    let secondStored = ServerProfile(id: secondID, name: "Box", host: "box.local", username: "u")
    defaults.set(try JSONEncoder().encode([secondStored]), forKey: "PurePT.serverProfiles")
    let secondStore = InMemoryCredentialStore(
      initialPasswords: [secondID: "secret-two"],
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let secondState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: secondStore
    )
    #expect(secondState.hasFailedCredentialLoad(for: secondID))
    let clearResult = secondState.clearStoredPassword(for: secondID)
    #expect(clearResult == .saved)
    #expect(secondStore.snapshot()[secondID] == nil)
    #expect(!secondState.hasFailedCredentialLoad(for: secondID))
  }

  @Test("Failed password clear clears in-memory password and retries deletion on recovery")
  func testFailedClearPasswordRetryDeletesInsteadOfResaving() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profileID = UUID()
    let storedProfile = ServerProfile(
      id: profileID,
      name: "NAS",
      host: "nas.local",
      username: "admin",
      password: ""
    )
    defaults.set(try JSONEncoder().encode([storedProfile]), forKey: "PurePT.serverProfiles")

    let store = InMemoryCredentialStore(
      initialPasswords: [profileID: "stale-secret"],
      forcedDeleteError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store
    )
    #expect(state.profiles.first?.password == "stale-secret")

    // clearStoredPassword fails on Keychain delete -> clears in-memory password and marks pending
    let failedClear = state.clearStoredPassword(for: profileID)
    #expect(failedClear.isFailure)
    #expect(state.profiles.first?.password == "")
    #expect(state.hasPendingCredentialSave(for: profileID))
    #expect(store.snapshot()[profileID] == "stale-secret")

    // Once Keychain recovers, retry deletes the stale secret instead of re-saving it
    store.setForcedDeleteError(nil)
    #expect(state.retryPendingCredentialSaves())
    #expect(!state.hasPendingCredentialSave(for: profileID))
    #expect(store.snapshot()[profileID] == nil)

    // Also test failed clear after Keychain load failure followed by retry via updateProfile
    let loadFailID = UUID()
    let loadFailStored = ServerProfile(
      id: loadFailID,
      name: "Box",
      host: "box.local",
      username: "admin",
      password: ""
    )
    defaults.set(try JSONEncoder().encode([loadFailStored]), forKey: "PurePT.serverProfiles")
    let loadFailStore = InMemoryCredentialStore(
      initialPasswords: [loadFailID: "locked-secret"],
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed),
      forcedSaveError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let loadFailState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: loadFailStore
    )
    #expect(loadFailState.hasFailedCredentialLoad(for: loadFailID))

    let draft = try #require(loadFailState.profiles.first)
    let firstClearAttempt = loadFailState.updateProfile(draft, clearStoredPasswordIfEmpty: true)
    #expect(firstClearAttempt.isFailure)
    #expect(loadFailState.hasPendingCredentialSave(for: loadFailID))
    #expect(loadFailStore.snapshot()[loadFailID] == "locked-secret")

    // Retrying updateProfile (even with clearStoredPasswordIfEmpty: false) must execute delete
    loadFailStore.setForcedSaveError(nil)
    let retryAttempt = loadFailState.updateProfile(draft, clearStoredPasswordIfEmpty: false)
    #expect(retryAttempt == .saved)
    #expect(!loadFailState.hasPendingCredentialSave(for: loadFailID))
    #expect(!loadFailState.hasFailedCredentialLoad(for: loadFailID))
    #expect(loadFailStore.snapshot()[loadFailID] == nil)
  }

  @Test("ServerProfile.basicAuthHeaderValue rejects empty or whitespace usernames")
  func testBasicAuthHeaderRequiresUsername() {
    let emptyUser = ServerProfile(
      name: "Test",
      host: "example.com",
      username: "",
      password: "secret"
    )
    #expect(emptyUser.basicAuthHeaderValue == nil)

    let whitespaceUser = ServerProfile(
      name: "Test",
      host: "example.com",
      username: "   ",
      password: "secret"
    )
    #expect(whitespaceUser.basicAuthHeaderValue == nil)

    let validUser = ServerProfile(
      name: "Test",
      host: "example.com",
      username: "ptuser",
      password: "secret"
    )
    #expect(validUser.basicAuthHeaderValue == "Basic cHR1c2VyOnNlY3JldA==")
  }

  @Test("applyOnboardingServerProfile preserves remotePathMappings and avoids clobbering remotes")
  func testApplyOnboardingPreservesMappingsAndAvoidsClobbering() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let mapping = RemotePathMapping(
      remotePrefix: "/volume1/Media", localMountPrefix: "/Volumes/Media")
    let existingRemote = ServerProfile(
      id: UUID(),
      name: "Existing NAS",
      host: "nas.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      downloadDirPresets: ["/volume1/Media/PT"],
      remotePathMappings: [mapping]
    )
    let state = AppState(
      profiles: [.defaultLocal, existingRemote],
      selectedProfileID: ServerProfile.defaultLocal.id,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )

    // Local selected -> Onboarding a new remote host appends instead of overwriting Existing NAS
    let newRemote = ServerProfile(
      name: "Seedbox",
      host: "seedbox.example.com",
      port: 9091,
      username: "seed",
      password: "pw"
    )
    state.applyOnboardingServerProfile(newRemote, isRemote: true)
    #expect(state.profiles.count == 3)
    #expect(state.profiles[1].id == existingRemote.id)
    #expect(state.profiles[1].remotePathMappings == [mapping])
    #expect(state.selectedProfile.host == "seedbox.example.com")

    // Re-running onboarding on the existing remote preserves remotePathMappings & presets
    let editedExisting = ServerProfile(
      name: "Existing NAS Updated",
      host: "nas.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "admin",
      password: "pw2",
      downloadDirPresets: [],
      remotePathMappings: []
    )
    state.selectProfile(ServerProfile.defaultLocal.id)
    state.applyOnboardingServerProfile(editedExisting, isRemote: true)
    #expect(state.profiles.count == 3)
    #expect(state.selectedProfile.id == existingRemote.id)
    #expect(state.selectedProfile.name == "Existing NAS Updated")
    #expect(state.selectedProfile.downloadDirPresets == ["/volume1/Media/PT"])
    #expect(state.selectedProfile.remotePathMappings == [mapping])
  }

  @Test("OnboardingWizardPolicy maps free space and mode-switch downloadDir safely")
  func testOnboardingWizardPolicy() {
    #expect(
      OnboardingWizardPolicy.freeSpaceState(
        for: FreeSpaceResult(path: "/x", sizeBytes: -1)
      ) == .unknown
    )
    #expect(
      OnboardingWizardPolicy.freeSpaceState(
        for: FreeSpaceResult(path: "/x", sizeBytes: 0)
      ) == .known(0)
    )
    #expect(
      OnboardingWizardPolicy.freeSpaceState(
        for: FreeSpaceResult(path: "/x", sizeBytes: 1024)
      ) == .known(1024)
    )

    #expect(
      OnboardingWizardPolicy.downloadDirAfterModeSwitch(
        toRemote: true,
        localDefaultDir: "/Users/test/Downloads"
      ) == ""
    )
    #expect(
      OnboardingWizardPolicy.downloadDirAfterModeSwitch(
        toRemote: false,
        localDefaultDir: "/Users/test/Downloads"
      ) == "/Users/test/Downloads"
    )
    #expect(
      OnboardingWizardPolicy.resolvedStep2DownloadDir(
        current: "",
        testedDownloadDir: nil,
        isRemote: true,
        localDefaultDir: "/Users/test/Downloads"
      ) == ""
    )
    #expect(
      OnboardingWizardPolicy.resolvedStep2DownloadDir(
        current: "",
        testedDownloadDir: nil,
        isRemote: false,
        localDefaultDir: "/Users/test/Downloads"
      ) == "/Users/test/Downloads"
    )
  }
}
