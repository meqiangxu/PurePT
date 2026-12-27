import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #273 QBittorrentBackend State Store Unit Tests")
struct Issue273QBittorrentModularizationTests {
  private static func makeSnapshot(hash: String, state: String) throws -> QBittorrentTorrentSnapshot
  {
    let data = Data(
      #"{"hash":"\#(hash)","name":"test-\#(hash.prefix(6))","state":"\#(state)"}"#.utf8
    )
    let patch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: data)
    return QBittorrentTorrentSnapshot(hash: hash, patch: patch)
  }

  private static func makeProperties(piecesNum: Int) throws -> QBittorrentTorrentProperties {
    let data = Data(#"{"pieces_num":\#(piecesNum)}"#.utf8)
    return try JSONDecoder().decode(QBittorrentTorrentProperties.self, from: data)
  }

  @Test("SessionAuthState tracks login, epoch scoping, refresh, invalidation, and reset")
  func testSessionAuthStateTransitions() async throws {
    var auth = QBittorrentBackend.SessionAuthState()
    #expect(auth.sessionCookie == nil)
    #expect(auth.authenticatedEpoch == nil)
    #expect(auth.authGeneration == 0)
    #expect(auth.sessionRotationCount == 0)
    #expect(auth.syncState == BackendSessionSyncState(sessionID: nil, rotationCount: 0))

    let initialCookie = QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "abc123")
    auth.recordLogin(cookie: initialCookie, epoch: 3)
    #expect(auth.authGeneration == 1)
    #expect(auth.activeCookie(forEpoch: 3) == initialCookie)
    #expect(auth.activeCookie(forEpoch: 4) == nil)
    #expect(auth.syncState == BackendSessionSyncState(sessionID: "abc123", rotationCount: 0))

    // Refresh rejects stale generation, mismatched epoch, or unchanged cookie.
    let rotatedCookie = QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "xyz789")
    let staleGenRefresh = auth.refreshCookieIfCurrent(
      rotatedCookie,
      previousCookie: initialCookie,
      epoch: 3,
      expectedAuthGeneration: 0
    )
    #expect(!staleGenRefresh)
    let wrongEpochRefresh = auth.refreshCookieIfCurrent(
      rotatedCookie,
      previousCookie: initialCookie,
      epoch: 4,
      expectedAuthGeneration: 1
    )
    #expect(!wrongEpochRefresh)
    let unchangedRefresh = auth.refreshCookieIfCurrent(
      initialCookie,
      previousCookie: initialCookie,
      epoch: 3,
      expectedAuthGeneration: 1
    )
    #expect(!unchangedRefresh)
    #expect(auth.authGeneration == 1)

    // Matching epoch, generation, and new cookie updates session and bumps generation.
    let validRefresh = auth.refreshCookieIfCurrent(
      rotatedCookie,
      previousCookie: initialCookie,
      epoch: 3,
      expectedAuthGeneration: 1
    )
    #expect(validRefresh)
    #expect(auth.sessionCookie == rotatedCookie)
    #expect(auth.authGeneration == 2)

    // Invalidation with rotation bump preserves authGeneration and clears cookie/epoch.
    auth.invalidateForReauth(bumpRotationCount: true)
    #expect(auth.sessionCookie == nil)
    #expect(auth.authenticatedEpoch == nil)
    #expect(auth.authGeneration == 2)
    #expect(auth.sessionRotationCount == 1)

    // Invalidation without rotation bump leaves rotation count unchanged.
    auth.recordLogin(cookie: initialCookie, epoch: 3)
    auth.invalidateForReauth(bumpRotationCount: false)
    #expect(auth.sessionCookie == nil)
    #expect(auth.authenticatedEpoch == nil)
    #expect(auth.sessionRotationCount == 1)

    // Reset bumps authGeneration, preserves rotation count, and returns the active handshake.
    let genBeforeReset = auth.authGeneration
    let handshake = QBittorrentBackend.LoginHandshake(epoch: 3)
    auth.activeLoginHandshake = handshake
    let taken = auth.reset()
    #expect(taken === handshake)
    #expect(auth.activeLoginHandshake == nil)
    #expect(auth.authGeneration == genBeforeReset &+ 1)
    #expect(auth.sessionRotationCount == 1)

    let waiter = Task {
      try await handshake.wait()
    }
    taken?.finish(with: .failure(TransmissionRPCError.profileChanged))
    do {
      try await waiter.value
      Issue.record("Expected profileChanged error from finished handshake")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }
  }

  @Test("MainDataCacheStore upsert and remove maintain pausedTorrentCount accurately")
  func testMainDataCacheStorePausedCount() throws {
    var store = QBittorrentBackend.MainDataCacheStore()
    let hashA = String(repeating: "a", count: 40)
    let hashB = String(repeating: "b", count: 40)

    store.upsertTorrent(try Self.makeSnapshot(hash: hashA, state: "downloading"))
    #expect(store.torrentsByHash.count == 1)
    #expect(store.pausedTorrentCount == 0)

    store.upsertTorrent(try Self.makeSnapshot(hash: hashA, state: "pausedDL"))
    #expect(store.pausedTorrentCount == 1)

    store.upsertTorrent(try Self.makeSnapshot(hash: hashB, state: "stoppedUP"))
    #expect(store.pausedTorrentCount == 2)

    store.upsertTorrent(try Self.makeSnapshot(hash: hashA, state: "uploading"))
    #expect(store.pausedTorrentCount == 1)

    #expect(store.removeTorrent(forHash: String(repeating: "f", count: 40)) == nil)
    #expect(store.pausedTorrentCount == 1)

    let removedB = store.removeTorrent(forHash: hashB)
    #expect(removedB?.hash == hashB)
    #expect(store.pausedTorrentCount == 0)

    store.clearTorrents()
    #expect(store.torrentsByHash.isEmpty)
    #expect(store.pausedTorrentCount == 0)
  }

  @Test("MainDataCacheStore evict(hash:) clears only target hash while keeping other state")
  func testMainDataCacheStoreEvictTargetHash() throws {
    var store = QBittorrentBackend.MainDataCacheStore()
    let target = String(repeating: "1", count: 40)
    let sibling = String(repeating: "2", count: 40)
    let scanID = UUID()
    let now = Date()

    store.upsertTorrent(try Self.makeSnapshot(hash: target, state: "pausedDL"))
    store.upsertTorrent(try Self.makeSnapshot(hash: sibling, state: "pausedUP"))
    store.pendingShareLimits[target] = QBittorrentBackend.PendingShareLimitUpdate(id: UUID())
    store.pendingShareLimits[sibling] = QBittorrentBackend.PendingShareLimitUpdate(id: UUID())
    store.trackersByHash[target] = QBittorrentBackend.CachedTrackersEntry(
      trackers: [],
      fetchedAt: now
    )
    store.trackersByHash[sibling] = QBittorrentBackend.CachedTrackersEntry(
      trackers: [],
      fetchedAt: now
    )
    store.inferredPrivateByHash[target] = true
    store.inferredPrivateByHash[sibling] = false
    store.fileIndicesByHash[target] = [0, 2]
    store.fileIndicesByHash[sibling] = [1, 3]
    store.pendingFileIndexScans[scanID] = [target, sibling]
    store.trackerErrorProbeLastAttempt[target] = now
    store.trackerErrorProbeLastAttempt[sibling] = now
    store.propertiesByHash[target] = try Self.makeProperties(piecesNum: 12)
    store.propertiesByHash[sibling] = try Self.makeProperties(piecesNum: 24)
    store.undeliveredRemovals[target] = 7

    store.evict(hash: target)

    #expect(store.torrentsByHash[target] == nil)
    #expect(store.pausedTorrentCount == 1)
    #expect(store.pendingShareLimits[target] == nil)
    #expect(store.trackersByHash[target] == nil)
    #expect(store.inferredPrivateByHash[target] == nil)
    #expect(store.fileIndicesByHash[target] == nil)
    #expect(store.pendingFileIndexScans[scanID] == [sibling])
    #expect(store.trackerErrorProbeLastAttempt[target] == nil)
    #expect(store.propertiesByHash[target] == nil)

    // Sibling entries and undeliveredRemovals remain intact.
    #expect(store.torrentsByHash[sibling] != nil)
    #expect(store.pendingShareLimits[sibling] != nil)
    #expect(store.trackersByHash[sibling] != nil)
    #expect(store.inferredPrivateByHash[sibling] == false)
    #expect(store.fileIndicesByHash[sibling] == [1, 3])
    #expect(store.trackerErrorProbeLastAttempt[sibling] == now)
    #expect(store.propertiesByHash[sibling]?.piecesNum == 24)
    #expect(store.undeliveredRemovals[target] == 7)
  }

  @Test(
    "MainDataCacheStore pruneAbsentHashes prunes metadata and scans while keeping pending edits"
  )
  func testMainDataCacheStorePruneAbsentHashes() throws {
    var store = QBittorrentBackend.MainDataCacheStore()
    let present = String(repeating: "1", count: 40)
    let absent = String(repeating: "2", count: 40)
    let mixedScanID = UUID()
    let absentOnlyScanID = UUID()
    let now = Date()
    let pendingPresentID = UUID()
    let pendingAbsentID = UUID()

    store.pendingShareLimits[present] = QBittorrentBackend.PendingShareLimitUpdate(
      id: pendingPresentID
    )
    store.pendingShareLimits[absent] = QBittorrentBackend.PendingShareLimitUpdate(
      id: pendingAbsentID
    )
    store.trackersByHash[present] = QBittorrentBackend.CachedTrackersEntry(
      trackers: [],
      fetchedAt: now
    )
    store.trackersByHash[absent] = QBittorrentBackend.CachedTrackersEntry(
      trackers: [],
      fetchedAt: now
    )
    store.inferredPrivateByHash[present] = true
    store.inferredPrivateByHash[absent] = false
    store.fileIndicesByHash[present] = [0, 2]
    store.fileIndicesByHash[absent] = [1, 3]
    store.pendingFileIndexScans[mixedScanID] = [present, absent]
    store.pendingFileIndexScans[absentOnlyScanID] = [absent]
    store.trackerErrorProbeLastAttempt[present] = now
    store.trackerErrorProbeLastAttempt[absent] = now
    store.propertiesByHash[present] = try Self.makeProperties(piecesNum: 12)
    store.propertiesByHash[absent] = try Self.makeProperties(piecesNum: 24)
    store.undeliveredRemovals[absent] = 9

    store.pruneAbsentHashes(retaining: [present])

    // Absent entries are removed from scan sets and all five metadata caches.
    #expect(store.pendingFileIndexScans[mixedScanID] == [present])
    #expect(store.pendingFileIndexScans[absentOnlyScanID] == [])
    #expect(store.trackersByHash[absent] == nil)
    #expect(store.inferredPrivateByHash[absent] == nil)
    #expect(store.fileIndicesByHash[absent] == nil)
    #expect(store.trackerErrorProbeLastAttempt[absent] == nil)
    #expect(store.propertiesByHash[absent] == nil)

    // Present entries remain intact.
    #expect(store.trackersByHash[present] != nil)
    #expect(store.inferredPrivateByHash[present] == true)
    #expect(store.fileIndicesByHash[present] == [0, 2])
    #expect(store.trackerErrorProbeLastAttempt[present] == now)
    #expect(store.propertiesByHash[present]?.piecesNum == 12)

    // pendingShareLimits and undeliveredRemovals are intentionally preserved.
    #expect(store.pendingShareLimits[present]?.id == pendingPresentID)
    #expect(store.pendingShareLimits[absent]?.id == pendingAbsentID)
    #expect(store.undeliveredRemovals[absent] == 9)

    // Empty full sync clears all scan sets and metadata caches while preserving pending edits.
    store.pruneAbsentHashes(retaining: [])

    #expect(store.pendingFileIndexScans[mixedScanID] == [])
    #expect(store.pendingFileIndexScans[absentOnlyScanID] == [])
    #expect(store.trackersByHash.isEmpty)
    #expect(store.inferredPrivateByHash.isEmpty)
    #expect(store.fileIndicesByHash.isEmpty)
    #expect(store.trackerErrorProbeLastAttempt.isEmpty)
    #expect(store.propertiesByHash.isEmpty)
    #expect(store.pendingShareLimits[present]?.id == pendingPresentID)
    #expect(store.pendingShareLimits[absent]?.id == pendingAbsentID)
    #expect(store.undeliveredRemovals[absent] == 9)
  }

  @Test("MainDataCacheStore reset() clears all caches and advances generations")
  func testMainDataCacheStoreReset() throws {
    var store = QBittorrentBackend.MainDataCacheStore()
    let hash = String(repeating: "a", count: 40)
    let previousChain = store.syncChain

    store.lastRid = 42
    store.hasCompletedFullSync = true
    store.undeliveredRemovals[hash] = 3
    store.upsertTorrent(try Self.makeSnapshot(hash: hash, state: "stoppedDL"))
    store.hasReportedShareLimitAction = true
    store.pendingShareLimits[hash] = QBittorrentBackend.PendingShareLimitUpdate(id: UUID())
    store.hasServerState = true
    store.serverState.dlInfoSpeed = 1024
    store.trackersByHash[hash] = QBittorrentBackend.CachedTrackersEntry(
      trackers: [],
      fetchedAt: Date()
    )
    store.inferredPrivateByHash[hash] = true
    store.fileIndicesByHash[hash] = [0]
    store.pendingFileIndexScans[UUID()] = [hash]
    store.trackerErrorProbeLastAttempt[hash] = Date()
    store.propertiesByHash[hash] = try Self.makeProperties(piecesNum: 8)

    store.reset()

    #expect(store.lastRid == 0)
    #expect(!store.hasCompletedFullSync)
    #expect(store.syncGeneration == 1)
    #expect(store.cacheResetGeneration == 1)
    #expect(store.syncChain !== previousChain)
    #expect(store.undeliveredRemovals.isEmpty)
    #expect(store.torrentsByHash.isEmpty)
    #expect(store.pausedTorrentCount == 0)
    #expect(!store.hasReportedShareLimitAction)
    #expect(store.pendingShareLimits.isEmpty)
    #expect(!store.hasServerState)
    #expect(store.serverState.dlInfoSpeed == 0)
    #expect(store.trackersByHash.isEmpty)
    #expect(store.inferredPrivateByHash.isEmpty)
    #expect(store.fileIndicesByHash.isEmpty)
    #expect(store.pendingFileIndexScans.isEmpty)
    #expect(store.trackerErrorProbeLastAttempt.isEmpty)
    #expect(store.propertiesByHash.isEmpty)
  }
}
