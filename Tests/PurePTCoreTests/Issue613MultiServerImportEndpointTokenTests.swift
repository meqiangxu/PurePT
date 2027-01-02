import Foundation
import Testing

@testable import PurePTCore

private actor Issue613LostReplyTransport: RPCTransport {
  private var acceptedHashes: [String] = []
  private var addCalls = 0
  private let downloadDir: String

  init(downloadDir: String = "/downloads/vpn") {
    self.downloadDir = downloadDir
  }

  func addCallCount() -> Int {
    addCalls
  }

  func acceptedInfoHashes() -> [String] {
    acceptedHashes
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let body =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = body["method"] as? String ?? ""
    let args = body["arguments"] as? [String: Any] ?? [:]

    if method == "torrent-add" {
      addCalls += 1
      if let filename = args["filename"] as? String,
        let hash = Self.extractBTIH(from: filename)
      {
        acceptedHashes.append(hash)
      }
      // Simulate the daemon accepting the add before the reply is lost in transit.
      throw URLError(.networkConnectionLost)
    }

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": false,
          "download-dir": downloadDir,
          "rpc-version": 17,
          "version": "4.0.5",
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": acceptedHashes.count,
          "uploadSpeed": 0,
        ],
      ]
    case "free-space":
      let path = args["path"] as? String ?? downloadDir
      payload = [
        "result": "success",
        "arguments": [
          "path": path,
          "size-bytes": 100_000_000_000,
        ],
      ]
    case "torrent-get":
      payload = [
        "result": "success",
        "arguments": ["torrents": []],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "issue613-session"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }

  private static func extractBTIH(from uri: String) -> String? {
    let prefix = "urn:btih:"
    guard let range = uri.range(of: prefix, options: .caseInsensitive) else {
      return nil
    }
    let remainder = uri[range.upperBound...]
    let hex = remainder.prefix(while: { $0 != "&" })
    return hex.isEmpty ? nil : String(hex).lowercased()
  }
}

