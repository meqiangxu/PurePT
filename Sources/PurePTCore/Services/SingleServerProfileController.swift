import Foundation

/// Specifies whether a save creates, updates in place, or replaces the single configured server.
public enum SingleServerSaveMode: Equatable, Sendable {
  /// Adds the first server profile.
  case add
  /// Updates the existing server profile in place while preserving its UUID and optional password.
  case edit(existingID: UUID)
  /// Creates a new server profile and removes the previous one only after verification and save.
  case replace(existingID: UUID)
}

/// Errors returned when validating, testing, or persisting a single server configuration.
public enum SingleServerSaveError: LocalizedError, Equatable, Sendable {
  /// Draft validation failed before contacting the network or touching persistence.
  case validation(ServerEndpointValidationError)
  /// Connectivity verification failed; existing saved server remains unchanged.
  case connectionFailed(ServerConnectionDiagnosis)
  /// Keychain or `UserDefaults` persistence failed; existing saved server remains unchanged.
  case persistenceFailed(String)

  /// Localized, redacted error description safe for alerts and logs.
  public var errorDescription: String? {
    switch self {
    case .validation(let error):
      return error.errorDescription
    case .connectionFailed(let diagnosis):
      return diagnosis.message
    case .persistenceFailed(let detail):
      return detail
    }
  }
}

/// Snapshot of the single persisted server hydrated with local Keychain status.
public struct SavedServerState: Equatable, Sendable {
  /// Active server profile metadata (password hydrated in memory only).
  public let profile: ServerProfile
  /// Whether a password is saved in local Keychain for this profile.
  public let hasStoredPassword: Bool
  /// Optional redacted warning if Keychain credentials failed to load on launch.
  public let credentialLoadWarning: String?
  /// Redacted display name that leaves the editable profile unchanged.
  public var redactedName: String {
    MobileTorrentImporter.displayText(profile.name, secrets: [profile.password])
  }

  /// Strictly redacted RPC/API endpoint display string.
  public let redactedEndpoint: String

  /// Creates a saved server state snapshot.
  public init(
    profile: ServerProfile,
    hasStoredPassword: Bool,
    credentialLoadWarning: String? = nil,
    redactedEndpoint: String? = nil
  ) {
    self.profile = profile
    self.hasStoredPassword = hasStoredPassword
    self.credentialLoadWarning = credentialLoadWarning
    self.redactedEndpoint = redactedEndpoint ?? profile.redactedRPCEndpoint
  }
}

/// Successful result of saving a server configuration.
public struct SavedServerResult: Equatable, Sendable {
  /// Persisted server state snapshot.
  public let state: SavedServerState
  /// Connectivity summary when verification ran as part of saving.
  public let summary: ServerConnectionTestSummary?

  /// Creates a saved server result.
  public init(state: SavedServerState, summary: ServerConnectionTestSummary?) {
    self.state = state
    self.summary = summary
  }
}

/// Outcome of loading the single persisted server on app launch or reload.
public enum SingleServerLoadOutcome: Equatable, Sendable {
  /// No server has been configured yet.
  case empty
  /// A persisted server profile was loaded.
  case loaded(SavedServerState)
  /// Persisted profile JSON was corrupt; store was left untouched (fail-closed).
  case corruptStore(String)
}

/// Outcome of loading all saved server profiles alongside the currently selected server.
public enum SavedServerInventoryOutcome: Equatable, Sendable {
  /// No server has been configured yet.
  case empty
  /// One or more persisted server profiles were loaded.
  case loaded(active: SavedServerState, allProfiles: [SavedServerState])
  /// Persisted profile JSON was corrupt; store was left untouched (fail-closed).
  case corruptStore(String)
}

/// Manages single-server CRUD, connectivity verification, and Keychain-separated persistence.
public struct SingleServerProfileController: Sendable {
  /// Shared `PurePTStore` persisting metadata in `UserDefaults` and passwords in Keychain.
  public let store: PurePTStore
  /// Factory providing the `RPCTransport` for an engine (default keeps TLS validation enabled).
  public let transportFactory: @Sendable (ServerProfile) -> any RPCTransport
  /// Factory creating the concrete `TorrentBackend` wrapping the supplied transport.
  public let backendFactory: @Sendable (ServerProfile, any RPCTransport) -> any TorrentBackend
  /// Prober checking whether OS Local Network permission blocked a LAN connection.
  public let localNetworkProber: any LocalNetworkPermissionProbing
  /// Per-request timeout used during connectivity tests.
  public let requestTimeout: TimeInterval

