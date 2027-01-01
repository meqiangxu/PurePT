import Foundation
import Testing

@testable import PurePTCore

private struct Issue610DaemonState: Sendable {
  let id: String
  let daemonVersion: String
  let downloadDir: String
  let hashes: [String]
}

private actor Issue610ProxyTransport: RPCTransport {
  private var activeState: Issue610DaemonState
  private var probeCounts: [String: Int] = [:]
  private var addCounts: [String: Int] = [:]
  private var probeWaiters:
    [UUID: (daemonID: String, afterCount: Int, continuation: CheckedContinuation<Bool, Never>)] =
      [:]

  init(initialState: Issue610DaemonState) {
    self.activeState = initialState
  }

  func switchDaemon(to state: Issue610DaemonState) {
    activeState = state
  }

  func probeCount(for daemonID: String) -> Int {
    probeCounts[daemonID, default: 0]
  }

  func addCount(for daemonID: String) -> Int {
    addCounts[daemonID, default: 0]
  }

  func waitForProbe(
    daemonID: String,
    afterCount: Int,
    timeout: Duration = .seconds(30)
  ) async -> Bool {
    if probeCounts[daemonID, default: 0] > afterCount {
      return true
    }
    let waiterID = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      await self?.finishWaiter(id: waiterID, result: false)
    }
    defer { timeoutTask.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if probeCounts[daemonID, default: 0] > afterCount {
          continuation.resume(returning: true)
          return
        }
        if Task.isCancelled {
          continuation.resume(returning: false)
          return
        }
        probeWaiters[waiterID] = (
          daemonID: daemonID,
          afterCount: afterCount,
          continuation: continuation
        )
      }
    } onCancel: {
      Task { [weak self] in
        await self?.finishWaiter(id: waiterID, result: false)
      }
    }
  }

  private func finishWaiter(id: UUID, result: Bool) {
    probeWaiters.removeValue(forKey: id)?.continuation.resume(returning: result)
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let bodyDict =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = bodyDict["method"] as? String ?? ""
    let args = bodyDict["arguments"] as? [String: Any] ?? [:]
    let state = activeState

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": false,
          "download-dir": state.downloadDir,
          "rpc-version": 17,
          "version": state.daemonVersion,
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": state.hashes.count,
          "uploadSpeed": 0,
        ],
      ]
    case "free-space":
      let queriedPath = args["path"] as? String ?? state.downloadDir
      payload = [
        "result": "success",
        "arguments": [
          "path": queriedPath,
          "size-bytes": 50_000_000_000,
        ],
      ]
    case "torrent-get":
      let nextCount = probeCounts[state.id, default: 0] + 1
      probeCounts[state.id] = nextCount
      let readyIDs = probeWaiters.compactMap { id, waiter in
        waiter.daemonID == state.id && nextCount > waiter.afterCount ? id : nil
      }
      for id in readyIDs {
        probeWaiters.removeValue(forKey: id)?.continuation.resume(returning: true)
      }
      let torrents: [[String: Any]] = state.hashes.enumerated().map { index, hash in
        [
          "id": index + 1,
          "name": "Torrent-\(state.id)-\(index)",
          "hashString": hash,
          "status": 6,
          "rateDownload": 0,
          "rateUpload": 0,
        ]
      }
      payload = [
        "result": "success",
        "arguments": ["torrents": torrents],
      ]
    case "torrent-add":
      addCounts[state.id, default: 0] += 1
      payload = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 999,
            "name": "Added Release",
            "hashString": String(repeating: "f", count: 40),
          ]
        ],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }
}

@Suite("Issue 610 No-Baseline Uncertain Multi-Server Target Tests")
struct Issue610NoBaselineUncertainTargetTests {
  private static func makeHash(prefix: String, index: Int) -> String {
    let suffix = String(format: "%04x", index)
    let padCount = max(0, 40 - prefix.count - suffix.count)
    return prefix + String(repeating: "0", count: padCount) + suffix
  }

  private static let sharedHash = makeHash(prefix: "0", index: 1)

