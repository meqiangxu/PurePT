import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #413 Tracker Destination Preservation on qBittorrent Add")
struct Issue413TrackerDestinationAddTests {
  private static func makeSessionConfig(downloadDir: String = "/downloads") -> SessionConfig {
    SessionConfig(
      version: "v5.0.3",
      rpcVersion: 17,
      downloadDir: downloadDir,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
  }

  private static func makeSampleMetainfo(announceURL: String, name: String) -> String {
    let raw =
      "d8:announce\(announceURL.utf8.count):\(announceURL)"
      + "4:infod6:lengthi1024e4:name\(name.utf8.count):\(name)12:piece lengthi16384e"
      + "6:pieces20:01234567890123456789ee"
    return Data(raw.utf8).base64EncodedString()
  }

  private static func makeMagnet(trackerURL: String) -> String {
    let encodedTracker =
      trackerURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trackerURL
    return
      "magnet:?xt=urn:btih:0000000000000000000000000000000000000413"
      + "&dn=SiteRelease&tr=\(encodedTracker)"
  }

  private static func makeAppState(
    scope: String,
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    trackerProfiles: [TrackerProfile],
    categories: [TorrentCategory] = [],
    sessionDownloadDir: String = "/downloads",
    transport: Issue413MockTransport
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

  private static func parseAddFields(from request: URLRequest?) -> [String: String] {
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

  @Test(
    "Matched tracker preset is probed and submitted for both .torrent files and magnets",
    arguments: [false, true]
  )
  func matchedPresetPreservedWithDefaultTMM(useMagnet: Bool) async throws {
    let qbit = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/archive/site"],
      engine: .qbittorrent
    )
    let profile = TrackerProfile(
      displayName: "SiteA",
      hostRules: [TrackerHostRule(host: "tracker.site.example", matchKind: .exact)],
      serverID: qbit.id,
      downloadDirectoryPreset: "/archive/site"
    )
    let transport = Issue413MockTransport(defaultSavePath: "/downloads")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: useMagnet ? "issue413-magnet-preset" : "issue413-file-preset",
      profiles: [qbit],
      selectedProfileID: qbit.id,
      trackerProfiles: [profile],
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      sessionDownloadDir: "/downloads",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let trackerURL = "https://tracker.site.example/announce"
    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.site.example"],
        explicitDownloadDir: nil,
        defaultPaused: true
      ).plan
    )
    #expect(basePlan.downloadDir == "/archive/site")
    #expect(basePlan.downloadDirSource == .matchedTrackerPreset)

    let destination = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(destination.submittedDownloadDir == "/archive/site")
    #expect(destination.previewDownloadDir == "/archive/site")
    #expect(destination.autoManaged == nil)

    let probed = try await state.getFreeSpace(
      for: basePlan.targetServer,
      path: destination.previewDownloadDir
    )
    #expect(probed.path == "/archive/site")

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(submission.plan.downloadDir == probed.path)
    #expect(submission.plan.downloadDirSource == .matchedTrackerPreset)

    if useMagnet {
      _ = try await state.addTorrentRouted(
        plan: submission.plan,
        filenameOrMagnet: Self.makeMagnet(trackerURL: trackerURL),
        autoManaged: submission.autoManaged,
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    } else {
      _ = try await state.addTorrentRouted(
        plan: submission.plan,
        metainfoBase64: Self.makeSampleMetainfo(announceURL: trackerURL, name: "SiteRelease"),
        autoManaged: submission.autoManaged,
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    }

    let fields = Self.parseAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(fields["savepath"] == "/archive/site")
    #expect(fields["autoTMM"] == "false")
    #expect(fields["category"] == nil)
  }

  @Test(
    "Matched tracker preset equal to session default is still preserved with Default TMM",
    arguments: [false, true]
  )
  func matchedPresetEqualToSessionDefaultPreserved(useMagnet: Bool) async throws {
    let qbit = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/downloads"],
      engine: .qbittorrent
    )
    let profile = TrackerProfile(
      displayName: "SiteDefault",
      hostRules: [TrackerHostRule(host: "tracker.same.example", matchKind: .exact)],
      serverID: qbit.id,
      downloadDirectoryPreset: "/downloads"
    )
    let transport = Issue413MockTransport(defaultSavePath: "/downloads")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: useMagnet ? "issue413-magnet-same" : "issue413-file-same",
      profiles: [qbit],
      selectedProfileID: qbit.id,
      trackerProfiles: [profile],
      sessionDownloadDir: "/downloads",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let trackerURL = "https://tracker.same.example/announce"
    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.same.example"],
        defaultPaused: true
      ).plan
    )
    #expect(basePlan.downloadDir == "/downloads")
    #expect(basePlan.downloadDirSource == .matchedTrackerPreset)

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    if useMagnet {
      _ = try await state.addTorrentRouted(
        plan: submission.plan,
        filenameOrMagnet: Self.makeMagnet(trackerURL: trackerURL),
        autoManaged: submission.autoManaged,
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    } else {
      _ = try await state.addTorrentRouted(
        plan: submission.plan,
        metainfoBase64: Self.makeSampleMetainfo(announceURL: trackerURL, name: "SameDir"),
        autoManaged: submission.autoManaged,
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    }
    let fields = Self.parseAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(fields["savepath"] == "/downloads")
    #expect(fields["autoTMM"] == "false")
  }

  @Test("Explicit Auto TMM On overrides matched preset and updates preview/probe path")
  func autoTMMOnOverridesMatchedPreset() async throws {
    let qbit = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/archive/site"],
      engine: .qbittorrent
    )
    let profile = TrackerProfile(
      displayName: "SiteA",
      hostRules: [TrackerHostRule(host: "tracker.site.example", matchKind: .exact)],
      serverID: qbit.id,
      downloadDirectoryPreset: "/archive/site"
    )
    let categories = [
      TorrentCategory(name: "Movies", savePath: "/movies"),
      TorrentCategory(name: "NoPath", savePath: ""),
    ]
    let transport = Issue413MockTransport(defaultSavePath: "/downloads")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue413-autotmm-override",
      profiles: [qbit],
      selectedProfileID: qbit.id,
      trackerProfiles: [profile],
      categories: categories,
      sessionDownloadDir: "/downloads",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let trackerURL = "https://tracker.site.example/announce"
    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.site.example"],
        defaultPaused: true
      ).plan
    )

    // Auto TMM On + Uncategorized -> omits savepath, probes daemon default
    let uncatDest = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "",
      autoManagedSelection: 1,
      availableCategories: categories,
      sessionDownloadDir: "/downloads"
    )
    #expect(uncatDest.submittedDownloadDir == nil)
    #expect(uncatDest.previewDownloadDir == "/downloads")
    #expect(uncatDest.autoManaged == true)

    // Auto TMM On + Category with absolute savePath -> omits savepath, previews category savePath
    let catDest = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "Movies",
      autoManagedSelection: 1,
      availableCategories: categories,
      sessionDownloadDir: "/downloads"
    )
    #expect(catDest.submittedDownloadDir == nil)
    #expect(catDest.previewDownloadDir == "/movies")
    #expect(catDest.category == "Movies")
    #expect(catDest.autoManaged == true)

    // Auto TMM On + Category with empty savePath -> omits savepath, unknown preview path
    let emptyCatDest = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "NoPath",
      autoManagedSelection: 1,
      availableCategories: categories,
      sessionDownloadDir: "/downloads"
    )
    #expect(emptyCatDest.submittedDownloadDir == nil)
    #expect(emptyCatDest.previewDownloadDir.isEmpty)

    // Default TMM + Category -> preserves matched tracker preset and sends category
    let keepPresetWithCat = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "Movies",
      autoManagedSelection: 0,
      availableCategories: categories,
      sessionDownloadDir: "/downloads"
    )
    #expect(keepPresetWithCat.plan.downloadDir == "/archive/site")
    #expect(keepPresetWithCat.plan.category == "Movies")

    // Verify RPC submission for Auto TMM On + Movies
    let autoSub = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "Movies",
      autoManagedSelection: 1,
      availableCategories: categories,
      sessionDownloadDir: "/downloads"
    )
    _ = try await state.addTorrentRouted(
      plan: autoSub.plan,
      filenameOrMagnet: Self.makeMagnet(trackerURL: trackerURL),
      autoManaged: autoSub.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let fields = Self.parseAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(fields["savepath"] == nil)
    #expect(fields["autoTMM"] == "true")
    #expect(fields["category"] == "Movies")
  }

  @Test("Incidental session default stays omitted under Default TMM and category selection")
  func incidentalSessionDefaultNotForced() async throws {
    let qbit = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let transport = Issue413MockTransport(defaultSavePath: "/downloads")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue413-incidental",
      profiles: [qbit],
      selectedProfileID: qbit.id,
      trackerProfiles: [],
      categories: [TorrentCategory(name: "Movies", savePath: "/movies")],
      sessionDownloadDir: "/downloads",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.unmatched.example"],
        defaultPaused: true
      ).plan
    )
    #expect(basePlan.downloadDir == "/downloads")
    #expect(basePlan.downloadDirSource == .sessionDefault)

    // Default TMM + Uncategorized -> omits savepath and autoTMM
    let defaultSub = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(defaultSub.plan.downloadDir == nil)
    _ = try await state.addTorrentRouted(
      plan: defaultSub.plan,
      filenameOrMagnet: Self.makeMagnet(trackerURL: "https://tracker.unmatched.example/announce"),
      autoManaged: defaultSub.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let defaultFields = Self.parseAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(defaultFields["savepath"] == nil)
    #expect(defaultFields["autoTMM"] == nil)

    // Default TMM + Category -> omits savepath and clears uncertain preview path
    let catDest = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "Movies",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(catDest.submittedDownloadDir == nil)
    #expect(catDest.previewDownloadDir.isEmpty)

    // Explicit Auto TMM Off -> submits daemon default savepath with autoTMM=false
    let offSub = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 2,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(offSub.plan.downloadDir == "/downloads")
    _ = try await state.addTorrentRouted(
      plan: offSub.plan,
      filenameOrMagnet: Self.makeMagnet(trackerURL: "https://tracker.unmatched.example/announce"),
      autoManaged: offSub.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let offFields = Self.parseAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(offFields["savepath"] == "/downloads")
    #expect(offFields["autoTMM"] == "false")
  }

  @Test("Cross-server routing from Transmission to qBittorrent preserves matched preset")
  func crossServerTransmissionToQBittorrentPreservesPreset() async throws {
    let tx = ServerProfile(name: "TX", host: "127.0.0.1", port: 9091, engine: .transmission)
    let qbit = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/archive/remote"],
      engine: .qbittorrent
    )
    let profile = TrackerProfile(
      displayName: "RemoteSite",
      hostRules: [TrackerHostRule(host: "tracker.remote.example", matchKind: .exact)],
      serverID: qbit.id,
      downloadDirectoryPreset: "/archive/remote"
    )
    let transport = Issue413MockTransport(defaultSavePath: "/downloads")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue413-cross-server",
      profiles: [tx, qbit],
      selectedProfileID: tx.id,
      trackerProfiles: [profile],
      categories: [TorrentCategory(name: "Movies", savePath: "/tx-wrong-movies")],
      sessionDownloadDir: "/tx-default",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let trackerURL = "https://tracker.remote.example/announce"
    let basePlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.remote.example"],
        defaultPaused: true
      ).plan
    )
    #expect(basePlan.routesAwayFromFallbackServer == true)
    #expect(basePlan.downloadDir == "/archive/remote")
    #expect(basePlan.downloadDirSource == .matchedTrackerPreset)

    // With Default TMM, preset is preserved and probed path matches submitted path.
    let dest = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(dest.submittedDownloadDir == "/archive/remote")
    #expect(dest.previewDownloadDir == "/archive/remote")

    // With Auto TMM On on a routed-away server, selected server defaults/categories must not leak.
    let autoDest = AddTorrentSheetPolicy.resolveDestination(
      plan: basePlan,
      validatedExplicitDir: nil,
      selectedCategory: "Movies",
      autoManagedSelection: 1,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    #expect(autoDest.submittedDownloadDir == nil)
    #expect(autoDest.previewDownloadDir.isEmpty)

    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: nil,
      labelsInput: "",
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: state.serverCategories,
      sessionDownloadDir: state.sessionConfig?.downloadDir
    )
    _ = try await state.addTorrentRouted(
      plan: submission.plan,
      metainfoBase64: Self.makeSampleMetainfo(announceURL: trackerURL, name: "RemoteRelease"),
      autoManaged: submission.autoManaged,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let fields = Self.parseAddFields(from: transport.lastRequest(matching: "/torrents/add"))
    #expect(fields["savepath"] == "/archive/remote")
    #expect(fields["autoTMM"] == "false")
  }

  @Test("autoFillDownloadDir matches resolved destination on target switch and missing session")
  func autoFillDownloadDirHandlesTargetSwitchAndMissingSession() throws {
    let qbit = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      downloadDirPresets: ["/saved-preset", "/archive/shared"],
      engine: .qbittorrent
    )
    let qbit2 = ServerProfile(
      name: "qBit2",
      host: "127.0.0.1",
      port: 8081,
      downloadDirPresets: ["/remote-preset", "/archive/shared"],
      engine: .qbittorrent
    )
    let sharedProfile = TrackerProfile(
      displayName: "SharedSite",
      hostRules: [TrackerHostRule(host: "tracker.shared.example", matchKind: .exact)],
      serverID: qbit.id,
      downloadDirectoryPreset: "/archive/shared"
    )
    let transport = Issue413MockTransport(defaultSavePath: "/downloads")
    let (state, defaults, suiteName) = try Self.makeAppState(
      scope: "issue413-autofill",
      profiles: [qbit, qbit2],
      selectedProfileID: qbit.id,
      trackerProfiles: [sharedProfile],
      sessionDownloadDir: "/downloads",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    // 1. Returning to selected server with matched preset /archive/shared preserves preset,
    //    not daemon default /downloads.
    let sharedPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: ["tracker.shared.example"],
        explicitDownloadDir: nil,
        defaultPaused: true
      ).plan
    )
    #expect(
      AddTorrentSheetPolicy.autoFillDownloadDir(
        plan: sharedPlan,
        availableCategories: state.serverCategories,
        sessionDownloadDir: state.sessionConfig?.downloadDir
      ) == "/archive/shared"
    )

    // 2. Routed-away server with saved presets but no matched preset and unknown session dir -> "".
    let remoteDefaultPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: [],
        explicitServerID: qbit2.id,
        explicitDownloadDir: nil,
        defaultPaused: true
      ).plan
    )
    #expect(
      AddTorrentSheetPolicy.autoFillDownloadDir(
        plan: remoteDefaultPlan,
        availableCategories: state.serverCategories,
        sessionDownloadDir: state.sessionConfig?.downloadDir
      ) == ""
    )

    // 3. Disconnected / missing sessionConfig on selected server with saved presets -> "".
    state.sessionConfig = nil
    let missingSessionPlan = try #require(
      state.resolveImportRouting(
        entryPoint: .interactiveSheet,
        trackerInputs: [],
        explicitDownloadDir: nil,
        defaultPaused: true
      ).plan
    )
    #expect(
      AddTorrentSheetPolicy.autoFillDownloadDir(
        plan: missingSessionPlan,
        availableCategories: state.serverCategories,
        sessionDownloadDir: nil
      ) == ""
    )

    // 4. Held / nil plan -> "".
    #expect(AddTorrentSheetPolicy.autoFillDownloadDir(plan: nil) == "")
  }
}

private final class Issue413MockTransport: RPCTransport, @unchecked Sendable {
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
