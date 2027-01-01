import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #580 — qBittorrent Errors filter tracker checks")
struct Issue580QBittorrentErrorsFilterTests {
  private final class RecordingQBitTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    private var queries: [String] = []
    private var activeTrackerRequests = 0
    private var peakTrackerRequests = 0
    private let handler: @Sendable (URLRequest, [String]) async throws -> (Data, HTTPURLResponse)

    init(
      handler: @escaping @Sendable (URLRequest, [String]) async throws -> (Data, HTTPURLResponse)
    ) {
      self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      let isTrackerRequest = url.path.hasSuffix("/torrents/trackers")
      let snapshot: [String] = lock.withLock {
        paths.append(url.path)
        queries.append(url.query ?? "")
        if isTrackerRequest {
          activeTrackerRequests += 1
          peakTrackerRequests = max(peakTrackerRequests, activeTrackerRequests)
        }
        return paths
      }
      defer {
        if isTrackerRequest {
          lock.withLock {
            activeTrackerRequests -= 1
          }
        }
      }
      return try await handler(request, snapshot)
    }

    func recordedPaths() -> [String] {
      lock.withLock { paths }
    }

    func recordedFullSyncCount() -> Int {
      lock.withLock {
        zip(paths, queries).filter { path, query in
          path.hasSuffix("/sync/maindata") && query.contains("rid=0")
        }.count
      }
    }

    func recordedTrackerRequestCount() -> Int {
      lock.withLock {
        paths.filter { $0.hasSuffix("/torrents/trackers") }.count
      }
    }

