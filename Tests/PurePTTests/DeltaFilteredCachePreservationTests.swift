import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class DeltaCacheMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsJSON: String = "[]"
  private var deltaTorrentsJSON: String = "[]"
  private var deltaRemovedIDs: [Int] = []
  private var torrentCount: Int = 0

  func setFullSnapshot(torrentsJSON: String, count: Int) {
    lock.withLock {
      self.torrentsJSON = torrentsJSON
      self.torrentCount = count
    }
  }

  func setDelta(torrentsJSON: String, removedIDs: [Int] = [], count: Int) {
    lock.withLock {
      self.deltaTorrentsJSON = torrentsJSON
      self.deltaRemovedIDs = removedIDs
      self.torrentCount = count
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]
    let idsString = arguments["ids"] as? String

    let payload = lock.withLock { () -> String in
      switch method {
      case "session-get":
        return """
          {
            "result":"success",
            "arguments":{
              "version":"4.0.6","rpc-version":17,"download-dir":"/downloads",
              "dht-enabled":false,"pex-enabled":false,"lpd-enabled":false,"peer-port":51413,
              "speed-limit-down-enabled":false,"speed-limit-down":5000,
              "speed-limit-up-enabled":false,"speed-limit-up":2000
            }
          }
          """
      case "session-stats":
        return """
          {
            "result":"success",
            "arguments":{
              "activeTorrentCount":\(torrentCount),
              "downloadSpeed":1024,
              "pausedTorrentCount":0,
              "torrentCount":\(torrentCount),
              "uploadSpeed":2048
            }
          }
          """
      case "torrent-get":
        if idsString == "recently-active" {
          let removed = deltaRemovedIDs.map(String.init).joined(separator: ",")
          return """
            {
              "result":"success",
              "arguments":{"torrents":\(deltaTorrentsJSON),"removed":[\(removed)]}
            }
            """
        }
        return #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#
      default:
        return #"{"result":"success","arguments":{}}"#
      }
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["X-Transmission-Session-Id": "sess-delta-cache"]
      )
    else {
      throw URLError(.badURL)
    }
    return (Data(payload.utf8), response)
  }
}

private func makeDeltaTorrentJSON(
  id: Int,
  name: String,
  hashString: String,
  status: Int = 4,
  rateDownload: Int64 = 100,
  rateUpload: Int64 = 50,
  uploadRatio: Double = 0.2,
  secondsSeeding: Int64 = 60,
  isPrivate: Bool = true,
  trackerHost: String = "tracker.example.com",
  downloadDir: String = "/downloads",
  addedDate: Int = 1_760_000_000,
  labels: [String] = []
) -> String {
  let encodedLabels = labels.map { "\"\($0)\"" }.joined(separator: ",")
  return """
    {
      "id": \(id),
      "name": "\(name)",
      "status": \(status),
      "percentDone": \(status == 6 ? 1.0 : 0.5),
      "totalSize": 10000,
      "sizeWhenDone": 10000,
      "leftUntilDone": \(status == 6 ? 0 : 5000),
      "rateDownload": \(rateDownload),
      "rateUpload": \(rateUpload),
      "uploadRatio": \(uploadRatio),
      "uploadedEver": 2000,
      "downloadedEver": 10000,
      "eta": 100,
      "error": 0,
      "errorString": "",
      "downloadDir": "\(downloadDir)",
      "addedDate": \(addedDate),
      "secondsSeeding": \(secondsSeeding),
      "isPrivate": \(isPrivate),
      "trackerStats": [
        {
          "announce": "https://\(trackerHost)/announce",
          "host": "https://\(trackerHost):443",
          "tier": 0,
          "hasAnnounced": true,
          "lastAnnounceSucceeded": true,
          "lastAnnounceResult": "Success",
          "seederCount": 10,
          "leecherCount": 2
        }
      ],
      "labels": [\(encodedLabels)],
      "hashString": "\(hashString)",
      "pieceCount": 8,
      "pieceSize": 16384
    }
    """
}

