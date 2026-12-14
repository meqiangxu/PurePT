import Foundation
import PurePTCore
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
    downloadedEver: Int64? = nil,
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
        announce: host.contains("://") ? host : "https://\(host)/announce.php?passkey=test",
        host: host.contains("://") ? "" : "https://\(host):443",
        tier: index
      )
    }
    return Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: "Sample.Release.\(id)",
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: 0,
      downloadedEver: downloadedEver ?? max(0, totalSize - leftUntilDone),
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

  @Test("Default PT policy evaluates OR rule (72h or 1.0 ratio) and handles infinite/negative/NaN")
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
    #expect(evalUnder.compactBadgeLabel.contains("or R 1.00"))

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

    // NaN ratio with 0s seeding -> progress 0 and protected
    let nanRatio = Self.makeTorrent(uploadRatio: .nan, secondsSeeding: 0)
    let evalNaN = policy.evaluate(for: nanRatio)
    #expect(evalNaN.status == .protected)
    #expect(evalNaN.progress == 0)
    #expect(!evalNaN.isRatioMet)
  }

  @Test("Huge or non-finite custom hours and ratios are clamped without integer overflow traps")
  func testOutOfRangeRuleValuesClampedOnInitAndDecode() throws {
    let extremeRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 1e20,
      targetRatio: 1e20,
      conditionMode: .either
    )
    #expect(extremeRule.minimumSeedHours == HitAndRunRule.maxSeedHours)
    #expect(extremeRule.targetRatio == HitAndRunRule.maxTargetRatio)
    #expect(extremeRule.effectiveMinimumSeedSeconds == Int64(HitAndRunRule.maxSeedHours * 3_600))
    #expect(extremeRule.summaryLabel.contains("87600h"))
    #expect(Formatters.targetHours(1e30) == "87600h")
    #expect(Formatters.targetHours(.nan) == "0h")

    let rawJSON = Data(
      """
      {
        "isEnabled": true,
        "defaultRule": {
          "isEnabled": true,
          "minimumSeedHours": 9999999999999999999.0,
          "targetRatio": -5.0,
          "conditionMode": "either"
        },
        "privateTorrentsOnly": true,
        "confirmBeforePausingProtected": false,
        "trackerOverrides": []
      }
      """.utf8
    )
    let decoded = try JSONDecoder().decode(HitAndRunPolicy.self, from: rawJSON)
    #expect(decoded.defaultRule.minimumSeedHours == HitAndRunRule.maxSeedHours)
    #expect(decoded.defaultRule.targetRatio == nil)

    let torrent = Self.makeTorrent(uploadRatio: 0.2, secondsSeeding: 3_600)
    let eval = decoded.evaluate(for: torrent)
    #expect(eval.status == .protected)
    #expect(eval.requiredSeedSeconds == Int64(HitAndRunRule.maxSeedHours * 3_600))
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

  @Test(
    "isCompleted handles cross-seeds, metadata-less magnets, re-selected files, and 0-byte warning")
  func testCompletionEdgeCasesAndZeroBytePendingWarning() {
    let policy = HitAndRunPolicy()

    // Incomplete download with downloaded bytes -> pendingCompletion & requiresRemovalWarning
    let partialDownload = Self.makeTorrent(
      status: .download,
      percentDone: 0.65,
      totalSize: 10_000_000_000,
      leftUntilDone: 3_500_000_000,
      uploadRatio: 1.8,
      secondsSeeding: 0,
      doneDate: 0
    )
    let evalPartial = policy.evaluate(for: partialDownload)
    #expect(evalPartial.status == .pendingCompletion)
    #expect(evalPartial.requiresRemovalWarning)

    // Metadata-less magnet with 0 bytes downloaded -> pendingCompletion & NO removal warning
    let magnetNoMeta = Self.makeTorrent(
      status: .download,
      percentDone: 0,
      totalSize: 0,
      leftUntilDone: 0,
      uploadRatio: 0,
      downloadedEver: 0,
      secondsSeeding: 0,
      doneDate: 0
    )
    #expect(!magnetNoMeta.isCompleted)
    let evalMagnet = policy.evaluate(for: magnetNoMeta)
    #expect(evalMagnet.status == .pendingCompletion)
    #expect(!evalMagnet.requiresRemovalWarning)

    // Paused cross-seed (doneDate == 0, percentDone == 1.0, leftUntilDone == 0) -> completed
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

    // Previously finished torrent with extra files re-selected (doneDate > 0, leftUntilDone > 0)
    let reselectedFiles = Self.makeTorrent(
      status: .download,
      percentDone: 0.8,
      totalSize: 10_000_000_000,
      leftUntilDone: 2_000_000_000,
      uploadRatio: 0.5,
      secondsSeeding: 10 * 3_600,
      doneDate: 1_733_000_000
    )
    #expect(!reselectedFiles.isCompleted)
    #expect(policy.evaluate(for: reselectedFiles).status == .pendingCompletion)
  }

  @Test("Master switch, privateTorrentsOnly gating, and override precedence work consistently")
  func testMasterSwitchPrivateGatingAndTrackerOverrides() {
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
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true,
      trackerOverrides: [parentOverride, exactOverride, exemptOverride]
    )

    // Public torrent without override skipped when privateTorrentsOnly == true
    let publicTorrent = Self.makeTorrent(
      uploadRatio: 0.1, isPrivate: false, trackerHosts: ["public.example.com"], secondsSeeding: 100)
    #expect(policy.evaluate(for: publicTorrent).status == .notApplicable)

    // Explicit host override still applies to a torrent even when isPrivate == false
    let publicWithOverride = Self.makeTorrent(
      uploadRatio: 0.1,
      isPrivate: false,
      trackerHosts: ["tp.alpha.example.org"],
      secondsSeeding: 100
    )
    #expect(policy.evaluate(for: publicWithOverride).status == .protected)

    // Exact match beats parent-domain suffix match
    let exactHostTorrent = Self.makeTorrent(
      uploadRatio: 3.0,
      trackerHosts: ["tp.alpha.example.org"],
      secondsSeeding: 100 * 3_600
    )
    let evalExact = policy.evaluate(for: exactHostTorrent)
    #expect(evalExact.status == .protected)
    #expect(evalExact.matchedTrackerHost == "tp.alpha.example.org")
    #expect(evalExact.requiredSeedSeconds == Int64(168 * 3_600))

    // Subdomain matches parent override
    let subHostTorrent = Self.makeTorrent(
      uploadRatio: 0.4,
      trackerHosts: ["ipv6.alpha.example.org"],
      secondsSeeding: 80 * 3_600
    )
    let evalSub = policy.evaluate(for: subHostTorrent)
    #expect(evalSub.status == .protected)
    #expect(evalSub.matchedTrackerHost == "alpha.example.org")
    #expect(evalSub.requiredSeedSeconds == Int64(120 * 3_600))

    // Exempt tracker returns notApplicable
    let exemptTorrent = Self.makeTorrent(
      uploadRatio: 0.0, trackerHosts: ["free.example.net"], secondsSeeding: 60)
    #expect(policy.evaluate(for: exemptTorrent).status == .notApplicable)

    // Disabling default rule leaves explicit overrides enforced
    policy.defaultRule.isEnabled = false
    #expect(policy.evaluate(for: exactHostTorrent).status == .protected)

    // Disabling top-level master switch disables all H&R evaluation including overrides
    policy.isEnabled = false
    #expect(policy.evaluate(for: exactHostTorrent).status == .notApplicable)
  }

  @Test(
    "Host normalization rejects malformed ports, strips passkeys, and blocks IP/TLD suffix hits")
  func testHostNormalizationIPAndTLDSafety() {
    #expect(TrackerHitAndRunOverride.normalizeHost("example.com:abc") == "")
    #expect(TrackerHitAndRunOverride.normalizeHost("bad host name.com") == "")
    #expect(
      TrackerHitAndRunOverride.normalizeHost(
        "https://tracker.example.org:8080/announce?passkey=secret value with spaces"
      ) == "tracker.example.org"
    )
    #expect(TrackerHitAndRunOverride.normalizeHost("[2001:db8::1]:6969/announce") == "2001:db8::1")

    let ipSuffixOverride = TrackerHitAndRunOverride(
      trackerHost: "0.0.1",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
    )
    let tldOverride = TrackerHitAndRunOverride(
      trackerHost: "org",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
    )
    let portOverride = TrackerHitAndRunOverride(
      trackerHost: "host.example.net:8080",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 120, targetRatio: nil)
    )

    let policy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil),
      trackerOverrides: [ipSuffixOverride, tldOverride, portOverride]
    )

    // 10.0.0.1 must NOT suffix-match 0.0.1
    let ipTorrent = Self.makeTorrent(trackerHosts: ["http://10.0.0.1:6969/announce"])
    #expect(policy.evaluate(for: ipTorrent).status == .notApplicable)

    // tracker.example.org must NOT suffix-match bare TLD "org"
    let orgTorrent = Self.makeTorrent(trackerHosts: ["tracker.example.org"])
    #expect(policy.evaluate(for: orgTorrent).status == .notApplicable)

    // Override with :8080 matches announce on :8443 for same host
    let diffPortTorrent = Self.makeTorrent(
      uploadRatio: 0.1,
      trackerHosts: ["https://host.example.net:8443/announce?passkey=abc"],
      secondsSeeding: 3_600
    )
    #expect(policy.evaluate(for: diffPortTorrent).status == .protected)
  }

  @Test(
    "Daemon stop-seeding limit conflict detection covers OR, AND, duration-only, and ratio-only")
  func testDaemonLimitConflictDetection() {
    let orPolicy = HitAndRunPolicy()
    let globalSession = SessionConfig(
      seedRatioLimit: 0.5,
      seedRatioLimited: true,
      idleSeedingLimit: 30,
      idleSeedingLimitEnabled: true
    )

    // Global ratio 0.5 < H&R 1.0 and global idle 30m active -> both warnings
    let globalTorrent = Self.makeTorrent(
      uploadRatio: 0.2,
      secondsSeeding: 3_600,
      seedRatioMode: .global,
      seedIdleMode: .global
    )
    let eval = orPolicy.evaluate(for: globalTorrent)
    let warning = eval.daemonLimitConflictWarning(for: globalTorrent, session: globalSession)
    #expect(warning?.contains("0.50") == true)
    #expect(warning?.contains("30m") == true)

    // Ratio stop exactly equal to target (1.00) under OR with no idle stop -> NO warning
    let exactRatioORTorrent = Self.makeTorrent(
      uploadRatio: 0.2,
      secondsSeeding: 3_600,
      seedRatioLimit: 1.0,
      seedRatioMode: .single,
      seedIdleMode: .unlimited
    )
    #expect(
      orPolicy.evaluate(for: exactRatioORTorrent)
        .daemonLimitConflictWarning(for: exactRatioORTorrent, session: nil) == nil
    )

    // Ratio stop equal to target (1.00) under AND while duration unmet -> conflict warning
    let andPolicy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(
        isEnabled: true, minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .both)
    )
    let andWarning = andPolicy.evaluate(for: exactRatioORTorrent)
      .daemonLimitConflictWarning(for: exactRatioORTorrent, session: nil)
    #expect(andWarning?.contains("1.00") == true)

    // Ratio-only rule (hours Off, targetRatio 1.0) + idle limit 45m -> idle conflict warning
    let ratioOnlyPolicy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(isEnabled: true, minimumSeedHours: nil, targetRatio: 1.0)
    )
    let ratioOnlyIdleTorrent = Self.makeTorrent(
      uploadRatio: 0.3,
      secondsSeeding: 3_600,
      seedRatioMode: .unlimited,
      seedIdleLimit: 45,
      seedIdleMode: .single
    )
    let ratioOnlyWarning = ratioOnlyPolicy.evaluate(for: ratioOnlyIdleTorrent)
      .daemonLimitConflictWarning(for: ratioOnlyIdleTorrent, session: nil)
    #expect(ratioOnlyWarning?.contains("45m") == true)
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
