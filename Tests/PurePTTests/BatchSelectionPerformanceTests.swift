import Foundation
import Observation
import PurePTCore
import Testing

@testable import PurePT

private final class ObservedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func set() {
    lock.withLock { value = true }
  }

  var isSet: Bool {
    lock.withLock { value }
  }
}

private final class BatchSelectionMockTransport: RPCTransport, @unchecked Sendable {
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
        headerFields: ["X-Transmission-Session-Id": "sess-batch-selection"]
      )
    else {
      throw URLError(.badURL)
    }
    return (Data(payload.utf8), response)
  }
}

private func makeBatchTorrent(
  id: Int,
  name: String,
  hashString: String,
  status: TorrentStatus = .download,
  totalSize: Int64 = 1_000,
  sizeWhenDone: Int64 = 1_000,
  leftUntilDone: Int64 = 500,
  percentDone: Double = 0.5,
  rateDownload: Int64 = 100,
  rateUpload: Int64 = 50,
  downloadedEver: Int64 = 400,
  uploadedEver: Int64 = 200,
  error: Int = 0,
  errorString: String = "",
  trackerHost: String? = "tracker.example.com",
  labels: [String] = [],
  bandwidthPriority: TorrentBandwidthPriority = .normal
) -> Torrent {
  let trackerStats: [TrackerStat]
  if let trackerHost {
    trackerStats = [
      TrackerStat(
        id: id,
        announce: "https://\(trackerHost)/announce",
        host: trackerHost,
        tier: 0,
        lastAnnounceSucceeded: true,
        lastAnnounceResult: "Success",
        seederCount: 5,
        leecherCount: 1,
        downloadCount: 10
      )
    ]
  } else {
    trackerStats = []
  }

  return Torrent(
    id: TorrentID(hashString),
    transmissionID: id,
    name: name,
    status: status,
    percentDone: percentDone,
    totalSize: totalSize,
    leftUntilDone: leftUntilDone,
    rateDownload: rateDownload,
    rateUpload: rateUpload,
    uploadRatio: totalSize > 0 ? Double(uploadedEver) / Double(totalSize) : 0,
    uploadedEver: uploadedEver,
    downloadedEver: downloadedEver,
    eta: 10,
    error: error,
    errorString: errorString,
    downloadDir: "/downloads",
    addedDate: 1_760_000_000,
    trackerStats: trackerStats,
    files: [],
    fileStats: [],
    labels: labels,
    hashString: hashString,
    isPrivate: true,
    sizeWhenDone: sizeWhenDone,
    recheckProgress: 0,
    peers: [],
    secondsSeeding: 60,
    bandwidthPriority: bandwidthPriority
  )
}

private func makeBatchTorrentJSON(
  id: Int,
  name: String,
  hashString: String,
  rateDownload: Int64 = 100,
  rateUpload: Int64 = 50,
  labels: [String] = []
) -> String {
  let encodedLabels = labels.map { "\"\($0)\"" }.joined(separator: ",")
  return """
    {
      "id": \(id),
      "name": "\(name)",
      "status": 4,
      "percentDone": 0.5,
      "totalSize": 10000,
      "sizeWhenDone": 10000,
      "leftUntilDone": 5000,
      "rateDownload": \(rateDownload),
      "rateUpload": \(rateUpload),
      "uploadRatio": 0.2,
      "uploadedEver": 2000,
      "downloadedEver": 5000,
      "secondsSeeding": 60,
      "eta": 50,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1760000000,
      "isPrivate": true,
      "hashString": "\(hashString)",
      "labels": [\(encodedLabels)],
      "trackerStats": [
        {
          "id": 1,
          "announce": "https://tracker.example.com/announce",
          "host": "tracker.example.com",
          "tier": 0,
          "lastAnnounceSucceeded": true,
          "lastAnnounceResult": "Success"
        }
      ]
    }
    """
}

