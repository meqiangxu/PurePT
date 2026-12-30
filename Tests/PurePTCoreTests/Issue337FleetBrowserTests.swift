import Darwin
import Foundation
import Testing

@testable import PurePTCore

private final class Issue337MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedTorrentGetFieldsStorage: [[String]] = []
  private let handler:
    @Sendable (URLRequest, String, [String: Any]) async throws -> (Int, [String: Any])

  var recordedTorrentGetFields: [[String]] {
    lock.lock()
    defer { lock.unlock() }
    return recordedTorrentGetFieldsStorage
  }

  init(
    handler:
      @escaping @Sendable (URLRequest, String, [String: Any]) async throws -> (Int, [String: Any])
  ) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let arguments = json["arguments"] as? [String: Any] ?? [:]

    if method == "torrent-get", let fields = arguments["fields"] as? [String] {
      lock.withLock {
        recordedTorrentGetFieldsStorage.append(fields)
      }
    }

    let (status, payload) = try await handler(request, method, arguments)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

private final class Issue337QBTTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Int, Data, [String: String])

  init(
    handler: @escaping @Sendable (URLRequest) async throws -> (Int, Data, [String: String])
  ) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let (status, data, headers) = try await handler(request)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: nil,
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }
}

private final class FailFlagBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func get() -> Bool {
    lock.withLock { value }
  }

  func set(_ newValue: Bool) {
    lock.withLock { value = newValue }
  }
}

private func currentResidentMemoryBytes() -> UInt64 {
  var info = mach_task_basic_info()
  var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
  let result = withUnsafeMutablePointer(to: &info) { pointer in
    pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
      task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
    }
  }
  return result == KERN_SUCCESS ? info.resident_size : 0
}

