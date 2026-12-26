import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #215 Sparse No-Op Delta Fast Path Tests")
struct Issue215DeltaNoOpFastPathTests {
  private static func makeHash(_ seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeTorrent(
    id: TorrentID,
    transmissionID: Int?,
    name: String,
    rateUpload: Int64 = 0,
    labels: [String] = ["pt", "hd"]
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
      uploadedEver: 1_572_864,
      downloadedEver: 1_048_576,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      labels: labels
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

  @Test("Identity index marks clean snapshots unambiguous and duplicate identities ambiguous")
  func identityIndexValidation() {
    let emptyIndex = TorrentDeltaIdentityIndex(torrents: [])
    #expect(emptyIndex.rowCount == 0)
    #expect(emptyIndex.isUnambiguous)
    #expect(emptyIndex.matches([]))

    let clean = Self.makeLibrary(count: 5)
    let cleanIndex = TorrentDeltaIdentityIndex(torrents: clean)
    #expect(cleanIndex.rowCount == 5)
    #expect(cleanIndex.isUnambiguous)
    #expect(cleanIndex.matches(clean))

    let nilTxIDs = Self.makeLibrary(count: 5, transmissionIDs: false)
    let nilTxIndex = TorrentDeltaIdentityIndex(torrents: nilTxIDs)
    #expect(nilTxIndex.rowCount == 5)
    #expect(nilTxIndex.isUnambiguous)
    #expect(nilTxIndex.matches(nilTxIDs))

    let dupHash = [
      Self.makeTorrent(id: TorrentID(Self.makeHash(1)), transmissionID: 1, name: "A"),
      Self.makeTorrent(id: TorrentID(Self.makeHash(1)), transmissionID: 2, name: "A-dup"),
    ]
    #expect(!TorrentDeltaIdentityIndex(torrents: dupHash).isUnambiguous)

    let dupTxID = [
      Self.makeTorrent(id: TorrentID(Self.makeHash(1)), transmissionID: 7, name: "A"),
      Self.makeTorrent(id: TorrentID(Self.makeHash(2)), transmissionID: 7, name: "B"),
    ]
    #expect(!TorrentDeltaIdentityIndex(torrents: dupTxID).isUnambiguous)
  }

  @Test("Same-count stale identity indexes fail closed to the general merge path")
  func sameCountStaleIndexFailsClosed() {
    let id1 = TorrentID(Self.makeHash(1))
    let id2 = TorrentID(Self.makeHash(2))
    let id3 = TorrentID(Self.makeHash(3))

    let t1 = Self.makeTorrent(id: id1, transmissionID: 1, name: "Alpha")
    let t2 = Self.makeTorrent(id: id2, transmissionID: 2, name: "Beta")
    let t3 = Self.makeTorrent(id: id3, transmissionID: 3, name: "Gamma")

    // Index built from [t1, t2], but current is [t1, t3] (same rowCount == 2).
    let staleRemovedIndex = TorrentDeltaIdentityIndex(torrents: [t1, t2])
    let currentReplaced = [t1, t3]
    #expect(!staleRemovedIndex.matches(currentReplaced))

    let removalRun = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: currentReplaced,
      updated: [],
      removedIDs: [id3],
      identityIndex: staleRemovedIndex
    )
    let removalBaseline = TorrentDeltaMerger.mergeWithDiff(
      current: currentReplaced,
      updated: [],
      removedIDs: [id3]
    )
    #expect(!removalRun.metrics.usedNoOpFastPath)
    #expect(removalRun.result == removalBaseline)
    #expect(removalRun.result.didChange)
    #expect(removalRun.result.actuallyRemovedIDs == [id3])

    // Index built from [t1(tx1), t2(tx2)], but current is [t1(tx1), t2(tx1)] (same rowCount == 2).
    let staleCollisionIndex = TorrentDeltaIdentityIndex(torrents: [t1, t2])
    let currentColliding = [t1, Self.makeTorrent(id: id2, transmissionID: 1, name: "Beta")]
    #expect(!staleCollisionIndex.matches(currentColliding))

    let collisionRun = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: currentColliding,
      updated: [t1],
      removedIDs: [],
      identityIndex: staleCollisionIndex
    )
    let collisionBaseline = TorrentDeltaMerger.mergeWithDiff(
      current: currentColliding,
      updated: [t1],
      removedIDs: []
    )
    #expect(!collisionRun.metrics.usedNoOpFastPath)
    #expect(collisionRun.result == collisionBaseline)
    #expect(collisionRun.result.hasIdentityMismatch)
  }

