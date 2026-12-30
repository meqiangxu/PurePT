import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #489 Browser Routing Overrides Cleared on Magnet Replacement")
struct Issue489BrowserOverrideReplacementTests {
  private static let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  private static let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  private static let hashConflict = "cccccccccccccccccccccccccccccccccccccccc"

  private static func makeMagnet(hash: String, trackerURL: String, name: String) -> String {
    let encodedTracker =
      trackerURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trackerURL
    return "magnet:?xt=urn:btih:\(hash)&dn=\(name)&tr=\(encodedTracker)"
  }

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

  private static func makeProfiles() -> (serverA: ServerProfile, serverB: ServerProfile) {
    let serverA = ServerProfile(
      name: "ServerA",
      host: "server-a.example.org",
      port: 8080,
      downloadDirPresets: ["/downloads-a"],
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "ServerB",
      host: "server-b.example.org",
      port: 8081,
      downloadDirPresets: ["/data/b"],
      engine: .qbittorrent
    )
    return (serverA, serverB)
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile],
    transport: Issue489MockTransport,
    sessionDownloadDir: String = "/downloads-a"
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

  @MainActor
  private struct SimulatedSheet {
    var magnetInput: String
    var explicitTargetChoice: AddTorrentSheetPolicy.ExplicitTargetChoice?
    var prefillBinding: AddTorrentSheetPolicy.PrefillOverrideBinding
    var explicitServerOverride: String?
    var explicitCategoryOverride: String?
    var explicitPausedOverride: Bool?
    var startPaused: Bool
    var dirState: AddTorrentSheetPolicy.DownloadDirState
    var directoryTarget: AddTorrentSheetPolicy.DirectoryTarget?
    var selectedCategory: String = ""
    var selectedCategoryTarget: ServerCategoryTarget?
    var autoManagedSelection: Int = 0

    static func fromPrefill(
      _ prefill: AddTorrentURLPrefill,
      state: AppState
    ) -> SimulatedSheet {
      let magnetInput = prefill.sourceURL ?? ""
      let nextPaused = prefill.startPaused ?? false
      let prefillBinding = AddTorrentSheetPolicy.PrefillOverrideBinding(
        source: prefill.sourceURL,
        ownsPausedState: prefill.startPaused != nil
      )
      var sheet = SimulatedSheet(
        magnetInput: magnetInput,
        explicitTargetChoice: nil,
        prefillBinding: prefillBinding,
        explicitServerOverride: prefill.server,
        explicitCategoryOverride: prefill.category,
        explicitPausedOverride: prefill.startPaused,
        startPaused: nextPaused,
        dirState: AddTorrentSheetPolicy.DownloadDirState(),
        directoryTarget: nil
      )
      let plan = sheet.resolveRouting(state: state).plan
      let sessionDir =
        plan?.routesAwayFromFallbackServer == false ? state.sessionConfig?.downloadDir : nil
      AddTorrentSheetPolicy.applyPrefillDownloadDir(
        prefill.downloadDir,
        targetPlan: plan,
        availableCategories: [],
        sessionDownloadDir: sessionDir,
        to: &sheet.dirState
      )
      sheet.directoryTarget = plan.map { AddTorrentSheetPolicy.DirectoryTarget($0.targetServer) }
      return sheet
    }

