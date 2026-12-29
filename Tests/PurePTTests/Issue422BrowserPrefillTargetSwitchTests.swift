import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #422 Cross-Server Browser Prefill Download Directory Preservation")
struct Issue422BrowserPrefillTargetSwitchTests {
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

  private static func makeMagnet(trackerURL: String, hashSuffix: String = "0422") -> String {
    let encodedTracker =
      trackerURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trackerURL
    return
      "magnet:?xt=urn:btih:000000000000000000000000000000000000\(hashSuffix)"
      + "&dn=CrossServerRelease&tr=\(encodedTracker)"
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile] = [],
    categories: [TorrentCategory] = [],
    sessionDownloadDir: String = "/downloads-a",
    transport: Issue422MockTransport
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
    state.serverCategories = categories
    state.sessionConfig = Self.makeSessionConfig(downloadDir: sessionDownloadDir)
    return (state, defaults, suiteName)
  }

  private static func parseQBitAddFields(from request: URLRequest?) -> [String: String] {
    guard let request, let body = request.httpBody else { return [:] }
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

  private static func simulateCrossServerPrefill(
    state: AppState,
    prefill: AddTorrentURLPrefill,
    initialAutoFill: String,
    selectedCategory: String = ""
  ) throws -> (
    dirState: AddTorrentSheetPolicy.DownloadDirState,
    preflight: AddTorrentSheetPolicy.ResolvedDestination,
    submission: AddTorrentSheetPolicy.Submission
  ) {
    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setAutoFilled(initialAutoFill)

    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(
      fromSource: prefill.sourceURL ?? ""
    )
    let targetPlan = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: trackerInputs,
      explicitServerQuery: prefill.server,
      explicitDownloadDir: nil,
      explicitCategory: prefill.category,
      explicitLabels: prefill.labels,
      explicitPaused: prefill.startPaused,
      defaultPaused: prefill.startPaused ?? false
    ).plan

    AddTorrentSheetPolicy.applyPrefillDownloadDir(
      prefill.downloadDir,
      targetPlan: targetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )

    // Trigger target-change handling via the same helper AddTorrentSheet.onChange uses.
    let updatedTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: targetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(
      updatedTarget == targetPlan.map { AddTorrentSheetPolicy.DirectoryTarget($0.targetServer) }
    )

    // Subsequent auto-fill sync must not overwrite an explicit path.
    let fallbackDir = AddTorrentSheetPolicy.autoFillDownloadDir(
      plan: targetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    dirState.syncAutoFill(nextDir: fallbackDir)

    let explicitDir = dirState.explicitInput
    let validatedExplicitDir = explicitDir.flatMap(ImportRoutingResolver.validatePathSafety)
    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: trackerInputs,
        explicitServerQuery: prefill.server,
        explicitDownloadDir: explicitDir,
        explicitCategory: prefill.category,
        explicitLabels: prefill.labels,
        explicitPaused: prefill.startPaused,
        defaultPaused: prefill.startPaused ?? false
      ).plan
    )

    let preflight = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: validatedExplicitDir,
      selectedCategory: selectedCategory,
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: validatedExplicitDir,
      labelsInput: prefill.labels.joined(separator: ", "),
      selectedCategory: selectedCategory,
      autoManagedSelection: 0,
      explicitPausedOverride: prefill.startPaused,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    return (dirState, preflight, submission)
  }

  @Test("Cross-server browser prefill preserves /requested on qBittorrent target change and RPC")
  func crossServerPrefillPreservesExplicitDirOnQBittorrent() async throws {
    let serverA = ServerProfile(
      name: "ServerA",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/preset-a"],
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "ServerB",
      host: "127.0.0.1",
      port: 8081,
      downloadDirPresets: ["/preset-b"],
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/preset-b"
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-qbit-explicit",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnet,
      downloadDir: "/requested",
      labels: [],
      startPaused: true,
      server: "ServerB"
    )

    let (dirState, preflight, submission) = try Self.simulateCrossServerPrefill(
      state: state,
      prefill: prefill,
      initialAutoFill: "/downloads-a",
      selectedCategory: "Movies"
    )

    #expect(dirState.text == "/requested")
    #expect(dirState.lastAutoFilled == "")
    #expect(dirState.explicitInput == "/requested")
    #expect(preflight.previewDownloadDir == "/requested")
    #expect(preflight.submittedDownloadDir == "/requested")
    #expect(preflight.downloadDirSource == .explicit)
    #expect(submission.plan.targetServer.id == serverB.id)
    #expect(submission.plan.downloadDir == "/requested")
    #expect(submission.plan.downloadDirSource == .explicit)

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let request = try #require(transport.lastRequest(matching: "/torrents/add"))
    #expect(request.url?.port == 8081)
    let fields = Self.parseQBitAddFields(from: request)
    #expect(fields["savepath"] == "/requested")
    #expect(fields["category"] == "Movies")
  }

  @Test("Cross-server browser prefill preserves /requested on Transmission target change and RPC")
  func crossServerPrefillPreservesExplicitDirOnTransmission() async throws {
    let serverA = ServerProfile(
      name: "TransA",
      host: "127.0.0.1",
      port: 9091,
      downloadDirPresets: ["/preset-a"],
      engine: .transmission
    )
    let serverB = ServerProfile(
      name: "TransB",
      host: "127.0.0.1",
      port: 9092,
      downloadDirPresets: ["/preset-b"],
      engine: .transmission
    )
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/preset-b"
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-trans-explicit",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnet,
      downloadDir: "/requested",
      labels: [],
      startPaused: true,
      server: "TransB"
    )

    let (dirState, preflight, submission) = try Self.simulateCrossServerPrefill(
      state: state,
      prefill: prefill,
      initialAutoFill: "/downloads-a"
    )

    #expect(dirState.text == "/requested")
    #expect(dirState.lastAutoFilled == "")
    #expect(dirState.explicitInput == "/requested")
    #expect(preflight.previewDownloadDir == "/requested")
    #expect(preflight.submittedDownloadDir == "/requested")
    #expect(preflight.downloadDirSource == .explicit)
    #expect(submission.plan.targetServer.id == serverB.id)
    #expect(submission.plan.downloadDir == "/requested")
    #expect(submission.plan.downloadDirSource == .explicit)

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let request = try #require(transport.lastRequest(matching: "/transmission/rpc"))
    #expect(request.url?.port == 9092)
    let args = Self.parseTransmissionAddArgs(from: request)
    #expect(args["download-dir"] as? String == "/requested")
  }

  @Test("Tracker-routed cross-server prefill without server query preserves /requested")
  func trackerRoutedCrossServerPrefillPreservesExplicitDir() async throws {
    let serverA = ServerProfile(
      name: "qBitA",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "qBitB",
      host: "127.0.0.1",
      port: 8082,
      downloadDirPresets: ["/preset-b"],
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "TrackerB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/preset-b"
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-tracker-routed",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnet,
      downloadDir: "/requested",
      labels: [],
      startPaused: true
    )

    let (dirState, preflight, submission) = try Self.simulateCrossServerPrefill(
      state: state,
      prefill: prefill,
      initialAutoFill: "/downloads-a"
    )

    #expect(dirState.explicitInput == "/requested")
    #expect(preflight.submittedDownloadDir == "/requested")
    #expect(preflight.downloadDirSource == .explicit)

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let fields = Self.parseQBitAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(fields["savepath"] == "/requested")
  }

  @Test("Explicit prefill matching destination preset stays explicit when category is set")
  func explicitPrefillMatchingPresetStaysExplicitWithCategory() async throws {
    let serverA = ServerProfile(
      name: "qBitA",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "qBitB",
      host: "127.0.0.1",
      port: 8083,
      downloadDirPresets: ["/preset-b"],
      engine: .qbittorrent
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-match-preset",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnet,
      downloadDir: "/preset-b",
      labels: [],
      startPaused: true,
      server: "qBitB"
    )

    let (dirState, preflight, submission) = try Self.simulateCrossServerPrefill(
      state: state,
      prefill: prefill,
      initialAutoFill: "/preset-b",
      selectedCategory: "Movies"
    )

    #expect(dirState.explicitInput == "/preset-b")
    #expect(preflight.submittedDownloadDir == "/preset-b")
    #expect(preflight.downloadDirSource == .explicit)

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let fields = Self.parseQBitAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(fields["savepath"] == "/preset-b")
    #expect(fields["category"] == "Movies")
  }

  @Test("DownloadDirState tracks origin across target switches, edits, and prefill resets")
  func downloadDirStateOriginTransitions() {
    let targetA = AddTorrentSheetPolicy.DirectoryTarget(
      ServerProfile(name: "A", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    )
    let targetB = AddTorrentSheetPolicy.DirectoryTarget(
      ServerProfile(name: "B", host: "127.0.0.1", port: 8081, engine: .qbittorrent)
    )
    let targetC = AddTorrentSheetPolicy.DirectoryTarget(
      ServerProfile(name: "C", host: "127.0.0.1", port: 8082, engine: .transmission)
    )

    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setAutoFilled("/downloads-a")
    #expect(dirState.explicitInput == nil)

    // Explicit prefill for B survives A -> B switch and syncAutoFill.
    dirState.setExplicit("/requested", target: targetB, isPrefill: true)
    dirState.applyTargetChange(to: targetB, fallbackAutoFillDir: "/preset-b")
    dirState.syncAutoFill(nextDir: "/preset-b")
    #expect(dirState.text == "/requested")
    #expect(dirState.lastAutoFilled == "")
    #expect(dirState.explicitInput == "/requested")

    // Switching to an unrelated target C resets to C's auto-fill dir.
    dirState.applyTargetChange(to: targetC, fallbackAutoFillDir: "/default-c")
    #expect(dirState.text == "/default-c")
    #expect(dirState.lastAutoFilled == "/default-c")
    #expect(dirState.origin == .automatic)
    #expect(dirState.explicitInput == nil)

    // Explicit selection matching lastAutoFilled stays explicit.
    dirState.setUserSelection("/default-c", target: targetC)
    #expect(dirState.explicitInput == "/default-c")
    dirState.syncAutoFill(nextDir: "/other-c")
    #expect(dirState.text == "/default-c")

    // clearPrefillIfNeeded only clears prefill-origin explicit paths.
    dirState.clearPrefillIfNeeded(fallbackAutoFillDir: "/downloads-a")
    #expect(dirState.text == "/default-c")
    #expect(dirState.explicitInput == "/default-c")

    dirState.setExplicit("/prefill-a", target: targetA, isPrefill: true)
    dirState.clearPrefillIfNeeded(fallbackAutoFillDir: "/downloads-a")
    #expect(dirState.text == "/downloads-a")
    #expect(dirState.origin == .automatic)
    #expect(dirState.explicitInput == nil)

    // Unbound (held) explicit prefill survives initial resolution to B, then binds to B.
    dirState.setExplicit("/requested", target: nil, isPrefill: true)
    dirState.applyTargetChange(to: targetB, fallbackAutoFillDir: "/preset-b")
    #expect(dirState.text == "/requested")
    #expect(dirState.origin == .explicit(target: targetB, isPrefill: true))

    // User editing a held/unsafe prefill bound to B receives observedRoutingTarget (B)
    // and keeps the path bound to B.
    dirState.setExplicit("/bad\npath", target: targetB, isPrefill: true)
    dirState.setUserText("/fixed/path", target: targetB)
    dirState.applyTargetChange(to: targetB, fallbackAutoFillDir: "/preset-b")
    #expect(dirState.text == "/fixed/path")
    #expect(dirState.origin == .explicit(target: targetB, isPrefill: false))
    #expect(dirState.explicitInput == "/fixed/path")

    // Clearing the text field reverts to automatic.
    dirState.setUserText("   ", target: targetB)
    #expect(dirState.origin == .automatic)
    #expect(dirState.explicitInput == nil)
  }

  @Test("Unsafe explicit prefill path on routed target B stays held and is not reset to default")
  func unsafePrefillPathStaysHeldOnRoutedTarget() throws {
    let serverA = ServerProfile(
      name: "qBitA",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "qBitB",
      host: "127.0.0.1",
      port: 8085,
      downloadDirPresets: ["/preset-b"],
      engine: .qbittorrent
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-unsafe-prefill",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(fromSource: magnet)
    let targetPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: trackerInputs,
        explicitServerQuery: "qBitB",
        explicitDownloadDir: nil,
        defaultPaused: true
      ).plan
    )
    let targetB = AddTorrentSheetPolicy.DirectoryTarget(targetPlan.targetServer)

    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setAutoFilled("/downloads-a")
    AddTorrentSheetPolicy.applyPrefillDownloadDir(
      "/bad\npath",
      targetPlan: targetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(dirState.text == "/bad\npath")
    #expect(dirState.origin == .explicit(target: targetB, isPrefill: true))

    // Target-change handling uses targetPlan (B), never the fallback server (A).
    let appliedTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: targetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(appliedTarget == targetB)
    #expect(dirState.text == "/bad\npath")
    #expect(dirState.explicitInput == "/bad\npath")

    // Routing decision with the explicit input remains held as unsafeDestination.
    let decision = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: trackerInputs,
      explicitServerQuery: "qBitB",
      explicitDownloadDir: dirState.explicitInput,
      defaultPaused: true
    )
    guard case .held(let hold) = decision else {
      Issue.record("Expected unsafe destination hold, got \(decision)")
      return
    }
    #expect(hold.reason == .unsafeDestination(path: "/bad\npath"))

    // Fixing the unsafe path keeps it bound to B.
    dirState.setUserText("/fixed/path", target: targetB)
    #expect(dirState.origin == .explicit(target: targetB, isPrefill: false))
    #expect(dirState.explicitInput == "/fixed/path")
  }

  @Test("Held prefill targeting B is not bound to fallback A and survives hold resolution")
  func heldPrefillNotBoundToFallbackServer() throws {
    let serverA = ServerProfile(
      name: "qBitA",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "qBitB",
      host: "127.0.0.1",
      port: 8086,
      downloadDirPresets: ["/preset-b"],
      engine: .qbittorrent
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-held-prefill",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let trackerInputs = ImportRoutingResolver.extractTrackerHosts(fromSource: magnet)

    // Hold server B via credential failure so targetPlan is nil during prefill.
    state.serverCredentialFailures[serverB.id] = KeychainAccessFailure(
      kind: .locked,
      status: nil,
      redactedMessage: "Auth required"
    )
    let heldTargetPlan = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: trackerInputs,
      explicitServerQuery: "qBitB",
      explicitDownloadDir: nil,
      defaultPaused: true
    ).plan
    #expect(heldTargetPlan == nil)

    var dirState = AddTorrentSheetPolicy.DownloadDirState()
    dirState.setAutoFilled("/downloads-a")
    AddTorrentSheetPolicy.applyPrefillDownloadDir(
      "/requested",
      targetPlan: heldTargetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(dirState.origin == .explicit(target: nil, isPrefill: true))

    // While held (nil targetPlan), target-change handling must be a no-op (no binding to A).
    let noOpTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: heldTargetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(noOpTarget == nil)
    #expect(dirState.origin == .explicit(target: nil, isPrefill: true))
    #expect(dirState.text == "/requested")

    // Once the hold clears and B resolves, /requested is preserved and bound to B.
    state.serverCredentialFailures.removeValue(forKey: serverB.id)
    let resolvedTargetPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: trackerInputs,
        explicitServerQuery: "qBitB",
        explicitDownloadDir: nil,
        defaultPaused: true
      ).plan
    )
    let targetB = AddTorrentSheetPolicy.DirectoryTarget(resolvedTargetPlan.targetServer)
    let resolvedTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
      targetPlan: resolvedTargetPlan,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      to: &dirState
    )
    #expect(resolvedTarget == targetB)
    #expect(dirState.text == "/requested")
    #expect(dirState.origin == .explicit(target: targetB, isPrefill: true))
    #expect(dirState.explicitInput == "/requested")
  }

  @Test("Whitespace-only prefill downloadDir falls back to auto-fill")
  func whitespaceOnlyPrefillFallsBackToAutoFill() async throws {
    let serverA = ServerProfile(
      name: "qBitA",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "qBitB",
      host: "127.0.0.1",
      port: 8084,
      downloadDirPresets: ["/preset-b"],
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "TrackerB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/preset-b"
    )
    let transport = Issue422MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue422-whitespace-prefill",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      sessionDownloadDir: "/downloads-a",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet(trackerURL: "https://tracker.b.example/announce")
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnet,
      downloadDir: "   ",
      labels: [],
      startPaused: true,
      server: "qBitB"
    )

    let (dirState, preflight, submission) = try Self.simulateCrossServerPrefill(
      state: state,
      prefill: prefill,
      initialAutoFill: "/downloads-a"
    )

    #expect(dirState.origin == .automatic)
    #expect(dirState.explicitInput == nil)
    #expect(dirState.text == "/preset-b")
    #expect(preflight.submittedDownloadDir == "/preset-b")
    #expect(preflight.downloadDirSource == .matchedTrackerPreset)
    #expect(submission.plan.downloadDir == "/preset-b")
  }
}

private final class Issue422MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private let defaultSavePath: String
  private var recordedRequests: [URLRequest] = []

  init(defaultSavePath: String) {
    self.defaultSavePath = defaultSavePath
  }

  func lastRequest(matching suffix: String) -> URLRequest? {
    lock.withLock {
      recordedRequests.last { $0.url?.path.hasSuffix(suffix) == true }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    lock.withLock { recordedRequests.append(request) }

    func ok(_ data: Data = Data(), headers: [String: String] = [:]) throws -> (Data, URLResponse) {
      let response = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
      )
      return (data, response)
    }

    let path = url.path
    if path.hasSuffix("/transmission/rpc") {
      let payload: [String: Any] = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 1,
            "name": "CrossServerRelease",
            "hashString": "0000000000000000000000000000000000000422",
          ]
        ],
      ]
      let data = try JSONSerialization.data(withJSONObject: payload)
      return try ok(data)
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
      let json = "{\"save_path\":\"\(defaultSavePath)\"}"
      return try ok(Data(json.utf8))
    }
    if path.hasSuffix("/sync/maindata") {
      return try ok(Data(#"{"rid":1,"full_update":true,"torrents":{}}"#.utf8))
    }
    return try ok(Data("Ok.".utf8))
  }
}
