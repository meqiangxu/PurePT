import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue630QBitTransport: RPCTransport, @unchecked Sendable {
  struct RecordedPost: Sendable {
    let path: String
    let body: String
  }

  private let lock = NSLock()
  private var tagsByHash: [String: String]
  private var infoCallCount = 0
  private var outOfBandHash: String?
  private var outOfBandTags: String?
  private var failRemoveStatusCode: Int?
  private var failAddStatusCode: Int?
  private var posts: [RecordedPost] = []
  private var maindataCallCount = 0
  private var maindataQueries: [String] = []
  private var deltaOnlyAfterFirst = false
  private var onAddTags: (@Sendable () async -> Void)?

  init(
    tagsByHash: [String: String],
    outOfBandHash: String? = nil,
    outOfBandTags: String? = nil,
    failRemoveStatusCode: Int? = nil,
    failAddStatusCode: Int? = nil,
    deltaOnlyAfterFirst: Bool = false
  ) {
    self.tagsByHash = tagsByHash
    self.outOfBandHash = outOfBandHash
    self.outOfBandTags = outOfBandTags
    self.failRemoveStatusCode = failRemoveStatusCode
    self.failAddStatusCode = failAddStatusCode
    self.deltaOnlyAfterFirst = deltaOnlyAfterFirst
  }

  func setOnAddTags(_ handler: (@Sendable () async -> Void)?) {
    lock.withLock { onAddTags = handler }
  }

  func setTags(_ tags: String, for hash: String) {
    lock.withLock { tagsByHash[hash] = tags }
  }

  var recordedPosts: [RecordedPost] {
    lock.withLock { posts }
  }

  var maindataCalls: Int {
    lock.withLock { maindataCallCount }
  }

  var recordedMaindataQueries: [String] {
    lock.withLock { maindataQueries }
  }

  func resetCounts() {
    lock.withLock {
      posts.removeAll()
      infoCallCount = 0
      maindataCallCount = 0
      maindataQueries.removeAll()
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    let bodyString = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""

    if path.hasSuffix("/auth/login") {
      return Self.makeResponse(
        url: url,
        status: 200,
        body: "Ok.",
        headers: ["Set-Cookie": "SID=issue630-sid; Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/webapiVersion") {
      return Self.makeResponse(url: url, status: 200, body: "2.9.3")
    }
    if path.hasSuffix("/app/version") {
      return Self.makeResponse(url: url, status: 200, body: "v4.6.7")
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return Self.makeResponse(url: url, status: 200, body: "0")
    }
    if path.hasSuffix("/transfer/info") {
      let info = #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
      return Self.makeResponse(url: url, status: 200, body: info)
    }
    if path.hasSuffix("/app/preferences") {
      let prefs = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
      return Self.makeResponse(url: url, status: 200, body: prefs)
    }
    if path.hasSuffix("/torrents/categories") {
      return Self.makeResponse(url: url, status: 200, body: "{}")
    }
    if path.hasSuffix("/sync/maindata") {
      let query = url.query ?? ""
      let payload = lock.withLock { () -> String in
        maindataCallCount += 1
        maindataQueries.append(query)
        let isDelta = deltaOnlyAfterFirst && query.contains("rid=") && !query.contains("rid=0")
        if isDelta {
          return "{\"rid\":\(maindataCallCount),\"full_update\":false}"
        }
        var entries: [String] = []
        for (hash, tags) in tagsByHash.sorted(by: { $0.key < $1.key }) {
          entries.append(
            """
            "\(hash)":{"name":"Item \(hash.prefix(4))","tags":"\(tags)","state":"stalledUP",
            "progress":1,"size":1024,"total_size":1024,"amount_left":0,"dlspeed":0,"upspeed":0,
            "ratio":1.0,"uploaded":1024,"downloaded":1024,"eta":8640000,"save_path":"/dl",
            "added_on":1700000000,"last_activity":1700000100}
            """.replacingOccurrences(of: "\n", with: "")
          )
        }
        let joined = entries.joined(separator: ",")
        return "{\"rid\":\(maindataCallCount),\"full_update\":true,\"torrents\":{\(joined)}}"
      }
      return Self.makeResponse(url: url, status: 200, body: payload)
    }
    if path.hasSuffix("/torrents/info") {
      let payload = lock.withLock { () -> String in
        infoCallCount += 1
        if let oobHash = outOfBandHash, let oobTags = outOfBandTags, infoCallCount >= 2 {
          tagsByHash[oobHash] = oobTags
        }
        let entries = tagsByHash.sorted(by: { $0.key < $1.key }).map { hash, tags in
          """
          {"hash":"\(hash)","name":"Item \(hash.prefix(4))","tags":"\(tags)","state":"stalledUP",
          "progress":1,"size":1024,"total_size":1024,"amount_left":0,"dlspeed":0,"upspeed":0,
          "ratio":1.0,"uploaded":1024,"downloaded":1024,"eta":8640000,"save_path":"/dl",
          "added_on":1700000000,"last_activity":1700000100}
          """.replacingOccurrences(of: "\n", with: "")
        }
        return "[\(entries.joined(separator: ","))]"
      }
      return Self.makeResponse(url: url, status: 200, body: payload)
    }
    if path.hasSuffix("/torrents/removeTags") {
      let failure = lock.withLock { () -> Int? in
        posts.append(RecordedPost(path: path, body: bodyString))
        if let status = failRemoveStatusCode {
          return status
        }
        let fields = Self.parseFormBody(bodyString)
        let hashes = (fields["hashes"] ?? "").split(separator: "|").map(String.init)
        let toRemove = Set(
          (fields["tags"] ?? "").split(separator: ",").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
          }
        )
        for hash in hashes {
          let current = (tagsByHash[hash] ?? "")
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !toRemove.contains($0) }
          tagsByHash[hash] = current.joined(separator: ", ")
        }
        return nil
      }
      if let failure {
        return Self.makeResponse(url: url, status: failure, body: "Bad Request")
      }
      return Self.makeResponse(url: url, status: 200, body: "")
    }
    if path.hasSuffix("/torrents/addTags") {
      let (hook, failure) = lock.withLock { () -> ((@Sendable () async -> Void)?, Int?) in
        posts.append(RecordedPost(path: path, body: bodyString))
        let currentHook = onAddTags
        onAddTags = nil
        return (currentHook, failAddStatusCode)
      }
      if let hook {
        await hook()
      }
      if let failure {
        return Self.makeResponse(url: url, status: failure, body: "Bad Request")
      }
      return Self.makeResponse(url: url, status: 200, body: "")
    }
    return Self.makeResponse(url: url, status: 200, body: "[]")
  }

  private static func parseFormBody(_ body: String) -> [String: String] {
    var result: [String: String] = [:]
    for pair in body.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      guard parts.count == 2 else { continue }
      let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
      let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
      result[key] = value
    }
    return result
  }

  private static func makeResponse(
    url: URL,
    status: Int,
    body: String,
    headers: [String: String]? = nil
  ) -> (Data, URLResponse) {
    let response = HTTPURLResponse(
      url: url,
      statusCode: status,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
    if let response {
      return (Data(body.utf8), response)
    }
    return (
      Data(body.utf8),
      URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
    )
  }
}

extension QBittorrentBackend {
  fileprivate func cachedTagsForIssue630(hash: String) -> String? {
    cache.torrentsByHash[hash]?.tags
  }
}

@MainActor
@Suite("Issue #630 partial qBittorrent label undo")
struct Issue630PartialLabelUndoTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)

  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
  }

  private static func makeOriginalRecord(for profile: ServerProfile) -> BatchOperationRecord {
    let delta = BatchLabelDelta.makeSafe(prior: ["Old"], target: ["New"])
    return BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(hashA),
          status: .confirmed,
          labelDelta: delta
        ),
        BatchOperationItem(
          torrentID: TorrentID(hashB),
          status: .confirmed,
          labelDelta: delta
        ),
      ]
    )
  }

  @Test("replaceVerifiedLabels reports partial failure and updates cache after removeTags succeeds")
  func backendReportsPartialFailureAndPreservesSkipped() async throws {
    let transport = Issue630QBitTransport(
      tagsByHash: [Self.hashA: "New", Self.hashB: "External"],
      failAddStatusCode: 400
    )
    let profile = Self.makeProfile()
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let initial = try await backend.getTorrentDelta(target: .all)
    #expect(initial.torrents.count == 2)
    transport.resetCounts()

    let idA = TorrentID(Self.hashA)
    let idB = TorrentID(Self.hashB)
    let result = try await DaemonSafetyOperations.replaceVerifiedLabels(
      expectedLabelsByID: [idA: ["New"], idB: ["New"]],
      newLabels: ["Old"],
      using: backend
    )

    #expect(result.appliedIDs.isEmpty)
    #expect(result.skippedByID == [idB: .staleTarget])
    #expect(result.incompleteByID == [idA: .rpcRejected])
    #expect(result.removedTagsBeforeFailure == true)
    #expect(result.removedTags == ["New"])
    #expect(result.failedAddTags == ["Old"])

    #expect(await backend.cachedTagsForIssue630(hash: Self.hashA) == "")
    #expect(await backend.cachedTagsForIssue630(hash: Self.hashB) == "External")

    let posts = transport.recordedPosts
    #expect(posts.count == 2)
    #expect(posts[0].path.hasSuffix("/torrents/removeTags"))
    #expect(posts[0].body.contains(Self.hashA))
    #expect(!posts[0].body.contains(Self.hashB))
    #expect(posts[1].path.hasSuffix("/torrents/addTags"))
    #expect(posts[1].body.contains(Self.hashA))
    #expect(!posts[1].body.contains(Self.hashB))
  }

  @Test("applyLabelUndo marks partial qBittorrent undo unknown, preserves skip, and refreshes")
  func appStateMarksPartialUndoUnknownAndRefreshesTags() async throws {
    try await L10n.withLanguageMode(.english) {
      let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue630-partial-undo")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

      let profile = Self.makeProfile()
      let transport = Issue630QBitTransport(
        tagsByHash: [Self.hashA: "New", Self.hashB: "New"],
        outOfBandHash: Self.hashB,
        outOfBandTags: "External",
        failAddStatusCode: 400
      )
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      await appState.refresh(forceSessionFetch: true)

      let originalRecord = Self.makeOriginalRecord(for: profile)
      try store.recordIntent(originalRecord, now: Date())
      appState.reloadBatchOperationHistory()

      guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
        Issue.record("Expected label undo preview")
        return
      }
      #expect(preview.eligibleItems.count == 2)
      transport.resetCounts()

      let succeeded = await appState.applyLabelUndo(preview: preview)

      #expect(!succeeded)
      #expect(transport.maindataCalls >= 1)
      #expect(appState.actionNotice?.style == .warning)
      let noticeText = appState.actionNotice?.message ?? ""
      #expect(noticeText.contains("New"))
      #expect(noticeText.contains("Old"))

      let idA = TorrentID(Self.hashA)
      let idB = TorrentID(Self.hashB)
      #expect(appState.torrentsByID[idA]?.labels == [])
      #expect(appState.torrentsByID[idB]?.labels == ["External"])

      let undoRecord = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      let undoA = undoRecord?.items.first { $0.torrentID == idA }
      let undoB = undoRecord?.items.first { $0.torrentID == idB }
      #expect(undoA?.status == .unknown)
      #expect(undoA?.failureCategory == .rpcRejected)
      #expect(undoB?.status == .skipped)
      #expect(undoB?.failureCategory == .staleTarget)

      let refreshedOriginal = appState.batchOperationRecords.first { $0.id == originalRecord.id }
      #expect(refreshedOriginal?.items.allSatisfy { !$0.isUndone } == true)
    }
  }

  @Test("removeTags failure preserves skipped sibling and does not mark partial")
  func appStatePreservesSkippedWhenRemoveTagsFails() async throws {
    try await L10n.withLanguageMode(.english) {
      let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue630-remove-fail")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

      let profile = Self.makeProfile()
      let transport = Issue630QBitTransport(
        tagsByHash: [Self.hashA: "New", Self.hashB: "New"],
        outOfBandHash: Self.hashB,
        outOfBandTags: "External",
        failRemoveStatusCode: 400
      )
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      await appState.refresh(forceSessionFetch: true)

      let originalRecord = Self.makeOriginalRecord(for: profile)
      try store.recordIntent(originalRecord, now: Date())
      appState.reloadBatchOperationHistory()

      guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
        Issue.record("Expected label undo preview")
        return
      }
      transport.resetCounts()

      let succeeded = await appState.applyLabelUndo(preview: preview)

      #expect(!succeeded)
      let idA = TorrentID(Self.hashA)
      let idB = TorrentID(Self.hashB)
      let undoRecord = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      let undoA = undoRecord?.items.first { $0.torrentID == idA }
      let undoB = undoRecord?.items.first { $0.torrentID == idB }
      #expect(undoA?.status == .failed)
      #expect(undoA?.failureCategory == .rpcRejected)
      #expect(undoB?.status == .skipped)
      #expect(undoB?.failureCategory == .staleTarget)
    }
  }

  @Test("Retained shared tags are omitted from addTags and failedAddTags")
  func retainedSharedTagOmittedAndSubsetUndoSkipsAddTags() async throws {
    let idA = TorrentID(Self.hashA)
    let profile = Self.makeProfile()

    let partialTransport = Issue630QBitTransport(
      tagsByHash: [Self.hashA: "Keep, New"],
      failAddStatusCode: 400
    )
    let partialBackend = QBittorrentBackend(profile: profile, transport: partialTransport)
    _ = try await partialBackend.getTorrentDelta(target: .all)
    partialTransport.resetCounts()

    let partialResult = try await DaemonSafetyOperations.replaceVerifiedLabels(
      expectedLabelsByID: [idA: ["Keep", "New"]],
      newLabels: ["Keep", "Old"],
      using: partialBackend
    )

    #expect(partialResult.removedTagsBeforeFailure == true)
    #expect(partialResult.removedTags == ["New"])
    #expect(partialResult.failedAddTags == ["Old"])
    #expect(await partialBackend.cachedTagsForIssue630(hash: Self.hashA) == "Keep")
    let partialPosts = partialTransport.recordedPosts
    #expect(partialPosts.count == 2)
    #expect(partialPosts[1].path.hasSuffix("/torrents/addTags"))
    #expect(partialPosts[1].body.contains("Old"))
    #expect(!partialPosts[1].body.contains("Keep"))

    let subsetTransport = Issue630QBitTransport(
      tagsByHash: [Self.hashA: "Keep, New"],
      failAddStatusCode: 400
    )
    let subsetBackend = QBittorrentBackend(profile: profile, transport: subsetTransport)
    _ = try await subsetBackend.getTorrentDelta(target: .all)
    subsetTransport.resetCounts()

    let subsetResult = try await DaemonSafetyOperations.replaceVerifiedLabels(
      expectedLabelsByID: [idA: ["Keep", "New"]],
      newLabels: ["Keep"],
      using: subsetBackend
    )

    #expect(subsetResult.appliedIDs == [idA])
    #expect(subsetResult.incompleteByID.isEmpty)
    #expect(subsetResult.removedTagsBeforeFailure == false)
    #expect(await subsetBackend.cachedTagsForIssue630(hash: Self.hashA) == "Keep")
    let subsetPosts = subsetTransport.recordedPosts
    #expect(subsetPosts.count == 1)
    #expect(subsetPosts[0].path.hasSuffix("/torrents/removeTags"))
  }

  @Test("Concurrent sync update during addTags is preserved and triggers full resync")
  func concurrentSyncUpdateNotOverwrittenByPartialOverlay() async throws {
    try await L10n.withLanguageMode(.english) {
      let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue630-concurrent-sync")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

      let profile = Self.makeProfile()
      let transport = Issue630QBitTransport(
        tagsByHash: [Self.hashA: "New"],
        failAddStatusCode: 400,
        deltaOnlyAfterFirst: true
      )
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      await appState.refresh(forceSessionFetch: true)

      let delta = BatchLabelDelta.makeSafe(prior: ["Old"], target: ["New"])
      let originalRecord = BatchOperationRecord(
        createdAt: Date(),
        serverID: profile.id,
        serverEngine: profile.engine,
        serverConnectionToken: profile.fleetConnectionToken,
        kind: .labelChange,
        items: [
          BatchOperationItem(
            torrentID: TorrentID(Self.hashA),
            status: .confirmed,
            labelDelta: delta
          )
        ]
      )
      try store.recordIntent(originalRecord, now: Date())
      appState.reloadBatchOperationHistory()

      guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
        Issue.record("Expected label undo preview")
        return
      }
      let targetHash = Self.hashA
      transport.resetCounts()
      transport.setOnAddTags {
        transport.setTags("External", for: targetHash)
        await appState.refresh(forceSessionFetch: false, forceFullSync: true)
      }

      let succeeded = await appState.applyLabelUndo(preview: preview)

      #expect(!succeeded)
      let idA = TorrentID(Self.hashA)
      #expect(appState.torrentsByID[idA]?.labels == ["External"])
      let fullSyncQueries = transport.recordedMaindataQueries.filter { $0.contains("rid=0") }
      #expect(fullSyncQueries.count >= 2)
    }
  }
}
