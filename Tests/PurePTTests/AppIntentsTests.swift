import AppIntents
import AppKit
import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

extension TransmissionRPCClient {
  fileprivate func switchProfile(to replacement: ServerProfile, before mutation: String) {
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

private final class MockIntentsRPCTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let method: String
    let argumentsData: Data
    let authorizationHeader: String?
    let sessionIDHeader: String?
  }

  private let lock = NSLock()
  private var recordedCalls: [RecordedCall] = []
  private var sessionToken: String
  private var requireHandshake: Bool
  private var handshakeIssued = false
  private var altSpeedEnabled: Bool
  private var altSpeedDown: Int
  private var altSpeedUp: Int
  private var dhtEnabled: Bool
  private var pexEnabled: Bool
  private var lpdEnabled: Bool
  private var uploadSpeed: Int64
  private var downloadSpeed: Int64
  private var activeTorrentCount: Int
  private var pausedTorrentCount: Int
  private var totalTorrentCount: Int
  private var torrentsJSON: String
  private let onTorrentGet: (@Sendable () throws -> Void)?
  private var refusePTSafeModeEnforcement: Bool
  private var omitSafetyFlagsInSessionGet: Bool
  private var forcedErrorByMethod: [String: Error] = [:]

  init(
    sessionToken: String = "intents-session-token-42",
    requireHandshake: Bool = false,
    altSpeedEnabled: Bool = false,
    altSpeedDown: Int = 50,
    altSpeedUp: Int = 50,
    dhtEnabled: Bool = false,
    pexEnabled: Bool = false,
    lpdEnabled: Bool = false,
    uploadSpeed: Int64 = 1_572_864,
    downloadSpeed: Int64 = 5_242_880,
    activeTorrentCount: Int = 3,
    pausedTorrentCount: Int = 1,
    totalTorrentCount: Int = 4,
    torrentsJSON: String = "[]",
    onTorrentGet: (@Sendable () throws -> Void)? = nil,
    refusePTSafeModeEnforcement: Bool = false,
    omitSafetyFlagsInSessionGet: Bool = false
  ) {
    self.onTorrentGet = onTorrentGet
    self.sessionToken = sessionToken
    self.requireHandshake = requireHandshake
    self.altSpeedEnabled = altSpeedEnabled
    self.altSpeedDown = altSpeedDown
    self.altSpeedUp = altSpeedUp
    self.dhtEnabled = dhtEnabled
    self.pexEnabled = pexEnabled
    self.lpdEnabled = lpdEnabled
    self.uploadSpeed = uploadSpeed
    self.downloadSpeed = downloadSpeed
    self.activeTorrentCount = activeTorrentCount
    self.pausedTorrentCount = pausedTorrentCount
    self.totalTorrentCount = totalTorrentCount
    self.torrentsJSON = torrentsJSON
    self.refusePTSafeModeEnforcement = refusePTSafeModeEnforcement
    self.omitSafetyFlagsInSessionGet = omitSafetyFlagsInSessionGet
  }

  var calls: [RecordedCall] {
    lock.withLock { recordedCalls }
  }

  func setForcedError(_ error: Error?, forMethod method: String) {
    lock.withLock {
      forcedErrorByMethod[method] = error
    }
  }

  func setSessionFlags(dhtEnabled: Bool, pexEnabled: Bool, lpdEnabled: Bool) {
    lock.withLock {
      self.dhtEnabled = dhtEnabled
      self.pexEnabled = pexEnabled
      self.lpdEnabled = lpdEnabled
    }
  }

  func decodedArguments(at index: Int) throws -> [String: Any] {
    let data = lock.withLock { recordedCalls[index].argumentsData }
    let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    return obj ?? [:]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyData = request.httpBody ?? Data()
    let bodyObj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]
    let argsData = try JSONSerialization.data(withJSONObject: arguments)
    let authHeader = request.value(forHTTPHeaderField: "Authorization")
    let sessionHeader = request.value(forHTTPHeaderField: "X-Transmission-Session-Id")

    enum Action {
      case throwError(Error)
      case handshake409(String)
      case respond(Data)
    }

    if method == "torrent-get" { try onTorrentGet?() }
    let action: Action = lock.withLock {
      recordedCalls.append(
        RecordedCall(
          method: method,
          argumentsData: argsData,
          authorizationHeader: authHeader,
          sessionIDHeader: sessionHeader
        )
      )

      if let forced = forcedErrorByMethod[method] {
        return .throwError(forced)
      }

      if requireHandshake, !handshakeIssued, sessionHeader != sessionToken {
        handshakeIssued = true
        return .handshake409(sessionToken)
      }

      switch method {
      case "session-get":
        let safetyFields: String
        if omitSafetyFlagsInSessionGet {
          safetyFields = ""
        } else {
          safetyFields = """
            "dht-enabled": \(dhtEnabled),
            "pex-enabled": \(pexEnabled),
            "lpd-enabled": \(lpdEnabled),
            """
        }
        let payload = """
          {
            "result": "success",
            "arguments": {
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/Volumes/PT/Downloads",
              \(safetyFields)
              "peer-port": 51413,
              "alt-speed-enabled": \(altSpeedEnabled),
              "alt-speed-down": \(altSpeedDown),
              "alt-speed-up": \(altSpeedUp),
              "speed-limit-down-enabled": false,
              "speed-limit-down": 0,
              "speed-limit-up-enabled": false,
              "speed-limit-up": 0
            }
          }
          """
        return .respond(Data(payload.utf8))

      case "session-set":
        if let nextAlt = arguments["alt-speed-enabled"] as? Bool {
          altSpeedEnabled = nextAlt
        }
        if !refusePTSafeModeEnforcement {
          if let nextDHT = arguments["dht-enabled"] as? Bool {
            dhtEnabled = nextDHT
          }
          if let nextPEX = arguments["pex-enabled"] as? Bool {
            pexEnabled = nextPEX
          }
          if let nextLPD = arguments["lpd-enabled"] as? Bool {
            lpdEnabled = nextLPD
          }
        }
        return .respond(Data(#"{"result":"success","arguments":{}}"#.utf8))

      case "session-stats":
        let payload = """
          {
            "result": "success",
            "arguments": {
              "activeTorrentCount": \(activeTorrentCount),
              "downloadSpeed": \(downloadSpeed),
              "pausedTorrentCount": \(pausedTorrentCount),
              "torrentCount": \(totalTorrentCount),
              "uploadSpeed": \(uploadSpeed),
              "cumulative-stats": {
                "uploadedBytes": 1000,
                "downloadedBytes": 500,
                "filesAdded": 4,
                "sessionCount": 1,
                "secondsActive": 100
              },
              "current-stats": {
                "uploadedBytes": 100,
                "downloadedBytes": 50,
                "filesAdded": 1,
                "sessionCount": 1,
                "secondsActive": 10
              }
            }
          }
          """
        return .respond(Data(payload.utf8))

      case "torrent-get":
        let payload = #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#
        return .respond(Data(payload.utf8))

      default:
        return .respond(Data(#"{"result":"success","arguments":{}}"#.utf8))
      }
    }

    guard let url = request.url else {
      throw URLError(.badURL)
    }

    switch action {
    case .throwError(let error):
      throw error
    case .handshake409(let token):
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: 409,
          httpVersion: "HTTP/1.1",
          headerFields: ["X-Transmission-Session-Id": token]
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (Data(), response)
    case .respond(let data):
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: nil
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (data, response)
    }
  }
}

@Suite("App Intents & Shortcuts", .serialized)
struct AppIntentsTests {
  private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "intents")
  }

  private func persistProfiles(
    _ profiles: [ServerProfile],
    selectedID: UUID,
    in defaults: UserDefaults
  ) throws {
    let data = try JSONEncoder().encode(profiles)
    defaults.set(data, forKey: AppPersistenceKeys.profiles)
    defaults.set(selectedID.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
  }

  private func expectedBasicAuth(username: String, password: String) throws -> String {
    let raw = "\(username):\(password)"
    let data = try #require(raw.data(using: .utf8))
    return "Basic \(data.base64EncodedString())"
  }

  @Test("ToggleTurtleModeIntent toggles Alt-Speed, uses Keychain auth, and preserves PT Safe Mode")
  func toggleTurtleModeAndPTSafeInvariant() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileID = UUID()
    let profile = ServerProfile(
      id: profileID,
      name: "Seedbox",
      host: "seedbox.example.com",
      port: 9091,
      username: "ptuser",
      password: ""
    )
    try persistProfiles([profile], selectedID: profileID, in: defaults)

    let credentialStore = InMemoryCredentialStore(initialPasswords: [profileID: "keychain-pass-42"])
    let transport = MockIntentsRPCTransport(
      altSpeedEnabled: false,
      altSpeedDown: 250,
      altSpeedUp: 100
    )
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: credentialStore
      ),
      transportFactory: { transport }
    )

    let firstEnabled = try await PurePTIntentRuntime.$current.withValue(service) {
      let result = try await ToggleTurtleModeIntent().perform()
      return result.value
    }
    #expect(firstEnabled == true)

    let secondEnabled = try await PurePTIntentRuntime.$current.withValue(service) {
      let result = try await ToggleTurtleModeIntent().perform()
      return result.value
    }
    #expect(secondEnabled == false)

    let calls = transport.calls
    let setIndices = calls.indices.filter { calls[$0].method == "session-set" }
    #expect(setIndices.count == 2)

