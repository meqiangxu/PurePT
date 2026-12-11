import Foundation
import Testing

@testable import PurePT

private actor AsyncPortTestGate {
  private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Error>)] = []
  private var arrivalContinuations: [CheckedContinuation<Void, Never>] = []
  private(set) var arrivedCount: Int = 0

  func waitForNextArrival(targetCount: Int) async {
    if arrivedCount >= targetCount { return }
    await withCheckedContinuation { continuation in
      arrivalContinuations.append(continuation)
    }
  }

  func enqueueAndAwaitResult() async throws -> Bool {
    arrivedCount += 1
    let pendingArrivals = arrivalContinuations
    arrivalContinuations.removeAll()
    for cont in pendingArrivals {
      cont.resume()
    }

    let waiterID = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
        } else {
          waiters.append((id: waiterID, continuation: continuation))
        }
      }
    } onCancel: {
      Task { await self.cancelWaiter(id: waiterID) }
    }
  }

  func resolveOldest(isOpen: Bool) {
    guard !waiters.isEmpty else { return }
    let entry = waiters.removeFirst()
    entry.continuation.resume(returning: isOpen)
  }

  private func cancelWaiter(id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    let entry = waiters.remove(at: index)
    entry.continuation.resume(throwing: CancellationError())
  }
}

