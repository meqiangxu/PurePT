import Foundation
import Testing

@testable import PurePTCore

private actor MockEndpointTransport: RPCTransport {
  enum ResponsePlan: Sendable {
    case failure(Error)
    case http(statusCode: Int, headers: [String: String] = [:], body: Data)
  }

  private let handler: @Sendable (URLRequest) async -> ResponsePlan
  private(set) var recordedRequests: [URLRequest] = []

  init(handler: @escaping @Sendable (URLRequest) async -> ResponsePlan) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    recordedRequests.append(request)
    switch await handler(request) {
    case .failure(let error):
      throw error
    case .http(let statusCode, let headers, let body):
      guard let url = request.url,
        let response = HTTPURLResponse(
          url: url,
          statusCode: statusCode,
          httpVersion: "HTTP/1.1",
          headerFields: headers
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (body, response)
    }
  }

  func requests() -> [URLRequest] {
    recordedRequests
  }
}

private func makeTransmissionSessionBody(
  version: String = "4.0.6",
  downloadDir: String = "/downloads",
  dht: Bool = false,
  pex: Bool = false,
  lpd: Bool = false
) -> Data {
  let payload: [String: Any] = [
    "result": "success",
    "arguments": [
      "version": version,
      "rpc-version": 17,
      "download-dir": downloadDir,
      "dht-enabled": dht,
      "pex-enabled": pex,
      "lpd-enabled": lpd,
    ],
  ]
  return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
}

private func makeTransmissionStatsBody(torrentCount: Int = 1) -> Data {
  let payload: [String: Any] = [
    "result": "success",
    "arguments": [
      "activeTorrentCount": torrentCount,
      "pausedTorrentCount": 0,
      "torrentCount": torrentCount,
      "downloadSpeed": 1024,
      "uploadSpeed": 2048,
      "cumulative-stats": [
        "uploadedBytes": 1000,
        "downloadedBytes": 2000,
        "filesAdded": 1,
        "sessionCount": 1,
        "secondsActive": 60,
      ],
      "current-stats": [
        "uploadedBytes": 1000,
        "downloadedBytes": 2000,
        "filesAdded": 1,
        "sessionCount": 1,
        "secondsActive": 60,
      ],
    ],
  ]
  return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
}

private func makeTransmissionTorrentsBody(hashes: [String]) -> Data {
  let torrents: [[String: Any]] = hashes.enumerated().map { index, hash in
    [
      "id": index + 1,
      "hashString": hash,
      "name": "Fixture \(index + 1)",
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 512,
      "uploadRatio": 1.5,
      "uploadedEver": 1536,
      "downloadedEver": 1024,
      "addedDate": 1_700_000_000,
      "doneDate": 1_700_000_100,
      "secondsSeeding": 3600,
      "downloadDir": "/downloads",
      "isPrivate": true,
      "error": 0,
      "errorString": "",
      "labels": [],
      "trackers": [],
      "trackerStats": [],
    ]
  }
  let payload: [String: Any] = [
    "result": "success",
    "arguments": ["torrents": torrents],
  ]
  return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
}

private func makeQBitPreferencesBody(dht: Bool = false, pex: Bool = false, lsd: Bool = false)
  -> Data
{
  let payload: [String: Any] = [
    "dht": dht,
    "pex": pex,
    "lsd": lsd,
    "save_path": "/downloads",
    "listen_port": 51413,
    "dl_limit": 0,
    "up_limit": 0,
    "alt_dl_limit": 102400,
    "alt_up_limit": 102400,
    "queueing_enabled": false,
  ]
  return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
}

private func makeQBitTransferInfoBody() -> Data {
  let payload: [String: Any] = [
    "dl_info_speed": 1024,
    "up_info_speed": 2048,
    "dl_info_data": 5000,
    "up_info_data": 10000,
    "connection_status": "connected",
  ]
  return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
}

private func makeQBitTorrentsBody(hashes: [String]) -> Data {
  let torrents: [[String: Any]] = hashes.enumerated().map { index, hash in
    [
      "hash": hash,
      "name": "QBit Fixture \(index + 1)",
      "size": 2048,
      "total_size": 2048,
      "progress": 1.0,
      "state": "uploading",
      "dlspeed": 0,
      "upspeed": 256,
      "ratio": 1.2,
      "uploaded": 2400,
      "downloaded": 2048,
      "added_on": 1_700_000_000,
      "completion_on": 1_700_000_100,
      "seeding_time": 1800,
      "save_path": "/downloads",
      "content_path": "/downloads/fixture",
      "amount_left": 0,
      "tags": "",
      "category": "",
      "tracker": "",
      "is_private": true,
    ]
  }
  return (try? JSONSerialization.data(withJSONObject: torrents)) ?? Data()
}

private func makeProfileWithAlternatives(
  engine: EngineKind = .transmission,
  useHTTPS: Bool = true,
  username: String = "alice",
  password: String = "super-secret-pass",
  alternatives: [ServerEndpoint]
) -> ServerProfile {
  ServerProfile(
    id: UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID(),
    name: "Home NAS",
    host: "lan.example.local",
    port: engine.defaultPort,
    rpcPath: engine.defaultRPCPath,
    useHTTPS: useHTTPS,
    username: username,
    password: password,
    downloadDirPresets: ["/downloads"],
    fleetMonitoringEnabled: true,
    engine: engine,
    alternativeEndpoints: alternatives
  )
}

private func transmissionResponse(
  for request: URLRequest,
  sessionID: String,
  hashes: [String],
  version: String = "4.0.6",
  downloadDir: String = "/downloads"
) -> MockEndpointTransport.ResponsePlan {
  guard let body = request.httpBody,
    let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
    let method = json["method"] as? String
  else {
    return .http(statusCode: 400, body: Data())
  }
  let headers = ["X-Transmission-Session-Id": sessionID]
  switch method {
  case "session-get":
    return .http(
      statusCode: 200,
      headers: headers,
      body: makeTransmissionSessionBody(version: version, downloadDir: downloadDir)
    )
  case "session-stats":
    return .http(
      statusCode: 200,
      headers: headers,
      body: makeTransmissionStatsBody(torrentCount: hashes.count)
    )
  case "torrent-get":
    return .http(
      statusCode: 200,
      headers: headers,
      body: makeTransmissionTorrentsBody(hashes: hashes)
    )
  default:
    return .http(
      statusCode: 200,
      headers: headers,
      body: Data("{\"result\":\"success\",\"arguments\":{}}".utf8)
    )
  }
}

