import Foundation
import OSLog
import PurePTCore

extension AppState {
  /// Returns a cancellation- and epoch-aware freshness predicate for deferred operations.
  func makeCurrentCheck(
    for epoch: Int,
    extra: @escaping @MainActor () -> Bool = { true }
  ) -> @MainActor () -> Bool {
    rpcExecutor.makeCurrentCheck(for: epoch, extra: extra)
  }

  /// Returns a submission eligibility guard combining epoch, connection state, and custom checks.
  func makeSubmissionGuard(
    for epoch: Int,
    extra: @escaping @MainActor () -> Bool = { true }
  ) -> TorrentAddCheck {
    rpcExecutor.makeSubmissionGuard(
      for: epoch,
      isConnected: { [weak self] in
        self?.connectionState.isConnected ?? false
      },
      extra: extra
    )
  }

  func syncClientProfileIfNeeded(for epoch: Int) async -> Bool {
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    let targetProfile = selectedProfile
    guard !restoreSafetyHold.isProfileHeld(targetProfile.id) else { return false }
    if rpcExecutor.isBindingValid(for: epoch, client: client, selectedProfileID: targetProfile.id),
      let binding = rpcExecutor.syncedClientProfileBinding
    {
      let activeClient = client
      let liveSnapshot = await activeClient.profileSnapshot
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      if binding.backendID == UInt(bitPattern: ObjectIdentifier(client)),
        liveSnapshot.profile.id == binding.expectedProfileID,
        liveSnapshot.epoch == binding.expectedEpoch,
        !Self.connectionOrCredentialsChanged(from: liveSnapshot.profile, to: targetProfile)
      {
        return true
      }
    }

    if client.engineKind != targetProfile.engine {
      client = makeBackend(for: targetProfile)
    }
    let activeClient = client
    let backendID = UInt(bitPattern: ObjectIdentifier(activeClient))
    await activeClient.updateProfile(targetProfile)
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    var snapshot = await activeClient.profileSnapshot
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    if snapshot.profile != targetProfile {
      await activeClient.updateProfile(targetProfile)
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      snapshot = await activeClient.profileSnapshot
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    }
    guard snapshot.profile.id == targetProfile.id,
      !Self.connectionOrCredentialsChanged(from: snapshot.profile, to: targetProfile)
    else {
      rpcExecutor.invalidateSync()
      return false
    }
    return rpcExecutor.recordSync(
      binding: BackendProfileBinding(
        backendID: backendID,
        expectedProfileID: snapshot.profile.id,
        expectedEpoch: snapshot.epoch
      ),
      epoch: epoch
    )
  }

  func withBoundClient<T: Sendable>(
    for epoch: Int,
    isCurrent: () -> Bool = { true },
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    guard !restoreSafetyHold.isProfileHeld(selectedProfileID) else { throw CancellationError() }
    return try await rpcExecutor.execute(
      for: epoch,
      client: client,
      selectedProfileID: selectedProfile.id,
      isCurrent: isCurrent,
      operation: operation
    )
  }

  nonisolated static func runBound<T: Sendable>(
    binding: BackendProfileBinding,
    client: any TorrentBackend,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    try await ProfileBoundRPCExecutor.runBound(
      binding: binding,
      client: client,
      operation: operation
    )
  }

  func isDeltaSyncAgeExceeded(at now: Date) -> Bool {
    guard let lastSuccessfulSyncAt else { return true }
    let elapsed = now.timeIntervalSince(lastSuccessfulSyncAt)
    return elapsed > Self.maxDeltaSyncAge || elapsed < 0
  }

  static func isCancellationError(_ error: Error) -> Bool {
    if Task.isCancelled || error is CancellationError {
      return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
      return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
  }

  static func isCancellationOrProfileChange(_ error: Error) -> Bool {
    if isCancellationError(error) {
      return true
    }
    if case TransmissionRPCError.profileChanged = error {
      return true
    }
    return false
  }

  static func connectionOrCredentialsChanged(
    from previous: ServerProfile?,
    to updated: ServerProfile
  ) -> Bool {
    guard let previous else { return true }
    return !previous.matchesConnection(of: updated)
      || previous.rpcURL != updated.rpcURL
      || previous.host != updated.host
      || previous.port != updated.port
      || previous.rpcPath != updated.rpcPath
      || previous.useHTTPS != updated.useHTTPS
  }
}
