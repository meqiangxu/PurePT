import Foundation
import PurePTCore

/// Read-only outcome of testing an imported server connection after saving.
struct ImportedConnectionProbeResult: Equatable, Sendable {
  let succeeded: Bool
  let engine: EngineKind
  let daemonVersion: String?
  let isPTSafe: Bool?
  let unsafeProtocols: [String]
  let torrentCount: Int?
  let redactedMessage: String

  var summaryText: String {
    guard succeeded else { return redactedMessage }
    let version = (daemonVersion?.isEmpty == false) ? (daemonVersion ?? "") : L10n.string("Unknown")
    let safety: String
    if isPTSafe == true {
      safety = L10n.string("PT Safe")
    } else if !unsafeProtocols.isEmpty {
      safety = L10n.format("Unsafe: %@", unsafeProtocols.joined(separator: ", "))
    } else {
      safety = L10n.string("Safety unknown")
    }
    if let torrentCount {
      return L10n.format(
        "Connected · %@ %@ · %@ · %lld torrent(s) intact",
        engine.displayName,
        version,
        safety,
        Int64(torrentCount)
      )
    }
    return L10n.format(
      "Connected · %@ %@ · %@",
      engine.displayName,
      version,
      safety
    )
  }
}

extension AppState {
  // MARK: - Existing Server Connection Import (#381)

  /// Saves only confirmed rows from an offline connection list preview without side effects.
  ///
  /// Keeps `selectedProfileID`, monitoring flags, automation settings, and daemon state unchanged,
  /// and reconciles `FleetMonitor` after committed alias updates so active monitoring continues.
  @discardableResult
  func importConnectionList(
    preview: ServerConnectionImportPreview,
    decisions: [Int: ServerConnectionRowDecision],
    saveProfilesOverride: (([ServerProfile], Set<UUID>) throws -> Void)? = nil
  ) -> ServerConnectionImportResult {
    // Fail closed if document-level errors exist (invalid schemaVersion or root secrets).
    guard preview.globalErrors.isEmpty else {
      let rejectedRows = preview.rows.map { row in
        ServerConnectionImportRowResult(
          rowIndex: row.rowIndex,
          displayName: row.displayName,
          redactedEndpoint: nil,
          outcome: .skippedInvalid
        )
      }
      return ServerConnectionImportResult(rows: rejectedRows)
    }

    var results: [ServerConnectionImportRowResult] = []
    results.reserveCapacity(preview.rows.count)
    var savedKeysInBatch: Set<String> = []
    var didSaveAlias = false

    for row in preview.rows {
      if case .invalid = row.classification {
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: nil,
            outcome: .skippedInvalid
          )
        )
        continue
      }

