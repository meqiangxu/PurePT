import Foundation
import PurePTCore
import Testing

@Suite("Issue #140 Redaction & Diagnostics Parity")
struct Issue140RedactionAndDiagnosticsTests {
  @Test("SensitiveTextRedactor scrubs BEP 9 magnet xs= and mt= while preserving non-URL URNs")
  func magnetXSAndMTRedaction() {
    let encodedXS =
      "https%3A%2F%2Ftracker.example.org%2Ftorrent.php%3Fid%3D42%26passkey%3Dsecretpass123"
    let encodedMT =
      "https%3A%2F%2Ftracker.example.org%2Fmanifest%3Fdownhash%3Ddhsecret%26rsskey%3Drss99"
    let magnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&xs=\(encodedXS)"
      + "&mt=\(encodedMT)"
      + "&xs.0=https://cdn.example.org/passkey/pathsecret/file.torrent"
      + "&mt.1=https://cdn.example.org/manifest?authkey=ak99"
      + "&xs.2=urn:sha1:ABC123DEF456"

    let redacted = SensitiveTextRedactor.redactSensitiveText(magnet)
    #expect(!redacted.contains("secretpass123"))
    #expect(!redacted.contains("dhsecret"))
    #expect(!redacted.contains("rss99"))
    #expect(!redacted.contains("pathsecret"))
    #expect(!redacted.contains("ak99"))
    #expect(redacted.contains("urn:sha1:ABC123DEF456"))
    #expect(redacted.contains("REDACTED"))
    #expect(SensitiveTextRedactor.redactSensitiveText(redacted) == redacted)
  }

  @Test("SensitiveTextRedactor scrubs downhash, session IDs, and Transmission session headers")
  func tokenKeysAndBenignSessionWords() {
    let samples = [
      "https://tracker.example.org/download.php?id=99&downhash=dh_secret_123",
      "https://tracker.example.org/api?session_id=sess_underscore_1&sessionid=sess_flat_2",
      "X-Transmission-Session-Id: tx_session_abc123",
      "Cookie: SID=sid_cookie_secret; HttpOnly",
      #"{"session-id":"json_sess_1","downhash":"json_dh_2"}"#,
      "session_id=kv_sess_1 session-id:kv_sess_2 sessionid=kv_sess_3",
      "https://tracker.example.org/rsskey/rss_path_secret/feed.xml",
      "https://tracker.example.org/dlkey/dl_path_secret/item.torrent",
      "https://tracker.example.org/passhash/ph_path_secret/announce",
      "https://tracker.example.org/sid/sid_path_secret/announce",
    ]

    for sample in samples {
      let redacted = SensitiveTextRedactor.redactSensitiveText(sample)
      #expect(redacted.contains("REDACTED"))
      #expect(!redacted.contains("dh_secret_123"))
      #expect(!redacted.contains("sess_underscore_1"))
      #expect(!redacted.contains("sess_flat_2"))
      #expect(!redacted.contains("tx_session_abc123"))
      #expect(!redacted.contains("sid_cookie_secret"))
      #expect(!redacted.contains("json_sess_1"))
      #expect(!redacted.contains("json_dh_2"))
      #expect(!redacted.contains("kv_sess_1"))
      #expect(!redacted.contains("kv_sess_2"))
      #expect(!redacted.contains("kv_sess_3"))
      #expect(!redacted.contains("rss_path_secret"))
      #expect(!redacted.contains("dl_path_secret"))
      #expect(!redacted.contains("ph_path_secret"))
      #expect(!redacted.contains("sid_path_secret"))
    }

    let missingHeader = "X-Transmission-Session-Id: missing"
    #expect(SensitiveTextRedactor.redactSensitiveText(missingHeader) == missingHeader)

    let diagnosticText = "Missing Session ID (HTTP 409)"
    #expect(SensitiveTextRedactor.redactSensitiveText(diagnosticText) == diagnosticText)
  }

