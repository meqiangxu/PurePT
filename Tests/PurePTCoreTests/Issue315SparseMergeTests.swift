import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #315 Sparse In-Place Merge & Copy Tracking Tests")
struct Issue315SparseMergeTests {
  private static func makeHash(_ seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeTorrent(
    id: TorrentID,
    transmissionID: Int?,
    name: String,
    rateUpload: Int64 = 0,
    uploadedEver: Int64 = 1_572_864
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
      labels: ["pt"],
      secondsSeeding: 60
    )
  }

  private static func makeLibrary(count: Int) -> [Torrent] {
    (1...count).map { index in
      makeTorrent(
        id: TorrentID(makeHash(index)),
        transmissionID: index,
        name: "Torrent \(index)"
      )
    }
  }

  private static func baseAddress(of array: [Torrent]) -> UnsafeRawPointer? {
    array.withUnsafeBufferPointer { buffer in
      guard buffer.count > 0 else { return nil }
      return UnsafeRawPointer(buffer.baseAddress)
    }
  }

  @Test("mergeWithDiffInPlace mutates uniquely owned buffer with zero copy")
  func inPlaceSparseUpdateAvoidsCopyWhenUniquelyOwned() {
    var current = Self.makeLibrary(count: 256)
    let baseBefore = Self.baseAddress(of: current)
    var index: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: current)
    let target = current[128]
    let updatedTarget = Self.makeTorrent(
      id: target.id,
      transmissionID: target.transmissionID,
      name: target.name,
      rateUpload: 2_500,
      uploadedEver: target.uploadedEver + 2_500
    )

    let (result, metrics) = TorrentDeltaMerger.mergeWithDiffInPlaceRecordingMetrics(
      current: &current,
      updated: [updatedTarget],
      removedIDs: [],
      identityIndex: &index
    )

