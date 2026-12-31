import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #336 Remote Transfer Browser")
struct Issue336RemoteTransferBrowserTests {
  // MARK: - Helpers

  private static func makeTorrent(
    hash: String,
    transmissionID: Int? = nil,
    name: String,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 1_000_000_000,
    sizeWhenDone: Int64? = nil,
    leftUntilDone: Int64 = 0,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    uploadRatio: Double = 1.0,
    eta: Int64 = -1,
    error: Int = 0,
    errorString: String = "",
    downloadDir: String = "/downloads",
    addedDate: TimeInterval = 1_735_000_000,
    trackerStats: [TrackerStat] = [],
    labels: [String] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      transmissionID: transmissionID,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: eta,
      error: error,
      errorString: errorString,
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: trackerStats,
      labels: labels,
      sizeWhenDone: sizeWhenDone ?? totalSize
    )
  }

  private static func makeProfile(
    engine: EngineKind = .transmission,
    password: String = "secret-pass"
  ) -> ServerProfile {
    ServerProfile(
      name: engine == .transmission ? "Test Transmission" : "Test qBittorrent",
      host: "192.168.1.40",
      port: engine == .transmission ? 9091 : 8080,
      rpcPath: engine == .transmission ? "/transmission/rpc" : "",
      useHTTPS: false,
      username: "admin",
      password: password,
      engine: engine
    )
  }

  /// Programmable mock `TorrentBackend` supporting queued responses, gated calls, and errors.
  private actor ProgrammableTransferBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(sessionID: "mock", rotationCount: 0)

    private var handler: @Sendable (TorrentQueryTarget, Int) async throws -> TorrentDeltaResponse
    private(set) var deltaTargets: [TorrentQueryTarget] = []
    private(set) var callCount: Int = 0

    init(
      profile: ServerProfile,
      handler: @escaping @Sendable (TorrentQueryTarget, Int) async throws -> TorrentDeltaResponse
    ) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.handler = handler
    }

    func setHandler(
      _ newHandler:
        @escaping @Sendable (TorrentQueryTarget, Int) async throws -> TorrentDeltaResponse
    ) {
      handler = newHandler
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}

    func getSession() async throws -> SessionConfig { try await getSession(timeout: 15) }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      SessionConfig(
        version: "Mock 1.0", rpcVersion: 17, downloadDir: "/downloads",
        dhtEnabled: false, pexEnabled: false, lpdEnabled: false
      )
    }
    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}
    func getSessionStats() async throws -> SessionStats { try await getSessionStats(timeout: 15) }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: 0, downloadSpeed: 0, pausedTorrentCount: 0,
        torrentCount: 0, uploadSpeed: 0
      )
    }
    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      []
    }
    func portTest() async throws -> Bool { true }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 1_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      let delta = try await getTorrentDelta(
        target: ids.map { .ids($0) } ?? .all,
        includeFiles: includeFiles,
        includeFileStats: includeFileStats,
        includePeers: includePeers,
        includePieces: includePieces
      )
      return delta.torrents
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      try await getTorrentDelta(
        target: .recentlyActive,
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }

    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      callCount += 1
      let invocation = callCount
      deltaTargets.append(target)
      return try await handler(target, invocation)
    }

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
    func addTorrent(
      metainfoBase64: String, downloadDir: String?, paused: Bool, labels: [String],
      filesUnwanted: [Int], canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("0"), transmissionID: 0, name: "", hashString: "", isDuplicate: false)
    }
    func addTorrent(
      filenameOrMagnet: String, downloadDir: String?, paused: Bool, labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("0"), transmissionID: 0, name: "", hashString: "", isDuplicate: false)
    }
    func startTorrents(ids: [TorrentID]?) async throws {}
    func stopTorrents(ids: [TorrentID]?) async throws {}
    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}
    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
    func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
    func setFilesPriority(
      torrentID: TorrentID, fileIndices: [Int], priority: TorrentFilePriority
    ) async throws {}
    func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws
    {}
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
    func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
    func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
    func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
    func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
    func updateTorrentTrackers(
      ids: [TorrentID], trackerList: String?, fallbackUpdate: TorrentTrackerUpdate,
      preferTrackerList: Bool
    ) async throws {}
  }

  private static func makeHTTPResponse(
    url: URL,
    statusCode: Int,
    headerFields: [String: String]? = nil
  ) throws -> HTTPURLResponse {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headerFields
      )
    else {
      throw URLError(.badServerResponse)
    }
    return response
  }

  /// Thread-safe scripted `RPCTransport` for Transmission and qBittorrent wire-format fixtures.
  private final class ScriptedRPCTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let responder: @Sendable (URLRequest, Int) throws -> (Data, HTTPURLResponse)
    private var requestCount = 0

    init(responder: @escaping @Sendable (URLRequest, Int) throws -> (Data, HTTPURLResponse)) {
      self.responder = responder
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let index = lock.withLock {
        requestCount += 1
        return requestCount
      }
      return try responder(request, index)
    }
  }

  /// Deterministic sleep controller for polling/backoff tests.
  private actor ControlledSleeper {
    private(set) var recordedDelays: [TimeInterval] = []
    private var pendingContinuation: CheckedContinuation<Void, Error>?
    private var sleepEnteredWaiter: CheckedContinuation<Void, Never>?

    func sleep(_ delay: TimeInterval) async throws {
      recordedDelays.append(delay)
      if let waiter = sleepEnteredWaiter {
        sleepEnteredWaiter = nil
        waiter.resume()
      }
      try await withTaskCancellationHandler {
        try await waitForTickOrCancel()
      } onCancel: {
        Task { await self.cancelPending() }
      }
    }

    private func waitForTickOrCancel() async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        pendingContinuation = continuation
      }
    }

    private func cancelPending() {
      let cont = pendingContinuation
      pendingContinuation = nil
      cont?.resume(throwing: CancellationError())
    }

    func waitForSleepCount(_ target: Int) async {
      while recordedDelays.count < target {
        await withCheckedContinuation { continuation in
          if recordedDelays.count >= target {
            continuation.resume()
          } else {
            sleepEnteredWaiter = continuation
          }
        }
      }
    }

    func advanceOneTick() {
      let cont = pendingContinuation
      pendingContinuation = nil
      cont?.resume()
    }
  }

  /// Gate allowing deterministic out-of-order completion of two overlapping requests.
  private actor OutOfOrderGate {
    private var continuations: [Int: CheckedContinuation<TorrentDeltaResponse, Error>] = [:]
    private var enteredWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var enteredIDs: Set<Int> = []

    func suspend(id: Int) async throws -> TorrentDeltaResponse {
      try await withCheckedThrowingContinuation { continuation in
        continuations[id] = continuation
        enteredIDs.insert(id)
        if let waiter = enteredWaiters.removeValue(forKey: id) {
          waiter.resume()
        }
      }
    }

    func waitForEntry(id: Int) async {
      if enteredIDs.contains(id) { return }
      await withCheckedContinuation { continuation in
        if enteredIDs.contains(id) {
          continuation.resume()
        } else {
          enteredWaiters[id] = continuation
        }
      }
    }

    func resolve(id: Int, response: TorrentDeltaResponse) {
      continuations.removeValue(forKey: id)?.resume(returning: response)
    }

    func fail(id: Int, error: Error) {
      continuations.removeValue(forKey: id)?.resume(throwing: error)
    }
  }

  // MARK: - 1. Missing Data vs Zero Presentation

  @Test("TransferRowPresentation distinguishes missing metadata/metrics from genuine zero values")
  func testPresentationDistinguishesMissingDataFromZero() {
    L10n.withLanguageMode(.english) {
      // Missing metadata size, unavailable ratio (-1), unavailable ETA (-1), empty name.
      let missingTorrent = Self.makeTorrent(
        hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        name: "   ",
        status: .download,
        percentDone: 0,
        totalSize: 0,
        sizeWhenDone: 0,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 0,
        uploadRatio: -1,
        eta: -1
      )
      let missingRow = TransferRowPresentation(torrent: missingTorrent)
      #expect(missingRow.name == "Untitled Torrent")
      #expect(missingRow.progress == nil)
      #expect(missingRow.progressText == "—")
      #expect(!missingRow.isSizeKnown)
      #expect(missingRow.sizeText == "—")
      #expect(missingRow.downloadRateText == "0 B/s")
      #expect(missingRow.uploadRateText == "0 B/s")
      #expect(missingRow.ratio == nil)
      #expect(missingRow.ratioText == "—")
      #expect(missingRow.etaSeconds == nil)
      #expect(missingRow.etaText == "—")

      // Genuine zeros: known size with 0% progress, 0 B/s rates, 0.00 ratio, 0s (Done) ETA.
      let zeroTorrent = Self.makeTorrent(
        hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        name: "ubuntu-24.04.iso",
        status: .stopped,
        percentDone: 0.0,
        totalSize: 2_147_483_648,
        leftUntilDone: 2_147_483_648,
        rateDownload: 0,
        rateUpload: 0,
        uploadRatio: 0.0,
        eta: 0
      )
      let zeroRow = TransferRowPresentation(torrent: zeroTorrent)
      #expect(zeroRow.progress == 0.0)
      #expect(zeroRow.progressText == "0.0%")
      #expect(zeroRow.isSizeKnown)
      #expect(zeroRow.downloadRateText == "0 B/s")
      #expect(zeroRow.uploadRateText == "0 B/s")
      #expect(zeroRow.ratio == 0.0)
      #expect(zeroRow.ratioText == "0.00")
      #expect(zeroRow.etaSeconds == 0)
      #expect(zeroRow.etaText == "Done")

      // Infinite ratio (-2) and redacted tracker error.
      let infiniteAndError = Self.makeTorrent(
        hash: "cccccccccccccccccccccccccccccccccccccccc",
        name: "archlinux.iso",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000_000,
        rateDownload: 0,
        rateUpload: 1_048_576,
        uploadRatio: -2,
        eta: 3_660,
        error: 2,
        errorString: "Tracker rejected https://pt.example.org/announce?passkey=topsecret999"
      )
      let errorRow = TransferRowPresentation(torrent: infiniteAndError)
      #expect(errorRow.ratio == .infinity)
      #expect(errorRow.ratioText == "∞")
      #expect(errorRow.etaSeconds == 3_660)
      #expect(errorRow.etaText == "1h 1m")
      #expect(errorRow.hasError)
      #expect(errorRow.redactedErrorMessage?.contains("topsecret999") == false)
      #expect(errorRow.redactedErrorMessage?.contains("REDACTED") == true)

      // Negative infinity ratio must be treated as unavailable ("—"), not positive infinity.
      let negInfinityTorrent = Self.makeTorrent(
        hash: "dddddddddddddddddddddddddddddddddddddddd",
        name: "neg-inf.iso",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000_000,
        uploadRatio: -.infinity
      )
      let negInfinityRow = TransferRowPresentation(torrent: negInfinityTorrent)
      #expect(negInfinityRow.ratio == nil)
      #expect(negInfinityRow.ratioText == "—")
    }
  }

  // MARK: - 2. Transmission Fixture: Filtering & Incremental Delta Updates

  @Test("Transmission fixture supports full sync, recently-active deltas, removals, and filters")
  @MainActor
  func testTransmissionFixtureFilteringAndIncrementalUpdates() async throws {
    let profile = Self.makeProfile(engine: .transmission)
    let url = try #require(profile.rpcURL)

    let transport = ScriptedRPCTransport { request, index in
      if index == 1 {
        let response = try Self.makeHTTPResponse(
          url: url,
          statusCode: 409,
          headerFields: ["X-Transmission-Session-Id": "tx-session-336"]
        )
        return (Data(), response)
      }

      let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      let isRecentlyActive = bodyString.contains("recently-active")
      let payload: String
      if !isRecentlyActive {
        payload = """
          {
            "result": "success",
            "arguments": {
              "torrents": [
                {
                  "id": 1,
                  "hashString": "1111111111111111111111111111111111111111",
                  "name": "Debian 12 ISO",
                  "status": 4,
                  "percentDone": 0.45,
                  "totalSize": 1000000,
                  "leftUntilDone": 550000,
                  "rateDownload": 2097152,
                  "rateUpload": 0,
                  "uploadRatio": 0.0,
                  "uploadedEver": 0,
                  "downloadedEver": 450000,
                  "eta": 180,
                  "error": 0,
                  "errorString": "",
                  "downloadDir": "/downloads/linux",
                  "addedDate": 1735000300,
                  "labels": ["Linux", "ISO"]
                },
                {
                  "id": 2,
                  "hashString": "2222222222222222222222222222222222222222",
                  "name": "Fedora Workstation",
                  "status": 6,
                  "percentDone": 1.0,
                  "totalSize": 2000000,
                  "leftUntilDone": 0,
                  "rateDownload": 0,
                  "rateUpload": 524288,
                  "uploadRatio": 2.5,
                  "uploadedEver": 5000000,
                  "downloadedEver": 2000000,
                  "eta": -1,
                  "error": 0,
                  "errorString": "",
                  "downloadDir": "/downloads/linux",
                  "addedDate": 1735000200,
                  "labels": ["Linux"]
                },
                {
                  "id": 3,
                  "hashString": "3333333333333333333333333333333333333333",
                  "name": "Paused Archive",
                  "status": 0,
                  "percentDone": 0.2,
                  "totalSize": 500000,
                  "leftUntilDone": 400000,
                  "rateDownload": 0,
                  "rateUpload": 0,
                  "uploadRatio": -1,
                  "uploadedEver": 0,
                  "downloadedEver": 100000,
                  "eta": -1,
                  "error": 2,
                  "errorString": "Tracker timeout https://t.example/announce?passkey=txsecret",
                  "downloadDir": "/downloads/archive",
                  "addedDate": 1735000100
                }
              ]
            }
          }
          """
      } else {
        // Incremental delta: torrent 1 finishes downloading; torrent 3 is removed.
        payload = """
          {
            "result": "success",
            "arguments": {
              "torrents": [
                {
                  "id": 1,
                  "hashString": "1111111111111111111111111111111111111111",
                  "name": "Debian 12 ISO",
                  "status": 6,
                  "percentDone": 1.0,
                  "totalSize": 1000000,
                  "leftUntilDone": 0,
                  "rateDownload": 0,
                  "rateUpload": 1048576,
                  "uploadRatio": 0.35,
                  "uploadedEver": 350000,
                  "downloadedEver": 1000000,
                  "eta": -1,
                  "error": 0,
                  "errorString": "",
                  "downloadDir": "/downloads/linux",
                  "addedDate": 1735000300,
                  "labels": ["Linux", "ISO"]
                }
              ],
              "removed": [3]
            }
          }
          """
      }
      let response = try Self.makeHTTPResponse(
        url: url,
        statusCode: 200,
        headerFields: ["Content-Type": "application/json"]
      )
      return (Data(payload.utf8), response)
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) }
    )
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    let initialOK = await browser.performFetch()
    #expect(initialOK)
    #expect(browser.viewState == .populated)
    #expect(browser.torrents.count == 3)
    #expect(browser.filterCounts[.all] == 3)
    #expect(browser.filterCounts[.active] == 2)
    #expect(browser.filterCounts[.downloading] == 1)
    #expect(browser.filterCounts[.seeding] == 1)
    #expect(browser.filterCounts[.paused] == 1)
    #expect(browser.filterCounts[.errors] == 1)

    // Select torrent 2 and set filter to .seeding; verify both survive incremental delta.
    let fedoraID = TorrentID("2222222222222222222222222222222222222222")
    browser.selectTorrent(fedoraID)
    browser.setFilter(.seeding)
    #expect(browser.visibleRows.map(\.id) == [fedoraID])

    // Search must not match raw passkeys.
    browser.setFilter(.all)
    browser.setSearchQuery("txsecret")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.viewState == .noResults(totalCount: 3))
    browser.setSearchQuery("")
    browser.setFilter(.seeding)

    // Delta tick: Debian finishes and moves into Seeding; Paused Archive (id 3) is removed.
    let deltaOK = await browser.performFetch()
    #expect(deltaOK)
    #expect(browser.torrents.count == 2)
    #expect(browser.activeFilter == .seeding)
    #expect(browser.selectedTorrentID == fedoraID)
    #expect(browser.visibleRows.count == 2)
    #expect(browser.filterCounts[.paused] == 0)
    #expect(browser.filterCounts[.errors] == 0)
    #expect(browser.filterCounts[.seeding] == 2)
  }

  // MARK: - 3. qBittorrent Fixture: sync/maindata Delta & Sentinel Normalization

  @Test("qBittorrent fixture supports sync/maindata incremental updates, removals, and ETA mapping")
  @MainActor
  func testQBittorrentFixtureIncrementalSyncAndFilters() async throws {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))

    let transport = ScriptedRPCTransport { request, _ in
      let url = request.url ?? baseURL
      let path = url.path
      if path.hasSuffix("/api/v2/auth/login") {
        let response = try Self.makeHTTPResponse(
          url: url,
          statusCode: 200,
          headerFields: ["Set-Cookie": "SID=qb-sid-336; Path=/"]
        )
        return (Data("Ok.".utf8), response)
      }
      if path.hasSuffix("/api/v2/sync/maindata") {
        let query = url.query ?? ""
        let payload: String
        if query.contains("rid=0") {
          payload = """
            {
              "rid": 1,
              "full_update": true,
              "server_state": {
                "dl_info_speed": 1048576,
                "up_info_speed": 262144
              },
              "torrents": {
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": {
                  "name": "Ubuntu Server 24.04",
                  "state": "downloading",
                  "progress": 0.5,
                  "size": 1000000,
                  "total_size": 1000000,
                  "amount_left": 500000,
                  "dlspeed": 1048576,
                  "upspeed": 0,
                  "ratio": 0.0,
                  "uploaded": 0,
                  "downloaded": 500000,
                  "eta": 420,
                  "save_path": "/data/iso",
                  "added_on": 1735000500,
                  "tags": "linux, server"
                },
                "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": {
                  "name": "Alpine Linux",
                  "state": "uploading",
                  "progress": 1.0,
                  "size": 200000,
                  "total_size": 200000,
                  "amount_left": 0,
                  "dlspeed": 0,
                  "upspeed": 262144,
                  "ratio": 3.2,
                  "uploaded": 640000,
                  "downloaded": 200000,
                  "eta": 8640000,
                  "save_path": "/data/iso",
                  "added_on": 1735000400,
                  "tags": "linux"
                },
                "cccccccccccccccccccccccccccccccccccccccc": {
                  "name": "Broken Release",
                  "state": "error",
                  "size": 300000,
                  "total_size": 300000,
                  "amount_left": 270000,
                  "uploaded": 0,
                  "downloaded": 30000,
                  "eta": 8640000,
                  "save_path": "/data/broken",
                  "added_on": 1735000300
                }
              }
            }
            """
        } else {
          // rid=1 incremental delta: Ubuntu finishes, Broken Release is removed.
          payload = """
            {
              "rid": 2,
              "server_state": {
                "dl_info_speed": 0,
                "up_info_speed": 524288
              },
              "torrents": {
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": {
                  "state": "uploading",
                  "progress": 1.0,
                  "amount_left": 0,
                  "dlspeed": 0,
                  "upspeed": 262144,
                  "ratio": 0.25,
                  "eta": 8640000
                },
                "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": { "tags": "linux, iso" }
              },
              "torrents_removed": ["cccccccccccccccccccccccccccccccccccccccc"]
            }
            """
        }
        let response = try Self.makeHTTPResponse(
          url: url,
          statusCode: 200,
          headerFields: ["Content-Type": "application/json"]
        )
        return (Data(payload.utf8), response)
      }
      let fallback = try Self.makeHTTPResponse(url: url, statusCode: 404)
      return (Data(), fallback)
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    #expect(await browser.performFetch())
    #expect(browser.torrents.count == 3)
    #expect(browser.aggregateDownloadSpeed == 1_048_576)
    #expect(browser.aggregateUploadSpeed == 262_144)

    // Verify qBittorrent 8640000 sentinel ETA displays as "—", not a huge duration.
    let alpineRow = try #require(
      browser.visibleRows.first { $0.id == TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb") }
    )
    #expect(alpineRow.etaSeconds == nil)
    #expect(alpineRow.etaText == "—")

    // Select Broken Release, then verify removal clears selection.
    let brokenID = TorrentID("cccccccccccccccccccccccccccccccccccccccc")
    let broken = try #require(browser.visibleRows.first { $0.id == brokenID })
    #expect(broken.progressText == "—")
    #expect(broken.downloadRateText == "—")
    #expect(broken.uploadRateText == "—")
    #expect(broken.ratioText == "—")
    browser.selectTorrent(brokenID)
    #expect(browser.selectedTorrentID == brokenID)

    // Incremental rid=1 update.
    #expect(await browser.performFetch())
    #expect(browser.torrents.count == 2)
    #expect(browser.selectedTorrentID == nil)
    #expect(browser.aggregateDownloadSpeed == 0)
    #expect(browser.aggregateUploadSpeed == 524_288)
    let ubuntu = try #require(browser.visibleRows.first { $0.name.hasPrefix("Ubuntu") })
    let alpine = try #require(browser.visibleRows.first { $0.id == alpineRow.id })
    #expect(alpine.uploadRateText == alpineRow.uploadRateText)
    #expect(alpine.ratio == 3.2)
    #expect(ubuntu.downloadRateText == "0 B/s")
    #expect(browser.filterCounts[.seeding] == 2)
    #expect(browser.filterCounts[.errors] == 0)
  }

  // MARK: - 4. Out-of-Order Responses Cannot Restore Stale or Deleted Data

  @Test(
    "Out-of-order response and stale failure do not overwrite newer state or resurrect removals"
  )
  @MainActor
  func testOutOfOrderResponseAndStaleFailureRejected() async {
    let profile = Self.makeProfile()
    let gate = OutOfOrderGate()
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      try await gate.suspend(id: invocation)
    }

    let browser = RemoteTransferBrowser(backendFactory: { _ in backend })
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    let t1 = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Keep Me",
      status: .download,
      percentDone: 0.25,
      addedDate: 200
    )
    let tDeleted = Self.makeTorrent(
      hash: "9999999999999999999999999999999999999999",
      name: "Soon Deleted",
      status: .seed,
      percentDone: 1.0,
      addedDate: 100
    )
    let t1Updated = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Keep Me",
      status: .seed,
      percentDone: 1.0,
      addedDate: 200
    )

    // Launch request 1 (older), wait until it is in flight, then launch request 2 (newer).
    let req1 = Task { await browser.performFetch(forceFullSync: true) }
    await gate.waitForEntry(id: 1)

    let req2 = Task { await browser.performFetch(forceFullSync: true) }
    await gate.waitForEntry(id: 2)

    // Request 2 finishes first with newer state (tDeleted is gone, t1 is 100%).
    await gate.resolve(
      id: 2,
      response: TorrentDeltaResponse(torrents: [t1Updated], removedIDs: [])
    )
    let req2Applied = await req2.value
    #expect(req2Applied)
    #expect(browser.torrents.map(\.id) == [t1Updated.id])
    #expect(browser.visibleRows.first?.progressText == "100%")

    // Request 1 finishes later with stale state containing tDeleted and 25% progress.
    await gate.resolve(
      id: 1,
      response: TorrentDeltaResponse(torrents: [t1, tDeleted], removedIDs: [])
    )
    let req1Applied = await req1.value
    #expect(!req1Applied)
    // Stale response MUST be ignored: tDeleted stays gone, t1 stays 100%.
    #expect(browser.torrents.map(\.id) == [t1Updated.id])
    #expect(browser.visibleRows.first?.progressText == "100%")

    // Stale failure: Request 3 starts, Request 4 starts and succeeds, then Request 3 fails.
    let req3 = Task { await browser.performFetch(forceFullSync: true) }
    await gate.waitForEntry(id: 3)

    let req4 = Task { await browser.performFetch(forceFullSync: true) }
    await gate.waitForEntry(id: 4)

    await gate.resolve(
      id: 4,
      response: TorrentDeltaResponse(torrents: [t1Updated], removedIDs: [])
    )
    #expect(await req4.value)
    #expect(!browser.freshnessState.isStale)
    #expect(browser.backoffPolicy.consecutiveFailures == 0)

    await gate.fail(id: 3, error: URLError(.timedOut))
    #expect(!(await req3.value))
    // Stale failure MUST NOT poison fresh state or increment backoff.
    #expect(!browser.freshnessState.isStale)
    #expect(browser.backoffPolicy.consecutiveFailures == 0)
  }

  // MARK: - 5. View States: Loading, Empty, No Results, Initial Error, Stale & Retry

  @Test(
    "View and freshness states transition cleanly through loading, empty, error, stale, and retry")
  @MainActor
  func testLoadingEmptyNoResultsStaleAndRetryStates() async {
    let profile = Self.makeProfile(password: "my-secret-pw")
    final class ClockBox: @unchecked Sendable {
      private let lock = NSLock()
      private var date = Date(timeIntervalSince1970: 1_735_000_000)
      func now() -> Date { lock.withLock { date } }
      func advance(by seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
      }
    }
    let clock = ClockBox()

    struct SecretError: LocalizedError, Sendable {
      var errorDescription: String? { "Auth failed for my-secret-pw on server" }
    }

    let backend = ProgrammableTransferBackend(profile: profile) { _, _ in
      throw SecretError()
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      staleThreshold: 30,
      now: { clock.now() }
    )
    browser.setSceneActivity(.inactive)

    #expect(browser.viewState == .noServer)

    browser.configureServer(profile)
    #expect(browser.viewState == .loading)

    // Initial failure surfaces redacted error + retryable state.
    #expect(!(await browser.performFetch()))
    guard case .failed(let initialError) = browser.viewState else {
      Issue.record("Expected .failed viewState, got \(browser.viewState)")
      return
    }
    #expect(!initialError.contains("my-secret-pw"))
    #expect(initialError.contains("REDACTED"))

    // Retry succeeds with 0 torrents -> .empty.
    await backend.setHandler { _, _ in
      TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    await browser.retry()
    #expect(browser.viewState == .empty)
    #expect(!browser.freshnessState.isStale)

    // Server gains 1 torrent -> .populated.
    let sample = Self.makeTorrent(
      hash: "dddddddddddddddddddddddddddddddddddddddd",
      name: "Linux Mint",
      status: .seed
    )
    await backend.setHandler { _, _ in
      TorrentDeltaResponse(torrents: [sample], removedIDs: [])
    }
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.viewState == .populated)

    // Non-matching search -> .noResults(totalCount: 1), then clearFiltersAndSearch -> .populated.
    browser.setSearchQuery("nonexistent")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.viewState == .noResults(totalCount: 1))
    browser.clearFiltersAndSearch()
    #expect(browser.viewState == .populated)

    // Network interruption after populated keeps rows visible and marks freshness .stale.
    await backend.setHandler { _, _ in
      throw URLError(.notConnectedToInternet)
    }
    #expect(!(await browser.performFetch()))
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    guard
      case .stale(let lastUpdated, .refreshFailed(_, let failures, let nextDelay)) =
        browser.freshnessState
    else {
      Issue.record("Expected stale refreshFailed, got \(browser.freshnessState)")
      return
    }
    #expect(lastUpdated == clock.now())
    #expect(failures == 1)
    #expect(nextDelay == PollingBackoffPolicy.disconnectedSchedule[0])

    // Recovery via retry restores .fresh.
    await backend.setHandler { _, _ in
      TorrentDeltaResponse(torrents: [sample], removedIDs: [])
    }
    await browser.retry()
    #expect(!browser.freshnessState.isStale)
    #expect(browser.backoffPolicy.consecutiveFailures == 0)

    // Aging beyond staleThreshold transitions .fresh -> .stale(.agedOut).
    clock.advance(by: 31)
    let aged = browser.evaluateFreshness()
    guard case .stale(_, .agedOut) = aged else {
      Issue.record("Expected .stale(.agedOut), got \(aged)")
      return
    }
    clock.advance(by: 60)
    #expect(await browser.performFetch())
    #expect(await backend.deltaTargets.last == .all)
  }

  // MARK: - 6. Polling Lifecycle, Backoff & No Multiplication

  @Test(
    "Polling pauses when inactive, backs off on failures, refreshes on return, and never multiplies"
  )
  @MainActor
  func testPollingBackoffLifecycleAndNoMultiplication() async {
    let profile = Self.makeProfile()
    let start = Date(timeIntervalSince1970: 1_735_000_000)
    let sleeper = ControlledSleeper()
    let backend = ProgrammableTransferBackend(profile: profile) { _, _ in
      throw URLError(.networkConnectionLost)
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      basePollingInterval: 1.5,
      now: { start },
      sleepOperation: { try await sleeper.sleep($0) }
    )
    defer { browser.stopPolling() }

    browser.configureServer(profile)

    // Backoff schedule across 4 consecutive failures: 1.5, 3.0, 6.0, 15.0.
    await sleeper.waitForSleepCount(1)
    #expect(browser.activePollingLoopCount == 1)
    await sleeper.advanceOneTick()
    await sleeper.waitForSleepCount(2)
    await sleeper.advanceOneTick()
    await sleeper.waitForSleepCount(3)
    await sleeper.advanceOneTick()
    await sleeper.waitForSleepCount(4)

    let delays = await sleeper.recordedDelays
    #expect(Array(delays.prefix(4)) == [1.5, 3.0, 6.0, 15.0])
    #expect(browser.activePollingLoopCount == 1)

    #expect(browser.retrySecondsRemaining(at: start) == 15)
    #expect(browser.retrySecondsRemaining(at: start.addingTimeInterval(10)) == 5)
    #expect(browser.retrySecondsRemaining(at: start.addingTimeInterval(14.9)) == 1)
    #expect(browser.retrySecondsRemaining(at: start.addingTimeInterval(15)) == nil)

    // A retry in flight must not show the previous sleep's delay.
    let gate = OutOfOrderGate()
    await backend.setHandler { _, _ in try await gate.suspend(id: 5) }
    await sleeper.advanceOneTick()
    await gate.waitForEntry(id: 5)
    #expect(browser.isRefreshing)
    #expect(browser.retryDeadline == nil)
    await gate.fail(id: 5, error: URLError(.timedOut))
    await sleeper.waitForSleepCount(5)
    #expect(browser.retrySecondsRemaining(at: start) == 15)

    // Recover backend and transition background -> active repeatedly.
    let torrent = Self.makeTorrent(
      hash: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      name: "Recovered Transfer",
      status: .seed
    )
    await backend.setHandler { _, _ in
      TorrentDeltaResponse(torrents: [torrent], removedIDs: [])
    }

    // Pause in background.
    browser.setSceneActivity(.background)
    #expect(browser.retryDeadline == nil)
    await Task.yield()
    await Task.yield()
    #expect(browser.activePollingLoopCount == 0)

    // Rapid repeated background/inactive/active transitions must never multiply loops.
    for _ in 0..<10 {
      browser.setSceneActivity(.active)
      browser.setSceneActivity(.inactive)
      browser.setSceneActivity(.background)
    }
    browser.setSceneActivity(.active)

    // Returning to active refreshes immediately (before sleeping) and runs exactly 1 loop.
    let targetSleepCount = (await sleeper.recordedDelays).count + 1
    await sleeper.waitForSleepCount(targetSleepCount)
    #expect(browser.activePollingLoopCount == 1)
    #expect(browser.viewState == .populated)
    #expect(!browser.freshnessState.isStale)
    #expect(browser.retryDeadline == nil)
    #expect(browser.backoffPolicy.consecutiveFailures == 0)

    // Calling setSceneActivity(.active) again while already active does not spawn a second loop.
    browser.setSceneActivity(.active)
    #expect(browser.activePollingLoopCount == 1)
  }

  // MARK: - 7. Large List Search, Filtering & Incremental Updates

  @Test(
    "Large list (1,500 transfers) supports filtering, local search, and sparse incremental updates")
  @MainActor
  func testLargeListFilteringSearchAndIncrementalDelta() async {
    let profile = Self.makeProfile()
    var initialTorrents: [Torrent] = []
    initialTorrents.reserveCapacity(1_500)
    for idx in 0..<1_500 {
      let hash = String(format: "%040x", idx + 1)
      let status: TorrentStatus
      let rateDown: Int64
      let rateUp: Int64
      let errorCode: Int
      switch idx % 5 {
      case 0:
        status = .download
        rateDown = 1_000_000
        rateUp = 0
        errorCode = 0
      case 1:
        status = .seed
        rateDown = 0
        rateUp = 500_000
        errorCode = 0
      case 2:
        status = .seed
        rateDown = 0
        rateUp = 0
        errorCode = 0
      case 3:
        status = .stopped
        rateDown = 0
        rateUp = 0
        errorCode = 0
      default:
        status = .stopped
        rateDown = 0
        rateUp = 0
        errorCode = 2
      }
      initialTorrents.append(
        Self.makeTorrent(
          hash: hash,
          transmissionID: idx + 1,
          name: "Release-\(idx) \(idx == 777 ? "Special Café" : "Standard")",
          status: status,
          percentDone: status == .seed ? 1.0 : 0.5,
          rateDownload: rateDown,
          rateUpload: rateUp,
          error: errorCode,
          errorString: errorCode == 2 ? "Tracker warning" : "",
          addedDate: TimeInterval(1_735_000_000 + idx),
          labels: idx == 777 ? ["Featured"] : []
        )
      )
    }

    let snapshot = initialTorrents
    let backend = ProgrammableTransferBackend(profile: profile) { _, _ in
      TorrentDeltaResponse(torrents: snapshot, removedIDs: [])
    }

    // Keep the second fetch inside Transmission's incremental window even on a busy simulator.
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      now: { Date(timeIntervalSince1970: 1_735_000_000) }
    )
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    #expect(await browser.performFetch())
    #expect(browser.torrents.count == 1_500)
    #expect(browser.visibleRows.count == 1_500)
    #expect(browser.filterCounts[.active] == 600)
    #expect(browser.filterCounts[.downloading] == 300)
    #expect(browser.filterCounts[.seeding] == 600)
    #expect(browser.filterCounts[.paused] == 600)
    #expect(browser.filterCounts[.errors] == 300)

    // Diacritic- and case-insensitive local search locates item 777.
    let targetID = TorrentID(String(format: "%040x", 778))
    browser.selectTorrent(targetID)
    browser.setSearchQuery("cafe featured")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.map(\.id) == [targetID])

    // Sparse delta updates 2 rows and removes 2 unrelated rows; search & selection stay intact.
    let updated777 = Self.makeTorrent(
      hash: targetID.rawValue,
      transmissionID: 778,
      name: "Release-777 Special Café",
      status: .seed,
      percentDone: 1.0,
      rateUpload: 2_097_152,
      addedDate: TimeInterval(1_735_000_777),
      labels: ["Featured"]
    )
    let removedIDs = [
      TorrentID(String(format: "%040x", 1)),
      TorrentID(String(format: "%040x", 2)),
    ]
    await backend.setHandler { _, _ in
      TorrentDeltaResponse(torrents: [updated777], removedIDs: removedIDs)
    }

    #expect(await browser.performFetch())
    #expect(await backend.deltaTargets == [.all, .recentlyActive])
    #expect(browser.torrents.count == 1_498)
    #expect(browser.selectedTorrentID == targetID)
    #expect(browser.visibleRows.map(\.id) == [targetID])
    #expect(browser.visibleRows.first?.uploadRateText == "2.0 MB/s")
  }

  // MARK: - 8. Unresolved Identity Changes on Full Sync & Incremental Delta

  @Test("Unresolved identity changes retry boundedly without wiping rows, selection, or freshness")
  @MainActor
  func testUnresolvedIdentityChangesOnFullSyncAndDelta() async {
    let profile = Self.makeProfile()
    let t1 = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      transmissionID: 1,
      name: "Keep Row",
      status: .seed
    )

    // (A) Full sync returning hasUnresolvedIdentityChanges on first attempt recovers on retry.
    let fullSyncBackend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 1 {
        return TorrentDeltaResponse(
          torrents: [], removedIDs: [], hasUnresolvedIdentityChanges: true)
      }
      return TorrentDeltaResponse(torrents: [t1], removedIDs: [])
    }
    let browser = RemoteTransferBrowser(backendFactory: { _ in fullSyncBackend })
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    #expect(await browser.performFetch(forceFullSync: true))
    #expect(await fullSyncBackend.callCount == 2)
    #expect(browser.viewState == .populated)
    #expect(browser.torrents.map(\.id) == [t1.id])
    browser.selectTorrent(t1.id)

    // (B) Persistent unresolved identity changes on delta must NOT wipe rows, drop selection,
    // or mark state fresh; it fails into stale after bounded retries (initial + 2 retries = 3).
    await fullSyncBackend.setHandler { _, _ in
      TorrentDeltaResponse(torrents: [], removedIDs: [], hasUnresolvedIdentityChanges: true)
    }
    let callsBefore = await fullSyncBackend.callCount
    #expect(!(await browser.performFetch()))
    #expect(await fullSyncBackend.callCount == callsBefore + 3)
    #expect(browser.torrents.map(\.id) == [t1.id])
    #expect(browser.selectedTorrentID == t1.id)
    #expect(browser.freshnessState.isStale)
    #expect(browser.backoffPolicy.consecutiveFailures == 1)
  }

  // MARK: - 9. Out-of-Order Incremental Deltas Schedule Full Resync

  @Test(
    "Out-of-order incremental delta schedules a full resync so stateful backends lose no updates")
  @MainActor
  func testOutOfOrderIncrementalDeltaSchedulesFullResync() async {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let gate = OutOfOrderGate()
    let t1 = Self.makeTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Alpha",
      status: .download,
      percentDone: 0.2
    )
    let backend = ProgrammableTransferBackend(profile: profile) { target, invocation in
      if invocation == 1 {
        return TorrentDeltaResponse(torrents: [t1], removedIDs: [])
      }
      if invocation == 2 || invocation == 3 {
        return try await gate.suspend(id: invocation)
      }
      // Invocation 4 must be a forced full sync (.all) because invocation 2 arrived after 3.
      return TorrentDeltaResponse(torrents: [t1], removedIDs: [])
    }

    let browser = RemoteTransferBrowser(backendFactory: { _ in backend })
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    #expect(await browser.performFetch())
    #expect(await backend.deltaTargets == [.all])

    // Launch two overlapping incremental deltas (invocations 2 and 3).
    let delta1 = Task { await browser.performFetch() }
    await gate.waitForEntry(id: 2)
    let delta2 = Task { await browser.performFetch() }
    await gate.waitForEntry(id: 3)

    // Newer delta (3) finishes first, then older delta (2) finishes late and is dropped.
    await gate.resolve(id: 3, response: TorrentDeltaResponse(torrents: [], removedIDs: []))
    #expect(await delta2.value)
    await gate.resolve(id: 2, response: TorrentDeltaResponse(torrents: [], removedIDs: [t1.id]))
    #expect(!(await delta1.value))
    #expect(browser.torrents.map(\.id) == [t1.id])

    // Next fetch MUST escalate to `.all` full resync because a delta was dropped.
    #expect(await browser.performFetch())
    #expect(await backend.deltaTargets.last == .all)
  }

  // MARK: - 10. refreshNow() Race with configureServer & Lifecycle Activation

  @Test("refreshNow respects serverGeneration and does not override a newly configured server")
  @MainActor
  func testRefreshNowRespectsServerGenerationAndLifecycle() async {
    let profileA = Self.makeProfile()
    let profileB = ServerProfile(
      name: "Server B",
      host: "192.168.1.99",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    let gate = OutOfOrderGate()
    let sleeper = ControlledSleeper()
    let tB = Self.makeTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "From Server B",
      status: .seed
    )

    let backendA = ProgrammableTransferBackend(profile: profileA) { _, invocation in
      try await gate.suspend(id: invocation)
    }
    let backendB = ProgrammableTransferBackend(profile: profileB) { _, _ in
      TorrentDeltaResponse(torrents: [tB], removedIDs: [])
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { profile in
        profile.id == profileA.id ? backendA : backendB
      },
      initialSceneActivity: .active,
      sleepOperation: { try await sleeper.sleep($0) }
    )
    defer { browser.stopPolling() }

    browser.configureServer(profileA)
    await gate.waitForEntry(id: 1)

    // Start manual refresh on A (invocation 2), then switch to B while A is in flight.
    let refreshTask = Task { await browser.refreshNow(forceFullSync: true) }
    await gate.waitForEntry(id: 2)

    browser.configureServer(profileB)
    await sleeper.waitForSleepCount(1)
    #expect(browser.serverProfile?.id == profileB.id)
    #expect(browser.torrents.map(\.id) == [tB.id])
    #expect(browser.activePollingLoopCount == 1)

    // Release old A calls; refreshNow on A must NOT clobber B's state or polling loop.
    await gate.resolve(id: 1, response: TorrentDeltaResponse(torrents: [], removedIDs: []))
    await gate.resolve(id: 2, response: TorrentDeltaResponse(torrents: [], removedIDs: []))
    await refreshTask.value

    #expect(browser.serverProfile?.id == profileB.id)
    #expect(browser.torrents.map(\.id) == [tB.id])
    #expect(browser.activePollingLoopCount == 1)
  }

  // MARK: - 11. Cancelled Retry Restores Initial Failed State

  @Test("Cancelling a retry before initial sync succeeds restores .failed instead of .loading")
  @MainActor
  func testCancelledRetryRestoresInitialFailedState() async {
    let profile = Self.makeProfile()
    let gate = OutOfOrderGate()
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 1 {
        throw URLError(.timedOut)
      }
      return try await gate.suspend(id: invocation)
    }

    let browser = RemoteTransferBrowser(backendFactory: { _ in backend })
    browser.setSceneActivity(.inactive)
    browser.configureServer(profile)

    #expect(!(await browser.performFetch()))
    guard case .failed(let expectedMessage) = browser.viewState else {
      Issue.record("Expected initial .failed state, got \(browser.viewState)")
      return
    }

    let retryTask = Task { await browser.performFetch(forceFullSync: true) }
    await gate.waitForEntry(id: 2)
    #expect(browser.viewState == .loading)

    await gate.fail(id: 2, error: CancellationError())
    #expect(!(await retryTask.value))
    #expect(browser.viewState == .failed(message: expectedMessage))
    #expect(!browser.isRefreshing)

    // Cancelling during a bounded resync retry (unresolved identity -> retry -> cancelled)
    // must also restore `.failed` instead of stranding `.loading`.
    await backend.setHandler { _, invocation in
      if invocation == 3 {
        return TorrentDeltaResponse(
          torrents: [], removedIDs: [], hasUnresolvedIdentityChanges: true)
      }
      return try await gate.suspend(id: invocation)
    }
    let resyncRetryTask = Task { await browser.performFetch(forceFullSync: true) }
    await gate.waitForEntry(id: 4)
    await gate.fail(id: 4, error: CancellationError())
    #expect(!(await resyncRetryTask.value))
    #expect(browser.viewState == .failed(message: expectedMessage))
    #expect(!browser.isRefreshing)
  }

  @Test("Local search cannot dismiss a saved server warning")
  @MainActor
  func testSearchPreservesConfigurationError() {
    let browser = RemoteTransferBrowser()
    browser.configureUnavailable(message: "Keychain unavailable")
    browser.setSearchQuery("linux")
    browser.clearFiltersAndSearch()
    #expect(browser.viewState == .configurationUnavailable(message: "Keychain unavailable"))
  }

  @Test("Wire telemetry stays unavailable until the daemon supplies values")
  func testMissingWireTelemetry() throws {
    let data = Data(#"{"id":1,"name":"Sample","totalSize":100,"rateUpload":null}"#.utf8)
    let torrent = try JSONDecoder().decode(Torrent.self, from: data)
    let roundTrip = try JSONDecoder().decode(Torrent.self, from: JSONEncoder().encode(torrent))
    for sample in [torrent, roundTrip, torrent.withPeers([])] {
      let row = TransferRowPresentation(torrent: sample)
      #expect(row.isSizeKnown)
      #expect(row.progressText == "—")
      #expect(row.downloadRateText == "—")
      #expect(row.uploadRateText == "—")
      #expect(row.ratioText == "—")
    }
  }

  @Test("Recovery reconciles removals after a failed full sync")
  @MainActor
  func testRecoveryReconcilesSnapshot() async {
    let profile = Self.makeProfile()
    let row = Self.makeTorrent(hash: String(repeating: "a", count: 40), name: "Old")
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 2 { throw URLError(.timedOut) }
      return TorrentDeltaResponse(torrents: invocation == 1 ? [row] : [], removedIDs: [])
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend }, initialSceneActivity: .inactive)
    browser.configureServer(profile)
    #expect(await browser.performFetch())
    browser.selectTorrent(row.id)
    #expect(!(await browser.performFetch(forceFullSync: true)))
    await browser.retry()
    #expect(await backend.deltaTargets == [.all, .all, .all])
    #expect(browser.selectedTorrentID == nil)
    #expect(browser.viewState == .empty)
  }

  @Test("Session rotation invalidates a recently-active response")
  @MainActor
  func testSessionRotationReconcilesSnapshot() async throws {
    let profile = Self.makeProfile()
    let url = try #require(profile.rpcURL)
    let transport = ScriptedRPCTransport { _, index in
      if index == 1 || index == 3 {
        let response = try Self.makeHTTPResponse(
          url: url, statusCode: 409, headerFields: ["X-Transmission-Session-Id": "s\(index)"])
        return (Data(), response)
      }
      let rows = index == 2 ? #"[{"id":1,"name":"Old"}]"# : "[]"
      let json = #"{"result":"success","arguments":{"torrents":\#(rows)}}"#
      return (Data(json.utf8), try Self.makeHTTPResponse(url: url, statusCode: 200))
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    #expect(await browser.performFetch())
    #expect(browser.viewState == .populated)
    #expect(await browser.performFetch())
    #expect(browser.viewState == .empty)
  }

  @Test("Newer failures supersede late successes and session retries")
  @MainActor
  func testNewerFailureSupersedesOldRequest() async {
    let profile = Self.makeProfile()
    for sessionError in [false, true] {
      let gate = OutOfOrderGate()
      let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
        if invocation == 1 { return try await gate.suspend(id: invocation) }
        if invocation == 2 { throw URLError(.timedOut) }
        return TorrentDeltaResponse(torrents: [], removedIDs: [])
      }
      let browser = RemoteTransferBrowser(
        backendFactory: { _ in backend }, initialSceneActivity: .inactive)
      browser.configureServer(profile)
      let older = Task { await browser.performFetch() }
      await gate.waitForEntry(id: 1)
      #expect(!(await browser.performFetch()))
      if sessionError {
        await gate.fail(id: 1, error: TransmissionRPCError.profileChanged)
      } else {
        await gate.resolve(id: 1, response: TorrentDeltaResponse(torrents: [], removedIDs: []))
      }
      #expect(!(await older.value))
      #expect(browser.freshnessState.isStale)
      #expect(browser.backoffPolicy.consecutiveFailures == 1)
      #expect(await backend.callCount == 2)
    }
  }

  @Test("Foreground sync supersedes manual requests from before suspension")
  @MainActor
  func testForegroundSupersedesManualRefresh() async {
    let profile = Self.makeProfile()
    let gate = OutOfOrderGate()
    let sleeper = ControlledSleeper()
    let row = Self.makeTorrent(hash: String(repeating: "b", count: 40), name: "Old")
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 2 { return try await gate.suspend(id: invocation) }
      return TorrentDeltaResponse(torrents: invocation == 1 ? [row] : [], removedIDs: [])
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend }, initialSceneActivity: .inactive,
      sleepOperation: { try await sleeper.sleep($0) }
    )
    defer { browser.stopPolling() }
    browser.configureServer(profile)
    browser.setSceneActivity(.active)
    await sleeper.waitForSleepCount(1)
    let manual = Task { await browser.refreshNow(forceFullSync: true) }
    await gate.waitForEntry(id: 2)
    browser.setSceneActivity(.background)
    browser.setSceneActivity(.active)
    #expect(browser.activePollingLoopCount == 1)
    await gate.resolve(id: 2, response: TorrentDeltaResponse(torrents: [row], removedIDs: []))
    await manual.value
    await sleeper.waitForSleepCount(2)
    #expect(await backend.deltaTargets == [.all, .all, .all])
    #expect(browser.viewState == .empty)
  }

  @Test("Cancelling a consumed qBittorrent response reconciles the next snapshot")
  @MainActor
  func testCancelledResponseReconcilesRemoval() async {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let row = Self.makeTorrent(hash: String(repeating: "c", count: 40), name: "Removed")
    let gate = OutOfOrderGate()
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 2 { return try await gate.suspend(id: invocation) }
      return TorrentDeltaResponse(torrents: invocation == 1 ? [row] : [], removedIDs: [])
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend }, initialSceneActivity: .inactive)
    browser.configureServer(profile)
    #expect(await browser.performFetch())
    browser.selectTorrent(row.id)
    let pending = Task { await browser.performFetch() }
    await gate.waitForEntry(id: 2)
    pending.cancel()
    await gate.resolve(id: 2, response: TorrentDeltaResponse(torrents: [], removedIDs: [row.id]))
    #expect(!(await pending.value))
    #expect(await browser.performFetch())
    #expect(await backend.deltaTargets == [.all, .recentlyActive, .all])
    #expect(browser.viewState == .empty)
    #expect(browser.selectedTorrentID == nil)
  }

  @Test("Search uses the displayed title while credentials remain redacted")
  func testTransferTitleSearch() {
    let locale = Locale(identifier: "en")
    let title = Self.makeTorrent(hash: String(repeating: "a", count: 40), name: "Basic Mathematics")
    let row = TransferRowPresentation(torrent: title)
    #expect(row.name == "Basic Mathematics")
    let file = Self.makeTorrent(hash: String(repeating: "c", count: 40), name: "Basic Instinct.mkv")
    #expect(TransferRowPresentation(torrent: file).name == file.name)
    let query = TransferSearchIndex.prepareQuery("Mathematics", locale: locale)
    var index = TransferSearchIndex(localeIdentifier: "en")
    index.ensureBuilt(torrents: [title], localeIdentifier: "en")
    #expect(index.matches(torrent: title, preparedQuery: query))

    for name in [
      "Authorization: Basic Mathematics", "Basic dXNlcjpwYXNz", "Bearer sampletoken",
      "Basic Mathematics passkey=namesecret",
    ] {
      let torrent = Self.makeTorrent(hash: String(repeating: "b", count: 40), name: name)
      let displayName = TransferRowPresentation(torrent: torrent).name
      let indexed = TransferSearchIndex.makeIndexedText(for: torrent, locale: locale)
      #expect(displayName.contains("REDACTED"))
      for secret in ["dXNlcjpwYXNz", "sampletoken", "namesecret"] {
        #expect(!displayName.contains(secret))
        #expect(!indexed.contains(secret.lowercased()))
      }
      if name.hasPrefix("Authorization:") {
        #expect(!indexed.contains("mathematics"))
      } else if name.hasPrefix("Basic Mathematics") {
        #expect(displayName.hasPrefix("Basic Mathematics"))
      }
    }
    #expect(SensitiveTextRedactor.redactSensitiveText("Basic Mathematics") == "Basic REDACTED")
  }

  @Test("Localized fallback names are searchable for blank and omitted wire names")
  func testFallbackNameSearch() throws {
    let payload = #"[{"id":1,"name":"   "},{"id":2},{"id":3,"name":"Untitled Torrent"}]"#
    let rows = try JSONDecoder().decode([Torrent].self, from: Data(payload.utf8))
    let data = try JSONEncoder().encode(rows.map { $0.withPeers([]) })
    let restored = try JSONDecoder().decode([Torrent].self, from: data)
    for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        let locale = Locale(identifier: L10n.currentLocale)
        let fallback = L10n.string("Untitled Torrent")
        let query = TransferSearchIndex.prepareQuery(fallback, locale: locale)
        var index = TransferSearchIndex()
        index.ensureBuilt(torrents: restored, localeIdentifier: L10n.currentLocale)
        for torrent in restored.prefix(2) {
          #expect(TransferRowPresentation(torrent: torrent).name == fallback)
          #expect(index.matches(torrent: torrent, preparedQuery: query))
        }
        #expect(TransferRowPresentation(torrent: restored[2]).name == "Untitled Torrent")
      }
    }
  }

  @Test("URL-valued names and search fields never expose passkeys")
  func testRedactedTransferFields() {
    let torrent = Self.makeTorrent(
      hash: String(repeating: "d", count: 40),
      name: "https://pt.example/file?passkey=namesecret",
      downloadDir: "https://pt.example/dir?passkey=dirsecret",
      labels: ["passkey=labelsecret", "Featured"]
    )
    let row = TransferRowPresentation(torrent: torrent)
    #expect(!row.name.contains("namesecret"))
    #expect(row.name.contains("pt.example"))
    let locale = Locale(identifier: "en")
    let indexed = TransferSearchIndex.makeIndexedText(for: torrent, locale: locale)
    for secret in ["namesecret", "dirsecret", "labelsecret"] {
      #expect(!indexed.contains(secret))
    }
    #expect(indexed.contains("featured"))
  }

  @Test("Language changes translate initial and stale 403 guidance without restarting retries")
  @MainActor
  func testForbiddenLanguageChange() async {
    for engine in [EngineKind.qbittorrent, .transmission] {
      let profile = Self.makeProfile(engine: engine)
      let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
        if invocation == 2 { return TorrentDeltaResponse(torrents: [], removedIDs: []) }
        throw TransmissionRPCError.forbidden
      }
      let browser = RemoteTransferBrowser(
        backendFactory: { _ in backend }, initialSceneActivity: .inactive)
      browser.configureServer(profile)
      let translated = L10n.withLanguageMode(.simplifiedChinese) {
        let diagnosis = ServerConnectionErrorClassifier.classify(
          error: TransmissionRPCError.forbidden, rawTransportError: nil, profile: profile)
        return ([diagnosis.message] + diagnosis.recoverySteps.prefix(1)).joined(separator: " ")
      }
      for initial in [true, false] {
        let success = await L10n.withLanguageMode(.english) { await browser.performFetch() }
        #expect(!success)
        guard
          case .stale(let date, .refreshFailed(let message, let count, let delay)) =
            browser.freshnessState
        else {
          Issue.record("Expected a failure")
          return
        }
        #expect(message != translated)
        L10n.withLanguageMode(.simplifiedChinese) { browser.refreshLocalization() }
        #expect(
          browser.freshnessState
            == .stale(
              lastUpdated: date,
              reason: .refreshFailed(
                message: translated, consecutiveFailures: count, nextRetryDelay: delay))
        )
        if initial {
          #expect(browser.viewState == .failed(message: translated))
          #expect(await browser.performFetch())
        } else {
          #expect(browser.viewState == .empty)
        }
      }
    }
  }

  @Test("Initial and stale HTTP 403 errors identify the correct daemon")
  @MainActor
  func testForbiddenDiagnosis() async {
    for engine in [EngineKind.qbittorrent, .transmission] {
      let profile = Self.makeProfile(engine: engine)
      let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
        if invocation == 2 { return TorrentDeltaResponse(torrents: [], removedIDs: []) }
        throw TransmissionRPCError.forbidden
      }
      let browser = RemoteTransferBrowser(
        backendFactory: { _ in backend }, initialSceneActivity: .inactive)
      browser.configureServer(profile)
      #expect(!(await browser.performFetch()))
      guard case .failed(let message) = browser.viewState else {
        Issue.record("Expected an initial failure")
        return
      }
      #expect(message.contains(engine.displayName))
      #expect(message.contains("403"))
      #expect(message.contains("rpc-whitelist") == (engine == .transmission))
      #expect(await browser.performFetch())
      #expect(!(await browser.performFetch()))
      guard case .stale(_, .refreshFailed(let stale, _, _)) = browser.freshnessState else {
        Issue.record("Expected a stale failure")
        return
      }
      #expect(stale == message)
    }
  }

  private actor SuspendedSyncTransport: RPCTransport {
    private let gate = AsyncStream<Void>.makeStream()
    private(set) var queries: [String] = []
    private(set) var cancelled = false

    func release() { gate.continuation.finish() }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      let response = try Issue336RemoteTransferBrowserTests.makeHTTPResponse(
        url: url, statusCode: 200, headerFields: ["Set-Cookie": "SID=test; Path=/"])
      if url.path.hasSuffix("/auth/login") { return (Data("Ok.".utf8), response) }
      guard url.path.hasSuffix("/sync/maindata") else { throw URLError(.unsupportedURL) }
      queries.append(url.query ?? "")
      let index = queries.count
      if index == 2 {
        for await _ in gate.stream {}
        cancelled = Task.isCancelled
        try Task.checkCancellation()
      }
      let payload = #"{"rid":\#(index),"full_update":true,"torrents":{}}"#
      return (Data(payload.utf8), response)
    }
  }

  @Test("Suspending cancels the manual qBittorrent request holding the sync slot")
  @MainActor
  func testResumeReleasesSyncSlot() async throws {
    let transport = SuspendedSyncTransport()
    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      basePollingInterval: 60
    )
    defer { browser.stopPolling() }
    browser.configureServer(Self.makeProfile(engine: .qbittorrent))
    let warmup = ContinuousClock.now.advanced(by: .seconds(60))
    while browser.viewState != .empty && ContinuousClock.now < warmup { await Task.yield() }
    try #require(browser.viewState == .empty)

    let manual = Task { await browser.refreshNow() }
    let entry = ContinuousClock.now.advanced(by: .seconds(60))
    while await transport.queries.count < 2 && ContinuousClock.now < entry { await Task.yield() }
    browser.setSceneActivity(.background)
    browser.setSceneActivity(.active)
    browser.setSceneActivity(.active)
    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    while await transport.queries.count < 3 && ContinuousClock.now < deadline { await Task.yield() }
    #expect(await transport.cancelled)
    #expect(await transport.queries == ["rid=0", "rid=1", "rid=0"])
    await transport.release()
    await manual.value
    #expect(browser.activePollingLoopCount == 1)
    #expect(browser.backoffPolicy.consecutiveFailures == 0)
  }

  @Test("Unknown status stays out of Paused and partial rates are not totals")
  @MainActor
  func testUnavailableStatusAndRates() async throws {
    let payload = """
      [
        {"id":1,"name":"Unknown","rateDownload":42,"rateUpload":0},
        {"id":2,"name":"Paused","status":0,"rateUpload":0}
      ]
      """
    let rows = try JSONDecoder().decode([Torrent].self, from: Data(payload.utf8))
    let profile = Self.makeProfile()
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 1 { throw URLError(.timedOut) }
      return TorrentDeltaResponse(torrents: rows, removedIDs: [])
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend }, initialSceneActivity: .inactive)
    browser.configureServer(profile)
    #expect(browser.aggregateDownloadSpeed == nil)
    #expect(!(await browser.performFetch()))
    #expect(browser.aggregateUploadSpeed == nil)
    #expect(await browser.performFetch())
    #expect(browser.aggregateDownloadSpeed == nil)
    #expect(browser.aggregateUploadSpeed == 0)
    #expect(browser.visibleRows.first { $0.name == "Unknown" }?.stateLabel == "—")
    #expect(browser.filterCounts[.paused] == 1)
    browser.setFilter(.paused)
    #expect(browser.visibleRows.map(\.name) == ["Paused"])
    let encoded = try JSONEncoder().encode(rows[0].withPeers([]))
    let restored = try JSONDecoder().decode(Torrent.self, from: encoded)
    #expect(TransferRowPresentation(torrent: restored).stateLabel == "—")
  }

  @Test("qBittorrent retains explicit rates and state across deltas and resets on full sync")
  @MainActor
  func testSparseServerState() async throws {
    let profile = Self.makeProfile(engine: .qbittorrent)
    let hash = String(repeating: "a", count: 40)
    let transport = ScriptedRPCTransport { request, index in
      let url = try #require(request.url)
      let http = try Self.makeHTTPResponse(
        url: url, statusCode: 200, headerFields: ["Set-Cookie": "SID=test; Path=/"])
      if url.path.hasSuffix("/auth/login") { return (Data("Ok.".utf8), http) }
      let body: String
      switch index {
      case 2:
        body = #"{"rid":1,"full_update":true,"torrents":{"\#(hash)":{"dlspeed":42}}}"#
      case 3:
        body = """
          {"rid":2,"server_state":{"dl_info_speed":0},
           "torrents":{"\(hash)":{"state":"stoppedDL","upspeed":23}}}
          """
      case 4:
        body = #"{"rid":3,"torrents":{"\#(hash)":{"name":"Updated"}}}"#
      default:
        body = #"{"rid":4,"full_update":true,"torrents":{"\#(hash)":{"dlspeed":55}}}"#
      }
      return (Data(body.utf8), http)
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    await L10n.withLanguageMode(.spanish) {
      #expect(await browser.performFetch())
      browser.setSearchQuery("Torrent sin título")
      #expect(browser.visibleRows.first?.name == "Torrent sin título")
      browser.clearFiltersAndSearch()
    }
    #expect(browser.aggregateDownloadSpeed == 42)
    #expect(browser.aggregateUploadSpeed == nil)
    #expect(browser.visibleRows.first?.stateLabel == "—")
    #expect(browser.filterCounts[.paused] == 0)
    for _ in 0..<2 {
      #expect(await browser.performFetch())
      #expect(browser.aggregateDownloadSpeed == 0)
      #expect(browser.aggregateUploadSpeed == 23)
      #expect(browser.filterCounts[.paused] == 1)
    }
    #expect(await browser.performFetch(forceFullSync: true))
    #expect(browser.aggregateDownloadSpeed == 55)
    #expect(browser.aggregateUploadSpeed == nil)
    #expect(browser.filterCounts[.paused] == 0)
  }

  @Test("A sleeping polling loop does not retain its browser")
  @MainActor
  func testPollingSleepDoesNotRetainBrowser() async {
    let profile = Self.makeProfile()
    let sleeper = ControlledSleeper()
    let backend = ProgrammableTransferBackend(profile: profile) { _, _ in
      TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    var browser: RemoteTransferBrowser? = RemoteTransferBrowser(
      backendFactory: { _ in backend }, sleepOperation: { try await sleeper.sleep($0) })
    weak var owner = browser
    browser?.configureServer(profile)
    await sleeper.waitForSleepCount(1)
    browser = nil
    #expect(owner == nil)
    owner?.stopPolling()
  }

  @Test("Stopping during a manual refresh prevents its completion restarting polling")
  @MainActor
  func testStopWhileRefreshing() async {
    let profile = Self.makeProfile()
    let gate = OutOfOrderGate()
    let sleeper = ControlledSleeper()
    let backend = ProgrammableTransferBackend(profile: profile) { _, invocation in
      if invocation == 2 { return try await gate.suspend(id: invocation) }
      return TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend }, sleepOperation: { try await sleeper.sleep($0) })
    defer { browser.stopPolling() }
    browser.configureServer(profile)
    await sleeper.waitForSleepCount(1)
    let manual = Task { await browser.refreshNow() }
    await gate.waitForEntry(id: 2)
    browser.stopPolling()
    await gate.resolve(id: 2, response: TorrentDeltaResponse(torrents: [], removedIDs: []))
    await manual.value
    #expect(browser.activePollingLoopCount == 0)
    #expect(!browser.isRefreshing)
  }
}
