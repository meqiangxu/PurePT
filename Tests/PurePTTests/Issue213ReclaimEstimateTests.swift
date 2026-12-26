import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue213CallCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private var offMainFlags: [Bool] = []

  var value: Int {
    lock.withLock { count }
  }

  var allOffMain: Bool {
    lock.withLock { !offMainFlags.isEmpty && offMainFlags.allSatisfy { $0 } }
  }

  func record() {
    let isOffMain = !Thread.isMainThread
    lock.withLock {
      count += 1
      offMainFlags.append(isOffMain)
    }
  }
}

private final class Issue213Barrier: @unchecked Sendable {
  private let releaseGate = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var didEnter = false
  private var enteredContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
  private var released = false

  /// Signals entry synchronously and blocks for up to `timeoutSeconds` without spawning a Task.
  func signalEnteredAndWait(timeoutSeconds: Double = 5.0) -> Bool {
    let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
      didEnter = true
      let pending = Array(enteredContinuations.values)
      enteredContinuations.removeAll()
      return pending
    }
    for waiter in waiters {
      waiter.resume(returning: true)
    }
    return releaseGate.wait(timeout: .now() + timeoutSeconds) == .success
  }

  /// Waits up to `timeoutSeconds` for the worker to enter, releasing the gate if cancelled.
  func waitUntilEntered(timeoutSeconds: Double = 5.0) async -> Bool {
    let id = UUID()
    let timeoutTask = Task {
      try? await Task.sleep(for: .seconds(timeoutSeconds))
      let waiter = self.lock.withLock { self.enteredContinuations.removeValue(forKey: id) }
      waiter?.resume(returning: false)
    }
    defer { timeoutTask.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let alreadyEntered = lock.withLock {
          if didEnter {
            return true
          }
          enteredContinuations[id] = continuation
          return false
        }
        if alreadyEntered {
          continuation.resume(returning: true)
        }
      }
    } onCancel: {
      let waiter = self.lock.withLock { self.enteredContinuations.removeValue(forKey: id) }
      waiter?.resume(returning: false)
      self.release()
    }
  }

  func release() {
    let shouldSignal = lock.withLock {
      if released { return false }
      released = true
      return true
    }
    if shouldSignal {
      releaseGate.signal()
    }
  }
}

private enum Issue213TestError: Error {
  case boom
}

private func makeIssue213Torrent(
  id: String,
  transmissionID: Int,
  name: String,
  downloadDir: String = "/data",
  hashString: String? = nil,
  totalSize: Int64 = 8_192,
  leftUntilDone: Int64 = 0,
  rateDownload: Int64 = 0,
  rateUpload: Int64 = 0,
  status: TorrentStatus = .seed,
  uploadRatio: Double = 2.0,
  files: [TorrentFile] = []
) -> Torrent {
  Torrent(
    id: TorrentID(id),
    transmissionID: transmissionID,
    name: name,
    status: status,
    percentDone: totalSize > 0 ? Double(max(0, totalSize - leftUntilDone)) / Double(totalSize) : 1,
    totalSize: totalSize,
    leftUntilDone: leftUntilDone,
    rateDownload: rateDownload,
    rateUpload: rateUpload,
    uploadRatio: uploadRatio,
    uploadedEver: 16_384,
    downloadedEver: max(0, totalSize - leftUntilDone),
    eta: -1,
    error: 0,
    errorString: "",
    downloadDir: downloadDir,
    addedDate: 1_700_000_000,
    files: files,
    hashString: hashString ?? id,
    isPrivate: true,
    secondsSeeding: 86_400
  )
}

extension AppState {
  fileprivate func issue213Key(
    for request: PendingRemovalRequest,
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) async throws -> RemovalReclaimEstimateKey {
    let key = RemovalReclaimGroupingKey(
      safety: removalSafetyKey(for: request), filesByTorrentID: filesByTorrentID
    )
    let groups = try #require(
      await removalReclaimGroupsOffMainActor(for: key, filesByTorrentID: filesByTorrentID)
    )
    return try #require(removalReclaimEstimateKey(for: groups, liveKey: key))
  }
}

