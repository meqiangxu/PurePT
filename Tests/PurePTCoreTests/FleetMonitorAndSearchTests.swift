import Foundation
import Testing

@testable import PurePTCore

private final class FleetMockRPCTransport: RPCTransport, @unchecked Sendable {
  typealias Handler =
    @Sendable (URLRequest, String, [String: Any]) async throws -> (
      Int, [String: Any]
    )

  private let lock = NSLock()
  private let handler: Handler
  private(set) var recordedMethods: [String] = []
  private(set) var recordedTorrentGetFields: [[String]] = []

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let arguments = json["arguments"] as? [String: Any] ?? [:]

    lock.withLock {
      recordedMethods.append(method)
      if method == "torrent-get", let fields = arguments["fields"] as? [String] {
        recordedTorrentGetFields.append(fields)
      }
    }

    let (statusCode, payload) = try await handler(request, method, arguments)
    var headers: [String: String] = ["Content-Type": "application/json"]
    if statusCode == 409 {
      headers["X-Transmission-Session-Id"] = "mock-session-id"
    }
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: headers
      )
    )
    let responseData = try JSONSerialization.data(withJSONObject: payload)
    return (responseData, response)
  }
}

@Suite("Fleet Monitor & Cross-Server Search")
struct FleetMonitorAndSearchTests {
  @Test("ServerProfile decodes missing fleetMonitoringEnabled as false and round-trips true")
  func serverProfileFleetMonitoringCodable() throws {
    let legacyJSON = """
      {
        "id": "00000000-0000-0000-0000-000000000010",
        "name": "Legacy NAS",
        "host": "192.168.1.50",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": false,
        "username": ""
      }
      """
    let decoded = try JSONDecoder().decode(
      ServerProfile.self,
      from: Data(legacyJSON.utf8)
    )
    #expect(!decoded.fleetMonitoringEnabled)

    var enabledProfile = decoded
    enabledProfile.fleetMonitoringEnabled = true
    let encoded = try JSONEncoder().encode(enabledProfile)
    let roundTripped = try JSONDecoder().decode(ServerProfile.self, from: encoded)
    #expect(roundTripped.fleetMonitoringEnabled)
  }

