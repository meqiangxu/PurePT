import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #342 Mobile Safety, H&R, and Redaction")
struct Issue342MobileSafetyTests {
  // MARK: - Dual-Backend Mock Transport Fixtures

  private final class DualBackendMockState: @unchecked Sendable {
    private let lock = NSLock()
    var dht: Bool?
    var pex: Bool?
    var lpd: Bool?
    var enforceShouldSucceed = true
    var forcedSessionError: Error?
    var torrents: [Torrent] = []
    var fileLists: [TorrentID: [TorrentFile]] = [:]
    var failFileLists = false
    var rotateOnceOn: String?

    func rotateIfRequested(_ method: String) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard rotateOnceOn == method else { return false }
      rotateOnceOn = nil
      dht = true
      return true
    }

    var omitTrackerStats = false
    var trackerResponse: [String]?
    var recordedMutations: [String] = []
    var lastEnforcePayload: String?
    var sessionVersion = "4.0.6"

    func snapshot() -> (
      dht: Bool?, pex: Bool?, lpd: Bool?, enforceOK: Bool, sessionError: Error?,
      torrents: [Torrent], fileLists: [TorrentID: [TorrentFile]], failFileLists: Bool,
      version: String, trackerResponse: [String]?, omitTrackerStats: Bool
    ) {
      lock.lock()
      defer { lock.unlock() }
      return (
        dht, pex, lpd, enforceShouldSucceed, forcedSessionError, torrents, fileLists,
        failFileLists, sessionVersion, trackerResponse, omitTrackerStats
      )
    }

    func recordMutation(_ entry: String, payload: String? = nil) {
      lock.lock()
      defer { lock.unlock() }
      recordedMutations.append(entry)
      if let payload {
        lastEnforcePayload = payload
      }
    }

    func applyEnforce(dht: Bool?, pex: Bool?, lpd: Bool?) {
      lock.lock()
      defer { lock.unlock() }
      guard enforceShouldSucceed else { return }
      if let dht { self.dht = dht }
      if let pex { self.pex = pex }
      if let lpd { self.lpd = lpd }
    }

    func mutations() -> [String] {
      lock.lock()
      defer { lock.unlock() }
      return recordedMutations
    }

    func enforcePayload() -> String? {
      lock.lock()
      defer { lock.unlock() }
      return lastEnforcePayload
    }

