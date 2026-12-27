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
    let rawEndpoint = profile.rpcURL?.absoluteString ?? profile.displayAddress
    self.redactedEndpoint =
      redactedEndpoint
      ?? ServerConnectionErrorClassifier.redact(rawEndpoint, secrets: [profile.password])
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
    let result: ProfileLoadResult
    do {
      result = try store.loadPersistedProfilesWithCredentials()
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .corruptStore(SensitiveTextRedactor.redactSensitiveText(rawDetail))
    }

    guard !result.profiles.isEmpty else {
      return .empty
    }

    let activeID = store.activeProfileID(in: result.profiles)
    let profile = result.profiles.first(where: { $0.id == activeID }) ?? result.profiles[0]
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
      warning = L10n.string(
        "Saved password could not be read from local Keychain. Re-enter credentials or retry."
      )
    } else {
      warning = nil
    }

    return .loaded(
      SavedServerState(
        profile: profile,
        hasStoredPassword: hasStoredPassword,
        credentialLoadWarning: warning
      )
    )
  }

  /// Tests connectivity to `profile` using its real RPC backend and classifies failures.
  public func testConnection(
    profile: ServerProfile,
    usedStubBackend: Bool = false
  ) async -> Result<ServerConnectionTestSummary, ServerConnectionDiagnosis> {
    let capturingTransport = CapturingRPCTransport(wrapping: transportFactory(profile))
    let backend = backendFactory(profile, capturingTransport)
    let redactedEndpoint = ServerConnectionErrorClassifier.redact(
      profile.rpcURL?.absoluteString ?? profile.displayAddress,
      secrets: [profile.password]
    )

    do {
      let session = try await backend.getSession(timeout: requestTimeout)
      _ = capturingTransport.consumeLastTransportError()
      let stats = try await backend.getSessionStats(timeout: requestTimeout)
      let isPTSafe = !session.dhtEnabled && !session.pexEnabled && !session.lpdEnabled
      let summary = ServerConnectionTestSummary(
        serverName: profile.name,
        engine: profile.engine,
        redactedEndpoint: redactedEndpoint,
        daemonVersion: session.version.isEmpty ? L10n.string("Unknown") : session.version,
        isPTSafe: isPTSafe,
        activeTorrentCount: stats.activeTorrentCount,
        totalTorrentCount: stats.torrentCount,
        usedStubBackend: usedStubBackend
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
    do {
      candidate = try buildCandidateProfile(
        from: draft,
        mode: mode,
        existingProfile: existingProfile
      )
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
      try store.upsertProfile(candidate, credentialUpdate: credentialUpdate)
      store.setSelectedProfileID(candidate.id)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failure(
        .persistenceFailed(
          ServerConnectionErrorClassifier.redact(rawDetail, secrets: [candidate.password])
        )
      )
    }

    if case .replace(let previousID) = mode, previousID != candidate.id {
      do {
        try store.deleteProfileRemovingCredentialStrict(id: previousID)
      } catch PurePTStoreError.profileNotFound {
        // Previous profile was already removed outside this controller.
      } catch {
        // Attempt rollback of the newly inserted profile so we do not leave two servers saved,
        // and always restore selection to the original working profile even if rollback fails.
        store.setSelectedProfileID(previousID)
        let primaryDetail =
          (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        var combinedDetail = primaryDetail
        do {
          try store.deleteProfileRemovingCredentialStrict(id: candidate.id)
        } catch {
          let rollbackDetail =
            (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
          combinedDetail = L10n.format(
            "%@ (Rollback also failed: %@)",
            primaryDetail,
            rollbackDetail
          )
        }
        return .failure(
          .persistenceFailed(
            ServerConnectionErrorClassifier.redact(combinedDetail, secrets: [candidate.password])
          )
        )
      }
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
        if let existing = existingProfile, existing.id == existingID, !existing.password.isEmpty {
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
