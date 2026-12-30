import Foundation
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

  init(handler: @escaping @Sendable (URLRequest) async -> Step) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let host = request.url?.host {
      hostsHit.append(host)
    }
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      (json["method"] as? String) == "torrent-add"
    {
      addAttempts += 1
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
}

private func appSessionJSON(version: String = "4.0.6", safe: Bool = true) -> Data {
  let obj: [String: Any] = [
    "result": "success",
    "arguments": [
      "version": version,
      "rpc-version": 17,
      "download-dir": "/downloads",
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
    return .http(statusCode: 200, headers: headers, body: appSessionJSON(safe: safe))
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
@Suite("AppState Endpoint Failover Tests")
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
