import Foundation
import PurePTCore
import Security
import Testing

private final class StubLocalNetworkProber: LocalNetworkPermissionProbing, @unchecked Sendable {
  private let lock = NSLock()
  private var status: LocalNetworkAccessStatus
  private var callCount = 0

  init(status: LocalNetworkAccessStatus) {
    self.status = status
  }

  func setStatus(_ newStatus: LocalNetworkAccessStatus) {
    lock.lock()
    defer { lock.unlock() }
    status = newStatus
  }

  var calls: Int {
    lock.lock()
    defer { lock.unlock() }
    return callCount
  }

  func checkLocalNetworkAccess(host: String, port: Int) async -> LocalNetworkAccessStatus {
    nextStatus()
  }

  private func nextStatus() -> LocalNetworkAccessStatus {
    lock.lock()
    callCount += 1
    let current = status
    lock.unlock()
    return current
  }
}

private final class ScriptedRPCTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) throws -> (Data, URLResponse)

  private let lock = NSLock()
  private var handler: Handler
  private var recordedURLs: [URL] = []

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func setHandler(_ newHandler: @escaping Handler) {
    lock.lock()
    defer { lock.unlock() }
    handler = newHandler
  }

  var requestURLs: [URL] {
    lock.lock()
    defer { lock.unlock() }
    return recordedURLs
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let currentHandler = recordAndGetHandler(for: request)
    return try currentHandler(request)
  }

  private func recordAndGetHandler(for request: URLRequest) -> Handler {
    lock.lock()
    if let url = request.url {
      recordedURLs.append(url)
    }
    let currentHandler = handler
    lock.unlock()
    return currentHandler
  }
}

