import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue417MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []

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
    if path.hasSuffix("/auth/login") {
      return try ok(Data("Ok.".utf8), headers: ["Set-Cookie": "SID=test-417; Path=/"])
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try ok(Data("2.11.0".utf8))
    }
    if path.hasSuffix("/app/version") {
      return try ok(Data("v5.0.3".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      return try ok(
        Data(#"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#.utf8)
      )
    }
    if path.hasSuffix("/torrents/add") {
      return try ok(Data("Ok.".utf8))
    }
    return try ok(Data("Ok.".utf8))
  }
}

@MainActor
@Suite("Issue #417 Browser Handoff Explicit Category Routing")
struct Issue417BrowserCategoryRoutingTests {
  private static func makeMagnet(trackerHost: String = "tracker.q.example") -> String {
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2F\(trackerHost)%2Fannounce"
  }

  private static func makeMinimalTorrentBase64() -> String {
    let content =
      "d8:announce29:https://tracker.q.example/ann"
      + "4:infod6:lengthi1024e4:name4:test12:piece lengthi16384e"
      + "6:pieces20:01234567890123456789ee"
    return Data(content.utf8).base64EncodedString()
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile] = [],
    categories: [TorrentCategory] = [],
    transport: Issue417MockTransport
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
    state.sessionConfig = SessionConfig(
      version: "v5.0.3",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    return (state, defaults, suiteName)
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

  private static func parseMultipartCategory(from request: URLRequest?) -> String? {
    guard let request,
      let contentType = request.value(forHTTPHeaderField: "Content-Type"),
      let boundaryRange = contentType.range(of: "boundary="),
      let body = request.httpBody
    else {
      return nil
    }
    let boundary = String(contentType[boundaryRange.upperBound...])
    let text = String(decoding: body, as: UTF8.self)
    let sections = text.components(separatedBy: "--\(boundary)")
    for section in sections where section.contains("name=\"category\"") {
      let parts = section.components(separatedBy: "\r\n\r\n")
      guard parts.count >= 2 else { continue }
      return parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
  }

  @Test("Browser handoff with explicit category resolves ready on qBittorrent and sends category")
  func browserHandoffSelectedQBittorrentForwardsCategory() async throws {
    let qbit = ServerProfile(
      name: "Q",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let transport = Issue417MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-417-app-qbit-selected",
      profiles: [qbit],
      selectedProfileID: qbit.id,
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet()
    let decision = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnet),
      explicitServerQuery: "Q",
      explicitCategory: "Movies",
      explicitPaused: true,
      defaultPaused: true
    )
    let basePlan = try #require(decision.plan)
    #expect(basePlan.category == "Movies")

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0,
      explicitPausedOverride: true,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      categoriesMatchTarget: true
    )
    #expect(submission.plan.category == "Movies")

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let request = try #require(transport.lastRequest(matching: "/torrents/add"))
    #expect(Self.parseQBitFormFields(from: request)["category"] == "Movies")
  }

  @Test("Cross-server browser handoff from Transmission to qBittorrent sends explicit category")
  func browserHandoffCrossServerToQBittorrentForwardsCategory() async throws {
    let trans = ServerProfile(
      name: "T",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let qbit = ServerProfile(
      name: "Q",
      host: "127.0.0.1",
      port: 8081,
      engine: .qbittorrent
    )
    let routeToQ = TrackerProfile(
      displayName: "SiteQ",
      hostRules: [TrackerHostRule(host: "tracker.q.example", matchKind: .exact)],
      serverID: qbit.id
    )
    let transport = Issue417MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-417-app-cross-qbit",
      profiles: [trans, qbit],
      selectedProfileID: trans.id,
      trackerProfiles: [routeToQ],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let decision = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: ["tracker.q.example"],
      explicitCategory: "Movies",
      explicitPaused: true,
      defaultPaused: true
    )
    let plan = try #require(decision.plan)
    #expect(plan.targetServer.id == qbit.id)
    #expect(plan.category == "Movies")

    _ = try await state.addTorrentRouted(
      plan: plan,
      metainfoBase64: Self.makeMinimalTorrentBase64(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let request = try #require(transport.lastRequest(matching: "/torrents/add"))
    #expect(request.url?.port == 8081)
    #expect(Self.parseMultipartCategory(from: request) == "Movies")
  }

  @Test("Browser handoff with explicit category targeting Transmission stays held")
  func browserHandoffTransmissionHoldsCategory() throws {
    let qbit = ServerProfile(
      name: "Q",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let trans = ServerProfile(
      name: "T",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let routeToT = TrackerProfile(
      displayName: "SiteT",
      hostRules: [TrackerHostRule(host: "tracker.t.example", matchKind: .exact)],
      serverID: trans.id
    )
    let transport = Issue417MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-417-app-trans-hold",
      profiles: [qbit, trans],
      selectedProfileID: qbit.id,
      trackerProfiles: [routeToT],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let explicitTrans = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      explicitServerQuery: "T",
      explicitCategory: "Movies"
    )
    #expect(explicitTrans.hold?.reason == .missingCategoryCapability(category: "Movies"))

    let routedTrans = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: ["tracker.t.example"],
      explicitCategory: "Movies"
    )
    #expect(routedTrans.hold?.reason == .missingCategoryCapability(category: "Movies"))
  }

  @Test("Category controls surface browser-prefilled category and allow clearing to Uncategorized")
  func browserPrefillCategorySurfacesAndClearsToUncategorized() async throws {
    let qbit = ServerProfile(
      name: "Q",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let transport = Issue417MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-417-app-clear-prefill",
      profiles: [qbit],
      selectedProfileID: qbit.id,
      categories: [TorrentCategory(name: "TV", savePath: "/tv")],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let magnet = Self.makeMagnet()
    var explicitCategoryOverride: String? = "Movies"
    var selectedCategory = ""
    var selectedCategoryTarget: ServerCategoryTarget?

    let initialPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnet),
        explicitServerQuery: "Q",
        explicitCategory: explicitCategoryOverride,
        explicitPaused: true,
        defaultPaused: true
      ).plan
    )
    // Even when "Movies" is not in the loaded category list, controls must surface it honestly.
    let initialControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: initialPlan,
      canAddressTarget: true,
      selectedProfileID: qbit.id,
      selectedProfileCategories: state.serverCategories,
      remoteCache: AddTorrentSheetPolicy.TargetCategoryCache(),
      selectedCategory: selectedCategory,
      selectedCategoryTarget: selectedCategoryTarget,
      autoManagedSelection: 0
    )
    #expect(initialControls.selectedCategory == "Movies")

    // Changing Auto Management before touching Category binds target while leaving
    // selectedCategory == ""; controls must keep surfacing "Movies" whether absent or present.
    let target = try #require(initialControls.target)
    let controlsAfterTMMToggleAbsent = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: initialPlan,
      canAddressTarget: true,
      selectedProfileID: qbit.id,
      selectedProfileCategories: state.serverCategories,
      remoteCache: AddTorrentSheetPolicy.TargetCategoryCache(),
      selectedCategory: "",
      selectedCategoryTarget: target,
      autoManagedSelection: 1
    )
    #expect(controlsAfterTMMToggleAbsent.selectedCategory == "Movies")
    #expect(controlsAfterTMMToggleAbsent.autoManagedSelection == 1)

    let controlsAfterTMMTogglePresent = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: initialPlan,
      canAddressTarget: true,
      selectedProfileID: qbit.id,
      selectedProfileCategories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      remoteCache: AddTorrentSheetPolicy.TargetCategoryCache(),
      selectedCategory: "",
      selectedCategoryTarget: target,
      autoManagedSelection: 2
    )
    #expect(controlsAfterTMMTogglePresent.selectedCategory == "Movies")
    #expect(controlsAfterTMMTogglePresent.autoManagedSelection == 2)

    // User explicitly picks "Uncategorized" (""): clears override and submits no category.
    AddTorrentSheetPolicy.applyCategorySelection(
      "",
      target: target,
      explicitCategoryOverride: &explicitCategoryOverride,
      selectedCategory: &selectedCategory,
      selectedCategoryTarget: &selectedCategoryTarget
    )
    #expect(explicitCategoryOverride == nil)
    #expect(selectedCategory == "")
    #expect(selectedCategoryTarget == target)

    let clearedPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnet),
        explicitServerQuery: "Q",
        explicitCategory: explicitCategoryOverride,
        explicitPaused: true,
        defaultPaused: true
      ).plan
    )
    #expect(clearedPlan.category == nil)

    let clearedControls = AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: clearedPlan,
      canAddressTarget: true,
      selectedProfileID: qbit.id,
      selectedProfileCategories: state.serverCategories,
      remoteCache: AddTorrentSheetPolicy.TargetCategoryCache(),
      selectedCategory: selectedCategory,
      selectedCategoryTarget: selectedCategoryTarget,
      autoManagedSelection: 0
    )
    #expect(clearedControls.selectedCategory == "")

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: clearedPlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: clearedControls.selectedCategory,
      autoManagedSelection: 0,
      explicitPausedOverride: true,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir,
      categoriesMatchTarget: true
    )
    #expect(submission.plan.category == nil)

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let request = try #require(transport.lastRequest(matching: "/torrents/add"))
    #expect(Self.parseQBitFormFields(from: request)["category"] == nil)
  }
}
