import Foundation
import PurePTCore
import Testing

@testable import PurePT

private struct Issue165NoopUpdateChecker: UpdateChecking {
  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult {
    let version = SemanticVersion(major: 1, minor: 0, patch: 0)
    return .upToDate(currentVersion: version, latestVersion: version)
  }
}

private struct Issue165NoopHTTPTransport: RSSHTTPTransport, PushHTTPTransport {
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    throw URLError(.cancelled)
  }
}

private actor Issue165Gate {
  private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var cancelledWaiters: Set<UUID> = []
  private var hasEntered = false
  private var isReleased = false

  func enterAndWait() async throws {
    hasEntered = true
    if isReleased {
      return
    }
    try Task.checkCancellation()
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        self.registerWaiter(id: id, continuation: cont)
      }
    } onCancel: {
      Task { await self.cancelWaiter(id: id) }
    }
  }

  func waitUntilEntered(timeoutNanoseconds: UInt64 = 5_000_000_000) async throws {
    if hasEntered { return }
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while !hasEntered && DispatchTime.now().uptimeNanoseconds < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(hasEntered, "Timed out waiting for gated request to enter")
  }

  func release() {
    isReleased = true
    let pending = waiters.values
    waiters.removeAll()
    for cont in pending {
      cont.resume()
    }
  }

  private func registerWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
    if isReleased {
      continuation.resume()
      return
    }
    if cancelledWaiters.remove(id) != nil || Task.isCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }
    waiters[id] = continuation
  }

  private func cancelWaiter(id: UUID) {
    if let cont = waiters.removeValue(forKey: id) {
      cont.resume(throwing: CancellationError())
    } else {
      cancelledWaiters.insert(id)
    }
  }
}

private final class Issue165MockTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest, String) async throws -> (Data, URLResponse)

  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    return try await handler(request, method)
  }
}

private final class Issue165UpdateRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var updates: [FleetSnapshotUpdate] = []

  func record(_ update: FleetSnapshotUpdate) {
    lock.withLock {
      updates.append(update)
    }
  }

  func snapshot() -> [FleetSnapshotUpdate] {
    lock.withLock { updates }
  }

  func count() -> Int {
    lock.withLock { updates.count }
  }
}

private final class Issue165Box<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) {
    self.value = value
  }

  func get() -> Value {
    lock.withLock { value }
  }

  func set(_ newValue: Value) {
    lock.withLock { value = newValue }
  }

  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.withLock { body(&value) }
  }
}

private func makeIssue165Response(
  url: URL,
  statusCode: Int = 200,
  payload: [String: Any]
) throws -> (Data, URLResponse) {
  let response = try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
  )
  let data = try JSONSerialization.data(withJSONObject: payload)
  return (data, response)
}

private func makeSessionResponse(
  url: URL,
  dhtEnabled: Bool
) throws -> (Data, URLResponse) {
  try makeIssue165Response(
    url: url,
    payload: [
      "result": "success",
      "arguments": [
        "version": "4.0.6",
        "rpc-version": 17,
        "download-dir": "/downloads",
        "dht-enabled": dhtEnabled,
        "pex-enabled": false,
        "lpd-enabled": false,
      ],
    ]
  )
}

private func makeStatsResponse(url: URL, downloadSpeed: Int = 100) throws -> (Data, URLResponse) {
  try makeIssue165Response(
    url: url,
    payload: [
      "result": "success",
      "arguments": [
        "activeTorrentCount": 1,
        "downloadSpeed": downloadSpeed,
        "pausedTorrentCount": 0,
        "torrentCount": 1,
        "uploadSpeed": 200,
      ],
    ]
  )
}

private func makeTorrentsResponse(url: URL) throws -> (Data, URLResponse) {
  try makeIssue165Response(
    url: url,
    payload: [
      "result": "success",
      "arguments": ["torrents": []],
    ]
  )
}