@Suite("Issue #335 Mobile Server Configuration & Diagnostics")
struct Issue335MobileServerConfigurationTests {
  private static func httpResponse(
    url: URL,
    statusCode: Int,
    headers: [String: String] = [:]
  ) -> HTTPURLResponse {
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    ) ?? HTTPURLResponse()
  }

  private static func transmissionSuccessResponse(for request: URLRequest) -> (Data, URLResponse) {
    let url = request.url ?? URL(fileURLWithPath: "/")
    let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    if request.value(forHTTPHeaderField: "X-Transmission-Session-Id") == nil {
      return (
        Data(),
        Self.httpResponse(
          url: url,
          statusCode: 409,
          headers: ["X-Transmission-Session-Id": "tx-session-1"]
        )
      )
    }
    let json: String
    if bodyText.contains("session-stats") {
      json = """
        {"result":"success","arguments":{
          "activeTorrentCount":2,"downloadSpeed":0,"pausedTorrentCount":1,
          "torrentCount":3,"uploadSpeed":1024
        }}
        """
    } else {
      json = """
        {"result":"success","arguments":{
          "version":"4.0.6","rpc-version":17,"download-dir":"/downloads",
          "dht-enabled":false,"pex-enabled":false,"lpd-enabled":false
        }}
        """
    }
    return (
      Data(json.utf8),
      Self.httpResponse(
        url: url,
        statusCode: 200,
        headers: ["Content-Type": "application/json"]
      )
    )
  }

  private static func makeTransmissionSuccessTransport() -> ScriptedRPCTransport {
    ScriptedRPCTransport { request in
      Self.transmissionSuccessResponse(for: request)
    }
  }

  private static func makeQBittorrentSuccessTransport(
    cookieName: String = "QBT_SID_8080"
  ) -> ScriptedRPCTransport {
    ScriptedRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let path = url.path
      if path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          Self.httpResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "\(cookieName)=secretcookie123; Path=/; HttpOnly"]
          )
        )
      }
      if path.hasSuffix("/app/preferences") {
        let json = """
          {"save_path":"/downloads","dht":false,"pex":false,"lsd":false,
           "alt_dl_limit":0,"alt_up_limit":0,"dl_limit":0,"up_limit":0}
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.9.3".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/version") {
        return (Data("v4.6.7".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/transfer/info") {
        let json = """
          {"dl_info_speed":0,"up_info_speed":2048,"dl_info_data":0,"up_info_data":1024}
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/torrents/info") {
        let json = """
          [{"hash":"0123456789abcdef0123456789abcdef01234567","state":"uploading"}]
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/sync/maindata") {
        let json = """
          {"rid":1,"full_update":true,
           "server_state":{"dl_info_speed":0,"up_info_speed":2048,"use_alt_speed_limits":false},
           "torrents":{
             "0123456789abcdef0123456789abcdef01234567":{"state":"uploading"}
           }}
          """
        return (Data(json.utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      return (Data("{}".utf8), Self.httpResponse(url: url, statusCode: 200))
    }
  }

  @Test("Scope classification covers loopback, LAN, Tailscale, and remote reverse proxies")
  func testEndpointScopeClassification() {
    #expect(ServerEndpointScope.classify(host: "127.0.0.1") == .loopback)
    #expect(ServerEndpointScope.classify(host: "localhost") == .loopback)
    #expect(ServerEndpointScope.classify(host: "::1") == .loopback)
    #expect(ServerEndpointScope.classify(host: "192.168.1.50") == .localNetwork)
    #expect(ServerEndpointScope.classify(host: "10.0.0.12") == .localNetwork)
    #expect(ServerEndpointScope.classify(host: "172.16.4.2") == .localNetwork)
    #expect(ServerEndpointScope.classify(host: "nas.local") == .localNetwork)
    #expect(ServerEndpointScope.classify(host: "seedbox") == .localNetwork)
    #expect(ServerEndpointScope.classify(host: "100.101.102.103") == .tailscale)
    #expect(ServerEndpointScope.classify(host: "fd7a:115c:a1e0::1") == .tailscale)
    #expect(ServerEndpointScope.classify(host: "nas.tail12345.ts.net") == .tailscale)
    #expect(ServerEndpointScope.classify(host: "downloads.example.com") == .remote)
    #expect(
      ServerEndpointScope.classify(host: "https://downloads.example.com:8443/qbit") == .remote)
  }

  @Test("Draft normalization handles custom ports, base paths, pasted URLs, and rejects userinfo")
  func testDraftNormalizationAndValidation() throws {
    let qbitDraft = ServerEndpointDraft(
      name: "Proxy qB",
      engine: .qbittorrent,
      host: "https://downloads.example.com:8443/qbit",
      useHTTPS: false
    )
    let qbitProfile = try qbitDraft.buildProfile()
    #expect(qbitProfile.useHTTPS)
    #expect(qbitProfile.host == "downloads.example.com")
    #expect(qbitProfile.port == 8443)
    #expect(qbitProfile.rpcPath == "/qbit/api/v2")
    #expect(qbitProfile.rpcURL?.absoluteString == "https://downloads.example.com:8443/qbit/api/v2")

    let txDraft = ServerEndpointDraft(
      name: "Tailscale TR",
      engine: .transmission,
      host: "nas.tail123.ts.net",
      portText: "19091",
      basePath: "seedbox/transmission/rpc",
      useHTTPS: true
    )
    let txProfile = try txDraft.buildProfile()
    #expect(
      txProfile.rpcURL?.absoluteString
        == "https://nas.tail123.ts.net:19091/seedbox/transmission/rpc"
    )

    let embeddedDraft = ServerEndpointDraft(
      engine: .qbittorrent,
      host: "https://alice:topsecretpass99@downloads.example.com/qbit"
    )
    do {
      _ = try embeddedDraft.buildProfile()
      Issue.record("Expected embedded credentials validation error")
    } catch let error as ServerEndpointValidationError {
      #expect(error == .embeddedCredentialsNotAllowed)
      let description = error.errorDescription ?? ""
      #expect(!description.contains("topsecretpass99"))
      #expect(!description.contains("alice"))
    }
    #expect(embeddedDraft.redactedEndpointPreview == nil)

    var switchDraft = ServerEndpointDraft(engine: .transmission)
    switchDraft.applyEngineChange(.qbittorrent)
    #expect(switchDraft.portText == "8080")
    #expect(switchDraft.basePath == "/api/v2")

    let unsupported = ServerEndpointDraft(host: "ftp://nas.local/files")
    do {
      _ = try unsupported.buildProfile()
      Issue.record("Expected unsupportedScheme error")
    } catch let error as ServerEndpointValidationError {
      #expect(error == .unsupportedScheme("ftp"))
    }
  }

  @Test("Transmission keeps exact proxy routes while qBittorrent appends its API suffix")
  func testExactProxyRoutes() throws {
    for route in ["/", "/seed/rpc/", "/seed/rpc/?route=east"] {
      let url = "https://nas.example:8443" + route
      let manual = ServerEndpointDraft(
        host: "nas.example", portText: "8443", basePath: route, useHTTPS: true)
      let pasted = ServerEndpointDraft(host: url)
      for draft in [manual, pasted] {
        let profile = try draft.buildProfile()
        #expect(profile.rpcPath == route)
        #expect(profile.rpcURL?.absoluteString == url)
      }
    }
    let implicit = ServerEndpointDraft(host: "nas.example", basePath: "")
    #expect(try implicit.buildProfile().rpcPath == "/transmission/rpc")
    let proxy = ServerEndpointDraft(engine: .qbittorrent, host: "nas.example", basePath: "/seed/")
    #expect(try proxy.buildProfile().rpcPath == "/seed/api/v2")
  }

  @Test("Escaped proxy delimiters stay in the path for both RPC clients")
  func testEscapedProxyPath() async throws {
    let legacy = ServerProfile(name: "Legacy", host: "nas.example", rpcPath: "/literal%2F")
    let editor = ServerEndpointDraft(editing: legacy, hasStoredPassword: false)
    #expect(legacy.rpcURL?.absoluteString == "http://nas.example:9091/literal%252F")
    #expect(try editor.buildProfile().rpcURL == legacy.rpcURL)
    for engine in EngineKind.allCases {
      let route = "/east%3Fwest/one%2Ftwo"
      let prefix = "https://nas.example:8443"
      let manual = ServerEndpointDraft(
        engine: engine, host: "nas.example", portText: "8443", basePath: route, useHTTPS: true)
      let pasted = ServerEndpointDraft(engine: engine, host: prefix + route)
      let expected = prefix + route + (engine == .qbittorrent ? "/api/v2" : "")
      for draft in [manual, pasted] {
        let profile = try draft.buildProfile()
        #expect(profile.rpcURL?.absoluteString == expected)
        let data = try JSONEncoder().encode(profile)
        let reloaded = try JSONDecoder().decode(ServerProfile.self, from: data)
        #expect(reloaded.rpcURL?.absoluteString == expected)
        let transport =
          engine == .transmission
          ? Self.makeTransmissionSuccessTransport() : Self.makeQBittorrentSuccessTransport()
        let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-path")
        defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
        let controller = SingleServerProfileController(
          store: PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore()),
          transportFactory: { _ in transport })
        _ = try await controller.testConnection(profile: profile).get()
        #expect(transport.requestURLs.allSatisfy { $0.absoluteString.hasPrefix(expected) })
      }
    }
  }

  @Test("Transmission and qBittorrent save, separate Keychain secrets, and persist on relaunch")
  func testBothBackendsPersistAndRelaunch() async throws {
    for engine in EngineKind.allCases {
      let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(
        scope: "issue335-persist-\(engine.rawValue)"
      )
      defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let credentials = InMemoryCredentialStore()
      let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
      let transport: ScriptedRPCTransport =
        engine == .transmission
        ? Self.makeTransmissionSuccessTransport()
        : Self.makeQBittorrentSuccessTransport()

      let controller = SingleServerProfileController(
        store: store,
        transportFactory: { _ in transport },
        localNetworkProber: StubLocalNetworkProber(status: .allowed)
      )

      guard case .empty = controller.loadSavedServer() else {
        Issue.record("Expected empty state before first server is added")
        return
      }

      let secretPassword = "ultra-secret-\(engine.rawValue)-pw"
      let draft = ServerEndpointDraft(
        name: "My \(engine.displayName)",
        engine: engine,
        host: engine == .transmission ? "192.168.1.50" : "downloads.example.com",
        portText: engine == .transmission ? "9091" : "8443",
        basePath: engine == .transmission ? "/seedbox/transmission/rpc" : "/qbit",
        useHTTPS: engine == .qbittorrent,
        username: "admin",
        password: secretPassword
      )

      let saveResult = await controller.saveServer(draft: draft, mode: .add, verifyConnection: true)
      guard case .success(let saved) = saveResult else {
        Issue.record("Expected saveServer success for \(engine.rawValue), got \(saveResult)")
        return
      }
      #expect(saved.summary?.isPTSafe == true)
      #expect(saved.state.hasStoredPassword)

      // Verify metadata in UserDefaults never stores the password.
      let rawData = try #require(defaults.data(forKey: AppPersistenceKeys.profiles))
      let rawJSON = try #require(String(data: rawData, encoding: .utf8))
      let metadata = try JSONDecoder().decode([ServerProfile].self, from: rawData)
      #expect(metadata.first?.username == draft.username)
      #expect(!rawJSON.contains(secretPassword))
      #expect(credentials.snapshot()[saved.state.profile.id] == secretPassword)

      // Verify custom reverse-proxy base paths were actually used.
      let expectedSuffix =
        engine == .transmission ? "/seedbox/transmission/rpc" : "/qbit/api/v2/auth/login"
      #expect(transport.requestURLs.contains { $0.path == expectedSuffix })

      // Simulate relaunch with a brand new controller sharing only UserDefaults + Keychain.
      let relaunchedController = SingleServerProfileController(
        store: PurePTStore(userDefaults: defaults, credentialStore: credentials),
        transportFactory: { _ in transport },
        localNetworkProber: StubLocalNetworkProber(status: .allowed)
      )
      guard case .loaded(let reloaded) = relaunchedController.loadSavedServer() else {
        Issue.record("Expected saved server to reload after relaunch")
        return
      }
      #expect(reloaded.profile.id == saved.state.profile.id)
      #expect(reloaded.profile.password == secretPassword)
      #expect(reloaded.hasStoredPassword)

      let retest = await relaunchedController.testConnection(profile: reloaded.profile)
      guard case .success(let retestSummary) = retest else {
        Issue.record("Expected connectivity test after relaunch to succeed")
        return
      }
      #expect(retestSummary.engine == engine)
      #expect(retestSummary.isPTSafe)
    }
  }

  @Test("HTTP 403 recovery guidance is specific to the selected backend")
  func testForbiddenDiagnosis() {
    for engine in EngineKind.allCases {
      let profile = ServerProfile(name: "NAS", host: "nas.local", engine: engine)
      for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
        let diagnosis = L10n.withLanguageMode(mode) {
          ServerConnectionErrorClassifier.classify(
            error: TransmissionRPCError.forbidden, rawTransportError: nil, profile: profile)
        }
        #expect(diagnosis.kind == .accessForbidden)
        #expect(diagnosis.message.contains(engine.displayName))
        #expect(diagnosis.message.contains("403"))
        #expect(diagnosis.actions.contains(.retry))
        let guidance = ([diagnosis.detail] + diagnosis.recoverySteps).joined(separator: " ")
        switch engine {
        case .qbittorrent:
          #expect(guidance.contains("WebUI"))
          #expect(!guidance.contains("Transmission"))
          #expect(!guidance.contains("rpc-whitelist"))
        case .transmission:
          #expect(guidance.contains("rpc-whitelist"))
        }
      }
    }
  }

  @Test("Diagnoses local network denial, invalid creds, TLS failure, timeout, and unreachable host")
  func testErrorClassificationsForBothBackends() async throws {
    let profileTX = ServerProfile(
      name: "LAN TR",
      host: "192.168.1.40",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "admin",
      password: "super-secret-password",
      engine: .transmission
    )
    let profileQB = ServerProfile(
      name: "LAN qB",
      host: "192.168.1.41",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: true,
      username: "admin",
      password: "super-secret-password",
      engine: .qbittorrent
    )

    for profile in [profileTX, profileQB] {
      let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(
        scope: "issue335-diag-\(profile.engine.rawValue)"
      )
      defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let store = PurePTStore(
        userDefaults: defaults,
        credentialStore: InMemoryCredentialStore()
      )
      let prober = StubLocalNetworkProber(status: .allowed)
      let transport = ScriptedRPCTransport { _ in
        throw URLError(.cannotConnectToHost)
      }
      let controller = SingleServerProfileController(
        store: store,
        transportFactory: { _ in transport },
        localNetworkProber: prober
      )

      // 1. Denied local network permission via prober.
      prober.setStatus(.denied)
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(diagnosis.kind == .localNetworkPermissionDenied)
        #expect(diagnosis.actions.contains(.openSystemSettings))
        #expect(diagnosis.actions.contains(.retry))
      } else {
        Issue.record("Expected localNetworkPermissionDenied for \(profile.engine)")
      }

      // 2. Denied local network permission via underlying NWPath error info.
      prober.setStatus(.unknown)
      transport.setHandler { _ in
        throw NSError(
          domain: NSURLErrorDomain,
          code: NSURLErrorCannotConnectToHost,
          userInfo: ["_NSURLErrorNWPathKey": "unsatisfied (Local network prohibited)"]
        )
      }
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(diagnosis.kind == .localNetworkPermissionDenied)
        #expect(diagnosis.actions.contains(.openSystemSettings))
      } else {
        Issue.record("Expected localNetworkPermissionDenied from NWPath for \(profile.engine)")
      }

      // 3. Unreachable host (permission allowed).
      prober.setStatus(.allowed)
      transport.setHandler { _ in throw URLError(.cannotConnectToHost) }
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(diagnosis.kind == .unreachableHost)
        #expect(diagnosis.actions.contains(.retry))
      } else {
        Issue.record("Expected unreachableHost for \(profile.engine)")
      }

      // 4. Invalid credentials (HTTP 401 on Transmission, "Fails." on qBittorrent).
      transport.setHandler { request in
        let url = request.url ?? URL(fileURLWithPath: "/")
        if profile.engine == .transmission {
          return (Data(), Self.httpResponse(url: url, statusCode: 401))
        }
        return (Data("Fails.".utf8), Self.httpResponse(url: url, statusCode: 200))
      }
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(diagnosis.kind == .invalidCredentials)
        #expect(diagnosis.actions.contains(.editCredentials))
        #expect(diagnosis.actions.contains(.retry))
      } else {
        Issue.record("Expected invalidCredentials for \(profile.engine)")
      }

      // 5. Certificate failure keeps TLS validation note explicit.
      transport.setHandler { _ in throw URLError(.serverCertificateUntrusted) }
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(diagnosis.kind == .certificateFailure)
        #expect(diagnosis.certificateValidationNote != nil)
        #expect(diagnosis.actions.contains(.retry))
      } else {
        Issue.record("Expected certificateFailure for \(profile.engine)")
      }

      // 6. Timeout.
      transport.setHandler { _ in throw URLError(.timedOut) }
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(diagnosis.kind == .timeout)
        #expect(diagnosis.actions.contains(.retry))
      } else {
        Issue.record("Expected timeout for \(profile.engine)")
      }

      // 7. Redaction strips passkeys, cookies, and verbatim server password.
      transport.setHandler { _ in
        throw NSError(
          domain: NSURLErrorDomain,
          code: NSURLErrorUnknown,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Failed https://tracker.example/announce?passkey=mysecretpass "
              + "Cookie: QBT_SID_8080=leakedsid123 pw=super-secret-password"
          ]
        )
      }
      if case .failure(let diagnosis) = await controller.testConnection(profile: profile) {
        #expect(!diagnosis.detail.contains("mysecretpass"))
        #expect(!diagnosis.detail.contains("leakedsid123"))
        #expect(!diagnosis.detail.contains("super-secret-password"))
        #expect(diagnosis.detail.contains("REDACTED"))
      } else {
        Issue.record("Expected redacted failure for \(profile.engine)")
      }
    }
  }

  @Test("Failed edit preserves working profile, replace and remove delete only target Keychain")
  func testFailedEditReplaceAndScopedCleanup() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-lifecycle")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let unrelatedID = UUID()
    let credentials = InMemoryCredentialStore(initialPasswords: [unrelatedID: "keep-me-safe"])
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let transport = Self.makeTransmissionSuccessTransport()
    let controller = SingleServerProfileController(
      store: store,
      transportFactory: { _ in transport },
      localNetworkProber: StubLocalNetworkProber(status: .allowed)
    )

    // Save working Transmission server.
    let initialDraft = ServerEndpointDraft(
      name: "Home TR",
      engine: .transmission,
      host: "192.168.1.10",
      portText: "9091",
      basePath: "/transmission/rpc",
      username: "alice",
      password: "working-password"
    )
    guard
      case .success(let initialSaved) = await controller.saveServer(
        draft: initialDraft,
        mode: .add
      )
    else {
      Issue.record("Expected initial save to succeed")
      return
    }
    let originalID = initialSaved.state.profile.id

    // Failed edit (connectivity failure) must leave profile & Keychain untouched.
    transport.setHandler { _ in throw URLError(.cannotConnectToHost) }
    var badEdit = ServerEndpointDraft(editing: initialSaved.state.profile, hasStoredPassword: true)
    badEdit.name = "Broken Edit"
    badEdit.host = "192.168.1.99"
    badEdit.credentialMode = .replace
    badEdit.password = "new-bad-password"
    guard
      case .failure(.connectionFailed(let editDiag)) = await controller.saveServer(
        draft: badEdit,
        mode: .edit(existingID: originalID),
        existingProfile: initialSaved.state.profile
      )
    else {
      Issue.record("Expected failed edit due to unreachable host")
      return
    }
    #expect(editDiag.kind == .unreachableHost)
    guard case .loaded(let stillWorking) = controller.loadSavedServer() else {
      Issue.record("Expected original server to remain loaded after failed edit")
      return
    }
    #expect(stillWorking.profile.id == originalID)
    #expect(stillWorking.profile.name == "Home TR")
    #expect(stillWorking.profile.host == "192.168.1.10")
    #expect(credentials.snapshot()[originalID] == "working-password")

    // Failed edit (Keychain save error) must leave metadata & Keychain untouched.
    transport.setHandler { request in
      Self.transmissionSuccessResponse(for: request)
    }
    credentials.setForcedSaveError(
      NSError(domain: "KeychainTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "locked"])
    )
    var keychainFailEdit = ServerEndpointDraft(
      editing: stillWorking.profile,
      hasStoredPassword: true
    )
    keychainFailEdit.name = "Renamed"
    keychainFailEdit.credentialMode = .replace
    keychainFailEdit.password = "updated-secret"
    guard
      case .failure(.persistenceFailed) = await controller.saveServer(
        draft: keychainFailEdit,
        mode: .edit(existingID: originalID),
        existingProfile: stillWorking.profile
      )
    else {
      Issue.record("Expected persistenceFailed when Keychain write fails")
      return
    }
    credentials.setForcedSaveError(nil)
    guard case .loaded(let afterKeychainFail) = controller.loadSavedServer() else {
      Issue.record("Expected original server intact after Keychain save failure")
      return
    }
    #expect(afterKeychainFail.profile.name == "Home TR")
    #expect(credentials.snapshot()[originalID] == "working-password")

    // Successful edit keeping existing password preserves Keychain secret.
    var keepEdit = ServerEndpointDraft(editing: stillWorking.profile, hasStoredPassword: true)
    keepEdit.name = "Home TR Updated"
    keepEdit.credentialMode = .keepExisting
    guard
      case .success(let edited) = await controller.saveServer(
        draft: keepEdit,
        mode: .edit(existingID: originalID),
        existingProfile: stillWorking.profile
      )
    else {
      Issue.record("Expected edit keeping password to succeed")
      return
    }
    #expect(edited.state.profile.id == originalID)
    #expect(edited.state.profile.name == "Home TR Updated")
    #expect(credentials.snapshot()[originalID] == "working-password")

    // Replace server with qBittorrent deletes old credential and preserves unrelatedID.
    let qbTransport = Self.makeQBittorrentSuccessTransport()
    let qbController = SingleServerProfileController(
      store: store,
      transportFactory: { _ in qbTransport },
      localNetworkProber: StubLocalNetworkProber(status: .allowed)
    )
    let replaceDraft = ServerEndpointDraft(
      name: "Seedbox qB",
      engine: .qbittorrent,
      host: "seedbox.tail123.ts.net",
      portText: "8080",
      basePath: "/api/v2",
      username: "qbadmin",
      password: "qb-password"
    )
    guard
      case .success(let replaced) = await qbController.saveServer(
        draft: replaceDraft,
        mode: .replace(existingID: originalID),
        existingProfile: edited.state.profile
      )
    else {
      Issue.record("Expected replace server to succeed")
      return
    }
    let replacedID = replaced.state.profile.id
    #expect(replacedID != originalID)
    #expect(credentials.snapshot()[originalID] == nil)
    #expect(credentials.snapshot()[replacedID] == "qb-password")
    #expect(credentials.snapshot()[unrelatedID] == "keep-me-safe")

    // Failed Keychain delete during removal keeps metadata intact for retry.
    credentials.setForcedDeleteError(
      NSError(domain: "KeychainTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "busy"])
    )
    do {
      try qbController.removeServer(id: replacedID)
      Issue.record("Expected removeServer to throw when Keychain delete fails")
    } catch let storeError as PurePTStoreError {
      if case .credentialDeleteFailed = storeError {
        // Expected.
      } else {
        Issue.record("Unexpected storeError: \(storeError)")
      }
    }
    credentials.setForcedDeleteError(nil)
    guard case .loaded(let stillPresent) = qbController.loadSavedServer() else {
      Issue.record("Expected profile metadata to stay intact after failed Keychain delete")
      return
    }
    #expect(stillPresent.profile.id == replacedID)

    // Confirmed removal deletes only replacedID's credential and returns store to empty.
    try qbController.removeServer(id: replacedID)
    guard case .empty = qbController.loadSavedServer() else {
      Issue.record("Expected empty state after removing the only server")
      return
    }
    #expect(defaults.data(forKey: AppPersistenceKeys.profiles) == nil)
    #expect(defaults.string(forKey: AppPersistenceKeys.selectedProfileID) == nil)
    #expect(credentials.snapshot()[replacedID] == nil)
    #expect(credentials.snapshot()[unrelatedID] == "keep-me-safe")
  }

  @Test("Round 1 review regressions: concurrent errors, invalid port, cancel probe, paste URL")
  func testReviewRound1Regressions() async throws {
    // 1. Concurrent qBittorrent getSession failure + sibling cancellation preserves real error
    // even under a non-English locale where English substring heuristics do not match.
    let qbProfile = ServerProfile(
      name: "TLS qB",
      host: "192.168.1.41",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: true,
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let concurrentTransport = ScriptedRPCTransport { request in
      let path = request.url?.path ?? ""
      if path.hasSuffix("/app/preferences") {
        throw URLError(.serverCertificateUntrusted)
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        throw URLError(.cancelled)
      }
      return (
        Data("{}".utf8),
        Self.httpResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200)
      )
    }
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-r1")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let controller = SingleServerProfileController(
      store: PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore()),
      transportFactory: { _ in concurrentTransport },
      localNetworkProber: StubLocalNetworkProber(status: .allowed)
    )
    let diagnosisResult = await L10n.withLanguageMode(.spanish) {
      await controller.testConnection(profile: qbProfile)
    }
    guard case .failure(let tlsDiag) = diagnosisResult else {
      Issue.record("Expected TLS failure diagnosis under Spanish locale")
      return
    }
    #expect(tlsDiag.kind == .certificateFailure)

    // 2. Out-of-range ports return .unknown instead of probing port 0.
    let liveProber = SystemLocalNetworkPermissionProber(timeoutNanoseconds: UInt64.max)
    #expect(await liveProber.checkLocalNetworkAccess(host: "192.168.1.10", port: 0) == .unknown)
    #expect(
      await liveProber.checkLocalNetworkAccess(host: "192.168.1.10", port: 70_000) == .unknown)

    // 3. Cancellation errors must not trigger local network probing.
    #expect(
      !ServerConnectionErrorClassifier.shouldProbeLocalNetwork(
        for: CancellationError(),
        rawTransportError: nil,
        profile: qbProfile
      )
    )
    #expect(
      !ServerConnectionErrorClassifier.shouldProbeLocalNetwork(
        for: TransmissionRPCError.networkError("cancelled"),
        rawTransportError: URLError(.cancelled),
        profile: qbProfile
      )
    )

    // 4. Ingesting a pasted full URL unpacks visible fields so later Port/HTTPS edits stick.
    var pastedDraft = ServerEndpointDraft(
      engine: .qbittorrent,
      host: "https://downloads.example.com:8443/qbit"
    )
    let didIngest = pastedDraft.ingestPastedURLIfNeeded()
    #expect(didIngest)
    #expect(pastedDraft.host == "downloads.example.com")
    #expect(pastedDraft.portText == "8443")
    #expect(pastedDraft.useHTTPS)
    #expect(pastedDraft.basePath == "/qbit")
    pastedDraft.portText = "9443"
    pastedDraft.useHTTPS = false
    let editedProfile = try pastedDraft.buildProfile()
    #expect(editedProfile.port == 9443)
    #expect(!editedProfile.useHTTPS)
    #expect(editedProfile.rpcPath == "/qbit/api/v2")
  }

  @Test("A stale server editor cannot create duplicates or undo a removal")
  func testStaleServerSaves() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-stale")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(
      store: store, transportFactory: { _ in Self.makeTransmissionSuccessTransport() })
    let draft = ServerEndpointDraft(host: "nas.local", password: "original")
    let original = try await controller.saveServer(draft: draft, mode: .add).get().state.profile
    let second = ServerEndpointDraft(host: "other.local", password: "other")
    if case .success = await controller.saveServer(draft: second, mode: .add) {
      Issue.record("A second Add sheet must not append another profile")
    }
    #expect(try store.loadPersistedProfilesWithCredentials().profiles == [original])
    #expect(credentials.snapshot() == [original.id: "original"])

    let edit = ServerEndpointDraft(editing: original, hasStoredPassword: true)
    let transport = ScriptedRPCTransport { request in
      // Remove the server after the edit has resolved its password but before it commits.
      if store.hasStoredProfile(id: original.id) {
        try controller.removeServer(id: original.id)
      }
      return Self.transmissionSuccessResponse(for: request)
    }
    let otherWindow = SingleServerProfileController(
      store: store, transportFactory: { _ in transport })
    let result = await otherWindow.saveServer(
      draft: edit, mode: .edit(existingID: original.id), existingProfile: original)
    guard case .failure(.persistenceFailed) = result else {
      Issue.record("An in-flight edit did not reject the removed profile")
      return
    }
    #expect(!transport.requestURLs.isEmpty)
    #expect(controller.loadSavedServer() == .empty)
    let replacement = await controller.saveServer(
      draft: second, mode: .replace(existingID: original.id), existingProfile: original)
    guard case .failure(.persistenceFailed) = replacement else {
      Issue.record("A stale replacement did not reject the removed profile")
      return
    }
    #expect(controller.loadSavedServer() == .empty)
    #expect(credentials.snapshot().isEmpty)
  }

  @Test("Pasted proxy routes supersede previous paths and reject embedded secrets")
  func testProxyRouteChangesAndCredentials() throws {
    for engine in EngineKind.allCases {
      var draft = ServerEndpointDraft(
        engine: engine, host: "https://new.example:8443/new?route=east", basePath: "/old")
      let ingested = draft.ingestPastedURLIfNeeded()
      #expect(ingested)
      let profile = try draft.buildProfile()
      let path = engine == .qbittorrent ? "/new/api/v2" : "/new"
      #expect(profile.rpcPath == path + "?route=east")
      for route in [
        "/rpc?token=hidden", "/rpc?%70asskey=hidden", "/token/hidden/rpc",
        "/rpc?signature=hidden", "/rpc?X-Amz-Signature=hidden",
        "/signature/hidden/rpc", "/Signature/hidden/rpc", "/%73ignature/hidden/rpc",
        "/signature/hidden/api/v2", "/signature/api/v2?signature=hidden",
      ] {
        let manuallyEntered = ServerEndpointDraft(
          engine: engine, host: "nas.local", basePath: route)
        let pasted = ServerEndpointDraft(engine: engine, host: "https://nas.local" + route)
        for value in [manuallyEntered, pasted] {
          #expect(throws: ServerEndpointValidationError.embeddedCredentialsNotAllowed) {
            try value.buildProfile()
          }
          #expect(value.redactedEndpointPreview == nil)
        }
      }
    }
  }

  @Test("Signature values are redacted in URLs and rejected before either client can save them")
  func testSignaturePathRedaction() throws {
    for path in ["/signature/hidden/api/v2", "/Signature/hidden/rpc", "/%73ignature/hidden/rpc"] {
      let url = "https://nas.example" + path
      #expect(!SensitiveTextRedactor.redactSensitiveText(url).contains("hidden"))
      for engine in EngineKind.allCases {
        let profile = ServerProfile(
          name: "Legacy", host: "nas.example", rpcPath: path, engine: engine)
        let saved = SavedServerState(profile: profile, hasStoredPassword: false)
        #expect(!saved.redactedEndpoint.contains("hidden"))
      }
    }
    for route in ["/signature", "/signature/api/v2", "/signature/api/v2/"] {
      let proxy = ServerEndpointDraft(engine: .qbittorrent, host: "nas.example", basePath: route)
      #expect(try proxy.buildProfile().rpcPath == "/signature/api/v2")
      #expect(proxy.redactedEndpointPreview == "http://nas.example:8080/signature/api/v2")
    }

    // Only a terminal qBittorrent API suffix is structural.
    for engine in EngineKind.allCases {
      let path = engine == .transmission ? "/signature/api/v2" : "/signature/api/v2/rpc"
      #expect(throws: ServerEndpointValidationError.embeddedCredentialsNotAllowed) {
        try ServerEndpointDraft.normalizedRPCPath(path, engine: engine)
      }
    }
  }

  @Test("A qBittorrent proxy named signature survives save, reload, and a name-only edit")
  func testSignatureProxyEdit() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-signature")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let transport = Self.makeQBittorrentSuccessTransport()
    let controller = SingleServerProfileController(
      store: store, transportFactory: { _ in transport })
    let draft = ServerEndpointDraft(
      engine: .qbittorrent, host: "https://nas.example:8443/signature/?route=east",
      username: "admin", password: "stored-password")
    let path = "/signature/api/v2?route=east"
    let endpoint = "https://nas.example:8443" + path
    #expect(draft.redactedEndpointPreview == endpoint)
    let added = try await controller.saveServer(draft: draft, mode: .add).get()
    #expect(added.state.profile.rpcPath == path)
    #expect(added.summary?.redactedEndpoint == endpoint)
    guard case .loaded(let saved) = controller.loadSavedServer() else {
      Issue.record("Expected to reload the saved proxy")
      return
    }
    #expect(saved.redactedEndpoint == endpoint)
    var edit = ServerEndpointDraft(
      editing: saved.profile, hasStoredPassword: saved.hasStoredPassword)
    edit.name = "Renamed"
    #expect(edit.redactedEndpointPreview == endpoint)
    let edited = try await controller.saveServer(
      draft: edit, mode: .edit(existingID: saved.profile.id), existingProfile: saved.profile
    ).get()
    #expect(edited.state.profile.id == added.state.profile.id)
    #expect(edited.state.profile.name == "Renamed")
    #expect(edited.state.profile.rpcPath == path)
    #expect(edited.state.profile.password == "stored-password")
    #expect(transport.requestURLs.contains { $0.path == "/signature/api/v2/auth/login" })
    #expect(controller.loadSavedServer() == .loaded(edited.state))
  }

  @Test("A password added during verification wins over stale edits and replacements")
  func testPasswordlessSnapshotChangedDuringSave() async throws {
    for passSnapshot in [true, false] {
      for replacing in [true, false] {
        let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-race")
        defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
        let credentials = InMemoryCredentialStore()
        let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
        let original = ServerProfile(name: "Original", host: "nas.local")
        try store.upsertProfile(original, credentialUpdate: .set)
        store.setSelectedProfileID(original.id)
        let transport = ScriptedRPCTransport { request in
          if try !store.hasStoredCredential(for: original.id) {
            var updated = original
            updated.password = "added-while-testing"
            try store.upsertProfile(updated, credentialUpdate: .set)
          }
          return Self.transmissionSuccessResponse(for: request)
        }
        let controller = SingleServerProfileController(
          store: store, transportFactory: { _ in transport })
        var draft = ServerEndpointDraft(editing: original, hasStoredPassword: false)
        draft.name = "Stale"
        let result = await controller.saveServer(
          draft: draft,
          mode: replacing ? .replace(existingID: original.id) : .edit(existingID: original.id),
          existingProfile: passSnapshot ? original : nil)
        #expect(!transport.requestURLs.isEmpty)
        if case .success = result { Issue.record("Stale save overwrote a newer password") }
        #expect(store.selectedProfileID() == original.id)
        #expect(try store.resolveActiveProfile().name == original.name)
        #expect(credentials.snapshot() == [original.id: "added-while-testing"])
      }
    }
  }

  @Test("Keep does not rewrite the password and failed edits preserve the current Keychain item")
  func testEditDoesNotResetKeychainItem() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-acl")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let original = ServerProfile(name: "A", host: "a.local", password: "original")
    let backing = InMemoryCredentialStore(initialPasswords: [original.id: original.password])
    let operations = KeychainOperations(
      copyMatching: { query, result in
        guard let id = Self.accountID(query), let value = try? backing.loadPassword(for: id) else {
          return errSecItemNotFound
        }
        result?.pointee = Data(value.utf8) as CFData
        return errSecSuccess
      },
      update: { query, attributes in
        guard let id = Self.accountID(query) else { return errSecParam }
        if id == original.id { return errSecAuthFailed }
        guard let data = (attributes as NSDictionary)[kSecValueData] as? Data else {
          return errSecParam
        }
        try? backing.savePassword(String(decoding: data, as: UTF8.self), for: id)
        return errSecSuccess
      },
      add: { _, _ in errSecIO },
      delete: { query in
        guard let id = Self.accountID(query) else { return errSecParam }
        try? backing.deletePassword(for: id)
        return errSecSuccess
      })
    let credentials = KeychainCredentialStore(accessGroup: nil, operations: operations)
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    try store.saveProfiles([original])
    let controller = SingleServerProfileController(store: store)
    var draft = ServerEndpointDraft(editing: original, hasStoredPassword: true)
    draft.host = "b.local"
    draft.credentialMode = .replace
    draft.password = "new"
    let mode = SingleServerSaveMode.edit(existingID: original.id)
    let result = await controller.saveServer(
      draft: draft, mode: mode, existingProfile: original, verifyConnection: false)
    guard case .failure(.persistenceFailed) = result else {
      Issue.record("A refused Keychain update should fail the edit")
      return
    }
    #expect(try store.resolveActiveProfile() == original)
    #expect(backing.snapshot() == [original.id: original.password])
    draft.credentialMode = .keepExisting
    let kept = try await controller.saveServer(
      draft: draft, mode: mode, existingProfile: original, verifyConnection: false
    ).get()
    #expect(kept.state.profile.host == draft.host)
    #expect(kept.state.profile.password == original.password)
  }

  private static func accountID(_ query: CFDictionary) -> UUID? {
    guard let raw = (query as NSDictionary)[kSecAttrAccount] as? String else { return nil }
    return UUID(uuidString: raw)
  }

  @Test("Relaunch restores consistent server and credential state at each Keychain boundary")
  func testInterruptedReplacement() async throws {
    final class RecordingCredentials: CredentialStoring, @unchecked Sendable {
      struct Snapshot {
        let metadata: [String: Any]
        let passwords: [UUID: String]
      }

      private let lock = NSLock()
      private let defaults: UserDefaults
      private let storage: InMemoryCredentialStore
      private var history: [Snapshot] = []
      var snapshots: [Snapshot] { lock.withLock { history } }

      init(_ defaults: UserDefaults, original: ServerProfile) {
        self.defaults = defaults
        storage = InMemoryCredentialStore(initialPasswords: [original.id: original.password])
      }

      private func capture() {
        let snapshot = Snapshot(
          metadata: defaults.dictionaryRepresentation(), passwords: storage.snapshot())
        lock.withLock { history.append(snapshot) }
      }

      func loadPassword(for profileID: UUID) throws -> String? {
        try storage.loadPassword(for: profileID)
      }

      func savePassword(_ password: String, for profileID: UUID) throws {
        try storage.savePassword(password, for: profileID)
        capture()
      }

      func deletePassword(for profileID: UUID) throws {
        capture()
        try storage.deletePassword(for: profileID)
        capture()
      }
    }

    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-first-last")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let unavailable = InMemoryCredentialStore()
    unavailable.setForcedSaveError(URLError(.cannotWriteToFile))
    unavailable.setForcedDeleteError(URLError(.cannotWriteToFile))
    let failedAdd = SingleServerProfileController(
      store: PurePTStore(userDefaults: defaults, credentialStore: unavailable))
    let failure = await failedAdd.saveServer(
      draft: ServerEndpointDraft(host: "nas.local", password: "first"),
      mode: .add, verifyConnection: false)
    guard case .failure(.persistenceFailed) = failure else {
      Issue.record("The unavailable Keychain must prevent saving")
      return
    }
    #expect(failedAdd.loadSavedServer() == .empty)

    let unrelated = ServerProfile(name: "Other", password: "unrelated")
    let credentials = RecordingCredentials(defaults, original: unrelated)
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(store: store)
    let added = try await controller.saveServer(
      draft: ServerEndpointDraft(host: "nas.local", password: "first"),
      mode: .add, verifyConnection: false
    ).get().state
    let firstWrite = try #require(credentials.snapshots.last)
    try controller.removeServer(id: added.profile.id)
    let lastDelete = try #require(credentials.snapshots.last)
    for snapshot in [firstWrite, lastDelete] {
      defaults.setPersistentDomain(snapshot.metadata, forName: suiteName)
      let keychain = InMemoryCredentialStore(initialPasswords: snapshot.passwords)
      let restored = SingleServerProfileController(
        store: PurePTStore(userDefaults: defaults, credentialStore: keychain))
      #expect(restored.loadSavedServer() == .empty)
      #expect(keychain.snapshot() == [unrelated.id: unrelated.password])
      #expect(restored.loadSavedServer() == .empty)
    }

    for editing in [false, true] {
      for newPassword in ["replacement-password", ""] {
        let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-swap")
        defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
        let original = ServerProfile(name: "A", host: "a.local", password: "original-password")
        let credentials = RecordingCredentials(defaults, original: original)
        let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
        try store.saveProfiles([original])
        store.setSelectedProfileID(original.id)
        let controller = SingleServerProfileController(store: store)
        let saved = try await controller.saveServer(
          draft: ServerEndpointDraft(name: "B", host: "b.local", password: newPassword),
          mode: editing ? .edit(existingID: original.id) : .replace(existingID: original.id),
          existingProfile: original, verifyConnection: false
        ).get()
        let replacement = saved.state.profile
        if editing {
          #expect(replacement.id == original.id)
          #expect(!credentials.snapshots.isEmpty)
        } else {
          #expect(credentials.snapshots.count == (newPassword.isEmpty ? 2 : 3))
        }
        for snapshot in credentials.snapshots {
          defaults.setPersistentDomain(snapshot.metadata, forName: suiteName)
          let keychain = InMemoryCredentialStore(initialPasswords: snapshot.passwords)
          let restoredStore = PurePTStore(userDefaults: defaults, credentialStore: keychain)
          let restored = SingleServerProfileController(store: restoredStore)
          guard case .loaded(let state) = restored.loadSavedServer() else {
            Issue.record("Interrupted replacement must leave one usable server")
            continue
          }
          let expected = state.profile.name == original.name ? original : replacement
          #expect(state.profile == expected)
          #expect(restoredStore.selectedProfileID() == expected.id)
          let expectedPasswords = expected.password.isEmpty ? [:] : [expected.id: expected.password]
          #expect(keychain.snapshot() == expectedPasswords)
          #expect(restored.loadSavedServer() == .loaded(state))
          #expect(try restoredStore.loadPersistedProfilesWithCredentials().profiles == [expected])
        }
      }
    }
  }

  @Test("Replace server handles Keychain delete failure with rollback success and rollback failure")
  func testReplaceRollbackHandling() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue335-rollback")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    final class SelectiveDeleteCredentialStore: CredentialStoring, @unchecked Sendable {
      private let lock = NSLock()
      private var storage: [UUID: String] = [:]
      var failDeleteIDs: Set<UUID> = []
      var failAllDeletes = false

      func loadPassword(for profileID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[profileID]
      }

      func savePassword(_ password: String, for profileID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        if password.isEmpty {
          storage.removeValue(forKey: profileID)
        } else {
          storage[profileID] = password
        }
      }

      func deletePassword(for profileID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        if failAllDeletes || failDeleteIDs.contains(profileID) {
          throw NSError(
            domain: "KeychainTest",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "delete locked"]
          )
        }
        storage.removeValue(forKey: profileID)
      }

      func snapshot() -> [UUID: String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
      }
    }

    let credentials = SelectiveDeleteCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(
      store: store,
      transportFactory: { _ in Self.makeTransmissionSuccessTransport() },
      localNetworkProber: StubLocalNetworkProber(status: .allowed)
    )

    let initialDraft = ServerEndpointDraft(
      name: "Original",
      engine: .transmission,
      host: "192.168.1.10",
      password: "orig-password"
    )
    guard
      case .success(let original) = await controller.saveServer(
        draft: initialDraft,
        mode: .add
      )
    else {
      Issue.record("Expected initial save success")
      return
    }
    let originalID = original.state.profile.id

    // Case A: Deleting old profile fails, rollback of candidate succeeds.
    credentials.failDeleteIDs = [originalID]
    let replaceDraft = ServerEndpointDraft(
      name: "Replacement",
      engine: .transmission,
      host: "192.168.1.20",
      password: "new-password"
    )
    guard
      case .failure(.persistenceFailed(let detailA)) = await controller.saveServer(
        draft: replaceDraft,
        mode: .replace(existingID: originalID),
        existingProfile: original.state.profile
      )
    else {
      Issue.record("Expected persistenceFailed when deleting original credential fails")
      return
    }
    #expect(!detailA.contains("Rollback also failed"))
    #expect(credentials.snapshot().count == 1)
    #expect(credentials.snapshot()[originalID] == "orig-password")

    // Case B: Store-wide Keychain delete failure causes rollback to fail too -> surfaces warning.
    credentials.failAllDeletes = true
    guard
      case .failure(.persistenceFailed(let detailB)) = await controller.saveServer(
        draft: replaceDraft,
        mode: .replace(existingID: originalID),
        existingProfile: original.state.profile
      )
    else {
      Issue.record("Expected persistenceFailed when both delete and rollback fail")
      return
    }
    #expect(detailB.contains("Rollback also failed"))
    #expect(!detailB.contains("new-password"))
    #expect(store.selectedProfileID() == originalID)
    guard case .loaded(let afterFailedRollback) = controller.loadSavedServer() else {
      Issue.record("Expected original profile to remain active after failed rollback")
      return
    }
    #expect(afterFailedRollback.profile.id == originalID)
    #expect(try store.loadPersistedProfilesWithCredentials().profiles.count == 1)

    credentials.failAllDeletes = false
    credentials.failDeleteIDs = []
    try controller.removeServer(id: originalID)
    #expect(controller.loadSavedServer() == .empty)
    #expect(credentials.snapshot().isEmpty)
  }
}