  @Test("FleetTorrentSummary and FleetServerSnapshot redact passkeys and derive health")
  func redactionAndHealthDerivation() {
    let summary = FleetTorrentSummary(
      id: TorrentID("abc123"),
      name: "Ubuntu ISO",
      status: .download,
      percentDone: 1.5,
      totalSize: -10,
      rateDownload: 1024,
      rateUpload: -5,
      hasError: true,
      redactedErrorMessage:
        "Tracker https://tracker.example.org/announce?passkey=supersecret123 failed",
      primaryTrackerHost: "tracker.example.org",
      allTrackerHosts: ["tracker.example.org"],
      labels: ["Linux", "Linux"]
    )
    #expect(summary.percentDone == 1.0)
    #expect(summary.totalSize == 0)
    #expect(summary.rateUpload == 0)
    #expect(summary.labels == ["Linux"])
    #expect(summary.redactedErrorMessage?.contains("supersecret123") == false)

    #expect(
      FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: false,
        isConnected: false,
        isPTSafe: nil,
        errorTorrentCount: 0,
        lastErrorMessage: nil
      ) == .unmonitored
    )
    #expect(
      FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: false,
        isPTSafe: nil,
        errorTorrentCount: 0,
        lastErrorMessage: nil
      ) == .connecting
    )
    #expect(
      FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: false,
        isPTSafe: nil,
        errorTorrentCount: 0,
        lastErrorMessage: "Timed out"
      ) == .error
    )
    #expect(
      FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: true,
        isPTSafe: false,
        errorTorrentCount: 0,
        lastErrorMessage: nil
      ) == .warning
    )
    #expect(
      FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: true,
        isConnected: true,
        isPTSafe: true,
        errorTorrentCount: 0,
        lastErrorMessage: nil
      ) == .healthy
    )
  }

  @Test("FleetAggregateSummary uses saturating arithmetic and counts unsafe/offline servers")
  func aggregateSummarySaturationAndCounts() {
    let id1 = UUID()
    let id2 = UUID()
    let id3 = UUID()

    let s1 = FleetServerSnapshot(
      id: id1,
      profileName: "Mac",
      displayAddress: "127.0.0.1:9091",
      isSelected: true,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: Int64.max - 10,
      uploadSpeed: 500,
      activeTorrentCount: 3,
      totalTorrentCount: 10,
      errorTorrentCount: 0,
      isPTSafe: true
    )
    let s2 = FleetServerSnapshot(
      id: id2,
      profileName: "NAS",
      displayAddress: "192.168.1.2:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 100,
      uploadSpeed: 200,
      activeTorrentCount: 1,
      totalTorrentCount: 5,
      errorTorrentCount: 2,
      isPTSafe: false,
      unsafeProtocols: ["DHT"]
    )
    let s3 = FleetServerSnapshot(
      id: id3,
      profileName: "Seedbox",
      displayAddress: "seed.example.com:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .error,
      isConnected: false,
      downloadSpeed: 999,
      uploadSpeed: 999,
      activeTorrentCount: 9,
      totalTorrentCount: 9,
      errorTorrentCount: 0,
      isPTSafe: nil,
      lastErrorMessage: "Connection refused"
    )

    let agg = FleetAggregateSummary.aggregate(from: [s1, s2, s3])
    #expect(agg.totalDownloadSpeed == Int64.max)
    #expect(agg.totalUploadSpeed == 700)
    #expect(agg.activeTorrentCount == 4)
    #expect(agg.totalTorrentCount == 15)
    #expect(agg.errorTorrentCount == 2)
    #expect(agg.connectedServerCount == 2)
    #expect(agg.monitoredServerCount == 3)
    #expect(agg.totalServerCount == 3)
    #expect(agg.unsafeServerCount == 1)
    #expect(agg.offlineServerCount == 1)
  }

  @Test("FleetSearchEngine performs multi-token AND matching across name, tracker, label, error")
  func searchEngineMatchingAndFiltering() {
    let nasID = UUID()
    let seedboxID = UUID()

    let t1 = FleetTorrentSummary(
      id: TorrentID("hash1"),
      name: "Debian 12 Bookworm",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      rateDownload: 0,
      rateUpload: 512,
      hasError: false,
      primaryTrackerHost: "linuxtracker.org",
      allTrackerHosts: ["linuxtracker.org"],
      labels: ["ISO"]
    )
    let t2 = FleetTorrentSummary(
      id: TorrentID("hash2"),
      name: "Arch Linux 2026",
      status: .download,
      percentDone: 0.4,
      totalSize: 2_000,
      rateDownload: 2048,
      rateUpload: 0,
      hasError: true,
      redactedErrorMessage: "Unregistered torrent",
      primaryTrackerHost: "archtracker.org",
      allTrackerHosts: ["archtracker.org"],
      labels: ["Rolling"]
    )

    let snapshots = [
      FleetServerSnapshot(
        id: nasID,
        profileName: "NAS",
        displayAddress: "192.168.1.2:9091",
        isSelected: true,
        isMonitoringEnabled: true,
        health: .healthy,
        isConnected: true,
        downloadSpeed: 0,
        uploadSpeed: 512,
        activeTorrentCount: 1,
        totalTorrentCount: 1,
        errorTorrentCount: 0,
        isPTSafe: true,
        torrentSummaries: [t1]
      ),
      FleetServerSnapshot(
        id: seedboxID,
        profileName: "Seedbox",
        displayAddress: "seed.example.com:9091",
        isSelected: false,
        isMonitoringEnabled: true,
        health: .warning,
        isConnected: true,
        downloadSpeed: 2048,
        uploadSpeed: 0,
        activeTorrentCount: 1,
        totalTorrentCount: 1,
        errorTorrentCount: 1,
        isPTSafe: true,
        torrentSummaries: [t2]
      ),
    ]

    let multiToken = FleetSearchEngine.search(
      query: "debian linuxtracker",
      in: snapshots,
      locale: Locale(identifier: "en_US")
    )
    #expect(multiToken.count == 1)
    #expect(multiToken.first?.profileID == nasID)
    #expect(multiToken.first?.torrent.id == t1.id)

    let errorOnly = FleetSearchEngine.search(
      query: "",
      in: snapshots,
      errorsOnly: true
    )
    #expect(errorOnly.count == 1)
    #expect(errorOnly.first?.torrent.id == t2.id)

    let serverScoped = FleetSearchEngine.search(
      query: "Rolling",
      in: snapshots,
      serverFilterID: nasID
    )
    #expect(serverScoped.isEmpty)
  }

  @Test("TransmissionRPCClient.getFleetTorrentSummaries requests 12 fields and redacts errors")
  func rpcClientFleetSummaries() async throws {
    let transport = FleetMockRPCTransport { _, method, _ in
      switch method {
      case "torrent-get":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 7,
                  "hashString": "deadbeef",
                  "name": "Movie.2026",
                  "status": 4,
                  "percentDone": 0.5,
                  "totalSize": 10000,
                  "rateDownload": 500,
                  "rateUpload": 100,
                  "error": 2,
                  "errorString": "https://pt.site/announce?passkey=secret999 rejected",
                  "trackerStats": [],
                  "labels": ["4K"],
                ]
              ]
            ],
          ]
        )
      default:
        return (200, ["result": "success", "arguments": [:]])
      }
    }

    let client = TransmissionRPCClient(
      profile: ServerProfile(name: "NAS", host: "192.168.1.2", port: 9091),
      transport: transport
    )
    let summaries = try await client.getFleetTorrentSummaries()
    #expect(summaries.count == 1)
    #expect(summaries.first?.redactedErrorMessage?.contains("secret999") == false)
    #expect(
      transport.recordedTorrentGetFields.first == TransmissionRPCClient.fleetSummaryTorrentFields)
    #expect(TransmissionRPCClient.fleetSummaryTorrentFields.count == 12)
  }

  @Test("FleetMonitor isolates failures, enforces PT Safe Mode, and clamps polling intervals")
  func fleetMonitorIsolationAndPTSafe() async throws {
    #expect(FleetMonitor.sanitizePollingInterval(.nan) == FleetMonitor.defaultPollingInterval)
    #expect(FleetMonitor.sanitizePollingInterval(1.0) == FleetMonitor.minPollingInterval)
    #expect(FleetMonitor.sanitizePollingInterval(999.0) == FleetMonitor.maxPollingInterval)

    let activeID = UUID()
    let nasID = UUID()
    let badID = UUID()

    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "192.168.1.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let bad = ServerProfile(
      id: badID,
      name: "Offline",
      host: "192.168.1.250",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let transport = FleetMockRPCTransport { request, method, _ in
      if request.url?.host == "192.168.1.250" {
        throw URLError(.timedOut)
      }
      switch method {
      case "session-stats":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 2,
              "downloadSpeed": 4096,
              "pausedTorrentCount": 1,
              "torrentCount": 3,
              "uploadSpeed": 1024,
            ],
          ]
        )
      case "torrent-get":
        return (200, ["result": "success", "arguments": ["torrents": []]])
      case "session-get":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "version": "4.0.5",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
        )
      case "session-set":
        return (200, ["result": "success", "arguments": [:]])
      default:
        return (200, ["result": "success", "arguments": [:]])
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.reconcile(
      profiles: [active, nas, bad],
      selectedProfileID: activeID,
      isRunning: false
    )
    let results = await monitor.pollAllMonitoredOnce(
      profiles: [active, nas, bad],
      selectedProfileID: activeID
    )
    #expect(results[activeID] == nil)
    #expect(results[nasID]?.isConnected == true)
    #expect(results[nasID]?.health == .healthy)
    #expect(results[nasID]?.isPTSafe == true)
    #expect(results[badID]?.isConnected == false)
    #expect(results[badID]?.health == .error)

    let updatedConfig = try await monitor.enforcePTSafeMode(for: nas)
    #expect(updatedConfig.isPTSafe)
    #expect(transport.recordedMethods.contains("session-set"))
  }

  @Test("FleetMonitor.defaultSession disables shared HTTP cookie storage")
  func fleetMonitorDefaultSessionDisablesCookies() {
    let config = FleetMonitor.defaultSession.configuration
    #expect(config.httpCookieStorage == nil)
    #expect(config.httpCookieAcceptPolicy == .never)
    #expect(!config.httpShouldSetCookies)
  }

  @Test("FleetMonitor polls mixed Transmission and qBittorrent profiles with isolated SIDs")
  func mixedEngineFleetMonitorAndSafeMode() async throws {
    let activeID = UUID()
    let trID = UUID()
    let qb1ID = UUID()
    let qb2ID = UUID()

    let active = ServerProfile(id: activeID, name: "Local", host: "127.0.0.1", port: 9091)
    let trProfile = ServerProfile(
      id: trID,
      name: "TR Box",
      host: "10.0.0.10",
      port: 9091,
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    let qbProfile1 = ServerProfile(
      id: qb1ID,
      name: "qB Box 1",
      host: "10.0.0.20",
      port: 8080,
      rpcPath: "/api/v2",
      username: "admin1",
      password: "pw1",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let qbProfile2 = ServerProfile(
      id: qb2ID,
      name: "qB Box 2",
      host: "10.0.0.21",
      port: 8080,
      rpcPath: "/api/v2",
      username: "admin2",
      password: "pw2",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )

    final class MixedTransport: RPCTransport, @unchecked Sendable {
      private let lock = NSLock()
      private(set) var cookiesByHost: [String: [String]] = [:]
      private(set) var qbSetPrefsBodies: [String] = []
      private(set) var trMethods: [String] = []

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let host = url.host ?? ""
        let path = url.path
        if let cookie = request.value(forHTTPHeaderField: "Cookie") {
          lock.withLock {
            cookiesByHost[host, default: []].append(cookie)
          }
        }
        let response = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: path.hasSuffix("/auth/login")
              ? ["Set-Cookie": "SID=sid-\(host); Path=/; HttpOnly"]
              : ["Content-Type": "application/json"]
          )
        )

        if host == "10.0.0.10" {
          let body = request.httpBody ?? Data()
          let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
          let method = json["method"] as? String ?? ""
          lock.withLock { trMethods.append(method) }
          switch method {
          case "session-stats":
            let payload: [String: Any] = [
              "result": "success",
              "arguments": [
                "activeTorrentCount": 1,
                "downloadSpeed": 1000,
                "pausedTorrentCount": 0,
                "torrentCount": 1,
                "uploadSpeed": 2000,
              ],
            ]
            return (try JSONSerialization.data(withJSONObject: payload), response)
          case "torrent-get":
            let payload: [String: Any] = [
              "result": "success",
              "arguments": [
                "torrents": [
                  [
                    "id": 1,
                    "hashString": "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
                    "name": "TR Release",
                    "status": 6,
                    "percentDone": 1.0,
                    "totalSize": 1024,
                    "rateDownload": 0,
                    "rateUpload": 2000,
                    "error": 0,
                    "errorString": "",
                    "labels": ["tr"],
                    "trackerStats": [],
                  ]
                ]
              ],
            ]
            return (try JSONSerialization.data(withJSONObject: payload), response)
          case "session-get":
            let payload: [String: Any] = [
              "result": "success",
              "arguments": [
                "version": "4.0.6",
                "rpc-version": 17,
                "download-dir": "/downloads",
                "dht-enabled": false,
                "pex-enabled": false,
                "lpd-enabled": false,
              ],
            ]
            return (try JSONSerialization.data(withJSONObject: payload), response)
          default:
            return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
          }
        }

        if path.hasSuffix("/auth/login") {
          return (Data("Ok.".utf8), response)
        }
        if path.hasSuffix("/app/setPreferences") {
          let bodyStr = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
          lock.withLock { qbSetPrefsBodies.append(bodyStr) }
          return (Data(), response)
        }
        if path.hasSuffix("/app/preferences") {
          let prefs = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
          return (Data(prefs.utf8), response)
        }
        if path.hasSuffix("/transfer/speedLimitsMode") {
          return (Data("0".utf8), response)
        }
        if path.hasSuffix("/app/webapiVersion") {
          return (Data("2.11.0".utf8), response)
        }
        if path.hasSuffix("/app/version") {
          return (Data("v5.0.0".utf8), response)
        }
        if path.hasSuffix("/transfer/info") {
          let json = """
            {
              "dl_info_speed": 500,
              "up_info_speed": 1500,
              "dl_info_data": 5000,
              "up_info_data": 15000,
              "connection_status": "connected"
            }
            """
          return (Data(json.utf8), response)
        }
        if path.hasSuffix("/torrents/info") {
          let json = """
            [
              {
                "hash": "bbbb1111cccc2222dddd3333eeee4444ffff5555",
                "name": "qB Release \(host)",
                "state": "uploading",
                "progress": 1.0,
                "size": 2048,
                "dlspeed": 0,
                "upspeed": 1500,
                "tracker": "https://tracker.example.org/announce?passkey=secret",
                "tags": "qb"
              }
            ]
            """
          return (Data(json.utf8), response)
        }
        return (Data("{}".utf8), response)
      }
    }

    let transport = MixedTransport()
    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    let allProfiles = [active, trProfile, qbProfile1, qbProfile2]
    await monitor.reconcile(profiles: allProfiles, selectedProfileID: activeID, isRunning: false)

    let updates = await monitor.pollAllMonitoredUpdatesOnce(
      profiles: allProfiles,
      selectedProfileID: activeID
    )
    #expect(updates.count == 3)
    #expect(updates[trID]?.snapshot.health == .healthy)
    #expect(updates[qb1ID]?.snapshot.health == .healthy)
    #expect(updates[qb2ID]?.snapshot.health == .healthy)

    let snapshots = updates.values.map(\.snapshot)
    let searchHits = FleetSearchEngine.search(query: "Release", in: snapshots)
    #expect(searchHits.count == 3)

    // Verify qB1 and qB2 never shared SID cookies
    #expect(transport.cookiesByHost["10.0.0.20"]?.allSatisfy { $0 == "SID=sid-10.0.0.20" } == true)
    #expect(transport.cookiesByHost["10.0.0.21"]?.allSatisfy { $0 == "SID=sid-10.0.0.21" } == true)

    _ = try await monitor.enforcePTSafeMode(for: trProfile)
    _ = try await monitor.enforcePTSafeMode(for: qbProfile1)
    #expect(transport.trMethods.contains("session-set"))
    #expect(
      transport.qbSetPrefsBodies.contains {
        $0.contains("dht") && $0.contains("lsd") && $0.contains("pex")
      }
    )
  }

  @Test("FleetMonitor fails closed on getSession error and retries on next tick")
  func failClosedSessionFetchAndImmediateRetry() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.30",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    final class SessionToggleTransport: RPCTransport, @unchecked Sendable {
      private let lock = NSLock()
      private var failSessionGet = false
      private var reportUnsafe = false
      private(set) var sessionGetCount = 0

      func setState(failSessionGet: Bool, reportUnsafe: Bool) {
        lock.withLock {
          self.failSessionGet = failSessionGet
          self.reportUnsafe = reportUnsafe
        }
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let body = request.httpBody ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let method = json["method"] as? String ?? ""
        let response = try #require(
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        )
        switch method {
        case "session-stats":
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 0,
              "downloadSpeed": 0,
              "pausedTorrentCount": 0,
              "torrentCount": 0,
              "uploadSpeed": 0,
            ],
          ]
          return (try JSONSerialization.data(withJSONObject: payload), response)
        case "torrent-get":
          return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), response)
        case "session-get":
          let (shouldFail, unsafe) = lock.withLock {
            sessionGetCount += 1
            return (failSessionGet, reportUnsafe)
          }
          if shouldFail {
            throw URLError(.timedOut)
          }
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": unsafe,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
          return (try JSONSerialization.data(withJSONObject: payload), response)
        default:
          return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
        }
      }

      func getCount() -> Int {
        lock.withLock { sessionGetCount }
      }
    }

    let transport = SessionToggleTransport()
    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.reconcile(profiles: [active, nas], selectedProfileID: activeID, isRunning: false)

    // Tick 1: session-get succeeds with isPTSafe == true
    let tick1 = await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    #expect(tick1?.snapshot.isPTSafe == true)
    #expect(transport.getCount() == 1)

    // Tick 2: session-get fails -> must NOT carry forward isPTSafe == true
    transport.setState(failSessionGet: true, reportUnsafe: false)
    let tick2 = await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    #expect(tick2?.snapshot.isPTSafe == nil)
    #expect(transport.getCount() == 2)

    // Tick 3: even with forceSessionFetch == false, needsSessionRefresh retries session-get!
    transport.setState(failSessionGet: false, reportUnsafe: true)
    let tick3 = await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false)
    #expect(transport.getCount() == 3)
    #expect(tick3?.snapshot.isPTSafe == false)

    // Tick 4: unsafe server fails session-get -> preserves isPTSafe == false and retries next tick
    transport.setState(failSessionGet: true, reportUnsafe: false)
    let tick4 = await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    #expect(tick4?.snapshot.isPTSafe == false)
    #expect(transport.getCount() == 4)

    transport.setState(failSessionGet: false, reportUnsafe: false)
    let tick5 = await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false)
    #expect(transport.getCount() == 5)
    #expect(tick5?.snapshot.isPTSafe == true)
  }

  @Test("FleetMonitor rejects stale enforcePTSafeMode and pollProfileUpdateOnce across reconcile")
  func generationAndEndpointRaceProtection() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Local", host: "127.0.0.1", port: 9091)
    let nasV1 = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.40",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let nasV2 = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.41",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    actor Gate {
      private var enteredContinuation: CheckedContinuation<Void, Never>?
      private var releaseContinuation: CheckedContinuation<Void, Never>?
      private var hasEntered = false
      private var isReleased = false

      func waitAndSignal() async {
        hasEntered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        if !isReleased {
          await withCheckedContinuation { cont in
            releaseContinuation = cont
          }
        }
      }

      func waitUntilEntered() async {
        if hasEntered { return }
        await withCheckedContinuation { cont in
          enteredContinuation = cont
        }
      }

      func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
      }
    }

    let gate = Gate()
    final class GatedTransport: RPCTransport, @unchecked Sendable {
      let gate: Gate
      init(gate: Gate) { self.gate = gate }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        if url.host == "10.0.0.40" {
          await gate.waitAndSignal()
        }
        let response = try #require(
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        )
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
      }
    }

    let transport = GatedTransport(gate: gate)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.reconcile(
      profiles: [active, nasV1],
      selectedProfileID: activeID,
      isRunning: false
    )

    let enforceTask = Task {
      try await monitor.enforcePTSafeMode(for: nasV1)
    }
    await gate.waitUntilEntered()
    await monitor.reconcile(
      profiles: [active, nasV2],
      selectedProfileID: activeID,
      isRunning: false
    )
    await gate.release()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await enforceTask.value
    }

    // Also test pollProfileUpdateOnce returning nil on generation mismatch
    let gate2 = Gate()
    let monitor2 = FleetMonitor(transport: GatedTransport(gate: gate2), requestTimeout: 2.0)
    await monitor2.reconcile(
      profiles: [active, nasV1],
      selectedProfileID: activeID,
      isRunning: false
    )
    let pollTask = Task {
      await monitor2.pollProfileUpdateOnce(nasV1, forceSessionFetch: true)
    }
    await gate2.waitUntilEntered()
    await monitor2.reconcile(
      profiles: [active, nasV2],
      selectedProfileID: activeID,
      isRunning: false
    )
    await gate2.release()
    let pollResult = await pollTask.value
    #expect(pollResult == nil)
  }

  @Test("FleetMonitor cancellation does not emit error(\"cancelled\") snapshot")
  func cancellationProducesNoCancelledErrorSnapshot() async {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.50",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    final class HangingTransport: RPCTransport, @unchecked Sendable {
      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await Task.sleep(for: .seconds(5))
        throw CancellationError()
      }
    }

    let monitor = FleetMonitor(transport: HangingTransport(), requestTimeout: 5.0)
    await monitor.reconcile(profiles: [active, nas], selectedProfileID: activeID, isRunning: false)

    let task = Task {
      await monitor.pollAllMonitoredUpdatesOnce(
        profiles: [active, nas], selectedProfileID: activeID)
    }
    try? await Task.sleep(for: .milliseconds(30))
    task.cancel()
    let result = await task.value
    #expect(result.isEmpty)

    let cached = await monitor.cachedSnapshots()
    #expect(cached[nasID]?.health == .connecting)
    #expect(cached[nasID]?.lastErrorMessage == nil)
  }

  @Test("BackendCapabilities matrix and TurtleSchedulePreset mapping")
  func backendCapabilitiesAndTurtleSchedulePresets() {
    let tr = BackendCapabilities.forEngine(.transmission)
    #expect(tr.supportsLocationChangeWithoutMove)
    #expect(tr.supportsTorrentBandwidthPriority)
    #expect(tr.supportsHonorsSessionLimits)
    #expect(tr.supportedFilePriorities == [.low, .normal, .high])
    #expect(tr.supportsSeparateSeedQueueToggle)
    #expect(tr.supportsArbitraryTurtleScheduleDays)

    let qb = BackendCapabilities.forEngine(.qbittorrent)
    #expect(!qb.supportsLocationChangeWithoutMove)
    #expect(!qb.supportsTorrentBandwidthPriority)
    #expect(!qb.supportsHonorsSessionLimits)
    #expect(qb.supportedFilePriorities == [.normal, .high])
    #expect(!qb.supportsSeparateSeedQueueToggle)
    #expect(!qb.supportsArbitraryTurtleScheduleDays)

    #expect(EngineKind.qbittorrent.capabilities == qb)
    #expect(ServerProfile.defaultLocal.capabilities == tr)

    for preset in TurtleSchedulePreset.allCases {
      #expect(TurtleSchedulePreset.nearest(for: preset.scheduleDays) == preset)
    }
    #expect(TurtleSchedulePreset.nearest(for: []) == .everyDay)
    #expect(TurtleSchedulePreset.nearest(for: [.monday, .wednesday]) == .weekdays)
    #expect(TurtleSchedulePreset.nearest(for: [.saturday, .sunday]) == .weekends)
  }

  @Test("FleetServerTelemetry and FleetAggregateSummary parity with snapshots")
  func fleetTelemetryAndAggregateParity() {
    let profileTR = ServerProfile(
      name: "TR",
      host: "127.0.0.1",
      port: 9091,
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    let profileQB = ServerProfile(
      name: "qB",
      host: "10.0.0.5",
      port: 8080,
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let snap1 = FleetServerSnapshot(
      id: profileTR.id,
      profileName: profileTR.name,
      displayAddress: profileTR.displayAddress,
      engine: profileTR.engine,
      isSelected: true,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 1024,
      uploadSpeed: 2048,
      activeTorrentCount: 3,
      totalTorrentCount: 10,
      errorTorrentCount: 0,
      isPTSafe: true
    )
    let snap2 = FleetServerSnapshot.connecting(for: profileQB, isSelected: false)
    #expect(snap1.engine == .transmission)
    #expect(snap2.engine == .qbittorrent)

    let tel1 = FleetServerTelemetry(snapshot: snap1)
    let tel2 = FleetServerTelemetry.connecting(for: profileQB, isSelected: false)
    #expect(tel1.engine == .transmission)
    #expect(tel2.engine == .qbittorrent)

    let aggFromSnapshots = FleetAggregateSummary.aggregate(from: [snap1, snap2])
    let aggFromTelemetry = FleetAggregateSummary.aggregate(from: [tel1, tel2])
    #expect(aggFromSnapshots == aggFromTelemetry)
    #expect(aggFromTelemetry.connectedServerCount == 1)
    #expect(aggFromTelemetry.totalServerCount == 2)
  }

  @Test("FleetSearchEngine folds diacritics, full-width text, and buckets empty queries")
  func fleetSearchFoldingAndEmptyQueryBucketing() {
    let profileID = UUID()
    let t1 = FleetTorrentSummary(
      id: TorrentID("aaa"),
      name: "Café Soundtrack FLAC",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 500,
      hasError: false,
      primaryTrackerHost: "tracker.example",
      allTrackerHosts: ["tracker.example"],
      labels: ["ＡＢＣ"]
    )
    let t2 = FleetTorrentSummary(
      id: TorrentID("bbb"),
      name: "Broken Release",
      status: .stopped,
      percentDone: 0.5,
      totalSize: 2000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: true,
      redactedErrorMessage: "Tracker error"
    )
    let snapshot = FleetServerSnapshot(
      id: profileID,
      profileName: "Seedbox",
      displayAddress: "10.0.0.2:9091",
      engine: .transmission,
      isSelected: true,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 500,
      activeTorrentCount: 1,
      totalTorrentCount: 2,
      errorTorrentCount: 1,
      isPTSafe: true,
      torrentSummaries: [t1, t2]
    )

    let cafeMatches = FleetSearchEngine.search(query: "cafe abc", in: [snapshot])
    #expect(cafeMatches.count == 1)
    #expect(cafeMatches.first?.torrent.id == t1.id)

    let emptyMatches = FleetSearchEngine.search(query: "", in: [snapshot], limit: 1)
    #expect(emptyMatches.count == 1)
    #expect(emptyMatches.first?.torrent.id == t2.id)
  }

  @Test("PayloadCollisionDetector detects hash, root, file, and prefix collisions")
  func payloadCollisionDetectorParity() {
    func makeTorrent(
      id: String,
      transmissionID: Int,
      name: String,
      hashString: String,
      downloadDir: String,
      totalSize: Int64,
      files: [TorrentFile] = []
    ) -> Torrent {
      Torrent(
        id: TorrentID(id),
        transmissionID: transmissionID,
        name: name,
        status: .seed,
        percentDone: 1.0,
        totalSize: totalSize,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 0,
        uploadRatio: 1.0,
        uploadedEver: totalSize,
        downloadedEver: totalSize,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: downloadDir,
        addedDate: 1_700_000_000,
        files: files,
        hashString: hashString,
        isPrivate: true
      )
    }

    let target = makeTorrent(
      id: "hash-target",
      transmissionID: 1,
      name: "Movie.Pack",
      hashString: "AABBCC",
      downloadDir: "/data/movies",
      totalSize: 5000,
      files: [
        TorrentFile(name: "Movie.Pack/feature.mkv", length: 5000, bytesCompleted: 5000)
      ]
    )
    let sameHash = makeTorrent(
      id: "hash-dup",
      transmissionID: 2,
      name: "Other.Name",
      hashString: "aabbcc",
      downloadDir: "/other",
      totalSize: 5000
    )
    let sameFile = makeTorrent(
      id: "hash-file",
      transmissionID: 3,
      name: "Movie.Pack",
      hashString: "112233",
      downloadDir: "/data/movies",
      totalSize: 5000,
      files: [
        TorrentFile(name: "Movie.Pack/feature.mkv", length: 5000, bytesCompleted: 5000)
      ]
    )
    let unloadedPrefix = makeTorrent(
      id: "hash-unloaded",
      transmissionID: 4,
      name: "Movie.Pack",
      hashString: "445566",
      downloadDir: "/data/movies",
      totalSize: 5000
    )
    let unrelated = makeTorrent(
      id: "hash-unrelated",
      transmissionID: 5,
      name: "Unrelated.ISO",
      hashString: "998877",
      downloadDir: "/data/linux",
      totalSize: 1000
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, sameHash, sameFile, unloadedPrefix, unrelated]
    )
    #expect(report.collisions.count == 3)
    let byID = Dictionary(uniqueKeysWithValues: report.collisions.map { ($0.id, $0) })
    #expect(byID[sameHash.id]?.reasons.contains(.matchingInfoHash) == true)
    #expect(
      byID[sameFile.id]?.reasons.contains(
        .overlappingFilePaths(samplePaths: ["/data/movies/Movie.Pack/feature.mkv"], totalCount: 1)
      ) == true
    )
    #expect(
      byID[unloadedPrefix.id]?.reasons.contains(.identicalPayloadPath("/data/movies/Movie.Pack"))
        == true)
    #expect(byID[unrelated.id] == nil)
  }

  @Test("runPollingLoop, setOnSnapshotUpdated, setPausedInBackground, and stopAll lifecycle")
  func fleetMonitorLifecycleAndPauseResume() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.2",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let transport = FleetMockRPCTransport { _, _, _ in
      (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 1,
            "downloadSpeed": 512,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 128,
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "torrents": [],
          ],
        ]
      )
    }

    let callbackCount = CoreLockedCounter()
    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.setOnSnapshotUpdated { snapshot in
      if snapshot.id == nasID && snapshot.isConnected {
        callbackCount.increment()
      }
    }

    await monitor.reconcile(
      profiles: [active, nas],
      selectedProfileID: activeID,
      isRunning: true
    )
    for _ in 0..<100 where callbackCount.value < 1 {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(callbackCount.value >= 1)
    #expect(await monitor.cachedSnapshots()[nasID]?.isConnected == true)

    await monitor.setPausedInBackground(true)
    let cachedWhilePaused = await monitor.cachedSnapshots()
    #expect(cachedWhilePaused[nasID]?.isConnected == true)

    let beforeResume = callbackCount.value
    await monitor.setPausedInBackground(false)
    for _ in 0..<100 where callbackCount.value <= beforeResume {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(callbackCount.value > beforeResume)

    await monitor.stopAll()
    #expect(await monitor.cachedSnapshots().isEmpty)
  }

  @Test("disconnectedBackoffSchedule and failure-to-healthy recovery")
  func fleetMonitorBackoffAndRecovery() async {
    #expect(FleetMonitor.disconnectedBackoffSchedule == [15.0, 30.0, 60.0, 120.0])

    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.5",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let shouldFail = CoreLockedFlag(true)
    let transport = FleetMockRPCTransport { _, _, _ in
      if shouldFail.value {
        throw URLError(.cannotConnectToHost)
      }
      return (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 0,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 0,
            "uploadSpeed": 0,
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "torrents": [],
          ],
        ]
      )
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.reconcile(profiles: [active, nas], selectedProfileID: activeID, isRunning: false)

    let failed = await monitor.pollProfileOnce(nas, forceSessionFetch: true)
    #expect(failed.health == .error)
    #expect(!failed.isConnected)
    #expect(failed.lastErrorMessage != nil)

    shouldFail.set(false)
    let recovered = await monitor.pollProfileOnce(nas, forceSessionFetch: true)
    #expect(recovered.health == .healthy)
    #expect(recovered.isConnected)
    #expect(recovered.lastErrorMessage == nil)
  }

  @Test("Generation-race discards stale poll and name-only reconcile preserves snapshot")
  func fleetMonitorGenerationRaceAndRename() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nasInitial = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let nasChangedHost = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.11",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let gate = CoreAsyncGate()
    let started = CoreAsyncSignal()
    let transport = AsyncFleetMockRPCTransport { request in
      if request.url?.host == "10.0.0.10" {
        await started.signal()
        await gate.wait()
      }
      return (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 1,
            "downloadSpeed": 100,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 50,
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "torrents": [],
          ],
        ]
      )
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.reconcile(
      profiles: [active, nasInitial],
      selectedProfileID: activeID,
      isRunning: false
    )
    let staleTask = Task {
      await monitor.pollProfileOnce(nasInitial, forceSessionFetch: true)
    }
    await started.wait()

    await monitor.reconcile(
      profiles: [active, nasChangedHost],
      selectedProfileID: activeID,
      isRunning: false
    )
    #expect(await monitor.cachedSnapshots()[nasID]?.health == .connecting)

    await gate.open()
    _ = await staleTask.value
    #expect(await monitor.cachedSnapshots()[nasID]?.health == .connecting)

    // Now poll the new endpoint, then verify name-only reconcile preserves stats.
    _ = await monitor.pollProfileOnce(nasChangedHost, forceSessionFetch: true)
    #expect(await monitor.cachedSnapshots()[nasID]?.health == .healthy)

    var renamed = nasChangedHost
    renamed.name = "NAS Renamed"
    let updatedNames = CoreLockedFlag(false)
    await monitor.setOnSnapshotUpdated { snapshot in
      if snapshot.id == nasID && snapshot.profileName == "NAS Renamed" {
        updatedNames.set(true)
      }
    }
    await monitor.reconcile(
      profiles: [active, renamed],
      selectedProfileID: activeID,
      isRunning: false
    )
    let cachedAfterRename = await monitor.cachedSnapshots()[nasID]
    #expect(cachedAfterRename?.profileName == "NAS Renamed")
    #expect(cachedAfterRename?.isConnected == true)
    #expect(updatedNames.value)
  }

  @Test("tickCount % 4 == 0 controls session-get cadence in runPollingLoop")
  func fleetMonitorSessionRefreshCadence() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.20",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let sessionGetCount = CoreLockedCounter()
    let snapshotCount = CoreLockedCounter()
    let transport = FleetMockRPCTransport { _, method, _ in
      if method == "session-get" {
        sessionGetCount.increment()
      }
      return (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 0,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 0,
            "uploadSpeed": 0,
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "torrents": [],
          ],
        ]
      )
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 2.0)
    await monitor.setOnSnapshotUpdated { snapshot in
      if snapshot.id == nasID && snapshot.isConnected {
        snapshotCount.increment()
      }
    }
    await monitor.reconcile(profiles: [active, nas], selectedProfileID: activeID, isRunning: false)

    // Tick 1: forceSessionFetch = true -> sessionGetCount == 1
    _ = await monitor.pollProfileOnce(nas, forceSessionFetch: true)
    #expect(sessionGetCount.value == 1)

    // Start loop at tickCount == 1 -> next tick is 2 (2 % 4 != 0) -> no session-get
    let snapshotsBeforeLoop = snapshotCount.value
    await monitor.reconcile(
      profiles: [active, nas],
      selectedProfileID: activeID,
      isRunning: true
    )
    for _ in 0..<100 where snapshotCount.value <= snapshotsBeforeLoop {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(sessionGetCount.value == 1)

    // Pause, advance tickCount from 2 -> 3 -> 4 via two pollProfileOnce(false) calls, then resume
    await monitor.setPausedInBackground(true)
    _ = await monitor.pollProfileOnce(nas, forceSessionFetch: false)
    _ = await monitor.pollProfileOnce(nas, forceSessionFetch: false)
    let beforeResumeSnapshots = snapshotCount.value
    await monitor.setPausedInBackground(false)
    for _ in 0..<100 where snapshotCount.value <= beforeResumeSnapshots {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(sessionGetCount.value == 2)
    await monitor.stopAll()
  }

  @Test("qBittorrent fleet profile metadata, endpoint differentiation, and FleetSearchEngine")
  func qbitFleetProfileAndSearch() async throws {
    let profile = ServerProfile(
      name: "qBit Seedbox",
      host: "qb.example.com",
      port: 8080,
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let encoded = try JSONEncoder().encode(profile)
    let decoded = try JSONDecoder().decode(ServerProfile.self, from: encoded)
    #expect(decoded.engine == .qbittorrent)
    #expect(decoded.fleetMonitoringEnabled)

    var transProfile = profile
    transProfile.engine = .transmission
    #expect(!profile.matchesEndpoint(of: transProfile))

    let t1 = Torrent(
      id: TorrentID(String(repeating: "a", count: 40)),
      name: "Debian.12.qBit",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4096,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 2048,
      uploadRatio: 2.0,
      uploadedEver: 8192,
      downloadedEver: 4096,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 100,
      trackerStats: [],
      files: [],
      fileStats: [],
      labels: ["linux"]
    )

    let snapshot = FleetServerSnapshot(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.displayAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 2048,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      torrentSummaries: [FleetTorrentSummary(torrent: t1)]
    )

    let summary = FleetAggregateSummary.aggregate(from: [snapshot])
    #expect(summary.totalTorrentCount == 1)
    #expect(summary.totalUploadSpeed == 2048)

    let hits = FleetSearchEngine.search(query: "Debian", in: [snapshot])
    #expect(hits.count == 1)
    #expect(hits.first?.profileID == profile.id)
    #expect(hits.first?.torrent.id == t1.id)
  }

  @Test("runPollingLoop recovers with backoff from transient URLError(.cancelled)")
  func transientTransportCancellationRecoversWithBackoff() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.42",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let shouldCancel = CoreLockedFlag(true)
    let sleepController = TestSleepController()
    let transport = FleetMockRPCTransport { _, _, _ in
      if shouldCancel.value {
        throw URLError(.cancelled)
      }
      return (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 2,
            "downloadSpeed": 2048,
            "pausedTorrentCount": 0,
            "torrentCount": 2,
            "uploadSpeed": 1024,
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "torrents": [],
          ],
        ]
      )
    }

    let monitor = FleetMonitor(
      transport: transport,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepController.sleep($0) }
    )
    await monitor.reconcile(
      profiles: [active, nas],
      selectedProfileID: activeID,
      isRunning: true
    )

    try await sleepController.waitForSleepCount(1)
    #expect(sleepController.recordedDelays == [FleetMonitor.disconnectedBackoffSchedule[0]])
    #expect(await monitor.activeTaskID(for: nasID) != nil)
    let failed = await monitor.cachedSnapshots()[nasID]
    #expect(failed?.health == .error)
    #expect(failed?.isConnected == false)
    #expect(failed?.lastErrorMessage != nil)

    shouldCancel.set(false)
    sleepController.releaseAll()

    try await sleepController.waitForSleepCount(2)
    #expect(
      sleepController.recordedDelays == [
        FleetMonitor.disconnectedBackoffSchedule[0],
        FleetMonitor.defaultPollingInterval,
      ]
    )
    let recovered = await monitor.cachedSnapshots()[nasID]
    #expect(recovered?.health == .healthy)
    #expect(recovered?.isConnected == true)
    #expect(recovered?.isPTSafe == true)
    #expect(recovered?.lastErrorMessage == nil)
    #expect(recovered?.downloadSpeed == 2048)

    await monitor.stopAll()
    #expect(await monitor.activeTaskID(for: nasID) == nil)
  }

  @Test("runPollingLoop treats transient session URLError(.cancelled) as failed refresh")
  func transientSessionCancellationFailsClosedAndRetries() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.43",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let phase = CoreLockedCounter()
    let sessionGetCount = CoreLockedCounter()
    let sleepController = TestSleepController()
    let transport = FleetMockRPCTransport { _, method, _ in
      let currentPhase = phase.value
      if method == "session-get" {
        sessionGetCount.increment()
        if currentPhase == 1 {
          throw URLError(.cancelled)
        }
        let dhtEnabled = currentPhase == 0
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "version": "4.0.5",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": dhtEnabled,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
        )
      }
      return (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 1,
            "downloadSpeed": 512,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 256,
            "torrents": [],
          ],
        ]
      )
    }

    let monitor = FleetMonitor(
      transport: transport,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepController.sleep($0) }
    )
    await monitor.reconcile(
      profiles: [active, nas],
      selectedProfileID: activeID,
      isRunning: true
    )

    // Tick 0 (initial): session-get #1 returns unsafe (dht-enabled: true).
    try await sleepController.waitForSleepCount(1)
    #expect(sessionGetCount.value == 1)
    let initial = await monitor.cachedSnapshots()[nasID]
    #expect(initial?.isConnected == true)
    #expect(initial?.isPTSafe == false)

    // Advance tickCount from 1 to 4 while paused so the next loop tick fetches session-get.
    await monitor.setPausedInBackground(true)
    _ = await monitor.pollProfileOnce(nas, forceSessionFetch: false)
    _ = await monitor.pollProfileOnce(nas, forceSessionFetch: false)
    _ = await monitor.pollProfileOnce(nas, forceSessionFetch: false)
    #expect(sessionGetCount.value == 1)

    // Resume at tick 4 with session-get throwing URLError(.cancelled) while !Task.isCancelled.
    phase.increment()
    await monitor.setPausedInBackground(false)

    try await sleepController.waitForSleepCount(2)
    #expect(sessionGetCount.value == 2)
    #expect(await monitor.activeTaskID(for: nasID) != nil)
    let afterSessionCancel = await monitor.cachedSnapshots()[nasID]
    #expect(afterSessionCancel?.isConnected == true)
    #expect(afterSessionCancel?.isPTSafe == false)

    // Next tick retries session-get immediately (needsSessionRefresh stayed true) and recovers.
    phase.increment()
    sleepController.releaseAll()
    try await sleepController.waitForSleepCount(3)
    #expect(sessionGetCount.value == 3)
    let recovered = await monitor.cachedSnapshots()[nasID]
    #expect(recovered?.health == .healthy)
    #expect(recovered?.isConnected == true)
    #expect(recovered?.isPTSafe == true)

    await monitor.stopAll()
    #expect(await monitor.activeTaskID(for: nasID) == nil)
  }

  @Test("runPollingLoop defer does not clear replacement task after pause and resume")
  func pollingLoopDeferPreservesReplacementTask() async throws {
    let activeID = UUID()
    let nasID = UUID()
    let active = ServerProfile(id: activeID, name: "Active", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      id: nasID,
      name: "NAS",
      host: "10.0.0.44",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let firstTaskEntered = TestBoundedSignal()
    let releaseFirstTask = CoreAsyncGate()
    let callCount = CoreLockedCounter()
    let sleepController = TestSleepController()
    let exitRecorder = TestLoopExitRecorder()

    let transport = FleetMockRPCTransport { _, _, _ in
      let call = callCount.incrementAndGet()
      if call == 1 {
        firstTaskEntered.signal()
        await releaseFirstTask.wait()
        throw CancellationError()
      }
      return (
        200,
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 0,
            "downloadSpeed": 64,
            "pausedTorrentCount": 0,
            "torrentCount": 0,
            "uploadSpeed": 32,
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "torrents": [],
          ],
        ]
      )
    }

    let monitor = FleetMonitor(
      transport: transport,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepController.sleep($0) },
      onPollingLoopExit: { exitRecorder.record(profileID: $0, taskID: $1) }
    )
    await monitor.reconcile(
      profiles: [active, nas],
      selectedProfileID: activeID,
      isRunning: true
    )

    try await firstTaskEntered.wait(description: "first polling task to enter transport")
    let firstTaskID = try #require(await monitor.activeTaskID(for: nasID))

    // Pause and immediately resume while first task is still blocked inside transport.
    await monitor.setPausedInBackground(true)
    await monitor.setPausedInBackground(false)
    let replacementTaskID = try #require(await monitor.activeTaskID(for: nasID))
    #expect(replacementTaskID != firstTaskID)

    // Let the first task unwind and wait until its defer has definitely executed.
    await releaseFirstTask.open()
    try await exitRecorder.waitForExit(profileID: nasID, taskID: firstTaskID)

    #expect(await monitor.activeTaskID(for: nasID) == replacementTaskID)
    try await sleepController.waitForSleepCount(1)
    let snapshot = await monitor.cachedSnapshots()[nasID]
    #expect(snapshot?.health == .healthy)
    #expect(snapshot?.isConnected == true)
    #expect(snapshot?.downloadSpeed == 64)

    // Verify replacement task continues running subsequent polls after first task exited.
    sleepController.releaseAll()
    try await sleepController.waitForSleepCount(2)
    #expect(await monitor.activeTaskID(for: nasID) == replacementTaskID)

    await monitor.stopAll()
    try await exitRecorder.waitForExit(profileID: nasID, taskID: replacementTaskID)
    #expect(await monitor.activeTaskID(for: nasID) == nil)
  }
}

