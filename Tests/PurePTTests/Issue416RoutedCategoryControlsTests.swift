import Foundation
import Observation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #416 Routed Category Controls & Management")
struct Issue416RoutedCategoryControlsTests {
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

  private static func makeMagnet(trackerURL: String, hashSuffix: String = "0416") -> String {
    let encodedTracker =
      trackerURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trackerURL
    return
      "magnet:?xt=urn:btih:000000000000000000000000000000000000\(hashSuffix)"
      + "&dn=RoutedCategoryRelease&tr=\(encodedTracker)"
  }

  private static func parseQBitFormFields(from request: URLRequest?) -> [String: String] {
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

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile] = [],
    categories: [TorrentCategory] = [],
    sessionDownloadDir: String = "/downloads-a",
    transport: Issue416MockTransport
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
    state.recomputeCategoryGroups()
    state.sessionConfig = Self.makeSessionConfig(downloadDir: sessionDownloadDir)
    return (state, defaults, suiteName)
  }

  @Test(
    "Disjoint qBittorrent A -> B routes picker, CRUD, preview, and submit to B without touching A")
  func disjointQBittorrentRoutingIsolatesStateAndEdits() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8081,
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: qbitB.id
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [
        8080: ["MoviesA": "/movies-a"],
        8081: ["BooksB": "/books-b"],
      ]
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-disjoint-qbit",
      profiles: [qbitA, qbitB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [trackerB],
      categories: [TorrentCategory(name: "MoviesA", savePath: "/movies-a")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    state.selectSidebarFilter(.category("MoviesA"))
    state.categoryErrorMessage = "Existing A error"
    let initialGroupsA = state.categoryGroups
    let targetA = ServerCategoryTarget(qbitA)
    let targetB = ServerCategoryTarget(qbitB)

    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.b.example"],
        defaultPaused: true
      ).plan
    )
    #expect(planB.targetServer.id == qbitB.id)
    #expect(state.canAddressCategories(for: targetB))

    // Before B loads, controls must not fall back to A's categories or selection.
    var cache = AddTorrentSheetPolicy.TargetCategoryCache()
    cache.beginLoad(for: targetB)
    let loadingControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planB,
      canAddressTarget: true,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: cache,
      selectedCategory: "MoviesA",
      selectedCategoryTarget: targetA,
      autoManagedSelection: 1
    )
    #expect(loadingControls.isVisible == true)
    #expect(loadingControls.isManagementEnabled == true)
    #expect(loadingControls.isLoading == true)
    #expect(loadingControls.categories.isEmpty)
    #expect(loadingControls.categoriesMatchTarget == false)
    #expect(loadingControls.selectedCategory == "")
    #expect(loadingControls.autoManagedSelection == 0)

    // Fetch B's categories strictly from port 8081.
    let fetchedB = try await state.fetchCategories(for: targetB)
    #expect(fetchedB.map(\.name) == ["BooksB"])
    cache.finishLoad(for: targetB, categories: fetchedB)

    let readyControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planB,
      canAddressTarget: true,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: cache,
      selectedCategory: "BooksB",
      selectedCategoryTarget: targetB,
      autoManagedSelection: 1
    )
    #expect(readyControls.categories.map(\.name) == ["BooksB"])
    #expect(readyControls.categoriesMatchTarget == true)
    #expect(readyControls.selectedCategory == "BooksB")
    #expect(readyControls.autoManagedSelection == 1)

    // Auto TMM On preview uses B's own category save path when categoriesMatchTarget is true.
    let destB = AddTorrentSheetPolicy.resolveDestination(
      plan: planB,
      validatedExplicitDir: nil,
      selectedCategory: readyControls.selectedCategory,
      autoManagedSelection: readyControls.autoManagedSelection,
      availableCategories: readyControls.categories,
      sessionDownloadDir: nil,
      categoriesMatchTarget: readyControls.categoriesMatchTarget
    )
    #expect(destB.previewDownloadDir == "/books-b")
    #expect(destB.submittedDownloadDir == nil)
    #expect(destB.category == "BooksB")
    #expect(destB.autoManaged == true)

    // Manage CRUD (create / edit / remove) operates strictly on B (8081).
    let createdOutcome = try await state.createCategory(
      name: "DocsB", savePath: "/docs-b", for: targetB
    )
    #expect(createdOutcome.refreshErrorMessage == nil)
    #expect(createdOutcome.categories?.map(\.name) == ["BooksB", "DocsB"])

    let editedOutcome = try await state.editCategory(
      name: "DocsB", savePath: "/docs-b-v2", for: targetB
    )
    #expect(editedOutcome.refreshErrorMessage == nil)
    #expect(
      editedOutcome.categories?.first(where: { $0.name == "DocsB" })?.savePath == "/docs-b-v2")

    // Removing a category with the same name as A's sidebar filter must not alter A's filter.
    _ = try await state.createCategory(name: "MoviesA", savePath: "/b-movies", for: targetB)
    let removedOutcome = try await state.removeCategories(["MoviesA"], for: targetB)
    #expect(removedOutcome.refreshErrorMessage == nil)
    #expect(state.sidebarFilter == .category("MoviesA"))

    let allCategoryMutations = transport.requests { req in
      let path = req.url?.path ?? ""
      return path.hasSuffix("/torrents/createCategory")
        || path.hasSuffix("/torrents/editCategory")
        || path.hasSuffix("/torrents/removeCategories")
    }
    #expect(allCategoryMutations.count == 4)
    #expect(allCategoryMutations.allSatisfy { $0.url?.port == 8081 })

    // A's local state stays completely untouched.
    #expect(state.serverCategories.map(\.name) == ["MoviesA"])
    #expect(state.categoryGroups == initialGroupsA)
    #expect(state.categoryErrorMessage == "Existing A error")

    // Submitting sends B's selected category to port 8081.
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planB,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "DocsB",
      autoManagedSelection: 1,
      availableCategories: editedOutcome.categories ?? [],
      sessionDownloadDir: nil,
      categoriesMatchTarget: true
    )
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: Self.makeMagnet(trackerURL: "https://tracker.b.example/announce"),
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let addRequest = try #require(transport.lastRequest(matching: "/torrents/add"))
    #expect(addRequest.url?.port == 8081)
    let fields = Self.parseQBitFormFields(from: addRequest)
    #expect(fields["category"] == "DocsB")
    #expect(fields["autoTMM"] == "true")
  }

  @Test("Mixed-engine qBittorrent A -> Transmission T hides controls and drops category/Auto TMM")
  func mixedEngineQBittorrentToTransmission() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let transT = ServerProfile(
      name: "Trans T",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let trackerT = TrackerProfile(
      displayName: "SiteT",
      hostRules: [TrackerHostRule(host: "tracker.t.example", matchKind: .exact)],
      serverID: transT.id
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8080: ["MoviesA": "/movies-a"]]
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-qbit-to-tx",
      profiles: [qbitA, transT],
      selectedProfileID: qbitA.id,
      trackerProfiles: [trackerT],
      categories: [TorrentCategory(name: "MoviesA", savePath: "/movies-a")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetA = ServerCategoryTarget(qbitA)
    let targetT = ServerCategoryTarget(transT)
    let planT = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.t.example"],
        defaultPaused: true
      ).plan
    )
    #expect(planT.targetServer.id == transT.id)
    #expect(state.canAddressCategories(for: targetT) == false)

    let controls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planT,
      canAddressTarget: state.canAddressCategories(for: targetT),
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: .init(),
      selectedCategory: "MoviesA",
      selectedCategoryTarget: targetA,
      autoManagedSelection: 1
    )
    #expect(controls.isVisible == false)
    #expect(controls.isManagementEnabled == false)
    #expect(controls.categories.isEmpty)
    #expect(controls.selectedCategory == "")
    #expect(controls.autoManagedSelection == 0)

    // Attempting category RPC against Transmission fails closed.
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await state.fetchCategories(for: targetT)
    }

    // Submission drops category and Auto TMM completely.
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planT,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "MoviesA",
      autoManagedSelection: 1
    )
    #expect(submission.plan.category == nil)
    #expect(submission.autoManaged == nil)

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: Self.makeMagnet(trackerURL: "https://tracker.t.example/announce"),
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let txRequest = try #require(transport.lastRequest(matching: "/transmission/rpc"))
    #expect(txRequest.url?.port == 9091)
    let args = Self.parseTransmissionAddArgs(from: txRequest)
    #expect(args["category"] == nil)
  }

  @Test("Mixed-engine Transmission T -> qBittorrent B shows controls, edits B, and submits to B")
  func mixedEngineTransmissionToQBittorrent() async throws {
    let transT = ServerProfile(
      name: "Trans T",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8082,
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: qbitB.id
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8082: ["MusicB": "/music-b"]]
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-tx-to-qbit",
      profiles: [transT, qbitB],
      selectedProfileID: transT.id,
      trackerProfiles: [trackerB],
      categories: [],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    #expect(state.supportsCategories == false)
    let targetB = ServerCategoryTarget(qbitB)
    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.b.example"],
        defaultPaused: true
      ).plan
    )
    #expect(state.canAddressCategories(for: targetB) == true)

    let fetchedB = try await state.fetchCategories(for: targetB)
    #expect(fetchedB.map(\.name) == ["MusicB"])

    var cache = AddTorrentSheetPolicy.TargetCategoryCache()
    cache.beginLoad(for: targetB)
    cache.finishLoad(for: targetB, categories: fetchedB)

    let controls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planB,
      canAddressTarget: true,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: cache,
      selectedCategory: "MusicB",
      selectedCategoryTarget: targetB,
      autoManagedSelection: 2
    )
    #expect(controls.isVisible == true)
    #expect(controls.isManagementEnabled == true)
    #expect(controls.categories.map(\.name) == ["MusicB"])
    #expect(controls.selectedCategory == "MusicB")
    #expect(controls.autoManagedSelection == 2)

    let created = try await state.createCategory(name: "AnimeB", savePath: "/anime-b", for: targetB)
    #expect(created.categories?.map(\.name) == ["AnimeB", "MusicB"])
    #expect(state.serverCategories.isEmpty)
    #expect(state.categoryGroups.isEmpty)

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planB,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "AnimeB",
      autoManagedSelection: 2,
      availableCategories: created.categories ?? [],
      sessionDownloadDir: nil,
      categoriesMatchTarget: true
    )
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: Self.makeMagnet(trackerURL: "https://tracker.b.example/announce"),
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let addRequest = try #require(transport.lastRequest(matching: "/torrents/add"))
    #expect(addRequest.url?.port == 8082)
    let fields = Self.parseQBitFormFields(from: addRequest)
    #expect(fields["category"] == "AnimeB")
    #expect(fields["autoTMM"] == "false")
  }

  @Test("Held target, credential failure, restore hold, and revision change disable management")
  func safetyGuardsDisableManagementAndRejectStaleTargets() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8081,
      username: "alice",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [
        8080: ["MoviesA": "/movies-a"],
        8081: ["BooksB": "/books-b"],
      ]
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-guards",
      profiles: [qbitA, qbitB],
      selectedProfileID: qbitA.id,
      categories: [TorrentCategory(name: "MoviesA", savePath: "/movies-a")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetB = ServerCategoryTarget(qbitB)
    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        explicitServerID: qbitB.id,
        defaultPaused: true
      ).plan
    )

    // 1. Held routing decision (nil plan) hides controls and disables management.
    let heldControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: nil,
      canAddressTarget: false,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: .init(),
      selectedCategory: "MoviesA",
      selectedCategoryTarget: ServerCategoryTarget(qbitA),
      autoManagedSelection: 1
    )
    #expect(heldControls.isVisible == false)
    #expect(heldControls.isManagementEnabled == false)
    #expect(heldControls.categories.isEmpty)
    #expect(heldControls.selectedCategory == "")

    // 2. Credential failure on target disables management and clears categories.
    state.serverCredentialFailures[qbitB.id] = KeychainAccessFailure(
      kind: .locked,
      status: nil,
      redactedMessage: "Locked"
    )
    #expect(state.canAddressCategories(for: targetB) == false)
    let unaddressableControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planB,
      canAddressTarget: false,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: .init(),
      selectedCategory: "BooksB",
      selectedCategoryTarget: targetB,
      autoManagedSelection: 1
    )
    #expect(unaddressableControls.isVisible == true)
    #expect(unaddressableControls.isManagementEnabled == false)
    #expect(unaddressableControls.categories.isEmpty)
    #expect(unaddressableControls.selectedCategory == "")
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await state.createCategory(name: "Fail", savePath: "/fail", for: targetB)
    }
    state.serverCredentialFailures.removeValue(forKey: qbitB.id)
    #expect(state.canAddressCategories(for: targetB) == true)

    // 2b. Per-profile restore safety hold disables management and rejects RPCs.
    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [qbitB.id])
    #expect(state.canAddressCategories(for: targetB) == false)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await state.createCategory(name: "Held", savePath: "/held", for: targetB)
    }
    state.restoreSafetyHold = RestoreSafetyHoldState(holdAllAfterCorruptState: true)
    #expect(state.canAddressCategories(for: targetB) == false)
    #expect(state.canAddressCategories(for: ServerCategoryTarget(qbitA)) == false)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await state.fetchCategories(for: targetB)
    }
    state.restoreSafetyHold = RestoreSafetyHoldState()
    #expect(state.canAddressCategories(for: targetB) == true)

    // 3. Revision change (credential update) invalidates the previous target.
    var editedB = qbitB
    editedB.password = "rotated-secret"
    state.profiles = [qbitA, editedB]
    #expect(state.canAddressCategories(for: targetB) == false)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await state.fetchCategories(for: targetB)
    }

    // 4. Stale selection removed from refreshed category list clears to "".
    let newTargetB = ServerCategoryTarget(editedB)
    var cache = AddTorrentSheetPolicy.TargetCategoryCache()
    cache.beginLoad(for: newTargetB)
    cache.finishLoad(for: newTargetB, categories: [TorrentCategory(name: "OtherB", savePath: "")])
    let prunedControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: ImportRoutingPlan(
        targetServer: editedB,
        routesAwayFromFallbackServer: true,
        matchedProfile: nil,
        matchedHost: nil,
        downloadDir: nil,
        category: nil,
        labels: [],
        paused: true,
        reason: .explicitServer(serverName: editedB.name),
        binding: ImportTargetBinding(
          serverID: editedB.id,
          engine: editedB.engine,
          endpointKey: editedB.normalizedEndpointKey,
          serverRevisionKey: ImportRoutingResolver.serverRevisionKey(for: editedB),
          downloadDir: nil,
          category: nil,
          labels: [],
          paused: true,
          matchedProfileID: nil
        )
      ),
      canAddressTarget: true,
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: cache,
      selectedCategory: "DeletedB",
      selectedCategoryTarget: newTargetB,
      autoManagedSelection: 0
    )
    #expect(prunedControls.selectedCategory == "")
    #expect(prunedControls.categories.map(\.name) == ["OtherB"])
  }

  @Test("In-flight fetchCategories discards response if target revision changes mid-request")
  func inFlightFetchDiscardsResultAfterRevisionChange() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8081,
      password: "v1",
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8081: ["BooksB": "/books-b"]]
    )
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    transport.setCategoriesGate(port: 8081, entered: entered.continuation, release: release.stream)

    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-inflight-revision",
      profiles: [qbitA, qbitB],
      selectedProfileID: qbitA.id,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetB = ServerCategoryTarget(qbitB)
    let fetchTask = Task {
      try await state.fetchCategories(for: targetB)
    }

    var enteredIterator = entered.stream.makeAsyncIterator()
    _ = await enteredIterator.next()

    // Rotate B's password while the fetch is in flight.
    var updatedB = qbitB
    updatedB.password = "v2"
    state.profiles = [qbitA, updatedB]

    release.continuation.yield()
    release.continuation.finish()

    await #expect(throws: TransmissionRPCError.self) {
      _ = try await fetchTask.value
    }
  }

  @Test("TargetCategoryCache isolates targets and clears categories on error/reset")
  func targetCategoryCacheLifecycle() {
    let targetA = ServerCategoryTarget(
      ServerProfile(name: "A", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    )
    let targetB = ServerCategoryTarget(
      ServerProfile(name: "B", host: "127.0.0.1", port: 8081, engine: .qbittorrent)
    )
    var cache = AddTorrentSheetPolicy.TargetCategoryCache()
    cache.beginLoad(for: targetA)
    cache.finishLoad(for: targetA, categories: [TorrentCategory(name: "CatA", savePath: "/a")])
    #expect(cache.categories(for: targetA)?.map(\.name) == ["CatA"])
    #expect(cache.categories(for: targetB) == nil)

    // Starting load for B clears A immediately and ignores stale completion for A.
    cache.beginLoad(for: targetB)
    #expect(cache.isLoading == true)
    #expect(cache.categories(for: targetA) == nil)
    cache.finishLoad(for: targetA, categories: [TorrentCategory(name: "StaleA", savePath: "/sa")])
    #expect(cache.isLoading == true)
    #expect(cache.categories.isEmpty)

    // Error on B clears categories and records message; stale error for A is ignored.
    cache.failLoad(for: targetA, message: "Ignored")
    #expect(cache.errorMessage == nil)
    cache.failLoad(for: targetB, message: "Network down")
    #expect(cache.isLoaded == false)
    #expect(cache.isLoading == false)
    #expect(cache.categories.isEmpty)
    #expect(cache.errorMessage == "Network down")

    cache.reset()
    #expect(cache.target == nil)
    #expect(cache.errorMessage == nil)
  }

  @Test("Selected-target mutation refreshes AppState and clears deleted sidebar filter")
  func selectedTargetMutationUpdatesAppState() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8080: ["MoviesA": "/movies-a"]]
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-selected-mutation",
      profiles: [qbitA],
      selectedProfileID: qbitA.id,
      categories: [TorrentCategory(name: "MoviesA", savePath: "/movies-a")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    state.selectSidebarFilter(.category("MoviesA"))
    let targetA = ServerCategoryTarget(qbitA)
    let removed = try await state.removeCategories(["MoviesA"], for: targetA)
    #expect(removed.refreshErrorMessage == nil)
    #expect(removed.categories?.isEmpty == true)
    #expect(state.serverCategories.isEmpty)
    #expect(state.sidebarFilter == .status(.all))
  }

  @Test("canAddressCategories triggers Observation invalidation when profiles change")
  func canAddressCategoriesIsObservedAcrossProfileChanges() throws {
    let qbitA = ServerProfile(name: "qBit A", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8081,
      password: "v1",
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-observation",
      profiles: [qbitA, qbitB],
      selectedProfileID: qbitA.id,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetB = ServerCategoryTarget(qbitB)
    let invalidation = Issue416InvalidationFlag()
    let initialValue = withObservationTracking {
      state.canAddressCategories(for: targetB)
    } onChange: {
      invalidation.mark()
    }
    #expect(initialValue == true)
    #expect(invalidation.value == false)

    var rotatedB = qbitB
    rotatedB.password = "v2"
    state.profiles = [qbitA, rotatedB]
    #expect(invalidation.value == true)
    #expect(state.canAddressCategories(for: targetB) == false)
  }

  @Test("Stale fetch token is ignored after onCategoriesUpdated pushes a newer list")
  func staleFetchTokenRejectedAfterExternalUpdate() {
    let targetB = ServerCategoryTarget(
      ServerProfile(name: "B", host: "127.0.0.1", port: 8081, engine: .qbittorrent)
    )
    var cache = AddTorrentSheetPolicy.TargetCategoryCache()
    let slowFetchToken = cache.beginLoad(for: targetB)

    // CategoryManagerSheet pushes a newer list while the initial fetch is still in flight.
    let pushed = cache.finishLoad(
      for: targetB,
      categories: [
        TorrentCategory(name: "BooksB", savePath: "/books-b"),
        TorrentCategory(name: "NewCatB", savePath: "/new-b"),
      ]
    )
    #expect(pushed == true)
    #expect(cache.categories(for: targetB)?.map(\.name) == ["BooksB", "NewCatB"])

    // Late initial fetch result or failure must be rejected and preserve the pushed list.
    let lateSuccess = cache.finishLoad(
      for: targetB,
      categories: [TorrentCategory(name: "BooksB", savePath: "/books-b")],
      generation: slowFetchToken
    )
    #expect(lateSuccess == false)
    #expect(cache.categories(for: targetB)?.map(\.name) == ["BooksB", "NewCatB"])

    let lateFailure = cache.failLoad(
      for: targetB,
      message: "Timed out",
      generation: slowFetchToken
    )
    #expect(lateFailure == false)
    #expect(cache.errorMessage == nil)
    #expect(cache.categories(for: targetB)?.map(\.name) == ["BooksB", "NewCatB"])
  }

  @Test("Adding a download directory preset preserves ServerCategoryTarget and selection")
  func addingDownloadDirPresetPreservesCategoryTargetAndSelection() throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/existing"],
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8080: ["MoviesA": "/movies-a"]]
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue416-preset-keeps-category",
      profiles: [qbitA],
      selectedProfileID: qbitA.id,
      categories: [TorrentCategory(name: "MoviesA", savePath: "/movies-a")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let beforeTarget = ServerCategoryTarget(state.selectedProfile)
    let beforeImportKey = ImportRoutingResolver.serverRevisionKey(for: state.selectedProfile)
    state.addDownloadDirPreset("/archive/movies")

    let afterTarget = ServerCategoryTarget(state.selectedProfile)
    let afterImportKey = ImportRoutingResolver.serverRevisionKey(for: state.selectedProfile)
    #expect(beforeImportKey != afterImportKey)
    #expect(beforeTarget == afterTarget)
    #expect(state.canAddressCategories(for: beforeTarget) == true)

    let planAfter = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        defaultPaused: true
      ).plan
    )
    let controls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: planAfter,
      canAddressTarget: state.canAddressCategories(for: beforeTarget),
      selectedProfileID: state.selectedProfileID,
      selectedProfileCategories: state.serverCategories,
      remoteCache: .init(),
      selectedCategory: "MoviesA",
      selectedCategoryTarget: beforeTarget,
      autoManagedSelection: 1
    )
    #expect(controls.isVisible == true)
    #expect(controls.isManagementEnabled == true)
    #expect(controls.selectedCategory == "MoviesA")
    #expect(controls.autoManagedSelection == 1)
  }

  enum RoutedMutationKind: CaseIterable, Sendable {
    case create
    case edit
    case remove
  }

  private enum TargetInvalidationKind: CaseIterable, Sendable {
    case restoreSafetyHold
    case replaceConnectionDetails
    case credentialFailure
  }

  private static func performMutation(
    _ kind: RoutedMutationKind,
    on state: AppState,
    target: ServerCategoryTarget
  ) async throws {
    switch kind {
    case .create:
      _ = try await state.createCategory(name: "DocsB", savePath: "/docs-b", for: target)
    case .edit:
      _ = try await state.editCategory(name: "BooksB", savePath: "/books-moved", for: target)
    case .remove:
      _ = try await state.removeCategories(["BooksB"], for: target)
    }
  }

  private static func invalidate(
    _ kind: TargetInvalidationKind,
    targetProfile: ServerProfile,
    otherProfile: ServerProfile,
    in state: AppState
  ) {
    switch kind {
    case .restoreSafetyHold:
      state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [targetProfile.id])
    case .replaceConnectionDetails:
      var replacement = targetProfile
      replacement.port = 9091
      state.profiles = [otherProfile, replacement]
    case .credentialFailure:
      state.serverCredentialFailures[targetProfile.id] = KeychainAccessFailure(
        kind: .locked,
        status: nil,
        redactedMessage: "Locked"
      )
    }
  }

  @Test(
    "Invalidating routed B during qBittorrent login blocks create, edit, and remove POSTs",
    arguments: RoutedMutationKind.allCases
  )
  func invalidatingRoutedTargetDuringLoginBlocksMutations(kind: RoutedMutationKind)
    async throws
  {
    for invalidation in TargetInvalidationKind.allCases {
      let qbitA = ServerProfile(
        name: "qBit A",
        host: "127.0.0.1",
        port: 8080,
        engine: .qbittorrent
      )
      let qbitB = ServerProfile(
        name: "qBit B",
        host: "127.0.0.1",
        port: 8081,
        username: "admin",
        password: "secret",
        engine: .qbittorrent
      )
      let transport = Issue416MockTransport(
        categoriesByPort: [8081: ["BooksB": "/books-b"]]
      )
      let entered = AsyncStream<Void>.makeStream()
      let release = AsyncStream<Void>.makeStream()
      transport.setLoginGate(
        port: 8081,
        attempt: 1,
        entered: entered.continuation,
        release: release.stream
      )
      let (state, defaults, suiteName) = try Self.makeAppState(
        scope: "issue463-login-\(kind)-\(invalidation)",
        profiles: [qbitA, qbitB],
        selectedProfileID: qbitA.id,
        transport: transport
      )
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let targetB = ServerCategoryTarget(qbitB)
      let mutationTask = Task {
        try await Self.performMutation(kind, on: state, target: targetB)
      }

      var enteredIterator = entered.stream.makeAsyncIterator()
      _ = await enteredIterator.next()

      Self.invalidate(invalidation, targetProfile: qbitB, otherProfile: qbitA, in: state)
      release.continuation.yield()
      release.continuation.finish()

      do {
        try await mutationTask.value
        Issue.record("Expected TransmissionRPCError.profileChanged for \(kind) / \(invalidation)")
      } catch TransmissionRPCError.profileChanged {
        // Expected.
      } catch {
        Issue.record("Unexpected error: \(error)")
      }

      let mutations = transport.requests { req in
        let path = req.url?.path ?? ""
        return path.hasSuffix("/torrents/createCategory")
          || path.hasSuffix("/torrents/editCategory")
          || path.hasSuffix("/torrents/removeCategories")
      }
      #expect(mutations.isEmpty)
      #expect(transport.categoriesSnapshot(forPort: 8081) == ["BooksB": "/books-b"])
    }
  }

  @Test("Invalidating routed B during 403 reauthentication blocks retry mutation POST")
  func invalidatingRoutedTargetDuringReauthBlocksRetry() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8081,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8081: ["BooksB": "/books-b"]]
    )
    transport.setForbiddenOnce(port: 8081)
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    transport.setLoginGate(
      port: 8081,
      attempt: 2,
      entered: entered.continuation,
      release: release.stream
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue463-reauth-retry",
      profiles: [qbitA, qbitB],
      selectedProfileID: qbitA.id,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetB = ServerCategoryTarget(qbitB)
    let editTask = Task {
      try await state.editCategory(name: "BooksB", savePath: "/books-moved", for: targetB)
    }

    var enteredIterator = entered.stream.makeAsyncIterator()
    _ = await enteredIterator.next()

    var replacementB = qbitB
    replacementB.port = 9091
    state.profiles = [qbitA, replacementB]
    release.continuation.yield()
    release.continuation.finish()

    do {
      _ = try await editTask.value
      Issue.record("Expected TransmissionRPCError.profileChanged after 403 reauth invalidation")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    } catch {
      Issue.record("Unexpected error: \(error)")
    }

    let editRequests = transport.requests {
      $0.url?.path.hasSuffix("/torrents/editCategory") == true
    }
    #expect(editRequests.count == 1)
    #expect(editRequests.first?.url?.port == 8081)
    let otherMutations = transport.requests { req in
      let path = req.url?.path ?? ""
      return path.hasSuffix("/torrents/createCategory")
        || path.hasSuffix("/torrents/removeCategories")
    }
    #expect(otherMutations.isEmpty)
    #expect(transport.categoriesSnapshot(forPort: 8081) == ["BooksB": "/books-b"])
  }

  @Test("Invalidating routed B before 403 returns blocks reauth login and retry mutation")
  func invalidatingRoutedTargetBeforeForbiddenResponseBlocksReauthLogin() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let qbitB = ServerProfile(
      name: "qBit B",
      host: "127.0.0.1",
      port: 8081,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8081: ["BooksB": "/books-b"]]
    )
    transport.setForbiddenOnce(port: 8081)
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    transport.setMutationGate(
      port: 8081,
      entered: entered.continuation,
      release: release.stream
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue463-before-403-reauth",
      profiles: [qbitA, qbitB],
      selectedProfileID: qbitA.id,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetB = ServerCategoryTarget(qbitB)
    let editTask = Task {
      try await state.editCategory(name: "BooksB", savePath: "/books-moved", for: targetB)
    }

    var enteredIterator = entered.stream.makeAsyncIterator()
    _ = await enteredIterator.next()

    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [qbitB.id])
    release.continuation.yield()
    release.continuation.finish()

    do {
      _ = try await editTask.value
      Issue.record("Expected TransmissionRPCError.profileChanged before reauth login")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    } catch {
      Issue.record("Unexpected error: \(error)")
    }

    let loginRequests = transport.requests { $0.url?.path.hasSuffix("/auth/login") == true }
    #expect(loginRequests.count == 1)
    let editRequests = transport.requests {
      $0.url?.path.hasSuffix("/torrents/editCategory") == true
    }
    #expect(editRequests.count == 1)
    #expect(transport.categoriesSnapshot(forPort: 8081) == ["BooksB": "/books-b"])
  }

  @Test("Invalidating selected A during qBittorrent login blocks category mutation POST")
  func invalidatingSelectedTargetDuringLoginBlocksMutation() async throws {
    let qbitA = ServerProfile(
      name: "qBit A",
      host: "127.0.0.1",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = Issue416MockTransport(
      categoriesByPort: [8080: ["MoviesA": "/movies-a"]]
    )
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    transport.setLoginGate(
      port: 8080,
      attempt: 1,
      entered: entered.continuation,
      release: release.stream
    )
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue463-selected-login",
      profiles: [qbitA],
      selectedProfileID: qbitA.id,
      categories: [TorrentCategory(name: "MoviesA", savePath: "/movies-a")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let targetA = ServerCategoryTarget(qbitA)
    let editTask = Task {
      try await state.editCategory(name: "MoviesA", savePath: "/movies-moved", for: targetA)
    }

    var enteredIterator = entered.stream.makeAsyncIterator()
    _ = await enteredIterator.next()

    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [qbitA.id])
    release.continuation.yield()
    release.continuation.finish()

    do {
      _ = try await editTask.value
      Issue.record("Expected TransmissionRPCError.profileChanged for selected target hold")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    } catch {
      Issue.record("Unexpected error: \(error)")
    }

    let mutations = transport.requests { req in
      let path = req.url?.path ?? ""
      return path.hasSuffix("/torrents/createCategory")
        || path.hasSuffix("/torrents/editCategory")
        || path.hasSuffix("/torrents/removeCategories")
    }
    #expect(mutations.isEmpty)
    #expect(transport.categoriesSnapshot(forPort: 8080) == ["MoviesA": "/movies-a"])
  }
}