  /// Creates a controller reusing `PurePTStore` and both existing RPC client backends.
  public init(
    store: PurePTStore,
    transportFactory: @escaping @Sendable (ServerProfile) -> any RPCTransport =
      SingleServerProfileController.defaultTransport(for:),
    backendFactory: @escaping @Sendable (ServerProfile, any RPCTransport) -> any TorrentBackend = {
      profile, transport in
      TorrentBackendFactory.makeBackend(profile: profile, transport: transport)
    },
    localNetworkProber: any LocalNetworkPermissionProbing = SystemLocalNetworkPermissionProber(),
    requestTimeout: TimeInterval = 10
  ) {
    self.store = store
    self.transportFactory = transportFactory
    self.backendFactory = backendFactory
    self.localNetworkProber = localNetworkProber
    self.requestTimeout = requestTimeout
  }

  /// Returns the default `URLSession` for `profile.engine` with TLS certificate validation enabled.
  public static func defaultTransport(for profile: ServerProfile) -> any RPCTransport {
    switch profile.engine {
    case .transmission:
      return TransmissionRPCClient.defaultSession
    case .qbittorrent:
      return QBittorrentBackend.defaultSession
    }
  }

  /// Loads the persisted server profile and hydrates its Keychain credential without defaults.
  public func loadSavedServer() -> SingleServerLoadOutcome {
    switch loadAllSavedServers() {
    case .empty:
      return .empty
    case .loaded(let active, _):
      return .loaded(active)
    case .corruptStore(let detail):
      return .corruptStore(detail)
    }
  }

  /// Loads every persisted server profile and hydrates local Keychain status without defaults.
  public func loadAllSavedServers() -> SavedServerInventoryOutcome {
    store.retryReplacementCleanup()
    let result: ProfileLoadResult
    do {
      try store.recoverMembershipChange()
      try store.recoverPendingEdit(requireCleanup: false)
      result = try store.loadPersistedProfilesWithCredentials()
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .corruptStore(SensitiveTextRedactor.redactSensitiveText(rawDetail))
    }

    guard !result.profiles.isEmpty else {
      return .empty
    }

    let states = result.profiles.map { buildSavedServerState(for: $0, in: result) }
    let activeID = store.activeProfileID(in: result.profiles)
    let active = states.first(where: { $0.profile.id == activeID }) ?? states[0]
    return .loaded(active: active, allProfiles: states)
  }

  /// Switches the active server profile without deleting or modifying other saved profiles.
  public func selectActiveServer(id: UUID) throws -> SavedServerState {
    let matched = try store.selectStoredProfile(id: id)
    let result = try store.loadPersistedProfilesWithCredentials()
    let hydrated = result.profiles.first(where: { $0.id == matched.id }) ?? matched
    return buildSavedServerState(for: hydrated, in: result)
  }

  /// Validates, optionally verifies, and appends an additional server profile (Pro).
  ///
  /// Inherit the caller's isolation so a preverified append and publication in the shell
  /// cannot interleave with another window changing the selected profile.
  public func saveAdditionalServer(
    draft: ServerEndpointDraft,
    verifyConnection: Bool = true,
    usedStubBackend: Bool = false,
    isolation: isolated (any Actor)? = #isolation
  ) async -> Result<SavedServerResult, SingleServerSaveError> {
    let candidate: ServerProfile
    do {
      var addDraft = draft
      addDraft.credentialMode = .replace
      candidate = try addDraft.buildProfile(id: UUID(), preservedPassword: nil)
    } catch let error as ServerEndpointValidationError {
      return .failure(.validation(error))
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failure(.persistenceFailed(SensitiveTextRedactor.redactSensitiveText(rawDetail)))
    }

    let summary: ServerConnectionTestSummary?
    if verifyConnection {
      switch await testConnection(profile: candidate, usedStubBackend: usedStubBackend) {
      case .success(let probeSummary):
        summary = probeSummary
      case .failure(let diagnosis):
        return .failure(.connectionFailed(diagnosis))
      }
    } else {
      summary = nil
    }

    do {
      try store.appendServerProfile(candidate)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failure(
        .persistenceFailed(
          ServerConnectionErrorClassifier.redact(rawDetail, secrets: [candidate.password])
        )
      )
    }

    let hasStoredPassword: Bool
    if !candidate.password.isEmpty {
      hasStoredPassword = true
    } else {
      hasStoredPassword = (try? store.hasStoredCredential(for: candidate.id)) ?? false
    }

    return .success(
      SavedServerResult(
        state: SavedServerState(profile: candidate, hasStoredPassword: hasStoredPassword),
        summary: summary
      )
    )
  }