    func resolveRouting(state: AppState) -> ImportRoutingDecision {
      let currentSource = AddTorrentSheetPolicy.explicitTargetSource(
        mode: .magnetOrURL,
        magnetInput: magnetInput,
        torrentParseGeneration: 0
      )
      return state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnetInput),
        explicitServerQuery: explicitServerOverride,
        explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
          explicitTargetChoice,
          currentSource: currentSource
        ),
        explicitDownloadDir: dirState.explicitInput,
        explicitCategory: explicitCategoryOverride,
        explicitPaused: explicitPausedOverride,
        defaultPaused: startPaused
      )
    }

    @discardableResult
    mutating func applyMagnetInputChange(
      _ newValue: String,
      forceClearTarget: Bool = false,
      state: AppState
    ) -> AddTorrentSheetPolicy.MagnetInputChangeResult {
      let previousTarget = directoryTarget
      let outcome = AddTorrentSheetPolicy.applyMagnetInputChange(
        newValue,
        forceClearTarget: forceClearTarget,
        magnetInput: &magnetInput,
        explicitTargetChoice: &explicitTargetChoice,
        prefillBinding: &prefillBinding,
        explicitServerOverride: &explicitServerOverride,
        explicitCategoryOverride: &explicitCategoryOverride,
        explicitPausedOverride: &explicitPausedOverride,
        startPaused: &startPaused
      )
      let nextPlan = routingTargetPlan(state: state)
      if outcome.clearedPrefillOverrides {
        let fallbackDir: String
        if let nextPlan {
          let nextSessionDir =
            nextPlan.routesAwayFromFallbackServer ? nil : state.sessionConfig?.downloadDir
          fallbackDir = AddTorrentSheetPolicy.autoFillDownloadDir(
            plan: nextPlan,
            availableCategories: [],
            sessionDownloadDir: nextSessionDir
          )
        } else {
          fallbackDir = ""
        }
        dirState.clearPrefillIfNeeded(fallbackAutoFillDir: fallbackDir)
      }
      if outcome.clearedTarget || outcome.clearedPrefillOverrides {
        if let nextPlan {
          let nextSessionDir =
            nextPlan.routesAwayFromFallbackServer ? nil : state.sessionConfig?.downloadDir
          directoryTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
            targetPlan: nextPlan,
            availableCategories: [],
            sessionDownloadDir: nextSessionDir,
            to: &dirState
          )
          selectedCategory = ""
          selectedCategoryTarget = nil
          autoManagedSelection = 0
        } else {
          AddTorrentSheetPolicy.resetAfterClearingExplicitTarget(
            previousTarget: previousTarget,
            downloadDirState: &dirState,
            directoryTarget: &directoryTarget
          )
          selectedCategory = ""
          selectedCategoryTarget = nil
          autoManagedSelection = 0
        }
      }
      return outcome
    }

    private func routingTargetPlan(state: AppState) -> ImportRoutingPlan? {
      let currentSource = AddTorrentSheetPolicy.explicitTargetSource(
        mode: .magnetOrURL,
        magnetInput: magnetInput,
        torrentParseGeneration: 0
      )
      return state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnetInput),
        explicitServerQuery: explicitServerOverride,
        explicitServerID: AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
          explicitTargetChoice,
          currentSource: currentSource
        ),
        explicitDownloadDir: nil,
        explicitCategory: explicitCategoryOverride,
        explicitPaused: explicitPausedOverride,
        defaultPaused: startPaused
      ).plan
    }
  }

  @Test(
    "Replacing handoff magnet via editor or Paste button drops browser overrides and routes B"
  )
  func bothPastePathsDropBrowserOverridesAndSendToServerB() async throws {
    let (serverA, serverB) = Self.makeProfiles()
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/data/b",
      pausedPreference: .addPaused
    )
    let magnetA = Self.makeMagnet(
      hash: Self.hashA,
      trackerURL: "https://tracker.a.example/announce",
      name: "ReleaseA"
    )
    let magnetB = Self.makeMagnet(
      hash: Self.hashB,
      trackerURL: "https://tracker.b.example/announce",
      name: "ReleaseB"
    )
    let prefillA = AddTorrentURLPrefill(
      sourceURL: magnetA,
      downloadDir: "/handoff-a",
      labels: [],
      startPaused: false,
      server: "ServerA",
      category: "Movies"
    )

    for (label, forceClearTarget) in [("editor", false), ("paste-button", true)] {
      let transport = Issue489MockTransport(defaultSavePath: "/default-b")
      let (state, defaults, suiteName) = try Self.makeAppState(
        scope: "issue489-\(label)",
        profiles: [serverA, serverB],
        selectedProfileID: serverA.id,
        trackerProfiles: [trackerB],
        transport: transport
      )
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      var sheet = SimulatedSheet.fromPrefill(prefillA, state: state)
      let planA = try #require(sheet.resolveRouting(state: state).plan)
      #expect(planA.targetServer.id == serverA.id)
      #expect(planA.downloadDir == "/handoff-a")
      #expect(planA.category == "Movies")
      #expect(!planA.paused)

      let outcome = sheet.applyMagnetInputChange(
        magnetB,
        forceClearTarget: forceClearTarget,
        state: state
      )
      #expect(outcome.clearedPrefillOverrides)
      #expect(sheet.explicitServerOverride == nil)
      #expect(sheet.explicitCategoryOverride == nil)
      #expect(sheet.explicitPausedOverride == nil)
      #expect(!sheet.startPaused)
      #expect(sheet.prefillBinding == AddTorrentSheetPolicy.PrefillOverrideBinding())
      #expect(sheet.dirState.text == "/data/b")
      #expect(sheet.dirState.origin == .automatic)
      #expect(sheet.directoryTarget == AddTorrentSheetPolicy.DirectoryTarget(serverB))

      let planB = try #require(sheet.resolveRouting(state: state).plan)
      #expect(planB.targetServer.id == serverB.id)
      #expect(planB.downloadDir == "/data/b")
      #expect(planB.category == nil)
      #expect(planB.paused)

      let submission = AddTorrentSheetPolicy.makeSubmission(
        basePlan: planB,
        validatedExplicitDir: sheet.dirState.explicitInput.flatMap(
          ImportRoutingResolver.validatePathSafety
        ),
        labelsInput: "",
        selectedCategory: sheet.selectedCategory,
        autoManagedSelection: sheet.autoManagedSelection,
        explicitPausedOverride: sheet.explicitPausedOverride,
        sessionDownloadDir: nil
      )
      _ = try await state.addTorrentRouted(
        plan: submission.plan,
        filenameOrMagnet: magnetB,
        autoManaged: submission.autoManaged,
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
      let addRequests = transport.requests(matching: "/torrents/add")
      #expect(addRequests.count == 1)
      let request = try #require(addRequests.first)
      #expect(request.url?.host == "server-b.example.org")
      #expect(request.url?.port == 8081)
      let fields = Self.parseQBitAddFields(from: request)
      #expect(fields["urls"] == magnetB)
      #expect(fields["savepath"] == "/data/b")
      #expect(fields["category"] == nil)
      #expect(fields["paused"] == "true" || fields["stopped"] == "true")
    }
  }

  @Test("Replacing paused handoff resets inherited pause state when B inherits default")
  func replacingPausedHandoffClearsStartPausedAndSupportsManualToggle() throws {
    let (serverA, serverB) = Self.makeProfiles()
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/data/b",
      pausedPreference: .inherit
    )
    let transport = Issue489MockTransport(defaultSavePath: "/default-b")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue489-paused-inherit",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnetA = Self.makeMagnet(
      hash: Self.hashA,
      trackerURL: "https://tracker.a.example/announce",
      name: "ReleaseA"
    )
    let magnetB = Self.makeMagnet(
      hash: Self.hashB,
      trackerURL: "https://tracker.b.example/announce",
      name: "ReleaseB"
    )
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnetA,
      downloadDir: "/handoff-a",
      labels: [],
      startPaused: true,
      server: "ServerA",
      category: "Movies"
    )

    // Inherited pause state clears on replacement.
    var inherited = SimulatedSheet.fromPrefill(prefill, state: state)
    #expect(inherited.prefillBinding.ownsPausedState)
    #expect(inherited.startPaused)
    let outcome = inherited.applyMagnetInputChange(magnetB, forceClearTarget: false, state: state)
    #expect(outcome.clearedPrefillOverrides)
    #expect(inherited.explicitPausedOverride == nil)
    #expect(!inherited.startPaused)
    let planB = try #require(inherited.resolveRouting(state: state).plan)
    #expect(planB.targetServer.id == serverB.id)
    #expect(!planB.paused)

    // Manual toggle transfers ownership away from prefill so replacement keeps the manual choice.
    var manuallyToggled = SimulatedSheet.fromPrefill(prefill, state: state)
    manuallyToggled.startPaused = true
    manuallyToggled.explicitPausedOverride = true
    manuallyToggled.prefillBinding.ownsPausedState = false
    let manualOutcome = manuallyToggled.applyMagnetInputChange(
      magnetB,
      forceClearTarget: true,
      state: state
    )
    #expect(manualOutcome.clearedPrefillOverrides)
    #expect(manuallyToggled.explicitServerOverride == nil)
    #expect(manuallyToggled.explicitCategoryOverride == nil)
    #expect(manuallyToggled.explicitPausedOverride == true)
    #expect(manuallyToggled.startPaused)
    #expect(manuallyToggled.dirState.text == "/data/b")
  }

  @Test("Same-server replacement and held conflict replacement drop inherited overrides")
  func sameServerAndConflictReplacementsDropOverrides() throws {
    let (serverA, serverB) = Self.makeProfiles()
    let trackerConflictA = TrackerProfile(
      displayName: "ConflictA",
      hostRules: [TrackerHostRule(host: "conflict-a.example", matchKind: .exact)],
      serverID: serverA.id
    )
    let trackerConflictB = TrackerProfile(
      displayName: "ConflictB",
      hostRules: [TrackerHostRule(host: "conflict-b.example", matchKind: .exact)],
      serverID: serverB.id
    )
    let transport = Issue489MockTransport(defaultSavePath: "/downloads-a")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue489-same-and-conflict",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerConflictA, trackerConflictB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnetA = Self.makeMagnet(
      hash: Self.hashA,
      trackerURL: "https://unmatched-a.example/announce",
      name: "ReleaseA"
    )
    let magnetSameServerB = Self.makeMagnet(
      hash: Self.hashB,
      trackerURL: "https://unmatched-b.example/announce",
      name: "ReleaseB"
    )
    let encodedConflictA =
      "https://conflict-a.example/announce"
      .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
      ?? "https://conflict-a.example/announce"
    let encodedConflictB =
      "https://conflict-b.example/announce"
      .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
      ?? "https://conflict-b.example/announce"
    let magnetConflict =
      "magnet:?xt=urn:btih:\(Self.hashConflict)&dn=ConflictRelease"
      + "&tr=\(encodedConflictA)&tr=\(encodedConflictB)"
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnetA,
      downloadDir: "/handoff-a",
      labels: [],
      startPaused: true,
      server: "ServerA",
      category: "Movies"
    )

    // Same-server replacement still clears inherited folder, category, and pause overrides.
    var sameServer = SimulatedSheet.fromPrefill(prefill, state: state)
    sameServer.applyMagnetInputChange(magnetSameServerB, forceClearTarget: false, state: state)
    #expect(sameServer.explicitServerOverride == nil)
    #expect(sameServer.explicitCategoryOverride == nil)
    #expect(sameServer.explicitPausedOverride == nil)
    #expect(!sameServer.startPaused)
    #expect(sameServer.dirState.text == "/downloads-a")
    #expect(sameServer.dirState.origin == .automatic)
    let samePlan = try #require(sameServer.resolveRouting(state: state).plan)
    #expect(samePlan.targetServer.id == serverA.id)
    #expect(samePlan.category == nil)
    #expect(!samePlan.paused)

    // Replacement with a conflicting magnet clears overrides and holds cleanly.
    var conflict = SimulatedSheet.fromPrefill(prefill, state: state)
    conflict.applyMagnetInputChange(magnetConflict, forceClearTarget: true, state: state)
    #expect(conflict.explicitServerOverride == nil)
    #expect(conflict.explicitCategoryOverride == nil)
    #expect(conflict.explicitPausedOverride == nil)
    #expect(!conflict.startPaused)
    #expect(conflict.dirState.text.isEmpty)
    #expect(conflict.directoryTarget == nil)
    guard case .held(let hold) = conflict.resolveRouting(state: state),
      case .conflictingProfiles = hold.reason
    else {
      Issue.record("Expected conflictingProfiles hold after replacing with conflicting magnet")
      return
    }
  }

  @Test("Whitespace-only edits and source-less handoffs preserve browser overrides")
  func whitespaceEditsAndSourcelessHandoffsPreserveOverrides() throws {
    let (serverA, serverB) = Self.makeProfiles()
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: serverB.id,
      downloadDirectoryPreset: "/data/b",
      pausedPreference: .addPaused
    )
    let transport = Issue489MockTransport(defaultSavePath: "/downloads-a")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue489-preserve",
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      trackerProfiles: [trackerB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnetA = Self.makeMagnet(
      hash: Self.hashA,
      trackerURL: "https://tracker.a.example/announce",
      name: "ReleaseA"
    )
    let magnetB = Self.makeMagnet(
      hash: Self.hashB,
      trackerURL: "https://tracker.b.example/announce",
      name: "ReleaseB"
    )

    // Whitespace-only edit around the supplied magnet preserves all browser overrides.
    let boundPrefill = AddTorrentURLPrefill(
      sourceURL: magnetA,
      downloadDir: "/handoff-a",
      labels: [],
      startPaused: false,
      server: "ServerA",
      category: "Movies"
    )
    var whitespaceSheet = SimulatedSheet.fromPrefill(boundPrefill, state: state)
    let wsOutcome = whitespaceSheet.applyMagnetInputChange(
      "  \(magnetA)\n",
      forceClearTarget: false,
      state: state
    )
    #expect(!wsOutcome.clearedPrefillOverrides)
    #expect(whitespaceSheet.explicitServerOverride == "ServerA")
    #expect(whitespaceSheet.explicitCategoryOverride == "Movies")
    #expect(whitespaceSheet.explicitPausedOverride == false)
    #expect(whitespaceSheet.dirState.text == "/handoff-a")

    // Source-bound Paste button with identical magnet clears explicitTargetChoice (if set)
    // while keeping the source-bound browser overrides intact.
    whitespaceSheet.explicitTargetChoice = AddTorrentSheetPolicy.ExplicitTargetChoice(
      serverID: serverB.id,
      source: .magnetOrURL(magnetA)
    )
    let samePasteOutcome = whitespaceSheet.applyMagnetInputChange(
      magnetA,
      forceClearTarget: true,
      state: state
    )
    #expect(samePasteOutcome.clearedTarget)
    #expect(!samePasteOutcome.clearedPrefillOverrides)
    #expect(whitespaceSheet.explicitTargetChoice == nil)
    #expect(whitespaceSheet.explicitServerOverride == "ServerA")
    #expect(whitespaceSheet.explicitCategoryOverride == "Movies")
    #expect(whitespaceSheet.explicitPausedOverride == false)
    #expect(whitespaceSheet.dirState.text == "/handoff-a")

    // Source-less handoff (nil and whitespace-only) preserves overrides on both paste paths.
    for sourceURL: String? in [nil, "   \n"] {
      for forceClearTarget in [false, true] {
        let sourcelessPrefill = AddTorrentURLPrefill(
          sourceURL: sourceURL,
          downloadDir: "/handoff-a",
          labels: [],
          startPaused: false,
          server: "ServerA",
          category: "Movies"
        )
        var sheet = SimulatedSheet.fromPrefill(sourcelessPrefill, state: state)
        #expect(sheet.prefillBinding.source == nil)
        let outcome = sheet.applyMagnetInputChange(
          magnetB,
          forceClearTarget: forceClearTarget,
          state: state
        )
        #expect(!outcome.clearedPrefillOverrides)
        #expect(sheet.explicitServerOverride == "ServerA")
        #expect(sheet.explicitCategoryOverride == "Movies")
        #expect(sheet.explicitPausedOverride == false)
        #expect(sheet.dirState.text == "/handoff-a")
        let plan = try #require(sheet.resolveRouting(state: state).plan)
        #expect(plan.targetServer.id == serverA.id)
        #expect(plan.downloadDir == "/handoff-a")
        #expect(plan.category == "Movies")
        #expect(!plan.paused)
      }
    }
  }
}

private final class Issue489MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private let defaultSavePath: String
  private var recordedRequests: [URLRequest] = []

  init(defaultSavePath: String) {
    self.defaultSavePath = defaultSavePath
  }

  func requests(matching suffix: String) -> [URLRequest] {
    lock.withLock {
      recordedRequests.filter { $0.url?.path.hasSuffix(suffix) == true }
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