private final class Issue416MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var categoriesByPort: [Int: [String: String]]
  private var recordedRequests: [URLRequest] = []
  private var gatePort: Int?
  private var gateEntered: AsyncStream<Void>.Continuation?
  private var gateRelease: AsyncStream<Void>?
  private var loginCountsByPort: [Int: Int] = [:]
  private var loginGatePort: Int?
  private var loginGateAttempt: Int = 1
  private var loginGateEntered: AsyncStream<Void>.Continuation?
  private var loginGateRelease: AsyncStream<Void>?
  private var forbiddenOncePort: Int?
  private var mutationGatePort: Int?
  private var mutationGateEntered: AsyncStream<Void>.Continuation?
  private var mutationGateRelease: AsyncStream<Void>?

  init(categoriesByPort: [Int: [String: String]] = [:]) {
    self.categoriesByPort = categoriesByPort
  }

  func setCategoriesGate(
    port: Int,
    entered: AsyncStream<Void>.Continuation,
    release: AsyncStream<Void>
  ) {
    lock.withLock {
      gatePort = port
      gateEntered = entered
      gateRelease = release
    }
  }

  func setLoginGate(
    port: Int,
    attempt: Int,
    entered: AsyncStream<Void>.Continuation,
    release: AsyncStream<Void>
  ) {
    lock.withLock {
      loginGatePort = port
      loginGateAttempt = attempt
      loginGateEntered = entered
      loginGateRelease = release
    }
  }

  func setForbiddenOnce(port: Int) {
    lock.withLock {
      forbiddenOncePort = port
    }
  }

  func setMutationGate(
    port: Int,
    entered: AsyncStream<Void>.Continuation,
    release: AsyncStream<Void>
  ) {
    lock.withLock {
      mutationGatePort = port
      mutationGateEntered = entered
      mutationGateRelease = release
    }
  }

  func categoriesSnapshot(forPort port: Int) -> [String: String] {
    lock.withLock {
      categoriesByPort[port] ?? [:]
    }
  }

  func lastRequest(matching suffix: String) -> URLRequest? {
    lock.withLock {
      recordedRequests.last { $0.url?.path.hasSuffix(suffix) == true }
    }
  }

  func requests(matching predicate: (URLRequest) -> Bool) -> [URLRequest] {
    lock.withLock {
      recordedRequests.filter(predicate)
    }
  }

  private func parseForm(_ request: URLRequest) -> [String: String] {
    guard let body = request.httpBody else { return [:] }
    let text = String(decoding: body, as: UTF8.self)
    var components = URLComponents()
    components.percentEncodedQuery = text
    var result: [String: String] = [:]
    for item in components.queryItems ?? [] {
      result[item.name] = item.value ?? ""
    }
    return result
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
      let payload: [String: Any] = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 1,
            "name": "RoutedCategoryRelease",
            "hashString": "0000000000000000000000000000000000000416",
          ]
        ],
      ]
      let data = try JSONSerialization.data(withJSONObject: payload)
      return try ok(data)
    }
    if path.hasSuffix("/auth/login") {
      let gate: (AsyncStream<Void>.Continuation, AsyncStream<Void>)? = lock.withLock {
        let attempt = loginCountsByPort[port, default: 0] + 1
        loginCountsByPort[port] = attempt
        guard loginGatePort == port, loginGateAttempt == attempt,
          let entered = loginGateEntered, let release = loginGateRelease
        else {
          return nil
        }
        loginGatePort = nil
        loginGateEntered = nil
        loginGateRelease = nil
        return (entered, release)
      }
      if let (entered, release) = gate {
        entered.yield()
        entered.finish()
        var iterator = release.makeAsyncIterator()
        _ = await iterator.next()
      }
      let attemptNumber = lock.withLock { loginCountsByPort[port, default: 1] }
      return try ok(
        Data("Ok.".utf8),
        headers: ["Set-Cookie": "SID=test-\(attemptNumber); Path=/"]
      )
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
    if path.hasSuffix("/torrents/categories") {
      let gate: (AsyncStream<Void>.Continuation, AsyncStream<Void>)? = lock.withLock {
        guard gatePort == port, let entered = gateEntered, let release = gateRelease else {
          return nil
        }
        gatePort = nil
        gateEntered = nil
        gateRelease = nil
        return (entered, release)
      }
      if let (entered, release) = gate {
        entered.yield()
        entered.finish()
        var iterator = release.makeAsyncIterator()
        _ = await iterator.next()
      }
      let snapshot = lock.withLock { categoriesByPort[port] ?? [:] }
      var payload: [String: [String: String]] = [:]
      for (name, savePath) in snapshot {
        payload[name] = ["name": name, "savePath": savePath]
      }
      let data = try JSONSerialization.data(withJSONObject: payload)
      return try ok(data)
    }
    if path.hasSuffix("/torrents/createCategory")
      || path.hasSuffix("/torrents/editCategory")
      || path.hasSuffix("/torrents/removeCategories")
    {
      let gate: (AsyncStream<Void>.Continuation, AsyncStream<Void>)? = lock.withLock {
        guard mutationGatePort == port,
          let entered = mutationGateEntered, let release = mutationGateRelease
        else {
          return nil
        }
        mutationGatePort = nil
        mutationGateEntered = nil
        mutationGateRelease = nil
        return (entered, release)
      }
      if let (entered, release) = gate {
        entered.yield()
        entered.finish()
        var iterator = release.makeAsyncIterator()
        _ = await iterator.next()
      }
      let shouldForbid: Bool = lock.withLock {
        guard forbiddenOncePort == port else { return false }
        forbiddenOncePort = nil
        return true
      }
      if shouldForbid {
        let response = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 403,
            httpVersion: "HTTP/1.1",
            headerFields: nil
          )
        )
        return (Data("Forbidden".utf8), response)
      }
    }
    if path.hasSuffix("/torrents/createCategory") {
      let form = parseForm(request)
      if let name = form["category"] {
        let savePath = form["savePath"] ?? ""
        lock.withLock {
          categoriesByPort[port, default: [:]][name] = savePath
        }
      }
      return try ok(Data())
    }
    if path.hasSuffix("/torrents/editCategory") {
      let form = parseForm(request)
      if let name = form["category"] {
        let savePath = form["savePath"] ?? ""
        lock.withLock {
          categoriesByPort[port, default: [:]][name] = savePath
        }
      }
      return try ok(Data())
    }
    if path.hasSuffix("/torrents/removeCategories") {
      let form = parseForm(request)
      let names = (form["categories"] ?? "").split(separator: "\n").map(String.init)
      lock.withLock {
        for name in names {
          categoriesByPort[port]?.removeValue(forKey: name)
        }
      }
      return try ok(Data())
    }
    return try ok(Data("Ok.".utf8))
  }
}

private final class Issue416InvalidationFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var flagged = false

  var value: Bool {
    lock.withLock { flagged }
  }

  func mark() {
    lock.withLock { flagged = true }
  }
}