      guard let candidate = row.candidate else {
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: nil,
            outcome: .skippedInvalid
          )
        )
        continue
      }

      guard let decision = decisions[row.rowIndex], decision.action != .skip else {
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: candidate.redactedEndpoint,
            outcome: .skipped
          )
        )
        continue
      }

      if case .alreadyPresent = row.classification {
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: candidate.redactedEndpoint,
            outcome: .skippedAlreadyPresent
          )
        )
        continue
      }

      let batchKey = "\(candidate.engine.rawValue)\0\(candidate.canonicalComparisonKey)"
      switch decision.action {
      case .skip:
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: candidate.redactedEndpoint,
            outcome: .skipped
          )
        )

      case .addAsNewProfile:
        guard !savedKeysInBatch.contains(batchKey),
          !containsCanonicalEndpoint(
            engine: candidate.engine,
            comparisonKey: candidate.canonicalComparisonKey
          )
        else {
          results.append(
            ServerConnectionImportRowResult(
              rowIndex: row.rowIndex,
              displayName: row.displayName,
              redactedEndpoint: candidate.redactedEndpoint,
              outcome: .skippedAlreadyPresent
            )
          )
          continue
        }

        let outcome = commitImportedNewProfile(
          candidate: candidate,
          credentialDecision: decision.credentialDecision,
          saveProfilesOverride: saveProfilesOverride
        )
        if case .savedNewProfile = outcome {
          savedKeysInBatch.insert(batchKey)
        }
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: candidate.redactedEndpoint,
            outcome: outcome
          )
        )

      case .addAsAlias(let targetProfileID):
        guard !savedKeysInBatch.contains(batchKey),
          !containsCanonicalEndpoint(
            engine: candidate.engine,
            comparisonKey: candidate.canonicalComparisonKey
          )
        else {
          results.append(
            ServerConnectionImportRowResult(
              rowIndex: row.rowIndex,
              displayName: row.displayName,
              redactedEndpoint: candidate.redactedEndpoint,
              outcome: .skippedAlreadyPresent
            )
          )
          continue
        }
        let outcome = commitImportedAlias(
          candidate: candidate,
          targetProfileID: targetProfileID,
          saveProfilesOverride: saveProfilesOverride
        )
        if case .savedAlias = outcome {
          savedKeysInBatch.insert(batchKey)
          didSaveAlias = true
        }
        results.append(
          ServerConnectionImportRowResult(
            rowIndex: row.rowIndex,
            displayName: row.displayName,
            redactedEndpoint: candidate.redactedEndpoint,
            outcome: outcome
          )
        )
      }
    }

    if didSaveAlias {
      reconcileFleetMonitor()
    }

    return ServerConnectionImportResult(rows: results)
  }

  /// Saves one existing server configured via the single-server editor without side effects.
  ///
  /// Keeps `selectedProfileID`, monitoring flags, automation settings, and daemon state unchanged.
  @discardableResult
  func connectSingleExistingServer(
    draft: ServerEndpointDraft,
    downloadDirPresets: [String] = []
  ) -> ServerConnectionImportRowResult {
    let validDraft: ServerEndpointDraft
    do {
      validDraft = try draft.normalized()
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return ServerConnectionImportRowResult(
        rowIndex: 0,
        displayName: draft.name.isEmpty ? draft.host : draft.name,
        redactedEndpoint: nil,
        outcome: .failed(reason: SensitiveTextRedactor.redactSensitiveText(detail))
      )
    }

    var normalizedPresets: [String] = []
    var seenPresets: Set<String> = []
    for rawPreset in downloadDirPresets {
      switch ServerConnectionListImporter.validateDirectoryPreset(rawPreset) {
      case .success(let normalized):
        if seenPresets.insert(normalized).inserted {
          normalizedPresets.append(normalized)
        }
      case .failure(let error):
        let detail = error.errorDescription ?? error.localizedDescription
        return ServerConnectionImportRowResult(
          rowIndex: 0,
          displayName: validDraft.name.isEmpty ? validDraft.host : validDraft.name,
          redactedEndpoint: nil,
          outcome: .failed(reason: SensitiveTextRedactor.redactSensitiveText(detail))
        )
      }
    }

    let builtProfile: ServerProfile
    do {
      builtProfile = try validDraft.buildProfile(id: UUID(), preservedPassword: nil)
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return ServerConnectionImportRowResult(
        rowIndex: 0,
        displayName: validDraft.name.isEmpty ? validDraft.host : validDraft.name,
        redactedEndpoint: nil,
        outcome: .failed(reason: SensitiveTextRedactor.redactSensitiveText(detail))
      )
    }

    let candidate = ServerConnectionCandidate.fromProfile(
      builtProfile,
      downloadDirPresets: normalizedPresets
    )
    if containsCanonicalEndpoint(
      engine: candidate.engine,
      comparisonKey: candidate.canonicalComparisonKey
    ) {
      return ServerConnectionImportRowResult(
        rowIndex: 0,
        displayName: candidate.name,
        redactedEndpoint: candidate.redactedEndpoint,
        outcome: .skippedAlreadyPresent
      )
    }
    let credentialDecision: ServerConnectionCredentialDecision
    if builtProfile.username.isEmpty && builtProfile.password.isEmpty {
      credentialDecision = .none
    } else {
      credentialDecision = .entered(
        username: builtProfile.username, password: builtProfile.password)
    }
    let outcome = commitImportedNewProfile(
      candidate: candidate,
      credentialDecision: credentialDecision
    )
    return ServerConnectionImportRowResult(
      rowIndex: 0,
      displayName: candidate.name,
      redactedEndpoint: candidate.redactedEndpoint,
      outcome: outcome
    )
  }

  /// Performs a separate, read-only connection check for a saved profile or alias endpoint.
  ///
  /// Never modifies torrents, never switches the active profile, and never forwards stored
  /// credentials to an unapproved cross-origin alias endpoint.
  func probeImportedConnection(
    for profileID: UUID,
    aliasEndpointID: UUID? = nil
  ) async -> ImportedConnectionProbeResult {
    guard let profile = profilesByID[profileID] ?? profiles.first(where: { $0.id == profileID })
    else {
      return ImportedConnectionProbeResult(
        succeeded: false,
        engine: .transmission,
        daemonVersion: nil,
        isPTSafe: nil,
        unsafeProtocols: [],
        torrentCount: nil,
        redactedMessage: L10n.string("Server profile not found.")
      )
    }

    let targetProfile: ServerProfile
    if let aliasEndpointID {
      guard let endpoint = profile.alternativeEndpoints.first(where: { $0.id == aliasEndpointID })
      else {
        return ImportedConnectionProbeResult(
          succeeded: false,
          engine: profile.engine,
          daemonVersion: nil,
          isPTSafe: nil,
          unsafeProtocols: [],
          torrentCount: nil,
          redactedMessage: L10n.string("Alias endpoint not found.")
        )
      }
      let sameOrigin = ServerEndpointNormalizer.hasSameOrigin(profile.primaryEndpoint, endpoint)
      targetProfile = profile.profile(
        using: endpoint,
        includeStoredCredentials: sameOrigin && endpoint.allowStoredCredentials
      )
    } else {
      targetProfile = profile
    }

    let testClient = makeBackend(for: targetProfile)
    do {
      let config = try await testClient.getSession()
      let stats = try? await testClient.getSessionStats()
      return ImportedConnectionProbeResult(
        succeeded: true,
        engine: targetProfile.engine,
        daemonVersion: config.version,
        isPTSafe: config.isPTSafe,
        unsafeProtocols: config.unsafeProtocols,
        torrentCount: stats?.torrentCount,
        redactedMessage: ""
      )
    } catch let error as TransmissionRPCError {
      let detail = error.errorDescription ?? error.localizedDescription
      return ImportedConnectionProbeResult(
        succeeded: false,
        engine: targetProfile.engine,
        daemonVersion: nil,
        isPTSafe: nil,
        unsafeProtocols: [],
        torrentCount: nil,
        redactedMessage: SensitiveTextRedactor.redactSensitiveText(detail)
      )
    } catch {
      return ImportedConnectionProbeResult(
        succeeded: false,
        engine: targetProfile.engine,
        daemonVersion: nil,
        isPTSafe: nil,
        unsafeProtocols: [],
        torrentCount: nil,
        redactedMessage: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  // MARK: - Private Helpers

  private func containsCanonicalEndpoint(
    engine: EngineKind,
    comparisonKey: String
  ) -> Bool {
    for profile in profiles where profile.engine == engine {
      let primaryKey = ServerConnectionListImporter.endpointComparisonKey(
        engine: profile.engine,
        endpoint: profile.primaryEndpoint
      )
      if primaryKey == comparisonKey {
        return true
      }
      for alternative in profile.alternativeEndpoints {
        let altKey = ServerConnectionListImporter.endpointComparisonKey(
          engine: profile.engine,
          endpoint: alternative
        )
        if altKey == comparisonKey {
          return true
        }
      }
    }
    return false
  }

  private func commitImportedNewProfile(
    candidate: ServerConnectionCandidate,
    credentialDecision: ServerConnectionCredentialDecision,
    saveProfilesOverride: (([ServerProfile], Set<UUID>) throws -> Void)? = nil
  ) -> ServerConnectionImportOutcome {
    let username: String
    let password: String
    switch credentialDecision {
    case .cancelled:
      return .skippedCredentialsCancelled
    case .none:
      username = ""
      password = ""
    case .entered(let enteredUser, let enteredPassword):
      username = enteredUser.trimmingCharacters(in: .whitespacesAndNewlines)
      password = enteredPassword
    }

    let newProfile = candidate.makeNewProfile(
      id: UUID(),
      username: username,
      password: password
    )

    var didSavePassword = false
    if !password.isEmpty {
      do {
        try credentialStore.savePassword(password, for: newProfile.id)
        didSavePassword = true
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return .failed(
          reason: L10n.format(
            "Could not save password to Keychain: %@",
            SensitiveTextRedactor.redactSensitiveText(detail)
          )
        )
      }
    }

    var nextProfiles = profiles
    nextProfiles.append(newProfile)

    do {
      if let saveProfilesOverride {
        try saveProfilesOverride(nextProfiles, pendingCredentialMigrationIDs)
      } else {
        try profileStore.saveProfiles(
          nextProfiles,
          pendingMigrationIDs: pendingCredentialMigrationIDs
        )
      }
    } catch {
      if didSavePassword {
        try? credentialStore.deletePassword(for: newProfile.id)
      }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failed(
        reason: L10n.format(
          "Could not save server profile: %@",
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      )
    }

    isCommittingConnectionImport = true
    defer { isCommittingConnectionImport = false }
    profiles = nextProfiles
    return .savedNewProfile(profileID: newProfile.id)
  }

  private func commitImportedAlias(
    candidate: ServerConnectionCandidate,
    targetProfileID: UUID,
    saveProfilesOverride: (([ServerProfile], Set<UUID>) throws -> Void)? = nil
  ) -> ServerConnectionImportOutcome {
    guard let targetIndex = profiles.firstIndex(where: { $0.id == targetProfileID }) else {
      return .failed(reason: L10n.string("Selected target profile no longer exists."))
    }
    var targetProfile = profiles[targetIndex]
    guard targetProfile.engine == candidate.engine else {
      return .failed(
        reason: L10n.string("Cannot add an alias to a profile that uses a different engine.")
      )
    }

    let primaryKey = ServerConnectionListImporter.endpointComparisonKey(
      engine: targetProfile.engine,
      endpoint: targetProfile.primaryEndpoint
    )
    if primaryKey == candidate.canonicalComparisonKey {
      return .skippedAlreadyPresent
    }
    if targetProfile.alternativeEndpoints.contains(where: {
      ServerConnectionListImporter.endpointComparisonKey(
        engine: targetProfile.engine,
        endpoint: $0
      ) == candidate.canonicalComparisonKey
    }) {
      return .skippedAlreadyPresent
    }

    // Fail-closed: imported aliases always start unapproved without credential forwarding.
    let endpoint = candidate.makeUnapprovedEndpoint(id: UUID())
    targetProfile.alternativeEndpoints.append(endpoint)

    var nextProfiles = profiles
    nextProfiles[targetIndex] = targetProfile

    do {
      if let saveProfilesOverride {
        try saveProfilesOverride(nextProfiles, pendingCredentialMigrationIDs)
      } else {
        try profileStore.saveProfiles(
          nextProfiles,
          pendingMigrationIDs: pendingCredentialMigrationIDs
        )
      }
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return .failed(
        reason: L10n.format(
          "Could not save alias endpoint: %@",
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      )
    }

    isCommittingConnectionImport = true
    defer { isCommittingConnectionImport = false }
    profiles = nextProfiles
    return .savedAlias(targetProfileID: targetProfileID, endpointID: endpoint.id)
  }
}