private func waitUntil(
  timeoutNanoseconds: UInt64 = 3_000_000_000,
  _ condition: @Sendable () async -> Bool
) async -> Bool {
  let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
  while DispatchTime.now().uptimeNanoseconds < deadline {
    if await condition() {
      return true
    }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return await condition()
}

@Suite("Issue 165 Stale Fleet Poll Rejection")
struct Issue165FleetStalePollTests {
  @Test("Stale background poll does not revert newer unsafe manual poll")
  func staleBackgroundPollDoesNotRevertUnsafeManualPoll() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.1.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(false)
    let gateNextTorrentGet = Issue165Box(false)
    let backgroundGate = Issue165Gate()
    let recorder = Issue165UpdateRecorder()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        let shouldGate = gateNextTorrentGet.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await backgroundGate.enterAndWait()
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.setOnSnapshotUpdate { update in
      recorder.record(update)
    }
    await monitor.updatePollingInterval(FleetMonitor.minPollingInterval)
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: true
    )

    let warmed = await waitUntil {
      await monitor.cachedSnapshots()[nas.id]?.isPTSafe == true
    }
    try #require(warmed)

    // Pause and resume to start tick #2 immediately with cached safe session (no session-get).
    await monitor.setPausedInBackground(true)
    gateNextTorrentGet.set(true)
    await monitor.setPausedInBackground(false)
    try await backgroundGate.waitUntilEntered()

    // Flip DHT on and complete a newer manual forced poll.
    dhtEnabled.set(true)
    let manualUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    )
    #expect(manualUpdate.snapshot.isPTSafe == false)
    #expect(manualUpdate.snapshot.health == .warning)

    let countBeforeRelease = recorder.count()
    let sequenceBeforeRelease = await monitor.cachedSnapshotUpdates()[nas.id]?.sequence

    // Release the older background poll that carried cached isPTSafe == true.
    await backgroundGate.release()
    try? await Task.sleep(for: .milliseconds(80))

    let finalSnapshot = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(finalSnapshot.isPTSafe == false)
    #expect(finalSnapshot.health == .warning)
    #expect(recorder.count() == countBeforeRelease)
    #expect(await monitor.cachedSnapshotUpdates()[nas.id]?.sequence == sequenceBeforeRelease)

    await monitor.stopAll()
  }

  @Test(
    "Cancelled ticks and enforcement cannot discard a pending manual safety check",
    arguments: [true, false]
  )
  func pausedTickPreservesManualRefresh(forceFetch: Bool) async throws {
    let nas = ServerProfile(
      name: "NAS", host: "10.165.1.11", port: 9091, fleetMonitoringEnabled: true
    )
    let manualGate = Issue165Gate()
    let backgroundGate = Issue165Gate()
    let dhtEnabled = Issue165Box(false)
    let nextGate = Issue165Box<Issue165Gate?>(nil)
    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        try await nextGate.get()?.enterAndWait()
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(url: url, payload: ["result": "success", "arguments": [:]])
      }
    }

    let monitor = FleetMonitor(transport: transport)
    let selectedID = UUID()
    await monitor.reconcile(profiles: [nas], selectedProfileID: selectedID, isRunning: false)
    let warm = try #require(await monitor.pollProfileUpdateOnce(nas))
    #expect(warm.snapshot.isPTSafe == true)

    dhtEnabled.set(true)
    if !forceFetch {
      let firstGate = Issue165Gate()
      nextGate.set(firstGate)
      let first = Task { await monitor.pollProfileUpdateOnce(nas) }
      try await firstGate.waitUntilEntered()
      first.cancel()
      await firstGate.release()
      #expect(await first.value == nil)
    }
    nextGate.set(manualGate)
    let manual = Task { await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: forceFetch) }
    try await manualGate.waitUntilEntered()
    nextGate.set(backgroundGate)
    await monitor.reconcile(profiles: [nas], selectedProfileID: selectedID, isRunning: true)
    try await Task.sleep(for: .milliseconds(80))
    await monitor.setPausedInBackground(true)
    await backgroundGate.release()

    // An enforcement cancelled before actor entry must not supersede the manual poll.
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await monitor.enforcePTSafeMode(for: nas)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }

    await manualGate.release()
    let update = try #require(await manual.value)
    #expect(update.snapshot.isPTSafe == false)
    #expect(await monitor.cachedSnapshots()[nas.id]?.health == .warning)
    await monitor.stopAll()
  }

  @Test("Stale background poll failure does not overwrite newer healthy state or backoff")
  func staleBackgroundPollFailureDoesNotOverwriteNewerPoll() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.2.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(false)
    let failGatedPoll = Issue165Box(false)
    let backgroundGate = Issue165Gate()
    let recorder = Issue165UpdateRecorder()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        let shouldGate = failGatedPoll.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await backgroundGate.enterAndWait()
          throw URLError(.cannotConnectToHost)
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.setOnSnapshotUpdate { update in
      recorder.record(update)
    }
    await monitor.updatePollingInterval(FleetMonitor.minPollingInterval)
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: true
    )

    let warmed = await waitUntil {
      await monitor.cachedSnapshots()[nas.id]?.isPTSafe == true
    }
    try #require(warmed)

    await monitor.setPausedInBackground(true)
    failGatedPoll.set(true)
    await monitor.setPausedInBackground(false)
    try await backgroundGate.waitUntilEntered()

    dhtEnabled.set(true)
    let manualUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    )
    #expect(manualUpdate.snapshot.isConnected)
    #expect(manualUpdate.snapshot.isPTSafe == false)

    let countBeforeRelease = recorder.count()
    await backgroundGate.release()
    try? await Task.sleep(for: .milliseconds(80))

    let finalSnapshot = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(finalSnapshot.isConnected)
    #expect(finalSnapshot.isPTSafe == false)
    #expect(finalSnapshot.lastErrorMessage == nil)
    #expect(finalSnapshot.health == .warning)
    #expect(recorder.count() == countBeforeRelease)

    await monitor.stopAll()
  }

  @Test(
    "Scheduled ticks respect ongoing enforcement across monitoring changes",
    arguments: [
      true, false,
    ])
  func scheduledTickDuringEnforcement(initiallyMonitored: Bool) async throws {
    let nas = ServerProfile(
      name: "NAS", host: "10.165.3.11", port: 9091, fleetMonitoringEnabled: true
    )
    let selectedID = UUID()
    let writeGate = Issue165Gate()
    let tickGate = Issue165Gate()
    let dhtEnabled = Issue165Box(true)
    let blockTick = Issue165Box(false)
    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-set":
        try await writeGate.enterAndWait()
        dhtEnabled.set(false)
        return try makeIssue165Response(url: url, payload: ["result": "success", "arguments": [:]])
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        if blockTick.get() {
          try await tickGate.enterAndWait()
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(url: url, payload: ["result": "success", "arguments": [:]])
      }
    }
    let monitor = FleetMonitor(transport: transport)
    if initiallyMonitored {
      await monitor.reconcile(profiles: [nas], selectedProfileID: selectedID, isRunning: false)
      let warm = try #require(await monitor.pollProfileUpdateOnce(nas))
      #expect(warm.snapshot.isPTSafe == false)
      blockTick.set(true)
    }
    let enforcement = Task { try await monitor.enforcePTSafeMode(for: nas) }
    try await writeGate.waitUntilEntered()
    await monitor.reconcile(profiles: [nas], selectedProfileID: selectedID, isRunning: true)
    if initiallyMonitored {
      // Cancel the scheduled tick while the foreground operation is still pending.
      try await Task.sleep(for: .milliseconds(80))
    } else {
      // The new generation reads the old settings before session-set commits.
      let observed = await waitUntil { await monitor.cachedSnapshots()[nas.id]?.isPTSafe == false }
      try #require(observed)
    }
    await monitor.setPausedInBackground(true)
    await tickGate.release()
    await writeGate.release()
    let result = try await enforcement.value
    #expect(result.isPTSafe)
    let cached = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(cached.isPTSafe == initiallyMonitored)
    let next = try #require(await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false))
    #expect(next.snapshot.isPTSafe == true)
    await monitor.stopAll()
  }

  @Test("Overlapping enforcePTSafeMode and polls preserve start order")
  func overlappingEnforceAndPollRespectStartOrder() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.3.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(true)
    let gateNextTorrentGet = Issue165Box(false)
    let gateSessionSet = Issue165Box(false)
    let pollGate = Issue165Gate()
    let enforceGate = Issue165Gate()
    let recorder = Issue165UpdateRecorder()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-set":
        let shouldGate = gateSessionSet.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await enforceGate.enterAndWait()
        }
        dhtEnabled.set(false)
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        let shouldGate = gateNextTorrentGet.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await pollGate.enterAndWait()
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.setOnSnapshotUpdate { update in
      recorder.record(update)
    }
    await monitor.updatePollingInterval(FleetMonitor.minPollingInterval)
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: true
    )

    // Warm the client (completes cold-start handshake and caches unsafe DHT=true).
    let warmed = await waitUntil {
      await monitor.cachedSnapshots()[nas.id]?.isPTSafe == false
    }
    try #require(warmed)

    // Direction A: Stale background poll (cached unsafe) completes AFTER newer enforcePTSafeMode.
    await monitor.setPausedInBackground(true)
    gateNextTorrentGet.set(true)
    await monitor.setPausedInBackground(false)
    try await pollGate.waitUntilEntered()

    let enforcedConfig = try await monitor.enforcePTSafeMode(for: nas)
    #expect(enforcedConfig.isPTSafe == true)
    let afterEnforce = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(afterEnforce.isPTSafe == true)
    #expect(afterEnforce.health == .healthy)

    let countBeforePollRelease = recorder.count()
    await pollGate.release()
    try? await Task.sleep(for: .milliseconds(80))

    let afterStalePoll = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(afterStalePoll.isPTSafe == true)
    #expect(afterStalePoll.health == .healthy)
    #expect(recorder.count() == countBeforePollRelease)

    // Pause background loop so Direction B tests enforcePTSafeMode vs manual poll cleanly.
    await monitor.setPausedInBackground(true)

    // Direction B: Stale enforcePTSafeMode completes AFTER newer manual poll sees DHT=true.
    gateSessionSet.set(true)
    let enforceTask = Task {
      try await monitor.enforcePTSafeMode(for: nas)
    }
    try await enforceGate.waitUntilEntered()

    // While enforcePTSafeMode is paused, a newer manual poll observes DHT=true (unsafe).
    dhtEnabled.set(true)
    let manualUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    )
    #expect(manualUpdate.snapshot.isPTSafe == false)

    let countBeforeEnforceRelease = recorder.count()

    await enforceGate.release()
    let returnedConfig = try await enforceTask.value
    #expect(returnedConfig.isPTSafe == true)

    // Because enforcePTSafeMode started before the manual poll, it must not overwrite the cache.
    let cachedAfterEnforce = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(cachedAfterEnforce.isPTSafe == false)
    #expect(cachedAfterEnforce.health == .warning)
    #expect(recorder.count() == countBeforeEnforceRelease)

    // The manual read happened before session-set. The next tick must verify the write.
    let refreshed = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false)
    )
    #expect(refreshed.snapshot.isPTSafe == true)
    #expect(refreshed.snapshot.health == .healthy)

    await monitor.stopAll()
  }

  @Test("Endpoint change rejects in-flight poll and enforcePTSafeMode")
  func endpointChangeRejectsInFlightPollAndEnforcement() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nasV1 = ServerProfile(
      name: "NAS",
      host: "10.165.4.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )
    var nasV2 = nasV1
    nasV2.host = "10.165.4.20"

    let gateV1Requests = Issue165Box(false)
    let oldHostGate = Issue165Gate()
    let enforceGate = Issue165Gate()
    let recorder = Issue165UpdateRecorder()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      if url.host == "10.165.4.10" {
        switch method {
        case "session-set":
          if gateV1Requests.get() {
            try await enforceGate.enterAndWait()
          }
          return try makeIssue165Response(
            url: url,
            payload: ["result": "success", "arguments": [:]]
          )
        case "torrent-get":
          if gateV1Requests.get() {
            try await oldHostGate.enterAndWait()
          }
          return try makeTorrentsResponse(url: url)
        case "session-stats":
          return try makeStatsResponse(url: url)
        case "session-get":
          return try makeSessionResponse(url: url, dhtEnabled: true)
        default:
          return try makeIssue165Response(
            url: url,
            payload: ["result": "success", "arguments": [:]]
          )
        }
      }
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: false)
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.setOnSnapshotUpdate { update in
      recorder.record(update)
    }
    await monitor.reconcile(
      profiles: [selected, nasV1],
      selectedProfileID: selected.id,
      isRunning: false
    )

    // Warm nasV1 client so cold-start handshake completes before launching concurrent requests.
    let initialV1 = try #require(
      await monitor.pollProfileUpdateOnce(nasV1, forceSessionFetch: true)
    )
    #expect(initialV1.snapshot.isPTSafe == false)

    gateV1Requests.set(true)
    let pollTask = Task {
      await monitor.pollProfileUpdateOnce(nasV1, forceSessionFetch: true)
    }
    let enforceTask = Task {
      try await monitor.enforcePTSafeMode(for: nasV1)
    }
    try await oldHostGate.waitUntilEntered()
    try await enforceGate.waitUntilEntered()

    // Change endpoint while both requests to nasV1 are in flight.
    await monitor.reconcile(
      profiles: [selected, nasV2],
      selectedProfileID: selected.id,
      isRunning: false
    )
    let v2Update = try #require(
      await monitor.pollProfileUpdateOnce(nasV2, forceSessionFetch: true)
    )
    #expect(v2Update.snapshot.displayAddress == nasV2.displayAddress)
    #expect(v2Update.snapshot.isPTSafe == true)

    let countBeforeRelease = recorder.count()
    await oldHostGate.release()
    await enforceGate.release()

    let pollResult = await pollTask.value
    #expect(pollResult == nil)

    do {
      _ = try await enforceTask.value
      Issue.record("Expected TransmissionRPCError.profileChanged")
    } catch TransmissionRPCError.profileChanged {
      // Expected
    }

    let finalSnapshot = try #require(await monitor.cachedSnapshots()[nasV1.id])
    #expect(finalSnapshot.displayAddress == nasV2.displayAddress)
    #expect(finalSnapshot.isPTSafe == true)
    #expect(recorder.count() == countBeforeRelease)

    await monitor.stopAll()
  }

  @Test("Remove and re-add rejects pre-removal poll and enforcePTSafeMode (ABA guard)")
  func removeAndReAddRejectsPreRemovalPollAndEnforcement() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.6.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(false)
    let gateNextPoll = Issue165Box(false)
    let gateNextEnforce = Issue165Box(false)
    let stalePollGate = Issue165Gate()
    let staleEnforceGate = Issue165Gate()
    let recorder = Issue165UpdateRecorder()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-set":
        let shouldGate = gateNextEnforce.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await staleEnforceGate.enterAndWait()
        }
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        let shouldGate = gateNextPoll.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await stalePollGate.enterAndWait()
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.setOnSnapshotUpdate { update in
      recorder.record(update)
    }
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: false
    )

    // Warm client so cold-start handshake finishes before launching concurrent requests.
    let initial = try #require(await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true))
    #expect(initial.snapshot.isPTSafe == true)

    gateNextPoll.set(true)
    gateNextEnforce.set(true)
    let preRemovalPoll = Task {
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false)
    }
    let preRemovalEnforce = Task {
      try await monitor.enforcePTSafeMode(for: nas)
    }
    try await stalePollGate.waitUntilEntered()
    try await staleEnforceGate.waitUntilEntered()

    // Remove and re-add the exact same profile (ABA scenario).
    await monitor.reconcile(
      profiles: [selected],
      selectedProfileID: selected.id,
      isRunning: false
    )
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: false
    )

    // Complete a newer poll on the re-added profile observing DHT=true (unsafe).
    dhtEnabled.set(true)
    let postReAddUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    )
    #expect(postReAddUpdate.snapshot.isPTSafe == false)
    #expect(postReAddUpdate.snapshot.health == .warning)

    let countBeforeRelease = recorder.count()
    let sequenceBeforeRelease = await monitor.cachedSnapshotUpdates()[nas.id]?.sequence

    // Release both pre-removal tasks (with DHT flipped back off for enforce's session-get).
    dhtEnabled.set(false)
    await stalePollGate.release()
    await staleEnforceGate.release()

    let pollResult = await preRemovalPoll.value
    #expect(pollResult == nil)

    do {
      _ = try await preRemovalEnforce.value
      Issue.record("Expected TransmissionRPCError.profileChanged after remove+re-add")
    } catch TransmissionRPCError.profileChanged {
      // Expected
    }

    let finalSnapshot = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(finalSnapshot.isPTSafe == false)
    #expect(finalSnapshot.health == .warning)
    #expect(recorder.count() == countBeforeRelease)
    #expect(await monitor.cachedSnapshotUpdates()[nas.id]?.sequence == sequenceBeforeRelease)

    await monitor.stopAll()
  }

  @Test("Concurrent unmonitored polls reject out-of-order stale completion and remove transitions")
  func concurrentUnmonitoredPollsRejectStaleCompletion() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.7.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(false)
    let gateNextTorrentGet = Issue165Box(false)
    let firstGate = Issue165Gate()
    let secondGate = Issue165Gate()
    let activeGate = Issue165Box<Issue165Gate?>(nil)

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        let gateToWait: Issue165Gate? = gateNextTorrentGet.withLock { flag -> Issue165Gate? in
          if flag {
            flag = false
            return activeGate.get()
          }
          return nil
        }
        if let gateToWait {
          try await gateToWait.enterAndWait()
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)

    // Case 1: Two concurrent unmonitored polls (each creates its own fresh backend).
    activeGate.set(firstGate)
    gateNextTorrentGet.set(true)
    let staleUnmonitored = Task {
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    }
    try await firstGate.waitUntilEntered()

    dhtEnabled.set(true)
    let newerUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    )
    #expect(newerUpdate.snapshot.isPTSafe == false)

    await firstGate.release()
    let staleResult = await staleUnmonitored.value
    #expect(staleResult == nil)

    // Case 2: nil -> added (polled unsafe) -> removed -> nil rejects pre-add unmonitored poll.
    dhtEnabled.set(false)
    activeGate.set(secondGate)
    gateNextTorrentGet.set(true)
    let preAddUnmonitored = Task {
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    }
    try await secondGate.waitUntilEntered()

    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: false
    )
    dhtEnabled.set(true)
    let monitoredUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true)
    )
    #expect(monitoredUpdate.snapshot.isPTSafe == false)

    await monitor.reconcile(
      profiles: [selected],
      selectedProfileID: selected.id,
      isRunning: false
    )

    await secondGate.release()
    let preAddResult = await preAddUnmonitored.value
    #expect(preAddResult == nil)

    await monitor.stopAll()
  }

  @Test("Superseding non-forced poll inherits pending periodic session refresh")
  func supersedingPollInheritsPeriodicSessionRefresh() async throws {
    let selected = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.8.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(false)
    let gateNextTorrentGet = Issue165Box(false)
    let periodicGate = Issue165Gate()
    let recorder = Issue165UpdateRecorder()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeSessionResponse(url: url, dhtEnabled: dhtEnabled.get())
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        let shouldGate = gateNextTorrentGet.withLock { flag -> Bool in
          if flag {
            flag = false
            return true
          }
          return false
        }
        if shouldGate {
          try await periodicGate.enterAndWait()
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.setOnSnapshotUpdate { update in
      recorder.record(update)
    }
    await monitor.updatePollingInterval(FleetMonitor.minPollingInterval)
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: false
    )

    // Advance tickCount to 4 so the next background tick triggers tickCount % 4 == 0.
    _ = try #require(await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: true))
    _ = try #require(await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false))
    _ = try #require(await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false))
    _ = try #require(await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false))
    #expect(await monitor.cachedSnapshots()[nas.id]?.isPTSafe == true)

    // Enable DHT and start the periodic background tick (tickCount == 4).
    dhtEnabled.set(true)
    gateNextTorrentGet.set(true)
    await monitor.reconcile(
      profiles: [selected, nas],
      selectedProfileID: selected.id,
      isRunning: true
    )
    try await periodicGate.waitUntilEntered()

    // A superseding poll with forceSessionFetch: false must inherit needsSessionRefresh == true.
    let supersedingUpdate = try #require(
      await monitor.pollProfileUpdateOnce(nas, forceSessionFetch: false)
    )
    #expect(supersedingUpdate.snapshot.isPTSafe == false)
    #expect(supersedingUpdate.snapshot.health == .warning)

    let countBeforeRelease = recorder.count()
    await periodicGate.release()
    try? await Task.sleep(for: .milliseconds(80))

    let finalSnapshot = try #require(await monitor.cachedSnapshots()[nas.id])
    #expect(finalSnapshot.isPTSafe == false)
    #expect(finalSnapshot.health == .warning)
    #expect(recorder.count() == countBeforeRelease)

    await monitor.stopAll()
  }

  @Test("AppState displayed fleet snapshot does not revert when stale background poll finishes")
  @MainActor
  func appStateDisplayedStatusDoesNotRevertOnStalePoll() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue165.appstate")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    defaults.set(true, forKey: "PurePT.hasCompletedOnboarding")

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue165-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let widgetStore = WidgetSnapshotStore(
      fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
    )

    let mac = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.165.5.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let dhtEnabled = Issue165Box(false)
    let gateNextNASTorrentGet = Issue165Box(false)
    let gateVerification = Issue165Box(false)
    let verificationGate = Issue165Gate()
    let backgroundGate = Issue165Gate()
    let noopHTTP = Issue165NoopHTTPTransport()

    let transport = Issue165MockTransport { request, method in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        let enabled = url.host == nas.host && dhtEnabled.get()
        if url.host == nas.host, gateVerification.get() {
          gateVerification.set(false)
          try await verificationGate.enterAndWait()
        }
        return try makeSessionResponse(url: url, dhtEnabled: enabled)
      case "session-stats":
        return try makeStatsResponse(url: url)
      case "torrent-get":
        if url.host == "10.165.5.10" {
          let shouldGate = gateNextNASTorrentGet.withLock { flag -> Bool in
            if flag {
              flag = false
              return true
            }
            return false
          }
          if shouldGate {
            try await backgroundGate.enterAndWait()
          }
        }
        return try makeTorrentsResponse(url: url)
      default:
        return try makeIssue165Response(
          url: url,
          payload: ["result": "success", "arguments": [:]]
        )
      }
    }

    let state = AppState(
      profiles: [mac, nas],
      selectedProfileID: mac.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: true,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: noopHTTP,
      pushSecretStore: InMemoryCredentialStore(),
      pushTransport: noopHTTP,
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      updateChecker: Issue165NoopUpdateChecker(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      localFileOpener: NoopLocalFileOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: widgetStore,
      widgetCenterReloader: NoopWidgetCenterReloader()
    )
    state.startPolling()
    defer {
      state.stopPolling()
      state.stopBackgroundUpdateChecks()
    }

    let warmed = await waitUntil { @MainActor in
      state.fleetSnapshots.first(where: { $0.id == nas.id })?.isPTSafe == true
    }
    try #require(warmed)

    // Pause/resume fleet monitor directly without broadcasting global NSApplication notifications.
    await state.setFleetPausedInBackgroundForTesting(true)
    gateNextNASTorrentGet.set(true)
    await state.setFleetPausedInBackgroundForTesting(false)
    try await backgroundGate.waitUntilEntered()

    // Flip DHT on and run manual refreshFleetNow.
    dhtEnabled.set(true)
    await state.refreshFleetNow()

    let displayedBeforeRelease = try #require(
      state.fleetSnapshots.first(where: { $0.id == nas.id })
    )
    #expect(displayedBeforeRelease.isPTSafe == false)
    #expect(displayedBeforeRelease.health == .warning)
    let cachedBeforeRelease = try #require(await state.cachedFleetSnapshotsForTesting()[nas.id])
    #expect(cachedBeforeRelease.isPTSafe == false)
    #expect(cachedBeforeRelease.health == .warning)

    // Release the stale background poll and ensure both cached and displayed status stay unsafe.
    await backgroundGate.release()
    try? await Task.sleep(for: .milliseconds(100))

    let displayedAfterRelease = try #require(
      state.fleetSnapshots.first(where: { $0.id == nas.id })
    )
    #expect(displayedAfterRelease.isPTSafe == false)
    #expect(displayedAfterRelease.health == .warning)
    let cachedAfterRelease = try #require(await state.cachedFleetSnapshotsForTesting()[nas.id])
    #expect(cachedAfterRelease.isPTSafe == false)
    #expect(cachedAfterRelease.health == .warning)

    // Delay the verification response until another refresh has observed DHT enabled again.
    await state.setFleetPausedInBackgroundForTesting(true)
    dhtEnabled.set(false)
    gateVerification.set(true)
    let enforcement = Task { await state.enforceFleetPTSafeMode(for: nas.id) }
    try await verificationGate.waitUntilEntered()
    dhtEnabled.set(true)
    await state.refreshFleetNow()
    state.actionNotice = nil
    await verificationGate.release()
    await enforcement.value
    #expect(state.backgroundFleetSnapshots[nas.id]?.isPTSafe == false)
    #expect(state.actionNotice?.style != .success)
  }
}
