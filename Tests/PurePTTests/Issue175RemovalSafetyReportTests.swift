import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue175MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private let torrents: [Torrent]
  private var filesByTransmissionID: [Int: [[String: Any]]]
  private var fileFetchError: Error?

  init(
    torrents: [Torrent],
    filesByTransmissionID: [Int: [[String: Any]]] = [:],
    fileFetchError: Error? = nil
  ) {
    self.torrents = torrents
    self.filesByTransmissionID = filesByTransmissionID
    self.fileFetchError = fileFetchError
  }

  func setFileFetchError(_ error: Error?) {
    lock.withLock { fileFetchError = error }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyData = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
    let method = (json["method"] as? String) ?? ""
    let arguments = (json["arguments"] as? [String: Any]) ?? [:]
    let fields = (arguments["fields"] as? [String]) ?? []

    if method == "session-get" {
      return try makeResponse(
        [
          "result": "success",
          "arguments": [
            "rpc-version": 17,
            "version": "4.0.5",
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413,
          ],
        ],
        url: request.url
      )
    }

    if method == "session-stats" {
      return try makeResponse(
        [
          "result": "success",
          "arguments": [
            "activeTorrentCount": 0,
            "downloadSpeed": 0,
            "uploadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": torrents.count,
          ],
        ],
        url: request.url
      )
    }

    if method == "torrent-get", fields == ["id", "hashString", "files"] {
      if let error = lock.withLock({ fileFetchError }) {
        throw error
      }
      let requestedIDs = (arguments["ids"] as? [Int]) ?? []
      let lookup = lock.withLock { filesByTransmissionID }
      let rows: [[String: Any]] = requestedIDs.compactMap { id in
        guard let files = lookup[id] else { return nil }
        let hash = torrents.first(where: { $0.transmissionID == id })?.hashString ?? "h\(id)"
        return ["id": id, "hashString": hash, "files": files]
      }
      return try makeResponse(
        ["result": "success", "arguments": ["torrents": rows]], url: request.url)
    }

    if method == "torrent-get" {
      let encoded = try JSONEncoder().encode(torrents)
      let parsed = (try? JSONSerialization.jsonObject(with: encoded)) as? [[String: Any]] ?? []
      let requestedIDs = arguments["ids"] as? [Int]
      let lookup = lock.withLock { filesByTransmissionID }
      let rows: [[String: Any]] = parsed.compactMap { row in
        guard let id = (row["transmissionID"] as? Int) ?? (row["id"] as? Int) else { return nil }
        if let requestedIDs, !requestedIDs.contains(id) {
          return nil
        }
        var mutableRow = row
        mutableRow["id"] = id
        if fields.contains("files"), let files = lookup[id] {
          mutableRow["files"] = files
        }
        return mutableRow
      }
      return try makeResponse(
        ["result": "success", "arguments": ["torrents": rows]], url: request.url)
    }

    return try makeResponse(["result": "success", "arguments": [:]], url: request.url)
  }

  private func makeResponse(_ body: [String: Any], url: URL?) throws -> (Data, URLResponse) {
    let data = try JSONSerialization.data(withJSONObject: body)
    let targetURL = try #require(url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc"))
    let response = try #require(
      HTTPURLResponse(url: targetURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )
    return (data, response)
  }
}

private func makeIssue175Torrent(
  id: TorrentID,
  transmissionID: Int,
  name: String,
  downloadDir: String = "/downloads",
  hashString: String,
  files: [TorrentFile] = []
) -> Torrent {
  Torrent(
    id: id,
    transmissionID: transmissionID,
    name: name,
    status: .seed,
    percentDone: 1.0,
    totalSize: 1_000_000,
    leftUntilDone: 0,
    rateDownload: 0,
    rateUpload: 0,
    uploadRatio: 2.0,
    uploadedEver: 2_000_000,
    downloadedEver: 1_000_000,
    eta: -1,
    error: 0,
    errorString: "",
    downloadDir: downloadDir,
    addedDate: 1_700_000_000,
    files: files,
    hashString: hashString,
    isPrivate: true,
    secondsSeeding: 86_400
  )
}

