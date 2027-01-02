import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #633 — All Servers Errors filter secondary qBittorrent tracker checks")
struct Issue633AllServersSecondaryTrackerTests {
  private final class RecordingQBitTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var trackerPaths: [String] = []
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(
      handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) {
      self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/trackers") {
        lock.withLock {
          trackerPaths.append(url.path)
        }
      }
      return try await handler(request)
    }

    func trackerRequestCount() -> Int {
      lock.withLock { trackerPaths.count }
    }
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

  private static func makeHTTPResponse(
    for request: URLRequest,
    statusCode: Int = 200
  ) -> HTTPURLResponse {
    let url = request.url ?? URL(string: "http://127.0.0.1:8080") ?? URL(fileURLWithPath: "/")
    return HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
      ?? HTTPURLResponse(
        url: URL(fileURLWithPath: "/"),
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: nil
      )
      ?? HTTPURLResponse()
  }

  private static func makeQBittorrentProfile(name: String, port: Int) -> ServerProfile {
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

  private static func jsonData(_ value: String) -> Data {
    Data(value.utf8)
  }

  private static func makeStandardHandler(
    hash: String,
    torrentName: String,
    trackersResponse: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
  ) -> @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) {
    let infoJSON = """
      [{
        "hash": "\(hash)",
        "name": "\(torrentName)",
        "state": "uploading",
        "progress": 1.0,
        "size": 1024,
        "dlspeed": 0,
        "upspeed": 512,
        "tracker": "https://primary.example/announce",
        "trackers_count": 2
      }]
      """
    let transferJSON = """
      {
        "dl_info_speed": 0,
        "up_info_speed": 512,
        "dl_info_data": 0,
        "up_info_data": 1024,
        "connection_status": "connected"
      }
      """
    let prefsJSON = """
      {
        "dht": false,
        "pex": false,
        "lsd": false
      }
      """
    return { request in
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
        return (Self.jsonData(prefsJSON), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/transfer/info") {
        return (Self.jsonData(transferJSON), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/info") {
        return (Self.jsonData(infoJSON), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/trackers") {
        return try await trackersResponse(request)
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }
  }

  private static let secondaryErrorTrackersJSON = """
    [
      {
        "url": "https://primary.example/announce",
        "status": 2,
        "tier": 0,
        "num_peers": 5,
        "num_seeds": 3,
        "num_leeches": 2,
        "num_downloaded": 10,
        "msg": ""
      },
      {
        "url": "https://secondary.example/announce",
        "status": 4,
        "tier": 1,
        "num_peers": 0,
        "num_seeds": 0,
        "num_leeches": 0,
        "num_downloaded": 0,
        "msg": "Unregistered torrent"
      }
    ]
    """

  private static let healthyTrackersJSON = """
    [
      {
        "url": "https://primary.example/announce",
        "status": 2,
        "tier": 0,
        "num_peers": 5,
        "num_seeds": 3,
        "num_leeches": 2,
        "num_downloaded": 10,
        "msg": ""
      },
      {
        "url": "https://secondary.example/announce",
        "status": 2,
        "tier": 1,
        "num_peers": 2,
        "num_seeds": 1,
        "num_leeches": 1,
        "num_downloaded": 4,
        "msg": ""
      }
    ]
    """

  @MainActor
  @Test("Normal polling stays lightweight and All Servers Errors finds secondary tracker failures")
  func allServersDetectsSecondaryTrackerFailure() async {
    let profile = Self.makeQBittorrentProfile(name: "QBit A", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        torrentName: "Linux ISO"
      ) { request in
        (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { p, _ in
        QBittorrentBackend(profile: p, transport: transport)
      },
      requestTimeout: 5
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()

    // Normal polling path (.all) must not fetch secondary trackers.
    #expect(transport.trackerRequestCount() == 0)
    #expect(coordinator.filterCounts[.errors] == 0)

    coordinator.setFilter(.errors)
    await coordinator.refreshAll(forceSessionFetch: false)
    await coordinator.waitForPendingProjectionForTesting()

    #expect(transport.trackerRequestCount() >= 1)
    #expect(coordinator.viewState == .populated)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.hasError == true)
    #expect(coordinator.hasIncompleteErrorInspection == false)
  }

  @MainActor
  @Test("Single-server chip scope inspects only the selected qBittorrent server")
  func singleServerChipScopeOnlyInspectsSelectedServer() async {
    let profileA = Self.makeQBittorrentProfile(name: "QBit A", port: 8081)
    let profileB = Self.makeQBittorrentProfile(name: "QBit B", port: 8082)

    let transportA = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        torrentName: "Alpha ISO"
      ) { request in
        (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
    )
    let transportB = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        torrentName: "Beta ISO"
      ) { request in
        (
          Self.jsonData(Self.healthyTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { p, _ in
        let selectedTransport = p.id == profileA.id ? transportA : transportB
        return QBittorrentBackend(profile: p, transport: selectedTransport)
      },
      requestTimeout: 5
    )
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: true),
        SavedServerState(profile: profileB, hasStoredPassword: true),
      ],
      sceneActivity: .active
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(transportA.trackerRequestCount() == 0)
    #expect(transportB.trackerRequestCount() == 0)

    coordinator.setServerFilter(profileA.id)
    coordinator.setFilter(.errors)
    await coordinator.refreshAll(forceSessionFetch: false)
    await coordinator.waitForPendingProjectionForTesting()

    #expect(transportA.trackerRequestCount() >= 1)
    #expect(transportB.trackerRequestCount() == 0)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.serverID == profileA.id)
  }

  @MainActor
  @Test("Failed tracker inspection marks incomplete coverage per scope")
  func failedTrackerInspectionReportsIncompleteCoverage() async {
    let profileA = Self.makeQBittorrentProfile(name: "QBit Failing", port: 8081)
    let profileB = Self.makeQBittorrentProfile(name: "QBit Healthy", port: 8082)

    let transportA = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        torrentName: "Failing ISO"
      ) { request in
        (Self.jsonData("Server Error"), Self.makeHTTPResponse(for: request, statusCode: 500))
      }
    )
    let transportB = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        torrentName: "Healthy ISO"
      ) { request in
        (Self.jsonData(Self.healthyTrackersJSON), Self.makeHTTPResponse(for: request))
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { p, _ in
        let selectedTransport = p.id == profileA.id ? transportA : transportB
        return QBittorrentBackend(profile: p, transport: selectedTransport)
      },
      requestTimeout: 5
    )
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

    #expect(coordinator.hasIncompleteErrorInspection == true)
    #expect(coordinator.incompleteErrorInspectionServers.map(\.id) == [profileA.id])
    #expect(coordinator.viewState == .noResults(totalCount: 2))

    // Switching chip to the healthy server clears incomplete coverage for that scope.
    coordinator.setServerFilter(profileB.id)
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.incompleteErrorInspectionServers.isEmpty)

    // Returning to All Servers surfaces incomplete coverage again.
    coordinator.setServerFilter(nil)
    #expect(coordinator.hasIncompleteErrorInspection == true)

    // Switching away from Errors hides Errors-only incomplete coverage banner.
    coordinator.setFilter(.all)
    #expect(coordinator.hasIncompleteErrorInspection == false)
  }

  @MainActor
  @Test("Leaving Errors cancels an in-flight automatic tracker inspection")
  func leavingErrorsCancelsInFlightInspection() async {
    let profile = Self.makeQBittorrentProfile(name: "QBit Slow", port: 8081)
    let gate = AsyncGate()

    let transport = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "cccccccccccccccccccccccccccccccccccccccc",
        torrentName: "Slow ISO"
      ) { request in
        try await gate.enterAndWait()
        return (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { p, _ in
        QBittorrentBackend(profile: p, transport: transport)
      },
      requestTimeout: 5
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer {
      Task { await gate.open() }
      coordinator.deactivate()
    }

    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(transport.trackerRequestCount() == 0)

    coordinator.setFilter(.errors)
    #expect(coordinator.isInspectingErrors == true)
    #expect(coordinator.viewState == .loading)

    await gate.waitUntilEntered()
    coordinator.setFilter(.all)
    await gate.open()
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.isInspectingErrors == false)
    #expect(coordinator.activeFilter == .all)
    #expect(coordinator.viewState == .populated)
  }

  @MainActor
  @Test("setFilter(.errors) automatically completes secondary tracker inspection")
  func automaticErrorsFilterInspectionCompletes() async {
    let profile = Self.makeQBittorrentProfile(name: "QBit Auto", port: 8081)
    let gate = AsyncGate()

    let transport = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "dddddddddddddddddddddddddddddddddddddddd",
        torrentName: "Auto ISO"
      ) { request in
        try await gate.enterAndWait()
        return (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { p, _ in
        QBittorrentBackend(profile: p, transport: transport)
      },
      requestTimeout: 5
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer {
      Task { await gate.open() }
      coordinator.deactivate()
    }

    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(transport.trackerRequestCount() == 0)

    coordinator.setFilter(.errors)
    await gate.waitUntilEntered()
    #expect(coordinator.isInspectingErrors == true)
    #expect(coordinator.viewState == .loading)

    await gate.open()
    for _ in 0..<200 where coordinator.isInspectingErrors {
      await Task.yield()
    }
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.isInspectingErrors == false)
    #expect(coordinator.viewState == .populated)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.hasError == true)
  }

  @MainActor
  @Test("Offline to online recovery and PT Safe flip work while on Errors filter")
  func recoveryAndPTSafeFlipWorkWhileOnErrors() async {
    let profile = Self.makeQBittorrentProfile(name: "QBit Recover", port: 8081)
    let stateBox = ModeBox()

    let transport = RecordingQBitTransport { request in
      let path = request.url?.path ?? ""
      let snapshot = await stateBox.snapshot()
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
      if snapshot.offline {
        return (Self.jsonData("Offline"), Self.makeHTTPResponse(for: request, statusCode: 503))
      }
      if path.hasSuffix("/app/preferences") {
        let dht = snapshot.unsafe ? "true" : "false"
        return (
          Self.jsonData("{\"dht\": \(dht), \"pex\": false, \"lsd\": false}"),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/transfer/info") {
        return (
          Self.jsonData(
            """
            {"dl_info_speed":0,"up_info_speed":100,"dl_info_data":0,\
            "up_info_data":200,"connection_status":"connected"}
            """
          ),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/torrents/info") {
        return (
          Self.jsonData(
            """
            [{"hash":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","name":"Recover ISO",\
            "state":"uploading","progress":1.0,"size":1024,"dlspeed":0,"upspeed":100,\
            "tracker":"https://primary.example/announce","trackers_count":2}]
            """
          ),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/torrents/trackers") {
        return (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }

    let monitor = FleetMonitor(
      requestTimeout: 5,
      backendFactory: { p, _ in
        QBittorrentBackend(profile: p, transport: transport)
      }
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
    #expect(coordinator.serverStates.first?.isPTSafe == true)

    // PT Safe flips true -> false on a lightweight (non-inspected) poll.
    await stateBox.set(offline: false, unsafe: true)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    for _ in 0..<200 where coordinator.serverStates.first?.isPTSafe != false {
      await Task.yield()
    }
    #expect(coordinator.serverStates.first?.isPTSafe == false)
    #expect(coordinator.hasUnsafeServer == true)
    #expect(coordinator.visibleRows.count == 1)

    // Server goes offline, clearing inspection flags, then recovers via lightweight poll.
    await stateBox.set(offline: true, unsafe: false)
    await coordinator.refreshAll(forceSessionFetch: true)
    #expect(coordinator.serverStates.first?.isConnected == false)

    await stateBox.set(offline: false, unsafe: false)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: true)
    for _ in 0..<200 where coordinator.serverStates.first?.isConnected != true {
      await Task.yield()
    }
    #expect(coordinator.serverStates.first?.isConnected == true)
    for _ in 0..<500
    where coordinator.isInspectingErrors
      || coordinator.serverStates.first?.didInspectTrackersForErrors != true
    {
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.serverStates.first?.didInspectTrackersForErrors == true)
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.visibleRows.count == 1)
    #expect(coordinator.visibleRows.first?.summary.hasError == true)
  }

  private actor ModeBox {
    struct Snapshot: Sendable {
      let offline: Bool
      let unsafe: Bool
    }

    private var offline = false
    private var unsafe = false

    func set(offline: Bool, unsafe: Bool) {
      self.offline = offline
      self.unsafe = unsafe
    }

    func snapshot() -> Snapshot {
      Snapshot(offline: offline, unsafe: unsafe)
    }
  }

  @Test("Shrinking from failing secondary tracker to one working tracker clears cached error")
  func shrinkingToOneWorkingTrackerClearsError() async throws {
    let profile = Self.makeQBittorrentProfile(name: "QBit Shrink", port: 8081)
    let trackerCountBox = CountBox(count: 2)

    let transport = RecordingQBitTransport { request in
      let path = request.url?.path ?? ""
      let count = await trackerCountBox.value()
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
      if path.hasSuffix("/transfer/info") {
        return (
          Self.jsonData(
            """
            {"dl_info_speed":0,"up_info_speed":50,"dl_info_data":0,\
            "up_info_data":100,"connection_status":"connected"}
            """
          ),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/torrents/info") {
        return (
          Self.jsonData(
            """
            [{"hash":"ffffffffffffffffffffffffffffffffffffffff","name":"Shrink ISO",\
            "state":"uploading","progress":1.0,"size":1024,"dlspeed":0,"upspeed":50,\
            "tracker":"https://primary.example/announce","trackers_count":\(count)}]
            """
          ),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/torrents/trackers") {
        return (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let first = try await backend.getFleetTelemetry(timeout: 5, inspectAllErrors: true)
    #expect(first.summaries.first?.hasError == true)

    await trackerCountBox.set(1)
    let second = try await backend.getFleetTelemetry(timeout: 5, inspectAllErrors: true)
    #expect(second.summaries.first?.hasError == false)
  }

  private actor CountBox {
    private var count: Int

    init(count: Int) {
      self.count = count
    }

    func set(_ newCount: Int) {
      count = newCount
    }

    func value() -> Int {
      count
    }
  }

  @MainActor
  @Test("Backgrounding cancels an in-flight automatic tracker inspection")
  func backgroundingCancelsInFlightInspection() async {
    let profile = Self.makeQBittorrentProfile(name: "QBit BG", port: 8081)
    let gate = AsyncGate()

    let transport = RecordingQBitTransport(
      handler: Self.makeStandardHandler(
        hash: "1111111111111111111111111111111111111111",
        torrentName: "BG ISO"
      ) { request in
        try await gate.enterAndWait()
        return (
          Self.jsonData(Self.secondaryErrorTrackersJSON),
          Self.makeHTTPResponse(for: request)
        )
      }
    )

    let coordinator = MobileFleetTransferCoordinator(
      backendFactory: { p, _ in
        QBittorrentBackend(profile: p, transport: transport)
      },
      requestTimeout: 5
    )
    coordinator.activate(
      servers: [SavedServerState(profile: profile, hasStoredPassword: true)],
      sceneActivity: .active
    )
    defer {
      Task { await gate.open() }
      coordinator.deactivate()
    }

    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()

    coordinator.setFilter(.errors)
    await gate.waitUntilEntered()
    #expect(coordinator.isInspectingErrors == true)

    coordinator.setSceneActivity(.background)
    #expect(coordinator.isInspectingErrors == false)
    await gate.open()
  }

  private actor InventoryBox {
    var torrentsJSON: String
    var trackersGate: AsyncGate?
    var trackerStatusCode: Int = 200
    var trackerBody: String = Issue633AllServersSecondaryTrackerTests.secondaryErrorTrackersJSON

    init(torrentsJSON: String) {
      self.torrentsJSON = torrentsJSON
    }

    func update(
      torrentsJSON: String,
      trackersGate: AsyncGate? = nil,
      trackerStatusCode: Int = 200,
      trackerBody: String = Issue633AllServersSecondaryTrackerTests.secondaryErrorTrackersJSON
    ) {
      self.torrentsJSON = torrentsJSON
      self.trackersGate = trackersGate
      self.trackerStatusCode = trackerStatusCode
      self.trackerBody = trackerBody
    }

    func current() -> (String, AsyncGate?, Int, String) {
      (torrentsJSON, trackersGate, trackerStatusCode, trackerBody)
    }
  }

  private static func makeDynamicInventoryHandler(
    inventory: InventoryBox
  ) -> @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) {
    { request in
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
        return (
          Self.jsonData("{\"dht\": false, \"pex\": false, \"lsd\": false}"),
          Self.makeHTTPResponse(for: request)
        )
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/transfer/info") {
        let json = """
          {"dl_info_speed":0,"up_info_speed":900,"dl_info_data":0,\
          "up_info_data":2000,"connection_status":"connected"}
          """
        return (Self.jsonData(json), Self.makeHTTPResponse(for: request))
      }
      let (torrentsJSON, gate, statusCode, body) = await inventory.current()
      if path.hasSuffix("/torrents/info") {
        return (Self.jsonData(torrentsJSON), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/trackers") {
        if let gate {
          try await gate.enterAndWait()
        }
        return (Self.jsonData(body), Self.makeHTTPResponse(for: request, statusCode: statusCode))
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }
  }

  @MainActor
  @Test("Lightweight tick updates inventory, rates, daemon errors, counts, and selection")
  func lightweightTickAppliesInventoryChangesWhileOnErrors() async {
    let hashA = "1010101010101010101010101010101010101010"
    let hashB = "2020202020202020202020202020202020202020"
    let hashC = "3030303030303030303030303030303030303030"
    let initialJSON = """
      [
        {"hash":"\(hashA)","name":"Removed Failing","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":200,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let updatedJSON = """
      [
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":777,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
        {"hash":"\(hashC)","name":"Added Daemon Error","state":"error","progress":0.5,\
      "size":4096,"dlspeed":0,"upspeed":0,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: initialJSON)
    let profile = Self.makeQBittorrentProfile(name: "QBit Live", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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

    #expect(coordinator.visibleRows.count == 2)
    #expect(coordinator.filterCounts[.errors] == 2)
    #expect(coordinator.hasIncompleteErrorInspection == false)

    let selectedA = ScopedTorrentID(serverID: profile.id, torrentID: TorrentID(hashA))
    coordinator.selectTask(selectedA)
    #expect(coordinator.selectedScopedID == selectedA)

    let followUpGate = AsyncGate()
    defer { Task { await followUpGate.open() } }
    await inventory.update(torrentsJSON: updatedJSON, trackersGate: followUpGate)

    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    await followUpGate.waitUntilEntered()
    await coordinator.waitForPendingProjectionForTesting()

    // Immediately after the lightweight tick (before follow-up tracker inspection finishes):
    let visibleIDs = Set(coordinator.visibleRows.map(\.torrentID))
    #expect(!visibleIDs.contains(TorrentID(hashA)))
    #expect(visibleIDs.contains(TorrentID(hashB)))
    #expect(visibleIDs.contains(TorrentID(hashC)))
    #expect(coordinator.visibleRows.first { $0.torrentID == TorrentID(hashB) }?.rateUpload == 777)
    #expect(coordinator.filterCounts[.errors] == 2)
    #expect(coordinator.filterCounts[.all] == 2)
    #expect(coordinator.serverStates.first?.errorTorrentCount == 2)
    #expect(coordinator.selectedScopedID == nil)
    #expect(coordinator.hasIncompleteErrorInspection == true)

    await followUpGate.open()
    for _ in 0..<200 where coordinator.isInspectingErrors {
      await Task.yield()
    }
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.filterCounts[.errors] == 2)
    #expect(coordinator.filterCounts[.all] == 2)
    let afterIDs = Set(coordinator.visibleRows.map(\.torrentID))
    #expect(afterIDs == [TorrentID(hashB), TorrentID(hashC)])
  }

  @MainActor
  @Test("Removal-only lightweight tick keeps surviving selection and avoids extra tracker probe")
  func removalOnlyLightweightTickPreservesSelectionAndCoverage() async {
    let hashA = "4040404040404040404040404040404040404040"
    let hashB = "5050505050505050505050505050505050505050"
    let initialJSON = """
      [
        {"hash":"\(hashA)","name":"Removed Failing","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":200,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let updatedJSON = """
      [
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":555,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: initialJSON)
    let profile = Self.makeQBittorrentProfile(name: "QBit Remove", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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

    let probesBefore = transport.trackerRequestCount()
    let selectedB = ScopedTorrentID(serverID: profile.id, torrentID: TorrentID(hashB))
    coordinator.selectTask(selectedB)

    await inventory.update(torrentsJSON: updatedJSON)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    for _ in 0..<200 where coordinator.visibleRows.count != 1 {
      await Task.yield()
    }
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.visibleRows.map(\.torrentID) == [TorrentID(hashB)])
    #expect(coordinator.visibleRows.first?.rateUpload == 555)
    #expect(coordinator.filterCounts[.errors] == 1)
    #expect(coordinator.filterCounts[.all] == 1)
    #expect(coordinator.selectedScopedID == selectedB)
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(transport.trackerRequestCount() == probesBefore)
  }

  @MainActor
  @Test("Changed primary tracker host drops stale secondary error and flags missing coverage")
  func changedPrimaryTrackerDropsStaleErrorAndFlagsCoverage() async {
    let hashA = "6060606060606060606060606060606060606060"
    let initialJSON = """
      [
        {"hash":"\(hashA)","name":"Tracker Swapped","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let updatedJSON = """
      [
        {"hash":"\(hashA)","name":"Tracker Swapped","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":300,"tracker":"https://recovered.example/announce",\
      "trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: initialJSON)
    let profile = Self.makeQBittorrentProfile(name: "QBit Swap", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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

    let recoveredTrackersJSON = """
      [
        {
          "url": "https://recovered.example/announce",
          "status": 2,
          "tier": 0,
          "num_peers": 5,
          "num_seeds": 3,
          "num_leeches": 2,
          "num_downloaded": 10,
          "msg": ""
        },
        {
          "url": "https://secondary.example/announce",
          "status": 2,
          "tier": 1,
          "num_peers": 2,
          "num_seeds": 1,
          "num_leeches": 1,
          "num_downloaded": 4,
          "msg": ""
        }
      ]
      """
    let followUpGate = AsyncGate()
    defer { Task { await followUpGate.open() } }
    await inventory.update(
      torrentsJSON: updatedJSON,
      trackersGate: followUpGate,
      trackerBody: recoveredTrackersJSON
    )
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    await followUpGate.waitUntilEntered()
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.visibleRows.isEmpty)
    #expect(coordinator.filterCounts[.errors] == 0)
    #expect(coordinator.hasIncompleteErrorInspection == true)

    await followUpGate.open()
    for _ in 0..<500
    where coordinator.isInspectingErrors || coordinator.hasIncompleteErrorInspection {
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.visibleRows.isEmpty)
  }

  @MainActor
  @Test("Consecutive lightweight tick during pending inspection keeps errors and incomplete flag")
  func consecutiveLightweightTickDuringInspectionPreservesBaseline() async {
    let hashB = "7070707070707070707070707070707070707070"
    let hashC = "8080808080808080808080808080808080808080"
    let initialJSON = """
      [
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let tick1JSON = """
      [
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":250,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
        {"hash":"\(hashC)","name":"Added Healthy","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":50,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let tick2JSON = """
      [
        {"hash":"\(hashB)","name":"Surviving Failing","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":400,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
        {"hash":"\(hashC)","name":"Added Healthy","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":75,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: initialJSON)
    let profile = Self.makeQBittorrentProfile(name: "QBit Consec", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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

    let followUpGate = AsyncGate()
    defer { Task { await followUpGate.open() } }
    await inventory.update(torrentsJSON: tick1JSON, trackersGate: followUpGate)

    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    await followUpGate.waitUntilEntered()
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.hasIncompleteErrorInspection == true)
    #expect(coordinator.visibleRows.map(\.torrentID) == [TorrentID(hashB)])

    // Second lightweight tick arrives while followUpGate is still held.
    await inventory.update(torrentsJSON: tick2JSON, trackersGate: followUpGate)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.visibleRows.map(\.torrentID) == [TorrentID(hashB)])
    #expect(coordinator.visibleRows.first?.rateUpload == 400)
    #expect(coordinator.filterCounts[.errors] == 1)
    #expect(coordinator.hasIncompleteErrorInspection == true)

    await followUpGate.open()
    for _ in 0..<500
    where coordinator.isInspectingErrors || coordinator.hasIncompleteErrorInspection {
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.hasIncompleteErrorInspection == false)
  }

  @MainActor
  @Test("Torrent recovering from missingFiles to uploading leaves Errors on lightweight tick")
  func recoveredLocalDaemonErrorLeavesErrorsOnLightweightTick() async {
    let hashA = "9090909090909090909090909090909090909090"
    let initialJSON = """
      [
        {"hash":"\(hashA)","name":"Missing Files","state":"missingFiles","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":0,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let recoveredJSON = """
      [
        {"hash":"\(hashA)","name":"Missing Files","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":320,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: initialJSON)
    await inventory.update(torrentsJSON: initialJSON, trackerBody: Self.healthyTrackersJSON)
    let profile = Self.makeQBittorrentProfile(name: "QBit LocalErr", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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

    await inventory.update(torrentsJSON: recoveredJSON, trackerBody: Self.healthyTrackersJSON)
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    for _ in 0..<200 where !coordinator.visibleRows.isEmpty {
      await Task.yield()
    }
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.visibleRows.isEmpty)
    #expect(coordinator.filterCounts[.errors] == 0)
    #expect(coordinator.serverStates.first?.errorTorrentCount == 0)
    #expect(coordinator.hasIncompleteErrorInspection == false)
  }

  @MainActor
  @Test("Omitted tracker metadata preserves error without triggering tracker probe loop")
  func omittedTrackerMetadataPreservesErrorWithoutReprobe() async {
    let hashA = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
    let infoJSON = """
      [
        {"hash":"\(hashA)","name":"Stopped Failing","state":"stoppedUP","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":0,"tracker":"","trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: infoJSON)
    let profile = Self.makeQBittorrentProfile(name: "QBit Omitted", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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
    let probesBefore = transport.trackerRequestCount()

    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.visibleRows.map(\.torrentID) == [TorrentID(hashA)])
    #expect(coordinator.filterCounts[.errors] == 1)
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(transport.trackerRequestCount() == probesBefore)
  }

  @MainActor
  @Test("Removing the final torrent clears incomplete tracker inspection banner")
  func removingFinalTorrentClearsIncompleteCoverage() async {
    let hashA = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2"
    let initialJSON = """
      [
        {"hash":"\(hashA)","name":"Only Torrent","state":"uploading","progress":1.0,\
      "size":2048,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2}
      ]
      """
    let inventory = InventoryBox(torrentsJSON: initialJSON)
    await inventory.update(
      torrentsJSON: initialJSON,
      trackerStatusCode: 500,
      trackerBody: "Server Error"
    )
    let profile = Self.makeQBittorrentProfile(name: "QBit Empty", port: 8081)
    let transport = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: inventory))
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
    for _ in 0..<200
    where coordinator.isInspectingErrors || !coordinator.hasIncompleteErrorInspection {
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.hasIncompleteErrorInspection == true)

    await inventory.update(torrentsJSON: "[]")
    _ = await monitor.pollProfileUpdateOnce(profile, forceSessionFetch: false)
    for _ in 0..<200 where coordinator.hasIncompleteErrorInspection {
      await Task.yield()
    }
    await coordinator.waitForPendingProjectionForTesting()

    #expect(coordinator.visibleRows.isEmpty)
    #expect(coordinator.filterCounts[.all] == 0)
    #expect(coordinator.filterCounts[.errors] == 0)
    #expect(coordinator.hasIncompleteErrorInspection == false)
  }

  @MainActor
  @Test("Offline qBittorrent server on Errors does not spin error inspection retries")
  func offlineServerOnErrorsDoesNotLoopInspection() async {
    let profile = Self.makeQBittorrentProfile(name: "QBit Offline", port: 8081)
    let stateBox = ModeBox()
    let transport = RecordingQBitTransport { request in
      let path = request.url?.path ?? ""
      let snapshot = await stateBox.snapshot()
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
      if snapshot.offline {
        return (Self.jsonData("Offline"), Self.makeHTTPResponse(for: request, statusCode: 503))
      }
      if path.hasSuffix("/transfer/info") {
        let json = """
          {"dl_info_speed":0,"up_info_speed":100,"dl_info_data":0,\
          "up_info_data":200,"connection_status":"connected"}
          """
        return (Self.jsonData(json), Self.makeHTTPResponse(for: request))
      }
      if path.hasSuffix("/torrents/info") {
        return (Self.jsonData("[]"), Self.makeHTTPResponse(for: request))
      }
      return (Data("{}".utf8), Self.makeHTTPResponse(for: request))
    }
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

    await stateBox.set(offline: true, unsafe: false)
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()

    coordinator.setFilter(.errors)
    for _ in 0..<50 where coordinator.isInspectingErrors {
      try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(coordinator.isInspectingErrors == false)
    #expect(coordinator.serverStates.first?.isConnected == false)
    #expect(transport.trackerRequestCount() == 0)
  }

  @MainActor
  @Test("Second server queued during inspection is rescheduled after first completes")
  func secondServerQueuedDuringInspectionIsRescheduled() async {
    let hashA = "c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3"
    let hashB = "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4"
    let hashBNew = "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5"
    let initialA = """
      [{"hash":"\(hashA)","name":"Alpha","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2}]
      """
    let initialB = """
      [{"hash":"\(hashB)","name":"Beta","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":100,"tracker":"https://primary.example/announce",\
      "trackers_count":2}]
      """
    let updatedB = """
      [{"hash":"\(hashB)","name":"Beta","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":150,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
       {"hash":"\(hashBNew)","name":"Beta New","state":"error","progress":0.5,\
      "size":2048,"dlspeed":0,"upspeed":0,"tracker":"https://primary.example/announce",\
      "trackers_count":2}]
      """
    let invA = InventoryBox(torrentsJSON: initialA)
    let invB = InventoryBox(torrentsJSON: initialB)
    let profileA = Self.makeQBittorrentProfile(name: "QBit A", port: 8081)
    let profileB = Self.makeQBittorrentProfile(name: "QBit B", port: 8082)
    let transportA = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: invA))
    let transportB = RecordingQBitTransport(
      handler: Self.makeDynamicInventoryHandler(inventory: invB))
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
    await coordinator.refreshAll(forceSessionFetch: true)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.visibleRows.count == 2)

    let gateA = AsyncGate()
    defer { Task { await gateA.open() } }
    let hashANew = "f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6"
    let updatedA = """
      [{"hash":"\(hashA)","name":"Alpha","state":"uploading","progress":1.0,\
      "size":1024,"dlspeed":0,"upspeed":120,"tracker":"https://primary.example/announce",\
      "trackers_count":2},
       {"hash":"\(hashANew)","name":"Alpha New","state":"error","progress":0.2,\
      "size":1024,"dlspeed":0,"upspeed":0,"tracker":"https://primary.example/announce",\
      "trackers_count":2}]
      """
    await invA.update(torrentsJSON: updatedA, trackersGate: gateA)
    _ = await monitor.pollProfileUpdateOnce(profileA, forceSessionFetch: false)
    await gateA.waitUntilEntered()

    // While A is inspecting, B receives a new torrent needing inspection.
    await invB.update(torrentsJSON: updatedB)
    _ = await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: false)
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.hasIncompleteErrorInspection == true)

    await gateA.open()
    for _ in 0..<500
    where coordinator.isInspectingErrors || coordinator.hasIncompleteErrorInspection {
      try? await Task.sleep(for: .milliseconds(10))
    }
    await coordinator.waitForPendingProjectionForTesting()
    #expect(coordinator.hasIncompleteErrorInspection == false)
    #expect(coordinator.visibleRows.count == 4)
  }
}