  private func buildSavedServerState(
    for profile: ServerProfile,
    in result: ProfileLoadResult
  ) -> SavedServerState {
    let failedCredentialLoad = result.failedLoadIDs.contains(profile.id)
    let hasStoredPassword: Bool
    if !profile.password.isEmpty {
      hasStoredPassword = true
    } else if failedCredentialLoad {
      hasStoredPassword = true
    } else {
      hasStoredPassword = (try? store.hasStoredCredential(for: profile.id)) ?? false
    }

    let warning: String?
    if failedCredentialLoad {
      if let failure = result.failedLoadsByID[profile.id] {
        warning = failure.redactedMessage
      } else {
        warning = L10n.string(
          "Saved password could not be read from local Keychain. Re-enter credentials or retry."
        )
      }
    } else {
      warning = nil
    }

    return SavedServerState(
      profile: profile,
      hasStoredPassword: hasStoredPassword,
      credentialLoadWarning: warning
    )
  }

  /// Tests connectivity to `profile` using its real RPC backend and classifies failures.
  public func testConnection(
    profile: ServerProfile,
    usedStubBackend: Bool = false
  ) async -> Result<ServerConnectionTestSummary, ServerConnectionDiagnosis> {
    let capturingTransport = CapturingRPCTransport(wrapping: transportFactory(profile))
    let backend = backendFactory(profile, capturingTransport)
    let redactedEndpoint = profile.redactedRPCEndpoint

    do {
      var session = try await DaemonSafetyOperations.readSafetySession(
        using: backend, timeout: requestTimeout)
      let observed = await backend.sessionSyncState
      _ = capturingTransport.consumeLastTransportError()
      let stats = try await backend.getSessionStats(timeout: requestTimeout)
      // A successful stats retry may have switched daemon sessions.
      if await backend.sessionSyncState != observed {
        _ = capturingTransport.consumeLastTransportError()
        session = try await DaemonSafetyOperations.readSafetySession(
          using: backend, timeout: requestTimeout)
      }
      let ptSafeAssessment = PTSafeModeEvaluator.evaluate(
        session: session,
        capabilities: backend.capabilities,
        engine: profile.engine,
        policyEnabled: store.isPTSafeModeEnabled(),
        checkedAt: Date()
      )
      let summary = ServerConnectionTestSummary(
        serverName: profile.name,
        engine: profile.engine,
        redactedEndpoint: redactedEndpoint,
        daemonVersion: session.version.isEmpty ? L10n.string("Unknown") : session.version,
        isPTSafe: ptSafeAssessment.isVerified,
        activeTorrentCount: stats.activeTorrentCount,
        totalTorrentCount: stats.torrentCount,
        usedStubBackend: usedStubBackend,
        ptSafeAssessment: ptSafeAssessment
      )
      return .success(summary)
    } catch {
      let rawTransportError = capturingTransport.recordedTransportError
      let localNetworkStatus: LocalNetworkAccessStatus
      if ServerConnectionErrorClassifier.shouldProbeLocalNetwork(
        for: error,
        rawTransportError: rawTransportError,
        profile: profile
      ) {
        localNetworkStatus = await localNetworkProber.checkLocalNetworkAccess(
          host: profile.host,
          port: profile.port
        )
      } else {
        localNetworkStatus = .unknown
      }

      let diagnosis = ServerConnectionErrorClassifier.classify(
        error: error,
        rawTransportError: rawTransportError,
        profile: profile,
        localNetworkStatus: localNetworkStatus
      )
      return .failure(diagnosis)
    }
  }

