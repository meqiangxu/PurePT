import Darwin
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue104MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsJSON: String?
  private var filesByID: [Int: [[String: Any]]]
  private var nextError: Error?
  private var removalFlags: [Bool] = []

  var removals: [Bool] {
    lock.withLock { removalFlags }
  }

  func setInventory(_ torrents: [Torrent]?) throws {
    let json = try torrents.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
    lock.withLock { torrentsJSON = json }
  }

  func setFileName(_ name: String, for id: Int) {
    lock.withLock {
      filesByID[id] = [["name": name, "length": 1000, "bytesCompleted": 1000]]
    }
  }

  private var suspendContinuation: CheckedContinuation<Void, Never>?
  private var onTorrentGetFilesStart: (@Sendable () -> Void)?

  init(
    torrentsJSON: String,
    filesByID: [Int: [[String: Any]]] = [:],
    nextError: Error? = nil
  ) {
    self.torrentsJSON = torrentsJSON
    self.filesByID = filesByID
    self.nextError = nextError
  }

  func setSuspensionHook(_ hook: (@Sendable () -> Void)?) {
    lock.lock()
    onTorrentGetFilesStart = hook
    lock.unlock()
  }

  func resumeSuspendedCall() {
    lock.lock()
    let continuation = suspendContinuation
    suspendContinuation = nil
    lock.unlock()
    continuation?.resume()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyData = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
    let method = (json["method"] as? String) ?? ""
    let arguments = (json["arguments"] as? [String: Any]) ?? [:]
    let fields = (arguments["fields"] as? [String]) ?? []

    if method == "torrent-get", fields == ["id", "hashString", "files"] {
      let shouldSuspend: Bool = lock.withLock { onTorrentGetFilesStart != nil }
      if shouldSuspend {
        let hook = lock.withLock { onTorrentGetFilesStart }
        await withCheckedContinuation { continuation in
          lock.withLock {
            suspendContinuation = continuation
          }
          hook?()
        }
      }

      if let error = lock.withLock({ nextError }) {
        throw error
      }

      let requestedIDs = (arguments["ids"] as? [Int]) ?? []
      let dict = lock.withLock { filesByID }
      let rows: [[String: Any]] = requestedIDs.compactMap { id in
        guard let files = dict[id] else { return nil }
        return ["id": id, "hashString": "h\(id)", "files": files]
      }
      let body: [String: Any] = [
        "result": "success",
        "arguments": ["torrents": rows],
      ]
      return try makeResponse(body, url: request.url)
    }

    if method == "torrent-remove" {
      lock.withLock { removalFlags.append(arguments["delete-local-data"] as? Bool ?? false) }
    }

    if method == "session-get" {
      let body: [String: Any] = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "version": "4.0.5",
          "download-dir": "/data",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "peer-port": 51413,
        ],
      ]
      return try makeResponse(body, url: request.url)
    }

    if method == "session-stats" {
      let body: [String: Any] = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "uploadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": 0,
        ],
      ]
      return try makeResponse(body, url: request.url)
    }

    if method == "torrent-get" {
      guard let rawTorrents = lock.withLock({ torrentsJSON }) else {
        throw URLError(.cannotConnectToHost)
      }
      let data = Data(rawTorrents.utf8)
      let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
      let body: [String: Any] = [
        "result": "success",
        "arguments": ["torrents": parsed],
      ]
      return try makeResponse(body, url: request.url)
    }

    return try makeResponse(["result": "success", "arguments": [:]], url: request.url)
  }

  private func makeResponse(_ body: [String: Any], url: URL?) throws -> (Data, URLResponse) {
    let data = try JSONSerialization.data(withJSONObject: body)
    let targetURL = try #require(url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc"))
    let response = try #require(
      HTTPURLResponse(
        url: targetURL,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    )
    return (data, response)
  }
}

private func makeIssue104Torrent(
  id: TorrentID,
  transmissionID: Int? = nil,
  name: String,
  downloadDir: String,
  hashString: String = "",
  totalSize: Int64 = 1_000,
  files: [TorrentFile] = []
) -> Torrent {
  Torrent(
    id: id,
    transmissionID: transmissionID,
    name: name,
    status: .seed,
    percentDone: 1.0,
    totalSize: totalSize,
    leftUntilDone: 0,
    rateDownload: 0,
    rateUpload: 0,
    uploadRatio: 2.0,
    uploadedEver: totalSize * 2,
    downloadedEver: totalSize,
    eta: -1,
    error: 0,
    errorString: "",
    downloadDir: downloadDir,
    addedDate: 1_700_000_000,
    files: files,
    hashString: hashString,
    isPrivate: true,
    secondsSeeding: 86_400,
    doneDate: 1_700_001_000,
    activityDate: 1_700_002_000
  )
}

@Suite("Issue #104 Deletion Safety & Cross-Seed Guardrails")
struct Issue104DeletionSafetyTests {
  // MARK: - PayloadCollisionDetector 200-cap & Prioritization

