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
}
