import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
private final class SpyClipboardWriter: ClipboardWriting {
  var copiedTexts: [String] = []
  var shouldSucceed: Bool = true

  func copy(_ text: String) -> Bool {
    copiedTexts.append(text)
    return shouldSucceed
  }
}

@MainActor
private final class SpyExternalURLOpener: ExternalURLOpening {
  var openedURLs: [URL] = []
  var shouldSucceed: Bool = true

  func open(_ url: URL) -> Bool {
    openedURLs.append(url)
    return shouldSucceed
  }
}

private final class FeedbackMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var nextError: Error?
  private var daemonVersion: String
  private var rpcVersion: Int
  private var heldError: Error?
  private var heldContinuation: CheckedContinuation<Void, Never>?
  private var onHeldRequestStarted: CheckedContinuation<Void, Never>?

  init(daemonVersion: String = "4.0.6", rpcVersion: Int = 17, initialError: Error? = nil) {
    self.daemonVersion = daemonVersion
    self.rpcVersion = rpcVersion
    self.nextError = initialError
  }

  func setError(_ error: Error?) {
    lock.withLock {
      nextError = error
    }
  }

  func holdNextError(_ error: Error) {
    lock.withLock {
      heldError = error
    }
  }

  func waitForHeldRequest() async {
    await withCheckedContinuation { continuation in
      let alreadyWaiting = lock.withLock {
        if heldContinuation != nil {
          return true
        }
        onHeldRequestStarted = continuation
        return false
      }
      if alreadyWaiting {
        continuation.resume()
      }
    }
  }

  func releaseHeldError() {
    let continuation = lock.withLock {
      let cont = heldContinuation
      heldContinuation = nil
      return cont
    }
    continuation?.resume()
  }

  func setDaemonVersion(_ version: String, rpcVersion: Int = 17) {
    lock.withLock {
      self.daemonVersion = version
      self.rpcVersion = rpcVersion
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let held = lock.withLock { () -> Error? in
      let err = heldError
      heldError = nil
      return err
    }
    if let held {
      await withCheckedContinuation { continuation in
        let startedCont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
          heldContinuation = continuation
          let cont = onHeldRequestStarted
          onHeldRequestStarted = nil
          return cont
        }
        startedCont?.resume()
      }
      throw held
    }

    let (error, version, rpcVer) = lock.withLock {
      (nextError, daemonVersion, rpcVersion)
    }
    if let error {
      throw error
    }

    let bodyObject =
      (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
      ?? [:]
    let method = bodyObject["method"] as? String ?? ""

    let payload: [String: Any]
    switch method {
    case "torrent-get":
      payload = [
        "result": "success",
        "arguments": [
          "torrents": [
            [
              "id": 1,
              "name": "TopSecret.PrivateTracker.Release.2026.2160p",
              "hashString": "deadbeef1234567890abcdef",
              "status": 6,
              "totalSize": 1_073_741_824,
              "percentDone": 1.0,
              "rateDownload": 0,
              "rateUpload": 51200,
              "uploadRatio": 2.5,
              "addedDate": 1_700_000_000,
              "downloadDir": "/Users/alice/Downloads/Private",
              "trackerStats": [
                [
                  "id": 1,
                  "announce": "https://secret-tracker.example.org/announce?passkey=supersecret999",
                  "host": "secret-tracker.example.org",
                  "hasAnnounced": true,
                  "lastAnnounceSucceeded": false,
                  "lastAnnounceResult":
                    "Announce failed at "
                    + "https://secret-tracker.example.org/announce?passkey=supersecret999",
                ]
              ],
            ]
          ]
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 1,
          "pausedTorrentCount": 0,
          "torrentCount": 1,
          "downloadSpeed": 0,
          "uploadSpeed": 51200,
        ],
      ]
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "version": version,
          "rpc-version": rpcVer,
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "download-dir": "/Users/alice/Downloads/Private",
        ],
      ]
    case "port-test":
      payload = [
        "result": "success",
        "arguments": ["port-is-open": true],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    let fallbackURL = try #require(URL(string: "http://127.0.0.1:9091/transmission/rpc"))
    let response = try #require(
      HTTPURLResponse(
        url: request.url ?? fallbackURL,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
      )
    )
    return (data, response)
  }
}

