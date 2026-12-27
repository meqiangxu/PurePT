import Foundation
import Observation
import PurePTCore
import Testing

@testable import PurePT

private final class ObservationFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func set() {
    lock.lock()
    value = true
    lock.unlock()
  }

  var isSet: Bool {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}

@Suite("Issue #272 AppState Decomposition")
struct AppStateDecompositionTests {
  @Test("ProfileBoundRPCExecutor enforces sync, epoch, client, profile, and isCurrent guards")
  @MainActor
  func profileBoundExecutorGuards() async throws {
    let profileA = ServerProfile(name: "A", host: "a.example.test", port: 9091)
    let profileB = ServerProfile(name: "B", host: "b.example.test", port: 9091)
    let clientA = TransmissionRPCClient(profile: profileA)
    let clientB = TransmissionRPCClient(profile: profileB)
    let executor = ProfileBoundRPCExecutor()

    // Unsynced binding must fail closed.
    do {
      _ = try await executor.execute(
        for: executor.connectionEpoch,
        client: clientA,
        selectedProfileID: profileA.id
      ) { _ in true }
      Issue.record("Expected profileChanged before sync")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }

    let epoch = executor.connectionEpoch
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(clientA)),
      expectedProfileID: profileA.id,
      expectedEpoch: 1
    )
    executor.recordSync(binding: binding, epoch: epoch)

    #expect(executor.isBindingValid(for: epoch, client: clientA, selectedProfileID: profileA.id))
    #expect(!executor.isBindingValid(for: epoch, client: clientB, selectedProfileID: profileA.id))
    #expect(!executor.isBindingValid(for: epoch, client: clientA, selectedProfileID: profileB.id))

    let observed = try await executor.execute(
      for: epoch,
      client: clientA,
      selectedProfileID: profileA.id
    ) { _ in
      BackendProfileBinding.current
    }
    #expect(observed == binding)

    // isCurrent returning false cancels before invoking the operation.
    do {
      _ = try await executor.execute(
        for: epoch,
        client: clientA,
        selectedProfileID: profileA.id,
        isCurrent: { false },
        operation: { _ in true }
      )
      Issue.record("Expected CancellationError when isCurrent returns false")
    } catch is CancellationError {
      // Expected.
    }

    // Wrong client or wrong profile fails closed.
    do {
      _ = try await executor.execute(
        for: epoch,
        client: clientB,
        selectedProfileID: profileA.id
      ) { _ in true }
      Issue.record("Expected profileChanged for mismatched client")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }

    do {
      _ = try await executor.execute(
        for: epoch,
        client: clientA,
        selectedProfileID: profileB.id
      ) { _ in true }
      Issue.record("Expected profileChanged for mismatched profile ID")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }

    // Current check and submission guard reflect connection state and epoch transitions.
    @MainActor final class BoolBox {
      var value = true
    }
    let isConnected = BoolBox()
    let extraAllowed = BoolBox()
    let currentCheck = executor.makeCurrentCheck(for: epoch) { extraAllowed.value }
    let canSubmit = executor.makeSubmissionGuard(
      for: epoch,
      isConnected: { isConnected.value },
      extra: { extraAllowed.value }
    )
    #expect(currentCheck())
    #expect(await canSubmit())

    isConnected.value = false
    #expect(!(await canSubmit()))
    isConnected.value = true

    extraAllowed.value = false
    #expect(!currentCheck())
    #expect(!(await canSubmit()))
    extraAllowed.value = true

    let nextEpoch = executor.advanceConnectionEpoch()
    #expect(nextEpoch == epoch + 1)
    #expect(!currentCheck())
    #expect(!(await canSubmit()))
    #expect(!executor.isBindingValid(for: epoch, client: clientA, selectedProfileID: profileA.id))

    // Stale recordSync for an old epoch must never overwrite or install a binding.
    let staleAccepted = executor.recordSync(binding: binding, epoch: epoch)
    #expect(!staleAccepted)
    #expect(executor.syncedClientProfileBinding == nil)
    #expect(executor.syncedClientProfileEpoch == 0)

    // Recording for the active epoch succeeds; invalidateSync clears it again.
    let freshAccepted = executor.recordSync(binding: binding, epoch: nextEpoch)
    #expect(freshAccepted)
    #expect(
      executor.isBindingValid(for: nextEpoch, client: clientA, selectedProfileID: profileA.id))
    executor.invalidateSync()
    #expect(
      !executor.isBindingValid(for: nextEpoch, client: clientA, selectedProfileID: profileA.id)
    )

    // A cancelled Task must throw CancellationError before invoking the RPC operation.
    _ = executor.recordSync(binding: binding, epoch: nextEpoch)
    let cancelledTask = Task { () async -> Error? in
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        _ = try await executor.execute(
          for: nextEpoch,
          client: clientA,
          selectedProfileID: profileA.id
        ) { _ in true }
        return nil
      } catch {
        return error
      }
    }
    let cancelErr = await cancelledTask.value
    #expect(cancelErr is CancellationError)
  }

  @Test("resetActiveServerState tears down all domain coordinators cleanly")
  @MainActor
  func serverSwitchTeardownResetsCoordinators() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue272-server-switch-teardown"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(name: "Server A", host: "a.example.test", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "b.example.test", port: 9091)
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let dummyID = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let initialEpoch = state.connectionEpoch

    state.updateDiagnostics.lastRPCErrorCategory = .timeout
    state.fleetBridge.pendingJumpTarget = PendingFleetJumpTarget(
      profileID: profileA.id,
      torrentID: dummyID,
      openInspector: true
    )
    state.fleetBridge.lastSuccessfulRefreshAt = Date()
    state.notificationsPush.activeQuotaAlerts = [
      TrackerQuotaAlert(
        id: "quota-test",
        severity: .warning,
        kind: .lowTrackerRatio(
          trackerHost: "tracker.example.test",
          weightedRatio: 0.5,
          threshold: 1.0,
          uploadedBytes: 100,
          downloadedBytes: 200
        ),
        title: "Low Ratio",
        subtitle: "tracker.example.test",
        detail: "Ratio below threshold"
      )
    ]
    state.notificationsPush.lastDiskSpaceAlertCheckAt = Date()
    state.notificationsPush.quotaAlertsNeedsRecompute = false
    state.notificationsPush.quotaAlertsDeferredByCooldown = true
    state.notificationsPush.lastQuotaAlertsRecomputedAt = Date()
    state.removalReclaimer.pendingRemoval = PendingRemovalRequest(torrentIDs: [dummyID])
    state.removalReclaimer.pendingPauseConfirmation = .single(torrentID: dummyID)
    state.removalReclaimer.cachedPayloadGroups = CachedPayloadGroups(
      profileID: profileA.id,
      connectionEpoch: initialEpoch,
      revision: 1,
      groupsByTorrentID: [dummyID: dummyID]
    )

    // Soft reset keeps pending removal/pause modals intact while clearing caches/background state.
    let softEpoch = state.resetActiveServerState(clearTorrentsAndUI: false)
    #expect(softEpoch == initialEpoch + 1)
    #expect(state.connectionEpoch == softEpoch)
    #expect(state.updateDiagnostics.lastRPCErrorCategory == .none)
    #expect(state.fleetBridge.pendingJumpTarget == nil)
    #expect(state.fleetBridge.lastSuccessfulRefreshAt == nil)
    #expect(state.notificationsPush.activeQuotaAlerts.isEmpty)
    #expect(state.notificationsPush.lastDiskSpaceAlertCheckAt == nil)
    #expect(state.notificationsPush.quotaAlertsNeedsRecompute)
    #expect(!state.notificationsPush.quotaAlertsDeferredByCooldown)
    #expect(state.notificationsPush.lastQuotaAlertsRecomputedAt == nil)
    #expect(state.removalReclaimer.cachedPayloadGroups == nil)
    #expect(state.removalReclaimer.pendingRemoval != nil)
    #expect(state.removalReclaimer.pendingPauseConfirmation != nil)

    // Full reset also clears pending removal and pause confirmation state.
    let hardEpoch = state.resetActiveServerState(clearTorrentsAndUI: true)
    #expect(hardEpoch == softEpoch + 1)
    #expect(state.removalReclaimer.pendingRemoval == nil)
    #expect(state.removalReclaimer.pendingPauseConfirmation == nil)
  }

  @Test("Speed-only ticks on AppState do not invalidate extracted coordinator observations")
  @MainActor
  func speedTicksDoNotInvalidateCoordinatorStores() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue272-observable-isolation"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let updateChanged = ObservationFlag()
    let rssChanged = ObservationFlag()
    let watchChanged = ObservationFlag()
    let notificationChanged = ObservationFlag()
    let removalChanged = ObservationFlag()
    let forwardedChanged = ObservationFlag()

    withObservationTracking {
      _ = state.updateDiagnostics.updateCheckState
      _ = state.updateDiagnostics.lastRPCErrorCategory
    } onChange: {
      updateChanged.set()
    }

    withObservationTracking {
      _ = state.rssWatcher.rssFeeds
      _ = state.rssWatcher.isPollingAllRSSFeeds
    } onChange: {
      rssChanged.set()
    }

    withObservationTracking {
      _ = state.watchFolder.watchFolderStatus
      _ = state.watchFolder.isAddTorrentSheetPresented
    } onChange: {
      watchChanged.set()
    }

    withObservationTracking {
      _ = state.notificationsPush.activeQuotaAlerts
      _ = state.notificationsPush.lastPushDeliveryError
    } onChange: {
      notificationChanged.set()
    }

    withObservationTracking {
      _ = state.removalReclaimer.isDiskReclaimerPresented
      _ = state.removalReclaimer.pendingRemoval
    } onChange: {
      removalChanged.set()
    }

    withObservationTracking {
      _ = state.rssFeeds
      _ = state.updateCheckState
      _ = state.watchFolderStatus
      _ = state.activeQuotaAlerts
      _ = state.isDiskReclaimerPresented
    } onChange: {
      forwardedChanged.set()
    }

    let sampleTorrent = Torrent(
      id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
      name: "Speed Tick Sample",
      status: .download,
      percentDone: 0.5,
      totalSize: 1_000_000,
      leftUntilDone: 500_000,
      rateDownload: 1_048_576,
      rateUpload: 524_288,
      uploadRatio: 0.2,
      uploadedEver: 100_000,
      downloadedEver: 500_000,
      eta: 10,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [],
      labels: [],
      secondsSeeding: 0
    )
    state.torrents = [sampleTorrent]
    state.sessionStats = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 1_048_576,
      pausedTorrentCount: 0,
      torrentCount: 1,
      uploadSpeed: 524_288
    )
    state.globalThroughputHistory.append(uploadSpeed: 524_288, downloadSpeed: 1_048_576)

    #expect(!updateChanged.isSet)
    #expect(!rssChanged.isSet)
    #expect(!watchChanged.isSet)
    #expect(!notificationChanged.isSet)
    #expect(!removalChanged.isSet)
    #expect(!forwardedChanged.isSet)

    // Mutating the coordinator directly MUST invalidate its own observer.
    state.updateDiagnostics.lastRPCErrorCategory = .networkUnreachable
    #expect(updateChanged.isSet)
  }
}
