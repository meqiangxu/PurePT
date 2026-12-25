import Foundation
import Testing

@testable import PurePT

@Suite("Bounded Request Gate")
struct BoundedRequestGateTests {
  @Test("Entry before waitUntilEntered returns immediately and releases cleanly")
  func entryBeforeWaiting() async throws {
    let gate = BoundedRequestGate(operation: "entry-before-wait")
    let enterTask = Task {
      try await gate.enterAndWait()
    }

    try await gate.waitForPendingReleaseWaiterCount(1)
    try await gate.waitUntilEntered(timeout: .seconds(2))
    #expect(await gate.hasEntered == true)
    #expect(await gate.pendingArrivalCount == 0)

    await gate.release()
    try await enterTask.value
    #expect(await gate.pendingArrivalCount == 0)
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("Uninterruptible entry before waitUntilEntered returns immediately")
  func uninterruptibleEntryBeforeWaiting() async throws {
    let gate = BoundedRequestGate(operation: "uninterruptible-entry-before-wait")
    let enterTask = Task {
      await gate.enterAndWaitIgnoringCancellation()
    }

    try await gate.waitForPendingReleaseWaiterCount(1)
    try await gate.waitUntilEntered(timeout: .seconds(2))
    #expect(await gate.hasEntered == true)
    #expect(await gate.pendingArrivalCount == 0)

    await gate.release()
    await enterTask.value
    #expect(await gate.pendingArrivalCount == 0)
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("Release before enterAndWait avoids parking and still records arrival")
  func releaseBeforeEntry() async throws {
    let gate = BoundedRequestGate(operation: "release-before-entry")
    await gate.release()

    try await gate.enterAndWait()
    #expect(await gate.hasEntered == true)
    #expect(await gate.isReleased == true)
    #expect(await gate.pendingReleaseCount == 0)
    try await gate.waitUntilEntered(timeout: .seconds(2))
  }

  @Test("Release before enterAndWaitIgnoringCancellation avoids parking and records arrival")
  func releaseBeforeUninterruptibleEntry() async throws {
    let gate = BoundedRequestGate(operation: "release-before-uninterruptible-entry")
    await gate.release()

    await gate.enterAndWaitIgnoringCancellation()
    #expect(await gate.hasEntered == true)
    #expect(await gate.isReleased == true)
    #expect(await gate.pendingReleaseCount == 0)
    try await gate.waitUntilEntered(timeout: .seconds(2))
  }

  @Test("Entry after waitUntilEntered wakes waiter and cancels watchdog")
  func entryAfterWaiting() async throws {
    let gate = BoundedRequestGate(operation: "entry-after-wait")
    let waitTask = Task {
      try await gate.waitUntilEntered(timeout: .seconds(5))
    }

    try await gate.waitForPendingArrivalWaiterCount(1)
    let enterTask = Task {
      try await gate.enterAndWait()
    }

    try await waitTask.value
    #expect(await gate.pendingArrivalCount == 0)
    try await gate.waitForPendingReleaseWaiterCount(1)

    await gate.release()
    try await enterTask.value
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("Multiple concurrent waitUntilEntered callers all wake on arrival")
  func multipleArrivalWaitersWakeOnEntry() async throws {
    let gate = BoundedRequestGate(operation: "multi-arrival")
    let waiters = (0..<4).map { _ in
      Task {
        try await gate.waitUntilEntered(timeout: .seconds(5))
      }
    }

    try await gate.waitForPendingArrivalWaiterCount(4)
    let enterTask = Task {
      try await gate.enterAndWait()
    }

    for waiter in waiters {
      try await waiter.value
    }
    #expect(await gate.pendingArrivalCount == 0)

    await gate.release()
    try await enterTask.value
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("waitUntilEntered throws descriptive timeout error when request never arrives")
  func timeoutWhenNoArrival() async throws {
    let timeout: Duration = .milliseconds(60)
    let gate = BoundedRequestGate(operation: "fleet-poll-timeout-op")

    do {
      try await gate.waitUntilEntered(timeout: timeout)
      Issue.record("Expected BoundedRequestGateError.timedOutWaitingForArrival")
    } catch let error as BoundedRequestGateError {
      #expect(
        error == .timedOutWaitingForArrival(operation: "fleet-poll-timeout-op", timeout: timeout)
      )
      #expect(error.description.contains("fleet-poll-timeout-op"))
    }
    #expect(await gate.pendingArrivalCount == 0)
  }

  @Test("Cancelling parked waitUntilEntered cleans up arrival waiter")
  func cancelParkedArrivalWaiter() async throws {
    let gate = BoundedRequestGate(operation: "cancel-arrival")
    let waitTask = Task {
      try await gate.waitUntilEntered(timeout: .seconds(5))
    }

    try await gate.waitForPendingArrivalWaiterCount(1)
    waitTask.cancel()

    await #expect(throws: CancellationError.self) {
      try await waitTask.value
    }
    #expect(await gate.pendingArrivalCount == 0)
  }

  @Test("Pre-cancelled waitUntilEntered throws immediately without parking")
  func preCancelledArrivalWaiter() async throws {
    let gate = BoundedRequestGate(operation: "precancelled-arrival")
    let waitTask = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await gate.waitUntilEntered(timeout: .seconds(5))
    }

    await #expect(throws: CancellationError.self) {
      try await waitTask.value
    }
    #expect(await gate.pendingArrivalCount == 0)
  }

