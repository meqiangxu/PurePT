import Foundation
import PurePTCore
import Testing

@testable import PurePT

private func makeIsolatedTrackerDefaults() throws -> (UserDefaults, String) {
  try TestUserDefaults.makeIsolated(scope: "issue329-settings")
}

struct Issue329TrackerSettingsTests {
  @Test("AppState persists tracker profiles, rejects duplicates, and strips preview secrets")
  @MainActor
  func appStateTrackerProfileLifecycle() throws {
    let (defaults, suiteName) = try makeIsolatedTrackerDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let server = ServerProfile(
      name: "Home NAS",
      host: "nas.local",
      port: 9091,
      downloadDirPresets: ["/data/movies"]
    )
    let state = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier()
    )

    let profile = TrackerProfile(
      displayName: "Alpha PT",
      hostRules: [
        TrackerHostRule(host: "tracker.alpha.example"),
        TrackerHostRule(host: "alpha.example", matchKind: .domainSuffix),
      ],
      serverID: server.id,
      downloadDirectoryPreset: "/data/movies",
      labels: ["Movies", "HD"],
      pausedPreference: .addPaused
    )

    let now = Date()
    let before = state.currentReclaimReportRequestKey(now: now)
    #expect((try? state.upsertTrackerProfile(profile).get()) != nil)
    #expect(state.currentReclaimReportRequestKey(now: now) != before)
    #expect(state.trackerProfiles.count == 1)
    #expect(state.knownTrackerHosts.contains("tracker.alpha.example"))

    // Duplicate ownership is rejected
    let duplicate = TrackerProfile(
      displayName: "Duplicate PT",
      hostRules: [TrackerHostRule(host: "tracker.alpha.example")]
    )
    if case .failure(.duplicateHostOwnership) = state.upsertTrackerProfile(duplicate) {
      // Expected
    } else {
      Issue.record("Expected duplicateHostOwnership error")
    }

    // Preview resolves announce URL and strips credentials/passkey
    let preview = state.resolveTrackerPreview(
      rawTrackers: [
        "https://user:pw@cdn.alpha.example:8443/deadbeef/announce?passkey=SUPERSECRET999"
      ]
    )
    if case .matched(let match) = preview {
      #expect(match.profile.displayName == "Alpha PT")
      #expect(match.matchedHost == "cdn.alpha.example")
      #expect(!match.matchedHost.contains("SUPERSECRET999"))
      #expect(!match.destination.isUnresolved)
    } else {
      Issue.record("Expected preview match for Alpha PT")
    }

    // Reloading AppState restores persisted tracker profiles
    let reloaded = AppState(
      profiles: [server],
      selectedProfileID: server.id,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier()
    )
    #expect(reloaded.trackerProfiles == state.trackerProfiles)

    var replacement = server
    replacement.host = "replacement.local"
    reloaded.profiles = [replacement]
    let changed = try #require(reloaded.trackerProfiles.first)
    #expect(changed.routingHoldReasons.contains(.unresolvedDestination))
    #expect(!changed.unattendedRoutingEnabled)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    #expect(try store.loadTrackerProfilesStrict() == [changed])

    // Removing the server marks the destination unresolved without deleting the tracker profile
    reloaded.profiles = [ServerProfile(name: "Replacement", host: "nas2.local", port: 9091)]
    let afterRemoval = reloaded.resolveTrackerPreview(rawTrackers: ["tracker.alpha.example"])
    if case .matched(let match) = afterRemoval {
      #expect(match.destination.isUnresolved)
      #expect(match.destination.serverStatus.isMissing)
    } else {
      Issue.record("Expected unresolved match after server removal")
    }

