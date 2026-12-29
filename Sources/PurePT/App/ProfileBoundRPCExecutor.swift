import Foundation
import PurePTCore

/// Centralizes profile-bound RPC execution and epoch validation across AppState subsystems.
@MainActor
final class ProfileBoundRPCExecutor {
  private(set) var connectionEpoch: Int = 0
  private(set) var syncedClientProfileEpoch: Int = 0
  private(set) var syncedClientProfileBinding: BackendProfileBinding?

  /// Advances the connection epoch and invalidates any previously synced profile binding.
  func advanceConnectionEpoch() -> Int {
    connectionEpoch += 1
    syncedClientProfileBinding = nil
    syncedClientProfileEpoch = 0
    return connectionEpoch
  }

  /// Records a verified backend profile binding when `epoch` matches the current connection epoch.
  @discardableResult
  func recordSync(binding: BackendProfileBinding, epoch: Int) -> Bool {
    guard epoch == connectionEpoch else { return false }
    syncedClientProfileBinding = binding
    syncedClientProfileEpoch = epoch
    return true
  }

  /// Clears the currently cached profile binding without advancing the connection epoch.
  func invalidateSync() {
    syncedClientProfileBinding = nil
    syncedClientProfileEpoch = 0
  }

  /// Returns true when the given epoch, client instance, and profile match the synced binding.
  func isBindingValid(
    for epoch: Int,
    client: any TorrentBackend,
    selectedProfileID: UUID
  ) -> Bool {
    guard epoch == connectionEpoch,
      syncedClientProfileEpoch == epoch,
      let binding = syncedClientProfileBinding
    else {
      return false
    }
    return binding.backendID == UInt(bitPattern: ObjectIdentifier(client))
      && binding.expectedProfileID == selectedProfileID
  }

  /// Builds a cancellation- and epoch-aware freshness predicate for deferred operations.
  func makeCurrentCheck(
    for epoch: Int,
    extra: @escaping @MainActor () -> Bool = { true }
  ) -> @MainActor () -> Bool {
    { [weak self] in
      guard let self else { return false }
      return !Task.isCancelled && self.connectionEpoch == epoch && extra()
    }
  }

  /// Builds a submission eligibility guard combining epoch, connection state, and custom checks.
  func makeSubmissionGuard(
    for epoch: Int,
    isConnected: @escaping @MainActor () -> Bool,
    extra: @escaping @MainActor () -> Bool = { true }
  ) -> TorrentAddCheck {
    { @MainActor [weak self] in
      guard let self else { return false }
      return !Task.isCancelled && self.connectionEpoch == epoch && isConnected() && extra()
    }
  }

  /// Executes an RPC closure bound to the verified profile snapshot and monotonic epoch.
  func execute<T: Sendable>(
    for epoch: Int,
    client: any TorrentBackend,
    selectedProfileID: UUID,
    isCurrent: () -> Bool = { true },
    canSubmit: (@Sendable () async -> Bool)? = nil,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    guard !Task.isCancelled else { throw CancellationError() }
    guard isCurrent() else {
      throw CancellationError()
    }
    guard epoch == connectionEpoch,
      syncedClientProfileEpoch == epoch,
      let binding = syncedClientProfileBinding,
      binding.backendID == UInt(bitPattern: ObjectIdentifier(client)),
      binding.expectedProfileID == selectedProfileID
    else {
      throw TransmissionRPCError.profileChanged
    }
    return try await Self.runBound(
      binding: binding,
      client: client,
      canSubmit: canSubmit,
      operation: operation
    )
  }

  /// Runs an async operation inside the given `BackendProfileBinding` task-local scope.
  nonisolated static func runBound<T: Sendable>(
    binding: BackendProfileBinding,
    client: any TorrentBackend,
    canSubmit: (@Sendable () async -> Bool)? = nil,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    try await BackendProfileBinding.withBinding(binding) {
      if let canSubmit {
        return try await BackendProfileBinding.withSubmissionCheck(canSubmit) {
          try await operation(client)
        }
      }
      return try await operation(client)
    }
  }
}