  @Test("selectCandidateIDsForFileInspection decouples targets from sibling cap and prioritizes")
  func candidateSelectionDecouplingAndPrioritization() {
    let targets = (1...205).map { id in
      makeIssue104Torrent(
        id: TorrentID("target-\(id)"),
        name: "Target.\(id)",
        downloadDir: "/data/movies",
        totalSize: 5_000_000
      )
    }
    let unrelatedSiblings = (1_000..<1_010).map { id in
      makeIssue104Torrent(
        id: TorrentID("sib-\(id)"),
        name: "Unrelated.\(id)",
        downloadDir: "/data/movies",
        totalSize: 123_456
      )
    }
    let sameSizeSibling = makeIssue104Torrent(
      id: TorrentID("sib-2001"),
      name: "SameSize.SameDir",
      downloadDir: "/data/movies",
      totalSize: 5_000_000
    )
    let nestedDirSibling = makeIssue104Torrent(
      id: TorrentID("sib-2002"),
      name: "Nested.Dir",
      downloadDir: "/data/movies/4k",
      totalSize: 999_999
    )
    let rootNestedSibling = makeIssue104Torrent(
      id: TorrentID("sib-2003"),
      name: "feature.mkv",
      downloadDir: "/data/movies/Target.1",
      totalSize: 5_000_000
    )

    let allTorrents =
      targets + unrelatedSiblings + [
        sameSizeSibling,
        nestedDirSibling,
        rootNestedSibling,
      ]
    let fullSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents
    )
    #expect(fullSelection.targetIDs.count == 205)
    #expect(fullSelection.siblingIDs.count == 13)
    #expect(!fullSelection.truncatedSiblings)