@MainActor
private func makeBatchTestAppState(
  transport: BatchSelectionMockTransport,
  scope: String
) throws -> (AppState, () -> Void) {
  let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
  let profile = ServerProfile.defaultLocal
  let state = AppState(
    profiles: [profile],
    selectedProfileID: profile.id,
    transport: transport,
    userDefaults: defaults,
    autoStartPolling: false
  )
  return (state, { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) })
}

@Suite("Batch Selection Performance & Label Index Tests")
struct BatchSelectionPerformanceTests {
  @Test("BatchLabelIndex matches labelMembership, dedupes per torrent, and merges knownLabels")
  @MainActor
  func batchLabelIndexParityAndEdgeCases() throws {
    let transport = BatchSelectionMockTransport()
    let (state, cleanup) = try makeBatchTestAppState(
      transport: transport,
      scope: "label-index-parity"
    )
    defer { cleanup() }

    // Duplicate differing-case labels on a single torrent must NOT count twice toward `.all`.
    let t1 = makeBatchTorrent(
      id: 1,
      name: "One",
      hashString: "h1",
      labels: ["Movies", "movies", "  4K  ", "Bad,Label"]
    )
    let t2 = makeBatchTorrent(
      id: 2,
      name: "Two",
      hashString: "h2",
      labels: ["TV", "4k", "   "]
    )
    let targets = [t1, t2]
    let index = BatchLabelIndex(targets: targets)

    #expect(index.targetCount == 2)
    #expect(index.hasAnyLabels == targets.contains { !$0.labels.isEmpty })

    // Display list excludes empty/whitespace/comma-containing labels, matching normalizeList.
    let expectedSorted = TorrentLabelUtility.normalizeList(targets.flatMap(\.labels)).sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }
    #expect(index.sortedLabels == expectedSorted)
    #expect(index.sortedLabels == ["4K", "Movies", "TV"])

    // Candidate list keeps knownLabels' first-seen casing ahead of target casing.
    let known = ["movies", "Anime", "bad,known", ""]
    let expectedCandidates = TorrentLabelUtility.normalizeList(
      known + targets.flatMap(\.labels)
    ).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    #expect(index.candidateLabels(including: known) == expectedCandidates)
    #expect(index.candidateLabels(including: known) == ["4K", "Anime", "movies", "TV"])

    // Membership matches AppState.labelMembership across every case including comma labels.
    let probes = ["Movies", "movies", "  MOVIES ", "4K", "4k", "TV", "Bad,Label", "Anime", " "]
    for probe in probes {
      #expect(index.membership(for: probe) == state.labelMembership(probe, in: targets))
    }
    #expect(index.membership(for: "Movies") == .partial)
    #expect(index.membership(for: "4K") == .all)
    #expect(index.membership(for: "Bad,Label") == .none)
    #expect(index.membership(for: "Anime") == .none)

    // Verify Builder directly for raw/unnormalized labels (duplicate casing + commas).
    var builder = BatchLabelIndex.Builder()
    builder.record(labels: ["Movies", "movies", "  4K  ", "Bad,Label"])
    builder.record(labels: ["TV", "4k", "   "])
    let rawIndex = builder.build()
    #expect(rawIndex.membership(for: "Movies") == .partial)
    #expect(rawIndex.membership(for: "4K") == .all)
    #expect(rawIndex.membership(for: "Bad,Label") == .partial)
    #expect(rawIndex.sortedLabels == ["4K", "Movies", "TV"])
    #expect(rawIndex.hasAnyLabels == true)