private func torrentArrayJSON(_ items: [String]) -> String {
  "[\(items.joined(separator: ","))]"
}

@MainActor
private func makeDeltaTestAppState(
  transport: DeltaCacheMockTransport,
  scope: String
) throws -> (state: AppState, cleanup: () -> Void) {
  let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
  let state = AppState(
    profiles: [.defaultLocal],
    selectedProfileID: ServerProfile.defaultLocal.id,
    transport: transport,
    userDefaults: defaults,
    autoStartPolling: false
  )
  state.hitAndRunPolicy = HitAndRunPolicy(
    isEnabled: true,
    defaultRule: HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 1,
      targetRatio: 1.0,
      conditionMode: .either
    ),
    privateTorrentsOnly: true
  )
  return (
    state,
    {
      TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName)
    }
  )
}

@Suite("Delta Filtered Cache Preservation")
struct DeltaFilteredCachePreservationTests {
  @Test("Directory caches survive rate changes and refresh on path, date and membership changes")
  @MainActor
  func directoryCacheInvalidation() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(transport: transport, scope: "directory-delta")
    defer { cleanup() }
    func row(_ dir: String, _ date: Int, speed: Int64 = 0) -> String {
      makeDeltaTorrentJSON(
        id: 1, name: "One", hashString: "hash-1", rateDownload: speed, rateUpload: 0,
        downloadDir: dir, addedDate: date)
    }
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON([row("/a", 10)]), count: 1)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let initial = state.downloadDirSuggestionsForActiveServer
    #expect(initial.last?.path == "/a")
    let summaries = state.directorySummaryRecomputeCountForTesting
    let suggestions = state.directorySuggestionsRecomputeCountForTesting

    transport.setDelta(torrentsJSON: torrentArrayJSON([row("/a", 10, speed: 100)]), count: 1)
    await state.refresh()
    #expect(state.filterCounts.active == 1)
    #expect(state.downloadDirSuggestionsForActiveServer == initial)
    #expect(state.directorySummaryRecomputeCountForTesting == summaries)
    #expect(state.directorySuggestionsRecomputeCountForTesting == suggestions)

    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON([row("/a", 10)]), count: 1)
    await state.refresh(forceFullSync: true)
    #expect(state.filterCounts.active == 0)
    #expect(state.downloadDirSuggestionsForActiveServer == initial)
    #expect(state.directorySummaryRecomputeCountForTesting == summaries)
    #expect(state.directorySuggestionsRecomputeCountForTesting == suggestions)

    transport.setDelta(torrentsJSON: torrentArrayJSON([row("/b", 10)]), count: 1)
    await state.refresh()
    #expect(state.downloadDirSuggestionsForActiveServer.last?.path == "/b")
    transport.setDelta(torrentsJSON: torrentArrayJSON([row("/b", 20)]), count: 1)
    await state.refresh()
    #expect(state.downloadDirSuggestionsForActiveServer.last?.latestAddedDate == 20)
    let other = makeDeltaTorrentJSON(
      id: 2, name: "Two", hashString: "hash-2", downloadDir: "/b", addedDate: 30)
    transport.setDelta(torrentsJSON: torrentArrayJSON([other]), count: 2)
    await state.refresh()
    #expect(state.downloadDirSuggestionsForActiveServer.last?.torrentCount == 2)
    transport.setDelta(torrentsJSON: "[]", removedIDs: [2], count: 1)
    await state.refresh()
    #expect(
      state.discoveredDownloadDirs == [
        DiscoveredDownloadDirectory(path: "/b", torrentCount: 1, latestAddedDate: 20)
      ])
  }

  @Test("All + Name speed-only deltas preserve ID order and update values without resorting")
  @MainActor
  func allNameSpeedOnlyDeltasPreserveOrder() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(
      transport: transport,
      scope: "all-name-speed"
    )
    defer { cleanup() }

    let specs: [(Int, String, String)] = [
      (1, "Delta.Show", "hash-1"),
      (2, "Alpha.Show", "hash-2"),
      (3, "Foxtrot.Show", "hash-3"),
      (4, "Bravo.Show", "hash-4"),
      (5, "Echo.Show", "hash-5"),
      (6, "Charlie.Show", "hash-6"),
    ]
    let initial = specs.map { id, name, hash in
      makeDeltaTorrentJSON(id: id, name: name, hashString: hash, rateDownload: Int64(id * 10))
    }
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(initial), count: specs.count)

    state.sidebarFilter = .status(.all)
    state.sortOption = .name
    state.sortAscending = true
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    let expectedIDs = [
      TorrentID("hash-2"),
      TorrentID("hash-4"),
      TorrentID("hash-6"),
      TorrentID("hash-1"),
      TorrentID("hash-5"),
      TorrentID("hash-3"),
    ]
    let expectedIDSet = Set(expectedIDs)
    state.selectSingleTorrent(TorrentID("hash-4"))

    #expect(state.filteredTorrents.map(\.id) == expectedIDs)
    #expect(state.visibleFilteredTorrentIDs == expectedIDSet)
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)

    // 1. Single-torrent speed-only delta (exercises single-item fast path).
    let singleUpdate = makeDeltaTorrentJSON(
      id: 4,
      name: "Bravo.Show",
      hashString: "hash-4",
      rateDownload: 9_999,
      rateUpload: 4_444
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([singleUpdate]), count: specs.count)
    await state.refresh(forceSessionFetch: false)

    #expect(state.filteredTorrents.map(\.id) == expectedIDs)
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)
    #expect(state.visibleFilteredTorrentIDs == expectedIDSet)
    let singleMatch = state.filteredTorrents.first { $0.id == TorrentID("hash-4") }
    #expect(singleMatch?.rateDownload == 9_999)
    #expect(state.selectedTorrents.first?.rateDownload == 9_999)
    #expect(state.selectedTorrents.first?.rateUpload == 4_444)

    // 2. Small-subset speed-only delta (2 of 6, exercises changedByID path).
    let subsetUpdates = [
      makeDeltaTorrentJSON(
        id: 2,
        name: "Alpha.Show",
        hashString: "hash-2",
        rateDownload: 1_234
      ),
      makeDeltaTorrentJSON(
        id: 3,
        name: "Foxtrot.Show",
        hashString: "hash-3",
        rateDownload: 5_678
      ),
    ]
    transport.setDelta(torrentsJSON: torrentArrayJSON(subsetUpdates), count: specs.count)
    await state.refresh(forceSessionFetch: false)

    #expect(state.filteredTorrents.map(\.id) == expectedIDs)
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)
    #expect(state.filteredTorrents.first?.rateDownload == 1_234)
    #expect(state.filteredTorrents.last?.rateDownload == 5_678)

    // 3. Full-width speed-only delta (all 6, exercises torrentsByID path).
    let allUpdates = specs.map { id, name, hash in
      makeDeltaTorrentJSON(id: id, name: name, hashString: hash, rateDownload: Int64(id * 1_000))
    }
    transport.setDelta(torrentsJSON: torrentArrayJSON(allUpdates), count: specs.count)
    await state.refresh(forceSessionFetch: false)

    #expect(state.filteredTorrents.map(\.id) == expectedIDs)
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)
    let firstMatch = state.filteredTorrents.first { $0.id == TorrentID("hash-1") }
    let sixthMatch = state.filteredTorrents.first { $0.id == TorrentID("hash-6") }
    #expect(firstMatch?.rateDownload == 1_000)
    #expect(sixthMatch?.rateDownload == 6_000)
    #expect(state.selectedTorrents.first?.rateDownload == 4_000)
  }

  @Test("Unrelated speed deltas keep same-hash Transmission entries distinct")
  @MainActor
  func sameHashSiblingsKeepTheirRows() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(
      transport: transport,
      scope: "same-hash-delta"
    )
    defer { cleanup() }

    let siblings = [
      makeDeltaTorrentJSON(id: 1, name: "Alpha", hashString: "shared", labels: ["movies"]),
      makeDeltaTorrentJSON(id: 2, name: "Bravo", hashString: "shared"),
    ]
    func otherRows(speed: Int64) -> [String] {
      [
        makeDeltaTorrentJSON(id: 3, name: "Charlie", hashString: "hash-3", rateDownload: speed),
        makeDeltaTorrentJSON(id: 4, name: "Delta", hashString: "hash-4", rateDownload: speed),
      ]
    }
    transport.setFullSnapshot(
      torrentsJSON: torrentArrayJSON(siblings + otherRows(speed: 10)), count: 4)
    state.sortOption = .name
    state.sortAscending = true
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.filteredTorrents.map(\.transmissionID) == [1, 2, 3, 4])

    transport.setDelta(torrentsJSON: torrentArrayJSON(otherRows(speed: 20)), count: 4)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.last?.rateDownload == 20)
    #expect(state.filteredTorrents.map(\.transmissionID) == [1, 2, 3, 4])

    state.sidebarFilter = .label("movies")
    #expect(state.filteredTorrents.map(\.transmissionID) == [1])
    transport.setDelta(torrentsJSON: torrentArrayJSON(otherRows(speed: 30)), count: 4)
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.last?.rateDownload == 30)
    #expect(state.filteredTorrents.map(\.transmissionID) == [1])
  }

  @Test("Frozen live sort handles duplicate Transmission TorrentIDs without crashing")
  @MainActor
  func frozenLiveSortPreservesDuplicateTorrentIDs() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(
      transport: transport,
      scope: "frozen-same-hash"
    )
    defer { cleanup() }

    let initial = [
      makeDeltaTorrentJSON(
        id: 1, name: "SlowSibling", hashString: "shared", rateDownload: 100
      ),
      makeDeltaTorrentJSON(
        id: 2, name: "FastSibling", hashString: "shared", rateDownload: 1_000
      ),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(initial), count: 2)
    state.sortOption = .downloadSpeed
    state.sortAscending = false
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.filteredTorrents.map(\.transmissionID) == [2, 1])

    // Freeze live sort order via hover and trigger a full sync that flips speeds,
    // reverses array order, and introduces newly matching rows (including same-hash siblings
    // with tied speed).
    state.setTorrentListHovered(true)
    #expect(state.isLiveSortOrderFrozen)

    let updated = [
      makeDeltaTorrentJSON(
        id: 1, name: "SlowNowFast", hashString: "shared", rateDownload: 5_000
      ),
      makeDeltaTorrentJSON(
        id: 4, name: "NewTiedHigh", hashString: "shared", rateDownload: 800
      ),
      makeDeltaTorrentJSON(
        id: 3, name: "NewTiedLow", hashString: "shared", rateDownload: 800
      ),
      makeDeltaTorrentJSON(
        id: 2, name: "FastNowSlow", hashString: "shared", rateDownload: 50
      ),
      makeDeltaTorrentJSON(
        id: 5, name: "NewOtherHash", hashString: "other", rateDownload: 2_000
      ),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(updated), count: 5)
    await state.refresh(forceSessionFetch: false, forceFullSync: true)

    // Frozen sibling order [2, 1] stays intact; newly matching rows follow deterministically.
    #expect(state.filteredTorrents.map(\.transmissionID) == [2, 1, 5, 3, 4])

    // Removing one frozen sibling keeps the remaining sibling in place ahead of new rows.
    let afterRemoval = [
      makeDeltaTorrentJSON(
        id: 1, name: "SlowNowFast", hashString: "shared", rateDownload: 5_000
      ),
      makeDeltaTorrentJSON(
        id: 5, name: "NewOtherHash", hashString: "other", rateDownload: 2_000
      ),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(afterRemoval), count: 2)
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.filteredTorrents.map(\.transmissionID) == [1, 5])

    // Unfreezing restores live sort order (TorrentSortComparator keeps tied same-hash rows in
    // snapshot order: 4 before 3).
    state.setTorrentListHovered(false)
    #expect(!state.isLiveSortOrderFrozen)
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(updated), count: 5)
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.filteredTorrents.map(\.transmissionID) == [1, 5, 4, 3, 2])
  }

  @Test("Frozen live sort handles duplicate (TorrentID, transmissionID) pairs safely")
  @MainActor
  func frozenLiveSortPreservesExactDuplicateRowKeys() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(
      transport: transport,
      scope: "frozen-exact-dup-key"
    )
    defer { cleanup() }

    let initial = [
      makeDeltaTorrentJSON(id: 7, name: "DupA", hashString: "dup", rateDownload: 100),
      makeDeltaTorrentJSON(id: 7, name: "DupB", hashString: "dup", rateDownload: 900),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(initial), count: 2)
    state.sortOption = .downloadSpeed
    state.sortAscending = false
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.filteredTorrents.map(\.name) == ["DupB", "DupA"])

    state.setTorrentContextMenuOpen(true)
    #expect(state.isLiveSortOrderFrozen)

    let next = [
      makeDeltaTorrentJSON(id: 7, name: "DupA", hashString: "dup", rateDownload: 2_000),
      makeDeltaTorrentJSON(id: 7, name: "DupB", hashString: "dup", rateDownload: 10),
      makeDeltaTorrentJSON(id: 7, name: "DupC", hashString: "dup", rateDownload: 500),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(next), count: 3)
    await state.refresh(forceSessionFetch: false, forceFullSync: true)

    let frozenRows = state.filteredTorrents
    #expect(frozenRows.count == 3)
    #expect(Set(frozenRows.map(\.name)) == Set(["DupA", "DupB", "DupC"]))

    state.setTorrentContextMenuOpen(false)
    #expect(!state.isLiveSortOrderFrozen)
  }

  @Test("Rename, membership changes, and speed sorting invalidate filtered cache")
  @MainActor
  func renameMembershipAndSpeedSortInvalidate() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(
      transport: transport,
      scope: "invalidation-cases"
    )
    defer { cleanup() }

    let initial = [
      makeDeltaTorrentJSON(id: 1, name: "Bravo", hashString: "hash-1", rateDownload: 100),
      makeDeltaTorrentJSON(id: 2, name: "Charlie", hashString: "hash-2", rateDownload: 500),
      makeDeltaTorrentJSON(id: 3, name: "Alpha", hashString: "hash-3", rateDownload: 200),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(initial), count: 3)

    state.sidebarFilter = .status(.all)
    state.sortOption = .name
    state.sortAscending = true
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    #expect(
      state.filteredTorrents.map(\.id) == [
        TorrentID("hash-3"),
        TorrentID("hash-1"),
        TorrentID("hash-2"),
      ]
    )
    #expect(state.filteredTorrentsRecomputeCountForTesting == 1)

    // Rename invalidates and reorders.
    let renamed = makeDeltaTorrentJSON(
      id: 2,
      name: "00-Aardvark",
      hashString: "hash-2",
      rateDownload: 500
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([renamed]), count: 3)
    await state.refresh(forceSessionFetch: false)

    #expect(
      state.filteredTorrents.map(\.id) == [
        TorrentID("hash-2"),
        TorrentID("hash-3"),
        TorrentID("hash-1"),
      ]
    )
    #expect(state.filteredTorrentsRecomputeCountForTesting == 2)

    // Membership add invalidates and inserts in sorted position.
    let added = makeDeltaTorrentJSON(
      id: 4,
      name: "Alpha-2",
      hashString: "hash-4",
      rateDownload: 300
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([added]), count: 4)
    await state.refresh(forceSessionFetch: false)

    #expect(
      state.filteredTorrents.map(\.id) == [
        TorrentID("hash-2"),
        TorrentID("hash-3"),
        TorrentID("hash-4"),
        TorrentID("hash-1"),
      ]
    )
    #expect(state.filteredTorrentsRecomputeCountForTesting == 3)

    // Membership remove invalidates and removes torrent.
    transport.setDelta(torrentsJSON: "[]", removedIDs: [3], count: 3)
    await state.refresh(forceSessionFetch: false)

    #expect(
      state.filteredTorrents.map(\.id) == [
        TorrentID("hash-2"),
        TorrentID("hash-4"),
        TorrentID("hash-1"),
      ]
    )
    #expect(state.filteredTorrentsRecomputeCountForTesting == 4)

    // Speed sorting invalidates on speed-only delta.
    state.sortOption = .downloadSpeed
    state.sortAscending = false
    #expect(
      state.filteredTorrents.map(\.id) == [
        TorrentID("hash-2"),
        TorrentID("hash-4"),
        TorrentID("hash-1"),
      ]
    )
    #expect(state.filteredTorrentsRecomputeCountForTesting == 5)

    let speedSwap = makeDeltaTorrentJSON(
      id: 1,
      name: "Bravo",
      hashString: "hash-1",
      rateDownload: 9_000
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([speedSwap]), count: 3)
    await state.refresh(forceSessionFetch: false)

    #expect(
      state.filteredTorrents.map(\.id) == [
        TorrentID("hash-1"),
        TorrentID("hash-2"),
        TorrentID("hash-4"),
      ]
    )
    #expect(state.filteredTorrentsRecomputeCountForTesting == 6)
  }

  @Test("Status, H&R, tracker, label, and search filters preserve or invalidate accurately")
  @MainActor
  func filterPreservationAndInvalidation() async throws {
    let transport = DeltaCacheMockTransport()
    let (state, cleanup) = try makeDeltaTestAppState(
      transport: transport,
      scope: "filter-invalidation"
    )
    defer { cleanup() }

    let initial = [
      makeDeltaTorrentJSON(
        id: 1,
        name: "Movie.One",
        hashString: "hash-1",
        status: 4,
        rateDownload: 100,
        rateUpload: 0,
        uploadRatio: 0.2,
        secondsSeeding: 60,
        trackerHost: "alpha.example.com",
        labels: ["movies"]
      ),
      makeDeltaTorrentJSON(
        id: 2,
        name: "Movie.Two",
        hashString: "hash-2",
        status: 4,
        rateDownload: 200,
        rateUpload: 0,
        uploadRatio: 0.2,
        secondsSeeding: 60,
        trackerHost: "beta.example.com",
        labels: ["tv"]
      ),
    ]
    transport.setFullSnapshot(torrentsJSON: torrentArrayJSON(initial), count: 2)
    state.sortOption = .name
    state.sortAscending = true
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    // Downloading filter: speed-only preserves, status transition invalidates.
    state.sidebarFilter = .status(.downloading)
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-1"), TorrentID("hash-2")])
    let countAfterDownloading = state.filteredTorrentsRecomputeCountForTesting

    let speedOnly = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 4,
      rateDownload: 350,
      rateUpload: 0,
      trackerHost: "alpha.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([speedOnly]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterDownloading)
    #expect(state.filteredTorrents.first?.rateDownload == 350)

    let transitioned = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 50,
      trackerHost: "alpha.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([transitioned]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-2")])
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterDownloading + 1)

    // Active filter: staying active preserves, dropping to 0/0 invalidates.
    state.sidebarFilter = .status(.active)
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-1"), TorrentID("hash-2")])
    let countAfterActive = state.filteredTorrentsRecomputeCountForTesting

    let stillActive = makeDeltaTorrentJSON(
      id: 2,
      name: "Movie.Two",
      hashString: "hash-2",
      status: 4,
      rateDownload: 400,
      rateUpload: 0,
      trackerHost: "beta.example.com",
      labels: ["tv"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([stillActive]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterActive)
    #expect(state.filteredTorrents.last?.rateDownload == 400)

    let inactive = makeDeltaTorrentJSON(
      id: 2,
      name: "Movie.Two",
      hashString: "hash-2",
      status: 4,
      rateDownload: 0,
      rateUpload: 0,
      trackerHost: "beta.example.com",
      labels: ["tv"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([inactive]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-1")])
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterActive + 1)

    // H&R filter: only completed hash-1 is protected; speed-only preserves,
    // crossing seed-time threshold invalidates.
    state.sidebarFilter = .status(.hitAndRun)
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-1")])
    let countAfterHR = state.filteredTorrentsRecomputeCountForTesting

    let hrSpeedOnly = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 900,
      uploadRatio: 0.2,
      secondsSeeding: 60,
      trackerHost: "alpha.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([hrSpeedOnly]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterHR)
    #expect(state.filteredTorrents.first?.rateUpload == 900)

    let hrSatisfied = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 900,
      uploadRatio: 0.2,
      secondsSeeding: 4_000,
      trackerHost: "alpha.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([hrSatisfied]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.isEmpty)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterHR + 1)

    // Tracker filter: speed-only preserves, host change invalidates.
    state.sidebarFilter = .tracker("alpha.example.com")
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-1")])
    let countAfterTracker = state.filteredTorrentsRecomputeCountForTesting

    let trackerSpeed = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 1_100,
      uploadRatio: 0.2,
      secondsSeeding: 4_000,
      trackerHost: "alpha.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([trackerSpeed]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterTracker)
    #expect(state.filteredTorrents.first?.rateUpload == 1_100)

    let trackerChanged = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 1_100,
      uploadRatio: 0.2,
      secondsSeeding: 4_000,
      trackerHost: "gamma.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([trackerChanged]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.isEmpty)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterTracker + 1)

    // Label filter: speed-only preserves, label removal invalidates.
    state.sidebarFilter = .label("movies")
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-1")])
    let countAfterLabel = state.filteredTorrentsRecomputeCountForTesting

    let labelSpeed = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 1_150,
      uploadRatio: 0.2,
      secondsSeeding: 4_000,
      trackerHost: "gamma.example.com",
      labels: ["movies"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([labelSpeed]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterLabel)
    #expect(state.filteredTorrents.first?.rateUpload == 1_150)

    let labelRemoved = makeDeltaTorrentJSON(
      id: 1,
      name: "Movie.One",
      hashString: "hash-1",
      status: 6,
      rateDownload: 0,
      rateUpload: 1_200,
      uploadRatio: 0.2,
      secondsSeeding: 4_000,
      trackerHost: "gamma.example.com",
      labels: []
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([labelRemoved]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.isEmpty)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterLabel + 1)

    // Search query: speed-only preserves, rename dropping match invalidates.
    state.sidebarFilter = .status(.all)
    state.searchQuery = "Movie.Two"
    #expect(state.filteredTorrents.map(\.id) == [TorrentID("hash-2")])
    let countAfterSearch = state.filteredTorrentsRecomputeCountForTesting

    let searchSpeed = makeDeltaTorrentJSON(
      id: 2,
      name: "Movie.Two",
      hashString: "hash-2",
      status: 4,
      rateDownload: 777,
      rateUpload: 0,
      trackerHost: "beta.example.com",
      labels: ["tv"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([searchSpeed]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterSearch)
    #expect(state.filteredTorrents.first?.rateDownload == 777)

    let searchDropped = makeDeltaTorrentJSON(
      id: 2,
      name: "Series.Two",
      hashString: "hash-2",
      status: 4,
      rateDownload: 777,
      rateUpload: 0,
      trackerHost: "beta.example.com",
      labels: ["tv"]
    )
    transport.setDelta(torrentsJSON: torrentArrayJSON([searchDropped]), count: 2)
    await state.refresh(forceSessionFetch: false)
    #expect(state.filteredTorrents.isEmpty)
    #expect(state.filteredTorrentsRecomputeCountForTesting == countAfterSearch + 1)
  }
}
