import Foundation
import Testing

@testable import PurePTCore

private func makeSampleTorrent(
  trackers: [String],
  isPrivate: Bool = true,
  isCompleted: Bool = true,
  secondsSeeding: Int64 = 0,
  uploadRatio: Double = 0.0
) -> Torrent {
  let stats = trackers.enumerated().map { index, announce in
    TrackerStat(
      id: index,
      announce: announce,
      tier: index,
      lastAnnounceSucceeded: true,
      lastAnnounceResult: "Success",
      lastAnnouncePeerCount: 5,
      seederCount: 5,
      leecherCount: 1,
      downloadCount: 10
    )
  }
  return Torrent(
    id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
    name: "Sample Release",
    status: isCompleted ? .seed : .download,
    percentDone: isCompleted ? 1.0 : 0.5,
    totalSize: 1_073_741_824,
    leftUntilDone: isCompleted ? 0 : 500_000_000,
    rateDownload: 0,
    rateUpload: 0,
    uploadRatio: uploadRatio,
    uploadedEver: 0,
    downloadedEver: 1_073_741_824,
    eta: -1,
    error: 0,
    errorString: "",
    downloadDir: "/data/pt",
    addedDate: 1_700_000_000,
    trackerStats: stats,
    labels: [],
    isPrivate: isPrivate,
    peersConnected: 1,
    peersSendingToUs: 0,
    peersGettingFromUs: 1,
    secondsSeeding: secondsSeeding,
    activityDate: 1_700_000_100
  )
}

struct Issue329TrackerProfilesTests {
  @Test("Routing conflicts preserve protection from every linked tracker")
  func conflictingProfilesKeepProtection() {
    let strict = TrackerHitAndRunOverride(
      trackerHost: "primary.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: 2)
    )
    let ordinary = TrackerHitAndRunOverride(trackerHost: "normal.test", rule: .defaultPTRule)
    let policy = HitAndRunPolicy(trackerOverrides: [ordinary, strict])
    let a = TrackerProfile(
      displayName: "A", hostRules: [TrackerHostRule(host: "a.test")],
      linkedHitAndRunOverrideID: ordinary.id
    )
    let b = TrackerProfile(
      displayName: "B", hostRules: [TrackerHostRule(host: "b.test")],
      linkedHitAndRunOverrideID: strict.id
    )
    for hosts in [["a.test", "b.test"], ["b.test", "a.test"]] {
      let torrent = makeSampleTorrent(
        trackers: hosts.map { "https://\($0)/announce" }, secondsSeeding: 80 * 3600,
        uploadRatio: 0.2
      )
      #expect(policy.evaluate(for: torrent, trackerProfiles: [b]).isProtected)
      let result = policy.evaluate(for: torrent, trackerProfiles: [a, b])
      #expect(result.isProtected)
      #expect(result.appliedRule == strict.rule)
      let partition = DaemonSafetyOperations.partitionForPause(
        targets: [torrent], policy: policy, trackerProfiles: [a, b]
      )
      #expect(partition.pausable.isEmpty)
    }
  }

  @Test("Restore rejects ambiguous ownership without replacing existing profiles")
  func ambiguousRestore() {
    let rule = TrackerHostRule(host: "x.test")
    let first = TrackerProfile(displayName: "A", hostRules: [rule])
    let local = TrackerProfile(displayName: "Local", hostRules: [TrackerHostRule(host: "z.test")])
    let other = TrackerHostRule(host: "https://X.test/announce")
    for second in [
      TrackerProfile(displayName: "B", hostRules: [other]),
      TrackerProfile(displayName: "B", hostRules: [other, rule]),
      TrackerProfile(displayName: "  ", hostRules: [other]),
      TrackerProfile(id: first.id, displayName: "B", hostRules: [other]),
    ] {
      let restored = TrackerProfileRestoreAdapter.prepareRestore(
        archiveSection: TrackerProfilesArchiveSection(
          trackerProfiles: [first, second], hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
        ),
        existingProfiles: [local], existingHitAndRunPolicy: HitAndRunPolicy(), availableServers: []
      )
      #expect(!restored.duplicateHostConflicts.isEmpty)
      #expect(restored.profiles == [local])
      #expect(restored.hitAndRunPolicy.isEnabled)
    }
  }