private func qbitResponse(
  for request: URLRequest,
  cookieValue: String,
  hashes: [String],
  version: String = "v4.6.5"
) -> MockEndpointTransport.ResponsePlan {
  let path = request.url?.path ?? ""
  let headers = ["Set-Cookie": "SID=\(cookieValue); Path=/; HttpOnly"]
  if path.hasSuffix("/auth/login") {
    return .http(statusCode: 200, headers: headers, body: Data("Ok.".utf8))
  }
  if path.hasSuffix("/app/version") {
    return .http(statusCode: 200, body: Data(version.utf8))
  }
  if path.hasSuffix("/app/webapiVersion") {
    return .http(statusCode: 200, body: Data("2.9.3".utf8))
  }
  if path.hasSuffix("/app/preferences") {
    return .http(statusCode: 200, body: makeQBitPreferencesBody())
  }
  if path.hasSuffix("/transfer/info") {
    return .http(statusCode: 200, body: makeQBitTransferInfoBody())
  }
  if path.hasSuffix("/transfer/speedLimitsMode") {
    return .http(statusCode: 200, body: Data("0".utf8))
  }
  if path.hasSuffix("/torrents/info") {
    return .http(statusCode: 200, body: makeQBitTorrentsBody(hashes: hashes))
  }
  return .http(statusCode: 200, body: Data("{}".utf8))
}

