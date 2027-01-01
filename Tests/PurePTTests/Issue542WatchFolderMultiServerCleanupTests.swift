import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue542TrashedFiles: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []

  func record(_ url: URL) {
    lock.lock()
    urls.append(url.standardizedFileURL)
    lock.unlock()
  }

  var all: [URL] {
    lock.lock()
    defer { lock.unlock() }
    return urls
  }
}

private actor Issue542MockTransport: RPCTransport {
  enum AddBehavior: Sendable {
    case succeed
    case failPermissionDenied
    case networkTimeout
    case duplicate
  }

  private var addBehaviorByHost: [String: AddBehavior] = [:]
  private var failTorrentGetHosts: Set<String> = []
  private var duplicateHashByHost: [String: String] = [:]
  private var addCounts: [String: Int] = [:]
  private var gatedAddHosts: Set<String> = []
  private var enteredAddHosts: Set<String> = []
  private var enteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var releaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]

  func configure(
    host: String,
    addBehavior: AddBehavior = .succeed,
    failTorrentGet: Bool = false,
    existingHash: String? = nil
  ) {
    addBehaviorByHost[host] = addBehavior
    if failTorrentGet {
      failTorrentGetHosts.insert(host)
    } else {
      failTorrentGetHosts.remove(host)
    }
    duplicateHashByHost[host] = existingHash
  }

  func enableAddGate(for host: String) {
    gatedAddHosts.insert(host)
  }

  func waitForAddGateEntry(for host: String) async {
    if enteredAddHosts.contains(host) {
      return
    }
    await withCheckedContinuation { continuation in
      enteredWaiters[host] = continuation
    }
  }

  func releaseAddGate(for host: String) {
    gatedAddHosts.remove(host)
    if let waiter = releaseWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
  }

  func releaseAllGates() {
    gatedAddHosts.removeAll()
    for waiter in releaseWaiters.values {
      waiter.resume()
    }
    releaseWaiters.removeAll()
    for waiter in enteredWaiters.values {
      waiter.resume()
    }
    enteredWaiters.removeAll()
  }

  private func pauseAtAddGateIfNeeded(for host: String) async {
    guard gatedAddHosts.contains(host) else { return }
    enteredAddHosts.insert(host)
    if let waiter = enteredWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
    if gatedAddHosts.contains(host) {
      await withCheckedContinuation { continuation in
        releaseWaiters[host] = continuation
      }
    }
  }

  func addCount(for host: String) -> Int {
    addCounts[host, default: 0]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let bodyDict =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = bodyDict["method"] as? String ?? ""
    let args = bodyDict["arguments"] as? [String: Any] ?? [:]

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
          "alt-speed-down": 500,
          "alt-speed-up": 500,
          "download-dir": "/downloads/\(host)",
          "rpc-version": 17,
          "version": "4.0.5",
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": duplicateHashByHost[host] == nil ? 0 : 1,
          "uploadSpeed": 0,
        ],
      ]
    case "free-space":
      let queriedPath = args["path"] as? String ?? "/downloads"
      payload = [
        "result": "success",
        "arguments": [
          "path": queriedPath,
          "size-bytes": 50_000_000_000,
        ],
      ]
    case "torrent-get":
      if failTorrentGetHosts.contains(host) {
        payload = ["result": "inventory unavailable"]
      } else if let existingHash = duplicateHashByHost[host] {
        payload = [
          "result": "success",
          "arguments": [
            "torrents": [
              [
                "id": 42,
                "name": "Existing Release",
                "hashString": existingHash,
                "status": 6,
                "rateDownload": 0,
                "rateUpload": 0,
              ]
            ]
          ],
        ]
      } else {
        payload = ["result": "success", "arguments": ["torrents": []]]
      }
    case "torrent-add":
      await pauseAtAddGateIfNeeded(for: host)
      addCounts[host, default: 0] += 1
      let behavior = addBehaviorByHost[host] ?? .succeed
      switch behavior {
      case .succeed:
        payload = [
          "result": "success",
          "arguments": [
            "torrent-added": [
              "id": 1,
              "name": "Watched Release",
              "hashString": String(repeating: "b", count: 40),
            ]
          ],
        ]
      case .duplicate:
        payload = [
          "result": "success",
          "arguments": [
            "torrent-duplicate": [
              "id": 1,
              "name": "Watched Release",
              "hashString": String(repeating: "b", count: 40),
            ]
          ],
        ]
      case .failPermissionDenied:
        payload = ["result": "permission denied"]
      case .networkTimeout:
        throw URLError(.timedOut)
      }
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "mock-sid"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }
}

