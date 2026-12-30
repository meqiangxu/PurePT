import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue490MockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRPCCall: Sendable {
    let method: String
    let port: Int?
    let argumentsJSON: Data
  }

  private let lock = NSLock()
  private var recordedCalls: [RecordedRPCCall] = []
  private let rpcVersion: Int
  private let failTorrentSet: Bool
  private let addReturnsDuplicate: Bool
  private let addedName: String

  init(
    rpcVersion: Int,
    failTorrentSet: Bool = false,
    addReturnsDuplicate: Bool = false,
    addedName: String = "TestRelease"
  ) {
    self.rpcVersion = rpcVersion
    self.failTorrentSet = failTorrentSet
    self.addReturnsDuplicate = addReturnsDuplicate
    self.addedName = addedName
  }

  func calls(method: String? = nil) -> [RecordedRPCCall] {
    lock.withLock {
      guard let method else { return recordedCalls }
      return recordedCalls.filter { $0.method == method }
    }
  }

  func parseArguments(from call: RecordedRPCCall) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any]) ?? [:]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )

    let path = url.path
    if path.hasSuffix("/transmission/rpc") {
      let body = request.httpBody ?? Data()
      let json = try #require(
        try JSONSerialization.jsonObject(with: body) as? [String: Any]
      )
      let method = json["method"] as? String ?? ""
      let rawArgs = json["arguments"] as? [String: Any] ?? [:]
      let argsData = try JSONSerialization.data(withJSONObject: rawArgs)
      lock.withLock {
        recordedCalls.append(
          RecordedRPCCall(method: method, port: url.port, argumentsJSON: argsData)
        )
      }

      switch method {
      case "session-get":
        let sessionPayload: [String: Any] = [
          "result": "success",
          "arguments": [
            "version": "2.94",
            "rpc-version": rpcVersion,
            "download-dir": "/downloads-b",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
          ],
        ]
        return (try JSONSerialization.data(withJSONObject: sessionPayload), response)

      case "session-set":
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)

      case "torrent-add":
        let resultKey = addReturnsDuplicate ? "torrent-duplicate" : "torrent-added"
        let addPayload: [String: Any] = [
          "result": "success",
          "arguments": [
            resultKey: [
              "id": 42,
              "name": addedName,
              "hashString": "0123456789abcdef0123456789abcdef01234567",
            ]
          ],
        ]
        return (try JSONSerialization.data(withJSONObject: addPayload), response)

      case "torrent-set":
        if failTorrentSet {
          return (Data(#"{"result":"label assignment failed"}"#.utf8), response)
        }
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)

      default:
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
      }
    }

    return (Data("Ok.".utf8), response)
  }
}

