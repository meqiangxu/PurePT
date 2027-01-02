import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #718 — Slow Errors inspection protected from periodic Fleet ticks")
struct Issue718SlowErrorsInspectionTests {
  private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var enterCount = 0

    func wait() async {
      enterCount += 1
      let pending = enterWaiters
      enterWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
      if isOpen {
        return
      }
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
      }
    }

    func waitUntilEntered(count: Int = 1) async {
      while enterCount < count {
        await withCheckedContinuation { continuation in
          enterWaiters.append(continuation)
        }
      }
    }

    func open() {
      isOpen = true
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    func currentEnterCount() -> Int {
      enterCount
    }
  }

  private actor SleepController {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var sleepCallCount = 0
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []
    private var autoAdvance = false

    func sleep(_ seconds: TimeInterval) async throws {
      sleepCallCount += 1
      let pending = sleepWaiters
      sleepWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
      if autoAdvance {
        try await Task.sleep(for: .milliseconds(5))
        return
      }
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          waiters.append(continuation)
        }
      } onCancel: {
        Task { await self.resumeAll() }
      }
      try Task.checkCancellation()
    }

    func waitForSleepCount(atLeast target: Int) async {
      while sleepCallCount < target {
        await withCheckedContinuation { continuation in
          sleepWaiters.append(continuation)
        }
      }
    }

    func advanceOne() {
      guard !waiters.isEmpty else { return }
      let waiter = waiters.removeFirst()
      waiter.resume()
    }

    func resumeAll() {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    func enableAutoAdvance() {
      autoAdvance = true
      resumeAll()
    }

    func currentSleepCount() -> Int {
      sleepCallCount
    }
  }

  private actor RequestRecorder {
    private var infoRequests = 0
    private var trackerRequests = 0
    private var preferencesRequests = 0
    private var gateNextTracker = false
    private var trackerGate: AsyncGate?

    func armTrackerGate(_ gate: AsyncGate) {
      gateNextTracker = true
      trackerGate = gate
    }

    func recordInfo() {
      infoRequests += 1
    }

    func recordPreferences() {
      preferencesRequests += 1
    }

    func recordTrackerAndMaybeWait() async {
      trackerRequests += 1
      let gate: AsyncGate?
      if gateNextTracker {
        gateNextTracker = false
        gate = trackerGate
      } else {
        gate = nil
      }
      if let gate {
        await gate.wait()
      }
    }

    func counts() -> (info: Int, trackers: Int, preferences: Int) {
      (infoRequests, trackerRequests, preferencesRequests)
    }
  }

  private final class GatedQBitTransport: RPCTransport, @unchecked Sendable {
    private let hash: String
    private let name: String
    private let recorder: RequestRecorder

    init(hash: String, name: String, recorder: RequestRecorder) {
      self.hash = hash
      self.name = name
      self.recorder = recorder
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let path = request.url?.path ?? ""
      if path.hasSuffix("/auth/login") {
        let url = request.url ?? URL(fileURLWithPath: "/")
        let response =
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "SID=test-sid; HttpOnly; Path=/"]
          ) ?? Self.makeHTTPResponse(for: request)
        return (Data("Ok.".utf8), response)
      }
      if path.hasSuffix("/app/preferences") {
        await recorder.recordPreferences()
        return (
          Data("{\"dht\": false, \"pex\": false, \"lsd\": false}".utf8),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/transfer/info") {
        let json = """
          {"dl_info_speed":0,"up_info_speed":100,"dl_info_data":0,\
          "up_info_data":200,"connection_status":"connected"}
          """
        return (Data(json.utf8), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/info") {
        await recorder.recordInfo()
        let json = """
          [{"hash":"\(hash)","name":"\(name)","state":"uploading","progress":1.0,\
          "size":1024,"dlspeed":0,"upspeed":100,\
          "tracker":"https://primary.example/announce","trackers_count":2}]
          """
        return (Data(json.utf8), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/trackers") {
        await recorder.recordTrackerAndMaybeWait()
        let json = """
          [
            {"url":"** [DHT] **","status":0,"msg":""},
            {"url":"https://primary.example/announce","status":2,"msg":""},
            {"url":"https://secondary.example/announce","status":4,"msg":"Tracker error"}
          ]
          """
        return (Data(json.utf8), Self.makeHTTPResponse(for: request))
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }

    private static func makeHTTPResponse(for request: URLRequest) -> HTTPURLResponse {
      let url = request.url ?? URL(fileURLWithPath: "/")
      return HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      ) ?? HTTPURLResponse()
    }
  }

  private static func makeProfile(name: String, port: Int) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: "127.0.0.1",
      port: port,
      rpcPath: "/api/v2",
      username: "admin",
      password: "secret",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
  }

  @MainActor
  @Test("Slow Errors inspection is not discarded by a periodic tick with cached session")
  func slowErrorInspectionProtectedFromPeriodicTick() async {
    let profile = Self.makeProfile(name: "Slow QBit", port: 8083)
    let recorder = RequestRecorder()
    let sleepController = SleepController()
    let transport = GatedQBitTransport(
      hash: "4444444444444444444444444444444444444444",
      name: "Slow Error ISO",
      recorder: recorder
    )
    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in QBittorrentBackend(profile: p, transport: transport) },
      sleepHandler: { seconds in try await sleepController.sleep(seconds) }
    )
    let coordinator = MobileFleetTransferCoordinator(fleetMonitor: monitor, requestTimeout: 5)
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer {
      Task { await sleepController.enableAutoAdvance() }
      coordinator.deactivate()
    }

    // Complete initial refresh so FleetMonitor caches sessionConfig and clears
    // needsSessionRefresh.
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    await sleepController.waitForSleepCount(atLeast: 1)

    let trackerGate = AsyncGate()
    await recorder.armTrackerGate(trackerGate)

    let baselineCounts = await recorder.counts()
    coordinator.setFilter(.errors)
    await trackerGate.waitUntilEntered(count: 1)

    // Advance the monitor's sleep hook while the tracker response is still held.
    let sleepBeforeAdvance = await sleepController.currentSleepCount()
    await sleepController.advanceOne()
    await sleepController.waitForSleepCount(atLeast: sleepBeforeAdvance + 1)
    let countsDuringInspection = await recorder.counts()
    // Only the inspection's own /torrents/info should have run; no competing periodic tick.
    #expect(countsDuringInspection.info == baselineCounts.info + 1)
    #expect(countsDuringInspection.preferences == baselineCounts.preferences)

    await trackerGate.open()
    for _ in 0..<500 {
      let state = coordinator.serverStates.first { $0.id == profile.id }
      if !coordinator.isInspectingErrors, state?.didInspectTrackersForErrors == true {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.isInspectingErrors == false)
    #expect(coordinator.serverStates.first?.didInspectTrackersForErrors == true)
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.name == "Slow Error ISO")
    #expect(coordinator.visibleRows.first?.summary.hasError == true)
  }

  @Test("Direct inspectAllErrors poll protects attempt without forcing session refresh")
  func directPollProtectsAttemptAndClearsGuardOnCompletion() async {
    let profile = Self.makeProfile(name: "Direct QBit", port: 8084)
    let recorder = RequestRecorder()
    let sleepController = SleepController()
    let transport = GatedQBitTransport(
      hash: "5555555555555555555555555555555555555555",
      name: "Direct Error ISO",
      recorder: recorder
    )
    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in QBittorrentBackend(profile: p, transport: transport) },
      sleepHandler: { seconds in try await sleepController.sleep(seconds) }
    )
    await monitor.updatePollingInterval(5)
    await monitor.reconcileAll(profiles: [profile], isRunning: true)
    defer {
      Task {
        await sleepController.enableAutoAdvance()
        await monitor.stopAll()
      }
    }

    await sleepController.waitForSleepCount(atLeast: 1)

    let trackerGate = AsyncGate()
    await recorder.armTrackerGate(trackerGate)
    let before = await recorder.counts()

    let inspectionTask = Task {
      await monitor.pollProfileUpdateOnce(
        profile,
        forceSessionFetch: false,
        inspectAllErrors: true
      )
    }
    await trackerGate.waitUntilEntered(count: 1)

    // Periodic tick wakes up during the slow inspection and must yield.
    let sleepsBefore = await sleepController.currentSleepCount()
    await sleepController.advanceOne()
    await sleepController.waitForSleepCount(atLeast: sleepsBefore + 1)
    let during = await recorder.counts()
    #expect(during.info == before.info + 1)
    #expect(during.preferences == before.preferences)

    await trackerGate.open()
    let update = await inspectionTask.value
    #expect(update != nil)
    #expect(update?.snapshot.didInspectTrackersForErrors == true)
    #expect(update?.snapshot.torrentSummaries.first?.hasError == true)

    // After inspection completes, foregroundAttemptID is cleared so the next tick runs normally.
    let sleepsAfter = await sleepController.currentSleepCount()
    await sleepController.advanceOne()
    await sleepController.waitForSleepCount(atLeast: sleepsAfter + 1)
    let after = await recorder.counts()
    #expect(after.info == during.info + 1)
  }
}