  /// Validates and tests a draft server without mutating `UserDefaults` or Keychain.
  public func testConnection(
    draft: ServerEndpointDraft,
    mode: SingleServerSaveMode = .add,
    existingProfile: ServerProfile? = nil,
    usedStubBackend: Bool = false
  ) async -> Result<ServerConnectionTestSummary, SingleServerSaveError> {
    let candidate: ServerProfile
    do {
      candidate = try buildCandidateProfile(
        from: draft,
        mode: mode,
        existingProfile: existingProfile
      )
    } catch let error as ServerEndpointValidationError {
      return .failure(.validation(error))
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failure(.persistenceFailed(SensitiveTextRedactor.redactSensitiveText(rawDetail)))
    }

    switch await testConnection(profile: candidate, usedStubBackend: usedStubBackend) {
    case .success(let summary):
      return .success(summary)
    case .failure(let diagnosis):
      return .failure(.connectionFailed(diagnosis))
    }
  }

  /// Validates, optionally verifies connectivity, and persists the server configuration.
  ///
  /// When validation, connectivity verification, or Keychain/metadata persistence fails, any
  /// existing working profile and its Keychain credential remain intact.
  public func saveServer(
    draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    existingProfile: ServerProfile? = nil,
    verifyConnection: Bool = true,
    usedStubBackend: Bool = false
  ) async -> Result<SavedServerResult, SingleServerSaveError> {
    let candidate: ServerProfile
    let credentialUpdate: ProfileCredentialUpdate
    let snapshot: ServerProfile?
    do {
      switch mode {
      case .add:
        snapshot = nil
      case .edit(let id), .replace(let id):
        snapshot = try existingProfile ?? store.resolveProfile(id: id)
      }
      candidate = try buildCandidateProfile(
        from: draft, mode: mode, existingProfile: snapshot)
      switch mode {
      case .add, .replace:
        credentialUpdate = .set
      case .edit:
        credentialUpdate = draft.storeCredentialUpdate
      }
    } catch let error as ServerEndpointValidationError {
      return .failure(.validation(error))
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failure(.persistenceFailed(SensitiveTextRedactor.redactSensitiveText(rawDetail)))
    }

    let summary: ServerConnectionTestSummary?
    if verifyConnection {
      switch await testConnection(profile: candidate, usedStubBackend: usedStubBackend) {
      case .success(let probeSummary):
        summary = probeSummary
      case .failure(let diagnosis):
        return .failure(.connectionFailed(diagnosis))
      }
    } else {
      summary = nil
    }

    do {
      try store.saveSingleServer(
        candidate, mode: mode, existingProfile: snapshot, credentialUpdate: credentialUpdate)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failure(
        .persistenceFailed(
          ServerConnectionErrorClassifier.redact(
            rawDetail, secrets: [candidate.password, snapshot?.password ?? ""])
        )
      )
    }

    let hasStoredPassword: Bool
    if !candidate.password.isEmpty {
      hasStoredPassword = true
    } else {
      hasStoredPassword = (try? store.hasStoredCredential(for: candidate.id)) ?? false
    }

    return .success(
      SavedServerResult(
        state: SavedServerState(
          profile: candidate,
          hasStoredPassword: hasStoredPassword
        ),
        summary: summary
      )
    )
  }

  /// Removes the saved server profile and strictly deletes only its associated Keychain password.
  public func removeServer(id: UUID) throws {
    try store.deleteProfileRemovingCredentialStrict(id: id)
  }

  private func buildCandidateProfile(
    from draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    existingProfile: ServerProfile?
  ) throws -> ServerProfile {
    switch mode {
    case .add:
      var addDraft = draft
      addDraft.credentialMode = .replace
      return try addDraft.buildProfile(id: UUID(), preservedPassword: nil)

    case .replace(let existingID):
      var newID = UUID()
      while newID == existingID {
        newID = UUID()
      }
      var replaceDraft = draft
      replaceDraft.credentialMode = .replace
      return try replaceDraft.buildProfile(id: newID, preservedPassword: nil)

    case .edit(let existingID):
      let preservedPassword: String?
      if draft.credentialMode == .keepExisting {
        // Empty is a valid snapshot. Never borrow a later password for an older draft.
        if let existing = existingProfile, existing.id == existingID {
          preservedPassword = existing.password
        } else {
          preservedPassword = try store.resolveProfile(id: existingID).password
        }
      } else {
        preservedPassword = nil
      }
      return try draft.buildProfile(id: existingID, preservedPassword: preservedPassword)
    }
  }
}