  @Test("Cancelling parked enterAndWait cleans up release waiter")
  func cancelParkedReleaseWaiter() async throws {
    let gate = BoundedRequestGate(operation: "cancel-release")
    let enterTask = Task {
      try await gate.enterAndWait()
    }

    try await gate.waitUntilEntered(timeout: .seconds(2))
    try await gate.waitForPendingReleaseWaiterCount(1)
    enterTask.cancel()

    await #expect(throws: CancellationError.self) {
      try await enterTask.value
    }
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("Pre-cancelled enterAndWait still records arrival and throws CancellationError")
  func preCancelledReleaseWaiter() async throws {
    let gate = BoundedRequestGate(operation: "precancelled-release")
    let enterTask = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await gate.enterAndWait()
    }

    await #expect(throws: CancellationError.self) {
      try await enterTask.value
    }
    #expect(await gate.hasEntered == true)
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("enterAndWaitIgnoringCancellation stays parked until release despite cancellation")
  func uninterruptibleEntryIgnoresCancellationUntilReleased() async throws {
    let gate = BoundedRequestGate(operation: "late-response-sim")
    let enterTask = Task { () -> Bool in
      await gate.enterAndWaitIgnoringCancellation()
      return Task.isCancelled
    }

    try await gate.waitUntilEntered(timeout: .seconds(2))
    try await gate.waitForPendingReleaseWaiterCount(1)

    enterTask.cancel()
    try await Task.sleep(for: .milliseconds(30))
    #expect(await gate.pendingReleaseCount == 1)

    await gate.release()
    let wasCancelledAfterReturn = await enterTask.value
    #expect(wasCancelledAfterReturn == true)
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("Cancellation and release race terminates cleanly without leaks")
  func cancellationVsReleaseRace() async throws {
    for iteration in 0..<50 {
      let gate = BoundedRequestGate(operation: "race-\(iteration)")
      let enterTask = Task { () -> Result<Void, Error> in
        do {
          try await gate.enterAndWait()
          return .success(())
        } catch {
          return .failure(error)
        }
      }

      try await gate.waitUntilEntered(timeout: .seconds(2))
      try await gate.waitForPendingReleaseWaiterCount(1)

      await withTaskGroup(of: Void.self) { group in
        group.addTask {
          enterTask.cancel()
        }
        group.addTask {
          await gate.release()
        }
      }

      let result = await enterTask.value
      switch result {
      case .success:
        break
      case .failure(let error):
        #expect(error is CancellationError)
      }
      #expect(await gate.pendingReleaseCount == 0)
    }
  }
}