@Suite("Issue #542 Watch-Folder Multi-Server Cleanup")
struct Issue542WatchFolderMultiServerCleanupTests {
  private static func makeTempDir(scope: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue542-\(scope)-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func makeSingleFileTorrentData(name: String) -> Data {
    let nameBytes = Data(name.utf8)
    var data = Data("d4:info".utf8)
    data.append(contentsOf: "d6:lengthi1024e4:name\(nameBytes.count):".utf8)
    data.append(nameBytes)
    data.append(contentsOf: "12:piece lengthi16384e6:pieces20:".utf8)
    data.append(Data(repeating: 0x2A, count: 20))
    data.append(contentsOf: "ee".utf8)
    return data
  }

  private static func makeParsedSource(
    in dir: URL,
    filename: String = "watched.torrent",
    torrentName: String = "Watched.Release.mkv"
  ) throws -> (
    url: URL,
    source: MultiServerImportSource,
    infoHash: String?,
    signature: WatchFolderMonitor.FileSignature
  ) {
    let fileURL = dir.appendingPathComponent(filename)
    let torrentData = makeSingleFileTorrentData(name: torrentName)
    try torrentData.write(to: fileURL)
    let metadata = try TorrentFileParser.parse(data: torrentData, sourceURL: fileURL)
    let signature = try #require(WatchFolderMonitor.statRegularFileSignature(at: fileURL))
    let indices = Set(metadata.files.indices)
    return (
      fileURL.standardizedFileURL,
      .torrentFile(metadata: metadata, selectedFileIndices: indices),
      metadata.infoHash,
      signature
    )
  }

  @MainActor
  private static func makeAppState(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    transport: Issue542MockTransport,
    defaults: UserDefaults,
    watchDir: URL,
    moveToTrashAfterImport: Bool,
    trashed: Issue542TrashedFiles
  ) -> AppState {
    let appState = AppState(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in
        try FileManager.default.removeItem(at: url)
        trashed.record(url)
      },
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: watchDir.path,
      importMode: .openAddSheet,
      moveToTrashAfterImport: moveToTrashAfterImport
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/downloads/nas.lan",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = true
    return appState
  }

  private static func makeTargetReview(
    serverID: UUID,
    name: String,
    disposition: MultiServerImportTargetDisposition
  ) -> MultiServerImportTargetReview {
    MultiServerImportTargetReview(
      serverID: serverID,
      serverName: name,
      engine: .transmission,
      displayAddress: "\(name).lan:9091",
      endpointDedupKey: "transmission|http://\(name).lan:9091/transmission/rpc",
      connectionGeneration: 1,
      connectionToken: "token-\(name)",
      binding: nil,
      isAdditionalCopy: false,
      targetPath: "/downloads/\(name)",
      targetPathSource: .sessionDefault,
      availableSpace: .known(bytes: 10_000_000_000, path: "/downloads/\(name)"),
      supportsCategories: false,
      effectiveCategory: nil,
      availableCategories: [],
      categoriesLoaded: false,
      supportsLabels: true,
      effectiveLabels: [],
      fileSelectionSummary: "All files",
      hasFileMetadata: true,
      unwantedFileIndices: [],
      proposedPaused: false,
      ptSafeStatus: .verifiedSafe,
      identityStatus: .noBaseline,
      baselineIdentity: nil,
      warnings: [],
      disposition: disposition,
      requiresReviewAcknowledgement: false,
      reviewAcknowledged: false
    )
  }

  @MainActor
  @Test("AddTorrentSheet handoff passes watch-folder provenance only for torrent files")
  func handoffHelperOnlyForTorrentFiles() throws {
    let dir = try Self.makeTempDir(scope: "handoff")
    defer { try? FileManager.default.removeItem(at: dir) }

    let parsed = try Self.makeParsedSource(in: dir)
    let magnet = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "c", count: 40))&dn=Test"
      )
    )

    #expect(
      AddTorrentSheet.isWatchFolderSourceForMultiServerReview(
        source: parsed.source,
        sourceCameFromWatchFolder: true
      ) == true
    )
    #expect(
      AddTorrentSheet.isWatchFolderSourceForMultiServerReview(
        source: parsed.source,
        sourceCameFromWatchFolder: false
      ) == false
    )
    #expect(
      AddTorrentSheet.isWatchFolderSourceForMultiServerReview(
        source: magnet,
        sourceCameFromWatchFolder: true
      ) == false
    )
  }

  @MainActor
  @Test("shouldTrashWatchFolderSource requires confirmed success on all intended targets")
  func shouldTrashPredicateMatrix() throws {
    let dir = try Self.makeTempDir(scope: "predicate")
    defer { try? FileManager.default.removeItem(at: dir) }

    let parsed = try Self.makeParsedSource(in: dir)
    let serverA = UUID()
    let serverB = UUID()
    let serverC = UUID()
    let now = Date()

    let twoReadyPlan = MultiServerImportReviewPlan(
      source: parsed.source,
      targets: [
        Self.makeTargetReview(serverID: serverA, name: "a", disposition: .ready),
        Self.makeTargetReview(serverID: serverB, name: "b", disposition: .ready),
        Self.makeTargetReview(serverID: serverC, name: "c", disposition: .excludedByUser),
      ],
      globalWarnings: []
    )

    func makeOutcome(
      serverID: UUID,
      status: BatchOutcomeStatus,
      category: BatchFailureCategory? = nil
    ) -> MultiServerImportTargetOutcome {
      MultiServerImportTargetOutcome(
        serverID: serverID,
        serverName: "s",
        displayAddress: "s:9091",
        recordID: nil,
        status: status,
        failureCategory: category,
        redactedMessage: "msg",
        submissionAttemptCount: status == .skipped ? 0 : 1
      )
    }

    let allConfirmed = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .confirmed),
      ]
    )
    #expect(AppState.shouldTrashWatchFolderSource(for: allConfirmed, plan: twoReadyPlan))

    let duplicateAndConfirmed = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .skipped, category: .duplicate),
      ]
    )
    #expect(AppState.shouldTrashWatchFolderSource(for: duplicateAndConfirmed, plan: twoReadyPlan))

    let noChangeAndConfirmed = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .skipped, category: .noChange),
      ]
    )
    #expect(AppState.shouldTrashWatchFolderSource(for: noChangeAndConfirmed, plan: twoReadyPlan))

    let allDuplicate = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .skipped, category: .duplicate),
        makeOutcome(serverID: serverB, status: .skipped, category: .duplicate),
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: allDuplicate, plan: twoReadyPlan))

    let skippedValidation = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .skipped, category: .validation),
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: skippedValidation, plan: twoReadyPlan))

    let skippedCancelled = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .skipped, category: .cancelled),
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: skippedCancelled, plan: twoReadyPlan))

    let skippedStale = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .skipped, category: .staleTarget),
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: skippedStale, plan: twoReadyPlan))

    let failedOne = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .failed, category: .rpcRejected),
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: failedOne, plan: twoReadyPlan))

    let unknownOne = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed),
        makeOutcome(serverID: serverB, status: .unknown, category: .timeout),
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: unknownOne, plan: twoReadyPlan))

    let missingOutcome = MultiServerImportExecutionResult(
      parentBatchID: UUID(),
      startedAt: now,
      finishedAt: now,
      targetOutcomes: [
        makeOutcome(serverID: serverA, status: .confirmed)
      ]
    )
    #expect(!AppState.shouldTrashWatchFolderSource(for: missingOutcome, plan: twoReadyPlan))
  }

  @MainActor
  @Test("Watched torrent moves to Trash once across add-sheet transition when all targets succeed")
  func watchedTorrentTrashedOnceAfterTransitionAndSuccess() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue542-success")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "success")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")
    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )
    appState.isMainWindowOpen = true

    let parsed = try Self.makeParsedSource(in: dir)
    appState.openAddTorrentSheet(fileURL: parsed.url, fromWatchFolder: true)
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFromWatchFolder)

    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      transitionFromAddSheet: true,
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    // Simulate AddTorrentSheet dismissal clearing pending watch-folder state during transition.
    #expect(!appState.isAddTorrentSheetPresented)
    appState.handleAddTorrentSheetDismissed()
    #expect(!appState.pendingTorrentFromWatchFolder)
    #expect(appState.isMultiServerImportSheetPresented)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)

    await appState.refreshMultiServerImportProbes()
    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 0)
    #expect(result.totalCounts.unknown == 0)

    let cleanupTask = try #require(appState.watchFolder.lastMultiServerWatchFolderCleanupTask)
    await cleanupTask.value
    #expect(trashed.all == [parsed.url])
    #expect(!FileManager.default.fileExists(atPath: parsed.url.path))
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)

    // Re-running execute does not trigger cleanup a second time.
    _ = await appState.executeMultiServerImportReview()
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == cleanupTask)
    #expect(trashed.all.count == 1)
  }

  @MainActor
  @Test("Manual file and disabled moveToTrashAfterImport keep torrent file on disk")
  func manualFileAndDisabledSettingKeepFile() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue542-manual")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "manual")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")
    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    let manualParsed = try Self.makeParsedSource(in: dir, filename: "manual.torrent")
    // Open a watched review first, then replace with a manual review to ensure no provenance leak.
    let watchedParsed = try Self.makeParsedSource(in: dir, filename: "watched.torrent")
    appState.openMultiServerImportReview(
      source: watchedParsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: watchedParsed.signature
    )
    appState.openMultiServerImportReview(
      source: manualParsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: false
    )
    await appState.refreshMultiServerImportProbes()
    let manualResult = try #require(await appState.executeMultiServerImportReview())
    #expect(manualResult.totalCounts.confirmed == 2)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: manualParsed.url.path))
    #expect(FileManager.default.fileExists(atPath: watchedParsed.url.path))

    // Now test watched torrent with moveToTrashAfterImport disabled.
    appState.dismissMultiServerImportSheet()
    appState.watchFolderSettings.moveToTrashAfterImport = false
    appState.openMultiServerImportReview(
      source: watchedParsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: watchedParsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    let watchedResult = try #require(await appState.executeMultiServerImportReview())
    #expect(watchedResult.totalCounts.confirmed == 2)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: watchedParsed.url.path))
  }

  @MainActor
  @Test("Cancelling review sheet keeps watched torrent file and clears provenance")
  func cancelReviewKeepsWatchedFile() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue542-cancel")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "cancel")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")
    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    let parsed = try Self.makeParsedSource(in: dir)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)
    appState.dismissMultiServerImportSheet()
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
  }

  @MainActor
  @Test("Closing main window while watched review is idle clears provenance")
  func closingMainWindowClearsIdleWatchFolderProvenance() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue542-window-close")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "window-close")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")
    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )
    appState.isMainWindowOpen = true

    let parsed = try Self.makeParsedSource(in: dir)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    #expect(appState.isMultiServerImportSheetPresented)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)

    appState.setMainWindowOpen(false)
    #expect(!appState.isMultiServerImportSheetPresented)
    #expect(appState.multiServerImportSource == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
  }

  @MainActor
  @Test("Partial failure, unknown result, and unacknowledged review preserve watched torrent")
  func partialUnknownAndNeedsReviewPreserveFile() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue542-partial")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "partial")
    defer { try? FileManager.default.removeItem(at: dir) }

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()
    let transport = Issue542MockTransport()
    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )
    let parsed = try Self.makeParsedSource(in: dir)

    // 1. Partial failure (1 confirmed, 1 failed).
    await transport.configure(host: "nas.lan", addBehavior: .succeed)
    await transport.configure(host: "seedbox.lan", addBehavior: .failPermissionDenied)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    let partialResult = try #require(await appState.executeMultiServerImportReview())
    #expect(partialResult.totalCounts.confirmed == 1)
    #expect(partialResult.totalCounts.failed == 1)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
    appState.dismissMultiServerImportSheet()

    // 2. Unknown outcome (1 confirmed, 1 timeout).
    await transport.configure(host: "nas.lan", addBehavior: .succeed)
    await transport.configure(host: "seedbox.lan", addBehavior: .networkTimeout)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    let unknownResult = try #require(await appState.executeMultiServerImportReview())
    #expect(unknownResult.totalCounts.confirmed == 1)
    #expect(unknownResult.totalCounts.unknown == 1)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
    appState.dismissMultiServerImportSheet()

    // 3. Unacknowledged needsReview target (1 confirmed, 1 skipped validation).
    await transport.configure(host: "nas.lan", addBehavior: .succeed)
    await transport.configure(host: "seedbox.lan", addBehavior: .succeed, failTorrentGet: true)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    let reviewPlan = try #require(appState.multiServerImportPlan)
    #expect(reviewPlan.targets[1].disposition == .needsReview)
    let skippedResult = try #require(await appState.executeMultiServerImportReview())
    #expect(skippedResult.totalCounts.confirmed == 1)
    #expect(skippedResult.totalCounts.skipped == 1)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
    appState.dismissMultiServerImportSheet()

    // 4. Excluding the failing/unverified second server lets cleanup proceed once confirmed.
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    appState.setMultiServerImportIncluded(false, for: seedbox.id)
    let singleConfirmedResult = try #require(await appState.executeMultiServerImportReview())
    #expect(singleConfirmedResult.totalCounts.confirmed == 1)
    let cleanupTask = try #require(appState.watchFolder.lastMultiServerWatchFolderCleanupTask)
    await cleanupTask.value
    #expect(trashed.all == [parsed.url])
    #expect(!FileManager.default.fileExists(atPath: parsed.url.path))
  }

  @MainActor
  @Test("Cancelling in-flight multi-server execution preserves watched torrent file")
  func cancellingInFlightExecutionPreservesFile() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue542-exec-cancel")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "exec-cancel")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")
    await transport.enableAddGate(for: "nas.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    let parsed = try Self.makeParsedSource(in: dir)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: parsed.signature
    )
    await appState.refreshMultiServerImportProbes()

    let execTask = Task { @MainActor in
      await appState.executeMultiServerImportReview()
    }
    await transport.waitForAddGateEntry(for: "nas.lan")
    appState.fleetBridge.multiServerImportExecutionTask?.cancel()
    await transport.releaseAddGate(for: "nas.lan")

    let result = try #require(await execTask.value)
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.skipped == 1)
    #expect(result.targetOutcomes.last?.failureCategory == .cancelled)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == parsed.url)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == parsed.signature)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
  }

  @MainActor
  @Test("Same-path replacement during gated multi-server execution is never trashed")
  func samePathReplacementDuringGatedExecutionIsPreserved() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue627-replace")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "issue627-replace")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")
    await transport.enableAddGate(for: "seedbox.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    let parsed = try Self.makeParsedSource(in: dir, torrentName: "Original.Release.mkv")
    let bundle = try await ParsedTorrentFileLoader.load(url: parsed.url)
    let capturedSignature = try #require(bundle.sourceSignature)
    #expect(capturedSignature == parsed.signature)

    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: capturedSignature
    )
    await appState.refreshMultiServerImportProbes()

    let execTask = Task { @MainActor in
      await appState.executeMultiServerImportReview()
    }
    await transport.waitForAddGateEntry(for: "seedbox.lan")

    // Atomically replace the watched file at the same path while execution is in flight.
    let replacementData = Self.makeSingleFileTorrentData(name: "Replacement.Release.mkv")
    let tempReplacementURL = dir.appendingPathComponent(".replacement.tmp")
    try replacementData.write(to: tempReplacementURL)
    let replacedURL = try FileManager.default.replaceItemAt(
      parsed.url,
      withItemAt: tempReplacementURL
    )
    #expect(replacedURL?.standardizedFileURL == parsed.url)

    await transport.releaseAddGate(for: "seedbox.lan")

    let result = try #require(await execTask.value)
    #expect(result.totalCounts.confirmed == 2)

    if let cleanupTask = appState.watchFolder.lastMultiServerWatchFolderCleanupTask {
      await cleanupTask.value
    }
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
    let onDiskData = try Data(contentsOf: parsed.url)
    #expect(onDiskData == replacementData)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)
  }

  @MainActor
  @Test("Missing signature fails closed and keeps watched torrent file untouched")
  func missingSignatureFailsClosed() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue627-missing-sig")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "issue627-missing-sig")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    let parsed = try Self.makeParsedSource(in: dir)
    appState.openMultiServerImportReview(
      source: parsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: nil
    )
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceURL == nil)
    #expect(appState.watchFolder.pendingMultiServerWatchFolderSourceSignature == nil)

    await appState.refreshMultiServerImportProbes()
    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    #expect(appState.watchFolder.lastMultiServerWatchFolderCleanupTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))

    // Direct call to finishWatchFolderSheetAdd without signature also fails closed.
    let task = appState.finishWatchFolderSheetAdd(for: parsed.url, fromWatchFolder: true)
    #expect(task == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: parsed.url.path))
  }

  @MainActor
  @Test("Replacing watched file with symlink or directory before completion prevents trashing")
  func symlinkOrDirectoryReplacementPreventsTrashing() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue627-nonregular")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "issue627-nonregular")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    // 1. Regular file moved aside and replaced by a symlink to the same moved inode.
    let symlinkParsed = try Self.makeParsedSource(in: dir, filename: "watched-symlink.torrent")
    let movedTarget = dir.appendingPathComponent("archived-original.torrent")
    appState.openMultiServerImportReview(
      source: symlinkParsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: symlinkParsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    try FileManager.default.moveItem(at: symlinkParsed.url, to: movedTarget)
    try FileManager.default.createSymbolicLink(
      at: symlinkParsed.url,
      withDestinationURL: movedTarget
    )
    let symlinkResult = try #require(await appState.executeMultiServerImportReview())
    #expect(symlinkResult.totalCounts.confirmed == 2)
    if let cleanupTask = appState.watchFolder.lastMultiServerWatchFolderCleanupTask {
      await cleanupTask.value
    }
    #expect(trashed.all.isEmpty)
    let attrs = try FileManager.default.attributesOfItem(atPath: symlinkParsed.url.path)
    #expect(attrs[.type] as? FileAttributeType == .typeSymbolicLink)
    appState.dismissMultiServerImportSheet()

    // 2. Regular file replaced by a directory at the same path.
    let dirParsed = try Self.makeParsedSource(in: dir, filename: "watched-dir.torrent")
    appState.openMultiServerImportReview(
      source: dirParsed.source,
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: dirParsed.signature
    )
    await appState.refreshMultiServerImportProbes()
    try FileManager.default.removeItem(at: dirParsed.url)
    try FileManager.default.createDirectory(at: dirParsed.url, withIntermediateDirectories: false)
    let dirResult = try #require(await appState.executeMultiServerImportReview())
    #expect(dirResult.totalCounts.confirmed == 2)
    if let cleanupTask = appState.watchFolder.lastMultiServerWatchFolderCleanupTask {
      await cleanupTask.value
    }
    #expect(trashed.all.isEmpty)
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(
      atPath: dirParsed.url.path,
      isDirectory: &isDirectory
    )
    #expect(exists && isDirectory.boolValue)
  }

  @MainActor
  @Test("Same-path replacement between parse and sheet open leaves replacement untouched")
  func replacementBetweenParseAndOpenLeavesReplacementUntouched() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue627-pre-open")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }
    let dir = try Self.makeTempDir(scope: "issue627-pre-open")
    defer { try? FileManager.default.removeItem(at: dir) }

    let transport = Issue542MockTransport()
    await transport.configure(host: "nas.lan")
    await transport.configure(host: "seedbox.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trashed = Issue542TrashedFiles()

    let appState = Self.makeAppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      defaults: isolated.defaults,
      watchDir: dir,
      moveToTrashAfterImport: true,
      trashed: trashed
    )

    let parsed = try Self.makeParsedSource(in: dir, torrentName: "Original.mkv")
    let bundle = try await ParsedTorrentFileLoader.load(url: parsed.url)
    let originalSignature = try #require(bundle.sourceSignature)

    // Replace file on disk before openMultiServerImportReview is even invoked.
    let replacementData = Self.makeSingleFileTorrentData(name: "Replaced.mkv")
    let tempURL = dir.appendingPathComponent(".pre-open.tmp")
    try replacementData.write(to: tempURL)
    _ = try FileManager.default.replaceItemAt(parsed.url, withItemAt: tempURL)

    appState.openMultiServerImportReview(
      source: .torrentFile(
        metadata: bundle.metadata,
        selectedFileIndices: bundle.selectedFileIndices
      ),
      initialServerIDs: [nas.id, seedbox.id],
      fromWatchFolder: true,
      watchFolderSourceSignature: originalSignature
    )
    await appState.refreshMultiServerImportProbes()
    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    if let cleanupTask = appState.watchFolder.lastMultiServerWatchFolderCleanupTask {
      await cleanupTask.value
    }
    #expect(trashed.all.isEmpty)
    #expect(try Data(contentsOf: parsed.url) == replacementData)
  }
}