    let baseAfter = Self.baseAddress(of: current)
    #expect(result.didChange == true)
    #expect(result.changedTorrents == [updatedTarget])
    #expect(result.actuallyRemovedIDs.isEmpty)
    #expect(result.hasIdentityMismatch == false)
    #expect(current[128].rateUpload == 2_500)
    #expect(baseBefore == baseAfter)
    #expect(metrics.usedSparseUpdateFastPath == true)
    #expect(metrics.allocatedLibraryBuffers == false)
    #expect(metrics.copiedLibraryBuffer == false)
    #expect(index?.matches(current) == true)
  }

  @Test("No-op delta keeps copiedLibraryBuffer false and stays on fast path")
  func noOpDeltaAvoidsCopy() {
    var current = Self.makeLibrary(count: 128)
    let baseBefore = Self.baseAddress(of: current)
    var index: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: current)
    let unchanged = current[64]

    let (result, metrics) = TorrentDeltaMerger.mergeWithDiffInPlaceRecordingMetrics(
      current: &current,
      updated: [unchanged],
      removedIDs: [],
      identityIndex: &index
    )

    #expect(result.didChange == false)
    #expect(result.changedTorrents.isEmpty)
    #expect(metrics.usedNoOpFastPath == true)
    #expect(metrics.copiedLibraryBuffer == false)
    #expect(Self.baseAddress(of: current) == baseBefore)
  }

  @Test("Externally retained snapshot triggers copy-on-write safely and reports copy metric")
  func retainedSnapshotCopiesSafely() {
    var current = Self.makeLibrary(count: 64)
    let retainedCopy = current
    var index: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: current)
    let updatedTarget = Self.makeTorrent(
      id: current[10].id,
      transmissionID: current[10].transmissionID,
      name: current[10].name,
      rateUpload: 4_096
    )

    let (result, metrics) = TorrentDeltaMerger.mergeWithDiffInPlaceRecordingMetrics(
      current: &current,
      updated: [updatedTarget],
      removedIDs: [],
      identityIndex: &index
    )

    #expect(result.didChange == true)
    #expect(metrics.usedSparseUpdateFastPath == true)
    #expect(metrics.copiedLibraryBuffer == true)
    #expect(current[10].rateUpload == 4_096)
    #expect(retainedCopy[10].rateUpload == 0)
    #expect(index?.matches(current) == true)
  }

  @Test("Immutable mergeWithDiff records actual CoW copy on changed sparse merge")
  func immutableMergeTracksCopyMetric() {
    let current = Self.makeLibrary(count: 64)
    let index = TorrentDeltaIdentityIndex(torrents: current)
    let updatedTarget = Self.makeTorrent(
      id: current[5].id,
      transmissionID: current[5].transmissionID,
      name: current[5].name,
      rateUpload: 9_999
    )

    let (_, changedMetrics) = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: current,
      updated: [updatedTarget],
      removedIDs: [],
      identityIndex: index
    )
    #expect(changedMetrics.usedSparseUpdateFastPath == true)
    #expect(changedMetrics.copiedLibraryBuffer == true)

    let (_, noopMetrics) = TorrentDeltaMerger.mergeWithDiffRecordingMetrics(
      current: current,
      updated: [current[5]],
      removedIDs: [],
      identityIndex: index
    )
    #expect(noopMetrics.usedNoOpFastPath == true)
    #expect(noopMetrics.copiedLibraryBuffer == false)
  }

  @Test("trySparseInPlaceUpdate returns nil without mutating on ambiguous or structural deltas")
  func trySparseInPlaceUpdateFailsClosed() {
    let id1 = TorrentID(Self.makeHash(1))
    let id2 = TorrentID(Self.makeHash(2))
    let idNew = TorrentID(Self.makeHash(3))
    let t1 = Self.makeTorrent(id: id1, transmissionID: 1, name: "One")
    let t2 = Self.makeTorrent(id: id2, transmissionID: 2, name: "Two")

    // Addition returns nil without mutation.
    var addCurrent = [t1, t2]
    var addIndex: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: addCurrent)
    let added = Self.makeTorrent(id: idNew, transmissionID: 3, name: "Three")
    #expect(
      TorrentDeltaMerger.trySparseInPlaceUpdate(
        current: &addCurrent,
        updated: [added],
        removedIDs: [],
        identityIndex: &addIndex
      ) == nil
    )
    #expect(addCurrent == [t1, t2])
    #expect(addIndex?.matches(addCurrent) == true)

    // Removal returns nil without mutation.
    var remCurrent = [t1, t2]
    var remIndex: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: remCurrent)
    #expect(
      TorrentDeltaMerger.trySparseInPlaceUpdate(
        current: &remCurrent,
        updated: [],
        removedIDs: [id1],
        identityIndex: &remIndex
      ) == nil
    )
    #expect(remCurrent == [t1, t2])

    // Duplicate/ambiguous index returns nil without mutation.
    let dup = Self.makeTorrent(id: id1, transmissionID: 99, name: "One Dup")
    var dupCurrent = [t1, dup]
    var dupIndex: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: dupCurrent)
    #expect(dupIndex?.isUnambiguous == false)
    let updatedDup = Self.makeTorrent(id: id1, transmissionID: 1, name: "One", rateUpload: 500)
    #expect(
      TorrentDeltaMerger.trySparseInPlaceUpdate(
        current: &dupCurrent,
        updated: [updatedDup],
        removedIDs: [],
        identityIndex: &dupIndex
      ) == nil
    )
    #expect(dupCurrent[0].rateUpload == 0)

    // Transmission ID mismatch returns nil without mutation.
    var mismatchCurrent = [t1, t2]
    var mismatchIndex: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(
      torrents: mismatchCurrent
    )
    let txChanged = Self.makeTorrent(id: id1, transmissionID: 42, name: "One", rateUpload: 500)
    #expect(
      TorrentDeltaMerger.trySparseInPlaceUpdate(
        current: &mismatchCurrent,
        updated: [txChanged],
        removedIDs: [],
        identityIndex: &mismatchIndex
      ) == nil
    )
    #expect(mismatchCurrent[0].transmissionID == 1)
  }

  @Test("trySparseInPlaceUpdate covers zero-copy success, no-op, and retained CoW paths")
  func trySparseInPlaceUpdateSuccessNoOpAndRetainedCoW() {
    // 1. Uniquely owned sparse update mutates in place with identical base address.
    var current = Self.makeLibrary(count: 128)
    let baseBefore = Self.baseAddress(of: current)
    var index: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: current)
    let updated = Self.makeTorrent(
      id: current[42].id,
      transmissionID: current[42].transmissionID,
      name: current[42].name,
      rateUpload: 7_777
    )
    let result = TorrentDeltaMerger.trySparseInPlaceUpdate(
      current: &current,
      updated: [updated],
      removedIDs: [],
      identityIndex: &index
    )
    #expect(result?.didChange == true)
    #expect(result?.changedTorrents == [updated])
    #expect(Self.baseAddress(of: current) == baseBefore)
    #expect(current[42].rateUpload == 7_777)
    #expect(index?.matches(current) == true)

    // 2. No-op delta leaves base address unchanged and reports didChange == false.
    let noopResult = TorrentDeltaMerger.trySparseInPlaceUpdate(
      current: &current,
      updated: [current[42]],
      removedIDs: [],
      identityIndex: &index
    )
    #expect(noopResult?.didChange == false)
    #expect(noopResult?.changedTorrents.isEmpty == true)
    #expect(Self.baseAddress(of: current) == baseBefore)

    // 3. Externally retained snapshot copies on write without mutating the retained copy.
    let retainedSnapshot = current
    let promoted = Self.makeTorrent(
      id: current[10].id,
      transmissionID: current[10].transmissionID,
      name: current[10].name,
      rateUpload: 9_001
    )
    let cowResult = TorrentDeltaMerger.trySparseInPlaceUpdate(
      current: &current,
      updated: [promoted],
      removedIDs: [],
      identityIndex: &index
    )
    #expect(cowResult?.didChange == true)
    #expect(Self.baseAddress(of: current) != Self.baseAddress(of: retainedSnapshot))
    #expect(current[10].rateUpload == 9_001)
    #expect(retainedSnapshot[10].rateUpload == 0)
    #expect(index?.matches(current) == true)
  }

  @Test("planSparseInPlaceUpdate validates read-only and apply fails closed on stale snapshot")
  func planAndApplySparseInPlaceUpdate() {
    var current = Self.makeLibrary(count: 64)
    let baseBefore = Self.baseAddress(of: current)
    var index: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: current)
    let updated = Self.makeTorrent(
      id: current[20].id,
      transmissionID: current[20].transmissionID,
      name: current[20].name,
      rateUpload: 3_500
    )

    let plan = TorrentDeltaMerger.planSparseInPlaceUpdate(
      current: current,
      updated: [updated],
      removedIDs: [],
      identityIndex: index
    )
    #expect(plan?.didChange == true)
    #expect(plan?.changedTorrents == [updated])
    // Planning must never mutate `current`.
    #expect(current[20].rateUpload == 0)
    #expect(Self.baseAddress(of: current) == baseBefore)

    if let plan {
      let applied = TorrentDeltaMerger.applySparseInPlaceUpdate(
        current: &current,
        plan: plan,
        identityIndex: &index
      )
      #expect(applied?.didChange == true)
      #expect(current[20].rateUpload == 3_500)
      #expect(Self.baseAddress(of: current) == baseBefore)
      #expect(index?.matches(current) == true)

      // Applying the same plan after snapshot changed must fail closed without mutation.
      var stale = Self.makeLibrary(count: 64)
      var staleIndex: TorrentDeltaIdentityIndex? = TorrentDeltaIdentityIndex(torrents: stale)
      let staleResult = TorrentDeltaMerger.applySparseInPlaceUpdate(
        current: &stale,
        plan: plan,
        identityIndex: &staleIndex
      )
      #expect(staleResult == nil)
      #expect(stale[20].rateUpload == 0)
    }
  }
}
