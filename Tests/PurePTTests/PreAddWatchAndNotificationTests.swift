import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue5MockRPCTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest, Int) throws -> (Data, HTTPURLResponse)

  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var requests: [URLRequest] {
    lock.withLock { recordedRequests }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let callIndex: Int = lock.withLock {
      let idx = recordedRequests.count
      recordedRequests.append(request)
      return idx
    }
    return try handler(request, callIndex)
  }
}

private final class MockNotificationDeliverer: UserNotificationDelivering, @unchecked Sendable {
  private let lock = NSLock()
  private var state: NotificationAuthorizationState
  private var grantAuthorization: Bool
  private var authError: Error?
  private var deliveredPayloads: [AppNotificationPayload] = []
  private var authRequestCount: Int = 0

  init(
    initialState: NotificationAuthorizationState = .authorized,
    grantAuthorization: Bool = true,
    authError: Error? = nil
  ) {
    self.state = initialState
    self.grantAuthorization = grantAuthorization
    self.authError = authError
  }

  var delivered: [AppNotificationPayload] {
    lock.withLock { deliveredPayloads }
  }

  var authorizationRequests: Int {
    lock.withLock { authRequestCount }
  }

  func authorizationStatus() async -> NotificationAuthorizationState {
    lock.withLock { state }
  }

  func requestAuthorization() async throws -> Bool {
    try lock.withLock {
      authRequestCount += 1
      if let authError {
        throw authError
      }
      if grantAuthorization {
        state = .authorized
        return true
      }
      state = .denied
      return false
    }
  }

  func deliver(_ payload: AppNotificationPayload) async throws {
    lock.withLock {
      deliveredPayloads.append(payload)
    }
  }
}

private final class RecordedTrashedFiles: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []

  func record(_ url: URL) {
    lock.withLock { urls.append(url) }
  }

  var all: [URL] {
    lock.withLock { urls }
  }
}

private final class DiscoveredURLsBox: @unchecked Sendable {
  private let lock = NSLock()
  private var batches: [[URL]] = []

  func append(_ urls: [URL]) {
    lock.withLock { batches.append(urls) }
  }

  var flattened: [URL] {
    lock.withLock { batches.flatMap { $0 } }
  }
}

private final class PollPhaseBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Int = 0

  var phase: Int {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

private final class ParseAttemptCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func increment() {
    lock.withLock { count += 1 }
  }

  var value: Int {
    lock.withLock { count }
  }
}

@Suite("Pre-Add File Tree, Watch Folder & Notifications Tests")
struct PreAddWatchAndNotificationTests {
  private static func bencodeString(_ value: String) -> String {
    "\(value.utf8.count):\(value)"
  }

  private static func makeSingleFileTorrentData(
    name: String = "Ubuntu.24.04.iso",
    length: Int64 = 4_096
  ) -> Data {
    let announce = "https://tracker.example.com/announce"
    let info =
      "d\(bencodeString("length"))i\(length)e"
      + "\(bencodeString("name"))\(bencodeString(name))"
      + "\(bencodeString("private"))i1ee"
    let root =
      "d\(bencodeString("announce"))\(bencodeString(announce))\(bencodeString("info"))\(info)e"
    return Data(root.utf8)
  }

  private static func makeMultiFileTorrentData() -> Data {
    let announce = "https://tracker.example.com/announce"
    let file0 =
      "d\(bencodeString("length"))i500e"
      + "\(bencodeString("path"))l\(bencodeString("README.nfo"))ee"
    let file1 =
      "d\(bencodeString("length"))i2000e"
      + "\(bencodeString("path"))l\(bencodeString("Season 01"))\(bencodeString("S01E01.mkv"))ee"
    let file2 =
      "d\(bencodeString("length"))i3000e"
      + "\(bencodeString("path"))l\(bencodeString("Season 01"))\(bencodeString("S01E02.mkv"))e"
      + "\(bencodeString("path.utf-8"))l\(bencodeString("Season 01"))"
      + "\(bencodeString("S01E02-UTF8.mkv"))ee"
    let file3 =
      "d\(bencodeString("length"))i1500e"
      + "\(bencodeString("path"))l\(bencodeString("Extras"))\(bencodeString("Bonus.mkv"))ee"
    let info =
      "d\(bencodeString("files"))l\(file0)\(file1)\(file2)\(file3)e"
      + "\(bencodeString("name"))\(bencodeString("Show.Pack"))"
      + "\(bencodeString("private"))i1ee"
    let root =
      "d\(bencodeString("announce"))\(bencodeString(announce))\(bencodeString("info"))\(info)e"
    return Data(root.utf8)
  }

