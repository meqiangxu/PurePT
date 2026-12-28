import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class BatchLabelMockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
    let ids: [Int]?
    let labels: [String]?
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var torrentsJSONByHost: [String: String] = [:]
  private var failLabelPredicates: [String: (@Sendable ([String]) -> Error?)] = [:]
  private var torrentSetGate: (@Sendable (String, [Int], [String]) async -> Void)?
  private var onTorrentSet: (@Sendable (String, [Int], [String]) -> Void)?
  private var cancelOnLastTorrentSetCount: Int?

  init(torrentsJSONByHost: [String: String]) {
    self.torrentsJSONByHost = torrentsJSONByHost
  }

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  func resetCalls() {
    lock.withLock { calls.removeAll() }
  }

  func setFailLabelPredicate(
    for host: String,
    _ predicate: (@Sendable ([String]) -> Error?)?
  ) {
    lock.withLock {
      failLabelPredicates[host] = predicate
    }
  }

  func setTorrentSetGate(_ gate: (@Sendable (String, [Int], [String]) async -> Void)?) {
    lock.withLock {
      torrentSetGate = gate
    }
  }

  func setOnTorrentSet(_ handler: (@Sendable (String, [Int], [String]) -> Void)?) {
    lock.withLock {
      onTorrentSet = handler
    }
  }

  func setCancelOnTorrentSetCount(_ count: Int?) {
    lock.withLock {
      cancelOnLastTorrentSetCount = count
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let bodyData = request.httpBody ?? Data()
    let jsonObject = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
    let method = (jsonObject["method"] as? String) ?? ""
    let arguments = (jsonObject["arguments"] as? [String: Any]) ?? [:]
    let ids = arguments["ids"] as? [Int]
    let labels = arguments["labels"] as? [String]

    if method == "torrent-set" {
      let (gate, handler, failPredicate, count) = lock.withLock {
        () -> (
          (@Sendable (String, [Int], [String]) async -> Void)?,
          (@Sendable (String, [Int], [String]) -> Void)?,
          (@Sendable ([String]) -> Error?)?,
          Int
        ) in
        calls.append(RecordedCall(host: host, method: method, ids: ids, labels: labels))
        let setCount = calls.filter { $0.method == "torrent-set" && $0.host == host }.count
        return (torrentSetGate, onTorrentSet, failLabelPredicates[host], setCount)
      }
      if let ids, let labels {
        handler?(host, ids, labels)
        if let gate {
          await gate(host, ids, labels)
        }
        if let err = failPredicate?(labels) {
          throw err
        }
      }
      _ = count
      return makeResponse(url: url, json: #"{"result":"success","arguments":{}}"#)
    }

    lock.withLock {
      calls.append(RecordedCall(host: host, method: method, ids: ids, labels: labels))
    }

    if method == "session-get" {
      let sessionJSON = """
        {
          "result": "success",
          "arguments": {
            "rpc-version": 17,
            "version": "4.0.5",
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false
          }
        }
        """
      return makeResponse(url: url, json: sessionJSON)
    }

    if method == "torrent-get" {
      let cancelCount = lock.withLock { cancelOnLastTorrentSetCount }
      let setCount = lock.withLock {
        calls.filter { $0.method == "torrent-set" && $0.host == host }.count
      }
      if let cancelCount, setCount >= cancelCount {
        throw CancellationError()
      }
      let torrentsJSON = lock.withLock { torrentsJSONByHost[host] ?? "[]" }
      return makeResponse(
        url: url,
        json: #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#
      )
    }

    return makeResponse(url: url, json: #"{"result":"success","arguments":{}}"#)
  }

  private func makeResponse(url: URL, json: String) -> (Data, HTTPURLResponse) {
    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: [
          "Content-Type": "application/json",
          "X-Transmission-Session-Id": "sess-316",
        ]
      )
      ?? HTTPURLResponse()
    return (Data(json.utf8), response)
  }
}

private func makeTorrentJSON(
  id: Int,
  name: String,
  labels: [String],
  rateUpload: Int64 = 0
) -> String {
  let hash = String(format: "%040x", id)
  let labelsJSON = labels.map { "\"\($0)\"" }.joined(separator: ",")
  return """
    {
      "id": \(id),
      "hashString": "\(hash)",
      "name": "\(name)",
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1000,
      "sizeWhenDone": 1000,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": \(rateUpload),
      "uploadRatio": 1.0,
      "uploadedEver": 1000,
      "downloadedEver": 1000,
      "error": 0,
      "errorString": "",
      "eta": -1,
      "downloadDir": "/downloads",
      "addedDate": 1700000000,
      "activityDate": 1700000000,
      "doneDate": 1700000000,
      "peersSendingToUs": 0,
      "peersGettingFromUs": 0,
      "peersConnected": 0,
      "queuePosition": \(id),
      "labels": [\(labelsJSON)],
      "trackerStats": []
    }
    """
}

private func makeProfile(id: UUID = UUID(), name: String, host: String) -> ServerProfile {
  ServerProfile(
    id: id,
    name: name,
    host: host,
    port: 9091,
    rpcPath: "/transmission/rpc",
    useHTTPS: false,
    username: ""
  )
}

private final class OnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var available = true

  func consume() -> Bool {
    lock.withLock {
      guard available else { return false }
      available = false
      return true
    }
  }
}