  @Test("DiagnosticsSanitizer delegates credential redaction while scrubbing URLs, IPs, and paths")
  func diagnosticsSanitizerDelegationAndStructuralRules() {
    let raw = """
      v5.0.3 4.0.6 https://pt.example.org/announce?passkey=pk123 \
      purept://add?url=https://pt.example.org/t.torrent?downhash=dh123 \
      Cookie: SID=qb_sid_secret; path=/ \
      X-Transmission-Session-Id: tx_hdr_secret \
      rsskey=rk1 dlkey=dk1 passhash=ph1 pass=pw1 downhash=dh1 \
      10.0.0.8:8080 /Users/alice/Downloads
      """
    let sanitized = DiagnosticsSanitizer.sanitize(raw)
    #expect(sanitized.contains("v5.0.3"))
    #expect(sanitized.contains("4.0.6"))
    #expect(sanitized.contains("[REDACTED_URL]"))
    #expect(sanitized.contains("[REDACTED_IP]"))
    #expect(sanitized.contains("[REDACTED_PATH]"))
    #expect(sanitized.contains("SID=REDACTED"))
    #expect(sanitized.contains("X-Transmission-Session-Id: REDACTED"))
    #expect(!sanitized.contains("pk123"))
    #expect(!sanitized.contains("dh123"))
    #expect(!sanitized.contains("qb_sid_secret"))
    #expect(!sanitized.contains("tx_hdr_secret"))
    #expect(!sanitized.contains("rk1"))
    #expect(!sanitized.contains("dk1"))
    #expect(!sanitized.contains("ph1"))
    #expect(!sanitized.contains("pw1"))
    #expect(!sanitized.contains("dh1"))
    #expect(!sanitized.contains("10.0.0.8"))
    #expect(!sanitized.contains("/Users/alice"))
    #expect(DiagnosticsSanitizer.sanitize(sanitized) == sanitized)
  }

  @Test("DiagnosticsBuilder produces engine-aware labels and allowlist-only fleet summary")
  func engineAwareDiagnosticsAndFleetSummary() {
    let env = DiagnosticsEnvironment(
      macOSVersion: "15.3",
      cpuArchitecture: "arm64",
      language: "en"
    )
    let p1 = ServerProfile(
      name: "SecretHomeNAS",
      host: "10.0.0.10",
      fleetMonitoringEnabled: false,
      engine: .transmission
    )
    let p2 = ServerProfile(
      name: "SecretSeedboxQB",
      host: "seedbox.secret.org",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let p3 = ServerProfile(
      name: "SecretBackupTX",
      host: "backup.secret.org",
      fleetMonitoringEnabled: false,
      engine: .transmission
    )
    let fleetSummary = DiagnosticsFleetSummary.from(
      profiles: [p1, p2, p3],
      selectedProfileID: p1.id
    )
    #expect(fleetSummary.totalServerCount == 3)
    #expect(fleetSummary.monitoredServerCount == 2)
    #expect(fleetSummary.transmissionCount == 2)
    #expect(fleetSummary.qbittorrentCount == 1)
    #expect(
      fleetSummary.formattedLine == "Fleet: 2/3 monitored (Transmission: 2, qBittorrent: 1)"
    )

    let qbConnected = DiagnosticsBuilder.build(
      from: DiagnosticsInput(
        appVersion: "2.0.0",
        appBuildNumber: "200",
        environment: env,
        profileKind: .remote,
        engineKind: .qbittorrent,
        connectionKind: .connected,
        daemonVersion: "v5.0.3",
        rpcVersion: nil,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: true,
        appearanceLabel: "Dark",
        viewModeLabel: "Cards (Compact)",
        lastErrorCategory: .rpcError,
        fleetSummary: fleetSummary
      )
    )
    #expect(qbConnected.transmissionFieldValue == "qBittorrent v5.0.3 (Remote)")
    #expect(qbConnected.formattedSummary.contains("Daemon: qBittorrent v5.0.3 (Remote)"))
    #expect(!qbConnected.formattedSummary.contains("Transmission: qBittorrent"))
    #expect(
      qbConnected.formattedSummary.contains(
        "Fleet: 2/3 monitored (Transmission: 2, qBittorrent: 1)"
      )
    )
    #expect(qbConnected.formattedSummary.contains("Last Error Category: Daemon RPC Error"))
    #expect(!qbConnected.formattedSummary.contains("SecretHomeNAS"))
    #expect(!qbConnected.formattedSummary.contains("SecretSeedboxQB"))
    #expect(!qbConnected.formattedSummary.contains("seedbox.secret.org"))