private final class StatefulDaemonTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var peerPortValue: Int
  private var portOpenValue: Bool
  private var shouldFailPollValue: Bool = false
  private var portTestCounter: Int = 0
  private let portTestGate: AsyncPortTestGate?

  init(
    peerPort: Int = 51413,
    portOpen: Bool = true,
    portTestGate: AsyncPortTestGate? = nil
  ) {
    self.peerPortValue = peerPort
    self.portOpenValue = portOpen
    self.portTestGate = portTestGate
  }

  var portTestCallCount: Int {
    lock.withLock { portTestCounter }
  }

  func configure(peerPort: Int? = nil, portOpen: Bool? = nil, shouldFailPoll: Bool? = nil) {
    lock.withLock {
      if let peerPort { peerPortValue = peerPort }
      if let portOpen { portOpenValue = portOpen }
      if let shouldFailPoll { shouldFailPollValue = shouldFailPoll }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""

    let (currentPort, currentOpen, failPoll) = lock.withLock {
      (peerPortValue, portOpenValue, shouldFailPollValue)
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    if failPoll && method != "port-test" {
      throw URLError(.cannotConnectToHost)
    }

    switch method {
    case "torrent-get":
      let json = Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8)
      return (json, okResponse)

    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 0,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 0,
            "uploadSpeed": 0,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 0,
              "sessionCount": 1,
              "secondsActive": 10
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 0,
              "sessionCount": 1,
              "secondsActive": 10
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)

    case "session-get":
      let json = Data(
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
            "peer-port": \(currentPort)
          }
        }
        """.utf8
      )
      return (json, okResponse)

    case "port-test":
      lock.withLock { portTestCounter += 1 }
      let resolvedOpen: Bool
      if let portTestGate {
        resolvedOpen = try await portTestGate.enqueueAndAwaitResult()
      } else {
        resolvedOpen = currentOpen
      }
      let json = Data(
        #"{"result":"success","arguments":{"port-is-open":\#(resolvedOpen)}}"#.utf8
      )
      return (json, okResponse)

    default:
      let json = Data(#"{"result":"success","arguments":{}}"#.utf8)
      return (json, okResponse)
    }
  }
}

@Suite("AppState Port Reachability Lifecycle Tests")
@MainActor
struct AppStatePortReachabilityTests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    let suiteName = "PurePTTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    return (defaults, suiteName)
  }

  private static func waitUntil(
    timeoutNanoseconds: UInt64 = 2_000_000_000,
    condition: @MainActor () -> Bool
  ) async throws {
    let step: UInt64 = 10_000_000
    var elapsed: UInt64 = 0
    while !condition() {
      if elapsed >= timeoutNanoseconds {
        Issue.record("Timed out waiting for AppState condition")
        return
      }
      try await Task.sleep(nanoseconds: step)
      elapsed += step
    }
  }

  @Test("Auto-checks port on connect, re-tests on peer-port change, and resets on disconnect")
  func testAutoCheckRetestAndDisconnectReset() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let remoteProfile = ServerProfile(
      name: "NAS",
      host: "192.168.1.20",
      port: 9091
    )
    let transport = StatefulDaemonTransport(peerPort: 51413, portOpen: true)
    let state = AppState(
      profiles: [remoteProfile],
      selectedProfileID: remoteProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    try await Self.waitUntil { state.portReachability == .open }
    #expect(state.portReachability == .open)
    #expect(state.lastPortTestedAt != nil)
    #expect(transport.portTestCallCount == 1)

    // Subsequent poll with unchanged peer-port must not trigger another port-test.
    await state.refresh(forceSessionFetch: true)
    #expect(transport.portTestCallCount == 1)

    // Changing peer-port triggers a fresh port-test automatically.
    transport.configure(peerPort: 51414, portOpen: false)
    await state.refresh(forceSessionFetch: true)
    try await Self.waitUntil { state.portReachability == .closed }
    #expect(state.portReachability == .closed)
    #expect(transport.portTestCallCount == 2)

    // Disconnecting resets port reachability back to unknown.
    transport.configure(shouldFailPoll: true)
    await state.refresh(forceSessionFetch: false)
    #expect(!state.connectionState.isConnected)
    #expect(state.portReachability == .unknown)
    #expect(state.lastPortTestedAt == nil)
  }

  @Test("stopPolling cancels in-flight port check without leaving state stuck on testing")
  func testStopPollingRestoresPriorReachabilityInsteadOfStuckTesting() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let gate = AsyncPortTestGate()
    let remoteProfile = ServerProfile(name: "NAS", host: "192.168.1.20", port: 9091)
    let transport = StatefulDaemonTransport(peerPort: 51413, portOpen: true, portTestGate: gate)
    let state = AppState(
      profiles: [remoteProfile],
      selectedProfileID: remoteProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    await gate.waitForNextArrival(targetCount: 1)
    #expect(state.portReachability == .testing)

    // Complete first check as .open.
    await gate.resolveOldest(isOpen: true)
    try await Self.waitUntil { state.portReachability == .open }
    #expect(state.portReachability == .open)

    // Start manual port check, then call stopPolling while it is in flight.
    let manualTask = Task { await state.testPortReachability() }
    await gate.waitForNextArrival(targetCount: 2)
    #expect(state.portReachability == .testing)

    state.stopPolling()
    await manualTask.value

    // Must restore .open rather than getting stuck on .testing.
    #expect(state.portReachability == .open)
  }

  @Test("Mid-flight peer-port change is not overwritten by completing check for previous port")
  func testMidFlightPeerPortChangeTriggersFollowUpCheck() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let gate = AsyncPortTestGate()
    let remoteProfile = ServerProfile(name: "NAS", host: "192.168.1.20", port: 9091)
    let transport = StatefulDaemonTransport(peerPort: 51413, portOpen: true, portTestGate: gate)
    let state = AppState(
      profiles: [remoteProfile],
      selectedProfileID: remoteProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    await gate.waitForNextArrival(targetCount: 1)
    #expect(state.portReachability == .testing)

    // While port 51413 is still being tested, daemon config switches to port 60000.
    transport.configure(peerPort: 60000, portOpen: false)
    await state.refresh(forceSessionFetch: true)
    #expect(state.sessionConfig?.peerPort == 60000)

    // Finish the in-flight 51413 test.
    await gate.resolveOldest(isOpen: true)
    try await Self.waitUntil { state.portReachability == .open }

    // Next refresh notices lastTestedPeerPort (51413) != 60000 and schedules a re-test.
    await state.refresh(forceSessionFetch: false)
    await gate.waitForNextArrival(targetCount: 2)
    await gate.resolveOldest(isOpen: false)
    try await Self.waitUntil { state.portReachability == .closed }
    #expect(state.portReachability == .closed)
    #expect(transport.portTestCallCount == 2)
  }

  @Test("Manual testPortReachability supersedes in-flight automatic check")
  func testManualPortCheckSupersedesInFlightAutoCheck() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let gate = AsyncPortTestGate()
    let remoteProfile = ServerProfile(name: "NAS", host: "192.168.1.20", port: 9091)
    let transport = StatefulDaemonTransport(peerPort: 51413, portOpen: true, portTestGate: gate)
    let state = AppState(
      profiles: [remoteProfile],
      selectedProfileID: remoteProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    await gate.waitForNextArrival(targetCount: 1)
    #expect(state.portReachability == .testing)

    let manualTask = Task { await state.testPortReachability() }
    await gate.waitForNextArrival(targetCount: 2)
    await gate.resolveOldest(isOpen: false)
    await manualTask.value

    #expect(state.portReachability == .closed)
    #expect(transport.portTestCallCount == 2)
  }
}
