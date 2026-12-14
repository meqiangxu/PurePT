import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class BatchMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []
  private var torrentsArrayJSON: [[String: Any]]
  private var torrentsPayloadJSON: Data
  private var lastKnownTorrentIDs: Set<Int>
  private var rpcVersion: Int
  private var failTorrentSet: Bool = false
  private var addReturnsDuplicate: Bool = false

  init(torrentsJSON: String, rpcVersion: Int = 17) {
    let parsed = Self.parseTorrentsArray(torrentsJSON)
    self.torrentsArrayJSON = parsed
    self.lastKnownTorrentIDs = Set(parsed.compactMap { $0["id"] as? Int })
    self.torrentsPayloadJSON = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
    )
    self.rpcVersion = rpcVersion
  }

  private static func parseTorrentsArray(_ json: String) -> [[String: Any]] {
    let data = Data(json.utf8)
    return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func resetCalls() {
    lock.withLock { recordedCalls.removeAll() }
  }

  func setTorrentsJSON(_ torrentsJSON: String) {
    lock.withLock {
      torrentsArrayJSON = Self.parseTorrentsArray(torrentsJSON)
      torrentsPayloadJSON = Data(
        #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
      )
    }
  }

  func setFailTorrentSet(_ shouldFail: Bool) {
    lock.withLock { failTorrentSet = shouldFail }
  }

  func setAddReturnsDuplicate(_ isDuplicate: Bool) {
    lock.withLock { addReturnsDuplicate = isDuplicate }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let (torrentsData, currentArray, removedIDs, version, shouldFailSet, isDuplicateAdd) =
      lock.withLock { () -> (Data, [[String: Any]], [Int], Int, Bool, Bool) in
        recordedCalls.append((method: method, arguments: arguments))
        let currentIDs = Set(torrentsArrayJSON.compactMap { $0["id"] as? Int })
        var removed: [Int] = []
        if method == "torrent-get" {
          if let idsString = arguments["ids"] as? String, idsString == "recently-active" {
            removed = Array(lastKnownTorrentIDs.subtracting(currentIDs)).sorted()
          }
          lastKnownTorrentIDs = currentIDs
        }
        return (
          torrentsPayloadJSON, torrentsArrayJSON, removed, rpcVersion, failTorrentSet,
          addReturnsDuplicate
        )
      }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      if !removedIDs.isEmpty,
        let payload = try? JSONSerialization.data(withJSONObject: [
          "result": "success",
          "arguments": [
            "torrents": currentArray,
            "removed": removedIDs,
          ],
        ])
      {
        return (payload, okResponse)
      }
      return (torrentsData, okResponse)
    case "torrent-add":
      let key = isDuplicateAdd ? "torrent-duplicate" : "torrent-added"
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "\(key)": {
              "id": 99,
              "name": "Added.Release.2026",
              "hashString": "feedface"
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    case "torrent-set" where shouldFailSet:
      let json = Data(#"{"result":"simulated label write failure","arguments":{}}"#.utf8)
      return (json, okResponse)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 2,
            "downloadSpeed": 1000,
            "pausedTorrentCount": 1,
            "torrentCount": 4,
            "uploadSpeed": 2000,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 4,
              "sessionCount": 1,
              "secondsActive": 100
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 4,
              "sessionCount": 1,
              "secondsActive": 100
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": \(version),
            "download-dir": "/Volumes/PT/Media",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("AppState Tracker Grouping, Labels & Batch Multi-Select Tests")
@MainActor
struct AppStateGroupingAndBatchTests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "batch")
  }

  private static let sampleTorrentsJSON = """
    [
      {
        "id": 10,
        "name": "Alpha.Movie.2026",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 10000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 500000,
        "uploadRatio": 0.25,
        "uploadedEver": 2500000000,
        "downloadedEver": 10000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Movies",
        "addedDate": 1733000400,
        "isPrivate": true,
        "secondsSeeding": 36000,
        "doneDate": 1733005000,
        "labels": ["Movies", "4K"],
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://Alpha.Tracker.Example/announce.php?passkey=secret111",
            "host": "https://alpha.tracker.example:443",
            "tier": 0,
            "lastAnnounceSucceeded": true,
            "hasAnnounced": true
          }
        ]
      },
      {
        "id": 20,
        "name": "Beta.Series.S01",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 5000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 100000,
        "uploadRatio": 2.1,
        "uploadedEver": 10500000000,
        "downloadedEver": 5000000000,
        "eta": -1,
        "error": 2,
        "errorString": "Tracker timeout",
        "downloadDir": "/Volumes/PT/TV",
        "addedDate": 1733000300,
        "isPrivate": true,
        "secondsSeeding": 300000,
        "doneDate": 1733001000,
        "labels": ["TV", "Cross-Seed"],
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://alpha.tracker.example/announce?passkey=secret222",
            "host": "https://alpha.tracker.example:443",
            "tier": 0,
            "lastAnnounceSucceeded": false,
            "lastAnnounceResult": "Tracker timeout",
            "hasAnnounced": true
          }
        ]
      },
      {
        "id": 30,
        "name": "Gamma.Music.FLAC",
        "status": 0,
        "percentDone": 1.0,
        "totalSize": 2000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.5,
        "uploadedEver": 3000000000,
        "downloadedEver": 2000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Music",
        "addedDate": 1733000200,
        "isPrivate": true,
        "secondsSeeding": 400000,
        "doneDate": 1733000500,
        "labels": ["movies", "Music"],
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://music.tracker.example/announce?passkey=secret with spaces",
            "host": "",
            "tier": 0,
            "lastAnnounceSucceeded": true,
            "hasAnnounced": true
          }
        ]
      },
      {
        "id": 40,
        "name": "Delta.DiskError.LocalOnly",
        "status": 0,
        "percentDone": 0.5,
        "totalSize": 1000000000,
        "leftUntilDone": 500000000,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 0.0,
        "uploadedEver": 0,
        "downloadedEver": 500000000,
        "eta": -1,
        "error": 3,
        "errorString": "No space left on device",
        "downloadDir": "/Volumes/PT/Other",
        "addedDate": 1733000100,
        "isPrivate": false,
        "secondsSeeding": 0,
        "doneDate": 0,
        "labels": [],
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://delta.tracker.example/announce",
            "host": "https://delta.tracker.example:443",
            "tier": 0,
            "lastAnnounceSucceeded": true,
            "hasAnnounced": true
          }
        ]
      }
    ]
    """

  @Test("TorrentLabelUtility parses, deduplicates, merges, removes, and hashes deterministically")
  func testLabelUtilityNormalizationAndHashing() {
    #expect(TorrentLabelUtility.normalizeSingleLabel("  Movies  ") == "Movies")
    #expect(TorrentLabelUtility.normalizeSingleLabel("   ") == nil)
    #expect(TorrentLabelUtility.normalizeSingleLabel("Movies,TV") == nil)

    let parsed = TorrentLabelUtility.parseInput(" Movies , Cross-Seed, movies\n4K , ")
    #expect(parsed == ["Movies", "Cross-Seed", "4K"])

    let merged = TorrentLabelUtility.merging(existing: ["Movies", "4K"], adding: ["4k", "TV"])
    #expect(merged == ["Movies", "4K", "TV"])

    let removed = TorrentLabelUtility.removing("movies", from: ["Movies", "4K"])
    #expect(removed == ["4K"])

    let idx1 = TorrentLabelUtility.stableColorIndex(for: "Movies", paletteCount: 8)
    let idx2 = TorrentLabelUtility.stableColorIndex(for: "movies", paletteCount: 8)
    #expect(idx1 == idx2)
    #expect((0..<8).contains(idx1))
  }

  @Test("Dynamic tracker and label groups auto-populate, redact passkeys, and filter cleanly")
  func testTrackerAndLabelGroupingAndFiltering() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)

    // Trackers grouped by normalized primaryTrackerHost without leaking passkeys
    #expect(
      state.trackerGroups == [
        TrackerGroup(host: "alpha.tracker.example", torrentCount: 2, errorCount: 1),
        TrackerGroup(host: "delta.tracker.example", torrentCount: 1, errorCount: 0),
        TrackerGroup(host: "music.tracker.example", torrentCount: 1, errorCount: 0),
      ]
    )
    for group in state.trackerGroups {
      #expect(!group.host.contains("passkey"))
      #expect(!group.host.contains("/"))
    }
    #expect(state.trackerGroups[0].hasError)
    #expect(!state.trackerGroups[1].hasError)

    // Labels grouped case-insensitively with deterministic canonical casing
    #expect(
      state.labelGroups == [
        LabelGroup(name: "4K", torrentCount: 1),
        LabelGroup(name: "Cross-Seed", torrentCount: 1),
        LabelGroup(name: "Movies", torrentCount: 2),
        LabelGroup(name: "Music", torrentCount: 1),
        LabelGroup(name: "TV", torrentCount: 1),
      ]
    )

    let id10 = TorrentID.fallback(transmissionID: 10)
    let id20 = TorrentID.fallback(transmissionID: 20)
    let id30 = TorrentID.fallback(transmissionID: 30)

    // Filter by tracker
    state.sidebarFilter = .tracker("alpha.tracker.example")
    #expect(state.filteredTorrents.map(\.id) == [id10, id20])

    // Filter by label (case-insensitive)
    state.sidebarFilter = .label("Movies")
    #expect(state.filteredTorrents.map(\.id) == [id10, id30])

    // Search query also matches labels
    state.sidebarFilter = .status(.all)
    state.searchQuery = "cross-seed"
    #expect(state.filteredTorrents.map(\.id) == [id20])
  }

  @Test("Multi-selection supports click, Command-toggle, Shift-range, Select All, and pruning")
  func testMultiSelectionInteractionAndPruning() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let id10 = TorrentID.fallback(transmissionID: 10)
    let id20 = TorrentID.fallback(transmissionID: 20)
    let id30 = TorrentID.fallback(transmissionID: 30)
    let id40 = TorrentID.fallback(transmissionID: 40)

    // Default addedDate descending order: [10, 20, 30, 40]
    #expect(state.filteredTorrents.map(\.id) == [id10, id20, id30, id40])

    // Plain click selects single item and exposes selectedTorrent
    state.handleTorrentSelectionClick(
      torrentID: id10, isCommandPressed: false, isShiftPressed: false)
    #expect(state.selectedTorrentIDs == [id10])
    #expect(state.selectedTorrent?.id == id10)
    #expect(state.selectionAnchorID == id10)

    // Shift-click range selects [10, 20, 30] and clears single selectedTorrent
    state.handleTorrentSelectionClick(
      torrentID: id30, isCommandPressed: false, isShiftPressed: true)
    #expect(state.selectedTorrentIDs == [id10, id20, id30])
    #expect(state.selectedTorrent == nil)
    #expect(state.selectedTorrents.map(\.id) == [id10, id20, id30])
    #expect(state.selectionAnchorID == id10)

    // Reverse/contracted Shift-click from same anchor selects [10, 20]
    state.handleTorrentSelectionClick(
      torrentID: id20, isCommandPressed: false, isShiftPressed: true)
    #expect(state.selectedTorrentIDs == [id10, id20])

    // Command-click toggles item 40 on and item 10 off
    state.handleTorrentSelectionClick(
      torrentID: id40, isCommandPressed: true, isShiftPressed: false)
    #expect(state.selectedTorrentIDs == [id10, id20, id40])
    state.handleTorrentSelectionClick(
      torrentID: id10, isCommandPressed: true, isShiftPressed: false)
    #expect(state.selectedTorrentIDs == [id20, id40])

    // Context menu targets batch when clicking a selected item, single when clicking unselected
    let torrent20 = try #require(state.torrents.first(where: { $0.id == id20 }))
    let torrent30 = try #require(state.torrents.first(where: { $0.id == id30 }))
    #expect(state.contextMenuTargetTorrents(for: torrent20).map(\.id) == [id20, id40])
    #expect(state.contextMenuTargetTorrents(for: torrent30).map(\.id) == [id30])

    // Switching sidebar filter preserves selectedTorrentIDs while scoping visible selection
    state.sidebarFilter = .tracker("alpha.tracker.example")
    #expect(state.selectedTorrentIDs == [id20, id40])
    #expect(state.selectedTorrents.map(\.id) == [id20])
    #expect(state.selectedTorrentID == id20)
    #expect(state.selectedTorrent?.id == id20)
    state.selectAllFilteredTorrents()
    #expect(state.selectedTorrentIDs == [id10, id20])

    // Search query narrows visible selection without destroying underlying selection
    state.searchQuery = "Movie"
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.selectedTorrents.map(\.id) == [id10])
    #expect(state.selectedTorrentID == id10)
    state.searchQuery = ""
    #expect(state.selectedTorrents.map(\.id).sorted() == [id10, id20])

    state.clearSelection()
    #expect(state.selectedTorrentIDs.isEmpty)
    #expect(state.selectionAnchorID == nil)
  }

  @Test("Batch label operations preserve per-torrent labels and minimize RPC calls")
  func testBatchLabelOperationsPreserveExistingLabels() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)
    transport.resetCalls()

    let torrent10 = try #require(
      state.torrents.first(where: { $0.id == TorrentID.fallback(transmissionID: 10) })
    )
    let torrent20 = try #require(
      state.torrents.first(where: { $0.id == TorrentID.fallback(transmissionID: 20) })
    )
    let torrent30 = try #require(
      state.torrents.first(where: { $0.id == TorrentID.fallback(transmissionID: 30) })
    )

    // Membership check across [10 (Movies, 4K), 20 (TV, Cross-Seed), 30 (movies, Music)]
    #expect(state.labelMembership("Movies", in: [torrent10, torrent30]) == .all)
    #expect(state.labelMembership("Movies", in: [torrent10, torrent20]) == .partial)
    #expect(state.labelMembership("Anime", in: [torrent10, torrent20]) == .none)

    // Adding "Archive" to [10, 20] preserves each torrent's distinct existing labels
    await state.addLabels(["Archive"], to: [torrent10, torrent20])
    let addCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(addCalls.count == 2)
    #expect(addCalls[0].arguments["ids"] as? [Int] == [10])
    #expect(addCalls[0].arguments["labels"] as? [String] == ["Movies", "4K", "Archive"])
    #expect(addCalls[1].arguments["ids"] as? [Int] == [20])
    #expect(addCalls[1].arguments["labels"] as? [String] == ["TV", "Cross-Seed", "Archive"])

    // Toggling partial label "Movies" across [10, 20] adds it ONLY to torrent 20.
    transport.resetCalls()
    await state.toggleLabel("Movies", for: [torrent10, torrent20])
    let toggleAddCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(toggleAddCalls.count == 1)
    #expect(toggleAddCalls[0].arguments["ids"] as? [Int] == [20])
    #expect(toggleAddCalls[0].arguments["labels"] as? [String] == ["TV", "Cross-Seed", "Movies"])

    // Toggling label present on ALL targets [10, 30] removes it case-insensitively from both
    transport.resetCalls()
    await state.toggleLabel("Movies", for: [torrent10, torrent30])
    let toggleRemoveCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(toggleRemoveCalls.count == 2)
    #expect(toggleRemoveCalls[0].arguments["ids"] as? [Int] == [10])
    #expect(toggleRemoveCalls[0].arguments["labels"] as? [String] == ["4K"])
    #expect(toggleRemoveCalls[1].arguments["ids"] as? [Int] == [30])
    #expect(toggleRemoveCalls[1].arguments["labels"] as? [String] == ["Music"])

    // Clear all labels batches all torrents that have labels in one RPC call
    transport.resetCalls()
    await state.clearLabels(for: [torrent10, torrent20])
    let clearCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(clearCalls.count == 1)
    #expect(clearCalls[0].arguments["ids"] as? [Int] == [10, 20])
    #expect(clearCalls[0].arguments["labels"] as? [String] == [])
  }

  @Test("Batch resume, pause with H&R guardrail, reannounce, verify, and remove send batch RPCs")
  func testBatchTorrentControlActionsAndGuardrails() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)
    transport.resetCalls()

    let id10 = TorrentID.fallback(transmissionID: 10)
    let id20 = TorrentID.fallback(transmissionID: 20)
    let id30 = TorrentID.fallback(transmissionID: 30)
    let id40 = TorrentID.fallback(transmissionID: 40)
    // t10: running + H&R protected; t20: running + H&R cleared; t30/t40: paused.
    let t10 = try #require(state.torrents.first(where: { $0.id == id10 }))
    let t20 = try #require(state.torrents.first(where: { $0.id == id20 }))
    let t30 = try #require(state.torrents.first(where: { $0.id == id30 }))
    let t40 = try #require(state.torrents.first(where: { $0.id == id40 }))

    // Batch resume on mixed selection sends only paused IDs
    await state.startTorrents([t10, t30, t40])
    let startCall = try #require(transport.calls.first(where: { $0.method == "torrent-start" }))
    #expect(startCall.arguments["ids"] as? [Int] == [30, 40])

    // Batch pause with H&R confirmation enabled triggers .batch confirmation instead of stopping
    transport.resetCalls()
    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    await state.pauseTorrents([t10, t20, t30])
    let pendingPause = try #require(state.pendingPauseConfirmation)
    #expect(pendingPause == .batch(torrentIDs: [id10, id20]))
    #expect(state.resolvePauseConfirmation(pendingPause).protectedTargets.map(\.id) == [id10])
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.isEmpty)

    // Pausing non-protected subset stops only t20
    state.pendingPauseConfirmation = nil
    await state.pauseNonProtectedTorrents(from: [t10, t20])
    let partialStop = try #require(transport.calls.first(where: { $0.method == "torrent-stop" }))
    #expect(partialStop.arguments["ids"] as? [Int] == [20])

    // Bypass confirmation stops both running torrents [10, 20]
    transport.resetCalls()
    await state.pauseTorrents([t10, t20], bypassHitAndRunConfirmation: true)
    let fullStop = try #require(transport.calls.first(where: { $0.method == "torrent-stop" }))
    #expect(fullStop.arguments["ids"] as? [Int] == [10, 20])
    #expect(state.actionNotice?.style == .warning)

    // Batch reannounce & verify send all selected IDs in single RPC calls
    transport.resetCalls()
    await state.reannounceTorrents([t10, t20, t30])
    let reannounceCall = try #require(
      transport.calls.first(where: { $0.method == "torrent-reannounce" })
    )
    #expect(reannounceCall.arguments["ids"] as? [Int] == [10, 20, 30])

    await state.verifyTorrents([t10, t20])
    let verifyCall = try #require(transport.calls.first(where: { $0.method == "torrent-verify" }))
    #expect(verifyCall.arguments["ids"] as? [Int] == [10, 20])

    // Batch removal with confirmBeforeDelete off still warns when any torrent is H&R protected
    state.confirmBeforeDelete = false
    state.requestRemoveTorrents([t10, t20])
    let pendingRemoval = try #require(state.pendingRemoval)
    #expect(pendingRemoval.torrentIDs == [id10, id20])
    #expect(state.liveTorrents(for: pendingRemoval).map(\.id) == [id10, id20])
    #expect(pendingRemoval.isBatch == true)
    state.pendingRemoval = nil

    // Direct batch removal sends delete-local-data and clears removed IDs from selection
    state.selectedTorrentIDs = [id10, id20, id30]
    transport.resetCalls()
    await state.removeTorrents([t10, t20], deleteLocalData: true)
    let removeCall = try #require(transport.calls.first(where: { $0.method == "torrent-remove" }))
    #expect(removeCall.arguments["ids"] as? [Int] == [10, 20])
    #expect(removeCall.arguments["delete-local-data"] as? Bool == true)
    #expect(state.selectedTorrentIDs == [id30])
  }

  @Test("RPC v16 torrent-add omits labels and applies them via follow-up torrent-set")
  func testRPCv16AddTorrentAppliesLabelsViaFollowUpSet() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    #expect(!SessionConfig(rpcVersion: 15).supportsLabelsOnAdd)
    #expect(!SessionConfig(rpcVersion: 16).supportsLabelsOnAdd)
    #expect(SessionConfig(rpcVersion: 17).supportsLabelsOnAdd)
    #expect(SessionConfig(rpcVersion: 0).supportsLabelsOnAdd)

    let profile = ServerProfile(name: "Trans3", host: "192.168.1.31", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: "[]", rpcVersion: 16)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)
    #expect(state.supportsLabels)
    #expect(!state.supportsLabelsOnAdd)

    // Non-duplicate add on v16 omits labels from torrent-add and sends follow-up torrent-set
    transport.resetCalls()
    let added = try await state.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:feedface",
      downloadDir: "/Volumes/PT/Movies",
      paused: false,
      labels: ["Movies", "4K"]
    )
    #expect(added.id == TorrentID("feedface"))
    #expect(added.transmissionID == 99)
    let addCall = try #require(transport.calls.first(where: { $0.method == "torrent-add" }))
    #expect(addCall.arguments["labels"] == nil)
    let setCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(setCall.arguments["ids"] as? [Int] == [99])
    #expect(setCall.arguments["labels"] as? [String] == ["Movies", "4K"])
    #expect(state.actionNotice?.style == .success)

    // Follow-up torrent-set failure emits a warning notice without losing the added torrent
    transport.resetCalls()
    transport.setFailTorrentSet(true)
    _ = try await state.addTorrent(
      metainfoBase64: "ZGU=",
      downloadDir: nil,
      paused: true,
      labels: ["Cross-Seed"]
    )
    #expect(state.actionNotice?.style == .warning)
    #expect(state.actionNotice?.message.contains("failed to assign labels") == true)

    // Duplicate add on v16 must NOT overwrite existing labels via torrent-set
    transport.resetCalls()
    transport.setFailTorrentSet(false)
    transport.setAddReturnsDuplicate(true)
    _ = try await state.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:feedface",
      downloadDir: nil,
      paused: false,
      labels: ["Movies"]
    )
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice?.style == .warning)
  }

  @Test("RPC < 16 blocks all label mutations with a warning notice and sends no torrent-set")
  func testRPCv15BlocksLabelMutationsWithWarning() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Legacy", host: "192.168.1.32", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: Self.sampleTorrentsJSON, rpcVersion: 15)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)
    #expect(!state.supportsLabels)
    #expect(!state.supportsLabelsOnAdd)

    let t10 = try #require(
      state.torrents.first(where: { $0.id == TorrentID.fallback(transmissionID: 10) })
    )
    transport.resetCalls()

    await state.addLabels(["Archive"], to: [t10])
    #expect(state.actionNotice?.style == .warning)
    #expect(state.actionNotice?.message.contains("RPC v16+") == true)

    state.actionNotice = nil
    await state.removeLabel("Movies", from: [t10])
    #expect(state.actionNotice?.style == .warning)

    state.actionNotice = nil
    await state.toggleLabel("Movies", for: [t10])
    #expect(state.actionNotice?.style == .warning)

    state.actionNotice = nil
    await state.setLabels(["New"], for: [t10])
    #expect(state.actionNotice?.style == .warning)

    state.actionNotice = nil
    await state.clearLabels(for: [t10])
    #expect(state.actionNotice?.style == .warning)

    state.actionNotice = nil
    state.openLabelEditor(for: [t10])
    #expect(!state.isLabelEditorPresented)
    #expect(state.actionNotice?.style == .warning)

    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
  }

  @Test("Live refresh preserves selection across transient filter dips and prunes removed IDs")
  func testRefreshPreservesSelectionUnderActiveFilterDips() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = BatchMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    // Under Active filter, torrents 10 and 20 have rateUpload > 0
    let id10 = TorrentID.fallback(transmissionID: 10)
    let id20 = TorrentID.fallback(transmissionID: 20)
    state.sidebarFilter = .status(.active)
    #expect(state.filteredTorrents.map(\.id) == [id10, id20])
    state.selectAllFilteredTorrents()
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.selectedTorrents.map(\.id) == [id10, id20])

    // Live poll reports 0 B/s for all torrents (they still exist in daemon)
    let idleJSON = Self.sampleTorrentsJSON
      .replacingOccurrences(of: "\"rateUpload\": 500000", with: "\"rateUpload\": 0")
      .replacingOccurrences(of: "\"rateUpload\": 100000", with: "\"rateUpload\": 0")
    transport.setTorrentsJSON(idleJSON)
    await state.refresh(forceSessionFetch: false)

    #expect(state.filteredTorrents.isEmpty)
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.selectedTorrents.isEmpty)

    // Live poll resumes activity -> selection is immediately visible again
    transport.setTorrentsJSON(Self.sampleTorrentsJSON)
    await state.refresh(forceSessionFetch: false)
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.selectedTorrents.map(\.id) == [id10, id20])

    // When a torrent is actually removed from the daemon, its ID IS pruned
    let only20JSON = """
      [
        {
          "id": 20,
          "name": "Beta.Series.S01",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 5000000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 100000,
          "uploadRatio": 2.1,
          "uploadedEver": 10500000000,
          "downloadedEver": 5000000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/PT/TV",
          "addedDate": 1733000300
        }
      ]
      """
    transport.setTorrentsJSON(only20JSON)
    await state.refresh(forceSessionFetch: false)
    #expect(state.selectedTorrentIDs == [id20])
    #expect(state.selectedTorrent?.id == id20)
  }
}
