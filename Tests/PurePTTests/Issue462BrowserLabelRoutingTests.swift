import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue462MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []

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
    if path.hasSuffix("/transmission/rpc") {
      let json =
        #"{"result":"success","arguments":{"torrent-added":"#
        + #"{"id":42,"name":"TestRelease","#
        + #""hashString":"0123456789abcdef0123456789abcdef01234567"}}}"#
      return try ok(Data(json.utf8))
    }
    if path.hasSuffix("/auth/login") {
      return try ok(Data("Ok.".utf8), headers: ["Set-Cookie": "SID=test-462; Path=/"])
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try ok(Data("2.11.0".utf8))
    }
    if path.hasSuffix("/app/version") {
      return try ok(Data("v5.0.3".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      return try ok(
        Data(#"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads-b"}"#.utf8)
      )
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try ok(Data("0".utf8))
    }
    if path.hasSuffix("/torrents/add") {
      return try ok(Data("Ok.".utf8))
    }
    return try ok(Data("Ok.".utf8))
  }
}

@MainActor
@Suite("Issue #462 Explicit Browser Labels Across Mixed Engines")
struct Issue462BrowserLabelRoutingTests {
  private static func makeMagnet(trackerHost: String = "tracker.b.example") -> String {
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2F\(trackerHost)%2Fannounce"
  }

  private static func makeMinimalTorrentBase64() -> String {
    let content =
      "d8:announce29:https://tracker.b.example/ann"
      + "4:infod6:lengthi1024e4:name4:test12:piece lengthi16384e"
      + "6:pieces20:01234567890123456789ee"
    return Data(content.utf8).base64EncodedString()
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    selectedRPCVersion: Int = 15,
    trackerProfiles: [TrackerProfile] = [],
    transport: Issue462MockTransport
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
    state.sessionConfig = SessionConfig(
      version: "2.94",
      rpcVersion: selectedRPCVersion,
      downloadDir: "/downloads-a",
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

  private static func parseMultipartField(_ name: String, from request: URLRequest?) -> String? {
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
    for section in sections where section.contains("name=\"\(name)\"") {
      let parts = section.components(separatedBy: "\r\n\r\n")
      guard parts.count >= 2 else { continue }
      return parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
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

  @Test(
    "Explicit browser label retained for qBittorrent target when selected Transmission is RPC 15",
    arguments: [true, false]
  )
  func explicitBrowserLabelOverridesTrackerDefaultsOnQBittorrent(startPaused: Bool) async throws {
    let transA = ServerProfile(
      name: "TransA",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let qbitB = ServerProfile(
      name: "QBitB",
      host: "127.0.0.1",
      port: 8081,
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: qbitB.id,
      labels: ["tracker-default"]
    )
    let transport = Issue462MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-462-explicit-server-paused-\(startPaused)",
      profiles: [transA, qbitB],
      selectedProfileID: transA.id,
      selectedRPCVersion: 15,
      trackerProfiles: [trackerB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    #expect(!state.supportsLabels)

    let magnet = Self.makeMagnet()
    let prefill = AddTorrentURLPrefill(
      sourceURL: magnet,
      downloadDir: nil,
      labels: ["  browser-label  ", "browser-label", ""],
      startPaused: startPaused,
      server: "QBitB"
    )
    let nextLabels = AddTorrentSheetPolicy.prefillLabels(from: prefill)
    #expect(nextLabels == ["browser-label"])
    let labelsInput = nextLabels.joined(separator: ", ")

    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ImportRoutingResolver.extractTrackerHosts(fromSource: magnet),
        explicitServerQuery: prefill.server,
        explicitLabels: nextLabels,
        explicitPaused: prefill.startPaused,
        defaultPaused: startPaused
      ).plan
    )
    #expect(basePlan.targetServer.id == qbitB.id)
    #expect(basePlan.routesAwayFromFallbackServer)
    #expect(basePlan.labels == ["browser-label"])

    let targetSupportsLabels = AddTorrentSheetPolicy.targetSupportsLabels(
      targetPlan: basePlan,
      selectedProfile: state.selectedProfile,
      selectedSupportsLabels: state.supportsLabels
    )
    #expect(targetSupportsLabels)

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: labelsInput,
      selectedCategory: "",
      autoManagedSelection: 0,
      explicitPausedOverride: prefill.startPaused,
      targetSupportsLabels: targetSupportsLabels
    )
    #expect(submission.plan.labels == ["browser-label"])
    #expect(submission.plan.binding.labels == ["browser-label"])

    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      filenameOrMagnet: magnet,
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    let qbitAdds = transport.requests(matching: "/torrents/add")
    #expect(qbitAdds.count == 1)
    #expect(qbitAdds.first?.url?.port == 8081)
    #expect(Self.parseQBitFormFields(from: qbitAdds.first)["tags"] == "browser-label")
    #expect(transport.requests(matching: "/transmission/rpc").isEmpty)
  }

  @Test(
    "Tracker-routed browser handoff overrides tracker defaults and sends label only to qBittorrent"
  )
  func trackerRoutedBrowserLabelSendsOnlyToQBittorrent() async throws {
    let transA = ServerProfile(
      name: "TransA",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let qbitB = ServerProfile(
      name: "QBitB",
      host: "127.0.0.1",
      port: 8082,
      engine: .qbittorrent
    )
    let trackerB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: qbitB.id,
      labels: ["tracker-default"]
    )
    let transport = Issue462MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-462-tracker-route-qbit",
      profiles: [transA, qbitB],
      selectedProfileID: transA.id,
      selectedRPCVersion: 15,
      trackerProfiles: [trackerB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    #expect(!state.supportsLabels)

    let prefill = AddTorrentURLPrefill(
      sourceURL: nil,
      downloadDir: nil,
      labels: ["browser-explicit"],
      startPaused: true,
      server: nil
    )
    let nextLabels = AddTorrentSheetPolicy.prefillLabels(from: prefill)
    #expect(nextLabels == ["browser-explicit"])

    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ["tracker.b.example"],
        explicitLabels: nextLabels,
        explicitPaused: prefill.startPaused,
        defaultPaused: true
      ).plan
    )
    #expect(basePlan.targetServer.id == qbitB.id)
    #expect(basePlan.labels == ["browser-explicit"])

    let targetSupportsLabels = AddTorrentSheetPolicy.targetSupportsLabels(
      targetPlan: basePlan,
      selectedProfile: state.selectedProfile,
      selectedSupportsLabels: state.supportsLabels
    )
    #expect(targetSupportsLabels)

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: nextLabels.joined(separator: ", "),
      selectedCategory: "",
      autoManagedSelection: 0,
      explicitPausedOverride: true,
      targetSupportsLabels: targetSupportsLabels
    )
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      metainfoBase64: Self.makeMinimalTorrentBase64(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    let qbitAdds = transport.requests(matching: "/torrents/add")
    #expect(qbitAdds.count == 1)
    #expect(qbitAdds.first?.url?.port == 8082)
    #expect(Self.parseMultipartField("tags", from: qbitAdds.first) == "browser-explicit")
    #expect(transport.requests(matching: "/transmission/rpc").isEmpty)
  }

  @Test(
    "Target switch and conflict resolution preserve explicit labels without submitting to RPC 15")
  func targetSwitchAndConflictResolutionPreserveLabels() async throws {
    let transA = ServerProfile(
      name: "TransA",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let qbitB = ServerProfile(
      name: "QBitB",
      host: "127.0.0.1",
      port: 8083,
      engine: .qbittorrent
    )
    let routeA = TrackerProfile(
      displayName: "SiteA",
      hostRules: [TrackerHostRule(host: "tracker-a.example", matchKind: .exact)],
      serverID: transA.id,
      labels: ["default-a"]
    )
    let routeB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker-b.example", matchKind: .exact)],
      serverID: qbitB.id,
      labels: ["default-b"]
    )
    let transport = Issue462MockTransport()
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-462-conflict-and-fallback",
      profiles: [transA, qbitB],
      selectedProfileID: transA.id,
      selectedRPCVersion: 15,
      trackerProfiles: [routeA, routeB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let labelsInput = AddTorrentSheetPolicy.prefillLabels(
      from: AddTorrentURLPrefill(
        sourceURL: nil,
        downloadDir: nil,
        labels: ["browser-only"],
        startPaused: true
      )
    ).joined(separator: ", ")

    // Held conflict: no resolved target yet, so selected server capability applies.
    let heldDecision = state.resolveImportRouting(
      entryPoint: .browserHandoff,
      trackerInputs: ["tracker-a.example", "tracker-b.example"],
      explicitLabels: TorrentLabelUtility.parseInput(labelsInput),
      explicitPaused: true,
      defaultPaused: true
    )
    #expect(heldDecision.plan == nil)
    #expect(
      !AddTorrentSheetPolicy.targetSupportsLabels(
        targetPlan: heldDecision.plan,
        selectedProfile: state.selectedProfile,
        selectedSupportsLabels: state.supportsLabels
      )
    )

    // Resolving conflict to Transmission A (RPC 15) hides and drops labels for A.
    let planA = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ["tracker-a.example", "tracker-b.example"],
        explicitServerID: transA.id,
        explicitLabels: TorrentLabelUtility.parseInput(labelsInput),
        explicitPaused: true,
        defaultPaused: true
      ).plan
    )
    let supportsA = AddTorrentSheetPolicy.targetSupportsLabels(
      targetPlan: planA,
      selectedProfile: state.selectedProfile,
      selectedSupportsLabels: state.supportsLabels
    )
    #expect(!supportsA)
    let submissionA = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planA,
      validatedExplicitDir: nil,
      labelsInput: labelsInput,
      selectedCategory: "",
      autoManagedSelection: 0,
      explicitPausedOverride: true,
      targetSupportsLabels: supportsA
    )
    #expect(submissionA.plan.labels.isEmpty)
    #expect(submissionA.plan.binding.labels.isEmpty)

    _ = try await state.addTorrentRouted(
      plan: submissionA.plan,
      filenameOrMagnet: Self.makeMagnet(trackerHost: "tracker-a.example"),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let transAdds = transport.requests(matching: "/transmission/rpc")
    #expect(transAdds.count == 1)
    #expect(Self.parseTransmissionAddArgs(from: transAdds.first)["labels"] == nil)

    // Switching target to qBittorrent B restores visibility and submits the retained label.
    let planB = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: ["tracker-a.example", "tracker-b.example"],
        explicitServerID: qbitB.id,
        explicitLabels: TorrentLabelUtility.parseInput(labelsInput),
        explicitPaused: true,
        defaultPaused: true
      ).plan
    )
    let supportsB = AddTorrentSheetPolicy.targetSupportsLabels(
      targetPlan: planB,
      selectedProfile: state.selectedProfile,
      selectedSupportsLabels: state.supportsLabels
    )
    #expect(supportsB)
    let submissionB = AddTorrentSheetPolicy.makeSubmission(
      basePlan: planB,
      validatedExplicitDir: nil,
      labelsInput: labelsInput,
      selectedCategory: "",
      autoManagedSelection: 0,
      explicitPausedOverride: true,
      targetSupportsLabels: supportsB
    )
    #expect(submissionB.plan.labels == ["browser-only"])

    _ = try await state.addTorrentRouted(
      plan: submissionB.plan,
      filenameOrMagnet: Self.makeMagnet(trackerHost: "tracker-b.example"),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let qbitAdds = transport.requests(matching: "/torrents/add")
    #expect(qbitAdds.count == 1)
    #expect(qbitAdds.first?.url?.port == 8083)
    #expect(Self.parseQBitFormFields(from: qbitAdds.first)["tags"] == "browser-only")

    // Even if selectedProfile is qBittorrent while sessionConfig is transiently stale RPC 15,
    // engine == .qbittorrent still enables labels.
    let staleQBitPlan = ImportRoutingPlan(
      targetServer: qbitB,
      routesAwayFromFallbackServer: false,
      matchedProfile: nil,
      matchedHost: nil,
      downloadDir: nil,
      category: nil,
      labels: ["browser-only"],
      paused: true,
      reason: .selectedServerFallback,
      binding: ImportTargetBinding(
        serverID: qbitB.id,
        engine: .qbittorrent,
        endpointKey: qbitB.normalizedEndpointKey,
        serverRevisionKey: ServerCategoryTarget.connectionRevisionKey(for: qbitB),
        downloadDir: nil,
        category: nil,
        labels: ["browser-only"],
        paused: true,
        matchedProfileID: nil
      )
    )
    #expect(
      AddTorrentSheetPolicy.targetSupportsLabels(
        targetPlan: staleQBitPlan,
        selectedProfile: qbitB,
        selectedSupportsLabels: false
      )
    )
  }
}