    func maxConcurrentTrackerRequests() -> Int {
      lock.withLock { peakTrackerRequests }
    }
  }

  private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
      entered = true
      let pendingEnter = enterWaiters
      enterWaiters.removeAll()
      for waiter in pendingEnter {
        waiter.resume()
      }
      guard !opened else { return }
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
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
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }
  }

  private actor TrackerProbeState {
    var mode: Mode

    enum Mode: Sendable {
      case failingPrimary
      case healthy
      case timeout
      case incomplete
    }

    init(mode: Mode) {
      self.mode = mode
    }

    func setMode(_ newMode: Mode) {
      mode = newMode
    }

    func currentMode() -> Mode {
      mode
    }
  }

  private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ initial: Int = 0) {
      self.value = initial
    }

    func next() -> Int {
      lock.withLock {
        let current = value
        value += 1
        return current
      }
    }
  }

  private static func makeQBitProfile() -> ServerProfile {
    ServerProfile(
      name: "qBitTest",
      host: "198.51.100.10",
      port: 8080,
      rpcPath: "/",
      username: "",
      password: "",
      engine: .qbittorrent
    )
  }

  private static func makeJSONResponse(url: URL, json: String) throws -> (Data, HTTPURLResponse) {
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    )
    return (Data(json.utf8), response)
  }

  private static func makeMainDataJSON(hash: String, rid: Int, fullUpdate: Bool) -> String {
    if fullUpdate {
      return """
        {"rid":\(rid),"full_update":true,"torrents":{"\(hash)":{"state":"uploading",
         "tracker":"https://primary.test/announce","trackers_count":2}}}
        """
    }
    return #"{"rid":\#(rid)}"#
  }

  private static func waitUntil(
    description: String,
    timeout: Duration = .seconds(30),
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while await !condition() {
      guard clock.now < deadline else {
        Issue.record("Timed out waiting for: \(description)")
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  @Test("Entering Errors after All sync checks secondary trackers and never shows empty early")
  @MainActor
  func enteringErrorsAfterAllSyncChecksSecondaryTrackerOnInactiveScene() async throws {
    let hash = String(repeating: "a", count: 40)
    let state = TrackerProbeState(mode: .failingPrimary)
    let ridCounter = LockedCounter(1)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let rid = ridCounter.next()
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: rid, fullUpdate: isFull)
        )
      }
      #expect(url.path.hasSuffix("/torrents/trackers"))
      let mode = await state.currentMode()
      switch mode {
      case .failingPrimary:
        return try Self.makeJSONResponse(
          url: url,
          json: """
            [{"url":"https://primary.test/announce","status":2,"tier":0},
             {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Denied"}]
            """
        )
      case .healthy:
        return try Self.makeJSONResponse(
          url: url,
          json: """
            [{"url":"https://primary.test/announce","status":2,"tier":0},
             {"url":"https://secondary.test/announce","status":2,"tier":1}]
            """
        )
      case .timeout:
        throw URLError(.timedOut)
      case .incomplete:
        return try Self.makeJSONResponse(
          url: url,
          json: #"[{"url":"https://primary.test/announce","status":2,"tier":0}]"#
        )
      }
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())

    // Initial All sync: one uploading torrent with healthy primary and trackers_count: 2.
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 0)

    // Entering Errors must not report a definitive empty result before checking trackers.
    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)
    #expect(browser.viewState != .noResults(totalCount: 1))

    // A regular incremental poll upgrades to a full sync with tracker inspection.
    await browser.performFetch()
    #expect(!browser.freshnessState.isStale)
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 1)
    #expect(transport.recordedFullSyncCount() == 2)
  }

  @Test("Failed probe when entering Errors shows stale failure instead of empty and recovers")
  @MainActor
  func enteringErrorsWithFailedProbesReportsFailureAndRecovers() async throws {
    let hash = String(repeating: "b", count: 40)
    let state = TrackerProbeState(mode: .incomplete)
    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: 1, fullUpdate: isFull)
        )
      }
      #expect(url.path.hasSuffix("/torrents/trackers"))
      switch await state.currentMode() {
      case .incomplete:
        return try Self.makeJSONResponse(
          url: url,
          json: #"[{"url":"https://primary.test/announce","status":2,"tier":0}]"#
        )
      case .timeout:
        throw URLError(.timedOut)
      case .failingPrimary:
        return try Self.makeJSONResponse(
          url: url,
          json: """
            [{"url":"https://primary.test/announce","status":2,"tier":0},
             {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Unregistered"}]
            """
        )
      case .healthy:
        return try Self.makeJSONResponse(
          url: url,
          json: """
            [{"url":"https://primary.test/announce","status":2,"tier":0},
             {"url":"https://secondary.test/announce","status":2,"tier":1}]
            """
        )
      }
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())
    await browser.refreshNow(forceFullSync: true)
    #expect(transport.recordedTrackerRequestCount() == 0)

    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)

    // Incomplete tracker response must fail closed instead of reporting noResults.
    await browser.performFetch()
    #expect(browser.freshnessState.isStale)
    if case .failed = browser.viewState {
      // Expected failure state.
    } else {
      Issue.record("Expected .failed state on incomplete tracker probe, got \(browser.viewState)")
    }
    #expect(browser.visibleRows.isEmpty)

    // Transport timeout also keeps the browser out of .noResults.
    await state.setMode(.timeout)
    await browser.performFetch()
    #expect(browser.freshnessState.isStale)
    if case .failed = browser.viewState {
      // Expected failure state.
    } else {
      Issue.record("Expected .failed state on timed-out tracker probe, got \(browser.viewState)")
    }

    // Subsequent poll retries with inspectAllErrors and surfaces the secondary failure.
    await state.setMode(.failingPrimary)
    await browser.performFetch()
    #expect(!browser.freshnessState.isStale)
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 3)
  }

  @Test("Active scene automatically inspects secondary trackers when entering Errors and coalesces")
  @MainActor
  func activeSceneAutoInspectsAndCoalescesWithRefreshNow() async throws {
    let hash = String(repeating: "c", count: 40)
    let probeGate = AsyncGate()
    let sleepGate = AsyncGate()

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: 1, fullUpdate: isFull)
        )
      }
      #expect(url.path.hasSuffix("/torrents/trackers"))
      await probeGate.enterAndWait()
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Error"}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .active,
      sleepOperation: { _ in
        await sleepGate.enterAndWait()
        try Task.checkCancellation()
      }
    )
    defer { browser.stopPolling() }

    browser.configureServer(Self.makeQBitProfile())
    try await Self.waitUntil(description: "initial All sync") {
      browser.viewState == .populated && browser.visibleRows.count == 1
    }
    #expect(transport.recordedFullSyncCount() == 1)
    #expect(transport.recordedTrackerRequestCount() == 0)

    // Tapping Errors schedules an automatic check and coalesces a concurrent forceFullSync call.
    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)
    #expect(browser.isAwaitingErrorInspectionRefresh)

    let coalescedRefresh = Task { @MainActor in
      await browser.refreshNow(forceFullSync: true, coalescePendingErrorInspection: true)
    }

    await probeGate.waitUntilEntered()
    #expect(browser.viewState == .loading)
    await probeGate.open()
    await coalescedRefresh.value

    try await Self.waitUntil(description: "error inspection settled") {
      !browser.isAwaitingErrorInspectionRefresh
    }
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedFullSyncCount() == 2)
    #expect(transport.recordedTrackerRequestCount() == 1)
  }

  @Test("Re-entering Errors refreshes warm healthy secondary tracker cache")
  @MainActor
  func reenteringErrorsRefreshesWarmHealthyTracker() async throws {
    let hash = String(repeating: "d", count: 40)
    let state = TrackerProbeState(mode: .healthy)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: 1, fullUpdate: isFull)
        )
      }
      #expect(url.path.hasSuffix("/torrents/trackers"))
      let status = await state.currentMode() == .healthy ? 2 : 4
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":\(status),"tier":1}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())
    await browser.refreshNow(forceFullSync: true)

    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)
    await browser.performFetch()
    #expect(browser.viewState == .noResults(totalCount: 1))
    #expect(transport.recordedTrackerRequestCount() == 1)

    // Switch back to All, fail the secondary tracker, and re-enter Errors while cache is warm.
    browser.setFilter(.all)
    #expect(browser.viewState == .populated)
    await state.setMode(.failingPrimary)

    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)
    await browser.performFetch()
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 2)
  }

  @Test("Leaving Errors cancels pending inspection and restores All list immediately")
  @MainActor
  func leavingErrorsAndClearFiltersCancelInspection() async throws {
    let hash = String(repeating: "e", count: 40)
    let probeGate = AsyncGate()
    let sleepGate = AsyncGate()

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: 1, fullUpdate: isFull)
        )
      }
      await probeGate.enterAndWait()
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .active,
      sleepOperation: { _ in
        await sleepGate.enterAndWait()
        try Task.checkCancellation()
      }
    )
    defer { browser.stopPolling() }

    browser.configureServer(Self.makeQBitProfile())
    try await Self.waitUntil(description: "initial All sync") {
      browser.viewState == .populated
    }

    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)
    #expect(browser.isAwaitingErrorInspectionRefresh)
    await probeGate.waitUntilEntered()

    browser.clearFiltersAndSearch()
    #expect(browser.activeFilter == .all)
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(!browser.isAwaitingErrorInspectionRefresh)

    await probeGate.open()
  }

  @Test("In-flight non-error full sync does not clear pending Errors tracker inspection")
  @MainActor
  func inFlightNonErrorFullSyncDoesNotClearPendingInspection() async throws {
    let hash = String(repeating: "f", count: 40)
    let fullSyncGate = AsyncGate()
    let callCounter = LockedCounter(1)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let callIndex = callCounter.next()
        if callIndex == 2 {
          await fullSyncGate.enterAndWait()
        }
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: callIndex, fullUpdate: true)
        )
      }
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.viewState == .populated)

    // Start a full sync while still on All.
    let nonErrorSync = Task { @MainActor in
      await browser.refreshNow(forceFullSync: true)
    }
    await fullSyncGate.waitUntilEntered()

    // Switch to Errors before the non-error full sync returns.
    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)

    await fullSyncGate.open()
    await nonErrorSync.value

    // The non-error sync must not report a definitive empty result.
    #expect(browser.viewState == .loading)
    #expect(transport.recordedTrackerRequestCount() == 0)

    // The subsequent fetch runs with inspectAllErrors and surfaces the secondary error.
    await browser.performFetch()
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 1)
  }

  @Test("Entering Errors probes all multi-tracker tasks with bounded concurrency")
  @MainActor
  func enteringErrorsBoundsConcurrentTrackerProbes() async throws {
    let hashes = (0..<12).map { index in
      let hex = String(format: "%02x", index)
      return String(repeating: hex, count: 20)
    }
    let itemsJSON = hashes.map { hash in
      """
      "\(hash)":{"state":"uploading","tracker":"https://primary.test/announce","trackers_count":2}
      """
    }.joined(separator: ",")

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let json =
          url.query?.contains("rid=0") == true
          ? #"{"rid":1,"full_update":true,"torrents":{\#(itemsJSON)}}"#
          : #"{"rid":2}"#
        return try Self.makeJSONResponse(url: url, json: json)
      }
      try await Task.sleep(for: .milliseconds(15))
      let isLast = url.query?.contains(hashes[11]) == true
      let status = isLast ? 4 : 2
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":\(status),"tier":1}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.visibleRows.count == 12)
    #expect(transport.recordedTrackerRequestCount() == 0)

    browser.setFilter(.errors)
    #expect(browser.viewState == .loading)

    await browser.performFetch()
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 12)
    #expect(
      transport.maxConcurrentTrackerRequests() <= QBittorrentBackend.maxConcurrentFileListRequests
    )
  }

  @Test("Transmission skips automatic Errors reload and filters cached rows immediately")
  @MainActor
  func transmissionFiltersCachedErrorsWithoutLoading() async throws {
    let profile = ServerProfile(
      name: "Tx", host: "198.51.100.20", port: 9091, engine: .transmission)
    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      let json = """
        {"result":"success","arguments":{"torrents":[
          {"id":1,"hashString":"\(String(repeating: "1", count: 40))",
           "name":"TxTask","status":6,"totalSize":100,"sizeWhenDone":100,
           "percentDone":1.0,"rateDownload":0,"rateUpload":10,"uploadRatio":1.0,
           "eta":0,"addedDate":1700000000,"error":0,"errorString":""}
        ]}}
        """
      return try Self.makeJSONResponse(url: url, json: json)
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.viewState == .populated)
    let callsBefore = transport.recordedPaths().count

    browser.setFilter(.errors)
    #expect(browser.viewState == .noResults(totalCount: 1))
    #expect(!browser.isAwaitingErrorInspectionRefresh)
    #expect(transport.recordedPaths().count == callsBefore)
  }

  @Test("Switching to Errors during in-flight initial All sync still inspects secondary trackers")
  @MainActor
  func switchingToErrorsDuringInFlightInitialSyncInspectsTrackers() async throws {
    let hash = String(repeating: "1", count: 40)
    let firstSyncGate = AsyncGate()
    let sleepGate = AsyncGate()
    let callCounter = LockedCounter(1)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let index = callCounter.next()
        if index == 1 {
          await firstSyncGate.enterAndWait()
        }
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: index, fullUpdate: true)
        )
      }
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Denied"}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .active,
      sleepOperation: { _ in
        await sleepGate.enterAndWait()
        try Task.checkCancellation()
      }
    )
    defer { browser.stopPolling() }

    browser.configureServer(Self.makeQBitProfile())
    await firstSyncGate.waitUntilEntered()
    #expect(browser.viewState == .loading)

    // Switch to Errors before the initial All full sync returns.
    browser.setFilter(.errors)
    #expect(browser.isAwaitingErrorInspectionRefresh)

    await firstSyncGate.open()
    try await Self.waitUntil(description: "error inspection after initial sync") {
      !browser.isAwaitingErrorInspectionRefresh && browser.viewState == .populated
    }
    #expect(browser.visibleRows.count == 1)
    #expect(transport.recordedTrackerRequestCount() == 1)
  }

  @Test("Cancelling retry after failed Errors probe restores failed view state")
  @MainActor
  func cancellingRetryAfterFailedErrorsProbeRestoresFailedState() async throws {
    let hash = String(repeating: "2", count: 40)
    let state = TrackerProbeState(mode: .timeout)
    let retryGate = AsyncGate()
    let trackerCalls = LockedCounter(1)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: 1, fullUpdate: isFull)
        )
      }
      let index = trackerCalls.next()
      if index == 2 {
        await retryGate.enterAndWait()
        try Task.checkCancellation()
      }
      switch await state.currentMode() {
      case .timeout:
        throw URLError(.timedOut)
      case .failingPrimary:
        return try Self.makeJSONResponse(
          url: url,
          json: """
            [{"url":"https://primary.test/announce","status":2,"tier":0},
             {"url":"https://secondary.test/announce","status":4,"tier":1}]
            """
        )
      case .healthy, .incomplete:
        return try Self.makeJSONResponse(
          url: url,
          json: #"[{"url":"https://primary.test/announce","status":2,"tier":0}]"#
        )
      }
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())
    await browser.refreshNow(forceFullSync: true)

    browser.setFilter(.errors)
    await browser.performFetch()
    guard case .failed = browser.viewState else {
      Issue.record("Expected .failed after initial Errors probe timeout, got \(browser.viewState)")
      return
    }

    let retryTask = Task { @MainActor in
      await browser.retry()
    }
    await retryGate.waitUntilEntered()
    #expect(browser.viewState == .loading)

    retryTask.cancel()
    await retryGate.open()
    await retryTask.value

    if case .failed = browser.viewState {
      // Expected restored failure state with Retry button available.
    } else {
      Issue.record("Expected .failed restored after cancelled retry, got \(browser.viewState)")
    }
  }

  @Test("Failed probe with cached error row shows failure when search matches nothing")
  @MainActor
  func failedProbeWithCachedErrorRowAndEmptySearchShowsFailureNotLoading() async throws {
    let hash = String(repeating: "3", count: 40)
    let state = TrackerProbeState(mode: .failingPrimary)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: 1, fullUpdate: isFull)
        )
      }
      if await state.currentMode() == .timeout {
        throw URLError(.timedOut)
      }
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Denied"}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive
    )
    browser.configureServer(Self.makeQBitProfile())
    await browser.refreshNow(forceFullSync: true)

    // Populate Errors with 1 cached failing row.
    browser.setFilter(.errors)
    await browser.performFetch()
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)

    // Leave and re-enter Errors so needsErrorTrackerInspection is true with a cached error row.
    browser.setFilter(.all)
    await state.setMode(.timeout)
    browser.setFilter(.errors)
    #expect(browser.viewState == .populated)
    #expect(browser.visibleRows.count == 1)

    await browser.performFetch()
    #expect(browser.freshnessState.isStale)
    #expect(browser.viewState == .populated)

    // Filtering out the cached error row must show .failed rather than an endless spinner.
    browser.setSearchQuery("no-such-torrent-xyz")
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.isEmpty)
    if case .failed = browser.viewState {
      // Expected failure state.
    } else {
      Issue.record("Expected .failed on empty search after failed probe, got \(browser.viewState)")
    }
  }

  @Test("Post-mutation refreshNow during Errors inspection runs a fresh follow-up sync")
  @MainActor
  func postMutationRefreshNowDuringErrorInspectionPerformsFollowUpSync() async throws {
    let hash = String(repeating: "4", count: 40)
    let probeGate = AsyncGate()
    let sleepGate = AsyncGate()
    let syncCounter = LockedCounter(1)
    let trackerCounter = LockedCounter(1)

    let transport = RecordingQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let index = syncCounter.next()
        return try Self.makeJSONResponse(
          url: url,
          json: Self.makeMainDataJSON(hash: hash, rid: index, fullUpdate: true)
        )
      }
      if trackerCounter.next() == 1 {
        await probeGate.enterAndWait()
      }
      return try Self.makeJSONResponse(
        url: url,
        json: """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Denied"}]
          """
      )
    }

    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .active,
      sleepOperation: { _ in
        await sleepGate.enterAndWait()
        try Task.checkCancellation()
      }
    )
    defer { browser.stopPolling() }

    browser.configureServer(Self.makeQBitProfile())
    try await Self.waitUntil(description: "initial All sync") {
      browser.viewState == .populated
    }
    #expect(transport.recordedFullSyncCount() == 1)

    // Start automatic Errors inspection (reads pre-mutation snapshot #2, then waits on probeGate).
    browser.setFilter(.errors)
    await probeGate.waitUntilEntered()
    #expect(transport.recordedFullSyncCount() == 2)

    // Default refreshNow(forceFullSync: true) must NOT coalesce and must issue sync #3.
    let postMutationRefresh = Task { @MainActor in
      await browser.refreshNow(forceFullSync: true)
    }
    try await Self.waitUntil(description: "follow-up post-mutation sync") {
      transport.recordedFullSyncCount() >= 3
    }
    await probeGate.open()
    await postMutationRefresh.value

    try await Self.waitUntil(description: "all refreshes settled") {
      !browser.isAwaitingErrorInspectionRefresh && browser.viewState == .populated
    }
    #expect(transport.recordedFullSyncCount() == 3)
  }
}