  private static func makeHashes(prefix: String, count: Int, includeShared: Bool) -> [String] {
    var hashes: [String] = []
    if includeShared {
      hashes.append(sharedHash)
    }
    let remaining = count - hashes.count
    for index in 1...remaining {
      hashes.append(makeHash(prefix: prefix, index: index))
    }
    return hashes
  }

  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      name: "Remote Proxy",
      host: "proxy.example",
      port: 9091,
      engine: .transmission
    )
  }

  private static func makeSource() throws -> MultiServerImportSource {
    try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "f", count: 40))&dn=Issue610Test"
      )
    )
  }

  private static func makeConfig() -> MultiServerImportConfig {
    MultiServerImportConfig(
      ptSafeModeEnabled: true,
      defaultPaused: true,
      requestTimeout: 30
    )
  }

  private static func makeSnapshot(from state: Issue610DaemonState) -> ServerIdentitySnapshot {
    ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: state.daemonVersion,
      downloadDir: state.downloadDir,
      torrentCount: state.hashes.count,
      sampleInfoHashes: Set(state.hashes)
    )
  }

  private static func makePlan(
    profile: ServerProfile,
    source: MultiServerImportSource,
    config: MultiServerImportConfig,
    reviewed: ServerIdentitySnapshot,
    baseline: ServerIdentitySnapshot?,
    acknowledgedWarnings: Set<MultiServerImportWarning> = []
  ) -> MultiServerImportReviewPlan {
    MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: [
        MultiServerImportTargetDraft(
          serverID: profile.id,
          acknowledgedWarnings: acknowledgedWarnings
        )
      ],
      probesByServerID: [
        profile.id: MultiServerImportServerProbe(
          profile: profile,
          isAvailable: true,
          sessionDownloadDir: reviewed.downloadDir,
          isPTSafe: true,
          identitySnapshot: reviewed,
          baselineIdentity: baseline
        )
      ],
      allServers: [profile],
      config: config
    )
  }

  private static func execute(
    plan: MultiServerImportReviewPlan,
    profile: ServerProfile,
    backend: any TorrentBackend,
    config: MultiServerImportConfig
  ) async -> MultiServerImportTargetOutcome {
    await MultiServerImportCoordinator.execute(
      plan: plan,
      config: config,
      dependencies: MultiServerImportDependencies(
        resolveServer: { _ in
          MultiServerImportResolvedServer(
            profile: profile,
            connectionGeneration: 0,
            isAvailable: true,
            backend: backend
          )
        },
        logStore: InMemoryBatchOperationLogStore()
      )
    ).targetOutcomes[0]
  }

  @Test("No-baseline sparse overlap with conflicting dir blocks add after gated proxy swap")
  func noBaselineSparseOverlapWithConflictingDirBlocksAdd() async throws {
    let profile = Self.makeProfile()
    let source = try Self.makeSource()
    let config = Self.makeConfig()
    let daemonA = Issue610DaemonState(
      id: "A",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/daemon-a",
      hashes: Self.makeHashes(prefix: "a", count: 32, includeShared: true)
    )
    let daemonB = Issue610DaemonState(
      id: "B",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/daemon-b",
      hashes: Self.makeHashes(prefix: "b", count: 32, includeShared: true)
    )
    let snapshotA = Self.makeSnapshot(from: daemonA)
    let snapshotB = Self.makeSnapshot(from: daemonB)
    guard
      case .uncertain = ServerIdentityVerifier.compare(baseline: snapshotA, candidate: snapshotB)
    else {
      Issue.record("Expected .uncertain for 1/32 overlap with conflicting download directory")
      return
    }

    let transport = Issue610ProxyTransport(initialState: daemonA)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let sessionA = try await backend.getSession()

    let probesBefore = await transport.probeCount(for: "A")
    async let probeResult = MultiServerImportCoordinator.probeInventory(
      profile: profile,
      backend: backend,
      source: source,
      session: sessionA,
      timeout: 30
    )
    let sawDaemonAProbe = await transport.waitForProbe(
      daemonID: "A",
      afterCount: probesBefore,
      timeout: .seconds(30)
    )
    let inventoryProbe = await probeResult
    #expect(sawDaemonAProbe)
    #expect(inventoryProbe.identitySnapshot == snapshotA)

    let plan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: snapshotA,
      baseline: nil
    )
    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[0].identityStatus == .noBaseline)
    #expect(plan.targets[0].baselineIdentity == nil)
    #expect(plan.targets[0].reviewedIdentity == snapshotA)

    // Switch proxy behind the same address to daemon B (1/32 overlap, different download dir).
    await transport.switchDaemon(to: daemonB)
    let outcome = await Self.execute(plan: plan, profile: profile, backend: backend, config: config)
    #expect(outcome.status == .failed)
    #expect(outcome.failureCategory == .staleTarget)
    #expect(outcome.submissionAttemptCount == 0)
    #expect(await transport.probeCount(for: "B") == 1)
    #expect(await transport.addCount(for: "A") == 0)
    #expect(await transport.addCount(for: "B") == 0)
  }

  @Test("No-baseline sparse overlap with identical metadata also blocks add")
  func noBaselineSparseOverlapWithIdenticalMetadataBlocksAdd() async throws {
    let profile = Self.makeProfile()
    let source = try Self.makeSource()
    let config = Self.makeConfig()
    let daemonA = Issue610DaemonState(
      id: "A",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/shared",
      hashes: Self.makeHashes(prefix: "a", count: 32, includeShared: true)
    )
    let daemonB = Issue610DaemonState(
      id: "B",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/shared",
      hashes: Self.makeHashes(prefix: "b", count: 32, includeShared: true)
    )
    let snapshotA = Self.makeSnapshot(from: daemonA)
    let snapshotB = Self.makeSnapshot(from: daemonB)
    guard
      case .uncertain = ServerIdentityVerifier.compare(baseline: snapshotA, candidate: snapshotB)
    else {
      Issue.record("Expected .uncertain for 1/32 overlap with identical metadata")
      return
    }

    let transport = Issue610ProxyTransport(initialState: daemonA)
    let backend = TransmissionRPCClient(profile: profile, transport: transport)
    let plan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: snapshotA,
      baseline: nil
    )

    await transport.switchDaemon(to: daemonB)
    let outcome = await Self.execute(plan: plan, profile: profile, backend: backend, config: config)
    #expect(outcome.status == .failed)
    #expect(outcome.failureCategory == .staleTarget)
    #expect(outcome.submissionAttemptCount == 0)
    #expect(await transport.addCount(for: "A") == 0)
    #expect(await transport.addCount(for: "B") == 0)
  }

  @Test("No-baseline unchanged empty server succeeds while drifted empty server fails")
  func noBaselineEmptyServerPreservedOnlyWhenUnchanged() async throws {
    let profile = Self.makeProfile()
    let source = try Self.makeSource()
    let config = Self.makeConfig()
    let emptyA = Issue610DaemonState(
      id: "emptyA",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/empty-a",
      hashes: []
    )
    let snapshotEmptyA = Self.makeSnapshot(from: emptyA)
    let plan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: snapshotEmptyA,
      baseline: nil
    )
    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[0].identityStatus == .noBaseline)

    let sameTransport = Issue610ProxyTransport(initialState: emptyA)
    let sameBackend = TransmissionRPCClient(profile: profile, transport: sameTransport)
    let allowedOutcome = await Self.execute(
      plan: plan,
      profile: profile,
      backend: sameBackend,
      config: config
    )
    #expect(allowedOutcome.status == .confirmed)
    #expect(allowedOutcome.submissionAttemptCount == 1)
    #expect(await sameTransport.addCount(for: "emptyA") == 1)

    let driftedStates = [
      Issue610DaemonState(
        id: "diffDir",
        daemonVersion: "4.0.5",
        downloadDir: "/downloads/empty-b",
        hashes: []
      ),
      Issue610DaemonState(
        id: "diffVersion",
        daemonVersion: "4.0.6",
        downloadDir: "/downloads/empty-a",
        hashes: []
      ),
      Issue610DaemonState(
        id: "populated",
        daemonVersion: "4.0.5",
        downloadDir: "/downloads/empty-a",
        hashes: [Self.sharedHash]
      ),
    ]
    for drifted in driftedStates {
      let driftTransport = Issue610ProxyTransport(initialState: drifted)
      let driftBackend = TransmissionRPCClient(profile: profile, transport: driftTransport)
      let outcome = await Self.execute(
        plan: plan,
        profile: profile,
        backend: driftBackend,
        config: config
      )
      #expect(outcome.status == .failed)
      #expect(outcome.failureCategory == .staleTarget)
      #expect(outcome.submissionAttemptCount == 0)
      #expect(await driftTransport.addCount(for: drifted.id) == 0)
    }
  }

  @Test("Acknowledged baseline uncertainty succeeds only when reviewed snapshot still holds")
  func acknowledgedBaselineUncertaintyRequiresReviewedSnapshot() async throws {
    let profile = Self.makeProfile()
    let source = try Self.makeSource()
    let config = Self.makeConfig()

    // 1. Empty baseline A -> acknowledged empty B.
    let emptyA = Issue610DaemonState(
      id: "emptyA",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/a",
      hashes: []
    )
    let emptyB = Issue610DaemonState(
      id: "emptyB",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/b",
      hashes: []
    )
    let emptyC = Issue610DaemonState(
      id: "emptyC",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/c",
      hashes: []
    )
    let emptyBlank = Issue610DaemonState(
      id: "emptyBlank",
      daemonVersion: "",
      downloadDir: "",
      hashes: []
    )
    let unackEmptyPlan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: Self.makeSnapshot(from: emptyB),
      baseline: Self.makeSnapshot(from: emptyA)
    )
    let emptyAck = Set(unackEmptyPlan.targets[0].warnings.filter { $0.severity == .requiresReview })
    #expect(!emptyAck.isEmpty)
    let ackEmptyPlan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: Self.makeSnapshot(from: emptyB),
      baseline: Self.makeSnapshot(from: emptyA),
      acknowledgedWarnings: emptyAck
    )
    #expect(ackEmptyPlan.targets[0].disposition == .ready)

    let emptyBTransport = Issue610ProxyTransport(initialState: emptyB)
    let emptyBBackend = TransmissionRPCClient(profile: profile, transport: emptyBTransport)
    let emptyBOutcome = await Self.execute(
      plan: ackEmptyPlan,
      profile: profile,
      backend: emptyBBackend,
      config: config
    )
    #expect(emptyBOutcome.status == .confirmed)
    #expect(await emptyBTransport.addCount(for: "emptyB") == 1)

    for drifted in [emptyC, emptyBlank] {
      let driftTransport = Issue610ProxyTransport(initialState: drifted)
      let driftBackend = TransmissionRPCClient(profile: profile, transport: driftTransport)
      let outcome = await Self.execute(
        plan: ackEmptyPlan,
        profile: profile,
        backend: driftBackend,
        config: config
      )
      #expect(outcome.status == .failed)
      #expect(outcome.failureCategory == .staleTarget)
      #expect(outcome.submissionAttemptCount == 0)
      #expect(await driftTransport.addCount(for: drifted.id) == 0)
    }

    // 2. Nonempty baseline A -> acknowledged sparse-overlap B; drifted C fails closed.
    let daemonA = Issue610DaemonState(
      id: "A",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/a",
      hashes: Self.makeHashes(prefix: "a", count: 32, includeShared: true)
    )
    let daemonB = Issue610DaemonState(
      id: "B",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/b",
      hashes: Self.makeHashes(prefix: "b", count: 32, includeShared: true)
    )
    let daemonC = Issue610DaemonState(
      id: "C",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/c",
      hashes: Self.makeHashes(prefix: "c", count: 32, includeShared: true)
    )
    let unackNonemptyPlan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: Self.makeSnapshot(from: daemonB),
      baseline: Self.makeSnapshot(from: daemonA)
    )
    let nonemptyAck = Set(
      unackNonemptyPlan.targets[0].warnings.filter { $0.severity == .requiresReview }
    )
    #expect(!nonemptyAck.isEmpty)
    let ackNonemptyPlan = Self.makePlan(
      profile: profile,
      source: source,
      config: config,
      reviewed: Self.makeSnapshot(from: daemonB),
      baseline: Self.makeSnapshot(from: daemonA),
      acknowledgedWarnings: nonemptyAck
    )
    #expect(ackNonemptyPlan.targets[0].disposition == .ready)

    let bTransport = Issue610ProxyTransport(initialState: daemonB)
    let bBackend = TransmissionRPCClient(profile: profile, transport: bTransport)
    let bOutcome = await Self.execute(
      plan: ackNonemptyPlan,
      profile: profile,
      backend: bBackend,
      config: config
    )
    #expect(bOutcome.status == .confirmed)
    #expect(await bTransport.addCount(for: "B") == 1)

    let cTransport = Issue610ProxyTransport(initialState: daemonC)
    let cBackend = TransmissionRPCClient(profile: profile, transport: cTransport)
    let cOutcome = await Self.execute(
      plan: ackNonemptyPlan,
      profile: profile,
      backend: cBackend,
      config: config
    )
    #expect(cOutcome.status == .failed)
    #expect(cOutcome.failureCategory == .staleTarget)
    #expect(cOutcome.submissionAttemptCount == 0)
    #expect(await cTransport.addCount(for: "C") == 0)
  }

  @Test("Unacknowledged or nil-reviewed uncertain baseline fails closed even if marked ready")
  func unacknowledgedOrNilReviewedUncertaintyFailsClosed() async throws {
    let profile = Self.makeProfile()
    let source = try Self.makeSource()
    let config = Self.makeConfig()
    let emptyA = Issue610DaemonState(
      id: "emptyA",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/a",
      hashes: []
    )
    let emptyB = Issue610DaemonState(
      id: "emptyB",
      daemonVersion: "4.0.5",
      downloadDir: "/downloads/b",
      hashes: []
    )
    let snapshotA = Self.makeSnapshot(from: emptyA)
    let snapshotB = Self.makeSnapshot(from: emptyB)
    guard
      case .uncertain(let diffReason) = ServerIdentityVerifier.compare(
        baseline: snapshotA,
        candidate: snapshotB
      )
    else {
      Issue.record("Expected .uncertain for empty servers with differing download directories")
      return
    }

    let cases: [(reviewed: ServerIdentitySnapshot?, acknowledged: Bool)] = [
      (reviewed: snapshotB, acknowledged: false),
      (reviewed: nil, acknowledged: true),
    ]
    for testCase in cases {
      let target = MultiServerImportTargetReview(
        serverID: profile.id,
        serverName: profile.name,
        engine: profile.engine,
        displayAddress: profile.activeDisplayAddress,
        endpointDedupKey: MultiServerImportCoordinator.canonicalEndpointDeduplicationKey(
          for: profile.activeEndpoint,
          engine: profile.engine
        ),
        connectionGeneration: 0,
        connectionToken: profile.fleetConnectionToken,
        binding: nil,
        isAdditionalCopy: false,
        targetPath: emptyB.downloadDir,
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
        identityStatus: .uncertain(reason: diffReason),
        baselineIdentity: snapshotA,
        reviewedIdentity: testCase.reviewed,
        warnings: [],
        disposition: .ready,
        requiresReviewAcknowledgement: true,
        reviewAcknowledged: testCase.acknowledged
      )
      let plan = MultiServerImportReviewPlan(
        source: source,
        createdAt: Date(),
        targets: [target],
        globalWarnings: []
      )
      let transport = Issue610ProxyTransport(initialState: emptyB)
      let backend = TransmissionRPCClient(profile: profile, transport: transport)
      let outcome = await Self.execute(
        plan: plan,
        profile: profile,
        backend: backend,
        config: config
      )
      #expect(outcome.status == .failed)
      #expect(outcome.failureCategory == .staleTarget)
      #expect(outcome.submissionAttemptCount == 0)
      #expect(await transport.addCount(for: "emptyB") == 0)
    }
  }
}