@MainActor
private final class AsyncGate {
  private var enteredContinuation: CheckedContinuation<Void, Never>?
  private var releaseContinuation: CheckedContinuation<Void, Never>?
  private var hasEntered = false
  private var isReleased = false

  func enterAndWait() async {
    if !hasEntered {
      hasEntered = true
      enteredContinuation?.resume()
      enteredContinuation = nil
    }
    if isReleased { return }
    await withCheckedContinuation { continuation in
      releaseContinuation = continuation
    }
  }

  func waitUntilEntered() async {
    if hasEntered { return }
    await withCheckedContinuation { continuation in
      enteredContinuation = continuation
    }
  }

  func release() {
    isReleased = true
    releaseContinuation?.resume()
    releaseContinuation = nil
  }
}

@Suite("Issue #316 — Batch local label updates")
struct Issue316BatchLabelUpdatesTests {
  @MainActor
  @Test("100 label groups rebuild derived summary only once with exact labels and totals")
  func hundredGroupsRebuildDerivedSummaryOnce() async throws {
    let torrentCount = 500
    let groupCount = 100
    var entries: [String] = []
    entries.reserveCapacity(torrentCount)
    for i in 0..<torrentCount {
      entries.append(
        makeTorrentJSON(id: i + 1, name: "T-\(i)", labels: ["group\(i % groupCount)"])
      )
    }
    let json = "[\(entries.joined(separator: ","))]"
    let host = "batch-100.local"
    let transport = BatchLabelMockTransport(torrentsJSONByHost: [host: json])
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-100groups")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = makeProfile(name: "Batch100", host: host)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.torrents.count == torrentCount)

    // Cancel the trailing refresh after the 100 torrent-set RPCs so we only measure the bulk edit.
    transport.resetCalls()
    transport.setCancelOnTorrentSetCount(groupCount)
    let beforeRecomputes = state.derivedSummaryRecomputeCountForTesting

    await state.addLabels(["added"], to: state.torrents)

    let afterRecomputes = state.derivedSummaryRecomputeCountForTesting
    let setCalls = transport.recordedCalls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == groupCount)
    #expect(afterRecomputes - beforeRecomputes == 1)

    for (index, torrent) in state.torrents.enumerated() {
      let expectedGroup = "group\(index % groupCount)"
      #expect(torrent.labels == [expectedGroup, "added"])
    }