@Suite("ServerEndpoint & Failover Tests")
struct ServerEndpointAndFailoverTests {
  @Test("Normalizer handles IPv6, trailing dots, origins, downgrades, and deduplication")
  func normalizerAndDeduplication() {
    let ipv6Display = ServerEndpointNormalizer.canonicalDisplayAddress(host: "fd7a::1", port: 9091)
    #expect(ipv6Display == "[fd7a::1]:9091")

    let originA = ServerEndpointNormalizer.normalizedOrigin(
      useHTTPS: true,
      host: "NAS.Local.",
      port: 9091
    )
    let originB = ServerEndpointNormalizer.normalizedOrigin(
      useHTTPS: true,
      host: "nas.local",
      port: 9091
    )
    #expect(originA == "https://nas.local:9091")
    #expect(originA == originB)

    let httpsEndpoint = ServerEndpoint(
      label: "Primary",
      host: "nas.example.com",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true
    )
    let httpEndpoint = ServerEndpoint(
      label: "Insecure",
      host: "nas.example.com",
      port: 80,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true
    )
    #expect(ServerEndpointNormalizer.isHTTPSDowngrade(from: httpsEndpoint, to: httpEndpoint))
    #expect(!ServerEndpointNormalizer.isHTTPSDowngrade(from: httpEndpoint, to: httpsEndpoint))

    let dupA = ServerEndpoint(label: "VPN 1", host: "100.64.0.10", port: 9091, useHTTPS: true)
    let dupB = ServerEndpoint(label: "VPN 2", host: "100.64.0.10", port: 9091, useHTTPS: true)
    let primaryCopy = ServerEndpoint(
      label: "Primary Dup",
      host: "nas.example.com",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let deduped = ServerEndpointNormalizer.deduplicate(
      [primaryCopy, dupA, dupB],
      engine: .transmission,
      excludingPrimaryKey: httpsEndpoint.normalizedEndpointKey(for: .transmission)
    )
    #expect(deduped.count == 1)
    #expect(deduped.first?.label == "VPN 1")
  }

  @Test("Legacy v2.5 single-address ServerProfile migrates and encodes compactly")
  func legacyProfileMigration() throws {
    let profileID = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()
    let legacyJSON = """
      {
        "id": "\(profileID.uuidString)",
        "name": "Legacy NAS",
        "host": "192.168.1.50",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": false,
        "username": "admin"
      }
      """
    let decoded = try JSONDecoder().decode(ServerProfile.self, from: Data(legacyJSON.utf8))
    #expect(decoded.id == profileID)
    #expect(decoded.alternativeEndpoints.isEmpty)
    #expect(decoded.activeEndpointID == nil)
    #expect(decoded.orderedEndpoints.count == 1)
    #expect(decoded.activeDisplayAddress == "192.168.1.50:9091")

    let reencoded = try JSONEncoder().encode(decoded)
    let dict = try JSONSerialization.jsonObject(with: reencoded) as? [String: Any]
    #expect(dict?["alternativeEndpoints"] == nil)
    #expect(dict?["activeEndpointID"] == nil)
  }

  @Test("Failure classifier stops failover on trust and auth errors")
  func failureClassification() {
    #expect(
      EndpointFailureClassification.classify(
        error: TransmissionRPCError.networkError("Connection timed out"),
        observedURLErrorCode: URLError.timedOut.rawValue
      ) == .transportFailure
    )
    #expect(
      EndpointFailureClassification.classify(
        error: TransmissionRPCError.networkError("Connection refused"),
        observedURLErrorCode: URLError.cannotConnectToHost.rawValue
      ) == .transportFailure
    )
    #expect(
      EndpointFailureClassification.classify(
        error: TransmissionRPCError.networkError("Certificate error"),
        observedURLErrorCode: URLError.serverCertificateUntrusted.rawValue
      ) == .trustError
    )
    #expect(
      EndpointFailureClassification.classify(
        error: TransmissionRPCError.unauthorized
      ) == .authenticationError
    )
    #expect(
      EndpointFailureClassification.classify(
        error: TransmissionRPCError.forbidden
      ) == .authenticationError
    )
    #expect(
      !EndpointFailureClassification.trustError.allowsFailover
    )
    #expect(
      !EndpointFailureClassification.authenticationError.allowsFailover
    )
  }

  @Test(
    "Transmission LAN loss fails over to approved VPN without downgrading HTTPS or leaking cookies")
  func transmissionFailoverAndSecurityBoundaries() async {
    let sharedHash = String(repeating: "a", count: 40)
    let disabledAlt = ServerEndpoint(
      label: "Disabled",
      host: "disabled.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: false,
      allowStoredCredentials: true
    )
    let unapprovedAlt = ServerEndpoint(
      label: "Unapproved",
      host: "unapproved.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: false,
      isEnabled: true
    )
    let downgradeAlt = ServerEndpoint(
      label: "Plain HTTP",
      host: "http.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.42",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: false
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [disabledAlt, unapprovedAlt, downgradeAlt, vpnAlt]
    )
    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    let mockTransport = MockEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == "100.64.0.42" {
        return transmissionResponse(
          for: request,
          sessionID: "vpn-session-1",
          hashes: [sharedHash]
        )
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let sleepBox = SleepRecorder()
    let outcome = await EndpointFailoverCoordinator.attemptFailover(
      profile: profile,
      currentEndpoint: profile.primaryEndpoint,
      baselineIdentity: baseline,
      policy: EndpointFailoverPolicy(backoffSchedule: [0.5, 1.0, 2.0], maxAttemptsPerPass: 4),
      sleepHandler: { delay in
        await sleepBox.record(delay)
      },
      backendFactory: { probeProfile in
        TransmissionRPCClient(profile: probeProfile, transport: mockTransport)
      }
    )

    guard case .switched(let chosen, let session, _, let identity, _, let records) = outcome else {
      Issue.record("Expected failover to switch to VPN endpoint, got \(outcome)")
      return
    }
    #expect(chosen.id == vpnAlt.id)
    #expect(session.isPTSafe)
    #expect(identity.sampleInfoHashes.contains(sharedHash))
    #expect(records.count == 4)

    let recorded = await mockTransport.requests()
    #expect(!recorded.isEmpty)
    // Only the approved HTTPS VPN endpoint should have been contacted.
    for req in recorded {
      #expect(req.url?.host == "100.64.0.42")
      // Credential forwarding was NOT approved for this different origin.
      #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
      // No stale session ID or cookie carried over from primary.
      #expect(req.value(forHTTPHeaderField: "X-Transmission-Session-Id") == nil)
      #expect(req.value(forHTTPHeaderField: "Cookie") == nil)
    }

    let delays = await sleepBox.recordedDelays()
    #expect(delays == [0.5])
  }

  @Test("Certificate rejection stops failover immediately without probing next endpoint")
  func certificateRejectionStopsFailover() async {
    let sharedHash = String(repeating: "b", count: 40)
    let firstAlt = ServerEndpoint(
      label: "VPN Bad Cert",
      host: "100.64.0.10",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let secondAlt = ServerEndpoint(
      label: "Remote",
      host: "remote.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [firstAlt, secondAlt]
    )
    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    let mockTransport = MockEndpointTransport { request in
      if request.url?.host == "100.64.0.10" {
        return .failure(URLError(.serverCertificateUntrusted))
      }
      return transmissionResponse(for: request, sessionID: "remote-1", hashes: [sharedHash])
    }

    let outcome = await EndpointFailoverCoordinator.attemptFailover(
      profile: profile,
      currentEndpoint: profile.primaryEndpoint,
      baselineIdentity: baseline,
      policy: EndpointFailoverPolicy(backoffSchedule: [0]),
      sleepHandler: { _ in },
      backendFactory: { probeProfile in
        TransmissionRPCClient(profile: probeProfile, transport: mockTransport)
      }
    )

    guard case .stopped(let reason, let endpoint, _, _) = outcome else {
      Issue.record("Expected failover to stop on TLS error, got \(outcome)")
      return
    }
    #expect(reason == .trustError)
    #expect(endpoint.id == firstAlt.id)

    let hosts = await mockTransport.requests().compactMap { $0.url?.host }
    #expect(!hosts.contains("remote.example.com"))
  }

  @Test("Wrong server and uncertain identity require user confirmation")
  func wrongServerRequestsConfirmation() async {
    let expectedHash = String(repeating: "c", count: 40)
    let wrongHash = String(repeating: "d", count: 40)
    let alt = ServerEndpoint(
      label: "Wrong Box",
      host: "100.64.0.99",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [alt]
    )
    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [expectedHash]
    )

    let mockTransport = MockEndpointTransport { request in
      transmissionResponse(for: request, sessionID: "wrong-1", hashes: [wrongHash])
    }

    let outcome = await EndpointFailoverCoordinator.attemptFailover(
      profile: profile,
      currentEndpoint: profile.primaryEndpoint,
      baselineIdentity: baseline,
      policy: EndpointFailoverPolicy(backoffSchedule: [0]),
      sleepHandler: { _ in },
      backendFactory: { probeProfile in
        TransmissionRPCClient(profile: probeProfile, transport: mockTransport)
      }
    )

    guard case .needsConfirmation(let request, _) = outcome else {
      Issue.record("Expected confirmation for mismatched server, got \(outcome)")
      return
    }
    #expect(request.candidateEndpoint.id == alt.id)
    #expect(request.overlappingTorrentCount == 0)
  }

  @Test("qBittorrent failover switches cleanly without forwarding SID cookies")
  func qbittorrentFailover() async {
    let sharedHash = String(repeating: "e", count: 40)
    let vpnAlt = ServerEndpoint(
      label: "VPN qB",
      host: "100.64.1.20",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .qbittorrent,
      useHTTPS: true,
      alternatives: [vpnAlt]
    )
    let baseline = ServerIdentitySnapshot(
      engine: .qbittorrent,
      daemonVersion: "v4.6.5",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    let mockTransport = MockEndpointTransport { request in
      if request.url?.host == "100.64.1.20" {
        return qbitResponse(
          for: request,
          cookieValue: "vpn-sid-999",
          hashes: [sharedHash]
        )
      }
      return .failure(URLError(.timedOut))
    }

    let outcome = await EndpointFailoverCoordinator.attemptFailover(
      profile: profile,
      currentEndpoint: profile.primaryEndpoint,
      baselineIdentity: baseline,
      policy: EndpointFailoverPolicy(backoffSchedule: [0]),
      sleepHandler: { _ in },
      backendFactory: { probeProfile in
        QBittorrentBackend(profile: probeProfile, transport: mockTransport)
      }
    )

    guard case .switched(let endpoint, let session, _, _, _, _) = outcome else {
      Issue.record("Expected qBittorrent failover to succeed, got \(outcome)")
      return
    }
    #expect(endpoint.id == vpnAlt.id)
    #expect(session.isPTSafe)
    let requests = await mockTransport.requests()
    #expect(requests.contains { $0.url?.path.hasSuffix("/auth/login") == true })
  }

  @Test("FleetMonitor keeps one server row across LAN-to-VPN failover and recovery")
  func fleetMonitorSingleRowFailoverAndRecovery() async throws {
    let sharedHash = String(repeating: "f", count: 40)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.55",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [vpnAlt]
    )
    let lanUpFlag = BoolSwitch(true)

    let mockTransport = MockEndpointTransport { request in
      let host = request.url?.host ?? ""
      let lanUp = await lanUpFlag.value()
      if host == "lan.example.local" {
        if lanUp {
          return transmissionResponse(for: request, sessionID: "lan-1", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == "100.64.0.55" {
        if !lanUp {
          return transmissionResponse(for: request, sessionID: "vpn-1", hashes: [sharedHash])
        }
        return .failure(URLError(.timedOut))
      }
      return .failure(URLError(.cannotFindHost))
    }

    let monitor = FleetMonitor(
      transport: mockTransport,
      requestTimeout: 3.0,
      sleepHandler: { _ in }
    )
    let selectedID = UUID()
    await monitor.reconcile(profiles: [profile], selectedProfileID: selectedID, isRunning: false)

    // Initial healthy poll on LAN.
    let initialUpdate = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    let initial = try #require(initialUpdate)
    #expect(initial.snapshot.id == profile.id)
    #expect(initial.snapshot.isConnected)
    #expect(initial.snapshot.displayAddress == "lan.example.local:9091")
    #expect(initial.activeEndpoint?.id == profile.primaryEndpoint.id)
    #expect(initial.connectionGeneration > 0)
    #expect(initial.snapshot.connectionGeneration == initial.connectionGeneration)
    let initialBinding = await monitor.activeEndpointBinding(for: profile.id)
    #expect(initialBinding?.endpoint.id == profile.primaryEndpoint.id)
    #expect(initialBinding?.generation == initial.connectionGeneration)

    // Drop LAN -> failover to VPN, keeping the same profile ID (one Fleet row).
    await lanUpFlag.set(false)
    let failedOverUpdate = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    let failedOver = try #require(failedOverUpdate)
    #expect(failedOver.snapshot.id == profile.id)
    #expect(failedOver.snapshot.isConnected)
    #expect(failedOver.snapshot.displayAddress == "100.64.0.55:9091")
    #expect(failedOver.activeEndpoint?.id == vpnAlt.id)
    #expect(failedOver.connectionGeneration > initial.connectionGeneration)
    #expect(failedOver.snapshot.connectionGeneration == failedOver.connectionGeneration)
    let failedOverBinding = await monitor.activeEndpointBinding(for: profile.id)
    #expect(failedOverBinding?.endpoint.id == vpnAlt.id)
    #expect(failedOverBinding?.generation == failedOver.connectionGeneration)
    #expect(await monitor.cachedSnapshots().count == 1)

    // Drop VPN & restore LAN -> recover back to primary.
    await lanUpFlag.set(true)
    let recoveredUpdate = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    let recovered = try #require(recoveredUpdate)
    #expect(recovered.snapshot.id == profile.id)
    #expect(recovered.snapshot.isConnected)
    #expect(recovered.snapshot.displayAddress == "lan.example.local:9091")
    #expect(recovered.activeEndpoint?.id == profile.primaryEndpoint.id)
    #expect(recovered.connectionGeneration > failedOver.connectionGeneration)
    #expect(recovered.snapshot.connectionGeneration == recovered.connectionGeneration)
    #expect(await monitor.cachedSnapshots().count == 1)
  }

  @Test("Backup preserves ordered endpoints, opens v2.5 archives, and resets approvals")
  func backupAndRestoreEndpoints() throws {
    let profileID = UUID(uuidString: "33333333-3333-3333-3333-333333333333") ?? UUID()
    let vpnEndpoint = ServerEndpoint(
      id: UUID(uuidString: "44444444-4444-4444-4444-444444444444") ?? UUID(),
      label: "VPN",
      host: "100.64.0.77",
      port: 9091,
      rpcPath: "/transmission/rpc?passkey=secret123",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let disabledEndpoint = ServerEndpoint(
      id: UUID(uuidString: "55555555-5555-5555-5555-555555555555") ?? UUID(),
      label: "Disabled Remote",
      host: "remote.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: false,
      allowStoredCredentials: true
    )
    let liveProfile = ServerProfile(
      id: profileID,
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret",
      alternativeEndpoints: [vpnEndpoint, disabledEndpoint]
    )

    let backupProfile = BackupServerProfile(from: liveProfile, hadStoredCredential: false)
    #expect(backupProfile.hadStoredCredential)
    #expect(backupProfile.alternativeEndpoints?.count == 2)
    #expect(backupProfile.alternativeEndpoints?[0].rpcPath == "/transmission/rpc")
    #expect(backupProfile.alternativeEndpoints?[0].isApproved == false)
    #expect(backupProfile.alternativeEndpoints?[0].allowStoredCredentials == false)
    #expect(backupProfile.alternativeEndpoints?[1].isEnabled == false)

    // Simulate a crafted archive attempting to sneak pre-approved credentials onto another Mac.
    var crafted = backupProfile
    crafted.alternativeEndpoints?[0].isApproved = true
    crafted.alternativeEndpoints?[0].allowStoredCredentials = true

    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.6.0",
      serverProfiles: [crafted],
      selectedProfileID: profileID,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let emptyLive = LiveSettingsSnapshot(
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: PushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences()
    )
    let preview = SettingsRestorePreview(
      payload: payload,
      liveSnapshot: emptyLive,
      diffItems: [],
      safetyWeakenings: [],
      folderWarnings: [],
      credentialsRequiringReentry: []
    )
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: []
    )
    #expect(plan.finalProfiles.count == 1)
    let restored = plan.finalProfiles[0]
    #expect(restored.activeEndpointID == nil)
    #expect(restored.alternativeEndpoints.count == 2)
    #expect(restored.alternativeEndpoints[0].label == "VPN")
    #expect(restored.alternativeEndpoints[0].isApproved == false)
    #expect(restored.alternativeEndpoints[0].allowStoredCredentials == false)
    #expect(restored.alternativeEndpoints[1].label == "Disabled Remote")
    #expect(restored.alternativeEndpoints[1].isEnabled == false)
    // Profile is held post-restore: zero discovery, failover, or credential forwarding.
    #expect(plan.safetyHoldState.isProfileHeld(restored.id))

    // Verify v2.5 single-address archive JSON decodes cleanly as one endpoint.
    let v25JSON = """
      {
        "id": "\(profileID.uuidString)",
        "name": "Legacy",
        "host": "192.168.1.2",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "rpcPathIsPercentEncoded": false,
        "useHTTPS": false,
        "username": "",
        "downloadDirPresets": [],
        "remotePathMappings": [],
        "fleetMonitoringEnabled": false,
        "engine": "transmission",
        "hadStoredCredential": false
      }
      """
    let v25Backup = try JSONDecoder().decode(BackupServerProfile.self, from: Data(v25JSON.utf8))
    #expect(v25Backup.alternativeEndpoints == nil)
    #expect(v25Backup.toServerProfile(requireEndpointReview: true).alternativeEndpoints.isEmpty)
  }

  @Test("Percent-encoded and literal RPC paths produce distinct canonical keys")
  func percentEncodedKeyDistinction() {
    let literal = ServerEndpoint(
      label: "Literal",
      host: "nas.example.com",
      port: 9091,
      rpcPath: "/proxy%2Ftr/rpc",
      rpcPathIsPercentEncoded: false,
      useHTTPS: true
    )
    let encoded = ServerEndpoint(
      label: "Encoded",
      host: "nas.example.com",
      port: 9091,
      rpcPath: "/proxy%2Ftr/rpc",
      rpcPathIsPercentEncoded: true,
      useHTTPS: true
    )
    #expect(
      literal.normalizedEndpointKey(for: .transmission)
        != encoded.normalizedEndpointKey(for: .transmission)
    )
    #expect(!literal.matchesAddress(of: encoded, engine: .transmission))
  }

  @Test("FleetMonitor enforcePTSafeMode keeps active alternative display address")
  func fleetMonitorEnforcePTSafeKeepsActiveAddress() async {
    let sharedHash = String(repeating: "a", count: 40)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.61",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [vpnAlt]
    )
    let lanUp = BoolSwitch(true)
    let transport = MockEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == "lan.example.local" {
        if await lanUp.value() {
          return transmissionResponse(for: request, sessionID: "lan-safe", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == "100.64.0.61" {
        return transmissionResponse(for: request, sessionID: "vpn-safe", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let monitor = FleetMonitor(
      transport: transport,
      requestTimeout: 3.0,
      sleepHandler: { _ in }
    )
    await monitor.reconcile(profiles: [profile], selectedProfileID: UUID(), isRunning: false)
    _ = await monitor.pollProfileOnce(profile, forceSessionFetch: true)

    await lanUp.set(false)
    let failedOver = await monitor.pollProfileOnce(profile, forceSessionFetch: true)
    #expect(failedOver.displayAddress == "100.64.0.61:9091")

    _ = try? await monitor.enforcePTSafeMode(for: profile)
    let afterEnforce = await monitor.cachedSnapshots()[profile.id]
    #expect(afterEnforce?.displayAddress == "100.64.0.61:9091")
    #expect(afterEnforce?.isPTSafe == true)
  }

  @Test("FleetMonitor applies backoff delay after failover failure")
  func fleetMonitorFailoverAppliesBackoff() async {
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.62",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [vpnAlt]
    )
    let sleepRecorder = SleepRecorder()
    let gate = FleetLoopGate()

    let transport = MockEndpointTransport { _ in
      .failure(URLError(.cannotConnectToHost))
    }
    let monitor = FleetMonitor(
      transport: transport,
      requestTimeout: 2.0,
      sleepHandler: { delay in
        await sleepRecorder.record(delay)
        if delay >= 15.0 {
          await gate.open()
          throw CancellationError()
        }
      }
    )
    await monitor.reconcile(profiles: [profile], selectedProfileID: UUID(), isRunning: true)
    await gate.waitUntilOpen()
    await monitor.stopAll()

    let delays = await sleepRecorder.recordedDelays()
    #expect(delays.contains(where: { $0 >= 15.0 }))
  }

  @Test("FleetMonitor resumes polling loop after confirmPendingEndpointSwitch")
  func fleetMonitorResumesPollingAfterConfirm() async {
    let vpnHash = String(repeating: "b", count: 40)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.63",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = makeProfileWithAlternatives(
      engine: .transmission,
      useHTTPS: true,
      alternatives: [vpnAlt]
    )
    let pendingGate = FleetLoopGate()
    let connectedGate = FleetLoopGate()
    let didConfirm = BoolSwitch(false)

    let transport = MockEndpointTransport { request in
      if request.url?.host == "100.64.0.63" {
        return transmissionResponse(for: request, sessionID: "vpn-confirmed", hashes: [vpnHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let monitor = FleetMonitor(
      transport: transport,
      requestTimeout: 2.0,
      sleepHandler: { delay in
        // Let failover's short backoff pass immediately; park only the loop sleep.
        if delay < 12.0 {
          return
        }
        if await didConfirm.value() {
          throw CancellationError()
        }
        try await Task.sleep(for: .seconds(60))
      }
    )
    await monitor.setOnSnapshotUpdated { snapshot in
      if snapshot.id == profile.id {
        if snapshot.isConnected && snapshot.displayAddress == "100.64.0.63:9091" {
          Task { await connectedGate.open() }
        } else if !snapshot.isConnected && snapshot.lastErrorMessage != nil {
          Task { await pendingGate.open() }
        }
      }
    }

    await monitor.reconcile(profiles: [profile], selectedProfileID: UUID(), isRunning: true)
    await pendingGate.waitUntilOpen()

    let pending = await monitor.pendingEndpointConfirmation(for: profile.id)
    #expect(pending?.candidateEndpoint.id == vpnAlt.id)

    await didConfirm.set(true)
    let update = await monitor.confirmPendingEndpointSwitch(for: profile.id)
    #expect(update != nil)

    await connectedGate.waitUntilOpen()
    let finalSnapshot = await monitor.cachedSnapshots()[profile.id]
    #expect(finalSnapshot?.isConnected == true)
    #expect(finalSnapshot?.displayAddress == "100.64.0.63:9091")
    await monitor.stopAll()
  }

  @Test("attemptFailover rechecks currentProfile after sleep and between RPC calls")
  func attemptFailoverRechecksLiveProfileDuringBackoffAndProbe() async {
    let sharedHash = String(repeating: "f", count: 40)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.95",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let initialProfile = ServerProfile(
      id: UUID(uuidString: "12345678-1234-1234-1234-1234567890ab") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret",
      alternativeEndpoints: [vpnAlt]
    )
    var revokedCreds = vpnAlt
    revokedCreds.allowStoredCredentials = false
    var revokedProfile = initialProfile
    revokedProfile.alternativeEndpoints = [revokedCreds]
    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    // Case A: Revoke credentials while suspended in sleepHandler -> zero transport requests.
    let sleepGateA = CoordinatorBarrier()
    let liveProfileA = LiveProfileBox(initialProfile)
    let transportA = MockEndpointTransport { request in
      transmissionResponse(for: request, sessionID: "vpn-a", hashes: [sharedHash])
    }
    let taskA = Task {
      await EndpointFailoverCoordinator.attemptFailover(
        profile: initialProfile,
        currentEndpoint: initialProfile.primaryEndpoint,
        baselineIdentity: baseline,
        policy: EndpointFailoverPolicy(backoffSchedule: [0.5], maxAttemptsPerPass: 1),
        sleepHandler: { _ in
          await sleepGateA.arriveAndWaitUntilOpen()
        },
        currentProfile: {
          await liveProfileA.get()
        },
        backendFactory: { probeProfile in
          TransmissionRPCClient(profile: probeProfile, transport: transportA)
        }
      )
    }
    await sleepGateA.waitUntilEntered()
    await liveProfileA.set(revokedProfile)
    await sleepGateA.open()
    let outcomeA = await taskA.value
    guard case .cancelled = outcomeA else {
      Issue.record("Expected .cancelled after backoff revocation")
      return
    }
    #expect(await transportA.requests().isEmpty)

    // Case B: Revoke credentials while session-get is in flight -> no follow-up RPCs.
    let sleepGateB = CoordinatorBarrier()
    let transportGateB = CoordinatorBarrier()
    let liveProfileB = LiveProfileBox(initialProfile)
    let transportB = MockEndpointTransport { request in
      await transportGateB.arriveAndWaitUntilOpen()
      return transmissionResponse(for: request, sessionID: "vpn-b", hashes: [sharedHash])
    }
    let taskB = Task {
      await EndpointFailoverCoordinator.attemptFailover(
        profile: initialProfile,
        currentEndpoint: initialProfile.primaryEndpoint,
        baselineIdentity: baseline,
        policy: EndpointFailoverPolicy(backoffSchedule: [0.5], maxAttemptsPerPass: 1),
        sleepHandler: { _ in
          await sleepGateB.arriveAndWaitUntilOpen()
        },
        currentProfile: {
          await liveProfileB.get()
        },
        backendFactory: { probeProfile in
          TransmissionRPCClient(profile: probeProfile, transport: transportB)
        }
      )
    }
    await sleepGateB.waitUntilEntered()
    await sleepGateB.open()
    await transportGateB.waitUntilEntered()
    await liveProfileB.set(revokedProfile)
    await transportGateB.open()
    let outcomeB = await taskB.value
    guard case .cancelled = outcomeB else {
      Issue.record("Expected .cancelled after mid-probe revocation")
      return
    }
    #expect(await transportB.requests().count == 1)

    // Case C: Transmission 409 session-ID retry is blocked when credentials are revoked mid-call.
    let sleepGateC = CoordinatorBarrier()
    let transportGateC = CoordinatorBarrier()
    let sent409 = BoolSwitch(false)
    let liveProfileC = LiveProfileBox(initialProfile)
    let transportC = MockEndpointTransport { request in
      if !(await sent409.value()) {
        await sent409.set(true)
        await transportGateC.arriveAndWaitUntilOpen()
        return .http(
          statusCode: 409,
          headers: ["X-Transmission-Session-Id": "rotated-sid"],
          body: Data()
        )
      }
      return transmissionResponse(for: request, sessionID: "rotated-sid", hashes: [sharedHash])
    }
    let taskC = Task {
      await EndpointFailoverCoordinator.attemptFailover(
        profile: initialProfile,
        currentEndpoint: initialProfile.primaryEndpoint,
        baselineIdentity: baseline,
        policy: EndpointFailoverPolicy(backoffSchedule: [0.5], maxAttemptsPerPass: 1),
        sleepHandler: { _ in
          await sleepGateC.arriveAndWaitUntilOpen()
        },
        currentProfile: {
          await liveProfileC.get()
        },
        backendFactory: { probeProfile in
          TransmissionRPCClient(profile: probeProfile, transport: transportC)
        }
      )
    }
    await sleepGateC.waitUntilEntered()
    await sleepGateC.open()
    await transportGateC.waitUntilEntered()
    await liveProfileC.set(revokedProfile)
    await transportGateC.open()
    let outcomeC = await taskC.value
    guard case .cancelled = outcomeC else {
      Issue.record("Expected .cancelled after 409 handshake revocation")
      return
    }
    #expect(await transportC.requests().count == 1)
  }

  private static func hexHash(prefix: String, index: Int) -> String {
    let suffix = String(format: "%02x", index)
    return String(repeating: prefix, count: 38) + suffix
  }

  @Test("Sparse overlap with contradictory metadata or disjoint hashes is uncertain")
  func sparseOverlapReturnsUncertain() {
    let shared = Self.hexHash(prefix: "0", index: 0)
    let firstDistinct = (1...31).map { Self.hexHash(prefix: "a", index: $0) }
    let secondDistinct = (1...31).map { Self.hexHash(prefix: "b", index: $0) }

    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-primary",
      torrentCount: 32,
      sampleInfoHashes: Set([shared] + firstDistinct)
    )
    let bothDiffer = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.1.0",
      downloadDir: "/downloads-secondary",
      torrentCount: 32,
      sampleInfoHashes: Set([shared] + secondDistinct)
    )
    guard
      case .uncertain(let bothReason) = ServerIdentityVerifier.compare(
        baseline: baseline,
        candidate: bothDiffer
      )
    else {
      Issue.record("Expected .uncertain for 1/32 overlap with differing dir and version")
      return
    }
    #expect(bothReason.contains("1"))
    #expect(bothReason.contains("32"))

    let dirDiffersOnly = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-secondary",
      torrentCount: 32,
      sampleInfoHashes: Set([shared] + secondDistinct)
    )
    guard
      case .uncertain = ServerIdentityVerifier.compare(
        baseline: baseline,
        candidate: dirDiffersOnly
      )
    else {
      Issue.record("Expected .uncertain for 1/32 overlap with differing download directory")
      return
    }

    let versionDiffersOnly = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.1.0",
      downloadDir: "/downloads-primary",
      torrentCount: 32,
      sampleInfoHashes: Set([shared] + secondDistinct)
    )
    guard
      case .uncertain = ServerIdentityVerifier.compare(
        baseline: baseline,
        candidate: versionDiffersOnly
      )
    else {
      Issue.record("Expected .uncertain for 1/32 overlap with differing daemon version")
      return
    }

    let metadataMatchesButDisjoint = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-primary",
      torrentCount: 32,
      sampleInfoHashes: Set([shared] + secondDistinct)
    )
    guard
      case .uncertain = ServerIdentityVerifier.compare(
        baseline: baseline,
        candidate: metadataMatchesButDisjoint
      )
    else {
      Issue.record("Expected .uncertain for 1/32 overlap with 31 disjoint hashes on each side")
      return
    }

    // Small two-torrent daemons sharing one hash with contradictory metadata also need review.
    let smallBaseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-a",
      torrentCount: 2,
      sampleInfoHashes: [shared, Self.hexHash(prefix: "c", index: 1)]
    )
    let smallCandidate = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.1.0",
      downloadDir: "/downloads-b",
      torrentCount: 2,
      sampleInfoHashes: [shared, Self.hexHash(prefix: "d", index: 1)]
    )
    guard
      case .uncertain = ServerIdentityVerifier.compare(
        baseline: smallBaseline,
        candidate: smallCandidate
      )
    else {
      Issue.record("Expected .uncertain for 1/2 overlap with contradictory metadata")
      return
    }

    // Strict 1/32 subset with contradictory metadata also requires confirmation.
    let singleBaseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-a",
      torrentCount: 1,
      sampleInfoHashes: [shared]
    )
    guard
      case .uncertain = ServerIdentityVerifier.compare(
        baseline: singleBaseline,
        candidate: bothDiffer
      )
    else {
      Issue.record("Expected .uncertain for 1/32 subset with contradictory metadata")
      return
    }

    // Disjoint hashes remain .mismatch.
    let disjointCandidate = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-primary",
      torrentCount: 31,
      sampleInfoHashes: Set(secondDistinct)
    )
    guard
      case .mismatch(_, let mismatchOverlap) = ServerIdentityVerifier.compare(
        baseline: baseline,
        candidate: disjointCandidate
      )
    else {
      Issue.record("Expected .mismatch for disjoint torrent sets")
      return
    }
    #expect(mismatchOverlap == 0)
  }

  @Test("Consistent snapshots continue to match automatically across upgrades and growth")
  func consistentSnapshotsMatch() {
    let shared = Self.hexHash(prefix: "0", index: 0)
    let hashes = (1...31).map { Self.hexHash(prefix: "a", index: $0) }
    let fullSet = Set([shared] + hashes)

    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 32,
      sampleInfoHashes: fullSet
    )
    let upgradedSameSet = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.1.0",
      downloadDir: "/srv/downloads",
      torrentCount: 32,
      sampleInfoHashes: fullSet
    )
    #expect(
      ServerIdentityVerifier.compare(baseline: baseline, candidate: upgradedSameSet)
        == .match(overlapCount: 32)
    )

    let churnedSet = Set(
      [shared] + Array(hashes.prefix(27)) + (1...4).map { Self.hexHash(prefix: "e", index: $0) }
    )
    let highOverlapUpgraded = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.1.0",
      downloadDir: "/srv/downloads",
      torrentCount: 32,
      sampleInfoHashes: churnedSet
    )
    #expect(
      ServerIdentityVerifier.compare(baseline: baseline, candidate: highOverlapUpgraded)
        == .match(overlapCount: 28)
    )

    // Same single torrent stays .match across version/path changes.
    let singleBaseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-a",
      torrentCount: 1,
      sampleInfoHashes: [shared]
    )
    let singleUpgraded = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.1.0",
      downloadDir: "/downloads-b",
      torrentCount: 1,
      sampleInfoHashes: [shared]
    )
    #expect(
      ServerIdentityVerifier.compare(baseline: singleBaseline, candidate: singleUpgraded)
        == .match(overlapCount: 1)
    )

    // Same daemon growing from 1 to 32 torrents with consistent metadata stays .match.
    let grownSameMeta = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads-a",
      torrentCount: 32,
      sampleInfoHashes: Set([shared] + hashes)
    )
    #expect(
      ServerIdentityVerifier.compare(baseline: singleBaseline, candidate: grownSameMeta)
        == .match(overlapCount: 1)
    )
  }

  @Test("FleetMonitor emits endpointState across same-host path switch, confirmation, and dismiss")
  func fleetMonitorEmitsEndpointStateAndTracksSameHostPaths() async throws {
    let host = "shared.example.local"
    let pathA = "/rpc-a"
    let pathB = "/rpc-b"
    let hashA = String(repeating: "a", count: 40)
    let hashB = String(repeating: "b", count: 40)
    let pathAUp = BoolSwitch(true)
    let pathBMatchesIdentity = BoolSwitch(true)

    let transport = MockEndpointTransport { request in
      guard request.url?.host == host else {
        return .failure(URLError(.cannotConnectToHost))
      }
      let path = request.url?.path ?? ""
      if path == pathA {
        if await pathAUp.value() {
          return transmissionResponse(for: request, sessionID: "sess-a", hashes: [hashA])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if path == pathB {
        let hashes = await pathBMatchesIdentity.value() ? [hashA] : [hashB]
        return transmissionResponse(for: request, sessionID: "sess-b", hashes: hashes)
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let pathBAlt = ServerEndpoint(
      id: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-000000000002") ?? UUID(),
      label: "Path B",
      host: host,
      port: 9091,
      rpcPath: pathB,
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-000000000001") ?? UUID(),
      name: "Shared Host",
      host: host,
      port: 9091,
      rpcPath: pathA,
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [pathBAlt]
    )
    let selectedID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-000000000009") ?? UUID()
    let recorder = FleetUpdateRecorder()

    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.setOnSnapshotUpdate { update in
      Task { await recorder.append(update) }
    }
    await monitor.reconcile(
      profiles: [profile],
      selectedProfileID: selectedID,
      isRunning: false
    )

    // Baseline poll on /rpc-a.
    let baseline = try #require(
      await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    )
    #expect(baseline.activeEndpoint?.id == profile.primaryEndpoint.id)
    #expect(baseline.activeEndpoint?.rpcPath == pathA)
    #expect(baseline.endpointState?.pendingConfirmation == nil)

    // Fail /rpc-a -> automatic failover to /rpc-b (same host:port, different path).
    await pathAUp.set(false)
    let switched = try #require(
      await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    )
    #expect(switched.activeEndpoint?.id == pathBAlt.id)
    #expect(switched.activeEndpoint?.rpcPath == pathB)
    #expect(switched.snapshot.displayAddress == pathBAlt.displayAddress)
    #expect(switched.endpointState?.records[pathBAlt.id]?.succeeded == true)
    #expect(switched.endpointState?.pendingConfirmation == nil)

    // Reset back to /rpc-a baseline, then fail /rpc-a with mismatched /rpc-b identity.
    await pathAUp.set(true)
    await pathBMatchesIdentity.set(false)
    await monitor.reconcile(
      profiles: [profile],
      selectedProfileID: selectedID,
      isRunning: false,
      resetProfileIDs: [profile.id]
    )
    _ = try #require(await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true))
    await pathAUp.set(false)
    let confirmUpdate = try #require(
      await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    )
    #expect(confirmUpdate.activeEndpoint?.id == profile.primaryEndpoint.id)
    let pending = try #require(confirmUpdate.endpointState?.pendingConfirmation)
    #expect(pending.candidateEndpoint.id == pathBAlt.id)
    #expect(confirmUpdate.endpointState?.records[pathBAlt.id] != nil)

    // Stale confirmationID must neither dismiss nor confirm the live pending request.
    let staleID = UUID()
    await monitor.dismissPendingEndpointSwitch(for: profile.id, confirmationID: staleID)
    #expect(await monitor.pendingEndpointConfirmation(for: profile.id)?.id == pending.id)
    #expect(
      await monitor.confirmPendingEndpointSwitch(for: profile.id, confirmationID: staleID) == nil
    )
    #expect(await monitor.pendingEndpointConfirmation(for: profile.id)?.id == pending.id)

    // Dismissing with the matching ID emits a newer update with pendingConfirmation cleared.
    await monitor.dismissPendingEndpointSwitch(for: profile.id, confirmationID: pending.id)
    let afterDismiss = try #require(await monitor.cachedSnapshotUpdates()[profile.id])
    #expect(afterDismiss.sequence > confirmUpdate.sequence)
    #expect(afterDismiss.endpointState?.pendingConfirmation == nil)
    #expect(await monitor.pendingEndpointConfirmation(for: profile.id) == nil)
    await monitor.stopAll()
  }
}

