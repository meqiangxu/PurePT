import Foundation
import Testing

@testable import PurePTCore

private actor ImportMockBackend: TorrentBackend {
  struct AddCall: Sendable {
    let sourceKind: String
    let downloadDir: String?
    let paused: Bool
    let labels: [String]
    let category: String?
    let filesUnwanted: [Int]
  }

  nonisolated let engineKind: EngineKind
  private var profile: ServerProfile
  private var epoch: UInt64 = 1
  private var sessionConfig: SessionConfig
  private(set) var addCalls: [AddCall] = []
  private var addHandler: (@Sendable () async throws -> AddTorrentResult)?
  private var enforceHandler: (@Sendable () async throws -> SessionConfig)?
  private var getSessionHandler: (@Sendable () async throws -> SessionConfig)?
  private var summariesHandler: (@Sendable () async throws -> [FleetTorrentSummary])?
  private(set) var enforceCalls = 0
  private(set) var setLabelsCalls: [[String]] = []

  init(
    profile: ServerProfile,
    sessionConfig: SessionConfig = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    ),
    addHandler: (@Sendable () async throws -> AddTorrentResult)? = nil,
    enforceHandler: (@Sendable () async throws -> SessionConfig)? = nil,
    getSessionHandler: (@Sendable () async throws -> SessionConfig)? = nil,
    summariesHandler: (@Sendable () async throws -> [FleetTorrentSummary])? = nil
  ) {
    self.engineKind = profile.engine
    self.profile = profile
    self.sessionConfig = sessionConfig
    self.addHandler = addHandler
    self.enforceHandler = enforceHandler
    self.getSessionHandler = getSessionHandler
    self.summariesHandler = summariesHandler
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { epoch }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: nil, rotationCount: 0)
  }

  var profileSnapshot: BackendProfileSnapshot {
    BackendProfileSnapshot(profile: profile, epoch: epoch)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
    epoch &+= 1
  }

  func clearSession() {}

  func enforcePTSafeMode() async throws {
    try await setSession(SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false))
  }

  func getSession() async throws -> SessionConfig {
    if let getSessionHandler {
      return try await getSessionHandler()
    }
    return sessionConfig
  }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }

  func setSession(_ update: SessionUpdate) async throws {
    enforceCalls += 1
    if let enforceHandler {
      sessionConfig = try await enforceHandler()
      return
    }
    sessionConfig = SessionConfig(
      version: sessionConfig.version,
      rpcVersion: sessionConfig.rpcVersion,
      downloadDir: sessionConfig.downloadDir,
      dhtEnabled: update.dhtEnabled ?? sessionConfig.dhtEnabled,
      pexEnabled: update.pexEnabled ?? sessionConfig.pexEnabled,
      lpdEnabled: update.lpdEnabled ?? sessionConfig.lpdEnabled
    )
  }

  func getSessionStats() async throws -> SessionStats {
    SessionStats(
      activeTorrentCount: 0,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: 0,
      uploadSpeed: 0
    )
  }

  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    try await getSessionStats()
  }

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
    if let summariesHandler {
      return try await summariesHandler()
    }
    return []
  }

  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: try await getSessionStats(), summaries: [])
  }

  func portTest() async throws -> Bool { true }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    FreeSpaceResult(path: path, sizeBytes: 100_000_000_000)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] { [] }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: [], removedIDs: [])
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
    try await addTorrent(
      metainfoBase64: metainfoBase64,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      category: nil,
      autoManaged: nil,
      filesUnwanted: filesUnwanted,
      canSubmit: canSubmit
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
      filenameOrMagnet: filenameOrMagnet,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      category: nil,
      autoManaged: nil,
      canSubmit: canSubmit
    )
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    if let canSubmit, !(await canSubmit()) {
      throw CancellationError()
    }
    addCalls.append(
      AddCall(
        sourceKind: "metainfo",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        category: category,
        filesUnwanted: filesUnwanted
      )
    )
    if let addHandler {
      return try await addHandler()
    }
    let sampleHash = String(repeating: "a", count: 40)
    return AddTorrentResult(
      id: TorrentID(sampleHash),
      transmissionID: 1,
      name: "Sample Torrent",
      hashString: sampleHash,
      isDuplicate: false
    )
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    if let canSubmit, !(await canSubmit()) {
      throw CancellationError()
    }
    addCalls.append(
      AddCall(
        sourceKind: "magnet",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        category: category,
        filesUnwanted: []
      )
    )
    if let addHandler {
      return try await addHandler()
    }
    let sampleHash = String(repeating: "a", count: 40)
    return AddTorrentResult(
      id: TorrentID(sampleHash),
      transmissionID: 1,
      name: "Sample Magnet",
      hashString: sampleHash,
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
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {}
  func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws {}
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    setLabelsCalls.append(labels)
  }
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

private final class FailingBatchLogStore: BatchOperationLogStoring, @unchecked Sendable {
  let failOnIntent: Bool
  let failOnUpdate: Bool
  let failOnIntentAttempt: Int?
  let failOnUpdateAttempt: Int?
  private let lock = NSLock()
  private var intentAttempts = 0
  private var updateAttempts = 0
  private let inner = InMemoryBatchOperationLogStore()

  init(
    failOnIntent: Bool = false,
    failOnUpdate: Bool = false,
    failOnIntentAttempt: Int? = nil,
    failOnUpdateAttempt: Int? = nil
  ) {
    self.failOnIntent = failOnIntent
    self.failOnUpdate = failOnUpdate
    self.failOnIntentAttempt = failOnIntentAttempt
    self.failOnUpdateAttempt = failOnUpdateAttempt
  }

  func loadAll() -> [BatchOperationRecord] { inner.loadAll() }
  func loadRetentionPolicy() -> BatchHistoryRetentionPolicy { inner.loadRetentionPolicy() }
  func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try inner.updateRetentionPolicy(policy, now: now)
  }
  func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    let attempt = lock.withLock {
      intentAttempts += 1
      return intentAttempts
    }
    if failOnIntent || failOnIntentAttempt == attempt {
      throw BatchOperationLogError.writeFailed("disk full")
    }
    try inner.recordIntent(record, now: now)
  }
  func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    let attempt = lock.withLock {
      updateAttempts += 1
      return updateAttempts
    }
    if failOnUpdate || failOnUpdateAttempt == attempt {
      throw BatchOperationLogError.writeFailed("disk full")
    }
    try inner.updateItemStatuses(recordID: recordID, updates: updates, now: now)
  }
  func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    try inner.replaceRecord(record, now: now)
  }
  @discardableResult
  func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try inner.markRestartPendingAsUnknown(now: now)
  }
  func clearAll() throws { try inner.clearAll() }
  func clear(olderThan cutoff: Date) throws { try inner.clear(olderThan: cutoff) }
  func pruneExpired(now: Date) throws { try inner.pruneExpired(now: now) }
}

@Suite("Issue #340 Multi-Server Import Review Core")
struct Issue340MultiServerImportTests {
  private static let hashV1 = String(repeating: "a", count: 40)
  private static let hashV2 = String(repeating: "b", count: 64)

  private static func makeMetadata(
    infoHash: String = hashV1,
    hybridV2: String? = nil,
    isPrivate: Bool = true,
    trackerHosts: [String] = ["tracker.example.org"],
    files: [TorrentParsedFile] = [
      TorrentParsedFile(index: 0, pathComponents: ["movie.mkv"], length: 4_000_000_000),
      TorrentParsedFile(index: 1, pathComponents: ["sample.mkv"], length: 50_000_000),
    ]
  ) -> TorrentFileMetadata {
    let total = files.reduce(Int64(0)) { $0 + $1.length }
    return TorrentFileMetadata(
      sourceURL: nil,
      name: "Example Release",
      totalSize: total,
      fileCount: files.count,
      files: files,
      announceURL: trackerHosts.first.map { "https://\($0)/announce" },
      trackerHost: trackerHosts.first,
      isPrivate: isPrivate,
      torrentFileBytes: 1024,
      metainfoBase64: Data("d4:test4:teste".utf8).base64EncodedString(),
      infoHash: infoHash,
      hybridInfoHashV2: hybridV2,
      hasKnownFileLayout: true,
      trackerHosts: trackerHosts
    )
  }