    let qbConnecting = DiagnosticsBuilder.build(
      from: DiagnosticsInput(
        appVersion: "2.0.0",
        appBuildNumber: "200",
        environment: env,
        profileKind: .remote,
        engineKind: .qbittorrent,
        connectionKind: .connecting,
        daemonVersion: nil,
        rpcVersion: nil,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: nil,
        appearanceLabel: "Dark",
        viewModeLabel: "Cards (Compact)",
        lastErrorCategory: .none
      )
    )
    #expect(qbConnecting.transmissionFieldValue == "Connecting (qBittorrent, Remote profile)")

    let clamped = DiagnosticsFleetSummary(
      totalServerCount: -2,
      monitoredServerCount: 5,
      transmissionCount: -1,
      qbittorrentCount: -3
    )
    #expect(clamped.totalServerCount == 0)
    #expect(clamped.monitoredServerCount == 0)
    #expect(clamped.transmissionCount == 0)
    #expect(clamped.qbittorrentCount == 0)
    #expect(clamped.formattedLine == nil)
  }

  @Test("NotificationEventTracker redacts secrets in torrent name, profile name, and address")
  func notificationTrackerRedaction() {
    var tracker = NotificationEventTracker()
    let settings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )

    let downloading = makeTorrent(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      name: "Release?passkey=tor_secret_1&SID=sid_tor_1",
      status: .download,
      percentDone: 0.5,
      leftUntilDone: 500,
      downloadedEver: 500
    )
    _ = tracker.processTorrentSnapshot(
      [downloading],
      profileName: "NAS passkey=prof_secret_1",
      settings: settings
    )

    let completedWithTrackerErr = makeTorrent(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      name: "Release?passkey=tor_secret_1&SID=sid_tor_1",
      status: .seed,
      percentDone: 1.0,
      leftUntilDone: 0,
      downloadedEver: 1_000,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.org/announce?passkey=ann_secret_1",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "downhash=dh_err_1",
          hasAnnounced: true
        )
      ]
    )
    let payloads = tracker.processTorrentSnapshot(
      [completedWithTrackerErr],
      profileName: "NAS passkey=prof_secret_1",
      settings: settings
    )

    #expect(payloads.count == 2)
    for payload in payloads {
      #expect(payload.subtitle?.contains("prof_secret_1") != true)
      #expect(!payload.body.contains("tor_secret_1"))
      #expect(!payload.body.contains("sid_tor_1"))
      #expect(!payload.body.contains("dh_err_1"))
      #expect(!payload.body.contains("ann_secret_1"))
    }

    tracker.recordConnected()
    let disconnectPayload = tracker.recordDisconnected(
      profileName: "NAS SID=prof_sid_1",
      address: "https://nas.example.org:9091/rpc?passkey=addr_secret_1",
      errorMessage: "",
      settings: settings
    )
    #expect(disconnectPayload != nil)
    if let disconnectPayload {
      #expect(disconnectPayload.subtitle?.contains("prof_sid_1") != true)
      #expect(disconnectPayload.subtitle?.contains("addr_secret_1") != true)
      #expect(!disconnectPayload.body.contains("addr_secret_1"))
    }
  }

  private func makeTorrent(
    id: TorrentID,
    name: String,
    status: TorrentStatus,
    percentDone: Double,
    leftUntilDone: Int64,
    downloadedEver: Int64,
    trackerStats: [TrackerStat] = []
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: nil,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: 1_000,
      leftUntilDone: leftUntilDone,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: downloadedEver,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: trackerStats,
      isPrivate: true
    )
  }
}
