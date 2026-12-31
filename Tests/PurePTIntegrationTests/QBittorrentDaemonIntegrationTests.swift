import Foundation
import PurePTCore
import Testing

private actor LoginCountingTransport: RPCTransport {
  let session: URLSession
  private(set) var loginCount = 0

  init(session: URLSession) {
    self.session = session
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if request.url?.path.hasSuffix("/auth/login") == true {
      loginCount += 1
    }
    return try await session.data(for: request)
  }
}

@Suite("qBittorrent Daemon Discovery Tests")
struct QBittorrentDaemonDiscoveryTests {
  @Test("Explicit PUREPT_QBITTORRENT_DAEMON takes precedence over all auto-detected paths")
  func explicitEnvOverridesAutoDetection() {
    let custom = "/custom/qbittorrent"
    let available: Set<String> = [
      custom,
      "/opt/homebrew/bin/qbittorrent-nox",
      "/Applications/qbittorrent.app/Contents/MacOS/qbittorrent",
    ]
    let resolved = QBittorrentIntegrationEnvironment.findDaemonBinaryPath(
      environment: ["PUREPT_QBITTORRENT_DAEMON": custom],
      homeDirectoryPath: "/Users/example",
      isExecutable: { available.contains($0) }
    )
    #expect(resolved == custom)
  }

  @Test("Headless qbittorrent-nox takes precedence over macOS app bundle")
  func headlessDaemonPreferredOverAppBundle() {
    let noxPath = "/opt/custom/bin/qbittorrent-nox"
    let available: Set<String> = [
      noxPath,
      "/Applications/qbittorrent.app/Contents/MacOS/qbittorrent",
    ]
    let resolved = QBittorrentIntegrationEnvironment.findDaemonBinaryPath(
      environment: ["PATH": "/opt/custom/bin:/usr/bin"],
      homeDirectoryPath: "/Users/example",
      isExecutable: { available.contains($0) }
    )
    #expect(resolved == noxPath)
  }

  @Test("Auto-detects /Applications/qbittorrent.app and falls back to ~/Applications")
  func autoDetectsMacOSAppBundles() {
    let systemApp = "/Applications/qbittorrent.app/Contents/MacOS/qbittorrent"
    let userApp = "/Users/example/Applications/qbittorrent.app/Contents/MacOS/qbittorrent"

    let resolvedSystem = QBittorrentIntegrationEnvironment.findDaemonBinaryPath(
      environment: [:],
      homeDirectoryPath: "/Users/example",
      isExecutable: { $0 == systemApp || $0 == userApp }
    )
    #expect(resolvedSystem == systemApp)

    let resolvedUser = QBittorrentIntegrationEnvironment.findDaemonBinaryPath(
      environment: [:],
      homeDirectoryPath: "/Users/example",
      isExecutable: { $0 == userApp }
    )
    #expect(resolvedUser == userApp)

    let resolvedNone = QBittorrentIntegrationEnvironment.findDaemonBinaryPath(
      environment: [:],
      homeDirectoryPath: "/Users/example",
      isExecutable: { _ in false }
    )
    #expect(resolvedNone == nil)
  }
}