  @Test("rebindingAfterInPlaceUpdates preserves only identity-identical replacements")
  func rebindingSemantics() {
    let id1 = TorrentID(Self.makeHash(1))
    let id2 = TorrentID(Self.makeHash(2))
    let id3 = TorrentID(Self.makeHash(3))
    let t1 = Self.makeTorrent(id: id1, transmissionID: 1, name: "Alpha")
    let t2 = Self.makeTorrent(id: id2, transmissionID: 2, name: "Beta")
    let t3 = Self.makeTorrent(id: id3, transmissionID: 3, name: "Gamma")
    let previous = [t1, t2]
    let index = TorrentDeltaIdentityIndex(torrents: previous)

    // Valid in-place update (same id, same transmissionID, same rowCount, no removals).
    let t2Updated = Self.makeTorrent(id: id2, transmissionID: 2, name: "Beta", rateUpload: 512)
    let mergedInPlace = [t1, t2Updated]
    let rebound = index.rebindingAfterInPlaceUpdates(
      from: previous,
      to: mergedInPlace,
      changedTorrents: [t2Updated],
      removedIDs: []
    )
    #expect(rebound?.matches(mergedInPlace) == true)
    #expect(rebound?.matches(previous) == false)

    // Same-count 1-for-1 replacement invalidates.
    let replaced = [t1, t3]
    #expect(
      index.rebindingAfterInPlaceUpdates(
        from: previous,
        to: replaced,
        changedTorrents: [t3],
        removedIDs: [id2]
      ) == nil
    )