@MainActor
@Suite("Issue #490 Routed Transmission Label Support Warnings")
struct Issue490RoutedLabelSupportWarningTests {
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
    selectedSessionConfig: SessionConfig? = nil,
    trackerProfiles: [TrackerProfile] = [],
    transport: Issue490MockTransport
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
    state.sessionConfig = selectedSessionConfig
    return (state, defaults, suiteName)
  }

  private static func makeRoutedPlan(
    state: AppState,
    trackerHost: String = "tracker.b.example",
    labels: [String],
    paused: Bool
  ) throws -> ImportRoutingPlan {
    let prefill = AddTorrentURLPrefill(
      sourceURL: makeMagnet(trackerHost: trackerHost),
      downloadDir: nil,
      labels: labels,
      startPaused: paused
    )
    let prefillLabels = AddTorrentSheetPolicy.prefillLabels(from: prefill)
    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .browserHandoff,
        trackerInputs: [trackerHost],
        explicitLabels: prefillLabels,
        explicitPaused: paused,
        defaultPaused: paused
      ).plan
    )
    let support = AddTorrentSheetPolicy.targetLabelSupport(
      targetPlan: basePlan,
      selectedProfile: state.selectedProfile,
      selectedSupportsLabels: state.supportsLabels,
      selectedRPCVersion: state.sessionConfig?.rpcVersion
    )
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: prefillLabels.joined(separator: ", "),
      selectedCategory: "",
      autoManagedSelection: 0,
      explicitPausedOverride: paused,
      targetSupportsLabels: support.allowsLabels
    )
    return submission.plan
  }

  @Test("Tri-state label support and localized preview notices handle unknown and unsupported")
  func targetLabelSupportAndPreviewNotices() {
    let qbitA = ServerProfile(name: "QBitA", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let transB = ServerProfile(name: "TransB", host: "127.0.0.1", port: 9091, engine: .transmission)

    let routedTransPlan = ImportRoutingPlan(
      targetServer: transB,
      routesAwayFromFallbackServer: true,
      matchedProfile: nil,
      matchedHost: "tracker.b.example",
      downloadDir: nil,
      category: nil,
      labels: ["Movies"],
      paused: true,
      reason: .matchedTrackerProfile(
        profileID: UUID(),
        profileName: "SiteB",
        matchedHost: "tracker.b.example"
      ),
      binding: ImportTargetBinding(
        serverID: transB.id,
        engine: .transmission,
        endpointKey: transB.normalizedEndpointKey,
        serverRevisionKey: ServerCategoryTarget.connectionRevisionKey(for: transB),
        downloadDir: nil,
        category: nil,
        labels: ["Movies"],
        paused: true,
        matchedProfileID: nil
      )
    )
    let selectedTransPlan = ImportRoutingPlan(
      targetServer: transB,
      routesAwayFromFallbackServer: false,
      matchedProfile: nil,
      matchedHost: nil,
      downloadDir: nil,
      category: nil,
      labels: ["Movies"],
      paused: true,
      reason: .selectedServerFallback,
      binding: ImportTargetBinding(
        serverID: transB.id,
        engine: .transmission,
        endpointKey: transB.normalizedEndpointKey,
        serverRevisionKey: ServerCategoryTarget.connectionRevisionKey(for: transB),
        downloadDir: nil,
        category: nil,
        labels: ["Movies"],
        paused: true,
        matchedProfileID: nil
      )
    )
    let qbitPlan = ImportRoutingPlan(
      targetServer: qbitA,
      routesAwayFromFallbackServer: true,
      matchedProfile: nil,
      matchedHost: nil,
      downloadDir: nil,
      category: nil,
      labels: ["Movies"],
      paused: true,
      reason: .selectedServerFallback,
      binding: ImportTargetBinding(
        serverID: qbitA.id,
        engine: .qbittorrent,
        endpointKey: qbitA.normalizedEndpointKey,
        serverRevisionKey: ServerCategoryTarget.connectionRevisionKey(for: qbitA),
        downloadDir: nil,
        category: nil,
        labels: ["Movies"],
        paused: true,
        matchedProfileID: nil
      )
    )

    // Non-selected Transmission target stays unknown with labels enabled.
    let routedSupport = AddTorrentSheetPolicy.targetLabelSupport(
      targetPlan: routedTransPlan,
      selectedProfile: qbitA,
      selectedSupportsLabels: true,
      selectedRPCVersion: 0
    )
    #expect(routedSupport == .unknown)
    #expect(routedSupport.allowsLabels)

    // qBittorrent target is always supported even if selected session reports RPC 15.
    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: qbitPlan,
        selectedProfile: transB,
        selectedSupportsLabels: false,
        selectedRPCVersion: 15
      ) == .supported
    )

    // Selected Transmission target reflects known, unknown (nil/0), and unsupported versions.
    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: selectedTransPlan,
        selectedProfile: transB,
        selectedSupportsLabels: true,
        selectedRPCVersion: nil
      ) == .unknown
    )
    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: selectedTransPlan,
        selectedProfile: transB,
        selectedSupportsLabels: true,
        selectedRPCVersion: 0
      ) == .unknown
    )
    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: selectedTransPlan,
        selectedProfile: transB,
        selectedSupportsLabels: true,
        selectedRPCVersion: 16
      ) == .supported
    )
    let unsupported15 = AddTorrentSheetPolicy.targetLabelSupport(
      targetPlan: selectedTransPlan,
      selectedProfile: transB,
      selectedSupportsLabels: false,
      selectedRPCVersion: 15
    )
    #expect(unsupported15 == .unsupported(rpcVersion: 15))
    #expect(!unsupported15.allowsLabels)

    // Held (nil) target uses selected server capability.
    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: nil,
        selectedProfile: qbitA,
        selectedSupportsLabels: false,
        selectedRPCVersion: 15
      ) == .supported
    )
    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: nil,
        selectedProfile: transB,
        selectedSupportsLabels: false,
        selectedRPCVersion: 15
      ) == .unsupported(rpcVersion: 15)
    )

    // Empty / whitespace-only labels produce no preview notice.
    #expect(
      AddTorrentSheetPolicy.labelPreviewNotice(
        for: .unknown,
        targetServerName: "TransB",
        requestedLabels: ["", "   "]
      ) == nil
    )
    #expect(
      AddTorrentSheetPolicy.labelPreviewNotice(
        for: .supported,
        targetServerName: "QBitA",
        requestedLabels: ["Movies"]
      ) == nil
    )

    let secret = "deadbeef0123456789abcdefdeadbeef"
    let unverified = AddTorrentSheetPolicy.labelPreviewNotice(
      for: .unknown,
      targetServerName: "TransB SID=\(secret)",
      requestedLabels: ["Movies"]
    )
    #expect(unverified == .unverified(serverName: "TransB SID=\(secret)"))

    let unsupportedWithVersion = AddTorrentSheetPolicy.labelPreviewNotice(
      for: .unsupported(rpcVersion: 15),
      targetServerName: "TransB",
      requestedLabels: ["Movies", "SID=\(secret)"]
    )
    let unsupportedNoVersion = AddTorrentSheetPolicy.labelPreviewNotice(
      for: .unsupported(rpcVersion: nil),
      targetServerName: "TransB",
      requestedLabels: ["Movies"]
    )

    L10n.withLanguageMode(.english) {
      let unverifiedText = unverified?.localizedMessage ?? ""
      #expect(unverifiedText.contains("RPC v16+"))
      #expect(!unverifiedText.contains(secret))

      let v15Text = unsupportedWithVersion?.localizedMessage ?? ""
      #expect(v15Text.contains("RPC v15"))
      #expect(v15Text.contains("Movies"))
      #expect(!v15Text.contains(secret))

      let noVersionText = unsupportedNoVersion?.localizedMessage ?? ""
      #expect(noVersionText.contains("does not support labels"))
      #expect(noVersionText.contains("Movies"))
    }
    L10n.withLanguageMode(.spanish) {
      #expect(unverified?.localizedMessage.contains("RPC v16+") == true)
      #expect(unsupportedWithVersion?.localizedMessage.contains("RPC v15") == true)
    }
    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(unverified?.localizedMessage.contains("RPC v16+") == true)
      #expect(unsupportedWithVersion?.localizedMessage.contains("RPC v15") == true)
    }
  }

  @Test(
    "Non-selected Transmission RPC 15 keeps preview labels, skips on submit, and emits warning",
    arguments: [true, false]
  )
  func routedTransmissionRPC15WarnsWhenLabelsSkipped(paused: Bool) async throws {
    let qbitA = ServerProfile(name: "QBitA", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let transB = ServerProfile(name: "TransB", host: "127.0.0.1", port: 9095, engine: .transmission)
    let routeB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: transB.id
    )
    let transport = Issue490MockTransport(rpcVersion: 15)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-rpc15-paused-\(paused)",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let secret = "0123456789abcdef0123456789abcdef"
    let requestedLabels = ["browser-label", "SID=\(secret)"]
    let plan = try Self.makeRoutedPlan(state: state, labels: requestedLabels, paused: paused)

    // Preview keeps requested labels while target capability is unknown.
    #expect(plan.targetServer.id == transB.id)
    #expect(plan.labels == requestedLabels)
    #expect(plan.binding.labels == requestedLabels)
    let support = AddTorrentSheetPolicy.targetLabelSupport(
      targetPlan: plan,
      selectedProfile: state.selectedProfile,
      selectedSupportsLabels: state.supportsLabels,
      selectedRPCVersion: state.sessionConfig?.rpcVersion
    )
    #expect(support == .unknown)
    #expect(
      AddTorrentSheetPolicy.labelPreviewNotice(
        for: support,
        targetServerName: transB.name,
        requestedLabels: plan.labels
      ) == .unverified(serverName: "TransB")
    )

    _ = try await state.addTorrentRouted(
      plan: plan,
      filenameOrMagnet: Self.makeMagnet(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    let sessionCalls = transport.calls(method: "session-get")
    #expect(!sessionCalls.isEmpty)
    #expect(sessionCalls.allSatisfy { $0.port == 9095 })

    let addCall = try #require(transport.calls(method: "torrent-add").first)
    #expect(addCall.port == 9095)
    #expect(transport.parseArguments(from: addCall)["labels"] == nil)
    #expect(transport.calls(method: "torrent-set").isEmpty)

    let notice = try #require(state.actionNotice)
    #expect(notice.style == .warning)
    #expect(notice.message.contains("TransB"))
    #expect(notice.message.contains("RPC v15"))
    #expect(notice.message.contains("browser-label"))
    #expect(!notice.message.contains(secret))
  }

  @Test("Non-selected Transmission RPC 15 duplicate keeps duplicate warning without torrent-set")
  func routedTransmissionRPC15DuplicateKeepsDuplicateWarning() async throws {
    let qbitA = ServerProfile(name: "QBitA", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let transB = ServerProfile(name: "TransB", host: "127.0.0.1", port: 9094, engine: .transmission)
    let routeB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: transB.id
    )
    let transport = Issue490MockTransport(rpcVersion: 15, addReturnsDuplicate: true)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-rpc15-dup",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let plan = try Self.makeRoutedPlan(state: state, labels: ["browser-label"], paused: true)
    _ = try await state.addTorrentRouted(
      plan: plan,
      filenameOrMagnet: Self.makeMagnet(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    #expect(transport.calls(method: "torrent-set").isEmpty)
    let notice = try #require(state.actionNotice)
    #expect(notice.style == .warning)
    #expect(notice.message.contains("Already in TransB"))
  }

  @Test("Non-selected Transmission RPC 16 defers labels to torrent-set and handles failure")
  func routedTransmissionRPC16DefersLabelsToTorrentSet() async throws {
    let qbitA = ServerProfile(name: "QBitA", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let transB = ServerProfile(name: "TransB", host: "127.0.0.1", port: 9096, engine: .transmission)
    let routeB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: transB.id
    )

    // Success path
    let successTransport = Issue490MockTransport(rpcVersion: 16)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-rpc16-ok",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: successTransport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let plan = try Self.makeRoutedPlan(state: state, labels: ["Movies", "4K"], paused: true)
    #expect(plan.labels == ["Movies", "4K"])

    _ = try await state.addTorrentRouted(
      plan: plan,
      filenameOrMagnet: Self.makeMagnet(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    let addCall = try #require(successTransport.calls(method: "torrent-add").first)
    #expect(addCall.port == 9096)
    #expect(successTransport.parseArguments(from: addCall)["labels"] == nil)

    let setCall = try #require(successTransport.calls(method: "torrent-set").first)
    #expect(setCall.port == 9096)
    let setArgs = successTransport.parseArguments(from: setCall)
    #expect(setArgs["ids"] as? [Int] == [42])
    #expect(setArgs["labels"] as? [String] == ["Movies", "4K"])
    #expect(state.actionNotice?.style == .success)

    // Failure path emits warning notice
    let failTransport = Issue490MockTransport(rpcVersion: 16, failTorrentSet: true)
    let (failState, failDefaults, failSuite) = try Self.makeAppState(
      scope: "issue-490-rpc16-fail",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: failTransport
    )
    defer { TestUserDefaults.cleanup(defaults: failDefaults, suiteName: failSuite) }

    let failPlan = try Self.makeRoutedPlan(state: failState, labels: ["Movies"], paused: true)
    _ = try await failState.addTorrentRouted(
      plan: failPlan,
      filenameOrMagnet: Self.makeMagnet(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    #expect(failState.actionNotice?.style == .warning)
    #expect(failState.actionNotice?.message.contains("failed to assign labels") == true)

    // Duplicate path does not invoke torrent-set
    let dupTransport = Issue490MockTransport(rpcVersion: 16, addReturnsDuplicate: true)
    let (dupState, dupDefaults, dupSuite) = try Self.makeAppState(
      scope: "issue-490-rpc16-dup",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: dupTransport
    )
    defer { TestUserDefaults.cleanup(defaults: dupDefaults, suiteName: dupSuite) }

    let dupPlan = try Self.makeRoutedPlan(state: dupState, labels: ["Movies"], paused: true)
    _ = try await dupState.addTorrentRouted(
      plan: dupPlan,
      filenameOrMagnet: Self.makeMagnet(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    #expect(dupTransport.calls(method: "torrent-set").isEmpty)
    #expect(dupState.actionNotice?.style == .warning)
  }

  @Test("Non-selected Transmission RPC 17 assigns labels inline on torrent-add")
  func routedTransmissionRPC17AssignsLabelsInline() async throws {
    let qbitA = ServerProfile(name: "QBitA", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let transB = ServerProfile(name: "TransB", host: "127.0.0.1", port: 9097, engine: .transmission)
    let routeB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: transB.id
    )
    let transport = Issue490MockTransport(rpcVersion: 17)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-rpc17",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let plan = try Self.makeRoutedPlan(state: state, labels: ["Movies", "HDR"], paused: true)
    _ = try await state.addTorrentRouted(
      plan: plan,
      metainfoBase64: Self.makeMinimalTorrentBase64(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    let addCall = try #require(transport.calls(method: "torrent-add").first)
    #expect(addCall.port == 9097)
    #expect(transport.parseArguments(from: addCall)["labels"] as? [String] == ["Movies", "HDR"])
    #expect(transport.calls(method: "torrent-set").isEmpty)
    #expect(state.actionNotice?.style == .success)
  }

  @Test("Paused routed Transmission add with whitespace-only labels skips session-get")
  func routedTransmissionWhitespaceLabelsSkipsSessionGet() async throws {
    let qbitA = ServerProfile(name: "QBitA", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let transB = ServerProfile(name: "TransB", host: "127.0.0.1", port: 9098, engine: .transmission)
    let routeB = TrackerProfile(
      displayName: "SiteB",
      hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
      serverID: transB.id
    )
    let transport = Issue490MockTransport(rpcVersion: 15)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-whitespace-labels",
      profiles: [qbitA, transB],
      selectedProfileID: qbitA.id,
      trackerProfiles: [routeB],
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let plan = try Self.makeRoutedPlan(state: state, labels: ["  ", ""], paused: true)
    #expect(plan.labels.isEmpty)
    let rawPlan = ImportRoutingPlan(
      targetServer: plan.targetServer,
      routesAwayFromFallbackServer: plan.routesAwayFromFallbackServer,
      matchedProfile: plan.matchedProfile,
      matchedHost: plan.matchedHost,
      downloadDir: plan.downloadDir,
      category: plan.category,
      labels: ["   ", ""],
      paused: true,
      reason: plan.reason,
      binding: plan.binding,
      downloadDirSource: plan.downloadDirSource
    )

    _ = try await state.addTorrentRouted(
      plan: rawPlan,
      filenameOrMagnet: Self.makeMagnet(),
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    #expect(transport.calls(method: "session-get").isEmpty)
    #expect(state.actionNotice?.style == .success)
  }

  @Test(
    "Selected Transmission unknown session discovering RPC 15 warns across overloads and modes",
    arguments: [
      (false, true, false),
      (true, true, false),
      (false, false, false),
      (false, true, true),
      (true, true, true),
      (false, false, true),
    ]
  )
  func selectedTransmissionDiscoversRPC15AndWarns(
    paused: Bool,
    ptSafeModeEnabled: Bool,
    useMetainfo: Bool
  ) async throws {
    let transA = ServerProfile(name: "TransA", host: "127.0.0.1", port: 9099, engine: .transmission)
    let transport = Issue490MockTransport(rpcVersion: 15)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-selected-rpc15-\(paused)-\(ptSafeModeEnabled)-\(useMetainfo)",
      profiles: [transA],
      selectedProfileID: transA.id,
      selectedSessionConfig: nil,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    state.ptSafeModeEnabled = ptSafeModeEnabled

    #expect(
      AddTorrentSheetPolicy.targetLabelSupport(
        targetPlan: nil,
        selectedProfile: state.selectedProfile,
        selectedSupportsLabels: state.supportsLabels,
        selectedRPCVersion: state.sessionConfig?.rpcVersion
      ) == .unknown
    )

    if useMetainfo {
      _ = try await state.addTorrent(
        metainfoBase64: Self.makeMinimalTorrentBase64(),
        downloadDir: nil,
        paused: paused,
        labels: ["Seed"],
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    } else {
      _ = try await state.addTorrent(
        filenameOrMagnet: Self.makeMagnet(),
        downloadDir: nil,
        paused: paused,
        labels: ["Archive"],
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    }

    #expect(!transport.calls(method: "session-get").isEmpty)
    let addCall = try #require(transport.calls(method: "torrent-add").first)
    #expect(transport.parseArguments(from: addCall)["labels"] == nil)
    #expect(transport.calls(method: "torrent-set").isEmpty)
    let notice = try #require(state.actionNotice)
    #expect(notice.style == .warning)
    #expect(notice.message.contains("RPC v15"))
    #expect(notice.message.contains(useMetainfo ? "Seed" : "Archive"))
  }

  @Test("Selected Transmission unknown session paused RPC 16 defers labels to torrent-set")
  func selectedTransmissionPausedUnknownSessionRPC16DefersLabels() async throws {
    let transA = ServerProfile(name: "TransA", host: "127.0.0.1", port: 9100, engine: .transmission)
    let transport = Issue490MockTransport(rpcVersion: 16)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-selected-paused-rpc16",
      profiles: [transA],
      selectedProfileID: transA.id,
      selectedSessionConfig: nil,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await state.addTorrent(
      filenameOrMagnet: Self.makeMagnet(),
      downloadDir: nil,
      paused: true,
      labels: ["Archive"],
      refreshAfterAdd: false,
      showSafetyWarning: false
    )

    #expect(!transport.calls(method: "session-get").isEmpty)
    let addCall = try #require(transport.calls(method: "torrent-add").first)
    #expect(transport.parseArguments(from: addCall)["labels"] == nil)
    let setCall = try #require(transport.calls(method: "torrent-set").first)
    let setArgs = transport.parseArguments(from: setCall)
    #expect(setArgs["ids"] as? [Int] == [42])
    #expect(setArgs["labels"] as? [String] == ["Archive"])
    #expect(state.actionNotice?.style == .success)
  }

  @Test("Selected Transmission unknown session respects rejected canSubmit before session-get")
  func selectedTransmissionUnknownSessionRespectsRejectedCanSubmit() async throws {
    let transA = ServerProfile(name: "TransA", host: "127.0.0.1", port: 9101, engine: .transmission)
    let transport = Issue490MockTransport(rpcVersion: 15)
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue-490-selected-cansubmit-false",
      profiles: [transA],
      selectedProfileID: transA.id,
      selectedSessionConfig: nil,
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    await #expect(throws: CancellationError.self) {
      _ = try await state.addTorrent(
        filenameOrMagnet: Self.makeMagnet(),
        downloadDir: nil,
        paused: true,
        labels: ["Archive"],
        refreshAfterAdd: false,
        showSafetyWarning: false,
        canSubmit: { false }
      )
    }
    #expect(transport.calls(method: "session-get").isEmpty)
    #expect(transport.calls(method: "torrent-add").isEmpty)
  }
}