  private static func makeServer(
    name: String,
    host: String,
    port: Int = 9091,
    engine: EngineKind = .transmission,
    rpcPath: String? = nil,
    rpcPathIsPercentEncoded: Bool = false,
    mappings: [RemotePathMapping] = [],
    alternatives: [ServerEndpoint] = []
  ) -> ServerProfile {
    var profile = ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: port,
      rpcPath: rpcPath ?? engine.defaultRPCPath,
      useHTTPS: false,
      downloadDirPresets: [],
      remotePathMappings: mappings,
      engine: engine,
      alternativeEndpoints: alternatives
    )
    profile.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    return profile
  }

  @Test("Two distinct servers: additional copy defaults paused, metadata and categories accurate")
  func twoDistinctServersDefaultsAndExecution() async {
    let nas = Self.makeServer(name: "NAS", host: "nas.lan", port: 9091, engine: .transmission)
    let seedbox = Self.makeServer(
      name: "Seedbox",
      host: "seedbox.example.com",
      port: 8080,
      engine: .qbittorrent
    )
    let meta = Self.makeMetadata()
    let source = MultiServerImportSource.torrentFile(metadata: meta, selectedFileIndices: [0])
    let probes: [UUID: MultiServerImportServerProbe] = [
      nas.id: MultiServerImportServerProbe(
        profile: nas,
        connectionGeneration: 1,
        isAvailable: true,
        sessionDownloadDir: "/volume1/pt",
        isPTSafe: true,
        availableSpace: .known(bytes: 50_000_000_000, path: "/volume1/pt")
      ),
      seedbox.id: MultiServerImportServerProbe(
        profile: seedbox,
        connectionGeneration: 2,
        isAvailable: true,
        sessionDownloadDir: "/home/user/downloads",
        isPTSafe: true,
        availableSpace: .unknown(reason: nil),
        supportedCategories: [TorrentCategory(name: "movies", savePath: "/home/user/movies")],
        categoriesLoaded: true
      ),
    ]
    let drafts = [
      MultiServerImportTargetDraft(serverID: nas.id, isIncluded: true),
      MultiServerImportTargetDraft(
        serverID: seedbox.id,
        isIncluded: true,
        categoryOverride: .set("movies")
      ),
    ]
    let plan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: drafts,
      probesByServerID: probes,
      allServers: [nas, seedbox],
      config: MultiServerImportConfig(ptSafeModeEnabled: true, defaultPaused: false)
    )

    #expect(plan.targets.count == 2)
    #expect(plan.readyCount == 2)
    #expect(
      plan.globalWarnings.contains {
        if case .siteSimultaneousUseWarning(let isPrivate) = $0 { return isPrivate }
        return false
      }
    )

    let nasReview = plan.targets[0]
    let seedboxReview = plan.targets[1]
    #expect(nasReview.isAdditionalCopy == false)
    #expect(nasReview.proposedPaused == false)
    #expect(nasReview.supportsCategories == false)
    #expect(nasReview.effectiveCategory == nil)
    #expect(nasReview.unwantedFileIndices == [1])
    #expect(seedboxReview.isAdditionalCopy == true)
    #expect(seedboxReview.proposedPaused == true)
    #expect(seedboxReview.supportsCategories == true)
    #expect(seedboxReview.effectiveCategory == "movies")
    #expect(seedboxReview.availableSpace == .unknown(reason: nil))

    let nasBackend = ImportMockBackend(profile: nas)
    let seedboxBackend = ImportMockBackend(profile: seedbox)
    let logStore = InMemoryBatchOperationLogStore()
    let deps = MultiServerImportDependencies(
      resolveServer: { id in
        if id == nas.id {
          return MultiServerImportResolvedServer(
            profile: nas,
            connectionGeneration: 1,
            isAvailable: true,
            backend: nasBackend
          )
        }
        return MultiServerImportResolvedServer(
          profile: seedbox,
          connectionGeneration: 2,
          isAvailable: true,
          backend: seedboxBackend
        )
      },
      logStore: logStore
    )

    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(ptSafeModeEnabled: true, defaultPaused: false),
      dependencies: deps
    )
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 0)
    #expect(await nasBackend.addCalls.count == 1)
    #expect(await seedboxBackend.addCalls.count == 1)
    #expect(await nasBackend.addCalls.first?.paused == false)
    #expect(await seedboxBackend.addCalls.first?.paused == true)
    #expect(await seedboxBackend.addCalls.first?.category == "movies")
    let records = logStore.loadAll()
    #expect(records.count == 2)
    #expect(Set(records.compactMap(\.parentBatchID)) == [result.parentBatchID])
  }

  @Test("Two addresses for the same server are deduplicated (loopback, DNS dot, slash, IPv6)")
  func duplicateAddressesDeduplicated() async {
    let primary = Self.makeServer(name: "Local A", host: "127.0.0.1", port: 9091)
    let loopbackAlias = Self.makeServer(name: "Local B", host: "localhost", port: 9091)
    let loopbackDotAlias = Self.makeServer(name: "Local C", host: "localhost.", port: 9091)
    let nasPrimary = Self.makeServer(
      name: "NAS LAN",
      host: "nas.local.",
      port: 9092,
      alternatives: [
        ServerEndpoint(label: "VPN", host: "10.8.0.5", port: 9092, isApproved: true)
      ]
    )
    let nasSameDNS = Self.makeServer(name: "NAS Upper", host: "NAS.LOCAL", port: 9092)
    let nasVPN = Self.makeServer(name: "NAS VPN", host: "10.8.0.5", port: 9092)
    let qbtPrimary = Self.makeServer(
      name: "qBT Proxy",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/api/v2"
    )
    let qbtTrailingSlash = Self.makeServer(
      name: "qBT Proxy Slash",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/api/v2/"
    )
    let ipv6Expanded = Self.makeServer(
      name: "qBT IPv6 Expanded",
      host: "2001:0db8:0000:0000:0000:0000:0000:0001",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/api/v2"
    )
    let ipv6Compressed = Self.makeServer(
      name: "qBT IPv6 Compressed",
      host: "[2001:db8::1]",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/api/v2/"
    )

    let all = [
      primary, loopbackAlias, loopbackDotAlias, nasPrimary, nasSameDNS, nasVPN,
      qbtPrimary, qbtTrailingSlash, ipv6Expanded, ipv6Compressed,
    ]
    let emptyQBTIdentity = ServerIdentitySnapshot(
      engine: .qbittorrent,
      daemonVersion: "5.0.0",
      downloadDir: "/downloads",
      torrentCount: 0,
      sampleInfoHashes: []
    )
    let probes = Dictionary(
      uniqueKeysWithValues: all.enumerated().map { index, server in
        (
          server.id,
          MultiServerImportServerProbe(
            profile: server,
            connectionGeneration: 1,
            isAvailable: true,
            sessionDownloadDir: "/downloads-\(index)",
            isPTSafe: true,
            identitySnapshot: server.engine == .qbittorrent ? emptyQBTIdentity : nil
          )
        )
      }
    )
    let drafts = all.map { MultiServerImportTargetDraft(serverID: $0.id, isIncluded: true) }
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: drafts,
      probesByServerID: probes,
      allServers: all,
      config: MultiServerImportConfig(ptSafeModeEnabled: true, defaultPaused: true)
    )

    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[1].disposition == .skippedDuplicateEndpoint)
    #expect(plan.targets[2].disposition == .skippedDuplicateEndpoint)
    #expect(plan.targets[3].disposition == .ready)
    #expect(plan.targets[4].disposition == .skippedDuplicateEndpoint)
    #expect(plan.targets[5].disposition == .skippedDuplicateEndpoint)
    #expect(plan.targets[6].disposition == .ready)
    #expect(plan.targets[7].disposition == .skippedDuplicateEndpoint)
    #expect(plan.targets[8].disposition == .ready)
    #expect(plan.targets[9].disposition == .skippedDuplicateEndpoint)

    let primaryBackend = ImportMockBackend(profile: primary)
    let aliasBackend = ImportMockBackend(profile: loopbackAlias)
    let dotBackend = ImportMockBackend(profile: loopbackDotAlias)
    let nasBackend = ImportMockBackend(profile: nasPrimary)
    let vpnBackend = ImportMockBackend(profile: nasVPN)
    let qbtPrimaryBackend = ImportMockBackend(
      profile: qbtPrimary,
      sessionConfig: SessionConfig(
        version: "5.0.0",
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      ),
      addHandler: { throw URLError(.networkConnectionLost) }
    )
    let qbtSlashBackend = ImportMockBackend(profile: qbtTrailingSlash)
    let ipv6ExpandedBackend = ImportMockBackend(
      profile: ipv6Expanded,
      sessionConfig: SessionConfig(
        version: "5.0.0",
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    )
    let ipv6CompressedBackend = ImportMockBackend(profile: ipv6Compressed)
    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(ptSafeModeEnabled: true, defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { id in
          switch id {
          case primary.id:
            return MultiServerImportResolvedServer(
              profile: primary, connectionGeneration: 1, isAvailable: true, backend: primaryBackend
            )
          case loopbackAlias.id:
            return MultiServerImportResolvedServer(
              profile: loopbackAlias, connectionGeneration: 1, isAvailable: true,
              backend: aliasBackend
            )
          case loopbackDotAlias.id:
            return MultiServerImportResolvedServer(
              profile: loopbackDotAlias, connectionGeneration: 1, isAvailable: true,
              backend: dotBackend
            )
          case nasPrimary.id:
            return MultiServerImportResolvedServer(
              profile: nasPrimary, connectionGeneration: 1, isAvailable: true, backend: nasBackend
            )
          case nasVPN.id:
            return MultiServerImportResolvedServer(
              profile: nasVPN, connectionGeneration: 1, isAvailable: true, backend: vpnBackend
            )
          case qbtPrimary.id:
            return MultiServerImportResolvedServer(
              profile: qbtPrimary, connectionGeneration: 1, isAvailable: true,
              backend: qbtPrimaryBackend
            )
          case qbtTrailingSlash.id:
            return MultiServerImportResolvedServer(
              profile: qbtTrailingSlash, connectionGeneration: 1, isAvailable: true,
              backend: qbtSlashBackend
            )
          case ipv6Expanded.id:
            return MultiServerImportResolvedServer(
              profile: ipv6Expanded, connectionGeneration: 1, isAvailable: true,
              backend: ipv6ExpandedBackend
            )
          case ipv6Compressed.id:
            return MultiServerImportResolvedServer(
              profile: ipv6Compressed, connectionGeneration: 1, isAvailable: true,
              backend: ipv6CompressedBackend
            )
          default:
            return nil
          }
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(result.totalCounts.confirmed == 3)
    #expect(result.totalCounts.unknown == 1)
    #expect(result.totalCounts.skipped == 6)
    #expect(result.targetOutcomes[6].status == .unknown)
    #expect(result.targetOutcomes[6].submissionAttemptCount == 1)
    #expect(result.targetOutcomes[7].status == .skipped)
    #expect(result.targetOutcomes[7].submissionAttemptCount == 0)
    #expect(result.targetOutcomes[8].status == .confirmed)
    #expect(result.targetOutcomes[8].submissionAttemptCount == 1)
    #expect(result.targetOutcomes[9].status == .skipped)
    #expect(result.targetOutcomes[9].submissionAttemptCount == 0)
    #expect(await primaryBackend.addCalls.count == 1)
    #expect(await aliasBackend.addCalls.count == 0)
    #expect(await dotBackend.addCalls.count == 0)
    #expect(await nasBackend.addCalls.count == 1)
    #expect(await vpnBackend.addCalls.count == 0)
    #expect(await qbtPrimaryBackend.addCalls.count == 1)
    #expect(await qbtSlashBackend.addCalls.count == 0)
    #expect(await ipv6ExpandedBackend.addCalls.count == 1)
    #expect(await ipv6CompressedBackend.addCalls.count == 0)

    // Verify canonical deduplication directly for loopback, qBittorrent slash, and encoding rules.
    let qbtEncoded = Self.makeServer(
      name: "qBT Encoded",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/a%20b/api/v2",
      rpcPathIsPercentEncoded: true
    )
    let qbtEncodedSlash = Self.makeServer(
      name: "qBT Encoded Slash",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/a%20b/api/v2/",
      rpcPathIsPercentEncoded: true
    )
    let qbtLiteralPercent = Self.makeServer(
      name: "qBT Literal Percent",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/a%20b/api/v2",
      rpcPathIsPercentEncoded: false
    )
    let qbtEncodedTrailing = Self.makeServer(
      name: "qBT Encoded Slash Byte",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/api/v2%2F",
      rpcPathIsPercentEncoded: true
    )
    let qbtPlainEncodedFlag = Self.makeServer(
      name: "qBT No Percent Flagged",
      host: "qbt.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/proxy/api/v2/",
      rpcPathIsPercentEncoded: true
    )
    let transNoSlash = Self.makeServer(
      name: "Trans",
      host: "trans.example.org",
      port: 9091,
      engine: .transmission,
      rpcPath: "/transmission/rpc"
    )
    let transWithSlash = Self.makeServer(
      name: "Trans Slash",
      host: "trans.example.org",
      port: 9091,
      engine: .transmission,
      rpcPath: "/transmission/rpc/"
    )
    let ipv6Loopback = Self.makeServer(name: "Local IPv6", host: "[::1]", port: 9091)
    let ipv4Loopback = Self.makeServer(name: "Local IPv4", host: "127.0.0.1", port: 9091)

    let key = MultiServerImportCoordinator.canonicalEndpointDeduplicationKey
    #expect(
      key(ipv6Loopback.primaryEndpoint, .transmission)
        == key(ipv4Loopback.primaryEndpoint, .transmission)
    )
    #expect(
      key(qbtEncoded.primaryEndpoint, .qbittorrent)
        == key(qbtEncodedSlash.primaryEndpoint, .qbittorrent)
    )
    #expect(
      key(qbtEncoded.primaryEndpoint, .qbittorrent)
        != key(qbtLiteralPercent.primaryEndpoint, .qbittorrent)
    )
    #expect(
      key(qbtPrimary.primaryEndpoint, .qbittorrent)
        != key(qbtEncodedTrailing.primaryEndpoint, .qbittorrent)
    )
    #expect(
      key(qbtPrimary.primaryEndpoint, .qbittorrent)
        == key(qbtPlainEncodedFlag.primaryEndpoint, .qbittorrent)
    )
    #expect(
      key(transNoSlash.primaryEndpoint, .transmission)
        != key(transWithSlash.primaryEndpoint, .transmission)
    )
  }

  @Test("Suspected same daemon via matching identity snapshot requires review")
  func suspectedSameDaemonRequiresReview() {
    let a = Self.makeServer(name: "NAS LAN", host: "192.168.1.10", port: 9091)
    let b = Self.makeServer(name: "NAS WireGuard", host: "10.0.0.2", port: 9091)
    let sharedIdentity = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/volume1/data",
      torrentCount: 2,
      sampleInfoHashes: [Self.hashV1, String(repeating: "c", count: 40)]
    )
    let probes = [
      a.id: MultiServerImportServerProbe(
        profile: a, isAvailable: true, sessionDownloadDir: "/volume1/a", isPTSafe: true,
        identitySnapshot: sharedIdentity
      ),
      b.id: MultiServerImportServerProbe(
        profile: b, isAvailable: true, sessionDownloadDir: "/volume1/b", isPTSafe: true,
        identitySnapshot: sharedIdentity
      ),
    ]
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: a.id),
        MultiServerImportTargetDraft(serverID: b.id),
      ],
      probesByServerID: probes,
      allServers: [a, b],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[1].disposition == .needsReview)
    #expect(
      plan.targets[1].warnings.contains {
        if case .suspectedSameServer = $0 { return true }
        return false
      }
    )
  }

  @Test("Duplicate hashes (v1, hybrid v2, base32 magnet) and daemon duplicate skip cleanly")
  func duplicateHashChecks() async {
    let a = Self.makeServer(name: "NAS", host: "nas.lan")
    let b = Self.makeServer(name: "Seedbox", host: "seedbox.lan")
    // Base32 encoding of 20 bytes all 0xAA.
    let base32AA = "VKVKVKVKVKVKVKVKVKVKVKVKVKVKVKVK"
    let magnet = MultiServerImportSource.makeMagnet(
      uri: "magnet:?xt=urn:btih:\(base32AA)&dn=Test&tr=https://tracker.example.org/announce"
    )
    #expect(magnet != nil)
    #expect(magnet?.canonicalInfoHashes == [Self.hashV1])

    let hybridSource = MultiServerImportSource.torrentFile(
      metadata: Self.makeMetadata(infoHash: Self.hashV1, hybridV2: Self.hashV2),
      selectedFileIndices: [0, 1]
    )
    let probes = [
      a.id: MultiServerImportServerProbe(
        profile: a, isAvailable: true, sessionDownloadDir: "/a", isPTSafe: true,
        existingTorrentNamesByHash: [Self.hashV2: "Existing Hybrid"]
      ),
      b.id: MultiServerImportServerProbe(
        profile: b, isAvailable: true, sessionDownloadDir: "/b", isPTSafe: true
      ),
    ]
    let plan = MultiServerImportCoordinator.buildReview(
      source: hybridSource,
      drafts: [
        MultiServerImportTargetDraft(serverID: a.id),
        MultiServerImportTargetDraft(serverID: b.id),
      ],
      probesByServerID: probes,
      allServers: [a, b],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(plan.targets[0].disposition == .skippedDuplicate)
    #expect(plan.targets[1].disposition == .ready)

    let backendA = ImportMockBackend(profile: a)
    let backendB = ImportMockBackend(
      profile: b,
      addHandler: {
        AddTorrentResult(
          id: TorrentID(Self.hashV1),
          transmissionID: 1,
          name: "Already There",
          hashString: Self.hashV1,
          isDuplicate: true
        )
      }
    )
    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { id in
          MultiServerImportResolvedServer(
            profile: id == a.id ? a : b,
            connectionGeneration: 0,
            isAvailable: true,
            backend: id == a.id ? backendA : backendB
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(result.totalCounts.skipped == 2)
    #expect(await backendA.addCalls.count == 0)
    #expect(await backendB.addCalls.count == 1)
    #expect(result.targetOutcomes[1].wasDuplicate == true)
    #expect(result.targetOutcomes[1].submissionAttemptCount == 1)
  }

  @Test("Shared volume and uncertain raw paths require explicit acknowledgement")
  func sharedVolumeRequiresReview() {
    let nas = Self.makeServer(
      name: "NAS",
      host: "nas.lan",
      mappings: [
        RemotePathMapping(remotePrefix: "/volume1/media", localMountPrefix: "/Volumes/Media")
      ]
    )
    let seedbox = Self.makeServer(
      name: "Seedbox",
      host: "seedbox.lan",
      mappings: [
        RemotePathMapping(remotePrefix: "/mnt/nas", localMountPrefix: "/Volumes/Media")
      ]
    )
    let probes = [
      nas.id: MultiServerImportServerProbe(
        profile: nas, isAvailable: true, sessionDownloadDir: "/volume1/media/movies",
        isPTSafe: true
      ),
      seedbox.id: MultiServerImportServerProbe(
        profile: seedbox, isAvailable: true, sessionDownloadDir: "/mnt/nas/movies/4k",
        isPTSafe: true
      ),
    ]
    let unackPlan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: nas.id),
        MultiServerImportTargetDraft(serverID: seedbox.id),
      ],
      probesByServerID: probes,
      allServers: [nas, seedbox],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(unackPlan.targets[0].disposition == .needsReview)
    #expect(unackPlan.targets[1].disposition == .needsReview)
    #expect(
      unackPlan.targets[0].warnings.contains {
        if case .knownSharedPath(_, _, let exact) = $0 { return !exact }
        return false
      }
    )

    let nasAckWarnings = Set(
      unackPlan.targets[0].warnings.filter { $0.severity == .requiresReview })
    let sbAckWarnings = Set(unackPlan.targets[1].warnings.filter { $0.severity == .requiresReview })
    let ackPlan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: nas.id, acknowledgedWarnings: nasAckWarnings),
        MultiServerImportTargetDraft(serverID: seedbox.id, acknowledgedWarnings: sbAckWarnings),
      ],
      probesByServerID: probes,
      allServers: [nas, seedbox],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(ackPlan.readyCount == 2)

    // Acknowledging an earlier warning must not pre-acknowledge a newly introduced warning.
    let staleAckPlan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(
          serverID: nas.id,
          downloadDirOverride: "/volume1/media/new",
          acknowledgedWarnings: nasAckWarnings
        ),
        MultiServerImportTargetDraft(
          serverID: seedbox.id,
          downloadDirOverride: "/mnt/nas/new",
          acknowledgedWarnings: sbAckWarnings
        ),
      ],
      probesByServerID: probes,
      allServers: [nas, seedbox],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(staleAckPlan.targets[0].disposition == .needsReview)
    #expect(staleAckPlan.targets[1].disposition == .needsReview)

    // Non-local profiles sharing same raw POSIX path without mappings => uncertainSharedPath.
    let remoteA = Self.makeServer(name: "Remote A", host: "a.example.com")
    let remoteB = Self.makeServer(name: "Remote B", host: "b.example.com")
    let rawPlan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: remoteA.id),
        MultiServerImportTargetDraft(serverID: remoteB.id),
      ],
      probesByServerID: [
        remoteA.id: MultiServerImportServerProbe(
          profile: remoteA, isAvailable: true, sessionDownloadDir: "/data/movies", isPTSafe: true
        ),
        remoteB.id: MultiServerImportServerProbe(
          profile: remoteB, isAvailable: true, sessionDownloadDir: "/data/movies", isPTSafe: true
        ),
      ],
      allServers: [remoteA, remoteB],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(rawPlan.targets[0].disposition == .needsReview)
    #expect(
      rawPlan.targets[0].warnings.contains {
        if case .uncertainSharedPath = $0 { return true }
        return false
      }
    )
  }

  @Test("Magnet lacking metadata skips false space warning and reports missing metadata")
  func magnetLackingMetadata() throws {
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(Self.hashV1)&dn=Linux%20ISO"
      )
    )
    let nas = Self.makeServer(name: "NAS", host: "nas.lan")
    let plan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: nas.id)],
      probesByServerID: [
        nas.id: MultiServerImportServerProbe(
          profile: nas,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          availableSpace: .known(bytes: 10, path: "/downloads")
        )
      ],
      allServers: [nas],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(source.hasFileMetadata == false)
    #expect(source.requiredBytes == nil)
    #expect(source.unwantedFileIndices.isEmpty)
    #expect(plan.globalWarnings.contains(.magnetMetadataMissing))
    #expect(
      !plan.targets[0].warnings.contains {
        if case .insufficientDiskSpace = $0 { return true }
        return false
      }
    )
  }

  @Test("Independent PT Safe Mode, identity mismatch, and mixed failure without resubmit")
  func independentSafetyAndMixedFailure() async {
    let safeServer = Self.makeServer(name: "Safe NAS", host: "nas.lan")
    let unsafeServer = Self.makeServer(name: "Unsafe Box", host: "box.lan")
    let mismatchServer = Self.makeServer(name: "Rotated", host: "rotated.lan")
    let failServer = Self.makeServer(name: "Flaky", host: "flaky.lan")

    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.0",
      downloadDir: "/expected",
      torrentCount: 1,
      sampleInfoHashes: [String(repeating: "d", count: 40)]
    )
    let mismatched = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.0",
      downloadDir: "/other",
      torrentCount: 1,
      sampleInfoHashes: [String(repeating: "e", count: 40)]
    )

    let all = [safeServer, unsafeServer, mismatchServer, failServer]
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: safeServer.id, pausedOverride: false),
        MultiServerImportTargetDraft(serverID: unsafeServer.id, pausedOverride: false),
        MultiServerImportTargetDraft(serverID: mismatchServer.id, pausedOverride: true),
        MultiServerImportTargetDraft(serverID: failServer.id, pausedOverride: true),
      ],
      probesByServerID: [
        safeServer.id: MultiServerImportServerProbe(
          profile: safeServer, isAvailable: true, sessionDownloadDir: "/safe",
          isPTSafe: true, identitySnapshot: baseline, baselineIdentity: baseline
        ),
        unsafeServer.id: MultiServerImportServerProbe(
          profile: unsafeServer, isAvailable: true, sessionDownloadDir: "/unsafe",
          isPTSafe: false, unsafeProtocols: ["DHT"]
        ),
        mismatchServer.id: MultiServerImportServerProbe(
          profile: mismatchServer, isAvailable: true, sessionDownloadDir: "/rot",
          isPTSafe: true, identitySnapshot: mismatched, baselineIdentity: baseline
        ),
        failServer.id: MultiServerImportServerProbe(
          profile: failServer, isAvailable: true, sessionDownloadDir: "/flaky",
          isPTSafe: true
        ),
      ],
      allServers: all,
      config: MultiServerImportConfig(ptSafeModeEnabled: true, defaultPaused: false)
    )

    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[0].identityStatus == .verified(overlapCount: 1))
    if case .blocked = plan.targets[1].disposition {
    } else {
      Issue.record("Expected unsafeServer to be blocked")
    }
    if case .blocked = plan.targets[2].disposition {
    } else {
      Issue.record("Expected mismatchServer to be blocked")
    }
    #expect(plan.targets[3].disposition == .ready)

    let safeBackend = ImportMockBackend(
      profile: safeServer,
      summariesHandler: {
        [
          FleetTorrentSummary(
            id: TorrentID(String(repeating: "d", count: 40)),
            name: "Baseline Torrent",
            status: .seed,
            percentDone: 1.0,
            totalSize: 1024,
            rateDownload: 0,
            rateUpload: 0,
            hasError: false
          )
        ]
      }
    )
    let unsafeBackend = ImportMockBackend(profile: unsafeServer)
    let mismatchBackend = ImportMockBackend(profile: mismatchServer)
    let failBackend = ImportMockBackend(
      profile: failServer,
      addHandler: { throw TransmissionRPCError.rpcError(result: "rejected by daemon") }
    )
    let logStore = InMemoryBatchOperationLogStore()
    let result = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(ptSafeModeEnabled: true, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { id in
          switch id {
          case safeServer.id:
            return MultiServerImportResolvedServer(
              profile: safeServer, connectionGeneration: 0, isAvailable: true, backend: safeBackend
            )
          case unsafeServer.id:
            return MultiServerImportResolvedServer(
              profile: unsafeServer, connectionGeneration: 0, isAvailable: true,
              backend: unsafeBackend
            )
          case mismatchServer.id:
            return MultiServerImportResolvedServer(
              profile: mismatchServer, connectionGeneration: 0, isAvailable: true,
              backend: mismatchBackend
            )
          default:
            return MultiServerImportResolvedServer(
              profile: failServer, connectionGeneration: 0, isAvailable: true, backend: failBackend
            )
          }
        },
        logStore: logStore
      )
    )
    #expect(result.isMixedResult == true)
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.failed == 1)
    #expect(result.totalCounts.skipped == 2)
    #expect(await safeBackend.addCalls.count == 1)
    #expect(await unsafeBackend.addCalls.count == 0)
    #expect(await mismatchBackend.addCalls.count == 0)
    #expect(await failBackend.addCalls.count == 1)
  }

  @Test("Tracker profile hold and server mismatch surface site warnings")
  func trackerProfileRestrictions() {
    let home = Self.makeServer(name: "Home", host: "home.lan")
    let other = Self.makeServer(name: "Other", host: "other.lan")
    let heldTracker = TrackerProfile(
      displayName: "PrivateHD",
      hostRules: [TrackerHostRule(host: "tracker.example.org")],
      serverID: home.id,
      routingHoldReasons: [.restoredPendingReview]
    )
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: home.id),
        MultiServerImportTargetDraft(serverID: other.id),
      ],
      probesByServerID: [
        home.id: MultiServerImportServerProbe(
          profile: home, isAvailable: true, sessionDownloadDir: "/home", isPTSafe: true
        ),
        other.id: MultiServerImportServerProbe(
          profile: other, isAvailable: true, sessionDownloadDir: "/other", isPTSafe: true
        ),
      ],
      allServers: [home, other],
      config: MultiServerImportConfig(trackerProfiles: [heldTracker], defaultPaused: true)
    )
    #expect(plan.targets[0].disposition == .needsReview)
    #expect(plan.targets[1].disposition == .needsReview)
    #expect(
      plan.targets[1].warnings.contains {
        if case .trackerProfileServerMismatch = $0 { return true }
        return false
      }
    )
  }

  @Test("Write-ahead intent failure stops submission; post-submit failure marks unknown")
  func logFailureHandling() async {
    let server = Self.makeServer(name: "NAS", host: "nas.lan")
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [MultiServerImportTargetDraft(serverID: server.id)],
      probesByServerID: [
        server.id: MultiServerImportServerProbe(
          profile: server, isAvailable: true, sessionDownloadDir: "/nas", isPTSafe: true
        )
      ],
      allServers: [server],
      config: MultiServerImportConfig(defaultPaused: true)
    )

    let backend1 = ImportMockBackend(profile: server)
    let failIntentStore = FailingBatchLogStore(failOnIntent: true)
    let result1 = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server, connectionGeneration: 0, isAvailable: true, backend: backend1
          )
        },
        logStore: failIntentStore
      )
    )
    #expect(result1.targetOutcomes[0].status == .failed)
    #expect(result1.targetOutcomes[0].failureCategory == .loggingFailed)
    #expect(await backend1.addCalls.count == 0)

    let backend2 = ImportMockBackend(profile: server)
    let failUpdateStore = FailingBatchLogStore(failOnUpdate: true)
    let result2 = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server, connectionGeneration: 0, isAvailable: true, backend: backend2
          )
        },
        logStore: failUpdateStore
      )
    )
    #expect(result2.targetOutcomes[0].status == .unknown)
    #expect(result2.targetOutcomes[0].failureCategory == .loggingFailed)
    #expect(await backend2.addCalls.count == 1)
  }

  @Test("One-shot logging failure on first import target stops second target (#517)")
  func oneShotLogFailureStopsRemainingImportTargets() async {
    let first = Self.makeServer(name: "NAS-1", host: "nas1.lan")
    let second = Self.makeServer(name: "NAS-2", host: "nas2.lan")
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [
        MultiServerImportTargetDraft(serverID: first.id),
        MultiServerImportTargetDraft(serverID: second.id),
      ],
      probesByServerID: [
        first.id: MultiServerImportServerProbe(
          profile: first, isAvailable: true, sessionDownloadDir: "/nas1", isPTSafe: true
        ),
        second.id: MultiServerImportServerProbe(
          profile: second, isAvailable: true, sessionDownloadDir: "/nas2", isPTSafe: true
        ),
      ],
      allServers: [first, second],
      config: MultiServerImportConfig(defaultPaused: true)
    )

    // Case 1: One-shot post-submit update failure on target 1.
    let backend1A = ImportMockBackend(profile: first)
    let backend1B = ImportMockBackend(profile: second)
    let resolved1 = LockedServerIDList()
    let failUpdateOnce = FailingBatchLogStore(failOnUpdateAttempt: 1)
    let result1 = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { serverID in
          resolved1.append(serverID)
          if serverID == first.id {
            return MultiServerImportResolvedServer(
              profile: first, connectionGeneration: 0, isAvailable: true, backend: backend1A
            )
          }
          return MultiServerImportResolvedServer(
            profile: second, connectionGeneration: 0, isAvailable: true, backend: backend1B
          )
        },
        logStore: failUpdateOnce
      )
    )

    #expect(result1.targetOutcomes.count == 2)
    #expect(result1.targetOutcomes[0].status == .unknown)
    #expect(result1.targetOutcomes[0].failureCategory == .loggingFailed)
    #expect(result1.targetOutcomes[0].submissionAttemptCount == 1)
    #expect(result1.targetOutcomes[0].recordID != nil)
    #expect(result1.targetOutcomes[1].status == .failed)
    #expect(result1.targetOutcomes[1].failureCategory == .loggingFailed)
    #expect(result1.targetOutcomes[1].submissionAttemptCount == 0)
    #expect(result1.targetOutcomes[1].recordID == nil)
    #expect(await backend1A.addCalls.count == 1)
    #expect(await backend1B.addCalls.isEmpty)
    #expect(!resolved1.values.contains(second.id))

    // Case 2: One-shot intent failure on target 1.
    let backend2A = ImportMockBackend(profile: first)
    let backend2B = ImportMockBackend(profile: second)
    let resolved2 = LockedServerIDList()
    let failIntentOnce = FailingBatchLogStore(failOnIntentAttempt: 1)
    let result2 = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { serverID in
          resolved2.append(serverID)
          if serverID == first.id {
            return MultiServerImportResolvedServer(
              profile: first, connectionGeneration: 0, isAvailable: true, backend: backend2A
            )
          }
          return MultiServerImportResolvedServer(
            profile: second, connectionGeneration: 0, isAvailable: true, backend: backend2B
          )
        },
        logStore: failIntentOnce
      )
    )

    #expect(result2.targetOutcomes.count == 2)
    #expect(result2.targetOutcomes[0].status == .failed)
    #expect(result2.targetOutcomes[0].failureCategory == .loggingFailed)
    #expect(result2.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(result2.targetOutcomes[0].recordID == nil)
    #expect(result2.targetOutcomes[1].status == .failed)
    #expect(result2.targetOutcomes[1].failureCategory == .loggingFailed)
    #expect(result2.targetOutcomes[1].submissionAttemptCount == 0)
    #expect(result2.targetOutcomes[1].recordID == nil)
    #expect(await backend2A.addCalls.isEmpty)
    #expect(await backend2B.addCalls.isEmpty)
    #expect(!resolved2.values.contains(second.id))

    // Case 3: Pre-send submissionGuard block with update failure stays `.failed` & stops target 2.
    let backend3A = ImportMockBackend(profile: first)
    let backend3B = ImportMockBackend(profile: second)
    let generationFlipped = LockedFlag()
    let resolved3 = LockedServerIDList()
    let failGuardUpdate = FailingBatchLogStore(failOnUpdateAttempt: 1)
    let result3 = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { serverID in
          resolved3.append(serverID)
          if serverID == first.id {
            return MultiServerImportResolvedServer(
              profile: first,
              connectionGeneration: generationFlipped.value ? 1 : 0,
              isAvailable: true,
              backend: backend3A
            )
          }
          return MultiServerImportResolvedServer(
            profile: second, connectionGeneration: 0, isAvailable: true, backend: backend3B
          )
        },
        logStore: failGuardUpdate,
        beforeAddDispatch: { serverID in
          if serverID == first.id {
            generationFlipped.set(true)
          }
        }
      )
    )

    #expect(result3.targetOutcomes.count == 2)
    #expect(result3.targetOutcomes[0].status == .failed)
    #expect(result3.targetOutcomes[0].failureCategory == .loggingFailed)
    #expect(result3.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(result3.targetOutcomes[1].status == .failed)
    #expect(result3.targetOutcomes[1].failureCategory == .loggingFailed)
    #expect(result3.targetOutcomes[1].submissionAttemptCount == 0)
    #expect(await backend3A.addCalls.isEmpty)
    #expect(await backend3B.addCalls.isEmpty)
    #expect(!resolved3.values.contains(second.id))
    let records3 = failGuardUpdate.loadAll()
    #expect(records3.count == 1)
    #expect(records3[0].needsReconciliation == false)
    #expect(records3[0].items.first?.status == .failed)
    #expect(records3[0].items.first?.failureCategory == .loggingFailed)
  }

  @Test("Inventory error requires review; mismatched free-space path downgrades to unknown")
  func inventoryErrorAndStaleFreeSpacePath() {
    let nas = Self.makeServer(name: "NAS", host: "nas.lan")
    let plan = MultiServerImportCoordinator.buildReview(
      source: .torrentFile(metadata: Self.makeMetadata(), selectedFileIndices: [0, 1]),
      drafts: [MultiServerImportTargetDraft(serverID: nas.id, downloadDirOverride: "/other-vol")],
      probesByServerID: [
        nas.id: MultiServerImportServerProbe(
          profile: nas,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          availableSpace: .known(bytes: 100, path: "/downloads"),
          inventoryError: "timeout"
        )
      ],
      allServers: [nas],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    #expect(plan.targets[0].disposition == .needsReview)
    #expect(
      plan.targets[0].warnings.contains {
        if case .duplicateCheckUnverified = $0 { return true }
        return false
      }
    )
    #expect(plan.targets[0].availableSpace == .unknown(reason: nil))
    #expect(
      !plan.targets[0].warnings.contains {
        if case .insufficientDiskSpace = $0 { return true }
        return false
      }
    )
  }

  @Test("Execution revalidates guard, detects identity drift, and fails closed on session error")
  func executionGuardsAndLabelSessionFailure() async {
    let server = Self.makeServer(name: "NAS", host: "nas.lan")
    let baseline = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.0",
      downloadDir: "/expected",
      torrentCount: 1,
      sampleInfoHashes: [String(repeating: "d", count: 40)]
    )
    let drifted = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.0",
      downloadDir: "/different",
      torrentCount: 1,
      sampleInfoHashes: [String(repeating: "e", count: 40)]
    )
    let source = MultiServerImportSource.torrentFile(
      metadata: Self.makeMetadata(),
      selectedFileIndices: [0, 1]
    )

    // 1. Mid-flight profile hold caught by submissionGuard before addTorrent.
    let heldFlag = LockedFlag()
    let guardBackend = ImportMockBackend(profile: server)
    let guardPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: server.id)],
      probesByServerID: [
        server.id: MultiServerImportServerProbe(
          profile: server, isAvailable: true, sessionDownloadDir: "/nas", isPTSafe: true
        )
      ],
      allServers: [server],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    let guardResult = await MultiServerImportCoordinator.execute(
      plan: guardPlan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server,
            connectionGeneration: 0,
            isAvailable: true,
            isHeld: heldFlag.value,
            backend: guardBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore(),
        beforeAddDispatch: { _ in
          heldFlag.set(true)
        }
      )
    )
    #expect(guardResult.targetOutcomes[0].status == .skipped)
    #expect(guardResult.targetOutcomes[0].failureCategory == .staleTarget)
    #expect(guardResult.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(await guardBackend.addCalls.count == 0)

    // 2. Live identity drift between review and execute fails closed.
    let driftBackend = ImportMockBackend(
      profile: server,
      summariesHandler: {
        [
          FleetTorrentSummary(
            id: TorrentID(drifted.sampleInfoHashes.first ?? String(repeating: "e", count: 40)),
            name: "Other",
            status: .seed,
            percentDone: 1.0,
            totalSize: 1024,
            rateDownload: 0,
            rateUpload: 0,
            hasError: false
          )
        ]
      }
    )
    let driftPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: server.id)],
      probesByServerID: [
        server.id: MultiServerImportServerProbe(
          profile: server,
          isAvailable: true,
          sessionDownloadDir: "/expected",
          isPTSafe: true,
          identitySnapshot: baseline,
          baselineIdentity: baseline
        )
      ],
      allServers: [server],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    let driftResult = await MultiServerImportCoordinator.execute(
      plan: driftPlan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server,
            connectionGeneration: 0,
            isAvailable: true,
            identitySnapshot: nil,
            backend: driftBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(driftResult.targetOutcomes[0].status == .failed)
    #expect(driftResult.targetOutcomes[0].failureCategory == .staleTarget)
    #expect(driftResult.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(await driftBackend.addCalls.count == 0)

    // 3. Failing getSession during Transmission label check fails closed (no silent add).
    let labelBackend = ImportMockBackend(
      profile: server,
      getSessionHandler: { throw TransmissionRPCError.unauthorized }
    )
    let labelPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: server.id, labelsOverride: ["PT"])],
      probesByServerID: [
        server.id: MultiServerImportServerProbe(
          profile: server, isAvailable: true, sessionDownloadDir: "/nas", isPTSafe: true
        )
      ],
      allServers: [server],
      config: MultiServerImportConfig(defaultPaused: true)
    )
    let labelResult = await MultiServerImportCoordinator.execute(
      plan: labelPlan,
      config: MultiServerImportConfig(defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server, connectionGeneration: 0, isAvailable: true, backend: labelBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(labelResult.targetOutcomes[0].status == .failed)
    #expect(labelResult.targetOutcomes[0].failureCategory == .unauthorized)
    #expect(labelResult.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(await labelBackend.addCalls.count == 0)
  }

  @Test("Live PT Safe Mode change in beforeAddDispatch and qBittorrent login blocks add")
  func livePTSafeModeChangeBlocksBeforeAddAndDuringQBittorrentAuth() async throws {
    let server = ServerProfile(
      id: UUID(),
      name: "Remote",
      host: "remote.example.org",
      port: 9091
    )
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "f", count: 40))&dn=LiveSafe"
      )
    )

    // 1. Live PT Safe Mode enabled inside beforeAddDispatch blocks unpaused add.
    let policyFlag = LockedFlag()
    let preAddBackend = ImportMockBackend(profile: server)
    let preAddPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: server.id, pausedOverride: false)],
      probesByServerID: [
        server.id: MultiServerImportServerProbe(
          profile: server, isAvailable: true, sessionDownloadDir: "/nas", isPTSafe: false,
          unsafeProtocols: ["DHT"]
        )
      ],
      allServers: [server],
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
    )
    let preAddLog = InMemoryBatchOperationLogStore()
    let preAddResult = await MultiServerImportCoordinator.execute(
      plan: preAddPlan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server, connectionGeneration: 0, isAvailable: true, backend: preAddBackend
          )
        },
        logStore: preAddLog,
        beforeAddDispatch: { _ in
          policyFlag.set(true)
        },
        isPTSafeModeEnabled: {
          policyFlag.value
        }
      )
    )
    #expect(preAddResult.targetOutcomes[0].status == .failed)
    #expect(preAddResult.targetOutcomes[0].failureCategory == .ptSafeBlocked)
    #expect(preAddResult.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(await preAddBackend.addCalls.count == 0)
    let preAddRecord = try #require(preAddLog.loadAll().first)
    #expect(preAddRecord.items.first?.status == .failed)
    #expect(preAddRecord.items.first?.failureCategory == .ptSafeBlocked)

    // 2. Paused copy is unaffected when live PT Safe Mode turns on.
    let pausedBackend = ImportMockBackend(profile: server)
    let pausedPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: server.id, pausedOverride: true)],
      probesByServerID: [
        server.id: MultiServerImportServerProbe(
          profile: server, isAvailable: true, sessionDownloadDir: "/nas", isPTSafe: false,
          unsafeProtocols: ["DHT"]
        )
      ],
      allServers: [server],
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: true)
    )
    let pausedResult = await MultiServerImportCoordinator.execute(
      plan: pausedPlan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: true),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: server, connectionGeneration: 0, isAvailable: true, backend: pausedBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore(),
        isPTSafeModeEnabled: { true }
      )
    )
    #expect(pausedResult.targetOutcomes[0].status == .confirmed)
    #expect(pausedResult.targetOutcomes[0].submissionAttemptCount == 1)
    #expect(await pausedBackend.addCalls.count == 1)

    // 3. qBittorrent auth/login flipping live PT Safe Mode to true blocks torrents/add.
    let qbtProfile = ServerProfile(
      id: UUID(),
      name: "qBT Remote",
      host: "qbt.example.org",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let qbtPolicyFlag = LockedFlag()
    let qbtTransport = QBTLoginGateTransport(onLogin: {
      qbtPolicyFlag.set(true)
    })
    let qbtBackend = QBittorrentBackend(profile: qbtProfile, transport: qbtTransport)
    let qbtPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
      probesByServerID: [
        qbtProfile.id: MultiServerImportServerProbe(
          profile: qbtProfile, isAvailable: true, sessionDownloadDir: "/downloads", isPTSafe: false,
          unsafeProtocols: ["DHT"]
        )
      ],
      allServers: [qbtProfile],
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
    )
    let qbtLog = InMemoryBatchOperationLogStore()
    let qbtResult = await MultiServerImportCoordinator.execute(
      plan: qbtPlan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtProfile, connectionGeneration: 0, isAvailable: true, backend: qbtBackend
          )
        },
        logStore: qbtLog,
        isPTSafeModeEnabled: {
          qbtPolicyFlag.value
        }
      )
    )
    #expect(qbtResult.targetOutcomes[0].status == .failed)
    #expect(qbtResult.targetOutcomes[0].failureCategory == .ptSafeBlocked)
    #expect(qbtResult.targetOutcomes[0].submissionAttemptCount == 0)
    #expect(qbtResult.targetOutcomes[0].recordID == nil)
    #expect(await qbtTransport.loginCount == 1)
    #expect(await qbtTransport.addCount == 0)
    #expect(qbtLog.loadAll().isEmpty)

    // 3b. Login during a direct addTorrent also blocks submission when PT Safe Mode turns on.
    let directPolicyFlag = LockedFlag()
    let directTransport = QBTLoginGateTransport(onLogin: {
      directPolicyFlag.set(true)
    })
    let directBackend = QBittorrentBackend(profile: qbtProfile, transport: directTransport)
    do {
      _ = try await directBackend.addTorrent(
        filenameOrMagnet: "magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))",
        downloadDir: "/downloads",
        paused: false,
        labels: [],
        canSubmit: { !directPolicyFlag.value }
      )
      Issue.record("Expected direct addTorrent to fail after login flipped PT Safe Mode on")
    } catch {
      #expect(directPolicyFlag.value)
    }
    #expect(await directTransport.loginCount == 1)
    #expect(await directTransport.addCount == 0)
  }

  @Test("qBittorrent post-add file selection and start blocks preserve submissionAttemptCount=1")
  func qBittorrentPostAddPolicyBlocksPreserveAttemptCountAndID() async throws {
    let torrentData = Self.makeTwoFileBencodedTorrent()
    let parsed = try TorrentFileParser.parse(data: torrentData)
    let expectedHash = try #require(parsed.infoHash?.lowercased())
    let expectedID = try #require(TorrentID(validating: expectedHash))
    let source = MultiServerImportSource.torrentFile(
      metadata: parsed,
      selectedFileIndices: [0]
    )
    let qbtProfile = ServerProfile(
      id: UUID(),
      name: "qBT Remote",
      host: "qbt.example.org",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )

    // 1. PT Safe Mode flips true after torrents/add 200 OK, before torrents/files.
    let filesPolicyFlag = LockedFlag()
    let filesTransport = QBTPostAddGateTransport(
      expectedHash: expectedHash,
      flipPolicyAfterAdd: { filesPolicyFlag.set(true) }
    )
    let filesBackend = QBittorrentBackend(profile: qbtProfile, transport: filesTransport)
    let filesPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
      probesByServerID: [
        qbtProfile.id: MultiServerImportServerProbe(
          profile: qbtProfile,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: false,
          unsafeProtocols: ["DHT"]
        )
      ],
      allServers: [qbtProfile],
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
    )
    let filesLog = InMemoryBatchOperationLogStore()
    let filesResult = await MultiServerImportCoordinator.execute(
      plan: filesPlan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtProfile, connectionGeneration: 0, isAvailable: true, backend: filesBackend
          )
        },
        logStore: filesLog,
        isPTSafeModeEnabled: { filesPolicyFlag.value }
      )
    )
    let filesOutcome = filesResult.targetOutcomes[0]
    #expect(filesOutcome.status == .unknown)
    #expect(filesOutcome.failureCategory == .ptSafeBlocked)
    #expect(filesOutcome.submissionAttemptCount == 1)
    #expect(filesOutcome.resolvedTorrentID == expectedID)
    #expect(await filesTransport.addCount == 1)
    #expect(await filesTransport.startCount == 0)
    let filesRecord = try #require(filesLog.loadAll().first)
    #expect(filesRecord.items.first?.status == .unknown)
    #expect(filesRecord.items.first?.failureCategory == .ptSafeBlocked)
    #expect(filesRecord.items.first?.torrentID == expectedID)

    // 2. PT Safe Mode flips true after torrents/filePrio 200 OK, before torrents/start.
    let startPolicyFlag = LockedFlag()
    let startTransport = QBTPostAddGateTransport(
      expectedHash: expectedHash,
      flipPolicyAfterFilePrio: { startPolicyFlag.set(true) }
    )
    let startBackend = QBittorrentBackend(profile: qbtProfile, transport: startTransport)
    let startLog = InMemoryBatchOperationLogStore()
    let startResult = await MultiServerImportCoordinator.execute(
      plan: filesPlan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtProfile, connectionGeneration: 0, isAvailable: true, backend: startBackend
          )
        },
        logStore: startLog,
        isPTSafeModeEnabled: { startPolicyFlag.value }
      )
    )
    let startOutcome = startResult.targetOutcomes[0]
    #expect(startOutcome.status == .unknown)
    #expect(startOutcome.failureCategory == .ptSafeBlocked)
    #expect(startOutcome.submissionAttemptCount == 1)
    #expect(startOutcome.resolvedTorrentID == expectedID)
    #expect(await startTransport.addCount == 1)
    #expect(await startTransport.filePrioCount == 1)
    #expect(await startTransport.startCount == 0)
    let startRecord = try #require(startLog.loadAll().first)
    #expect(startRecord.items.first?.status == .unknown)
    #expect(startRecord.items.first?.failureCategory == .ptSafeBlocked)
    #expect(startRecord.items.first?.torrentID == expectedID)
  }

  @Test("qBittorrent post-409 duplicate check runs even if PT Safe Mode turns on")
  func qBittorrentPost409DuplicateCheckPreservesOutcomeAndAttemptCount() async throws {
    let qbtProfile = ServerProfile(
      id: UUID(),
      name: "qBT Remote",
      host: "qbt.example.org",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let expectedHash = String(repeating: "f", count: 40)
    let expectedID = try #require(TorrentID(validating: expectedHash))
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(expectedHash)&dn=ExistingRelease"
      )
    )
    let plan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
      probesByServerID: [
        qbtProfile.id: MultiServerImportServerProbe(
          profile: qbtProfile,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: false,
          unsafeProtocols: ["DHT"]
        )
      ],
      allServers: [qbtProfile],
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
    )

    // 1. HTTP 409 flips PT Safe Mode true, and torrents/info confirms duplicate.
    let dupFlag = LockedFlag()
    let dupTransport = QBTPostAddGateTransport(
      expectedHash: expectedHash,
      return409OnAdd: true,
      infoReturnsDuplicate: true,
      infoDuplicateOnlyAfterAdd: true,
      flipPolicyAfterAdd: { dupFlag.set(true) }
    )
    let dupBackend = QBittorrentBackend(profile: qbtProfile, transport: dupTransport)
    let dupResult = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtProfile, connectionGeneration: 0, isAvailable: true, backend: dupBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore(),
        isPTSafeModeEnabled: { dupFlag.value }
      )
    )
    #expect(dupResult.targetOutcomes[0].status == .skipped)
    #expect(dupResult.targetOutcomes[0].failureCategory == .duplicate)
    #expect(dupResult.targetOutcomes[0].wasDuplicate == true)
    #expect(dupResult.targetOutcomes[0].resolvedTorrentID == expectedID)
    #expect(dupResult.targetOutcomes[0].submissionAttemptCount == 1)
    #expect(await dupTransport.infoCount == 2)

    // 2. HTTP 409 flips PT Safe Mode true, and torrents/info finds no duplicate -> HTTP 409 error.
    let missFlag = LockedFlag()
    let missTransport = QBTPostAddGateTransport(
      expectedHash: expectedHash,
      return409OnAdd: true,
      infoReturnsDuplicate: false,
      flipPolicyAfterAdd: { missFlag.set(true) }
    )
    let missBackend = QBittorrentBackend(profile: qbtProfile, transport: missTransport)
    let missResult = await MultiServerImportCoordinator.execute(
      plan: plan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtProfile, connectionGeneration: 0, isAvailable: true, backend: missBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore(),
        isPTSafeModeEnabled: { missFlag.value }
      )
    )
    #expect(missResult.targetOutcomes[0].status == .failed)
    #expect(missResult.targetOutcomes[0].failureCategory == .rpcRejected)
    #expect(missResult.targetOutcomes[0].submissionAttemptCount == 1)
    #expect(await missTransport.infoCount == 2)
  }

  @Test("qBittorrent pure-v2 cached and fresh probes detect matches and block ambiguous prefixes")
  func qBittorrentPureV2ProbeAndExecuteSafety() async throws {
    let torrentData = Self.makePureV2TwoFileBencodedTorrent()
    let parsed = try TorrentFileParser.parse(data: torrentData)
    let v2Hash = try #require(parsed.infoHash?.lowercased())
    #expect(v2Hash.count == 64)
    let truncated = String(v2Hash.prefix(40))
    let truncatedID = try #require(TorrentID(validating: truncated))
    let wrongV2SamePrefix = String(v2Hash.prefix(63)) + (v2Hash.hasSuffix("0") ? "1" : "0")
    let source = MultiServerImportSource.torrentFile(
      metadata: parsed,
      selectedFileIndices: [0]
    )
    #expect(source.unwantedFileIndices == [1])

    let qbtProfile = ServerProfile(
      id: UUID(),
      name: "qBT v2",
      host: "qbt-v2.example.org",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let session = SessionConfig(
      version: "5.2.2",
      rpcVersion: 2,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    let cachedStats = SessionStats(
      activeTorrentCount: 0,
      downloadSpeed: 0,
      pausedTorrentCount: 1,
      torrentCount: 1,
      uploadSpeed: 0
    )
    let cachedTruncatedTorrent = Torrent(
      id: truncatedID,
      name: "Cached Truncated v2",
      status: .stopped,
      percentDone: 1,
      totalSize: 32_768,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1,
      uploadedEver: 0,
      downloadedEver: 32_768,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 0,
      trackerStats: [],
      hashString: truncated
    )

    // 1. Exact matches (full 64-digit wire ID, truncated 40-digit wire ID, uppercase/whitespace,
    //    and empty wire hash falling back to infohash_v2) across cached and fresh probes.
    let matchPayloads: [(label: String, json: String, expectedResolvedID: TorrentID)] = [
      (
        "full-v2-wire-id",
        """
        [{"hash":"\(v2Hash)","infohash_v1":"","infohash_v2":"\(v2Hash)","name":"Existing Full"}]
        """,
        try #require(TorrentID(validating: v2Hash))
      ),
      (
        "truncated-40-wire-id",
        """
        [{"hash":"\(truncated)","infohash_v1":"","infohash_v2":"\(v2Hash)","name":"Existing v2"}]
        """,
        truncatedID
      ),
      (
        "uppercase-and-whitespace",
        """
        [{
          "hash":" \(truncated.uppercased()) ",
          "infohash_v1":"",
          "infohash_v2":" \(v2Hash.uppercased()) ",
          "name":"Existing Upper"
        }]
        """,
        truncatedID
      ),
      (
        "empty-hash-with-v2",
        """
        [{"hash":"","infohash_v1":"","infohash_v2":"\(v2Hash)","name":"Existing EmptyKey"}]
        """,
        try #require(TorrentID(validating: v2Hash))
      ),
    ]

    for payload in matchPayloads {
      for useCached in [true, false] {
        let transport = QBTInventoryV2MockTransport(infoJSON: payload.json)
        let backend = QBittorrentBackend(profile: qbtProfile, transport: transport)
        let probeResult = await MultiServerImportCoordinator.probeInventory(
          profile: qbtProfile,
          backend: backend,
          source: source,
          session: session,
          cachedSelectedStats: useCached ? cachedStats : nil,
          cachedSelectedTorrents: useCached ? [cachedTruncatedTorrent] : nil
        )
        #expect(probeResult.ambiguousInventoryError == nil, "\(payload.label) cached=\(useCached)")
        #expect(probeResult.inventoryError == nil, "\(payload.label) cached=\(useCached)")
        #expect(
          probeResult.existingTorrentNamesByHash[v2Hash] != nil,
          "\(payload.label) cached=\(useCached)"
        )
        #expect(await transport.infoCount == 1, "\(payload.label) cached=\(useCached)")

        let review = MultiServerImportCoordinator.buildReview(
          source: source,
          drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
          probesByServerID: [
            qbtProfile.id: MultiServerImportServerProbe(
              profile: qbtProfile,
              isAvailable: true,
              sessionDownloadDir: "/downloads",
              isPTSafe: true,
              existingTorrentNamesByHash: probeResult.existingTorrentNamesByHash,
              inventoryError: probeResult.inventoryError,
              ambiguousInventoryError: probeResult.ambiguousInventoryError,
              identitySnapshot: probeResult.identitySnapshot
            )
          ],
          allServers: [qbtProfile],
          config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
        )
        #expect(
          review.targets[0].disposition == .skippedDuplicate,
          "\(payload.label) cached=\(useCached)"
        )
      }

      // Direct execute (e.g., TOCTOU after preflight) must also skip with zero mutations.
      let execTransport = QBTInventoryV2MockTransport(infoJSON: payload.json)
      let execBackend = QBittorrentBackend(profile: qbtProfile, transport: execTransport)
      let readyPlan = MultiServerImportCoordinator.buildReview(
        source: source,
        drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
        probesByServerID: [
          qbtProfile.id: MultiServerImportServerProbe(
            profile: qbtProfile,
            isAvailable: true,
            sessionDownloadDir: "/downloads",
            isPTSafe: true
          )
        ],
        allServers: [qbtProfile],
        config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
      )
      let outcome = await MultiServerImportCoordinator.execute(
        plan: readyPlan,
        config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
        dependencies: MultiServerImportDependencies(
          resolveServer: { _ in
            MultiServerImportResolvedServer(
              profile: qbtProfile,
              connectionGeneration: 0,
              isAvailable: true,
              backend: execBackend
            )
          },
          logStore: InMemoryBatchOperationLogStore()
        )
      ).targetOutcomes[0]
      #expect(outcome.status == .skipped, "\(payload.label)")
      #expect(outcome.failureCategory == .duplicate, "\(payload.label)")
      #expect(outcome.wasDuplicate == true, "\(payload.label)")
      #expect(outcome.resolvedTorrentID == payload.expectedResolvedID, "\(payload.label)")
      #expect(outcome.submissionAttemptCount == 0, "\(payload.label)")
      #expect(await execTransport.addCount == 0, "\(payload.label)")
      #expect(await execTransport.filePrioCount == 0, "\(payload.label)")
      #expect(await execTransport.startCount == 0, "\(payload.label)")
    }

    // 2. Ambiguous prefix/v2 collisions must block review (cannot be acknowledged) and fail
    //    closed in execute with zero add, priority, or start calls.
    let ambiguousPayloads: [(label: String, json: String)] = [
      ("missing-v2", "[{\"hash\":\"\(truncated)\",\"name\":\"Unknown\"}]"),
      (
        "empty-v2",
        "[{\"hash\":\"\(truncated)\",\"infohash_v1\":\"\",\"infohash_v2\":\"\",\"name\":\"Empty\"}]"
      ),
      (
        "whitespace-v2",
        """
        [{"hash":"\(truncated)","infohash_v1":"","infohash_v2":"   ","name":"Blank"}]
        """
      ),
      (
        "mismatched-v2-same-prefix",
        """
        [{
          "hash":"\(truncated)",
          "infohash_v1":"",
          "infohash_v2":"\(wrongV2SamePrefix)",
          "name":"Other"
        }]
        """
      ),
      (
        "full-v2-hash-mismatched-infohash-v2",
        """
        [{
          "hash":"\(v2Hash)",
          "infohash_v1":"",
          "infohash_v2":"\(wrongV2SamePrefix)",
          "name":"Other"
        }]
        """
      ),
      (
        "empty-hash-colliding-v1",
        """
        [{
          "hash":"",
          "infohash_v1":"\(truncated)",
          "infohash_v2":"",
          "name":"EmptyKeyCollision"
        }]
        """
      ),
      (
        "match-then-ambiguous",
        """
        [
          {"hash":"\(truncated)","infohash_v1":"","infohash_v2":"\(v2Hash)","name":"Match"},
          {
            "hash":"\(truncated)",
            "infohash_v1":"",
            "infohash_v2":"\(wrongV2SamePrefix)",
            "name":"Collision"
          }
        ]
        """
      ),
      (
        "ambiguous-then-match",
        """
        [
          {
            "hash":"\(truncated)",
            "infohash_v1":"",
            "infohash_v2":"\(wrongV2SamePrefix)",
            "name":"Collision"
          },
          {"hash":"\(truncated)","infohash_v1":"","infohash_v2":"\(v2Hash)","name":"Match"}
        ]
        """
      ),
    ]

    for payload in ambiguousPayloads {
      let probeTransport = QBTInventoryV2MockTransport(infoJSON: payload.json)
      let probeBackend = QBittorrentBackend(profile: qbtProfile, transport: probeTransport)
      let probeResult = await MultiServerImportCoordinator.probeInventory(
        profile: qbtProfile,
        backend: probeBackend,
        source: source,
        session: session,
        cachedSelectedStats: cachedStats,
        cachedSelectedTorrents: [cachedTruncatedTorrent]
      )
      #expect(probeResult.ambiguousInventoryError != nil, "\(payload.label)")
      #expect(probeResult.existingTorrentNamesByHash.isEmpty, "\(payload.label)")

      let review = MultiServerImportCoordinator.buildReview(
        source: source,
        drafts: [
          MultiServerImportTargetDraft(
            serverID: qbtProfile.id,
            pausedOverride: false,
            acknowledgedWarnings: [
              .duplicateCheckUnverified(detail: "Import could not be submitted.")
            ]
          )
        ],
        probesByServerID: [
          qbtProfile.id: MultiServerImportServerProbe(
            profile: qbtProfile,
            isAvailable: true,
            sessionDownloadDir: "/downloads",
            isPTSafe: true,
            ambiguousInventoryError: probeResult.ambiguousInventoryError
          )
        ],
        allServers: [qbtProfile],
        config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
      )
      if case .blocked = review.targets[0].disposition {
      } else {
        Issue.record("Expected blocked disposition for \(payload.label)")
      }
      #expect(
        review.targets[0].warnings.contains {
          if case .ambiguousDuplicateHash = $0 { return true }
          return false
        },
        "\(payload.label)"
      )

      let execTransport = QBTInventoryV2MockTransport(infoJSON: payload.json)
      let execBackend = QBittorrentBackend(profile: qbtProfile, transport: execTransport)
      let readyPlan = MultiServerImportCoordinator.buildReview(
        source: source,
        drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
        probesByServerID: [
          qbtProfile.id: MultiServerImportServerProbe(
            profile: qbtProfile,
            isAvailable: true,
            sessionDownloadDir: "/downloads",
            isPTSafe: true
          )
        ],
        allServers: [qbtProfile],
        config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
      )
      let outcome = await MultiServerImportCoordinator.execute(
        plan: readyPlan,
        config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
        dependencies: MultiServerImportDependencies(
          resolveServer: { _ in
            MultiServerImportResolvedServer(
              profile: qbtProfile,
              connectionGeneration: 0,
              isAvailable: true,
              backend: execBackend
            )
          },
          logStore: InMemoryBatchOperationLogStore()
        )
      ).targetOutcomes[0]
      #expect(outcome.status == .failed, "\(payload.label)")
      #expect(outcome.failureCategory == .validation, "\(payload.label)")
      #expect(outcome.submissionAttemptCount == 0, "\(payload.label)")
      #expect(await execTransport.addCount == 0, "\(payload.label)")
      #expect(await execTransport.filePrioCount == 0, "\(payload.label)")
      #expect(await execTransport.startCount == 0, "\(payload.label)")
    }

    // 3. Baseline identity mismatch is checked before returning duplicate match in execute.
    let mismatchBaseline = ServerIdentitySnapshot(
      engine: .qbittorrent,
      daemonVersion: "5.2.2",
      downloadDir: "/completely-different-daemon",
      torrentCount: 1,
      sampleInfoHashes: [String(repeating: "e", count: 40)]
    )
    let mismatchTransport = QBTInventoryV2MockTransport(
      infoJSON: """
        [{
          "hash":"\(truncated)",
          "infohash_v1":"",
          "infohash_v2":"\(v2Hash)",
          "name":"Existing"
        }]
        """
    )
    let mismatchBackend = QBittorrentBackend(profile: qbtProfile, transport: mismatchTransport)
    let mismatchPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: qbtProfile.id, pausedOverride: false)],
      probesByServerID: [
        qbtProfile.id: MultiServerImportServerProbe(
          profile: qbtProfile,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          identitySnapshot: mismatchBaseline,
          baselineIdentity: mismatchBaseline
        )
      ],
      allServers: [qbtProfile],
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false)
    )
    #expect(mismatchPlan.targets[0].disposition == .ready)
    let mismatchOutcome = await MultiServerImportCoordinator.execute(
      plan: mismatchPlan,
      config: MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: false),
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtProfile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: mismatchBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(mismatchOutcome.status == .failed)
    #expect(mismatchOutcome.failureCategory == .staleTarget)
    #expect(mismatchOutcome.submissionAttemptCount == 0)
    #expect(await mismatchTransport.infoCount == 1)
    #expect(await mismatchTransport.addCount == 0)
    #expect(await mismatchTransport.filePrioCount == 0)
    #expect(await mismatchTransport.startCount == 0)
  }

  @Test("qBittorrent hybrid torrent matches v2 truncated ID and rejects v2 prefix collision")
  func qBittorrentHybridV2InventoryCheck() async throws {
    let torrentData = Self.makeHybridV2BencodedTorrent()
    let parsed = try TorrentFileParser.parse(data: torrentData)
    let v1Hash = try #require(parsed.infoHash?.lowercased())
    let v2Hash = try #require(parsed.hybridInfoHashV2?.lowercased())
    #expect(v1Hash.count == 40)
    #expect(v2Hash.count == 64)
    let v2Prefix = String(v2Hash.prefix(40))
    let wrongV2 = String(v2Hash.prefix(63)) + (v2Hash.hasSuffix("0") ? "1" : "0")
    let source = MultiServerImportSource.torrentFile(metadata: parsed, selectedFileIndices: [0])
    let qbtProfile = ServerProfile(
      id: UUID(),
      name: "qBT Hybrid",
      host: "qbt-hybrid.example.org",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let session = SessionConfig(
      version: "5.2.2",
      rpcVersion: 2,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )

    let matchTransport = QBTInventoryV2MockTransport(
      infoJSON: """
        [{
          "hash":"\(v2Prefix)",
          "infohash_v1":"",
          "infohash_v2":"\(v2Hash)",
          "name":"Hybrid v2"
        }]
        """
    )
    let matchProbe = await MultiServerImportCoordinator.probeInventory(
      profile: qbtProfile,
      backend: QBittorrentBackend(profile: qbtProfile, transport: matchTransport),
      source: source,
      session: session
    )
    #expect(matchProbe.existingTorrentNamesByHash[v2Hash] == "Hybrid v2")
    #expect(matchProbe.ambiguousInventoryError == nil)

    let collisionTransport = QBTInventoryV2MockTransport(
      infoJSON: """
        [{
          "hash":"\(v2Prefix)",
          "infohash_v1":"",
          "infohash_v2":"\(wrongV2)",
          "name":"Collision"
        }]
        """
    )
    let collisionProbe = await MultiServerImportCoordinator.probeInventory(
      profile: qbtProfile,
      backend: QBittorrentBackend(profile: qbtProfile, transport: collisionTransport),
      source: source,
      session: session
    )
    #expect(collisionProbe.existingTorrentNamesByHash.isEmpty)
    #expect(collisionProbe.ambiguousInventoryError != nil)
  }

  private static func makeTwoFileBencodedTorrent() -> Data {
    let pieces = String(repeating: "a", count: 20)
    let info =
      "d5:filesl"
      + "d6:lengthi1024e4:pathl9:movie.mkvee"
      + "d6:lengthi512e4:pathl10:sample.mkvee"
      + "e4:name15:Example-Release12:piece lengthi16384e6:pieces20:\(pieces)7:privatei1ee"
    let root = "d8:announce27:https://tracker.example/ann4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makePureV2TwoFileBencodedTorrent() -> Data {
    let rootA = String(repeating: "1", count: 32)
    let rootB = String(repeating: "2", count: 32)
    let fileTree =
      "d5:A.bind0:d6:lengthi16384e11:pieces root32:\(rootA)ee"
      + "5:B.bind0:d6:lengthi16384e11:pieces root32:\(rootB)eee"
    let info =
      "d9:file tree\(fileTree)"
      + "12:meta versioni2e"
      + "4:name10:Example-v2"
      + "12:piece lengthi16384e"
      + "7:privatei1ee"
    let root = "d8:announce27:https://tracker.example/ann4:info\(info)12:piece layersdee"
    return Data(root.utf8)
  }

  @Test("Reviewed identity binds execution even without baseline and blocks lost verification")
  func reviewedIdentityBindingAndLostVerification() async throws {
    let txServer = Self.makeServer(name: "Proxy TX", host: "proxy.example.org", port: 9091)
    let qbtServer = Self.makeServer(
      name: "Proxy qBT",
      host: "qbt-proxy.example.org",
      port: 8080,
      engine: .qbittorrent,
      rpcPath: "/api/v2"
    )
    let hashA = String(repeating: "a", count: 40)
    let hashB = String(repeating: "b", count: 40)
    let hashC = String(repeating: "c", count: 40)
    let snapshotA = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [hashA]
    )
    let emptyA = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/a",
      torrentCount: 0,
      sampleInfoHashes: []
    )
    let emptyB = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/b",
      torrentCount: 0,
      sampleInfoHashes: []
    )
    let emptyC = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/c",
      torrentCount: 0,
      sampleInfoHashes: []
    )
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "d", count: 40))&dn=BindingTest"
      )
    )
    let config = MultiServerImportConfig(ptSafeModeEnabled: false, defaultPaused: true)

    // 1. No historical baseline, populated reviewed identity A switched to disjoint B fails closed.
    let txDisjointBackend = ImportMockBackend(
      profile: txServer,
      summariesHandler: {
        [
          FleetTorrentSummary(
            id: TorrentID(hashB),
            name: "Daemon B",
            status: .seed,
            percentDone: 1.0,
            totalSize: 1024,
            rateDownload: 0,
            rateUpload: 0,
            hasError: false
          )
        ]
      }
    )
    let noBaselinePlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: txServer.id)],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          identitySnapshot: snapshotA,
          baselineIdentity: nil
        )
      ],
      allServers: [txServer],
      config: config
    )
    #expect(noBaselinePlan.targets[0].identityStatus == .noBaseline)
    #expect(noBaselinePlan.targets[0].baselineIdentity == nil)
    #expect(noBaselinePlan.targets[0].reviewedIdentity == snapshotA)

    let txDisjointOutcome = await MultiServerImportCoordinator.execute(
      plan: noBaselinePlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txServer,
            connectionGeneration: 0,
            isAvailable: true,
            backend: txDisjointBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(txDisjointOutcome.status == .failed)
    #expect(txDisjointOutcome.failureCategory == .staleTarget)
    #expect(txDisjointOutcome.submissionAttemptCount == 0)
    #expect(await txDisjointBackend.addCalls.count == 0)

    // 2. qBittorrent v2/hybrid torrent with no historical baseline also checks reviewed identity.
    let v2Parsed = try TorrentFileParser.parse(data: Self.makeHybridV2BencodedTorrent())
    let v2Hash = try #require(v2Parsed.hybridInfoHashV2?.lowercased())
    let v2Source = MultiServerImportSource.torrentFile(
      metadata: v2Parsed,
      selectedFileIndices: [0]
    )
    let qbtSnapshotA = ServerIdentitySnapshot(
      engine: .qbittorrent,
      daemonVersion: "5.2.2",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [hashA]
    )
    let qbtDisjointTransport = QBTInventoryV2MockTransport(
      infoJSON: """
        [{
          "hash":"\(hashB)",
          "infohash_v1":"\(hashB)",
          "infohash_v2":"",
          "name":"Daemon B Item"
        },
        {
          "hash":"\(String(v2Hash.prefix(40)))",
          "infohash_v1":"",
          "infohash_v2":"\(v2Hash)",
          "name":"Duplicate on Wrong Daemon"
        }]
        """
    )
    let qbtDisjointBackend = QBittorrentBackend(
      profile: qbtServer,
      transport: qbtDisjointTransport
    )
    let qbtPlan = MultiServerImportCoordinator.buildReview(
      source: v2Source,
      drafts: [MultiServerImportTargetDraft(serverID: qbtServer.id, pausedOverride: true)],
      probesByServerID: [
        qbtServer.id: MultiServerImportServerProbe(
          profile: qbtServer,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          identitySnapshot: qbtSnapshotA,
          baselineIdentity: nil
        )
      ],
      allServers: [qbtServer],
      config: config
    )
    #expect(qbtPlan.targets[0].reviewedIdentity == qbtSnapshotA)
    let qbtOutcome = await MultiServerImportCoordinator.execute(
      plan: qbtPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: qbtServer,
            connectionGeneration: 0,
            isAvailable: true,
            backend: qbtDisjointBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(qbtOutcome.status == .failed)
    #expect(qbtOutcome.failureCategory == .staleTarget)
    #expect(qbtOutcome.submissionAttemptCount == 0)
    #expect(await qbtDisjointTransport.infoCount == 1)
    #expect(await qbtDisjointTransport.addCount == 0)
    #expect(await qbtDisjointTransport.filePrioCount == 0)
    #expect(await qbtDisjointTransport.startCount == 0)

    // 3. Previously verified target that becomes uncertain fails closed (loss of verification).
    let uncertainPlan = MultiServerImportReviewPlan(
      source: source,
      createdAt: Date(),
      targets: [
        MultiServerImportTargetReview(
          serverID: txServer.id,
          serverName: txServer.name,
          engine: txServer.engine,
          displayAddress: txServer.activeDisplayAddress,
          endpointDedupKey: MultiServerImportCoordinator.canonicalEndpointDeduplicationKey(
            for: txServer.activeEndpoint,
            engine: txServer.engine
          ),
          connectionGeneration: 0,
          connectionToken: txServer.fleetConnectionToken,
          binding: nil,
          isAdditionalCopy: false,
          targetPath: "/a",
          targetPathSource: .sessionDefault,
          availableSpace: .unknown(reason: nil),
          supportsCategories: false,
          effectiveCategory: nil,
          availableCategories: [],
          categoriesLoaded: false,
          supportsLabels: true,
          effectiveLabels: [],
          fileSelectionSummary: "All files",
          hasFileMetadata: false,
          unwantedFileIndices: [],
          proposedPaused: true,
          ptSafeStatus: .verifiedSafe,
          identityStatus: .verified(overlapCount: 1),
          baselineIdentity: emptyA,
          reviewedIdentity: emptyA,
          warnings: [],
          disposition: .ready,
          requiresReviewAcknowledgement: false,
          reviewAcknowledged: false
        )
      ],
      globalWarnings: []
    )
    let uncertainBackend = ImportMockBackend(profile: txServer)
    let uncertainOutcome = await MultiServerImportCoordinator.execute(
      plan: uncertainPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txServer,
            connectionGeneration: 0,
            isAvailable: true,
            identitySnapshot: emptyB,
            backend: uncertainBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(uncertainOutcome.status == .failed)
    #expect(uncertainOutcome.failureCategory == .unverifiedTarget)
    #expect(uncertainOutcome.submissionAttemptCount == 0)
    #expect(await uncertainBackend.addCalls.count == 0)

    // 4. Verified target with no retained expected identities also fails closed.
    let missingExpectedPlan = MultiServerImportReviewPlan(
      source: source,
      createdAt: Date(),
      targets: [
        MultiServerImportTargetReview(
          serverID: txServer.id,
          serverName: txServer.name,
          engine: txServer.engine,
          displayAddress: txServer.activeDisplayAddress,
          endpointDedupKey: MultiServerImportCoordinator.canonicalEndpointDeduplicationKey(
            for: txServer.activeEndpoint,
            engine: txServer.engine
          ),
          connectionGeneration: 0,
          connectionToken: txServer.fleetConnectionToken,
          binding: nil,
          isAdditionalCopy: false,
          targetPath: "/a",
          targetPathSource: .sessionDefault,
          availableSpace: .unknown(reason: nil),
          supportsCategories: false,
          effectiveCategory: nil,
          availableCategories: [],
          categoriesLoaded: false,
          supportsLabels: true,
          effectiveLabels: [],
          fileSelectionSummary: "All files",
          hasFileMetadata: false,
          unwantedFileIndices: [],
          proposedPaused: true,
          ptSafeStatus: .verifiedSafe,
          identityStatus: .verified(overlapCount: 1),
          baselineIdentity: nil,
          reviewedIdentity: nil,
          warnings: [],
          disposition: .ready,
          requiresReviewAcknowledgement: false,
          reviewAcknowledged: false
        )
      ],
      globalWarnings: []
    )
    let missingExpectedBackend = ImportMockBackend(profile: txServer)
    let missingExpectedOutcome = await MultiServerImportCoordinator.execute(
      plan: missingExpectedPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txServer,
            connectionGeneration: 0,
            isAvailable: true,
            backend: missingExpectedBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(missingExpectedOutcome.status == .failed)
    #expect(missingExpectedOutcome.failureCategory == .unverifiedTarget)
    #expect(missingExpectedOutcome.submissionAttemptCount == 0)
    #expect(await missingExpectedBackend.addCalls.count == 0)

    // 5. Verified target overlapping baseline but disjoint from reviewed snapshot fails closed.
    let baselineAB = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/downloads",
      torrentCount: 2,
      sampleInfoHashes: [hashA, hashB]
    )
    let liveOnlyB = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.5",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [hashB]
    )
    let splitPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: txServer.id)],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/downloads",
          isPTSafe: true,
          identitySnapshot: snapshotA,
          baselineIdentity: baselineAB
        )
      ],
      allServers: [txServer],
      config: config
    )
    #expect(splitPlan.targets[0].identityStatus == .verified(overlapCount: 1))
    let splitBackend = ImportMockBackend(profile: txServer)
    let splitOutcome = await MultiServerImportCoordinator.execute(
      plan: splitPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txServer,
            connectionGeneration: 0,
            isAvailable: true,
            identitySnapshot: liveOnlyB,
            backend: splitBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(splitOutcome.status == .failed)
    #expect(splitOutcome.failureCategory == .staleTarget)
    #expect(splitOutcome.submissionAttemptCount == 0)
    #expect(await splitBackend.addCalls.count == 0)

    // 6. Empty reviewed daemon with no baseline rejects switch to populated B, diff dir, or blank.
    let emptyBlank = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "",
      downloadDir: "",
      torrentCount: 0,
      sampleInfoHashes: []
    )
    let emptyPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: txServer.id)],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/a",
          isPTSafe: true,
          identitySnapshot: emptyA,
          baselineIdentity: nil
        )
      ],
      allServers: [txServer],
      config: config
    )
    for drifted in [snapshotA, emptyB, emptyBlank] {
      let driftBackend = ImportMockBackend(profile: txServer)
      let outcome = await MultiServerImportCoordinator.execute(
        plan: emptyPlan,
        config: config,
        dependencies: MultiServerImportDependencies(
          resolveServer: { _ in
            MultiServerImportResolvedServer(
              profile: txServer,
              connectionGeneration: 0,
              isAvailable: true,
              identitySnapshot: drifted,
              backend: driftBackend
            )
          },
          logStore: InMemoryBatchOperationLogStore()
        )
      ).targetOutcomes[0]
      #expect(outcome.status == .failed)
      #expect(outcome.failureCategory == .staleTarget)
      #expect(outcome.submissionAttemptCount == 0)
      #expect(await driftBackend.addCalls.count == 0)
    }

    // 6b. Acknowledged emptyA -> emptyA baseline still rejects drift to blank metadata.
    let unackSameEmpty = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: txServer.id)],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/a",
          isPTSafe: true,
          identitySnapshot: emptyA,
          baselineIdentity: emptyA
        )
      ],
      allServers: [txServer],
      config: config
    )
    let sameEmptyAckWarnings = Set(
      unackSameEmpty.targets[0].warnings.filter { $0.severity == .requiresReview }
    )
    let ackSameEmptyPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [
        MultiServerImportTargetDraft(
          serverID: txServer.id,
          acknowledgedWarnings: sameEmptyAckWarnings
        )
      ],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/a",
          isPTSafe: true,
          identitySnapshot: emptyA,
          baselineIdentity: emptyA
        )
      ],
      allServers: [txServer],
      config: config
    )
    let sameEmptyBlankBackend = ImportMockBackend(profile: txServer)
    let sameEmptyBlankOutcome = await MultiServerImportCoordinator.execute(
      plan: ackSameEmptyPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txServer,
            connectionGeneration: 0,
            isAvailable: true,
            identitySnapshot: emptyBlank,
            backend: sameEmptyBlankBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(sameEmptyBlankOutcome.status == .failed)
    #expect(sameEmptyBlankOutcome.failureCategory == .staleTarget)
    #expect(sameEmptyBlankOutcome.submissionAttemptCount == 0)
    #expect(await sameEmptyBlankBackend.addCalls.count == 0)

    // 7. Acknowledged uncertain baseline (emptyA -> emptyB) proceeds on emptyB, blocks on C/blank.
    let unackEmpty = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [MultiServerImportTargetDraft(serverID: txServer.id)],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/b",
          isPTSafe: true,
          identitySnapshot: emptyB,
          baselineIdentity: emptyA
        )
      ],
      allServers: [txServer],
      config: config
    )
    let ackWarnings = Set(unackEmpty.targets[0].warnings.filter { $0.severity == .requiresReview })
    #expect(!ackWarnings.isEmpty)
    let ackEmptyPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [
        MultiServerImportTargetDraft(
          serverID: txServer.id,
          acknowledgedWarnings: ackWarnings
        )
      ],
      probesByServerID: [
        txServer.id: MultiServerImportServerProbe(
          profile: txServer,
          isAvailable: true,
          sessionDownloadDir: "/b",
          isPTSafe: true,
          identitySnapshot: emptyB,
          baselineIdentity: emptyA
        )
      ],
      allServers: [txServer],
      config: config
    )
    #expect(ackEmptyPlan.targets[0].disposition == .ready)

    let sameEmptyBBackend = ImportMockBackend(profile: txServer)
    let allowedOutcome = await MultiServerImportCoordinator.execute(
      plan: ackEmptyPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txServer,
            connectionGeneration: 0,
            isAvailable: true,
            identitySnapshot: emptyB,
            backend: sameEmptyBBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
    #expect(allowedOutcome.status == .confirmed)
    #expect(await sameEmptyBBackend.addCalls.count == 1)

    for swapped in [emptyC, emptyBlank] {
      let swappedBackend = ImportMockBackend(profile: txServer)
      let blockedOutcome = await MultiServerImportCoordinator.execute(
        plan: ackEmptyPlan,
        config: config,
        dependencies: MultiServerImportDependencies(
          resolveServer: { _ in
            MultiServerImportResolvedServer(
              profile: txServer,
              connectionGeneration: 0,
              isAvailable: true,
              identitySnapshot: swapped,
              backend: swappedBackend
            )
          },
          logStore: InMemoryBatchOperationLogStore()
        )
      ).targetOutcomes[0]
      #expect(blockedOutcome.status == .failed)
      #expect(blockedOutcome.failureCategory == .staleTarget)
      #expect(blockedOutcome.submissionAttemptCount == 0)
      #expect(await swappedBackend.addCalls.count == 0)
    }
  }

  private static func makeHybridV2BencodedTorrent() -> Data {
    let rootA = String(repeating: "3", count: 32)
    let pieces = String(repeating: "b", count: 20)
    let fileTree = "d5:A.bind0:d6:lengthi16384e11:pieces root32:\(rootA)eee"
    let info =
      "d9:file tree\(fileTree)"
      + "6:lengthi16384e"
      + "12:meta versioni2e"
      + "4:name14:Example-Hybrid"
      + "12:piece lengthi16384e"
      + "6:pieces20:\(pieces)"
      + "7:privatei1ee"
    let root = "d8:announce27:https://tracker.example/ann4:info\(info)12:piece layersdee"
    return Data(root.utf8)
  }

  @Test("Category override distinguishes inherit, clear, and set (#520)")
  func categoryOverrideModesDistinguished() async throws {
    let qbtInherit = ServerProfile(
      id: UUID(),
      name: "qBT Inherit",
      host: "qbt-inherit.example",
      port: 8080,
      engine: .qbittorrent
    )
    let qbtClear = ServerProfile(
      id: UUID(),
      name: "qBT Clear",
      host: "qbt-clear.example",
      port: 8080,
      engine: .qbittorrent
    )
    let qbtSet = ServerProfile(
      id: UUID(),
      name: "qBT Set",
      host: "qbt-set.example",
      port: 8080,
      engine: .qbittorrent
    )
    let qbtBlankSet = ServerProfile(
      id: UUID(),
      name: "qBT Blank",
      host: "qbt-blank.example",
      port: 8080,
      engine: .qbittorrent
    )
    let txCleared = ServerProfile(
      id: UUID(),
      name: "TX Clear",
      host: "tx-clear.example",
      port: 9091,
      engine: .transmission
    )
    let txInherited = ServerProfile(
      id: UUID(),
      name: "TX Inherit",
      host: "tx-inherit.example",
      port: 9091,
      engine: .transmission
    )
    let allServers = [qbtInherit, qbtClear, qbtSet, qbtBlankSet, txCleared, txInherited]
    let categories = [
      TorrentCategory(name: "Movies", savePath: "/downloads/movies"),
      TorrentCategory(name: "TV", savePath: "/downloads/tv"),
    ]
    var probes: [UUID: MultiServerImportServerProbe] = [:]
    for (offset, server) in allServers.enumerated() {
      probes[server.id] = MultiServerImportServerProbe(
        profile: server,
        connectionGeneration: UInt64(offset + 1),
        isAvailable: true,
        sessionDownloadDir: "/downloads/\(offset)",
        isPTSafe: true,
        supportedCategories: server.capabilities.supportsCategories ? categories : [],
        categoriesLoaded: server.capabilities.supportsCategories
      )
    }

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "c", count: 40))&dn=Example"
      )
    )
    let drafts = [
      MultiServerImportTargetDraft(serverID: qbtInherit.id, categoryOverride: .inherit),
      MultiServerImportTargetDraft(serverID: qbtClear.id, categoryOverride: .clear),
      MultiServerImportTargetDraft(serverID: qbtSet.id, categoryOverride: .set("  TV  ")),
      MultiServerImportTargetDraft(serverID: qbtBlankSet.id, categoryOverride: .set("   ")),
      MultiServerImportTargetDraft(serverID: txCleared.id, categoryOverride: .clear),
      MultiServerImportTargetDraft(serverID: txInherited.id, categoryOverride: .inherit),
    ]
    let config = MultiServerImportConfig(
      ptSafeModeEnabled: true,
      defaultPaused: false,
      defaultCategory: "Movies"
    )
    let plan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: drafts,
      probesByServerID: probes,
      allServers: allServers,
      config: config
    )

    let byID = Dictionary(uniqueKeysWithValues: plan.targets.map { ($0.serverID, $0) })
    #expect(byID[qbtInherit.id]?.effectiveCategory == "Movies")
    #expect(byID[qbtClear.id]?.effectiveCategory == nil)
    #expect(byID[qbtSet.id]?.effectiveCategory == "TV")
    #expect(byID[qbtBlankSet.id]?.effectiveCategory == nil)
    #expect(byID[txCleared.id]?.effectiveCategory == nil)
    #expect(byID[txInherited.id]?.effectiveCategory == nil)
    #expect(
      !(byID[txCleared.id]?.warnings.contains {
        if case .categoryUnsupported = $0 { return true }
        return false
      } ?? true)
    )
    #expect(
      byID[txInherited.id]?.warnings.contains {
        if case .categoryUnsupported(let category) = $0 { return category == "Movies" }
        return false
      } == true
    )

    let backends: [UUID: ImportMockBackend] = Dictionary(
      uniqueKeysWithValues: allServers.map { ($0.id, ImportMockBackend(profile: $0)) }
    )
    let generations: [UUID: UInt64] = Dictionary(
      uniqueKeysWithValues: allServers.enumerated().map { ($0.element.id, UInt64($0.offset + 1)) }
    )
    let deps = MultiServerImportDependencies(
      resolveServer: { id in
        guard let server = allServers.first(where: { $0.id == id }),
          let backend = backends[id],
          let generation = generations[id]
        else {
          return nil
        }
        return MultiServerImportResolvedServer(
          profile: server,
          connectionGeneration: generation,
          isAvailable: true,
          backend: backend
        )
      },
      logStore: InMemoryBatchOperationLogStore()
    )

    let executionPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [
        MultiServerImportTargetDraft(serverID: qbtInherit.id, categoryOverride: .inherit),
        MultiServerImportTargetDraft(serverID: qbtClear.id, categoryOverride: .clear),
        MultiServerImportTargetDraft(serverID: qbtSet.id, categoryOverride: .set("TV")),
      ],
      probesByServerID: probes,
      allServers: [qbtInherit, qbtClear, qbtSet],
      config: config
    )
    let result = await MultiServerImportCoordinator.execute(
      plan: executionPlan,
      config: config,
      dependencies: deps
    )
    #expect(result.totalCounts.confirmed == 3)
    #expect(await backends[qbtInherit.id]?.addCalls.first?.category == "Movies")
    #expect(await backends[qbtClear.id]?.addCalls.first?.category == nil)
    #expect(await backends[qbtSet.id]?.addCalls.first?.category == "TV")
  }

  @Test(
    "Mixed-capability import discloses unsupported labels and preserves supported labels (#535)")
  func mixedCapabilityLabelDisclosureAndDelivery() async throws {
    let txV17 = ServerProfile(
      id: UUID(),
      name: "TX 17",
      host: "tx17.example",
      port: 9091,
      engine: .transmission
    )
    let qbt = ServerProfile(
      id: UUID(),
      name: "qBT",
      host: "qbt.example",
      port: 8080,
      engine: .qbittorrent
    )
    let txV15 = ServerProfile(
      id: UUID(),
      name: "TX 15",
      host: "tx15.example",
      port: 9091,
      engine: .transmission
    )
    let txV15Cleared = ServerProfile(
      id: UUID(),
      name: "TX 15 Cleared",
      host: "tx15-clear.example",
      port: 9091,
      engine: .transmission
    )
    let txEmptyLabels = ServerProfile(
      id: UUID(),
      name: "TX Empty",
      host: "tx-empty.example",
      port: 9091,
      engine: .transmission
    )
    let allServers = [txV17, qbt, txV15, txV15Cleared, txEmptyLabels]
    let probes: [UUID: MultiServerImportServerProbe] = [
      txV17.id: MultiServerImportServerProbe(
        profile: txV17,
        connectionGeneration: 1,
        isAvailable: true,
        sessionDownloadDir: "/downloads/tx17",
        isPTSafe: true,
        supportsLabels: true
      ),
      qbt.id: MultiServerImportServerProbe(
        profile: qbt,
        connectionGeneration: 2,
        isAvailable: true,
        sessionDownloadDir: "/downloads/qbt",
        isPTSafe: true,
        supportsLabels: true
      ),
      txV15.id: MultiServerImportServerProbe(
        profile: txV15,
        connectionGeneration: 3,
        isAvailable: true,
        sessionDownloadDir: "/downloads/tx15",
        isPTSafe: true,
        supportsLabels: false
      ),
      txV15Cleared.id: MultiServerImportServerProbe(
        profile: txV15Cleared,
        connectionGeneration: 4,
        isAvailable: true,
        sessionDownloadDir: "/downloads/tx15-clear",
        isPTSafe: true,
        supportsLabels: false
      ),
      txEmptyLabels.id: MultiServerImportServerProbe(
        profile: txEmptyLabels,
        connectionGeneration: 5,
        isAvailable: true,
        sessionDownloadDir: "/downloads/tx-empty",
        isPTSafe: true,
        supportsLabels: true
      ),
    ]

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "d", count: 40))&dn=LabelsTest"
      )
    )
    let drafts = [
      MultiServerImportTargetDraft(serverID: txV17.id),
      MultiServerImportTargetDraft(serverID: qbt.id),
      MultiServerImportTargetDraft(serverID: txV15.id),
      MultiServerImportTargetDraft(serverID: txV15Cleared.id, labelsOverride: []),
      MultiServerImportTargetDraft(serverID: txEmptyLabels.id, labelsOverride: []),
    ]
    let config = MultiServerImportConfig(
      ptSafeModeEnabled: true,
      defaultPaused: false,
      defaultLabels: ["PT", "Movies"]
    )
    let plan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: drafts,
      probesByServerID: probes,
      allServers: allServers,
      config: config
    )
    let byID = Dictionary(uniqueKeysWithValues: plan.targets.map { ($0.serverID, $0) })

    let v17Target = try #require(byID[txV17.id])
    let qbtTarget = try #require(byID[qbt.id])
    let v15Target = try #require(byID[txV15.id])
    let v15ClearedTarget = try #require(byID[txV15Cleared.id])
    let emptyTarget = try #require(byID[txEmptyLabels.id])

    #expect(v17Target.supportsLabels == true)
    #expect(v17Target.effectiveLabels == ["PT", "Movies"])
    #expect(v17Target.localizedLabelsSummary == "PT, Movies")
    #expect(
      !v17Target.warnings.contains {
        if case .labelsUnsupported = $0 { return true }
        return false
      }
    )

    #expect(qbtTarget.supportsLabels == true)
    #expect(qbtTarget.effectiveLabels == ["PT", "Movies"])
    #expect(qbtTarget.localizedLabelsSummary == "PT, Movies")

    #expect(v15Target.supportsLabels == false)
    #expect(v15Target.effectiveLabels.isEmpty)
    #expect(
      v15Target.warnings.contains(.labelsUnsupported(requestedLabels: ["PT", "Movies"]))
    )
    let droppedWarning = MultiServerImportWarning.labelsUnsupported(
      requestedLabels: ["PT", "Movies"]
    )
    #expect(droppedWarning.severity == .warning)

    L10n.withLanguageMode(.english) {
      #expect(v15Target.localizedLabelsSummary == "Unsupported")
      #expect(emptyTarget.localizedLabelsSummary == "None")
      #expect(
        droppedWarning.localizedDescription
          == "Labels (PT, Movies) are not supported by this server and will be omitted."
      )
    }
    L10n.withLanguageMode(.spanish) {
      #expect(droppedWarning.localizedDescription.contains("PT, Movies"))
      #expect(droppedWarning.localizedDescription.contains("etiquetas"))
    }
    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(droppedWarning.localizedDescription.contains("PT, Movies"))
      #expect(droppedWarning.localizedDescription.contains("标签"))
    }

    // Explicitly clearing labels on an RPC 15 target suppresses the warning.
    #expect(
      !v15ClearedTarget.warnings.contains {
        if case .labelsUnsupported = $0 { return true }
        return false
      }
    )

    // Execution delivers labels only to supported targets.
    let backends: [UUID: ImportMockBackend] = [
      txV17.id: ImportMockBackend(
        profile: txV17,
        sessionConfig: SessionConfig(
          rpcVersion: 17,
          dhtEnabled: false,
          pexEnabled: false,
          lpdEnabled: false
        )
      ),
      qbt.id: ImportMockBackend(
        profile: qbt,
        sessionConfig: SessionConfig(
          rpcVersion: 0,
          dhtEnabled: false,
          pexEnabled: false,
          lpdEnabled: false
        )
      ),
      txV15.id: ImportMockBackend(
        profile: txV15,
        sessionConfig: SessionConfig(
          rpcVersion: 15,
          dhtEnabled: false,
          pexEnabled: false,
          lpdEnabled: false
        )
      ),
    ]
    let generations: [UUID: UInt64] = [txV17.id: 1, qbt.id: 2, txV15.id: 3]
    let execPlan = MultiServerImportReviewPlan(
      source: source,
      targets: [v17Target, qbtTarget, v15Target],
      globalWarnings: plan.globalWarnings
    )
    let result = await MultiServerImportCoordinator.execute(
      plan: execPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { id in
          guard let server = allServers.first(where: { $0.id == id }),
            let backend = backends[id],
            let generation = generations[id]
          else {
            return nil
          }
          return MultiServerImportResolvedServer(
            profile: server,
            connectionGeneration: generation,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )
    #expect(result.totalCounts.confirmed == 3)
    #expect(await backends[txV17.id]?.addCalls.first?.labels == ["PT", "Movies"])
    #expect(await backends[qbt.id]?.addCalls.first?.labels == ["PT", "Movies"])
    #expect(await backends[txV15.id]?.addCalls.first?.labels == [])
  }

  @Test("Tracker profile labels warn on RPC 15 and execution downgrade reports skipped labels")
  func trackerLabelsWarningAndExecutionDowngradeDisclosure() async throws {
    let txV15 = ServerProfile(
      id: UUID(),
      name: "TX 15",
      host: "tx15-tracker.example",
      port: 9091,
      engine: .transmission
    )
    let txDowngraded = ServerProfile(
      id: UUID(),
      name: "TX Downgraded",
      host: "tx-downgrade.example",
      port: 9091,
      engine: .transmission
    )
    let trackerProfile = TrackerProfile(
      displayName: "Alpha",
      hostRules: [TrackerHostRule(host: "tracker.alpha.example")],
      serverID: txV15.id,
      labels: ["SiteTag"]
    )
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))"
          + "&dn=TrackerLabeled&tr=https%3A%2F%2Ftracker.alpha.example%2Fannounce"
      )
    )
    let config = MultiServerImportConfig(
      ptSafeModeEnabled: true,
      trackerProfiles: [trackerProfile],
      defaultPaused: false
    )
    let probes: [UUID: MultiServerImportServerProbe] = [
      txV15.id: MultiServerImportServerProbe(
        profile: txV15,
        connectionGeneration: 1,
        isAvailable: true,
        sessionDownloadDir: "/downloads/v15",
        isPTSafe: true,
        supportsLabels: false
      ),
      txDowngraded.id: MultiServerImportServerProbe(
        profile: txDowngraded,
        connectionGeneration: 2,
        isAvailable: true,
        sessionDownloadDir: "/downloads/down",
        isPTSafe: true,
        supportsLabels: true
      ),
    ]
    let plan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [
        MultiServerImportTargetDraft(serverID: txV15.id),
        MultiServerImportTargetDraft(serverID: txDowngraded.id),
      ],
      probesByServerID: probes,
      allServers: [txV15, txDowngraded],
      config: config
    )
    let v15Target = try #require(plan.targets.first { $0.serverID == txV15.id })
    #expect(v15Target.effectiveLabels.isEmpty)
    #expect(v15Target.warnings.contains(.labelsUnsupported(requestedLabels: ["SiteTag"])))

    // Simulate a server that advertised RPC 17 during review but reports RPC 15 during execution.
    let downgradedTarget = try #require(plan.targets.first { $0.serverID == txDowngraded.id })
    #expect(downgradedTarget.effectiveLabels == ["SiteTag"])
    let downgradedBackend = ImportMockBackend(
      profile: txDowngraded,
      sessionConfig: SessionConfig(
        rpcVersion: 15,
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    )
    let execPlan = MultiServerImportReviewPlan(
      source: source,
      targets: [downgradedTarget],
      globalWarnings: []
    )
    let result = await MultiServerImportCoordinator.execute(
      plan: execPlan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: txDowngraded,
            connectionGeneration: 2,
            isAvailable: true,
            backend: downgradedBackend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    )
    let outcome = try #require(result.targetOutcomes.first)
    #expect(outcome.status == .confirmed)
    #expect(await downgradedBackend.addCalls.first?.labels == [])
    #expect(outcome.redactedMessage.contains("SiteTag"))
    #expect(outcome.redactedMessage.contains("RPC v15"))

    // Ensure sensitive labels are redacted in warning descriptions and summaries.
    let secretLabel = "https://tracker.example/1234567890abcdef1234567890abcdef/announce"
    let redactedWarning = MultiServerImportWarning.labelsUnsupported(
      requestedLabels: [secretLabel]
    )
    #expect(!redactedWarning.localizedDescription.contains("1234567890abcdef1234567890abcdef"))
    let redactedTarget = MultiServerImportTargetReview(
      serverID: UUID(),
      serverName: "Redacted",
      engine: .transmission,
      displayAddress: "tx.example:9091",
      endpointDedupKey: "transmission|tx.example:9091",
      connectionGeneration: 1,
      connectionToken: "token",
      binding: nil,
      isAdditionalCopy: false,
      targetPath: "/downloads",
      targetPathSource: .sessionDefault,
      availableSpace: .unknown(reason: nil),
      supportsCategories: false,
      effectiveCategory: nil,
      availableCategories: [],
      categoriesLoaded: false,
      supportsLabels: true,
      effectiveLabels: [secretLabel],
      fileSelectionSummary: "All files",
      hasFileMetadata: false,
      unwantedFileIndices: [],
      proposedPaused: true,
      ptSafeStatus: .verifiedSafe,
      identityStatus: .noBaseline,
      baselineIdentity: nil,
      warnings: [],
      disposition: .ready,
      requiresReviewAcknowledgement: false,
      reviewAcknowledged: false
    )
    #expect(!redactedTarget.localizedLabelsSummary.contains("1234567890abcdef1234567890abcdef"))
  }
}

