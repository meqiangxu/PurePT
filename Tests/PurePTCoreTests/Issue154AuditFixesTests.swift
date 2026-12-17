import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #154 Core Performance, Fast-Path & Safety Operations Tests")
struct Issue154AuditFixesTests {
  private func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .seed,
    rateUpload: Int64 = 100,
    uploadRatio: Double = 0.2,
    secondsSeeding: Int64 = 60,
    isPrivate: Bool = true
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(1_000_000.0 * uploadRatio),
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding
    )
  }

  @Test("SensitiveTextRedactor fast-path preserves benign tokens and redacts delimited secrets")
  func sensitiveTextRedactorFastPath() {
    // Plain tokens without /, :, =, @, or whitespace bypass regex passes unchanged.
    #expect(
      SensitiveTextRedactor.redactSensitiveText("Ubuntu-24.04-LTS.iso") == "Ubuntu-24.04-LTS.iso"
    )
    #expect(SensitiveTextRedactor.redactSensitiveText("PurePT") == "PurePT")
    #expect(SensitiveTextRedactor.redactSensitiveText("高清资源合集2026") == "高清资源合集2026")

    // Delimited secrets still redact cleanly.
    #expect(
      SensitiveTextRedactor.redactSensitiveText("passkey=abcdef0123456789abcdef0123456789")
        == "passkey=REDACTED"
    )
    #expect(
      SensitiveTextRedactor.redactSensitiveText("passkey:abcdef0123456789")
        == "passkey:REDACTED"
    )
    #expect(
      SensitiveTextRedactor.redactSensitiveText("Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig")
        == "Bearer REDACTED"
    )
    #expect(
      SensitiveTextRedactor.redactSensitiveText("user:supersecret@tracker.example.org")
        == "REDACTED:REDACTED@tracker.example.org"
    )
    #expect(
      SensitiveTextRedactor.redactSensitiveText("/announce/abcdef0123456789abcdef0123456789")
        == "/announce/REDACTED"
    )
    // Unicode whitespace triggers full redaction path.
    let nbspSecret = "Bearer\u{00A0}eyJhbGciOiJIUzI1NiJ9.payload.sig"
    #expect(!SensitiveTextRedactor.redactSensitiveText(nbspSecret).contains("eyJhbGciOiJIUzI1NiJ9"))
  }

  @Test("WidgetStatusSnapshot.build uses precomputed H&R evaluations when supplied")
  func widgetSnapshotUsesPrecomputedEvaluations() {
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
    )
    let torrent = makeTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Linux.ISO",
      rateUpload: 512_000,
      uploadRatio: 0.2,
      secondsSeeding: 3_600
    )

    let precomputed = [torrent.id: policy.evaluate(for: torrent)]
    let now = Date(timeIntervalSince1970: 1_700_001_000)

    let safeConfig = SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    let direct = WidgetStatusSnapshot.build(
      profile: .defaultLocal,
      sessionStats: nil,
      sessionConfig: safeConfig,
      torrents: [torrent],
      hitAndRunPolicy: policy,
      isConnected: true,
      now: now
    )
    let cached = WidgetStatusSnapshot.build(
      profile: .defaultLocal,
      sessionStats: nil,
      sessionConfig: safeConfig,
      torrents: [torrent],
      hitAndRunPolicy: policy,
      precomputedHitAndRunEvaluations: precomputed,
      isConnected: true,
      now: now
    )
    #expect(cached == direct)
    #expect(cached.protectedHitAndRunCount == 1)
  }

  @Test("DaemonSafetyOperations validates Turtle Mode caps and partitions H&R pause targets")
  func daemonSafetyOperationsHelpers() throws {
    let zeroCaps = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 0,
      altSpeedUp: 0
    )
    let validCaps = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 500,
      altSpeedUp: 200
    )

    #expect(throws: DaemonSafetyOperations.TurtleModeError.invalidLimits) {
      _ = try DaemonSafetyOperations.resolveTurtleModeTarget(action: .enable, current: zeroCaps)
    }
    #expect(throws: DaemonSafetyOperations.TurtleModeError.invalidLimits) {
      _ = try DaemonSafetyOperations.resolveTurtleModeTarget(action: .toggle, current: zeroCaps)
    }
    #expect(
      try DaemonSafetyOperations.resolveTurtleModeTarget(action: .disable, current: zeroCaps)
        == false
    )
    #expect(
      try DaemonSafetyOperations.resolveTurtleModeTarget(action: .enable, current: validCaps)
        == true
    )

    let protectedTorrent = makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Protected",
      status: .seed,
      uploadRatio: 0.1,
      secondsSeeding: 60
    )
    let pausedTorrent = makeTorrent(
      hash: "2222222222222222222222222222222222222222",
      name: "AlreadyPaused",
      status: .stopped,
      rateUpload: 0,
      uploadRatio: 5.0,
      secondsSeeding: 500_000
    )
    let safeTorrent = makeTorrent(
      hash: "3333333333333333333333333333333333333333",
      name: "SafeToPause",
      status: .seed,
      rateUpload: 0,
      uploadRatio: 3.0,
      secondsSeeding: 500_000
    )

    let rule = HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
    let strictPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: rule,
      allowExternalPauseOfProtected: false
    )
    let strictPartition = DaemonSafetyOperations.partitionForPause(
      targets: [protectedTorrent, pausedTorrent, safeTorrent],
      policy: strictPolicy,
      includeProtected: true
    )
    #expect(strictPartition.pausable.map(\.id) == [safeTorrent.id])
    #expect(strictPartition.alreadyPaused.map(\.id) == [pausedTorrent.id])
    #expect(strictPartition.blockedProtected.map(\.torrent.id) == [protectedTorrent.id])

    let permissivePolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: rule,
      allowExternalPauseOfProtected: true
    )
    let permissivePartition = DaemonSafetyOperations.partitionForPause(
      targets: [protectedTorrent, pausedTorrent, safeTorrent],
      policy: permissivePolicy,
      includeProtected: true
    )
    #expect(permissivePartition.pausable.map(\.id) == [protectedTorrent.id, safeTorrent.id])
    #expect(permissivePartition.blockedProtected.isEmpty)
  }

  @Test("PushAdapterBuilder formats ISO 8601 timestamps without ISO8601DateFormatter")
  func pushWebhookISO8601Format() {
    let rawEvent = PushNotificationEvent(
      eventType: .downloadCompleted,
      severity: .info,
      serverID: ServerProfile.defaultLocal.id,
      serverName: "Server",
      torrentHash: "abc123",
      torrentName: "Linux.ISO",
      trackerHost: "tracker.example.org",
      title: "Completed",
      subtitle: "Server",
      body: "Done",
      timestamp: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let event = RedactedPushEvent(sanitizing: rawEvent)
    let rendered = PushAdapterBuilder.renderWebhookTemplate(
      #"{"ts":"{{timestamp}}"}"#,
      event: event
    )
    #expect(rendered == #"{"ts":"2023-11-14T22:13:20Z"}"#)
  }
}
