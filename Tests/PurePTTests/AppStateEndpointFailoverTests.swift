import Foundation
import Observation
import Testing

@testable import PurePT
@testable import PurePTCore

private actor MockAppEndpointTransport: RPCTransport {
  enum Step: Sendable {
    case failure(Error)
    case http(statusCode: Int, headers: [String: String] = [:], body: Data)
  }

  private let handler: @Sendable (URLRequest) async -> Step
  private var addAttempts = 0
  private var hostsHit: [String] = []
  private var methodsHit: [(host: String, method: String)] = []
  private var authHostsHit: [String] = []

  init(handler: @escaping @Sendable (URLRequest) async -> Step) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let host = request.url?.host ?? ""
    if let urlHost = request.url?.host {
      hostsHit.append(urlHost)
    }
    if let auth = request.value(forHTTPHeaderField: "Authorization"), !auth.isEmpty {
      authHostsHit.append(host)
    }
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let method = json["method"] as? String
    {
      methodsHit.append((host: host, method: method))
      if method == "torrent-add" {
        addAttempts += 1
      }
    }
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

  func recordedAddAttempts() -> Int {
    addAttempts
  }

  func recordedHosts() -> [String] {
    hostsHit
  }

  func recordedMethods(for host: String) -> [String] {
    methodsHit.filter { $0.host == host }.map(\.method)
  }

  func recordedAuthenticatedHosts() -> [String] {
    authHostsHit
  }

  func resetRecords() {
    addAttempts = 0
    hostsHit.removeAll()
    methodsHit.removeAll()
    authHostsHit.removeAll()
  }
}