    let expectedAuth = try expectedBasicAuth(username: "ptuser", password: "keychain-pass-42")
    for call in calls {
      #expect(call.authorizationHeader == expectedAuth)
    }

    let firstSetArgs = try transport.decodedArguments(at: setIndices[0])
    #expect(firstSetArgs["alt-speed-enabled"] as? Bool == true)
    #expect(firstSetArgs["dht-enabled"] == nil)
    #expect(firstSetArgs["pex-enabled"] == nil)
    #expect(firstSetArgs["lpd-enabled"] == nil)

    let secondSetArgs = try transport.decodedArguments(at: setIndices[1])
    #expect(secondSetArgs["alt-speed-enabled"] as? Bool == false)
    #expect(secondSetArgs["dht-enabled"] == nil)
    #expect(secondSetArgs["pex-enabled"] == nil)
    #expect(secondSetArgs["lpd-enabled"] == nil)
  }

  @Test("SetTurtleModeIntent handles enable, disable, and toggle with alt-speed cap dialogs")
  func setTurtleModeActions() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    try persistProfiles([profile], selectedID: profile.id, in: defaults)

    let transport = MockIntentsRPCTransport(
      altSpeedEnabled: false,
      altSpeedDown: 1_500,
      altSpeedUp: 500
    )
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport }
    )

    try await PurePTIntentRuntime.$current.withValue(service) {
      let enableResult = try await SetTurtleModeIntent(action: .enable).perform()
      #expect(enableResult.value == true)

      let disableResult = try await SetTurtleModeIntent(action: .disable).perform()
      #expect(disableResult.value == false)

      let toggleResult = try await SetTurtleModeIntent(action: .toggle).perform()
      #expect(toggleResult.value == true)
    }

    let outcome = try await service.setTurtleMode(.enable)
    #expect(outcome.isEnabled == true)
    #expect(outcome.altSpeedDownKBps == 1_500)
    #expect(outcome.altSpeedUpKBps == 500)
    #expect(outcome.dialogText.contains("1.5 MB/s"))
    #expect(outcome.dialogText.contains("500 KB/s"))
  }

  @Test("PauseAllTorrentsIntent and ResumeAllTorrentsIntent honor H&R policy and protection")
  func pauseAllAndResumeAllTorrents() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    try persistProfiles([profile], selectedID: profile.id, in: defaults)

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true
    )
    defaults.set(try JSONEncoder().encode(policy), forKey: AppPersistenceKeys.hitAndRunPolicy)

    let torrentsJSON = """
      [
        {
          "id": 10,
          "name": "Protected.Release",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 1000,
          "uploadRatio": 0.25,
          "uploadedEver": 250000,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [
            {
              "host": "tracker.example",
              "lastAnnounceResult": "Success",
              "lastAnnounceSucceeded": true,
              "hasAnnounced": true
            }
          ],
          "labels": [],
          "hashString": "aaa",
          "isPrivate": true,
          "sizeWhenDone": 1000000,
          "recheckProgress": 0,
          "peersConnected": 2,
          "peersSendingToUs": 0,
          "peersGettingFromUs": 2,
          "secondsSeeding": 3600,
          "secondsDownloading": 100,
          "doneDate": 1700000100,
          "activityDate": 1700003700
        },
        {
          "id": 20,
          "name": "Public.Linux.ISO",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 500,
          "uploadRatio": 0.10,
          "uploadedEver": 100000,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [],
          "labels": [],
          "hashString": "bbb",
          "isPrivate": false,
          "sizeWhenDone": 1000000,
          "recheckProgress": 0,
          "peersConnected": 1,
          "peersSendingToUs": 0,
          "peersGettingFromUs": 1,
          "secondsSeeding": 60,
          "secondsDownloading": 60,
          "doneDate": 1700000060,
          "activityDate": 1700000120
        },
        {
          "id": 30,
          "name": "Already.Paused",
          "status": 0,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.0,
          "uploadedEver": 0,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [],
          "labels": [],
          "hashString": "ccc",
          "isPrivate": false,
          "sizeWhenDone": 1000000,
          "recheckProgress": 0,
          "peersConnected": 0,
          "peersSendingToUs": 0,
          "peersGettingFromUs": 0,
          "secondsSeeding": 0,
          "secondsDownloading": 60,
          "doneDate": 1700000060,
          "activityDate": 1700000060
        }
      ]
      """

    let transport = MockIntentsRPCTransport(torrentsJSON: torrentsJSON)
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport }
    )

    try await PurePTIntentRuntime.$current.withValue(service) {
      // Default PauseAllTorrentsIntent skips H&R-protected torrents.
      _ = try await PauseAllTorrentsIntent().perform()
      // Even with skipHitAndRunProtected=false, policy.allowExternalPauseOfProtected=false blocks.
      _ = try await PauseAllTorrentsIntent(skipHitAndRunProtected: false).perform()

      var optInPolicy = policy
      optInPolicy.allowExternalPauseOfProtected = true
      defaults.set(
        try JSONEncoder().encode(optInPolicy),
        forKey: AppPersistenceKeys.hitAndRunPolicy
      )
      // Once opted in AND skipHitAndRunProtected=false, all torrents pause.
      _ = try await PauseAllTorrentsIntent(skipHitAndRunProtected: false).perform()
      // Explicit skipHitAndRunProtected=true still spares protected torrents even when opted in.
      _ = try await PauseAllTorrentsIntent(skipHitAndRunProtected: true).perform()
      _ = try await ResumeAllTorrentsIntent().perform()
    }

    let calls = transport.calls
    let stopIndices = calls.indices.filter { calls[$0].method == "torrent-stop" }
    #expect(stopIndices.count == 4)

    let defaultStopArgs = try transport.decodedArguments(at: stopIndices[0])
    #expect(defaultStopArgs["ids"] as? [Int] == [20])

    let blockedUnsafeArgs = try transport.decodedArguments(at: stopIndices[1])
    #expect(blockedUnsafeArgs["ids"] as? [Int] == [20])

    let optedInUnsafeArgs = try transport.decodedArguments(at: stopIndices[2])
    #expect(optedInUnsafeArgs["ids"] == nil)

    let optedInGuardedArgs = try transport.decodedArguments(at: stopIndices[3])
    #expect(optedInGuardedArgs["ids"] as? [Int] == [20])

    #expect(calls.contains { $0.method == "torrent-start" })

    defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    await #expect(throws: PurePTStoreError.self) {
      try await service.pauseAllTorrents(skipHitAndRunProtected: true)
    }
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.count == stopIndices.count)
    defaults.removeObject(forKey: AppPersistenceKeys.trackerProfiles)

    // A link saved while fetching torrents must apply to this guarded pause.
    let linked = TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)
    let store = PurePTStore(userDefaults: defaults)
    var linkedPolicy = policy
    linkedPolicy.defaultRule.isEnabled = false
    linkedPolicy.trackerOverrides = [linked]
    defaults.set(try JSONEncoder().encode(linkedPolicy), forKey: AppPersistenceKeys.hitAndRunPolicy)
    let changingTransport = MockIntentsRPCTransport(
      torrentsJSON: torrentsJSON,
      onTorrentGet: {
        try store.saveTrackerProfiles([
          TrackerProfile(
            displayName: "Alias", hostRules: [TrackerHostRule(host: "tracker.example")],
            linkedHitAndRunOverrideID: linked.id
          )
        ])
      }
    )
    let changingService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults, credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { changingTransport }
    )
    let outcome = try await changingService.pauseAllTorrents()
    #expect(outcome.pausedCount == 1)
    defaults.removeObject(forKey: AppPersistenceKeys.trackerProfiles)

    // When H&R guardrails are disabled, skipHitAndRunProtected=false pauses all torrents.
    var disabledPolicy = policy
    disabledPolicy.isEnabled = false
    defaults.set(
      try JSONEncoder().encode(disabledPolicy),
      forKey: AppPersistenceKeys.hitAndRunPolicy
    )
    _ = try await service.pauseAllTorrents(skipHitAndRunProtected: false)
    let disabledStopIdx = try #require(
      transport.calls.indices.last { transport.calls[$0].method == "torrent-stop" }
    )
    let disabledStopArgs = try transport.decodedArguments(at: disabledStopIdx)
    #expect(disabledStopArgs["ids"] == nil)

    defaults.set(try JSONEncoder().encode(policy), forKey: AppPersistenceKeys.hitAndRunPolicy)

    // Verify no torrent-stop is sent when all active torrents are H&R protected.
    let onlyProtectedJSON = """
      [
        {
          "id": 99,
          "name": "Protected.Only",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 500,
          "uploadRatio": 0.1,
          "uploadedEver": 100000,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [],
          "labels": [],
          "hashString": "ddd",
          "isPrivate": true,
          "sizeWhenDone": 1000000,
          "recheckProgress": 0,
          "peersConnected": 1,
          "peersSendingToUs": 0,
          "peersGettingFromUs": 1,
          "secondsSeeding": 120,
          "secondsDownloading": 60,
          "doneDate": 1700000060,
          "activityDate": 1700000180
        }
      ]
      """
    let protectedOnlyTransport = MockIntentsRPCTransport(torrentsJSON: onlyProtectedJSON)
    let protectedOnlyService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { protectedOnlyTransport }
    )
    let protectedOutcome = try await protectedOnlyService.pauseAllTorrents(
      skipHitAndRunProtected: true
    )
    #expect(protectedOutcome.pausedCount == 0)
    #expect(protectedOutcome.skippedProtectedOnly == true)
    #expect(!protectedOnlyTransport.calls.contains { $0.method == "torrent-stop" })
  }

  @Test("GetTransferStatusIntent negotiates 409 once and reports speeds, counts, and PT Safe state")
  func getTransferStatusSequential409AndPTSafe() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    try persistProfiles([profile], selectedID: profile.id, in: defaults)

    let transport = MockIntentsRPCTransport(
      requireHandshake: true,
      altSpeedEnabled: true,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      uploadSpeed: 2_097_152,
      downloadSpeed: 10_485_760,
      activeTorrentCount: 5,
      pausedTorrentCount: 2,
      totalTorrentCount: 7
    )
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport }
    )

    let safeEntity = try await PurePTIntentRuntime.$current.withValue(service) {
      let result = try await GetTransferStatusIntent().perform()
      return try #require(result.value)
    }

    #expect(safeEntity.serverName == "Local Mac")
    #expect(safeEntity.uploadSpeedBytesPerSecond == 2_097_152)
    #expect(safeEntity.downloadSpeedBytesPerSecond == 10_485_760)
    #expect(safeEntity.uploadSpeed == Formatters.speed(2_097_152))
    #expect(safeEntity.downloadSpeed == Formatters.speed(10_485_760))
    #expect(safeEntity.activeTorrentCount == 5)
    #expect(safeEntity.pausedTorrentCount == 2)
    #expect(safeEntity.totalTorrentCount == 7)
    #expect(safeEntity.isPTSafe == true)
    #expect(safeEntity.ptSafeStatus == "PT Safe")
    #expect(safeEntity.isTurtleModeEnabled == true)

    // Sequential getSession + getSessionStats means exactly 1 409 retry (3 HTTP calls total).
    #expect(transport.calls.count == 3)

    // Also verify TransferStatusEntityQuery resolves matching ID and skips unknown IDs.
    try await PurePTIntentRuntime.$current.withValue(service) {
      let query = TransferStatusEntityQuery()
      let found = try await query.entities(for: [safeEntity.id])
      #expect(found.count == 1)
      #expect(found.first?.id == safeEntity.id)

      let missed = try await query.entities(for: ["nonexistent-id"])
      #expect(missed.isEmpty)
    }

    // Verify unsafe status reports unsafe protocol names.
    transport.setSessionFlags(dhtEnabled: true, pexEnabled: false, lpdEnabled: true)
    let unsafeOutcome = try await service.getTransferStatus()
    #expect(unsafeOutcome.entity.isPTSafe == false)
    #expect(unsafeOutcome.entity.ptSafeStatus.contains("DHT"))
    #expect(unsafeOutcome.entity.ptSafeStatus.contains("LPD"))
  }

  @Test("SwitchServerProfileIntent and ServerProfileEntityQuery switch profiles and credentials")
  func switchServerProfileAndQueries() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let localID = UUID()
    let seedboxID = UUID()
    let nasID = UUID()
    let profiles = [
      ServerProfile(id: localID, name: "Local Mac", host: "127.0.0.1", port: 9091),
      ServerProfile(
        id: seedboxID,
        name: "Seedbox",
        host: "seedbox.example.com",
        port: 9091,
        username: "sb"
      ),
      ServerProfile(id: nasID, name: "Seedbox Backup", host: "10.0.0.2", port: 9091),
    ]
    try persistProfiles(profiles, selectedID: localID, in: defaults)

    let credentialStore = InMemoryCredentialStore(initialPasswords: [
      localID: "local-secret",
      seedboxID: "seedbox-secret",
    ])
    let transport = MockIntentsRPCTransport()
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: credentialStore
      ),
      transportFactory: { transport }
    )

    try await PurePTIntentRuntime.$current.withValue(service) {
      let query = ServerProfileEntityQuery()
      let suggested = try await query.suggestedEntities()
      #expect(suggested.count == 3)
      #expect(suggested.first(where: { $0.id == localID })?.isActive == true)
      #expect(suggested.first(where: { $0.id == seedboxID })?.isActive == false)

      let byID = try await query.entities(for: [seedboxID])
      #expect(byID.count == 1)
      #expect(byID.first?.name == "Seedbox")

      // Exact match should sort before prefix/substring match ("Seedbox" before "Seedbox Backup").
      let matched = try await query.entities(matching: "  seedbox ")
      #expect(matched.map(\.id) == [seedboxID, nasID])

      let targetEntity = try #require(byID.first)
      let switchResult = try await SwitchServerProfileIntent(profile: targetEntity).perform()
      let switched = try #require(switchResult.value)
      #expect(switched.id == seedboxID)
      #expect(switched.isActive == true)
      #expect(
        defaults.string(forKey: AppPersistenceKeys.selectedProfileID) == seedboxID.uuidString
      )

      // Subsequent GetTransferStatusIntent uses Seedbox and its Keychain password.
      let statusResult = try await GetTransferStatusIntent().perform()
      #expect(statusResult.value?.serverName == "Seedbox")
    }

    let expectedSeedboxAuth = try expectedBasicAuth(username: "sb", password: "seedbox-secret")
    #expect(transport.calls.last?.authorizationHeader == expectedSeedboxAuth)

    // Name-based error cases: unknown, empty, and ambiguous.
    await #expect(throws: PurePTIntentError.profileNotFound("Missing")) {
      try await service.switchServerProfile(named: "Missing")
    }
    await #expect(throws: PurePTIntentError.profileNotFound("   ")) {
      try await service.switchServerProfile(named: "   ")
    }

    let dupA = ServerProfile(id: UUID(), name: "Home Box", host: "10.0.0.5", port: 9091)
    let dupB = ServerProfile(id: UUID(), name: "Home Box", host: "10.0.0.6", port: 9091)
    try persistProfiles([dupA, dupB], selectedID: dupA.id, in: defaults)
    await #expect(
      throws: PurePTIntentError.ambiguousProfileName(
        name: "Home Box",
        matches: ["Home Box", "Home Box"]
      )
    ) {
      try await service.switchServerProfile(named: "Home Box")
    }
  }

  @Test("Headless execution and PurePTIntentLiveBridge synchronization")
  @MainActor
  func headlessAndLiveBridgeSync() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let firstID = UUID()
    let secondID = UUID()
    let profiles = [
      ServerProfile(id: firstID, name: "Primary", host: "127.0.0.1", port: 9091),
      ServerProfile(id: secondID, name: "Remote", host: "192.168.1.50", port: 9091),
    ]
    try persistProfiles(profiles, selectedID: firstID, in: defaults)

    let transport = MockIntentsRPCTransport(altSpeedEnabled: false)
    let appState = AppState(
      profiles: profiles,
      selectedProfileID: firstID,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    PurePTIntentLiveBridge.shared.register(appState)
    defer { PurePTIntentLiveBridge.shared.unregister(appState) }

    let bridgedService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport },
      onSessionConfigUpdated: { config, profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.syncSessionConfig(config, forProfileID: profileID)
        }
      },
      onProfileSelected: { profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.syncSelectedProfile(profileID)
        }
      }
    )

    let turtleOutcome = try await bridgedService.setTurtleMode(.enable)
    #expect(turtleOutcome.isEnabled == true)
    #expect(appState.sessionConfig?.altSpeedEnabled == true)

    _ = try await bridgedService.switchServerProfile(id: secondID)
    #expect(appState.selectedProfileID == secondID)
  }

  @Test("Errors redact tracker passkeys and ServerProfileEntity omits credentials")
  func errorHandlingAndPasskeyRedaction() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileID = UUID()
    let profile = ServerProfile(
      id: profileID,
      name: "PrivateBox",
      host: "pt.example.org",
      port: 9091,
      username: "secret-user",
      password: ""
    )
    try persistProfiles([profile], selectedID: profileID, in: defaults)

    // Verify ServerProfileEntity exposes no username or password fields.
    let profileStore = PurePTIntentProfileStore(
      userDefaults: defaults,
      credentialStore: InMemoryCredentialStore(initialPasswords: [profileID: "super-secret-pw"])
    )
    let entities = profileStore.allServerProfileEntities()
    let entity = try #require(entities.first)
    let reflectedLabels = Mirror(reflecting: entity).children.compactMap(\.label)
    #expect(!reflectedLabels.contains("username"))
    #expect(!reflectedLabels.contains("password"))
    #expect(!reflectedLabels.contains("_username"))
    #expect(!reflectedLabels.contains("_password"))
    #expect(entity.address == "pt.example.org:9091")

    // Verify Keychain error surfaces .credentialLoadFailed cleanly.
    let failingCredStore = InMemoryCredentialStore(
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(-25308)
    )
    let credErrorService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: failingCredStore
      ),
      transportFactory: { MockIntentsRPCTransport() }
    )
    do {
      _ = try await credErrorService.getTransferStatus()
      Issue.record("Expected credentialLoadFailed error")
    } catch let error as PurePTIntentError {
      if case .credentialLoadFailed(let name, _) = error {
        #expect(name == "PrivateBox")
      } else {
        Issue.record("Unexpected error case: \(error)")
      }
    }

    // Verify RPC error redacts tracker passkey query parameter, credentials, userinfo, and paths.
    let transport = MockIntentsRPCTransport()
    transport.setForcedError(
      TransmissionRPCError.rpcError(
        result: "Announce failed for https://alice:rpcpass99@tracker.example/"
          + "0123456789abcdef0123456789abcdef/announce?passkey=SUPERSECRET99"
          + "&password=pwsecret1&passwd=pwsecret2&secret=sec3&pid=pid4&ok=1"
      ),
      forMethod: "session-get"
    )
    let rpcErrorService = PurePTIntentService(
      profileStore: profileStore,
      transportFactory: { transport }
    )
    do {
      _ = try await rpcErrorService.getTransferStatus()
      Issue.record("Expected rpcFailed error")
    } catch let error as PurePTIntentError {
      let message = error.localizedMessage(locale: "en")
      for leaked in [
        "SUPERSECRET99", "rpcpass99", "0123456789abcdef0123456789abcdef", "pwsecret1",
        "pwsecret2", "sec3", "pid4",
      ] {
        #expect(!message.contains(leaked))
      }
      #expect(message.contains("REDACTED:REDACTED@tracker.example/REDACTED/announce"))
      #expect(message.contains("passkey=REDACTED"))
      #expect(message.contains("password=REDACTED"))
      #expect(message.contains("passwd=REDACTED"))
      #expect(message.contains("secret=REDACTED"))
      #expect(message.contains("pid=REDACTED"))
      #expect(message.contains("ok=1"))
    }

    // Verify credentialLoadFailed also redacts path passkeys, userinfo, and secret params.
    let credLeakError = PurePTIntentError.credentialLoadFailed(
      profileName: "PrivateBox",
      detail:
        "https://user:kcpw88@pt.example.org/announce/unit3dsecret11223344"
        + "?secret=kcsec55&passwd=kcpw66"
    )
    let credMessage = credLeakError.localizedMessage(locale: "en")
    #expect(!credMessage.contains("kcpw88"))
    #expect(!credMessage.contains("unit3dsecret11223344"))
    #expect(!credMessage.contains("kcsec55"))
    #expect(!credMessage.contains("kcpw66"))
    #expect(credMessage.contains("REDACTED:REDACTED@pt.example.org/announce/REDACTED"))
    #expect(credMessage.contains("secret=REDACTED"))
    #expect(credMessage.contains("passwd=REDACTED"))
  }

  @Test("Localization keys, Spanish/Chinese dialogs, and PurePTAppShortcuts coverage")
  func localizationAndShortcutsProvider() async throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let requiredKeys = [
      "Toggle Turtle Mode",
      "Set Turtle Mode",
      "Pause All Torrents",
      "Resume All Torrents",
      "Get Transfer Status",
      "Switch Server Profile",
      "Turtle Mode Action",
      "Enable",
      "Disable",
      "Toggle",
      "Transfer Status",
      "Server Profile",
      "Skip H&R-Protected Torrents",
      "Turtle Mode enabled on %@ (↓ %@ · ↑ %@).",
      "Turtle Mode disabled on %@.",
      "Paused all torrents on %@.",
      "Paused %lld non-H&R torrent on %@.",
      "Paused %lld non-H&R torrents on %@.",
      "Resumed all torrents on %@.",
      "Switched PurePT server to %@ (%@).",
      "No server profiles are configured in PurePT.",
      "Could not reach %@: %@",
      "Blocked resuming torrents on %@ because PT Safe Mode could not disable %@.",
      "Watch folder held %@ until PT Safe Mode is verified",
    ]

    for key in requiredKeys {
      let en = catalog.localizedString(forKey: key, locale: "en")
      let es = catalog.localizedString(forKey: key, locale: "es")
      let zh = catalog.localizedString(forKey: key, locale: "zh-Hans")
      #expect(en != nil, "Missing en entry for \(key)")
      #expect(es != nil, "Missing es entry for \(key)")
      #expect(es?.isEmpty == false, "Empty es entry for \(key)")
      #expect(zh != nil, "Missing zh-Hans entry for \(key)")
      #expect(zh?.isEmpty == false, "Empty zh-Hans entry for \(key)")
    }

    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    try persistProfiles([profile], selectedID: profile.id, in: defaults)

    let transport = MockIntentsRPCTransport(
      altSpeedEnabled: false, altSpeedDown: 80, altSpeedUp: 40)
    let zhService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport },
      locale: "zh-Hans"
    )

    let outcome = try await zhService.setTurtleMode(.enable)
    #expect(outcome.dialogText.contains("限速模式"))
    #expect(outcome.dialogText.contains("Local Mac"))

    let errorMessage = PurePTIntentError.noServerProfiles.localizedMessage(locale: "zh-Hans")
    #expect(errorMessage == "PurePT 中尚未配置服务器。")

    let esService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport },
      locale: "es"
    )
    let esOutcome = try await esService.setTurtleMode(.enable)
    #expect(esOutcome.dialogText.contains("Modo Tortuga"))
    #expect(esOutcome.dialogText.contains("Local Mac"))

    let esErrorMessage = PurePTIntentError.noServerProfiles.localizedMessage(locale: "es")
    #expect(esErrorMessage == "No hay perfiles de servidor configurados en PurePT.")

    let shortcuts = PurePTAppShortcuts.appShortcuts
    #expect(!shortcuts.isEmpty)
    #expect(shortcuts.count <= 10)
    #expect(shortcuts.count == 6)
  }

  @Test("ResumeAllTorrentsIntent enforces PT Safe Mode and fails closed when unverified")
  func resumeAllTorrentsPTSafeModeGuardrails() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let profile = ServerProfile.defaultLocal
    try persistProfiles([profile], selectedID: profile.id, in: defaults)

    // 1. Unsafe daemon with default ptSafeModeEnabled (true): enforces PT Safe Mode before start.
    let enforceableTransport = MockIntentsRPCTransport(
      dhtEnabled: true,
      pexEnabled: false,
      lpdEnabled: true
    )
    let enforceableService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { enforceableTransport }
    )
    try await PurePTIntentRuntime.$current.withValue(enforceableService) {
      _ = try await ResumeAllTorrentsIntent().perform()
    }
    let methods = enforceableTransport.calls.map(\.method)
    #expect(methods == ["session-get", "session-set", "session-get", "torrent-start"])
    let setArgs = try enforceableTransport.decodedArguments(at: 1)
    #expect(setArgs["dht-enabled"] as? Bool == false)
    #expect(setArgs["pex-enabled"] as? Bool == false)
    #expect(setArgs["lpd-enabled"] as? Bool == false)

    // 2. Daemon refuses to disable DHT/LPD: fails closed and never calls torrent-start.
    let refusingTransport = MockIntentsRPCTransport(
      dhtEnabled: true,
      pexEnabled: false,
      lpdEnabled: true,
      refusePTSafeModeEnforcement: true
    )
    let refusingService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { refusingTransport }
    )
    await #expect(
      throws: PurePTIntentError.ptSafeModeBlocked(
        profileName: profile.name,
        unsafeProtocols: ["DHT", "LPD"]
      )
    ) {
      try await refusingService.resumeAllTorrents()
    }
    #expect(!refusingTransport.calls.contains { $0.method == "torrent-start" })

    // 3. Omitted peer-discovery flags fail closed and never call torrent-start.
    let omittedFlagsTransport = MockIntentsRPCTransport(omitSafetyFlagsInSessionGet: true)
    let omittedFlagsService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { omittedFlagsTransport }
    )
    await #expect(
      throws: PurePTIntentError.ptSafeModeBlocked(
        profileName: profile.name,
        unsafeProtocols: ["DHT", "PEX", "LPD"]
      )
    ) {
      try await omittedFlagsService.resumeAllTorrents()
    }
    #expect(!omittedFlagsTransport.calls.contains { $0.method == "torrent-start" })

    // 4. RPC failure during session-get fails closed as .rpcFailed without torrent-start.
    let errorTransport = MockIntentsRPCTransport()
    errorTransport.setForcedError(
      TransmissionRPCError.networkError("Connection refused"),
      forMethod: "session-get"
    )
    let errorService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { errorTransport }
    )
    do {
      _ = try await errorService.resumeAllTorrents()
      Issue.record("Expected rpcFailed error")
    } catch let error as PurePTIntentError {
      if case .rpcFailed(let name, _) = error {
        #expect(name == profile.name)
      } else {
        Issue.record("Unexpected error: \(error)")
      }
    }
    #expect(!errorTransport.calls.contains { $0.method == "torrent-start" })

    // 5. Explicit ptSafeModeEnabled = false skips session verification and starts directly.
    defaults.set(false, forKey: AppPersistenceKeys.ptSafeModeEnabled)
    let disabledTransport = MockIntentsRPCTransport(dhtEnabled: true, pexEnabled: true)
    let disabledService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { disabledTransport }
    )
    _ = try await disabledService.resumeAllTorrents()
    #expect(disabledTransport.calls.map(\.method) == ["torrent-start"])
  }

  @Test("AppState.applyExternalSessionConfig enforces PT Safe Mode when enabled")
  @MainActor
  func applyExternalSessionConfigEnforcesPTSafeMode() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    try persistProfiles([profile], selectedID: profile.id, in: defaults)

    let transport = MockIntentsRPCTransport(dhtEnabled: true, pexEnabled: false, lpdEnabled: true)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.isOnboardingPresented = false
    appState.ptSafeModeEnabled = true

    let unsafeConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: true)
    appState.applyExternalSessionConfig(unsafeConfig)

    try await TestAsyncWait.waitUntil(description: "PT Safe Mode enforcement") {
      appState.sessionConfig?.isPTSafe == true
        && transport.calls.contains { $0.method == "session-set" }
    }
    #expect(appState.sessionConfig?.isPTSafe == true)
    #expect(transport.calls.contains { $0.method == "session-set" })

    // When ptSafeModeEnabled == false, no enforcement RPC is sent.
    let disabledTransport = MockIntentsRPCTransport(dhtEnabled: true)
    let disabledState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: disabledTransport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    disabledState.isOnboardingPresented = false
    disabledState.ptSafeModeEnabled = false
    disabledState.applyExternalSessionConfig(unsafeConfig)
    for _ in 0..<5 { await Task.yield() }
    #expect(disabledTransport.calls.isEmpty)
    #expect(disabledState.sessionConfig == unsafeConfig)

    // When onboarding is still presented, enforcement is skipped.
    let onboardingTransport = MockIntentsRPCTransport(dhtEnabled: true)
    let onboardingState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: onboardingTransport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    onboardingState.isOnboardingPresented = true
    onboardingState.ptSafeModeEnabled = true
    onboardingState.applyExternalSessionConfig(unsafeConfig)
    for _ in 0..<5 { await Task.yield() }
    #expect(onboardingTransport.calls.isEmpty)
  }

  @Test("PurePTIntentLiveBridge ignores updates during onboarding or deferred headless startup")
  @MainActor
  func liveBridgeGuardsOnboardingAndDeferredHeadlessSession() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let firstID = UUID()
    let secondID = UUID()
    let profiles = [
      ServerProfile(id: firstID, name: "One", host: "127.0.0.1", port: 9091),
      ServerProfile(id: secondID, name: "Two", host: "10.0.0.2", port: 9091),
    ]
    let transport = MockIntentsRPCTransport()

    // Deferred headless state: isInteractiveSessionActive == false initially.
    let deferredState = AppState(
      profiles: profiles,
      selectedProfileID: firstID,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true
    )
    deferredState.isOnboardingPresented = false
    #expect(!deferredState.isInteractiveSessionActive)
    PurePTIntentLiveBridge.shared.register(deferredState)
    defer { PurePTIntentLiveBridge.shared.unregister(deferredState) }

    let safeConfig = SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    PurePTIntentLiveBridge.shared.syncSessionConfig(safeConfig, forProfileID: firstID)
    PurePTIntentLiveBridge.shared.syncTorrentsChanged(forProfileID: firstID)
    PurePTIntentLiveBridge.shared.syncSelectedProfile(secondID)
    #expect(deferredState.sessionConfig == nil)
    #expect(deferredState.selectedProfileID == firstID)
    #expect(PurePTIntentLiveBridge.shared.liveProfile(id: nil) == nil)
    #expect(PurePTIntentLiveBridge.shared.liveClient(forProfileID: firstID) == nil)

    // Activate interactive session, but keep onboarding presented -> still guarded.
    deferredState.activateInteractiveSessionIfNeeded()
    #expect(deferredState.isInteractiveSessionActive)
    deferredState.isOnboardingPresented = true
    PurePTIntentLiveBridge.shared.syncSessionConfig(safeConfig, forProfileID: firstID)
    PurePTIntentLiveBridge.shared.syncTorrentsChanged(forProfileID: firstID)
    PurePTIntentLiveBridge.shared.syncSelectedProfile(secondID)
    #expect(deferredState.sessionConfig == nil)
    #expect(deferredState.selectedProfileID == firstID)
    #expect(PurePTIntentLiveBridge.shared.liveProfile(id: nil) == nil)

    // Finish onboarding -> live bridge resumes syncing.
    deferredState.isOnboardingPresented = false
    PurePTIntentLiveBridge.shared.syncSessionConfig(safeConfig, forProfileID: firstID)
    #expect(deferredState.sessionConfig == safeConfig)
    #expect(PurePTIntentLiveBridge.shared.liveProfile(id: nil)?.id == firstID)
    #expect(PurePTIntentLiveBridge.shared.liveClient(forProfileID: firstID) != nil)
    PurePTIntentLiveBridge.shared.syncSelectedProfile(secondID)
    #expect(deferredState.selectedProfileID == secondID)
  }

  @Test("Promoting deferred headless AppState reconciles SwitchServerProfileIntent selection")
  @MainActor
  func promoteDeferredAppStateReconcilesPersistedProfile() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let firstID = UUID()
    let secondID = UUID()
    let profiles = [
      ServerProfile(id: firstID, name: "Alpha", host: "127.0.0.1", port: 9091),
      ServerProfile(id: secondID, name: "Beta", host: "10.0.0.2", port: 9092),
    ]
    try persistProfiles(profiles, selectedID: firstID, in: defaults)

    let transport = MockIntentsRPCTransport()
    let deferredState = AppState(
      profiles: profiles,
      selectedProfileID: firstID,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true
    )
    deferredState.isOnboardingPresented = false
    PurePTIntentLiveBridge.shared.register(deferredState)
    defer { PurePTIntentLiveBridge.shared.unregister(deferredState) }

    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport },
      onProfileSelected: { profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.syncSelectedProfile(profileID)
        }
      }
    )

    // Switch profile via Shortcut while AppState is still dormant/headless.
    _ = try await service.switchServerProfile(id: secondID)
    #expect(deferredState.selectedProfileID == firstID)

    // Promoting to interactive reconciles selectedProfileID and updates the RPC client profile.
    deferredState.activateInteractiveSessionIfNeeded()
    #expect(deferredState.isInteractiveSessionActive)
    #expect(deferredState.selectedProfileID == secondID)
    #expect(deferredState.connectionState == .connecting)

    try await TestAsyncWait.waitUntil(description: "deferred AppState profile sync") {
      await deferredState.liveRPCClientForIntents.currentProfile.id == secondID
    }
    let clientProfile = await deferredState.liveRPCClientForIntents.currentProfile
    #expect(clientProfile.id == secondID)
    #expect(clientProfile.host == "10.0.0.2")
  }

  @Test("PurePTIntentService reuses live AppState credentials and RPC session")
  @MainActor
  func liveAppStateCredentialAndSessionReuse() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileID = UUID()
    let liveProfile = ServerProfile(
      id: profileID,
      name: "LiveBox",
      host: "live.example.org",
      port: 9091,
      username: "live-user",
      password: "in-memory-live-password"
    )
    // UserDefaults has no profiles & Keychain would fail if consulted.
    let transport = MockIntentsRPCTransport(requireHandshake: true)
    let appState = AppState(
      profiles: [liveProfile],
      selectedProfileID: profileID,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.isOnboardingPresented = false
    PurePTIntentLiveBridge.shared.register(appState)
    defer { PurePTIntentLiveBridge.shared.unregister(appState) }

    // Pre-negotiate 409 session token on AppState's RPC client.
    _ = try await appState.liveRPCClientForIntents.getSession()
    let callsAfterWarmup = transport.calls.count
    #expect(callsAfterWarmup == 2)

    let failingCredStore = InMemoryCredentialStore(
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(-25308)
    )
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: failingCredStore
      ),
      transportFactory: { transport },
      liveProfileProvider: { id in
        await MainActor.run { PurePTIntentLiveBridge.shared.liveProfile(id: id) }
      },
      liveClientProvider: { id in
        await MainActor.run { PurePTIntentLiveBridge.shared.liveClient(forProfileID: id) }
      },
      livePTSafeModeProvider: {
        await MainActor.run { PurePTIntentLiveBridge.shared.livePTSafeModeEnabled() }
      },
      liveProfileIDsProvider: {
        await MainActor.run { PurePTIntentLiveBridge.shared.liveProfileIDs() }
      }
    )

    let outcome = try await service.getTransferStatus()
    #expect(outcome.entity.serverName == "LiveBox")
    // Reused liveRPCClientForIntents: no second 409 handshake (only session-get + session-stats).
    #expect(transport.calls.count == callsAfterWarmup + 2)
    let expectedAuth = try expectedBasicAuth(
      username: "live-user",
      password: "in-memory-live-password"
    )
    #expect(transport.calls.last?.authorizationHeader == expectedAuth)
  }

  @Test("TransferStatusEntityQuery resolves profile UUIDs across profile switches")
  func transferStatusEntityQueryResolvesProfileUUIDs() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let idA = UUID()
    let idB = UUID()
    let profileA = ServerProfile(id: idA, name: "Alpha", host: "alpha.example", port: 9091)
    let profileB = ServerProfile(id: idB, name: "Beta", host: "beta.example", port: 9091)
    try persistProfiles([profileA, profileB], selectedID: idA, in: defaults)

    let transport = MockIntentsRPCTransport()
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport }
    )

    try await PurePTIntentRuntime.$current.withValue(service) {
      let query = TransferStatusEntityQuery()
      let initial = try await service.getTransferStatus()
      #expect(initial.entity.serverName == "Alpha")

      // Switch active profile to Beta.
      let profileEntities = ServerProfileEntityQuery()
      let betaEntity = try #require(try await profileEntities.entities(for: [idB]).first)
      _ = try await SwitchServerProfileIntent(profile: betaEntity).perform()

      // Resolving Alpha's stored TransferStatusEntity ID still returns Alpha, plus Beta in order.
      let resolved = try await query.entities(for: [
        initial.entity.id,
        "malformed-id",
        TransferStatusEntity.identifier(for: UUID()),
        TransferStatusEntity.identifier(for: idB),
        initial.entity.id,
      ])
      #expect(resolved.map(\.serverName) == ["Alpha", "Beta"])
      #expect(
        resolved.map(\.id) == [
          TransferStatusEntity.identifier(for: idA),
          TransferStatusEntity.identifier(for: idB),
        ])

      let unknownOnly = try await query.entities(
        for: [TransferStatusEntity.identifier(for: UUID()), "invalid"]
      )
      #expect(unknownOnly.isEmpty)
    }
  }

  @Test("PurePTIntentError.localizedStringResource honors AppLanguageMode and redacts passkeys")
  func intentErrorLocalizedStringResourceRespectsLanguageMode() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let secretURL =
      "https://alice:pwsecret@tracker.example/0123456789abcdef/announce?passkey=TOPSECRET99"
    let rpcError = PurePTIntentError.rpcFailed(profileName: "BoxA", detail: secretURL)

    defaults.set(
      AppLanguageMode.simplifiedChinese.rawValue, forKey: AppLanguageMode.userDefaultsKey)
    let zhResource = rpcError.localizedStringResource(userDefaults: defaults)
    let zhRendered = String(localized: zhResource)
    #expect(zhRendered.contains("无法连接 BoxA"))
    #expect(!zhRendered.contains("TOPSECRET99"))
    #expect(!zhRendered.contains("pwsecret"))
    #expect(zhRendered.contains("passkey=REDACTED"))

    let blockedError = PurePTIntentError.ptSafeModeBlocked(
      profileName: "BoxA",
      unsafeProtocols: ["DHT", "LPD"]
    )
    let zhBlocked = String(localized: blockedError.localizedStringResource(userDefaults: defaults))
    #expect(zhBlocked.contains("已阻止在 BoxA 上恢复种子"))
    #expect(zhBlocked.contains("DHT, LPD"))

    defaults.set(AppLanguageMode.spanish.rawValue, forKey: AppLanguageMode.userDefaultsKey)
    let esRendered = String(localized: rpcError.localizedStringResource(userDefaults: defaults))
    #expect(esRendered.contains("No se pudo conectar con BoxA"))
    #expect(!esRendered.contains("TOPSECRET99"))
    #expect(!esRendered.contains("pwsecret"))
    #expect(esRendered.contains("passkey=REDACTED"))

    let esBlocked = String(localized: blockedError.localizedStringResource(userDefaults: defaults))
    #expect(esBlocked.contains("Se bloqueó la reanudación de torrents en BoxA"))
    #expect(esBlocked.contains("DHT, LPD"))

    defaults.set(AppLanguageMode.english.rawValue, forKey: AppLanguageMode.userDefaultsKey)
    let enBlocked = String(localized: blockedError.localizedStringResource(userDefaults: defaults))
    #expect(
      enBlocked
        == "Blocked resuming torrents on BoxA because PT Safe Mode could not disable DHT, LPD."
    )

    let saveErr = PurePTIntentError.credentialSaveFailed(profileName: "BoxA", detail: secretURL)
    let enSave = saveErr.localizedMessage(locale: "en")
    #expect(enSave.contains("Could not save Keychain credentials for BoxA"))
    #expect(!enSave.contains("Could not load Keychain credentials"))
    #expect(!enSave.contains("TOPSECRET99"))

    let persistErr = PurePTIntentError.persistenceFailed(secretURL)
    let zhPersist = persistErr.localizedMessage(locale: "zh-Hans")
    #expect(zhPersist.contains("无法更新已保存的设置"))
    #expect(!zhPersist.contains("TOPSECRET99"))

    defaults.set(AppLanguageMode.system.rawValue, forKey: AppLanguageMode.userDefaultsKey)
    let systemNoProfiles = String(
      localized: PurePTIntentError.noServerProfiles.localizedStringResource(userDefaults: defaults)
    )
    #expect(!systemNoProfiles.isEmpty)
  }

  @Test("AppLaunchConfiguration classifies headless Shortcut launches and activation policy")
  func appLaunchConfigurationHeadlessPolicy() {
    // Unbundled `swift run` dev launch activates as regular GUI.
    #expect(
      !AppLaunchConfiguration.isHeadlessBackgroundLaunch(
        isAppBundle: false,
        isSmokeTest: false,
        activationPolicy: .prohibited,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: false
      )
    )
    #expect(
      AppLaunchConfiguration.shouldSetRegularActivationPolicyOnLaunch(
        isAppBundle: false,
        isSmokeTest: false,
        activationPolicy: .prohibited,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: false
      )
    )

    // Smoke test always activates as regular GUI.
    #expect(
      !AppLaunchConfiguration.isHeadlessBackgroundLaunch(
        isAppBundle: true,
        isSmokeTest: true,
        activationPolicy: .prohibited,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: false
      )
    )
    #expect(
      AppLaunchConfiguration.shouldSetRegularActivationPolicyOnLaunch(
        isAppBundle: true,
        isSmokeTest: true,
        activationPolicy: .prohibited,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: false
      )
    )

    // Normal `.app` GUI launch activates normally.
    #expect(
      !AppLaunchConfiguration.isHeadlessBackgroundLaunch(
        isAppBundle: true,
        isSmokeTest: false,
        activationPolicy: .regular,
        launchIsDefault: true,
        isAppActive: true,
        hasPendingOpenURLs: false
      )
    )

    // Headless `.prohibited` or `.accessory` `.app` launch stays headless.
    for policy in [NSApplication.ActivationPolicy.prohibited, .accessory] {
      #expect(
        AppLaunchConfiguration.isHeadlessBackgroundLaunch(
          isAppBundle: true,
          isSmokeTest: false,
          activationPolicy: policy,
          launchIsDefault: nil,
          isAppActive: false,
          hasPendingOpenURLs: false
        )
      )
      #expect(
        !AppLaunchConfiguration.shouldSetRegularActivationPolicyOnLaunch(
          isAppBundle: true,
          isSmokeTest: false,
          activationPolicy: policy,
          launchIsDefault: nil,
          isAppActive: false,
          hasPendingOpenURLs: false
        )
      )
    }

    // Non-default inactive launch without open URLs stays headless.
    #expect(
      AppLaunchConfiguration.isHeadlessBackgroundLaunch(
        isAppBundle: true,
        isSmokeTest: false,
        activationPolicy: .regular,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: false
      )
    )

    // Pending `.torrent` / `magnet:` open-URL launch promotes to interactive GUI.
    #expect(
      !AppLaunchConfiguration.isHeadlessBackgroundLaunch(
        isAppBundle: true,
        isSmokeTest: false,
        activationPolicy: .accessory,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: true
      )
    )
    #expect(
      AppLaunchConfiguration.shouldSetRegularActivationPolicyOnLaunch(
        isAppBundle: true,
        isSmokeTest: false,
        activationPolicy: .accessory,
        launchIsDefault: false,
        isAppActive: false,
        hasPendingOpenURLs: true
      )
    )
  }

  @Test("PurePTIntentProfileStore handles duplicate profile UUIDs without trapping")
  func intentProfileStoreHandlesDuplicateUUIDs() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "IntentDuplicateUUIDs")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let dupID = UUID()
    let profiles = [
      ServerProfile(id: dupID, name: "First", host: "127.0.0.1", port: 9091),
      ServerProfile(id: dupID, name: "Second", host: "127.0.0.2", port: 9091),
    ]
    defaults.set(try JSONEncoder().encode(profiles), forKey: AppPersistenceKeys.profiles)

    let store = PurePTIntentProfileStore(userDefaults: defaults)
    let entities = store.serverProfileEntities(for: [dupID])
    #expect(entities.count == 1)
    #expect(entities[0].name == "First")
  }

  @Test("App Intents success outcomes redact secrets in profile.name and displayAddress")
  func intentSuccessOutcomesRedactProfileNameAndAddress() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let rpcProfileID = UUID()
    let secretName = "Box https://alice:pw@tracker.org/announce?passkey=intent_prof_pk"
    let rpcProfile = ServerProfile(
      id: rpcProfileID,
      name: secretName,
      host: "127.0.0.1",
      port: 9091
    )

    let secretHostProfileID = UUID()
    let secretHostName = "Seedbox https://carol:pw2@tracker.org/announce?passkey=intent_host_pk"
    let secretHost = "bob:hostpw@seedbox.example.org/announce?SID=intent_host_sid"
    let secretHostProfile = ServerProfile(
      id: secretHostProfileID,
      name: secretHostName,
      host: secretHost,
      port: 9091
    )
    try persistProfiles([rpcProfile, secretHostProfile], selectedID: rpcProfileID, in: defaults)

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      allowExternalPauseOfProtected: true
    )
    defaults.set(try JSONEncoder().encode(policy), forKey: AppPersistenceKeys.hitAndRunPolicy)

    let publicTorrentJSON = """
      [
        {
          "id": 20,
          "name": "Public.Linux.ISO",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 500,
          "uploadRatio": 0.1,
          "uploadedEver": 100000,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [],
          "labels": [],
          "hashString": "bbb",
          "isPrivate": false,
          "sizeWhenDone": 1000000,
          "recheckProgress": 0,
          "peersConnected": 1,
          "peersSendingToUs": 0,
          "peersGettingFromUs": 1,
          "secondsSeeding": 60,
          "secondsDownloading": 60,
          "doneDate": 1700000060,
          "activityDate": 1700000120
        }
      ]
      """
    let transport = MockIntentsRPCTransport(torrentsJSON: publicTorrentJSON)
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { transport },
      locale: "en"
    )

    let entities = service.allServerProfileEntities()
    #expect(entities.count == 2)
    let rpcEntity = try #require(entities.first { $0.id == rpcProfileID })
    #expect(!rpcEntity.name.contains("intent_prof_pk"))
    #expect(!rpcEntity.name.contains(":pw@"))
    let hostEntity = try #require(entities.first { $0.id == secretHostProfileID })
    #expect(!hostEntity.name.contains("intent_host_pk"))
    #expect(!hostEntity.name.contains(":pw2@"))
    #expect(!hostEntity.address.contains("hostpw"))
    #expect(!hostEntity.address.contains("intent_host_sid"))

    let turtleOutcome = try await service.setTurtleMode(.enable)
    #expect(!turtleOutcome.serverName.contains("intent_prof_pk"))
    #expect(!turtleOutcome.serverName.contains(":pw@"))
    #expect(!turtleOutcome.dialogText.contains("intent_prof_pk"))
    #expect(!turtleOutcome.dialogText.contains(":pw@"))
    #expect(turtleOutcome.dialogText.contains("REDACTED"))

    let pauseGuardedOutcome = try await service.pauseAllTorrents(skipHitAndRunProtected: true)
    #expect(!pauseGuardedOutcome.serverName.contains("intent_prof_pk"))
    #expect(!pauseGuardedOutcome.dialogText.contains("intent_prof_pk"))

    let pauseAllOutcome = try await service.pauseAllTorrents(skipHitAndRunProtected: false)
    #expect(!pauseAllOutcome.serverName.contains("intent_prof_pk"))
    #expect(!pauseAllOutcome.dialogText.contains("intent_prof_pk"))

    let resumeOutcome = try await service.resumeAllTorrents()
    #expect(!resumeOutcome.serverName.contains("intent_prof_pk"))
    #expect(!resumeOutcome.dialogText.contains("intent_prof_pk"))

    let statusOutcome = try await service.getTransferStatus()
    #expect(!statusOutcome.entity.serverName.contains("intent_prof_pk"))
    #expect(!statusOutcome.entity.summary.contains("intent_prof_pk"))
    #expect(!statusOutcome.dialogText.contains("intent_prof_pk"))

    // Also verify empty/protected-only pauseAllTorrents dialog branches redact serverName.
    let emptyTransport = MockIntentsRPCTransport(torrentsJSON: "[]")
    let emptyService = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      transportFactory: { emptyTransport },
      locale: "en"
    )
    let emptyOutcome = try await emptyService.pauseAllTorrents(skipHitAndRunProtected: true)
    #expect(!emptyOutcome.serverName.contains("intent_prof_pk"))
    #expect(!emptyOutcome.dialogText.contains("intent_prof_pk"))

    let switchByID = try await service.switchServerProfile(id: secretHostProfileID)
    #expect(!switchByID.entity.name.contains("intent_host_pk"))
    #expect(!switchByID.entity.name.contains(":pw2@"))
    #expect(!switchByID.entity.address.contains("intent_host_sid"))
    #expect(!switchByID.dialogText.contains("intent_host_pk"))
    #expect(!switchByID.dialogText.contains(":pw2@"))
    #expect(!switchByID.dialogText.contains("intent_host_sid"))
    #expect(!switchByID.dialogText.contains("hostpw"))

    let switchByName = try await service.switchServerProfile(named: secretHostName)
    #expect(!switchByName.dialogText.contains("intent_host_pk"))
    #expect(!switchByName.dialogText.contains(":pw2@"))
    #expect(!switchByName.dialogText.contains("intent_host_sid"))
    #expect(!switchByName.dialogText.contains("hostpw"))

    do {
      _ = try await service.getTransferStatus()
      Issue.record("Expected rpcFailed error for invalid secretHost RPC URL")
    } catch let error as PurePTIntentError {
      if case .rpcFailed(let name, let detail) = error {
        for candidate in [name, detail, error.localizedMessage(locale: "en")] {
          #expect(!candidate.contains("intent_host_pk"))
          #expect(!candidate.contains(":pw2@"))
          #expect(!candidate.contains("hostpw"))
          #expect(!candidate.contains("intent_host_sid"))
        }
      } else {
        Issue.record("Unexpected error case: \(error)")
      }
    }
  }

  @Test("External H&R pause policy toggle is localized (en/es/zh-Hans) and persisted in AppState")
  @MainActor
  func allowExternalPauseSettingsLocalizationAndPersistence() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let keys = [
      "Allow external automation to pause H&R-protected torrents",
      "When off, MCP, CLI, and Shortcuts automation always spare H&R-protected torrents "
        + "even if requested to pause all.",
    ]
    for key in keys {
      let en = try #require(catalog.localizedString(forKey: key, locale: "en"))
      let es = try #require(catalog.localizedString(forKey: key, locale: "es"))
      let zh = try #require(catalog.localizedString(forKey: key, locale: "zh-Hans"))
      #expect(en == key)
      #expect(!es.isEmpty && es != en)
      #expect(!zh.isEmpty && zh != en)
    }

    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(!state.hitAndRunPolicy.allowExternalPauseOfProtected)

    state.hitAndRunPolicy.allowExternalPauseOfProtected = true
    let reloaded = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(reloaded.hitAndRunPolicy.allowExternalPauseOfProtected)
  }

  private final class HostAwareSwitchingRPCTransport: RPCTransport, @unchecked Sendable {
    struct RecordedCall: Sendable {
      let host: String
      let method: String
    }

    private let lock = NSLock()
    private var recordedCalls: [RecordedCall] = []
    private let torrentsJSON: String

    init(torrentsJSON: String = "[]") {
      self.torrentsJSON = torrentsJSON
    }

    var calls: [RecordedCall] {
      lock.withLock { recordedCalls }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let host = request.url?.host ?? ""
      let bodyData = request.httpBody ?? Data()
      let bodyObj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
      let method = bodyObj?["method"] as? String ?? ""
      lock.withLock {
        recordedCalls.append(RecordedCall(host: host, method: method))
      }

      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
      )

      let jsonString: String
      switch method {
      case "session-get":
        let unsafe = host == "unsafe-b.example.org"
        jsonString = """
          {
            "result": "success",
            "arguments": {
              "alt-speed-enabled": false,
              "alt-speed-down": 50,
              "alt-speed-up": 50,
              "dht-enabled": \(unsafe ? "true" : "false"),
              "pex-enabled": \(unsafe ? "true" : "false"),
              "lpd-enabled": \(unsafe ? "true" : "false")
            }
          }
          """
      case "torrent-get":
        jsonString = """
          {
            "result": "success",
            "arguments": { "torrents": \(torrentsJSON) }
          }
          """
      case "session-set", "torrent-start", "torrent-stop":
        jsonString = #"{"result":"success","arguments":{}}"#
      default:
        jsonString = #"{"result":"success","arguments":{}}"#
      }
      return (Data(jsonString.utf8), response)
    }
  }

  private actor RecordingFlag {
    private var value = false
    func set() { value = true }
    func get() -> Bool { value }
  }

  @Test("resumeAllTorrents aborts when live client switches from safe A to unsafe B in callback")
  func resumeAllAbortsOnSwitchDuringSessionConfigCallback() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(id: UUID(), name: "SafeA", host: "safe-a.example.org", port: 9091)
    let profileB = ServerProfile(
      id: UUID(),
      name: "UnsafeB",
      host: "unsafe-b.example.org",
      port: 9091
    )
    try persistProfiles([profileA, profileB], selectedID: profileA.id, in: defaults)

    let transport = HostAwareSwitchingRPCTransport()
    let liveClient = TransmissionRPCClient(profile: profileA, transport: transport)
    let torrentsChangedCalled = RecordingFlag()

    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      locale: "en",
      onSessionConfigUpdated: { _, _ in
        // Simulate GUI switching the shared client actor to unsafe profile B during callback.
        await liveClient.updateProfile(profileB)
      },
      onTorrentsChanged: { _ in
        await torrentsChangedCalled.set()
      },
      liveProfileProvider: { _ in profileA },
      liveClientProvider: { id in id == profileA.id ? liveClient : nil },
      livePTSafeModeProvider: { true }
    )

    do {
      _ = try await service.resumeAllTorrents()
      Issue.record("Expected resumeAllTorrents to abort after profile switch to B")
    } catch let error as PurePTIntentError {
      let message = error.localizedMessage(locale: "en")
      #expect(message.contains("SafeA"))
      #expect(message.contains("changed"))
    }

    let startsOnB = transport.calls.filter {
      $0.host == "unsafe-b.example.org" && $0.method == "torrent-start"
    }
    let startsOnA = transport.calls.filter {
      $0.host == "safe-a.example.org" && $0.method == "torrent-start"
    }
    #expect(startsOnB.isEmpty)
    #expect(startsOnA.isEmpty)
    #expect(!(await torrentsChangedCalled.get()))
  }

  @Test("resumeAllTorrents aborts on stale epoch when live client switches A -> B -> A")
  func resumeAllAbortsOnSwitchABAToStaleEpoch() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(id: UUID(), name: "SafeA", host: "safe-a.example.org", port: 9091)
    let profileB = ServerProfile(
      id: UUID(),
      name: "UnsafeB",
      host: "unsafe-b.example.org",
      port: 9091
    )
    try persistProfiles([profileA, profileB], selectedID: profileA.id, in: defaults)

    let transport = HostAwareSwitchingRPCTransport()
    let liveClient = TransmissionRPCClient(profile: profileA, transport: transport)

    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      locale: "en",
      onSessionConfigUpdated: { _, _ in
        await liveClient.updateProfile(profileB)
        await liveClient.updateProfile(profileA)
      },
      liveProfileProvider: { _ in profileA },
      liveClientProvider: { id in id == profileA.id ? liveClient : nil },
      livePTSafeModeProvider: { true }
    )

    do {
      _ = try await service.resumeAllTorrents()
      Issue.record("Expected resumeAllTorrents to abort on stale epoch after A -> B -> A")
    } catch let error as PurePTIntentError {
      #expect(error.localizedMessage(locale: "en").contains("changed"))
    }

    #expect(transport.calls.filter { $0.method == "torrent-start" }.isEmpty)
  }

  @Test("pauseAllTorrents aborts when live client switches from A to B before torrent-stop")
  func pauseAllAbortsOnSwitchBeforeStop() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(
      id: UUID(), name: "ServerA", host: "safe-a.example.org", port: 9091)
    let profileB = ServerProfile(
      id: UUID(),
      name: "ServerB",
      host: "unsafe-b.example.org",
      port: 9091
    )
    try persistProfiles([profileA, profileB], selectedID: profileA.id, in: defaults)

    let activeTorrentJSON = """
      [{
        "id": 1,
        "hashString": "0123456789abcdef0123456789abcdef01234567",
        "name": "ActiveItem",
        "isPrivate": false,
        "status": 6,
        "totalSize": 1000,
        "percentDone": 1.0,
        "rateDownload": 0,
        "rateUpload": 1024,
        "uploadedEver": 2000,
        "downloadedEver": 1000,
        "uploadRatio": 2.0,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 1700000000,
        "doneDate": 1700000100,
        "secondsSeeding": 3600,
        "labels": []
      }]
      """
    let transport = HostAwareSwitchingRPCTransport(torrentsJSON: activeTorrentJSON)
    let liveClient = TransmissionRPCClient(profile: profileA, transport: transport)
    await liveClient.switchProfile(to: profileB, before: "torrent-stop")
    let torrentsChangedCalled = RecordingFlag()

    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      locale: "en",
      onTorrentsChanged: { _ in
        await torrentsChangedCalled.set()
      },
      liveProfileProvider: { _ in profileA },
      liveClientProvider: { id in id == profileA.id ? liveClient : nil }
    )

    do {
      _ = try await service.pauseAllTorrents(skipHitAndRunProtected: true)
      Issue.record("Expected pauseAllTorrents to abort after profile switch to B")
    } catch let error as PurePTIntentError {
      let message = error.localizedMessage(locale: "en")
      #expect(message.contains("ServerA"))
      #expect(message.contains("changed"))
    }

    #expect(transport.calls.map(\.method) == ["torrent-get"])
    #expect(await liveClient.currentProfile == profileB)
    #expect(!(await torrentsChangedCalled.get()))
  }

  @Test("setTurtleMode aborts when live client switches from A to B before session-set")
  func setTurtleModeAbortsOnSwitchBeforeMutation() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(
      id: UUID(), name: "ServerA", host: "safe-a.example.org", port: 9091)
    let profileB = ServerProfile(
      id: UUID(),
      name: "ServerB",
      host: "unsafe-b.example.org",
      port: 9091
    )
    try persistProfiles([profileA, profileB], selectedID: profileA.id, in: defaults)

    let transport = HostAwareSwitchingRPCTransport()
    let liveClient = TransmissionRPCClient(profile: profileA, transport: transport)
    await liveClient.switchProfile(to: profileB, before: "session-set")
    let configUpdatedCalled = RecordingFlag()

    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      ),
      locale: "en",
      onSessionConfigUpdated: { _, _ in
        await configUpdatedCalled.set()
      },
      liveProfileProvider: { _ in profileA },
      liveClientProvider: { id in id == profileA.id ? liveClient : nil }
    )

    do {
      _ = try await service.setTurtleMode(.enable)
      Issue.record("Expected setTurtleMode to abort after profile switch to B")
    } catch let error as PurePTIntentError {
      let message = error.localizedMessage(locale: "en")
      #expect(message.contains("ServerA"))
      #expect(message.contains("changed"))
    }

    #expect(transport.calls.map(\.method) == ["session-get"])
    #expect(await liveClient.currentProfile == profileB)
    #expect(!(await configUpdatedCalled.get()))
  }

  @Test("QBittorrentBackend aborts bound startTorrents after profile switch to B")
  func qBittorrentBackendAbortsBoundStartAfterSwitch() async throws {
    let profileA = ServerProfile(
      id: UUID(),
      name: "QB-A",
      host: "qb-a.example.org",
      port: 8080,
      engine: .qbittorrent
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "QB-B",
      host: "qb-b.example.org",
      port: 8080,
      engine: .qbittorrent
    )
    let transport = HostAwareSwitchingRPCTransport()
    let backend = QBittorrentBackend(profile: profileA, transport: transport)
    let snapshot = await backend.profileSnapshot
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: profileA.id,
      expectedEpoch: snapshot.epoch
    )

    await backend.updateProfile(profileB)

    do {
      try await BackendProfileBinding.withBinding(binding) {
        try await backend.startTorrents(ids: nil)
      }
      Issue.record("Expected QBittorrentBackend to throw profileChanged on stale binding")
    } catch let error as TransmissionRPCError {
      #expect(error == .profileChanged)
    }

    #expect(transport.calls.isEmpty)
  }

  @Test("TransmissionRPCClient and QBittorrentBackend abort stale stopTorrents and setSession")
  func backendsAbortStaleStopAndSetSessionBeforeTransport() async throws {
    let txA = ServerProfile(id: UUID(), name: "TX-A", host: "tx-a.example.org", port: 9091)
    let txB = ServerProfile(id: UUID(), name: "TX-B", host: "tx-b.example.org", port: 9091)
    let txTransport = HostAwareSwitchingRPCTransport()
    let txBackend = TransmissionRPCClient(profile: txA, transport: txTransport)
    let txSnapshot = await txBackend.profileSnapshot
    let txBinding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(txBackend)),
      expectedProfileID: txA.id,
      expectedEpoch: txSnapshot.epoch
    )
    await txBackend.updateProfile(txB)

    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await BackendProfileBinding.withBinding(txBinding) {
        try await txBackend.stopTorrents(ids: nil)
      }
    }
    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await BackendProfileBinding.withBinding(txBinding) {
        try await txBackend.setSession(SessionUpdate(altSpeedEnabled: true))
      }
    }
    #expect(txTransport.calls.isEmpty)

    let qbA = ServerProfile(
      id: UUID(),
      name: "QB-A",
      host: "qb-a.example.org",
      port: 8080,
      engine: .qbittorrent
    )
    let qbB = ServerProfile(
      id: UUID(),
      name: "QB-B",
      host: "qb-b.example.org",
      port: 8080,
      engine: .qbittorrent
    )
    let qbTransport = HostAwareSwitchingRPCTransport()
    let qbBackend = QBittorrentBackend(profile: qbA, transport: qbTransport)
    let qbSnapshot = await qbBackend.profileSnapshot
    let qbBinding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(qbBackend)),
      expectedProfileID: qbA.id,
      expectedEpoch: qbSnapshot.epoch
    )
    await qbBackend.updateProfile(qbB)

    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await BackendProfileBinding.withBinding(qbBinding) {
        try await qbBackend.stopTorrents(ids: nil)
      }
    }
    await #expect(throws: TransmissionRPCError.profileChanged) {
      try await BackendProfileBinding.withBinding(qbBinding) {
        try await qbBackend.setSession(SessionUpdate(altSpeedEnabled: true))
      }
    }
    #expect(qbTransport.calls.isEmpty)
  }

  private final class QBVersionFailureTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []

    var paths: [String] {
      lock.withLock { recordedPaths }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      let path = url.path
      lock.withLock { recordedPaths.append(path) }
      let response = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
      )
      if path.hasSuffix("/app/preferences") {
        let json =
          #"{"dht":false,"pex":false,"lsd":false,"alt_dl_limit":51200,"alt_up_limit":51200}"#
        return (Data(json.utf8), response)
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), response)
      }
      if path.hasSuffix("/app/webapiVersion") {
        // Keep the epoch unchanged so only the version refresh can propagate this error.
        throw TransmissionRPCError.profileChanged
      }
      return (Data("v4.6.5".utf8), response)
    }
  }

  @Test("QBittorrentBackend.getSession propagates profileChanged from version refresh")
  func qBittorrentGetSessionPropagatesProfileChangedDuringVersionRefresh() async throws {
    let profileA = ServerProfile(
      id: UUID(),
      name: "QB-A",
      host: "qb-a.example.org",
      port: 8080,
      engine: .qbittorrent
    )
    let transport = QBVersionFailureTransport()
    let backend = QBittorrentBackend(profile: profileA, transport: transport)
    let snapshot = await backend.profileSnapshot
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: profileA.id,
      expectedEpoch: snapshot.epoch
    )

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await BackendProfileBinding.withBinding(binding) {
        try await backend.getSession()
      }
    }
    #expect(transport.paths.contains { $0.hasSuffix("/app/webapiVersion") })
    #expect(!transport.paths.contains { $0.hasSuffix("/app/version") })
  }
}
