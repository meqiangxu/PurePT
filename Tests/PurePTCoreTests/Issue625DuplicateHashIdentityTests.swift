import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #625 duplicate hash row identities and selection")
struct Issue625DuplicateHashIdentityTests {
  private actor StubDuplicateBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private var profileValue: ServerProfile
    private var torrents: [Torrent]

    init(profile: ServerProfile, torrents: [Torrent]) {
      self.engineKind = profile.engine
      self.profileValue = profile
      self.torrents = torrents
    }

    var currentProfile: ServerProfile { profileValue }
    var currentProfileEpoch: UInt64 { 1 }
    var sessionSyncState: BackendSessionSyncState {
      BackendSessionSyncState(
        sessionID: "session-\(profileValue.id.uuidString)",
        rotationCount: 0
      )
    }

    func updateProfile(_ newProfile: ServerProfile) { profileValue = newProfile }
    func clearSession() {}
    func setTorrents(_ next: [Torrent]) { torrents = next }

    func getSession() async throws -> SessionConfig {
      try await getSession(timeout: 10)
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    }

    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}

    func getSessionStats() async throws -> SessionStats {
      try await getSessionStats(timeout: 10)
    }

    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
      SessionStats(
        activeTorrentCount: torrents.filter(\.isActive).count,
        downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
        pausedTorrentCount: torrents.filter { $0.status.isPaused }.count,
        torrentCount: torrents.count,
        uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
      )
    }

    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      torrents.map(FleetTorrentSummary.init(torrent:))
    }

    func portTest() async throws -> Bool { true }

    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 10_000_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      if let ids {
        let idSet = Set(ids)
        return torrents.filter { idSet.contains($0.id) }
      }
      return torrents
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(
        torrents: torrents,
        removedIDs: [],
        sessionStats: try await getSessionStats()
      )
    }

    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      try await getRecentlyActiveTorrents()
    }

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("0000000000000000000000000000000000000001"),
        transmissionID: 1,
        name: "Stub",
        hashString: "0000000000000000000000000000000000000001",
        isDuplicate: false
      )
    }

    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      try await addTorrent(
        metainfoBase64: "",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        filesUnwanted: [],
        canSubmit: canSubmit
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {}
    func stopTorrents(ids: [TorrentID]?) async throws {}
    func verifyTorrents(ids: [TorrentID]) async throws {}
    func reannounceTorrents(ids: [TorrentID]) async throws {}
    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
    func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
    func setFilesPriority(
      torrentID: TorrentID,
      fileIndices: [Int],
      priority: TorrentFilePriority
    ) async throws {}
    func setTorrentSeedingLimits(
      ids: [TorrentID],
      update: TorrentSeedingLimitsUpdate
    ) async throws {}
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
    func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
    func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
    func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
    func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
    func updateTorrentTrackers(
      ids: [TorrentID],
      trackerList: String?,
      fallbackUpdate: TorrentTrackerUpdate,
      preferTrackerList: Bool
    ) async throws {}
  }

  private static func makeProfile(name: String, host: String) -> ServerProfile {
    ServerProfile(name: name, host: host, engine: .transmission)
  }

  private static func makeHash(prefix: UInt8, index: Int) -> String {
    String(format: "%02x%038x", prefix, index)
  }

  private static func makeTorrent(
    hash: String,
    transmissionID: Int?,
    name: String,
    status: TorrentStatus = .download,
    labels: [String] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      transmissionID: transmissionID,
      name: name,
      status: status,
      percentDone: 0.5,
      totalSize: 1_024,
      leftUntilDone: 512,
      rateDownload: status == .download ? 100 : 0,
      rateUpload: 0,
      uploadRatio: 0.5,
      uploadedEver: 512,
      downloadedEver: 512,
      eta: 10,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      labels: labels
    )
  }

  @MainActor
  private static func makeCoordinator(
    profiles: [ServerProfile],
    backends: [UUID: StubDuplicateBackend]
  ) -> MobileFleetTransferCoordinator {
    let fallback = StubDuplicateBackend(
      profile: ServerProfile(name: "Fallback", host: "127.0.0.1"),
      torrents: []
    )
    return MobileFleetTransferCoordinator(
      backendFactory: { profile, _ in
        backends[profile.id] ?? fallback
      }
    )
  }

  @Test("Same-server duplicate hashes receive distinct row IDs and safe selection toggling")
  @MainActor
  func testDuplicateHashRowIDsAndSelectionToggling() async throws {
    let profileA = Self.makeProfile(name: "Server A", host: "10.0.6.1")
    let profileB = Self.makeProfile(name: "Server B", host: "10.0.6.2")
    let dupHashA = Self.makeHash(prefix: 0xa1, index: 1)
    let dupHashB = Self.makeHash(prefix: 0xb1, index: 1)

    let torrentsA = [
      Self.makeTorrent(
        hash: dupHashA,
        transmissionID: 101,
        name: "Archive Pair",
        status: .download,
        labels: ["Primary"]
      ),
      Self.makeTorrent(
        hash: dupHashA,
        transmissionID: 102,
        name: "Archive Pair",
        status: .stopped,
        labels: ["Mirror"]
      ),
      Self.makeTorrent(
        hash: Self.makeHash(prefix: 0xa2, index: 2),
        transmissionID: 103,
        name: "Unique Task A"
      ),
    ]
    let torrentsB = [
      Self.makeTorrent(hash: dupHashB, transmissionID: 201, name: "Backup Pair"),
      Self.makeTorrent(hash: dupHashB, transmissionID: 202, name: "Backup Pair"),
      Self.makeTorrent(
        hash: Self.makeHash(prefix: 0xb2, index: 2),
        transmissionID: 203,
        name: "Unique Task B"
      ),
    ]

    let coordinator = Self.makeCoordinator(
      profiles: [profileA, profileB],
      backends: [
        profileA.id: StubDuplicateBackend(profile: profileA, torrents: torrentsA),
        profileB.id: StubDuplicateBackend(profile: profileB, torrents: torrentsB),
      ]
    )
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: false),
        SavedServerState(profile: profileB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 6)
    #expect(Set(coordinator.visibleRows.map(\.id)).count == 6)

    let dupA1 = try #require(
      coordinator.visibleRows.first {
        $0.serverID == profileA.id && $0.summary.transmissionID == 101
      }
    )
    let dupA2 = try #require(
      coordinator.visibleRows.first {
        $0.serverID == profileA.id && $0.summary.transmissionID == 102
      }
    )
    let uniqueA = try #require(
      coordinator.visibleRows.first {
        $0.serverID == profileA.id && $0.summary.transmissionID == 103
      }
    )
    #expect(dupA1.scopedID == dupA2.scopedID)
    #expect(dupA1.id != dupA2.id)
    #expect(dupA1.id.hasSuffix("::tx:101"))
    #expect(dupA2.id.hasSuffix("::tx:102"))
    #expect(dupA1.isIdentityAmbiguous)
    #expect(dupA2.isIdentityAmbiguous)
    #expect(!uniqueA.isIdentityAmbiguous)
    #expect(uniqueA.id == uniqueA.scopedID.id)

    // Filter to a single server: row IDs remain distinct.
    coordinator.setServerFilter(profileA.id)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 3)
    #expect(Set(coordinator.visibleRows.map(\.id)).count == 3)

    // Single-row selection selects only the clicked duplicate sibling.
    var selection = CombinedTransferSelection()
    selection.toggle(dupA1)
    #expect(selection.count == 1)
    #expect(selection.contains(dupA1))
    #expect(!selection.contains(dupA2))
    #expect(!selection.isAllSelected(in: coordinator.visibleRows))
    #expect(selection.ambiguousSelectedCount(in: coordinator.visibleRows) == 1)
    #expect(selection.actionEligibleRows(in: coordinator.visibleRows).isEmpty)

    // Select All reaches isAllSelected == true and toggles cleanly back to empty.
    selection.toggleSelectAll(in: coordinator.visibleRows)
    #expect(selection.count == 3)
    #expect(selection.isAllSelected(in: coordinator.visibleRows))
    #expect(selection.ambiguousSelectedCount(in: coordinator.visibleRows) == 2)
    #expect(selection.actionEligibleRows(in: coordinator.visibleRows).map(\.id) == [uniqueA.id])

    selection.toggleSelectAll(in: coordinator.visibleRows)
    #expect(selection.isEmpty)
    #expect(!selection.isAllSelected(in: coordinator.visibleRows))

    // Filtering down to one duplicate sibling preserves ambiguous identity.
    coordinator.setSearchQuery("primary")
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)
    let narrowed = try #require(coordinator.visibleRows.first)
    #expect(narrowed.summary.transmissionID == 101)
    #expect(narrowed.isIdentityAmbiguous)
    selection.toggle(narrowed)
    #expect(selection.ambiguousSelectedCount(in: coordinator.visibleRows) == 1)
    #expect(selection.actionEligibleRows(in: coordinator.visibleRows).isEmpty)
  }

  @Test("Degenerate duplicates with identical or nil transmissionIDs stay distinct")
  @MainActor
  func testDegenerateDuplicatesReceiveDistinctIDs() async throws {
    let profile = Self.makeProfile(name: "Degenerate Server", host: "10.0.6.3")
    let hash = Self.makeHash(prefix: 0xc1, index: 1)
    let torrents = [
      Self.makeTorrent(hash: hash, transmissionID: nil, name: "Nil Pair"),
      Self.makeTorrent(hash: hash, transmissionID: nil, name: "Nil Pair"),
      Self.makeTorrent(hash: hash, transmissionID: 77, name: "Same TX Pair"),
      Self.makeTorrent(hash: hash, transmissionID: 77, name: "Same TX Pair"),
    ]
    let coordinator = Self.makeCoordinator(
      profiles: [profile],
      backends: [profile.id: StubDuplicateBackend(profile: profile, torrents: torrents)]
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 4)
    #expect(Set(coordinator.visibleRows.map(\.id)).count == 4)
    #expect(coordinator.visibleRows.allSatisfy { $0.isIdentityAmbiguous })

    var selection = CombinedTransferSelection()
    selection.toggleSelectAll(in: coordinator.visibleRows)
    #expect(selection.isAllSelected(in: coordinator.visibleRows))
    #expect(selection.count == 4)
    selection.toggleSelectAll(in: coordinator.visibleRows)
    #expect(selection.isEmpty)
  }

  @Test("Unique to duplicate transition refreshes row identity and prunes stale selection")
  @MainActor
  func testUniqueToDuplicateTransitionRefreshesCacheAndPrunesSelection() async throws {
    let profile = Self.makeProfile(name: "Transition Server", host: "10.0.6.4")
    let hash = Self.makeHash(prefix: 0xd1, index: 1)
    let first = Self.makeTorrent(hash: hash, transmissionID: 301, name: "Shared Torrent")
    let second = Self.makeTorrent(hash: hash, transmissionID: 302, name: "Shared Torrent")
    let backend = StubDuplicateBackend(profile: profile, torrents: [first])
    let coordinator = Self.makeCoordinator(
      profiles: [profile],
      backends: [profile.id: backend]
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: false)],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    let initialRow = try #require(coordinator.visibleRows.first)
    #expect(!initialRow.isIdentityAmbiguous)
    #expect(initialRow.id == initialRow.scopedID.id)

    coordinator.selectTask(initialRow.scopedID)
    #expect(coordinator.selectedScopedID == initialRow.scopedID)

    var selection = CombinedTransferSelection()
    selection.toggle(initialRow)
    #expect(selection.count == 1)

    // Now the daemon reports a second entry with the same hash.
    await backend.setTorrents([first, second])
    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.visibleRows.count == 2)
    #expect(Set(coordinator.visibleRows.map(\.id)).count == 2)
    #expect(coordinator.visibleRows.allSatisfy { $0.isIdentityAmbiguous })
    #expect(coordinator.selectedScopedID == nil)

    selection.prune(to: coordinator.visibleRows)
    #expect(selection.isEmpty)
  }

  @Test("withServerHeader preserves disambiguated rowID and ambiguity flag")
  func testWithServerHeaderPreservesRowIdentity() {
    let serverID = UUID()
    let hash = Self.makeHash(prefix: 0xe1, index: 1)
    let torrent = Self.makeTorrent(hash: hash, transmissionID: 401, name: "Header Test")
    let summary = FleetTorrentSummary(torrent: torrent)
    let server = CombinedServerState(
      id: serverID,
      profileName: "Origin",
      redactedEndpoint: "http://10.0.6.5:9091",
      engine: .transmission,
      health: .healthy,
      isConnected: true,
      isStale: false,
      freshnessState: .fresh(lastUpdated: Date()),
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true
    )
    let row = CombinedTransferRowPresentation(
      summary: summary,
      server: server,
      rowID: "\(serverID.uuidString)::\(summary.id.stableIdentityKey)::tx:401",
      isIdentityAmbiguous: true
    )
    let updated = row.withServerHeader(
      serverID: serverID,
      serverName: "Renamed",
      engine: .transmission,
      serverHealth: .warning,
      isServerStale: true
    )
    #expect(updated.id == row.id)
    #expect(updated.rowID == row.rowID)
    #expect(updated.isIdentityAmbiguous)
    #expect(updated.serverName == "Renamed")
    #expect(updated.isServerStale)
  }
}
