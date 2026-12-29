import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #430 Conflict Target Choice in Add Torrent")
struct Issue430ConflictTargetChoiceTests {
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

  private static func makeTwoTrackerMetadata(
    name: String = "MultiTracker.Release.2026",
    totalSize: Int64 = 1_048_576,
    trackerHosts: [String] = ["tracker-a.example.org", "tracker-b.example.org"]
  ) -> TorrentFileMetadata {
    let firstHost = trackerHosts.first ?? "tracker-a.example.org"
    return TorrentFileMetadata(
      sourceURL: nil,
      name: name,
      totalSize: totalSize,
      fileCount: 1,
      files: [TorrentParsedFile(index: 0, pathComponents: [name], length: totalSize)],
      announceURL: "https://\(firstHost)/announce?passkey=secret",
      trackerHost: firstHost,
      isPrivate: true,
      torrentFileBytes: 512,
      metainfoBase64: "ZDEwOmZha2VfdG9ycmVudGU=",
      trackerHosts: trackerHosts
    )
  }

  private static func makeTorrent(
    id: Int,
    name: String,
    totalSize: Int64 = 1_048_576,
    downloadDir: String,
    trackerHost: String = "tracker-a.example.org"
  ) -> Torrent {
    Torrent(
      id: .fallback(transmissionID: id),
      transmissionID: id,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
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
      doneDate: 1_700_000_100
    )
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile],
    torrents: [Torrent] = [],
    transport: Issue430MockTransport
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

