import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #531 Fleet Overview search refresh when returning from All Torrents")
struct Issue531FleetOverviewTabRefreshTests {
  private static func makeTorrent(
    id: String,
    name: String,
    errorString: String = ""
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: -1,
      error: errorString.isEmpty ? 0 : 1,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: 0,
      hashString: id
    )
  }

  @MainActor
  private static func matchedTorrentNames(
    in coordinator: QuickSwitcherSearchCoordinator
  ) -> Set<String> {
    Set(
      coordinator.entries.compactMap { entry in
        if case .torrent(let match) = entry { return match.torrent.name }
        return nil
      }
    )
  }

  @MainActor
  @Test("Task key includes active tab and active state so returning from table restarts search")
  func taskKeyChangesAcrossTabAndActiveTransitions() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i531-task-key")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.isFleetOverviewActive = true
    state.fleetOverviewTab = .overview

    let overviewKey = FleetOverviewSearchTaskKey.current(
      in: state, query: "Release", serverFilterID: nil, errorsOnly: false
    )
    #expect(overviewKey.isSearchEligible)

    state.fleetOverviewTab = .torrents
    let torrentsKey = FleetOverviewSearchTaskKey.current(
      in: state, query: "Release", serverFilterID: nil, errorsOnly: false
    )
    #expect(!torrentsKey.isSearchEligible)
    #expect(torrentsKey.request == overviewKey.request)
    #expect(torrentsKey != overviewKey)

    let alpha = Self.makeTorrent(
      id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", name: "Release Alpha")
    state.applyDeltaTorrentsForTesting([alpha], changedTorrents: [alpha], removedIDs: [])

    let torrentsAfterPoll = FleetOverviewSearchTaskKey.current(
      in: state, query: "Release", serverFilterID: nil, errorsOnly: false
    )
    #expect(!torrentsAfterPoll.isSearchEligible)
    #expect(torrentsAfterPoll.request != torrentsKey.request)
    #expect(torrentsAfterPoll != torrentsKey)

    state.fleetOverviewTab = .overview
    let returnedOverviewKey = FleetOverviewSearchTaskKey.current(
      in: state, query: "Release", serverFilterID: nil, errorsOnly: false
    )
    #expect(returnedOverviewKey.isSearchEligible)
    #expect(returnedOverviewKey.request == torrentsAfterPoll.request)
    #expect(returnedOverviewKey != torrentsAfterPoll)

    state.isFleetOverviewActive = false
    let inactiveKey = FleetOverviewSearchTaskKey.current(
      in: state, query: "Release", serverFilterID: nil, errorsOnly: false
    )
    #expect(!inactiveKey.isSearchEligible)
    #expect(inactiveKey.request == returnedOverviewKey.request)
    #expect(inactiveKey != returnedOverviewKey)
  }

  @MainActor
  @Test("Revision change while browsing All Torrents refreshes Overview on return without poll")
  func returningFromTorrentsRefreshesStaleMatches() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i531-tab-refresh")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let alpha = Self.makeTorrent(
      id: "1111111111111111111111111111111111111111",
      name: "Release Alpha"
    )
    let beta = Self.makeTorrent(
      id: "2222222222222222222222222222222222222222",
      name: "Release Beta"
    )
    let gamma = Self.makeTorrent(
      id: "3333333333333333333333333333333333333333",
      name: "Release Gamma"
    )

    state.applyDeltaTorrentsForTesting(
      [alpha, beta], changedTorrents: [alpha, beta], removedIDs: [])
    state.isFleetOverviewActive = true
    state.fleetOverviewTab = .overview

    let coordinator = QuickSwitcherSearchCoordinator()
    let currentKey: () -> FleetOverviewSearchTaskKey = {
      FleetOverviewSearchTaskKey.current(
        in: state, query: "Release", serverFilterID: nil, errorsOnly: false
      )
    }

    // 1. Initial Overview search publishes Alpha and Beta.
    let initialKey = currentKey()
    await FleetOverviewView.performFleetSearchTask(
      taskKey: initialKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(coordinator.publishedKey == initialKey.request)
    #expect(Self.matchedTorrentNames(in: coordinator) == ["Release Alpha", "Release Beta"])
    let requestsAfterInitial = coordinator.requestCount

    // 2. Switch to All Torrents and receive a poll removing Beta and adding Gamma.
    state.fleetOverviewTab = .torrents
    state.applyDeltaTorrentsForTesting(
      [alpha, gamma],
      changedTorrents: [gamma],
      removedIDs: [beta.id]
    )

    let torrentsKey = currentKey()
    #expect(torrentsKey.request != initialKey.request)
    #expect(torrentsKey != initialKey)

    // Task running while browsing the table exits immediately without querying.
    await FleetOverviewView.performFleetSearchTask(
      taskKey: torrentsKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(coordinator.requestCount == requestsAfterInitial)
    #expect(coordinator.publishedKey == initialKey.request)
    #expect(Self.matchedTorrentNames(in: coordinator) == ["Release Alpha", "Release Beta"])

    // 3. Return to Overview with no further poll; key differs from torrentsKey and refreshes.
    state.fleetOverviewTab = .overview
    let returnedKey = currentKey()
    #expect(returnedKey.request == torrentsKey.request)
    #expect(returnedKey != torrentsKey)

    await FleetOverviewView.performFleetSearchTask(
      taskKey: returnedKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(coordinator.requestCount == requestsAfterInitial + 1)
    #expect(coordinator.publishedKey == returnedKey.request)
    #expect(Self.matchedTorrentNames(in: coordinator) == ["Release Alpha", "Release Gamma"])
  }

  @MainActor
  @Test("In-flight Overview search rejected on tab switch; newer revision publishes on return")
  func inFlightSearchCancelledOnTabSwitchAndRefreshedOnReturn() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i531-inflight")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let alpha = Self.makeTorrent(
      id: "4444444444444444444444444444444444444444",
      name: "Release Alpha"
    )
    let gamma = Self.makeTorrent(
      id: "5555555555555555555555555555555555555555",
      name: "Release Gamma"
    )
    state.applyDeltaTorrentsForTesting([alpha], changedTorrents: [alpha], removedIDs: [])
    state.isFleetOverviewActive = true
    state.fleetOverviewTab = .overview

    let coordinator = QuickSwitcherSearchCoordinator()
    let currentKey: () -> FleetOverviewSearchTaskKey = {
      FleetOverviewSearchTaskKey.current(
        in: state, query: "Release", serverFilterID: nil, errorsOnly: false
      )
    }

    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let staleKey = currentKey()

    let inFlightTask = Task { @MainActor in
      await FleetOverviewView.performFleetSearchTask(
        taskKey: staleKey,
        coordinator: coordinator,
        appState: state,
        debounceNanoseconds: 0,
        currentTaskKey: currentKey,
        runner: { key, input in
          entered.continuation.yield()
          entered.continuation.finish()
          for await _ in release.stream { break }
          return FleetOverviewView.computeTorrentMatches(key: key, input: input)
        }
      )
    }

    for await _ in entered.stream { break }

    // Switch to All Torrents while the Overview search is in flight and update torrents.
    state.fleetOverviewTab = .torrents
    state.applyDeltaTorrentsForTesting(
      [gamma],
      changedTorrents: [gamma],
      removedIDs: [alpha.id]
    )

    // Let the stale task finish; it must not publish because the tab changed.
    release.continuation.yield()
    release.continuation.finish()
    await inFlightTask.value
    #expect(coordinator.publishedKey == nil)
    #expect(coordinator.entries.isEmpty)

    // Return to Overview without another poll and verify Gamma is published.
    state.fleetOverviewTab = .overview
    let returnedKey = currentKey()
    #expect(returnedKey.request != staleKey.request)

    await FleetOverviewView.performFleetSearchTask(
      taskKey: returnedKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(coordinator.publishedKey == returnedKey.request)
    #expect(Self.matchedTorrentNames(in: coordinator) == ["Release Gamma"])
  }

  @MainActor
  @Test("Inactive Fleet Overview or stale task key exits without publishing")
  func inactiveOrStaleTaskKeySkipsSearch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i531-inactive")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let alpha = Self.makeTorrent(
      id: "6666666666666666666666666666666666666666",
      name: "Release Alpha"
    )
    state.applyDeltaTorrentsForTesting([alpha], changedTorrents: [alpha], removedIDs: [])
    state.isFleetOverviewActive = false
    state.fleetOverviewTab = .overview

    let coordinator = QuickSwitcherSearchCoordinator()
    let currentKey: () -> FleetOverviewSearchTaskKey = {
      FleetOverviewSearchTaskKey.current(
        in: state, query: "Release", serverFilterID: nil, errorsOnly: false
      )
    }

    let inactiveKey = currentKey()
    await FleetOverviewView.performFleetSearchTask(
      taskKey: inactiveKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(coordinator.requestCount == 0)
    #expect(coordinator.publishedKey == nil)

    // Stale taskKey captured before switching to .torrents must also exit early.
    state.isFleetOverviewActive = true
    let overviewKey = currentKey()
    state.fleetOverviewTab = .torrents
    await FleetOverviewView.performFleetSearchTask(
      taskKey: overviewKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(coordinator.requestCount == 0)
    #expect(coordinator.publishedKey == nil)
  }

  @MainActor
  @Test("Errors-only Overview search refreshes after error change on All Torrents")
  func errorsOnlyRefreshesOnErrorChange() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i531-errors-only")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let healthy = Self.makeTorrent(
      id: "7777777777777777777777777777777777777777",
      name: "Release Healthy"
    )
    state.applyDeltaTorrentsForTesting([healthy], changedTorrents: [healthy], removedIDs: [])
    state.isFleetOverviewActive = true
    state.fleetOverviewTab = .overview

    let coordinator = QuickSwitcherSearchCoordinator()
    let currentKey: () -> FleetOverviewSearchTaskKey = {
      FleetOverviewSearchTaskKey.current(
        in: state, query: "Release", serverFilterID: nil, errorsOnly: true
      )
    }

    let initialKey = currentKey()
    await FleetOverviewView.performFleetSearchTask(
      taskKey: initialKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(Self.matchedTorrentNames(in: coordinator).isEmpty)

    state.fleetOverviewTab = .torrents
    let errored = Self.makeTorrent(
      id: healthy.id.rawValue,
      name: healthy.name,
      errorString: "Tracker unregistered"
    )
    state.applyDeltaTorrentsForTesting([errored], changedTorrents: [errored], removedIDs: [])
    let torrentsKey = currentKey()
    await FleetOverviewView.performFleetSearchTask(
      taskKey: torrentsKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(Self.matchedTorrentNames(in: coordinator).isEmpty)

    state.fleetOverviewTab = .overview
    let returnedKey = currentKey()
    #expect(returnedKey != torrentsKey)
    await FleetOverviewView.performFleetSearchTask(
      taskKey: returnedKey,
      coordinator: coordinator,
      appState: state,
      debounceNanoseconds: 0,
      currentTaskKey: currentKey
    )
    #expect(Self.matchedTorrentNames(in: coordinator) == ["Release Healthy"])
  }
}
