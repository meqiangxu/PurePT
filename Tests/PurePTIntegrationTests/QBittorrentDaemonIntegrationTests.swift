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
}
