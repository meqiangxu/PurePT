import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #415 Routed Cross-Seed Folder Suggestions")
struct Issue415RoutedCrossSeedTests {
  private static func makeSessionConfig(downloadDir: String = "/downloads-a") -> SessionConfig {
    SessionConfig(
      version: "v5.0.3",
      rpcVersion: 17,
      downloadDir: downloadDir,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
  }

  private static func makeTorrent(
    id: Int,
    name: String,
    totalSize: Int64 = 1_048_576,
    downloadDir: String,
    trackerHost: String = "tracker-a.example.org",
    percentDone: Double = 1.0,
    status: TorrentStatus = .seed
  ) -> Torrent {
    Torrent(
      id: .fallback(transmissionID: id),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: status == .seed ? 0 : totalSize / 2,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: totalSize,
      downloadedEver: totalSize,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(id: 0, announce: "https://\(trackerHost)/announce", tier: 0)
      ],
      doneDate: status == .seed ? 1_700_000_100 : 0
    )
  }

  private static func makeMetadata(
    name: String = "Release.CrossSeed.2026",
    totalSize: Int64 = 1_048_576,
    trackerHost: String = "tracker-b.example.org"
  ) -> TorrentFileMetadata {
    TorrentFileMetadata(
      sourceURL: nil,
      name: name,
      totalSize: totalSize,
      fileCount: 1,
      files: [TorrentParsedFile(index: 0, pathComponents: [name], length: totalSize)],
      announceURL: "https://\(trackerHost)/announce?passkey=secret",
      trackerHost: trackerHost,
      isPrivate: true,
      torrentFileBytes: 512,
      metainfoBase64: "ZDEwOmZha2VfdG9ycmVudGU="
    )
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile] = [],
    torrents: [Torrent] = [],
    transport: Issue415MockTransport = Issue415MockTransport()
  ) throws -> (AppState, UserDefaults, String) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let state = AppState(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.trackerProfiles = trackerProfiles
    state.torrents = torrents
    state.sessionConfig = Self.makeSessionConfig(downloadDir: "/downloads-a")
    return (state, defaults, suiteName)
  }

  private static func parseQBitFormFields(from request: URLRequest?) -> [String: String] {
    guard let request, let body = request.httpBody else { return [:] }
    let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
    if contentType.contains("multipart/form-data"),
      let boundaryRange = contentType.range(of: "boundary=")
    {
      let boundary = String(contentType[boundaryRange.upperBound...])
        .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
      let text = String(decoding: body, as: UTF8.self)
      var fields: [String: String] = [:]
      for part in text.components(separatedBy: "--\(boundary)") {
        guard let headerEnd = part.range(of: "\r\n\r\n") else { continue }
        let headers = String(part[..<headerEnd.lowerBound])
        guard let nameRange = headers.range(of: "name=\""),
          let nameEnd = headers[nameRange.upperBound...].firstIndex(of: "\"")
        else { continue }
        let name = String(headers[nameRange.upperBound..<nameEnd])
        guard name != "torrents" else { continue }
        let rawValue = String(part[headerEnd.upperBound...])
        fields[name] = rawValue.trimmingCharacters(in: .newlines)
      }
      return fields
    }
    let text = String(decoding: body, as: UTF8.self)
    var components = URLComponents()
    components.percentEncodedQuery = text
    var fields: [String: String] = [:]
    for item in components.queryItems ?? [] {
      fields[item.name] = item.value ?? ""
    }
    return fields
  }

  private static func parseTransmissionAddArgs(from request: URLRequest?) -> [String: Any] {
    guard let request, let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let args = json["arguments"] as? [String: Any]
    else {
      return [:]
    }
    return args
  }

  @Test("A-only match is suppressed when torrent routes to qBittorrent B, preserving B's preset")
  func aOnlyMatchSuppressedForRoutedQBittorrentServer() async throws {
    let serverA = ServerProfile(
      name: "Server A",
      host: "127.0.0.1",
      port: 9091,
      downloadDirPresets: ["/a-presets"],
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "127.0.0.1",
      port: 8081,
      downloadDirPresets: ["/b-presets", "/b-tracker-dir"],
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "TrackerB",
      hostRules: [TrackerHostRule(host: "tracker-b.example.org", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/b-tracker-dir"
    )
    let matchingOnA = Self.makeTorrent(
      id: 1,
      name: "Release.CrossSeed.2026",
      downloadDir: "/a-only/completed"
    )
    let metadata = Self.makeMetadata(
      name: "Release.CrossSeed.2026",
      trackerHost: "tracker-b.example.org"
    )
    let transport = Issue415MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue415-a-only-qbit",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      torrents: [matchingOnA],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    #expect(planB.targetServer.id == serverB.id)
    #expect(planB.routesAwayFromFallbackServer)

    let candidates = AddTorrentSheetPolicy.resolveCrossSeedCandidates(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(candidates.isEmpty)

    var cache = AddTorrentSheetPolicy.CrossSeedCandidatesCache()
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    let keyB = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(!keyB.isTargetOnSelectedProfile)
    #expect(cache.targetKey == nil)
    #expect(cache.candidates.isEmpty)
    #expect(cache.visibleCandidates(for: keyB).isEmpty)

    // Submitting to B must keep B's tracker preset, never A's path.
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planB,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0
    )
    #expect(submission.plan.downloadDir == "/b-tracker-dir")
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      metainfoBase64: metadata.metainfoBase64,
      autoManaged: submission.autoManaged
    )
    let addRequest = transport.lastRequest(matching: "/torrents/add")
    #expect(addRequest?.url?.port == 8081)
    let fields = Self.parseQBitFormFields(from: addRequest)
    #expect(fields["savepath"] == "/b-tracker-dir")
    #expect(fields["savepath"] != "/a-only/completed")
    let port9091Requests = transport.requests(matching: { $0.url?.port == 9091 })
    #expect(port9091Requests.isEmpty)
  }

  @Test("Shared path with different contents on A and B never leaks A's candidate to B")
  func sharedPathWithDifferentContentsNeverLeaksCandidateToB() async throws {
    let serverA = ServerProfile(
      name: "Server A",
      host: "127.0.0.1",
      port: 9091,
      downloadDirPresets: ["/shared/media"],
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "127.0.0.1",
      port: 9092,
      downloadDirPresets: ["/b-downloads"],
      engine: .transmission
    )
    let trackerB = TrackerProfile(
      displayName: "TrackerB",
      hostRules: [TrackerHostRule(host: "tracker-b.example.org", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/b-downloads"
    )
    // A has the matching release at /shared/media.
    let matchingOnA = Self.makeTorrent(
      id: 10,
      name: "Release.SharedPath.2026",
      totalSize: 2_097_152,
      downloadDir: "/shared/media",
      trackerHost: "tracker-a.example.org"
    )
    // B also has /shared/media, but it holds completely different content.
    let differentContentOnB: [[String: Any]] = [
      [
        "id": 99,
        "name": "Different.Content.On.B",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 9_999_999,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.0,
        "uploadedEver": 9_999_999,
        "downloadedEver": 9_999_999,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/shared/media",
        "addedDate": 1_700_000_000,
        "trackerStats": [],
        "doneDate": 1_700_000_100,
      ]
    ]
    let metadata = Self.makeMetadata(
      name: "Release.SharedPath.2026",
      totalSize: 2_097_152,
      trackerHost: "tracker-b.example.org"
    )
    let torrentsDataOnB = try JSONSerialization.data(
      withJSONObject: ["result": "success", "arguments": ["torrents": differentContentOnB]]
    )
    let transport = Issue415MockTransport(
      transmissionTorrentsJSONByPort: [9092: torrentsDataOnB]
    )
    // Confirm B's actual inventory at /shared/media does not match the incoming release.
    let clientB = TransmissionRPCClient(profile: serverB, transport: transport)
    let torrentsOnB = try await clientB.getTorrents()
    #expect(torrentsOnB.count == 1)
    #expect(torrentsOnB[0].downloadDir == "/shared/media")
    #expect(CrossSeedMatcher.findCandidates(for: metadata, in: torrentsOnB).isEmpty)
    // Meanwhile A's inventory does match at the very same path.
    #expect(CrossSeedMatcher.findCandidates(for: metadata, in: [matchingOnA]).count == 1)

    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue415-shared-path-different-contents",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      torrents: [matchingOnA],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    #expect(planB.targetServer.id == serverB.id)
    let keyB = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(!keyB.isTargetOnSelectedProfile)

    var cache = AddTorrentSheetPolicy.CrossSeedCandidatesCache()
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.targetKey == nil)
    #expect(cache.candidates.isEmpty)
    #expect(cache.visibleCandidates(for: keyB).isEmpty)

    let stalePlanA = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker-a.example.org"],
        defaultPaused: true
      ).plan
    )
    let staleKeyA = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: stalePlanA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(
      !AddTorrentSheetPolicy.isCrossSeedSubmissionAllowed(
        expectedKey: staleKeyA,
        basePlan: planB,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch
      )
    )

    // Ensure submit routes to B with B's preset directory, not A's /shared/media.
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planB,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0
    )
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      metainfoBase64: metadata.metainfoBase64
    )
    let addRequest = transport.lastRequest { $0.url?.port == 9092 }
    #expect(addRequest != nil)
    let args = Self.parseTransmissionAddArgs(from: addRequest)
    #expect(args["download-dir"] as? String == "/b-downloads")
    #expect(args["download-dir"] as? String != "/shared/media")
    let port9091Requests = transport.requests(matching: { $0.url?.port == 9091 })
    #expect(port9091Requests.isEmpty)
  }

  @Test("Same-server route finds candidates and invalidates cache across A -> B -> A changes")
  func routeChangesInvalidateCacheAndSelection() throws {
    let serverA = ServerProfile(
      name: "Server A",
      host: "127.0.0.1",
      port: 9091,
      downloadDirPresets: ["/a-default"],
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "127.0.0.1",
      port: 9092,
      downloadDirPresets: ["/b-default"],
      engine: .transmission
    )
    let match1 = Self.makeTorrent(
      id: 1,
      name: "Release.RouteChange",
      downloadDir: "/a-seed-one",
      trackerHost: "tracker-a.example.org"
    )
    let match2 = Self.makeTorrent(
      id: 2,
      name: "Release.RouteChange",
      downloadDir: "/a-seed-two",
      trackerHost: "tracker-c.example.org"
    )
    let metadata = Self.makeMetadata(
      name: "Release.RouteChange",
      trackerHost: "tracker-b.example.org"
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue415-route-change-invalidation",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      torrents: [match1, match2]
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    // 1) Routed to A (no tracker rule yet): both candidates appear and user selects match2.
    let planA = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    let keyA = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(keyA.isTargetOnSelectedProfile)

    var cache = AddTorrentSheetPolicy.CrossSeedCandidatesCache()
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.visibleCandidates(for: keyA).count == 2)
    cache.selectCandidate(match2.id, for: keyA)
    #expect(cache.selectedCandidateID == match2.id)
    #expect(
      AddTorrentSheetPolicy.isCrossSeedSubmissionAllowed(
        expectedKey: keyA,
        basePlan: planA,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch
      )
    )

    // User applied match2's folder while routed to A.
    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setUserSelection(match2.downloadDir, target: keyA.target)
    #expect(dirState.text == "/a-seed-two")

    // 2) Add rule routing tracker-b to server B.
    state.trackerProfiles = [
      TrackerProfile(
        displayName: "TrackerB",
        hostRules: [TrackerHostRule(host: "tracker-b.example.org", matchKind: .exact)],
        serverID: serverB.id,
        downloadDirectoryPreset: "/b-default"
      )
    ]
    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    let keyB = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(!keyB.isTargetOnSelectedProfile)

    // Even BEFORE cache.update runs, stale candidates and actions are blocked on keyB.
    #expect(cache.visibleCandidates(for: keyB).isEmpty)
    #expect(cache.validatedCandidate(id: match2.id, for: keyB) == nil)
    #expect(
      !AddTorrentSheetPolicy.isCrossSeedSubmissionAllowed(
        expectedKey: keyA,
        basePlan: planB,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch
      )
    )

    // Target-change download dir sync drops A's cross-seed path and applies B's preset.
    AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: planB,
      availableCategories: [],
      sessionDownloadDir: nil,
      to: &dirState
    )
    #expect(dirState.text == "/b-default")

    // Running cache update invalidates cached candidates and previous selection.
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.targetKey == nil)
    #expect(cache.candidates.isEmpty)
    #expect(cache.selectedCandidateID == nil)

    // 3) Remove tracker rule so route returns B -> A: stale selection must not reappear.
    state.trackerProfiles = []
    let planA2 = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    let keyA2 = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planA2,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planA2,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.visibleCandidates(for: keyA2).count == 2)
    #expect(cache.selectedCandidateID == nil)
  }

  @Test("Held route, selection switch, auth revision change, and non-file mode invalidate cache")
  func heldAndStaleStatesSuppressAndInvalidateCache() throws {
    let serverA = ServerProfile(
      name: "Server A",
      host: "127.0.0.1",
      port: 9091,
      username: "alice",
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "127.0.0.1",
      port: 9092,
      engine: .transmission
    )
    let matchingOnA = Self.makeTorrent(
      id: 1,
      name: "Release.Invalidation",
      downloadDir: "/a-seed"
    )
    let metadata = Self.makeMetadata(
      name: "Release.Invalidation",
      trackerHost: "tracker-a.example.org"
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue415-held-and-stale",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      torrents: [matchingOnA]
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    func populateCache(_ cache: inout AddTorrentSheetPolicy.CrossSeedCandidatesCache) throws
      -> ImportRoutingPlan
    {
      let plan = try #require(
        state.resolveImportRouting(
          entryPoint: .interactiveSheet,
          trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
          defaultPaused: true
        ).plan
      )
      cache.update(
        mode: .torrentFile,
        metadata: metadata,
        targetPlan: plan,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch,
        selectedTorrents: state.torrents
      )
      #expect(cache.candidates.count == 1)
      return plan
    }

    var cache = AddTorrentSheetPolicy.CrossSeedCandidatesCache()

    // 1) Held route (unknown explicit server) clears cache.
    _ = try populateCache(&cache)
    let heldDecision = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
      explicitServerQuery: "missing-server",
      defaultPaused: true
    )
    #expect(heldDecision.plan == nil)
    let heldKey = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: heldDecision.plan,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(cache.visibleCandidates(for: heldKey).isEmpty)
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: heldDecision.plan,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.candidates.isEmpty)

    // 1b) Held selected server (credential failure) also holds the route and clears cache.
    _ = try populateCache(&cache)
    state.serverCredentialFailures[serverA.id] = KeychainAccessFailure(
      kind: .locked,
      status: nil,
      redactedMessage: "locked"
    )
    let heldSelectedDecision = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
      defaultPaused: true
    )
    #expect(heldSelectedDecision.plan == nil)
    let heldSelectedKey = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: heldSelectedDecision.plan,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(cache.visibleCandidates(for: heldSelectedKey).isEmpty)
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: heldSelectedDecision.plan,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.candidates.isEmpty)
    state.serverCredentialFailures.removeValue(forKey: serverA.id)

    // 2) Username/auth revision change with a FRESH plan resolved from the updated profile
    // (mirroring AddTorrentSheet.submit) must reject the previously captured CrossSeedTargetKey.
    let planBeforeAuth = try populateCache(&cache)
    let keyBeforeAuth = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planBeforeAuth,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    let updatedA = ServerProfile(
      id: serverA.id,
      name: serverA.name,
      host: serverA.host,
      port: serverA.port,
      username: "bob",
      engine: serverA.engine
    )
    state.profiles = [updatedA, serverB]
    let planAfterAuth = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    #expect(planAfterAuth.binding.matches(liveProfile: updatedA))
    let keyAfterAuth = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planAfterAuth,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(keyAfterAuth.isTargetOnSelectedProfile)
    #expect(keyAfterAuth != keyBeforeAuth)
    #expect(cache.visibleCandidates(for: keyAfterAuth).isEmpty)
    #expect(
      !AddTorrentSheetPolicy.isCrossSeedSubmissionAllowed(
        expectedKey: keyBeforeAuth,
        basePlan: planAfterAuth,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch
      )
    )
    // Stale cross-seed explicit path is reset to the new plan's auto-fill dir, while unrelated
    // manual paths are preserved.
    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setUserSelection("/a-seed", target: keyBeforeAuth.target)
    AddTorrentSheetPolicy.resetStaleCrossSeedDownloadDirIfNeeded(
      staleDir: "/a-seed",
      basePlan: planAfterAuth,
      availableCategories: [],
      sessionDownloadDir: "/downloads-a",
      to: &dirState
    )
    #expect(dirState.text == "/downloads-a")
    dirState.setUserSelection("/manual-custom", target: keyAfterAuth.target)
    AddTorrentSheetPolicy.resetStaleCrossSeedDownloadDirIfNeeded(
      staleDir: "/a-seed",
      basePlan: planAfterAuth,
      availableCategories: [],
      sessionDownloadDir: "/downloads-a",
      to: &dirState
    )
    #expect(dirState.text == "/manual-custom")

    // 2b) Password-only update bumps connectionEpoch with the exact same ServerProfile; stale key
    // is rejected even before torrents are cleared or cache.update runs.
    state.profiles = [serverA, serverB]
    let planBeforeEpoch = try populateCache(&cache)
    let keyBeforeEpoch = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planBeforeEpoch,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    _ = state.rpcExecutor.advanceConnectionEpoch()
    let planAfterEpoch = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(from: metadata),
        defaultPaused: true
      ).plan
    )
    let keyAfterEpoch = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planAfterEpoch,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(keyAfterEpoch.isTargetOnSelectedProfile)
    #expect(keyAfterEpoch != keyBeforeEpoch)
    #expect(cache.visibleCandidates(for: keyAfterEpoch).isEmpty)
    #expect(
      !AddTorrentSheetPolicy.isCrossSeedSubmissionAllowed(
        expectedKey: keyBeforeEpoch,
        basePlan: planAfterEpoch,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch
      )
    )

    // 3) Selected profile switches A -> B while explicit route stays pinned to A.
    let planPinnedA = try populateCache(&cache)
    state.selectProfile(serverB.id)
    let keySelectedB = AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: planPinnedA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch
    )
    #expect(!keySelectedB.isTargetOnSelectedProfile)
    #expect(cache.visibleCandidates(for: keySelectedB).isEmpty)
    cache.update(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planPinnedA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.candidates.isEmpty)

    // 4) Restore A, repopulate, then switch to .magnetOrURL and nil metadata.
    state.selectProfile(serverA.id)
    state.torrents = [matchingOnA]
    let validPlanA = try populateCache(&cache)
    cache.update(
      mode: .magnetOrURL,
      metadata: metadata,
      targetPlan: validPlanA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.candidates.isEmpty)

    _ = try populateCache(&cache)
    cache.update(
      mode: .torrentFile,
      metadata: nil,
      targetPlan: validPlanA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(cache.candidates.isEmpty)
  }
}

