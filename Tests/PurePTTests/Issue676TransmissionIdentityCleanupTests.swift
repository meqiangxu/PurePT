import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue676MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsArrayJSON: [[String: Any]]
  private var removedIDBatches: [[String]] = []

  init(torrentsJSON: String) {
    let data = Data(torrentsJSON.utf8)
    self.torrentsArrayJSON =
      (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  var removeCalls: [[String]] {
    lock.withLock { removedIDBatches }
  }

  func setTorrentsJSON(_ json: String) {
    lock.withLock {
      torrentsArrayJSON =
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]) ?? []
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let responseObject: [String: Any]
    switch method {
    case "session-get":
      responseObject = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "version": "4.0.5",
          "download-dir": "/downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
    case "torrent-get":
      let torrents = lock.withLock { torrentsArrayJSON }
      responseObject = [
        "result": "success",
        "arguments": ["torrents": torrents],
      ]
    case "torrent-remove":
      let rawIDs = arguments["ids"] as? [Any] ?? []
      let stringIDs = rawIDs.map { "\($0)" }
      lock.withLock { removedIDBatches.append(stringIDs) }
      responseObject = [
        "result": "success",
        "arguments": [String: Any](),
      ]
    default:
      responseObject = [
        "result": "success",
        "arguments": [String: Any](),
      ]
    }

    let data = try JSONSerialization.data(withJSONObject: responseObject)
    let url = try #require(
      request.url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc")
    )
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    )
    return (data, response)
  }
}

@Suite("Issue 676 Transmission Identity Cleanup Safety")
@MainActor
struct Issue676TransmissionIdentityCleanupTests {
  private static let canonicalHash = String(format: "%040x", 0x676A)

  private static func torrentJSON(
    id: Int,
    hash: String?,
    name: String,
    host: String = "tracker.example.org",
    result: String = "Unregistered torrent"
  ) -> String {
    let hashField = hash.map { "\"hashString\": \"\($0)\"," } ?? ""
    return """
      {
        "id": \(id),
        \(hashField)
        "name": "\(name)",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 2048,
        "sizeWhenDone": 2048,
        "leftUntilDone": 0,
        "haveValid": 2048,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.0,
        "uploadedEver": 2048,
        "downloadedEver": 2048,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 1700000000,
        "doneDate": 1700000100,
        "activityDate": 1700000200,
        "secondsSeeding": 3600,
        "isPrivate": true,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://\(host)/announce",
            "host": "\(host)",
            "lastAnnounceSucceeded": false,
            "lastAnnounceResult": "\(result)",
            "lastAnnounceTime": 1700000000,
            "hasAnnounced": true
          }
        ],
        "files": [
          {
            "name": "\(name)/file.bin",
            "length": 2048,
            "bytesCompleted": 2048
          }
        ]
      }
      """
  }