    func update(block: (DualBackendMockState) -> Void) {
      lock.lock()
      defer { lock.unlock() }
      block(self)
    }
  }

  private struct DualBackendTransport: RPCTransport {
    let engine: EngineKind
    let state: DualBackendMockState

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      guard let url = request.url else {
        throw URLError(.badURL)
      }
      switch engine {
      case .transmission:
        return try handleTransmission(request: request, url: url)
      case .qbittorrent:
        return try handleQBittorrent(request: request, url: url)
      }
    }

    private func httpResponse(url: URL, status: Int = 200, headers: [String: String] = [:])
      -> HTTPURLResponse
    {
      HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
        ?? HTTPURLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
    }

    private func jsonData(_ object: Any) -> Data {
      (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    private func handleTransmission(request: URLRequest, url: URL) throws -> (Data, URLResponse) {
      let body = request.httpBody ?? Data()
      let raw = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let method = raw["method"] as? String ?? ""
      let args = raw["arguments"] as? [String: Any] ?? [:]
      let snap = state.snapshot()

      if state.rotateIfRequested(method) {
        return (
          Data(),
          httpResponse(
            url: url, status: 409, headers: ["X-Transmission-Session-Id": "rotated-test"])
        )
      }
      switch method {
      case "session-get":
        if let err = snap.sessionError { throw err }
        var sessionArgs: [String: Any] = [
          "version": snap.version,
          "rpc-version": 17,
          "download-dir": "/downloads",
        ]
        if let dht = snap.dht { sessionArgs["dht-enabled"] = dht }
        if let pex = snap.pex { sessionArgs["pex-enabled"] = pex }
        if let lpd = snap.lpd { sessionArgs["lpd-enabled"] = lpd }
        let payload = jsonData(["result": "success", "arguments": sessionArgs])
        return (payload, httpResponse(url: url))

      case "session-stats":
        let stats = [
          "activeTorrentCount": 0, "downloadSpeed": 0, "pausedTorrentCount": 0,
          "torrentCount": 0, "uploadSpeed": 0,
        ]
        return (jsonData(["result": "success", "arguments": stats]), httpResponse(url: url))

      case "session-set":
        let rawPayload = String(data: jsonData(args), encoding: .utf8)
        state.recordMutation("session-set", payload: rawPayload)
        state.applyEnforce(
          dht: args["dht-enabled"] as? Bool,
          pex: args["pex-enabled"] as? Bool,
          lpd: args["lpd-enabled"] as? Bool
        )
        return (jsonData(["result": "success", "arguments": [:]]), httpResponse(url: url))

      case "torrent-get":
        let requestedFields = args["fields"] as? [String] ?? []
        let wantsFiles = requestedFields.contains("files")
        let requestedIDs = args["ids"] as? [String]
        let filtered: [Torrent]
        if let requestedIDs {
          let idSet = Set(requestedIDs.map { $0.lowercased() })
          filtered = snap.torrents.filter { idSet.contains($0.id.rawValue.lowercased()) }
        } else {
          filtered = snap.torrents
        }
        let rows: [[String: Any]] = filtered.enumerated().map { idx, t in
          var dict: [String: Any] = [
            "id": t.transmissionID ?? (idx + 1),
            "hashString": t.id.rawValue,
            "name": t.name,
            "status": t.telemetry.status ? t.status.rawValue : 99,
            "percentDone": t.percentDone,
            "totalSize": t.totalSize,
            "sizeWhenDone": t.sizeWhenDone,
            "leftUntilDone": t.leftUntilDone,
            "rateDownload": t.rateDownload,
            "rateUpload": t.rateUpload,
            "uploadRatio": t.uploadRatio,
            "uploadedEver": t.uploadedEver,
            "downloadedEver": t.downloadedEver,
            "secondsSeeding": t.secondsSeeding,
            "downloadDir": t.downloadDir,
            "isPrivate": t.isPrivate,
            "addedDate": t.addedDate,
            "error": t.error,
            "errorString": t.errorString,
            "trackerStats": t.trackerStats.map { stat in
              [
                "id": stat.id,
                "announce": stat.announce,
                "scrape": stat.scrape,
                "host": stat.host,
                "tier": stat.tier,
                "lastAnnounceSucceeded": stat.lastAnnounceSucceeded,
                "lastAnnounceResult": stat.lastAnnounceResult,
                "lastAnnounceTime": stat.lastAnnounceTime,
                "lastAnnouncePeerCount": stat.lastAnnouncePeerCount,
              ] as [String: Any]
            },
          ]
          if snap.omitTrackerStats { dict.removeValue(forKey: "trackerStats") }
          if t.isPrivateUnknown { dict.removeValue(forKey: "isPrivate") }
          if wantsFiles {
            if snap.failFileLists {
              return dict
            }
            let files = snap.fileLists[t.id] ?? t.files
            dict["files"] = files.map { file in
              [
                "name": file.name,
                "length": file.length,
                "bytesCompleted": file.bytesCompleted,
              ] as [String: Any]
            }
          }
          return dict
        }
        if wantsFiles && snap.failFileLists {
          return (
            jsonData(["result": "file list failed"]),
            httpResponse(url: url, status: 500)
          )
        }
        return (
          jsonData(["result": "success", "arguments": ["torrents": rows]]),
          httpResponse(url: url)
        )

      case "torrent-stop":
        state.recordMutation("torrent-stop")
        return (jsonData(["result": "success", "arguments": [:]]), httpResponse(url: url))

      case "torrent-start":
        state.recordMutation("torrent-start")
        return (jsonData(["result": "success", "arguments": [:]]), httpResponse(url: url))

      case "torrent-remove":
        let deleteData = args["delete-local-data"] as? Bool ?? false
        state.recordMutation("torrent-remove:\(deleteData)")
        return (jsonData(["result": "success", "arguments": [:]]), httpResponse(url: url))

      default:
        return (jsonData(["result": "success", "arguments": [:]]), httpResponse(url: url))
      }
    }

    private func handleQBittorrent(request: URLRequest, url: URL) throws -> (Data, URLResponse) {
      let path = url.path
      let snap = state.snapshot()

      if state.rotateIfRequested(path) {
        return (Data(), httpResponse(url: url, status: 403))
      }
      if path.hasSuffix("/api/v2/auth/login") {
        return (
          Data("Ok.".utf8),
          httpResponse(url: url, headers: ["Set-Cookie": "QBT_SID_8080=synthetic_sid_999; Path=/"])
        )
      }
      if path.hasSuffix("/api/v2/app/version") {
        return (Data("v4.6.5".utf8), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/app/webapiVersion") {
        return (Data("2.9.3".utf8), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/transfer/info") {
        return (jsonData(["dl_info_speed": 0, "up_info_speed": 0]), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/transfer/speedLimitsMode") {
        return (Data("0".utf8), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/app/preferences") {
        if let err = snap.sessionError { throw err }
        var prefs: [String: Any] = ["save_path": "/downloads"]
        if let dht = snap.dht { prefs["dht"] = dht }
        if let pex = snap.pex { prefs["pex"] = pex }
        if let lpd = snap.lpd { prefs["lsd"] = lpd }
        return (jsonData(prefs), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/app/setPreferences") {
        let form = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        state.recordMutation("setPreferences", payload: form)
        let components = URLComponents(string: "https://example.invalid/?\(form)")
        let jsonText = components?.queryItems?.first(where: { $0.name == "json" })?.value ?? "{}"
        let parsed =
          (try? JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any]) ?? [:]
        state.applyEnforce(
          dht: parsed["dht"] as? Bool,
          pex: parsed["pex"] as? Bool,
          lpd: parsed["lsd"] as? Bool
        )
        return (Data(), httpResponse(url: url))
      }
      let isSync = path.hasSuffix("/api/v2/sync/maindata")
      if isSync || path.hasSuffix("/api/v2/torrents/info") {
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let hashFilter = queryItems.first(where: { $0.name == "hashes" })?.value
        let filtered: [Torrent]
        if let hashFilter, !hashFilter.isEmpty {
          let allowed = Set(hashFilter.split(separator: "|").map { $0.lowercased() })
          filtered = snap.torrents.filter { allowed.contains($0.id.rawValue.lowercased()) }
        } else {
          filtered = snap.torrents
        }
        let rows: [[String: Any]] = filtered.map { t in
          let qState: String
          switch t.status {
          case .stopped: qState = t.percentDone >= 1 ? "pausedUP" : "pausedDL"
          case .download, .downloadWait: qState = "downloading"
          case .seed, .seedWait: qState = "uploading"
          case .check, .checkWait: qState = "checkingUP"
          }
          return [
            "hash": t.id.rawValue,
            "name": t.name,
            "state": t.telemetry.status ? qState : "unknown",
            "progress": t.percentDone,
            "total_size": t.totalSize,
            "size": t.sizeWhenDone,
            "amount_left": t.leftUntilDone,
            "dlspeed": t.rateDownload,
            "upspeed": t.rateUpload,
            "ratio": t.uploadRatio,
            "uploaded": t.uploadedEver,
            "downloaded": t.downloadedEver,
            "seeding_time": t.secondsSeeding,
            "save_path": t.downloadDir,
            "tracker": t.status == .stopped ? "" : t.trackerStats.first?.announce ?? "",
            "trackers_count": t.trackerStats.count,
            "is_private": t.isPrivate,
            "added_on": Int64(t.addedDate),
          ]
        }
        if isSync {
          if queryItems.contains(where: { $0.name == "rid" && $0.value == "1" }) {
            return (jsonData(["rid": 2, "full_update": false]), httpResponse(url: url))
          }
          let entries = Dictionary(uniqueKeysWithValues: zip(filtered.map { $0.id.rawValue }, rows))
          if queryItems.contains(where: { $0.name == "rid" && $0.value == "2" }) {
            return (
              jsonData(["rid": 3, "full_update": false, "torrents": entries]),
              httpResponse(url: url)
            )
          }
          return (
            jsonData(["rid": 1, "full_update": true, "torrents": entries]), httpResponse(url: url)
          )
        }
        return (jsonData(rows), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/files") {
        if snap.failFileLists {
          return (Data("error".utf8), httpResponse(url: url, status: 500))
        }
        let hash =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first(where: { $0.name == "hash" })?.value ?? ""
        let id = TorrentID(hash)
        let files = snap.fileLists[id] ?? snap.torrents.first(where: { $0.id == id })?.files ?? []
        let rows: [[String: Any]] = files.enumerated().map { idx, file in
          [
            "index": idx,
            "name": file.name,
            "size": file.length,
            "progress": file.length > 0 ? Double(file.bytesCompleted) / Double(file.length) : 1.0,
            "priority": 1,
          ]
        }
        return (jsonData(rows), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/pause") {
        state.recordMutation("torrents/pause")
        return (Data(), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/resume") || path.hasSuffix("/api/v2/torrents/start") {
        state.recordMutation("torrents/resume")
        return (Data(), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/delete") {
        let form = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        let deleteFiles = form.contains("deleteFiles=true")
        state.recordMutation("torrents/delete:\(deleteFiles)")
        return (Data(), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/properties") {
        return (jsonData(["save_path": "/downloads"]), httpResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/trackers") {
        let hash = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first(where: { $0.name == "hash" })?.value
        let trackers = snap.torrents.first { $0.id.rawValue == hash }?.trackerStats ?? []
        let urls = snap.trackerResponse ?? trackers.map(\.announce)
        return (jsonData(urls.map { ["url": $0] }), httpResponse(url: url))
      }
      return (Data(), httpResponse(url: url))
    }
  }

  private actor UnsupportedCapabilitiesBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind = .transmission
    nonisolated let capabilities = BackendCapabilities(
      supportsTorrentBandwidthPriority: false,
      supportsHonorsSessionLimits: false,
      supportedFilePriorities: [.normal],
      supportsSeparateSeedQueueToggle: false,
      supportsArbitraryTurtleScheduleDays: false,
      supportsDHTControl: false,
      supportsPEXControl: true,
      supportsLPDControl: false
    )
    private(set) var currentProfile = ServerProfile(
      name: "Limited Daemon", host: "limited.example.invalid", password: "pw")
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(sessionID: "s", rotationCount: 0)
    func updateProfile(_ newProfile: ServerProfile) { currentProfile = newProfile }
    func clearSession() {}
    func getSession() async throws -> SessionConfig {
      SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig { try await getSession() }
    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}
    func getSessionStats() async throws -> SessionStats { SessionStats() }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      []
    }
    func portTest() async throws -> Bool { false }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 0)
    }
    func getTorrents(
      ids: [TorrentID]?, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] { [] }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    func getTorrentDelta(
      target: TorrentQueryTarget, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse { TorrentDeltaResponse(torrents: [], removedIDs: []) }
    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
    func addTorrent(
      metainfoBase64: String, downloadDir: String?, paused: Bool, labels: [String],
      filesUnwanted: [Int], canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("a"),
        transmissionID: 1,
        name: "a",
        hashString: "a",
        isDuplicate: false
      )
    }
    func addTorrent(
      filenameOrMagnet: String, downloadDir: String?, paused: Bool, labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("a"),
        transmissionID: 1,
        name: "a",
        hashString: "a",
        isDuplicate: false
      )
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

  private func makeBackend(engine: EngineKind, state: DualBackendMockState) -> (any TorrentBackend)
  {
    let profile = ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000342") ?? UUID(),
      name: "\(engine.displayName) Test",
      host: "192.168.1.42",
      port: engine.defaultPort,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: "synth_password_342",
      engine: engine
    )
    let transport = DualBackendTransport(engine: engine, state: state)
    return TorrentBackendFactory.makeBackend(profile: profile, transport: transport)
  }

  private func makeTorrent(
    hash: String,
    name: String,
    transmissionID: Int? = nil,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    ratio: Double = 0.25,
    secondsSeeding: Int64 = 1_000,
    downloadedEver: Int64 = 1_000_000,
    downloadDir: String = "/downloads",
    trackerURL: String = "https://tracker.example.org/announce?passkey=synth_passkey_abc123",
    additionalTrackers: [TrackerStat] = [],
    isPrivate: Bool = true,
    isPrivateUnknown: Bool = false,
    files: [TorrentFile] = [
      TorrentFile(name: "movie.mkv", length: 1_000_000, bytesCompleted: 1_000_000)
    ]
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      transmissionID: transmissionID,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: 1_000_000,
      leftUntilDone: percentDone >= 1.0 ? 0 : Int64(Double(1_000_000) * (1.0 - percentDone)),
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: ratio,
      uploadedEver: 0,
      downloadedEver: downloadedEver,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_735_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: trackerURL,
          scrape: "",
          host: TrackerHitAndRunOverride.normalizeHost(trackerURL),
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 0,
          lastAnnouncePeerCount: 5
        )
      ] + additionalTrackers,
      files: files,
      isPrivate: isPrivate,
      isPrivateUnknown: isPrivateUnknown,
      sizeWhenDone: 1_000_000,
      secondsSeeding: secondsSeeding
    )
  }

  @Test("Confirmation cannot authorize a replacement collision or another profile")
  func testBoundConfirmation() async throws {
    for engine in EngineKind.allCases {
      let state = DualBackendMockState()
      let backend = makeBackend(engine: engine, state: state)
      let guardObj = MobileSafetyGuard()
      let target = makeTorrent(hash: String(repeating: "a", count: 40), name: "target")
      let sibling = makeTorrent(hash: String(repeating: "b", count: 40), name: "old")
      let replacement = makeTorrent(hash: String(repeating: "c", count: 40), name: "new")
      state.update { $0.torrents = [target, sibling] }
      let action = ProtectedTransferAction.remove(deleteLocalData: true)
      let preview = await guardObj.prepareTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
      #expect(preview.collisionReport.affectedSiblingCount == 1)
      state.update { $0.torrents = [target, replacement] }
      let changed = try await guardObj.executeConfirmedTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction,
        using: backend, confirmedReport: preview)
      if case .needsReconfirmation(let fresh) = changed {
        #expect(fresh.collisionReport.collisions.first?.id == replacement.id)
      } else {
        Issue.record("A new sibling requires confirmation")
      }
      #expect(state.mutations().isEmpty)
      state.update { $0.torrents = [target, sibling] }
      var profile = await backend.currentProfile
      profile.host = "192.168.1.43"
      await backend.updateProfile(profile)
      await #expect(throws: TransmissionRPCError.profileChanged) {
        try await guardObj.executeConfirmedTransferAction(
          targetIDs: [target.id], action: action, entryPoint: .singleTaskAction,
          using: backend, confirmedReport: preview)
      }
      #expect(state.mutations().isEmpty)
      let fresh = await guardObj.prepareTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
      let confirmed = try await guardObj.executeConfirmedTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction,
        using: backend, confirmedReport: fresh)
      if case .executed(let ids, _) = confirmed {
        #expect(ids == [target.id])
      } else {
        Issue.record("Unchanged confirmed payload should be dispatched")
      }
    }
  }

  @Test("Connection statistics cannot certify flags from a previous daemon session")
  func testConnectionSessionRotation() async throws {
    let (defaults, suite) = try CoreTestUserDefaults.makeIsolated(scope: "issue342-rotation")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    for engine in EngineKind.allCases {
      let state = DualBackendMockState()
      state.dht = false
      state.pex = false
      state.lpd = false
      state.rotateOnceOn = engine == .transmission ? "session-stats" : "/api/v2/transfer/info"
      let profile = await makeBackend(engine: engine, state: state).currentProfile
      let controller = SingleServerProfileController(
        store: PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore()),
        transportFactory: { _ in DualBackendTransport(engine: engine, state: state) })
      let summary = try await controller.testConnection(profile: profile).get()
      #expect(state.snapshot().dht == true)
      #expect(!summary.isPTSafe)
      #expect(summary.ptSafeAssessment.isUnsafe)
    }
  }

  @Test("Active imports cannot use preferences from before qBittorrent reauthentication")
  func testImportSessionRotation() async {
    for entry in [SafetyEntryPoint.manualImport, .shareImport] {
      let state = DualBackendMockState()
      state.dht = false
      state.pex = false
      state.lpd = false
      state.enforceShouldSucceed = false
      state.rotateOnceOn = "/api/v2/app/webapiVersion"
      let report = await MobileSafetyGuard().prepareImport(
        source: .remoteURL("https://downloads.example/file.torrent"), entryPoint: entry,
        startPaused: false, destinationDir: nil,
        using: makeBackend(engine: .qbittorrent, state: state))
      #expect(state.snapshot().dht == true)
      #expect(!report.ptSafeAssessment.isVerified)
      #expect(!report.canProceed)
    }
  }

  @Test("Session rotation during confirmation or start must not replay authorized RPCs")
  func testSessionRotation() async throws {
    for engine in EngineKind.allCases {
      let reads = engine == .transmission ? "torrent-get" : "/api/v2/torrents/info"
      let starts = engine == .transmission ? "torrent-start" : "/api/v2/torrents/resume"
      for trigger in [reads, starts] {
        let state = DualBackendMockState()
        let target = makeTorrent(
          hash: String(repeating: "a", count: 40), name: "target",
          status: .stopped)
        state.torrents = [target]
        state.dht = false
        state.pex = false
        state.lpd = false
        let backend = makeBackend(engine: engine, state: state)
        let guardObj = MobileSafetyGuard()
        let preview = await guardObj.prepareTransferAction(
          targetIDs: [target.id], action: .resume, entryPoint: .singleTaskAction, using: backend)
        #expect(preview.ptSafeAssessment?.isVerified == true)
        state.update { $0.rotateOnceOn = trigger }
        do {
          let outcome = try await guardObj.executeConfirmedTransferAction(
            targetIDs: [target.id], action: .resume, entryPoint: .singleTaskAction,
            using: backend, confirmedReport: preview)
          if case .executed = outcome { Issue.record("Dispatched after session rotation") }
        } catch TransmissionRPCError.profileChanged {
          // A detected rotation may invalidate an in-flight confirmation.
        }
        #expect(state.snapshot().dht == true)
        #expect(state.mutations().isEmpty)
        state.update { $0.dht = false }
        let current = await guardObj.prepareTransferAction(
          targetIDs: [target.id], action: .resume, entryPoint: .singleTaskAction, using: backend)
        let retried = try await guardObj.executeConfirmedTransferAction(
          targetIDs: [target.id], action: .resume, entryPoint: .singleTaskAction,
          using: backend, confirmedReport: current)
        if case .executed(let ids, _) = retried {
          #expect(ids == [target.id])
        } else {
          Issue.record("A fresh confirmation must still work after rotation")
        }
      }
    }
  }

  @Test("An unresolved tracker row cannot clear a stricter H&R override")
  func testIncompleteTrackerRows() async {
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "strict.example",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    for engine in EngineKind.allCases {
      let state = DualBackendMockState()
      let target = makeTorrent(
        hash: String(repeating: "b", count: 40), name: "stopped", status: .stopped,
        secondsSeeding: 80 * 3600, trackerURL: "")
      state.torrents = [target]
      let preview = await MobileSafetyGuard(hitAndRunPolicy: policy).prepareTransferAction(
        targetIDs: [target.id], action: .remove(deleteLocalData: false),
        entryPoint: .singleTaskAction, using: makeBackend(engine: engine, state: state))
      #expect(preview.blockedIDs == [target.id])
      #expect(preview.items.first?.restrictions == [.inventoryUnavailable])
    }
  }

  @Test("Ambiguous identities and missing Transmission tracker metadata block dispatch")
  func testUnreliableInventory() async throws {
    let state = DualBackendMockState()
    let backend = makeBackend(engine: .transmission, state: state)
    let target = makeTorrent(
      hash: String(repeating: "a", count: 40), name: "target", transmissionID: 7,
      secondsSeeding: 130 * 3600)
    let action = ProtectedTransferAction.remove(deleteLocalData: false)
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "tracker.example.org",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    let guardObj = MobileSafetyGuard(hitAndRunPolicy: policy)
    for other in [
      makeTorrent(hash: target.id.rawValue, name: "duplicate hash", transmissionID: 9),
      makeTorrent(hash: String(repeating: "b", count: 40), name: "duplicate ID", transmissionID: 7),
      nil,
    ] {
      state.update {
        if let other {
          $0.torrents = [target, other]
        } else {
          $0.torrents = [
            makeTorrent(hash: target.id.rawValue, name: "target", secondsSeeding: 80 * 3600)
          ]
        }
        $0.omitTrackerStats = other == nil
      }
      let report = await guardObj.prepareTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
      #expect(report.blockedIDs == [target.id])
      #expect(report.items.first?.restrictions == [.inventoryUnavailable])
      let result = try await guardObj.executeConfirmedTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend,
        confirmedReport: report)
      guard case .blocked = result else {
        Issue.record("Ambiguous or incomplete inventory authorized a mutation")
        continue
      }
    }
    #expect(state.mutations().isEmpty)
    state.update {
      $0.omitTrackerStats = false
      $0.torrents = [
        makeTorrent(hash: target.id.rawValue, name: "target", secondsSeeding: 80 * 3600)
      ]
    }
    let valid = await guardObj.prepareTransferAction(
      targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
    #expect(valid.restrictedIDs == [target.id])
  }

  @Test("An unchanged collision needs renewed consent when a sibling gains a tracker rule")
  func testSiblingRuleChange() async throws {
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "strict.example",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    let guardObj = MobileSafetyGuard(hitAndRunPolicy: policy)
    for engine in EngineKind.allCases {
      let state = DualBackendMockState()
      let backend = makeBackend(engine: engine, state: state)
      let target = makeTorrent(
        hash: String(repeating: "a", count: 40), name: "target", secondsSeeding: 80 * 3600)
      let sibling = makeTorrent(
        hash: String(repeating: "b", count: 40), name: "sibling", secondsSeeding: 80 * 3600)
      let extra = makeTorrent(
        hash: sibling.id.rawValue, name: sibling.name, trackerURL: "https://strict.example/announce"
      )
      state.update { $0.torrents = [target, sibling] }
      let action = ProtectedTransferAction.remove(deleteLocalData: true)
      let report = await guardObj.prepareTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
      #expect(report.collisionReport.hasCollisions)
      #expect(!report.requiresRemovalWarning)
      let changed = makeTorrent(
        hash: sibling.id.rawValue, name: sibling.name, secondsSeeding: 80 * 3600,
        additionalTrackers: extra.trackerStats)
      state.update { $0.torrents = [target, changed] }
      let outcome = try await guardObj.executeConfirmedTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction,
        using: backend, confirmedReport: report)
      #expect(state.mutations().isEmpty)
      guard case .needsReconfirmation(let fresh) = outcome else {
        Issue.record("Newly protected sibling must require confirmation")
        continue
      }
      #expect(fresh.requiresRemovalWarning)
      #expect(fresh.items.first?.explanation != report.items.first?.explanation)
      let english = L10n.withLanguageMode(.english) { fresh.items.first?.explanation }
      L10n.withLanguageMode(.simplifiedChinese) {
        let text = fresh.items.first?.explanation
        #expect(text != english)
        #expect(text?.contains(L10n.format("Shares payload data with %lld other task.", 1)) == true)
        #expect(text?.contains(sibling.name) == true)
      }
      let approved = try await guardObj.executeConfirmedTransferAction(
        targetIDs: [target.id], action: action, entryPoint: .singleTaskAction,
        using: backend, confirmedReport: fresh)
      guard case .executed(let ids, _) = approved else {
        Issue.record("Unchanged confirmed sibling warning should allow dispatch")
        continue
      }
      #expect(ids == [target.id])
    }
  }

  @Test("A lost external hardlink invalidates a previously eligible deletion")
  func testHardlinkConfirmation() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("movie.mkv")
    let alias = root.appendingPathComponent("library.mkv")
    try Data([1]).write(to: file)
    try fm.linkItem(at: file, to: alias)
    let state = DualBackendMockState()
    let target = makeTorrent(
      hash: String(repeating: "a", count: 40), name: "movie.mkv", ratio: 2,
      downloadDir: root.path)
    state.torrents = [target]
    let backend = makeBackend(engine: .transmission, state: state)
    var local = await backend.currentProfile
    local.host = "127.0.0.1"
    await backend.updateProfile(local)
    let guardObj = MobileSafetyGuard()
    let action = ProtectedTransferAction.remove(deleteLocalData: true)
    let preview = await guardObj.prepareTransferAction(
      targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
    try #require(preview.hardlinks.hasHardlinks)
    #expect(preview.eligibleIDs == [target.id])
    state.update {
      $0.fileLists[target.id] = (0...2000).map {
        TorrentFile(name: "part-\($0)", length: 1, bytesCompleted: 1)
      }
    }
    let incomplete = await guardObj.prepareTransferAction(
      targetIDs: [target.id], action: action, entryPoint: .singleTaskAction, using: backend)
    #expect(incomplete.hardlinks.truncated)
    #expect(incomplete.isConfirmDisabled(deleteLocalData: true, isProbingSafety: false))
    state.update { $0.fileLists = [:] }
    try fm.removeItem(at: alias)
    let outcome = try await guardObj.executeConfirmedTransferAction(
      targetIDs: [target.id], action: action, entryPoint: .singleTaskAction,
      using: backend, confirmedReport: preview)
    if case .needsReconfirmation(let fresh) = outcome {
      #expect(!fresh.hardlinks.hasHardlinks)
    } else {
      Issue.record("The reviewed link no longer exists")
    }
    #expect(state.mutations().isEmpty)
  }

  @Test("Tracker overrides reach secondary hosts across bounded qBittorrent polls")
  @MainActor
  func testBrowserTrackerBatches() async {
    let state = DualBackendMockState()
    let limit = QBittorrentBackend.maxTrackerProbesPerSync
    state.torrents = (0...limit).map { index in
      makeTorrent(
        hash: String(format: "%040x", index + 1), name: "row-\(index)",
        secondsSeeding: 80 * 3600, trackerURL: "https://first.example/announce",
        additionalTrackers: makeTorrent(hash: String(repeating: "f", count: 40), name: "secondary")
          .trackerStats)
    }
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "tracker.example.org",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    let qb = makeBackend(engine: .qbittorrent, state: state)
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in qb }, initialSceneActivity: .inactive, hitAndRunPolicy: policy)
    browser.configureServer(await qb.currentProfile)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.filterCounts[.hitAndRun] == limit)
    await browser.refreshNow()
    let count = browser.filterCounts[.hitAndRun]
    #expect(count == limit + 1)

    // Transfer state changes within the probe cooldown must preserve secondary rules.
    for (status, full) in [
      (TorrentStatus.stopped, false), (.seed, true), (.download, false), (.seed, true),
      (.stopped, true), (.seed, false),
    ] {
      // The mock emits an empty first delta after a full sync.
      if !full && status != .stopped { await browser.refreshNow() }
      state.update {
        $0.torrents = $0.torrents.map { torrent in
          makeTorrent(
            hash: torrent.id.rawValue, name: torrent.name, status: status,
            secondsSeeding: 80 * 3600, trackerURL: "https://first.example/announce",
            additionalTrackers: Array(torrent.trackerStats.dropFirst()))
        }
      }
      await browser.refreshNow(forceFullSync: full)
      #expect(browser.visibleRows.first?.status == status)
      #expect(browser.filterCounts[.hitAndRun] == limit + 1)
      #expect(browser.visibleRows.first?.hitAndRunEvaluation.remainingSeedSeconds == 144_000)
    }

    // A partial probe must not displace a known primary tracker.
    let secondary = makeTorrent(
      hash: String(repeating: "c", count: 40), name: "secondary",
      trackerURL: "https://other.example/announce")
    state.update {
      $0.torrents = [
        makeTorrent(
          hash: String(repeating: "d", count: 40), name: "primary", secondsSeeding: 80 * 3600,
          additionalTrackers: secondary.trackerStats)
      ]
      $0.trackerResponse = secondary.trackerStats.map(\.announce)
    }
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.filterCounts[.hitAndRun] == 1)
  }

  @Test("A resumed primary tracker cannot be masked by a removed short rule")
  @MainActor
  func testResumedTrackerPriority() async {
    let state = DualBackendMockState()
    let hash = String(repeating: "a", count: 40)
    let strict = makeTorrent(hash: hash, name: "strict", secondsSeeding: 80 * 3600)
    state.torrents = [
      makeTorrent(
        hash: hash, name: "paused", status: .stopped, secondsSeeding: 80 * 3600,
        trackerURL: "https://short.example/announce", additionalTrackers: strict.trackerStats)
    ]
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "short.example",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 24, targetRatio: nil, conditionMode: .either)),
      TrackerHitAndRunOverride(
        trackerHost: "tracker.example.org",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either)),
    ])
    let qb = makeBackend(engine: .qbittorrent, state: state)
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in qb }, initialSceneActivity: .inactive, hitAndRunPolicy: policy)
    browser.configureServer(await qb.currentProfile)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.visibleRows.first?.hitAndRunEvaluation.isProtected == false)

    // Another client replaces the first tracker without changing the count.
    state.update {
      $0.torrents = [
        makeTorrent(
          hash: hash, name: "resumed", secondsSeeding: 80 * 3600,
          additionalTrackers: makeTorrent(
            hash: hash, name: "new", trackerURL: "https://new.example/announce"
          ).trackerStats)
      ]
    }
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.filterCounts[.hitAndRun] == 1)
    #expect(browser.visibleRows.first?.hitAndRunEvaluation.remainingSeedSeconds == 144_000)
  }

  @Test("Resuming on a backup tracker rechecks the configured primary rule")
  @MainActor
  func testBackupTrackerOnResume() async {
    let state = DualBackendMockState()
    let hash = String(repeating: "b", count: 40)
    let strict = makeTorrent(hash: hash, name: "strict")
    let backup = makeTorrent(
      hash: hash, name: "backup", trackerURL: "https://backup.example/announce")
    let configured = strict.trackerStats + backup.trackerStats
    state.torrents = [
      makeTorrent(
        hash: hash, name: "paused", status: .stopped, secondsSeeding: 80 * 3600,
        additionalTrackers: backup.trackerStats)
    ]
    state.trackerResponse = configured.map(\.announce)
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "tracker.example.org",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    let qb = makeBackend(engine: .qbittorrent, state: state)
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in qb }, initialSceneActivity: .inactive, hitAndRunPolicy: policy)
    browser.configureServer(await qb.currentProfile)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.filterCounts[.hitAndRun] == 1)
    state.update {
      $0.torrents = [
        makeTorrent(
          hash: hash, name: "resumed", secondsSeeding: 80 * 3600,
          trackerURL: "https://backup.example/announce", additionalTrackers: strict.trackerStats)
      ]
    }
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.filterCounts[.hitAndRun] == 1)
    #expect(browser.visibleRows.first?.hitAndRunEvaluation.remainingSeedSeconds == 144_000)
  }

  @Test("Guard resolves stopped qBittorrent trackers and missing Transmission privacy")
  @MainActor
  func testGuardWireMetadata() async {
    let state = DualBackendMockState()
    let hash = String(repeating: "a", count: 40)
    let target = makeTorrent(
      hash: hash, name: "stopped", status: .stopped, secondsSeeding: 80 * 3600)
    state.torrents = [target]
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "tracker.example.org",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    let qb = makeBackend(engine: .qbittorrent, state: state)
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in qb }, initialSceneActivity: .inactive, hitAndRunPolicy: policy)
    browser.configureServer(await qb.currentProfile)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.filterCounts[.hitAndRun] == 1)
    let remaining = browser.visibleRows.first?.hitAndRunEvaluation.remainingSeedSeconds
    #expect(remaining == 144_000)
    let guarded = await MobileSafetyGuard(hitAndRunPolicy: policy).prepareTransferAction(
      targetIDs: [target.id], action: .remove(deleteLocalData: false),
      entryPoint: .singleTaskAction, using: qb)
    #expect(guarded.restrictedIDs == [target.id])
    state.update {
      $0.torrents = [
        makeTorrent(
          hash: hash, name: "stopped", status: .stopped, secondsSeeding: 80 * 3600,
          trackerURL: "https://another.example/announce")
      ]
    }
    let refreshed = await MobileSafetyGuard(hitAndRunPolicy: policy).reEvaluateAtConfirmation(
      targetIDs: [target.id], action: .remove(deleteLocalData: false),
      entryPoint: .singleTaskAction, using: qb)
    #expect(refreshed.eligibleIDs == [target.id])

    // A nonempty result that omits the active tracker cannot clear its stricter rule.
    state.update {
      $0.torrents = [makeTorrent(hash: hash, name: "seed", secondsSeeding: 80 * 3600)]
      $0.trackerResponse = ["https://another.example/announce"]
    }
    let inconsistent = await MobileSafetyGuard(hitAndRunPolicy: policy).prepareTransferAction(
      targetIDs: [target.id], action: .remove(deleteLocalData: false),
      entryPoint: .singleTaskAction, using: qb)
    #expect(inconsistent.blockedIDs == [target.id])
    #expect(inconsistent.items.first?.restrictions == [.inventoryUnavailable])
    #expect(!inconsistent.summaryExplanation.isEmpty)
    let tr = makeBackend(engine: .transmission, state: state)
    for unknown in [true, false] {
      state.update {
        $0.torrents = [
          makeTorrent(hash: hash, name: "seed", isPrivate: false, isPrivateUnknown: unknown)
        ]
      }
      let report = await MobileSafetyGuard().prepareTransferAction(
        targetIDs: [target.id], action: .remove(deleteLocalData: false),
        entryPoint: .singleTaskAction, using: tr)
      #expect(report.requiresRemovalWarning == unknown)
    }
  }

  @Test("Interactive pause respects its toggle and missing tasks disable a batch")
  func testInteractivePausePolicy() async {
    let state = DualBackendMockState()
    let target = makeTorrent(hash: String(repeating: "a", count: 40), name: "seed")
    state.torrents = [target]
    let backend = makeBackend(engine: .transmission, state: state)
    let guardObj = MobileSafetyGuard()
    let report = await guardObj.prepareTransferAction(
      targetIDs: [target.id], action: .pause, entryPoint: .singleTaskAction, using: backend)
    #expect(report.eligibleIDs == [target.id])
    let mixed = await guardObj.prepareTransferAction(
      targetIDs: [target.id, TorrentID(String(repeating: "b", count: 40))],
      action: .remove(deleteLocalData: false), entryPoint: .batchAction, using: backend)
    #expect(!mixed.eligibleItems.isEmpty || !mixed.restrictedItems.isEmpty)
    #expect(mixed.isConfirmDisabled(deleteLocalData: false, isProbingSafety: false))
    var unknown = target
    unknown.telemetry.status = false
    state.update { $0.torrents = [unknown] }
    for engine in EngineKind.allCases {
      let pause = await guardObj.prepareTransferAction(
        targetIDs: [target.id], action: .pause, entryPoint: .singleTaskAction,
        using: makeBackend(engine: engine, state: state))
      #expect(pause.blockedIDs == [target.id])
      #expect(!pause.summaryExplanation.isEmpty)
    }
  }

  @Test("Shared previews use secondary tracker rules and show cleared OR targets consistently")
  func testPreviewRules() async throws {
    let first = "https://a.example/announce"
    let second = "https://b.example/announce?passkey=secondary342"
    let data =
      "d8:announce\(first.utf8.count):\(first)13:announce-listll"
      + "\(second.utf8.count):\(second)ee4:infod6:lengthi1e4:name1:x7:privatei1eee"
    let file = try TorrentFileParser.parse(data: Data(data.utf8))
    let policy = HitAndRunPolicy(trackerOverrides: [
      TrackerHitAndRunOverride(
        trackerHost: "b.example",
        rule: HitAndRunRule(
          isEnabled: true, minimumSeedHours: 120, targetRatio: nil, conditionMode: .either))
    ])
    let report = await MobileSafetyGuard(hitAndRunPolicy: policy).prepareImport(
      source: .torrentFile(file), entryPoint: .manualImport, startPaused: true,
      destinationDir: nil, using: makeBackend(engine: .transmission, state: DualBackendMockState()))
    #expect(report.matchedTrackerHost == "b.example")
    #expect(report.predictedHitAndRunRule?.minimumSeedHours == 120)
    let json = try JSONEncoder().encode(report.preview)
    #expect(!String(decoding: json, as: UTF8.self).contains("secondary342"))
    let torrent = makeTorrent(
      hash: String(repeating: "a", count: 40), name: "done", ratio: 1.1, secondsSeeding: 3600)
    let preview = RedactedTransferSafetyPreview.from(torrent: torrent, policy: HitAndRunPolicy())
    #expect(preview.hitAndRunStatus == "satisfied")
    #expect(preview.compactHitAndRunBadge == L10n.string("H&R Cleared"))
    #expect(preview.remainingSeedSeconds == 0)
    #expect(preview.remainingRatio == 0)
  }

  @Test("Explicit secrets cannot rewrite a sensitive query name before redaction")
  func testOverlappingPassword() {
    let url = "https://tracker.example/announce?passkey=synthetic342"
    let secrets = ["pass"]
    #expect(!SafetyRedactor.redactTrackerURL(url, secrets: secrets).contains("synthetic342"))
    #expect(!SafetyRedactor.redactForLog(url, secrets: secrets).contains("synthetic342"))
    let error = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: url])
    #expect(!SafetyRedactor.redactError(error, secrets: secrets).contains("synthetic342"))
  }

  // MARK: - PT Safe Mode Tests (Both Backends)

  @Test("PT Safe Mode verified, unsafe, enforced, and missing flags match across both backends")
  func testPTSafeModeStatesAndEnforcementDualBackend() async {
    for engine in EngineKind.allCases {
      // 1. Verified
      let verifiedState = DualBackendMockState()
      verifiedState.dht = false
      verifiedState.pex = false
      verifiedState.lpd = false
      let verifiedResult = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
        using: makeBackend(engine: engine, state: verifiedState),
        policyEnabled: true,
        enforceIfUnsafe: false
      )
      #expect(verifiedResult.assessment.state == .verified)
      #expect(verifiedResult.assessment.isVerified)
      #expect(!verifiedResult.didEnforce)
      #expect(verifiedResult.assessment.diagnosticOption == .enabledSafe)

      // 2. Unsafe -> enforced -> verified
      let unsafeState = DualBackendMockState()
      unsafeState.dht = true
      unsafeState.pex = false
      unsafeState.lpd = true
      let checkOnly = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
        using: makeBackend(engine: engine, state: unsafeState),
        policyEnabled: true,
        enforceIfUnsafe: false
      )
      #expect(checkOnly.assessment.isUnsafe)
      #expect(!checkOnly.assessment.isVerified)
      #expect(checkOnly.assessment.canEnforce)
      #expect(unsafeState.mutations().isEmpty)

      let enforced = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
        using: makeBackend(engine: engine, state: unsafeState),
        policyEnabled: true,
        enforceIfUnsafe: true
      )
      #expect(enforced.didEnforce)
      #expect(enforced.assessment.isVerified)
      #expect(!unsafeState.mutations().isEmpty)
      let payload = unsafeState.enforcePayload() ?? ""
      if engine == .transmission {
        #expect(payload.contains("dht-enabled"))
        #expect(payload.contains("pex-enabled"))
        #expect(payload.contains("lpd-enabled"))
      } else {
        #expect(payload.contains("dht"))
        #expect(payload.contains("pex"))
        #expect(payload.contains("lsd"))
      }

      // 3. Daemon refuses to disable -> stays unsafe
      let stubbornState = DualBackendMockState()
      stubbornState.dht = false
      stubbornState.pex = true
      stubbornState.lpd = false
      stubbornState.enforceShouldSucceed = false
      let stubbornResult = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
        using: makeBackend(engine: engine, state: stubbornState),
        policyEnabled: true,
        enforceIfUnsafe: true
      )
      #expect(stubbornResult.didEnforce)
      #expect(stubbornResult.assessment.isUnsafe)
      #expect(!stubbornResult.assessment.isVerified)

      // 4. Missing discovery flag -> NEVER verified
      let missingState = DualBackendMockState()
      missingState.dht = false
      missingState.pex = false
      missingState.lpd = nil
      let missingResult = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
        using: makeBackend(engine: engine, state: missingState),
        policyEnabled: true,
        enforceIfUnsafe: false
      )
      #expect(!missingResult.assessment.isVerified)
      #expect(missingResult.assessment.isUnavailable)
      if case .unavailable(.missingDaemonFlags(let flags)) = missingResult.assessment.state {
        #expect(flags == [.lpd])
      } else {
        Issue.record("Expected missingDaemonFlags([.lpd]), got \(missingResult.assessment.state)")
      }

      // 5. Disconnected -> unavailable with passkey/password redacted
      struct SecretTransportError: LocalizedError {
        var errorDescription: String? {
          "Failed https://tracker.example.org/announce?passkey=synth_leak_777 pw=synth_password_342"
        }
      }
      let offlineState = DualBackendMockState()
      offlineState.forcedSessionError = SecretTransportError()
      let offlineResult = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
        using: makeBackend(engine: engine, state: offlineState),
        policyEnabled: true,
        enforceIfUnsafe: true
      )
      #expect(!offlineResult.assessment.isVerified)
      #expect(offlineResult.assessment.isUnavailable)
      #expect(!offlineResult.assessment.explanation.contains("synth_leak_777"))
      #expect(!offlineResult.assessment.explanation.contains("synth_password_342"))
    }
  }

  @Test("Unsupported backend capabilities report PT Safe Mode unavailable, never verified")
  func testUnsupportedCapabilitiesAreNeverVerified() async {
    let backend = UnsupportedCapabilitiesBackend()
    let result = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
      using: backend,
      policyEnabled: true,
      enforceIfUnsafe: true
    )
    #expect(!result.assessment.isVerified)
    #expect(result.assessment.isUnavailable)
    #expect(!result.didEnforce)
    #expect(!result.assessment.canEnforce)
    if case .unavailable(.unsupportedCapabilities(let unsupported)) = result.assessment.state {
      #expect(unsupported == [.dht, .lpd])
    } else {
      Issue.record("Expected unsupportedCapabilities, got \(result.assessment.state)")
    }
  }

  // MARK: - H&R Boundaries & Per-Tracker Overrides

  @Test("H&R timer, ratio, missing data, condition mode, and tracker override boundaries")
  func testHitAndRunBoundariesAndOverrides() {
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "https://tracker.vip.example.org:8443/123456abcdef/announce?passkey=secret",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 10,
            targetRatio: 1.5,
            conditionMode: .both
          )
        )
      ]
    )

    // Passkey stripped from override host
    #expect(policy.trackerOverrides[0].trackerHost == "tracker.vip.example.org")

    let requiredSeconds: Int64 = 72 * 3_600
    let hash = String(repeating: "a", count: 40)

    // Timer boundaries: -1, 0, +1
    let justBefore = policy.evaluate(
      for: makeTorrent(hash: hash, name: "T", ratio: 0.5, secondsSeeding: requiredSeconds - 1)
    )
    #expect(justBefore.status == .protected)
    #expect(justBefore.remainingSeedSeconds == 1)

    let exact = policy.evaluate(
      for: makeTorrent(hash: hash, name: "T", ratio: 0.5, secondsSeeding: requiredSeconds)
    )
    #expect(exact.status == .satisfied)
    #expect(exact.remainingSeedSeconds == 0)

    let after = policy.evaluate(
      for: makeTorrent(hash: hash, name: "T", ratio: 0.5, secondsSeeding: requiredSeconds + 1)
    )
    #expect(after.status == .satisfied)

    // Infinite ratio clears .either, missing/NaN ratio does not
    let infinite = policy.evaluate(
      for: makeTorrent(hash: hash, name: "T", ratio: -2, secondsSeeding: 0)
    )
    #expect(infinite.status == .satisfied)

    let nanRatio = policy.evaluate(
      for: makeTorrent(hash: hash, name: "T", ratio: .nan, secondsSeeding: 0)
    )
    #expect(nanRatio.status == .protected)
    #expect(!nanRatio.isRatioMet)

    // Incomplete with downloaded bytes requires removal warning; zero downloaded does not
    let incompleteDownloaded = policy.evaluate(
      for: makeTorrent(
        hash: hash,
        name: "T",
        status: .download,
        percentDone: 0.5,
        ratio: 0,
        secondsSeeding: 0,
        downloadedEver: 500_000
      )
    )
    #expect(incompleteDownloaded.status == .pendingCompletion)
    #expect(incompleteDownloaded.requiresRemovalWarning)

    let incompleteZero = policy.evaluate(
      for: makeTorrent(
        hash: hash,
        name: "T",
        status: .download,
        percentDone: 0,
        ratio: 0,
        secondsSeeding: 0,
        downloadedEver: 0
      )
    )
    #expect(!incompleteZero.requiresRemovalWarning)

    // Unknown privacy fails closed under privateTorrentsOnly
    let unknownPrivacy = policy.evaluate(
      for: makeTorrent(
        hash: hash,
        name: "T",
        ratio: 0.1,
        secondsSeeding: 0,
        isPrivate: false,
        isPrivateUnknown: true
      )
    )
    #expect(unknownPrivacy.status == .protected)

    // Subdomain override requires BOTH 10h AND R 1.50
    let subTracker = "https://ann.tracker.vip.example.org/announce?passkey=synth_sub"
    let bothDurationOnly = policy.evaluate(
      for: makeTorrent(
        hash: hash,
        name: "VIP",
        ratio: 1.2,
        secondsSeeding: 10 * 3_600,
        trackerURL: subTracker
      )
    )
    #expect(bothDurationOnly.matchedTrackerHost == "tracker.vip.example.org")
    #expect(bothDurationOnly.status == .protected)
    #expect(bothDurationOnly.isDurationMet)
    #expect(!bothDurationOnly.isRatioMet)

    let bothSatisfied = policy.evaluate(
      for: makeTorrent(
        hash: hash,
        name: "VIP",
        ratio: 1.5,
        secondsSeeding: 10 * 3_600,
        trackerURL: subTracker
      )
    )
    #expect(bothSatisfied.status == .satisfied)
  }

  // MARK: - Mixed Selections, Re-Evaluation, Entry Points & Purchase-State Invariance

  @Test("Mixed selections, re-evaluation, entry points, and tiers match across backends")
  func testGuardAcrossBackendsEntryPointsAndPurchaseStates() async throws {
    let eligibleID = TorrentID(String(repeating: "1", count: 40))
    let protectedID = TorrentID(String(repeating: "2", count: 40))
    let siblingID = TorrentID(String(repeating: "3", count: 40))

    let eligibleTorrent = makeTorrent(
      hash: eligibleID.rawValue,
      name: "eligible.iso",
      ratio: 2.0,
      secondsSeeding: 100 * 3_600,
      files: [TorrentFile(name: "eligible/a.bin", length: 100, bytesCompleted: 100)]
    )
    let protectedTorrent = makeTorrent(
      hash: protectedID.rawValue,
      name: "protected.iso",
      ratio: 0.1,
      secondsSeeding: 60,
      files: [TorrentFile(name: "shared/payload.bin", length: 100, bytesCompleted: 100)]
    )
    let siblingTorrent = makeTorrent(
      hash: siblingID.rawValue,
      name: "sibling https://tracker.example.org/announce?passkey=synth_sibling_pw",
      ratio: 2.0,
      secondsSeeding: 100 * 3_600,
      files: [TorrentFile(name: "shared/payload.bin", length: 100, bytesCompleted: 100)]
    )

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true
    )

    for engine in EngineKind.allCases {
      let mockState = DualBackendMockState()
      mockState.dht = false
      mockState.pex = false
      mockState.lpd = false
      mockState.torrents = [eligibleTorrent, protectedTorrent, siblingTorrent]
      mockState.fileLists = [
        eligibleID: eligibleTorrent.files,
        protectedID: protectedTorrent.files,
        siblingID: siblingTorrent.files,
      ]
      let backend = makeBackend(engine: engine, state: mockState)

      // Purchase-state invariance across Free, Pro, and revoked Pro
      let fixedNow = Date(timeIntervalSince1970: 1_735_000_000)
      var pauseReports: [TransferActionSafetyReport] = []
      var removeReports: [TransferActionSafetyReport] = []
      var importReports: [ImportSafetyReport] = []

      let torrentMeta = TorrentFileMetadata(
        sourceURL: nil,
        name: "linux.iso",
        totalSize: 1_000,
        fileCount: 1,
        files: [TorrentParsedFile(index: 0, pathComponents: ["linux.iso"], length: 1_000)],
        announceURL: "https://tracker.example.org/announce?passkey=synth_meta_key",
        trackerHost: "tracker.example.org",
        isPrivate: true,
        torrentFileBytes: 500,
        metainfoBase64: "ZDQ6bmFtZTk6bGludXguaXNvZQ=="
      )

      for tier in MobilePurchaseState.allCases {
        let guardObj = MobileSafetyGuard(
          ptSafeModeEnabled: true,
          hitAndRunPolicy: policy,
          purchaseState: tier
        )
        pauseReports.append(
          await guardObj.prepareTransferAction(
            targetIDs: [eligibleID, protectedID],
            action: .pause,
            entryPoint: .batchAction,
            using: backend,
            now: fixedNow
          )
        )
        removeReports.append(
          await guardObj.prepareTransferAction(
            targetIDs: [eligibleID, protectedID],
            action: .remove(deleteLocalData: true),
            entryPoint: .batchAction,
            using: backend,
            now: fixedNow
          )
        )
        importReports.append(
          await guardObj.prepareImport(
            source: .torrentFile(torrentMeta),
            entryPoint: .manualImport,
            startPaused: false,
            destinationDir: "/downloads",
            using: backend,
            now: fixedNow
          )
        )
      }

      #expect(pauseReports[0] == pauseReports[1])
      #expect(pauseReports[1] == pauseReports[2])
      #expect(removeReports[0] == removeReports[1])
      #expect(removeReports[1] == removeReports[2])
      #expect(importReports[0] == importReports[1])
      #expect(importReports[1] == importReports[2])

      // Verify mixed eligible/protected pause partition
      let pauseReport = pauseReports[0]
      #expect(pauseReport.eligibleIDs == [eligibleID])
      #expect(pauseReport.restrictedIDs == [protectedID])

      // Verify destructive remove detects collision and auto-disables deleteLocalData
      let removeReport = removeReports[0]
      #expect(removeReport.eligibleIDs == [eligibleID])
      #expect(removeReport.restrictedIDs == [protectedID])
      #expect(removeReport.requiresRemovalWarning)
      #expect(removeReport.collisionReport.hasCollisions)
      #expect(removeReport.shouldAutoDisableDeleteLocalData)

      // Sibling name inside restriction is strictly redacted
      let protectedItem = try #require(removeReport.items.first { $0.id == protectedID })
      let collisionRestriction = protectedItem.restrictions.first { restriction in
        if case .crossSeedCollision = restriction { return true }
        return false
      }
      if case .crossSeedCollision(let names, let count)? = collisionRestriction {
        #expect(count == 1)
        #expect(!names.joined().contains("synth_sibling_pw"))
      } else {
        Issue.record("Expected crossSeedCollision restriction")
      }

      // Confirmation re-evaluation blocks dispatch when a task becomes protected after preview
      let guardFree = MobileSafetyGuard(
        ptSafeModeEnabled: true,
        hitAndRunPolicy: policy,
        purchaseState: .free
      )
      let eligiblePreview = await guardFree.prepareTransferAction(
        targetIDs: [eligibleID], action: .remove(deleteLocalData: false),
        entryPoint: .singleTaskAction, using: backend)
      #expect(eligiblePreview.eligibleIDs == [eligibleID])
      mockState.update { state in
        state.torrents = [
          makeTorrent(
            hash: eligibleID.rawValue,
            name: "eligible.iso",
            ratio: 0.05,
            secondsSeeding: 30,
            files: eligibleTorrent.files
          ),
          protectedTorrent,
          siblingTorrent,
        ]
      }
      let outcome = try await guardFree.executeConfirmedTransferAction(
        targetIDs: [eligibleID],
        action: .remove(deleteLocalData: false),
        entryPoint: .singleTaskAction,
        using: backend,
        confirmedReport: eligiblePreview
      )
      if case .needsReconfirmation(let reevalReport) = outcome {
        #expect(reevalReport.restrictedIDs == [eligibleID])
      } else {
        Issue.record("Expected needsReconfirmation, got \(outcome)")
      }
      #expect(mockState.mutations().isEmpty)

      // Escalation from H&R warning to cross-seed collision requires reconfirmation
      guard case .needsReconfirmation(let hrOnlyReport) = outcome else { return }
      mockState.update { state in
        let sharedFile = [TorrentFile(name: "shared/payload.bin", length: 100, bytesCompleted: 100)]
        state.torrents = [
          makeTorrent(
            hash: eligibleID.rawValue,
            name: "eligible.iso",
            ratio: 0.05,
            secondsSeeding: 30,
            files: sharedFile
          ),
          protectedTorrent,
          siblingTorrent,
        ]
        state.fileLists[eligibleID] = sharedFile
      }
      let escalatedOutcome = try await guardFree.executeConfirmedTransferAction(
        targetIDs: [eligibleID],
        action: .remove(deleteLocalData: true),
        entryPoint: .singleTaskAction,
        using: backend,
        confirmedReport: hrOnlyReport
      )
      if case .needsReconfirmation(let escalatedReport) = escalatedOutcome {
        #expect(escalatedReport.collisionReport.hasCollisions)
      } else {
        Issue.record(
          "Expected needsReconfirmation on collision escalation, got \(escalatedOutcome)")
      }
      #expect(mockState.mutations().isEmpty)

      // collisionProbeDidFail blocks destructive delete even when prior restrictions were confirmed
      mockState.update { state in
        state.failFileLists = true
        state.torrents = [
          makeTorrent(
            hash: eligibleID.rawValue,
            name: "eligible.iso",
            ratio: 0.05,
            secondsSeeding: 30,
            files: []
          ),
          protectedTorrent,
          siblingTorrent,
        ]
      }
      let probeFailOutcome = try await guardFree.executeConfirmedTransferAction(
        targetIDs: [eligibleID],
        action: .remove(deleteLocalData: true),
        entryPoint: .singleTaskAction,
        using: backend,
        confirmedReport: hrOnlyReport
      )
      if case .blocked(let probeFailReport) = probeFailOutcome {
        #expect(probeFailReport.collisionProbeDidFail)
        #expect(
          probeFailReport.isConfirmDisabled(deleteLocalData: true, isProbingSafety: false)
        )
      } else {
        Issue.record("Expected blocked on collisionProbeDidFail, got \(probeFailOutcome)")
      }
      #expect(mockState.mutations().isEmpty)
      mockState.update { state in
        state.failFileLists = false
      }

      // Drift PT-unsafe before resume confirmation (stubborn daemon) -> blocks with zero RPCs
      mockState.update { state in
        state.dht = true
        state.enforceShouldSucceed = false
      }
      let resumeOutcome = try await guardFree.executeConfirmedTransferAction(
        targetIDs: [eligibleID],
        action: .resume,
        entryPoint: .singleTaskAction,
        using: backend
      )
      if case .blocked(let blockedReport) = resumeOutcome {
        #expect(blockedReport.blockedIDs == [eligibleID])
        #expect(blockedReport.isConfirmDisabled(deleteLocalData: false, isProbingSafety: false))
      } else {
        Issue.record("Expected blocked on PT-unsafe resume, got \(resumeOutcome)")
      }
      // Only session-set / setPreferences enforcement was attempted; zero start RPCs!
      #expect(!mockState.mutations().contains("torrent-start"))
      #expect(!mockState.mutations().contains("torrents/resume"))

      // Manual import and Share import produce identical safety decisions
      let magnet =
        "magnet:?xt=urn:btih:\(eligibleID.rawValue)&dn=Ubuntu"
        + "&tr=https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3Dsynth_magnet_pw"
      let manualMagnet = await guardFree.prepareImport(
        source: .magnetURI(magnet),
        entryPoint: .manualImport,
        startPaused: false,
        destinationDir: "/downloads",
        using: backend
      )
      let shareMagnet = await guardFree.prepareImport(
        source: .magnetURI(magnet),
        entryPoint: .shareImport,
        startPaused: false,
        destinationDir: "/downloads",
        using: backend
      )
      #expect(!manualMagnet.canProceed)
      #expect(!shareMagnet.canProceed)
      #expect(manualMagnet.ptSafeAssessment.isUnsafe)
      #expect(shareMagnet.ptSafeAssessment.isUnsafe)
      #expect(manualMagnet.preview.redactedSourceURI == shareMagnet.preview.redactedSourceURI)
      #expect(!(manualMagnet.preview.redactedSourceURI ?? "").contains("synth_magnet_pw"))
    }
  }

  @Test("Fail-closed collision probe disables local data deletion when file list request fails")
  func testIncompleteCollisionProbeFailsClosed() async {
    let targetID = TorrentID(String(repeating: "4", count: 40))
    let state = DualBackendMockState()
    state.dht = false
    state.pex = false
    state.lpd = false
    state.failFileLists = true
    state.torrents = [
      makeTorrent(
        hash: targetID.rawValue,
        name: "target.iso",
        ratio: 2.0,
        secondsSeeding: 100 * 3_600,
        files: []
      )
    ]

    for engine in EngineKind.allCases {
      let backend = makeBackend(engine: engine, state: state)
      let guardObj = MobileSafetyGuard(ptSafeModeEnabled: true, hitAndRunPolicy: HitAndRunPolicy())
      let report = await guardObj.prepareTransferAction(
        targetIDs: [targetID],
        action: .remove(deleteLocalData: true),
        entryPoint: .singleTaskAction,
        using: backend
      )
      #expect(report.collisionProbeDidFail)
      #expect(report.shouldAutoDisableDeleteLocalData)
      #expect(report.restrictedIDs == [targetID])
    }
  }

  // MARK: - Redaction Across Logs, Diagnostics & Cross-Process JSON Payloads

  @Test("Synthetic passkeys, passwords, Bearer tokens, and cookies never leak into outputs")
  func testSyntheticSecretsRedactedAcrossAllSurfaces() throws {
    let passkey = "synth_passkey_9f8e7d6c5b4a"
    let password = "synth_password_supersecret"
    let bearer = "synth_bearer_token_1234567890"
    let sid = "synth_sid_cookie_abc"
    let qbtSID = "synth_qbtsid_cookie_xyz"

    let rawLog =
      "Error on https://user:\(password)@tracker.example.org/announce?passkey=\(passkey) "
      + "Authorization: Bearer \(bearer) Cookie: SID=\(sid); QBT_SID_8080=\(qbtSID)\nLine2"
    let safeLog = SafetyRedactor.redactForLog(rawLog, secrets: [password])
    for secret in [passkey, password, bearer, sid, qbtSID] {
      #expect(!safeLog.contains(secret))
    }
    #expect(!safeLog.contains("\n"))

    let profile = ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000343") ?? UUID(),
      name: "Box pw=\(password)",
      host: "192.168.1.99",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: true,
      username: "alice",
      password: password,
      downloadDirPresets: ["/downloads?token=\(passkey)"],
      engine: .qbittorrent
    )
    let assessment = PTSafeModeEvaluator.evaluate(
      session: SessionConfig(
        version: "4.6.5", dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
      capabilities: .qbittorrent,
      engine: .qbittorrent
    )

    let encoder = JSONEncoder()

    let serverSummary = RedactedCrossProcessServerSummary.from(
      profile: profile,
      ptSafeAssessment: assessment
    )
    let serverJSON = String(data: try encoder.encode(serverSummary), encoding: .utf8) ?? ""
    for secret in [passkey, password, "alice"] {
      #expect(!serverJSON.contains(secret))
    }

    let remote = RedactedSharedImportPayload.from(
      source: .remoteURL(
        "https://downloads.example/get?url=https%3A%2F%2Ftracker.example%2Fannounce"
          + "%3Fpasskey%3DnestedSecret342"),
      profile: profile, destinationDir: nil, entryPoint: .shareImport,
      ptSafeAssessment: assessment, hitAndRunPolicy: HitAndRunPolicy())
    let remoteJSON = String(decoding: try encoder.encode(remote), as: UTF8.self)
    #expect(!remoteJSON.contains("nestedSecret342"))
    #expect(remote.redactedTitle.contains("downloads.example"))

    let name =
      "https://downloads.example/get?url=https%3A%2F%2Ftracker.example"
      + "%2Fannounce%3Fpasskey%3DdisplaySecret342"
    let encodedName = try #require(
      name.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    let named = RedactedSharedImportPayload.from(
      source: .magnetURI(
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=" + encodedName),
      profile: profile, destinationDir: nil, entryPoint: .shareImport,
      ptSafeAssessment: assessment, hitAndRunPolicy: HitAndRunPolicy())
    #expect(
      !String(decoding: try encoder.encode(named), as: UTF8.self).contains("displaySecret342"))

    let importPayload = RedactedSharedImportPayload.from(
      source: .magnetURI(
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
          + "&dn=Demo%20https%3A%2F%2Ftracker.example.org%2Fannounce%3Fpasskey%3D\(passkey)"
          + "&tr=https%3A%2F%2Ft.example%2F%3Furl%3Dhttps%253A%252F%252Finner.example"
          + "%252F%253Fpasskey%253DnestedMagnet342"
          + "&xt=passkey%3DliteralTopic342&%78t=passkey%3DencodedTopic342"
          + "&custom=%73ynth_password_supersecret"
          + "&%70asskey=encodedSecret342&note=pw%3D\(password)"
          + "&tr=https%3A%2F%2Ftracker.example.org%2F\(passkey)%2Fannounce"
      ),
      profile: profile,
      destinationDir: "/downloads",
      entryPoint: .shareImport,
      ptSafeAssessment: assessment,
      hitAndRunPolicy: HitAndRunPolicy()
    )
    let importJSON = String(data: try encoder.encode(importPayload), encoding: .utf8) ?? ""
    #expect(!importJSON.contains("encodedSecret342"))
    #expect(!importJSON.contains("encodedTopic342"))
    #expect(!importJSON.contains("literalTopic342"))
    #expect(!importJSON.contains("nestedMagnet342"))
    #expect(importPayload.redactedSourceURI?.removingPercentEncoding?.contains(password) == false)
    #expect(importPayload.redactedSourceURI?.contains("urn:btih:") == true)
    for secret in [passkey, password, "alice"] {
      #expect(!importJSON.contains(secret))
    }

    // Percent-encoded profile password inside magnet query parameter is also scrubbed
    let encodedPassProfile = ServerProfile(
      id: profile.id,
      name: "EncBox",
      host: "192.168.1.99",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: true,
      username: "alice",
      password: "p@ss/word!42",
      engine: .qbittorrent
    )
    let encodedPassMagnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&dn=Demo&custom=p%40ss%2Fword%2142"
    let encodedPassPayload = RedactedSharedImportPayload.from(
      source: .magnetURI(encodedPassMagnet),
      profile: encodedPassProfile,
      destinationDir: "/downloads",
      entryPoint: .shareImport,
      ptSafeAssessment: assessment,
      hitAndRunPolicy: HitAndRunPolicy()
    )
    let encodedPassJSON =
      String(data: try encoder.encode(encodedPassPayload), encoding: .utf8) ?? ""
    #expect(!encodedPassJSON.contains("p@ss/word!42"))
    #expect(!encodedPassJSON.localizedCaseInsensitiveContains("p%40ss%2Fword%2142"))

    let leakyTorrent = makeTorrent(
      hash: String(repeating: "f", count: 40),
      name: "Release https://tracker.example.org/\(passkey)/announce",
      ratio: 0.2,
      secondsSeeding: 3600,
      trackerURL: "https://tracker.example.org/announce?passkey=\(passkey)"
    )
    let transferPreview = RedactedTransferSafetyPreview.from(
      torrent: leakyTorrent,
      policy: HitAndRunPolicy()
    )
    let transferJSON = String(data: try encoder.encode(transferPreview), encoding: .utf8) ?? ""
    #expect(!transferJSON.contains(passkey))
    #expect(transferPreview.requiresRemovalWarning)

    let diagnostics = DiagnosticsBuilder.build(
      from: DiagnosticsInput(
        appVersion: "1.0.0",
        appBuildNumber: "1",
        environment: DiagnosticsEnvironment(
          macOSVersion: "18.0",
          cpuArchitecture: "arm64",
          language: "en",
          osName: "iOS"
        ),
        profileKind: .remote,
        engineKind: .qbittorrent,
        connectionKind: .connected,
        daemonVersion: "4.6.5 https://tracker.example.org/announce?passkey=\(passkey)",
        rpcVersion: nil,
        ptSafeModeEnabled: true,
        isDaemonPTSafe: true,
        appearanceLabel: "System",
        viewModeLabel: "Mobile List",
        lastErrorCategory: .networkError
      )
    )
    #expect(!diagnostics.formattedSummary.contains(passkey))
    #expect(!diagnostics.formattedSummary.contains(password))
  }
}
