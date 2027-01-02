import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #705 — Recheck secondary trackers on reconnect in Errors filter")
struct Issue705ReconnectSecondaryTrackerTests {
  private actor ModeBox {
    private var offline = false
    private var failTrackers = false

    func set(offline: Bool, failTrackers: Bool = false) {
      self.offline = offline
      self.failTrackers = failTrackers
    }

    func snapshot() -> (offline: Bool, failTrackers: Bool) {
      (offline, failTrackers)
    }
  }

  private final class RecordingQBitTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var trackerRequests = 0
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(
      handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) {
      self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/trackers") {
        lock.withLock { trackerRequests += 1 }
      }
      return try await handler(request)
    }

    func trackerRequestCount() -> Int {
      lock.withLock { trackerRequests }
    }
  }

  private static let secondaryErrorTrackersJSON = """
    [
      {"url":"** [DHT] **","status":0,"msg":""},
      {"url":"https://primary.example/announce","status":2,"msg":""},
      {"url":"https://secondary.example/announce","status":4,"msg":"Tracker error"}
    ]
    """

  private static func makeHTTPResponse(
    for request: URLRequest,
    statusCode: Int = 200
  ) -> HTTPURLResponse {
    let url = request.url ?? URL(fileURLWithPath: "/")
    return HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    ) ?? HTTPURLResponse()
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
      engine: .qbittorrent
    )
  }

  private static func makeTransport(
    hash: String,
    name: String,
    stateBox: ModeBox
  ) -> RecordingQBitTransport {
    RecordingQBitTransport { request in
      let path = request.url?.path ?? ""
      let state = await stateBox.snapshot()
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
      if state.offline {
        return (Data("Offline".utf8), Self.makeHTTPResponse(for: request, statusCode: 503))
      }
      if path.hasSuffix("/app/preferences") {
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
        let json = """
          [{"hash":"\(hash)","name":"\(name)","state":"uploading","progress":1.0,\
          "size":1024,"dlspeed":0,"upspeed":100,\
          "tracker":"https://primary.example/announce","trackers_count":2}]
          """
        return (Data(json.utf8), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/trackers") {
        if state.failTrackers {
          return (Data("Unavailable".utf8), Self.makeHTTPResponse(for: request, statusCode: 500))
        }
        return (Data(Self.secondaryErrorTrackersJSON.utf8), Self.makeHTTPResponse(for: request))
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }
  }

  @MainActor
  private static func waitForInspection(
    _ coordinator: MobileFleetTransferCoordinator,
    serverID: UUID
  ) async {
    for _ in 0..<500 {
      let serverState = coordinator.serverStates.first { $0.id == serverID }
      if !coordinator.isInspectingErrors,
        serverState?.isConnected == true,
        serverState?.didInspectTrackersForErrors == true
      {
        break
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()
  }

  @MainActor
  @Test("Reconnect via lightweight poll in All Servers Errors restores secondary error")
  func reconnectInAllServersErrorsRestoresSecondaryError() async {
    let profile = Self.makeProfile(name: "QBit All", port: 8081)
    let stateBox = ModeBox()
    let transport = Self.makeTransport(
      hash: "1111111111111111111111111111111111111111",
      name: "All Recover ISO",
      stateBox: stateBox
    )
    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in QBittorrentBackend(profile: p, transport: transport) }
    )
    let coordinator = MobileFleetTransferCoordinator(fleetMonitor: monitor, requestTimeout: 5)
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    coordinator.setFilter(.errors)
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)

    await stateBox.set(offline: true)
    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.serverStates.first?.isConnected == false)

    let trackerCallsBeforeReconnect = transport.trackerRequestCount()
    await stateBox.set(offline: false)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)

    await Self.waitForInspection(coordinator, serverID: profile.id)
    #expect(transport.trackerRequestCount() > trackerCallsBeforeReconnect)
    #expect(coordinator.serverStates.first?.didInspectTrackersForErrors == true)
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.name == "All Recover ISO")
    #expect(coordinator.visibleRows.first?.summary.hasError == true)
  }

  @MainActor
  @Test("Reconnect via lightweight poll on single server chip Errors restores secondary error")
  func reconnectOnServerChipErrorsRestoresSecondaryError() async {
    let profileA = Self.makeProfile(name: "QBit Chip A", port: 8081)
    let profileB = Self.makeProfile(name: "QBit Chip B", port: 8082)
    let boxA = ModeBox()
    let boxB = ModeBox()
    let transportA = Self.makeTransport(
      hash: "2222222222222222222222222222222222222222",
      name: "Chip A ISO",
      stateBox: boxA
    )
    let transportB = Self.makeTransport(
      hash: "3333333333333333333333333333333333333333",
      name: "Chip B ISO",
      stateBox: boxB
    )
    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in
        let t = p.id == profileA.id ? transportA : transportB
        return QBittorrentBackend(profile: p, transport: t)
      }
    )
    let coordinator = MobileFleetTransferCoordinator(fleetMonitor: monitor, requestTimeout: 5)
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: true),
        SavedServerState(profile: profileB, hasStoredPassword: true),
      ],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    coordinator.setFilter(.errors)
    coordinator.setServerFilter(profileA.id)
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.name == "Chip A ISO")

    await boxA.set(offline: true)
    await coordinator.refreshServer(id: profileA.id, forceSessionFetch: true)
    #expect(coordinator.serverStates.first { $0.id == profileA.id }?.isConnected == false)

    let trackerCallsBeforeReconnect = transportA.trackerRequestCount()
    await boxA.set(offline: false)
    _ = await monitor.pollProfileUpdateOnce(profileA, forceSessionFetch: false)

    await Self.waitForInspection(coordinator, serverID: profileA.id)
    #expect(transportA.trackerRequestCount() > trackerCallsBeforeReconnect)
    #expect(
      coordinator.serverStates.first { $0.id == profileA.id }?.didInspectTrackersForErrors == true
    )
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.name == "Chip A ISO")
    #expect(coordinator.visibleRows.first?.summary.hasError == true)
  }

  @MainActor
  @Test("Reconnect whose tracker inspection fails reports incomplete coverage without looping")
  func reconnectWithFailedTrackerInspectionReportsIncompleteWithoutLoop() async {
    let profile = Self.makeProfile(name: "QBit Partial", port: 8083)
    let stateBox = ModeBox()
    let transport = Self.makeTransport(
      hash: "4444444444444444444444444444444444444444",
      name: "Partial ISO",
      stateBox: stateBox
    )
    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in QBittorrentBackend(profile: p, transport: transport) }
    )
    let coordinator = MobileFleetTransferCoordinator(fleetMonitor: monitor, requestTimeout: 5)
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    coordinator.setFilter(.errors)
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)

    await stateBox.set(offline: true, failTrackers: true)
    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.serverStates.first?.isConnected == false)

    let trackerCallsBeforeReconnect = transport.trackerRequestCount()
    await stateBox.set(offline: false, failTrackers: true)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)

    await Self.waitForInspection(coordinator, serverID: profile.id)
    let callsAfterInspection = transport.trackerRequestCount()
    #expect(callsAfterInspection == trackerCallsBeforeReconnect + 1)
    #expect(coordinator.hasIncompleteErrorInspection == true)
    #expect(coordinator.isInspectingErrors == false)
  }

  private actor AsyncGate {
    private var entered = false
    private var opened = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, any Error>] = []

    func enterAndWait() async throws {
      entered = true
      let pending = enterWaiters
      enterWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
      if opened { return }
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          if opened {
            continuation.resume()
          } else {
            openWaiters.append(continuation)
          }
        }
      } onCancel: {
        Task { await self.cancelWaiters() }
      }
    }

    func waitUntilEntered() async {
      if entered { return }
      await withCheckedContinuation { continuation in
        enterWaiters.append(continuation)
      }
    }

    func open() {
      opened = true
      let pending = openWaiters
      openWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    private func cancelWaiters() {
      let pending = openWaiters
      openWaiters.removeAll()
      for waiter in pending {
        waiter.resume(throwing: CancellationError())
      }
    }
  }

  private final class CountingQBitTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var totalRequests = 0
    private var trackerRequests = 0
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(
      handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) {
      self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      lock.withLock {
        totalRequests += 1
        if url.path.hasSuffix("/torrents/trackers") {
          trackerRequests += 1
        }
      }
      return try await handler(request)
    }

    func totalRequestCount() -> Int {
      lock.withLock { totalRequests }
    }

    func trackerRequestCount() -> Int {
      lock.withLock { trackerRequests }
    }
  }

  @MainActor
  @Test("Reconnect during in-flight refreshAll reschedules inspection once manual refresh ends")
  func reconnectDuringInFlightRefreshAllReschedulesInspection() async {
    let profileA = Self.makeProfile(name: "QBit Fast A", port: 8081)
    let profileB = Self.makeProfile(name: "QBit Slow B", port: 8082)
    let boxA = ModeBox()
    let boxB = ModeBox()
    let gateB = AsyncGate()
    let gateBEnabled = ModeBox()
    defer { Task { await gateB.open() } }

    let transportA = Self.makeTransport(
      hash: "5555555555555555555555555555555555555555",
      name: "Fast A ISO",
      stateBox: boxA
    )
    let transportB = RecordingQBitTransport { request in
      let path = request.url?.path ?? ""
      let state = await boxB.snapshot()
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
      if state.offline {
        return (Data("Offline".utf8), Self.makeHTTPResponse(for: request, statusCode: 503))
      }
      if path.hasSuffix("/app/preferences") {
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
        if await gateBEnabled.snapshot().offline {
          try await gateB.enterAndWait()
        }
        return (Data("[]".utf8), Self.makeHTTPResponse(for: request))
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }

    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in
        if p.id == profileA.id {
          return QBittorrentBackend(profile: p, transport: transportA)
        }
        return QBittorrentBackend(profile: p, transport: transportB)
      }
    )
    let coordinator = MobileFleetTransferCoordinator(fleetMonitor: monitor, requestTimeout: 5)
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: true),
        SavedServerState(profile: profileB, hasStoredPassword: true),
      ],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    coordinator.setFilter(.errors)
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 1)

    // Take A offline while B stays online.
    await boxA.set(offline: true)
    await coordinator.refreshServer(id: profileA.id, forceSessionFetch: true)
    #expect(coordinator.serverStates.first { $0.id == profileA.id }?.isConnected == false)

    // Start refreshAll where B pauses on a gate; A returns offline in refreshAll.
    await gateBEnabled.set(offline: true)
    let refreshTask = Task { @MainActor in
      await coordinator.refreshAll(forceSessionFetch: false)
    }
    await gateB.waitUntilEntered()

    // While refreshAll is still awaiting B, A reconnects via a lightweight poll.
    let trackerCallsBeforeReconnect = transportA.trackerRequestCount()
    await boxA.set(offline: false)
    _ = await monitor.pollProfileUpdateOnce(profileA, forceSessionFetch: false)
    for _ in 0..<200
    where coordinator.serverStates.first(where: { $0.id == profileA.id })?.isConnected != true {
      await Task.yield()
    }
    #expect(coordinator.isInspectingErrors == false)

    // Releasing B ends refreshAll, which must reschedule inspection for A.
    await gateB.open()
    await refreshTask.value

    await Self.waitForInspection(coordinator, serverID: profileA.id)
    #expect(transportA.trackerRequestCount() > trackerCallsBeforeReconnect)
    #expect(
      coordinator.serverStates.first { $0.id == profileA.id }?.didInspectTrackersForErrors == true
    )
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.name == "Fast A ISO")
    #expect(coordinator.visibleRows.first?.summary.hasError == true)
  }

  @MainActor
  @Test("Reconnecting server A in All Servers Errors does not poll offline server B")
  func reconnectServerADoesNotPollOfflineServerB() async {
    let profileA = Self.makeProfile(name: "QBit Online A", port: 8081)
    let profileB = Self.makeProfile(name: "QBit Offline B", port: 8082)
    let boxA = ModeBox()
    let boxB = ModeBox()
    await boxB.set(offline: true)

    let transportA = Self.makeTransport(
      hash: "6666666666666666666666666666666666666666",
      name: "Online A ISO",
      stateBox: boxA
    )
    let transportB = CountingQBitTransport { request in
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
      if await boxB.snapshot().offline {
        return (Data("Offline".utf8), Self.makeHTTPResponse(for: request, statusCode: 503))
      }
      return (Data("[]".utf8), Self.makeHTTPResponse(for: request))
    }

    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in
        if p.id == profileA.id {
          return QBittorrentBackend(profile: p, transport: transportA)
        }
        return QBittorrentBackend(profile: p, transport: transportB)
      }
    )
    let coordinator = MobileFleetTransferCoordinator(fleetMonitor: monitor, requestTimeout: 5)
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: true),
        SavedServerState(profile: profileB, hasStoredPassword: true),
      ],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    coordinator.setFilter(.errors)
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()

    await boxA.set(offline: true)
    await coordinator.refreshServer(id: profileA.id, forceSessionFetch: true)
    #expect(coordinator.serverStates.first { $0.id == profileA.id }?.isConnected == false)
    #expect(coordinator.serverStates.first { $0.id == profileB.id }?.isConnected == false)

    let offlineRequestsBefore = transportB.totalRequestCount()
    await boxA.set(offline: false)
    _ = await monitor.pollProfileUpdateOnce(profileA, forceSessionFetch: false)
    await Self.waitForInspection(coordinator, serverID: profileA.id)

    #expect(transportB.totalRequestCount() == offlineRequestsBefore)
    #expect(transportB.trackerRequestCount() == 0)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.name == "Online A ISO")
  }
}