private func appSessionJSON(
  version: String = "4.0.6",
  downloadDir: String = "/downloads",
  safe: Bool = true
) -> Data {
  let obj: [String: Any] = [
    "result": "success",
    "arguments": [
      "version": version,
      "rpc-version": 17,
      "download-dir": downloadDir,
      "dht-enabled": !safe,
      "pex-enabled": !safe,
      "lpd-enabled": !safe,
    ],
  ]
  return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

private func appStatsJSON(torrentCount: Int = 1) -> Data {
  let obj: [String: Any] = [
    "result": "success",
    "arguments": [
      "activeTorrentCount": torrentCount,
      "pausedTorrentCount": 0,
      "torrentCount": torrentCount,
      "downloadSpeed": 500,
      "uploadSpeed": 1000,
      "cumulative-stats": [
        "uploadedBytes": 4096,
        "downloadedBytes": 2048,
        "filesAdded": 1,
        "sessionCount": 1,
        "secondsActive": 120,
      ],
      "current-stats": [
        "uploadedBytes": 4096,
        "downloadedBytes": 2048,
        "filesAdded": 1,
        "sessionCount": 1,
        "secondsActive": 120,
      ],
    ],
  ]
  return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

private func appTorrentsJSON(hashes: [String]) -> Data {
  let items: [[String: Any]] = hashes.enumerated().map { index, hash in
    [
      "id": index + 1,
      "hashString": hash,
      "name": "Item \(index + 1)",
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 100,
      "uploadRatio": 2.0,
      "uploadedEver": 2048,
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
  let obj: [String: Any] = ["result": "success", "arguments": ["torrents": items]]
  return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

private func appTransmissionStep(
  for request: URLRequest,
  sessionID: String,
  hashes: [String],
  version: String = "4.0.6",
  downloadDir: String = "/downloads",
  safe: Bool = true
) -> MockAppEndpointTransport.Step {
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
      body: appSessionJSON(version: version, downloadDir: downloadDir, safe: safe)
    )
  case "session-stats":
    return .http(statusCode: 200, headers: headers, body: appStatsJSON(torrentCount: hashes.count))
  case "torrent-get":
    return .http(statusCode: 200, headers: headers, body: appTorrentsJSON(hashes: hashes))
  default:
    return .http(
      statusCode: 200,
      headers: headers,
      body: Data("{\"result\":\"success\",\"arguments\":{}}".utf8)
    )
  }
}

@MainActor
@Suite("AppState Endpoint Failover Tests", .serialized)
struct AppStateEndpointFailoverTests {
  @Test("Endpoint CRUD normalizes, deduplicates, reorders, disables, and reverts on removal")
  func endpointCRUD() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-crud")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(userDefaults: defaults, autoStartPolling: false)
    let profileID = appState.selectedProfileID

    let vpn = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.10",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      allowStoredCredentials: true
    )
    #expect(appState.addAlternativeEndpoint(vpn, for: profileID))
    // New endpoints always start unapproved with credential forwarding disabled.
    #expect(appState.selectedProfile.alternativeEndpoints.first?.isApproved == false)
    #expect(appState.selectedProfile.alternativeEndpoints.first?.allowStoredCredentials == false)

    // Duplicate is rejected.
    #expect(!appState.addAlternativeEndpoint(vpn, for: profileID))

    let remote = ServerEndpoint(
      label: "Remote",
      host: "remote.example.com",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    #expect(appState.addAlternativeEndpoint(remote, for: profileID))
    let firstID = appState.selectedProfile.alternativeEndpoints[0].id
    let secondID = appState.selectedProfile.alternativeEndpoints[1].id

    appState.moveAlternativeEndpoint(id: secondID, moveUp: true, for: profileID)
    #expect(appState.selectedProfile.alternativeEndpoints[0].id == secondID)

    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: true,
      endpointID: firstID,
      for: profileID
    )
    #expect(appState.selectedProfile.alternativeEndpoints[1].isApproved)
    #expect(appState.selectedProfile.alternativeEndpoints[1].allowStoredCredentials)

    appState.setAlternativeEndpointEnabled(false, endpointID: firstID, for: profileID)
    #expect(!appState.selectedProfile.alternativeEndpoints[1].isEnabled)

    appState.removeAlternativeEndpoint(id: firstID, for: profileID)
    #expect(appState.selectedProfile.alternativeEndpoints.count == 1)
  }

  @Test("Active server failover keeps one identity, history series, and does not replay lost add")
  func activeFailoverAndNoWriteReplay() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-failover")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "a", count: 40)
    let lanUp = AppBoolState(true)
    let dropAddReply = AppBoolState(false)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "torrent-add",
        await dropAddReply.get()
      {
        return .failure(URLError(.networkConnectionLost))
      }
      if host == "lan.example.local" {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == "100.64.0.20" {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.20",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    // Step 1: Connect cleanly on LAN and record baseline identity + history.
    let initialOK = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(initialOK)
    #expect(appState.selectedProfile.activeDisplayAddress == "lan.example.local:9091")
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [sharedHash])
    let historyCountBefore = appState.transferHistory.hourlySnapshots.count
    #expect(historyCountBefore >= 1)

    // Step 2: Simulate an ambiguous addTorrent whose reply is lost -> MUST NOT auto-replay.
    await dropAddReply.set(true)
    do {
      _ = try await appState.addTorrent(
        filenameOrMagnet: "magnet:?xt=urn:btih:\(sharedHash)",
        downloadDir: nil,
        paused: true
      )
      Issue.record("Expected lost-reply addTorrent to throw")
    } catch {
      // Expected failure; verify exactly ONE attempt was dispatched (no auto-replay).
    }
    #expect(await transport.recordedAddAttempts() == 1)
    await dropAddReply.set(false)

    // Step 3: Drop LAN -> failover switches active endpoint to VPN under same profile ID.
    await lanUp.set(false)
    let afterDrop = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: false
    )
    #expect(!afterDrop)
    #expect(appState.selectedProfileID == profile.id)
    #expect(appState.selectedProfile.activeEndpointID == vpnAlt.id)
    #expect(appState.selectedProfile.activeDisplayAddress == "100.64.0.20:9091")
    #expect(appState.transferHistory.hourlySnapshots.count >= historyCountBefore)
    #expect(await transport.recordedAddAttempts() == 1)

    // Ensure profile switch task completes and re-establishes binding on VPN.
    await appState.profileSwitchTask?.value
    #expect(appState.connectionState.isConnected)
    #expect(appState.activeServerTelemetry.id == profile.id)
    #expect(appState.activeServerTelemetry.displayAddress == "100.64.0.20:9091")
  }

  @Test("Certificate rejection on active server stops failover immediately")
  func activeServerCertErrorStopsFailover() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-cert-stop")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = MockAppEndpointTransport { request in
      if request.url?.host == "lan.example.local" {
        return .failure(URLError(.serverCertificateUntrusted))
      }
      return appTransmissionStep(for: request, sessionID: "vpn", hashes: [])
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.30",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    _ = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )

    #expect(appState.selectedProfile.activeEndpointID == nil)
    let hosts = await transport.recordedHosts()
    #expect(!hosts.contains("100.64.0.30"))
    #expect(!appState.connectionState.isConnected)
  }

  @Test("Updating primary host resets active endpoint and revokes alternative approvals")
  func primaryHostChangeRequiresReview() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-host-change")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(userDefaults: defaults, autoStartPolling: false)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.40",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    var profile = ServerProfile(
      id: UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc") ?? UUID(),
      name: "NAS",
      host: "old.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    profile.host = "new.example.local"
    _ = appState.updateProfile(profile)

    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(appState.selectedProfile.alternativeEndpoints.first?.isApproved == false)
    #expect(appState.selectedProfile.alternativeEndpoints.first?.allowStoredCredentials == false)
  }

  @Test("Wrong server raises pending confirmation until user explicitly confirms")
  func wrongServerConfirmationFlow() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-wrong-server")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let expectedHash = String(repeating: "1", count: 40)
    let wrongHash = String(repeating: "2", count: 40)
    let lanUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == "lan.example.local" {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan", hashes: [expectedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == "100.64.0.88" {
        return appTransmissionStep(for: request, sessionID: "other", hashes: [wrongHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let alt = ServerEndpoint(
      label: "Uncertain VPN",
      host: "100.64.0.88",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "dddddddd-dddd-dddd-dddd-dddddddddddd") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [alt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let ok = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(ok)

    await lanUp.set(false)
    _ = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: false
    )

    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(appState.pendingEndpointConfirmation(for: profile.id)?.candidateEndpoint.id == alt.id)

    appState.confirmPendingEndpointSwitch(for: profile.id)
    await appState.profileSwitchTask?.value
    #expect(appState.selectedProfile.activeEndpointID == alt.id)
    #expect(appState.pendingEndpointConfirmation(for: profile.id) == nil)
    #expect(appState.connectionState.isConnected)
  }

  @Test("Delayed response from superseded epoch is discarded after endpoint switch")
  func delayedResponseDiscardedAfterSwitch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-delayed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hashA = String(repeating: "7", count: 40)
    let gate = AppGate()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == "lan.example.local" {
        await gate.waitUntilOpen()
        return appTransmissionStep(for: request, sessionID: "stale-lan", hashes: [hashA])
      }
      return appTransmissionStep(for: request, sessionID: "fresh-vpn", hashes: [hashA])
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.77",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let staleRefreshTask = Task { @MainActor in
      await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: false
      )
    }

    // Switch endpoint before the delayed LAN response arrives.
    var updated = profile
    updated.activeEndpointID = vpnAlt.id
    appState.profiles = [updated]
    appState.switchSelectedProfileEndpoint(to: vpnAlt, verifiedIdentity: nil)
    await appState.profileSwitchTask?.value

    // Now release the delayed LAN response.
    await gate.open()
    let staleAccepted = await staleRefreshTask.value

    #expect(!staleAccepted)
    #expect(appState.selectedProfile.activeEndpointID == vpnAlt.id)
    #expect(appState.activeServerTelemetry.displayAddress == "100.64.0.77:9091")
  }

  @Test("Renaming profile while failed over keeps active alternative endpoint binding")
  func renameWhileFailedOverPreservesActiveEndpoint() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-rename")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "3", count: 40)
    let transport = MockAppEndpointTransport { request in
      if request.url?.host == "100.64.0.71" {
        return appTransmissionStep(for: request, sessionID: "vpn-rename", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.71",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f1111111-1111-1111-1111-111111111111") ?? UUID(),
      name: "Original",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.switchSelectedProfileEndpoint(to: vpnAlt, verifiedIdentity: nil)
    await appState.profileSwitchTask?.value

    var renamed = appState.selectedProfile
    renamed.name = "Renamed NAS"
    _ = appState.updateProfile(renamed)
    await appState.profileMetadataSyncTask?.value

    let clientSnapshot = await appState.client.profileSnapshot
    #expect(clientSnapshot.profile.host == "100.64.0.71")
    #expect(clientSnapshot.profile.name == "Renamed NAS")
  }

  @Test("Revoking allowStoredCredentials on active alternative rebuilds client without password")
  func revokeCredentialsRebuildsActiveClient() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-revoke-creds")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "4", count: 40)
    let transport = MockAppEndpointTransport { request in
      appTransmissionStep(for: request, sessionID: "vpn-cred", hashes: [sharedHash])
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.72",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f2222222-2222-2222-2222-222222222222") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret",
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.switchSelectedProfileEndpoint(to: vpnAlt, verifiedIdentity: nil)
    await appState.profileSwitchTask?.value

    let beforeRevoke = await appState.client.profileSnapshot
    #expect(beforeRevoke.profile.password == "secret")

    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: false,
      endpointID: vpnAlt.id,
      for: profile.id
    )
    await appState.profileSwitchTask?.value

    let afterRevoke = await appState.client.profileSnapshot
    #expect(afterRevoke.profile.host == "100.64.0.72")
    #expect(afterRevoke.profile.password.isEmpty)
    #expect(afterRevoke.profile.username.isEmpty)
  }

  @Test("Manual retry probes current primary endpoint first when healthy")
  func manualRetryProbesPrimaryFirst() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-retry-primary")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "5", count: 40)
    let transport = MockAppEndpointTransport { request in
      appTransmissionStep(for: request, sessionID: "lan-ok", hashes: [sharedHash])
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.73",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f3333333-3333-3333-3333-333333333333") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    await appState.retryEndpointConnection(for: profile.id)
    await appState.profileSwitchTask?.value

    let hosts = await transport.recordedHosts()
    #expect(hosts.first == "lan.example.local")
    #expect(!hosts.contains("100.64.0.73"))
    #expect(appState.selectedProfile.activeEndpointID == nil)
  }

  @Test("Manual retry with nil baseline connects directly to primary without confirmation")
  func manualRetryWithNilBaselineConnectsDirectly() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-retry-nil-baseline"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "8", count: 40)
    let transport = MockAppEndpointTransport { request in
      appTransmissionStep(for: request, sessionID: "lan-direct", hashes: [sharedHash])
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.79",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f6666666-6666-6666-6666-666666666666") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    #expect(appState.serverIdentitiesByProfileID[profile.id] == nil)

    await appState.retryEndpointConnection(for: profile.id)

    #expect(appState.connectionState.isConnected)
    #expect(appState.pendingEndpointConfirmation(for: profile.id) == nil)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [sharedHash])
    let hosts = await transport.recordedHosts()
    #expect(!hosts.contains("100.64.0.79"))
  }

  @Test("Held profile blocks confirmPendingEndpointSwitch and removal stays paused")
  func heldProfileBlocksSwitchAndStaysPaused() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-held")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(userDefaults: defaults, autoStartPolling: false)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.74",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f4444444-4444-4444-4444-444444444444") ?? UUID(),
      name: "Restored NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [profile.id])
    appState.pendingEndpointConfirmations[profile.id] = ServerEndpointSwitchConfirmationRequest(
      profileID: profile.id,
      fromEndpoint: profile.primaryEndpoint,
      candidateEndpoint: vpnAlt,
      reason: "Review required",
      candidateVersion: "4.0.6",
      candidateTorrentCount: 1,
      baselineTorrentCount: 1,
      overlappingTorrentCount: 0,
      isPTSafe: true,
      candidateIdentity: ServerIdentitySnapshot(
        engine: .transmission,
        daemonVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        sampleInfoHashes: []
      )
    )

    appState.confirmPendingEndpointSwitch(for: profile.id)
    #expect(appState.pendingEndpointConfirmation(for: profile.id) != nil)
    #expect(!appState.connectionState.isConnected)

    appState.removeAlternativeEndpoint(id: vpnAlt.id, for: profile.id)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(!appState.connectionState.isConnected)
  }

  @Test("Repeated failed polls suppress duplicate failover while confirmation is pending")
  func pendingConfirmationSuppressesFlapping() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "endpoint-pending-flap")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let expectedHash = String(repeating: "6", count: 40)
    let wrongHash = String(repeating: "9", count: 40)
    let lanUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == "lan.example.local" {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan", hashes: [expectedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      return appTransmissionStep(for: request, sessionID: "other", hashes: [wrongHash])
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let alt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.75",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f5555555-5555-5555-5555-555555555555") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [alt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    #expect(
      await appState.performRefresh(forceSessionFetch: true, forceFullSync: true, isManual: true))
    await lanUp.set(false)
    _ = await appState.performRefresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    let firstRequestID = appState.pendingEndpointConfirmation(for: profile.id)?.id
    #expect(firstRequestID != nil)

    let hitsAfterFirst = await transport.recordedHosts().filter { $0 == "100.64.0.75" }.count
    _ = await appState.performRefresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    let hitsAfterSecond = await transport.recordedHosts().filter { $0 == "100.64.0.75" }.count
    #expect(hitsAfterSecond == hitsAfterFirst)
    #expect(appState.pendingEndpointConfirmation(for: profile.id)?.id == firstRequestID)
  }

  @Test(
    "Recovery of selected endpoint clears pending confirmation and allows probing on next failure"
  )
  func recoveryClearsPendingConfirmationAndReprobesOnNextFailure() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-pending-recovery"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let expectedHash = String(repeating: "a", count: 40)
    let wrongHash = String(repeating: "b", count: 40)
    let lanUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == "lan.example.local" {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan", hashes: [expectedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == "100.64.0.76" {
        return appTransmissionStep(for: request, sessionID: "other", hashes: [wrongHash])
      }
      return .failure(URLError(.cannotFindHost))
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let alt = ServerEndpoint(
      label: "Uncertain VPN",
      host: "100.64.0.76",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "54000000-0000-0000-0000-000000000001") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [alt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    // Baseline connect on LAN.
    #expect(
      await appState.performRefresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    )

    // Failure -> pending confirmation on uncertain VPN.
    await lanUp.set(false)
    #expect(
      !(await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: false
      ))
    )
    let firstRequestID = try #require(appState.pendingEndpointConfirmation(for: profile.id)?.id)
    let hitsAfterFirstFailure = await transport.recordedHosts().filter { $0 == "100.64.0.76" }.count
    #expect(hitsAfterFirstFailure > 0)

    // Repeated failure without recovery still suppresses duplicate probing and keeps first prompt.
    #expect(
      !(await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: false
      ))
    )
    let hitsAfterRepeatedFailure =
      await transport.recordedHosts().filter { $0 == "100.64.0.76" }.count
    #expect(hitsAfterRepeatedFailure == hitsAfterFirstFailure)
    #expect(appState.pendingEndpointConfirmation(for: profile.id)?.id == firstRequestID)

    // Normal refresh succeeds on LAN -> obsolete pending confirmation expires.
    await lanUp.set(true)
    #expect(
      await appState.performRefresh(
        forceSessionFetch: false,
        forceFullSync: false,
        isManual: false
      )
    )
    #expect(appState.connectionState.isConnected)
    #expect(appState.pendingEndpointConfirmation(for: profile.id) == nil)

    // Subsequent failure attempts a new probe and issues a fresh confirmation request.
    await lanUp.set(false)
    #expect(
      !(await appState.performRefresh(
        forceSessionFetch: false,
        forceFullSync: false,
        isManual: false
      ))
    )
    let hitsAfterSecondFailure =
      await transport.recordedHosts().filter { $0 == "100.64.0.76" }.count
    #expect(hitsAfterSecondFailure > hitsAfterFirstFailure)
    let secondRequestID = try #require(appState.pendingEndpointConfirmation(for: profile.id)?.id)
    #expect(secondRequestID != firstRequestID)
  }

  @Test(
    "Superseded recovery refresh does not clear newer, post-epoch, or other-profile confirmations"
  )
  func staleRecoveryDoesNotClearNewerOrOtherProfileConfirmation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-pending-stale-recovery"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let expectedHash = String(repeating: "c", count: 40)
    let secondHash = String(repeating: "d", count: 40)
    let useSecondHash = AppBoolState(false)
    let transport = MockAppEndpointTransport { request in
      if request.url?.host == "lan.example.local" {
        let hash = await useSecondHash.get() ? secondHash : expectedHash
        return appTransmissionStep(for: request, sessionID: "lan", hashes: [hash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.identitySampleBuildHookForTesting = nil }

    let altA = ServerEndpoint(
      label: "VPN A",
      host: "100.64.0.61",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "54000000-0000-0000-0000-000000000002") ?? UUID(),
      name: "NAS A",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [altA]
    )
    let altB = ServerEndpoint(
      label: "VPN B",
      host: "100.64.0.62",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "54000000-0000-0000-0000-000000000003") ?? UUID(),
      name: "NAS B",
      host: "other.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [altB]
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileA.id

    func makeRequest(
      for profile: ServerProfile,
      candidate: ServerEndpoint
    ) -> ServerEndpointSwitchConfirmationRequest {
      ServerEndpointSwitchConfirmationRequest(
        profileID: profile.id,
        fromEndpoint: profile.primaryEndpoint,
        candidateEndpoint: candidate,
        reason: "Review required",
        candidateVersion: "4.0.6",
        candidateTorrentCount: 1,
        baselineTorrentCount: 1,
        overlappingTorrentCount: 0,
        isPTSafe: true,
        candidateIdentity: ServerIdentitySnapshot(
          engine: .transmission,
          daemonVersion: "4.0.6",
          downloadDir: "/downloads",
          torrentCount: 1,
          sampleInfoHashes: []
        )
      )
    }

    let c1 = makeRequest(for: profileA, candidate: altA)
    let c2 = makeRequest(for: profileA, candidate: altA)
    let otherConfirmation = makeRequest(for: profileB, candidate: altB)
    appState.pendingEndpointConfirmations[profileA.id] = c1
    appState.pendingEndpointConfirmations[profileB.id] = otherConfirmation

    // Scenario 1: A newer confirmation replaces c1 while recovery refresh is awaiting identity.
    let replaceBarrier = AppBarrier()
    appState.identitySampleBuildHookForTesting = {
      await replaceBarrier.arriveAndWaitUntilOpen()
    }
    let replacedRefreshTask = Task { @MainActor in
      await appState.performRefresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    }
    try await replaceBarrier.waitUntilEntered(timeout: .seconds(30))
    appState.pendingEndpointConfirmations[profileA.id] = c2
    await replaceBarrier.open()
    #expect(await replacedRefreshTask.value)
    #expect(appState.pendingEndpointConfirmation(for: profileA.id)?.id == c2.id)
    #expect(appState.pendingEndpointConfirmation(for: profileB.id)?.id == otherConfirmation.id)

    // Scenario 2: Connection epoch advances while recovery refresh is awaiting identity.
    // Change the returned hash so identity sampling misses cache and enters epochBarrier.
    await useSecondHash.set(true)
    let epochBarrier = AppBarrier()
    appState.identitySampleBuildHookForTesting = {
      await epochBarrier.arriveAndWaitUntilOpen()
    }
    let staleEpochTask = Task { @MainActor in
      await appState.performRefresh(forceSessionFetch: true, forceFullSync: true, isManual: false)
    }
    try await epochBarrier.waitUntilEntered(timeout: .seconds(30))
    _ = appState.rpcExecutor.advanceConnectionEpoch()
    await epochBarrier.open()
    #expect(!(await staleEpochTask.value))
    #expect(appState.pendingEndpointConfirmation(for: profileA.id)?.id == c2.id)
    #expect(appState.pendingEndpointConfirmation(for: profileB.id)?.id == otherConfirmation.id)
  }

  @Test(
    "Revoking credentials, disabling, removing, or ABA toggling during backoff cancels failover"
  )
  func revokePermissionsDuringBackoffCancelsFailover() async throws {
    enum RevocationAction: CaseIterable {
      case revokeCredentials
      case disable
      case remove
      case revokeApproval
      case abaToggleCredentials
    }

    for action in RevocationAction.allCases {
      let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
        scope: "endpoint-backoff-revoke-\(action)"
      )
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let sharedHash = String(repeating: "a", count: 40)
      let vpnHost = "100.64.0.91"
      let sleepGate = AppBarrier()

      let transport = MockAppEndpointTransport { request in
        if request.url?.host == vpnHost {
          return appTransmissionStep(for: request, sessionID: "vpn", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }

      let appState = AppState(
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false
      )
      appState.endpointFailoverSleepHandler = { _ in
        await sleepGate.arriveAndWaitUntilOpen()
      }

      let vpnAlt = ServerEndpoint(
        label: "VPN",
        host: vpnHost,
        port: 9091,
        rpcPath: "/transmission/rpc",
        useHTTPS: true,
        isApproved: true,
        isEnabled: true,
        allowStoredCredentials: true
      )
      let profile = ServerProfile(
        id: UUID(uuidString: "f7777777-7777-7777-7777-777777777777") ?? UUID(),
        name: "NAS",
        host: "lan.example.local",
        port: 9091,
        rpcPath: "/transmission/rpc",
        useHTTPS: true,
        username: "alice",
        password: "secret-password",
        alternativeEndpoints: [vpnAlt]
      )
      appState.profiles = [profile]
      appState.selectedProfileID = profile.id
      appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
        engine: .transmission,
        daemonVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        sampleInfoHashes: [sharedHash]
      )
      let initialEpoch = appState.connectionEpoch
      let initialRefreshGen = appState.refreshGeneration

      let failoverTask = Task { @MainActor in
        await appState.runActiveServerFailover(
          from: profile,
          currentEndpoint: profile.primaryEndpoint,
          epoch: initialEpoch,
          refreshGen: initialRefreshGen
        )
      }

      await sleepGate.waitUntilEntered()
      switch action {
      case .revokeCredentials:
        appState.setAlternativeEndpointApproval(
          true,
          allowStoredCredentials: false,
          endpointID: vpnAlt.id,
          for: profile.id
        )
      case .disable:
        appState.setAlternativeEndpointEnabled(false, endpointID: vpnAlt.id, for: profile.id)
      case .remove:
        appState.removeAlternativeEndpoint(id: vpnAlt.id, for: profile.id)
      case .revokeApproval:
        appState.setAlternativeEndpointApproval(
          false,
          allowStoredCredentials: false,
          endpointID: vpnAlt.id,
          for: profile.id
        )
      case .abaToggleCredentials:
        appState.setAlternativeEndpointApproval(
          true,
          allowStoredCredentials: false,
          endpointID: vpnAlt.id,
          for: profile.id
        )
        appState.setAlternativeEndpointApproval(
          true,
          allowStoredCredentials: true,
          endpointID: vpnAlt.id,
          for: profile.id
        )
      }
      // Inactive candidate edits must not advance connectionEpoch or refreshGeneration.
      #expect(appState.connectionEpoch == initialEpoch)
      #expect(appState.refreshGeneration == initialRefreshGen)

      await sleepGate.open()
      let outcome = await failoverTask.value

      #expect(outcome == .cancelled)
      #expect(appState.selectedProfile.activeEndpointID == nil)
      #expect(!appState.connectionState.isConnected)
      #expect(await transport.recordedHosts().isEmpty)
      #expect(await transport.recordedAuthenticatedHosts().isEmpty)
      #expect(appState.endpointRecords(for: profile.id)[vpnAlt.id] == nil)
    }
  }

  @Test("Revoking credentials or removing endpoint during delayed probe stops follow-up requests")
  func revokeDuringDelayedProbeDiscardsResult() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-delayed-probe-revoke"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "b", count: 40)
    let vpnHost = "100.64.0.92"
    let sleepGate = AppBarrier()
    let transportGate = AppBarrier()

    let transport = MockAppEndpointTransport { request in
      if request.url?.host == vpnHost {
        await transportGate.arriveAndWaitUntilOpen()
        return appTransmissionStep(for: request, sessionID: "vpn-delayed", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in
      await sleepGate.arriveAndWaitUntilOpen()
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f8888888-8888-8888-8888-888888888888") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    let failoverTask = Task { @MainActor in
      await appState.runActiveServerFailover(
        from: profile,
        currentEndpoint: profile.primaryEndpoint,
        epoch: appState.connectionEpoch,
        refreshGen: appState.refreshGeneration
      )
    }

    await sleepGate.waitUntilEntered()
    await sleepGate.open()

    // Wait for the initial session-get request to enter transport, then revoke credentials.
    await transportGate.waitUntilEntered()
    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: false,
      endpointID: vpnAlt.id,
      for: profile.id
    )
    await transportGate.open()

    let outcome = await failoverTask.value
    #expect(outcome == .cancelled)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(appState.endpointRecords(for: profile.id)[vpnAlt.id] == nil)
    #expect(await transport.recordedMethods(for: vpnHost) == ["session-get"])
  }

  @Test("Revoking approval during delayed mismatch probe discards pending confirmation")
  func revokeDuringDelayedMismatchProbeDiscardsConfirmation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-delayed-mismatch-revoke"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let expectedHash = String(repeating: "c", count: 40)
    let wrongHash = String(repeating: "d", count: 40)
    let vpnHost = "100.64.0.93"
    let sleepGate = AppBarrier()
    let torrentsGate = AppBarrier()

    let transport = MockAppEndpointTransport { request in
      if request.url?.host == vpnHost,
        let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "torrent-get"
      {
        await torrentsGate.arriveAndWaitUntilOpen()
      }
      if request.url?.host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "other", hashes: [wrongHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in
      await sleepGate.arriveAndWaitUntilOpen()
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f9999999-9999-9999-9999-999999999999") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [expectedHash]
    )

    let failoverTask = Task { @MainActor in
      await appState.runActiveServerFailover(
        from: profile,
        currentEndpoint: profile.primaryEndpoint,
        epoch: appState.connectionEpoch,
        refreshGen: appState.refreshGeneration
      )
    }

    await sleepGate.waitUntilEntered()
    await sleepGate.open()
    await torrentsGate.waitUntilEntered()

    appState.removeAlternativeEndpoint(id: vpnAlt.id, for: profile.id)
    await torrentsGate.open()

    let outcome = await failoverTask.value
    #expect(outcome == .cancelled)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(appState.pendingEndpointConfirmation(for: profile.id) == nil)
    #expect(appState.endpointRecords(for: profile.id)[vpnAlt.id] == nil)
  }

  @Test("confirmPendingEndpointSwitch honors revoked allowStoredCredentials on live profile")
  func confirmPendingSwitchUsesLiveCredentialPolicy() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-confirm-live-creds"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "e", count: 40)
    let transport = MockAppEndpointTransport { request in
      appTransmissionStep(for: request, sessionID: "vpn", hashes: [sharedHash])
    }
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: "100.64.0.94",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "faaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.pendingEndpointConfirmations[profile.id] = ServerEndpointSwitchConfirmationRequest(
      profileID: profile.id,
      fromEndpoint: profile.primaryEndpoint,
      candidateEndpoint: vpnAlt,
      reason: "Identity check required",
      candidateVersion: "4.0.6",
      candidateTorrentCount: 1,
      baselineTorrentCount: 1,
      overlappingTorrentCount: 0,
      isPTSafe: true,
      candidateIdentity: ServerIdentitySnapshot(
        engine: .transmission,
        daemonVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        sampleInfoHashes: [sharedHash]
      )
    )

    // Revoke credentials while confirmation banner is still holding the old endpoint snapshot.
    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: false,
      endpointID: vpnAlt.id,
      for: profile.id
    )
    appState.confirmPendingEndpointSwitch(for: profile.id)
    await appState.profileSwitchTask?.value

    let clientSnapshot = await appState.client.profileSnapshot
    #expect(clientSnapshot.profile.host == "100.64.0.94")
    #expect(clientSnapshot.profile.username.isEmpty)
    #expect(clientSnapshot.profile.password.isEmpty)
  }

  @Test("Revoking credentials during Transmission 409 handshake stops credential-bearing retry")
  func revokeDuringTransmission409HandshakeStopsRetry() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-409-revoke"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "1", count: 40)
    let vpnHost = "100.64.0.96"
    let sleepGate = AppBarrier()
    let transportGate = AppBarrier()
    let returned409 = AppBoolState(false)

    let transport = MockAppEndpointTransport { request in
      if request.url?.host == vpnHost {
        if !(await returned409.get()) {
          await returned409.set(true)
          await transportGate.arriveAndWaitUntilOpen()
          return .http(
            statusCode: 409,
            headers: ["X-Transmission-Session-Id": "rotated-sid"],
            body: Data()
          )
        }
        return appTransmissionStep(for: request, sessionID: "rotated-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in
      await sleepGate.arriveAndWaitUntilOpen()
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "fbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb") ?? UUID(),
      name: "NAS",
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [sharedHash]
    )

    let failoverTask = Task { @MainActor in
      await appState.runActiveServerFailover(
        from: profile,
        currentEndpoint: profile.primaryEndpoint,
        epoch: appState.connectionEpoch,
        refreshGen: appState.refreshGeneration
      )
    }

    await sleepGate.waitUntilEntered()
    await sleepGate.open()

    await transportGate.waitUntilEntered()
    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: false,
      endpointID: vpnAlt.id,
      for: profile.id
    )
    await transportGate.open()

    let outcome = await failoverTask.value
    #expect(outcome == .cancelled)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(await transport.recordedMethods(for: vpnHost) == ["session-get"])
    #expect(await transport.recordedAuthenticatedHosts().count == 1)
  }

  @Test("Revoking credentials during qBittorrent login probe stops follow-up requests")
  func revokeDuringQBitLoginProbeStopsFollowUp() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-qbit-login-revoke"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let vpnHost = "100.64.0.97"
    let sleepGate = AppBarrier()
    let transportGate = AppBarrier()

    let transport = MockAppEndpointTransport { request in
      if request.url?.host == vpnHost {
        await transportGate.arriveAndWaitUntilOpen()
        return .http(
          statusCode: 200,
          headers: ["Set-Cookie": "SID=qbit-sid; path=/"],
          body: Data("Ok.".utf8)
        )
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in
      await sleepGate.arriveAndWaitUntilOpen()
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 8080,
      rpcPath: "/",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "fccccccc-cccc-cccc-cccc-cccccccccccc") ?? UUID(),
      name: "qBit NAS",
      host: "lan.example.local",
      port: 8080,
      rpcPath: "/",
      useHTTPS: true,
      username: "admin",
      password: "secret-password",
      engine: .qbittorrent,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id
    appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .qbittorrent,
      daemonVersion: "4.6.5",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [String(repeating: "2", count: 40)]
    )

    let failoverTask = Task { @MainActor in
      await appState.runActiveServerFailover(
        from: profile,
        currentEndpoint: profile.primaryEndpoint,
        epoch: appState.connectionEpoch,
        refreshGen: appState.refreshGeneration
      )
    }

    await sleepGate.waitUntilEntered()
    await sleepGate.open()

    await transportGate.waitUntilEntered()
    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: false,
      endpointID: vpnAlt.id,
      for: profile.id
    )
    await transportGate.open()

    let outcome = await failoverTask.value
    #expect(outcome == .cancelled)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    #expect(await transport.recordedHosts().filter { $0 == vpnHost }.count == 1)
  }

  @Test("Background profile confirmPendingEndpointSwitch serializes after credential revocation")
  func backgroundProfileConfirmSerializesAfterRevocation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-bg-confirm-revoke"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let bgHost = "bg.example.local"
    let vpnHost = "100.64.0.98"
    let expectedHash = String(repeating: "3", count: 40)
    let wrongHash = String(repeating: "4", count: 40)
    let bgUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == bgHost {
        if await bgUp.get() {
          return appTransmissionStep(for: request, sessionID: "bg-primary", hashes: [expectedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "bg-vpn", hashes: [wrongHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selectedProfile = ServerProfile(
      id: UUID(uuidString: "fddddddd-dddd-dddd-dddd-dddddddddddd") ?? UUID(),
      name: "Selected",
      host: "selected.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let bgProfile = ServerProfile(
      id: UUID(uuidString: "feeeeeee-eeee-eeee-eeee-eeeeeeeeeeee") ?? UUID(),
      name: "Background",
      host: bgHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [selectedProfile, bgProfile]
    appState.selectedProfileID = selectedProfile.id

    // Register background profile, establish baseline, then trigger a real mismatch confirmation.
    await appState.fleetMonitor.reconcile(
      profiles: [bgProfile],
      selectedProfileID: selectedProfile.id,
      isRunning: false
    )
    _ = await appState.fleetMonitor.pollProfileOnce(bgProfile, forceSessionFetch: true)
    await bgUp.set(false)
    _ = await appState.fleetMonitor.pollProfileOnce(bgProfile, forceSessionFetch: true)

    let pending = await appState.fleetMonitor.pendingEndpointConfirmation(for: bgProfile.id)
    #expect(pending?.candidateEndpoint.id == vpnAlt.id)
    #expect(pending?.candidateEndpoint.allowStoredCredentials == true)
    appState.pendingEndpointConfirmations[bgProfile.id] = pending

    let vpnAuthHitsBeforeConfirm = await transport.recordedAuthenticatedHosts()
      .filter { $0 == vpnHost }
      .count
    #expect(vpnAuthHitsBeforeConfirm >= 1)

    // Revoke credentials and enqueue a gated reconcile mirroring reconcileFleetMonitor().
    appState.setAlternativeEndpointApproval(
      true,
      allowStoredCredentials: false,
      endpointID: vpnAlt.id,
      for: bgProfile.id
    )
    guard let revokedBGProfile = appState.profiles.first(where: { $0.id == bgProfile.id }) else {
      Issue.record("Expected revoked background profile to remain in appState.profiles")
      return
    }
    let reconcileGate = AppBarrier()
    appState.enqueueFleetControl { monitor in
      await reconcileGate.arriveAndWaitUntilOpen()
      await monitor.reconcile(
        profiles: [revokedBGProfile],
        selectedProfileID: selectedProfile.id,
        isRunning: true
      )
    }

    // Confirm immediately; enqueueFleetControl must serialize it behind the gated reconcile.
    appState.confirmPendingEndpointSwitch(for: bgProfile.id)
    await reconcileGate.waitUntilEntered()
    await Task.yield()

    // While reconcile is blocked, confirmPendingEndpointSwitch must not have jumped ahead.
    #expect(await appState.fleetMonitor.pendingEndpointConfirmation(for: bgProfile.id) != nil)
    #expect(
      await transport.recordedAuthenticatedHosts().filter { $0 == vpnHost }.count
        == vpnAuthHitsBeforeConfirm
    )

    await reconcileGate.open()
    await appState.fleetControlTask?.value
    await appState.fleetMonitor.stopAll()

    #expect(await appState.fleetMonitor.pendingEndpointConfirmation(for: bgProfile.id) == nil)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)
    #expect(
      await transport.recordedAuthenticatedHosts().filter { $0 == vpnHost }.count
        == vpnAuthHitsBeforeConfirm
    )
  }

  @Test("Retrying held background profile keeps selected server connected without requests")
  func retryHeldBackgroundProfilePreservesSelectedConnection() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-retry-held-bg"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let selectedHost = "selected.example.local"
    let heldPrimaryHost = "held.example.local"
    let heldAltHost = "100.64.0.99"
    let sharedHash = String(repeating: "f", count: 40)

    let transport = MockAppEndpointTransport { request in
      if request.url?.host == selectedHost {
        return appTransmissionStep(for: request, sessionID: "selected-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selectedProfile = ServerProfile(
      id: UUID(uuidString: "f1212121-2121-2121-2121-212121212121") ?? UUID(),
      name: "Selected A",
      host: selectedHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let heldAlt = ServerEndpoint(
      label: "VPN",
      host: heldAltHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let heldProfile = ServerProfile(
      id: UUID(uuidString: "f2323232-3232-3232-3232-323232323232") ?? UUID(),
      name: "Held B",
      host: heldPrimaryHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [heldAlt]
    )
    appState.profiles = [selectedProfile, heldProfile]
    appState.selectedProfileID = selectedProfile.id
    appState.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [heldProfile.id])

    let connected = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(connected)
    #expect(appState.connectionState == .connected)
    #expect(appState.activeServerTelemetry.isConnected)
    await appState.portTestTask?.value
    let hostsBeforeRetry = await transport.recordedHosts()

    await appState.retryEndpointConnection(for: heldProfile.id)

    #expect(appState.connectionState == .connected)
    #expect(appState.selectedProfileID == selectedProfile.id)
    #expect(appState.activeServerTelemetry.id == selectedProfile.id)
    #expect(appState.activeServerTelemetry.isConnected)
    #expect(appState.activeServerTelemetry.lastErrorMessage == nil)
    #expect(appState.endpointRecords(for: heldProfile.id).isEmpty)
    #expect(await transport.recordedHosts() == hostsBeforeRetry)
    #expect(!(await transport.recordedHosts()).contains(heldPrimaryHost))
    #expect(!(await transport.recordedHosts()).contains(heldAltHost))
  }

  @Test("Retrying held selected profile sets disconnected hold state without requests")
  func retryHeldSelectedProfileSetsDisconnectedWithoutRequests() async throws {
    for holdAll in [false, true] {
      let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
        scope: "endpoint-retry-held-selected-\(holdAll)"
      )
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let transport = MockAppEndpointTransport { _ in
        .failure(URLError(.cannotConnectToHost))
      }
      let appState = AppState(
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false
      )
      let heldProfile = ServerProfile(
        id: UUID(uuidString: "f3434343-4343-4343-4343-434343434343") ?? UUID(),
        name: "Held Selected",
        host: "held-selected.example.local",
        port: 9091,
        rpcPath: "/transmission/rpc",
        useHTTPS: true
      )
      appState.profiles = [heldProfile]
      appState.selectedProfileID = heldProfile.id
      appState.connectionState = .connected
      appState.restoreSafetyHold =
        holdAll
        ? RestoreSafetyHoldState(holdAllAfterCorruptState: true)
        : RestoreSafetyHoldState(heldProfileIDs: [heldProfile.id])

      await appState.retryEndpointConnection(for: heldProfile.id)

      #expect(
        appState.connectionState
          == .disconnected(
            L10n.string("Paused after restore. Review connection settings before reconnecting.")
          )
      )
      #expect(!appState.activeServerTelemetry.isConnected)
      #expect(await transport.recordedHosts().isEmpty)
    }
  }

  @Test("Two daemons sharing one of 32 torrents require confirmation before any write or switch")
  func twoDaemonsWithOneSharedHashRequireConfirmation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-two-daemons-sparse-overlap"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    func hexHash(prefix: String, index: Int) -> String {
      String(repeating: prefix, count: 38) + String(format: "%02x", index)
    }

    let sharedHash = hexHash(prefix: "0", index: 0)
    let primaryHashes = [sharedHash] + (1...31).map { hexHash(prefix: "a", index: $0) }
    let secondaryHashes = [sharedHash] + (1...31).map { hexHash(prefix: "b", index: $0) }

    let primaryHost = "daemon-a.example.local"
    let secondaryHost = "daemon-b.example.local"
    let primaryUp = AppBoolState(true)
    let secondarySafe = AppBoolState(false)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == primaryHost {
        guard await primaryUp.get() else {
          return .failure(URLError(.cannotConnectToHost))
        }
        return appTransmissionStep(
          for: request,
          sessionID: "daemon-a-sid",
          hashes: primaryHashes,
          version: "4.0.6",
          downloadDir: "/downloads-a",
          safe: true
        )
      }
      if host == secondaryHost {
        if let body = request.httpBody,
          let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
          (json["method"] as? String) == "session-set"
        {
          await secondarySafe.set(true)
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "daemon-b-sid"],
            body: Data("{\"result\":\"success\",\"arguments\":{}}".utf8)
          )
        }
        return appTransmissionStep(
          for: request,
          sessionID: "daemon-b-sid",
          hashes: secondaryHashes,
          version: "4.1.0",
          downloadDir: "/downloads-b",
          safe: await secondarySafe.get()
        )
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let secondaryAlt = ServerEndpoint(
      label: "Secondary",
      host: secondaryHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f5385385-3853-8538-5385-385385385385") ?? UUID(),
      name: "Primary Daemon",
      host: primaryHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [secondaryAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    // Establish verified baseline on Daemon 1.
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.connectionState.isConnected)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.torrentCount == 32)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.downloadDir == "/downloads-a")
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.daemonVersion == "4.0.6")

    // Lose Daemon 1; alternative points at Daemon 2 (shares 1/32 hashes, unsafe, different meta).
    await primaryUp.set(false)
    let outcome = await appState.runActiveServerFailover(
      from: profile,
      currentEndpoint: profile.primaryEndpoint,
      epoch: appState.connectionEpoch,
      refreshGen: appState.refreshGeneration
    )

    #expect(outcome == .needsConfirmation)
    #expect(appState.selectedProfile.activeEndpointID == nil)
    let pending = try #require(appState.pendingEndpointConfirmation(for: profile.id))
    #expect(pending.candidateEndpoint.id == secondaryAlt.id)
    #expect(pending.overlappingTorrentCount == 1)
    #expect(pending.candidateVersion == "4.1.0")
    #expect(pending.candidateTorrentCount == 32)
    #expect(pending.baselineTorrentCount == 32)

    // No safety-setting writes or mutations may reach Daemon 2 prior to confirmation.
    let methodsBeforeConfirm = await transport.recordedMethods(for: secondaryHost)
    #expect(!methodsBeforeConfirm.contains("session-set"))
    #expect(!methodsBeforeConfirm.contains("torrent-add"))
    #expect(await secondarySafe.get() == false)

    // Once confirmed, PurePT switches and enforces PT Safe Mode on Daemon 2.
    appState.confirmPendingEndpointSwitch(for: profile.id)
    await appState.profileSwitchTask?.value

    #expect(appState.pendingEndpointConfirmation(for: profile.id) == nil)
    #expect(appState.selectedProfile.activeEndpointID == secondaryAlt.id)
    let methodsAfterConfirm = await transport.recordedMethods(for: secondaryHost)
    #expect(methodsAfterConfirm.contains("session-set"))
    #expect(await secondarySafe.get() == true)
  }

  @Test("Automatic failover still succeeds for consistent 32-torrent snapshots")
  func consistentSnapshotFailoverSwitchesAutomatically() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "endpoint-consistent-auto-failover"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hashes = (0...31).map {
      String(repeating: "f", count: 38) + String(format: "%02x", $0)
    }
    let primaryHost = "consistent-a.example.local"
    let altHost = "consistent-b.example.local"
    let primaryUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == primaryHost {
        guard await primaryUp.get() else {
          return .failure(URLError(.cannotConnectToHost))
        }
        return appTransmissionStep(
          for: request,
          sessionID: "ca-sid",
          hashes: hashes,
          version: "4.0.6",
          downloadDir: "/downloads",
          safe: true
        )
      }
      if host == altHost {
        return appTransmissionStep(
          for: request,
          sessionID: "cb-sid",
          hashes: hashes,
          version: "4.1.0",
          downloadDir: "/srv/downloads",
          safe: true
        )
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: altHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "f5385385-3853-8538-5385-385385385386") ?? UUID(),
      name: "Consistent Daemon",
      host: primaryHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.connectionState.isConnected)

    await primaryUp.set(false)
    let outcome = await appState.runActiveServerFailover(
      from: profile,
      currentEndpoint: profile.primaryEndpoint,
      epoch: appState.connectionEpoch,
      refreshGen: appState.refreshGeneration
    )
    await appState.profileSwitchTask?.value

    #expect(outcome == .switched)
    #expect(appState.pendingEndpointConfirmation(for: profile.id) == nil)
    #expect(appState.selectedProfile.activeEndpointID == vpnAlt.id)
  }

  @Test(
    "Routed add to non-selected failed-over profile targets VPN and omits credentials (#539)",
    arguments: [false, true])
  func routedAddAfterSelectionChangeUsesActiveVPNEndpoint(
    allowStoredCredentials: Bool
  ) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue539-routed-vpn-\(allowStoredCredentials)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "a", count: 40)
    let addedHash = "0123456789abcdef0123456789abcdef01234567"
    let lanUp = AppBoolState(true)
    let lanHost = "lan-539.example.local"
    let vpnHost = "100.64.5.39"
    let serverBHost = "server-b-539.example.local"

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let method = json["method"] as? String
      {
        if method == "torrent-add" {
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "torrent-added": [
                "id": 99,
                "name": "VPN Routed Release",
                "hashString": addedHash,
              ]
            ],
          ]
          let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "vpn-sid"],
            body: data
          )
        }
        if method == "free-space" {
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "path": "/downloads",
              "size-bytes": 987_654_321,
            ],
          ]
          let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "vpn-sid"],
            body: data
          )
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      if host == serverBHost {
        return appTransmissionStep(for: request, sessionID: "b-sid", hashes: [])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }
    appState.ptSafeModeEnabled = true

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: allowStoredCredentials
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "53900000-0000-0000-0000-00000000000a") ?? UUID(),
      name: "NAS A",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      downloadDirPresets: ["/downloads"],
      alternativeEndpoints: [vpnAlt]
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "53900000-0000-0000-0000-00000000000b") ?? UUID(),
      name: "NAS B",
      host: serverBHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      downloadDirPresets: ["/downloads-b"]
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileA.id

    // Connect A on LAN, then fail A over to VPN.
    let connected = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(connected)
    await lanUp.set(false)
    let outcome = await appState.runActiveServerFailover(
      from: profileA,
      currentEndpoint: profileA.primaryEndpoint,
      epoch: appState.connectionEpoch,
      refreshGen: appState.refreshGeneration
    )
    await appState.profileSwitchTask?.value
    #expect(outcome == .switched)
    #expect(appState.selectedProfile.activeEndpointID == vpnAlt.id)

    // Switch active selection A -> B, leaving A failed over to VPN.
    appState.selectProfile(profileB.id)
    await appState.profileSwitchTask?.value
    #expect(appState.selectedProfileID == profileB.id)
    #expect(appState.profilesByID[profileA.id]?.activeEndpointID == vpnAlt.id)

    var trackerProfile = TrackerProfile(
      id: UUID(uuidString: "53900000-0000-0000-0000-00000000000c") ?? UUID(),
      displayName: "Site A",
      hostRules: [TrackerHostRule(host: "tracker.sitea.example")],
      labels: []
    )
    trackerProfile = TrackerProfileEditorPolicy.selectServer(profileA.id, in: trackerProfile)
    trackerProfile = TrackerProfileEditorPolicy.selectDirectoryPreset(
      "/downloads",
      in: trackerProfile
    )
    _ = try appState.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: trackerProfile, labelsText: "")
    ).get()

    await transport.resetRecords()

    let space = try await appState.getFreeSpace(for: profileA, path: "/downloads")
    #expect(space.sizeBytes == 987_654_321)
    let spaceHosts = await transport.recordedHosts()
    let spaceAuthHosts = await transport.recordedAuthenticatedHosts()
    #expect(!spaceHosts.contains(lanHost))
    #expect(spaceHosts.contains(vpnHost))
    #expect(!spaceAuthHosts.contains(lanHost))
    if allowStoredCredentials {
      #expect(spaceAuthHosts.contains(vpnHost))
    } else {
      #expect(spaceAuthHosts.isEmpty)
    }

    await transport.resetRecords()

    let decision = appState.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.sitea.example"]
    )
    let plan = try #require(decision.plan)
    #expect(plan.targetServer.id == profileA.id)
    #expect(plan.routesAwayFromFallbackServer)

    let result = try await appState.addTorrentRouted(
      plan: plan,
      filenameOrMagnet:
        "magnet:?xt=urn:btih:\(addedHash)&tr=https%3A%2F%2Ftracker.sitea.example%2Fannounce",
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    #expect(result.name == "VPN Routed Release")

    let hosts = await transport.recordedHosts()
    let vpnMethods = await transport.recordedMethods(for: vpnHost)
    let authHosts = await transport.recordedAuthenticatedHosts()

    #expect(hosts.contains(vpnHost))
    #expect(!hosts.contains(lanHost))
    #expect(vpnMethods.contains("session-get"))
    #expect(vpnMethods.contains("torrent-add"))
    #expect(await transport.recordedAddAttempts() == 1)
    #expect(!authHosts.contains(lanHost))
    if allowStoredCredentials {
      #expect(authHosts.contains(vpnHost))
    } else {
      #expect(authHosts.isEmpty)
    }

    let expectedBinding = profileA.profile(
      using: vpnAlt,
      includeStoredCredentials: allowStoredCredentials
    )
    #expect(appState.batchOperationRecords.first?.matchesServerBinding(expectedBinding) == true)
    #expect(appState.batchOperationRecords.first?.matchesServerBinding(profileA) == false)
  }

  @Test("Routed add aborts before dispatch when active endpoint reverts mid-flight (#539)")
  func routedAddAbortsWhenActiveEndpointRevertsMidFlight() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue539-midflight-revert"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let addedHash = "fedcba9876543210fedcba9876543210fedcba98"
    let lanHost = "lan-revert.example.local"
    let vpnHost = "100.64.5.40"
    let serverBHost = "server-b-revert.example.local"
    let revertedOnce = AppBoolState(false)
    let onSessionGet = AppSessionHook()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "session-get",
        host == vpnHost,
        !(await revertedOnce.get())
      {
        await revertedOnce.set(true)
        await onSessionGet.fire()
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [])
      }
      if host == serverBHost {
        return appTransmissionStep(for: request, sessionID: "b-sid", hashes: [])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.ptSafeModeEnabled = true

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: false
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "53900000-0000-0000-0000-0000000000aa") ?? UUID(),
      name: "NAS A",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      downloadDirPresets: ["/downloads"],
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "53900000-0000-0000-0000-0000000000bb") ?? UUID(),
      name: "NAS B",
      host: serverBHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      downloadDirPresets: ["/downloads-b"]
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileB.id

    await onSessionGet.set { @MainActor [weak appState] in
      appState?.profiles[0].activeEndpointID = nil
    }

    var trackerProfile = TrackerProfile(
      id: UUID(uuidString: "53900000-0000-0000-0000-0000000000cc") ?? UUID(),
      displayName: "Site A",
      hostRules: [TrackerHostRule(host: "tracker.sitea.example")],
      labels: []
    )
    trackerProfile = TrackerProfileEditorPolicy.selectServer(profileA.id, in: trackerProfile)
    trackerProfile = TrackerProfileEditorPolicy.selectDirectoryPreset(
      "/downloads",
      in: trackerProfile
    )
    _ = try appState.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: trackerProfile, labelsText: "")
    ).get()

    let decision = appState.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.sitea.example"]
    )
    let plan = try #require(decision.plan)

    var aborted = false
    do {
      _ = try await appState.addTorrentRouted(
        plan: plan,
        filenameOrMagnet:
          "magnet:?xt=urn:btih:\(addedHash)&tr=https%3A%2F%2Ftracker.sitea.example%2Fannounce",
        refreshAfterAdd: false,
        showSafetyWarning: false
      )
    } catch is CancellationError {
      aborted = true
    } catch TransmissionRPCError.profileChanged {
      aborted = true
    }

    #expect(aborted)
    #expect(await transport.recordedAddAttempts() == 0)
    #expect(!(await transport.recordedHosts()).contains(lanHost))
    #expect(await transport.recordedAuthenticatedHosts().isEmpty)
  }

  @Test(
    "Stale queued LAN Fleet update cannot override VPN after B -> A (failover) -> B (#539)",
    arguments: [false, true])
  func routedAddAndFreeSpaceRejectStaleLANUpdateAfterFailoverRoundTrip(
    useUnappliedFirstGenerationStamp: Bool
  ) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue539-fleet-stale-lan-\(useUnappliedFirstGenerationStamp)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "c", count: 40)
    let addedHash = "11223344556677889900aabbccddeeff00112233"
    let lanHost = "lan-fleet-539.example.local"
    let vpnHost = "100.64.5.41"
    let serverBHost = "server-b-fleet-539.example.local"
    let lanUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let method = json["method"] as? String
      {
        if method == "torrent-add" {
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "torrent-added": [
                "id": 101,
                "name": "Monitored VPN Release",
                "hashString": addedHash,
              ]
            ],
          ]
          let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "vpn-sid"],
            body: data
          )
        }
        if method == "free-space" {
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "path": "/downloads",
              "size-bytes": 444_555_666,
            ],
          ]
          let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "vpn-sid"],
            body: data
          )
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      if host == serverBHost {
        return appTransmissionStep(for: request, sessionID: "b-sid", hashes: [])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.endpointFailoverSleepHandler = { _ in }
    appState.ptSafeModeEnabled = true

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: false
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "53910000-0000-0000-0000-00000000000a") ?? UUID(),
      name: "Monitored NAS A",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      downloadDirPresets: ["/downloads"],
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "53910000-0000-0000-0000-00000000000b") ?? UUID(),
      name: "NAS B",
      host: serverBHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      downloadDirPresets: ["/downloads-b"]
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileB.id

    let preSwitchStamp = appState.currentFleetUpdateStamp(for: profileA.id)
    let lanSnap = FleetServerSnapshot(
      id: profileA.id,
      profileName: profileA.name,
      displayAddress: profileA.displayAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 10,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: Date(),
      connectionGeneration: 1
    )
    if !useUnappliedFirstGenerationStamp {
      appState.applyBackgroundFleetSnapshotUpdateForTesting(
        FleetSnapshotUpdate(
          sequence: 1,
          connectionToken: profileA.fleetConnectionToken,
          connectionGeneration: 1,
          snapshot: lanSnap,
          activeEndpoint: profileA.primaryEndpoint
        ),
        expectedStamp: preSwitchStamp
      )
      #expect(appState.fleetBridge.backgroundFleetActiveEndpoints[profileA.id] != nil)
    }

    // B -> A (connect on LAN, fail over to VPN) -> B.
    appState.selectProfile(profileA.id)
    await appState.profileSwitchTask?.value
    let connected = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(connected)
    await lanUp.set(false)
    let outcome = await appState.runActiveServerFailover(
      from: profileA,
      currentEndpoint: profileA.primaryEndpoint,
      epoch: appState.connectionEpoch,
      refreshGen: appState.refreshGeneration
    )
    await appState.profileSwitchTask?.value
    #expect(outcome == .switched)
    #expect(appState.selectedProfile.activeEndpointID == vpnAlt.id)

    appState.selectProfile(profileB.id)
    await appState.profileSwitchTask?.value
    #expect(appState.selectedProfileID == profileB.id)

    // Deliver the stale queued LAN update emitted while B was originally selected.
    appState.applyBackgroundFleetSnapshotUpdateForTesting(
      FleetSnapshotUpdate(
        sequence: 2,
        connectionToken: profileA.fleetConnectionToken,
        connectionGeneration: 1,
        snapshot: lanSnap,
        activeEndpoint: profileA.primaryEndpoint
      ),
      expectedStamp: preSwitchStamp
    )
    #expect(appState.fleetBridge.backgroundFleetActiveEndpoints[profileA.id] == nil)

    var trackerProfile = TrackerProfile(
      id: UUID(uuidString: "53910000-0000-0000-0000-00000000000c") ?? UUID(),
      displayName: "Site A",
      hostRules: [TrackerHostRule(host: "tracker.sitea.example")],
      labels: []
    )
    trackerProfile = TrackerProfileEditorPolicy.selectServer(profileA.id, in: trackerProfile)
    trackerProfile = TrackerProfileEditorPolicy.selectDirectoryPreset(
      "/downloads",
      in: trackerProfile
    )
    _ = try appState.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: trackerProfile, labelsText: "")
    ).get()

    await transport.resetRecords()

    let space = try await appState.getFreeSpace(for: profileA, path: "/downloads")
    #expect(space.sizeBytes == 444_555_666)
    let spaceHosts = await transport.recordedHosts()
    #expect(spaceHosts.contains(vpnHost))
    #expect(!spaceHosts.contains(lanHost))
    #expect(await transport.recordedAuthenticatedHosts().isEmpty)

    await transport.resetRecords()

    let decision = appState.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.sitea.example"]
    )
    let plan = try #require(decision.plan)
    let result = try await appState.addTorrentRouted(
      plan: plan,
      filenameOrMagnet:
        "magnet:?xt=urn:btih:\(addedHash)&tr=https%3A%2F%2Ftracker.sitea.example%2Fannounce",
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    #expect(result.name == "Monitored VPN Release")

    let hosts = await transport.recordedHosts()
    #expect(hosts.contains(vpnHost))
    #expect(!hosts.contains(lanHost))
    #expect(await transport.recordedAddAttempts() == 1)
    #expect(await transport.recordedAuthenticatedHosts().isEmpty)
  }

  @Test(
    "getFreeSpace aborts on mid-flight profile delete or active endpoint revert (#539)",
    arguments: [false, true])
  func getFreeSpaceAbortsOnMidFlightMutation(deleteProfile: Bool) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue539-freespace-abort-\(deleteProfile)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let lanHost = "lan-fs-539.example.local"
    let vpnHost = "100.64.5.42"
    let serverBHost = "server-b-fs-539.example.local"
    let firedOnce = AppBoolState(false)
    let onHandshake = AppSessionHook()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == vpnHost, !(await firedOnce.get()) {
        await firedOnce.set(true)
        await onHandshake.fire()
        return .http(
          statusCode: 409,
          headers: ["X-Transmission-Session-Id": "vpn-sid"],
          body: Data()
        )
      }
      if host == vpnHost {
        let payload: [String: Any] = [
          "result": "success",
          "arguments": ["path": "/downloads", "size-bytes": 123_456],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return .http(
          statusCode: 200,
          headers: ["X-Transmission-Session-Id": "vpn-sid"],
          body: data
        )
      }
      if host == serverBHost {
        return appTransmissionStep(for: request, sessionID: "b-sid", hashes: [])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: false
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "53920000-0000-0000-0000-00000000000a") ?? UUID(),
      name: "NAS A",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      downloadDirPresets: ["/downloads"],
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "53920000-0000-0000-0000-00000000000b") ?? UUID(),
      name: "NAS B",
      host: serverBHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      downloadDirPresets: ["/downloads-b"]
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileB.id

    await onHandshake.set { @MainActor [weak appState] in
      if deleteProfile {
        appState?.profiles = [profileB]
      } else {
        appState?.profiles[0].activeEndpointID = nil
      }
    }

    var aborted = false
    do {
      _ = try await appState.getFreeSpace(for: profileA, path: "/downloads")
    } catch is CancellationError {
      aborted = true
    } catch TransmissionRPCError.profileChanged {
      aborted = true
    }

    #expect(aborted)
    let vpnMethods = await transport.recordedMethods(for: vpnHost)
    #expect(vpnMethods.count == 1)
    #expect(!(await transport.recordedHosts()).contains(lanHost))
    #expect(await transport.recordedAuthenticatedHosts().isEmpty)
  }

  @Test("Routed add post-add label check aborts torrent-set when endpoint reverts (#539)")
  func routedAddPostAddLabelCheckAbortsOnRevertedEndpoint() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue539-post-add-label-abort"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let addedHash = "aabbccddeeff00112233445566778899aabbccdd"
    let lanHost = "lan-lbl-539.example.local"
    let vpnHost = "100.64.5.43"
    let serverBHost = "server-b-lbl-539.example.local"
    let onTorrentAdd = AppSessionHook()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let method = json["method"] as? String,
        host == vpnHost
      {
        if method == "session-get" {
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "version": "3.00",
              "rpc-version": 16,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
          let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "vpn-sid"],
            body: data
          )
        }
        if method == "torrent-add" {
          await onTorrentAdd.fire()
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "torrent-added": [
                "id": 77,
                "name": "RPC16 Release",
                "hashString": addedHash,
              ]
            ],
          ]
          let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
          return .http(
            statusCode: 200,
            headers: ["X-Transmission-Session-Id": "vpn-sid"],
            body: data
          )
        }
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [])
      }
      if host == serverBHost {
        return appTransmissionStep(for: request, sessionID: "b-sid", hashes: [])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.ptSafeModeEnabled = true

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: false
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "53930000-0000-0000-0000-00000000000a") ?? UUID(),
      name: "NAS A",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "secret-password",
      downloadDirPresets: ["/downloads"],
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "53930000-0000-0000-0000-00000000000b") ?? UUID(),
      name: "NAS B",
      host: serverBHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      downloadDirPresets: ["/downloads-b"]
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileB.id

    await onTorrentAdd.set { @MainActor [weak appState] in
      appState?.profiles[0].activeEndpointID = nil
    }

    var trackerProfile = TrackerProfile(
      id: UUID(uuidString: "53930000-0000-0000-0000-00000000000c") ?? UUID(),
      displayName: "Site A",
      hostRules: [TrackerHostRule(host: "tracker.sitea.example")],
      labels: ["site-a"]
    )
    trackerProfile = TrackerProfileEditorPolicy.selectServer(profileA.id, in: trackerProfile)
    trackerProfile = TrackerProfileEditorPolicy.selectDirectoryPreset(
      "/downloads",
      in: trackerProfile
    )
    _ = try appState.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: trackerProfile, labelsText: "site-a")
    ).get()

    let decision = appState.resolveImportRouting(
      entryPoint: .interactiveSheet,
      trackerInputs: ["tracker.sitea.example"]
    )
    let plan = try #require(decision.plan)
    let result = try await appState.addTorrentRouted(
      plan: plan,
      filenameOrMagnet:
        "magnet:?xt=urn:btih:\(addedHash)&tr=https%3A%2F%2Ftracker.sitea.example%2Fannounce",
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    #expect(result.name == "RPC16 Release")

    let vpnMethods = await transport.recordedMethods(for: vpnHost)
    #expect(vpnMethods.contains("torrent-add"))
    #expect(!vpnMethods.contains("torrent-set"))
    #expect(!(await transport.recordedHosts()).contains(lanHost))
    #expect(await transport.recordedAuthenticatedHosts().isEmpty)
  }

  @Test("Failover resumes polling after transient safety session-get failure without write replay")
  func failoverResumesPollingAfterTransientSafetyReadFailure() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue526-transient-safety-retry"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "a", count: 40)
    let lanHost = "lan-526.example.local"
    let vpnHost = "100.64.5.26"
    let lanUp = AppBoolState(true)
    let dropAddReply = AppBoolState(false)
    let vpnSessionGetCount = AppIntCounter()
    let retrySleepBarrier = AppBarrier()
    let retryDelays = AppTimeIntervalRecorder()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        let method = json["method"] as? String
      {
        if method == "torrent-add", await dropAddReply.get() {
          return .failure(URLError(.networkConnectionLost))
        }
        if host == vpnHost, method == "session-get" {
          let attempt = await vpnSessionGetCount.incrementAndGet()
          // Attempt 1 is the failover probe; attempt 2 is the replacement client's first safety
          // check; attempt 3+ are healthy.
          if attempt == 2 {
            return .failure(URLError(.networkConnectionLost))
          }
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    appState.ptSafeModeEnabled = true
    appState.endpointFailoverSleepHandler = { _ in }
    appState.endpointSafetyRetrySleepHandlerForTesting = { delay in
      await retryDelays.append(delay)
      await retrySleepBarrier.arriveAndWaitUntilOpen()
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "52600000-0000-0000-0000-000000000001") ?? UUID(),
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    // Start automatic polling and verify healthy connection on LAN.
    appState.pollingInterval = 0.5
    appState.startPolling(initialManualRefresh: false)
    try await waitForCondition(description: "LAN connected") {
      appState.connectionState.isConnected
        && appState.selectedProfile.activeEndpointID == nil
        && appState.lastSuccessfulSyncAt != nil
    }
    #expect(appState.connectionState.isConnected)
    #expect(appState.selectedProfile.activeEndpointID == nil)

    // Record an ambiguous write whose reply is lost; it must never be replayed.
    await dropAddReply.set(true)
    do {
      _ = try await appState.addTorrent(
        filenameOrMagnet: "magnet:?xt=urn:btih:\(sharedHash)",
        downloadDir: nil,
        paused: true
      )
      Issue.record("Expected lost-reply addTorrent to throw")
    } catch {
      // Expected lost reply.
    }
    await dropAddReply.set(false)
    #expect(await transport.recordedAddAttempts() == 1)

    // Drop LAN and let automatic polling trigger failover (no competing performRefresh or manual
    // retry).
    await lanUp.set(false)
    try await waitForCondition(description: "Failover switched to VPN") {
      appState.selectedProfile.activeEndpointID == vpnAlt.id
    }
    try #require(appState.selectedProfile.activeEndpointID == vpnAlt.id)

    // Wait until the replacement client fails its first safety read and parks on retry backoff.
    try await retrySleepBarrier.waitUntilEntered(timeout: .seconds(30))
    #expect(!appState.connectionState.isConnected)
    #expect(appState.sessionConfig == nil)
    #expect(!appState.isDaemonVerifiedPTSafeForAutoAdd)
    #expect(appState.currentBackoffDelay == 1.5)
    #expect(appState.pollingTask != nil)
    #expect(await retryDelays.values() == [1.5])
    #expect(await transport.recordedAddAttempts() == 1)

    // Release the retry sleep; the next safety read succeeds and polling resumes automatically.
    await retrySleepBarrier.open()
    try await waitForCondition(description: "Polling resumed on VPN") {
      appState.connectionState.isConnected
        && appState.activeServerTelemetry.displayAddress == "\(vpnHost):9091"
        && appState.currentBackoffDelay == nil
    }

    #expect(appState.connectionState.isConnected)
    #expect(appState.sessionConfig?.isPTSafe == true)
    #expect(appState.currentBackoffDelay == nil)
    #expect(appState.activeServerTelemetry.displayAddress == "\(vpnHost):9091")
    #expect(appState.pollingTask != nil)
    #expect(await vpnSessionGetCount.get() >= 3)
    #expect(await transport.recordedAddAttempts() == 1)
    let vpnMethods = await transport.recordedMethods(for: vpnHost)
    #expect(!vpnMethods.contains("session-set"))
    #expect(!vpnMethods.contains("torrent-set"))
    #expect(!vpnMethods.contains("torrent-add"))
  }

  @Test("Failover safety retry applies bounded backoff across repeated transient failures")
  func failoverSafetyRetryUsesBoundedBackoff() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue526-bounded-safety-backoff"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "b", count: 40)
    let lanHost = "lan-526-backoff.example.local"
    let vpnHost = "100.64.5.27"
    let lanUp = AppBoolState(true)
    let vpnSessionGetCount = AppIntCounter()
    let retryDelays = AppTimeIntervalRecorder()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "session-get",
        host == vpnHost
      {
        let attempt = await vpnSessionGetCount.incrementAndGet()
        // Attempt 1 is probe; attempts 2...6 fail transiently; attempt 7 succeeds.
        if (2...6).contains(attempt) {
          return .failure(URLError(.timedOut))
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    appState.ptSafeModeEnabled = true
    appState.endpointFailoverSleepHandler = { _ in }
    appState.endpointSafetyRetrySleepHandlerForTesting = { delay in
      await retryDelays.append(delay)
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "52600000-0000-0000-0000-000000000002") ?? UUID(),
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    appState.pollingInterval = 0.5
    appState.startPolling(initialManualRefresh: false)
    try await waitForCondition(description: "LAN connected") {
      appState.connectionState.isConnected
        && appState.selectedProfile.activeEndpointID == nil
        && appState.lastSuccessfulSyncAt != nil
    }
    #expect(appState.connectionState.isConnected)

    await lanUp.set(false)
    try await waitForCondition(description: "Failover switched to VPN") {
      appState.selectedProfile.activeEndpointID == vpnAlt.id
    }
    try #require(appState.selectedProfile.activeEndpointID == vpnAlt.id)

    try await waitForCondition(description: "Polling recovered on VPN after bounded retries") {
      guard appState.connectionState.isConnected,
        appState.activeServerTelemetry.displayAddress == "\(vpnHost):9091",
        appState.currentBackoffDelay == nil
      else {
        return false
      }
      return (await vpnSessionGetCount.get()) >= 7
    }

    #expect(appState.connectionState.isConnected)
    #expect(appState.sessionConfig?.isPTSafe == true)
    #expect(appState.currentBackoffDelay == nil)
    #expect(await retryDelays.values() == [1.5, 3.0, 6.0, 15.0, 15.0])
    #expect(await vpnSessionGetCount.get() >= 7)
  }

  @Test("Failover does not auto-retry non-transient safety session-get failure")
  func failoverStopsPollingAfterNonTransientSafetyReadFailure() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue526-nontransient-safety-stop"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "c", count: 40)
    let lanHost = "lan-526-tls.example.local"
    let vpnHost = "100.64.5.28"
    let lanUp = AppBoolState(true)
    let vpnSessionGetCount = AppIntCounter()
    let retryDelays = AppTimeIntervalRecorder()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "session-get",
        host == vpnHost
      {
        let attempt = await vpnSessionGetCount.incrementAndGet()
        if attempt >= 2 {
          return .failure(URLError(.serverCertificateUntrusted))
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    appState.ptSafeModeEnabled = true
    appState.endpointFailoverSleepHandler = { _ in }
    appState.endpointSafetyRetrySleepHandlerForTesting = { delay in
      await retryDelays.append(delay)
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "52600000-0000-0000-0000-000000000003") ?? UUID(),
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    appState.pollingInterval = 0.5
    appState.startPolling(initialManualRefresh: false)
    try await waitForCondition(description: "LAN connected") {
      appState.connectionState.isConnected
        && appState.selectedProfile.activeEndpointID == nil
        && appState.lastSuccessfulSyncAt != nil
    }
    #expect(appState.connectionState.isConnected)

    await lanUp.set(false)
    try await waitForCondition(description: "Failover switched to VPN") {
      appState.selectedProfile.activeEndpointID == vpnAlt.id
    }
    try #require(appState.selectedProfile.activeEndpointID == vpnAlt.id)
    await appState.profileSwitchTask?.value

    #expect(appState.selectedProfile.activeEndpointID == vpnAlt.id)
    #expect(!appState.connectionState.isConnected)
    #expect(appState.sessionConfig == nil)
    #expect(appState.currentBackoffDelay == nil)
    #expect(appState.pollingTask == nil)
    #expect(await retryDelays.values().isEmpty)
    #expect(await vpnSessionGetCount.get() == 2)
  }

  @Test("Failover clears backoff and polling task when a retry fails non-transiently")
  func failoverClearsBackoffWhenRetryFailsNonTransiently() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue526-retry-then-nontransient-stop"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "d", count: 40)
    let lanHost = "lan-526-retry-tls.example.local"
    let vpnHost = "100.64.5.29"
    let lanUp = AppBoolState(true)
    let vpnSessionGetCount = AppIntCounter()
    let retrySleepBarrier = AppBarrier()
    let retryDelays = AppTimeIntervalRecorder()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "session-get",
        host == vpnHost
      {
        let attempt = await vpnSessionGetCount.incrementAndGet()
        if attempt == 2 {
          return .failure(URLError(.networkConnectionLost))
        }
        if attempt >= 3 {
          return .failure(URLError(.serverCertificateUntrusted))
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    appState.ptSafeModeEnabled = true
    appState.endpointFailoverSleepHandler = { _ in }
    appState.endpointSafetyRetrySleepHandlerForTesting = { delay in
      await retryDelays.append(delay)
      await retrySleepBarrier.arriveAndWaitUntilOpen()
    }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "52600000-0000-0000-0000-000000000004") ?? UUID(),
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    appState.pollingInterval = 0.5
    appState.startPolling(initialManualRefresh: false)
    try await waitForCondition(description: "LAN connected") {
      appState.connectionState.isConnected
        && appState.selectedProfile.activeEndpointID == nil
        && appState.lastSuccessfulSyncAt != nil
    }
    #expect(appState.connectionState.isConnected)

    await lanUp.set(false)
    try await waitForCondition(description: "Failover switched to VPN") {
      appState.selectedProfile.activeEndpointID == vpnAlt.id
    }
    try #require(appState.selectedProfile.activeEndpointID == vpnAlt.id)

    try await retrySleepBarrier.waitUntilEntered(timeout: .seconds(30))
    #expect(appState.currentBackoffDelay == 1.5)
    #expect(appState.pollingTask != nil)

    await retrySleepBarrier.open()
    try await waitForCondition(description: "Polling stopped after non-transient retry error") {
      appState.pollingTask == nil && !appState.connectionState.isConnected
    }

    #expect(appState.currentBackoffDelay == nil)
    #expect(appState.pollingTask == nil)
    #expect(!appState.connectionState.isConnected)
    #expect(appState.sessionConfig == nil)
    #expect(appState.lastRPCErrorCategory == .tlsError)
    #expect(await retryDelays.values() == [1.5])
    #expect(await vpnSessionGetCount.get() == 3)
  }

  @Test("Failover stops cleanly when credential failure engages during in-flight safety read")
  func failoverStopsWhenCredentialFailureEngagesInFlight() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue526-inflight-cred-failure"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHash = String(repeating: "e", count: 40)
    let lanHost = "lan-526-cred.example.local"
    let vpnHost = "100.64.5.30"
    let lanUp = AppBoolState(true)
    let vpnSessionGetCount = AppIntCounter()
    let onSecondSessionGet = AppSessionHook()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if let body = request.httpBody,
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
        (json["method"] as? String) == "session-get",
        host == vpnHost
      {
        let attempt = await vpnSessionGetCount.incrementAndGet()
        if attempt == 2 {
          await onSecondSessionGet.fire()
        }
      }
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-sid", hashes: [sharedHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        return appTransmissionStep(for: request, sessionID: "vpn-sid", hashes: [sharedHash])
      }
      return .failure(URLError(.cannotFindHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    appState.ptSafeModeEnabled = true
    appState.endpointFailoverSleepHandler = { _ in }

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let profile = ServerProfile(
      id: UUID(uuidString: "52600000-0000-0000-0000-000000000005") ?? UUID(),
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    await onSecondSessionGet.set { @MainActor [weak appState] in
      appState?.serverCredentialFailures[profile.id] = KeychainAccessFailure(
        kind: .locked,
        status: -25308,
        redactedMessage: "Keychain locked"
      )
    }

    appState.pollingInterval = 0.5
    appState.startPolling(initialManualRefresh: false)
    try await waitForCondition(description: "LAN connected") {
      appState.connectionState.isConnected
        && appState.selectedProfile.activeEndpointID == nil
        && appState.lastSuccessfulSyncAt != nil
    }
    #expect(appState.connectionState.isConnected)

    await lanUp.set(false)
    try await waitForCondition(description: "Failover switched to VPN") {
      appState.selectedProfile.activeEndpointID == vpnAlt.id
    }
    try #require(appState.selectedProfile.activeEndpointID == vpnAlt.id)
    await appState.profileSwitchTask?.value

    #expect(!appState.connectionState.isConnected)
    #expect(appState.sessionConfig == nil)
    #expect(appState.currentBackoffDelay == nil)
    #expect(appState.pollingTask == nil)
    #expect(await vpnSessionGetCount.get() == 2)
  }

  @Test("Background server switch, confirmation, and dismissal update live Settings state")
  func backgroundServerSettingsTrackLiveFailoverAndConfirmation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue532-live-bg-settings"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let lanHost = "lan-532.example.local"
    let vpnHost = "100.64.0.53"
    let primaryHash = String(repeating: "1", count: 40)
    let mismatchHash = String(repeating: "2", count: 40)
    let lanUp = AppBoolState(true)
    let vpnMatches = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "bg-lan", hashes: [primaryHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        let hashes = await vpnMatches.get() ? [primaryHash] : [mismatchHash]
        return appTransmissionStep(for: request, sessionID: "bg-vpn", hashes: hashes)
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selectedProfile = ServerProfile(
      id: UUID(uuidString: "53200000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Selected",
      host: "selected-532.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let vpnAlt = ServerEndpoint(
      id: UUID(uuidString: "53200000-0000-0000-0000-000000000012") ?? UUID(),
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let bgProfile = ServerProfile(
      id: UUID(uuidString: "53200000-0000-0000-0000-000000000002") ?? UUID(),
      name: "Background",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [selectedProfile, bgProfile]
    appState.selectedProfileID = selectedProfile.id
    await appState.fleetMonitor.reconcile(
      profiles: [bgProfile],
      selectedProfileID: selectedProfile.id,
      isRunning: false
    )
    defer {
      Task { await appState.fleetMonitor.stopAll() }
    }

    // Establish baseline before tracking primary -> VPN switch notifications.
    let baseline = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(baseline)
    #expect(appState.activeEndpoint(for: bgProfile).id == bgProfile.primaryEndpoint.id)

    // Track @Observable change notifications for activeEndpoint(for: bgProfile).
    let activeChanged = AppBoolState(false)
    let initialActiveID = withObservationTracking {
      appState.activeEndpoint(for: bgProfile).id
    } onChange: {
      Task { await activeChanged.set(true) }
    }
    #expect(initialActiveID == bgProfile.primaryEndpoint.id)

    await lanUp.set(false)
    let switched = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(switched)

    try await waitForCondition(description: "Observation fired on endpoint switch") {
      await activeChanged.get()
    }
    #expect(appState.activeEndpoint(for: bgProfile).id == vpnAlt.id)
    #expect(appState.activeDisplayAddress(for: bgProfile.id) == vpnAlt.displayAddress)
    #expect(appState.endpointRecords(for: bgProfile.id)[vpnAlt.id]?.succeeded == true)
    #expect(bgProfile.activeEndpointID == nil)

    // Subsequent poll on the same VPN endpoint must not re-fire activeEndpoint observation.
    let redundantChanged = AppBoolState(false)
    _ = withObservationTracking {
      appState.activeEndpoint(for: bgProfile).id
    } onChange: {
      Task { await redundantChanged.set(true) }
    }
    let steady = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(steady)
    await Task.yield()
    #expect(await redundantChanged.get() == false)

    // Reset monitor to primary, then deliver a mismatch confirmation while Settings stays open.
    await lanUp.set(true)
    await vpnMatches.set(false)
    await appState.fleetMonitor.reconcile(
      profiles: [bgProfile],
      selectedProfileID: selectedProfile.id,
      isRunning: false,
      resetProfileIDs: [bgProfile.id]
    )
    let resetBaseline = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(resetBaseline)
    #expect(appState.activeEndpoint(for: bgProfile).id == bgProfile.primaryEndpoint.id)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)

    await lanUp.set(false)
    let confirmUpdate = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(confirmUpdate)
    let pending = try #require(appState.pendingEndpointConfirmation(for: bgProfile.id))
    #expect(pending.candidateEndpoint.id == vpnAlt.id)
    #expect(appState.endpointRecords(for: bgProfile.id)[vpnAlt.id] != nil)

    // Dismissing blocks stale in-flight updates carrying the dismissed request ID.
    appState.dismissPendingEndpointSwitch(for: bgProfile.id)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)
    let staleReplay = FleetSnapshotUpdate(
      sequence: confirmUpdate.sequence + 1,
      connectionToken: confirmUpdate.connectionToken,
      connectionGeneration: confirmUpdate.connectionGeneration,
      snapshot: confirmUpdate.snapshot,
      activeEndpoint: confirmUpdate.activeEndpoint,
      safetyUpdatedAt: confirmUpdate.safetyUpdatedAt,
      endpointState: confirmUpdate.endpointState
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(staleReplay)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)

    await appState.fleetControlTask?.value
    #expect(await appState.fleetMonitor.pendingEndpointConfirmation(for: bgProfile.id) == nil)

    // Clearing dismissal via monitor allows a subsequent new confirmation ID to appear.
    let cleared = try #require(await appState.fleetMonitor.cachedSnapshotUpdates()[bgProfile.id])
    appState.applyBackgroundFleetSnapshotUpdateForTesting(cleared)
    let newConfirmation = ServerEndpointSwitchConfirmationRequest(
      profileID: bgProfile.id,
      fromEndpoint: bgProfile.primaryEndpoint,
      candidateEndpoint: vpnAlt,
      reason: "Identity mismatch",
      candidateVersion: "4.0.6",
      candidateTorrentCount: 1,
      baselineTorrentCount: 1,
      overlappingTorrentCount: 0,
      isPTSafe: true,
      candidateIdentity: ServerIdentitySnapshot(
        engine: .transmission,
        daemonVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        sampleInfoHashes: [mismatchHash]
      )
    )
    let nextUpdate = FleetSnapshotUpdate(
      sequence: cleared.sequence + 1,
      connectionToken: cleared.connectionToken,
      connectionGeneration: cleared.connectionGeneration,
      snapshot: cleared.snapshot,
      activeEndpoint: bgProfile.primaryEndpoint,
      endpointState: FleetEndpointStateUpdate(pendingConfirmation: newConfirmation)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(nextUpdate)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id)?.id == newConfirmation.id)
  }

  @Test("Same-host endpoints with different RPC paths track active ID, path label, and sync")
  func sameHostDifferentPathsTrackMonitoredEndpointID() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue532-same-host-paths"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let sharedHost = "nas-532.example.local"
    let pathA = "/instance-a/rpc"
    let pathB = "/instance-b/rpc"
    let hashA = String(repeating: "a", count: 40)
    let pathAUp = AppBoolState(true)

    let transport = MockAppEndpointTransport { request in
      guard request.url?.host == sharedHost else {
        return .failure(URLError(.cannotConnectToHost))
      }
      if request.url?.path == pathA {
        if await pathAUp.get() {
          return appTransmissionStep(for: request, sessionID: "sess-a", hashes: [hashA])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if request.url?.path == pathB {
        return appTransmissionStep(for: request, sessionID: "sess-b", hashes: [hashA])
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selectedProfile = ServerProfile(
      id: UUID(uuidString: "53210000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Selected",
      host: "selected-path.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let pathBAlt = ServerEndpoint(
      id: UUID(uuidString: "53210000-0000-0000-0000-000000000012") ?? UUID(),
      label: "Instance B",
      host: sharedHost,
      port: 9091,
      rpcPath: pathB,
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let bgProfile = ServerProfile(
      id: UUID(uuidString: "53210000-0000-0000-0000-000000000002") ?? UUID(),
      name: "Dual Path NAS",
      host: sharedHost,
      port: 9091,
      rpcPath: pathA,
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [pathBAlt]
    )
    appState.profiles = [selectedProfile, bgProfile]
    appState.selectedProfileID = selectedProfile.id
    defer {
      Task { await appState.fleetMonitor.stopAll() }
    }

    // Reconcile directly on fleetMonitor (no callback) to verify one-shot syncFleetEndpointState.
    await appState.fleetMonitor.reconcile(
      profiles: [bgProfile],
      selectedProfileID: selectedProfile.id,
      isRunning: false
    )
    _ = await appState.fleetMonitor.pollProfileOnce(bgProfile, forceSessionFetch: true)
    await pathAUp.set(false)
    _ = await appState.fleetMonitor.pollProfileOnce(bgProfile, forceSessionFetch: true)

    await appState.syncFleetEndpointState(for: bgProfile.id)
    let active = appState.activeEndpoint(for: bgProfile)
    #expect(active.id == pathBAlt.id)
    #expect(active.rpcPath == pathB)
    #expect(appState.endpointRecords(for: bgProfile.id)[pathBAlt.id]?.succeeded == true)

    let colliding = ServerEndpointsSection.collidingDisplayAddresses(for: bgProfile)
    #expect(colliding == ["\(sharedHost):9091"])
    #expect(
      ServerEndpointsSection.formattedAddress(
        for: bgProfile.primaryEndpoint,
        collidingAddresses: colliding
      ) == "\(sharedHost):9091\(pathA)"
    )
    #expect(
      ServerEndpointsSection.formattedAddress(for: active, collidingAddresses: colliding)
        == "\(sharedHost):9091\(pathB)"
    )

    // Unapproving the active alternative falls back immediately to primary /instance-a/rpc.
    appState.setAlternativeEndpointApproval(false, endpointID: pathBAlt.id, for: bgProfile.id)
    guard let updatedBG = appState.profiles.first(where: { $0.id == bgProfile.id }) else {
      Issue.record("Expected updated background profile")
      return
    }
    #expect(appState.activeEndpoint(for: updatedBG).id == updatedBG.primaryEndpoint.id)
    #expect(appState.fleetBridge.backgroundFleetActiveEndpoints[bgProfile.id] == nil)
  }

  @Test("FleetSnapshotUpdate rejects revoked confirmation candidates fail-closed")
  func fleetUpdateRejectsRevokedConfirmationCandidate() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue532-reject-revoked-confirm"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      transport: MockAppEndpointTransport { _ in .failure(URLError(.cannotConnectToHost)) },
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selected = ServerProfile(
      id: UUID(uuidString: "53220000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Selected",
      host: "selected-revoked.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let unapprovedAlt = ServerEndpoint(
      id: UUID(uuidString: "53220000-0000-0000-0000-000000000012") ?? UUID(),
      label: "VPN",
      host: "100.64.0.99",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: false,
      isEnabled: true
    )
    let bgProfile = ServerProfile(
      id: UUID(uuidString: "53220000-0000-0000-0000-000000000002") ?? UUID(),
      name: "Background",
      host: "bg-revoked.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [unapprovedAlt]
    )
    appState.profiles = [selected, bgProfile]
    appState.selectedProfileID = selected.id

    let confirmation = ServerEndpointSwitchConfirmationRequest(
      profileID: bgProfile.id,
      fromEndpoint: bgProfile.primaryEndpoint,
      candidateEndpoint: unapprovedAlt,
      reason: "Identity mismatch",
      candidateVersion: "4.0.6",
      candidateTorrentCount: 1,
      baselineTorrentCount: 1,
      overlappingTorrentCount: 0,
      isPTSafe: true,
      candidateIdentity: ServerIdentitySnapshot(
        engine: .transmission,
        daemonVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        sampleInfoHashes: [String(repeating: "c", count: 40)]
      )
    )
    let update = FleetSnapshotUpdate(
      sequence: 1,
      connectionToken: bgProfile.fleetConnectionToken,
      connectionGeneration: 1,
      snapshot: FleetServerSnapshot.connecting(for: bgProfile, isSelected: false),
      activeEndpoint: bgProfile.primaryEndpoint,
      endpointState: FleetEndpointStateUpdate(pendingConfirmation: confirmation)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(update)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)
  }

  @Test("Selecting profile or disabling fleet monitoring clears pending confirmation")
  func selectProfileAndDisableMonitoringClearPendingConfirmation() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue532-clear-stale-confirm"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      transport: MockAppEndpointTransport { _ in .failure(URLError(.cannotConnectToHost)) },
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selected = ServerProfile(
      id: UUID(uuidString: "53230000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Selected",
      host: "selected-clear.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let vpnAlt = ServerEndpoint(
      id: UUID(uuidString: "53230000-0000-0000-0000-000000000012") ?? UUID(),
      label: "VPN",
      host: "100.64.0.88",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let bgProfile = ServerProfile(
      id: UUID(uuidString: "53230000-0000-0000-0000-000000000002") ?? UUID(),
      name: "Background",
      host: "bg-clear.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [selected, bgProfile]
    appState.selectedProfileID = selected.id

    func makeUpdate(
      sequence: UInt64,
      generation: UInt64,
      confirmationID: UUID
    ) -> FleetSnapshotUpdate {
      let confirmation = ServerEndpointSwitchConfirmationRequest(
        id: confirmationID,
        profileID: bgProfile.id,
        fromEndpoint: bgProfile.primaryEndpoint,
        candidateEndpoint: vpnAlt,
        reason: "Identity mismatch",
        candidateVersion: "4.0.6",
        candidateTorrentCount: 1,
        baselineTorrentCount: 1,
        overlappingTorrentCount: 0,
        isPTSafe: true,
        candidateIdentity: ServerIdentitySnapshot(
          engine: .transmission,
          daemonVersion: "4.0.6",
          downloadDir: "/downloads",
          torrentCount: 1,
          sampleInfoHashes: [String(repeating: "d", count: 40)]
        )
      )
      return FleetSnapshotUpdate(
        sequence: sequence,
        connectionToken: bgProfile.fleetConnectionToken,
        connectionGeneration: generation,
        snapshot: FleetServerSnapshot.connecting(
          for: bgProfile,
          isSelected: false,
          connectionGeneration: generation
        ),
        activeEndpoint: bgProfile.primaryEndpoint,
        endpointState: FleetEndpointStateUpdate(pendingConfirmation: confirmation)
      )
    }

    // Switching to a monitored background server with a pending confirmation clears it.
    appState.applyBackgroundFleetSnapshotUpdateForTesting(
      makeUpdate(sequence: 1, generation: 1, confirmationID: UUID())
    )
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) != nil)
    appState.selectProfile(bgProfile.id)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)

    // Disabling fleetMonitoringEnabled on a background server clears its pending confirmation.
    appState.selectProfile(selected.id)
    let nextGeneration = (appState.minAcceptedFleetGenerationByProfileID[bgProfile.id] ?? 1)
    appState.applyBackgroundFleetSnapshotUpdateForTesting(
      makeUpdate(sequence: 2, generation: nextGeneration, confirmationID: UUID())
    )
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) != nil)
    appState.setFleetMonitoringEnabled(false, for: bgProfile.id)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id) == nil)

    // Metadata-only edit on the selected profile with monitoring off keeps foreground confirmation.
    let foregroundConfirmation = ServerEndpointSwitchConfirmationRequest(
      profileID: selected.id,
      fromEndpoint: selected.primaryEndpoint,
      candidateEndpoint: selected.primaryEndpoint,
      reason: "Identity mismatch",
      candidateVersion: "4.0.6",
      candidateTorrentCount: 1,
      baselineTorrentCount: 1,
      overlappingTorrentCount: 0,
      isPTSafe: true,
      candidateIdentity: ServerIdentitySnapshot(
        engine: .transmission,
        daemonVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        sampleInfoHashes: [String(repeating: "e", count: 40)]
      )
    )
    appState.pendingEndpointConfirmations[selected.id] = foregroundConfirmation
    var renamedSelected = selected
    renamedSelected.name = "Selected Renamed"
    _ = appState.updateProfile(renamedSelected)
    #expect(
      appState.pendingEndpointConfirmation(for: selected.id)?.id == foregroundConfirmation.id
    )
  }

  @Test("Dismissing confirmation C1 does not erase a newer confirmation C2 in FleetMonitor")
  func dismissingStaleConfirmationLeavesNewerConfirmationIntact() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue532-dismiss-toctou"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let lanHost = "lan-toctou.example.local"
    let vpnHost = "100.64.0.72"
    let primaryHash = String(repeating: "1", count: 40)
    let wrongHashA = String(repeating: "2", count: 40)
    let wrongHashB = String(repeating: "3", count: 40)
    let lanUp = AppBoolState(true)
    let vpnPhase = AppIntCounter()

    let transport = MockAppEndpointTransport { request in
      let host = request.url?.host ?? ""
      if host == lanHost {
        if await lanUp.get() {
          return appTransmissionStep(for: request, sessionID: "lan-t", hashes: [primaryHash])
        }
        return .failure(URLError(.cannotConnectToHost))
      }
      if host == vpnHost {
        let phase = await vpnPhase.get()
        let hashes = phase == 0 ? [wrongHashA] : [wrongHashB]
        return appTransmissionStep(for: request, sessionID: "vpn-\(phase)", hashes: hashes)
      }
      return .failure(URLError(.cannotConnectToHost))
    }

    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let selected = ServerProfile(
      id: UUID(uuidString: "53240000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Selected",
      host: "selected-toctou.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
    let vpnAlt = ServerEndpoint(
      id: UUID(uuidString: "53240000-0000-0000-0000-000000000012") ?? UUID(),
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true
    )
    let bgProfile = ServerProfile(
      id: UUID(uuidString: "53240000-0000-0000-0000-000000000002") ?? UUID(),
      name: "Background",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    appState.profiles = [selected, bgProfile]
    appState.selectedProfileID = selected.id
    await appState.fleetMonitor.reconcile(
      profiles: [bgProfile],
      selectedProfileID: selected.id,
      isRunning: false
    )
    defer {
      Task { await appState.fleetMonitor.stopAll() }
    }

    // Trigger confirmation C1.
    let baseline = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(baseline)
    await lanUp.set(false)
    let c1Update = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(c1Update)
    let c1 = try #require(appState.pendingEndpointConfirmation(for: bgProfile.id))

    // Gate fleetControlTask, then dismiss C1 so its dismissal sits queued behind the barrier.
    let gate = AppBarrier()
    appState.enqueueFleetControl { _ in
      await gate.arriveAndWaitUntilOpen()
    }
    appState.dismissPendingEndpointSwitch(for: bgProfile.id)
    await gate.waitUntilEntered()

    // Before queued dismissal executes, monitor recovers and raises a brand-new C2.
    await lanUp.set(true)
    _ = await vpnPhase.incrementAndGet()
    let recovered = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(recovered)
    await lanUp.set(false)
    let c2Update = try #require(
      await appState.fleetMonitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(c2Update)
    let c2 = try #require(appState.pendingEndpointConfirmation(for: bgProfile.id))
    #expect(c2.id != c1.id)

    // Release queued dismissal for C1; C2 must remain intact on both monitor and AppState.
    await gate.open()
    await appState.fleetControlTask?.value
    #expect(await appState.fleetMonitor.pendingEndpointConfirmation(for: bgProfile.id)?.id == c2.id)
    await appState.syncFleetEndpointState(for: bgProfile.id)
    #expect(appState.pendingEndpointConfirmation(for: bgProfile.id)?.id == c2.id)
  }
}

private struct TestWaitTimeoutError: Error, CustomStringConvertible {
  let description: String
}

@MainActor
private func waitForCondition(
  timeout: Duration = .seconds(30),
  description: String,
  _ condition: @MainActor () async -> Bool
) async throws {
  let deadline = ContinuousClock.now + timeout
  var checks = 0
  while !(await condition()) {
    if ContinuousClock.now >= deadline {
      throw TestWaitTimeoutError(description: "Timed out waiting for: \(description)")
    }
    checks += 1
    let delay: Duration = checks <= 20 ? .milliseconds(10) : .milliseconds(25)
    try await Task.sleep(for: delay)
  }
}

private actor AppIntCounter {
  private var value = 0

  func incrementAndGet() -> Int {
    value += 1
    return value
  }

  func get() -> Int {
    value
  }
}

private actor AppTimeIntervalRecorder {
  private var recorded: [TimeInterval] = []

  func append(_ value: TimeInterval) {
    recorded.append(value)
  }

  func values() -> [TimeInterval] {
    recorded
  }
}

private actor AppSessionHook {
  private var action: (@MainActor @Sendable () -> Void)?

  func set(_ action: @escaping @MainActor @Sendable () -> Void) {
    self.action = action
  }

  func fire() async {
    guard let action else { return }
    await action()
  }
}

private actor AppBarrier {
  private var entered = false
  private var isOpen = false
  private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var openWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

  func arriveAndWaitUntilOpen() async {
    entered = true
    let waiters = enteredWaiters
    enteredWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    if isOpen || Task.isCancelled { return }
    let waiterID = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if isOpen || Task.isCancelled {
          continuation.resume()
        } else {
          openWaiters[waiterID] = continuation
        }
      }
    } onCancel: {
      Task {
        await self.cancelOpenWaiter(waiterID)
      }
    }
  }

  private func cancelOpenWaiter(_ id: UUID) {
    openWaiters.removeValue(forKey: id)?.resume()
  }

  func waitUntilEntered() async {
    if entered { return }
    await withCheckedContinuation { continuation in
      enteredWaiters.append(continuation)
    }
  }

  func waitUntilEntered(timeout: Duration) async throws {
    if entered { return }
    let deadline = ContinuousClock.now + timeout
    while !entered {
      if ContinuousClock.now >= deadline {
        throw TestWaitTimeoutError(description: "Timed out waiting for AppBarrier entry")
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func open() {
    isOpen = true
    let waiters = Array(openWaiters.values)
    openWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private actor AppGate {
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

private actor AppBoolState {
  private var value: Bool

  init(_ initial: Bool) {
    self.value = initial
  }

  func get() -> Bool {
    value
  }

  func set(_ next: Bool) {
    value = next
  }
}
