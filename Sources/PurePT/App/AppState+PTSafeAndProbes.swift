import Foundation
import OSLog
import PurePTCore

extension AppState {
  // MARK: - PT Safe Mode Guard

  @discardableResult
  func enforcePTSafeModeIfNeeded(
    announceIfChanged: Bool = true,
    requireConnected: Bool = true
  ) async -> Bool {
    await enforcePTSafeModeWithSession(
      announceIfChanged: announceIfChanged,
      requireConnected: requireConnected
    ).isSafe
  }

  func enforcePTSafeModeWithSession(
    announceIfChanged: Bool = true,
    requireConnected: Bool = true
  ) async -> (isSafe: Bool, session: SessionConfig?) {
    if requireConnected {
      guard connectionState.isConnected else { return (false, nil) }
    }
    let epoch = connectionEpoch
    let sessionGenAtStart = sessionConfigGeneration
    guard await syncClientProfileIfNeeded(for: epoch) else { return (false, nil) }
    do {
      let currentConfig = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return (false, nil) }
      var didChangeConfig = false
      if sessionGenAtStart == sessionConfigGeneration {
        didChangeConfig = (sessionConfig != currentConfig)
        sessionConfigGeneration += 1
        sessionConfig = currentConfig
      }

      if !currentConfig.isPTSafe {
        let previouslyEnabled = currentConfig.unsafeProtocols
        sessionConfigGeneration += 1
        let mutationGen = sessionConfigGeneration
        try await withBoundClient(for: epoch) { client in
          try await client.enforcePTSafeMode()
        }
        guard epoch == connectionEpoch else { return (false, nil) }
        let verified = try await withBoundClient(for: epoch) { client in
          try await client.getSession()
        }
        guard epoch == connectionEpoch else { return (false, nil) }
        if mutationGen == sessionConfigGeneration {
          if sessionConfig != verified {
            didChangeConfig = true
          }
          sessionConfigGeneration += 1
          sessionConfig = verified
        }
        if didChangeConfig {
          publishWidgetSnapshotIfNeeded(forceImmediate: true)
        }

        if announceIfChanged {
          if verified.isPTSafe {
            showNotice(
              L10n.format(
                "PT Safe Mode locked: disabled %@",
                previouslyEnabled.joined(separator: ", ")
              ),
              style: .success
            )
          } else {
            showNotice(
              L10n.format(
                "Daemon still reports %@ enabled",
                verified.unsafeProtocols.joined(separator: ", ")
              ),
              style: .warning
            )
          }
        }
        return (verified.isPTSafe, verified)
      }
      if didChangeConfig {
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
      return (true, currentConfig)
    } catch {
      guard epoch == connectionEpoch else { return (false, nil) }
      if Self.isCancellationOrProfileChange(error) {
        return (false, nil)
      }
      recordRPCError(error)
      if announceIfChanged {
        let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        showNotice(
          L10n.format("Could not enforce PT Safe Mode: %@", redacted),
          style: .error
        )
      }
      return (false, nil)
    }
  }

  func verifyOrEnforcePTSafeModeForActiveTransfer(epoch: Int) async -> Bool {
    await verifyOrEnforcePTSafeModeForActiveTransferWithSession(epoch: epoch).isSafe
  }

  func verifyOrEnforcePTSafeModeForActiveTransferWithSession(
    epoch: Int
  ) async -> (isSafe: Bool, session: SessionConfig?) {
    guard ptSafeModeEnabled else { return (true, nil) }
    let result = await enforcePTSafeModeWithSession(
      announceIfChanged: false,
      requireConnected: false
    )
    guard epoch == connectionEpoch else { return (false, nil) }
    return result
  }

  func blockedResumeNoticeMessage() -> String {
    if let unsafe = sessionConfig?.unsafeProtocols, !unsafe.isEmpty {
      return L10n.format(
        "Blocked resuming torrents because PT Safe Mode could not disable %@.",
        unsafe.joined(separator: ", ")
      )
    }
    return L10n.string("Blocked resuming torrents because PT Safe Mode could not be verified.")
  }