    let addedGroup = state.labelGroups.first { $0.name == "added" }
    #expect(addedGroup?.torrentCount == torrentCount)
    for g in 0..<groupCount {
      let group = state.labelGroups.first { $0.name == "group\(g)" }
      #expect(group?.torrentCount == torrentCount / groupCount)
    }
  }

  @MainActor
  @Test("Partial failures only apply succeeded groups locally and rebuild summary once")
  func partialFailuresApplyOnlySucceededGroups() async throws {
    let entries = [
      makeTorrentJSON(id: 1, name: "T1", labels: ["alpha"]),
      makeTorrentJSON(id: 2, name: "T2", labels: ["beta"]),
      makeTorrentJSON(id: 3, name: "T3", labels: ["gamma"]),
      makeTorrentJSON(id: 4, name: "T4", labels: ["delta"]),
    ]
    let host = "batch-partial.local"
    let transport = BatchLabelMockTransport(
      torrentsJSONByHost: [host: "[\(entries.joined(separator: ","))]"]
    )
    transport.setFailLabelPredicate(for: host) { labels in
      if labels.contains("beta") || labels.contains("delta") {
        return TransmissionRPCError.rpcError(result: "Simulated failure")
      }
      return nil
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-partial")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = makeProfile(name: "Partial", host: host)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    transport.resetCalls()
    transport.setCancelOnTorrentSetCount(4)
    let beforeRecomputes = state.derivedSummaryRecomputeCountForTesting

    await state.addLabels(["added"], to: state.torrents)

    #expect(state.derivedSummaryRecomputeCountForTesting - beforeRecomputes == 1)
    #expect(
      state.torrentsByID[TorrentID(String(format: "%040x", 1))]?.labels == ["alpha", "added"])
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 2))]?.labels == ["beta"])
    #expect(
      state.torrentsByID[TorrentID(String(format: "%040x", 3))]?.labels == ["gamma", "added"])
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 4))]?.labels == ["delta"])

    #expect(state.labelGroups.first { $0.name == "added" }?.torrentCount == 2)
    #expect(state.actionNotice?.style == .warning)
  }

  @MainActor
  @Test("Server switch mid-batch discards staged updates and skips remaining RPCs")
  func serverSwitchMidBatchDiscardsStagedUpdates() async throws {
    let hostA = "batch-switch-a.local"
    let hostB = "batch-switch-b.local"
    let entriesA = [
      makeTorrentJSON(id: 1, name: "A1", labels: ["one"]),
      makeTorrentJSON(id: 2, name: "A2", labels: ["two"]),
    ]
    let entriesB = [
      makeTorrentJSON(id: 1, name: "B1", labels: ["b-only"])
    ]
    let transport = BatchLabelMockTransport(
      torrentsJSONByHost: [
        hostA: "[\(entriesA.joined(separator: ","))]",
        hostB: "[\(entriesB.joined(separator: ","))]",
      ]
    )
    let gate = AsyncGate()
    transport.setTorrentSetGate { host, _, _ in
      if host == hostA {
        await gate.enterAndWait()
      }
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-switch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = makeProfile(name: "A", host: hostA)
    let profileB = makeProfile(name: "B", host: hostB)
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let targetsA = state.torrents

    transport.resetCalls()
    let editTask = Task {
      await state.addLabels(["added"], to: targetsA)
    }
    await gate.waitUntilEntered()

    state.selectProfile(profileB.id)
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    gate.release()
    await editTask.value

    let setCallsOnA = transport.recordedCalls.filter {
      $0.host == hostA && $0.method == "torrent-set"
    }
    #expect(setCallsOnA.count == 1)
    #expect(state.torrents.count == 1)
    #expect(state.torrents.first?.name == "B1")
    #expect(state.torrents.first?.labels == ["b-only"])
  }

  @MainActor
  @Test("Queued subsequent label edit observes flushed labels from prior batch")
  func queuedSubsequentEditSeesFlushedLabels() async throws {
    let entries = [
      makeTorrentJSON(id: 1, name: "T1", labels: ["alpha"]),
      makeTorrentJSON(id: 2, name: "T2", labels: ["beta"]),
    ]
    let host = "batch-queued.local"
    let transport = BatchLabelMockTransport(
      torrentsJSONByHost: [host: "[\(entries.joined(separator: ","))]"]
    )
    let gate = AsyncGate()
    let once = OnceFlag()
    transport.setTorrentSetGate { _, _, _ in
      if once.consume() {
        await gate.enterAndWait()
      }
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-queued")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = makeProfile(name: "Queued", host: host)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let targets = state.torrents

    transport.resetCalls()
    transport.setCancelOnTorrentSetCount(4)

    let firstEdit = Task {
      await state.addLabels(["first"], to: targets)
    }
    await gate.waitUntilEntered()
    let secondEdit = Task {
      await state.addLabels(["second"], to: targets)
    }
    for _ in 0..<100 where state.labelMutationWaiters.isEmpty {
      await Task.yield()
    }
    #expect(!state.labelMutationWaiters.isEmpty)
    gate.release()
    await firstEdit.value
    await secondEdit.value

    let torrentGetCalls = transport.recordedCalls.filter { $0.method == "torrent-get" }
    #expect(torrentGetCalls.count == 1)
    #expect(
      state.torrentsByID[TorrentID(String(format: "%040x", 1))]?.labels
        == ["alpha", "first", "second"]
    )
    #expect(
      state.torrentsByID[TorrentID(String(format: "%040x", 2))]?.labels
        == ["beta", "first", "second"]
    )
  }

  @MainActor
  @Test("Flushing staged labels preserves live non-label fields updated mid-batch")
  func flushingPreservesLiveNonLabelFields() async throws {
    let entries = [
      makeTorrentJSON(id: 1, name: "T1", labels: ["alpha"], rateUpload: 100),
      makeTorrentJSON(id: 2, name: "T2", labels: ["beta"], rateUpload: 200),
    ]
    let host = "batch-preserve.local"
    let transport = BatchLabelMockTransport(
      torrentsJSONByHost: [host: "[\(entries.joined(separator: ","))]"]
    )
    let gate = AsyncGate()
    transport.setTorrentSetGate { _, ids, _ in
      if ids == [1] {
        await gate.enterAndWait()
      }
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-preserve")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = makeProfile(name: "Preserve", host: host)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let targets = state.torrents
    let id1 = TorrentID(String(format: "%040x", 1))

    transport.resetCalls()
    transport.setCancelOnTorrentSetCount(2)

    let editTask = Task {
      await state.addLabels(["added"], to: targets)
    }
    await gate.waitUntilEntered()

    if let live1 = state.torrentsByID[id1] {
      let updated = live1.updatingOptimisticFields(uploadLimit: 9_999)
      state.applyOptimisticTorrentUpdates([id1: updated])
    }

    gate.release()
    await editTask.value

    let final1 = state.torrentsByID[id1]
    #expect(final1?.labels == ["alpha", "added"])
    #expect(final1?.uploadLimit == 9_999)
  }

  @MainActor
  @Test("Same-epoch CancellationError flushes committed groups and stops remaining RPCs")
  func cancellationMidBatchFlushesSucceededGroupsOnly() async throws {
    let entries = [
      makeTorrentJSON(id: 1, name: "T1", labels: ["alpha"]),
      makeTorrentJSON(id: 2, name: "T2", labels: ["beta"]),
      makeTorrentJSON(id: 3, name: "T3", labels: ["gamma"]),
    ]
    let host = "batch-cancel.local"
    let transport = BatchLabelMockTransport(
      torrentsJSONByHost: [host: "[\(entries.joined(separator: ","))]"]
    )
    transport.setFailLabelPredicate(for: host) { labels in
      labels.contains("beta") ? CancellationError() : nil
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = makeProfile(name: "Cancel", host: host)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    transport.resetCalls()
    let beforeRecomputes = state.derivedSummaryRecomputeCountForTesting

    await state.addLabels(["added"], to: state.torrents)

    let setCalls = transport.recordedCalls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 2)
    #expect(state.derivedSummaryRecomputeCountForTesting - beforeRecomputes == 1)
    #expect(
      state.torrentsByID[TorrentID(String(format: "%040x", 1))]?.labels == ["alpha", "added"])
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 2))]?.labels == ["beta"])
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 3))]?.labels == ["gamma"])
  }

  @MainActor
  @Test("Same-epoch profileChanged error discards staged updates without mutating local state")
  func sameEpochProfileChangedDiscardsStagedUpdates() async throws {
    let entries = [
      makeTorrentJSON(id: 1, name: "T1", labels: ["alpha"]),
      makeTorrentJSON(id: 2, name: "T2", labels: ["beta"]),
      makeTorrentJSON(id: 3, name: "T3", labels: ["gamma"]),
    ]
    let host = "batch-profile-changed.local"
    let transport = BatchLabelMockTransport(
      torrentsJSONByHost: [host: "[\(entries.joined(separator: ","))]"]
    )
    transport.setFailLabelPredicate(for: host) { labels in
      labels.contains("beta") ? TransmissionRPCError.profileChanged : nil
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue316-profile-changed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = makeProfile(name: "ProfileChanged", host: host)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { state.stopPolling() }
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    transport.resetCalls()
    let beforeRecomputes = state.derivedSummaryRecomputeCountForTesting

    await state.addLabels(["added"], to: state.torrents)

    let setCalls = transport.recordedCalls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 2)
    #expect(state.derivedSummaryRecomputeCountForTesting == beforeRecomputes)
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 1))]?.labels == ["alpha"])
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 2))]?.labels == ["beta"])
    #expect(state.torrentsByID[TorrentID(String(format: "%040x", 3))]?.labels == ["gamma"])
  }
}