@Suite("Issue #337 Cross-Server Fleet Browser Core")
struct Issue337FleetBrowserTests {
  private static let sharedHash = "0123456789abcdef0123456789abcdef01234567"
  private static let uniqueHashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  private static let uniqueHashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  @Test("Two backends with identical hashes and unreachable third profile stay distinct")
  func twoBackendsIdenticalHashesAndUnreachableThird() async throws {
    let now = Date()
    let txProfile = ServerProfile(
      name: "TX-Server",
      host: "10.0.0.1",
      port: 9091,
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    let qbProfile = ServerProfile(
      name: "QBT-Server",
      host: "10.0.0.2",
      port: 8080,
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let offlineProfile = ServerProfile(
      name: "Offline-Server",
      host: "10.0.0.3",
      port: 9091,
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    let unmonitoredProfile = ServerProfile(
      name: "OptOut-Server",
      host: "10.0.0.4",
      port: 9091,
      fleetMonitoringEnabled: false,
      engine: .transmission
    )

    let txTransport = Issue337MockTransport { _, method, _ in
      switch method {
      case "session-stats":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 1,
              "downloadSpeed": 1000,
              "pausedTorrentCount": 0,
              "torrentCount": 1,
              "uploadSpeed": 2000,
            ],
          ]
        )
      case "torrent-get":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 11,
                  "hashString": Self.sharedHash,
                  "name": "Shared.Release.2026",
                  "status": 6,
                  "percentDone": 1.0,
                  "totalSize": 5_000_000,
                  "rateDownload": 0,
                  "rateUpload": 2000,
                  "error": 0,
                  "errorString": "",
                  "trackerStats": [
                    ["host": "tracker-a.example", "tier": 0]
                  ],
                  "labels": ["4K"],
                  "downloadDir": "/tx/movies",
                  "uploadRatio": 0.4,
                  "secondsSeeding": 3600,
                  "isPrivate": true,
                  "addedDate": 1_700_000_000,
                  "uploadedEver": 2_000_000,
                  "downloadedEver": 5_000_000,
                  "leftUntilDone": 0,
                  "sizeWhenDone": 5_000_000,
                  "peersConnected": 3,
                ]
              ]
            ],
          ]
        )
      default:
        return (200, ["result": "success", "arguments": [:]])
      }
    }

    let qbTransport = Issue337QBTTransport { request in
      let path = request.url?.path ?? ""
      if path.hasSuffix("/auth/login") {
        return (200, Data("Ok.".utf8), ["Set-Cookie": "SID=test-sid; Path=/"])
      }
      if path.hasSuffix("/transfer/info") {
        let json = """
          {"dl_info_speed": 500, "up_info_speed": 1500, "dl_info_data": 0, "up_info_data": 0}
          """
        return (200, Data(json.utf8), ["Content-Type": "application/json"])
      }
      if path.hasSuffix("/torrents/info") {
        let json = """
          [{
            "hash": "\(Self.sharedHash)",
            "name": "Shared.Release.2026",
            "state": "uploading",
            "progress": 1.0,
            "size": 5000000,
            "total_size": 5000000,
            "amount_left": 0,
            "dlspeed": 0,
            "upspeed": 1500,
            "ratio": 2.5,
            "uploaded": 12500000,
            "downloaded": 5000000,
            "save_path": "/qb/movies",
            "added_on": 1700000100,
            "seeding_time": 100000,
            "tracker": "https://tracker-b.example/announce?passkey=secret",
            "tags": "HDR, 4K",
            "category": "Movies",
            "num_seeds": 1,
            "num_leechs": 4
          }]
          """
        return (200, Data(json.utf8), ["Content-Type": "application/json"])
      }
      return (200, Data("{}".utf8), ["Content-Type": "application/json"])
    }

    let txClient = TransmissionRPCClient(profile: txProfile, transport: txTransport)
    let qbClient = QBittorrentBackend(profile: qbProfile, transport: qbTransport)

    let txTelemetry = try await txClient.getFleetTelemetry(timeout: 5)
    let qbTelemetry = try await qbClient.getFleetTelemetry(timeout: 5)

    // Transmission getFleetTelemetry requests browser fields and never fetches files/peers/pieces.
    let recordedFields = try #require(txTransport.recordedTorrentGetFields.first)
    #expect(recordedFields == TransmissionRPCClient.fleetBrowserTorrentFields)
    #expect(!recordedFields.contains("files"))
    #expect(!recordedFields.contains("fileStats"))
    #expect(!recordedFields.contains("peers"))
    #expect(!recordedFields.contains("pieces"))

    let txSnapshot = FleetServerSnapshot(
      id: txProfile.id,
      profileName: txProfile.name,
      displayAddress: txProfile.displayAddress,
      engine: .transmission,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: txTelemetry.stats.downloadSpeed,
      uploadSpeed: txTelemetry.stats.uploadSpeed,
      activeTorrentCount: txTelemetry.stats.activeTorrentCount,
      totalTorrentCount: txTelemetry.stats.torrentCount,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: 1,
      torrentSummaries: txTelemetry.summaries
    )
    let qbSnapshot = FleetServerSnapshot(
      id: qbProfile.id,
      profileName: qbProfile.name,
      displayAddress: qbProfile.displayAddress,
      engine: .qbittorrent,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: qbTelemetry.stats.downloadSpeed,
      uploadSpeed: qbTelemetry.stats.uploadSpeed,
      activeTorrentCount: qbTelemetry.stats.activeTorrentCount,
      totalTorrentCount: qbTelemetry.stats.torrentCount,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: 1,
      torrentSummaries: qbTelemetry.summaries
    )
    let offlineSnapshot = FleetServerSnapshot(
      id: offlineProfile.id,
      profileName: offlineProfile.name,
      displayAddress: offlineProfile.displayAddress,
      engine: .transmission,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .error,
      isConnected: false,
      downloadSpeed: 9999,
      uploadSpeed: 9999,
      activeTorrentCount: 9,
      totalTorrentCount: 9,
      errorTorrentCount: 9,
      isPTSafe: nil,
      lastErrorMessage: "Connection refused",
      lastUpdatedAt: nil,
      connectionGeneration: 1,
      torrentSummaries: []
    )
    let unmonitoredSnapshot = FleetServerSnapshot.unmonitored(
      for: unmonitoredProfile,
      isSelected: false,
      connectionGeneration: 1
    )

    let inputs = [
      FleetBrowserServerInput(
        snapshot: txSnapshot,
        connectionToken: txProfile.fleetConnectionToken,
        availability: txSnapshot.availability(now: now)
      ),
      FleetBrowserServerInput(
        snapshot: qbSnapshot,
        connectionToken: qbProfile.fleetConnectionToken,
        availability: qbSnapshot.availability(now: now)
      ),
      FleetBrowserServerInput(
        snapshot: offlineSnapshot,
        connectionToken: offlineProfile.fleetConnectionToken,
        availability: offlineSnapshot.availability(now: now)
      ),
      FleetBrowserServerInput(
        snapshot: unmonitoredSnapshot,
        connectionToken: unmonitoredProfile.fleetConnectionToken,
        availability: unmonitoredSnapshot.availability(now: now)
      ),
    ]

    let dataset = try #require(
      FleetBrowserEngine.buildDataset(from: inputs, hitAndRunPolicy: .init())
    )
    #expect(dataset.rows.count == 2)
    #expect(Set(dataset.rows.map(\.id)).count == 2)
    #expect(dataset.rows.allSatisfy { $0.isSameHashAcrossServers })
    #expect(dataset.rows.allSatisfy { $0.sameHashServerCount == 2 })

    // Offline and unmonitored servers are counted separately and never enter live totals.
    #expect(dataset.availabilityCounts.liveCount == 2)
    #expect(dataset.availabilityCounts.disconnectedCount == 1)
    #expect(dataset.availabilityCounts.unmonitoredCount == 1)
    #expect(dataset.availabilityCounts.liveDownloadSpeed == 1500)
    #expect(dataset.availabilityCounts.liveUploadSpeed == 3500)
    #expect(dataset.availabilityCounts.liveTotalTorrentCount == 2)

    // Transmission lacks category evidence -> unknown; qBittorrent has category "Movies".
    let txRow = try #require(dataset.rows.first { $0.serverID == txProfile.id })
    let qbRow = try #require(dataset.rows.first { $0.serverID == qbProfile.id })
    #expect(!txRow.summary.hasCategoryEvidence)
    #expect(txRow.summary.category == nil)
    #expect(txRow.hitAndRunState == .protected)
    #expect(qbRow.summary.hasCategoryEvidence)
    #expect(qbRow.summary.category == "Movies")
    #expect(qbRow.summary.downloadDir == "/qb/movies")
    // qBittorrent 4.x info omits privacy -> unknown H&R under privateTorrentsOnly.
    #expect(qbRow.summary.isPrivate == nil)
    #expect(qbRow.hitAndRunState == .unknown)
  }

  @Test("Fallback numeric IDs never merge across servers or carry selection to a new task")
  func fallbackNumericIDsAndGenerations() throws {
    let now = Date()
    let serverA = UUID()
    let serverB = UUID()

    let fallbackSummaryOld = FleetTorrentSummary(
      id: .fallback(transmissionID: 7),
      name: "Old Task",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      rateDownload: 0,
      rateUpload: 10,
      hasError: false,
      transmissionID: 7
    )
    let fallbackSummaryOther = FleetTorrentSummary(
      id: .fallback(transmissionID: 7),
      name: "Other Server Task",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2048,
      rateDownload: 0,
      rateUpload: 20,
      hasError: false,
      transmissionID: 7
    )

    let snapA = FleetServerSnapshot(
      id: serverA,
      profileName: "A",
      displayAddress: "a:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 10,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: 1,
      torrentSummaries: [fallbackSummaryOld]
    )
    let snapB = FleetServerSnapshot(
      id: serverB,
      profileName: "B",
      displayAddress: "b:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 20,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: 1,
      torrentSummaries: [fallbackSummaryOther]
    )

    let dataset1 = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(snapshot: snapA, availability: .live),
        FleetBrowserServerInput(snapshot: snapB, availability: .live),
      ])
    )
    #expect(dataset1.rows.count == 2)
    // Numeric fallback ID 7 on two servers must NEVER trigger same-hash matching.
    #expect(dataset1.rows.allSatisfy { !$0.isSameHashAcrossServers })
    #expect(dataset1.facets.sameHashRowCount == 0)

    let rowA = try #require(dataset1.rows.first { $0.serverID == serverA })
    let initialPrune = FleetBrowserEngine.pruneSelection(
      [rowA.id],
      fallbackNames: [:],
      dataset: dataset1
    )
    #expect(initialPrune.selection == [rowA.id])
    #expect(initialPrune.fallbackNames[rowA.id] == "Old Task")

    // Same generation, numeric ID 7 reused for a different task -> selection dropped.
    let reusedSummary = FleetTorrentSummary(
      id: .fallback(transmissionID: 7),
      name: "Brand New Task",
      status: .download,
      percentDone: 0.1,
      totalSize: 9999,
      rateDownload: 100,
      rateUpload: 0,
      hasError: false,
      transmissionID: 7
    )
    let snapAReused = FleetServerSnapshot(
      id: serverA,
      profileName: "A",
      displayAddress: "a:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 100,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: 1,
      torrentSummaries: [reusedSummary]
    )
    let datasetReused = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(snapshot: snapAReused, availability: .live)
      ])
    )
    let reusedPrune = FleetBrowserEngine.pruneSelection(
      initialPrune.selection,
      fallbackNames: initialPrune.fallbackNames,
      dataset: datasetReused
    )
    #expect(reusedPrune.selection.isEmpty)

    // New connection generation -> distinct row ID, old selection dropped.
    let snapAGen2 = FleetServerSnapshot(
      id: serverA,
      profileName: "A",
      displayAddress: "a:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 10,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      connectionGeneration: 2,
      torrentSummaries: [fallbackSummaryOld]
    )
    let datasetGen2 = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(snapshot: snapAGen2, availability: .live)
      ])
    )
    let rowAGen2 = try #require(datasetGen2.rows.first)
    #expect(rowAGen2.id != rowA.id)
    let genPrune = FleetBrowserEngine.pruneSelection(
      initialPrune.selection,
      fallbackNames: initialPrune.fallbackNames,
      dataset: datasetGen2
    )
    #expect(genPrune.selection.isEmpty)
  }

  @Test("Stale server snapshots are excluded from live totals and FleetMonitor keeps lastUpdatedAt")
  func staleAvailabilityAndTotals() async throws {
    let now = Date(timeIntervalSince1970: 1_700_001_000)
    let liveSnap = FleetServerSnapshot(
      id: UUID(),
      profileName: "Live",
      displayAddress: "live:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 1000,
      uploadSpeed: 500,
      activeTorrentCount: 1,
      totalTorrentCount: 2,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now.addingTimeInterval(-10),
      torrentSummaries: []
    )
    let staleSnap = FleetServerSnapshot(
      id: UUID(),
      profileName: "Stale",
      displayAddress: "stale:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 50_000,
      uploadSpeed: 40_000,
      activeTorrentCount: 10,
      totalTorrentCount: 20,
      errorTorrentCount: 3,
      isPTSafe: false,
      lastUpdatedAt: now.addingTimeInterval(-120),
      torrentSummaries: []
    )
    let liveAvail = liveSnap.availability(now: now, staleAfter: 45)
    let staleAvail = staleSnap.availability(now: now, staleAfter: 45)
    #expect(liveAvail == .live)
    #expect(staleAvail == .stale)

    let counts = FleetBrowserAvailabilityCounts.compute(from: [
      FleetBrowserServerInput(snapshot: liveSnap, availability: liveAvail),
      FleetBrowserServerInput(snapshot: staleSnap, availability: staleAvail),
    ])
    #expect(counts.liveCount == 1)
    #expect(counts.staleCount == 1)
    #expect(counts.liveDownloadSpeed == 1000)
    #expect(counts.liveUploadSpeed == 500)
    #expect(counts.liveActiveTorrentCount == 1)
    #expect(counts.liveTotalTorrentCount == 2)
    #expect(counts.unsafeLiveServerCount == 0)

    // FleetMonitor must preserve last successful lastUpdatedAt on subsequent failure.
    let failBox = FailFlagBox()
    let profile = ServerProfile(
      name: "Flaky",
      host: "10.0.0.9",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let transport = Issue337MockTransport { _, method, _ in
      if failBox.get() {
        return (503, ["result": "error"])
      }
      if method == "session-stats" {
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 0, "downloadSpeed": 0, "pausedTorrentCount": 0,
              "torrentCount": 0, "uploadSpeed": 0,
            ],
          ]
        )
      }
      return (200, ["result": "success", "arguments": ["torrents": []]])
    }
    let monitor = FleetMonitor(transport: transport)
    await monitor.reconcile(profiles: [profile], selectedProfileID: UUID(), isRunning: false)
    let firstUpdate = try #require(await monitor.pollProfileUpdateOnce(profile))
    #expect(firstUpdate.snapshot.isConnected)
    let firstTimestamp = try #require(firstUpdate.snapshot.lastUpdatedAt)
    #expect(firstUpdate.connectionGeneration > 0)

    failBox.set(true)
    let failedUpdate = try #require(await monitor.pollProfileUpdateOnce(profile))
    #expect(!failedUpdate.snapshot.isConnected)
    #expect(failedUpdate.snapshot.health == .error)
    #expect(failedUpdate.snapshot.lastUpdatedAt == firstTimestamp)
  }

  @Test("Filters, unknown evidence handling, and sorting cover all facets")
  func filtersUnknownsAndSorting() throws {
    let now = Date()
    let serverA = UUID()
    let serverB = UUID()

    let knownRow = FleetTorrentSummary(
      id: TorrentID(Self.sharedHash),
      name: "Alpha Known",
      status: .download,
      percentDone: 0.5,
      totalSize: 1000,
      rateDownload: 500,
      rateUpload: 0,
      hasError: false,
      primaryTrackerHost: "alpha.tracker",
      allTrackerHosts: ["alpha.tracker"],
      labels: ["4K"],
      category: "Movies",
      hasCategoryEvidence: true,
      downloadDir: "/data/movies",
      uploadRatio: 0.2,
      secondsSeeding: 600,
      addedDate: 1_700_000_000,
      uploadedEver: 200,
      peersConnected: 5,
      isPrivate: true,
      isCompleted: true,
      hasTrackerEvidence: true
    )
    let unknownRow = FleetTorrentSummary(
      id: TorrentID(Self.uniqueHashA),
      name: "Beta Unknown",
      status: .stopped,
      percentDone: 0.0,
      totalSize: 2000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: true,
      redactedErrorMessage: "Tracker down",
      primaryTrackerHost: nil,
      allTrackerHosts: [],
      labels: [],
      category: nil,
      hasCategoryEvidence: false,
      downloadDir: nil,
      uploadRatio: nil,
      secondsSeeding: nil,
      addedDate: nil,
      uploadedEver: nil,
      peersConnected: nil,
      isPrivate: nil,
      isCompleted: nil,
      hasTrackerEvidence: false
    )
    let uncategorizedRow = FleetTorrentSummary(
      id: TorrentID(Self.uniqueHashB),
      name: "Gamma Uncategorized",
      status: .seed,
      percentDone: 1.0,
      totalSize: 3000,
      rateDownload: 0,
      rateUpload: 800,
      hasError: false,
      primaryTrackerHost: nil,
      allTrackerHosts: [],
      labels: ["Music"],
      category: nil,
      hasCategoryEvidence: true,
      downloadDir: "/data/music?passkey=secret123",
      uploadRatio: 2.0,
      secondsSeeding: 500_000,
      addedDate: 1_700_000_500,
      uploadedEver: 6000,
      peersConnected: 12,
      isPrivate: true,
      isCompleted: true,
      hasTrackerEvidence: true
    )
    let sharedCopyB = FleetTorrentSummary(
      id: TorrentID(Self.sharedHash),
      name: "Alpha Copy B",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 10,
      hasError: false,
      primaryTrackerHost: "alpha.tracker",
      allTrackerHosts: ["alpha.tracker"],
      labels: [],
      category: "Movies",
      hasCategoryEvidence: true,
      downloadDir: "/other/movies",
      uploadRatio: 1.5,
      secondsSeeding: 300_000,
      addedDate: 1_700_000_100,
      uploadedEver: 1500,
      peersConnected: 2,
      isPrivate: false,
      isCompleted: true,
      hasTrackerEvidence: true
    )

    let snapA = FleetServerSnapshot(
      id: serverA,
      profileName: "Server A",
      displayAddress: "a:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 500,
      uploadSpeed: 800,
      activeTorrentCount: 2,
      totalTorrentCount: 3,
      errorTorrentCount: 1,
      isPTSafe: true,
      lastUpdatedAt: now,
      torrentSummaries: [knownRow, unknownRow, uncategorizedRow]
    )
    let snapB = FleetServerSnapshot(
      id: serverB,
      profileName: "Server B",
      displayAddress: "b:8080",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 10,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      lastUpdatedAt: now,
      torrentSummaries: [sharedCopyB]
    )

    let dataset = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(snapshot: snapA, availability: .live),
        FleetBrowserServerInput(snapshot: snapB, availability: .live),
      ])
    )

    // Passkey inside downloadDir is redacted.
    #expect(
      dataset.rows.first { $0.summary.id == TorrentID(Self.uniqueHashB) }?.summary.downloadDir?
        .contains("secret123") == false
    )

    // Server filter.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset, filter: FleetBrowserFilter(serverID: serverB))?
        .count == 1
    )
    // Activity filter.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset, filter: FleetBrowserFilter(activity: .active))?
        .count == 3
    )
    // Tracker: value / none / unknown.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(tracker: .value("alpha.tracker"))
      )?.count == 2
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset, filter: FleetBrowserFilter(tracker: .none))?
        .map(\.summary.name) == ["Gamma Uncategorized"]
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(tracker: .unknown)
      )?.map(\.summary.name) == ["Beta Unknown"]
    )
    // Label filter.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(label: .value("4K"))
      )?.map(\.summary.name) == ["Alpha Known"]
    )
    // Category: value / uncategorized / unknown.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(category: .value("Movies"))
      )?.count == 2
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(category: .none)
      )?.map(\.summary.name) == ["Gamma Uncategorized"]
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(category: .unknown)
      )?.map(\.summary.name) == ["Beta Unknown"]
    )
    // Directory: value / unknown.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(directory: .value("/data/movies"))
      )?.count == 1
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(directory: .unknown)
      )?.map(\.summary.name) == ["Beta Unknown"]
    )
    // Error filter.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset, filter: FleetBrowserFilter(errorsOnly: true))?
        .map(\.summary.name) == ["Beta Unknown"]
    )
    // H&R filter.
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(hitAndRun: .protected)
      )?.map(\.summary.name) == ["Alpha Known"]
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(hitAndRun: .unknown)
      )?.map(\.summary.name) == ["Beta Unknown"]
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(hitAndRun: .satisfied)
      )?.map(\.summary.name) == ["Gamma Uncategorized"]
    )
    #expect(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(hitAndRun: .notApplicable)
      )?.map(\.summary.name) == ["Alpha Copy B"]
    )
    // Same-hash filter.
    let sameHash = try #require(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(sameHashOnly: true)
      )
    )
    #expect(sameHash.count == 2)
    #expect(sameHash.allSatisfy { $0.summary.id == TorrentID(Self.sharedHash) })

    // Unknown ratio sorts last both ascending and descending.
    let ratioAsc = try #require(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(sortColumn: .ratio, sortAscending: true)
      )
    )
    #expect(ratioAsc.last?.summary.name == "Beta Unknown")
    let ratioDesc = try #require(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(sortColumn: .ratio, sortAscending: false)
      )
    )
    #expect(ratioDesc.last?.summary.name == "Beta Unknown")
  }

  @Test("20,000 synthetic rows benchmark records cold load, search, memory, and rate update cost")
  func benchmarkTwentyThousandRows() throws {
    let now = Date()
    let servers = (0..<4).map { idx in
      (
        id: UUID(),
        name: "Server-\(idx)",
        engine: idx.isMultiple(of: 2) ? EngineKind.transmission : EngineKind.qbittorrent
      )
    }

    let rowsPerServer = 5_000
    var inputs: [FleetBrowserServerInput] = []
    inputs.reserveCapacity(servers.count)

    for (sIdx, server) in servers.enumerated() {
      var summaries: [FleetTorrentSummary] = []
      summaries.reserveCapacity(rowsPerServer)
      for i in 0..<rowsPerServer {
        let hashInt = i < 500 ? i : (sIdx * 100_000 + i)
        let hashHex = String(format: "%040x", hashInt)
        summaries.append(
          FleetTorrentSummary(
            id: TorrentID(hashHex),
            name: "Synthetic.Release.\(sIdx).\(i).2026.1080p",
            status: i.isMultiple(of: 5) ? .download : .seed,
            percentDone: i.isMultiple(of: 5) ? 0.5 : 1.0,
            totalSize: Int64(1_000_000 + i * 1024),
            rateDownload: i.isMultiple(of: 5) ? Int64(i * 10) : 0,
            rateUpload: Int64(i * 5),
            hasError: i.isMultiple(of: 200),
            redactedErrorMessage: i.isMultiple(of: 200) ? "Timeout" : nil,
            primaryTrackerHost: "tracker\(i % 10).example",
            allTrackerHosts: ["tracker\(i % 10).example"],
            labels: ["grp-\(i % 6)"],
            category: server.engine == .qbittorrent ? "cat-\(i % 4)" : nil,
            hasCategoryEvidence: server.engine == .qbittorrent,
            downloadDir: "/mnt/pool\(i % 3)/data",
            uploadRatio: Double(i % 500) / 100.0,
            secondsSeeding: Int64(i * 60),
            addedDate: 1_700_000_000 + Double(i),
            uploadedEver: Int64(i * 4096),
            peersConnected: i % 30,
            isPrivate: true,
            isCompleted: !i.isMultiple(of: 5),
            hasTrackerEvidence: true
          )
        )
      }
      let snap = FleetServerSnapshot(
        id: server.id,
        profileName: server.name,
        displayAddress: "10.0.0.\(sIdx + 1):9091",
        engine: server.engine,
        isSelected: false,
        isMonitoringEnabled: true,
        health: .healthy,
        isConnected: true,
        downloadSpeed: 10_000,
        uploadSpeed: 20_000,
        activeTorrentCount: rowsPerServer,
        totalTorrentCount: rowsPerServer,
        errorTorrentCount: rowsPerServer / 200,
        isPTSafe: true,
        lastUpdatedAt: now,
        connectionGeneration: 1,
        torrentSummaries: summaries
      )
      inputs.append(FleetBrowserServerInput(snapshot: snap, availability: .live))
    }

    let memBefore = currentResidentMemoryBytes()
    let clock = ContinuousClock()

    let coldStart = clock.now
    let dataset = try #require(
      FleetBrowserEngine.buildDataset(from: inputs, hitAndRunPolicy: .init())
    )
    let coldRows = try #require(
      FleetBrowserEngine.filterAndSort(dataset: dataset, filter: .defaultFilter)
    )
    let coldElapsed = clock.now - coldStart
    let memAfter = currentResidentMemoryBytes()
    let rssDeltaMB = memAfter > memBefore ? Double(memAfter - memBefore) / (1024 * 1024) : 0

    let searchStart = clock.now
    let searchRows = try #require(
      FleetBrowserEngine.filterAndSort(
        dataset: dataset,
        filter: FleetBrowserFilter(query: "4200 tracker0", sameHashOnly: false)
      )
    )
    let searchElapsed = clock.now - searchStart

    let patches = dataset.rows.prefix(200).map { row in
      FleetBrowserRatePatch(
        rowID: row.id,
        rateDownload: row.summary.rateDownload + 1024,
        rateUpload: row.summary.rateUpload + 512
      )
    }
    let updateStart = clock.now
    let (patchedDataset, changedIDs) = dataset.updatingRates(patches)
    let updateElapsed = clock.now - updateStart

    print(
      String(
        format:
          "[Issue337 Benchmark 20k rows] coldLoad=%@ search=%@ (hits=%d) "
          + "rateUpdate200=%@ (changed=%d) rssDelta=%.1fMB",
        "\(coldElapsed)",
        "\(searchElapsed)",
        searchRows.count,
        "\(updateElapsed)",
        changedIDs.count,
        rssDeltaMB
      )
    )

    #expect(dataset.rows.count == 20_000)
    #expect(coldRows.count == 20_000)
    #expect(patchedDataset.rows.count == 20_000)
    #expect(changedIDs.count == 200)
    #expect(!searchRows.isEmpty)
    // Generous non-flaky sanity bounds for CI runners.
    #expect(coldElapsed < .seconds(30))
    #expect(searchElapsed < .seconds(10))
    #expect(updateElapsed < .seconds(5))
  }

  @Test("Torrent Codable round-trip preserves unknown vs confirmed-empty evidence")
  func torrentCodablePreservesTelemetryEvidence() throws {
    let minimalJSON = """
      {
        "id": 7,
        "hashString": "\(Self.uniqueHashA)",
        "name": "Minimal",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 1000
      }
      """
    let minimalDecoded = try JSONDecoder().decode(Torrent.self, from: Data(minimalJSON.utf8))
    let minimalRoundTrip = try JSONDecoder().decode(
      Torrent.self,
      from: JSONEncoder().encode(minimalDecoded)
    )
    let minimalSummary = FleetTorrentSummary(torrent: minimalRoundTrip)
    #expect(!minimalSummary.hasCategoryEvidence)
    #expect(minimalSummary.category == nil)
    #expect(minimalSummary.downloadDir == nil)
    #expect(minimalSummary.addedDate == nil)
    #expect(minimalSummary.uploadedEver == nil)
    #expect(minimalSummary.peersConnected == nil)
    #expect(minimalSummary.secondsSeeding == nil)
    #expect(minimalSummary.isCompleted == nil)

    let uncategorizedJSON = """
      {
        "id": 8,
        "hashString": "\(Self.uniqueHashB)",
        "name": "Uncategorized",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 1000,
        "category": "",
        "leftUntilDone": 0,
        "sizeWhenDone": 1000,
        "downloadDir": "/downloads",
        "secondsSeeding": 0
      }
      """
    let uncatDecoded = try JSONDecoder().decode(Torrent.self, from: Data(uncategorizedJSON.utf8))
    let uncatRoundTrip = try JSONDecoder().decode(
      Torrent.self,
      from: JSONEncoder().encode(uncatDecoded)
    )
    let uncatSummary = FleetTorrentSummary(torrent: uncatRoundTrip)
    #expect(uncatSummary.hasCategoryEvidence)
    #expect(uncatSummary.category == nil)
    #expect(uncatSummary.downloadDir == "/downloads")
    #expect(uncatSummary.secondsSeeding == 0)
    #expect(uncatSummary.isCompleted == true)
  }

  @Test("H&R evaluator returns notApplicable when privateTorrentsOnly and defaultRule inactive")
  func hitAndRunInactiveDefaultRuleWithUnknownPrivacy() {
    let override = TrackerHitAndRunOverride(
      trackerHost: "strict.example",
      rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 72, targetRatio: 1.0)
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(isEnabled: false, minimumSeedHours: nil, targetRatio: nil),
      privateTorrentsOnly: true,
      trackerOverrides: [override]
    )
    let unmatchedSummary = FleetTorrentSummary(
      id: TorrentID(Self.uniqueHashA),
      name: "Other Tracker",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: false,
      primaryTrackerHost: "public.example",
      allTrackerHosts: ["public.example"],
      isPrivate: nil,
      isCompleted: true,
      hasTrackerEvidence: true
    )
    #expect(
      FleetHitAndRunEvaluator.evaluate(summary: unmatchedSummary, policy: policy) == .notApplicable)
  }

  @Test("Reordered duplicate canonical hashes keep stable FleetRowIDs via transmissionID")
  func reorderedDuplicateCanonicalHashesStayStable() throws {
    let now = Date()
    let serverID = UUID()
    let copy10 = FleetTorrentSummary(
      id: TorrentID(Self.sharedHash),
      name: "Copy 10",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: false,
      transmissionID: 10
    )
    let copy12 = FleetTorrentSummary(
      id: TorrentID(Self.sharedHash),
      name: "Copy 12",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: false,
      transmissionID: 12
    )
    let copy5 = FleetTorrentSummary(
      id: TorrentID(Self.sharedHash),
      name: "Copy 5",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      rateDownload: 0,
      rateUpload: 0,
      hasError: false,
      transmissionID: 5
    )

    let ds1 = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: serverID,
            profileName: "TX",
            displayAddress: "10.0.0.1:9091",
            isSelected: false,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 0,
            uploadSpeed: 0,
            activeTorrentCount: 0,
            totalTorrentCount: 2,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            torrentSummaries: [copy10, copy12]
          ),
          availability: .live
        )
      ])
    )
    let ds2 = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: serverID,
            profileName: "TX",
            displayAddress: "10.0.0.1:9091",
            isSelected: false,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 0,
            uploadSpeed: 0,
            activeTorrentCount: 0,
            totalTorrentCount: 3,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            torrentSummaries: [copy5, copy10, copy12]
          ),
          availability: .live
        )
      ])
    )

    let row10Before = try #require(ds1.rows.first { $0.summary.name == "Copy 10" })
    let row12Before = try #require(ds1.rows.first { $0.summary.name == "Copy 12" })
    let row10After = try #require(ds2.rows.first { $0.summary.name == "Copy 10" })
    let row12After = try #require(ds2.rows.first { $0.summary.name == "Copy 12" })
    #expect(row10Before.id == row10After.id)
    #expect(row12Before.id == row12After.id)
    #expect(row10Before.id.disambiguator == 10)
    #expect(row12Before.id.disambiguator == 12)
  }

  @Test("updatingRates updates live totals for live rows and excludes stale rows")
  func updatingRatesUpdatesLiveTotalsOnly() throws {
    let now = Date()
    let liveSummary = FleetTorrentSummary(
      id: TorrentID(Self.uniqueHashA),
      name: "Live",
      status: .download,
      percentDone: 0.5,
      totalSize: 1000,
      rateDownload: 100,
      rateUpload: 50,
      hasError: false
    )
    let staleSummary = FleetTorrentSummary(
      id: TorrentID(Self.uniqueHashB),
      name: "Stale",
      status: .download,
      percentDone: 0.5,
      totalSize: 1000,
      rateDownload: 500,
      rateUpload: 200,
      hasError: false
    )
    let ds = try #require(
      FleetBrowserEngine.buildDataset(from: [
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: UUID(),
            profileName: "Live",
            displayAddress: "live:9091",
            isSelected: false,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 100,
            uploadSpeed: 50,
            activeTorrentCount: 1,
            totalTorrentCount: 1,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now,
            torrentSummaries: [liveSummary]
          ),
          availability: .live
        ),
        FleetBrowserServerInput(
          snapshot: FleetServerSnapshot(
            id: UUID(),
            profileName: "Stale",
            displayAddress: "stale:9091",
            isSelected: false,
            isMonitoringEnabled: true,
            health: .healthy,
            isConnected: true,
            downloadSpeed: 500,
            uploadSpeed: 200,
            activeTorrentCount: 1,
            totalTorrentCount: 1,
            errorTorrentCount: 0,
            isPTSafe: true,
            lastUpdatedAt: now.addingTimeInterval(-300),
            torrentSummaries: [staleSummary]
          ),
          availability: .stale
        ),
      ])
    )

    let liveRow = try #require(ds.rows.first { $0.serverAvailability == .live })
    let staleRow = try #require(ds.rows.first { $0.serverAvailability == .stale })
    let (patched, changed) = ds.updatingRates([
      FleetBrowserRatePatch(rowID: liveRow.id, rateDownload: 400, rateUpload: 150),
      FleetBrowserRatePatch(rowID: staleRow.id, rateDownload: 9999, rateUpload: 9999),
    ])
    #expect(changed.count == 2)
    #expect(patched.availabilityCounts.liveDownloadSpeed == 400)
    #expect(patched.availabilityCounts.liveUploadSpeed == 150)
  }

  @Test("FleetMonitor.enforcePTSafeMode preserves previous lastUpdatedAt")
  func enforcePTSafeModePreservesTimestamp() async throws {
    let profile = ServerProfile(
      name: "NAS",
      host: "10.0.0.15",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    let transport = Issue337MockTransport { _, method, _ in
      switch method {
      case "session-stats":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 0, "downloadSpeed": 0, "pausedTorrentCount": 0,
              "torrentCount": 0, "uploadSpeed": 0,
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
            "arguments": ["dht-enabled": false, "pex-enabled": false, "lpd-enabled": false],
          ]
        )
      default:
        return (200, ["result": "success", "arguments": [:]])
      }
    }
    let monitor = FleetMonitor(transport: transport)
    await monitor.reconcile(profiles: [profile], selectedProfileID: UUID(), isRunning: false)
    let initial = try #require(await monitor.pollProfileUpdateOnce(profile))
    let originalTimestamp = try #require(initial.snapshot.lastUpdatedAt)
    try await Task.sleep(for: .milliseconds(30))
    _ = try await monitor.enforcePTSafeMode(for: profile)
    let after = try #require((await monitor.cachedSnapshots())[profile.id])
    #expect(after.lastUpdatedAt == originalTimestamp)
  }
}
