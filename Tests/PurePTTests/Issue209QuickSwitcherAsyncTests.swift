import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #209 Quick Switcher async coordination")
struct Issue209QuickSwitcherAsyncTests {
  private static func makeTorrent(
    id: String,
    name: String,
    hasError: Bool = false
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      name: name,
      status: hasError ? .stopped : .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: hasError ? 0 : 100,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: hasError ? 2 : 0,
      errorString: hasError ? "Tracker error" : "",
      downloadDir: "/downloads",
      addedDate: 0
    )
  }

  private static func makeResult(
    torrentID: String,
    name: String,
    profileID: UUID
  ) -> QuickSwitcherSearchResult {
    let summary = FleetTorrentSummary(
      id: TorrentID(torrentID),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      rateDownload: 0,
      rateUpload: 10,
      hasError: false
    )
    let match = FleetSearchMatch(
      profileID: profileID,
      profileName: "Local",
      torrent: summary,
      matchedField: .name,
      score: 600
    )
    return QuickSwitcherSearchResult(
      entries: [.torrent(match)],
      aggregate: .empty,
      builtActiveSummaries: nil
    )
  }

  @MainActor
  @Test("Older search completing last does not overwrite newer published result")
  func olderSearchCompletingLastIsIgnored() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-stale-race")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let coordinator = QuickSwitcherSearchCoordinator()
    let input = state.makeFleetSearchInput()

    let oldKey = QuickSwitcherRequestKey(
      query: "old",
      serverFilterID: nil,
      errorsOnly: false,
      revision: 1
    )
    let newKey = QuickSwitcherRequestKey(
      query: "new",
      serverFilterID: nil,
      errorsOnly: false,
      revision: 1
    )

    let oldStarted = AsyncStream<Void>.makeStream()
    let newFinished = AsyncStream<Void>.makeStream()
    let releaseOld = AsyncStream<Void>.makeStream()

    let oldTask = Task { @MainActor in
      await coordinator.performSearch(
        key: oldKey,
        makeInput: { input },
        debounceNanoseconds: 0,
        runner: { _, _ in
          oldStarted.continuation.yield()
          oldStarted.continuation.finish()
          for await _ in releaseOld.stream { break }
          return Self.makeResult(torrentID: "old-id", name: "Old Result", profileID: profile.id)
        }
      )
    }

    // Wait until the older search has entered its runner.
    for await _ in oldStarted.stream { break }

    let newTask = Task { @MainActor in
      await coordinator.performSearch(
        key: newKey,
        makeInput: { input },
        debounceNanoseconds: 0,
        runner: { _, _ in
          defer {
            newFinished.continuation.yield()
            newFinished.continuation.finish()
          }
          return Self.makeResult(torrentID: "new-id", name: "New Result", profileID: profile.id)
        }
      )
    }

    // Wait for the newer search to finish and publish first.
    for await _ in newFinished.stream { break }
    await newTask.value

    #expect(coordinator.publishedKey == newKey)
    #expect(coordinator.canActivate(for: newKey))
    #expect(!coordinator.canActivate(for: oldKey))
    #expect(coordinator.entries.count == 1)
    #expect(coordinator.entries.first?.id.contains("new-id") == true)

    // Now let the older search complete LAST.
    releaseOld.continuation.yield()
    releaseOld.continuation.finish()
    await oldTask.value

    // The newer result must still be the only published result.
    #expect(coordinator.publishedKey == newKey)
    #expect(coordinator.canActivate(for: newKey))
    #expect(coordinator.entries.count == 1)
    #expect(coordinator.entries.first?.id.contains("new-id") == true)
  }

  @MainActor
  @Test("canActivate rejects superseded results across query, scope, error filter, and revision")
  func canActivateRejectsSupersededKeys() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-superseded-return")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let otherProfileID = UUID()
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let coordinator = QuickSwitcherSearchCoordinator()
    let input = state.makeFleetSearchInput()

    let baseKey = QuickSwitcherRequestKey(
      query: "release",
      serverFilterID: nil,
      errorsOnly: false,
      revision: 10
    )

    // Before anything publishes, Return must not activate.
    #expect(!coordinator.canActivate(for: baseKey))

    await coordinator.performSearch(
      key: baseKey,
      makeInput: { input },
      debounceNanoseconds: 0,
      runner: { _, _ in
        Self.makeResult(torrentID: "t1", name: "Release 1", profileID: profile.id)
      }
    )

    #expect(coordinator.canActivate(for: baseKey))

    // Changing any part of the key must block Return until the new search publishes.
    #expect(
      !coordinator.canActivate(
        for: QuickSwitcherRequestKey(
          query: "release 2",
          serverFilterID: nil,
          errorsOnly: false,
          revision: 10
        )
      )
    )
    #expect(
      !coordinator.canActivate(
        for: QuickSwitcherRequestKey(
          query: "release",
          serverFilterID: otherProfileID,
          errorsOnly: false,
          revision: 10
        )
      )
    )
    #expect(
      !coordinator.canActivate(
        for: QuickSwitcherRequestKey(
          query: "release",
          serverFilterID: nil,
          errorsOnly: true,
          revision: 10
        )
      )
    )
    #expect(
      !coordinator.canActivate(
        for: QuickSwitcherRequestKey(
          query: "release",
          serverFilterID: nil,
          errorsOnly: false,
          revision: 11
        )
      )
    )
  }

  @MainActor
  @Test("computeResult builds active summaries off main actor and skips them for other servers")
  func computeResultAndServerFilterInput() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-off-main-build")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let primary = ServerProfile.defaultLocal
    let secondary = ServerProfile(name: "Secondary", host: "10.0.0.2", port: 9091)
    let state = AppState(
      profiles: [primary, secondary],
      selectedProfileID: primary.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.torrents = [
      Self.makeTorrent(id: "h1", name: "Ubuntu 24.04"),
      Self.makeTorrent(id: "h2", name: "Broken ISO", hasError: true),
    ]

    // Unfiltered input captures activeTorrents for off-main-actor summary building.
    let unfilteredInput = state.makeFleetSearchInput(serverFilterID: nil)
    #expect(unfilteredInput.activeTorrents?.count == 2)
    #expect(unfilteredInput.activeSummaries == nil)

    // Filtering to another server skips capturing activeTorrents entirely.
    let otherServerInput = state.makeFleetSearchInput(serverFilterID: secondary.id)
    #expect(otherServerInput.activeTorrents == nil)
    #expect(otherServerInput.activeSummaries?.isEmpty == true)

    let key = QuickSwitcherRequestKey(
      query: "",
      serverFilterID: nil,
      errorsOnly: false,
      revision: unfilteredInput.revision
    )
    var cachedRevision: UInt64?
    var cachedProfileID: UUID?
    let coordinator = QuickSwitcherSearchCoordinator()
    await coordinator.performSearch(
      key: key,
      makeInput: { unfilteredInput },
      debounceNanoseconds: 0,
      onBuiltActiveSummaries: { summaries, revision, summariesGeneration, profileID in
        state.cacheActiveFleetSummariesIfCurrent(
          summaries,
          revision: revision,
          summariesGeneration: summariesGeneration,
          profileID: profileID
        )
        cachedRevision = revision
        cachedProfileID = profileID
      }
    )

    #expect(coordinator.requestCount == 1)
    #expect(coordinator.publishedKey == key)
    #expect(cachedRevision == unfilteredInput.revision)
    #expect(cachedProfileID == primary.id)
    // Error torrent should rank before healthy torrent.
    let torrentEntries = coordinator.entries.compactMap { entry -> FleetSearchMatch? in
      if case .torrent(let match) = entry { return match }
      return nil
    }
    #expect(torrentEntries.map(\.torrent.id.rawValue) == ["h2", "h1"])
    // Subsequent input reuses the cached summaries without re-capturing raw torrents.
    let secondInput = state.makeFleetSearchInput(serverFilterID: nil)
    #expect(secondInput.activeTorrents == nil)
    #expect(secondInput.activeSummaries?.count == 2)
  }

  @MainActor
  @Test("cacheActiveFleetSummariesIfCurrent rejects stale generation, revision, and profile")
  func cacheRejectsStaleGenerationRevisionAndProfile() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-stale-cache")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue209SpeedDeltaMockTransport()
    transport.setUploadSpeed(100_000)
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let secondaryProfile = ServerProfile(name: "Secondary", host: "10.0.0.2", port: 9091)
    let primaryProfileID = state.selectedProfileID

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let inputBefore = state.makeFleetSearchInput()
    let staleSummary = [FleetTorrentSummary(torrent: Self.makeTorrent(id: "stale", name: "Stale"))]

    // Speed-only delta update: clears cache & increments summariesGeneration, NOT revision.
    transport.setUploadSpeed(900_000)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)

    let inputAfterSpeedDelta = state.makeFleetSearchInput()
    #expect(inputAfterSpeedDelta.revision == inputBefore.revision)
    #expect(inputAfterSpeedDelta.summariesGeneration != inputBefore.summariesGeneration)

    // Stale generation must be rejected even though revision and profile match.
    state.cacheActiveFleetSummariesIfCurrent(
      staleSummary,
      revision: inputBefore.revision,
      summariesGeneration: inputBefore.summariesGeneration,
      profileID: primaryProfileID
    )
    #expect(state.makeFleetSearchInput().activeSummaries == nil)

    // Stale revision must be rejected.
    state.cacheActiveFleetSummariesIfCurrent(
      staleSummary,
      revision: inputAfterSpeedDelta.revision &+ 1,
      summariesGeneration: inputAfterSpeedDelta.summariesGeneration,
      profileID: primaryProfileID
    )
    #expect(state.makeFleetSearchInput().activeSummaries == nil)

    // Wrong profile ID must be rejected.
    state.cacheActiveFleetSummariesIfCurrent(
      staleSummary,
      revision: inputAfterSpeedDelta.revision,
      summariesGeneration: inputAfterSpeedDelta.summariesGeneration,
      profileID: secondaryProfile.id
    )
    #expect(state.makeFleetSearchInput().activeSummaries == nil)

    // Matching revision, generation, and profile caches cleanly.
    state.cacheActiveFleetSummariesIfCurrent(
      staleSummary,
      revision: inputAfterSpeedDelta.revision,
      summariesGeneration: inputAfterSpeedDelta.summariesGeneration,
      profileID: primaryProfileID
    )
    #expect(
      state.makeFleetSearchInput().activeSummaries?.map { $0.id.rawValue } == ["stale"]
    )
  }

  @MainActor
  @Test("Activity changes invalidate in-flight rankings without refreshing Fleet Overview")
  func activityChangesInvalidateRanking() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-activity")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let transport = Issue209SpeedDeltaMockTransport()
    let state = AppState(
      transport: transport, userDefaults: defaults, autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let overviewRevision = state.fleetSearchRevision
    let coordinator = QuickSwitcherSearchCoordinator()
    func currentKey() -> QuickSwitcherRequestKey {
      .current(in: state, query: "linux", serverFilterID: nil, errorsOnly: false)
    }

    for speed: Int64 in [0, 500_000] {
      let key = currentKey()
      let input = state.makeFleetSearchInput()
      await coordinator.performSearch(
        key: key, makeInput: { input }, debounceNanoseconds: 0,
        isCurrent: { currentKey() == key },
        runner: { key, input in
          transport.setUploadSpeed(speed)
          await state.refresh(forceSessionFetch: false, forceFullSync: false)
          return QuickSwitcherSearchCoordinator.computeResult(key: key, input: input)
        }
      )
      #expect(state.fleetSearchRevision == overviewRevision)
      #expect(currentKey() != key)
      #expect(coordinator.publishedKey == nil)
      #expect(!coordinator.canActivate(for: currentKey()))
      // Warm the cache before capturing the next search.
      let hits = state.searchFleet(query: "linux")
      #expect(hits.first?.torrent.isActive == (speed > 0))
    }
    let activeKey = currentKey()
    transport.setUploadSpeed(900_000)
    await state.refresh(forceSessionFetch: false, forceFullSync: false)
    #expect(currentKey() == activeKey)
  }

  @MainActor
  @Test("A superseded row cannot activate while the replacement scope is loading")
  func staleRowActivation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-row-activation")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = ServerProfile.defaultLocal
    let other = ServerProfile(name: "Secondary", host: "10.0.0.2", port: 9091)
    let state = AppState(
      profiles: [profile, other], selectedProfileID: profile.id, userDefaults: defaults,
      autoStartPolling: false
    )
    let coordinator = QuickSwitcherSearchCoordinator()
    let initial = QuickSwitcherRequestKey(
      query: "", serverFilterID: nil, errorsOnly: false, revision: state.fleetSearchRevision
    )
    let scoped = QuickSwitcherRequestKey(
      query: "", serverFilterID: other.id, errorsOnly: false, revision: state.fleetSearchRevision
    )
    await coordinator.performSearch(key: initial, makeInput: { state.makeFleetSearchInput() })
    let priorRow = try #require(coordinator.entries.first)
    #expect(coordinator.canActivate(for: initial))
    await coordinator.performSearch(
      key: scoped, makeInput: { state.makeFleetSearchInput(serverFilterID: other.id) },
      runner: { _, _ in
        await MainActor.run {
          #expect(!coordinator.canActivate(for: initial))
          #expect(!coordinator.canActivate(for: scoped))
          #expect(coordinator.entryForActivation(at: 0, for: scoped, expected: priorRow) == nil)
        }
        return Self.makeResult(torrentID: "new", name: "New", profileID: other.id)
      }
    )
    #expect(coordinator.canActivate(for: scoped))
    #expect(coordinator.entryForActivation(at: 0, for: scoped, expected: priorRow) == nil)
    let newRow = try #require(coordinator.entries.first)
    #expect(coordinator.entryForActivation(at: 0, for: scoped, expected: newRow) == newRow)
    #expect(coordinator.entryForActivation(at: 0, for: scoped) == newRow)
  }

  @MainActor
  @Test("Cancelling a text edit during debounce does not bypass debounce on retry")
  func debouncePreservedAcrossMidSleepCancellation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "qs-debounce-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let coordinator = QuickSwitcherSearchCoordinator()
    let input = state.makeFleetSearchInput()

    // Prime lastEvaluatedQuery with an initial empty search.
    let initialKey = QuickSwitcherRequestKey(
      query: "",
      serverFilterID: nil,
      errorsOnly: false,
      revision: 1
    )
    await coordinator.performSearch(
      key: initialKey,
      makeInput: { input },
      debounceNanoseconds: 0,
      runner: { _, _ in
        Self.makeResult(torrentID: "init", name: "Initial", profileID: profile.id)
      }
    )

    // Start a text edit with a long debounce, then cancel it before the sleep finishes.
    let editKey = QuickSwitcherRequestKey(
      query: "re",
      serverFilterID: nil,
      errorsOnly: false,
      revision: 1
    )
    let runnerCalls = CounterBox()
    var inputCaptures = 0
    let cancelledTask = Task { @MainActor in
      await coordinator.performSearch(
        key: editKey,
        makeInput: {
          inputCaptures += 1
          return input
        },
        debounceNanoseconds: 10_000_000_000,
        runner: { _, _ in
          await runnerCalls.increment()
          return Self.makeResult(torrentID: "re", name: "Re", profileID: profile.id)
        }
      )
    }
    defer { cancelledTask.cancel() }
    try await TestAsyncWait.waitUntil(description: "first edit entered debounce") {
      coordinator.requestCount == 2
    }
    cancelledTask.cancel()
    await cancelledTask.value
    #expect(inputCaptures == 0)
    #expect(await runnerCalls.value == 0)

    // Repeating the same text edit with a long debounce and cancelling quickly must still
    // sleep in debounce (not bypass it and invoke the runner immediately).
    let retryTask = Task { @MainActor in
      await coordinator.performSearch(
        key: QuickSwitcherRequestKey(
          query: "re",
          serverFilterID: nil,
          errorsOnly: false,
          revision: 2
        ),
        makeInput: {
          inputCaptures += 1
          return input
        },
        debounceNanoseconds: 10_000_000_000,
        runner: { _, _ in
          await runnerCalls.increment()
          return Self.makeResult(torrentID: "re2", name: "Re2", profileID: profile.id)
        }
      )
    }
    defer { retryTask.cancel() }
    try await TestAsyncWait.waitUntil(description: "retry entered debounce") {
      coordinator.requestCount == 3
    }
    retryTask.cancel()
    await retryTask.value
    #expect(inputCaptures == 0)
    #expect(await runnerCalls.value == 0)
  }
}