private final class AsyncFleetMockRPCTransport: RPCTransport, @unchecked Sendable {
  let handler: @Sendable (URLRequest) async throws -> (Int, [String: Any])

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Int, [String: Any])) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let (status, json) = try await handler(request)
    let data = try JSONSerialization.data(withJSONObject: json)
    let url = request.url ?? URL(fileURLWithPath: "/")
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.cannotParseResponse)
    }
    return (data, response)
  }
}

private final class CoreLockedCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = 0

  var value: Int {
    lock.withLock { storage }
  }

  func increment() {
    lock.withLock { storage += 1 }
  }

  @discardableResult
  func incrementAndGet() -> Int {
    lock.withLock {
      storage += 1
      return storage
    }
  }
}

private final class CoreLockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Bool

  init(_ initial: Bool) {
    self.storage = initial
  }

  var value: Bool {
    lock.withLock { storage }
  }

  func set(_ newValue: Bool) {
    lock.withLock { storage = newValue }
  }
}

private actor CoreAsyncSignal {
  private var signaled = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func signal() {
    signaled = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    if signaled { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}

private actor CoreAsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func open() {
    isOpen = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}

private struct TestWaitTimeoutError: Error, CustomStringConvertible {
  let description: String
}

private final class TestBoundedWaiter: @unchecked Sendable {
  private struct Entry {
    let predicate: @Sendable () -> Bool
    let continuation: CheckedContinuation<Void, Error>
  }

  private let lock = NSLock()
  private var entries: [UUID: Entry] = [:]

  func notify() {
    let ready: [CheckedContinuation<Void, Error>] = lock.withLock {
      var resumed: [CheckedContinuation<Void, Error>] = []
      var remaining: [UUID: Entry] = [:]
      for (id, entry) in entries {
        if entry.predicate() {
          resumed.append(entry.continuation)
        } else {
          remaining[id] = entry
        }
      }
      entries = remaining
      return resumed
    }
    for continuation in ready {
      continuation.resume()
    }
  }

  func wait(
    timeout: Duration = .seconds(60),
    description: String,
    until predicate: @escaping @Sendable () -> Bool
  ) async throws {
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self else { return }
      let timedOut = self.lock.withLock { self.entries.removeValue(forKey: id) }
      timedOut?.continuation.resume(
        throwing: TestWaitTimeoutError(description: "Timed out waiting for \(description)")
      )
    }
    defer { timeoutTask.cancel() }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        if predicate() {
          lock.unlock()
          continuation.resume()
          return
        }
        if Task.isCancelled {
          lock.unlock()
          continuation.resume(throwing: CancellationError())
          return
        }
        entries[id] = Entry(predicate: predicate, continuation: continuation)
        lock.unlock()
      }
    } onCancel: {
      let cancelled = lock.withLock { entries.removeValue(forKey: id) }
      cancelled?.continuation.resume(throwing: CancellationError())
    }
  }
}

