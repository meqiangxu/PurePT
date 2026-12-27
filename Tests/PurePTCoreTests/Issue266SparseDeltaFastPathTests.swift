import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #266 Sparse In-Place Delta Fast Path Tests")
struct Issue266SparseDeltaFastPathTests {
  private static func makeHash(_ seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeTorrent(
    id: TorrentID,
    transmissionID: Int?,
    name: String,
    rateUpload: Int64 = 0,
    uploadedEver: Int64 = 1_572_864,
    secondsSeeding: Int64 = 60
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: transmissionID,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_048_576,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: rateUpload,
      uploadRatio: 1.5,
      uploadedEver: uploadedEver,
      downloadedEver: 1_048_576,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      labels: ["pt", "hd"],
      secondsSeeding: secondsSeeding
    )
  }

  private static func makeLibrary(count: Int, transmissionIDs: Bool = true) -> [Torrent] {
    (1...count).map { index in
      makeTorrent(
        id: TorrentID(makeHash(index)),
        transmissionID: transmissionIDs ? index : nil,
        name: "Torrent \(index)"
      )
    }
  }

  @Test("Sparse fast path preserves exact baseline parity across ordering and edge cases")
  func sparseFastPathParityAndFallbacks() {
    let id1 = TorrentID(Self.makeHash(1))
    let id2 = TorrentID(Self.makeHash(2))
    let id3 = TorrentID(Self.makeHash(3))
    let idNew = TorrentID(Self.makeHash(99))
    let idUnknown = TorrentID(Self.makeHash(999))

    let t1 = Self.makeTorrent(id: id1, transmissionID: 1, name: "Alpha")
    let t2 = Self.makeTorrent(id: id2, transmissionID: 2, name: "Beta")
    let t3 = Self.makeTorrent(id: id3, transmissionID: 3, name: "Gamma")
    let current = [t1, t2, t3]
    let index = TorrentDeltaIdentityIndex(torrents: current)

    let t1Fast = Self.makeTorrent(id: id1, transmissionID: 1, name: "Alpha", rateUpload: 1_024)
    let t3Fast = Self.makeTorrent(id: id3, transmissionID: 3, name: "Gamma", rateUpload: 4_096)
    let t2TxChanged = Self.makeTorrent(id: id2, transmissionID: 77, name: "Beta", rateUpload: 2_048)
    let t1Swapped = Self.makeTorrent(id: id1, transmissionID: 2, name: "Alpha")
    let t2Swapped = Self.makeTorrent(id: id2, transmissionID: 1, name: "Beta")
    let tNew = Self.makeTorrent(id: idNew, transmissionID: 4, name: "Delta")
    let t1Readded = Self.makeTorrent(id: id1, transmissionID: 10, name: "Alpha Readded")

    // Out-of-order multi-row sparse update must emit changedTorrents in ascending current order.
    let outOfOrderRun = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: current,
      updated: [t3Fast, t1Fast],
      removedIDs: [],
      identityIndex: index
    )
    let outOfOrderBase = TorrentDeltaMerger.mergeWithDiff(
      current: current,
      updated: [t3Fast, t1Fast],
      removedIDs: []
    )
    #expect(outOfOrderRun.result == outOfOrderBase)
    #expect(outOfOrderRun.result.changedTorrents == [t1Fast, t3Fast])
    #expect(outOfOrderRun.metrics.usedSparseUpdateFastPath)
    #expect(!outOfOrderRun.metrics.allocatedLibraryBuffers)
    #expect(outOfOrderRun.metrics.libraryRowsVisited == 0)
    #expect(
      outOfOrderRun.result.reboundIdentityIndex?.matches(outOfOrderRun.result.torrents) == true)
    #expect(outOfOrderRun.result.reboundIdentityIndex?.matches(current) == false)

    // Unknown removal alongside an active update stays on the sparse fast path.
    let unknownRemovalRun = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: current,
      updated: [t3Fast],
      removedIDs: [idUnknown],
      identityIndex: index
    )
    let unknownRemovalBase = TorrentDeltaMerger.mergeWithDiff(
      current: current,
      updated: [t3Fast],
      removedIDs: [idUnknown]
    )
    #expect(unknownRemovalRun.result == unknownRemovalBase)
    #expect(unknownRemovalRun.metrics.usedSparseUpdateFastPath)
    #expect(unknownRemovalRun.metrics.removedIDsChecked == 1)
    #expect(unknownRemovalRun.metrics.updatedRowsChecked == 1)
    #expect(unknownRemovalRun.metrics.libraryRowsVisited == 0)

    // Cases that must fail closed to the general merge path while matching baseline identically.
    let fallbackCases: [(String, [Torrent], [TorrentID])] = [
      ("duplicate updated last identical", [t3Fast, t3], []),
      ("duplicate updated last modified", [t3, t3Fast], []),
      ("duplicate updated both identical", [t3, t3], []),
      ("unknown add alongside modified", [t3Fast, tNew], []),
      ("existing removal alongside modified", [t3Fast], [id2]),
      ("same-tick remove and re-add", [t1Readded], [id1]),
      ("transmissionID reassignment", [t2TxChanged], []),
      ("transmissionID swap", [t1Swapped, t2Swapped], []),
    ]
    for (label, updated, removedIDs) in fallbackCases {
      let base = TorrentDeltaMerger.mergeWithDiff(
        current: current,
        updated: updated,
        removedIDs: removedIDs
      )
      let opt = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
        current: current,
        updated: updated,
        removedIDs: removedIDs,
        identityIndex: index
      )
      #expect(opt.result == base, "Mismatch for case: \(label)")
      #expect(!opt.metrics.usedSparseUpdateFastPath, "Expected fallback for case: \(label)")
      #expect(opt.metrics.allocatedLibraryBuffers, "Expected general path for case: \(label)")
      #expect(opt.result.reboundIdentityIndex == nil, "Expected nil rebound for case: \(label)")
    }

    // Empty delta with matching index preserves the index; nil or stale index returns nil.
    let emptyMatch = TorrentDeltaMerger.mergeWithDiff(
      current: current,
      updated: [],
      removedIDs: [],
      identityIndex: index
    )
    #expect(emptyMatch.reboundIdentityIndex?.matches(current) == true)

    let emptyNoIndex = TorrentDeltaMerger.mergeWithDiff(
      current: current,
      updated: [],
      removedIDs: [],
      identityIndex: nil
    )
    #expect(emptyNoIndex.reboundIdentityIndex == nil)

    // Transition between nil and non-nil transmissionID falls back to the general path.
    let nilRow = Self.makeTorrent(id: id2, transmissionID: nil, name: "Beta Nil")
    let currentWithNil = [t1, nilRow, t3]
    let nilIndex = TorrentDeltaIdentityIndex(torrents: currentWithNil)
    let toNonNil = Self.makeTorrent(id: id2, transmissionID: 2, name: "Beta NonNil")
    let nilToNonNilBase = TorrentDeltaMerger.mergeWithDiff(
      current: currentWithNil,
      updated: [toNonNil],
      removedIDs: []
    )
    let nilToNonNilOpt = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: currentWithNil,
      updated: [toNonNil],
      removedIDs: [],
      identityIndex: nilIndex
    )
    #expect(nilToNonNilOpt.result == nilToNonNilBase)
    #expect(!nilToNonNilOpt.metrics.usedSparseUpdateFastPath)

    let toNil = Self.makeTorrent(id: id2, transmissionID: nil, name: "Beta Cleared")
    let nonNilToNilBase = TorrentDeltaMerger.mergeWithDiff(
      current: current,
      updated: [toNil],
      removedIDs: []
    )
    let nonNilToNilOpt = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: current,
      updated: [toNil],
      removedIDs: [],
      identityIndex: index
    )
    #expect(nonNilToNilOpt.result == nonNilToNilBase)
    #expect(!nonNilToNilOpt.metrics.usedSparseUpdateFastPath)

    // All-nil transmissionID snapshot (qBittorrent) skips [Int: TorrentID] allocation on fallback.
    let qbitCurrent = Self.makeLibrary(count: 1_000, transmissionIDs: false)
    let qbitIndex = TorrentDeltaIdentityIndex(torrents: qbitCurrent)
    let qbitAdded = Self.makeTorrent(
      id: TorrentID(Self.makeHash(1_001)),
      transmissionID: nil,
      name: "Torrent 1001"
    )
    let qbitFallback = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: qbitCurrent,
      updated: [qbitAdded],
      removedIDs: [],
      identityIndex: qbitIndex
    )
    #expect(qbitFallback.result.didChange)
    #expect(qbitFallback.metrics.allocatedLibraryBuffers)
    #expect(!qbitFallback.metrics.allocatedTransmissionIDMap)

    // Transmission snapshot allocates [Int: TorrentID] on fallback for collision detection.
    let txCurrent = Self.makeLibrary(count: 1_000, transmissionIDs: true)
    let txIndex = TorrentDeltaIdentityIndex(torrents: txCurrent)
    let txAdded = Self.makeTorrent(
      id: TorrentID(Self.makeHash(1_001)),
      transmissionID: 1_001,
      name: "Torrent 1001"
    )
    let txFallback = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: txCurrent,
      updated: [txAdded],
      removedIDs: [],
      identityIndex: txIndex
    )
    #expect(txFallback.result.didChange)
    #expect(txFallback.metrics.allocatedLibraryBuffers)
    #expect(txFallback.metrics.allocatedTransmissionIDMap)
  }

  @Test("Sparse active delta performs constant O(|delta|) work at 1k and 10k rows")
  func sparseActiveDeltaConstantOperationCounts() {
    let lib1k = Self.makeLibrary(count: 1_000)
    let lib10k = Self.makeLibrary(count: 10_000)
    let index1k = TorrentDeltaIdentityIndex(torrents: lib1k)
    let index10k = TorrentDeltaIdentityIndex(torrents: lib10k)

    guard let last1k = lib1k.last, let last10k = lib10k.last else {
      Issue.record("Expected non-empty libraries")
      return
    }

    let updated1k = Self.makeTorrent(
      id: last1k.id,
      transmissionID: last1k.transmissionID,
      name: last1k.name,
      rateUpload: 65_536,
      uploadedEver: last1k.uploadedEver + 65_536,
      secondsSeeding: last1k.secondsSeeding + 2
    )
    let updated10k = Self.makeTorrent(
      id: last10k.id,
      transmissionID: last10k.transmissionID,
      name: last10k.name,
      rateUpload: 65_536,
      uploadedEver: last10k.uploadedEver + 65_536,
      secondsSeeding: last10k.secondsSeeding + 2
    )

    let base1k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib1k,
      updated: [updated1k],
      removedIDs: []
    )
    let opt1k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib1k,
      updated: [updated1k],
      removedIDs: [],
      identityIndex: index1k
    )

    let base10k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib10k,
      updated: [updated10k],
      removedIDs: []
    )
    let opt10k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib10k,
      updated: [updated10k],
      removedIDs: [],
      identityIndex: index10k
    )

    // Exact semantic parity with the general path.
    #expect(opt1k.result == base1k.result)
    #expect(opt10k.result == base10k.result)
    #expect(opt1k.result.didChange)
    #expect(opt10k.result.didChange)
    #expect(opt1k.result.changedTorrents == [updated1k])
    #expect(opt10k.result.changedTorrents == [updated10k])

    // Baseline scales linearly with library size.
    #expect(base1k.metrics.libraryRowsVisited == 1_000)
    #expect(base10k.metrics.libraryRowsVisited == 10_000)
    #expect(base10k.metrics.libraryRowsVisited == 10 * base1k.metrics.libraryRowsVisited)

    // Sparse active fast path performs constant O(|delta|) work at both 1k and 10k.
    #expect(opt1k.metrics.usedSparseUpdateFastPath)
    #expect(!opt1k.metrics.usedNoOpFastPath)
    #expect(!opt1k.metrics.allocatedLibraryBuffers)
    #expect(!opt1k.metrics.allocatedTransmissionIDMap)
    #expect(opt1k.metrics.libraryRowsVisited == 0)
    #expect(opt1k.metrics.updatedRowsChecked == 1)
    #expect(opt1k.metrics.removedIDsChecked == 0)
    #expect(opt1k.metrics.equalityComparisons == 1)
    #expect(opt10k.metrics == opt1k.metrics)

    // Chained sparse active delta reuses the returned rebound index without rebuilding.
    guard let rebound10k = opt10k.result.reboundIdentityIndex else {
      Issue.record("Expected reboundIdentityIndex from sparse fast path")
      return
    }
    #expect(rebound10k.matches(opt10k.result.torrents))
    #expect(!rebound10k.matches(lib10k))

    let updated10kTick2 = Self.makeTorrent(
      id: last10k.id,
      transmissionID: last10k.transmissionID,
      name: last10k.name,
      rateUpload: 131_072,
      uploadedEver: last10k.uploadedEver + 196_608,
      secondsSeeding: last10k.secondsSeeding + 4
    )
    let tick2Opt = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: opt10k.result.torrents,
      updated: [updated10kTick2],
      removedIDs: [],
      identityIndex: rebound10k
    )
    let tick2Base = TorrentDeltaMerger.mergeWithDiff(
      current: opt10k.result.torrents,
      updated: [updated10kTick2],
      removedIDs: []
    )
    #expect(tick2Opt.result == tick2Base)
    #expect(tick2Opt.metrics == opt10k.metrics)
    #expect(tick2Opt.result.reboundIdentityIndex?.matches(tick2Opt.result.torrents) == true)

    // qBittorrent (all-nil transmissionID) 10k sparse active update matches constant metrics.
    let qbit10k = Self.makeLibrary(count: 10_000, transmissionIDs: false)
    let qbitIndex10k = TorrentDeltaIdentityIndex(torrents: qbit10k)
    guard let qbitLast = qbit10k.last else {
      Issue.record("Expected non-empty qBittorrent library")
      return
    }
    let qbitUpdated = Self.makeTorrent(
      id: qbitLast.id,
      transmissionID: nil,
      name: qbitLast.name,
      rateUpload: 32_768
    )
    let qbitOpt = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: qbit10k,
      updated: [qbitUpdated],
      removedIDs: [],
      identityIndex: qbitIndex10k
    )
    let qbitBase = TorrentDeltaMerger.mergeWithDiff(
      current: qbit10k,
      updated: [qbitUpdated],
      removedIDs: []
    )
    #expect(qbitOpt.result == qbitBase)
    #expect(qbitOpt.metrics == opt10k.metrics)
    #expect(qbitOpt.result.reboundIdentityIndex?.matches(qbitOpt.result.torrents) == true)
  }
}