private actor CounterBox {
  private(set) var value = 0
  func increment() {
    value += 1
  }
}

private final class Issue209SpeedDeltaMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var uploadSpeed: Int64 = 100_000

  func setUploadSpeed(_ speed: Int64) {
    lock.withLock { uploadSpeed = speed }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let up = lock.withLock { uploadSpeed }

    let responseDict: [String: Any]
    switch method {
    case "session-get":
      responseDict = [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": false,
          "alt-speed-down": 500,
          "alt-speed-up": 200,
          "download-dir": "/downloads",
          "peer-port": 51413,
          "rpc-version": 17,
        ],
      ]
    case "session-stats":
      responseDict = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 1,
          "pausedTorrentCount": 0,
          "torrentCount": 1,
          "downloadSpeed": 0,
          "uploadSpeed": up,
        ],
      ]
    case "torrent-get":
      let torrentObj: [String: Any] = [
        "id": 1,
        "hashString": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "name": "Linux.ISO",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 1_000_000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": up,
        "uploadRatio": 2.0,
        "uploadedEver": 2_000_000,
        "downloadedEver": 1_000_000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 0,
        "labels": [],
      ]
      responseDict = [
        "result": "success",
        "arguments": ["torrents": [torrentObj], "removed": []],
      ]
    default:
      responseDict = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: responseDict)
    let url = request.url ?? URL(fileURLWithPath: "/")
    let response =
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
      ?? URLResponse(
        url: url,
        mimeType: "application/json",
        expectedContentLength: data.count,
        textEncodingName: nil
      )
    return (data, response)
  }
}