private final class TestBoundedSignal: @unchecked Sendable {
  private let lock = NSLock()
  private var signaled = false
  private let waiters = TestBoundedWaiter()

  func signal() {
    lock.withLock { signaled = true }
    waiters.notify()
  }

  func wait(timeout: Duration = .seconds(60), description: String) async throws {
    try await waiters.wait(timeout: timeout, description: description) { [self] in
      lock.withLock { signaled }
    }
  }
}

private final class TestLoopExitRecorder: @unchecked Sendable {
  private struct Key: Hashable {
    let profileID: UUID
    let taskID: UInt64
  }

  private let lock = NSLock()
  private var exited: Set<Key> = []
  private let waiters = TestBoundedWaiter()

  func record(profileID: UUID, taskID: UInt64) {
    lock.withLock { _ = exited.insert(Key(profileID: profileID, taskID: taskID)) }
    waiters.notify()
  }

  func waitForExit(
    profileID: UUID,
    taskID: UInt64,
    timeout: Duration = .seconds(60)
  ) async throws {
    let key = Key(profileID: profileID, taskID: taskID)
    try await waiters.wait(
      timeout: timeout,
      description: "polling loop exit for taskID \(taskID)"
    ) { [self] in
      lock.withLock { exited.contains(key) }
    }
  }
}

private final class TestSleepController: @unchecked Sendable {
  private let lock = NSLock()
  private var delays: [TimeInterval] = []
  private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]
  private let waiters = TestBoundedWaiter()

  var recordedDelays: [TimeInterval] {
    lock.withLock { delays }
  }

  func sleep(_ delay: TimeInterval) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        delays.append(delay)
        if Task.isCancelled {
          lock.unlock()
          waiters.notify()
          continuation.resume(throwing: CancellationError())
          return
        }
        pending[id] = continuation
        lock.unlock()
        waiters.notify()
      }
    } onCancel: {
      let continuation = lock.withLock { pending.removeValue(forKey: id) }
      continuation?.resume(throwing: CancellationError())
    }
  }

  func waitForSleepCount(_ target: Int, timeout: Duration = .seconds(60)) async throws {
    try await waiters.wait(
      timeout: timeout,
      description: "sleep count >= \(target)"
    ) { [self] in
      lock.withLock { delays.count >= target }
    }
  }

  func releaseAll() {
    let continuations = lock.withLock {
      let values = Array(pending.values)
      pending.removeAll()
      return values
    }
    for continuation in continuations {
      continuation.resume()
    }
  }
}
