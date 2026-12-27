import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

@Suite("Issue #208 Disk Reclaimer Async & Payload Grouping Cache")
struct Issue208DiskReclaimerAsyncTests {
  private final class MutableDateBox: @unchecked Sendable {
    var value: Date
    init(_ value: Date) {
      self.value = value
    }
  }

  private actor AsyncGate {
    private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var hasEntered = false
    private var isReleased = false

    func arriveAndWait() async {
      hasEntered = true
      let waiters = enteredContinuations
      enteredContinuations.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
      if isReleased {
        return
      }
      await withCheckedContinuation { continuation in
        releaseContinuations.append(continuation)
      }
    }

    func waitUntilEntered() async {
      if hasEntered {
        return
      }
      await withCheckedContinuation { continuation in
        enteredContinuations.append(continuation)
      }
    }

    func release() {
      isReleased = true
      let waiters = releaseContinuations
      releaseContinuations.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
    }
  }

  private actor BuildCounter {
    private var count = 0
    func increment() {
      count += 1
    }
    func value() -> Int {
      count
    }
  }

  private actor ActorFlag {
    private var flag = true
    func set(_ value: Bool) {
      flag = value
    }
    func value() -> Bool {
      flag
    }
  }

  private static let baseNow = Date(timeIntervalSince1970: 1_760_000_040)

