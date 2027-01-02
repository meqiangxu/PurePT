import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 345 Tracker Failure Grouping")
struct Issue345TrackerFailureGroupingTests {
  private static func makeInfoHash(index: Int) -> String {
    String(format: "%040x", index + 1)
  }

  private static func makeTorrent(
    index: Int,
    name: String? = nil,
    error: Int = 0,
    errorString: String = "",
    trackerStats: [TrackerStat]
  ) -> Torrent {
    let hash = makeInfoHash(index: index)
    return Torrent(
      id: TorrentID(hash),
      transmissionID: index + 1,
      name: name ?? "Torrent \(index)",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_024,
      downloadedEver: 1_024,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: trackerStats
    )
  }

  @Test("Temporary outage across 500 torrents groups into one incident and resolves on recovery")
  func temporaryOutage500Torrents() {
    let serverID = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = t0.addingTimeInterval(60)
    let t2 = t0.addingTimeInterval(180)
    var tracker = TrackerFailureTracker(siteOutageThreshold: 3)

    let outageInputs = (0..<500).map { index in
      TrackerFailureTaskInput(
        serverID: serverID,
        serverName: "Main Box",
        torrent: Self.makeTorrent(
          index: index,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://tracker.example.org/announce?passkey=secret123",
              host: "tracker.example.org",
              lastAnnounceSucceeded: false,
              lastAnnounceResult: "HTTP 502 Bad Gateway",
              lastAnnounceTime: t0.timeIntervalSince1970,
              hasAnnounced: true
            )
          ]
        ),
        observedAt: t0
      )
    }

    let first = tracker.recordObservation(inputs: outageInputs, now: t0)
    #expect(first.groups.count == 1)
    let group = first.groups[0]
    #expect(group.site == "tracker.example.org")
    #expect(group.serverID == serverID)
    #expect(group.cause == .temporaryTransportFailure)
    #expect(group.incidentKind == .siteOutage)
    #expect(group.affectedCount == 500)
    #expect(group.firstObservedAt == t0)
    #expect(group.lastObservedAt == t0)
    #expect(group.removalCandidateTasks.isEmpty)
    #expect(group.recommendedActions == [.retryWithCooldown])
    #expect(!group.redactedEvidence.contains("secret123"))

    // Second observation preserves firstObservedAt and updates lastObservedAt.
    let secondInputs = outageInputs.map { input in
      TrackerFailureTaskInput(
        serverID: input.serverID,
        serverName: input.serverName,
        torrent: input.torrent,
        observedAt: t1
      )
    }
    let second = tracker.recordObservation(inputs: secondInputs, now: t1)
    #expect(second.groups.count == 1)
    #expect(second.groups[0].firstObservedAt == t0)
    #expect(second.groups[0].lastObservedAt == t1)

    // Recovery resolves the outage cleanly while keeping no phantom groups.
    let recoveredInputs = (0..<500).map { index in
      TrackerFailureTaskInput(
        serverID: serverID,
        serverName: "Main Box",
        torrent: Self.makeTorrent(
          index: index,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://tracker.example.org/announce",
              host: "tracker.example.org",
              lastAnnounceSucceeded: true,
              lastAnnounceResult: "Success",
              lastAnnounceTime: t2.timeIntervalSince1970,
              hasAnnounced: true
            )
          ]
        ),
        observedAt: t2
      )
    }
    let third = tracker.recordObservation(inputs: recoveredInputs, now: t2)
    #expect(third.groups.isEmpty)
    #expect(third.resolvedGroupKeys == [group.id])
  }

  @Test("Mixed healthy and rejected tracker list does not mark torrent eligible for removal")
  func mixedHealthyAndRejectedTrackers() {
    let serverID = UUID()
    let now = Date(timeIntervalSince1970: 1_700_000_500)
    var tracker = TrackerFailureTracker()

    let torrent = Self.makeTorrent(
      index: 1,
      name: "Multi-Tracker Release",
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://good.example.net/announce",
          host: "good.example.net",
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: now.timeIntervalSince1970 - 30,
          hasAnnounced: true
        ),
        TrackerStat(
          id: 1,
          announce: "https://dead.example.org/announce",
          host: "dead.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Unregistered torrent",
          lastAnnounceTime: now.timeIntervalSince1970,
          hasAnnounced: true
        ),
      ]
    )

    let snapshot = tracker.recordObservation(
      inputs: [
        TrackerFailureTaskInput(
          serverID: serverID,
          serverName: "Seedbox",
          torrent: torrent,
          observedAt: now
        )
      ],
      now: now
    )

    #expect(snapshot.groups.count == 1)
    let group = snapshot.groups[0]
    #expect(group.cause == .explicitRemoval)
    #expect(group.incidentKind == .perTaskException)
    #expect(group.tasks.count == 1)
    #expect(group.tasks[0].hasHealthyTracker)
    #expect(!group.tasks[0].isRemovalCandidateEligible)
    #expect(group.removalCandidateTasks.isEmpty)
    #expect(!group.recommendedActions.contains(.reviewRemovalCandidates))
  }

  @Test("Passkey rotation redacts secret tokens and recommends tracker replacement")
  func passkeyRotationRedactsEvidence() {
    let serverID = UUID()
    let now = Date(timeIntervalSince1970: 1_700_001_000)
    var tracker = TrackerFailureTracker()
    let secretKey = "deadbeefcafebabe0123456789abcdef"

    let torrent = Self.makeTorrent(
      index: 4,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://site.example.org/\(secretKey)/announce",
          host: "site.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Invalid passkey \(secretKey) on /announce?passkey=\(secretKey)",
          lastAnnounceTime: now.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )

    let snapshot = tracker.recordObservation(
      inputs: [
        TrackerFailureTaskInput(
          serverID: serverID,
          serverName: "Box A",
          torrent: torrent,
          observedAt: now
        )
      ],
      now: now
    )

    #expect(snapshot.groups.count == 1)
    let group = snapshot.groups[0]
    #expect(group.cause == .passkeyOrAuthRejection)
    #expect(!group.redactedEvidence.contains(secretKey))
    #expect(group.recommendedActions.contains(.openTrackerReplaceSheet))
    #expect(!group.recommendedActions.contains(.reviewRemovalCandidates))
  }

  @Test("Site outage recovery preserves per-task explicit removal exceptions")
  func outageResolutionPreservesPerTaskException() {
    let serverID = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_002_000)
    let t1 = t0.addingTimeInterval(120)
    var tracker = TrackerFailureTracker(siteOutageThreshold: 2)

    let outage1 = Self.makeTorrent(
      index: 10,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://a.example.org/announce",
          host: "a.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Could not connect to server",
          lastAnnounceTime: t0.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )
    let outage2 = Self.makeTorrent(
      index: 11,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://a.example.org/announce",
          host: "a.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Could not connect to server",
          lastAnnounceTime: t0.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )
    let removed = Self.makeTorrent(
      index: 12,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://a.example.org/announce",
          host: "a.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Torrent has been deleted",
          lastAnnounceTime: t0.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )

    let s1 = tracker.recordObservation(
      inputs: [outage1, outage2, removed].map {
        TrackerFailureTaskInput(serverID: serverID, serverName: "S1", torrent: $0, observedAt: t0)
      },
      now: t0
    )
    #expect(s1.groups.count == 2)
    #expect(s1.groups.contains { $0.incidentKind == .siteOutage })
    #expect(
      s1.groups.contains {
        $0.cause == .explicitRemoval && $0.incidentKind == .perTaskException
      }
    )

    let recovered1 = Self.makeTorrent(
      index: 10,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://a.example.org/announce",
          host: "a.example.org",
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: t1.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )
    let recovered2 = Self.makeTorrent(
      index: 11,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://a.example.org/announce",
          host: "a.example.org",
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: t1.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )

    let s2 = tracker.recordObservation(
      inputs: [recovered1, recovered2, removed].map {
        TrackerFailureTaskInput(serverID: serverID, serverName: "S1", torrent: $0, observedAt: t1)
      },
      now: t1
    )
    #expect(s2.resolvedGroupKeys.count == 1)
    #expect(s2.resolvedGroupKeys[0].cause == .temporaryTransportFailure)
    #expect(s2.groups.count == 1)
    #expect(s2.groups[0].cause == .explicitRemoval)
    #expect(s2.groups[0].tasks.count == 1)
  }

  @Test("Recovery coverage rejects inventory-only rows and requires verified embedded SHA")
  func recoveryCoverageStrictness() {
    let hash = Self.makeInfoHash(index: 20)
    let id = TorrentID(hash)
    let sha = String(repeating: "a", count: 64)

    let missing = TrackerCleanupRecoveryCoverage.evaluate(
      torrentID: id,
      archiveRecords: [],
      verifiedEmbeddedSHAs: []
    )
    #expect(missing == .missingCopy)
    #expect(!missing.hasVerifiedOriginalCopy)

    let inventoryOnly = TaskMetadataRecord(
      taskID: hash,
      infoHashV1: hash,
      infoHashV2: nil,
      wireID: 1,
      name: "Inventory Only",
      downloadDir: "/data",
      fileNames: [],
      totalSize: 100,
      labels: [],
      category: nil,
      autoManaged: nil,
      limits: nil,
      isPrivate: true,
      sanitizedTrackerHosts: ["tracker.example.org"],
      provenance: .liveDaemonInventory,
      status: .inventoryOnly,
      confirmation: .structurallyValid,
      embeddedOriginalSHA256: nil
    )
    let invStatus = TrackerCleanupRecoveryCoverage.evaluate(
      torrentID: id,
      archiveRecords: [inventoryOnly],
      verifiedEmbeddedSHAs: [sha]
    )
    #expect(invStatus == .inventoryOnlyNeedsOriginal)
    #expect(!invStatus.hasVerifiedOriginalCopy)

    let verifiedRecord = TaskMetadataRecord(
      taskID: hash,
      infoHashV1: hash,
      infoHashV2: nil,
      wireID: 1,
      name: "Verified",
      downloadDir: "/data",
      fileNames: [],
      totalSize: 100,
      labels: [],
      category: nil,
      autoManaged: nil,
      limits: nil,
      isPrivate: true,
      sanitizedTrackerHosts: ["tracker.example.org"],
      provenance: .authorizedTaskArchive,
      status: .validatedOriginal,
      confirmation: .independentlyConfirmed,
      embeddedOriginalSHA256: sha
    )
    let missingBlob = TrackerCleanupRecoveryCoverage.evaluate(
      torrentID: id,
      archiveRecords: [verifiedRecord],
      verifiedEmbeddedSHAs: []
    )
    #expect(missingBlob == .inventoryOnlyNeedsOriginal)

    let verified = TrackerCleanupRecoveryCoverage.evaluate(
      torrentID: id,
      archiveRecords: [verifiedRecord],
      verifiedEmbeddedSHAs: [sha]
    )
    #expect(verified == .verifiedArchiveCopy(sha256Hex: sha))
    #expect(verified.hasVerifiedOriginalCopy)

    let fallback = TrackerCleanupRecoveryCoverage.evaluate(
      torrentID: .fallback(transmissionID: 7),
      archiveRecords: [verifiedRecord],
      verifiedEmbeddedSHAs: [sha]
    )
    #expect(fallback == .unresolvedIdentity)
  }

  @Test("Task-only removal policy blocks recovered, protected, and archive-cancelled tasks")
  func taskOnlyRemovalPolicyGuards() {
    let serverID = UUID()
    let now = Date(timeIntervalSince1970: 1_700_003_000)
    let torrent = Self.makeTorrent(
      index: 30,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://t.example.org/announce",
          host: "t.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Unregistered torrent",
          lastAnnounceTime: now.timeIntervalSince1970,
          hasAnnounced: true
        )
      ]
    )
    let task = TrackerFailureTaskRecord(
      serverID: serverID,
      serverName: "Box",
      torrentID: torrent.id,
      torrentName: torrent.name,
      site: "t.example.org",
      cause: .explicitRemoval,
      firstObservedAt: now,
      lastObservedAt: now,
      lastSucceededAt: nil,
      redactedEvidence: "Unregistered torrent",
      dictionaryEntryID: "unregistered_torrent",
      hasHealthyTracker: false
    )

    let recovered = TrackerCleanupRemovalPolicy.evaluateSkipReason(
      task: task,
      liveTorrent: torrent,
      expectedConnectionToken: "tok",
      liveConnectionToken: "tok",
      expectedGeneration: 1,
      liveGeneration: 1,
      isStillFailing: false,
      hitAndRunProtected: false,
      hitAndRunVerified: true,
      isUserRetained: false,
      archiveWasCancelled: false
    )
    #expect(recovered == .recoveredBeforeConfirmation)

    let protected = TrackerCleanupRemovalPolicy.evaluateSkipReason(
      task: task,
      liveTorrent: torrent,
      expectedConnectionToken: "tok",
      liveConnectionToken: "tok",
      expectedGeneration: 1,
      liveGeneration: 1,
      isStillFailing: true,
      hitAndRunProtected: true,
      hitAndRunVerified: true,
      isUserRetained: false,
      archiveWasCancelled: false
    )
    #expect(protected == .hitAndRunProtected)

    let cancelled = TrackerCleanupRemovalPolicy.evaluateSkipReason(
      task: task,
      liveTorrent: torrent,
      expectedConnectionToken: "tok",
      liveConnectionToken: "tok",
      expectedGeneration: 1,
      liveGeneration: 1,
      isStillFailing: true,
      hitAndRunProtected: false,
      hitAndRunVerified: true,
      isUserRetained: false,
      archiveWasCancelled: true
    )
    #expect(cancelled == .archiveCancelled)

    let preview = TrackerCleanupRemovalPreview(items: [], preparedAt: now)
    #expect(!preview.deleteLocalData)

    let unknownOutcome = TrackerCleanupItemOutcome(
      id: TrackerCleanupRemovalItem.ID(serverID: serverID, torrentID: torrent.id),
      serverID: serverID,
      torrentID: torrent.id,
      status: .unknown,
      skipReason: .rpcError(category: .unknown)
    )
    #expect(!TrackerCleanupRemovalPolicy.shouldAutoRetry(outcome: unknownOutcome))
  }

  @Test("Localization keys resolve cleanly under English language mode")
  func localizationSmokeCheck() {
    L10n.withLanguageMode(.english) {
      #expect(TrackerFailureCause.explicitRemoval.localizedTitle == "Explicitly Removed by Tracker")
      #expect(TrackerFailureIncidentKind.siteOutage.localizedLabel == "Site Outage")
      #expect(
        TrackerCleanupRecoveryCoverageStatus.missingCopy.localizedLabel == "No Verified Copy"
      )
    }
  }

  @Test("Observing one server preserves active incidents for other servers")
  func multiServerObservationIsolation() {
    let serverA = UUID()
    let serverB = UUID()
    let now = Date(timeIntervalSince1970: 1_700_004_000)
    var tracker = TrackerFailureTracker(siteOutageThreshold: 2)

    let aInputs = [40, 41].map { index in
      TrackerFailureTaskInput(
        serverID: serverA,
        serverName: "Server A",
        torrent: Self.makeTorrent(
          index: index,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://a.example.org/announce",
              host: "a.example.org",
              lastAnnounceSucceeded: false,
              lastAnnounceResult: "HTTP 503 Service Unavailable",
              lastAnnounceTime: now.timeIntervalSince1970,
              hasAnnounced: true
            )
          ]
        ),
        observedAt: now
      )
    }

    let first = tracker.recordObservation(
      inputs: aInputs,
      observedServerIDs: [serverA],
      now: now
    )
    #expect(first.groups.count == 1)

    let bInputs = [
      TrackerFailureTaskInput(
        serverID: serverB,
        serverName: "Server B",
        torrent: Self.makeTorrent(
          index: 42,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://b.example.org/announce",
              host: "b.example.org",
              lastAnnounceSucceeded: true,
              lastAnnounceResult: "Success",
              lastAnnounceTime: now.timeIntervalSince1970,
              hasAnnounced: true
            )
          ]
        ),
        observedAt: now
      )
    ]

    let second = tracker.recordObservation(
      inputs: bInputs,
      observedServerIDs: [serverB],
      now: now.addingTimeInterval(30)
    )
    #expect(second.resolvedGroupKeys.isEmpty)

    // Observing Server A as healthy resolves Server A's outage explicitly.
    let aRecovered = [40, 41].map { index in
      TrackerFailureTaskInput(
        serverID: serverA,
        serverName: "Server A",
        torrent: Self.makeTorrent(
          index: index,
          trackerStats: [
            TrackerStat(
              id: 0,
              announce: "https://a.example.org/announce",
              host: "a.example.org",
              lastAnnounceSucceeded: true,
              lastAnnounceResult: "Success",
              lastAnnounceTime: now.timeIntervalSince1970 + 60,
              hasAnnounced: true
            )
          ]
        ),
        observedAt: now.addingTimeInterval(60)
      )
    }
    let third = tracker.recordObservation(
      inputs: aRecovered,
      observedServerIDs: [serverA],
      now: now.addingTimeInterval(60)
    )
    #expect(third.resolvedGroupKeys.count == 1)
    #expect(third.resolvedGroupKeys[0].serverID == serverA)
  }

  @Test("Missing local data is emitted independently alongside failing trackers")
  func missingLocalDataIndependentOfTrackerFailure() {
    let serverID = UUID()
    let now = Date(timeIntervalSince1970: 1_700_005_000)
    var tracker = TrackerFailureTracker()

    let torrent = Self.makeTorrent(
      index: 50,
      error: 3,
      errorString: "No data found",
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://t1.example.org/announce",
          host: "t1.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "",
          lastAnnounceTime: now.timeIntervalSince1970,
          hasAnnounced: true
        ),
        TrackerStat(
          id: 1,
          announce: "https://t2.example.org/announce",
          host: "t2.example.org",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Unregistered torrent",
          lastAnnounceTime: now.timeIntervalSince1970,
          hasAnnounced: true
        ),
      ]
    )

    let snapshot = tracker.recordObservation(
      inputs: [
        TrackerFailureTaskInput(
          serverID: serverID,
          serverName: "Box",
          torrent: torrent,
          observedAt: now
        )
      ],
      now: now
    )

    let causes = Set(snapshot.groups.map(\.cause))
    #expect(causes.contains(.missingLocalData))
    #expect(causes.contains(.explicitRemoval))
    #expect(causes.contains(.unknown))

    let failedOutcome = TrackerCleanupItemOutcome(
      id: TrackerCleanupRemovalItem.ID(serverID: serverID, torrentID: torrent.id),
      serverID: serverID,
      torrentID: torrent.id,
      torrentName: torrent.name,
      status: .failed,
      skipReason: .loggingFailed
    )
    let result = TrackerCleanupRemovalResult(
      wasCancelledBeforeRemoval: false,
      outcomes: [failedOutcome]
    )
    #expect(result.failedCount == 1)
    #expect(result.confirmedCount == 0)
  }
}