  private static func makeProfiles(
    engineB: EngineKind = .transmission
  ) -> (ServerProfile, ServerProfile, [TrackerProfile]) {
    let serverA = ServerProfile(
      name: "Server A",
      host: "server-a.example.org",
      port: 9091,
      downloadDirPresets: ["/data/a"]
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "server-b.example.org",
      port: engineB == .qbittorrent ? 8080 : 9092,
      rpcPath: engineB == .qbittorrent ? "" : "/transmission/rpc",
      downloadDirPresets: ["/data/b"],
      engine: engineB
    )
    let profileA = TrackerProfile(
      displayName: "Site A",
      hostRules: [TrackerHostRule(host: "tracker-a.example.org", matchKind: .exact)],
      serverID: serverA.id,
      downloadDirectoryPreset: "/data/a",
      unattendedRoutingEnabled: true
    )
    let profileB = TrackerProfile(
      displayName: "Site B",
      hostRules: [TrackerHostRule(host: "tracker-b.example.org", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/data/b",
      unattendedRoutingEnabled: true
    )
    return (serverA, serverB, [profileA, profileB])
  }

  private static func transmissionMethod(from request: URLRequest) -> String? {
    guard let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    else {
      return nil
    }
    return json["method"] as? String
  }

  @Test("Choosing B for a two-profile torrent recomputes path and adds only to B")
  func chooseBForConflictingFileSendsAddOnlyToB() async throws {
    let (serverA, serverB, trackerProfiles) = Self.makeProfiles(engineB: .transmission)
    let metadata = Self.makeTwoTrackerMetadata()
    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(from: metadata)
    let transport = Issue430MockTransport()
    let torrentOnA = Self.makeTorrent(
      id: 1,
      name: metadata.name,
      totalSize: metadata.totalSize,
      downloadDir: "/downloads-a/existing"
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "chooseB",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: trackerProfiles,
      torrents: [torrentOnA],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    // Initial state before parsing finishes auto-fills from Server A.
    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setAutoFilled("/downloads-a")
    let torrentSource = AddTorrentSheetPolicy.explicitTargetSource(
      mode: .torrentFile,
      magnetInput: "",
      torrentParseGeneration: 1
    )
    var explicitTargetChoice: AddTorrentSheetPolicy.ExplicitTargetChoice?
    var explicitServerOverride: String?

    // After parsing, conflict holds regardless of global selection.
    let initialDecision = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: trackerInputs,
      explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        explicitTargetChoice,
        currentSource: torrentSource
      )
    )
    guard case .held(let initialHold) = initialDecision,
      case .conflictingProfiles = initialHold.reason
    else {
      Issue.record("Expected conflictingProfiles hold, got \(initialDecision)")
      return
    }
    #expect(
      AddTorrentSheetPolicy.resolveCrossSeedCandidates(
        mode: .torrentFile,
        metadata: metadata,
        targetPlan: initialDecision.plan,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch,
        selectedTorrents: state.torrents
      ).isEmpty
    )

    // User explicitly picks Server B for this import.
    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      serverB.id,
      source: torrentSource,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )
    let decisionB = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: trackerInputs,
      explicitServerQuery: explicitServerOverride,
      explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        explicitTargetChoice,
        currentSource: torrentSource
      )
    )
    let planB = try #require(decisionB.plan)
    #expect(planB.targetServer.id == serverB.id)
    #expect(planB.routesAwayFromFallbackServer)
    #expect(planB.reason == .explicitServer(serverName: serverB.name))
    #expect(planB.matchedProfile == nil)
    #expect(planB.downloadDir == nil)
    #expect(planB.downloadDirSource == .sessionDefault)
    #expect(state.selectedProfileID == serverA.id)

    let updatedTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: planB,
      availableCategories: [],
      sessionDownloadDir: nil,
      to: &dirState
    )
    #expect(updatedTarget == AddTorrentSheetPolicy.DirectoryTarget(serverB))
    #expect(dirState.text.isEmpty)

    let preflight = AddTorrentSheetPolicy.resolveDestination(
      plan: planB,
      validatedExplicitDir: dirState.explicitInput,
      selectedCategory: "",
      autoManagedSelection: 0
    )
    #expect(preflight.previewDownloadDir.isEmpty)
    #expect(preflight.submittedDownloadDir == nil)

    // Cross-seed candidates from Server A must stay hidden when targeting Server B.
    #expect(
      AddTorrentSheetPolicy.resolveCrossSeedCandidates(
        mode: .torrentFile,
        metadata: metadata,
        targetPlan: planB,
        selectedProfile: state.selectedProfile,
        connectionEpoch: state.connectionEpoch,
        selectedTorrents: state.torrents
      ).isEmpty
    )

    // Submit using the resolved plan and verify only Server B receives torrent-add.
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planB,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0,
      sessionDownloadDir: nil
    )
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      metainfoBase64: metadata.metainfoBase64,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    #expect(state.selectedProfileID == serverA.id)
    let recorded = await transport.recordedRequests()
    let addHosts = recorded.compactMap { request -> String? in
      guard Self.transmissionMethod(from: request) == "torrent-add" else { return nil }
      return request.url?.host
    }
    #expect(addHosts == ["server-b.example.org"])
  }

  @Test(
    "Switching target from B to A restores A's path and cross-seed candidates, then resetting holds"
  )
  func switchTargetAndResetBehavior() async throws {
    let (serverA, serverB, trackerProfiles) = Self.makeProfiles(engineB: .transmission)
    let metadata = Self.makeTwoTrackerMetadata()
    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(from: metadata)
    let transport = Issue430MockTransport()
    let torrentOnA = Self.makeTorrent(
      id: 42,
      name: metadata.name,
      totalSize: metadata.totalSize,
      downloadDir: "/downloads-a/seeding"
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "switchAndReset",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: trackerProfiles,
      torrents: [torrentOnA],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setExplicit("/custom-a", target: AddTorrentSheetPolicy.DirectoryTarget(serverA))
    let torrentSource = AddTorrentSheetPolicy.explicitTargetSource(
      mode: .torrentFile,
      magnetInput: "",
      torrentParseGeneration: 1
    )
    var explicitTargetChoice: AddTorrentSheetPolicy.ExplicitTargetChoice?
    var explicitServerOverride: String? = "stale-prefill-server"

    // Selecting B clears any stale prefill server query and clears A's explicit dir.
    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      serverB.id,
      source: torrentSource,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )
    #expect(explicitServerOverride == nil)
    #expect(explicitTargetChoice?.serverID == serverB.id)

    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: trackerInputs,
        explicitServerQuery: explicitServerOverride,
        explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
          explicitTargetChoice,
          currentSource: torrentSource
        )
      ).plan
    )
    AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: planB,
      availableCategories: [],
      sessionDownloadDir: nil,
      to: &dirState
    )
    #expect(dirState.text.isEmpty)

    // Switching from B to A recomputes A's session default and restores A's cross-seed matches.
    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      serverA.id,
      source: torrentSource,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )
    let planA = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: trackerInputs,
        explicitServerQuery: explicitServerOverride,
        explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
          explicitTargetChoice,
          currentSource: torrentSource
        )
      ).plan
    )
    #expect(planA.targetServer.id == serverA.id)
    #expect(!planA.routesAwayFromFallbackServer)
    #expect(planA.downloadDir == "/downloads-a")
    AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: planA,
      availableCategories: [],
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(dirState.text == "/downloads-a")

    let candidatesOnA = AddTorrentSheetPolicy.resolveCrossSeedCandidates(
      mode: .torrentFile,
      metadata: metadata,
      targetPlan: planA,
      selectedProfile: state.selectedProfile,
      connectionEpoch: state.connectionEpoch,
      selectedTorrents: state.torrents
    )
    #expect(candidatesOnA.count == 1)
    #expect(candidatesOnA.first?.downloadDir == "/downloads-a/seeding")

    // Selecting B, setting a manual path bound to B, and resetting to held clears B's path
    // and clears directoryTarget so the next resolved route (even back to B) runs a fresh update.
    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      serverB.id,
      source: torrentSource,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )
    let targetB = AddTorrentSheetPolicy.DirectoryTarget(serverB)
    var directoryTarget: AddTorrentSheetPolicy.DirectoryTarget? = targetB
    dirState.setUserSelection("/data/b", target: targetB)
    #expect(dirState.origin == .explicit(target: targetB, isPrefill: false))

    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      nil,
      source: torrentSource,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )
    let resetDecision = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: trackerInputs,
      explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        explicitTargetChoice,
        currentSource: torrentSource
      )
    )
    guard case .held(let hold) = resetDecision,
      case .conflictingProfiles = hold.reason
    else {
      Issue.record("Expected conflictingProfiles hold after reset, got \(resetDecision)")
      return
    }
    AddTorrentSheetPolicy.resetAfterClearingExplicitTarget(
      previousTarget: directoryTarget,
      downloadDirState: &dirState,
      directoryTarget: &directoryTarget
    )
    #expect(dirState.text.isEmpty)
    #expect(dirState.origin == .automatic)
    #expect(directoryTarget == nil)

    // Untargeted prefill paths must remain intact when clearing explicitTargetServerID to held.
    var prefillDirState = AddTorrentSheetPolicy.DownloadDirState()
    prefillDirState.setExplicit("/prefill/path", target: nil, isPrefill: true)
    var prefillDirectoryTarget: AddTorrentSheetPolicy.DirectoryTarget? = targetB
    AddTorrentSheetPolicy.resetAfterClearingExplicitTarget(
      previousTarget: prefillDirectoryTarget,
      downloadDirState: &prefillDirState,
      directoryTarget: &prefillDirectoryTarget
    )
    #expect(prefillDirState.text == "/prefill/path")
    #expect(prefillDirState.origin == .explicit(target: nil, isPrefill: true))
    #expect(prefillDirectoryTarget == nil)
  }

  @Test("Cross-engine choice updates category controls and held servers stay blocked")
  func crossEngineCategoryControlsAndHeldServerGuard() throws {
    let (serverA, qbitB, trackerProfiles) = Self.makeProfiles(engineB: .qbittorrent)
    let metadata = Self.makeTwoTrackerMetadata()
    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(from: metadata)
    let transport = Issue430MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "crossEngine",
      profiles: [serverA, qbitB],
      selectedProfileID: serverA.id,
      trackerProfiles: trackerProfiles,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    // Global switch alone does not resolve the conflict.
    state.selectedProfileID = qbitB.id
    let stillHeld = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: trackerInputs
    )
    guard case .held(let hold) = stillHeld,
      case .conflictingProfiles = hold.reason
    else {
      Issue.record("Expected conflict to remain held after global selection change")
      return
    }
    state.selectedProfileID = serverA.id

    // Selecting qBittorrent B enables category controls bound to B without leaking A's path.
    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: trackerInputs,
        explicitServerID: qbitB.id
      ).plan
    )
    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setAutoFilled("/downloads-a")
    AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: planB,
      availableCategories: [],
      sessionDownloadDir: nil,
      to: &dirState
    )
    #expect(dirState.text.isEmpty)

    let controls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planB,
      canAddressTarget: true,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: [],
      remoteCache: AddTorrentSheetPolicy.TargetCategoryCache(),
      selectedCategory: "",
      selectedCategoryTarget: nil,
      autoManagedSelection: 0
    )
    #expect(controls.isVisible)
    #expect(controls.target?.profileID == qbitB.id)

    // Marking B as held keeps explicit selection of B fail-closed.
    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [qbitB.id])
    #expect(state.isServerHeldForRouting(qbitB.id))
    let heldDecision = state.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: trackerInputs,
      explicitServerID: qbitB.id
    )
    guard case .held(let serverHold) = heldDecision,
      case .unavailableServer = serverHold.reason
    else {
      Issue.record("Expected unavailableServer hold for held target, got \(heldDecision)")
      return
    }
  }

  @Test(
    "Replacing a conflicting magnet via editor paste matches button paste and clears choice"
  )
  func replacingConflictingMagnetInEditorClearsChoiceAndMatchesButtonPaste() async throws {
    let (serverA, serverB, trackerProfiles) = Self.makeProfiles(engineB: .transmission)
    let conflictingMagnet =
      "magnet:?xt=urn:btih:1111111111111111111111111111111111111111"
      + "&tr=https://tracker-a.example.org/announce"
      + "&tr=https://tracker-b.example.org/announce"
    let siteAMagnet =
      "magnet:?xt=urn:btih:2222222222222222222222222222222222222222"
      + "&tr=https://tracker-a.example.org/announce"
    let otherConflictingMagnet =
      "magnet:?xt=urn:btih:3333333333333333333333333333333333333333"
      + "&tr=https://tracker-a.example.org/announce"
      + "&tr=https://tracker-b.example.org/announce"

    let transport = Issue430MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "replaceMagnetInEditor",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: trackerProfiles,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    func runScenario(
      replacement: String,
      forceClearTarget: Bool
    ) -> (
      decision: ImportRoutingDecision,
      choice: AddTorrentSheetPolicy.ExplicitTargetChoice?,
      dirState: AddTorrentSheetPolicy.DownloadDirState,
      directoryTarget: AddTorrentSheetPolicy.DirectoryTarget?
    ) {
      var magnetInput = conflictingMagnet
      var explicitTargetChoice: AddTorrentSheetPolicy.ExplicitTargetChoice?
      var explicitServerOverride: String?
      var dirState = AddTorrentSheetPolicy.DownloadDirState()
      let targetB = AddTorrentSheetPolicy.DirectoryTarget(serverB)
      var directoryTarget: AddTorrentSheetPolicy.DirectoryTarget? = targetB

      let initialSource = AddTorrentSheetPolicy.explicitTargetSource(
        mode: .magnetOrURL,
        magnetInput: magnetInput,
        torrentParseGeneration: 0
      )
      AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
        serverB.id,
        source: initialSource,
        explicitTargetChoice: &explicitTargetChoice,
        explicitServerOverride: &explicitServerOverride
      )
      dirState.setUserSelection("/custom-b", target: targetB)

      let cleared = AddTorrentSheetPolicy.applyMagnetInputChange(
        replacement,
        forceClearTarget: forceClearTarget,
        magnetInput: &magnetInput,
        explicitTargetChoice: &explicitTargetChoice
      )
      let currentSource = AddTorrentSheetPolicy.explicitTargetSource(
        mode: .magnetOrURL,
        magnetInput: magnetInput,
        torrentParseGeneration: 0
      )
      let decision = state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnetInput),
        explicitServerQuery: explicitServerOverride,
        explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
          explicitTargetChoice,
          currentSource: currentSource
        )
      )
      if cleared {
        if let nextPlan = decision.plan {
          let nextSessionDir =
            nextPlan.routesAwayFromFallbackServer ? nil : state.sessionConfig?.downloadDir
          directoryTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
            targetPlan: nextPlan,
            availableCategories: [],
            sessionDownloadDir: nextSessionDir,
            to: &dirState
          )
        } else {
          AddTorrentSheetPolicy.resetAfterClearingExplicitTarget(
            previousTarget: directoryTarget,
            downloadDirState: &dirState,
            directoryTarget: &directoryTarget
          )
        }
      }
      return (decision, explicitTargetChoice, dirState, directoryTarget)
    }

    // Keyboard paste (forceClearTarget: false) and Paste button (forceClearTarget: true)
    // must both clear the stale B choice and resolve identically to Server A.
    let editorResult = runScenario(replacement: siteAMagnet, forceClearTarget: false)
    let buttonResult = runScenario(replacement: siteAMagnet, forceClearTarget: true)

    let editorPlan = try #require(editorResult.decision.plan)
    let buttonPlan = try #require(buttonResult.decision.plan)
    #expect(editorResult.choice == nil)
    #expect(buttonResult.choice == nil)
    #expect(editorPlan.targetServer.id == serverA.id)
    #expect(buttonPlan.targetServer.id == serverA.id)
    #expect(editorPlan.reason == buttonPlan.reason)
    #expect(editorPlan.downloadDir == "/data/a")
    #expect(buttonPlan.downloadDir == "/data/a")
    #expect(editorResult.dirState.text == "/data/a")
    #expect(buttonResult.dirState.text == "/data/a")
    #expect(editorResult.directoryTarget == AddTorrentSheetPolicy.DirectoryTarget(serverA))
    #expect(buttonResult.directoryTarget == AddTorrentSheetPolicy.DirectoryTarget(serverA))

    // Replacing with a different conflicting magnet clears the choice and holds again.
    let newConflict = runScenario(replacement: otherConflictingMagnet, forceClearTarget: false)
    #expect(newConflict.choice == nil)
    guard case .held(let conflictHold) = newConflict.decision,
      case .conflictingProfiles = conflictHold.reason
    else {
      Issue.record("Expected conflictingProfiles hold for new magnet, got \(newConflict.decision)")
      return
    }
    #expect(newConflict.dirState.text.isEmpty)
    #expect(newConflict.directoryTarget == nil)

    // Surrounding whitespace edits keep the explicit choice active.
    let whitespaceEdit = runScenario(
      replacement: "  \(conflictingMagnet)\n",
      forceClearTarget: false
    )
    #expect(whitespaceEdit.choice?.serverID == serverB.id)
    #expect(whitespaceEdit.decision.plan?.targetServer.id == serverB.id)
    #expect(whitespaceEdit.dirState.text == "/custom-b")

    // Clearing the editor clears the explicit choice and returns to fallback Server A.
    let clearedEditor = runScenario(replacement: "", forceClearTarget: false)
    #expect(clearedEditor.choice == nil)
    let fallbackPlan = try #require(clearedEditor.decision.plan)
    #expect(fallbackPlan.targetServer.id == serverA.id)
    #expect(fallbackPlan.reason == .selectedServerFallback)
    #expect(clearedEditor.dirState.text == "/downloads-a")

    // Submitting the resolved plan after editor paste sends torrent-add only to Server A.
    _ = try await state.addTorrentRouted(
      plan: editorPlan,
      filenameOrMagnet: siteAMagnet,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let addHosts = await transport.recordedRequests().compactMap { request -> String? in
      guard Self.transmissionMethod(from: request) == "torrent-add" else { return nil }
      return request.url?.host
    }
    #expect(addHosts == ["server-a.example.org"])
  }

  @Test("Torrent parse generation, mode switches, and in-flight parses invalidate target choices")
  func torrentGenerationAndCrossModeInvalidation() {
    let (_, serverB, _) = Self.makeProfiles()
    let gen1Source = AddTorrentSheetPolicy.explicitTargetSource(
      mode: .torrentFile,
      magnetInput: "",
      torrentParseGeneration: 1
    )
    let gen2Source = AddTorrentSheetPolicy.explicitTargetSource(
      mode: .torrentFile,
      magnetInput: "",
      torrentParseGeneration: 2
    )
    let magnetSource = AddTorrentSheetPolicy.explicitTargetSource(
      mode: .magnetOrURL,
      magnetInput: "",
      torrentParseGeneration: 1
    )

    var explicitTargetChoice: AddTorrentSheetPolicy.ExplicitTargetChoice?
    var explicitServerOverride: String?
    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      serverB.id,
      source: gen1Source,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )

    // Matching generation stays active.
    #expect(
      AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        explicitTargetChoice,
        currentSource: gen1Source
      ) == serverB.id
    )
    // Advancing torrentParseGeneration invalidates the choice immediately.
    #expect(
      AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        explicitTargetChoice,
        currentSource: gen2Source
      ) == nil
    )
    // Switching mode to magnetOrURL invalidates a torrentFile-bound choice.
    #expect(
      AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        explicitTargetChoice,
        currentSource: magnetSource
      ) == nil
    )

    // Magnet editor updates clear a stale torrentFile-bound choice.
    var magnetInput = ""
    let cleared = AddTorrentSheetPolicy.applyMagnetInputChange(
      "magnet:?xt=urn:btih:2222222222222222222222222222222222222222",
      forceClearTarget: false,
      magnetInput: &magnetInput,
      explicitTargetChoice: &explicitTargetChoice
    )
    #expect(cleared)
    #expect(explicitTargetChoice == nil)

    // Binding is blocked only while a .torrent file parse is actively running.
    #expect(
      !AddTorrentSheetPolicy.canSelectExplicitTargetServer(
        mode: .torrentFile,
        isParsingTorrentFile: true
      )
    )
    #expect(
      AddTorrentSheetPolicy.canSelectExplicitTargetServer(
        mode: .torrentFile,
        isParsingTorrentFile: false
      )
    )
    #expect(
      AddTorrentSheetPolicy.canSelectExplicitTargetServer(
        mode: .magnetOrURL,
        isParsingTorrentFile: true
      )
    )
  }
}

private actor Issue430MockTransport: RPCTransport {
  private var requests: [URLRequest] = []

  func recordedRequests() -> [URLRequest] {
    requests
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    requests.append(request)
    let url = request.url ?? URL(fileURLWithPath: "/")
    let method =
      request.httpBody
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["method"]
      as? String
    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "version": "5.0.3",
          "rpc-version": 17,
          "download-dir": "/default-b",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
    case "torrent-add":
      payload = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 9,
            "name": "MultiTracker.Release.2026",
            "hashString": "0000000000000000000000000000000000000430",
          ]
        ],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      ) ?? URLResponse()
    return (data, response)
  }
}