  @Test("Linked clearance conditions must imply the default rule")
  func singleTargetProtection() {
    let hours = HitAndRunRule(minimumSeedHours: 72, targetRatio: nil)
    let ratio = HitAndRunRule(minimumSeedHours: nil, targetRatio: 1)
    let either = HitAndRunRule.defaultPTRule
    let both = HitAndRunRule(conditionMode: .both)
    for baseline in [hours, ratio] {
      #expect(either.couldRelaxProtection(comparedTo: baseline))
      #expect(!baseline.couldRelaxProtection(comparedTo: either))
      #expect(!both.couldRelaxProtection(comparedTo: baseline))
      #expect(baseline.couldRelaxProtection(comparedTo: both))
    }
    let lower = HitAndRunRule(minimumSeedHours: nil, targetRatio: 0.99995)
    #expect(lower.couldRelaxProtection(comparedTo: ratio))
    let linked = TrackerHitAndRunOverride(trackerHost: "other.test", rule: either)
    let policy = HitAndRunPolicy(defaultRule: hours, trackerOverrides: [linked])
    let profile = TrackerProfile(
      displayName: "Site", hostRules: [TrackerHostRule(host: "alias.test")],
      linkedHitAndRunOverrideID: linked.id
    )
    let torrent = makeSampleTorrent(trackers: ["https://alias.test/announce"], uploadRatio: 1)
    #expect(policy.evaluate(for: torrent, trackerProfiles: [profile]).isProtected)
    let resolution = TrackerProfileResolver.resolveHitAndRun(for: profile, policy: policy)
    #expect(resolution.effectiveRule == hours)
    #expect(resolution.relaxesDefaultRule)
    #expect(resolution.summaryLabel.contains(linked.trackerHost))
    let publicTorrent = makeSampleTorrent(
      trackers: ["https://alias.test/announce"], isPrivate: false, uploadRatio: 1
    )
    #expect(policy.evaluate(for: publicTorrent, trackerProfiles: [profile]).appliedRule == either)
  }