@Suite("Issue #613 Multi-server import bound endpoint token")
struct Issue613MultiServerImportEndpointTokenTests {
  private static func makeProfiles() -> (
    lanProfile: ServerProfile,
    vpnEndpoint: ServerEndpoint,
    displayProfile: ServerProfile,
    vpnConnectionProfile: ServerProfile
  ) {
    let vpnEndpoint = ServerEndpoint(
      label: "VPN",
      host: "vpn.example.net",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let lanProfile = ServerProfile(
      name: "Seedbox",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      engine: .transmission,
      alternativeEndpoints: [vpnEndpoint],
      activeEndpointID: nil
    )
    var displayProfile = lanProfile
    displayProfile.activeEndpointID = vpnEndpoint.id
    let vpnConnectionProfile = lanProfile.profile(
      using: vpnEndpoint,
      includeStoredCredentials: true
    )
    return (lanProfile, vpnEndpoint, displayProfile, vpnConnectionProfile)
  }

  private static func makeSource(hexChar: String = "a") throws -> (
    source: MultiServerImportSource,
    hash: String
  ) {
    let hash = String(repeating: hexChar, count: 40)
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(hash)&dn=Issue613Test"
      )
    )
    return (source, hash)
  }

  private static func makeConfig() -> MultiServerImportConfig {
    MultiServerImportConfig(
      ptSafeModeEnabled: true,
      defaultPaused: true,
      requestTimeout: 30
    )
  }

  private static func makePlan(
    profile: ServerProfile,
    source: MultiServerImportSource,
    config: MultiServerImportConfig
  ) -> MultiServerImportReviewPlan {
    let snapshot = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/vpn",
      torrentCount: 0,
      sampleInfoHashes: []
    )
    let probes = [
      profile.id: MultiServerImportServerProbe(
        profile: profile,
        isAvailable: true,
        sessionDownloadDir: "/downloads/vpn",
        isPTSafe: true,
        availableSpace: .known(bytes: 100_000_000_000, path: "/downloads/vpn"),
        identitySnapshot: snapshot,
        baselineIdentity: snapshot
      )
    ]
    let initial = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: profile.id)],
      probesByServerID: probes,
      allServers: [profile],
      config: config
    )
    let warnings = Set(initial.targets.first?.warnings ?? [])
    return MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [
        MultiServerImportTargetDraft(
          serverID: profile.id,
          acknowledgedWarnings: warnings
        )
      ],
      probesByServerID: probes,
      allServers: [profile],
      config: config
    )
  }

  private static func makeLiveTorrent(hash: String, addedDate: Date) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: "Issue613Test",
      status: .stopped,
      percentDone: 0,
      totalSize: 1_048_576,
      leftUntilDone: 1_048_576,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads/vpn",
      addedDate: addedDate.timeIntervalSince1970,
      labels: []
    )
  }

  @Test("Lost VPN reply records VPN connection token, matches VPN, and rejects LAN")
  func lostVPNReplyRecordsBoundTokenAndReconcilesProperly() async throws {
    let (lanProfile, _, displayProfile, vpnConnectionProfile) = Self.makeProfiles()
    #expect(displayProfile.fleetConnectionToken != vpnConnectionProfile.fleetConnectionToken)
    #expect(lanProfile.fleetConnectionToken != vpnConnectionProfile.fleetConnectionToken)

    let (source, hash) = try Self.makeSource()
    let config = Self.makeConfig()
    let plan = Self.makePlan(profile: displayProfile, source: source, config: config)
    #expect(plan.targets.first?.connectionToken == displayProfile.fleetConnectionToken)

    let transport = Issue613LostReplyTransport()
    let backend = TransmissionRPCClient(profile: vpnConnectionProfile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()
    let operationTime = Date(timeIntervalSince1970: 1_700_000_000)

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: displayProfile,
            connectionProfile: vpnConnectionProfile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: logStore,
        nowProvider: { operationTime }
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .unknown)
    #expect(outcome.submissionAttemptCount == 1)
    #expect(await transport.acceptedInfoHashes() == [hash])

    let records = logStore.loadAll()
    let record = try #require(records.first)
    #expect(record.serverConnectionToken == vpnConnectionProfile.fleetConnectionToken)
    #expect(record.serverConnectionToken != displayProfile.fleetConnectionToken)
    #expect(record.serverConnectionToken != lanProfile.fleetConnectionToken)

    let liveTorrent = Self.makeLiveTorrent(hash: hash, addedDate: operationTime)
    let liveTorrentsByID = [liveTorrent.id: liveTorrent]
    let reconcileTime = operationTime.addingTimeInterval(30)

    let vpnReport = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: vpnConnectionProfile,
      liveTorrentsByID: liveTorrentsByID,
      inventoryCapturedAt: reconcileTime,
      now: reconcileTime
    )
    let vpnItemResult = try #require(vpnReport.itemResults.first)
    #expect(vpnItemResult.outcome == .confirmedByLiveState)
    #expect(vpnItemResult.proposedStatus == .confirmed)

    let lanReport = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: lanProfile,
      liveTorrentsByID: liveTorrentsByID,
      inventoryCapturedAt: reconcileTime,
      now: reconcileTime
    )
    let lanItemResult = try #require(lanReport.itemResults.first)
    #expect(lanItemResult.outcome == .serverChanged)
    #expect(lanItemResult.proposedStatus == .unknown)
    #expect(lanItemResult.proposedFailureCategory == .profileChanged)
  }

  @Test("Review invalidation retains stored config token even when connectionProfile matches")
  func reviewInvalidationRetainsStoredConfigurationToken() async throws {
    let (_, _, displayProfile, vpnConnectionProfile) = Self.makeProfiles()
    let (source, _) = try Self.makeSource(hexChar: "b")
    let config = Self.makeConfig()
    let plan = Self.makePlan(profile: displayProfile, source: source, config: config)

    // Mutate primary host in the stored configuration while keeping connectionProfile identical.
    var mutableDisplayProfile = displayProfile
    mutableDisplayProfile.host = "other-lan.example.local"
    let mutatedDisplayProfile = mutableDisplayProfile
    #expect(mutatedDisplayProfile.fleetConnectionToken != displayProfile.fleetConnectionToken)

    let transport = Issue613LostReplyTransport()
    let backend = TransmissionRPCClient(profile: vpnConnectionProfile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: mutatedDisplayProfile,
            connectionProfile: vpnConnectionProfile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: logStore
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .failed)
    #expect(outcome.failureCategory == .staleTarget)
    #expect(outcome.submissionAttemptCount == 0)
    #expect(await transport.addCallCount() == 0)
    #expect(logStore.loadAll().isEmpty)
  }

  @Test("Default connectionProfile falls back to profile connection token")
  func defaultConnectionProfileFallsBackToProfileToken() async throws {
    let profile = ServerProfile(
      name: "Primary Only",
      host: "primary.example.local",
      port: 9091,
      engine: .transmission
    )
    let (source, _) = try Self.makeSource(hexChar: "c")
    let config = Self.makeConfig()
    let plan = Self.makePlan(profile: profile, source: source, config: config)
    let transport = Issue613LostReplyTransport()
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: logStore
      )
    )

    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .unknown)
    let record = try #require(logStore.loadAll().first)
    #expect(record.serverConnectionToken == profile.fleetConnectionToken)
  }
}