@Suite("Diagnostics & Feedback")
struct DiagnosticsAndFeedbackTests {
  private static func makeUserDefaults(
    suffix: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "diagnostics.\(suffix)")
  }

  private static func makeBaseInput(
    profileKind: DaemonProfileKind = .local,
    connectionKind: DiagnosticConnectionKind = .connected,
    daemonVersion: String? = "4.0.6",
    rpcVersion: Int? = 17,
    ptSafeModeEnabled: Bool = true,
    isDaemonPTSafe: Bool? = true,
    appearanceMode: AppAppearanceMode = .dark,
    torrentViewMode: TorrentViewMode = .cards,
    cardDensity: CardDensity = .compact,
    lastErrorCategory: DiagnosticErrorCategory = .none
  ) -> DiagnosticsInput {
    DiagnosticsInput(
      appVersion: "1.2.3",
      appBuildNumber: "45",
      environment: DiagnosticsEnvironment(
        macOSVersion: "15.2",
        cpuArchitecture: "arm64",
        language: "zh-Hans-CN"
      ),
      profileKind: profileKind,
      connectionKind: connectionKind,
      daemonVersion: daemonVersion,
      rpcVersion: rpcVersion,
      ptSafeModeEnabled: ptSafeModeEnabled,
      isDaemonPTSafe: isDaemonPTSafe,
      appearanceMode: appearanceMode,
      torrentViewMode: torrentViewMode,
      cardDensity: cardDensity,
      lastErrorCategory: lastErrorCategory
    )
  }

  @Test("Diagnostics output includes expected fields across connection states")
  func diagnosticsOutputStructure() {
    let connected = DiagnosticsBuilder.build(from: Self.makeBaseInput())
    #expect(connected.appVersionSummary == "1.2.3 (build 45)")
    #expect(connected.macOSFieldValue == "macOS 15.2 (arm64)")
    #expect(connected.transmissionFieldValue == "transmission-daemon 4.0.6 (RPC v17, Local)")
    #expect(connected.ptSafeModeOption == .enabledSafe)
    #expect(connected.appearanceLabel == "Dark")
    #expect(connected.languageCode == "zh-Hans")
    #expect(connected.viewModeLabel == "Cards (Compact)")
    #expect(connected.formattedSummary.contains("PurePT: 1.2.3 (build 45)"))
    #expect(connected.formattedSummary.contains("macOS: macOS 15.2 (arm64)"))
    #expect(connected.formattedSummary.contains("Last Error Category: None"))

    let noRPCVersion = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        profileKind: .remote,
        daemonVersion: "",
        rpcVersion: 0,
        torrentViewMode: .compactTable
      )
    )
    #expect(noRPCVersion.transmissionFieldValue == "transmission-daemon unknown (Remote)")
    #expect(noRPCVersion.viewModeLabel == "Compact Table")

    let connecting = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(profileKind: .remote, connectionKind: .connecting)
    )
    #expect(connecting.transmissionFieldValue == "Connecting (Transmission, Remote profile)")

    let esInput = DiagnosticsInput(
      appVersion: "1.2.3",
      appBuildNumber: "45",
      environment: DiagnosticsEnvironment(
        macOSVersion: "15.2",
        cpuArchitecture: "arm64",
        language: "es-419"
      ),
      profileKind: .local,
      connectionKind: .connected,
      daemonVersion: "4.0.6",
      rpcVersion: 17,
      ptSafeModeEnabled: true,
      isDaemonPTSafe: true,
      appearanceMode: .dark,
      torrentViewMode: .cards,
      cardDensity: .compact,
      lastErrorCategory: .none
    )
    #expect(DiagnosticsBuilder.build(from: esInput).languageCode == "es")

    let disconnected = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        profileKind: .local,
        connectionKind: .disconnected,
        lastErrorCategory: .timeout
      )
    )
    #expect(disconnected.transmissionFieldValue == "Disconnected (Transmission, Local profile)")
    #expect(
      disconnected.formattedSummary.contains("Daemon: Disconnected (Transmission, Local profile)"))
    #expect(disconnected.formattedSummary.contains("Last Error Category: Request Timed Out"))
    #expect(DiagnosticErrorCategory.rpcError.diagnosticLabel == "Daemon RPC Error")
  }

  @Test("PT Safe Mode diagnostic options match bug_report.yml dropdown values")
  func ptSafeModeMappingMatchesTemplate() throws {
    let enabledSafe = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        connectionKind: .connected,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: true
      )
    )
    #expect(enabledSafe.ptSafeModeOption.rawValue == "Enabled (PT Safe green shield)")

    let warningShown = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        connectionKind: .connected,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: false
      )
    )
    #expect(warningShown.ptSafeModeOption.rawValue == "Warning shown (DHT/PEX/LPD enabled)")

    let disabledInSettings = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        connectionKind: .connected,
        ptSafeModeEnabled: false,
        isDaemonPTSafe: false
      )
    )
    #expect(disabledInSettings.ptSafeModeOption.rawValue == "Disabled in Settings")
    #expect(disabledInSettings.daemonSafetyNote == "DHT/PEX/LPD enabled")

    let disconnectedUnknown = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        connectionKind: .disconnected,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: nil
      )
    )
    #expect(disconnectedUnknown.ptSafeModeOption.rawValue == "Disconnected / Unknown")

    let nilConfigConnected = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(
        connectionKind: .connected,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: nil
      )
    )
    #expect(nilConfigConnected.ptSafeModeOption.rawValue == "Disconnected / Unknown")

    let templateURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent(".github/ISSUE_TEMPLATE/bug_report.yml")
    let templateContent = try String(contentsOf: templateURL, encoding: .utf8)
    for option in PTSafeModeDiagnosticOption.allCases {
      #expect(templateContent.contains(option.rawValue))
    }
  }

  @Test("GitHub issue URL construction and RFC 3986 encoding")
  func issueURLConstructionAndEncoding() throws {
    let diagnostics = DiagnosticsBuilder.build(
      from: Self.makeBaseInput(daemonVersion: "4.0.6+git&foo=1 (custom)/build")
    )

    let bugURL = try #require(
      DiagnosticsBuilder.issueURL(for: .bugReport, diagnostics: diagnostics)
    )
    #expect(bugURL.scheme == "https")
    #expect(bugURL.host == "github.com")
    #expect(bugURL.path == "/meqiangxu/PurePT/issues/new")

    // '+' must be encoded as %2B so GitHub does not decode it into a space.
    let rawQuery = try #require(bugURL.absoluteString.split(separator: "?").last)
    #expect(rawQuery.contains("%2Bgit%26foo%3D1"))
    #expect(!rawQuery.contains("+git"))

    let components = try #require(URLComponents(url: bugURL, resolvingAgainstBaseURL: false))
    let itemsByName = Dictionary(
      uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
    )
    #expect(itemsByName["template"] == "bug_report.yml")
    #expect(itemsByName["macos-version"] == "macOS 15.2 (arm64)")
    #expect(itemsByName["pt-safe-mode"] == "Enabled (PT Safe green shield)")
    #expect(
      itemsByName["transmission-version"]
        == "transmission-daemon 4.0.6+git&foo=1 (custom)/build (RPC v17, Local)"
    )
    #expect(itemsByName["description"]?.contains("### Sanitized Diagnostics") == true)

    let featureDefaultURL = try #require(
      DiagnosticsBuilder.issueURL(
        for: .featureRequest,
        diagnostics: diagnostics,
        includeDiagnosticsInFeatureRequest: false
      )
    )
    #expect(
      featureDefaultURL.absoluteString
        == "https://github.com/meqiangxu/PurePT/issues/new?template=feature_request.yml"
    )

    let featureWithEnvURL = try #require(
      DiagnosticsBuilder.issueURL(
        for: .featureRequest,
        diagnostics: diagnostics,
        includeDiagnosticsInFeatureRequest: true
      )
    )
    let featureItems =
      URLComponents(url: featureWithEnvURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(
      featureItems.contains(where: { $0.name == "template" && $0.value == "feature_request.yml" }))
    #expect(
      featureItems.contains(where: {
        $0.name == "alternatives" && ($0.value?.contains("PurePT: 1.2.3 (build 45)") ?? false)
      })
    )

    #expect(DiagnosticsBuilder.isAllowedIssueURL(bugURL))
    #expect(
      !DiagnosticsBuilder.isAllowedIssueURL(try #require(URL(string: "http://github.com/a/b"))))
    #expect(
      !DiagnosticsBuilder.isAllowedIssueURL(try #require(URL(string: "https://evil.example/a/b"))))
    #expect(
      !DiagnosticsBuilder.isAllowedIssueURL(try #require(URL(string: "file:///etc/passwd"))))
    #expect(
      !DiagnosticsBuilder.isAllowedIssueURL(try #require(URL(string: "javascript:alert(1)"))))
    #expect(
      !DiagnosticsBuilder.isAllowedIssueURL(
        try #require(URL(string: "https://github.com:8443/a/b"))))
    #expect(
      !DiagnosticsBuilder.isAllowedIssueURL(
        try #require(URL(string: "https://user@github.com/a/b"))))

    let invalidRepos = [
      "",
      "onlyowner",
      "a/b/c",
      "../evil",
      "owner/repo?x=1",
      "owner/..",
    ]
    for repo in invalidRepos {
      #expect(
        DiagnosticsBuilder.issueURL(
          for: .bugReport,
          diagnostics: diagnostics,
          repository: repo
        ) == nil
      )
    }
  }

  @Test("DiagnosticsSanitizer scrubs URLs, credentials, IPs, and paths while preserving SemVer")
  func sanitizerScrubsSecretsAndPreservesSemVer() {
    let raw = """
      4.0.6 https://tracker.secret.org/announce?passkey=abc123def \
      ws://tracker.example.org/announce?passkey=wssecret \
      wss://tracker.example.org/0123456789abcdef0123456789abcdef/announce \
      purept://add?url=https://tracker.secret.org/announce?passkey=pureptsecret \
      Authorization: Bearer my-secret-jwt-token \
      Cookie: SID=sidcookie123; path=/ SID=sidtoken456 \
      X-Transmission-Session-Id: txsession789 \
      authkey=secret99 token=xyz789 password=letmein user_passkey=prefixedsecret \
      rsskey=rsssecret dlkey=dlsecret passhash=hashsecret pass=passsecret \
      downhash=downsecret session_id=sess1 sessionid=sess2 \
      my-token=hyphensecret client_api_key:colonsecret \
      pid=pidsecret pk=pksecret pwd=pwdsecret sig=sigsecret sign=signsecret rapid=1 design=2 \
      192.168.1.42:9091 [2001:db8::1]:9091 fe80::1 \
      [fe80::1%en0]:9091 [fe80::1%25en0]:9091 fe80::1%en0 \
      /Users/alice/Downloads /Volumes/PT_Drive/Media ~/Private/Keys C:\\Users\\alice\\seed \
      /Volumes/External Raid/Private Movie (2026)/Movie.mkv \
      ~/My Private Folder/Keys C:\\Users\\alice\\My Downloads\\Private Movie
      """
    let sanitized = DiagnosticsSanitizer.sanitize(raw)

    #expect(sanitized.contains("4.0.6"))
    #expect(sanitized.contains("rapid=1"))
    #expect(sanitized.contains("design=2"))
    #expect(!sanitized.contains("tracker.secret.org"))
    #expect(!sanitized.contains("wssecret"))
    #expect(!sanitized.contains("pureptsecret"))
    #expect(!sanitized.contains("0123456789abcdef0123456789abcdef"))
    #expect(!sanitized.contains("abc123def"))
    #expect(!sanitized.contains("my-secret-jwt-token"))
    #expect(!sanitized.contains("sidcookie123"))
    #expect(!sanitized.contains("sidtoken456"))
    #expect(!sanitized.contains("txsession789"))
    #expect(!sanitized.contains("secret99"))
    #expect(!sanitized.contains("xyz789"))
    #expect(!sanitized.contains("letmein"))
    #expect(!sanitized.contains("prefixedsecret"))
    #expect(!sanitized.contains("rsssecret"))
    #expect(!sanitized.contains("dlsecret"))
    #expect(!sanitized.contains("hashsecret"))
    #expect(!sanitized.contains("passsecret"))
    #expect(!sanitized.contains("downsecret"))
    #expect(!sanitized.contains("sess1"))
    #expect(!sanitized.contains("sess2"))
    #expect(!sanitized.contains("hyphensecret"))
    #expect(!sanitized.contains("colonsecret"))
    #expect(!sanitized.contains("pidsecret"))
    #expect(!sanitized.contains("pksecret"))
    #expect(!sanitized.contains("pwdsecret"))
    #expect(!sanitized.contains("sigsecret"))
    #expect(!sanitized.contains("signsecret"))
    #expect(!sanitized.contains("192.168.1.42"))
    #expect(!sanitized.contains("2001:db8::1"))
    #expect(!sanitized.contains("fe80::1"))
    #expect(!sanitized.contains("%en0"))
    #expect(!sanitized.contains("%25en0"))
    #expect(!sanitized.contains("[[REDACTED_IP]"))
    #expect(!sanitized.contains("/Users/alice"))
    #expect(!sanitized.contains("/Volumes/PT_Drive"))
    #expect(!sanitized.contains("~/Private"))
    #expect(!sanitized.contains("C:\\Users\\alice"))
    #expect(!sanitized.contains("External Raid"))
    #expect(!sanitized.contains("Private Movie"))
    #expect(!sanitized.contains("Movie.mkv"))
    #expect(!sanitized.contains("My Private Folder"))
    #expect(!sanitized.contains("My Downloads"))
    #expect(sanitized.contains("[REDACTED_URL]"))
    #expect(sanitized.contains("Authorization: Bearer REDACTED"))
    #expect(sanitized.contains("SID=REDACTED"))
    #expect(sanitized.contains("authkey=REDACTED"))
    #expect(sanitized.contains("X-Transmission-Session-Id: REDACTED"))
    #expect(sanitized.contains("[REDACTED_IP]"))
    #expect(sanitized.contains("[REDACTED_PATH]"))
    #expect(DiagnosticsSanitizer.sanitize(sanitized) == sanitized)

    let spacedPath = DiagnosticsSanitizer.sanitize("/Volumes/External Raid/Private Movie")
    #expect(spacedPath == "[REDACTED_PATH]")

    let parenContext = DiagnosticsSanitizer.sanitize(
      "4.0.6 (https://leak.example.org/announce?passkey=k 10.0.0.55 /Users/alice/secret)"
    )
    #expect(parenContext == "4.0.6 ([REDACTED_URL] [REDACTED_IP] [REDACTED_PATH])")

    let singleLine = DiagnosticsSanitizer.sanitizeSingleLine("4.0.6\nline2\r\n\tline3")
    #expect(singleLine == "4.0.6 line2 line3")
  }

  @Test("Strict privacy: sensitive profile, session, torrent, and error data never leak")
  @MainActor
  func strictPrivacyAcrossAppStateAndURL() async throws {
    let secretProfileName = "MySecretNASProfile"
    let secretHost = "nas.internal.secret.local"
    let secretUsername = "alice_pt_user"
    let secretPassword = "superSecretPassword!42"
    let secretDownloadPreset = "/Volumes/SecretVault/PTDownloads"
    let secretTorrentName = "TopSecret.PrivateTracker.Release.2026.2160p"
    let secretPasskey = "supersecret999"

    let profile = ServerProfile(
      name: secretProfileName,
      host: secretHost,
      port: 9091,
      rpcPath: "/secret/rpc",
      useHTTPS: true,
      username: secretUsername,
      password: secretPassword,
      downloadDirPresets: [secretDownloadPreset]
    )

    let transport = FeedbackMockTransport(
      daemonVersion:
        "4.0.6 (https://leak.example.org/announce?passkey=leakkey 10.0.0.55 /Users/alice/secret)"
    )

    let (defaults, suiteName) = try Self.makeUserDefaults(suffix: "privacy")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      clipboardWriter: SpyClipboardWriter(),
      externalURLOpener: SpyExternalURLOpener(),
      diagnosticsEnvironmentProvider: {
        DiagnosticsEnvironment(macOSVersion: "15.2", cpuArchitecture: "arm64", language: "en")
      }
    )

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.connectionState.isConnected)
    #expect(state.torrents.count == 1)
    #expect(!state.torrents[0].trackerStats.isEmpty)

    // Simulate a subsequent disconnect carrying sensitive strings in the error message.
    transport.setError(
      TransmissionRPCError.networkError(
        "Could not connect to \(secretHost) (10.0.0.99:9091) "
          + "with passkey=\(secretPasskey) at /Users/alice/Downloads"
      )
    )
    await state.refresh(forceSessionFetch: true)

    let diagnostics = state.buildSanitizedDiagnostics()
    let bugURL = try #require(state.feedbackIssueURL(for: .bugReport))
    let featureURL = try #require(
      state.feedbackIssueURL(for: .featureRequest, includeDiagnosticsInFeatureRequest: true)
    )
    let decodedBugURL = bugURL.absoluteString.removingPercentEncoding ?? bugURL.absoluteString
    let decodedFeatureURL =
      featureURL.absoluteString.removingPercentEncoding ?? featureURL.absoluteString

    let forbiddenSubstrings = [
      secretProfileName,
      secretHost,
      secretUsername,
      secretPassword,
      secretDownloadPreset,
      secretTorrentName,
      secretPasskey,
      "secret-tracker.example.org",
      "leak.example.org",
      "leakkey",
      "10.0.0.55",
      "10.0.0.99",
      "/Users/alice",
      "/secret/rpc",
    ]

    for forbidden in forbiddenSubstrings {
      #expect(!diagnostics.formattedSummary.contains(forbidden))
      #expect(!bugURL.absoluteString.contains(forbidden))
      #expect(!decodedBugURL.contains(forbidden))
      #expect(!featureURL.absoluteString.contains(forbidden))
      #expect(!decodedFeatureURL.contains(forbidden))
    }

    #expect(
      diagnostics.formattedSummary.contains("Daemon: Disconnected (Transmission, Remote profile)"))
    #expect(diagnostics.formattedSummary.contains("Fleet: 1/1 monitored (Transmission: 1)"))
    #expect(diagnostics.formattedSummary.contains("Remote"))
    #expect(diagnostics.lastErrorCategory == .networkUnreachable)
  }

  @Test("DiagnosticErrorCategory classifies RPC, URLError, and message errors safely")
  func errorCategoryClassification() {
    #expect(
      DiagnosticErrorCategory.classify(TransmissionRPCError.invalidURL("http://10.0.0.1"))
        == .invalidURL
    )
    #expect(
      DiagnosticErrorCategory.classify(TransmissionRPCError.invalidArgument("bad"))
        == .invalidArgument
    )
    #expect(
      DiagnosticErrorCategory.classify(TransmissionRPCError.unauthorized) == .unauthorized
    )
    #expect(DiagnosticErrorCategory.classify(TransmissionRPCError.forbidden) == .forbidden)
    #expect(
      DiagnosticErrorCategory.classify(TransmissionRPCError.missingSessionID) == .missingSessionID
    )
    #expect(
      DiagnosticErrorCategory.classify(
        TransmissionRPCError.httpError(statusCode: 502, message: "Bad Gateway"))
        == .httpStatusError(502)
    )
    #expect(
      DiagnosticErrorCategory.classify(TransmissionRPCError.rpcError(result: "duplicate torrent"))
        == .rpcError
    )
    #expect(
      DiagnosticErrorCategory.classify(TransmissionRPCError.decodingError("missing key"))
        == .decodingError
    )

    #expect(DiagnosticErrorCategory.classify(URLError(.timedOut)) == .timeout)
    #expect(DiagnosticErrorCategory.classify(URLError(.cannotConnectToHost)) == .networkUnreachable)
    #expect(DiagnosticErrorCategory.classify(URLError(.notConnectedToInternet)) == .networkOffline)
    #expect(DiagnosticErrorCategory.classify(URLError(.networkConnectionLost)) == .connectionLost)
    #expect(DiagnosticErrorCategory.classify(URLError(.serverCertificateUntrusted)) == .tlsError)

    #expect(DiagnosticErrorCategory.classify(errorMessage: nil) == .none)
    #expect(DiagnosticErrorCategory.classify(errorMessage: "   ") == .none)
    #expect(
      DiagnosticErrorCategory.classify(errorMessage: "Request timed out to 192.168.1.5")
        == .timeout
    )
    #expect(
      DiagnosticErrorCategory.classify(errorMessage: "HTTP 401 unauthorized for user alice")
        == .unauthorized
    )
  }

  @Test("AppState feedback integration: sheet, clipboard, URL opener, and error tracking")
  @MainActor
  func appStateFeedbackIntegration() async throws {
    let clipboard = SpyClipboardWriter()
    let opener = SpyExternalURLOpener()
    let transport = FeedbackMockTransport()

    let profileA = ServerProfile.defaultLocal
    let profileB = ServerProfile(name: "NAS", host: "192.168.1.50", port: 9091)

    let (defaults, suiteName) = try Self.makeUserDefaults(suffix: "integration")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      clipboardWriter: clipboard,
      externalURLOpener: opener
    )

    #expect(!state.isAnyModalSheetPresented)
    state.openFeedbackSheet(kind: .bugReport)
    #expect(state.feedbackSheetKind == .bugReport)
    #expect(state.isAnyModalSheetPresented)
    state.feedbackSheetKind = nil
    #expect(!state.isAnyModalSheetPresented)

    // Clipboard success & failure
    #expect(state.copySanitizedDiagnostics())
    #expect(clipboard.copiedTexts.count == 1)
    #expect(state.actionNotice?.style == .success)

    clipboard.shouldSucceed = false
    #expect(!state.copySanitizedDiagnostics())
    #expect(state.actionNotice?.style == .error)

    // Browser opener success & failure
    #expect(state.openFeedbackIssueInBrowser(kind: .bugReport))
    #expect(opener.openedURLs.count == 1)
    #expect(opener.openedURLs.first?.host == "github.com")

    opener.shouldSucceed = false
    #expect(!state.openFeedbackIssueInBrowser(kind: .featureRequest))
    #expect(state.actionNotice?.style == .error)

    // Error tracking: failure records category, reconnect clears it, profile switch clears it
    transport.setError(URLError(.timedOut))
    await state.refresh(forceSessionFetch: true)
    #expect(state.lastRPCErrorCategory == .timeout)

    transport.setError(nil)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.lastRPCErrorCategory == .none)

    transport.setError(TransmissionRPCError.unauthorized)
    await state.refresh(forceSessionFetch: true)
    #expect(state.lastRPCErrorCategory == .unauthorized)

    state.selectProfile(profileB.id)
    #expect(state.lastRPCErrorCategory == .none)

    // Stale RPC failure from an in-flight call on a previous profile must not overwrite new profile
    transport.setError(nil)
    transport.holdNextError(TransmissionRPCError.forbidden)
    let staleTask = Task {
      await state.enforcePTSafeModeNow()
    }
    await transport.waitForHeldRequest()
    state.selectProfile(profileA.id)
    transport.releaseHeldError()
    await staleTask.value
    #expect(state.lastRPCErrorCategory == .none)
  }

  @Test("Localization catalog contains all feedback & diagnostics keys in en, es, and zh-Hans")
  func localizationKeysPresent() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let requiredKeys = [
      "Bug Report",
      "Feature Request",
      "Report Type",
      "Include sanitized environment summary in GitHub issue",
      "Copy Diagnostics",
      "Open GitHub Issue...",
      "Feedback & Diagnostics",
      "Review the sanitized environment summary before opening GitHub.",
      "PT-Safe Privacy Guarantee: Server hosts, IPs, credentials, local paths, "
        + "torrent names, and tracker URLs are never included.",
      "Sanitized Diagnostics Preview",
      "Not attached to URL",
      "Report a Bug...",
      "Request a Feature...",
      "Copy Sanitized Diagnostics",
      "Feedback & Support",
      "Preview sanitized diagnostics and open a pre-filled GitHub issue.",
      "Report Bug / Send Feedback...",
      "Copied sanitized diagnostics to clipboard.",
      "Could not copy diagnostics to the clipboard.",
      "Could not open GitHub in your browser. You can copy diagnostics instead.",
    ]

    for key in requiredKeys {
      let en = catalog.localizedString(forKey: key, locale: "en")
      let es = catalog.localizedString(forKey: key, locale: "es")
      let zh = catalog.localizedString(forKey: key, locale: "zh-Hans")
      #expect(en?.isEmpty == false, "Missing en for \(key)")
      #expect(es?.isEmpty == false, "Missing es for \(key)")
      #expect(zh?.isEmpty == false, "Missing zh-Hans for \(key)")
    }
  }
}
