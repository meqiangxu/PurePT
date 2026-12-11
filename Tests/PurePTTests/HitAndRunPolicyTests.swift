import Foundation
import Testing

@testable import PurePT

@Suite("Hit & Run Policy & Evaluation Tests")
struct HitAndRunPolicyTests {
  private static func makeTorrent(
    id: Int = 1,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 10_000_000_000,
    leftUntilDone: Int64 = 0,
    uploadRatio: Double = 0.25,
    isPrivate: Bool = true,
    trackerHosts: [String] = ["tracker.example.com"],
    secondsSeeding: Int64 = 36_000,
    doneDate: TimeInterval = 1_733_000_000,
    seedRatioLimit: Double = 2.0,
    seedRatioMode: SeedLimitMode = .global,
    seedIdleLimit: Int = 30,
    seedIdleMode: SeedLimitMode = .global
  ) -> Torrent {
    let trackers = trackerHosts.enumerated().map { index, host in
      TrackerStat(
        id: index,
        announce: "https://\(host)/announce.php?passkey=test",
        host: "https://\(host):443",
        tier: index
      )
    }
    return Torrent(
      id: id,
      name: "Sample.Release.\(id)",
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: 0,
      downloadedEver: totalSize - leftUntilDone,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/PT/Media",
      addedDate: 1_732_990_000,
      trackerStats: trackers,
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding,
      doneDate: doneDate,
      seedRatioLimit: seedRatioLimit,
      seedRatioMode: seedRatioMode,
      seedIdleLimit: seedIdleLimit,
      seedIdleMode: seedIdleMode
    )
  }

  @Test(
    "Default PT policy evaluates OR rule (72h or 1.0 ratio) and handles infinite/negative ratio")
  func testDefaultEitherRuleEvaluation() {
    let policy = HitAndRunPolicy()

    // 10h seeded, 0.25 ratio -> protected
    let underTarget = Self.makeTorrent(uploadRatio: 0.25, secondsSeeding: 36_000)
    let evalUnder = policy.evaluate(for: underTarget)
    #expect(evalUnder.status == .protected)
    #expect(evalUnder.remainingSeedSeconds == 223_200)
    #expect(abs(evalUnder.remainingRatio - 0.75) < 0.001)
    #expect(!evalUnder.isDurationMet)
    #expect(!evalUnder.isRatioMet)
    #expect(evalUnder.requiresRemovalWarning)

    // 72h seeded, 0.0 ratio -> satisfied by duration
    let metDuration = Self.makeTorrent(uploadRatio: 0.0, secondsSeeding: 72 * 3_600)
    let evalDuration = policy.evaluate(for: metDuration)
    #expect(evalDuration.status == .satisfied)
    #expect(evalDuration.isDurationMet)
    #expect(!evalDuration.isRatioMet)
    #expect(!evalDuration.requiresRemovalWarning)

    // 1h seeded, 1.0 ratio -> satisfied by ratio
    let metRatio = Self.makeTorrent(uploadRatio: 1.0, secondsSeeding: 3_600)
    #expect(policy.evaluate(for: metRatio).status == .satisfied)

    // Infinite ratio (-2) -> satisfied
    let infiniteRatio = Self.makeTorrent(uploadRatio: -2.0, secondsSeeding: 600)
    #expect(policy.evaluate(for: infiniteRatio).status == .satisfied)

    // Uninitialized ratio (-1) -> protected with full 1.0 remaining ratio
    let uninitializedRatio = Self.makeTorrent(uploadRatio: -1.0, secondsSeeding: 3_600)
    let evalUninit = policy.evaluate(for: uninitializedRatio)
    #expect(evalUninit.status == .protected)
    #expect(abs(evalUninit.remainingRatio - 1.0) < 0.001)
  }