    // Empty batch is safe.
    let emptyIndex = BatchLabelIndex(targets: [])
    #expect(emptyIndex.targetCount == 0)
    #expect(emptyIndex.hasAnyLabels == false)
    #expect(emptyIndex.sortedLabels.isEmpty)
    #expect(emptyIndex.membership(for: "Movies") == .none)
    #expect(emptyIndex.candidateLabels(including: ["Movies"]) == ["Movies"])
  }

  @Test("BatchSelectionSummary matches multi-pass aggregates in a single pass")
  func batchSelectionSummaryParity() {
    let torrents = [
      makeBatchTorrent(
        id: 1,
        name: "Alpha",
        hashString: "s1",
        status: .seed,
        totalSize: 2_000,
        sizeWhenDone: 2_000,
        leftUntilDone: 0,
        percentDone: 1.0,
        rateDownload: 0,
        rateUpload: 300,
        downloadedEver: 2_000,
        uploadedEver: 5_000,
        error: 0,
        trackerHost: "Beta.Tracker.org",
        labels: ["Movies", "4K"],
        bandwidthPriority: .high
      ),
      makeBatchTorrent(
        id: 2,
        name: "Bravo",
        hashString: "s2",
        status: .download,
        totalSize: 4_000,
        sizeWhenDone: 4_000,
        leftUntilDone: 1_000,
        percentDone: 0.75,
        rateDownload: 900,
        rateUpload: 100,
        downloadedEver: 3_000,
        uploadedEver: 400,
        error: 2,
        errorString: "Tracker unregistered",
        trackerHost: "alpha.tracker.org",
        labels: ["Movies", "TV"],
        bandwidthPriority: .high
      ),
      makeBatchTorrent(
        id: 3,
        name: "Charlie",
        hashString: "s3",
        status: .stopped,
        totalSize: 1_000,
        sizeWhenDone: 1_000,
        leftUntilDone: 500,
        percentDone: 0.5,
        rateDownload: 0,
        rateUpload: 0,
        downloadedEver: 500,
        uploadedEver: 100,
        error: 0,
        trackerHost: "beta.tracker.org",
        labels: ["movies"],
        bandwidthPriority: .low
      ),
      makeBatchTorrent(
        id: 4,
        name: "Delta",
        hashString: "s4",
        status: .stopped,
        totalSize: 0,
        sizeWhenDone: 0,
        leftUntilDone: 0,
        percentDone: 0.25,
        rateDownload: 0,
        rateUpload: 0,
        downloadedEver: 0,
        uploadedEver: 0,
        error: 0,
        trackerHost: nil,
        labels: [],
        bandwidthPriority: .normal
      ),
    ]

    var protectedCalls = 0
    let summary = BatchSelectionSummary(torrents: torrents) { torrent in
      protectedCalls += 1
      return torrent.transmissionID == 1 || torrent.transmissionID == 3
    }

    #expect(protectedCalls == torrents.count)
    #expect(summary.selectedCount == 4)
    #expect(summary.totalSize == 7_000)
    #expect(summary.completedBytes == 5_500)
    #expect(summary.totalDownloadSpeed == 900)
    #expect(summary.totalUploadSpeed == 400)
    #expect(summary.totalDownloaded == 5_500)
    #expect(summary.totalUploaded == 5_500)
    #expect(abs(summary.progress - (5_500.0 / 7_000.0)) < 1e-9)
    #expect(summary.pausedCount == 2)
    #expect(summary.runningCount == 2)
    #expect(summary.seedingCount == 1)
    #expect(summary.downloadingCount == 1)
    #expect(summary.errorCount == 1)
    #expect(summary.protectedCount == 2)
    #expect(summary.hasAnyTrackers == true)
    #expect(
      summary.trackerEntries == [
        .init(host: "alpha.tracker.org", count: 1),
        .init(host: "beta.tracker.org", count: 2),
      ]
    )
    #expect(summary.labelIndex.membership(for: "Movies") == .partial)
    #expect(summary.labelIndex.membership(for: "4K") == .partial)
    #expect(summary.priorityMembership(for: .high) == .partial)
    #expect(summary.priorityMembership(for: .normal) == .partial)
    #expect(summary.priorityMembership(for: .low) == .partial)

    // Zero-size fallback averages displayedProgress.
    let zeroSizeOnly = [torrents[3]]
    let zeroSummary = BatchSelectionSummary(torrents: zeroSizeOnly) { _ in false }
    #expect(zeroSummary.totalSize == 0)
    #expect(abs(zeroSummary.progress - 0.25) < 1e-9)
    #expect(zeroSummary.hasAnyTrackers == false)
    #expect(zeroSummary.trackerEntries.isEmpty)
    #expect(zeroSummary.priorityMembership(for: .normal) == .all)
    #expect(zeroSummary.priorityMembership(for: .high) == .none)

    // Empty selection is safe.
    let emptySummary = BatchSelectionSummary(torrents: []) { _ in true }
    #expect(emptySummary.selectedCount == 0)
    #expect(emptySummary.progress == 0)
    #expect(emptySummary.protectedCount == 0)
    #expect(emptySummary.priorityMembership(for: .normal) == .none)
  }

  @Test("Speed-only deltas preserve selectedLabelsRevision and do not notify observers")
  @MainActor
  func speedOnlyDeltaDoesNotInvalidateSelectedLabels() async throws {
    let transport = BatchSelectionMockTransport()
    let (state, cleanup) = try makeBatchTestAppState(
      transport: transport,
      scope: "speed-only-label-rev"
    )
    defer { cleanup() }

    let initial = (1...6).map { idx in
      makeBatchTorrentJSON(
        id: idx,
        name: "Item-\(idx)",
        hashString: "hash-\(idx)",
        rateDownload: Int64(idx * 100),
        labels: idx <= 3 ? ["Movies", "4K"] : ["TV"]
      )
    }
    transport.setFullSnapshot(torrentsJSON: "[\(initial.joined(separator: ","))]", count: 6)
    await state.refresh(forceSessionFetch: true)

    let id1 = TorrentID("hash-1")
    let id2 = TorrentID("hash-2")
    let id3 = TorrentID("hash-3")
    let id4 = TorrentID("hash-4")
    state.selectedTorrentIDs = [id1, id2, id3]
    _ = state.filteredTorrents
    _ = state.selectedTorrents

    let revAfterSelection = state.selectedLabelsRevision
    let initialIndex = state.selectedTorrentsLabelIndex
    #expect(initialIndex.membership(for: "Movies") == .all)
    #expect(initialIndex.membership(for: "4K") == .all)

    // Reassigning identical selection IDs must not bump revision.
    state.selectedTorrentIDs = [id1, id2, id3]
    #expect(state.selectedLabelsRevision == revAfterSelection)

    let didObserveLabelIndexChange = ObservedFlag()
    withObservationTracking {
      _ = state.selectedTorrentsLabelIndex
    } onChange: {
      didObserveLabelIndexChange.set()
    }

    // 1. Single-torrent speed-only delta.
    let singleSpeed = makeBatchTorrentJSON(
      id: 1,
      name: "Item-1",
      hashString: "hash-1",
      rateDownload: 9_999,
      labels: ["Movies", "4K"]
    )
    transport.setDelta(torrentsJSON: "[\(singleSpeed)]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection)
    #expect(didObserveLabelIndexChange.isSet == false)
    #expect(state.selectedTorrents.first?.rateDownload == 9_999)

    // 2. Subset speed-only delta (2 of 6).
    let subsetSpeed = [
      makeBatchTorrentJSON(
        id: 2,
        name: "Item-2",
        hashString: "hash-2",
        rateDownload: 2_222,
        labels: ["Movies", "4K"]
      ),
      makeBatchTorrentJSON(
        id: 3,
        name: "Item-3",
        hashString: "hash-3",
        rateDownload: 3_333,
        labels: ["Movies", "4K"]
      ),
    ]
    transport.setDelta(torrentsJSON: "[\(subsetSpeed.joined(separator: ","))]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection)
    #expect(didObserveLabelIndexChange.isSet == false)

    // 3. Full-width speed-only delta (all 6).
    let allSpeed = (1...6).map { idx in
      makeBatchTorrentJSON(
        id: idx,
        name: "Item-\(idx)",
        hashString: "hash-\(idx)",
        rateDownload: Int64(idx * 500),
        labels: idx <= 3 ? ["Movies", "4K"] : ["TV"]
      )
    }
    transport.setDelta(torrentsJSON: "[\(allSpeed.joined(separator: ","))]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection)
    #expect(didObserveLabelIndexChange.isSet == false)

    // 4. Label change on an UNSELECTED torrent must not bump selectedLabelsRevision.
    let unselectedLabelDelta = makeBatchTorrentJSON(
      id: 4,
      name: "Item-4",
      hashString: "hash-4",
      rateDownload: 4_000,
      labels: ["TV", "Anime"]
    )
    transport.setDelta(torrentsJSON: "[\(unselectedLabelDelta)]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection)
    #expect(didObserveLabelIndexChange.isSet == false)
    #expect(state.selectedTorrentsLabelIndex.membership(for: "Anime") == .none)

    // 5. Label change on a SELECTED torrent MUST bump revision and update memberships
    // (single-torrent branch: changedTorrents.count == 1).
    let selectedLabelDelta = makeBatchTorrentJSON(
      id: 2,
      name: "Item-2",
      hashString: "hash-2",
      rateDownload: 2_500,
      labels: ["Movies", "Anime"]
    )
    transport.setDelta(torrentsJSON: "[\(selectedLabelDelta)]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection + 1)
    #expect(didObserveLabelIndexChange.isSet == true)
    let updatedIndex = state.selectedTorrentsLabelIndex
    #expect(updatedIndex.membership(for: "Movies") == .all)
    #expect(updatedIndex.membership(for: "4K") == .partial)
    #expect(updatedIndex.membership(for: "Anime") == .partial)

    // 6. Subset delta label change on a SELECTED torrent (2 of 6, < refreshed.count / 2).
    let didObserveSubsetLabelChange = ObservedFlag()
    withObservationTracking {
      _ = state.selectedTorrentsLabelIndex
    } onChange: {
      didObserveSubsetLabelChange.set()
    }
    let subsetLabelDelta = [
      makeBatchTorrentJSON(
        id: 3,
        name: "Item-3",
        hashString: "hash-3",
        rateDownload: 3_500,
        labels: ["Movies", "Anime"]
      ),
      makeBatchTorrentJSON(
        id: 5,
        name: "Item-5",
        hashString: "hash-5",
        rateDownload: 5_500,
        labels: ["TV"]
      ),
    ]
    transport.setDelta(torrentsJSON: "[\(subsetLabelDelta.joined(separator: ","))]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection + 2)
    #expect(didObserveSubsetLabelChange.isSet == true)
    let subsetUpdatedIndex = state.selectedTorrentsLabelIndex
    #expect(subsetUpdatedIndex.membership(for: "Movies") == .all)
    #expect(subsetUpdatedIndex.membership(for: "4K") == .partial)
    #expect(subsetUpdatedIndex.membership(for: "Anime") == .partial)

    // 7. Majority/full delta label change on a SELECTED torrent (6 of 6, >= refreshed.count / 2).
    let didObserveFullLabelChange = ObservedFlag()
    withObservationTracking {
      _ = state.selectedTorrentsLabelIndex
    } onChange: {
      didObserveFullLabelChange.set()
    }
    let fullLabelDelta: [String] = (1...6).map { idx in
      let labels: [String]
      if idx <= 3 {
        labels = ["Movies", "Anime"]
      } else if idx == 4 {
        labels = ["TV", "Anime"]
      } else {
        labels = ["TV"]
      }
      return makeBatchTorrentJSON(
        id: idx,
        name: "Item-\(idx)",
        hashString: "hash-\(idx)",
        rateDownload: Int64(idx * 600),
        labels: labels
      )
    }
    transport.setDelta(torrentsJSON: "[\(fullLabelDelta.joined(separator: ","))]", count: 6)
    await state.refresh(forceSessionFetch: false)

    #expect(state.selectedLabelsRevision == revAfterSelection + 3)
    #expect(didObserveFullLabelChange.isSet == true)
    let fullUpdatedIndex = state.selectedTorrentsLabelIndex
    #expect(fullUpdatedIndex.membership(for: "Movies") == .all)
    #expect(fullUpdatedIndex.membership(for: "Anime") == .all)
    #expect(fullUpdatedIndex.membership(for: "4K") == .none)

    // 8. Changing selectedTorrentIDs bumps revision.
    state.selectedTorrentIDs = [id1, id4]
    #expect(state.selectedLabelsRevision == revAfterSelection + 4)
    #expect(state.selectedTorrentsLabelIndex.membership(for: "TV") == .partial)

    // 9. Changing sidebar filter invalidates cached label index and revision.
    state.sidebarFilter = .label("TV")
    #expect(state.selectedLabelsRevision == revAfterSelection + 5)
    #expect(state.selectedTorrentsLabelIndex.targetCount == 1)
    #expect(state.selectedTorrentsLabelIndex.membership(for: "TV") == .all)
  }

  @Test("Single-pass BatchSelectionSummary and BatchLabelIndex scale cleanly on 10k selections")
  func largeSelectionSinglePassScale() {
    let count = 10_000
    let labelPool = (0..<60).map { "Category-\($0)" }
    let trackerPool = (0..<12).map { "tracker\($0).example.org" }

    var torrents: [Torrent] = []
    torrents.reserveCapacity(count)
    for idx in 0..<count {
      var labels: [String] = []
      labels.reserveCapacity(6)
      labels.append("Common")
      for offset in 0..<5 {
        labels.append(labelPool[(idx + offset * 7) % labelPool.count])
      }
      torrents.append(
        makeBatchTorrent(
          id: idx + 1,
          name: "Torrent-\(idx)",
          hashString: "bulk-\(idx)",
          status: idx % 3 == 0 ? .seed : (idx % 3 == 1 ? .download : .stopped),
          totalSize: 1_000,
          sizeWhenDone: 1_000,
          leftUntilDone: idx % 3 == 0 ? 0 : 250,
          percentDone: idx % 3 == 0 ? 1.0 : 0.75,
          rateDownload: Int64(idx % 500),
          rateUpload: Int64(idx % 200),
          error: idx % 100 == 0 ? 2 : 0,
          errorString: idx % 100 == 0 ? "Err" : "",
          trackerHost: trackerPool[idx % trackerPool.count],
          labels: labels,
          bandwidthPriority: idx % 2 == 0 ? .normal : .high
        )
      )
    }

    var protectedEvaluations = 0
    let clock = ContinuousClock()
    let elapsed = clock.measure {
      let summary = BatchSelectionSummary(torrents: torrents) { _ in
        protectedEvaluations += 1
        return false
      }
      #expect(summary.selectedCount == count)
      #expect(summary.trackerEntries.count == trackerPool.count)
      #expect(summary.labelIndex.sortedLabels.count == labelPool.count + 1)
      #expect(summary.labelIndex.membership(for: "Common") == .all)
      #expect(summary.labelIndex.membership(for: "Category-0") == .partial)
      #expect(summary.labelIndex.membership(for: "Missing") == .none)
      #expect(summary.errorCount == count / 100)
      #expect(summary.priorityMembership(for: .normal) == .partial)
      #expect(summary.priorityMembership(for: .high) == .partial)
      #expect(summary.priorityMembership(for: .low) == .none)
    }

    #expect(protectedEvaluations == count)
    #expect(elapsed < .seconds(10))
  }
}