@Suite("Issue #213 Removal Reclaim Estimate Tests")
struct Issue213ReclaimEstimateTests {
  @Test("Estimate runs off main actor and repeated reads reuse cache without regrouping")
  @MainActor
  func offMainActorAndCacheReuse() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-cache")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let target = makeIssue213Torrent(id: "t1", transmissionID: 1, name: "Release.1.1080p")
    let sibling = makeIssue213Torrent(id: "t2", transmissionID: 2, name: "Release.2.1080p")
    state.torrents = [target, sibling]

    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = try await state.issue213Key(for: request)
    let counter = Issue213CallCounter()

    let estimate = try #require(
      await state.estimateReclaimableBytesOffMainActor(
        for: key,
        estimator: { snapshot in
          counter.record()
          return try snapshot.estimate()
        }
      )
    )

    #expect(counter.value == 1)
    #expect(counter.allOffMain)
    #expect(estimate.bytes == 8_192)

    // Repeated reads for predicate + banner must hit cached value without regrouping.
    for _ in 0..<5 {
      let cachedBytes = estimate.bytes(for: key)
      #expect(cachedBytes == 8_192)
      #expect(
        RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
          defaultDeleteLocalData: true,
          deleteLocalData: true,
          isProbingSafety: false,
          collisionProbeDidFail: false,
          hasCollisions: false,
          hasProtectedCollidingSiblings: false,
          estimatedBytes: cachedBytes
        )
      )
    }
    #expect(counter.value == 1)

    // Speed-only change must NOT invalidate estimate key or safety key.
    let safetyKeyBefore = state.removalSafetyKey(for: request)
    state.torrents[0] = makeIssue213Torrent(
      id: "t1",
      transmissionID: 1,
      name: "Release.1.1080p",
      rateDownload: 1_234,
      rateUpload: 5_678
    )
    #expect(state.removalSafetyKey(for: request) == safetyKeyBefore)
    let keyAfterSpeed = try #require(
      state.removalReclaimEstimateKey(for: key.groups, liveKey: key.groups.key)
    )
    #expect(keyAfterSpeed == key)
    #expect(estimate.bytes(for: keyAfterSpeed) == 8_192)
    #expect(counter.value == 1)
  }

  @Test("A disjoint download cannot interrupt grouping or invalidate the selected estimate")
  @MainActor
  func unrelatedProgressDuringGrouping() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-progress")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.connectionState = .connected
    let target = makeIssue213Torrent(id: "a", transmissionID: 1, name: "A")
    func download(_ left: Int64) -> Torrent {
      makeIssue213Torrent(
        id: "b", transmissionID: 2, name: "B", downloadDir: "/other", leftUntilDone: left
      )
    }
    state.torrents = [target, download(1_000)]
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let probe = RemovalSafetyProbe(
      key: state.removalSafetyKey(for: request),
      result: CollisionFileFetchResult(
        filesByTorrentID: [:], status: .skippedNoCandidates, requestedCandidateCount: 0,
        truncatedSiblings: false
      ),
      hardlinks: .empty,
      collisionReport: .empty
    )
    let key = try #require(
      probe.reclaimGroupingKey(deleteLocalData: true, isProbingSafety: false)
    )
    let counter = Issue213CallCounter()
    let barrier = Issue213Barrier()
    defer { barrier.release() }
    let task = Task { @MainActor in
      await state.removalReclaimGroupsOffMainActor(for: key, filesByTorrentID: [:]) {
        snapshot, torrents, files in
        counter.record()
        guard barrier.signalEnteredAndWait() else { throw CancellationError() }
        return try RemovalReclaimGroups(
          key: snapshot, torrents: torrents, filesByTorrentID: files
        )
      }
    }
    #expect(await barrier.waitUntilEntered())
    state.torrents[1] = download(500)
    barrier.release()
    let groups = try #require(await task.value)
    let initial = try #require(state.removalReclaimEstimateKey(for: groups, liveKey: key))
    let estimate = try #require(await state.estimateReclaimableBytesOffMainActor(for: initial))
    state.torrents[1] = download(200)
    #expect(state.removalSafetyKey(for: request) == key.safety)
    let updated = try #require(state.removalReclaimEstimateKey(for: groups, liveKey: key))
    #expect(estimate.bytes(for: updated) == 8_192)
    #expect(counter.allOffMain)
    #expect(counter.value == 1)

    // Both tasks must lose their IDs during the final recheck or while deletion is off.
    #expect(probe.reclaimGroupingKey(deleteLocalData: true, isProbingSafety: true) == nil)
    #expect(probe.reclaimGroupingKey(deleteLocalData: false, isProbingSafety: false) == nil)
    #expect(probe.reclaimGroupingKey(deleteLocalData: true, isProbingSafety: false) == key)
  }

  @Test("Progress in a transitively shared payload updates bytes without regrouping")
  @MainActor
  func sharedProgress() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-transitive")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let target = makeIssue213Torrent(id: "a", transmissionID: 1, name: "A")
    let bridge = makeIssue213Torrent(
      id: "b", transmissionID: 2, name: "A", hashString: "shared", leftUntilDone: 7_000
    )
    func sibling(_ left: Int64) -> Torrent {
      makeIssue213Torrent(
        id: "c", transmissionID: 3, name: "C", hashString: "shared", leftUntilDone: left
      )
    }
    state.torrents = [target, bridge, sibling(4_000)]
    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let initial = try await state.issue213Key(for: request)
    let estimate = try #require(await state.estimateReclaimableBytesOffMainActor(for: initial))
    #expect(estimate.bytes == 4_000)
    state.torrents[2] = sibling(200)
    #expect(state.removalSafetyKey(for: request) == initial.groups.key.safety)
    let updated = try #require(
      state.removalReclaimEstimateKey(for: initial.groups, liveKey: initial.groups.key)
    )
    #expect(estimate.bytes(for: updated) == nil)
    let fresh = try #require(await state.estimateReclaimableBytesOffMainActor(for: updated))
    #expect(fresh.bytes == 200)
    #expect(
      fresh.bytes
        == SeedingReclaimer.estimatedReclaimableBytes(
          for: [target], allTorrents: state.torrents
        )
    )
  }

  @Test("Invalidates on completed bytes, target, sibling path, and fetched file list changes")
  @MainActor
  func invalidationMatrix() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-invalidate")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let target = makeIssue213Torrent(
      id: "t1",
      transmissionID: 1,
      name: "Release.1.1080p",
      totalSize: 10_000,
      leftUntilDone: 2_000
    )
    let sibling = makeIssue213Torrent(
      id: "t2",
      transmissionID: 2,
      name: "Release.2.1080p",
      totalSize: 10_000,
      leftUntilDone: 0
    )
    state.torrents = [target, sibling]

    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let baselineSafetyKey = state.removalSafetyKey(for: request)
    let baselineEstimateKey = try await state.issue213Key(for: request)
    let baselineEstimate = RemovalReclaimEstimate(key: baselineEstimateKey, bytes: 8_000)

    // 1. Completed bytes change: RemovalSafetyKey stays unchanged, estimate key invalidates.
    state.torrents[0] = makeIssue213Torrent(
      id: "t1",
      transmissionID: 1,
      name: "Release.1.1080p",
      totalSize: 10_000,
      leftUntilDone: 500
    )
    #expect(state.removalSafetyKey(for: request) == baselineSafetyKey)
    let bytesKey = try await state.issue213Key(for: request)
    #expect(bytesKey != baselineEstimateKey)
    #expect(baselineEstimate.bytes(for: bytesKey) == nil)

    // 2. Sibling path change invalidates estimate key.
    state.torrents[0] = target
    state.torrents[1] = makeIssue213Torrent(
      id: "t2",
      transmissionID: 2,
      name: "Release.1.1080p",
      totalSize: 10_000,
      leftUntilDone: 0
    )
    let siblingPathKey = try await state.issue213Key(for: request)
    #expect(siblingPathKey != baselineEstimateKey)

    // 3. Target change invalidates estimate key.
    state.torrents = [target, sibling]
    let batchRequest = PendingRemovalRequest(
      torrentIDs: [target.id, sibling.id],
      defaultDeleteLocalData: true
    )
    let batchKey = try await state.issue213Key(for: batchRequest)
    #expect(batchKey != baselineEstimateKey)

    // 4. Fetched file list change invalidates estimate key.
    let fetchedFiles: [TorrentID: [TorrentFile]] = [
      sibling.id: [TorrentFile(name: "Release.1.1080p", length: 10_000, bytesCompleted: 10_000)]
    ]
    let filesKey = try await state.issue213Key(
      for: request, filesByTorrentID: fetchedFiles
    )
    #expect(filesKey != baselineEstimateKey)
  }

  @Test("Stale in-flight estimate is discarded when universe mutates before completion")
  @MainActor
  func staleEstimateIsDiscarded() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-stale")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let target = makeIssue213Torrent(
      id: "t1",
      transmissionID: 1,
      name: "Release.1.1080p",
      totalSize: 10_000,
      leftUntilDone: 2_000
    )
    state.torrents = [target]

    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = try await state.issue213Key(for: request)
    let barrier = Issue213Barrier()
    defer { barrier.release() }

    let task = Task { @MainActor in
      await state.estimateReclaimableBytesOffMainActor(
        for: key,
        estimator: { snapshot in
          let released = barrier.signalEnteredAndWait()
          guard released else { throw CancellationError() }
          return try snapshot.estimate()
        }
      )
    }

    let entered = await barrier.waitUntilEntered()
    #expect(entered)
    // Mutate completed bytes while the estimate is running.
    state.torrents[0] = makeIssue213Torrent(
      id: "t1",
      transmissionID: 1,
      name: "Release.1.1080p",
      totalSize: 10_000,
      leftUntilDone: 0
    )
    barrier.release()

    let result = await task.value
    #expect(result == nil)
  }

  @Test("Pre-launch, in-flight, and mid-loop cancellation stop grouping and return nil")
  @MainActor
  func cancellationReturnsNil() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let target = makeIssue213Torrent(id: "t1", transmissionID: 1, name: "Release.1.1080p")
    let sibling = makeIssue213Torrent(id: "t2", transmissionID: 2, name: "Release.2.1080p")
    state.torrents = [target, sibling]

    let request = PendingRemovalRequest(torrentIDs: [target.id], defaultDeleteLocalData: true)
    let key = try await state.issue213Key(for: request)

    // 1. Pre-launch cancellation.
    let preCancelledTask = Task { @MainActor in
      withUnsafeCurrentTask { $0?.cancel() }
      return await state.estimateReclaimableBytesOffMainActor(for: key)
    }
    #expect(await preCancelledTask.value == nil)

    // 2. In-flight cancellation propagated through withTaskCancellationHandler.
    let barrier = Issue213Barrier()
    defer { barrier.release() }
    let observedCancel = Issue213CallCounter()
    let inFlightTask = Task { @MainActor in
      await state.estimateReclaimableBytesOffMainActor(
        for: key,
        estimator: { snapshot in
          _ = barrier.signalEnteredAndWait()
          if Task.isCancelled {
            observedCancel.record()
          }
          return try snapshot.estimate()
        }
      )
    }

    let entered = await barrier.waitUntilEntered()
    #expect(entered)
    inFlightTask.cancel()
    barrier.release()

    #expect(await inFlightTask.value == nil)
    #expect(observedCancel.value == 1)

    // 3. Unexpected non-cancellation error returns nil safely without crashing.
    let failedEstimate = await state.estimateReclaimableBytesOffMainActor(
      for: key,
      estimator: { _ in throw Issue213TestError.boom }
    )
    #expect(failedEstimate == nil)

    // 4. Mid-loop cooperative cancellation inside PayloadCollisionDetector.payloadGroups.
    let checkCounter = Issue213CallCounter()
    let didThrowMidLoop: Bool = {
      do {
        _ = try PayloadCollisionDetector.payloadGroups(
          for: [target, sibling],
          checkCancellation: {
            checkCounter.record()
            if checkCounter.value >= 3 {
              throw CancellationError()
            }
          }
        )
        return false
      } catch is CancellationError {
        return true
      } catch {
        return false
      }
    }()
    #expect(didThrowMidLoop)
    #expect(checkCounter.value == 3)
  }

  @Test("Single, batch, partial, and shared payload estimates match existing helper")
  @MainActor
  func matchesExistingHelperAndPreservesSafetyInvariants() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue213-parity")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let sharedA = makeIssue213Torrent(
      id: "a",
      transmissionID: 1,
      name: "Shared.Release",
      totalSize: 100_000,
      leftUntilDone: 0
    )
    let sharedB = makeIssue213Torrent(
      id: "b",
      transmissionID: 2,
      name: "Shared.Release",
      totalSize: 100_000,
      leftUntilDone: 0
    )
    let partialC = makeIssue213Torrent(
      id: "c",
      transmissionID: 3,
      name: "Partial.Release",
      totalSize: 50_000,
      leftUntilDone: 20_000
    )
    let universe = [sharedA, sharedB, partialC]
    state.torrents = universe

    // 1. Single target sharing a payload with surviving sibling -> 0 bytes.
    let singleSharedRequest = PendingRemovalRequest(
      torrentIDs: [sharedA.id],
      defaultDeleteLocalData: true
    )
    let singleSharedKey = try await state.issue213Key(for: singleSharedRequest)
    let singleSharedEstimate = try #require(
      await state.estimateReclaimableBytesOffMainActor(for: singleSharedKey)
    )
    let expectedSingleShared = SeedingReclaimer.estimatedReclaimableBytes(
      for: [sharedA], allTorrents: universe
    )
    #expect(singleSharedEstimate.bytes == expectedSingleShared)
    #expect(singleSharedEstimate.bytes == 0)

    // 2. Batch removing both shared siblings -> full 100_000 bytes once.
    let batchSharedRequest = PendingRemovalRequest(
      torrentIDs: [sharedA.id, sharedB.id],
      defaultDeleteLocalData: true
    )
    let batchSharedKey = try await state.issue213Key(for: batchSharedRequest)
    let batchSharedEstimate = try #require(
      await state.estimateReclaimableBytesOffMainActor(for: batchSharedKey)
    )
    #expect(
      batchSharedEstimate.bytes
        == SeedingReclaimer.estimatedReclaimableBytes(
          for: [sharedA, sharedB], allTorrents: universe
        )
    )
    #expect(batchSharedEstimate.bytes == 100_000)

    // 3. Partial download -> only completed bytes (30_000).
    let partialRequest = PendingRemovalRequest(
      torrentIDs: [partialC.id],
      defaultDeleteLocalData: true
    )
    let partialKey = try await state.issue213Key(for: partialRequest)
    let partialEstimate = try #require(
      await state.estimateReclaimableBytesOffMainActor(for: partialKey)
    )
    #expect(
      partialEstimate.bytes
        == SeedingReclaimer.estimatedReclaimableBytes(for: [partialC], allTorrents: universe)
    )
    #expect(partialEstimate.bytes == 30_000)

    // 4. Positive estimate never authorizes deletion when safety probe failed.
    let safetyKey = state.removalSafetyKey(for: partialRequest)
    let failedProbe = RemovalSafetyProbe(
      key: safetyKey,
      result: CollisionFileFetchResult(
        filesByTorrentID: [:],
        status: .failed("network error"),
        requestedCandidateCount: 1,
        truncatedSiblings: false
      ),
      hardlinks: .empty,
      collisionReport: .empty
    )
    #expect(!failedProbe.permitsDeletion(for: safetyKey))
    #expect(!failedProbe.shouldPreselectDeletion(for: safetyKey, hasCollisions: false))

    // 5. Banner predicate matrix.
    #expect(
      RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: partialEstimate.bytes
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: nil
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: 0
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: false,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: partialEstimate.bytes
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: false,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: partialEstimate.bytes
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: true,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: partialEstimate.bytes
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: true,
        hasCollisions: false,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: partialEstimate.bytes
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: true,
        hasProtectedCollidingSiblings: false,
        estimatedBytes: partialEstimate.bytes
      )
    )
    #expect(
      !RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
        defaultDeleteLocalData: true,
        deleteLocalData: true,
        isProbingSafety: false,
        collisionProbeDidFail: false,
        hasCollisions: false,
        hasProtectedCollidingSiblings: true,
        estimatedBytes: partialEstimate.bytes
      )
    )
  }
}