private actor QBTInventoryV2MockTransport: RPCTransport {
  private let infoJSON: String
  private(set) var infoCount = 0
  private(set) var addCount = 0
  private(set) var filePrioCount = 0
  private(set) var startCount = 0

  init(infoJSON: String) {
    self.infoJSON = infoJSON
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    if path.hasSuffix("/auth/login") {
      return try Self.httpResponse(
        url: url,
        status: 200,
        body: Data("Ok.".utf8),
        headers: ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/version") {
      return try Self.httpResponse(url: url, status: 200, body: Data("v5.2.2".utf8))
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try Self.httpResponse(url: url, status: 200, body: Data("2.11.4".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      let prefs = """
        {
          "dht":false,
          "pex":false,
          "lsd":false,
          "save_path":"/downloads",
          "alt_dl_limit":0,
          "alt_up_limit":0
        }
        """
      return try Self.httpResponse(url: url, status: 200, body: Data(prefs.utf8))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try Self.httpResponse(url: url, status: 200, body: Data("0".utf8))
    }
    if path.hasSuffix("/torrents/info") {
      infoCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data(infoJSON.utf8))
    }
    if path.hasSuffix("/torrents/add") {
      addCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data("Ok.".utf8))
    }
    if path.hasSuffix("/torrents/filePrio") {
      filePrioCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    if path.hasSuffix("/torrents/start") || path.hasSuffix("/torrents/resume") {
      startCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    return try Self.httpResponse(url: url, status: 200, body: Data("[]".utf8))
  }

  private static func httpResponse(
    url: URL,
    status: Int,
    body: Data,
    headers: [String: String] = ["Content-Type": "application/json"]
  ) throws -> (Data, URLResponse) {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}

private actor QBTPostAddGateTransport: RPCTransport {
  private let expectedHash: String
  private let return409OnAdd: Bool
  private let infoReturnsDuplicate: Bool
  private let infoDuplicateOnlyAfterAdd: Bool
  private let flipPolicyAfterAdd: (@Sendable () -> Void)?
  private let flipPolicyAfterFilePrio: (@Sendable () -> Void)?
  private(set) var addCount = 0
  private(set) var filePrioCount = 0
  private(set) var startCount = 0
  private(set) var infoCount = 0

  init(
    expectedHash: String,
    return409OnAdd: Bool = false,
    infoReturnsDuplicate: Bool = false,
    infoDuplicateOnlyAfterAdd: Bool = false,
    flipPolicyAfterAdd: (@Sendable () -> Void)? = nil,
    flipPolicyAfterFilePrio: (@Sendable () -> Void)? = nil
  ) {
    self.expectedHash = expectedHash
    self.return409OnAdd = return409OnAdd
    self.infoReturnsDuplicate = infoReturnsDuplicate
    self.infoDuplicateOnlyAfterAdd = infoDuplicateOnlyAfterAdd
    self.flipPolicyAfterAdd = flipPolicyAfterAdd
    self.flipPolicyAfterFilePrio = flipPolicyAfterFilePrio
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    if path.hasSuffix("/auth/login") {
      return try Self.httpResponse(
        url: url,
        status: 200,
        body: Data("Ok.".utf8),
        headers: ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try Self.httpResponse(url: url, status: 200, body: Data("2.11.0".utf8))
    }
    if path.hasSuffix("/torrents/add") {
      addCount += 1
      flipPolicyAfterAdd?()
      if return409OnAdd {
        return try Self.httpResponse(url: url, status: 409, body: Data("Conflict".utf8))
      }
      return try Self.httpResponse(url: url, status: 200, body: Data("Ok.".utf8))
    }
    if path.hasSuffix("/torrents/files") {
      let filesJSON = """
        [
          {
            "index": 0,
            "name": "Example-Release/movie.mkv",
            "size": 1024,
            "progress": 0,
            "priority": 1
          },
          {
            "index": 1,
            "name": "Example-Release/sample.mkv",
            "size": 512,
            "progress": 0,
            "priority": 1
          }
        ]
        """
      return try Self.httpResponse(url: url, status: 200, body: Data(filesJSON.utf8))
    }
    if path.hasSuffix("/torrents/filePrio") {
      filePrioCount += 1
      flipPolicyAfterFilePrio?()
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    if path.hasSuffix("/torrents/start") || path.hasSuffix("/torrents/resume") {
      startCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    if path.hasSuffix("/torrents/info") {
      infoCount += 1
      if infoReturnsDuplicate && (!infoDuplicateOnlyAfterAdd || addCount > 0) {
        let infoJSON = """
          [{"hash": "\(expectedHash)", "name": "Existing Release", "state": "pausedUP"}]
          """
        return try Self.httpResponse(url: url, status: 200, body: Data(infoJSON.utf8))
      }
      return try Self.httpResponse(url: url, status: 200, body: Data("[]".utf8))
    }
    return try Self.httpResponse(url: url, status: 200, body: Data("Ok.".utf8))
  }

  private static func httpResponse(
    url: URL,
    status: Int,
    body: Data,
    headers: [String: String] = [:]
  ) throws -> (Data, URLResponse) {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}

private actor QBTLoginGateTransport: RPCTransport {
  private let onLogin: @Sendable () -> Void
  private(set) var loginCount = 0
  private(set) var addCount = 0

  init(onLogin: @escaping @Sendable () -> Void) {
    self.onLogin = onLogin
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    if path.hasSuffix("/auth/login") {
      loginCount += 1
      onLogin()
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (Data("Ok.".utf8), response)
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try Self.httpResponse(url: url, body: Data("2.11.0".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      let prefs = """
        {
          "dht":true,
          "pex":false,
          "lsd":false,
          "save_path":"/downloads",
          "alt_dl_limit":0,
          "alt_up_limit":0
        }
        """
      return try Self.httpResponse(url: url, body: Data(prefs.utf8))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try Self.httpResponse(url: url, body: Data("0".utf8))
    }
    if path.hasSuffix("/torrents/info") {
      return try Self.httpResponse(url: url, body: Data("[]".utf8))
    }
    if path.hasSuffix("/torrents/add") {
      addCount += 1
    }
    return try Self.httpResponse(url: url, body: Data("Ok.".utf8))
  }

  private static func httpResponse(
    url: URL,
    body: Data
  ) throws -> (Data, URLResponse) {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: [:]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}

private final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var state = false
  var value: Bool { lock.withLock { state } }
  func set(_ next: Bool) { lock.withLock { state = next } }
}

private final class LockedServerIDList: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [UUID] = []
  var values: [UUID] { lock.withLock { items } }
  func append(_ id: UUID) { lock.withLock { items.append(id) } }
}