  @Test("AND condition mode requires both seeding duration and share ratio")
  func testBothConditionMode() {
    let policy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .both
      )
    )

    let onlyRatioMet = Self.makeTorrent(uploadRatio: 2.5, secondsSeeding: 36_000)
    let evalRatioOnly = policy.evaluate(for: onlyRatioMet)
    #expect(evalRatioOnly.status == .protected)
    #expect(evalRatioOnly.isRatioMet)
    #expect(!evalRatioOnly.isDurationMet)

    let onlyDurationMet = Self.makeTorrent(uploadRatio: 0.6, secondsSeeding: 80 * 3_600)
    let evalDurationOnly = policy.evaluate(for: onlyDurationMet)
    #expect(evalDurationOnly.status == .protected)
    #expect(evalDurationOnly.isDurationMet)
    #expect(!evalDurationOnly.isRatioMet)

    let bothMet = Self.makeTorrent(uploadRatio: 1.05, secondsSeeding: 72 * 3_600)
    #expect(policy.evaluate(for: bothMet).status == .satisfied)
  }

  @Test("Incomplete downloads stay pendingCompletion even if leeching ratio exceeds 1.0")
  func testIncompleteDownloadAndCrossSeedCompletion() {
    let policy = HitAndRunPolicy()

    let incomplete = Self.makeTorrent(
      status: .download,
      percentDone: 0.65,
      totalSize: 10_000_000_000,
      leftUntilDone: 3_500_000_000,
      uploadRatio: 1.8,
      secondsSeeding: 0,
      doneDate: 0
    )
    let evalIncomplete = policy.evaluate(for: incomplete)
    #expect(evalIncomplete.status == .pendingCompletion)
    #expect(evalIncomplete.requiresRemovalWarning)
    #expect(!evalIncomplete.isProtected)

    // Cross-seeded torrent: doneDate == 0, but 100% done and paused with only 12h seeding
    let crossSeed = Self.makeTorrent(
      status: .stopped,
      percentDone: 1.0,
      totalSize: 10_000_000_000,
      leftUntilDone: 0,
      uploadRatio: 0.1,
      secondsSeeding: 12 * 3_600,
      doneDate: 0
    )
    #expect(crossSeed.isCompleted)
    #expect(policy.evaluate(for: crossSeed).status == .protected)
  }

  @Test("privateTorrentsOnly gates default rule; overrides support exact, subdomain, and exempt")
  func testPrivateGatingAndTrackerOverrides() {
    let exactOverride = TrackerHitAndRunOverride(
      trackerHost: "https://TP.Alpha.Example.ORG:8443/announce?passkey=xyz",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
    )
    let parentOverride = TrackerHitAndRunOverride(
      trackerHost: "*.alpha.example.org",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 120, targetRatio: 1.0)
    )
    let exemptOverride = TrackerHitAndRunOverride(
      trackerHost: "free.example.net",
      rule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil)
    )

    #expect(exactOverride.trackerHost == "tp.alpha.example.org")
    #expect(parentOverride.trackerHost == "alpha.example.org")

    var policy = HitAndRunPolicy(
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true,
      trackerOverrides: [parentOverride, exactOverride, exemptOverride]
    )

    // Public torrent skipped by default rule when privateTorrentsOnly == true
    let publicTorrent = Self.makeTorrent(
      uploadRatio: 0.1, isPrivate: false, trackerHosts: ["public.example.com"], secondsSeeding: 100)
    #expect(policy.evaluate(for: publicTorrent).status == .notApplicable)

    // Exact match beats parent-domain suffix match (168h duration-only -> ratio 3.0 does not clear)
    let exactHostTorrent = Self.makeTorrent(
      uploadRatio: 3.0,
      trackerHosts: ["tp.alpha.example.org"],
      secondsSeeding: 100 * 3_600
    )
    let evalExact = policy.evaluate(for: exactHostTorrent)
    #expect(evalExact.status == .protected)
    #expect(evalExact.matchedTrackerHost == "tp.alpha.example.org")
    #expect(evalExact.requiredSeedSeconds == Int64(168 * 3_600))

    // Subdomain matches parent override (120h or R 1.0)
    let subHostTorrent = Self.makeTorrent(
      uploadRatio: 0.4,
      trackerHosts: ["ipv6.alpha.example.org"],
      secondsSeeding: 80 * 3_600
    )
    let evalSub = policy.evaluate(for: subHostTorrent)
    #expect(evalSub.status == .protected)
    #expect(evalSub.matchedTrackerHost == "alpha.example.org")
    #expect(evalSub.requiredSeedSeconds == Int64(120 * 3_600))

    // Exempt tracker returns notApplicable even for private torrent
    let exemptTorrent = Self.makeTorrent(
      uploadRatio: 0.0, trackerHosts: ["free.example.net"], secondsSeeding: 60)
    #expect(policy.evaluate(for: exemptTorrent).status == .notApplicable)

    // Disabling privateTorrentsOnly applies default rule to public torrents
    policy.privateTorrentsOnly = false
    #expect(policy.evaluate(for: publicTorrent).status == .protected)
  }

  @Test("Daemon stop-seeding limit conflict detection flags stricter ratio and idle limits")
  func testDaemonLimitConflictDetection() {
    let defaultPolicy = HitAndRunPolicy()
    let globalSession = SessionConfig(
      seedRatioLimit: 0.5,
      seedRatioLimited: true,
      idleSeedingLimit: 30,
      idleSeedingLimitEnabled: true
    )

    // Global ratio 0.5 < H&R 1.0 and global idle 30m active -> conflict warning
    let globalTorrent = Self.makeTorrent(
      uploadRatio: 0.2,
      secondsSeeding: 3_600,
      seedRatioMode: .global,
      seedIdleMode: .global
    )
    let eval = defaultPolicy.evaluate(for: globalTorrent)
    let warning = eval.daemonLimitConflictWarning(for: globalTorrent, session: globalSession)
    #expect(warning != nil)
    #expect(warning?.contains("0.50") == true)
    #expect(warning?.contains("30m") == true)

    // Unlimited modes -> no conflict
    let unlimitedTorrent = Self.makeTorrent(
      uploadRatio: 0.2,
      secondsSeeding: 3_600,
      seedRatioMode: .unlimited,
      seedIdleMode: .unlimited
    )
    #expect(eval.daemonLimitConflictWarning(for: unlimitedTorrent, session: globalSession) == nil)

    // Duration-only rule (72h, ratio Off) + custom ratio stop 2.0 -> conflict warning
    let durationOnlyPolicy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(isEnabled: true, minimumSeedHours: 72, targetRatio: nil)
    )
    let customRatioTorrent = Self.makeTorrent(
      uploadRatio: 0.2,
      secondsSeeding: 3_600,
      seedRatioLimit: 2.0,
      seedRatioMode: .single,
      seedIdleMode: .unlimited
    )
    let evalDurOnly = durationOnlyPolicy.evaluate(for: customRatioTorrent)
    let durWarning = evalDurOnly.daemonLimitConflictWarning(
      for: customRatioTorrent, session: nil
    )
    #expect(durWarning != nil)
    #expect(durWarning?.contains("2.00") == true)
  }

  @Test("Duration formatters render seeding durations and hours clearly")
  func testDurationFormatters() {
    #expect(Formatters.duration(0) == "0m")
    #expect(Formatters.duration(45) == "45s")
    #expect(Formatters.duration(1_800) == "30m")
    #expect(Formatters.duration(18 * 3_600 + 25 * 60) == "18h 25m")
    #expect(Formatters.duration(72 * 3_600) == "3d")
    #expect(Formatters.duration(86_400 * 4 + 3_600 * 5) == "4d 5h")

    #expect(Formatters.hoursDuration(0) == "0m")
    #expect(Formatters.hoursDuration(72 * 3_600) == "72h")
    #expect(Formatters.hoursDuration(118 * 3_600 + 15 * 60) == "118h 15m")
    #expect(Formatters.hoursDuration(1_200 * 3_600) == "50d")

    #expect(Formatters.targetHours(72) == "72h")
    #expect(Formatters.targetHours(1.5) == "1.5h")
  }
}