  @MainActor
  private static func makeAppState(
    scope: String = "issue208",
    nowProvider: @escaping @Sendable () -> Date = { baseNow }
  ) throws -> (AppState, () -> Void) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: nowProvider
    )
    appState.reclaimCriteria = ReclaimCriteria(
      minInactiveDays: 0,
      minSizeBytes: 0,
      minSeeders: 0,
      includeUnknownSeederCount: true,
      minRatio: 0
    )
    return (appState, { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) })
  }

  private static func makeSeed(
    id: Int,
    name: String? = nil,
    hash: String? = nil,
    downloadDir: String = "/data",
    size: Int64 = 10_000_000_000,
    rateUpload: Int64 = 0,
    rateDownload: Int64 = 0,
    uploadRatio: Double = 2.0,
    secondsSeeding: Int64 = 86_400,
    seederCount: Int = 10,
    isPrivate: Bool = false,
    trackerHost: String = "tracker.example.org"
  ) -> Torrent {
    let resolvedHash = hash ?? String(format: "%040x", id)
    let resolvedName = name ?? "Release.\(id).1080p"
    return Torrent(
      id: TorrentID("h:\(resolvedHash)"),
      name: resolvedName,
      status: .seed,
      percentDone: 1.0,
      totalSize: size,
      leftUntilDone: 0,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(size) * uploadRatio),
      downloadedEver: size,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: baseNow.addingTimeInterval(-200 * 86_400).timeIntervalSince1970,
      trackerStats: [
        TrackerStat(
          id: id,
          announce: "https://\(trackerHost)/announce",
          host: trackerHost,
          tier: 0,
          seederCount: seederCount
        )
      ],
      hashString: resolvedHash,
      isPrivate: isPrivate,
      isPrivateUnknown: false,
      sizeWhenDone: size,
      recheckProgress: 0,
      peersConnected: 2,
      peersSendingToUs: 0,
      peersGettingFromUs: rateUpload > 0 ? 1 : 0,
      secondsSeeding: secondsSeeding,
      doneDate: baseNow.addingTimeInterval(-100 * 86_400).timeIntervalSince1970,
      activityDate: baseNow.addingTimeInterval(-60 * 86_400).timeIntervalSince1970,
      queuePosition: id
    )
  }

  @Test("loadReclaimReport computes off MainActor with exact parity to SeedingReclaimer.evaluate")
  @MainActor
  func offMainActorParityWithEvaluator() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "parity")
    defer { cleanup() }

    let torrents = (1...200).map { Self.makeSeed(id: $0) }
    appState.torrents = torrents

    let asyncReport = await appState.loadReclaimReport(now: Self.baseNow)
    let expected = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: appState.hitAndRunPolicy,
      criteria: appState.reclaimCriteria,
      now: Self.baseNow,
      hitAndRunEvaluationsByID: appState.hitAndRunEvaluationsByID
    )

    #expect(asyncReport == expected)
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)

    // Explicitly verify execution occurs off the main thread.
    let wasMainThread = ActorFlag()
    let checkMainThread: @Sendable () -> Bool = { Thread.isMainThread }
    appState.reclaimCriteria.minSizeBytes = 1
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await wasMainThread.set(checkMainThread())
      return SeedingReclaimer.evaluate(
        torrents: snap,
        hitAndRunPolicy: policy,
        criteria: key.criteria,
        now: key.referenceNow,
        hitAndRunEvaluationsByID: hr,
        precomputedPayloadGroups: groups
      )
    }
    _ = await appState.loadReclaimReport(now: Self.baseNow)
    #expect(await wasMainThread.value() == false)
  }

  @Test("Rate-only deltas reuse payload groups and report while keeping live speeds current")
  @MainActor
  func rateOnlyDeltaReusesGroupsAndReport() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "rate-only")
    defer { cleanup() }

    let initial = [
      Self.makeSeed(id: 1, rateUpload: 1_024, rateDownload: 0),
      Self.makeSeed(id: 2, rateUpload: 0, rateDownload: 0),
    ]
    appState.torrents = initial

    let firstReport = await appState.loadReclaimReport()
    #expect(firstReport != nil)
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)
    let initialGroupingRev = appState.payloadGroupingRevision
    let initialInputsRev = appState.reclaimInputsRevision

    // Rate-only update on an already-active torrent (isActive remains true).
    let rateUpdated = Self.makeSeed(id: 1, rateUpload: 512_000, rateDownload: 2048)
    appState.applyDeltaTorrentsForTesting(
      [rateUpdated, initial[1]],
      changedTorrents: [rateUpdated]
    )

    #expect(appState.payloadGroupingRevision == initialGroupingRev)
    #expect(appState.reclaimInputsRevision == initialInputsRev)
    #expect(appState.torrent(withID: rateUpdated.id)?.rateUpload == 512_000)

    let cached = appState.cachedReclaimReportIfFresh()
    #expect(cached == firstReport)
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)

    // Ratio change invalidates report, NOT payload groups.
    let ratioChanged = Self.makeSeed(id: 1, rateUpload: 512_000, uploadRatio: 5.5)
    appState.applyDeltaTorrentsForTesting(
      [ratioChanged, initial[1]],
      changedTorrents: [ratioChanged]
    )
    #expect(appState.payloadGroupingRevision == initialGroupingRev)
    #expect(appState.reclaimInputsRevision != initialInputsRev)
    #expect(appState.cachedReclaimReportIfFresh() == nil)

    _ = await appState.loadReclaimReport()
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 2)

    // Criteria change invalidates report, NOT payload groups.
    appState.reclaimCriteria.minRatio = 3.0
    _ = await appState.loadReclaimReport()
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 3)

    // H&R policy change invalidates report, NOT payload groups.
    appState.hitAndRunPolicy.isEnabled.toggle()
    _ = await appState.loadReclaimReport()
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 4)

    // Activity transition (idle -> active) invalidates report, NOT payload groups.
    let activated = Self.makeSeed(id: 2, rateUpload: 4_096)
    appState.applyDeltaTorrentsForTesting(
      [ratioChanged, activated],
      changedTorrents: [activated]
    )
    _ = await appState.loadReclaimReport()
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 5)

    // Payload rename invalidates BOTH payload groups and report.
    let renamed = Self.makeSeed(id: 2, name: "Renamed.2.1080p", rateUpload: 4_096)
    appState.applyDeltaTorrentsForTesting(
      [ratioChanged, renamed],
      changedTorrents: [renamed]
    )
    #expect(appState.payloadGroupingRevision != initialGroupingRev)
    _ = await appState.loadReclaimReport()
    #expect(appState.payloadGroupsRebuildCountForTesting == 2)
    #expect(appState.reclaimReportRecomputeCountForTesting == 6)
  }

  @Test("Full refresh preserves unchanged groups across rate changes and reordering")
  @MainActor
  func fullRefreshGrouping() async throws {
    let (state, cleanup) = try Self.makeAppState(scope: "full-refresh")
    defer { cleanup() }
    let first = Self.makeSeed(id: 1, rateUpload: 512)
    let second = Self.makeSeed(id: 2)
    state.torrents = [first, second]
    _ = await state.loadReclaimReport()
    let key = state.currentReclaimReportRequestKey()
    let faster = first.updatingOptimisticFields(rateUpload: 1024)
    state.torrents = [second, faster]
    #expect(state.currentReclaimReportRequestKey() == key)
    #expect(state.torrent(withID: first.id)?.rateUpload == 1024)
    _ = await state.loadReclaimReport()
    #expect(state.payloadGroupsRebuildCountForTesting == 1)
    state.torrents = [second, Self.makeSeed(id: 1, uploadRatio: 3)]
    #expect(state.cachedReclaimReportIfFresh() == nil)
    _ = await state.loadReclaimReport()
    #expect(state.payloadGroupsRebuildCountForTesting == 1)
    state.torrents = [second, Self.makeSeed(id: 1, downloadDir: "/new")]
    _ = await state.loadReclaimReport()
    #expect(state.payloadGroupsRebuildCountForTesting == 2)
    state.torrents = [second, second]
    _ = await state.loadReclaimReport()
    #expect(state.payloadGroupsRebuildCountForTesting == 3)
  }

  @Test("An activity update during cold grouping shares progress with the next report")
  @MainActor
  func coldGroupingSurvivesActivity() async throws {
    let (state, cleanup) = try Self.makeAppState(scope: "cold-grouping")
    defer { cleanup() }
    let idle = Self.makeSeed(id: 1)
    state.reclaimCriteria.minInactiveDays = 30
    state.torrents = [idle]
    let gate = AsyncGate()
    let builds = BuildCounter()
    state.payloadGroupingHookForTesting = {
      await builds.increment()
      await gate.arriveAndWait()
    }
    async let first = state.loadReclaimReport()
    await gate.waitUntilEntered()
    #expect(await builds.value() == 1)
    let active = idle.updatingOptimisticFields(rateUpload: 1024)
    state.applyDeltaTorrentsForTesting([active], changedTorrents: [active])
    await gate.release()
    #expect(await first == nil)
    let report = try #require(await state.loadReclaimReport())
    #expect(report.candidates.isEmpty)
    #expect(await builds.value() == 1)
  }

  @Test("An eligible removal waits for report freshness across a poll and minute rollover")
  @MainActor
  func confirmationDuringRefresh() async throws {
    let clock = MutableDateBox(Self.baseNow)
    let (state, cleanup) = try Self.makeAppState(
      scope: "confirmation-refresh", nowProvider: { clock.value })
    defer { cleanup() }
    let a = Self.makeSeed(id: 1)
    let b = Self.makeSeed(id: 2)
    state.torrents = [a, b]
    let report = try #require(await state.loadReclaimReport())
    let request = try #require(state.makeReclaimRemovalRequest(for: [a.id], in: report))
    let safety = state.removalSafetyKey(for: request)
    let changed = Self.makeSeed(id: 2, secondsSeeding: 86_401)
    state.applyDeltaTorrentsForTesting([a, changed], changedTorrents: [changed])
    #expect(state.cachedReclaimReportIfFresh() == nil)
    #expect(state.removalSafetyKey(for: request) == safety)
    #expect(await state.canConfirmReclaimRemoval(request))
    clock.value = Self.baseNow.addingTimeInterval(60)
    #expect(state.cachedReclaimReportIfFresh() == nil)
    #expect(await state.canConfirmReclaimRemoval(request))
    state.reclaimCriteria.minRatio = 5
    #expect(await !state.canConfirmReclaimRemoval(request))
  }

  @Test("Selection drops missing IDs before a replacement report can finish")
  @MainActor
  func selectionDuringRebuild() async throws {
    let (state, cleanup) = try Self.makeAppState(scope: "reclaim-selection")
    defer { cleanup() }
    let a = Self.makeSeed(id: 1)
    let b = Self.makeSeed(id: 2)
    state.torrents = [a, b]
    let key = state.currentReclaimReportRequestKey()
    let report = try #require(await state.loadReclaimReport())
    var selected = Set(report.candidates.map(\.id))
    let request = try #require(state.makeReclaimRemovalRequest(for: selected, in: report))
    #expect(await state.canConfirmReclaimRemoval(request))
    state.applyDeltaTorrentsForTesting([b], changedTorrents: [], removedIDs: [a.id])
    selected = state.liveReclaimSelection(selected, from: key)
    #expect(await !state.canConfirmReclaimRemoval(request))
    state.torrents = [Self.makeSeed(id: 1, downloadDir: "/other"), b]
    let next = try #require(await state.loadReclaimReport())
    selected.formIntersection(next.candidates.map(\.id))
    #expect(selected == [b.id])
    state.reclaimCriteria.minRatio = 4
    _ = await state.loadReclaimReport()
    #expect(await !state.canConfirmReclaimRemoval(request))
  }

  @Test("Concurrent loadReclaimReport calls coalesce into one background build")
  @MainActor
  func coalescesConcurrentBuilds() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "coalesce")
    defer { cleanup() }

    let torrents = [Self.makeSeed(id: 1), Self.makeSeed(id: 2)]
    appState.torrents = torrents

    let gate = AsyncGate()
    let counter = BuildCounter()
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await counter.increment()
      await gate.arriveAndWait()
      return SeedingReclaimer.evaluate(
        torrents: snap,
        hitAndRunPolicy: policy,
        criteria: key.criteria,
        now: key.referenceNow,
        hitAndRunEvaluationsByID: hr,
        precomputedPayloadGroups: groups
      )
    }

    async let first = appState.loadReclaimReport()
    await gate.waitUntilEntered()
    async let second = appState.loadReclaimReport()
    await Task.yield()
    await gate.release()

    let (report1, report2) = await (first, second)
    #expect(report1 != nil)
    #expect(report1 == report2)
    #expect(await counter.value() == 1)
    #expect(appState.reclaimReportCoalesceCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)
  }

  @Test("Profile switch during slow build rejects stale report")
  @MainActor
  func profileSwitchRejectsStaleBuild() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "profile-switch")
    defer { cleanup() }

    let secondProfile = ServerProfile(
      name: "Second",
      host: "second.example.test",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      engine: .transmission
    )
    appState.addProfile(secondProfile)
    appState.torrents = [Self.makeSeed(id: 1)]

    let gate = AsyncGate()
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await gate.arriveAndWait()
      return SeedingReclaimer.evaluate(
        torrents: snap,
        hitAndRunPolicy: policy,
        criteria: key.criteria,
        now: key.referenceNow,
        hitAndRunEvaluationsByID: hr,
        precomputedPayloadGroups: groups
      )
    }

    async let slowBuild = appState.loadReclaimReport()
    await gate.waitUntilEntered()

    appState.selectProfile(secondProfile.id)
    await gate.release()

    let result = await slowBuild
    #expect(result == nil)
    #expect(appState.reclaimReportStaleRejectCountForTesting >= 1)
    #expect(appState.cachedReclaimReportIfFresh() == nil)
  }

  @Test("Policy, criteria, clock, and torrent changes during slow build reject stale report")
  @MainActor
  func invalidationDuringSlowBuildRejectsStaleReport() async throws {
    let clock = MutableDateBox(Self.baseNow)
    let (appState, cleanup) = try Self.makeAppState(
      scope: "stale-reject",
      nowProvider: { clock.value }
    )
    defer { cleanup() }

    appState.torrents = [Self.makeSeed(id: 1)]

    // 1. H&R policy change
    let gate1 = AsyncGate()
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await gate1.arriveAndWait()
      return SeedingReclaimer.evaluate(
        torrents: snap, hitAndRunPolicy: policy, criteria: key.criteria,
        now: key.referenceNow, hitAndRunEvaluationsByID: hr, precomputedPayloadGroups: groups
      )
    }
    async let build1 = appState.loadReclaimReport()
    await gate1.waitUntilEntered()
    appState.hitAndRunPolicy.isEnabled.toggle()
    await gate1.release()
    #expect(await build1 == nil)

    // 2. Criteria change
    let gate2 = AsyncGate()
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await gate2.arriveAndWait()
      return SeedingReclaimer.evaluate(
        torrents: snap, hitAndRunPolicy: policy, criteria: key.criteria,
        now: key.referenceNow, hitAndRunEvaluationsByID: hr, precomputedPayloadGroups: groups
      )
    }
    async let build2 = appState.loadReclaimReport()
    await gate2.waitUntilEntered()
    appState.reclaimCriteria.minSeeders = 20
    await gate2.release()
    #expect(await build2 == nil)

    // 3. Minute boundary crossing
    let gate3 = AsyncGate()
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await gate3.arriveAndWait()
      return SeedingReclaimer.evaluate(
        torrents: snap, hitAndRunPolicy: policy, criteria: key.criteria,
        now: key.referenceNow, hitAndRunEvaluationsByID: hr, precomputedPayloadGroups: groups
      )
    }
    async let build3 = appState.loadReclaimReport()
    await gate3.waitUntilEntered()
    clock.value = Self.baseNow.addingTimeInterval(120)
    await gate3.release()
    let result = await build3
    #expect(result == nil)
    #expect(appState.relativeDateReferenceMinute == AppState.quantizedMinuteDate(clock.value))
    #expect(
      appState.cachedReclaimReportIfFresh(
        for: appState.currentReclaimReportRequestKey(now: Self.baseNow)
      ) == nil
    )

    // 4. Target removed during slow build
    let gate4 = AsyncGate()
    appState.reclaimReportBuildHookForTesting = { key, snap, policy, hr, groups in
      await gate4.arriveAndWait()
      return SeedingReclaimer.evaluate(
        torrents: snap, hitAndRunPolicy: policy, criteria: key.criteria,
        now: key.referenceNow, hitAndRunEvaluationsByID: hr, precomputedPayloadGroups: groups
      )
    }
    async let build4 = appState.loadReclaimReport()
    await gate4.waitUntilEntered()
    appState.applyDeltaTorrentsForTesting(
      [], changedTorrents: [], removedIDs: [Self.makeSeed(id: 1).id])
    await gate4.release()
    #expect(await build4 == nil)
  }

  @Test("Selection and confirmation guards handle disappearing targets, cross-seeds, and H&R")
  @MainActor
  func selectionAndConfirmationGuards() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "guards")
    defer { cleanup() }

    let solo = Self.makeSeed(id: 1, name: "Solo.1080p")
    let crossA = Self.makeSeed(id: 2, name: "Shared.1080p", downloadDir: "/data")
    let crossB = Self.makeSeed(id: 3, name: "Shared.1080p", downloadDir: "/data")
    let hrTarget = Self.makeSeed(
      id: 4,
      name: "Private.1080p",
      uploadRatio: 0.1,
      secondsSeeding: 60,
      isPrivate: true
    )

    // Start with H&R disabled so `hrTarget` initially appears as an eligible candidate.
    appState.hitAndRunPolicy.isEnabled = false
    appState.torrents = [solo, crossA, crossB, hrTarget]
    let report = try #require(await appState.loadReclaimReport())
    #expect(report.candidates.contains(where: { $0.id == hrTarget.id }))

    // Disappearing target: removed before request creation / confirmation.
    let initialRequest = try #require(
      appState.makeReclaimRemovalRequest(for: [solo.id], in: report)
    )
    #expect(initialRequest.defaultDeleteLocalData == true)
    #expect(appState.hasAllRemovalTargets(for: initialRequest) == true)

    appState.applyDeltaTorrentsForTesting(
      [crossA, crossB, hrTarget],
      changedTorrents: [],
      removedIDs: [solo.id]
    )
    #expect(appState.hasAllRemovalTargets(for: initialRequest) == false)
    #expect(appState.makeReclaimRemovalRequest(for: [solo.id], in: report) == nil)

    // Cross-seed sibling: defaults to NOT deleting local data.
    let crossRequest = try #require(
      appState.makeReclaimRemovalRequest(for: [crossA.id], in: report)
    )
    #expect(crossRequest.defaultDeleteLocalData == false)

    // H&R becomes enabled after report was computed: live check forces warning / no auto-delete.
    appState.hitAndRunPolicy.isEnabled = true
    appState.hitAndRunPolicy.defaultRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .both
    )
    let hrRequest = try #require(
      appState.makeReclaimRemovalRequest(for: [hrTarget.id], in: report)
    )
    #expect(hrRequest.defaultDeleteLocalData == false)
    #expect(appState.hitAndRunEvaluation(for: hrTarget).requiresRemovalWarning == true)
  }

  @Test("1,000-torrent precomputed payload groups match full evaluate output exactly")
  func largeFixtureParity() {
    let torrents = (1...1_000).map { Self.makeSeed(id: $0) }
    let policy = HitAndRunPolicy()
    let criteria = ReclaimCriteria(
      minInactiveDays: 0,
      minSizeBytes: 0,
      minSeeders: 0,
      includeUnknownSeederCount: true,
      minRatio: 0
    )

    let baseline = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: policy,
      criteria: criteria,
      now: Self.baseNow
    )
    let groups = PayloadCollisionDetector.payloadGroups(for: torrents)
    let withPrecomputed = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: policy,
      criteria: criteria,
      now: Self.baseNow,
      precomputedPayloadGroups: groups
    )
    #expect(withPrecomputed == baseline)
    #expect(withPrecomputed.candidates.count == 1_000)
  }

  @Test("Coalesced builds do not double-count payload group rebuilds")
  @MainActor
  func coalescedBuildCountsPayloadGroupsOnce() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "coalesce-groups")
    defer { cleanup() }

    appState.torrents = (1...200).map { Self.makeSeed(id: $0) }
    let gate = AsyncGate()
    appState.payloadGroupingHookForTesting = {
      await gate.arriveAndWait()
    }
    async let first = appState.loadReclaimReport()
    await gate.waitUntilEntered()
    async let second = appState.loadReclaimReport()
    // Keep `first` parked behind `gate` until `second` joins `activeReclaimBuild`.
    do {
      try await TestAsyncWait.waitUntil(
        timeoutNanoseconds: 10_000_000_000,
        description: "second load coalesces"
      ) {
        appState.reclaimReportCoalesceCountForTesting == 1
      }
    } catch {
      await gate.release()
      throw error
    }
    await gate.release()
    let (r1, r2) = await (first, second)
    #expect(r1 != nil)
    #expect(r1 == r2)
    #expect(appState.reclaimReportCoalesceCountForTesting == 1)
    #expect(appState.payloadGroupsRebuildCountForTesting == 1)
    #expect(appState.reclaimReportRecomputeCountForTesting == 1)
  }

  @Test("Cooperative cancellation aborts payloadGroups and SeedingReclaimer.evaluate")
  func cooperativeCancellationStopsEvaluation() {
    struct Cancelled: Error {}
    let torrents = (1...50).map { Self.makeSeed(id: $0) }
    var calls = 0
    #expect(throws: Cancelled.self) {
      _ = try PayloadCollisionDetector.payloadGroups(
        for: torrents,
        checkCancellation: {
          calls += 1
          if calls >= 5 { throw Cancelled() }
        }
      )
    }

    var evalCalls = 0
    #expect(throws: Cancelled.self) {
      _ = try SeedingReclaimer.evaluate(
        torrents: torrents,
        hitAndRunPolicy: HitAndRunPolicy(),
        criteria: ReclaimCriteria(
          minInactiveDays: 0,
          minSizeBytes: 0,
          minSeeders: 0,
          includeUnknownSeederCount: true,
          minRatio: 0
        ),
        now: Self.baseNow,
        checkCancellation: {
          evalCalls += 1
          if evalCalls >= 5 { throw Cancelled() }
        }
      )
    }
  }

  @Test("Field matchers detect dir, files, tracker, seeder changes and duplicate IDs invalidate")
  @MainActor
  func fieldMatchersAndDuplicateTorrentIDInvalidation() throws {
    let base = Self.makeSeed(id: 1, name: "Base.1080p", downloadDir: "/data", seederCount: 10)
    let dirChanged = Self.makeSeed(
      id: 1, name: "Base.1080p", downloadDir: "/other", seederCount: 10
    )
    let filesChanged = Torrent(
      id: base.id,
      name: base.name,
      status: base.status,
      percentDone: base.percentDone,
      totalSize: base.totalSize,
      leftUntilDone: base.leftUntilDone,
      rateDownload: base.rateDownload,
      rateUpload: base.rateUpload,
      uploadRatio: base.uploadRatio,
      uploadedEver: base.uploadedEver,
      downloadedEver: base.downloadedEver,
      eta: base.eta,
      error: base.error,
      errorString: base.errorString,
      downloadDir: base.downloadDir,
      addedDate: base.addedDate,
      trackerStats: base.trackerStats,
      files: [
        TorrentFile(
          name: "Base.1080p/video.mkv", length: base.totalSize,
          bytesCompleted: base.totalSize)
      ],
      hashString: base.hashString,
      sizeWhenDone: base.sizeWhenDone,
      doneDate: base.doneDate,
      activityDate: base.activityDate
    )
    let seederChanged = Self.makeSeed(
      id: 1, name: "Base.1080p", downloadDir: "/data", seederCount: 42
    )
    let trackerChanged = Self.makeSeed(
      id: 1, name: "Base.1080p", downloadDir: "/data", seederCount: 10,
      trackerHost: "other.example.org"
    )

    #expect(SeedingReclaimer.payloadGroupingFieldsMatch(base, dirChanged) == false)
    #expect(SeedingReclaimer.payloadGroupingFieldsMatch(base, filesChanged) == false)
    #expect(SeedingReclaimer.payloadGroupingFieldsMatch(base, seederChanged) == true)
    #expect(SeedingReclaimer.reclaimRelevantFieldsMatch(base, seederChanged) == false)
    #expect(SeedingReclaimer.payloadGroupingFieldsMatch(base, trackerChanged) == true)
    #expect(SeedingReclaimer.reclaimRelevantFieldsMatch(base, trackerChanged) == false)

    // Duplicate TorrentID rows must fail-safe and invalidate both caches on delta updates.
    let (appState, cleanup) = try Self.makeAppState(scope: "dup-ids")
    defer { cleanup() }
    let dupA = Self.makeSeed(id: 99, name: "DupA.1080p", hash: String(repeating: "a", count: 40))
    let dupB = Self.makeSeed(id: 99, name: "DupB.1080p", hash: String(repeating: "a", count: 40))
    appState.torrents = [dupA, dupB]
    _ = appState.reclaimReport()
    let prevGroupingRev = appState.payloadGroupingRevision
    let prevInputsRev = appState.reclaimInputsRevision
    appState.applyDeltaTorrentsForTesting([dupA, dupB], changedTorrents: [dupA])
    #expect(appState.payloadGroupingRevision != prevGroupingRev)
    #expect(appState.reclaimInputsRevision != prevInputsRev)
  }

  @Test("Partial disappearing batch fails closed and H&R cross-seed sibling protects deletion")
  @MainActor
  func partialDisappearingBatchAndProtectedSibling() async throws {
    let (appState, cleanup) = try Self.makeAppState(scope: "partial-batch")
    defer { cleanup() }

    let a = Self.makeSeed(id: 1, name: "Alpha.1080p")
    let b = Self.makeSeed(id: 2, name: "Beta.1080p")
    let sharedPublic = Self.makeSeed(id: 3, name: "Shared.1080p", downloadDir: "/shared")
    let sharedProtected = Self.makeSeed(
      id: 4,
      name: "Shared.1080p",
      downloadDir: "/shared",
      uploadRatio: 0.1,
      secondsSeeding: 30,
      isPrivate: true
    )

    appState.hitAndRunPolicy.isEnabled = true
    appState.torrents = [a, b, sharedPublic, sharedProtected]
    let report = try #require(await appState.loadReclaimReport())

    let pubCandidate = try #require(report.candidates.first(where: { $0.id == sharedPublic.id }))
    #expect(pubCandidate.hasProtectedCrossSeedSibling == true)
    let pubRequest = try #require(
      appState.makeReclaimRemovalRequest(for: [sharedPublic.id], in: report)
    )
    #expect(pubRequest.defaultDeleteLocalData == false)

    // Remove one target from a multi-target selection: request creation must fail closed.
    appState.applyDeltaTorrentsForTesting(
      [a, sharedPublic, sharedProtected],
      changedTorrents: [],
      removedIDs: [b.id]
    )
    #expect(appState.makeReclaimRemovalRequest(for: [a.id, b.id], in: report) == nil)
  }
}