  @Test("A stricter direct alias keeps its own rule without disabling the other alias")
  func independentAliasRules() throws {
    let direct = TrackerHitAndRunOverride(
      trackerHost: "a.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: nil)
    )
    let linked = TrackerHitAndRunOverride(trackerHost: "linked.test", rule: .defaultPTRule)
    let policy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(isEnabled: false), trackerOverrides: [direct, linked]
    )
    var profile = TrackerProfile(
      displayName: "Site", hostRules: [TrackerHostRule(host: "b.test")],
      linkedHitAndRunOverrideID: linked.id
    )
    let torrent = makeSampleTorrent(trackers: ["https://b.test/announce"])
    #expect(policy.evaluate(for: torrent, trackerProfiles: [profile]).isProtected)
    profile.hostRules.append(TrackerHostRule(host: "a.test"))
    #expect(policy.evaluate(for: torrent, trackerProfiles: [profile]).isProtected)
    func preview(_ host: String) throws -> HitAndRunRule? {
      let result = TrackerProfileResolver.resolve(
        rawTrackers: [host], profiles: [profile], servers: [], hitAndRunPolicy: policy
      )
      guard case .matched(let match) = result else {
        Issue.record("Expected a matched profile")
        return nil
      }
      return match.hitAndRun.effectiveRule
    }
    #expect(try preview("a.test") == direct.rule)
    #expect(try preview("b.test") == linked.rule)
    profile.linkedHitAndRunOverrideID = nil
    #expect(try preview("b.test") == nil)
  }

  @Test("Suffix claims include secondary exemptions and respect the actual previous owner")
  func suffixClaimWarnings() {
    let strict = TrackerHitAndRunOverride(
      trackerHost: "main.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: 2)
    )
    let direct = TrackerHitAndRunOverride(trackerHost: "cdn.site.test", rule: .defaultPTRule)
    let exemption = TrackerHitAndRunOverride(
      trackerHost: "alt.cdn.site.test", rule: HitAndRunRule(isEnabled: false))
    var policy = HitAndRunPolicy(trackerOverrides: [strict, direct, exemption])
    let broad = TrackerProfile(
      displayName: "Broad",
      hostRules: [TrackerHostRule(host: "site.test", matchKind: .domainSuffix)],
      linkedHitAndRunOverrideID: strict.id)
    var narrow = TrackerProfile(
      displayName: "Narrow",
      hostRules: [TrackerHostRule(host: "cdn.site.test", matchKind: .domainSuffix)])
    let torrent = makeSampleTorrent(
      trackers: ["https://other.test/announce", "https://alt.cdn.site.test/announce"],
      isPrivate: false, secondsSeeding: 80 * 3600, uploadRatio: 0.2)
    #expect(policy.evaluate(for: torrent, trackerProfiles: [broad]).isProtected)
    #expect(!policy.evaluate(for: torrent, trackerProfiles: [broad, narrow]).isProtected)
    #expect(
      TrackerProfileValidator.displacedProtections(
        by: narrow, existingProfiles: [broad], policy: policy) == ["*.cdn.site.test"])
    policy.trackerOverrides = [strict, direct]
    #expect(
      TrackerProfileValidator.displacedProtections(
        by: narrow, existingProfiles: [broad], policy: policy
      ).isEmpty)
    policy.trackerOverrides = [strict]
    let saved = narrow
    narrow.hostRules.append(TrackerHostRule(host: "alt.cdn.site.test"))
    #expect(
      TrackerProfileValidator.displacedProtections(
        by: narrow, existingProfiles: [broad, saved], policy: policy
      ).isEmpty)
  }

  @Test("Mixed preview lists retain host entries and reject invalid address literals")
  func mixedPreviewHosts() {
    for input in [
      "https://a.test:443,b.test", "https://a.test/announce,b.test",
      "a.test,https://b.test/announce", "https://user,pass@a.test/announce,b.test",
    ] {
      #expect(TrackerProfileResolver.normalizeInputHosts([input]) == ["a.test", "b.test"])
    }
    for raw in ["[2001:::1]", "999.999.999.999", "https://256.1.2.3/announce"] {
      #expect(throws: TrackerHostRuleError.self) { try TrackerHostRule.parse(raw).get() }
      #expect(!TrackerHostRule(host: raw).isValid)
    }
  }

  @Test("URL components cannot contribute extra hosts or appear in errors")
  func hostOnlyPreview() throws {
    let nested = "tracker.test/announce?next=https://*.hidden.test/path"
    let hostRule = try TrackerHostRule.parse(nested).get()
    #expect(hostRule == TrackerHostRule(host: "tracker.test"))
    #expect(TrackerHostRule.redactedDisplayInput(nested) == "tracker.test")
    #expect(TrackerProfileResolver.normalizeInputHosts([nested]) == ["tracker.test"])
    let inputs = [
      "https://tracker.test/announce?x=one,private123;other.test",
      "https://tracker.test/announce?x=one;https://hidden.test/path",
      "https://tracker.test/announce?x=one,https://hidden.test/path",
      "https://tracker.test/announce#one,https://hidden.test/path",
      "https://user,pass@second.test/path;secret",
      "third.test,fourth.test",
      "https://fifth.test/announce,https://sixth.test/announce",
      "https://seventh.test, https://eighth.test",
    ]
    let hosts = TrackerProfileResolver.normalizeInputHosts(inputs)
    #expect(
      hosts == [
        "tracker.test", "second.test", "third.test", "fourth.test",
        "fifth.test", "sixth.test", "seventh.test", "eighth.test",
      ]
    )
    #expect(TrackerHostRule.redactedDisplayInput("https://bad host/private123").isEmpty)
  }

  @Test("Host rule parsing normalizes URLs, strips passkeys/credentials, and handles IPs")
  func hostRuleParsingAndNormalization() throws {
    let urlResult = TrackerHostRule.parse(
      "https://user:secret@Tracker.Example.ORG:8443/0123456789abcdef/announce?passkey=TOPSECRET#f"
    )
    let urlRule = try urlResult.get()
    #expect(urlRule.host == "tracker.example.org")
    #expect(urlRule.matchKind == .exact)
    #expect(urlRule.displayPattern == "tracker.example.org")

    let wildcardResult = TrackerHostRule.parse(
      "https://user:pass@*.CDN.Example.ORG:9000/announce?passkey=SECRET"
    )
    let wildcardRule = try wildcardResult.get()
    #expect(wildcardRule.host == "cdn.example.org")
    #expect(wildcardRule.matchKind == .domainSuffix)
    #expect(wildcardRule.displayPattern == "*.cdn.example.org")

    let ipv4Rule = try TrackerHostRule.parse("192.168.1.50:8080").get()
    #expect(ipv4Rule.host == "192.168.1.50")
    #expect(ipv4Rule.matchKind == .exact)

    let ipv6Bracketed = try TrackerHostRule.parse("[2001:db8::1]:8443").get()
    #expect(ipv6Bracketed.host == "2001:db8::1")
    #expect(ipv6Bracketed.matchKind == .exact)

    let ipv6Bare = try TrackerHostRule.parse("2001:db8::2").get()
    #expect(ipv6Bare.host == "2001:db8::2")
    #expect(ipv6Bare.matchKind == .exact)

    // Reject IP literals and single-label hosts for suffix rules
    let ipSuffix = TrackerHostRule.parse("192.168.1.50", explicitMatchKind: .domainSuffix)
    #expect(ipSuffix == .failure(.ipLiteralCannotUseSuffix("192.168.1.50")))

    let ipv6Suffix = TrackerHostRule.parse("*.2001:db8::1")
    #expect(ipv6Suffix == .failure(.ipLiteralCannotUseSuffix("2001:db8::1")))

    let singleLabel = TrackerHostRule.parse("*.org")
    #expect(singleLabel == .failure(.singleLabelCannotUseSuffix("org")))

    let localhostSuffix = TrackerHostRule.parse("localhost", explicitMatchKind: .domainSuffix)
    #expect(localhostSuffix == .failure(.singleLabelCannotUseSuffix("localhost")))

    let empty = TrackerHostRule.parse("   ")
    if case .failure(.invalidHost) = empty {
      // Expected
    } else {
      Issue.record("Expected invalidHost failure for empty input")
    }
  }

  @Test("Domain suffix matching enforces dot boundary and rejects deceptive suffixes")
  func domainSuffixBoundarySafety() throws {
    let suffixRule = try TrackerHostRule.parse("*.example.org").get()
    #expect(suffixRule.matches(normalizedHost: "tracker.example.org"))
    #expect(suffixRule.matches(normalizedHost: "a.b.example.org"))
    #expect(!suffixRule.matches(normalizedHost: "example.org"))
    #expect(!suffixRule.matches(normalizedHost: "notexample.org"))
    #expect(!suffixRule.matches(normalizedHost: "my-example.org"))
    #expect(!suffixRule.matches(normalizedHost: "example.org.evil.com"))
    #expect(!suffixRule.matches(normalizedHost: "192.168.1.1"))
  }

  @Test("Codable decode re-normalizes host rules and downgrades invalid suffix rules")
  func codableSanitizationAndHoldEnforcement() throws {
    let rawJSON = """
      {
        "id": "11111111-1111-1111-1111-111111111111",
        "displayName": "Site https://tracker.example.org/announce?passkey=abcdef1234567890",
        "hostRules": [
          {
            "host": "https://user:pw@Tracker.Example.ORG:8443/abc/announce?passkey=XYZ",
            "matchKind": "exact"
          },
          {"host": "192.168.1.10", "matchKind": "domainSuffix"},
          {"host": "org", "matchKind": "domainSuffix"}
        ],
        "downloadDirectoryPreset": "/data/movies///",
        "labels": [" Movies ", "movies", "HD"],
        "pausedPreference": "addPaused",
        "unattendedRoutingEnabled": true,
        "routingHoldReasons": ["restoredPendingReview"]
      }
      """
    let data = Data(rawJSON.utf8)
    let decoded = try JSONDecoder().decode(TrackerProfile.self, from: data)
    #expect(!decoded.displayName.contains("abcdef1234567890"))
    #expect(decoded.hostRules.count == 3)
    #expect(decoded.hostRules[0] == TrackerHostRule(host: "tracker.example.org", matchKind: .exact))
    #expect(decoded.hostRules[1] == TrackerHostRule(host: "192.168.1.10", matchKind: .exact))
    #expect(decoded.hostRules[2] == TrackerHostRule(host: "org", matchKind: .exact))
    #expect(decoded.downloadDirectoryPreset == "/data/movies")
    #expect(decoded.labels == ["Movies", "HD"])
    #expect(decoded.pausedPreference == .addPaused)
    #expect(decoded.unattendedRoutingEnabled == false)
    #expect(decoded.routingHoldReasons == [.restoredPendingReview])
  }

  @Test("Validator rejects duplicate host ownership across profiles and within a profile")
  func validatorDuplicateOwnershipAndInProfile() {
    let existing = TrackerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
      displayName: "Primary Site",
      hostRules: [
        TrackerHostRule(host: "tracker.example.org", matchKind: .exact),
        TrackerHostRule(host: "example.org", matchKind: .domainSuffix),
      ]
    )

    let duplicateOwner = TrackerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000002") ?? UUID(),
      displayName: "Other Site",
      hostRules: [TrackerHostRule(host: "TRACKER.EXAMPLE.ORG", matchKind: .exact)]
    )

    let result = TrackerProfileValidator.validate(
      duplicateOwner,
      existingProfiles: [existing],
      servers: []
    )
    #expect(
      result
        == .failure(
          .duplicateHostOwnership(
            rule: TrackerHostRule(host: "tracker.example.org", matchKind: .exact),
            existingProfileID: existing.id,
            existingProfileName: "Primary Site"
          )
        )
    )

    let inProfileDup = TrackerProfile(
      displayName: "Self Dup",
      hostRules: [
        TrackerHostRule(host: "dup.example.org", matchKind: .exact),
        TrackerHostRule(host: "dup.example.org", matchKind: .exact),
      ]
    )
    #expect(
      TrackerProfileValidator.validate(inProfileDup, existingProfiles: [], servers: [])
        == .failure(
          .duplicateHostInProfile(TrackerHostRule(host: "dup.example.org", matchKind: .exact))
        )
    )
  }

  @Test("Resolver prefers exact over longest suffix and reports multi-profile conflicts")
  func resolverPrecedenceAndMultiTrackerConflicts() {
    let siteA = TrackerProfile(
      displayName: "Site A Exact",
      hostRules: [TrackerHostRule(host: "a.cdn.example.org", matchKind: .exact)]
    )
    let siteB = TrackerProfile(
      displayName: "Site B Long Suffix",
      hostRules: [TrackerHostRule(host: "cdn.example.org", matchKind: .domainSuffix)]
    )
    let siteC = TrackerProfile(
      displayName: "Site C Short Suffix",
      hostRules: [TrackerHostRule(host: "example.org", matchKind: .domainSuffix)]
    )
    let policy = HitAndRunPolicy()

    // Exact beats suffix
    let exactMatch = TrackerProfileResolver.resolve(
      rawTrackers: ["https://user:pass@a.cdn.example.org:8443/announce?passkey=SECRET123"],
      profiles: [siteC, siteB, siteA],
      servers: [],
      hitAndRunPolicy: policy
    )
    if case .matched(let match) = exactMatch {
      #expect(match.profile.id == siteA.id)
      #expect(match.matchedHost == "a.cdn.example.org")
      #expect(match.matchedRule.matchKind == .exact)
    } else {
      Issue.record("Expected exact match for Site A")
    }

    // Longer suffix beats shorter suffix
    let suffixMatch = TrackerProfileResolver.resolve(
      rawTrackers: ["https://b.cdn.example.org/announce?passkey=XYZ"],
      profiles: [siteC, siteB, siteA],
      servers: [],
      hitAndRunPolicy: policy
    )
    if case .matched(let match) = suffixMatch {
      #expect(match.profile.id == siteB.id)
      #expect(match.matchedRule.displayPattern == "*.cdn.example.org")
    } else {
      Issue.record("Expected longest suffix match for Site B")
    }

    // Multi-tracker matching two distinct profiles surfaces conflict
    let conflict = TrackerProfileResolver.resolve(
      rawTrackers: ["https://a.cdn.example.org/announce", "https://other.example.org/announce"],
      profiles: [siteA, siteC],
      servers: [],
      hitAndRunPolicy: policy
    )
    if case .conflict(_, let matches) = conflict {
      #expect(matches.count == 2)
      #expect(Set(matches.map(\.profile.id)) == Set([siteA.id, siteC.id]))
    } else {
      Issue.record("Expected conflict when trackers match distinct profiles")
    }
  }

  @Test("H&R linking preserves direct override precedence and flags relaxing alias conflicts")
  func hitAndRunLinkingAndNonRelaxation() {
    let strictRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 168,
      targetRatio: 1.5,
      conditionMode: .both
    )
    let lenientRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 48,
      targetRatio: 1.0,
      conditionMode: .either
    )
    let exemptRule = HitAndRunRule(
      isEnabled: false,
      minimumSeedHours: nil,
      targetRatio: nil,
      conditionMode: .either
    )

    #expect(lenientRule.couldRelaxProtection(comparedTo: strictRule))
    #expect(exemptRule.couldRelaxProtection(comparedTo: lenientRule))
    #expect(!strictRule.couldRelaxProtection(comparedTo: lenientRule))

    let strictOverride = TrackerHitAndRunOverride(
      trackerHost: "strict.example.org",
      rule: strictRule
    )
    let exemptOverride = TrackerHitAndRunOverride(
      trackerHost: "exempt.example.org",
      rule: exemptRule
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true,
      trackerOverrides: [strictOverride, exemptOverride]
    )

    let profileWithConflict = TrackerProfile(
      displayName: "Merged Aliases",
      hostRules: [
        TrackerHostRule(host: "strict.example.org"),
        TrackerHostRule(host: "alias.example.org"),
      ],
      linkedHitAndRunOverrideID: exemptOverride.id
    )

    let resolved = TrackerProfileResolver.resolveHitAndRun(
      for: profileWithConflict,
      policy: policy
    )
    #expect(resolved.hasWarning)
    #expect(resolved.aliasProtectionConflicts.count == 1)
    #expect(resolved.aliasProtectionConflicts[0].wouldRelaxProtection)

    // Because of relaxing conflict, evaluating alias torrent must NOT silently apply exempt rule
    let aliasTorrent = makeSampleTorrent(trackers: ["https://alias.example.org/announce"])
    let eval = policy.evaluate(for: aliasTorrent, trackerProfiles: [profileWithConflict])
    #expect(eval.status == .protected)
    #expect(eval.appliedRule == .defaultPTRule)

    // Direct override on strict.example.org still wins over profile link
    let directTorrent = makeSampleTorrent(trackers: ["https://strict.example.org/announce"])
    let directEval = policy.evaluate(for: directTorrent, trackerProfiles: [profileWithConflict])
    #expect(directEval.status == .protected)
    #expect(directEval.appliedRule == strictRule)
    #expect(directEval.matchedTrackerHost == "strict.example.org")

    // Unconfigured case (policy disabled) remains unchanged
    let disabledPolicy = HitAndRunPolicy(isEnabled: false, trackerOverrides: [strictOverride])
    #expect(
      disabledPolicy.evaluate(for: aliasTorrent, trackerProfiles: [profileWithConflict]).status
        == .notApplicable
    )
  }

  @Test("Destination resolution flags deleted server and changed directory preset as unresolved")
  func destinationResolutionHealthChecks() {
    let server = ServerProfile(
      name: "NAS",
      host: "nas.local",
      port: 9091,
      downloadDirPresets: ["/data/movies", "/data/tv"]
    )

    let healthy = TrackerProfile(
      displayName: "Healthy",
      hostRules: [TrackerHostRule(host: "healthy.example.org")],
      serverID: server.id,
      downloadDirectoryPreset: "/data/movies/"
    )
    let healthyDest = TrackerProfileResolver.resolveDestination(for: healthy, servers: [server])
    #expect(!healthyDest.isUnresolved)
    #expect(healthyDest.directoryStatus == .resolvedPreset("/data/movies"))
    #expect(healthyDest.canEnableUnattendedRouting)

    let missingPreset = TrackerProfile(
      displayName: "Missing Preset",
      hostRules: [TrackerHostRule(host: "preset.example.org")],
      serverID: server.id,
      downloadDirectoryPreset: "/data/old-preset"
    )
    let missingPresetDest = TrackerProfileResolver.resolveDestination(
      for: missingPreset,
      servers: [server]
    )
    #expect(missingPresetDest.isUnresolved)
    #expect(missingPresetDest.directoryStatus == .missingPreset("/data/old-preset"))
    #expect(!missingPresetDest.canEnableUnattendedRouting)

    let sessionOnly = TrackerProfileResolver.resolveDestination(
      for: missingPreset, servers: [server],
      sessionDownloadDirsByServerID: [server.id: "/data/old-preset"]
    )
    #expect(sessionOnly.isUnresolved)

    let missingServerID = UUID()
    let missingServer = TrackerProfile(
      displayName: "Missing Server",
      hostRules: [TrackerHostRule(host: "server.example.org")],
      serverID: missingServerID,
      downloadDirectoryPreset: "/data/movies"
    )
    let missingServerDest = TrackerProfileResolver.resolveDestination(
      for: missingServer,
      servers: [server]
    )
    #expect(missingServerDest.isUnresolved)
    #expect(missingServerDest.serverStatus == .missingServer(missingServerID))
    #expect(!missingServerDest.canEnableUnattendedRouting)
  }

  @Test("#348 archive round-trip preserves omitted profiles and enforces restore holds")
  func archiveRoundTripAndRestoreHolds() throws {
    let oldServerID = UUID()
    let newServerID = UUID()
    let oldOverrideID = UUID()
    let newOverrideID = UUID()

    let newServer = ServerProfile(
      id: newServerID,
      name: "Restored NAS",
      host: "nas2.local",
      port: 9091,
      downloadDirPresets: ["/data/restored"]
    )
    let existingProfile = TrackerProfile(
      displayName: "Existing Local",
      hostRules: [TrackerHostRule(host: "existing.example.org")]
    )
    let existingPolicy = HitAndRunPolicy(defaultRule: .defaultPTRule)

    // Archive without trackerProfiles keeps existing local profiles and H&R policy unchanged
    let legacyArchive = TrackerProfilesArchiveSection(
      trackerProfiles: nil,
      hitAndRunPolicy: nil
    )
    let legacyResult = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: legacyArchive,
      existingProfiles: [existingProfile],
      existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer]
    )
    #expect(legacyResult.profiles == [existingProfile])
    #expect(legacyResult.hitAndRunPolicy == existingPolicy)
    #expect(legacyResult.heldProfileIDs.isEmpty)

    let legacyWithPolicy = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: TrackerProfilesArchiveSection(
        hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)),
      existingProfiles: [existingProfile], existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer]
    )
    #expect(legacyWithPolicy.hitAndRunPolicy == existingPolicy)

    // Archive with remapped server and missing preset forces unattended off & persists holds
    let archivedProfile = TrackerProfile(
      displayName: "Restored Site",
      hostRules: [
        TrackerHostRule(host: "restored.example.org"),
        TrackerHostRule(host: "cdn.restored.org", matchKind: .domainSuffix),
      ],
      serverID: oldServerID,
      downloadDirectoryPreset: "/data/missing-after-restore",
      labels: ["PT"],
      pausedPreference: .addPaused,
      linkedHitAndRunOverrideID: oldOverrideID,
      unattendedRoutingEnabled: true
    )
    let archivedOverride = TrackerHitAndRunOverride(
      id: newOverrideID,
      trackerHost: "restored.example.org",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 96, targetRatio: 1.0)
    )
    let section = TrackerProfilesArchiveSection(
      trackerProfiles: [archivedProfile],
      hitAndRunPolicy: HitAndRunPolicy(trackerOverrides: [archivedOverride])
    )
    let conflictingOverrides = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        id: oldOverrideID, trackerHost: "exempt.test", rule: HitAndRunRule(isEnabled: false)
      ),
      TrackerHitAndRunOverride(
        id: oldOverrideID, trackerHost: "strict.test", rule: .defaultPTRule
      ),
    ])
    let ambiguous = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: TrackerProfilesArchiveSection(
        trackerProfiles: [archivedProfile], hitAndRunPolicy: conflictingOverrides
      ),
      existingProfiles: [existingProfile], existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer]
    )
    #expect(!ambiguous.duplicateHostConflicts.isEmpty)
    #expect(ambiguous.profiles == [existingProfile])
    #expect(ambiguous.hitAndRunPolicy == existingPolicy)

    let encoded = try JSONEncoder().encode(section)
    let decoded = try JSONDecoder().decode(TrackerProfilesArchiveSection.self, from: encoded)

    let restored = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: decoded,
      existingProfiles: [existingProfile],
      existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer],
      serverIDMap: [oldServerID: newServerID],
      hitAndRunOverrideIDMap: [oldOverrideID: newOverrideID]
    )
    #expect(restored.profiles.count == 1)
    let profile = restored.profiles[0]
    #expect(profile.serverID == newServerID)
    #expect(profile.linkedHitAndRunOverrideID == newOverrideID)
    #expect(profile.unattendedRoutingEnabled == false)
    #expect(profile.routingHoldReasons.contains(.restoredPendingReview))
    #expect(profile.routingHoldReasons.contains(.remappedDestination))
    #expect(profile.routingHoldReasons.contains(.unresolvedDestination))
    #expect(restored.heldProfileIDs.contains(profile.id))
    #expect(restored.unresolvedProfileIDs.contains(profile.id))

    var original = decoded
    original.hitAndRunPolicy?.trackerOverrides = [
      TrackerHitAndRunOverride(
        id: oldOverrideID, trackerHost: archivedOverride.trackerHost, rule: archivedOverride.rule
      )
    ]
    let mapped = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: original, existingProfiles: [], existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer], hitAndRunOverrideIDMap: [oldOverrideID: newOverrideID]
    )
    #expect(mapped.hitAndRunPolicy.trackerOverrides == [archivedOverride])
    #expect(mapped.profiles.first?.linkedHitAndRunOverrideID == newOverrideID)

    var collision = original
    let other = TrackerHitAndRunOverride(
      id: newOverrideID, trackerHost: "second.test", rule: .defaultPTRule
    )
    collision.hitAndRunPolicy?.trackerOverrides.append(other)
    collision.trackerProfiles?.append(
      TrackerProfile(
        displayName: "Second", hostRules: [TrackerHostRule(host: "second.test")],
        linkedHitAndRunOverrideID: newOverrideID
      )
    )
    let preserved = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: collision, existingProfiles: [], existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer], hitAndRunOverrideIDMap: [oldOverrideID: newOverrideID]
    )
    #expect(preserved.hitAndRunPolicy == collision.hitAndRunPolicy)
    #expect(preserved.profiles.map(\.linkedHitAndRunOverrideID) == [oldOverrideID, newOverrideID])

    let externalID = UUID()
    let mappedID = UUID()
    collision.hitAndRunPolicy?.trackerOverrides.append(
      TrackerHitAndRunOverride(id: mappedID, trackerHost: "third.test", rule: .defaultPTRule))
    collision.trackerProfiles?.append(
      TrackerProfile(
        displayName: "Third", hostRules: [TrackerHostRule(host: "third.test")],
        linkedHitAndRunOverrideID: externalID))
    let mixed = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: collision, existingProfiles: [], existingHitAndRunPolicy: existingPolicy,
      availableServers: [newServer],
      hitAndRunOverrideIDMap: [oldOverrideID: newOverrideID, externalID: mappedID])
    #expect(
      mixed.profiles.map(\.linkedHitAndRunOverrideID) == [
        oldOverrideID, newOverrideID, mappedID,
      ])

    // Re-enabling unattended routing is blocked until holds/destination are cleared
    var attemptEnable = profile
    attemptEnable.unattendedRoutingEnabled = true
    if case .failure(.unattendedRoutingBlocked) = TrackerProfileValidator.validate(
      attemptEnable,
      existingProfiles: [],
      servers: [newServer]
    ) {
      // Expected
    } else {
      Issue.record("Expected unattendedRoutingBlocked on restored unresolved profile")
    }
  }

  @Test("PurePTStore persists tracker profiles and distinguishes absent vs corrupt data")
  func storePersistenceAndStrictLoading() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(
      scope: "tracker-profiles-store"
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    #expect(try store.loadTrackerProfilesStrict() == nil)
    #expect(store.loadTrackerProfiles().isEmpty)

    let sample = [
      TrackerProfile(
        displayName: "Site One",
        hostRules: [TrackerHostRule(host: "one.example.org")],
        labels: ["Movies"]
      )
    ]
    try store.saveTrackerProfiles(sample)
    #expect(try store.loadTrackerProfilesStrict() == sample)
    #expect(store.loadTrackerProfiles() == sample)

    let duplicate = TrackerProfile(displayName: "Other", hostRules: sample[0].hostRules)
    let reusedID = TrackerProfile(
      id: sample[0].id, displayName: "Other", hostRules: [TrackerHostRule(host: "two.test")]
    )
    for invalid in [[duplicate], [reusedID], [TrackerProfile(displayName: "Empty", hostRules: [])]]
    {
      #expect(throws: PurePTStoreError.self) { try store.saveTrackerProfiles(sample + invalid) }
      #expect(try store.loadTrackerProfilesStrict() == sample)
      let bytes = try JSONEncoder().encode(sample + invalid)
      defaults.set(bytes, forKey: AppPersistenceKeys.trackerProfiles)
      #expect(throws: PurePTStoreError.self) { _ = try store.loadTrackerProfilesStrict() }
      defaults.set(try JSONEncoder().encode(sample), forKey: AppPersistenceKeys.trackerProfiles)
    }
    for rules in [#"[{}]"#, #"[{"host":"valid.test"},{}]"#, #"[{"host":"bad host"}]"#] {
      let json = """
        [{"id":"\(sample[0].id)","displayName":"Site","hostRules":\(rules)}]
        """
      let bytes = Data(json.utf8)
      defaults.set(bytes, forKey: AppPersistenceKeys.trackerProfiles)
      #expect(throws: PurePTStoreError.self) { _ = try store.loadTrackerProfilesStrict() }
      #expect(throws: PurePTStoreError.self) { try store.saveTrackerProfiles(sample) }
      #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == bytes)
      let section = Data(#"{"schemaVersion":1,"trackerProfiles":\#(json)}"#.utf8)
      #expect(throws: DecodingError.self) {
        _ = try JSONDecoder().decode(TrackerProfilesArchiveSection.self, from: section)
      }
    }

    defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    #expect(store.loadTrackerProfiles().isEmpty)
    #expect(throws: PurePTStoreError.self) {
      _ = try store.loadTrackerProfilesStrict()
    }
    #expect(throws: PurePTStoreError.self) {
      try store.saveTrackerProfiles(sample)
    }
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == Data("not-json".utf8))
  }

  @Test("Guardrails and reclaimer enforce linked H&R rule on alias-host torrents")
  func guardrailsAndReclaimerEnforceLinkedRuleOnAlias() {
    let strictOverride = TrackerHitAndRunOverride(
      trackerHost: "primary.example.org",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: 2.0)
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil),
      privateTorrentsOnly: true,
      trackerOverrides: [strictOverride]
    )
    let profile = TrackerProfile(
      displayName: "Linked Alias Site",
      hostRules: [
        TrackerHostRule(host: "primary.example.org"),
        TrackerHostRule(host: "alias.example.org"),
      ],
      linkedHitAndRunOverrideID: strictOverride.id
    )
    let aliasTorrent = makeSampleTorrent(
      trackers: ["https://alias.example.org/announce"],
      isPrivate: true,
      isCompleted: true,
      secondsSeeding: 3_600,
      uploadRatio: 0.2
    )

    let partition = DaemonSafetyOperations.partitionForPause(
      targets: [aliasTorrent],
      policy: policy,
      includeProtected: false,
      trackerProfiles: [profile]
    )
    #expect(partition.pausable.isEmpty)
    #expect(partition.blockedProtected.count == 1)
    #expect(partition.blockedProtected[0].evaluation.appliedRule == strictOverride.rule)

    let report = SeedingReclaimer.evaluate(
      torrents: [aliasTorrent],
      hitAndRunPolicy: policy,
      criteria: ReclaimCriteria(minInactiveDays: 0, minSizeBytes: 0, minSeeders: 0, minRatio: 0),
      trackerProfiles: [profile]
    )
    #expect(report.candidates.isEmpty)
    #expect(report.lockedHitAndRun.count == 1)
  }

  @Test("Linking weaker or exempt override never relaxes active default rule on alias hosts")
  func linkedRuleCannotRelaxActiveDefaultRule() {
    let weakerOverride = TrackerHitAndRunOverride(
      trackerHost: "weak.example.org",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 24, targetRatio: 0.5)
    )
    let exemptOverride = TrackerHitAndRunOverride(
      trackerHost: "exempt.example.org",
      rule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil)
    )
    let defaultRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .either
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: defaultRule,
      privateTorrentsOnly: true,
      trackerOverrides: [weakerOverride, exemptOverride]
    )

    let weakProfile = TrackerProfile(
      displayName: "Weak Linked",
      hostRules: [TrackerHostRule(host: "alias-weak.example.org")],
      linkedHitAndRunOverrideID: weakerOverride.id
    )
    let weakResolution = TrackerProfileResolver.resolveHitAndRun(for: weakProfile, policy: policy)
    #expect(weakResolution.relaxesDefaultRule)
    #expect(weakResolution.defaultRuleConflict == defaultRule)
    #expect(weakResolution.hasWarning)

    let weakTorrent = makeSampleTorrent(
      trackers: ["https://alias-weak.example.org/announce"],
      isPrivate: true,
      isCompleted: true,
      secondsSeeding: 30 * 3_600,
      uploadRatio: 0.6
    )
    let weakEval = policy.evaluate(for: weakTorrent, trackerProfiles: [weakProfile])
    #expect(weakEval.status == .protected)
    #expect(weakEval.appliedRule == defaultRule)

    let exemptProfile = TrackerProfile(
      displayName: "Exempt Linked",
      hostRules: [TrackerHostRule(host: "alias-exempt.example.org")],
      linkedHitAndRunOverrideID: exemptOverride.id
    )
    let exemptResolution = TrackerProfileResolver.resolveHitAndRun(
      for: exemptProfile,
      policy: policy
    )
    #expect(exemptResolution.relaxesDefaultRule)
    #expect(exemptResolution.defaultRuleConflict == defaultRule)
    #expect(exemptResolution.hasWarning)

    let exemptTorrent = makeSampleTorrent(
      trackers: ["https://alias-exempt.example.org/announce"],
      isPrivate: true,
      isCompleted: true,
      secondsSeeding: 0,
      uploadRatio: 0.0
    )
    let exemptEval = policy.evaluate(for: exemptTorrent, trackerProfiles: [exemptProfile])
    #expect(exemptEval.status == .protected)
    #expect(exemptEval.appliedRule == defaultRule)
  }
}