    // Reassignment of transmissionID invalidates.
    let t2Reassigned = Self.makeTorrent(id: id2, transmissionID: 99, name: "Beta")
    #expect(
      index.rebindingAfterInPlaceUpdates(
        from: previous,
        to: [t1, t2Reassigned],
        changedTorrents: [t2Reassigned],
        removedIDs: []
      ) == nil
    )

    // Stale previous snapshot invalidates.
    #expect(
      index.rebindingAfterInPlaceUpdates(
        from: [t1, t3],
        to: [t1, t3],
        changedTorrents: [],
        removedIDs: []
      ) == nil
    )
  }

  @Test("Incomplete change lists cannot certify changed identities")
  func rebindingRejectsUnreportedChanges() {
    let previous = Self.makeLibrary(count: 2)
    let index = TorrentDeltaIdentityIndex(torrents: previous)
    let first = previous[0]
    let added = Self.makeTorrent(id: TorrentID(Self.makeHash(3)), transmissionID: 3, name: "New")
    let collision = Self.makeTorrent(id: previous[1].id, transmissionID: 1, name: "Collision")
    let duplicate = Self.makeTorrent(id: first.id, transmissionID: 2, name: "Duplicate")

    for other in [added, collision, duplicate] {
      let current = [first, other]
      let rebound = index.rebindingAfterInPlaceUpdates(
        from: previous,
        to: current,
        changedTorrents: [],
        removedIDs: []
      )
      #expect(rebound == nil)
      let removals = other.id == added.id ? [added.id] : []
      let expected = TorrentDeltaMerger.mergeWithDiff(
        current: current, updated: [first], removedIDs: removals
      )
      let actual = TorrentDeltaMerger.mergeWithDiff(
        current: current, updated: [first], removedIDs: removals, identityIndex: rebound
      )
      #expect(actual == expected)
    }
  }

  @Test("Optimized merge matches baseline across unchanged, mixed, and ambiguous deltas")
  func matchesBaselineAcrossMixedDeltas() {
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

    let t3Updated = Self.makeTorrent(id: id3, transmissionID: 3, name: "Gamma", rateUpload: 4096)
    let t1Readded = Self.makeTorrent(id: id1, transmissionID: 10, name: "Alpha Readded")
    let t1ReaddedSameTx = Self.makeTorrent(id: id1, transmissionID: 1, name: "Alpha SameTx")
    let t2Hijacked = Self.makeTorrent(id: id2, transmissionID: 77, name: "Beta")
    let t1Swapped = Self.makeTorrent(id: id1, transmissionID: 2, name: "Alpha")
    let t2Swapped = Self.makeTorrent(id: id2, transmissionID: 1, name: "Beta")
    let tNew = Self.makeTorrent(id: idNew, transmissionID: 4, name: "Delta")
    let tNewReusingTx1 = Self.makeTorrent(id: idNew, transmissionID: 1, name: "Delta ReuseTx1")
    let tUnknown = Self.makeTorrent(id: idUnknown, transmissionID: 5, name: "Unknown")

    let cases: [(String, [Torrent], [TorrentID])] = [
      ("empty", [], []),
      ("unchanged single", [t3], []),
      ("unchanged multiple", [t3, t1], []),
      ("unknown removal only", [], [idUnknown]),
      ("unchanged + unknown removal", [t2], [idUnknown]),
      ("unknown added + removed same tick", [tUnknown], [idUnknown]),
      ("single modified", [t3Updated], []),
      ("new torrent appended", [tNew], []),
      ("numeric id reuse across distinct hashes", [tNewReusingTx1], []),
      ("transmissionID swap between existing rows", [t1Swapped, t2Swapped], []),
      ("removed existing", [], [id2]),
      ("same-tick remove and re-add new txID", [t1Readded], [id1]),
      ("same-tick remove and re-add same txID", [t1ReaddedSameTx], [id1]),
      ("numeric id reassignment mismatch", [t2Hijacked], []),
      ("duplicate updated last identical", [t3Updated, t3], []),
      ("duplicate updated last modified", [t3, t3Updated], []),
      ("duplicate updated both identical", [t3, t3], []),
      ("mixed add remove modify", [tNew, t3Updated], [id1]),
    ]

    for (label, updated, removedIDs) in cases {
      let baseline = TorrentDeltaMerger.mergeWithDiff(
        current: current,
        updated: updated,
        removedIDs: removedIDs
      )
      let optimized = TorrentDeltaMerger.mergeWithDiff(
        current: current,
        updated: updated,
        removedIDs: removedIDs,
        identityIndex: index
      )
      #expect(optimized == baseline, "Mismatch for case: \(label)")
    }

    // Transition from nil transmissionID to a colliding non-nil transmissionID.
    let nilRow = Self.makeTorrent(id: id2, transmissionID: nil, name: "Beta Nil")
    let currentWithNil = [t1, nilRow, t3]
    let nilIndex = TorrentDeltaIdentityIndex(torrents: currentWithNil)
    let collidingFromNil = Self.makeTorrent(id: id2, transmissionID: 1, name: "Beta Colliding")
    let nilBaseline = TorrentDeltaMerger.mergeWithDiff(
      current: currentWithNil,
      updated: [collidingFromNil],
      removedIDs: []
    )
    let nilOptimized = TorrentDeltaMerger.mergeWithDiff(
      current: currentWithNil,
      updated: [collidingFromNil],
      removedIDs: [],
      identityIndex: nilIndex
    )
    #expect(nilOptimized == nilBaseline)
    #expect(nilOptimized.hasIdentityMismatch)

    // All-nil transmissionID snapshot (qBittorrent): no-op fast path and mixed delta.
    let qbitCurrent = Self.makeLibrary(count: 3, transmissionIDs: false)
    let qbitIndex = TorrentDeltaIdentityIndex(torrents: qbitCurrent)
    #expect(qbitIndex.isUnambiguous)
    let qbitNoOp = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: qbitCurrent,
      updated: [qbitCurrent[2]],
      removedIDs: [],
      identityIndex: qbitIndex
    )
    #expect(qbitNoOp.metrics.usedNoOpFastPath)
    #expect(!qbitNoOp.metrics.allocatedLibraryBuffers)
    #expect(!qbitNoOp.result.didChange)
    let qbitModified = Self.makeTorrent(
      id: qbitCurrent[1].id,
      transmissionID: nil,
      name: qbitCurrent[1].name,
      rateUpload: 2048
    )
    let qbitMixedBaseline = TorrentDeltaMerger.mergeWithDiff(
      current: qbitCurrent,
      updated: [qbitModified, tNew],
      removedIDs: [qbitCurrent[0].id]
    )
    let qbitMixedOptimized = TorrentDeltaMerger.mergeWithDiff(
      current: qbitCurrent,
      updated: [qbitModified, tNew],
      removedIDs: [qbitCurrent[0].id],
      identityIndex: qbitIndex
    )
    #expect(qbitMixedOptimized == qbitMixedBaseline)

    // Ambiguous current: duplicate TorrentID.
    let dupHashCurrent = [t1, Self.makeTorrent(id: id1, transmissionID: 2, name: "Alpha Copy")]
    let dupHashIndex = TorrentDeltaIdentityIndex(torrents: dupHashCurrent)
    #expect(!dupHashIndex.isUnambiguous)
    let dupHashBaseline = TorrentDeltaMerger.mergeWithDiff(
      current: dupHashCurrent,
      updated: [t1],
      removedIDs: []
    )
    let dupHashOptimized = TorrentDeltaMerger.mergeWithDiff(
      current: dupHashCurrent,
      updated: [t1],
      removedIDs: [],
      identityIndex: dupHashIndex
    )
    #expect(dupHashOptimized == dupHashBaseline)

    // Ambiguous current: duplicate Transmission numeric ID.
    let dupTxCurrent = [t1, Self.makeTorrent(id: id2, transmissionID: 1, name: "Beta Colliding")]
    let dupTxIndex = TorrentDeltaIdentityIndex(torrents: dupTxCurrent)
    #expect(!dupTxIndex.isUnambiguous)
    let dupTxBaseline = TorrentDeltaMerger.mergeWithDiff(
      current: dupTxCurrent,
      updated: [t1],
      removedIDs: []
    )
    let dupTxOptimized = TorrentDeltaMerger.mergeWithDiff(
      current: dupTxCurrent,
      updated: [t1],
      removedIDs: [],
      identityIndex: dupTxIndex
    )
    #expect(dupTxOptimized == dupTxBaseline)
    #expect(dupTxOptimized.hasIdentityMismatch)
  }

  @Test("Optimistic overlay delta changes are detected and applied")
  func optimisticOverlayPreserved() {
    let id = TorrentID(Self.makeHash(42))
    let original = Self.makeTorrent(id: id, transmissionID: 42, name: "Overlay Target")
    let current = [original]
    let index = TorrentDeltaIdentityIndex(torrents: current)
    let overlaid = original.updatingOptimisticFields(rateUpload: 8192)

    let result = TorrentDeltaMerger.mergeWithDiff(
      current: current,
      updated: [overlaid],
      removedIDs: [],
      identityIndex: index
    )
    #expect(result.didChange)
    #expect(result.changedTorrents == [overlaid])
    #expect(!result.hasIdentityMismatch)

    // Once current already carries the overlay, an identical overlaid delta is a no-op.
    let overlaidCurrent = [overlaid]
    let overlaidIndex = TorrentDeltaIdentityIndex(torrents: overlaidCurrent)
    let noop = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: overlaidCurrent,
      updated: [overlaid],
      removedIDs: [],
      identityIndex: overlaidIndex
    )
    #expect(noop.metrics.usedNoOpFastPath)
    #expect(!noop.metrics.allocatedLibraryBuffers)
    #expect(!noop.result.didChange)
    #expect(noop.result.changedTorrents.isEmpty)
    #expect(!noop.result.hasIdentityMismatch)
  }

  @Test("No-op sparse delta performs constant O(|delta|) work at 1k and 10k rows")
  func noOpSparseDeltaConstantOperationCounts() {
    let lib1k = Self.makeLibrary(count: 1_000)
    let lib10k = Self.makeLibrary(count: 10_000)
    let index1k = TorrentDeltaIdentityIndex(torrents: lib1k)
    let index10k = TorrentDeltaIdentityIndex(torrents: lib10k)

    guard let last1k = lib1k.last, let last10k = lib10k.last else {
      Issue.record("Expected non-empty libraries")
      return
    }

    let base1k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib1k,
      updated: [last1k],
      removedIDs: []
    )
    let opt1k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib1k,
      updated: [last1k],
      removedIDs: [],
      identityIndex: index1k
    )

    let base10k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib10k,
      updated: [last10k],
      removedIDs: []
    )
    let opt10k = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: lib10k,
      updated: [last10k],
      removedIDs: [],
      identityIndex: index10k
    )

    // Results must match baseline identically.
    #expect(opt1k.result == base1k.result)
    #expect(opt10k.result == base10k.result)
    #expect(!opt1k.result.didChange)
    #expect(!opt10k.result.didChange)

    // Baseline scales linearly with library size and allocates full-library buffers.
    #expect(!base1k.metrics.usedNoOpFastPath)
    #expect(base1k.metrics.allocatedLibraryBuffers)
    #expect(base1k.metrics.libraryRowsVisited == 1_000)
    #expect(!base10k.metrics.usedNoOpFastPath)
    #expect(base10k.metrics.allocatedLibraryBuffers)
    #expect(base10k.metrics.libraryRowsVisited == 10_000)
    #expect(base10k.metrics.libraryRowsVisited == 10 * base1k.metrics.libraryRowsVisited)

    // Fast path does zero full-library traversal or buffer allocation and is identical at 1k/10k.
    #expect(opt1k.metrics.usedNoOpFastPath)
    #expect(!opt1k.metrics.allocatedLibraryBuffers)
    #expect(opt1k.metrics.libraryRowsVisited == 0)
    #expect(opt1k.metrics.updatedRowsChecked == 1)
    #expect(opt1k.metrics.removedIDsChecked == 0)
    #expect(opt1k.metrics.equalityComparisons == 1)

    #expect(opt10k.metrics == opt1k.metrics)
  }
}