    let cappedSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: 3
    )
    #expect(cappedSelection.targetIDs.count == 205)
    #expect(
      cappedSelection.siblingIDs == [
        TorrentID("sib-2003"),
        TorrentID("sib-2002"),
        TorrentID("sib-2001"),
      ]
    )
    #expect(cappedSelection.totalCompatibleSiblings == 13)
    #expect(cappedSelection.truncatedSiblings)
  }

  @Test("Bidirectional unloaded payloadRoots prefix detection avoids false positives")
  func bidirectionalRootPrefixDetection() {
    let parentRelease = makeIssue104Torrent(
      id: TorrentID("h1"),
      name: "Movie.Release",
      downloadDir: "/data",
      hashString: "h1"
    )
    let childRelease = makeIssue104Torrent(
      id: TorrentID("h2"),
      name: "feature.mkv",
      downloadDir: "/data/Movie.Release",
      hashString: "h2"
    )
    let similarPrefix = makeIssue104Torrent(
      id: TorrentID("h3"),
      name: "Movie.Release2",
      downloadDir: "/data",
      hashString: "h3"
    )
    let similarSubdir = makeIssue104Torrent(
      id: TorrentID("h4"),
      name: "other.mkv",
      downloadDir: "/data/Movie.Release2",
      hashString: "h4"
    )

    let reportFromParent = PayloadCollisionDetector.detectCollisions(
      targets: [parentRelease],
      allTorrents: [parentRelease, childRelease, similarPrefix, similarSubdir]
    )
    #expect(reportFromParent.collisions.map(\.id) == [TorrentID("h2")])

    let reportFromChild = PayloadCollisionDetector.detectCollisions(
      targets: [childRelease],
      allTorrents: [parentRelease, childRelease, similarPrefix, similarSubdir]
    )
    #expect(reportFromChild.collisions.map(\.id) == [TorrentID("h1")])

    // Loaded non-overlapping files inside the same parent directory must not collide.
    let loadedA = makeIssue104Torrent(
      id: TorrentID("la"),
      name: "Movie",
      downloadDir: "/data",
      hashString: "la",
      files: [TorrentFile(name: "Movie/a.mkv", length: 100, bytesCompleted: 100)]
    )
    let loadedB = makeIssue104Torrent(
      id: TorrentID("lb"),
      name: "Movie",
      downloadDir: "/data",
      hashString: "lb",
      files: [TorrentFile(name: "Movie/b.mkv", length: 100, bytesCompleted: 100)]
    )
    let loadedReport = PayloadCollisionDetector.detectCollisions(
      targets: [loadedA],
      allTorrents: [loadedA, loadedB]
    )
    // Identical payloadRoot "/data/Movie" matches exact root, whereas distinct subdirs do not.
    #expect(loadedReport.affectedSiblingCount == 1)

    let loadedDisjointA = makeIssue104Torrent(
      id: TorrentID("da"),
      name: "PackA",
      downloadDir: "/data",
      hashString: "da",
      files: [TorrentFile(name: "PackA/a.mkv", length: 100, bytesCompleted: 100)]
    )
    let loadedDisjointB = makeIssue104Torrent(
      id: TorrentID("db"),
      name: "PackB",
      downloadDir: "/data",
      hashString: "db",
      files: [TorrentFile(name: "PackB/b.mkv", length: 100, bytesCompleted: 100)]
    )
    let disjointReport = PayloadCollisionDetector.detectCollisions(
      targets: [loadedDisjointA],
      allTorrents: [loadedDisjointA, loadedDisjointB]
    )
    #expect(disjointReport.affectedSiblingCount == 0)
  }

  // MARK: - AppState.fetchCandidateFilesForCollisionCheck Fail-Closed Paths

  @Test("fetchCandidateFilesForCollisionCheck handles RPC error, disconnect, skip, and stale epoch")
  @MainActor
  func fetchCandidateFilesFailClosedStates() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue104-fetch-states")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let torrentsJSON = """
      [
        {
          "id": 1,
          "name": "Target",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 1.0,
          "uploadedEver": 1000,
          "downloadedEver": 1000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/data",
          "addedDate": 1700000000,
          "hashString": "h1",
          "isPrivate": true
        }
      ]
      """
    let profileA = ServerProfile(name: "A", host: "127.0.0.1", port: 9091)
    let profileB = ServerProfile(name: "B", host: "127.0.0.1", port: 9092)

    // 1. Disconnected with pending candidate -> .disconnected (fail-closed)
    let disconnectedState = AppState(
      profiles: [profileA],
      selectedProfileID: profileA.id,
      transport: Issue104MockTransport(torrentsJSON: torrentsJSON),
      userDefaults: defaults,
      autoStartPolling: false
    )
    let target = makeIssue104Torrent(
      id: TorrentID("t1"),
      name: "Target",
      downloadDir: "/data"
    )
    let disconnectedResult = await disconnectedState.fetchCandidateFilesForCollisionCheck(
      targets: [target]
    )
    #expect(disconnectedResult.status == .disconnected)
    #expect(disconnectedResult.didFailClosed)
    #expect(disconnectedResult.filesByTorrentID.isEmpty)

    // 2. No candidates -> .skippedNoCandidates (not fail-closed)
    let loadedTarget = makeIssue104Torrent(
      id: TorrentID("t99"),
      name: "Loaded",
      downloadDir: "/data",
      files: [TorrentFile(name: "Loaded/f.mkv", length: 10, bytesCompleted: 10)]
    )
    let skippedResult = await disconnectedState.fetchCandidateFilesForCollisionCheck(
      targets: [loadedTarget]
    )
    #expect(skippedResult.status == .skippedNoCandidates)
    #expect(!skippedResult.didFailClosed)

    // 3. RPC error with secret passkey -> .failed(redacted)
    let failingTransport = Issue104MockTransport(
      torrentsJSON: torrentsJSON,
      nextError: NSError(
        domain: "Issue104Test",
        code: 500,
        userInfo: [
          NSLocalizedDescriptionKey:
            "https://tracker.example/announce.php?passkey=supersecret999999"
        ]
      )
    )
    let failingState = AppState(
      profiles: [profileA],
      selectedProfileID: profileA.id,
      transport: failingTransport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await failingState.refresh(forceSessionFetch: true)
    let liveTarget = try #require(failingState.torrents.first)
    let failedResult = await failingState.fetchCandidateFilesForCollisionCheck(targets: [liveTarget]
    )
    #expect(failedResult.didFailClosed)
    #expect(failedResult.filesByTorrentID.isEmpty)
    if case .failed(let detail) = failedResult.status {
      #expect(!detail.contains("supersecret999999"))
    } else {
      Issue.record("Expected .failed status, got \(String(describing: failedResult.status))")
    }

    // 4. Mid-flight profile/epoch switch -> .staleEpoch
    let epochTransport = Issue104MockTransport(
      torrentsJSON: torrentsJSON,
      filesByID: [1: [["name": "Target/f.mkv", "length": 1000, "bytesCompleted": 1000]]]
    )
    let epochState = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: epochTransport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await epochState.refresh(forceSessionFetch: true)
    let epochTarget = try #require(epochState.torrents.first)

    let started = AsyncStream<Void>.makeStream()
    epochTransport.setSuspensionHook {
      started.continuation.yield()
    }
    let fetchTask = Task {
      await epochState.fetchCandidateFilesForCollisionCheck(targets: [epochTarget])
    }
    for await _ in started.stream {
      break
    }
    epochState.selectProfile(profileB.id)
    epochTransport.resumeSuspendedCall()
    let staleResult = await fetchTask.value
    #expect(staleResult.status == .staleEpoch)
    #expect(staleResult.didFailClosed)
    #expect(staleResult.filesByTorrentID.isEmpty)
  }

  // MARK: - HardlinkDetector Intra-Batch, Bounds, Cancellation, & LocalFilePathResolver

  @Test("HardlinkDetector distinguishes intra-batch hardlinks from external hardlinks")
  func hardlinkIntraBatchVsExternalAccounting() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "purept-issue104-hardlinks-\(UUID().uuidString)",
      isDirectory: true
    )
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let fileA = root.appendingPathComponent("a.mkv")
    let fileB = root.appendingPathComponent("b.mkv")
    try Data("payload".utf8).write(to: fileA)
    #expect(Darwin.link(fileA.path, fileB.path) == 0)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = makeIssue104Torrent(
      id: TorrentID("t1"),
      name: "a.mkv",
      downloadDir: root.path,
      files: [TorrentFile(name: "a.mkv", length: 7, bytesCompleted: 7)]
    )
    let torrentB = makeIssue104Torrent(
      id: TorrentID("t2"),
      name: "b.mkv",
      downloadDir: root.path,
      files: [TorrentFile(name: "b.mkv", length: 7, bytesCompleted: 7)]
    )

    // Only 2 links total and both are in the batch -> 0 external links
    let intraBatchOnly = await HardlinkDetector.inspectBatch(
      torrents: [torrentA, torrentB],
      profile: profile
    )
    #expect(intraBatchOnly.hasAnyInspected)
    #expect(!intraBatchOnly.hasHardlinks)
    #expect(intraBatchOnly.totalHardlinkedFiles == 0)
    #expect(intraBatchOnly.hardlinkedTorrentCount == 0)
    #expect(intraBatchOnly.maxLinkCount == 1)

    // Add 1 external hardlink (st_nlink == 3 > 2 batch paths) -> external hardlink detected
    let externalLink = root.appendingPathComponent("library.mkv")
    #expect(Darwin.link(fileA.path, externalLink.path) == 0)

    let withExternal = await HardlinkDetector.inspectBatch(
      torrents: [torrentA, torrentB],
      profile: profile
    )
    #expect(withExternal.hasHardlinks)
    #expect(withExternal.maxLinkCount == 3)
    #expect(withExternal.hardlinkedTorrentCount == 2)
    #expect(withExternal.totalHardlinkedFiles == 2)

    // Two torrents pointing to the SAME canonical path + 1 external link (st_nlink == 2 > 1 path)
    let samePathTorrent1 = makeIssue104Torrent(
      id: TorrentID("t3"),
      name: "b.mkv",
      downloadDir: root.path,
      files: [TorrentFile(name: "b.mkv", length: 7, bytesCompleted: 7)]
    )
    let samePathTorrent2 = makeIssue104Torrent(
      id: TorrentID("t4"),
      name: "b.mkv",
      downloadDir: root.path,
      files: [TorrentFile(name: "b.mkv", length: 7, bytesCompleted: 7)]
    )
    // Unlink fileA so st_nlink == 2 (fileB + library.mkv)
    try fm.removeItem(at: fileA)
    let samePathResult = await HardlinkDetector.inspectBatch(
      torrents: [samePathTorrent1, samePathTorrent2],
      profile: profile
    )
    #expect(samePathResult.hasHardlinks)
    #expect(samePathResult.maxLinkCount == 2)
  }

  @Test("HardlinkDetector bounds attempted entries, maxDepth, and cancellation")
  func hardlinkBoundsAndCancellation() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "purept-issue104-bounds-\(UUID().uuidString)",
      isDirectory: true
    )
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 30 missing files followed by 1 real hardlinked file; maxFiles: 5 must stop at 5 attempts.
    let realFile = root.appendingPathComponent("real.mkv")
    let externalFile = root.appendingPathComponent("ext.mkv")
    try Data("data".utf8).write(to: realFile)
    #expect(Darwin.link(realFile.path, externalFile.path) == 0)

    var files = (0..<30).map {
      TorrentFile(name: "missing-\($0).mkv", length: 4, bytesCompleted: 4)
    }
    files.append(TorrentFile(name: "real.mkv", length: 4, bytesCompleted: 4))

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let missingHeavy = makeIssue104Torrent(
      id: TorrentID("t1"),
      name: "missing",
      downloadDir: root.path,
      files: files
    )
    let knownBoundSummary = await HardlinkDetector.inspectTorrent(
      missingHeavy,
      profile: profile,
      maxFiles: 5
    )
    #expect(knownBoundSummary.availability == .notFound)
    #expect(knownBoundSummary.truncated)

    let batchBoundSummary = await HardlinkDetector.inspectBatch(
      torrents: [missingHeavy],
      profile: profile,
      maxFilesPerTorrent: 5
    )
    #expect(batchBoundSummary.truncated)
    #expect(!batchBoundSummary.hasHardlinks)

    // Unlisted directory depth bound sets truncated = true
    let deepDir = root.appendingPathComponent("Pack/Level1/Level2", isDirectory: true)
    try fm.createDirectory(at: deepDir, withIntermediateDirectories: true)
    try Data("top".utf8).write(to: root.appendingPathComponent("Pack/top.mkv"))
    try Data("deep".utf8).write(to: deepDir.appendingPathComponent("deep.mkv"))

    let unlistedTorrent = makeIssue104Torrent(
      id: TorrentID("t2"),
      name: "Pack",
      downloadDir: root.path
    )
    let depthSummary = await HardlinkDetector.inspectTorrent(
      unlistedTorrent,
      profile: profile,
      maxFiles: 100,
      maxDepth: 0
    )
    #expect(depthSummary.availability == .inspected)
    #expect(depthSummary.truncated)

    // Pre-cancelled Task returns safely without false hardlinks
    let cancelledTask = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      let single = await HardlinkDetector.inspectTorrent(unlistedTorrent, profile: profile)
      let batch = await HardlinkDetector.inspectBatch(torrents: [unlistedTorrent], profile: profile)
      return (single, batch)
    }
    let (cancelledSingle, cancelledBatch) = await cancelledTask.value
    #expect(!cancelledSingle.hasHardlinks)
    #expect(cancelledSingle.availability == .unavailable)
    #expect(cancelledSingle.truncated)
    #expect(!cancelledBatch.hasHardlinks)
    #expect(cancelledBatch.hasUnavailableTargets)
    #expect(cancelledBatch.truncated)
    #expect(!cancelledBatch.hasAnyInspected)
  }

  @Test("LocalFilePathResolver preResolveBaseDirectory matches resolveRelativePath across symlinks")
  func preResolveBaseDirectoryParity() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "purept-issue104-symlinks-\(UUID().uuidString)",
      isDirectory: true
    )
    let base = root.appendingPathComponent("base", isDirectory: true)
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    try fm.createDirectory(
      at: base.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let internalTarget = base.appendingPathComponent("sub/file.mkv")
    try Data("ok".utf8).write(to: internalTarget)
    let outsideTarget = outside.appendingPathComponent("secret.txt")
    try Data("no".utf8).write(to: outsideTarget)

    try fm.createSymbolicLink(
      at: base.appendingPathComponent("safe-link.mkv"),
      withDestinationURL: internalTarget
    )
    try fm.createSymbolicLink(
      at: base.appendingPathComponent("escape-link.txt"),
      withDestinationURL: outsideTarget
    )
    try fm.createSymbolicLink(
      atPath: base.appendingPathComponent("dangling-link.mkv").path,
      withDestinationPath: "sub/nonexistent.mkv"
    )
    try fm.createSymbolicLink(
      atPath: base.appendingPathComponent("loop-a").path,
      withDestinationPath: "loop-b"
    )
    try fm.createSymbolicLink(
      atPath: base.appendingPathComponent("loop-b").path,
      withDestinationPath: "loop-a"
    )
    try fm.createSymbolicLink(
      atPath: base.appendingPathComponent("self-link").path,
      withDestinationPath: "."
    )

    let preResolved = try #require(LocalFilePathResolver.preResolveBaseDirectory(base))
    let cases = [
      "sub/file.mkv",
      "safe-link.mkv",
      "escape-link.txt",
      "dangling-link.mkv",
      "loop-a",
      "self-link",
      "../outside/secret.txt",
      "/etc/passwd",
    ]
    for relPath in cases {
      let legacy = LocalFilePathResolver.resolveRelativePath(relPath, within: base)
      let fast = LocalFilePathResolver.resolveRelativePath(relPath, within: preResolved)
      #expect(fast == legacy)
    }
  }

  @Test(
    "A collision beyond the cap or a missing file list cannot clear removal",
    arguments: [2, 202])
  @MainActor
  func incompleteCollisionCheck(count: Int) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "collision-coverage")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let torrents = (1...count).map { id in
      makeIssue104Torrent(
        id: TorrentID("h\(id)"), transmissionID: id, name: "Release-\(id)",
        downloadDir: "/data", hashString: "h\(id)"
      )
    }
    let target = try #require(torrents.first)
    let sibling = try #require(torrents.last)
    var files: [Int: [[String: Any]]] = [:]
    for id in 1..<count {
      let path = id == 1 ? "shared.mkv" : "other-\(id).mkv"
      files[id] = [["name": path, "length": 1000, "bytesCompleted": 1000]]
    }
    let transport = Issue104MockTransport(
      torrentsJSON: String(decoding: try JSONEncoder().encode(torrents), as: UTF8.self),
      filesByID: files
    )
    let state = AppState(transport: transport, userDefaults: defaults, autoStartPolling: false)
    await state.refresh(forceSessionFetch: true)
    try #require(state.torrents.count == count)
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = state.removalSafetyKey(for: request)
    let probe = try #require(await state.checkRemovalSafety(for: key))
    #expect(!probe.shouldPreselectDeletion(for: key, hasCollisions: false))
    #expect(!probe.permitsDeletion(for: key))
    let result = probe.result
    #expect(result.requestedCandidateCount == min(count, 201))
    #expect(result.truncatedSiblings == (count > 201))
    #expect(result.status == (count > 201 ? .succeeded : .incomplete))
    #expect(result.didFailClosed)
    var complete = result.filesByTorrentID
    #expect(complete[sibling.id] == nil)
    complete[sibling.id] = [TorrentFile(name: "shared.mkv", length: 1000, bytesCompleted: 1000)]
    #expect(state.crossSeedCollisions(for: [target], extraFilesByTorrentID: complete).hasCollisions)
  }

  @Test(
    "Malformed RPC and embedded file paths cannot clear deletion",
    arguments: ["", "  ", ".", "/absolute.mkv", "dir/../outside.mkv", "bad\0file"])
  @MainActor
  func malformedCollisionPaths(path: String) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "malformed-collision")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    func torrent(_ id: Int, paths: [String], directory: String = "/data") -> Torrent {
      makeIssue104Torrent(
        id: TorrentID("h\(id)"), transmissionID: id, name: "Release-\(id)",
        downloadDir: directory, hashString: "h\(id)",
        files: paths.map { TorrentFile(name: $0, length: 10, bytesCompleted: 10) }
      )
    }
    let target = torrent(1, paths: ["shared.mkv"])
    let sibling = torrent(2, paths: [])
    let mixed = ["valid.mkv", path]
    let transport = Issue104MockTransport(
      torrentsJSON: String(decoding: try JSONEncoder().encode([target, sibling]), as: UTF8.self),
      filesByID: [2: mixed.map { ["name": $0, "length": 10, "bytesCompleted": 10] }]
    )
    let state = AppState(transport: transport, userDefaults: defaults, autoStartPolling: false)
    await state.refresh(forceSessionFetch: true)
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    for snapshot in [
      [target, sibling],
      [target, torrent(2, paths: mixed)],
      [torrent(1, paths: mixed)],
    ] {
      state.torrents = snapshot
      let key = state.removalSafetyKey(for: request)
      let probe = try #require(await state.checkRemovalSafety(for: key))
      #expect(probe.result.status == .incomplete)
      #expect(!probe.permitsDeletion(for: key))
      let fresh = try #require(await state.checkRemovalSafety(for: key))
      #expect(!fresh.confirms(probe))
    }

    state.torrents = [target, torrent(2, paths: mixed, directory: "/unrelated")]
    let key = state.removalSafetyKey(for: request)
    let unrelated = try #require(await state.checkRemovalSafety(for: key))
    #expect(unrelated.permitsDeletion(for: key))
  }

  @Test(
    "Fetched Windows file lists with ADS, control chars, or trailing dots/spaces fail closed",
    arguments: [
      "Season 1\\ep01.mkv:zone.identifier",
      "dir\\file\rname.mkv",
      "Season 1\\.. \\ep01.mkv",
      "Season 1\\ep01.mkv.",
      "Season 1\\ep01.mkv ",
    ])
  @MainActor
  func fetchedWindowsInvalidFileListFailsClosed(invalidFile: String) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "windows-fetched-invalid")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let target = makeIssue104Torrent(
      id: TorrentID("h1"), transmissionID: 1, name: "Show",
      downloadDir: "D:\\Torrents", hashString: "h1"
    )
    let sibling = makeIssue104Torrent(
      id: TorrentID("h2"), transmissionID: 2, name: "Show",
      downloadDir: "D:\\Torrents", hashString: "h2"
    )
    let transport = Issue104MockTransport(
      torrentsJSON: String(decoding: try JSONEncoder().encode([target, sibling]), as: UTF8.self),
      filesByID: [
        1: [["name": "Season 1\\ep01.mkv", "length": 10, "bytesCompleted": 10]],
        2: [["name": invalidFile, "length": 10, "bytesCompleted": 10]],
      ]
    )
    let state = AppState(transport: transport, userDefaults: defaults, autoStartPolling: false)
    await state.refresh(forceSessionFetch: true)
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = state.removalSafetyKey(for: request)
    let probe = try #require(await state.checkRemovalSafety(for: key))
    #expect(probe.result.status == .incomplete)
    #expect(probe.result.didFailClosed)
    #expect(!probe.permitsDeletion(for: key))
  }

  @Test("Reclaim confirmation rechecks eligibility after the final inventory refresh")
  @MainActor
  func reclaimRemovalRechecksActivity() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "reclaim-activity")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let target = makeIssue104Torrent(
      id: TorrentID("h1"), transmissionID: 1, name: "Seed", downloadDir: "/data", hashString: "h1"
    )
    let transport = Issue104MockTransport(torrentsJSON: "[]")
    try transport.setInventory([target])
    let state = AppState(
      transport: transport, userDefaults: defaults, autoStartPolling: false,
      nowProvider: { Date(timeIntervalSince1970: 1_760_000_040) }
    )
    await state.refresh(forceSessionFetch: true)
    state.hitAndRunPolicy.isEnabled = false
    state.reclaimCriteria = ReclaimCriteria(minInactiveDays: 30, minSizeBytes: 0, minSeeders: 0)
    let report = try #require(await state.loadReclaimReport())
    let request = try #require(state.makeReclaimRemovalRequest(for: [target.id], in: report))
    let key = state.removalSafetyKey(for: request)
    try transport.setInventory([target.updatingOptimisticFields(rateUpload: 512)])
    await state.removeTorrents([target], deleteLocalData: true, verifiedKey: key)
    #expect(transport.removals.isEmpty)
    #expect(state.torrent(withID: target.id)?.isActive == true)
    #expect(state.removalSafetyKey(for: request) == key)

    try transport.setInventory([target])
    await state.refresh(forceFullSync: true)
    await state.removeTorrents([target], deleteLocalData: true, verifiedKey: key)
    #expect(transport.removals == [true])
  }

  @Test("Local deletion checks the daemon inventory even between polls")
  @MainActor
  func removalRechecksDaemonInventory() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "removal-inventory")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    func torrent(_ id: Int) -> Torrent {
      makeIssue104Torrent(
        id: TorrentID("h\(id)"), transmissionID: id, name: "Release-\(id)",
        downloadDir: "/data", hashString: "h\(id)"
      )
    }
    let target = torrent(1)
    let transport = Issue104MockTransport(torrentsJSON: "[]")
    try transport.setInventory([target])
    transport.setFileName("shared.mkv", for: 1)
    transport.setFileName("shared.mkv", for: 2)
    let state = AppState(transport: transport, userDefaults: defaults, autoStartPolling: false)
    await state.refresh(forceSessionFetch: true)
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = state.removalSafetyKey(for: request)
    let initial = try #require(await state.checkRemovalSafety(for: key))
    try #require(initial.permitsDeletion(for: key))

    // Another client adds a cross-seed without a poll updating the sheet.
    try transport.setInventory([target, torrent(2)])
    let repeated = try #require(await state.checkRemovalSafety(for: key))
    try #require(repeated.confirms(initial))
    await state.removeTorrents([target], deleteLocalData: true, verifiedKey: key)
    #expect(transport.removals.isEmpty)
    #expect(state.torrent(withID: torrent(2).id) != nil)

    try transport.setInventory([target])
    await state.refresh(forceFullSync: true)
    try #require(state.removalSafetyKey(for: request) == key)
    try transport.setInventory(nil)
    await state.removeTorrents([target], deleteLocalData: true, verifiedKey: key)
    #expect(transport.removals.isEmpty)

    try transport.setInventory([target])
    await state.refresh(forceFullSync: true)
    await state.removeTorrents([target], deleteLocalData: true, verifiedKey: key)
    #expect(transport.removals == [true])
  }

  @Test(
    "An unknown sibling directory prevents local deletion",
    arguments: ["", "  ", "../data", "/bad\0dir"])
  @MainActor
  func unresolvableSiblingDirectory(directory: String) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "unknown-directory")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.connectionState = .connected
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    let files = [TorrentFile(name: "shared.mkv", length: 10, bytesCompleted: 10)]
    let target = makeIssue104Torrent(
      id: TorrentID("a"), name: "Target", downloadDir: "/data", hashString: "a", files: files
    )
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    for siblingFiles in [[], files] {
      let sibling = makeIssue104Torrent(
        id: TorrentID("b"), name: "Sibling", downloadDir: directory, hashString: "b",
        files: siblingFiles
      )
      state.torrents = [target, sibling]
      let key = state.removalSafetyKey(for: request)
      let probe = try #require(await state.checkRemovalSafety(for: key))
      #expect(probe.result.status == .incomplete)
      #expect(!probe.shouldPreselectDeletion(for: key, hasCollisions: false))
      #expect(!probe.permitsDeletion(for: key))
    }
  }

  @Test("Removal sheet invalidates clearance on new siblings, renames and target changes")
  @MainActor
  func removalSheetInvalidation() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "removal-invalidation")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    func torrent(_ id: Int, _ name: String, path: String, directory: String = "/data") -> Torrent {
      makeIssue104Torrent(
        id: .fallback(transmissionID: id), transmissionID: id, name: name,
        downloadDir: directory, files: [TorrentFile(name: path, length: 1000, bytesCompleted: 1000)]
      )
    }
    let transport = Issue104MockTransport(torrentsJSON: "[]")
    let state = AppState(transport: transport, userDefaults: defaults, autoStartPolling: false)
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    let target = torrent(1, "Target", path: "shared.mkv")
    let sibling = torrent(2, "Sibling", path: "other.mkv")
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    state.torrents = [target]
    let initial = state.removalSafetyKey(for: request)
    let first = try #require(await state.checkRemovalSafety(for: initial))
    #expect(first.shouldPreselectDeletion(for: initial, hasCollisions: false))
    state.torrents = [target, sibling]
    let withSibling = state.removalSafetyKey(for: request)
    #expect(!first.permitsDeletion(for: withSibling))
    let updated = try #require(await state.checkRemovalSafety(for: withSibling))
    #expect(!updated.confirms(first))

    state.torrents = [target, torrent(2, "Sibling", path: "shared.mkv")]
    let renamed = state.removalSafetyKey(for: request)
    #expect(!updated.permitsDeletion(for: renamed))
    #expect(state.crossSeedCollisions(for: [target]).hasCollisions)
    let collision = try #require(await state.checkRemovalSafety(for: renamed))
    #expect(!collision.shouldPreselectDeletion(for: renamed, hasCollisions: true))
    await state.removeTorrents([target], deleteLocalData: true, verifiedKey: withSibling)
    #expect(transport.removals.isEmpty)

    for changed in [
      torrent(1, "Renamed", path: "shared.mkv"),
      torrent(1, "Target", path: "other.mkv"),
      torrent(1, "Target", path: "shared.mkv", directory: "/elsewhere"),
    ] {
      state.torrents = [changed, sibling]
      #expect(!updated.permitsDeletion(for: state.removalSafetyKey(for: request)))
    }
    state.torrents = [target, sibling]
    await state.removeTorrents([target], deleteLocalData: false, verifiedKey: initial)
    #expect(transport.removals == [false])
  }

  @Test("Removal confirmation expires when the external hardlink disappears")
  @MainActor
  func removalSheetRechecksHardlinks() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "removal-hardlinks")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("target.mkv")
    let library = root.appendingPathComponent("library.mkv")
    try Data([1]).write(to: file)
    try fm.linkItem(at: file, to: library)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile], selectedProfileID: profile.id, userDefaults: defaults,
      autoStartPolling: false
    )
    state.connectionState = .connected
    let target = makeIssue104Torrent(
      id: TorrentID("target"), name: "target.mkv", downloadDir: root.path,
      files: [TorrentFile(name: "target.mkv", length: 1, bytesCompleted: 1)]
    )
    state.torrents = [target]
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = state.removalSafetyKey(for: request)
    let initial = try #require(await state.checkRemovalSafety(for: key))
    try #require(initial.hardlinks.hasHardlinks)
    try #require(initial.permitsDeletion(for: key))

    try fm.removeItem(at: library)
    let fresh = try #require(await state.checkRemovalSafety(for: key))
    try #require(!fresh.hardlinks.hasHardlinks)
    #expect(!fresh.confirms(initial))
    #expect(fresh.permitsDeletion(for: key))
  }

  @Test("Removal sheet denies local deletion when a batch target disappears")
  @MainActor
  func removalSheetRequiresCompleteBatch() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "removal-batch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.connectionState = .connected
    let targets = (1...2).map { id in
      makeIssue104Torrent(
        id: .fallback(transmissionID: id), transmissionID: id, name: "target-\(id)",
        downloadDir: "/data",
        files: [TorrentFile(name: "\(id).mkv", length: 1, bytesCompleted: 1)]
      )
    }
    state.torrents = targets
    let request = PendingRemovalRequest(torrentIDs: targets.map(\.id), defaultDeleteLocalData: true)
    let key = state.removalSafetyKey(for: request)
    let initial = try #require(await state.checkRemovalSafety(for: key))
    try #require(initial.permitsDeletion(for: key))

    state.torrents = Array(targets.prefix(1))
    let partialKey = state.removalSafetyKey(for: request)
    let partial = try #require(await state.checkRemovalSafety(for: partialKey))
    #expect(!partial.permitsDeletion(for: partialKey))
    #expect(!partial.shouldPreselectDeletion(for: partialKey, hasCollisions: false))
    #expect(partial.result.status == .incomplete)
  }

  @Test("Removal confirmation rechecks RPC-only paths and drops canceled probes")
  @MainActor
  func removalSheetRechecksFetchedPaths() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "removal-recheck")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let torrents = (1...2).map { (id: Int) in
      makeIssue104Torrent(
        id: TorrentID("h\(id)"), transmissionID: id, name: "Release-\(id)",
        downloadDir: "/data", hashString: "h\(id)"
      )
    }
    let transport = Issue104MockTransport(
      torrentsJSON: String(decoding: try JSONEncoder().encode(torrents), as: UTF8.self)
    )
    transport.setFileName("shared.mkv", for: 1)
    transport.setFileName("other.mkv", for: 2)
    let state = AppState(transport: transport, userDefaults: defaults, autoStartPolling: false)
    await state.refresh(forceSessionFetch: true)
    try #require(state.torrents.count == 2)
    let target = try #require(torrents.first)
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    try #require(state.liveTorrents(for: request).count == 1)
    let key = state.removalSafetyKey(for: request)
    let initial = try #require(await state.checkRemovalSafety(for: key))
    try #require(initial.permitsDeletion(for: key))
    let unchanged = try #require(await state.checkRemovalSafety(for: key))
    #expect(unchanged.confirms(initial))
    transport.setFileName("shared.mkv", for: 2)
    let changed = try #require(await state.checkRemovalSafety(for: key))
    #expect(!changed.confirms(initial))
    let collisions = state.crossSeedCollisions(
      for: state.liveTorrents(for: request), extraFilesByTorrentID: changed.result.filesByTorrentID
    )
    #expect(collisions.hasCollisions)

    let started = AsyncStream<Void>.makeStream()
    transport.setSuspensionHook { started.continuation.finish() }
    let task = Task {
      defer { started.continuation.finish() }
      return await state.checkRemovalSafety(for: key)
    }
    for await _ in started.stream {}
    task.cancel()
    transport.resumeSuspendedCall()
    #expect(await task.value == nil)
    #expect(transport.removals.isEmpty)
  }

  // MARK: - RemovalConfirmationPolicy

  @Test("RemovalConfirmationPolicy gates button, auto-disable, and green banner")
  func confirmationPolicyBehavior() {
    #expect(
      RemovalConfirmationPolicy.isConfirmDisabled(
        torrentCount: 1,
        deleteLocalData: true,
        isProbingSafety: true
      )
    )
    #expect(
      !RemovalConfirmationPolicy.isConfirmDisabled(
        torrentCount: 1,
        deleteLocalData: false,
        isProbingSafety: true
      )
    )
    #expect(
      RemovalConfirmationPolicy.isConfirmDisabled(
        torrentCount: 0,
        deleteLocalData: false,
        isProbingSafety: false
      )
    )

    #expect(
      RemovalConfirmationPolicy.shouldAutoDisableDeleteLocalData(
        requiresRemovalWarning: false,
        hasCollisions: false,
        collisionProbeDidFail: true
      )
    )
    #expect(
      RemovalConfirmationPolicy.shouldAutoDisableDeleteLocalData(
        requiresRemovalWarning: false,
        hasCollisions: true,
        collisionProbeDidFail: false
      )
    )

    #expect(
      RemovalConfirmationPolicy.shouldShowGreenReclaimClearedBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        allTargetsSatisfied: true,
        requiresRemovalWarning: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        collisionProbeDidFail: false,
        isProbingSafety: false,
        hasExternalHardlinks: false
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowGreenReclaimClearedBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: false,
        allTargetsSatisfied: true,
        requiresRemovalWarning: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        collisionProbeDidFail: false,
        isProbingSafety: false,
        hasExternalHardlinks: false
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowGreenReclaimClearedBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        allTargetsSatisfied: true,
        requiresRemovalWarning: false,
        hasCollisions: true,
        hasProtectedCollidingSiblings: true,
        collisionProbeDidFail: false,
        isProbingSafety: false,
        hasExternalHardlinks: false
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowGreenReclaimClearedBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        allTargetsSatisfied: true,
        requiresRemovalWarning: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        collisionProbeDidFail: false,
        isProbingSafety: false,
        hasExternalHardlinks: true
      )
    )
  }

  @Test("PayloadCollisionDetector.payloadGroups groups exact loaded file path == unloaded root")
  func payloadGroupsExactFilePathToUnloadedRootMatch() {
    let loadedMultiFile = makeIssue104Torrent(
      id: TorrentID("h-loaded"),
      name: "SeasonPack",
      downloadDir: "/data",
      hashString: "h-loaded",
      files: [
        TorrentFile(name: "SeasonPack/ep1.mkv", length: 500, bytesCompleted: 500),
        TorrentFile(name: "SeasonPack/ep2.mkv", length: 500, bytesCompleted: 500),
      ]
    )
    let unloadedSingleFile = makeIssue104Torrent(
      id: TorrentID("h-unloaded"),
      name: "ep1.mkv",
      downloadDir: "/data/SeasonPack",
      hashString: "h-unloaded"
    )
    let unrelated = makeIssue104Torrent(
      id: TorrentID("h-other"),
      name: "Other.mkv",
      downloadDir: "/data",
      hashString: "h-other"
    )

    let groups = PayloadCollisionDetector.payloadGroups(
      for: [loadedMultiFile, unloadedSingleFile, unrelated]
    )
    #expect(groups[TorrentID("h-loaded")] == groups[TorrentID("h-unloaded")])
    #expect(groups[TorrentID("h-loaded")] != groups[TorrentID("h-other")])
  }

  @Test("AppState.inspectHardlinks single and batch overloads honor precedence and intra-batch")
  @MainActor
  func appStateInspectHardlinksOverloads() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue104-appstate-hl")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "purept-issue104-appstate-hl-\(UUID().uuidString)",
      isDirectory: true
    )
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let fileA = root.appendingPathComponent("alpha.mkv")
    let fileB = root.appendingPathComponent("beta.mkv")
    let fileExt = root.appendingPathComponent("library.mkv")
    try Data("alpha".utf8).write(to: fileA)
    #expect(Darwin.link(fileA.path, fileB.path) == 0)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    // Unlisted torrent whose name does not match alpha.mkv, so explicit files must take precedence
    let torrentA = makeIssue104Torrent(
      id: TorrentID("t1"),
      name: "MissingName",
      downloadDir: root.path
    )
    let torrentB = makeIssue104Torrent(
      id: TorrentID("t2"),
      name: "beta.mkv",
      downloadDir: root.path,
      files: [TorrentFile(name: "beta.mkv", length: 5, bytesCompleted: 5)]
    )

    // Without explicit files, torrentA is .notFound; with explicit files, it finds alpha.mkv
    let missingSingle = await state.inspectHardlinks(for: torrentA)
    #expect(missingSingle.availability == .notFound)

    let explicitSingle = await state.inspectHardlinks(
      for: torrentA,
      files: [TorrentFile(name: "alpha.mkv", length: 5, bytesCompleted: 5)]
    )
    #expect(explicitSingle.availability == .inspected)
    #expect(explicitSingle.hasHardlinks)
    #expect(explicitSingle.maxLinkCount == 2)

    // Batch overload with intra-batch pair only -> 0 external hardlinks
    let batchIntraOnly = await state.inspectHardlinks(
      for: [torrentA, torrentB],
      filesByTorrentID: [
        TorrentID("t1"): [TorrentFile(name: "alpha.mkv", length: 5, bytesCompleted: 5)]
      ]
    )
    #expect(batchIntraOnly.hasAnyInspected)
    #expect(!batchIntraOnly.hasHardlinks)

    // Adding an external link raises st_nlink to 3 -> external hardlink detected
    #expect(Darwin.link(fileA.path, fileExt.path) == 0)
    let batchWithExternal = await state.inspectHardlinks(
      for: [torrentA, torrentB],
      filesByTorrentID: [
        TorrentID("t1"): [TorrentFile(name: "alpha.mkv", length: 5, bytesCompleted: 5)]
      ]
    )
    #expect(batchWithExternal.hasHardlinks)
    #expect(batchWithExternal.maxLinkCount == 3)
  }
}
