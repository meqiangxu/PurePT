import Foundation
import PurePTCore
import Testing

@Suite("PurePTCore Domain Engines")
struct CoreDomainEnginesTests {
  private func makeTorrent(
    id: TorrentID,
    transmissionID: Int? = nil,
    name: String,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 5_000_000_000,
    leftUntilDone: Int64 = 0,
    uploadRatio: Double = 2.0,
    downloadedEver: Int64 = 5_000_000_000,
    downloadDir: String = "/data/media",
    isPrivate: Bool = true,
    secondsSeeding: Int64 = 80 * 3_600,
    files: [TorrentFile] = [],
    queuePosition: Int = 0
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: transmissionID,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * uploadRatio),
      downloadedEver: downloadedEver,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      files: files,
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding,
      queuePosition: queuePosition
    )
  }

  @Test("Incomplete collision probes never enable data deletion or green clearance")
  func incompleteCollisionProbes() {
    let id = TorrentID("target")
    let files = [id: [TorrentFile(name: "shared.mkv", length: 1, bytesCompleted: 1)]]
    func probe(
      _ status: CollisionFileFetchResult.Status,
      count: Int = 1,
      truncated: Bool = false
    ) -> CollisionFileFetchResult {
      CollisionFileFetchResult(
        filesByTorrentID: files, status: status, requestedCandidateCount: count,
        truncatedSiblings: truncated
      )
    }
    #expect(!probe(.succeeded).didFailClosed)
    for result in [
      probe(.succeeded, truncated: true), probe(.succeeded, count: 2),
      probe(.incomplete), probe(.disconnected), probe(.failed("error")), probe(.staleEpoch),
    ] {
      #expect(result.didFailClosed)
      #expect(
        RemovalConfirmationPolicy.shouldAutoDisableDeleteLocalData(
          requiresRemovalWarning: false, hasCollisions: false,
          collisionProbeDidFail: result.didFailClosed
        )
      )
      #expect(
        !RemovalConfirmationPolicy.shouldShowGreenReclaimClearedBanner(
          defaultDeleteLocalData: true, deleteLocalData: true, allTargetsSatisfied: true,
          requiresRemovalWarning: false, hasCollisions: false, hasProtectedCollidingSiblings: false,
          collisionProbeDidFail: result.didFailClosed, isProbingSafety: false,
          hasExternalHardlinks: false
        )
      )
    }
  }

  @Test("PayloadCollisionDetector and SeedingReclaimer operate on hash-based TorrentIDs")
  func testCollisionsAndReclaimer() {
    let id1 = TorrentID("1111111111111111111111111111111111111111")
    let id2 = TorrentID("2222222222222222222222222222222222222222")
    let file = TorrentFile(
      name: "Show.S01E01.mkv",
      length: 5_000_000_000,
      bytesCompleted: 5_000_000_000
    )

    let t1 = makeTorrent(
      id: id1,
      transmissionID: 1,
      name: "Show.S01E01.mkv",
      uploadRatio: 2.5,
      secondsSeeding: 80 * 3_600,
      files: [file]
    )
    let t2 = makeTorrent(
      id: id2,
      transmissionID: 2,
      name: "Show.S01E01.mkv",
      uploadRatio: 0.2,
      secondsSeeding: 3_600,
      files: [file]
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [t1],
      allTorrents: [t1, t2]
    )
    #expect(report.hasCollisions)
    #expect(report.collisions.map(\.id) == [id2])

    // Same infohash across two distinct transmission instances detects .matchingInfoHash.
    let t1Duplicate = makeTorrent(
      id: id1,
      transmissionID: 10,
      name: "Show.S01E01.mkv",
      downloadDir: "/data/other",
      files: [file]
    )
    let dupReport = PayloadCollisionDetector.detectCollisions(
      targets: [t1],
      allTorrents: [t1, t1Duplicate]
    )
    #expect(dupReport.collisions.contains { $0.reasons.contains(.matchingInfoHash) })

    let reclaimer = SeedingReclaimer.evaluate(
      torrents: [t1, t2],
      hitAndRunPolicy: HitAndRunPolicy(),
      criteria: ReclaimCriteria(
        minInactiveDays: 0,
        minSizeBytes: 0,
        minSeeders: 0,
        includeUnknownSeederCount: true,
        minRatio: 0
      ),
      now: Date()
    )
    #expect(reclaimer.candidates.contains { $0.id == id1 })
    #expect(reclaimer.lockedHitAndRun.contains { $0.id == id2 })
  }

  @Test("NotificationEventTracker and TorrentQueueOrderPlanner track hash-based TorrentIDs")
  func testNotificationTrackerAndQueuePlanner() {
    let idA = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let idB = TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

    var tracker = NotificationEventTracker()
    let settings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true
    )

    let incomplete = makeTorrent(
      id: idA,
      name: "ReleaseA",
      status: .download,
      percentDone: 0.5,
      totalSize: 1000,
      leftUntilDone: 500,
      downloadedEver: 500
    )
    let completed = makeTorrent(
      id: idA,
      name: "ReleaseA",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      leftUntilDone: 0,
      downloadedEver: 1000
    )

    #expect(
      tracker.processTorrentSnapshot(
        [incomplete],
        profileName: "Seedbox",
        settings: settings
      ).isEmpty
    )
    let events = tracker.processTorrentSnapshot(
      [completed],
      profileName: "Seedbox",
      settings: settings
    )
    #expect(events.count == 1)

    _ = tracker.processTorrentDelta(
      updated: [],
      removedIDs: [idA],
      profileName: "Seedbox",
      settings: settings
    )
    // After removal tombstone, re-adding completed resets snapshot cleanly without crash.
    _ = tracker.processTorrentSnapshot([completed], profileName: "Seedbox", settings: settings)

    let q1 = makeTorrent(id: idA, name: "Q1", queuePosition: 0)
    let q2 = makeTorrent(id: idB, name: "Q2", queuePosition: 1)
    let reordered = TorrentQueueOrderPlanner.reorderedQueuePositions(
      torrents: [q1, q2],
      targetIDs: [idB],
      action: .moveToTop
    )
    #expect(reordered[idB] == 0)
    #expect(reordered[idA] == 1)
  }

  @Test("SensitiveTextRedactor strips passkeys and diagnostics sanitize URLs")
  func testRedactionAndDiagnostics() {
    let raw = "https://tracker.example.org/announce?passkey=0123456789abcdef0123456789abcdef"
    let redacted = SensitiveTextRedactor.redactTrackerURL(raw)
    #expect(!redacted.contains("0123456789abcdef"))

    let input = DiagnosticsInput(
      appVersion: "1.4.0",
      appBuildNumber: "1",
      environment: DiagnosticsEnvironment(
        macOSVersion: "15.0", cpuArchitecture: "arm64", language: "en"),
      profileKind: .local,
      connectionKind: .connected,
      daemonVersion: "4.0.6",
      rpcVersion: 17,
      ptSafeModeEnabled: true,
      isDaemonPTSafe: true,
      appearanceLabel: "Follow System",
      viewModeLabel: "Cards (Comfortable)",
      lastErrorCategory: .none
    )
    let diag = DiagnosticsBuilder.build(from: input)
    #expect(diag.ptSafeModeOption == .enabledSafe)
    #expect(diag.formattedSummary.contains("PurePT: 1.4.0 (build 1)"))
  }
}