private actor FleetUpdateRecorder {
  private var updates: [FleetSnapshotUpdate] = []

  func append(_ update: FleetSnapshotUpdate) {
    updates.append(update)
  }

  func all() -> [FleetSnapshotUpdate] {
    updates
  }
}

private actor LiveProfileBox {
  private var profile: ServerProfile

  init(_ initial: ServerProfile) {
    self.profile = initial
  }

  func get() -> ServerProfile {
    profile
  }

  func set(_ next: ServerProfile) {
    profile = next
  }
}

private actor CoordinatorBarrier {
  private var entered = false
  private var isOpen = false
  private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var openWaiters: [CheckedContinuation<Void, Never>] = []

  func arriveAndWaitUntilOpen() async {
    entered = true
    let waiters = enteredWaiters
    enteredWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    if isOpen { return }
    await withCheckedContinuation { continuation in
      openWaiters.append(continuation)
    }
  }

  func waitUntilEntered() async {
    if entered { return }
    await withCheckedContinuation { continuation in
      enteredWaiters.append(continuation)
    }
  }

  func open() {
    isOpen = true
    let waiters = openWaiters
    openWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private actor FleetLoopGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func waitUntilOpen() async {
    if isOpen { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func open() {
    isOpen = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }
}

private actor SleepRecorder {
  private var delays: [TimeInterval] = []

  func record(_ delay: TimeInterval) {
    delays.append(delay)
  }

  func recordedDelays() -> [TimeInterval] {
    delays
  }
}

private actor BoolSwitch {
  private var current: Bool

  init(_ initial: Bool) {
    self.current = initial
  }

  func value() -> Bool {
    current
  }

  func set(_ next: Bool) {
    current = next
  }
}