private final class Issue415MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []
  private let transmissionTorrentsJSONByPort: [Int: Data]

  init(transmissionTorrentsJSONByPort: [Int: Data] = [:]) {
    self.transmissionTorrentsJSONByPort = transmissionTorrentsJSONByPort
  }

  func lastRequest(matching suffix: String) -> URLRequest? {
    lock.withLock {
      recordedRequests.last { $0.url?.path.hasSuffix(suffix) == true }
    }
  }

  func lastRequest(matching predicate: (URLRequest) -> Bool) -> URLRequest? {
    lock.withLock {
      recordedRequests.last(where: predicate)
    }
  }

  func requests(matching predicate: (URLRequest) -> Bool) -> [URLRequest] {
    lock.withLock {
      recordedRequests.filter(predicate)
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let port = url.port ?? 80
    lock.withLock { recordedRequests.append(request) }

    func ok(_ data: Data = Data(), headers: [String: String] = [:]) throws -> (Data, URLResponse) {
      let response = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
      )
      return (data, response)
    }

    let path = url.path
    if path.hasSuffix("/transmission/rpc") {
      let bodyObj =
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        ?? [:]
      let method = bodyObj["method"] as? String ?? ""
      if method == "torrent-get" {
        let data =
          transmissionTorrentsJSONByPort[port]
          ?? Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8)
        return try ok(data)
      }
      let payload: [String: Any] = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 42,
            "name": "Release.CrossSeed.2026",
            "hashString": "0000000000000000000000000000000000000415",
          ]
        ],
      ]
      return try ok(try JSONSerialization.data(withJSONObject: payload))
    }
    if path.hasSuffix("/auth/login") {
      return try ok(Data("Ok.".utf8), headers: ["Set-Cookie": "SID=test; Path=/"])
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try ok(Data("2.11.0".utf8))
    }
    if path.hasSuffix("/app/version") {
      return try ok(Data("v5.0.3".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      return try ok(Data("{\"save_path\":\"/downloads-\(port)\"}".utf8))
    }
    if path.hasSuffix("/sync/maindata") {
      return try ok(Data(#"{"rid":1,"full_update":true,"torrents":{}}"#.utf8))
    }
    return try ok(Data("Ok.".utf8))
  }
}