@Suite(
  "qBittorrent 5.2 Daemon Integration Tests",
  .serialized,
  .enabled(
    if: QBittorrentIntegrationEnvironment.shouldRunIntegrationSuite,
    "Skipping qBittorrent tests: install qbittorrent.app or set PUREPT_QBITTORRENT_DAEMON."
  )
)
struct QBittorrentDaemonIntegrationTests {
  private func makeEphemeralSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpCookieStorage = nil
    config.timeoutIntervalForRequest = 5
    config.timeoutIntervalForResource = 10
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }

  @Test("Password-required qBittorrent 5.2 login retains QBT_SID_<port> across protected calls")
  func passwordRequiredLoginFollowUpAndPTSafeMode() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    // 1. Confirm authentication is strictly required (no localhost bypass masking).
    let probeSession = makeEphemeralSession()
    defer { probeSession.invalidateAndCancel() }
    let versionURL = try #require(
      URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/app/version")
    )
    var probeReq = URLRequest(url: versionURL)
    probeReq.httpShouldHandleCookies = false
    let (_, probeResp) = try await probeSession.data(for: probeReq)
    let probeHTTP = try #require(probeResp as? HTTPURLResponse)
    #expect(probeHTTP.statusCode == 403)

    // 2. Confirm wrong credentials fail with .unauthorized.
    var badProfile = harness.profile
    badProfile.password = "definitely-wrong-password"
    let badBackend = QBittorrentBackend(profile: badProfile)
    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await badBackend.getSessionStats()
    }

    // 3. Log in with valid credentials and verify QBT_SID_<port> retention + protected follow-ups.
    let backend = QBittorrentBackend(profile: harness.profile)
    let initialConfig = try await backend.getSession()
    #expect(!initialConfig.version.isEmpty)
    #expect(initialConfig.version != "qBittorrent")
    let activeCookie = try #require(await backend.activeSessionCookie)
    #expect(!activeCookie.value.isEmpty)
    if initialConfig.version.contains("5.2") {
      #expect(activeCookie.name == "QBT_SID_\(harness.webUIPort)")
    } else {
      #expect(activeCookie.name == "QBT_SID_\(harness.webUIPort)" || activeCookie.name == "SID")
    }

    let stats = try await backend.getSessionStats()
    #expect(stats.torrentCount == 0)

    let torrents = try await backend.getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    #expect(torrents.isEmpty)

    let telemetry = try await backend.getFleetTelemetry(timeout: 8)
    #expect(telemetry.summaries.isEmpty)

    // 4. Enforce PT Safe Mode and confirm unsafe discovery protocols are disabled.
    try await backend.setSession(
      SessionUpdate(dhtEnabled: true, pexEnabled: true, lpdEnabled: true))
    let beforeSafeMode = try await backend.getSession()
    #expect(beforeSafeMode.dhtEnabled && beforeSafeMode.pexEnabled && beforeSafeMode.lpdEnabled)
    try await backend.enforcePTSafeMode()
    let hardenedConfig = try await backend.getSession()
    #expect(hardenedConfig.dhtEnabled == false)
    #expect(hardenedConfig.pexEnabled == false)
    #expect(hardenedConfig.lpdEnabled == false)
  }

  @Test("Server-side session logout triggers 403 rotation and recovers with new QBT_SID_<port>")
  func logoutTriggers403RotationAndRecovery() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    let backend = QBittorrentBackend(profile: harness.profile)
    _ = try await backend.getSessionStats()
    let initialCookie = try #require(await backend.activeSessionCookie)
    #expect(initialCookie.name == "QBT_SID_\(harness.webUIPort)" || initialCookie.name == "SID")

    // Invalidate the active session directly via /api/v2/auth/logout.
    let logoutSession = makeEphemeralSession()
    defer { logoutSession.invalidateAndCancel() }
    let logoutURL = try #require(
      URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/auth/logout")
    )
    let origin = "http://127.0.0.1:\(harness.webUIPort)"
    var logoutReq = URLRequest(url: logoutURL)
    logoutReq.httpMethod = "POST"
    logoutReq.httpShouldHandleCookies = false
    logoutReq.setValue(origin, forHTTPHeaderField: "Origin")
    logoutReq.setValue(origin, forHTTPHeaderField: "Referer")
    logoutReq.setValue(initialCookie.headerValue, forHTTPHeaderField: "Cookie")
    let (_, logoutResp) = try await logoutSession.data(for: logoutReq)
    let logoutHTTP = try #require(logoutResp as? HTTPURLResponse)
    #expect((200...299).contains(logoutHTTP.statusCode))

    // Next protected call hits 403, re-authenticates, and succeeds with a fresh session cookie.
    let statsAfterRotation = try await backend.getSessionStats()
    #expect(statsAfterRotation.torrentCount == 0)

    let rotatedCookie = try #require(await backend.activeSessionCookie)
    let syncState = await backend.sessionSyncState
    #expect(syncState.rotationCount == 1)
    #expect(rotatedCookie.name == initialCookie.name)
    #expect(rotatedCookie.value != initialCookie.value)
  }

  @Test("FleetMonitor connects to a password-required qBittorrent 5.2 daemon")
  func fleetMonitorConnectsToPasswordRequiredDaemon() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    let session = makeEphemeralSession()
    defer { session.invalidateAndCancel() }
    let transport = LoginCountingTransport(session: session)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 8)
    let profile = harness.profile
    await monitor.reconcile(profiles: [profile], selectedProfileID: UUID(), isRunning: false)
    let firstSnapshot = await monitor.pollProfileOnce(profile, forceSessionFetch: true)
    #expect(firstSnapshot.isConnected)
    #expect(firstSnapshot.totalTorrentCount == 0)
    #expect(firstSnapshot.engine == .qbittorrent)

    // Subsequent poll reuses the retained QBT_SID_<port> session cleanly.
    let secondSnapshot = await monitor.pollProfileOnce(profile, forceSessionFetch: false)
    #expect(secondSnapshot.isConnected)
    #expect(secondSnapshot.totalTorrentCount == 0)
    #expect(await transport.loginCount == 1)
    await monitor.stopAll()
  }

  @Test("Tracker edits and mixed-action share limits succeed against live qBittorrent daemon")
  func trackerEditAndMixedActionShareLimitsSmokeTest() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    let backend = QBittorrentBackend(profile: harness.profile)
    let sessionConfig = try await backend.getSession()
    #expect(!sessionConfig.version.isEmpty)

    let fixture1 = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "PurePT.QBitSmoke.One",
      passkey: "qbtkeyone111111111111"
    )
    let fixture2 = TorrentFixtureBuilder.makePrivateMultiFileFixture(
      name: "PurePT.QBitSmoke.Two",
      passkey: "qbtkeytwo222222222222"
    )
    let added1 = try await backend.addTorrent(
      metainfoBase64: fixture1.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true,
      labels: []
    )
    let added2 = try await backend.addTorrent(
      metainfoBase64: fixture2.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true,
      labels: []
    )

    // Wait for both torrents to be registered in qBittorrent.
    var synced: [Torrent] = []
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
      let delta = try await backend.getTorrentDelta(target: .all)
      synced = delta.torrents
      if synced.contains(where: { $0.id == added1.id })
        && synced.contains(where: { $0.id == added2.id })
      {
        break
      }
      try await Task.sleep(nanoseconds: 150_000_000)
    }
    #expect(synced.contains(where: { $0.id == added1.id }))
    #expect(synced.contains(where: { $0.id == added2.id }))

    // 1. Replace tracker URL on torrent 1 and verify it took effect.
    let replacementURL = "https://tracker-updated.example.invalid/announce.php?passkey=updatedkey99"
    try await backend.setTorrentTrackers(
      ids: [added1.id],
      update: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(
            id: 0,
            announce: replacementURL,
            expectedAnnounce: fixture1.announceURL
          )
        ]
      )
    )
    let updatedTorrents = try await backend.getTorrents(
      ids: [added1.id],
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    let updatedTrackerURLs = updatedTorrents.first?.trackerStats.map(\.announce) ?? []
    #expect(updatedTrackerURLs.contains(replacementURL))
    #expect(!updatedTrackerURLs.contains(fixture1.announceURL))

    // 2. Inspect raw torrents/info to see whether this daemon supports share_limit_action (5.2+).
    let rawSession = makeEphemeralSession()
    defer { rawSession.invalidateAndCancel() }
    let activeCookie = try #require(await backend.activeSessionCookie)
    let origin = "http://127.0.0.1:\(harness.webUIPort)"

    func fetchRawInfo() async throws -> [String: [String: Any]] {
      let hashesQuery = "\(added1.id.rawValue)|\(added2.id.rawValue)"
      let infoURL = try #require(
        URL(
          string:
            "http://127.0.0.1:\(harness.webUIPort)/api/v2/torrents/info?hashes=\(hashesQuery)"
        )
      )
      var req = URLRequest(url: infoURL)
      req.httpShouldHandleCookies = false
      req.setValue(origin, forHTTPHeaderField: "Origin")
      req.setValue(origin, forHTTPHeaderField: "Referer")
      req.setValue(activeCookie.headerValue, forHTTPHeaderField: "Cookie")
      let (data, resp) = try await rawSession.data(for: req)
      let http = try #require(resp as? HTTPURLResponse)
      #expect((200...299).contains(http.statusCode))
      let rawArray = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
      var byHash: [String: [String: Any]] = [:]
      for entry in rawArray {
        if let hash = entry["hash"] as? String {
          byHash[TorrentID.normalize(hash)] = entry
        }
      }
      return byHash
    }

    let webAPIVersionURL = try #require(
      URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/app/webapiVersion")
    )
    var webAPIReq = URLRequest(url: webAPIVersionURL)
    webAPIReq.httpShouldHandleCookies = false
    webAPIReq.setValue(origin, forHTTPHeaderField: "Origin")
    webAPIReq.setValue(origin, forHTTPHeaderField: "Referer")
    webAPIReq.setValue(activeCookie.headerValue, forHTTPHeaderField: "Cookie")
    let (webAPIData, webAPIResp) = try await rawSession.data(for: webAPIReq)
    let webAPIHTTP = try #require(webAPIResp as? HTTPURLResponse)
    #expect((200...299).contains(webAPIHTTP.statusCode))
    let rawWebAPIVersion = String(data: webAPIData, encoding: .utf8) ?? ""
    let parsedWebAPIVersion = QBittorrentWebAPIVersion(parsing: rawWebAPIVersion)

    let initialInfo = try await fetchRawInfo()
    let supportsShareLimitAction = initialInfo[added1.id.rawValue]?["share_limit_action"] is String
    if parsedWebAPIVersion?.requiresShareLimitAction == true
      || sessionConfig.version.contains("5.2")
    {
      #expect(supportsShareLimitAction)
    }

    if supportsShareLimitAction {
      func seedAction(_ action: String, for hash: String) async throws {
        let limitURL = try #require(
          URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/torrents/setShareLimits")
        )
        var req = URLRequest(url: limitURL)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(origin, forHTTPHeaderField: "Referer")
        req.setValue(activeCookie.headerValue, forHTTPHeaderField: "Cookie")
        req.setValue(
          "application/x-www-form-urlencoded; charset=utf-8",
          forHTTPHeaderField: "Content-Type"
        )
        let body =
          "hashes=\(hash)&ratioLimit=1.5&seedingTimeLimit=-2&inactiveSeedingTimeLimit=-2"
          + "&shareLimitAction=\(action)"
        req.httpBody = Data(body.utf8)
        let (_, resp) = try await rawSession.data(for: req)
        let http = try #require(resp as? HTTPURLResponse)
        #expect((200...299).contains(http.statusCode))
      }

      try await seedAction("Stop", for: added1.id.rawValue)
      try await seedAction("Remove", for: added2.id.rawValue)
      // Sync delta so backend cache picks up the distinct per-torrent actions.
      _ = try await backend.getTorrentDelta(target: .all)
    }

    // 3. Batch-update share limits across both torrents and verify limits + preserved actions.
    try await backend.setTorrentSeedingLimits(
      ids: [added1.id, added2.id],
      update: TorrentSeedingLimitsUpdate(
        seedRatioMode: .single,
        seedRatioLimit: 2.5,
        seedIdleMode: .single,
        seedIdleLimit: 90
      )
    )

    let afterInfo = try await fetchRawInfo()
    let info1 = try #require(afterInfo[added1.id.rawValue])
    let info2 = try #require(afterInfo[added2.id.rawValue])
    #expect((info1["ratio_limit"] as? Double) == 2.5)
    #expect((info2["ratio_limit"] as? Double) == 2.5)
    #expect((info1["inactive_seeding_time_limit"] as? Int) == 90)
    #expect((info2["inactive_seeding_time_limit"] as? Int) == 90)
    if supportsShareLimitAction {
      #expect((info1["share_limit_action"] as? String) == "Stop")
      #expect((info2["share_limit_action"] as? String) == "Remove")
    }
  }

  @Test("Padded torrent file selection maps B and C to actual qBittorrent files")
  func paddedTorrentFileSelectionMapsActualFiles() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    let backend = QBittorrentBackend(profile: harness.profile)

    // Exclude B (metainfo index 2) while paused.
    let fixtureB = TorrentFixtureBuilder.makePrivatePaddedMultiFileFixture(
      name: "PurePT.Padded.SkipB",
      passkey: "qbtpadb11111111111111"
    )
    let parsedB = try TorrentFileParser.parse(data: fixtureB.torrentData)
    #expect(parsedB.files.map(\.isPadding) == [false, true, false, false])

    let addedB = try await backend.addTorrent(
      metainfoBase64: fixtureB.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true,
      labels: [],
      filesUnwanted: [2]
    )
    let torrentsB = try await backend.getTorrents(
      ids: [addedB.id],
      includeFiles: true,
      includeFileStats: true,
      includePeers: false,
      includePieces: false
    )
    let filesB = try #require(torrentsB.first?.files)
    let statsB = try #require(torrentsB.first?.fileStats)
    let byNameB = Dictionary(
      uniqueKeysWithValues: zip(filesB, statsB).map { ($0.0.name, $0.1.wanted) }
    )
    #expect(byNameB["PurePT.Padded.SkipB/A.bin"] == true)
    #expect(byNameB["PurePT.Padded.SkipB/B.bin"] == false)
    #expect(byNameB["PurePT.Padded.SkipB/C.bin"] == true)

    // Exclude C (metainfo index 3) while paused.
    let fixtureC = TorrentFixtureBuilder.makePrivatePaddedMultiFileFixture(
      name: "PurePT.Padded.SkipC",
      passkey: "qbtpadc22222222222222"
    )
    let addedC = try await backend.addTorrent(
      metainfoBase64: fixtureC.metainfoBase64,
      downloadDir: harness.downloadDir.path,
      paused: true,
      labels: [],
      filesUnwanted: [3]
    )
    let torrentsC = try await backend.getTorrents(
      ids: [addedC.id],
      includeFiles: true,
      includeFileStats: true,
      includePeers: false,
      includePieces: false
    )
    let filesC = try #require(torrentsC.first?.files)
    let statsC = try #require(torrentsC.first?.fileStats)
    let byNameC = Dictionary(
      uniqueKeysWithValues: zip(filesC, statsC).map { ($0.0.name, $0.1.wanted) }
    )
    #expect(byNameC["PurePT.Padded.SkipC/A.bin"] == true)
    #expect(byNameC["PurePT.Padded.SkipC/B.bin"] == true)
    #expect(byNameC["PurePT.Padded.SkipC/C.bin"] == false)
  }

  @Test("Unrelated settings save preserves disk_cache=-1 and bittorrent_protocol=2 on live daemon")
  func unrelatedSettingsSavePreservesAutoCacheAndUTPOnly() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    let backend = QBittorrentBackend(profile: harness.profile)
    _ = try await backend.getSession()
    let activeCookie = try #require(await backend.activeSessionCookie)
    let origin = "http://127.0.0.1:\(harness.webUIPort)"
    let rawSession = makeEphemeralSession()
    defer { rawSession.invalidateAndCancel() }

    func fetchRawPrefs() async throws -> [String: Any] {
      let url = try #require(
        URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/app/preferences")
      )
      var req = URLRequest(url: url)
      req.httpShouldHandleCookies = false
      req.setValue(origin, forHTTPHeaderField: "Origin")
      req.setValue(origin, forHTTPHeaderField: "Referer")
      req.setValue(activeCookie.headerValue, forHTTPHeaderField: "Cookie")
      let (data, resp) = try await rawSession.data(for: req)
      let http = try #require(resp as? HTTPURLResponse)
      #expect((200...299).contains(http.statusCode))
      return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func setRawPrefs(_ dict: [String: Any]) async throws {
      let url = try #require(
        URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/app/setPreferences")
      )
      let jsonData = try JSONSerialization.data(withJSONObject: dict)
      let jsonString = try #require(String(data: jsonData, encoding: .utf8))
      var allowed = CharacterSet.alphanumerics
      allowed.insert(charactersIn: "-._~")
      let encoded = try #require(jsonString.addingPercentEncoding(withAllowedCharacters: allowed))
      var req = URLRequest(url: url)
      req.httpMethod = "POST"
      req.httpShouldHandleCookies = false
      req.setValue(origin, forHTTPHeaderField: "Origin")
      req.setValue(origin, forHTTPHeaderField: "Referer")
      req.setValue(activeCookie.headerValue, forHTTPHeaderField: "Cookie")
      req.setValue(
        "application/x-www-form-urlencoded; charset=utf-8",
        forHTTPHeaderField: "Content-Type"
      )
      req.httpBody = Data("json=\(encoded)".utf8)
      let (_, resp) = try await rawSession.data(for: req)
      let http = try #require(resp as? HTTPURLResponse)
      #expect((200...299).contains(http.statusCode))
    }

    // Seed automatic disk cache (-1), µTP-only (2), and incomplete_files_ext=false.
    try await setRawPrefs([
      "disk_cache": -1,
      "bittorrent_protocol": 2,
      "incomplete_files_ext": false,
    ])

    let fetched = try await backend.getSession()
    #expect(fetched.diskCacheAutomatic == true)
    #expect(fetched.cacheSizeMB == 0)
    #expect(fetched.bittorrentProtocol == .utpOnly)
    #expect(fetched.utpEnabled == true)
    #expect(fetched.renamePartialFiles == false)

    // Unrelated save flips incomplete_files_ext while leaving disk_cache and protocol untouched.
    try await backend.setSession(SessionUpdate(renamePartialFiles: true))
    let afterUnrelated = try await fetchRawPrefs()
    #expect((afterUnrelated["incomplete_files_ext"] as? Bool) == true)
    #expect((afterUnrelated["bittorrent_protocol"] as? Int) == 2)
    #expect((afterUnrelated["disk_cache"] as? Int) == -1)

    // Explicit protocol edits: 2 -> 1 -> 0 -> 2.
    try await backend.setSession(SessionUpdate(bittorrentProtocol: .tcpOnly))
    #expect((try await fetchRawPrefs()["bittorrent_protocol"] as? Int) == 1)

    try await backend.setSession(SessionUpdate(bittorrentProtocol: .tcpAndUTP))
    #expect((try await fetchRawPrefs()["bittorrent_protocol"] as? Int) == 0)

    try await backend.setSession(SessionUpdate(bittorrentProtocol: .utpOnly))
    #expect((try await fetchRawPrefs()["bittorrent_protocol"] as? Int) == 2)

    // Explicit disk cache edits: -1 -> 0 -> 32 -> -1.
    try await backend.setSession(SessionUpdate(cacheSizeMB: 0, diskCacheAutomatic: false))
    #expect((try await fetchRawPrefs()["disk_cache"] as? Int) == 0)

    try await backend.setSession(SessionUpdate(cacheSizeMB: 32, diskCacheAutomatic: false))
    #expect((try await fetchRawPrefs()["disk_cache"] as? Int) == 32)

    try await backend.setSession(SessionUpdate(diskCacheAutomatic: true))
    #expect((try await fetchRawPrefs()["disk_cache"] as? Int) == -1)
  }

  @Test("Manage categories with Unicode paths and same-name tags independently on live daemon")
  func manageCategoriesIndependentlyOfTagsOnLiveDaemon() async throws {
    let harness = try await QBittorrentDaemonHarness.start()
    defer { harness.stop() }

    let backend = QBittorrentBackend(profile: harness.profile)
    _ = try await backend.getSession()

    let baseDir = harness.downloadDir.appendingPathComponent("categories-test", isDirectory: true)
    let unicodePath1 = baseDir.appendingPathComponent("电影/初版", isDirectory: true).path
    let unicodePath2 = baseDir.appendingPathComponent("电影/更新版", isDirectory: true).path
    let categoryName = "Movies-电影"

    try await backend.createCategory(name: categoryName, savePath: unicodePath1)
    let createdCats = try await backend.getCategories()
    #expect(createdCats.contains { $0.name == categoryName && $0.savePath == unicodePath1 })

    let fixture = TorrentFixtureBuilder.makePrivatePaddedMultiFileFixture(
      name: "CatTagTest",
      passkey: "qbtcat111111111111111"
    )
    let added = try await backend.addTorrent(
      metainfoBase64: fixture.metainfoBase64,
      downloadDir: nil,
      paused: true,
      labels: [categoryName, "ExtraTag"],
      category: categoryName,
      autoManaged: false,
      filesUnwanted: [],
      canSubmit: nil
    )

    // The add request can finish before the daemon lists the new torrent.
    // Retry only an empty response. Check the first visible row without retrying assertions.
    let deadline = ContinuousClock.now + .seconds(10)
    var initial = try await backend.getTorrents(ids: [added.id])
    while initial.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
      initial = try await backend.getTorrents(ids: [added.id])
    }
    let t0 = try #require(initial.first, "The daemon did not register the added torrent")
    #expect(t0.id == added.id)
    #expect(t0.category == categoryName)
    #expect(t0.labels.contains(categoryName))
    #expect(t0.labels.contains("ExtraTag"))
    #expect(t0.autoManaged == false)

    // Edit category save path (Unicode) and confirm tags/autoManaged preserved
    try await backend.editCategory(name: categoryName, savePath: unicodePath2)
    let editedCats = try await backend.getCategories()
    #expect(editedCats.contains { $0.name == categoryName && $0.savePath == unicodePath2 })

    // Remove category and confirm torrent becomes uncategorized while tags remain
    try await backend.removeCategories(names: [categoryName])
    let afterRemoveCats = try await backend.getCategories()
    #expect(!afterRemoveCats.contains { $0.name == categoryName })

    let afterRemove = try await backend.getTorrents(ids: [added.id])
    let t1 = try #require(afterRemove.first)
    #expect(t1.category == nil)
    #expect(t1.labels.contains(categoryName))
    #expect(t1.labels.contains("ExtraTag"))
    #expect(t1.autoManaged == false)
  }
}