@Suite("Issue #175 Removal Safety Probe Report Tests")
struct Issue175RemovalSafetyReportTests {
  @Test("checkRemovalSafety attaches exact collision report using inspector-cached target files")
  @MainActor
  func probeComputesReportFromInspectorCacheWhenSiblingUnloaded() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue175-inspector")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let target = makeIssue175Torrent(
      id: TorrentID("h1"),
      transmissionID: 1,
      name: "Collection",
      hashString: "h1"
    )
    let sibling = makeIssue175Torrent(
      id: TorrentID("h2"),
      transmissionID: 2,
      name: "Collection",
      hashString: "h2"
    )
    let targetFiles: [[String: Any]] = (0..<2_000).map { index in
      let formatted = String(format: "%05d", index)
      return [
        "name": "Collection/file-\(formatted).mkv",
        "length": 1_000,
        "bytesCompleted": 1_000,
      ]
    }
    let transport = Issue175MockTransport(
      torrents: [target, sibling],
      filesByTransmissionID: [1: targetFiles]
    )
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    state.selectedTorrentID = target.id
    await state.refreshSelectedTorrentInspectorDetails()
    try #require(state.selectedTorrentFilesID == target.id)
    try #require(state.selectedTorrentFilesIdentityKey == target.stableIdentityKey)
    try #require(state.selectedTorrentFiles.count == 2_000)

    // Force the RPC collision file probe to fail so files come strictly from inspector cache.
    transport.setFileFetchError(URLError(.cannotConnectToHost))

    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = state.removalSafetyKey(for: request)
    #expect(key.inspectorIdentityKey == target.stableIdentityKey)

    let probe = try #require(await state.checkRemovalSafety(for: key))
    let expected = state.crossSeedCollisions(
      for: [target],
      extraFilesByTorrentID: probe.result.filesByTorrentID
    )
    if case .failed = probe.result.status {
      // Expected fail-closed result with empty fetched files.
    } else {
      Issue.record("Expected failed probe status, got \(probe.result.status)")
    }
    #expect(probe.result.filesByTorrentID.isEmpty)
    #expect(probe.collisionReport == expected)
    #expect(probe.collisionReport.affectedSiblingCount == 1)
    #expect(
      probe.collisionReport.collisions.first?.reasons == [
        .identicalPayloadPath("/downloads/Collection"),
        .overlappingFilePaths(
          samplePaths: [
            "/downloads/Collection/file-00000.mkv",
            "/downloads/Collection/file-00001.mkv",
            "/downloads/Collection/file-00002.mkv",
          ],
          totalCount: 2_000
        ),
      ]
    )
    #expect(
      !probe.shouldPreselectDeletion(
        for: key,
        hasCollisions: probe.collisionReport.hasCollisions
      )
    )
  }

  @Test("checkRemovalSafety preserves collision warnings for partial batches and failed probes")
  @MainActor
  func probePreservesWarningsForPartialBatchesAndFailures() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue175-partial")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let survivingTarget = makeIssue175Torrent(
      id: TorrentID("h1"),
      transmissionID: 1,
      name: "Collection",
      hashString: "h1",
      files: [
        TorrentFile(name: "Collection/file-00000.mkv", length: 500, bytesCompleted: 500),
        TorrentFile(name: "Collection/file-00001.mkv", length: 500, bytesCompleted: 500),
      ]
    )
    let missingTargetID = TorrentID("h-missing")
    let unloadedSibling = makeIssue175Torrent(
      id: TorrentID("h2"),
      transmissionID: 2,
      name: "Collection",
      hashString: "h2"
    )
    let transport = Issue175MockTransport(
      torrents: [survivingTarget, unloadedSibling],
      fileFetchError: URLError(.timedOut)
    )
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let partialRequest = PendingRemovalRequest(
      torrentIDs: [survivingTarget.id, missingTargetID],
      defaultDeleteLocalData: true
    )
    let partialKey = state.removalSafetyKey(for: partialRequest)
    let partialProbe = try #require(await state.checkRemovalSafety(for: partialKey))
    #expect(partialProbe.result.status == .incomplete)
    #expect(partialProbe.collisionReport == state.crossSeedCollisions(for: [survivingTarget]))
    #expect(partialProbe.collisionReport.hasCollisions)
    #expect(
      partialProbe.collisionReport.collisions.first?.affectedTargetIDs == [survivingTarget.id])

    let singleRequest = PendingRemovalRequest(
      torrentIDs: [survivingTarget.id],
      defaultDeleteLocalData: true
    )
    let singleKey = state.removalSafetyKey(for: singleRequest)
    let failedProbe = try #require(await state.checkRemovalSafety(for: singleKey))
    if case .failed = failedProbe.result.status {
      // Expected fail-closed result.
    } else {
      Issue.record("Expected failed probe status, got \(failedProbe.result.status)")
    }
    #expect(failedProbe.collisionReport == state.crossSeedCollisions(for: [survivingTarget]))
    #expect(failedProbe.collisionReport.hasCollisions)
    #expect(
      !failedProbe.shouldPreselectDeletion(
        for: singleKey,
        hasCollisions: failedProbe.collisionReport.hasCollisions
      )
    )
  }
}
