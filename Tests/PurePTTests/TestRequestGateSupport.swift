import Foundation

enum BoundedRequestGateError: Error, Equatable, CustomStringConvertible, Sendable {
  case timedOutWaitingForArrival(operation: String, timeout: Duration)
  case timedOutWaitingForPendingWaiters(
    kind: String,
    expectedCount: Int,
    actualCount: Int,
    timeout: Duration
  )

  var description: String {
    switch self {
    case .timedOutWaitingForArrival(let operation, let timeout):
      return "Timed out after \(timeout) waiting for '\(operation)' to arrive."
    case .timedOutWaitingForPendingWaiters(
      let kind,
      let expectedCount,
      let actualCount,
      let timeout
    ):
      return
        "Timed out after \(timeout) waiting for \(expectedCount) pending \(kind) waiter(s); "
        + "actual count was \(actualCount)."
    }
  }
}

actor BoundedRequestGate {
  private struct ArrivalWaiter {
    let continuation: CheckedContinuation<Void, Error>
    let timeoutTask: Task<Void, Never>
  }

  private let operation: String
  private let defaultTimeout: Duration
  private var arrivalWaiters: [UUID: ArrivalWaiter] = [:]
  private var cancellableReleaseWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var uninterruptibleReleaseWaiters: [CheckedContinuation<Void, Never>] = []
  private(set) var hasEntered = false
  private(set) var isReleased = false

  init(operation: String, defaultTimeout: Duration = .seconds(15)) {
    self.operation = operation
    self.defaultTimeout = defaultTimeout
  }

  var pendingArrivalCount: Int {
    arrivalWaiters.count
  }

  var pendingReleaseCount: Int {
    cancellableReleaseWaiters.count + uninterruptibleReleaseWaiters.count
  }

  func enterAndWait() async throws {
    recordArrival()
    if isReleased {
      return
    }
    try Task.checkCancellation()
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.registerCancellableReleaseWaiter(id: waiterID, continuation: continuation)
      }
    } onCancel: {
      Task { await self.cancelReleaseWaiter(id: waiterID) }
    }
  }

  func enterAndWaitIgnoringCancellation() async {
    recordArrival()
    if isReleased {
      return
    }
    await withCheckedContinuation { continuation in
      if isReleased {
        continuation.resume()
        return
      }
      uninterruptibleReleaseWaiters.append(continuation)
    }
  }

  func waitUntilEntered(timeout: Duration? = nil) async throws {
    if hasEntered {
      return
    }
    try Task.checkCancellation()
    let waiterID = UUID()
    let resolvedTimeout = timeout ?? defaultTimeout
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.registerArrivalWaiter(
          id: waiterID,
          timeout: resolvedTimeout,
          continuation: continuation
        )
      }
    } onCancel: {
      Task { await self.cancelArrivalWaiter(id: waiterID) }
    }
  }

  func release() {
    isReleased = true
    let cancellable = cancellableReleaseWaiters.values
    cancellableReleaseWaiters.removeAll()
    for continuation in cancellable {
      continuation.resume()
    }
    let uninterruptible = uninterruptibleReleaseWaiters
    uninterruptibleReleaseWaiters.removeAll()
    for continuation in uninterruptible {
      continuation.resume()
    }
  }

  func waitForPendingArrivalWaiterCount(
    _ expectedCount: Int,
    timeout: Duration = .seconds(2)
  ) async throws {
    try await waitForPendingWaiterCount(
      kind: "arrival",
      expectedCount: expectedCount,
      timeout: timeout
    ) {
      pendingArrivalCount
    }
  }

  func waitForPendingReleaseWaiterCount(
    _ expectedCount: Int,
    timeout: Duration = .seconds(2)
  ) async throws {
    try await waitForPendingWaiterCount(
      kind: "release",
      expectedCount: expectedCount,
      timeout: timeout
    ) {
      pendingReleaseCount
    }
  }

  private func recordArrival() {
    hasEntered = true
    let pending = arrivalWaiters.values
    arrivalWaiters.removeAll()
    for waiter in pending {
      waiter.timeoutTask.cancel()
      waiter.continuation.resume()
    }
  }

  private func registerCancellableReleaseWaiter(
    id: UUID,
    continuation: CheckedContinuation<Void, Error>
  ) {
    if isReleased {
      continuation.resume()
      return
    }
    if Task.isCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }
    cancellableReleaseWaiters[id] = continuation
  }

  private func cancelReleaseWaiter(id: UUID) {
    guard let continuation = cancellableReleaseWaiters.removeValue(forKey: id) else {
      return
    }
    continuation.resume(throwing: CancellationError())
  }

  private func registerArrivalWaiter(
    id: UUID,
    timeout: Duration,
    continuation: CheckedContinuation<Void, Error>
  ) {
    if hasEntered {
      continuation.resume()
      return
    }
    if Task.isCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }
    let timeoutTask = Task.detached { [weak self] in
      do {
        try await Task.sleep(for: timeout)
      } catch {
        return
      }
      await self?.timeoutArrivalWaiter(id: id, timeout: timeout)
    }
    arrivalWaiters[id] = ArrivalWaiter(continuation: continuation, timeoutTask: timeoutTask)
  }

  private func cancelArrivalWaiter(id: UUID) {
    guard let waiter = arrivalWaiters.removeValue(forKey: id) else {
      return
    }
    waiter.timeoutTask.cancel()
    waiter.continuation.resume(throwing: CancellationError())
  }

  private func timeoutArrivalWaiter(id: UUID, timeout: Duration) {
    guard let waiter = arrivalWaiters.removeValue(forKey: id) else {
      return
    }
    waiter.continuation.resume(
      throwing: BoundedRequestGateError.timedOutWaitingForArrival(
        operation: operation,
        timeout: timeout
      )
    )
  }

  private func waitForPendingWaiterCount(
    kind: String,
    expectedCount: Int,
    timeout: Duration,
    currentCount: () -> Int
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while true {
      try Task.checkCancellation()
      let actualCount = currentCount()
      if actualCount == expectedCount {
        return
      }
      if ContinuousClock.now >= deadline {
        throw BoundedRequestGateError.timedOutWaitingForPendingWaiters(
          kind: kind,
          expectedCount: expectedCount,
          actualCount: actualCount,
          timeout: timeout
        )
      }
      try await Task.sleep(for: .milliseconds(5))
    }
  }
}

/// Waits for all requests owned by the test and releases them if a wait fails.
///
/// Individual observers use `waitUntilEntered` so their cancellation cannot
/// release a request that another observer still needs to stay parked.
func waitForRequests(
  _ gates: BoundedRequestGate...,
  onFailure: @Sendable () async -> Void = {}
) async throws {
  try await withRequestGateCleanup(gates, onFailure: onFailure) {
    for gate in gates {
      try await gate.waitUntilEntered()
    }
  }
}

func withRequestGateCleanup(
  _ gates: [BoundedRequestGate],
  onFailure: @Sendable () async -> Void,
  _ body: () async throws -> Void
) async rethrows {
  do {
    try await body()
  } catch {
    // Cancel the work, then unblock parked and late requests, including mocks that
    // ignore cancellation. Joining a request that never arrived could hang the test.
    await onFailure()
    for gate in gates {
      await gate.release()
    }
    throw error
  }
}
