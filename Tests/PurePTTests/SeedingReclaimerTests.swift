import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class ReclaimerMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsJSON: String

  init(torrentsJSON: String) {
    self.torrentsJSON = torrentsJSON
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let payload = lock.withLock { torrentsJSON }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      return (Data(#"{"result":"success","arguments":{"torrents":\#(payload)}}"#.utf8), okResponse)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/Volumes/PT/Media",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Seeding Disk Reclaimer Tests")
struct SeedingReclaimerTests {
  private static let now = Date(timeIntervalSince1970: 1_750_000_000)
  private static let gib: Int64 = 1_073_741_824

  private static func makeTorrent(
    id: Int,
    name: String = "Release.mkv",
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 10 * 1_073_741_824,
    sizeWhenDone: Int64? = nil,
    leftUntilDone: Int64 = 0,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    uploadRatio: Double = 2.0,
    uploadedEver: Int64 = 20 * 1_073_741_824,
    downloadedEver: Int64 = 10 * 1_073_741_824,
    downloadDir: String = "/downloads",
    addedDate: TimeInterval = 1_740_000_000,
    doneDate: TimeInterval = 1_740_100_000,
    activityDate: TimeInterval = 1_745_000_000,
    secondsSeeding: Int64 = 100 * 3_600,
    isPrivate: Bool = true,
    seederCount: Int = 12,
    trackerHost: String = "https://tracker.example.org/announce?passkey=secret",
    trackerStats: [TrackerStat]? = nil,
    fileStats: [TorrentFileStat] = []
  ) -> Torrent {
    let resolvedStats =
      trackerStats
      ?? [
        TrackerStat(
          id: 1,
          announce: trackerHost,
          host: trackerHost,
          seederCount: seederCount
        )
      ]
    return Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: resolvedStats,
      fileStats: fileStats,
      isPrivate: isPrivate,
      sizeWhenDone: sizeWhenDone,
      secondsSeeding: secondsSeeding,
      doneDate: doneDate,
      activityDate: activityDate
    )
  }

  @Test("Fail-closed H&R exclusion collects protected torrents in locked list")
  func hitAndRunExclusionAndLockedList() {
    let protectedTorrent = Self.makeTorrent(
      id: 1,
      name: "Protected.Private.mkv",
      uploadRatio: 0.25,
      secondsSeeding: 3_600,
      isPrivate: true
    )
    let satisfiedTorrent = Self.makeTorrent(
      id: 2,
      name: "Satisfied.Private.mkv",
      uploadRatio: 1.5,
      secondsSeeding: 80 * 3_600,
      isPrivate: true
    )
    let publicTorrent = Self.makeTorrent(
      id: 3,
      name: "Public.Linux.iso",
      uploadRatio: 1.2,
      secondsSeeding: 1_800,
      isPrivate: false
    )
    let overriddenExempt = Self.makeTorrent(
      id: 4,
      name: "Override.Exempt.mkv",
      uploadRatio: 1.0,
      secondsSeeding: 600,
      isPrivate: true,
      trackerHost: "https://free.example.org/announce?passkey=abc"
    )
    let overriddenStrict = Self.makeTorrent(
      id: 5,
      name: "Override.Strict.mkv",
      uploadRatio: 2.0,
      secondsSeeding: 100 * 3_600,
      isPrivate: true,
      trackerHost: "https://strict.example.org/announce?passkey=xyz"
    )

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "free.example.org",
          rule: HitAndRunRule(isEnabled: false)
        ),
        TrackerHitAndRunOverride(
          trackerHost: "strict.example.org",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 240,
            targetRatio: 3.0,
            conditionMode: .both
          )
        ),
      ]
    )

    let report = SeedingReclaimer.evaluate(
      torrents: [
        protectedTorrent,
        satisfiedTorrent,
        publicTorrent,
        overriddenExempt,
        overriddenStrict,
      ],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(),
      now: Self.now
    )

    let candidateIDs = Set(report.candidates.map(\.id))
    let lockedIDs = Set(report.lockedHitAndRun.map(\.id))

    #expect(
      candidateIDs == [TorrentID("t2"), TorrentID("t3"), TorrentID("t4")]
    )
    #expect(lockedIDs == [TorrentID("t1"), TorrentID("t5")])
    #expect(report.exclusions.hitAndRunProtectedCount == 2)
    #expect(report.lockedHitAndRunBytes == 20 * Self.gib)
    #expect(
      report.lockedHitAndRun.allSatisfy {
        $0.hitAndRunEvaluation.isProtected && !$0.hitAndRunEvaluation.shortRemainingSummary.isEmpty
      }
    )
  }

  @Test("Downloading, verifying, unwanted, and zero-byte torrents are always excluded")
  func downloadingAndIncompleteExclusion() {
    let downloading = Self.makeTorrent(
      id: 1, status: .download, percentDone: 0.5, leftUntilDone: 100)
    let downloadWait = Self.makeTorrent(
      id: 2,
      status: .downloadWait,
      percentDone: 0.8,
      leftUntilDone: 50
    )
    let verifying = Self.makeTorrent(id: 3, status: .check)
    let verifyWait = Self.makeTorrent(id: 4, status: .checkWait)
    let allUnwanted = Self.makeTorrent(
      id: 5,
      status: .stopped,
      totalSize: 10 * Self.gib,
      sizeWhenDone: 0,
      fileStats: [TorrentFileStat(bytesCompleted: 0, wanted: false)]
    )
    let zeroByte = Self.makeTorrent(
      id: 6,
      status: .stopped,
      totalSize: 0,
      sizeWhenDone: 0
    )
    let pausedCompleted = Self.makeTorrent(id: 7, status: .stopped)

    let report = SeedingReclaimer.evaluate(
      torrents: [
        downloading,
        downloadWait,
        verifying,
        verifyWait,
        allUnwanted,
        zeroByte,
        pausedCompleted,
      ],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      criteria: ReclaimCriteria(),
      now: Self.now
    )

    #expect(report.candidates.map(\.id) == [TorrentID("t7")])
    #expect(report.exclusions.downloadingOrVerifyingCount == 6)
    #expect(report.exclusions.hitAndRunProtectedCount == 0)
  }

  @Test("Low-seeder and unknown-seeder orphan protection")
  func seederFilteringAndMultiTrackerMax() {
    let lowSeeders = Self.makeTorrent(id: 1, seederCount: 4)
    let unknownSeeders = Self.makeTorrent(id: 2, seederCount: -1)
    let noTrackers = Self.makeTorrent(id: 3, trackerStats: [])
    let multiTracker = Self.makeTorrent(
      id: 4,
      trackerStats: [
        TrackerStat(id: 1, announce: "https://t1.example.org/announce", seederCount: 2),
        TrackerStat(id: 2, announce: "https://t2.example.org/announce", seederCount: 15),
        TrackerStat(id: 3, announce: "https://t3.example.org/announce", seederCount: -1),
      ]
    )

    let policy = HitAndRunPolicy(isEnabled: false)
    let defaultReport = SeedingReclaimer.evaluate(
      torrents: [lowSeeders, unknownSeeders, noTrackers, multiTracker],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minSeeders: 5, includeUnknownSeederCount: false),
      now: Self.now
    )
    #expect(defaultReport.candidates.map(\.id) == [TorrentID("t4")])
    #expect(defaultReport.candidates.first?.seederCount == 15)
    #expect(defaultReport.exclusions.filteredOutCount == 3)

    let includeUnknownReport = SeedingReclaimer.evaluate(
      torrents: [lowSeeders, unknownSeeders, noTrackers, multiTracker],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minSeeders: 5, includeUnknownSeederCount: true),
      now: Self.now
    )
    #expect(
      Set(includeUnknownReport.candidates.map(\.id)) == [
        TorrentID("t2"),
        TorrentID("t3"),
        TorrentID("t4"),
      ]
    )

    let anySeedersReport = SeedingReclaimer.evaluate(
      torrents: [lowSeeders, unknownSeeders, noTrackers, multiTracker],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minSeeders: 0, includeUnknownSeederCount: false),
      now: Self.now
    )
    #expect(
      Set(anySeedersReport.candidates.map(\.id)) == [
        TorrentID("t1"),
        TorrentID("t2"),
        TorrentID("t3"),
        TorrentID("t4"),
      ]
    )
  }

  @Test("Inactivity filtering, timestamp fallbacks, active clamp, and future clock skew")
  func inactivityAndTimestampEdgeCases() {
    let nowTs = Self.now.timeIntervalSince1970
    let oldActivity = Self.makeTorrent(id: 1, activityDate: nowTs - 40 * 86_400)
    let activeTransfer = Self.makeTorrent(
      id: 2,
      rateUpload: 1_024,
      activityDate: nowTs - 90 * 86_400
    )
    let fallbackDoneDate = Self.makeTorrent(
      id: 3,
      addedDate: nowTs - 10 * 86_400,
      doneDate: nowTs - 35 * 86_400,
      activityDate: 0
    )
    let fallbackAddedDate = Self.makeTorrent(
      id: 4,
      addedDate: nowTs - 35 * 86_400,
      doneDate: 0,
      activityDate: 0
    )
    let zeroAllTimestamps = Self.makeTorrent(
      id: 5,
      addedDate: 0,
      doneDate: 0,
      activityDate: 0
    )
    let futureClockSkew = Self.makeTorrent(
      id: 6,
      activityDate: nowTs + 3_600
    )

    let policy = HitAndRunPolicy(isEnabled: false)
    let report30 = SeedingReclaimer.evaluate(
      torrents: [
        oldActivity,
        activeTransfer,
        fallbackDoneDate,
        fallbackAddedDate,
        zeroAllTimestamps,
        futureClockSkew,
      ],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minInactiveDays: 30),
      now: Self.now
    )
    #expect(
      Set(report30.candidates.map(\.id)) == [TorrentID("t1"), TorrentID("t3"), TorrentID("t4")]
    )
    #expect(SeedingReclaimer.inactivitySeconds(for: activeTransfer, now: Self.now) == 0)
    #expect(SeedingReclaimer.inactivitySeconds(for: zeroAllTimestamps, now: Self.now) == nil)
    #expect(SeedingReclaimer.inactivitySeconds(for: futureClockSkew, now: Self.now) == 0)

    let report60 = SeedingReclaimer.evaluate(
      torrents: [oldActivity],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minInactiveDays: 60),
      now: Self.now
    )
    #expect(report60.candidates.isEmpty)

    let reportAny = SeedingReclaimer.evaluate(
      torrents: [zeroAllTimestamps, futureClockSkew],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minInactiveDays: 0),
      now: Self.now
    )
    #expect(Set(reportAny.candidates.map(\.id)) == [TorrentID("t5"), TorrentID("t6")])
  }

  @Test("Size, ratio, partial sizeWhenDone, and ReclaimCriteria sanitization")
  func sizeRatioAndCriteriaSanitization() throws {
    let partialSize = Self.makeTorrent(
      id: 1,
      totalSize: 50 * Self.gib,
      sizeWhenDone: 4 * Self.gib,
      leftUntilDone: 0
    )
    let infiniteRatioMinusTwo = Self.makeTorrent(id: 2, uploadRatio: -2.0)
    let infiniteRatioPosInf = Self.makeTorrent(id: 3, uploadRatio: .infinity)
    let nanRatio = Self.makeTorrent(id: 4, uploadRatio: .nan)
    let unavailableRatio = Self.makeTorrent(id: 5, uploadRatio: -1.0)

    let policy = HitAndRunPolicy(isEnabled: false)
    let report = SeedingReclaimer.evaluate(
      torrents: [
        partialSize, infiniteRatioMinusTwo, infiniteRatioPosInf, nanRatio, unavailableRatio,
      ],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minSizeBytes: 5 * Self.gib, minRatio: 5.0),
      now: Self.now
    )
    #expect(Set(report.candidates.map(\.id)) == [TorrentID("t2"), TorrentID("t3")])

    let sanitized = ReclaimCriteria(
      minInactiveDays: -5,
      minSizeBytes: -100,
      minSeeders: -3,
      includeUnknownSeederCount: true,
      minRatio: .nan,
      trackerHostFilter: "https://user:secret@Tracker.Example.ORG:8443/announce?passkey=p123"
    )
    #expect(sanitized.minInactiveDays == 0)
    #expect(sanitized.minSizeBytes == 0)
    #expect(sanitized.minSeeders == 0)
    #expect(sanitized.minRatio == 0.0)
    #expect(sanitized.trackerHostFilter == "tracker.example.org")

    let data = try JSONEncoder().encode(sanitized)
    let decoded = try JSONDecoder().decode(ReclaimCriteria.self, from: data)
    #expect(decoded.minInactiveDays == 0)
    #expect(decoded.includeUnknownSeederCount == true)
    #expect(decoded.trackerHostFilter == nil)
  }

  @Test("Scoring bounds, sort options, saturating totals, and storage path selection")
  func scoringSortingAndOverflowSafety() {
    let hugeA = Self.makeTorrent(
      id: 1,
      name: "Alpha",
      totalSize: Int64.max - 1_000,
      uploadRatio: 10.0,
      activityDate: Self.now.timeIntervalSince1970 - 120 * 86_400,
      seederCount: 100
    )
    let hugeB = Self.makeTorrent(
      id: 2,
      name: "Beta",
      totalSize: 20 * Self.gib,
      uploadRatio: 2.0,
      activityDate: Self.now.timeIntervalSince1970 - 40 * 86_400,
      seederCount: 10
    )

    let report = SeedingReclaimer.evaluate(
      torrents: [hugeA, hugeB],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      criteria: ReclaimCriteria(),
      now: Self.now
    )

    for candidate in report.candidates {
      #expect(candidate.score.isFinite)
      #expect(candidate.score >= 0.0 && candidate.score <= 100.0)
    }

    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    #expect(report.totalReclaimableBytes == Int64.max)
    #expect(report.selectedReclaimableBytes(for: [id1, id2]) == Int64.max)
    #expect(
      report.projectedFreeSpaceBytes(currentFreeBytes: 500, selectedIDs: [id1]) == Int64.max - 500
    )
    #expect(
      report.projectedFreeSpaceBytes(currentFreeBytes: 2_000, selectedIDs: [id1]) == Int64.max)
    #expect(report.projectedFreeSpaceBytes(currentFreeBytes: nil, selectedIDs: [id1]) == nil)

    let bySizeAsc = report.sortedCandidates(by: .size, ascending: true)
    #expect(bySizeAsc.map(\.id) == [id2, id1])

    let bySeedersDesc = report.sortedCandidates(by: .seeders, ascending: false)
    #expect(bySeedersDesc.map(\.id) == [id1, id2])

    let byInactivityDesc = report.sortedCandidates(by: .inactivity, ascending: false)
    #expect(byInactivityDesc.map(\.id) == [id1, id2])

    let byRatioAsc = report.sortedCandidates(by: .ratio, ascending: true)
    #expect(byRatioAsc.map(\.id) == [id2, id1])

    let tDir1 = Self.makeTorrent(id: 10, downloadDir: "/pool/a")
    let tDir2 = Self.makeTorrent(id: 11, downloadDir: "/pool/b")
    let tDir3 = Self.makeTorrent(id: 12, downloadDir: "/pool/b")
    #expect(
      SeedingReclaimer.primaryStoragePath(
        sessionDownloadDir: "/session/dir",
        torrents: [tDir1, tDir2, tDir3],
        presets: ["/preset/dir"]
      ) == "/session/dir"
    )
    #expect(
      SeedingReclaimer.primaryStoragePath(
        sessionDownloadDir: "",
        torrents: [tDir1, tDir2, tDir3],
        presets: ["/preset/dir"]
      ) == "/pool/b"
    )
    #expect(
      SeedingReclaimer.primaryStoragePath(
        sessionDownloadDir: nil,
        torrents: [],
        presets: ["/preset/dir"]
      ) == "/preset/dir"
    )
  }

  @Test("Tracker hosts strip passkeys, credentials, and query params")
  func passkeyRedactionInReport() {
    let secretURL =
      "https://user:supersecret@tracker.private.org:8443/announce.php?passkey=deadbeef123456"
    let candidate = Self.makeTorrent(id: 1, uploadRatio: 2.0, trackerHost: secretURL)
    let locked = Self.makeTorrent(
      id: 2,
      uploadRatio: 0.1,
      secondsSeeding: 60,
      isPrivate: true,
      trackerHost: secretURL
    )

    let report = SeedingReclaimer.evaluate(
      torrents: [candidate, locked],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: true),
      criteria: ReclaimCriteria(),
      now: Self.now
    )

    let candidateHost = report.candidates.first?.displayTrackerHost ?? ""
    let lockedHost = report.lockedHitAndRun.first?.displayTrackerHost ?? ""
    #expect(candidateHost == "tracker.private.org")
    #expect(lockedHost == "tracker.private.org")
    #expect(!candidateHost.contains("deadbeef"))
    #expect(!candidateHost.contains("supersecret"))
    #expect(!lockedHost.contains("passkey"))
    #expect(report.availableTrackerHosts == ["tracker.private.org"])
  }

  @Test("AppState persists ReclaimCriteria, manages modal lifecycle, and builds safe removal")
  @MainActor
  func appStatePersistenceModalLifecycleAndRemovalRequest() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "reclaimerAppState")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let nowTs = Self.now.timeIntervalSince1970
    let torrentsJSON = """
      [
        {
          "id": 101,
          "name": "Cleared.Candidate.mkv",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 10737418240,
          "sizeWhenDone": 10737418240,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 2.5,
          "uploadedEver": 26843545600,
          "downloadedEver": 10737418240,
          "downloadDir": "/Volumes/PT/Media",
          "addedDate": \(nowTs - 60 * 86400),
          "doneDate": \(nowTs - 59 * 86400),
          "activityDate": \(nowTs - 45 * 86400),
          "secondsSeeding": 360000,
          "isPrivate": true,
          "trackerStats": [
            {
              "id": 1,
              "announce": "https://pt.example.org/announce?passkey=abc",
              "host": "pt.example.org",
              "seederCount": 12
            }
          ]
        },
        {
          "id": 102,
          "name": "Protected.Torrent.mkv",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 10737418240,
          "sizeWhenDone": 10737418240,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.1,
          "uploadedEver": 1073741824,
          "downloadedEver": 10737418240,
          "downloadDir": "/Volumes/PT/Media",
          "addedDate": \(nowTs - 60 * 86400),
          "doneDate": \(nowTs - 59 * 86400),
          "activityDate": \(nowTs - 45 * 86400),
          "secondsSeeding": 600,
          "isPrivate": true,
          "trackerStats": [
            {
              "id": 2,
              "announce": "https://pt.example.org/announce?passkey=abc",
              "host": "pt.example.org",
              "seederCount": 12
            }
          ]
        }
      ]
      """

    var openerCalls = 0
    let state = AppState(
      transport: ReclaimerMockTransport(torrentsJSON: torrentsJSON),
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { Self.now },
      mainWindowOpener: { openerCalls += 1 }
    )
    state.reclaimCriteria = ReclaimCriteria(
      minInactiveDays: 60,
      minSizeBytes: 20 * Self.gib,
      minSeeders: 10,
      includeUnknownSeederCount: true,
      minRatio: 2.0
    )

    let reloaded = AppState(userDefaults: defaults, autoStartPolling: false)
    #expect(reloaded.reclaimCriteria.minInactiveDays == 60)
    #expect(reloaded.reclaimCriteria.minSizeBytes == 20 * Self.gib)
    #expect(reloaded.reclaimCriteria.minSeeders == 10)
    #expect(reloaded.reclaimCriteria.includeUnknownSeederCount == true)
    #expect(reloaded.reclaimCriteria.minRatio == 2.0)

    state.reclaimCriteria = ReclaimCriteria()
    await state.refresh(forceSessionFetch: true)

    let report = state.reclaimReport(now: Self.now)
    let id101 = TorrentID.fallback(transmissionID: 101)
    let id102 = TorrentID.fallback(transmissionID: 102)
    #expect(report.candidates.map(\.id) == [id101])
    #expect(report.lockedHitAndRun.map(\.id) == [id102])

    let clearedRequest = try #require(
      state.makeReclaimRemovalRequest(for: [id101], in: report)
    )
    #expect(clearedRequest.torrentIDs == [id101])
    #expect(clearedRequest.defaultDeleteLocalData == true)

    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 500,
        targetRatio: 5.0,
        conditionMode: .both
      )
    )
    let suddenlyProtectedRequest = try #require(
      state.makeReclaimRemovalRequest(for: [id101], in: report)
    )
    #expect(suddenlyProtectedRequest.defaultDeleteLocalData == false)

    // Modal overlap guard and closed-window deferral
    state.openKeyboardShortcutsSheet()
    #expect(state.isAnyModalSheetPresented)
    state.openDiskReclaimerSheet()
    #expect(!state.isDiskReclaimerPresented)
    state.isKeyboardShortcutsPresented = false
    state.handleModalSheetDismissed()

    state.setMainWindowOpen(false)
    let openersBefore = openerCalls
    state.openDiskReclaimerSheet()
    #expect(!state.isDiskReclaimerPresented)
    #expect(state.hasPendingMainWindowSheet)
    #expect(openerCalls == openersBefore + 1)

    state.setMainWindowOpen(true)
    #expect(state.isDiskReclaimerPresented)
    #expect(state.isAnyModalSheetPresented)

    state.setMainWindowOpen(false)
    #expect(!state.isDiskReclaimerPresented)
    #expect(!state.isAnyModalSheetPresented)
  }

  @Test("Disk Reclaimer localizations render cleanly in en, es, and zh-Hans")
  func localizationCoverage() {
    L10n.withLanguageMode(.english) {
      #expect(L10n.string("Disk Reclaimer") == "Disk Reclaimer")
      #expect(L10n.string("Safety Guardrails") == "Safety Guardrails")
      #expect(L10n.string("No H&R Rule") == "No H&R Rule")
      #expect(L10n.format("Estimated %@ to reclaim", "10 GB") == "Estimated 10 GB to reclaim")
      #expect(ReclaimSortOption.score.localizedTitle == "Reclaim Score")
      #expect(ReclaimInactivityPreset.days30.localizedTitle == "30d")
    }

    L10n.withLanguageMode(.spanish) {
      #expect(L10n.string("Disk Reclaimer") == "Liberador de disco")
      #expect(L10n.string("Safety Guardrails") == "Protecciones de seguridad")
      #expect(L10n.string("No H&R Rule") == "Sin regla H&R")
      #expect(L10n.format("Estimated %@ to reclaim", "10 GB") == "Estimado 10 GB por liberar")
      #expect(ReclaimSortOption.score.localizedTitle == "Puntuación de limpieza")
      #expect(ReclaimInactivityPreset.days30.localizedTitle == "30 d")
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(L10n.string("Disk Reclaimer") == "磁盘空间清理助手")
      #expect(L10n.string("Safety Guardrails") == "安全防护")
      #expect(L10n.string("No H&R Rule") == "无 H&R 规则")
      #expect(L10n.format("Estimated %@ to reclaim", "10 GB") == "预计可释放 10 GB")
      #expect(ReclaimSortOption.score.localizedTitle == "清理评分")
      #expect(ReclaimInactivityPreset.days30.localizedTitle == "30 天")
    }
  }

  @Test("Cross-seeded candidates deduplicate reclaimable bytes and surface H&R siblings")
  func crossSeedDeduplicationAndProtectedSiblings() {
    let tenGiB: Int64 = 10 * 1_073_741_824
    let fiveGiB: Int64 = 5 * 1_073_741_824

    let seedA = Self.makeTorrent(
      id: 1,
      name: "Shared.Release",
      totalSize: tenGiB,
      uploadRatio: 2.5,
      downloadDir: "/pool/media",
      trackerHost: "https://tracker-a.org/announce"
    )
    let seedB = Self.makeTorrent(
      id: 2,
      name: "Shared.Release",
      totalSize: tenGiB,
      uploadRatio: 3.0,
      downloadDir: "/pool/media/",
      trackerHost: "https://tracker-b.org/announce"
    )

    let pairReport = SeedingReclaimer.evaluate(
      torrents: [seedA, seedB],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    #expect(pairReport.candidates.count == 2)
    #expect(pairReport.totalReclaimableBytes == tenGiB)
    #expect(pairReport.selectedReclaimableBytes(for: [id1]) == 0)
    #expect(
      pairReport.projectedFreeSpaceBytes(currentFreeBytes: fiveGiB, selectedIDs: [id1]) == fiveGiB)
    #expect(pairReport.selectedReclaimableBytes(for: [id1, id2]) == tenGiB)
    #expect(
      pairReport.projectedFreeSpaceBytes(currentFreeBytes: fiveGiB, selectedIDs: [id1, id2])
        == fiveGiB + tenGiB
    )
    #expect(pairReport.crossSeedCandidateCount == 2)
    #expect(pairReport.candidates.allSatisfy { $0.crossSeedSiblingCount == 1 })
    #expect(pairReport.candidates.allSatisfy { !$0.hasProtectedCrossSeedSibling })

    // Candidate sharing nested root-prefix path with an H&R-protected sibling
    let protectedSibling = Self.makeTorrent(
      id: 3,
      name: "episode01.mkv",
      totalSize: tenGiB,
      uploadRatio: 0.1,
      downloadDir: "/pool/media/Shared.Release",
      secondsSeeding: 60,
      isPrivate: true,
      trackerHost: "https://tracker-c.org/announce"
    )
    let protectedReport = SeedingReclaimer.evaluate(
      torrents: [seedA, protectedSibling],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: true),
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    #expect(protectedReport.candidates.count == 1)
    let candidate = protectedReport.candidates[0]
    #expect(candidate.crossSeedSiblingCount == 1)
    #expect(candidate.hasProtectedCrossSeedSibling)
    #expect(protectedReport.totalReclaimableBytes == 0)
    #expect(protectedReport.selectedReclaimableBytes(for: [TorrentID("t1")]) == 0)

    // Estimated reclaimable bytes helper used by RemoveTorrentConfirmationSheet
    #expect(
      SeedingReclaimer.estimatedReclaimableBytes(
        for: [seedA, seedB],
        allTorrents: [seedA, seedB]
      ) == tenGiB
    )
    #expect(
      SeedingReclaimer.estimatedReclaimableBytes(
        for: [seedA],
        allTorrents: [seedA, seedB]
      ) == 0
    )
  }

  @Test("AppState.makeReclaimRemovalRequest disables defaultDeleteLocalData on cross-seed")
  @MainActor
  func makeReclaimRemovalRequestChecksCrossSeed() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "reclaimerCrossSeedReq")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let nowTs = Self.now.timeIntervalSince1970
    let torrentsJSON = """
      [
        {
          "id": 201,
          "name": "CrossSeed.Pack",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 10737418240,
          "sizeWhenDone": 10737418240,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 2.5,
          "uploadedEver": 26843545600,
          "downloadedEver": 10737418240,
          "downloadDir": "/Volumes/PT/Media",
          "addedDate": \(nowTs - 60 * 86400),
          "doneDate": \(nowTs - 59 * 86400),
          "activityDate": \(nowTs - 45 * 86400),
          "secondsSeeding": 360000,
          "isPrivate": true,
          "trackerStats": [{"id": 1, "announce": "https://a.org/announce", "seederCount": 10}]
        },
        {
          "id": 202,
          "name": "CrossSeed.Pack",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 10737418240,
          "sizeWhenDone": 10737418240,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 0.1,
          "uploadedEver": 1073741824,
          "downloadedEver": 10737418240,
          "downloadDir": "/Volumes/PT/Media",
          "addedDate": \(nowTs - 60 * 86400),
          "doneDate": \(nowTs - 59 * 86400),
          "activityDate": \(nowTs - 45 * 86400),
          "secondsSeeding": 60,
          "isPrivate": true,
          "trackerStats": [{"id": 2, "announce": "https://b.org/announce", "seederCount": 10}]
        }
      ]
      """
    let state = AppState(
      transport: ReclaimerMockTransport(torrentsJSON: torrentsJSON),
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { Self.now }
    )
    await state.refresh(forceSessionFetch: true)
    let report = state.reclaimReport()
    let request = try #require(
      state.makeReclaimRemovalRequest(for: [.fallback(transmissionID: 201)], in: report)
    )
    #expect(!request.defaultDeleteLocalData)
  }

  @Test("primaryStoragePath normalizes trailing slashes when tallying directories")
  func primaryStoragePathNormalizesTrailingSlashes() {
    let t1 = Self.makeTorrent(id: 1, downloadDir: "/pool/b/")
    let t2 = Self.makeTorrent(id: 2, downloadDir: "/pool/b")
    let t3 = Self.makeTorrent(id: 3, downloadDir: "/pool/a")
    #expect(
      SeedingReclaimer.primaryStoragePath(
        sessionDownloadDir: nil,
        torrents: [t1, t2, t3],
        presets: []
      ) == "/pool/b"
    )
  }

  @Test("Verifying and incomplete H&R cross-seed siblings mark candidates as protected")
  func verifyingAndPendingCompletionCrossSeedSiblings() {
    let tenGiB: Int64 = 10 * Self.gib
    let fiveGiB: Int64 = 5 * Self.gib
    let policy = HitAndRunPolicy(isEnabled: true)

    let completedCandidate = Self.makeTorrent(
      id: 1,
      name: "Shared.Movie.1080p",
      totalSize: tenGiB,
      uploadRatio: 2.5,
      downloadDir: "/pool/media",
      secondsSeeding: 200 * 3_600,
      isPrivate: true,
      trackerHost: "https://tracker-a.org/announce"
    )

    // (a) Completed H&R-protected siblings undergoing verification (.check and .checkWait)
    for (offset, verifyStatus) in [TorrentStatus.check, .checkWait].enumerated() {
      let verifyingSibling = Self.makeTorrent(
        id: 10 + offset,
        name: "Shared.Movie.1080p",
        status: verifyStatus,
        totalSize: tenGiB,
        uploadRatio: 0.1,
        downloadDir: "/pool/media",
        secondsSeeding: 60,
        isPrivate: true,
        trackerHost: "https://tracker-b.org/announce"
      )
      #expect(policy.evaluate(for: verifyingSibling).status == .protected)

      let report = SeedingReclaimer.evaluate(
        torrents: [completedCandidate, verifyingSibling],
        hitAndRunPolicy: policy,
        criteria: ReclaimCriteria(),
        now: Self.now
      )
      #expect(report.candidates.count == 1)
      #expect(report.candidates[0].hasProtectedCrossSeedSibling)
      #expect(report.candidates[0].crossSeedSiblingCount == 1)
      #expect(report.protectedCrossSeedSiblingCandidateCount == 1)
      #expect(report.exclusions.downloadingOrVerifyingCount == 1)
      #expect(report.exclusions.hitAndRunProtectedCount == 0)
      #expect(report.lockedHitAndRun.isEmpty)
      #expect(report.exclusions.totalExcludedCount == 1)
      #expect(report.totalReclaimableBytes == 0)
    }

    // (b) Incomplete partially downloaded H&R sibling (.pendingCompletion with downloaded data)
    let partialSibling = Self.makeTorrent(
      id: 20,
      name: "Shared.Movie.1080p",
      status: .download,
      percentDone: 0.5,
      totalSize: tenGiB,
      leftUntilDone: fiveGiB,
      uploadRatio: 0.0,
      uploadedEver: 0,
      downloadedEver: fiveGiB,
      downloadDir: "/pool/media",
      secondsSeeding: 0,
      isPrivate: true,
      trackerHost: "https://tracker-c.org/announce"
    )
    let partialEval = policy.evaluate(for: partialSibling)
    #expect(partialEval.status == .pendingCompletion)
    #expect(partialEval.requiresRemovalWarning)

    let partialReport = SeedingReclaimer.evaluate(
      torrents: [completedCandidate, partialSibling],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    #expect(partialReport.candidates.count == 1)
    #expect(partialReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(partialReport.candidates[0].crossSeedSiblingCount == 1)
    #expect(partialReport.protectedCrossSeedSiblingCandidateCount == 1)
    #expect(partialReport.exclusions.downloadingOrVerifyingCount == 1)
    #expect(partialReport.exclusions.hitAndRunProtectedCount == 0)
    #expect(partialReport.lockedHitAndRun.isEmpty)
    #expect(partialReport.exclusions.totalExcludedCount == 1)
    #expect(partialReport.totalReclaimableBytes == fiveGiB)

    // (c) Zero-byte private .pendingCompletion sibling stays fail-closed without locking UI list
    let zeroBytePrivateSibling = Self.makeTorrent(
      id: 25,
      name: "Shared.Movie.1080p",
      status: .download,
      percentDone: 0.0,
      totalSize: tenGiB,
      leftUntilDone: tenGiB,
      uploadRatio: 0.0,
      uploadedEver: 0,
      downloadedEver: 0,
      downloadDir: "/pool/media",
      secondsSeeding: 0,
      isPrivate: true,
      trackerHost: "https://tracker-d.org/announce"
    )
    let zeroByteEval = policy.evaluate(for: zeroBytePrivateSibling)
    #expect(zeroByteEval.status == .pendingCompletion)
    #expect(!zeroByteEval.requiresRemovalWarning)

    let zeroByteReport = SeedingReclaimer.evaluate(
      torrents: [completedCandidate, zeroBytePrivateSibling],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    #expect(zeroByteReport.candidates.count == 1)
    #expect(zeroByteReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(zeroByteReport.exclusions.downloadingOrVerifyingCount == 1)
    #expect(zeroByteReport.exclusions.hitAndRunProtectedCount == 0)
    #expect(zeroByteReport.lockedHitAndRun.isEmpty)

    // (d) Negative controls: satisfied verifying private sibling and incomplete public sibling
    let satisfiedVerifying = Self.makeTorrent(
      id: 30,
      name: "Shared.Movie.1080p",
      status: .check,
      totalSize: tenGiB,
      uploadRatio: 2.5,
      downloadDir: "/pool/media",
      secondsSeeding: 200 * 3_600,
      isPrivate: true,
      trackerHost: "https://tracker-e.org/announce"
    )
    #expect(policy.evaluate(for: satisfiedVerifying).status == .satisfied)
    let satisfiedReport = SeedingReclaimer.evaluate(
      torrents: [completedCandidate, satisfiedVerifying],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    #expect(satisfiedReport.candidates.count == 1)
    #expect(!satisfiedReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(satisfiedReport.exclusions.downloadingOrVerifyingCount == 1)
    #expect(satisfiedReport.exclusions.hitAndRunProtectedCount == 0)

    let incompletePublic = Self.makeTorrent(
      id: 31,
      name: "Shared.Movie.1080p",
      status: .download,
      percentDone: 0.4,
      totalSize: tenGiB,
      leftUntilDone: 6 * Self.gib,
      uploadRatio: 0.0,
      uploadedEver: 0,
      downloadedEver: 4 * Self.gib,
      downloadDir: "/pool/media",
      secondsSeeding: 0,
      isPrivate: false,
      trackerHost: "https://public.example.org/announce"
    )
    #expect(policy.evaluate(for: incompletePublic).status == .notApplicable)
    let publicReport = SeedingReclaimer.evaluate(
      torrents: [completedCandidate, incompletePublic],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    #expect(publicReport.candidates.count == 1)
    #expect(!publicReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(publicReport.exclusions.downloadingOrVerifyingCount == 1)
    #expect(publicReport.exclusions.hitAndRunProtectedCount == 0)

    // (e) Mixed group with verifying, partial, and completed locked H&R siblings: no double count
    let completedLocked = Self.makeTorrent(
      id: 40,
      name: "Shared.Movie.1080p",
      status: .seed,
      totalSize: tenGiB,
      uploadRatio: 0.1,
      downloadDir: "/pool/media",
      secondsSeeding: 60,
      isPrivate: true,
      trackerHost: "https://tracker-f.org/announce"
    )
    let verifyingLocked = Self.makeTorrent(
      id: 41,
      name: "Shared.Movie.1080p",
      status: .check,
      totalSize: tenGiB,
      uploadRatio: 0.1,
      downloadDir: "/pool/media",
      secondsSeeding: 60,
      isPrivate: true,
      trackerHost: "https://tracker-g.org/announce"
    )
    let mixedReport = SeedingReclaimer.evaluate(
      torrents: [completedCandidate, verifyingLocked, partialSibling, completedLocked],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(),
      now: Self.now
    )
    #expect(mixedReport.candidates.count == 1)
    #expect(mixedReport.candidates[0].hasProtectedCrossSeedSibling)
    #expect(mixedReport.candidates[0].crossSeedSiblingCount == 3)
    #expect(mixedReport.exclusions.totalTorrentCount == 4)
    #expect(mixedReport.exclusions.downloadingOrVerifyingCount == 2)
    #expect(mixedReport.exclusions.hitAndRunProtectedCount == 1)
    #expect(mixedReport.lockedHitAndRun.map(\.id) == [completedLocked.id])
    #expect(mixedReport.exclusions.totalExcludedCount == 3)
    #expect(
      mixedReport.candidates.count + mixedReport.exclusions.totalExcludedCount
        == mixedReport.exclusions.totalTorrentCount
    )
  }
}
