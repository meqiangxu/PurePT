import Foundation
import Testing

@testable import PurePTCore

@Suite("ImportRoutingResolver")
struct ImportRoutingResolverTests {
  private static func makeServer(
    id: UUID = UUID(),
    name: String,
    engine: EngineKind = .transmission,
    host: String = "127.0.0.1",
    port: Int = 9091,
    presets: [String] = []
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: host,
      port: port,
      downloadDirPresets: presets,
      engine: engine
    )
  }

  private static func makeTrackerProfile(
    name: String,
    hosts: [String],
    serverID: UUID?,
    preset: String? = nil,
    labels: [String] = [],
    pausedPreference: TrackerPausedPreference = .inherit,
    unattendedRoutingEnabled: Bool = false,
    routingHoldReasons: [TrackerRoutingHoldReason] = []
  ) -> TrackerProfile {
    TrackerProfile(
      displayName: name,
      hostRules: hosts.map { TrackerHostRule(host: $0, matchKind: .exact) },
      serverID: serverID,
      downloadDirectoryPreset: preset,
      labels: labels,
      pausedPreference: pausedPreference,
      unattendedRoutingEnabled: unattendedRoutingEnabled,
      routingHoldReasons: routingHoldReasons
    )
  }

  private func resolveDecision(
    entryPoint: ImportRoutingEntryPoint,
    trackerInputs: [String] = [],
    explicitServerQuery: String? = nil,
    explicitServerID: UUID? = nil,
    explicitDownloadDir: String? = nil,
    explicitCategory: String? = nil,
    explicitLabels: [String] = [],
    explicitPaused: Bool? = nil,
    defaultPaused: Bool = false,
    enableTrackerProfileRouting: Bool = true,
    watchFolderDefaultDir: String? = nil,
    fallback: ServerProfile,
    servers: [ServerProfile],
    trackerProfiles: [TrackerProfile],
    trackerProfilesUnreadable: Bool = false,
    sessionDirs: [UUID: String] = [:],
    heldServerIDs: Set<UUID> = [],
    categoryCapability: @escaping @Sendable (ServerProfile) -> ImportCategoryCapability = { _ in
      .unsupported
    }
  ) -> ImportRoutingDecision {
    ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: entryPoint,
        trackerInputs: trackerInputs,
        explicitServerQuery: explicitServerQuery,
        explicitServerID: explicitServerID,
        explicitDownloadDir: explicitDownloadDir,
        explicitCategory: explicitCategory,
        explicitLabels: explicitLabels,
        explicitPaused: explicitPaused,
        defaultPaused: defaultPaused,
        enableTrackerProfileRouting: enableTrackerProfileRouting,
        watchFolderDefaultDir: watchFolderDefaultDir,
        fallbackServer: fallback,
        servers: servers,
        trackerProfiles: trackerProfiles,
        trackerProfilesUnreadable: trackerProfilesUnreadable,
        hitAndRunPolicy: HitAndRunPolicy(),
        sessionDownloadDirsByServerID: sessionDirs,
        heldServerIDs: heldServerIDs,
        categoryCapability: categoryCapability
      )
    )
  }

  @Test("Extract tracker hosts only from magnet tr= and never dn= or HTTP filename")
  func extractTrackerHostsIsStrict() {
    let magnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&dn=tracker.secret-site.example.2026"
      + "&tr=https%3A%2F%2Fannounce.alpha.example%2Fpasskey123%2Fannounce"
      + "&tr=udp%3A%2F%2Ftracker.beta.example%3A6969%2Fannounce"
    let extracted = ImportRoutingResolver.extractTrackerHosts(fromSource: magnet)
    #expect(extracted == ["announce.alpha.example", "tracker.beta.example"])

    let httpURL = "https://cdn.example/downloads/tracker.alpha.example-release.torrent"
    #expect(ImportRoutingResolver.extractTrackerHosts(fromSource: httpURL).isEmpty)
  }

  @Test("Single magnet tr with comma in path parses as one URL while two tr params match both")
  func singleMagnetTrackerWithCommaInPathIsNotSplit() {
    let singleCommaMagnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ffirst.example%2Fannounce%2Csecond.example"
    let twoTrackerMagnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ffirst.example%2Fannounce"
      + "&tr=https%3A%2F%2Fsecond.example%2Fannounce"

    let singleExtracted = ImportRoutingResolver.extractTrackerHosts(fromSource: singleCommaMagnet)
    #expect(singleExtracted == ["first.example"])

    let twoExtracted = ImportRoutingResolver.extractTrackerHosts(fromSource: twoTrackerMagnet)
    #expect(twoExtracted == ["first.example", "second.example"])

    let serverA = Self.makeServer(name: "Default-A", port: 9091, presets: ["/data/a"])
    let serverB = Self.makeServer(name: "Server-B", port: 9092, presets: ["/data/b"])
    let profileFirst = Self.makeTrackerProfile(
      name: "FirstSite",
      hosts: ["first.example"],
      serverID: serverA.id,
      preset: "/data/a",
      unattendedRoutingEnabled: true
    )
    let profileSecond = Self.makeTrackerProfile(
      name: "SecondSite",
      hosts: ["second.example"],
      serverID: serverB.id,
      preset: "/data/b",
      unattendedRoutingEnabled: true
    )

    // With only second.example configured, comma text in path must not redirect to server B.
    let unmatchedDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: singleExtracted,
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profileSecond]
    )
    #expect(unmatchedDecision.plan?.targetServer.id == serverA.id)
    #expect(unmatchedDecision.plan?.matchedProfile == nil)
    #expect(unmatchedDecision.plan?.routesAwayFromFallbackServer == false)

    // Passing the decoded URL directly to resolve() must likewise not split the path comma.
    let directDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["https://first.example/announce,second.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profileSecond]
    )
    #expect(directDecision.plan?.targetServer.id == serverA.id)
    #expect(directDecision.plan?.matchedProfile == nil)

    // With both configured, single tr resolves cleanly to first.example with no false conflict.
    let singleBothDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: singleExtracted,
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profileFirst, profileSecond]
    )
    #expect(singleBothDecision.plan?.matchedProfile?.id == profileFirst.id)
    #expect(singleBothDecision.plan?.matchedHost == "first.example")

    // Control: two real tr parameters match both profiles and hold for conflict.
    let twoBothDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: twoExtracted,
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profileFirst, profileSecond]
    )
    #expect(
      twoBothDecision.hold?.reason
        == .conflictingProfiles(profileNames: ["FirstSite", "SecondSite"])
    )

    // Additional structured inputs must not be split on commas, semicolons, or newlines.
    for encodedTracker in [
      "https%3A%2F%2Ffirst.example%2Fannounce%2C%20https%3A%2F%2Fsecond.example%2Fannounce",
      "https%3A%2F%2Ffirst.example%2Fannounce%3Bsecond.example",
      "https%3A%2F%2Ffirst.example%2Fannounce%0Asecond.example",
    ] {
      let magnet =
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&tr=\(encodedTracker)"
      #expect(ImportRoutingResolver.extractTrackerHosts(fromSource: magnet) == ["first.example"])
    }

    for malformed in [
      "first.example%2Csecond.example",
      "https%3A%2F%2Ffirst.example%3A443%2Csecond.example",
    ] {
      let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&tr=\(malformed)"
      #expect(ImportRoutingResolver.extractTrackerHosts(fromSource: magnet).isEmpty)
    }

    let metadata = TorrentFileMetadata(
      sourceURL: URL(fileURLWithPath: "/tmp/sample.torrent"),
      name: "Sample",
      totalSize: 100,
      fileCount: 1,
      files: [],
      announceURL: "https://first.example/announce,second.example",
      trackerHost: nil,
      isPrivate: true,
      torrentFileBytes: 128,
      metainfoBase64: ""
    )
    #expect(ImportRoutingResolver.extractTrackerHosts(from: metadata) == ["first.example"])
  }

  @Test(
    "Table-driven routing across entry points and engines",
    arguments: [
      ImportRoutingEntryPoint.interactiveSheet,
      .browserHandoff,
      .watchFolderAutoAdd,
      .rssAutoAdd,
      .rssManualAdd,
      .cli,
    ]
  )
  func routesMatchedTrackerToConfiguredServerAndPreset(entryPoint: ImportRoutingEntryPoint) {
    let serverA = Self.makeServer(
      name: "Default-TX",
      engine: .transmission,
      port: 9091,
      presets: ["/data/default"]
    )
    let serverB = Self.makeServer(
      name: "Archive-QBT",
      engine: .qbittorrent,
      port: 8080,
      presets: ["/mnt/archive/movies"]
    )
    let siteProfile = Self.makeTrackerProfile(
      name: "AlphaSite",
      hosts: ["tracker.alpha.example"],
      serverID: serverB.id,
      preset: "/mnt/archive/movies",
      labels: ["Movies", "Alpha"],
      pausedPreference: .addPaused,
      unattendedRoutingEnabled: true
    )

    let decision = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: ["https://tracker.alpha.example/secret-token/announce"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteProfile]
    )

    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready plan for \(entryPoint)")
      return
    }
    #expect(plan.targetServer.id == serverB.id)
    #expect(plan.routesAwayFromFallbackServer == true)
    #expect(plan.downloadDir == "/mnt/archive/movies")
    #expect(plan.labels == ["Movies", "Alpha"])
    #expect(plan.paused == true)
    #expect(plan.matchedHost == "tracker.alpha.example")
    #expect(plan.matchedProfile?.id == siteProfile.id)
  }

  @Test("Explicit server, path, labels and paused state override profile defaults")
  func explicitOverridesWin() {
    let serverA = Self.makeServer(name: "Server A", port: 9091, presets: ["/data/a"])
    let serverB = Self.makeServer(name: "Server B", port: 9092, presets: ["/data/b"])
    let profile = Self.makeTrackerProfile(
      name: "BetaSite",
      hosts: ["tracker.beta.example"],
      serverID: serverB.id,
      preset: "/data/b",
      labels: ["ProfileLabel"],
      pausedPreference: .addPaused,
      unattendedRoutingEnabled: true
    )

    let decision = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.beta.example"],
      explicitServerQuery: "Server A",
      explicitDownloadDir: "/custom/override",
      explicitLabels: ["ExplicitLabel"],
      explicitPaused: false,
      fallback: serverB,
      servers: [serverA, serverB],
      trackerProfiles: [profile]
    )

    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready plan")
      return
    }
    #expect(plan.targetServer.id == serverA.id)
    #expect(plan.downloadDir == "/custom/override")
    #expect(plan.labels == ["ExplicitLabel"])
    #expect(plan.paused == false)
    #expect(plan.reason == .explicitServer(serverName: "Server A"))
  }

  @Test("Preserves selected server when no tracker profile matches")
  func preservesFallbackWhenUnmatched() {
    let serverA = Self.makeServer(name: "Selected", port: 9091)
    let serverB = Self.makeServer(name: "Other", port: 9092)
    let profile = Self.makeTrackerProfile(
      name: "GammaSite",
      hosts: ["tracker.gamma.example"],
      serverID: serverB.id,
      unattendedRoutingEnabled: true
    )

    let decision = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profile],
      sessionDirs: [serverA.id: "/downloads/selected"]
    )

    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready plan")
      return
    }
    #expect(plan.targetServer.id == serverA.id)
    #expect(plan.routesAwayFromFallbackServer == false)
    #expect(plan.downloadDir == "/downloads/selected")
    #expect(plan.reason == .selectedServerFallback)
  }

  @Test("Held profile from backup restore never falls back to active server")
  func heldProfileBlocksFallback() {
    let serverA = Self.makeServer(name: "Active", port: 9091)
    let serverB = Self.makeServer(name: "RestoredTarget", port: 9092)
    let heldProfile = Self.makeTrackerProfile(
      name: "RestoredSite",
      hosts: ["tracker.restored.example"],
      serverID: serverB.id,
      unattendedRoutingEnabled: true,
      routingHoldReasons: [.restoredPendingReview]
    )

    for entryPoint in [
      ImportRoutingEntryPoint.interactiveSheet,
      .watchFolderAutoAdd,
      .rssAutoAdd,
      .cli,
    ] {
      let decision = resolveDecision(
        entryPoint: entryPoint,
        trackerInputs: ["tracker.restored.example"],
        fallback: serverA,
        servers: [serverA, serverB],
        trackerProfiles: [heldProfile]
      )
      guard case .held(let hold) = decision else {
        Issue.record("Expected held decision for \(entryPoint)")
        continue
      }
      if case .profileOnHold(let name, let reasons) = hold.reason {
        #expect(name == "RestoredSite")
        #expect(reasons == [.restoredPendingReview])
      } else {
        Issue.record("Unexpected hold reason: \(hold.reason)")
      }
    }
  }

  @Test("Unattended cross-server routing requires opt-in")
  func unattendedRoutingRequiresOptIn() {
    let serverA = Self.makeServer(name: "Active", port: 9091)
    let serverB = Self.makeServer(name: "Remote", port: 9092)
    let profile = Self.makeTrackerProfile(
      name: "NoOptInSite",
      hosts: ["tracker.nooptin.example"],
      serverID: serverB.id,
      unattendedRoutingEnabled: false
    )

    let autoDecision = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.nooptin.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profile]
    )
    #expect(autoDecision.hold?.reason == .unattendedOptInRequired(profileName: "NoOptInSite"))

    let interactiveDecision = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.nooptin.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profile]
    )
    #expect(interactiveDecision.plan?.targetServer.id == serverB.id)
  }

  @Test("Conflicting matches, missing targets, and unsafe paths hold for review")
  func conflictsMissingAndUnsafePathsHold() {
    let serverA = Self.makeServer(name: "A", port: 9091, presets: ["/data/a"])
    let serverB = Self.makeServer(name: "B", port: 9092, presets: ["/data/b"])
    let missingServerID = UUID()

    let p1 = Self.makeTrackerProfile(
      name: "SiteOne",
      hosts: ["tracker.one.example"],
      serverID: serverA.id,
      preset: "/data/a",
      unattendedRoutingEnabled: true
    )
    let p2 = Self.makeTrackerProfile(
      name: "SiteTwo",
      hosts: ["tracker.two.example"],
      serverID: serverB.id,
      preset: "/data/b",
      unattendedRoutingEnabled: true
    )
    let missingServerProfile = Self.makeTrackerProfile(
      name: "GoneServer",
      hosts: ["tracker.gone.example"],
      serverID: missingServerID
    )
    let missingPresetProfile = Self.makeTrackerProfile(
      name: "GonePreset",
      hosts: ["tracker.nopreset.example"],
      serverID: serverB.id,
      preset: "/removed/mount"
    )

    let conflict = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.one.example", "tracker.two.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [p1, p2]
    )
    guard case .held(let conflictHold) = conflict,
      case .conflictingProfiles = conflictHold.reason
    else {
      Issue.record("Expected conflictingProfiles hold")
      return
    }

    let missingServer = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.gone.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [missingServerProfile]
    )
    #expect(
      missingServer.hold?.reason == .unavailableServer(description: missingServerID.uuidString))

    let missingPreset = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.nopreset.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [missingPresetProfile]
    )
    #expect(missingPreset.hold?.reason == .unavailableDestination(path: "/removed/mount"))

    let unsafePath = resolveDecision(
      entryPoint: .interactiveSheet,
      explicitDownloadDir: "/data/bad\npath",
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: []
    )
    guard case .held(let unsafeHold) = unsafePath,
      case .unsafeDestination = unsafeHold.reason
    else {
      Issue.record("Expected unsafeDestination hold")
      return
    }
  }

  @Test("Missing category capability holds explicit category without blocking ordinary imports")
  func categoryCapabilityHandling() {
    let server = Self.makeServer(name: "QBT", engine: .qbittorrent, port: 8080)

    let ordinary = resolveDecision(
      entryPoint: .interactiveSheet,
      fallback: server,
      servers: [server],
      trackerProfiles: []
    )
    #expect(ordinary.isReady == true)

    let explicitUnsupported = resolveDecision(
      entryPoint: .interactiveSheet,
      explicitCategory: "Movies",
      fallback: server,
      servers: [server],
      trackerProfiles: [],
      categoryCapability: { _ in .unsupported }
    )
    #expect(
      explicitUnsupported.hold?.reason == .missingCategoryCapability(category: "Movies")
    )

    let explicitSupported = resolveDecision(
      entryPoint: .interactiveSheet,
      explicitCategory: "Movies",
      fallback: server,
      servers: [server],
      trackerProfiles: [],
      categoryCapability: { _ in .supported }
    )
    #expect(explicitSupported.plan?.category == "Movies")
  }

  @Test("ImportTargetBinding detects mid-preflight server revision changes")
  func bindingDetectsRevisionDrift() {
    let server = Self.makeServer(name: "Seedbox", port: 9091, presets: ["/data/seedbox"])
    let decision = resolveDecision(
      entryPoint: .interactiveSheet,
      fallback: server,
      servers: [server],
      trackerProfiles: []
    )
    guard let plan = decision.plan else {
      Issue.record("Expected ready plan")
      return
    }
    #expect(plan.binding.matches(liveProfile: server) == true)

    var modifiedPresets = server
    modifiedPresets.downloadDirPresets = ["/data/other"]
    #expect(plan.binding.matches(liveProfile: modifiedPresets) == false)

    var modifiedPort = server
    modifiedPort.port = 9099
    #expect(plan.binding.matches(liveProfile: modifiedPort) == false)

    var modifiedPassword = server
    modifiedPassword.password = "rotated-secret"
    #expect(plan.binding.matches(liveProfile: modifiedPassword) == false)
  }

  @Test("Same-server unattended routing requires opt-in when profile has overrides")
  func sameServerUnattendedOptInRequired() {
    let server = Self.makeServer(name: "Active", port: 9091, presets: ["/data/special"])
    let profile = Self.makeTrackerProfile(
      name: "SameServerSite",
      hosts: ["tracker.same.example"],
      serverID: server.id,
      preset: "/data/special",
      labels: ["Movies"],
      pausedPreference: .addPaused,
      unattendedRoutingEnabled: false
    )

    let autoDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["tracker.same.example"],
      fallback: server,
      servers: [server],
      trackerProfiles: [profile]
    )
    #expect(autoDecision.hold?.reason == .unattendedOptInRequired(profileName: "SameServerSite"))
  }

  @Test("Cross-server Watch Folder import does not inherit selected server watchFolderDefaultDir")
  func crossServerWatchFolderDoesNotLeakDefaultDir() {
    let serverA = Self.makeServer(name: "Selected", port: 9091, presets: ["/data/watch-a"])
    let serverB = Self.makeServer(name: "Remote", port: 9092, presets: ["/data/remote"])
    let profile = Self.makeTrackerProfile(
      name: "RemoteSite",
      hosts: ["tracker.remote.example"],
      serverID: serverB.id,
      preset: nil,
      unattendedRoutingEnabled: true
    )

    let decision = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.remote.example"],
      watchFolderDefaultDir: "/data/watch-a",
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [profile]
    )
    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready plan")
      return
    }
    #expect(plan.targetServer.id == serverB.id)
    #expect(plan.downloadDir == nil)
  }

  @Test("Explicit server query matches trimmed exact and unambiguous substring like PurePTStore")
  func explicitServerSubstringAndTrimmedMatch() {
    let mini = Self.makeServer(name: "Mac Mini Box", port: 9091)
    let nas = Self.makeServer(name: "NAS Storage", port: 9092)

    let sub = resolveDecision(
      entryPoint: .cli,
      explicitServerQuery: " mini ",
      fallback: nas,
      servers: [mini, nas],
      trackerProfiles: []
    )
    #expect(sub.plan?.targetServer.id == mini.id)
  }

  @Test("PurePTURLRouter parses optional server and category params")
  func urlRouterParsesServerAndCategory() throws {
    let url = try #require(
      URL(
        string:
          "purept://add?magnet=magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
          + "&server=Archive-QBT&category=Movies&paused=true"
      )
    )
    let result = PurePTURLRouter.parse(url)
    guard case .success(.openAddTorrent(let prefill)) = result else {
      Issue.record("Expected openAddTorrent action, got \(result)")
      return
    }
    #expect(prefill.server == "Archive-QBT")
    #expect(prefill.category == "Movies")
    #expect(prefill.startPaused == true)
  }

  @Test("PurePTURLRouter rejects malformed server and category overrides instead of falling back")
  func urlRouterRejectsMalformedServerAndCategory() throws {
    let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
    let fallback = Self.makeServer(name: "Fallback", port: 9091)
    let other = Self.makeServer(name: "NAS 2", port: 9092)

    let malformedServers = [
      "NAS%0A2",
      "NAS%0D%0A2",
      "NAS%002",
      "NAS%092",
      "%0ANAS",
      "NAS%0A",
      "%0A",
      "NAS%0A2&server=Fallback",
      "Fallback&server=NAS%0A2",
    ]
    for rawServer in malformedServers {
      let url = try #require(URL(string: "purept://add?magnet=\(magnet)&server=\(rawServer)"))
      let parsed = PurePTURLRouter.parse(url)
      #expect(parsed == .failure(.invalidServer))
      var resolvedPlan: ImportRoutingPlan?
      if case .success(.openAddTorrent(let prefill)) = parsed {
        resolvedPlan =
          resolveDecision(
            entryPoint: .browserHandoff,
            explicitServerQuery: prefill.server,
            explicitCategory: prefill.category,
            fallback: fallback,
            servers: [fallback, other],
            trackerProfiles: []
          ).plan
      }
      #expect(resolvedPlan == nil)
    }

    let malformedCategories = [
      "Movies%0AHD",
      "Movies%0D%0AHD",
      "Movies%00HD",
      "Movies%09HD",
      "%0AMovies",
      "Movies%0A",
      "%0A",
      "Movies%0AHD&category=TV",
      "TV&category=Movies%0AHD",
    ]
    for rawCategory in malformedCategories {
      let url = try #require(
        URL(string: "purept://add?magnet=\(magnet)&category=\(rawCategory)")
      )
      let parsed = PurePTURLRouter.parse(url)
      #expect(parsed == .failure(.invalidCategory))
      var resolvedPlan: ImportRoutingPlan?
      if case .success(.openAddTorrent(let prefill)) = parsed {
        resolvedPlan =
          resolveDecision(
            entryPoint: .browserHandoff,
            explicitServerQuery: prefill.server,
            explicitCategory: prefill.category,
            fallback: fallback,
            servers: [fallback, other],
            trackerProfiles: [],
            categoryCapability: { _ in .unsupported }
          ).plan
      }
      #expect(resolvedPlan == nil)
    }

    // Omitted, empty, and whitespace-only fields without control characters still use defaults.
    for querySuffix in ["", "&server=&category=", "&server=%20%20&category=%20%20"] {
      let url = try #require(URL(string: "purept://add?magnet=\(magnet)\(querySuffix)"))
      guard case .success(.openAddTorrent(let prefill)) = PurePTURLRouter.parse(url) else {
        Issue.record("Expected success for querySuffix=\(querySuffix)")
        continue
      }
      #expect(prefill.server == nil)
      #expect(prefill.category == nil)
      let decision = resolveDecision(
        entryPoint: .browserHandoff,
        explicitServerQuery: prefill.server,
        explicitCategory: prefill.category,
        fallback: fallback,
        servers: [fallback, other],
        trackerProfiles: [],
        categoryCapability: { _ in .unsupported }
      )
      #expect(decision.plan?.targetServer.id == fallback.id)
      #expect(decision.plan?.reason == .selectedServerFallback)
    }

    // Surrounding spaces remain valid and are trimmed.
    let spacedURL = try #require(
      URL(string: "purept://add?magnet=\(magnet)&server=%20Fallback%20&category=%20Movies%20")
    )
    guard case .success(.openAddTorrent(let spacedPrefill)) = PurePTURLRouter.parse(spacedURL)
    else {
      Issue.record("Expected openAddTorrent for space-padded server/category")
      return
    }
    #expect(spacedPrefill.server == "Fallback")
    #expect(spacedPrefill.category == "Movies")

    // Localized descriptions exist in all supported languages.
    for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        #expect(PurePTURLRouteError.invalidServer.errorDescription?.isEmpty == false)
        #expect(PurePTURLRouteError.invalidCategory.errorDescription?.isEmpty == false)
      }
    }
  }

  @Test("PurePTCLIParser supports --route-by-tracker and --category flags")
  func cliParserSupportsRoutingFlags() throws {
    let command = try PurePTCLIParser.parse([
      "add",
      "sample.torrent",
      "--route-by-tracker",
      "--category",
      "TV",
      "--json",
    ])
    #expect(
      command
        == .add(
          source: "sample.torrent",
          server: nil,
          downloadDir: nil,
          paused: false,
          labels: [],
          category: "TV",
          routeByTracker: true,
          json: true
        )
    )
  }

  @Test("PurePTAutomationService routed add fails closed on corrupt JSON and held servers")
  func automationServiceRoutedAddSafetyChecks() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "import-routing-automation")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let store = PurePTStore(userDefaults: isolated.defaults)
    let magnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.alpha.example%2Fannounce"

    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        TransmissionRPCClient(profile: profile)
      }
    )

    // 1. Corrupt server profiles JSON fails closed with routingHeld.
    isolated.defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.profiles)
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await service.addTorrent(
        source: magnet,
        paused: true,
        routeByTracker: true
      )
    }

    // 2. Fresh/empty defaults resolves defaultLocal (does not fail with No server matches).
    // Explicit unsupported category must hold cleanly with missingCategoryCapability.
    isolated.defaults.removeObject(forKey: AppPersistenceKeys.profiles)
    do {
      _ = try await service.addTorrent(
        server: ServerProfile.defaultLocal.name,
        source: magnet,
        paused: true,
        category: "Movies"
      )
      Issue.record("Expected routingHeld for unsupported category")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld(let detail) = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
      #expect(detail.contains("Movies"))
    }

    // 3. Held defaultLocal server fails closed.
    let holdState = RestoreSafetyHoldState(
      heldProfileIDs: [ServerProfile.defaultLocal.id]
    )
    holdState.save(to: isolated.defaults)
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await service.addTorrent(
        server: ServerProfile.defaultLocal.name,
        source: magnet,
        paused: true,
        routeByTracker: true
      )
    }
  }

  @Test("downloadDirSource distinguishes matched presets from incidental defaults")
  func downloadDirSourceClassification() {
    let qbit = Self.makeServer(
      name: "qBit",
      engine: .qbittorrent,
      port: 8080,
      presets: ["/archive/site", "/downloads"]
    )
    let otherQbit = Self.makeServer(
      name: "OtherQBit",
      engine: .qbittorrent,
      port: 8081,
      presets: ["/other"]
    )
    let siteProfile = Self.makeTrackerProfile(
      name: "SiteA",
      hosts: ["tracker.site.example"],
      serverID: qbit.id,
      preset: "/archive/site"
    )
    let sameAsDefaultProfile = Self.makeTrackerProfile(
      name: "SiteDefault",
      hosts: ["tracker.same.example"],
      serverID: qbit.id,
      preset: "/downloads"
    )
    let sessionDirs = [
      qbit.id: "/downloads",
      otherQbit.id: "/other-default",
    ]

    // Matched preset different from daemon default
    let matchedPlan = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.site.example"],
      fallback: qbit,
      servers: [qbit, otherQbit],
      trackerProfiles: [siteProfile, sameAsDefaultProfile],
      sessionDirs: sessionDirs
    ).plan
    #expect(matchedPlan?.downloadDir == "/archive/site")
    #expect(matchedPlan?.downloadDirSource == .matchedTrackerPreset)

    // Matched preset whose path happens to equal the daemon default
    let samePresetPlan = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.same.example"],
      fallback: qbit,
      servers: [qbit, otherQbit],
      trackerProfiles: [siteProfile, sameAsDefaultProfile],
      sessionDirs: sessionDirs
    ).plan
    #expect(samePresetPlan?.downloadDir == "/downloads")
    #expect(samePresetPlan?.downloadDirSource == .matchedTrackerPreset)

    // Explicit server override to a different server falls back to that server's session default
    let overriddenServerPlan = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.site.example"],
      explicitServerID: otherQbit.id,
      fallback: qbit,
      servers: [qbit, otherQbit],
      trackerProfiles: [siteProfile, sameAsDefaultProfile],
      sessionDirs: sessionDirs
    ).plan
    #expect(overriddenServerPlan?.downloadDir == "/other-default")
    #expect(overriddenServerPlan?.downloadDirSource == .sessionDefault)

    // Unmatched torrent uses incidental session default
    let unmatchedPlan = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.unknown.example"],
      fallback: qbit,
      servers: [qbit, otherQbit],
      trackerProfiles: [siteProfile, sameAsDefaultProfile],
      sessionDirs: sessionDirs
    ).plan
    #expect(unmatchedPlan?.downloadDir == "/downloads")
    #expect(unmatchedPlan?.downloadDirSource == .sessionDefault)

    // Explicit directory override
    let explicitDirPlan = resolveDecision(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.site.example"],
      explicitDownloadDir: "/custom/override",
      fallback: qbit,
      servers: [qbit, otherQbit],
      trackerProfiles: [siteProfile, sameAsDefaultProfile],
      sessionDirs: sessionDirs
    ).plan
    #expect(explicitDirPlan?.downloadDir == "/custom/override")
    #expect(explicitDirPlan?.downloadDirSource == .explicit)

    // Watch folder default directory
    let watchPlan = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      watchFolderDefaultDir: "/watch/default",
      fallback: qbit,
      servers: [qbit, otherQbit],
      trackerProfiles: [siteProfile, sameAsDefaultProfile],
      sessionDirs: sessionDirs
    ).plan
    #expect(watchPlan?.downloadDir == "/watch/default")
    #expect(watchPlan?.downloadDirSource == .watchFolderDefault)
  }

  @Test(
    "Unreadable tracker profiles hold unattended imports without falling back",
    arguments: [
      ImportRoutingEntryPoint.rssAutoAdd,
      ImportRoutingEntryPoint.watchFolderAutoAdd,
    ]
  )
  func unreadableTrackerProfilesHoldUnattendedImports(entryPoint: ImportRoutingEntryPoint) {
    let serverA = Self.makeServer(name: "Server A", host: "a.example")
    let serverB = Self.makeServer(name: "Server B", host: "b.example")

    let withTrackers = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: ["tracker.b.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [],
      trackerProfilesUnreadable: true
    )
    #expect(withTrackers.hold?.reason == .unreadableTrackerProfiles)

    let withoutTrackers = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: [],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [],
      trackerProfilesUnreadable: true
    )
    #expect(withoutTrackers.hold?.reason == .unreadableTrackerProfiles)

    let withExplicitServerID = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: ["tracker.b.example"],
      explicitServerID: serverB.id,
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [],
      trackerProfilesUnreadable: true
    )
    #expect(withExplicitServerID.hold?.reason == .unreadableTrackerProfiles)

    let withExplicitServerQuery = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: ["tracker.b.example"],
      explicitServerQuery: serverB.name,
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [],
      trackerProfilesUnreadable: true
    )
    #expect(withExplicitServerQuery.hold?.reason == .unreadableTrackerProfiles)

    let emptyReadable = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: ["tracker.b.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [],
      trackerProfilesUnreadable: false
    )
    #expect(emptyReadable.plan?.targetServer.id == serverA.id)
    #expect(emptyReadable.plan?.reason == .selectedServerFallback)
  }

  @Test(
    "Unreadable tracker profiles do not block interactive imports",
    arguments: [
      ImportRoutingEntryPoint.interactiveSheet,
      ImportRoutingEntryPoint.browserHandoff,
      ImportRoutingEntryPoint.rssManualAdd,
    ]
  )
  func unreadableTrackerProfilesAllowInteractiveImports(entryPoint: ImportRoutingEntryPoint) {
    let serverA = Self.makeServer(name: "Server A", host: "a.example")
    let decision = resolveDecision(
      entryPoint: entryPoint,
      trackerInputs: ["tracker.b.example"],
      fallback: serverA,
      servers: [serverA],
      trackerProfiles: [],
      trackerProfilesUnreadable: true
    )
    #expect(decision.plan?.targetServer.id == serverA.id)
  }

  @Test("Unreadable tracker profiles hold reason is localized in all three languages")
  func unreadableTrackerProfilesLocalizedAcrossLanguages() {
    for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
      let text = L10n.withLanguageMode(mode) {
        ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription
      }
      #expect(!text.isEmpty)
    }
  }

  @Test(
    "validatePathSafety accepts and normalizes absolute POSIX, Windows drive, and UNC paths"
  )
  func validatePathSafetyAcceptsValidRemotePaths() {
    let cases: [(raw: String, expected: String)] = [
      // POSIX
      ("/volume1/PT/Movies", "/volume1/PT/Movies"),
      ("  /volume1/PT/Movies/  ", "/volume1/PT/Movies"),
      ("/", "/"),
      ("///", "/"),
      ("///data//movies/./sub/", "/data/movies/sub"),
      ("///\u{0301}server/share", "/\u{0301}server/share"),
      ("/data/2026:01/trailing.", "/data/2026:01/trailing."),
      // Windows drive paths
      ("D:\\PT\\Movies", "D:\\PT\\Movies"),
      ("  D:\\PT\\Movies\\  ", "D:\\PT\\Movies"),
      ("d:\\pt\\movies", "d:\\pt\\movies"),
      ("D:\\PT\\\\.\\Movies\\", "D:\\PT\\Movies"),
      ("D:\\PT\\Movies/Sub\\", "D:\\PT\\Movies\\Sub"),
      ("D:\\PT\\Movie..2026", "D:\\PT\\Movie..2026"),
      ("C:\\", "C:\\"),
      ("C:\\\\", "C:\\"),
      ("C:\\.", "C:\\"),
      ("D:/", "D:/"),
      ("D:///", "D:/"),
      ("D:/PT/Movies/", "D:/PT/Movies"),
      ("D:/PT\\Movies", "D:/PT/Movies"),
      // Windows UNC paths
      ("\\\\nas\\media", "\\\\nas\\media"),
      ("\\\\NAS\\Media\\", "\\\\NAS\\Media"),
      ("\\\\NAS\\Media\\Movies\\", "\\\\NAS\\Media\\Movies"),
      ("\\\\nas\\media\\\\.\\Movies\\", "\\\\nas\\media\\Movies"),
      ("\\\\nas/media/Movies\\", "\\\\nas\\media\\Movies"),
      ("\\\\nas\\media\\.", "\\\\nas\\media"),
      ("\\\\nas\\media\\Movie..2026", "\\\\nas\\media\\Movie..2026"),
      ("//nas/media", "//nas/media"),
      ("//NAS/Media/", "//NAS/Media"),
      ("//nas/media/Movies/", "//nas/media/Movies"),
    ]
    for item in cases {
      #expect(
        ImportRoutingResolver.validatePathSafety(item.raw) == item.expected,
        "Expected \(item.raw.debugDescription) -> \(item.expected.debugDescription)"
      )
    }
  }

  @Test(
    "validatePathSafety rejects relative paths, traversal, malformed roots, and control chars",
    arguments: [
      "",
      "   ",
      "relative/path",
      "./Movies",
      "../Movies",
      "~/Movies",
      "/data/../secret",
      "/data/..\\secret",
      "/data/bad\npath",
      "/data/bad\rpath",
      "/data/bad\0path",
      "\n/data/movies",
      "/data/movies\r\n",
      "\t/data/movies",
      "D:\\PT\\Movies\u{0007}",
      "D:\\PT\\\tMovies",
      "D:\\PT\\Movies\u{007F}",
      "D:\\PT\\Movies\n",
      "D:",
      "D:Torrents",
      "D:Torrents\\Movies",
      "D:\\Torrents\\..\\Other",
      "D:\\Torrents\\.. \\Other",
      "D:\\Torrents\\Movies.",
      "D:\\Torrents \\Movies",
      "D:\\Torrents\\ .\\Movies",
      "D:\\Torrents\\ \\Movies",
      "D:/Torrents/../Other",
      "D:\\Torrents\\file:stream",
      "1:\\PT\\Movies",
      "\\Torrents\\Movies",
      "\\/server/share",
      "/\\server\\share",
      "//\\server\\share",
      "///\\server/share",
      "\\\\",
      "\\\\\\",
      "\\\\\\server\\share\\dir",
      "\\\\server",
      "\\\\server\\",
      "//server",
      "//server/",
      "\\\\server\\\\share",
      "//server//share",
      "\\\\server.\\share",
      "\\\\server\\share.",
      "\\\\server \\share",
      "\\\\.\\C:\\Torrents",
      "\\\\. \\C:\\Torrents",
      "\\\\?\\C:\\Torrents",
      "\\\\?\\UNC\\server\\share",
      "//./C:/Torrents",
      "//?/C:/Torrents",
      "\\\\server\\.\\dir",
      "\\\\..\\share\\dir",
      "\\\\.. \\share\\dir",
      "\\\\server\\share\\..\\other",
      "\\\\server\\share\\.. \\other",
      "\\\\server\\share\\file:stream",
      "\\\\server\\share\\dir\0bad",
      // Combining marks immediately after ASCII delimiters must not bypass scalar checks.
      "D:\\PT\\..\\\u{0301}x",
      "D:\\PT\\../\u{0301}x",
      "\\\\server\\share\\..\\\u{0301}x",
      "D:\\PT\\file:\u{0301}stream",
      "D:\u{0301}\\PT\\Movies",
      "\\\\\\\u{0301}server\\share",
      "\\\\server\\\\\u{0301}share",
      "/\\\u{0301}server\\share",
    ]
  )
  func validatePathSafetyRejectsUnsafePaths(raw: String) {
    #expect(ImportRoutingResolver.validatePathSafety(raw) == nil)
  }

  @Test(
    "Ordinary fallback imports accept explicit Windows and POSIX paths without a matching tracker",
    arguments: [
      ("D:\\PT\\Movies", "D:\\PT\\Movies"),
      ("D:\\PT\\Movies\\", "D:\\PT\\Movies"),
      ("C:\\", "C:\\"),
      ("D:/PT/Series/", "D:/PT/Series"),
      ("\\\\nas\\media\\Movies\\", "\\\\nas\\media\\Movies"),
      ("//nas/media/Movies/", "//nas/media/Movies"),
      ("/volume1/PT/Movies/", "/volume1/PT/Movies"),
    ]
  )
  func ordinaryImportsAcceptWindowsAndPOSIXPaths(rawPath: String, expectedPath: String) {
    let remoteServer = Self.makeServer(
      name: "Remote-Win",
      engine: .qbittorrent,
      port: 8080,
      presets: ["D:\\PT\\Movies", "C:\\", "D:/PT/Series", "\\\\nas\\media\\Movies"]
    )

    let decision = resolveDecision(
      entryPoint: .interactiveSheet,
      explicitDownloadDir: rawPath,
      fallback: remoteServer,
      servers: [remoteServer],
      trackerProfiles: []
    )

    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready plan for \(rawPath), got \(decision)")
      return
    }
    #expect(plan.targetServer.id == remoteServer.id)
    #expect(plan.downloadDir == expectedPath)
    #expect(plan.downloadDirSource == .explicit)
    #expect(plan.reason == .selectedServerFallback)
  }

  @Test(
    "Routed presets, Watch Folder, and RSS overrides support Windows and POSIX destinations"
  )
  func routedPresetsWatchFolderAndRSSSupportWindowsAndPOSIX() {
    let winServer = Self.makeServer(
      name: "Win-QBT",
      engine: .qbittorrent,
      port: 8080,
      presets: ["D:\\PT\\Movies", "C:\\", "\\\\nas\\media\\TV"]
    )
    let posixServer = Self.makeServer(
      name: "Linux-TX",
      engine: .transmission,
      port: 9091,
      presets: ["/data/movies"]
    )

    let destinations: [(name: String, host: String, server: ServerProfile, preset: String)] = [
      ("WinMovies", "win.movies.example", winServer, "D:\\PT\\Movies"),
      ("WinRoot", "win.root.example", winServer, "C:\\"),
      ("WinUNC", "win.unc.example", winServer, "\\\\nas\\media\\TV"),
      ("PosixMovies", "posix.movies.example", posixServer, "/data/movies"),
    ]

    let profiles = destinations.map { item in
      Self.makeTrackerProfile(
        name: item.name,
        hosts: [item.host],
        serverID: item.server.id,
        preset: item.preset,
        unattendedRoutingEnabled: true
      )
    }

    for entryPoint in [
      ImportRoutingEntryPoint.interactiveSheet,
      .browserHandoff,
      .watchFolderAutoAdd,
      .rssAutoAdd,
      .rssManualAdd,
      .cli,
    ] {
      for item in destinations {
        let decision = resolveDecision(
          entryPoint: entryPoint,
          trackerInputs: [item.host],
          fallback: posixServer,
          servers: [posixServer, winServer],
          trackerProfiles: profiles
        )
        guard case .ready(let plan) = decision else {
          Issue.record("Expected ready plan for \(item.name) on \(entryPoint), got \(decision)")
          continue
        }
        #expect(plan.targetServer.id == item.server.id)
        #expect(plan.downloadDir == item.preset)
        #expect(plan.downloadDirSource == .matchedTrackerPreset)
      }
    }

    let watchDecision = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      watchFolderDefaultDir: "D:\\PT\\Watch\\",
      fallback: winServer,
      servers: [winServer],
      trackerProfiles: []
    )
    #expect(watchDecision.plan?.downloadDir == "D:\\PT\\Watch")
    #expect(watchDecision.plan?.downloadDirSource == .watchFolderDefault)
    #expect(watchDecision.plan?.reason == .watchFolderDefault)

    let rssDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      explicitDownloadDir: "\\\\nas\\media\\RSS\\",
      fallback: winServer,
      servers: [winServer],
      trackerProfiles: []
    )
    #expect(rssDecision.plan?.downloadDir == "\\\\nas\\media\\RSS")
    #expect(rssDecision.plan?.downloadDirSource == .explicit)
    #expect(rssDecision.plan?.reason == .rssRuleOverride)

    let unsafeWatch = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      watchFolderDefaultDir: "D:\\PT\\..\\Escape",
      fallback: winServer,
      servers: [winServer],
      trackerProfiles: []
    )
    #expect(unsafeWatch.hold?.reason == .unsafeDestination(path: "D:\\PT\\..\\Escape"))

    for badDir in ["D:\\PT\\Movies\r\n", "\tD:\\PT\\Movies", "\n/data/movies"] {
      let explicitHold = resolveDecision(
        entryPoint: .interactiveSheet,
        explicitDownloadDir: badDir,
        fallback: winServer,
        servers: [winServer],
        trackerProfiles: []
      )
      #expect(explicitHold.hold?.reason == .unsafeDestination(path: badDir))

      let watchHold = resolveDecision(
        entryPoint: .watchFolderAutoAdd,
        watchFolderDefaultDir: badDir,
        fallback: winServer,
        servers: [winServer],
        trackerProfiles: []
      )
      #expect(watchHold.hold?.reason == .unsafeDestination(path: badDir))
    }

    let spacesOnly = resolveDecision(
      entryPoint: .interactiveSheet,
      explicitDownloadDir: "   ",
      fallback: winServer,
      servers: [winServer],
      trackerProfiles: []
    )
    #expect(spacesOnly.plan?.downloadDir == nil)
  }

  @Test("Explicit server resolves interactive conflicts while unattended conflicts stay on hold")
  func explicitServerResolvesInteractiveConflictOnly() {
    let serverA = Self.makeServer(name: "A", port: 9091, presets: ["/data/a"])
    let serverB = Self.makeServer(name: "B", port: 9092, presets: ["/data/b"])
    let p1 = Self.makeTrackerProfile(
      name: "SiteOne",
      hosts: ["tracker.one.example"],
      serverID: serverA.id,
      preset: "/data/a",
      unattendedRoutingEnabled: true
    )
    let p2 = Self.makeTrackerProfile(
      name: "SiteTwo",
      hosts: ["tracker.two.example"],
      serverID: serverB.id,
      preset: "/data/b",
      unattendedRoutingEnabled: true
    )
    let sessionDirs = [serverA.id: "/default-a", serverB.id: "/default-b"]

    for entryPoint in [
      ImportRoutingEntryPoint.interactiveSheet,
      .browserHandoff,
      .rssManualAdd,
      .cli,
    ] {
      let resolved = resolveDecision(
        entryPoint: entryPoint,
        trackerInputs: ["tracker.one.example", "tracker.two.example"],
        explicitServerID: serverB.id,
        fallback: serverA,
        servers: [serverA, serverB],
        trackerProfiles: [p1, p2],
        sessionDirs: sessionDirs
      )
      guard case .ready(let plan) = resolved else {
        Issue.record("Expected ready plan for \(entryPoint), got \(resolved)")
        continue
      }
      #expect(plan.targetServer.id == serverB.id)
      #expect(plan.routesAwayFromFallbackServer)
      #expect(plan.matchedProfile == nil)
      #expect(plan.downloadDir == "/default-b")
      #expect(plan.downloadDirSource == .sessionDefault)
      #expect(plan.reason == .explicitServer(serverName: "B"))
    }

    for unattended in [ImportRoutingEntryPoint.watchFolderAutoAdd, .rssAutoAdd] {
      let heldByID = resolveDecision(
        entryPoint: unattended,
        trackerInputs: ["tracker.one.example", "tracker.two.example"],
        explicitServerID: serverB.id,
        fallback: serverA,
        servers: [serverA, serverB],
        trackerProfiles: [p1, p2],
        sessionDirs: sessionDirs
      )
      guard case .held(let idHold) = heldByID,
        case .conflictingProfiles = idHold.reason
      else {
        Issue.record("Expected conflictingProfiles hold for \(unattended) with explicitServerID")
        continue
      }

      let heldByQuery = resolveDecision(
        entryPoint: unattended,
        trackerInputs: ["tracker.one.example", "tracker.two.example"],
        explicitServerQuery: "B",
        fallback: serverA,
        servers: [serverA, serverB],
        trackerProfiles: [p1, p2],
        sessionDirs: sessionDirs
      )
      guard case .held(let queryHold) = heldByQuery,
        case .conflictingProfiles = queryHold.reason
      else {
        Issue.record("Expected conflictingProfiles hold for \(unattended) with explicitServerQuery")
        continue
      }
    }
  }

  @Test("matchesRevalidatedDecision catches consent, match, destination, and hold changes")
  func matchesRevalidatedDecisionChecksAllInvariants() {
    let serverA = Self.makeServer(name: "A", host: "a.example", presets: ["/a/movies"])
    let serverB = Self.makeServer(name: "B", host: "b.example", presets: ["/b/movies", "/b/tv"])
    let serverC = Self.makeServer(name: "C", host: "c.example", presets: ["/c/movies"])
    let siteB = Self.makeTrackerProfile(
      name: "Site B",
      hosts: ["tracker.b.example"],
      serverID: serverB.id,
      preset: "/b/movies",
      labels: ["SiteB"],
      pausedPreference: .startImmediately,
      unattendedRoutingEnabled: true
    )

    let initialDecision = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["tracker.b.example"],
      fallback: serverA,
      servers: [serverA, serverB, serverC],
      trackerProfiles: [siteB]
    )
    guard case .ready(let plan) = initialDecision else {
      Issue.record("Expected initial ready plan")
      return
    }
    #expect(plan.matchesRevalidatedDecision(initialDecision))

    // Opt-out turns fresh decision into hold.
    var optedOut = siteB
    optedOut.unattendedRoutingEnabled = false
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [optedOut]
        )
      )
    )

    // Removal falls back to server A.
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: []
        )
      )
    )

    // Conflicting profile added matching a second tracker host on the same torrent.
    let conflict = Self.makeTrackerProfile(
      name: "Conflict",
      hosts: ["tracker.c.example"],
      serverID: serverC.id,
      unattendedRoutingEnabled: true
    )
    let multiHostInitial = resolveDecision(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["tracker.b.example", "tracker.c.example"],
      fallback: serverA,
      servers: [serverA, serverB, serverC],
      trackerProfiles: [siteB]
    )
    guard case .ready(let multiHostPlan) = multiHostInitial else {
      Issue.record("Expected ready multi-host plan")
      return
    }
    #expect(
      !multiHostPlan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example", "tracker.c.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [siteB, conflict]
        )
      )
    )

    // Retargeted destination server.
    var retargeted = siteB
    retargeted.serverID = serverC.id
    retargeted.downloadDirectoryPreset = "/c/movies"
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [retargeted]
        )
      )
    )

    // Changed directory preset.
    var changedPreset = siteB
    changedPreset.downloadDirectoryPreset = "/b/tv"
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [changedPreset]
        )
      )
    )

    // Changed labels or paused preference.
    var changedLabels = siteB
    changedLabels.labels = ["Other"]
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [changedLabels]
        )
      )
    )
    var changedPaused = siteB
    changedPaused.pausedPreference = .addPaused
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [changedPaused]
        )
      )
    )

    // Unreadable tracker profiles.
    #expect(
      !plan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.b.example"],
          fallback: serverA,
          servers: [serverA, serverB, serverC],
          trackerProfiles: [siteB],
          trackerProfilesUnreadable: true
        )
      )
    )

    // Benign sessionDefault population on fallback target remains valid.
    let fallbackInitial = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [:]
    )
    guard case .ready(let fallbackPlan) = fallbackInitial else {
      Issue.record("Expected fallback plan")
      return
    }
    let fallbackAfterSessionFetch = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [serverA.id: "/data/default"]
    )
    #expect(fallbackPlan.matchesRevalidatedDecision(fallbackAfterSessionFetch))

    // Known sessionDefault remains valid only while unchanged; changes or removal invalidate.
    let knownDefaultInitial = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [serverA.id: "/old"]
    )
    guard case .ready(let knownDefaultPlan) = knownDefaultInitial else {
      Issue.record("Expected known default fallback plan")
      return
    }
    let knownDefaultUnchanged = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [serverA.id: "/old"]
    )
    let knownDefaultChanged = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [serverA.id: "/new"]
    )
    let knownDefaultDisappeared = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [:]
    )
    let knownDefaultChangedSource = resolveDecision(
      entryPoint: .watchFolderAutoAdd,
      trackerInputs: ["tracker.unknown.example"],
      watchFolderDefaultDir: "/old",
      fallback: serverA,
      servers: [serverA, serverB],
      trackerProfiles: [siteB],
      sessionDirs: [serverA.id: "/old"]
    )
    #expect(knownDefaultPlan.matchesRevalidatedDecision(knownDefaultUnchanged))
    #expect(!knownDefaultPlan.matchesRevalidatedDecision(knownDefaultChanged))
    #expect(!knownDefaultPlan.matchesRevalidatedDecision(knownDefaultDisappeared))
    #expect(!knownDefaultPlan.matchesRevalidatedDecision(knownDefaultChangedSource))

    // Opt-out on override-free profile still invalidates.
    let bareProfile = Self.makeTrackerProfile(
      name: "Bare",
      hosts: ["tracker.bare.example"],
      serverID: nil,
      unattendedRoutingEnabled: true
    )
    guard
      case .ready(let barePlan) = resolveDecision(
        entryPoint: .rssAutoAdd,
        trackerInputs: ["tracker.bare.example"],
        fallback: serverA,
        servers: [serverA],
        trackerProfiles: [bareProfile]
      )
    else {
      Issue.record("Expected bare profile plan")
      return
    }
    var bareOptedOut = bareProfile
    bareOptedOut.unattendedRoutingEnabled = false
    #expect(
      !barePlan.matchesRevalidatedDecision(
        resolveDecision(
          entryPoint: .rssAutoAdd,
          trackerInputs: ["tracker.bare.example"],
          fallback: serverA,
          servers: [serverA],
          trackerProfiles: [bareOptedOut]
        )
      )
    )
  }
}