  private static func makeState(
    transport: Issue676MockTransport,
    defaults: UserDefaults
  ) -> AppState {
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    // Disable H&R so only identity safety blocks removal.
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: false,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true
    )
    return state
  }

  @Test("Policy rejects fallback and non-unique identities before cleanup")
  func policyRejectsFallbackAndNonUniqueIdentities() {
    let now = Date(timeIntervalSince1970: 1_700_005_000)
    let serverID = UUID()
    let fallbackID = TorrentID.fallback(transmissionID: 42)
    let canonicalID = TorrentID(Self.canonicalHash)

    let fallbackTorrent = Torrent(
      id: fallbackID,
      transmissionID: 42,
      name: "Fallback Task",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_048,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 2_048,
      downloadedEver: 2_048,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000
    )
    let fallbackTask = TrackerFailureTaskRecord(
      serverID: serverID,
      serverName: "Local",
      torrentID: fallbackID,
      torrentName: "Fallback Task",
      site: "tracker.example.org",
      cause: .explicitRemoval,
      firstObservedAt: now,
      lastObservedAt: now,
      lastSucceededAt: nil,
      redactedEvidence: "Unregistered torrent",
      dictionaryEntryID: "unregistered_torrent",
      hasHealthyTracker: false
    )
    let fallbackReason = TrackerCleanupRemovalPolicy.evaluateSkipReason(
      task: fallbackTask,
      liveTorrent: fallbackTorrent,
      expectedConnectionToken: "tok",
      liveConnectionToken: "tok",
      expectedGeneration: 1,
      liveGeneration: 1,
      isStillFailing: true,
      hitAndRunProtected: false,
      hitAndRunVerified: true,
      isUserRetained: false,
      archiveWasCancelled: false,
      hasUniqueLiveIdentity: true
    )
    #expect(fallbackReason == .unresolvedIdentity)
    #expect(fallbackReason?.failureCategory == .unverifiedTarget)

    let canonicalTorrent = Torrent(
      id: canonicalID,
      transmissionID: 42,
      name: "Canonical Task",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_048,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 2_048,
      downloadedEver: 2_048,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000
    )
    let canonicalTask = TrackerFailureTaskRecord(
      serverID: serverID,
      serverName: "Local",
      torrentID: canonicalID,
      torrentName: "Canonical Task",
      site: "tracker.example.org",
      cause: .explicitRemoval,
      firstObservedAt: now,
      lastObservedAt: now,
      lastSucceededAt: nil,
      redactedEvidence: "Unregistered torrent",
      dictionaryEntryID: "unregistered_torrent",
      hasHealthyTracker: false
    )
    let duplicateReason = TrackerCleanupRemovalPolicy.evaluateSkipReason(
      task: canonicalTask,
      liveTorrent: canonicalTorrent,
      expectedConnectionToken: "tok",
      liveConnectionToken: "tok",
      expectedGeneration: 1,
      liveGeneration: 1,
      isStillFailing: true,
      hitAndRunProtected: false,
      hitAndRunVerified: true,
      isUserRetained: false,
      archiveWasCancelled: false,
      hasUniqueLiveIdentity: false
    )
    #expect(duplicateReason == .unresolvedIdentity)

    let uniqueReason = TrackerCleanupRemovalPolicy.evaluateSkipReason(
      task: canonicalTask,
      liveTorrent: canonicalTorrent,
      expectedConnectionToken: "tok",
      liveConnectionToken: "tok",
      expectedGeneration: 1,
      liveGeneration: 1,
      isStillFailing: true,
      hitAndRunProtected: false,
      hitAndRunVerified: true,
      isUserRetained: false,
      archiveWasCancelled: false,
      hasUniqueLiveIdentity: true
    )
    #expect(uniqueReason == nil)
  }

  @Test("Fallback ID is rejected in preview and after numeric ID replacement")
  func fallbackIDRejectedInPreviewAndAfterReplacement() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue676-fallback-cleanup"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let initialJSON = Self.torrentJSON(id: 42, hash: nil, name: "Original Task Without Hash")
    let transport = Issue676MockTransport(torrentsJSON: "[\(initialJSON)]")
    let state = Self.makeState(transport: transport, defaults: defaults)

    let refreshed = await state.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(refreshed)
    #expect(state.torrents.count == 1)
    #expect(state.torrents[0].id == TorrentID.fallback(transmissionID: 42))

    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)

    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.items.count == 1)
    #expect(preview.items[0].recoveryCoverage == .unresolvedIdentity)
    #expect(preview.items[0].skipReason == .unresolvedIdentity)
    #expect(!preview.items[0].canRemoveTaskOnly)
    #expect(preview.eligibleCount == 0)
    #expect(!preview.canConfirm)

    let previewResult = await state.executeTrackerCleanupTaskOnlyRemoval(preview: preview)
    #expect(previewResult.confirmedCount == 0)
    #expect(previewResult.skippedCount == 1)
    #expect(previewResult.outcomes.first?.skipReason == .unresolvedIdentity)
    #expect(transport.removeCalls.isEmpty)

    // Replace task 42 with a different task that omits hashString and shares site/cause.
    let replacementJSON = Self.torrentJSON(
      id: 42,
      hash: nil,
      name: "Replacement Task Reusing ID 42"
    )
    transport.setTorrentsJSON("[\(replacementJSON)]")

    // Bypass preview gating to verify pre-dispatch re-validation also rejects fallback IDs.
    let profile = state.selectedProfile
    let token = state.effectiveConnectionProfile(for: profile).fleetConnectionToken
    let generation = state.fleetConnectionGeneration(for: profile.id)
    let forcedItem = TrackerCleanupRemovalItem(
      serverID: profile.id,
      serverName: profile.name,
      connectionToken: token,
      connectionGeneration: generation,
      torrentID: TorrentID.fallback(transmissionID: 42),
      torrentName: "Original Task Without Hash",
      site: "tracker.example.org",
      cause: .explicitRemoval,
      recoveryCoverage: .unresolvedIdentity,
      hasSharedPayloadWarning: false,
      skipReason: nil
    )
    let forcedPreview = TrackerCleanupRemovalPreview(items: [forcedItem])

    let replacementResult = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: forcedPreview
    )
    #expect(replacementResult.confirmedCount == 0)
    #expect(replacementResult.skippedCount == 1)
    #expect(replacementResult.outcomes.first?.skipReason == .unresolvedIdentity)
    #expect(transport.removeCalls.isEmpty)
  }

  @Test("Duplicate canonical infohash rows are rejected in preview and before dispatch")
  func duplicateCanonicalInfoHashRejected() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue676-duplicate-hash"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let rowOne = Self.torrentJSON(id: 10, hash: Self.canonicalHash, name: "Duplicate One")
    let rowTwo = Self.torrentJSON(id: 11, hash: Self.canonicalHash, name: "Duplicate Two")
    let transport = Issue676MockTransport(torrentsJSON: "[\(rowOne),\(rowTwo)]")
    let state = Self.makeState(transport: transport, defaults: defaults)

    let refreshed = await state.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(refreshed)
    #expect(state.torrents.count == 2)

    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)

    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.eligibleCount == 0)
    #expect(preview.items.allSatisfy { $0.skipReason == .unresolvedIdentity })

    let profile = state.selectedProfile
    let token = state.effectiveConnectionProfile(for: profile).fleetConnectionToken
    let generation = state.fleetConnectionGeneration(for: profile.id)
    let forcedItem = TrackerCleanupRemovalItem(
      serverID: profile.id,
      serverName: profile.name,
      connectionToken: token,
      connectionGeneration: generation,
      torrentID: TorrentID(Self.canonicalHash),
      torrentName: "Duplicate One",
      site: "tracker.example.org",
      cause: .explicitRemoval,
      recoveryCoverage: .missingCopy,
      hasSharedPayloadWarning: false,
      skipReason: nil
    )
    let forcedPreview = TrackerCleanupRemovalPreview(items: [forcedItem])

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(preview: forcedPreview)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    #expect(result.outcomes.first?.skipReason == .unresolvedIdentity)
    #expect(transport.removeCalls.isEmpty)
  }
}