    let linked = TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)
    let other = TrackerHitAndRunOverride(trackerHost: "other.test", rule: .defaultPTRule)
    state.hitAndRunPolicy.trackerOverrides = [linked, other]
    var alias = profile
    alias.linkedHitAndRunOverrideID = linked.id
    _ = try state.upsertTrackerProfile(alias).get()
    let strict = HitAndRunRule(minimumSeedHours: 168, targetRatio: 2)
    state.upsertTrackerOverride(TrackerHitAndRunOverride(trackerHost: "MAIN.test", rule: strict))
    let replacementRule = state.hitAndRunPolicy.trackerOverrides.first { $0.id == linked.id }
    #expect(replacementRule?.rule == strict)
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(id: other.id, trackerHost: "main.test", rule: .defaultPTRule)
    )
    #expect(
      state.hitAndRunPolicy.trackerOverrides.contains { $0.id == linked.id && $0.rule == strict })

    let broad = TrackerProfile(
      displayName: "Protected",
      hostRules: [TrackerHostRule(host: "site.test", matchKind: .domainSuffix)],
      linkedHitAndRunOverrideID: linked.id
    )
    _ = try state.upsertTrackerProfile(broad).get()
    for kind in TrackerHostMatchKind.allCases {
      var candidate = TrackerProfile(
        displayName: "Different site",
        hostRules: [
          TrackerHostRule(host: "new.test"), TrackerHostRule(host: "x.site.test", matchKind: kind),
        ]
      )
      #expect(throws: TrackerProfileValidationError.self) {
        try state.upsertTrackerProfile(candidate).get()
      }
      #expect(!state.trackerProfiles.contains { $0.id == candidate.id })
      _ = try state.upsertTrackerProfile(candidate) { warning in
        warning.contains("x.site.test")
      }.get()
      #expect(state.trackerProfiles.contains { $0.id == candidate.id })
      state.removeTrackerProfile(id: candidate.id)
      candidate.linkedHitAndRunOverrideID = linked.id
      _ = try state.upsertTrackerProfile(candidate).get()
      state.removeTrackerProfile(id: candidate.id)
    }

    // An exempt secondary tracker can still be protected by a linked suffix.
    let exact = TrackerProfile(
      displayName: "Exact", hostRules: [TrackerHostRule(host: "x.site.test")]
    )
    state.hitAndRunPolicy.trackerOverrides.append(
      TrackerHitAndRunOverride(trackerHost: "x.site.test", rule: HitAndRunRule(isEnabled: false))
    )
    #expect(state.hitAndRunPolicy.matchedOverride(for: ["primary.test", "x.site.test"]) == nil)
    #expect(throws: TrackerProfileValidationError.self) {
      try state.upsertTrackerProfile(exact).get()
    }

    let corrupt = Data("not-json".utf8)
    defaults.set(corrupt, forKey: AppPersistenceKeys.trackerProfiles)
    #expect(throws: TrackerProfileValidationError.self) {
      try reloaded.upsertTrackerProfile(profile).get()
    }
    #expect(reloaded.trackerProfiles == [changed])
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
  }

  @Test("The editor blocks invalid pastes and permits confirming a manual destination")
  func manualDestinationAndRejectedPaste() {
    let invalid = TrackerProfileEditorPolicy.hostInput("https://bad host/private")
    #expect(invalid.text.isEmpty && invalid.rejected)
    let valid = TrackerProfileEditorPolicy.hostInput("https://site.test/private")
    #expect(valid.text == "site.test" && !valid.rejected)
    #expect(!TrackerProfileEditorPolicy.hostInput("").rejected)
    var profile = TrackerProfile(
      displayName: "Manual", hostRules: [TrackerHostRule(host: "site.test")])
    profile.routingHoldReasons = [.restoredPendingReview, .unresolvedDestination]
    let manual = TrackerProfileResolver.resolveDestination(for: profile, servers: [])
    #expect(TrackerProfileEditorPolicy.canConfirmDestination(manual))
    #expect(!manual.canEnableUnattendedRouting)
    profile.serverID = UUID()
    let missing = TrackerProfileResolver.resolveDestination(for: profile, servers: [])
    #expect(!TrackerProfileEditorPolicy.canConfirmDestination(missing))
  }

  @Test("Compact query URLs require explicit separators in the preview")
  func ambiguousPreview() {
    #expect(TrackerProfileEditorPolicy.hasAmbiguousURLList("https://a.test?x=1,b.test"))
    #expect(
      TrackerProfileEditorPolicy.hasAmbiguousURLList(
        "https://a.test/announce?token=abc,https://b.test/announce"))
    #expect(
      !TrackerProfileEditorPolicy.hasAmbiguousURLList(
        "https://a.test/announce?token=abc, https://b.test/announce"))
    #expect(
      !TrackerProfileEditorPolicy.hasAmbiguousURLList(
        "https://a.test/announce,https://b.test/announce"))
  }

  @Test("TrackerProfileEditorPolicy handles labels, dirty state, and host rule additions")
  func editorPolicyBehavior() throws {
    let labels = TrackerProfileEditorPolicy.parseLabelsText(" Movies, hd; movies\n4K ")
    #expect(labels == ["Movies", "hd", "4K"])
    #expect(TrackerProfileEditorPolicy.formatLabelsText(labels) == "Movies, hd, 4K")

    let saved = TrackerProfile(
      displayName: "Site",
      hostRules: [TrackerHostRule(host: "tracker.example.org")],
      labels: ["Movies"]
    )
    #expect(
      !TrackerProfileEditorPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        labelsText: "Movies",
        pendingHostText: ""
      )
    )
    #expect(
      TrackerProfileEditorPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        labelsText: "Movies",
        pendingHostText: "alias.example.org"
      )
    )

    let appended = try TrackerProfileEditorPolicy.parseAndAppendHostRule(
      rawInput: "https://tracker2.example.org/announce?passkey=SECRET",
      matchKind: .exact,
      to: saved.hostRules
    ).get()
    #expect(appended.count == 2)
    #expect(appended[1].host == "tracker2.example.org")

    let wildcard = try TrackerProfileEditorPolicy.parseAndAppendHostRule(
      rawInput: "*.example.org", matchKind: .exact, to: []
    ).get()
    #expect(wildcard.first?.matchKind == .domainSuffix)

    let dupResult = TrackerProfileEditorPolicy.parseAndAppendHostRule(
      rawInput: "tracker.example.org",
      matchKind: .exact,
      to: saved.hostRules
    )
    if case .failure(.duplicateHostInProfile) = dupResult {
      // Expected
    } else {
      Issue.record("Expected duplicateHostInProfile failure")
    }
  }

  @Test("New tracker profile strings are localized across en, es, and zh-Hans")
  func localizationCoverage() throws {
    let catalog = try #require(L10n.cachedCatalog())
    let keys = [
      "Trackers",
      "Hosts & Domain Aliases",
      "Resolution Preview",
      "Linked H&R Override",
      "Unresolved",
      "Unsaved Tracker Profile Changes",
    ]
    for key in keys {
      let en = try #require(catalog.localizedString(forKey: key, locale: "en"))
      let es = try #require(catalog.localizedString(forKey: key, locale: "es"))
      let zh = try #require(catalog.localizedString(forKey: key, locale: "zh-Hans"))
      #expect(!en.isEmpty)
      #expect(!es.isEmpty)
      #expect(!zh.isEmpty)
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(SettingsTab.trackers.localizedTitle(for: .simplifiedChinese) == "Tracker")
      #expect(TrackerPausedPreference.addPaused.localizedLabel == "添加时暂停")
    }
    L10n.withLanguageMode(.spanish) {
      #expect(SettingsTab.trackers.localizedTitle(for: .spanish) == "Trackers")
      #expect(TrackerPausedPreference.addPaused.localizedLabel == "Añadir en pausa")
    }
  }
}