  private static func makeHTTPResponse(statusCode: Int = 200) throws -> HTTPURLResponse {
    let url = try #require(URL(string: "http://127.0.0.1:9091/transmission/rpc"))
    return try #require(
      HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: [:]
      )
    )
  }

  private static func makeUserDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "preAddWatch")
  }

  private static func decodeRequestBody(_ request: URLRequest) throws -> [String: Any] {
    let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    return try #require(body)
  }

  private static func makeSessionJSON() -> Data {
    Data(
      """
      {
        "result": "success",
        "arguments": {
          "version": "4.0.6",
          "rpc-version": 17,
          "download-dir": "/Volumes/PT/Downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "peer-port": 51413
        }
      }
      """.utf8
    )
  }

  private static func makeStatsJSON() -> Data {
    Data(
      """
      {
        "result": "success",
        "arguments": {
          "activeTorrentCount": 1,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": 1,
          "uploadSpeed": 0
        }
      }
      """.utf8
    )
  }

  // MARK: - Pillar 1: Pre-Add File Tree & files-unwanted

  @Test("TorrentFileParser extracts single-file and multi-file paths, utf-8 paths, and indices")
  func testTorrentFileParserExtractsFileEntries() throws {
    let single = try TorrentFileParser.parse(data: Self.makeSingleFileTorrentData())
    #expect(single.fileCount == 1)
    #expect(single.files.count == 1)
    #expect(single.files[0].index == 0)
    #expect(single.files[0].pathComponents == ["Ubuntu.24.04.iso"])
    #expect(single.files[0].length == 4_096)

    let multi = try TorrentFileParser.parse(data: Self.makeMultiFileTorrentData())
    #expect(multi.fileCount == 4)
    #expect(multi.totalSize == 7_000)
    #expect(multi.files.map(\.index) == [0, 1, 2, 3])
    #expect(multi.files[0].relativePath == "README.nfo")
    #expect(multi.files[1].relativePath == "Season 01/S01E01.mkv")
    #expect(multi.files[2].relativePath == "Season 01/S01E02-UTF8.mkv")
    #expect(multi.files[3].relativePath == "Extras/Bonus.mkv")
  }

  @Test("TorrentFileTreeBuilder builds hierarchy, toggles folders, and computes unwanted indices")
  func testTorrentFileTreeSelectionAndUnwantedComputation() throws {
    let metadata = try TorrentFileParser.parse(data: Self.makeMultiFileTorrentData())
    let tree = TorrentFileTreeBuilder.buildTree(from: metadata.files)

    // Directories sort before top-level files: Extras, Season 01, README.nfo.
    #expect(tree.map(\.name) == ["Extras", "Season 01", "README.nfo"])
    #expect(tree[0].isDirectory)
    #expect(tree[0].descendantFileIndices == [3])
    #expect(tree[0].sizeBytes == 1_500)
    #expect(tree[1].isDirectory)
    #expect(tree[1].descendantFileIndices == [1, 2])
    #expect(tree[1].sizeBytes == 5_000)
    #expect(!tree[2].isDirectory)
    #expect(tree[2].fileIndex == 0)

    var selected = Set(metadata.files.map(\.index))
    #expect(
      TorrentFileTreeBuilder.selectedSizeBytes(for: metadata.files, selectedIndices: selected)
        == 7_000
    )
    #expect(
      TorrentFileTreeBuilder.unwantedFileIndices(for: metadata.files, selectedIndices: selected)
        .isEmpty
    )

    // Deselect entire Extras folder (index 3).
    selected = TorrentFileTreeBuilder.toggling(node: tree[0], in: selected)
    #expect(tree[0].selectionState(in: selected) == .none)
    #expect(
      TorrentFileTreeBuilder.selectedSizeBytes(for: metadata.files, selectedIndices: selected)
        == 5_500
    )
    #expect(
      TorrentFileTreeBuilder.unwantedFileIndices(for: metadata.files, selectedIndices: selected)
        == [3]
    )

    // Deselect one file inside Season 01 -> partial (.some) folder state.
    let ep1Node = try #require(tree[1].children.first)
    selected = TorrentFileTreeBuilder.toggling(node: ep1Node, in: selected)
    #expect(tree[1].selectionState(in: selected) == .some)
    #expect(
      TorrentFileTreeBuilder.selectedSizeBytes(for: metadata.files, selectedIndices: selected)
        == 3_500
    )
    #expect(
      TorrentFileTreeBuilder.unwantedFileIndices(for: metadata.files, selectedIndices: selected)
        == [1, 3]
    )

    // Toggling a partial folder selects all of its descendants.
    selected = TorrentFileTreeBuilder.toggling(node: tree[1], in: selected)
    #expect(tree[1].selectionState(in: selected) == .all)
    #expect(
      TorrentFileTreeBuilder.unwantedFileIndices(for: metadata.files, selectedIndices: selected)
        == [3]
    )
  }

  @Test("TransmissionRPCClient torrent-add sends files-unwanted when non-empty and validates")
  func testRPCAddTorrentFilesUnwanted() async throws {
    let addedJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrent-added": {
            "id": 12,
            "name": "Show.Pack",
            "hashString": "abc123"
          }
        }
      }
      """.utf8
    )

    let transport = Issue5MockRPCTransport { _, _ in
      (addedJSON, try Self.makeHTTPResponse())
    }
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    // Non-empty unwanted indices are sorted and deduplicated.
    _ = try await client.addTorrent(
      metainfoBase64: "AAAA",
      downloadDir: "/Volumes/PT/Shows",
      paused: false,
      labels: [],
      filesUnwanted: [3, 1, 3]
    )
    let firstBody = try Self.decodeRequestBody(try #require(transport.requests.first))
    #expect(firstBody["method"] as? String == "torrent-add")
    let firstArgs = try #require(firstBody["arguments"] as? [String: Any])
    #expect(firstArgs["files-unwanted"] as? [Int] == [1, 3])

    // Empty unwanted list omits files-unwanted key.
    _ = try await client.addTorrent(
      metainfoBase64: "BBBB",
      downloadDir: nil,
      paused: true,
      labels: [],
      filesUnwanted: []
    )
    let secondBody = try Self.decodeRequestBody(transport.requests[1])
    let secondArgs = try #require(secondBody["arguments"] as? [String: Any])
    #expect(secondArgs["files-unwanted"] == nil)

    // Negative file indices are rejected before network I/O.
    await #expect(throws: TransmissionRPCError.invalidArgument("File indices cannot be negative."))
    {
      _ = try await client.addTorrent(
        metainfoBase64: "CCCC",
        filesUnwanted: [-1, 2]
      )
    }
    #expect(transport.requests.count == 2)
  }

  // MARK: - Pillar 2: Watch Folder Automation

  @Test("WatchFolderMonitor ignores baseline files, handles partial writes, and avoids duplicates")
  func testWatchFolderMonitorLifecycleAndPartialWriteRetry() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-WatchTest-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Pre-existing torrent file must NOT be imported.
    let existingFile = tempDir.appendingPathComponent("existing.torrent")
    try Self.makeSingleFileTorrentData(name: "Existing.iso").write(to: existingFile)

    let parseAttempts = ParseAttemptCounter()
    // ~20s unchanged-retry window (400 x 50ms): an in-place rewrite emits no directory
    // vnode (kqueue) event, so retries must outlive CI scheduler stalls before the full write.
    let monitor = WatchFolderMonitor(
      debounceDelay: 0.03,
      retryDelay: 0.05,
      maxParseRetries: 400,
      parseTorrent: { url in
        parseAttempts.increment()
        return try TorrentFileParser.parse(url: url)
      }
    )
    defer { monitor.stop() }

    let discoveredBox = DiscoveredURLsBox()
    let status = monitor.start(
      directoryURL: tempDir,
      onDiscovered: { urls in discoveredBox.append(urls) },
      onStatusChange: { _ in }
    )
    #expect(status == .watching(tempDir.standardizedFileURL.path))

    // Simulate partial write: invalid bencode must enter the retry loop without emitting.
    let delayedFile = tempDir.appendingPathComponent("new-release.torrent")
    try Data("d".utf8).write(to: delayedFile)
    try await TestAsyncWait.waitUntil(
      timeoutNanoseconds: 5_000_000_000,
      description: "partial-write parse attempt"
    ) {
      parseAttempts.value >= 1
    }
    #expect(discoveredBox.flattened.isEmpty)

    try Self.makeSingleFileTorrentData(name: "New.Release.mkv").write(to: delayedFile)
    try await TestAsyncWait.waitUntil(
      timeoutNanoseconds: 5_000_000_000,
      description: "watch folder discovery"
    ) {
      !discoveredBox.flattened.isEmpty
    }

    let firstBatch = discoveredBox.flattened
    #expect(firstBatch.count == 1)
    #expect(firstBatch.first?.lastPathComponent == "new-release.torrent")

    // Triggering another scan without changes must not duplicate discovery.
    // Brief settle window asserts no duplicate emission occurs.
    monitor.triggerManualScanForTesting { urls in discoveredBox.append(urls) }
    try await Task.sleep(nanoseconds: 80_000_000)
    #expect(discoveredBox.flattened.count == 1)

    // Non-existent directory reports .unavailable cleanly.
    let missingDir = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
    let missingStatus = monitor.start(
      directoryURL: missingDir,
      onDiscovered: { _ in },
      onStatusChange: { _ in }
    )
    if case .unavailable = missingStatus {
      // Expected
    } else {
      Issue.record("Expected .unavailable status for missing watch folder, got \(missingStatus)")
    }
  }

  @Test("AppState watch folder openAddSheet mode queues torrents and trashes only on watched add")
  @MainActor
  func testAppStateWatchFolderSheetQueueAndTrash() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-SheetQueue-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileA = tempDir.appendingPathComponent("a.torrent")
    let fileB = tempDir.appendingPathComponent("b.torrent")
    try Self.makeSingleFileTorrentData(name: "A.mkv").write(to: fileA)
    try Self.makeSingleFileTorrentData(name: "B.mkv").write(to: fileB)

    let trashed = RecordedTrashedFiles()
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: MockNotificationDeliverer(),
      trashFileHandler: { url in
        trashed.record(url)
        try FileManager.default.removeItem(at: url)
      }
    )
    defer { appState.stopWatchFolderMonitor() }

    appState.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .openAddSheet,
      moveToTrashAfterImport: true
    )

    await appState.handleWatchFolderDiscovered([fileA, fileB])
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "a.torrent")
    #expect(appState.pendingTorrentFromWatchFolder)

    // Non-watch-folder add must never trash the file.
    appState.finishWatchFolderSheetAdd(for: fileA, fromWatchFolder: false)
    #expect(trashed.all.isEmpty)

    // Watch-folder add without an expected signature fails closed and keeps the file.
    let missingSigTask = appState.finishWatchFolderSheetAdd(for: fileA, fromWatchFolder: true)
    #expect(missingSigTask == nil)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileA.path))

    // Watch-folder add with matching signature moves fileA to Trash asynchronously off @MainActor.
    let fileASignature = try #require(WatchFolderMonitor.statRegularFileSignature(at: fileA))
    appState.finishWatchFolderSheetAdd(
      for: fileA,
      fromWatchFolder: true,
      expectedSignature: fileASignature
    )
    try await TestAsyncWait.waitUntil(
      timeoutNanoseconds: 3_000_000_000,
      description: "watch-folder sheet add trash"
    ) {
      trashed.all.map(\.lastPathComponent) == ["a.torrent"]
    }
    #expect(trashed.all.map(\.lastPathComponent) == ["a.torrent"])

    // Dismissing sheet A advances to queued file B.
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "b.torrent")
    #expect(appState.pendingTorrentFromWatchFolder)

    // Cancelling sheet B does not trash fileB.
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(!appState.isAddTorrentSheetPresented)
    #expect(trashed.all.map(\.lastPathComponent) == ["a.torrent"])
    #expect(FileManager.default.fileExists(atPath: fileB.path))
  }

  @Test("AppState watch folder autoAdd sends torrent-add, trashes on success, keeps on failure")
  @MainActor
  func testAppStateWatchFolderAutoAddAndFailurePreservation() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-AutoAdd-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file1 = tempDir.appendingPathComponent("auto.torrent")
    try Self.makeSingleFileTorrentData(name: "Auto.Release.mkv").write(to: file1)

    let addAttempts = PollPhaseBox()
    let transport = Issue5MockRPCTransport { request, _ in
      let body = try Self.decodeRequestBody(request)
      let method = body["method"] as? String ?? ""
      switch method {
      case "session-get":
        return (Self.makeSessionJSON(), try Self.makeHTTPResponse())
      case "session-stats":
        return (Self.makeStatsJSON(), try Self.makeHTTPResponse())
      case "torrent-get":
        return (
          Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8),
          try Self.makeHTTPResponse()
        )
      case "torrent-add":
        let attempt = addAttempts.phase
        addAttempts.phase = attempt + 1
        if attempt == 0 {
          throw URLError(.timedOut)
        }
        return (
          Data(
            """
            {
              "result": "success",
              "arguments": {
                "torrent-added": {
                  "id": 44,
                  "name": "Auto.Release.mkv",
                  "hashString": "fedcba"
                }
              }
            }
            """.utf8
          ),
          try Self.makeHTTPResponse()
        )
      default:
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), try Self.makeHTTPResponse())
      }
    }

    let trashed = RecordedTrashedFiles()
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: MockNotificationDeliverer(),
      trashFileHandler: { url in
        trashed.record(url)
        try FileManager.default.removeItem(at: url)
      }
    )
    defer { appState.stopWatchFolderMonitor() }

    appState.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .autoAdd,
      autoAddDownloadDir: "/Volumes/PT/Auto",
      autoAddPaused: true,
      moveToTrashAfterImport: true
    )

    // While disconnected, auto-add queues the file without trashing it.
    appState.connectionState = .disconnected("Offline")
    await appState.handleWatchFolderDiscovered([file1])
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file1.path))

    // First reconnect flushes the queued file without needing a second discovery,
    // hits a transient timeout, keeps the file queued, and does not trash it.
    await appState.refresh(forceSessionFetch: true)
    #expect(appState.connectionState.isConnected)
    #expect(addAttempts.phase == 1)
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file1.path))

    // Next connected refresh retries the queued file, succeeds, and trashes it.
    await appState.refresh(forceSessionFetch: false)
    #expect(addAttempts.phase == 2)
    #expect(trashed.all.map(\.lastPathComponent) == ["auto.torrent"])

    let addRequest = try #require(
      transport.requests.first { req in
        (try? Self.decodeRequestBody(req)["method"] as? String) == "torrent-add"
      }
    )
    let addBody = try Self.decodeRequestBody(addRequest)
    let addArgs = try #require(addBody["arguments"] as? [String: Any])
    #expect(addArgs["download-dir"] as? String == "/Volumes/PT/Auto")
    #expect(addArgs["paused"] as? Bool == true)

    // Verify WatchFolderSettings persisted to UserDefaults.
    let reloaded = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: MockNotificationDeliverer()
    )
    #expect(reloaded.watchFolderSettings == appState.watchFolderSettings)
  }

  // MARK: - Pillar 3: Native macOS Notifications

  @Test("SystemNotificationDeliverer safely no-ops outside a .app bundle")
  func testSystemNotificationDelivererSafeInUnbundledEnvironment() async throws {
    let deliverer = SystemNotificationDeliverer(isBundleSupportedProvider: { false })
    let status = await deliverer.authorizationStatus()
    #expect(status == .unavailable)

    let granted = try await deliverer.requestAuthorization()
    #expect(!granted)

    // Must not crash or throw in headless CLI / unit test runs.
    try await deliverer.deliver(
      AppNotificationPayload(
        identifier: "test-1",
        category: .downloadCompleted,
        title: "Download Completed",
        subtitle: "Local",
        body: "Sample.mkv"
      )
    )
  }

  @Test("NotificationEventTracker handles baseline, transitions, dedup, and passkey redaction")
  func testNotificationEventTrackerTransitionsAndRedaction() {
    var tracker = NotificationEventTracker()
    let settings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )

    let downloading = Torrent(
      id: TorrentID("t1"),
      transmissionID: 1,
      name: "Movie.2160p.mkv",
      status: .download,
      percentDone: 0.5,
      totalSize: 2_000,
      leftUntilDone: 1_000,
      rateDownload: 500,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: 1_000,
      eta: 2,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/PT",
      addedDate: 1_700_000_000
    )
    let alreadyCompleted = Torrent(
      id: TorrentID("t2"),
      transmissionID: 2,
      name: "Old.Seed.mkv",
      status: .seed,
      percentDone: 1.0,
      totalSize: 5_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 100,
      uploadRatio: 2.0,
      uploadedEver: 10_000,
      downloadedEver: 5_000,
      eta: -1,
      error: 2,
      errorString: "Pre-existing error",
      downloadDir: "/Volumes/PT",
      addedDate: 1_699_000_000
    )

    // Baseline snapshot suppresses alerts for already-completed and already-errored torrents.
    let baselineEvents = tracker.processTorrentSnapshot(
      [downloading, alreadyCompleted],
      profileName: "Local",
      settings: settings
    )
    #expect(baselineEvents.isEmpty)

    // Transition: torrent 1 finishes AND hits a tracker error containing a passkey.
    let finishedWithError = Torrent(
      id: TorrentID("t1"),
      transmissionID: 1,
      name: "Movie.2160p.mkv",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 100,
      uploadRatio: 0.1,
      uploadedEver: 200,
      downloadedEver: 2_000,
      eta: -1,
      error: 2,
      errorString:
        "Announce failed for https://tracker.example.com/announce.php?passkey=supersecret999",
      downloadDir: "/Volumes/PT",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://tracker.example.com/announce.php?passkey=supersecret999",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Unregistered torrent",
          hasAnnounced: true
        )
      ],
      doneDate: 1_700_000_100
    )

    let secondEvents = tracker.processTorrentSnapshot(
      [finishedWithError, alreadyCompleted],
      profileName: "Local",
      settings: settings
    )
    #expect(secondEvents.count == 2)
    #expect(secondEvents.contains { $0.category == .downloadCompleted })
    let trackerEvent = secondEvents.first { $0.category == .trackerError }
    #expect(trackerEvent != nil)
    #expect(trackerEvent?.body.contains("supersecret999") == false)
    #expect(trackerEvent?.body.contains("passkey=REDACTED") == true)

    // Changing tracker error text while still errored must NOT spam another notification.
    let changedErrorText = Torrent(
      id: TorrentID("t1"),
      transmissionID: 1,
      name: "Movie.2160p.mkv",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 100,
      uploadRatio: 0.1,
      uploadedEver: 200,
      downloadedEver: 2_000,
      eta: -1,
      error: 2,
      errorString: "Connection timed out",
      downloadDir: "/Volumes/PT",
      addedDate: 1_700_000_000,
      doneDate: 1_700_000_100
    )
    let thirdEvents = tracker.processTorrentSnapshot(
      [changedErrorText, alreadyCompleted],
      profileName: "Local",
      settings: settings
    )
    #expect(thirdEvents.isEmpty)

    // Recheck/verify (.check -> .seed) must NOT fire a false Download Completed notification.
    let verifyingCrossSeed = Torrent(
      id: TorrentID("t3"),
      transmissionID: 3,
      name: "CrossSeed.Pack",
      status: .check,
      percentDone: 0.5,
      totalSize: 4_000,
      leftUntilDone: 2_000,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/PT",
      addedDate: 1_700_000_200
    )
    _ = tracker.processTorrentSnapshot(
      [changedErrorText, alreadyCompleted, verifyingCrossSeed],
      profileName: "Local",
      settings: settings
    )
    let verifiedCrossSeed = Torrent(
      id: TorrentID("t3"),
      transmissionID: 3,
      name: "CrossSeed.Pack",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/Volumes/PT",
      addedDate: 1_700_000_200,
      doneDate: 1_700_000_210
    )
    let afterRecheck = tracker.processTorrentSnapshot(
      [changedErrorText, alreadyCompleted, verifiedCrossSeed],
      profileName: "Local",
      settings: settings
    )
    #expect(afterRecheck.isEmpty)

    // Disconnect before ever connected returns nil.
    var freshTracker = NotificationEventTracker()
    #expect(
      freshTracker.recordDisconnected(
        profileName: "Local",
        address: "127.0.0.1:9091",
        errorMessage: "Refused",
        settings: settings
      ) == nil
    )

    // Connected -> Disconnected fires once, then suppresses until reconnected.
    freshTracker.recordConnected()
    let disconnect1 = freshTracker.recordDisconnected(
      profileName: "Local",
      address: "127.0.0.1:9091",
      errorMessage: "Connection lost",
      settings: settings
    )
    #expect(disconnect1?.category == .daemonDisconnected)
    #expect(
      freshTracker.recordDisconnected(
        profileName: "Local",
        address: "127.0.0.1:9091",
        errorMessage: "Still offline",
        settings: settings
      ) == nil
    )

    freshTracker.recordConnected()
    let disconnect2 = freshTracker.recordDisconnected(
      profileName: "Local",
      address: "127.0.0.1:9091",
      errorMessage: "Dropped again",
      settings: settings
    )
    #expect(disconnect2?.category == .daemonDisconnected)

    // Verify Gazelle/UNIT3D path passkeys, query credentials, and userinfo are redacted in
    // tracker error and disconnect notifications.
    let secretTrackerTorrent = Torrent(
      id: TorrentID("t99"),
      transmissionID: 99,
      name: "Secret.Release.mkv",
      status: .seed,
      percentDone: 1.0,
      totalSize: 5_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 5_000,
      downloadedEver: 5_000,
      eta: -1,
      error: 2,
      errorString:
        "Announce failed: https://alice:pwsecret99@pt.example.org/0123456789abcdef0123456789abcdef"
        + "/announce?torrent_pass=tpsecret88&pid=pidsecret77&password=pwval66&secret=secval55",
      downloadDir: "/Volumes/PT",
      addedDate: 1_700_000_300,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://pt.example.org/announce/unit3dsecret44332211",
          lastAnnounceSucceeded: false,
          lastAnnounceResult: "Failed",
          hasAnnounced: true
        )
      ]
    )
    let secretAlerts = tracker.processTorrentSnapshot(
      [changedErrorText, alreadyCompleted, verifiedCrossSeed, secretTrackerTorrent],
      profileName: "Local",
      settings: settings
    )
    let secretTrackerAlert = secretAlerts.first { $0.category == .trackerError }
    #expect(secretTrackerAlert != nil)
    let alertBody = secretTrackerAlert?.body ?? ""
    for leaked in [
      "pwsecret99", "0123456789abcdef0123456789abcdef", "tpsecret88", "pidsecret77", "pwval66",
      "secval55",
    ] {
      #expect(!alertBody.contains(leaked))
    }
    #expect(alertBody.contains("REDACTED:REDACTED@pt.example.org/REDACTED/announce"))
    #expect(alertBody.contains("torrent_pass=REDACTED"))
    #expect(alertBody.contains("pid=REDACTED"))

    freshTracker.recordConnected()
    let secretDisconnect = freshTracker.recordDisconnected(
      profileName: "Remote",
      address: "pt.example.org:9091",
      errorMessage:
        "HTTP 401 for https://bob:discpw99@rpc.example.org/announce/unit3dtoken99887766"
        + "?secret=discsec11",
      settings: settings
    )
    let disconnectBody = secretDisconnect?.body ?? ""
    #expect(!disconnectBody.contains("discpw99"))
    #expect(!disconnectBody.contains("unit3dtoken99887766"))
    #expect(!disconnectBody.contains("discsec11"))
    #expect(disconnectBody.contains("REDACTED:REDACTED@rpc.example.org/announce/REDACTED"))
    #expect(disconnectBody.contains("secret=REDACTED"))
  }

  @Test("AppState delivers lifecycle notifications on poll transitions and persists settings")
  @MainActor
  func testAppStateNotificationDeliveryAndPersistence() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let phaseBox = PollPhaseBox()
    let transport = Issue5MockRPCTransport { request, _ in
      let body = try Self.decodeRequestBody(request)
      let method = body["method"] as? String ?? ""
      let phase = phaseBox.phase

      if phase == 2 {
        throw URLError(.cannotConnectToHost)
      }

      switch method {
      case "session-get":
        return (Self.makeSessionJSON(), try Self.makeHTTPResponse())
      case "session-stats":
        return (Self.makeStatsJSON(), try Self.makeHTTPResponse())
      case "torrent-get":
        if phase == 0 {
          return (
            Data(
              """
              {
                "result": "success",
                "arguments": {
                  "torrents": [
                    {
                      "id": 10,
                      "name": "Debian.ISO",
                      "status": 4,
                      "percentDone": 0.4,
                      "totalSize": 10000,
                      "leftUntilDone": 6000,
                      "rateDownload": 1000,
                      "rateUpload": 0,
                      "uploadRatio": 0.0,
                      "uploadedEver": 0,
                      "downloadedEver": 4000,
                      "eta": 6,
                      "error": 0,
                      "errorString": "",
                      "downloadDir": "/Volumes/PT/Downloads",
                      "addedDate": 1733300000
                    }
                  ]
                }
              }
              """.utf8
            ),
            try Self.makeHTTPResponse()
          )
        }
        return (
          Data(
            """
            {
              "result": "success",
              "arguments": {
                "torrents": [
                  {
                    "id": 10,
                    "name": "Debian.ISO",
                    "status": 6,
                    "percentDone": 1.0,
                    "totalSize": 10000,
                    "leftUntilDone": 0,
                    "rateDownload": 0,
                    "rateUpload": 500,
                    "uploadRatio": 0.5,
                    "uploadedEver": 5000,
                    "downloadedEver": 10000,
                    "eta": -1,
                    "error": 2,
                    "errorString": "Tracker timeout",
                    "downloadDir": "/Volumes/PT/Downloads",
                    "addedDate": 1733300000,
                    "doneDate": 1733300500
                  }
                ]
              }
            }
            """.utf8
          ),
          try Self.makeHTTPResponse()
        )
      default:
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), try Self.makeHTTPResponse())
      }
    }

    let deliverer = MockNotificationDeliverer(initialState: .authorized)
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: deliverer
    )
    appState.notificationSettings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true,
      notifyOnTrackerError: true,
      notifyOnDaemonDisconnected: true
    )

    // Phase 0: initial baseline -> no notifications.
    await appState.refresh(forceSessionFetch: true)
    #expect(appState.connectionState.isConnected)
    #expect(deliverer.delivered.isEmpty)

    // Phase 1: torrent completes and hits tracker error -> 2 notifications.
    phaseBox.phase = 1
    await appState.refresh(forceSessionFetch: false)
    #expect(deliverer.delivered.count == 2)
    #expect(deliverer.delivered.map(\.category).contains(.downloadCompleted))
    #expect(deliverer.delivered.map(\.category).contains(.trackerError))

    // Phase 2: daemon disconnects -> 1 disconnect notification, deduped on next failed poll.
    phaseBox.phase = 2
    await appState.refresh(forceSessionFetch: false)
    #expect(deliverer.delivered.count == 3)
    #expect(deliverer.delivered.last?.category == .daemonDisconnected)

    await appState.refresh(forceSessionFetch: false)
    #expect(deliverer.delivered.count == 3)

    // Verify requestNotificationAuthorization surfaces errors via actionNotice.
    let failingDeliverer = MockNotificationDeliverer(
      initialState: .notDetermined,
      authError: URLError(.cannotLoadFromNetwork)
    )
    let failingAppState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: failingDeliverer
    )
    let granted = await failingAppState.requestNotificationAuthorization()
    #expect(!granted)
    #expect(failingAppState.actionNotice?.style == .warning)

    // Verify NotificationSettings persisted to UserDefaults.
    let reloaded = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: MockNotificationDeliverer()
    )
    #expect(reloaded.notificationSettings == appState.notificationSettings)
  }

  @Test(
    "WatchFolder autoAdd holds torrents when PT Safe Mode verification fails and flushes once safe")
  @MainActor
  func testWatchFolderAutoAddHoldsUntilPTSafeVerified() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "purept-watch-ptsafe-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file1 = tempDir.appendingPathComponent("private-release.torrent")
    try Self.makeSingleFileTorrentData(name: "Private.Release.mkv").write(to: file1)

    // Mode 0: unsafe daemon refusing to disable DHT/LPD.
    // Mode 1: session-set RPC throws error.
    // Mode 2: daemon reports PT safe.
    let modeBox = PollPhaseBox()
    modeBox.phase = 0

    let transport = Issue5MockRPCTransport { request, _ in
      let body = try Self.decodeRequestBody(request)
      let method = body["method"] as? String ?? ""
      let mode = modeBox.phase

      switch method {
      case "session-get":
        let dht = mode < 2 ? "true" : "false"
        let lpd = mode < 2 ? "true" : "false"
        let json = """
          {
            "result": "success",
            "arguments": {
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/Volumes/PT/Downloads",
              "dht-enabled": \(dht),
              "pex-enabled": false,
              "lpd-enabled": \(lpd),
              "peer-port": 51413
            }
          }
          """
        return (Data(json.utf8), try Self.makeHTTPResponse())
      case "session-set":
        if mode == 1 {
          throw URLError(.cannotConnectToHost)
        }
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), try Self.makeHTTPResponse())
      case "session-stats":
        return (Self.makeStatsJSON(), try Self.makeHTTPResponse())
      case "torrent-get":
        return (
          Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8),
          try Self.makeHTTPResponse()
        )
      case "torrent-add":
        return (
          Data(
            """
            {
              "result": "success",
              "arguments": {
                "torrent-added": {
                  "id": 88,
                  "name": "Private.Release.mkv",
                  "hashString": "abc888"
                }
              }
            }
            """.utf8
          ),
          try Self.makeHTTPResponse()
        )
      default:
        return (Data(#"{"result":"success","arguments":{}}"#.utf8), try Self.makeHTTPResponse())
      }
    }

    let trashed = RecordedTrashedFiles()
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: MockNotificationDeliverer(),
      trashFileHandler: { url in
        trashed.record(url)
        try FileManager.default.removeItem(at: url)
      }
    )
    defer { appState.stopWatchFolderMonitor() }

    appState.ptSafeModeEnabled = true
    appState.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .autoAdd,
      autoAddDownloadDir: "/Volumes/PT/Auto",
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    // 1. Direct discovery while connected with unsafe daemon that refuses enforcement:
    //    torrent must be held pending (no torrent-add, file stays on disk).
    appState.connectionState = .connected
    await appState.handleWatchFolderDiscovered([file1])
    #expect(
      !transport.requests.contains {
        (try? Self.decodeRequestBody($0)["method"] as? String) == "torrent-add"
      })
    #expect(trashed.all.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file1.path))

    // 2. Refresh when daemon still refuses PT Safe Mode: held torrent must NOT be added.
    await appState.refresh(forceSessionFetch: true)
    #expect(
      !transport.requests.contains {
        (try? Self.decodeRequestBody($0)["method"] as? String) == "torrent-add"
      })
    #expect(FileManager.default.fileExists(atPath: file1.path))

    // 3. Refresh when session-set fails with RPC error: held torrent must NOT be added.
    modeBox.phase = 1
    await appState.refresh(forceSessionFetch: true)
    #expect(
      !transport.requests.contains {
        (try? Self.decodeRequestBody($0)["method"] as? String) == "torrent-add"
      })
    #expect(FileManager.default.fileExists(atPath: file1.path))

    // 4. Daemon becomes PT-safe: enforcePTSafeModeNow() verifies safety and auto-flushes.
    modeBox.phase = 2
    await appState.enforcePTSafeModeNow()
    #expect(appState.sessionConfig?.isPTSafe == true)
    #expect(
      transport.requests.contains {
        (try? Self.decodeRequestBody($0)["method"] as? String) == "torrent-add"
      })
    #expect(trashed.all.map(\.lastPathComponent) == ["private-release.torrent"])
    #expect(!FileManager.default.fileExists(atPath: file1.path))

    // 5. When ptSafeModeEnabled == false, autoAdd imports even if daemon has DHT/LPD enabled.
    modeBox.phase = 0
    appState.ptSafeModeEnabled = false
    appState.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: true)
    let file2 = tempDir.appendingPathComponent("non-pt-release.torrent")
    try Self.makeSingleFileTorrentData(name: "NonPT.Release.mkv").write(to: file2)
    await appState.handleWatchFolderDiscovered([file2])
    #expect(
      trashed.all.map(\.lastPathComponent) == [
        "private-release.torrent",
        "non-pt-release.torrent",
      ])
  }
}