  func enforcePTSafeModeNow() async {
    let epoch = connectionEpoch
    sessionConfigGeneration += 1
    let mutationGen = sessionConfigGeneration
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.enforcePTSafeMode()
      }
      guard epoch == connectionEpoch else { return }
      let verified = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return }
      if mutationGen == sessionConfigGeneration {
        sessionConfigGeneration += 1
        sessionConfig = verified
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
      if verified.isPTSafe {
        showNotice(
          L10n.string("PT Safe Mode active: DHT, PEX, and LPD are disabled."),
          style: .success
        )
        await flushPendingAutoAddTorrentsIfNeeded()
      } else {
        showNotice(
          L10n.format(
            "Warning: %@ still enabled.",
            verified.unsafeProtocols.joined(separator: ", ")
          ),
          style: .warning
        )
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Failed to update daemon settings: %@", redacted),
        style: .error
      )
    }
  }

  // MARK: - Port Reachability & Disk Space

  func schedulePortReachabilityCheck() {
    guard connectionState.isConnected, portTestTask == nil else { return }
    portTestGeneration += 1
    let generation = portTestGeneration
    portTestTask = Task { [weak self] in
      guard let self else { return }
      await self.performPortReachabilityCheck(generation: generation)
    }
  }

  func testPortReachability() async {
    guard connectionState.isConnected else { return }
    portTestTask?.cancel()
    portTestGeneration += 1
    let generation = portTestGeneration
    let task = Task { [weak self] in
      guard let self else { return }
      await self.performPortReachabilityCheck(generation: generation)
    }
    portTestTask = task
    await task.value
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    let result = try await withBoundClient(for: epoch) { client in
      try await client.getFreeSpace(path: path)
    }
    guard epoch == connectionEpoch else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    return result
  }

  private func performPortReachabilityCheck(generation: Int) async {
    let epoch = connectionEpoch
    guard !Task.isCancelled,
      epoch == connectionEpoch,
      generation == portTestGeneration,
      connectionState.isConnected
    else {
      return
    }

    let checkedPort = sessionConfig?.peerPort
    portReachability = .testing
    defer {
      if generation == portTestGeneration {
        portTestTask = nil
        if portReachability.isTesting {
          portReachability = nonTestingPortReachability
        }
      }
    }

    do {
      guard await syncClientProfileIfNeeded(for: epoch), generation == portTestGeneration else {
        return
      }
      let isOpen = try await withBoundClient(for: epoch) { client in
        try await client.portTest()
      }
      guard !Task.isCancelled, epoch == connectionEpoch, generation == portTestGeneration else {
        return
      }
      let resolved: PortReachability = isOpen ? .open : .closed
      let now = nowProvider()
      lastTestedPeerPort = checkedPort
      lastPortTestedAt = now
      nonTestingPortReachability = resolved
      portReachability = resolved
      if let portEvent = pushEventTracker.recordPortReachability(
        resolved,
        peerPort: checkedPort,
        serverID: selectedProfile.id,
        profileName: selectedProfile.name,
        settings: pushNotificationSettings,
        now: now
      ) {
        enqueuePushEvents([portEvent])
      }
    } catch {
      guard !Task.isCancelled, epoch == connectionEpoch, generation == portTestGeneration else {
        return
      }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let message = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      recordRPCError(error)
      let resolved: PortReachability = .failed(message)
      lastTestedPeerPort = checkedPort
      nonTestingPortReachability = resolved
      portReachability = resolved
    }
  }

  func cancelInFlightPortTest() {
    portTestTask?.cancel()
    portTestTask = nil
    portTestGeneration += 1
    if portReachability.isTesting {
      portReachability = nonTestingPortReachability
    }
  }

  func resetPortReachability() {
    portTestTask?.cancel()
    portTestTask = nil
    portTestGeneration += 1
    nonTestingPortReachability = .unknown
    portReachability = .unknown
    lastPortTestedAt = nil
    lastTestedPeerPort = nil
  }

}
