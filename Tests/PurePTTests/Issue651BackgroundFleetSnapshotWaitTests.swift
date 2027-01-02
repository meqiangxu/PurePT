import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

@MainActor
@Suite("Issue #651 Background Fleet Snapshot Waiter")
struct Issue651BackgroundFleetSnapshotWaitTests {
  private static func makeProfiles() -> (selected: ServerProfile, background: ServerProfile) {
    let selected = ServerProfile(
      name: "Selected",
      host: "selected-651.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "pw-a",
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    let background = ServerProfile(
      name: "Background",
      host: "background-651.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "pw-b",
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    return (selected, background)
  }

  private static func makeUpdate(
    profile: ServerProfile,
    sequence: UInt64,
    isConnected: Bool,
    downloadSpeed: Int64
  ) -> FleetSnapshotUpdate {
    let snapshot = FleetServerSnapshot(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.primaryEndpoint.displayAddress,
      engine: profile.engine,
      isSelected: false,
      isMonitoringEnabled: true,
      health: isConnected ? .healthy : .error,
      isConnected: isConnected,
      downloadSpeed: downloadSpeed,
      uploadSpeed: 0,
      activeTorrentCount: isConnected ? 1 : 0,
      totalTorrentCount: isConnected ? 1 : 0,
      errorTorrentCount: 0,
      isPTSafe: isConnected ? true : nil,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: Date(),
      connectionGeneration: 1,
      torrentSummaries: []
    )
    return FleetSnapshotUpdate(
      sequence: sequence,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: 1,
      snapshot: snapshot,
      activeEndpoint: profile.primaryEndpoint
    )
  }

  @Test("Returns immediately when matching snapshot is already stored")
  func returnsImmediatelyForExistingMatch() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue651-immediate")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let (selected, background) = Self.makeProfiles()
    let appState = AppState(
      profiles: [selected, background],
      selectedProfileID: selected.id,
      userDefaults: isolated.defaults,
      autoStartPolling: false
    )
    appState.applyBackgroundFleetSnapshotUpdateForTesting(
      Self.makeUpdate(profile: background, sequence: 1, isConnected: true, downloadSpeed: 2048)
    )

    let matched = await appState.waitForBackgroundFleetSnapshotForTesting(
      for: background.id,
      timeout: .seconds(30)
    ) { snapshot in
      snapshot.isConnected && snapshot.downloadSpeed == 2048
    }
    #expect(matched?.downloadSpeed == 2048)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.isEmpty)
  }

  private static func waitForSignal(
    _ stream: AsyncStream<Void>,
    continuation: AsyncStream<Void>.Continuation,
    timeout: Duration = .seconds(30)
  ) async -> Bool {
    let result = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() != nil
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      continuation.finish()
      return first
    }
    return result
  }

  @Test("Ignores non-matching updates, wakes on matching update, and cleans up observer")
  func wakesOnMatchingUpdateAndCleansUp() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue651-event-driven")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let (selected, background) = Self.makeProfiles()
    let appState = AppState(
      profiles: [selected, background],
      selectedProfileID: selected.id,
      userDefaults: isolated.defaults,
      autoStartPolling: false
    )

    let (registeredStream, registeredContinuation) = AsyncStream<Void>.makeStream()
    let waitTask = Task { @MainActor in
      await appState.waitForBackgroundFleetSnapshotForTesting(
        for: background.id,
        timeout: .seconds(30),
        onObserverRegistered: {
          registeredContinuation.yield()
          registeredContinuation.finish()
        }
      ) { snapshot in
        snapshot.isConnected && snapshot.downloadSpeed == 4096
      }
    }
    let registered = await Self.waitForSignal(
      registeredStream,
      continuation: registeredContinuation
    )
    #expect(registered)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.count == 1)

    appState.applyBackgroundFleetSnapshotUpdateForTesting(
      Self.makeUpdate(profile: background, sequence: 1, isConnected: false, downloadSpeed: 0)
    )
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.count == 1)

    appState.applyBackgroundFleetSnapshotUpdateForTesting(
      Self.makeUpdate(profile: background, sequence: 2, isConnected: true, downloadSpeed: 4096)
    )
    let matched = await waitTask.value
    #expect(matched?.isConnected == true)
    #expect(matched?.downloadSpeed == 4096)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.isEmpty)
  }

  @Test("Direct backgroundFleetSnapshots assignment wakes waiter and cleans up observer")
  func wakesOnDirectSnapshotAssignmentAndCleansUp() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue651-direct-write")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let (selected, background) = Self.makeProfiles()
    let appState = AppState(
      profiles: [selected, background],
      selectedProfileID: selected.id,
      userDefaults: isolated.defaults,
      autoStartPolling: false
    )

    let (registeredStream, registeredContinuation) = AsyncStream<Void>.makeStream()
    let waitTask = Task { @MainActor in
      await appState.waitForBackgroundFleetSnapshotForTesting(
        for: background.id,
        timeout: .seconds(30),
        onObserverRegistered: {
          registeredContinuation.yield()
          registeredContinuation.finish()
        }
      ) { snapshot in
        snapshot.isConnected && snapshot.downloadSpeed == 8192
      }
    }
    let registered = await Self.waitForSignal(
      registeredStream,
      continuation: registeredContinuation
    )
    #expect(registered)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.count == 1)

    let directSnapshot = Self.makeUpdate(
      profile: background,
      sequence: 1,
      isConnected: true,
      downloadSpeed: 8192
    ).snapshot
    appState.backgroundFleetSnapshots[background.id] = directSnapshot

    let matched = await waitTask.value
    #expect(matched?.isConnected == true)
    #expect(matched?.downloadSpeed == 8192)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.isEmpty)
  }

  @Test("Timeout returns nil and removes observer")
  func timeoutReturnsNilAndCleansUp() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue651-timeout")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let (selected, background) = Self.makeProfiles()
    let appState = AppState(
      profiles: [selected, background],
      selectedProfileID: selected.id,
      userDefaults: isolated.defaults,
      autoStartPolling: false
    )

    let result = await appState.waitForBackgroundFleetSnapshotForTesting(
      for: background.id,
      timeout: .milliseconds(40)
    ) { snapshot in
      snapshot.isConnected
    }
    #expect(result == nil)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.isEmpty)
  }

  @Test("Cancellation returns nil and removes observer")
  func cancellationReturnsNilAndCleansUp() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue651-cancel")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let (selected, background) = Self.makeProfiles()
    let appState = AppState(
      profiles: [selected, background],
      selectedProfileID: selected.id,
      userDefaults: isolated.defaults,
      autoStartPolling: false
    )

    let (registeredStream, registeredContinuation) = AsyncStream<Void>.makeStream()
    let waitTask = Task { @MainActor in
      await appState.waitForBackgroundFleetSnapshotForTesting(
        for: background.id,
        timeout: .seconds(30),
        onObserverRegistered: {
          registeredContinuation.yield()
          registeredContinuation.finish()
        }
      ) { snapshot in
        snapshot.isConnected
      }
    }
    let registered = await Self.waitForSignal(
      registeredStream,
      continuation: registeredContinuation
    )
    #expect(registered)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.count == 1)

    waitTask.cancel()
    let result = await waitTask.value
    #expect(result == nil)
    #expect(appState.fleetBridge.backgroundFleetSnapshotObserversForTesting.isEmpty)
  }
}
