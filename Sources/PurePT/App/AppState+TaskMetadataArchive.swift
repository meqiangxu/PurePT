import Foundation
import PurePTCore

/// Immutable source snapshot captured before async original resolution and archive creation.
struct TaskMetadataCaptureSnapshot: Sendable {
  let expectedEpoch: Int
  let expectedProfileID: UUID
  let engineKind: EngineKind
  let sourceVersion: String?
  let scope: TaskArchiveCaptureScope
  let tasks: [Torrent]
  let capturedAt: Date
}

extension AppState {
  // MARK: - Manual Task Metadata Backup & Offline Recovery (#677)

  /// Captures an immutable snapshot of active server tasks for safe multi-step archive creation.
  func makeTaskMetadataCaptureSnapshot(
    scope: TaskArchiveCaptureScope = .server
  ) -> TaskMetadataCaptureSnapshot {
    let scopedTasks: [Torrent]
    switch scope {
    case .server:
      scopedTasks = torrents
    case .selection(let ids):
      let idSet = Set(ids.map(TorrentID.normalize))
      scopedTasks = torrents.filter { idSet.contains($0.id.rawValue) }
    }
    return TaskMetadataCaptureSnapshot(
      expectedEpoch: connectionEpoch,
      expectedProfileID: selectedProfile.id,
      engineKind: client.engineKind,
      sourceVersion: sessionConfig?.version,
      scope: scope,
      tasks: scopedTasks,
      capturedAt: nowProvider()
    )
  }

  /// Builds a redaction-safe preview for a manual task metadata archive capture.
  func previewTaskMetadataCapture(
    scope: TaskArchiveCaptureScope = .server,
    includeValidatedOriginals: Bool = true
  ) -> TaskArchiveCapturePreview {
    TaskMetadataArchiveService.previewCapture(
      engineKind: client.engineKind,
      sourceVersion: sessionConfig?.version,
      tasks: torrents,
      scope: scope,
      includeValidatedOriginals: includeValidatedOriginals
    )
  }

  /// Returns known local watch folders blocked from receiving recovered plaintext `.torrent` files.
  func knownTaskRecoveryWatchFolders(additionalWatchFolders: [URL] = []) -> [URL] {
    var result: [URL] = []
    if let configured = watchFolderSettings.resolvedFolderURL {
      result.append(configured.standardizedFileURL)
    }
    for folder in additionalWatchFolders {
      let standardized = folder.standardizedFileURL
      if !result.contains(where: { $0.path == standardized.path }) {
        result.append(standardized)
      }
    }
    return result
  }

  /// Returns true when the candidate directory matches or lies inside a known watch folder.
  func isWatchFolderRecoveryDestination(
    _ destinationDirectory: URL,
    additionalWatchFolders: [URL] = []
  ) -> Bool {
    let resolvedDest = destinationDirectory.resolvingSymlinksInPath().standardizedFileURL
    let caseSensitiveVolume =
      (try? resolvedDest.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        .volumeSupportsCaseSensitiveNames) ?? false
    let destPath = caseSensitiveVolume ? resolvedDest.path : resolvedDest.path.lowercased()
    for watchFolder in knownTaskRecoveryWatchFolders(
      additionalWatchFolders: additionalWatchFolders
    ) {
      let resolvedWatch = watchFolder.resolvingSymlinksInPath().standardizedFileURL
      let watchPath = caseSensitiveVolume ? resolvedWatch.path : resolvedWatch.path.lowercased()
      if destPath == watchPath {
        return true
      }
      let prefix = watchPath.hasSuffix("/") ? watchPath : watchPath + "/"
      if destPath.hasPrefix(prefix) {
        return true
      }
    }
    return false
  }

  /// Resolves validated original `.torrent` files from an optional folder or explicit selections.
  func resolveTaskMetadataOriginals(
    for tasks: [Torrent],
    metadataFolderURL: URL? = nil,
    explicitFileURLs: [URL] = [],
    options: TaskMetadataResolutionOptions = TaskMetadataResolutionOptions()
  ) async -> Result<[TaskResolvedEntry], TaskArchiveError> {
    let taskIDs = tasks.map(\.id)
    guard !taskIDs.isEmpty else {
      return .success([])
    }
    var evidenceByTaskID: [String: TaskTrackerEvidence] = [:]
    evidenceByTaskID.reserveCapacity(tasks.count)
    for torrent in tasks {
      let isPrivate: Bool? = torrent.isPrivateUnknown ? nil : torrent.isPrivate
      let fingerprint = Self.computeTrackerAnnounceFingerprint(for: torrent)
      evidenceByTaskID[torrent.id.rawValue] = TaskTrackerEvidence(
        isPrivate: isPrivate,
        sanitizedHosts: torrent.allTrackerHosts,
        announceSetFingerprint: fingerprint
      )
    }

    let evidenceSnapshot = evidenceByTaskID
    let result: Result<[TaskResolvedEntry], TaskArchiveError> = await Task.detached(
      priority: .userInitiated
    ) {
      do {
        let folderIndex: TaskMetadataFolderIndex?
        if let metadataFolderURL {
          folderIndex = try TaskMetadataFolderScanner.scan(
            metadataRoots: [metadataFolderURL],
            options: options
          )
        } else {
          folderIndex = nil
        }

        var explicitByTaskID: [String: [ValidatedTorrentCandidate]] = [:]
        var seenDigests = Set<String>()
        var totalRetainedBytes = 0

        for fileURL in explicitFileURLs {
          try Task.checkCancellation()
          let data = try Self.readBoundedExplicitTorrentFile(
            at: fileURL,
            maxItemBytes: options.maxItemBytes
          )
          let candidate = try TaskMetadataValidator.validateCandidate(
            data: data,
            suggestedFilename: fileURL.lastPathComponent,
            provenance: .explicitFileSelection
          )
          guard seenDigests.insert(candidate.rawSHA256).inserted else {
            continue
          }
          guard totalRetainedBytes <= options.maxTotalBytes - candidate.rawData.count else {
            throw TaskArchiveError.validationFailed(
              "Selected .torrent files exceed the maximum archive size limit."
            )
          }
          totalRetainedBytes += candidate.rawData.count
          for identity in candidate.canonicalIdentities {
            explicitByTaskID[identity, default: []].append(candidate)
          }
        }

        let resolved = try await TaskMetadataResolver.resolve(
          taskIDs: taskIDs,
          sourceEvidenceByTaskID: evidenceSnapshot,
          folderIndex: folderIndex,
          explicitCandidatesByTaskID: explicitByTaskID,
          options: options
        )
        return .success(resolved)
      } catch let archiveError as TaskArchiveError {
        return .failure(archiveError)
      } catch {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        return .failure(.storageFailed(detail))
      }
    }.value

    return result
  }

  /// Captures, verifies offline, and atomically promotes a manual task metadata archive generation.
  func captureTaskMetadataArchive(
    scope: TaskArchiveCaptureScope = .server,
    includeValidatedOriginals: Bool = true,
    password: String,
    resolvedEntries: [TaskResolvedEntry] = [],
    daemonTorrentFilePaths: [TorrentID: String] = [:],
    incompleteReasons: [String] = [],
    iterations: Int = EncryptedArchiveContainer.defaultPBKDF2Iterations,
    snapshot: TaskMetadataCaptureSnapshot? = nil
  ) async -> Result<TaskMetadataArchiveStorage.IndexRecord, TaskArchiveError> {
    guard !password.isEmpty else {
      return .failure(
        .invalidContainer("Enter a backup password to unlock or encrypt the archive.")
      )
    }
    let resolvedSnapshot = snapshot ?? makeTaskMetadataCaptureSnapshot(scope: scope)
    guard resolvedSnapshot.expectedEpoch == connectionEpoch,
      resolvedSnapshot.expectedProfileID == selectedProfile.id
    else {
      return .failure(.staleSource)
    }
    let storage = taskArchiveStorage

    let result: Result<TaskMetadataArchiveStorage.IndexRecord, TaskArchiveError> =
      await Task.detached(priority: .userInitiated) {
        let payload = TaskMetadataArchiveService.capturePayload(
          engineKind: resolvedSnapshot.engineKind,
          sourceVersion: resolvedSnapshot.sourceVersion,
          tasks: resolvedSnapshot.tasks,
          scope: resolvedSnapshot.scope,
          includeValidatedOriginals: includeValidatedOriginals,
          capturedAt: resolvedSnapshot.capturedAt,
          daemonTorrentFilePaths: daemonTorrentFilePaths,
          resolvedEntries: resolvedEntries,
          incompleteReasons: incompleteReasons
        )
        do {
          let record = try storage.writeAndVerifyGeneration(
            payload: payload,
            password: password,
            iterations: iterations
          )
          return .success(record)
        } catch let archiveError as TaskArchiveError {
          return .failure(archiveError)
        } catch {
          let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          return .failure(.storageFailed(detail))
        }
      }.value

    if case .success(let record) = result {
      self.lastTaskArchiveIndex = record
    }
    return result
  }

  /// Opens and validates an encrypted task archive offline with zero network access.
  func openTaskMetadataArchiveOffline(
    at archiveURL: URL? = nil,
    password: String
  ) async -> Result<TaskArchiveOfflineValidation, TaskArchiveError> {
    guard !password.isEmpty else {
      return .failure(
        .invalidContainer("Enter a backup password to unlock or encrypt the archive.")
      )
    }
    guard let targetURL = archiveURL ?? taskArchiveStorage.activeArchiveURL() else {
      return .failure(.storageFailed("No local task metadata archive found."))
    }

    let result: Result<TaskArchiveOfflineValidation, TaskArchiveError> = await Task.detached(
      priority: .userInitiated
    ) {
      do {
        let validation = try TaskMetadataArchiveService.openAndValidateOffline(
          at: targetURL,
          password: password
        )
        return .success(validation)
      } catch let archiveError as TaskArchiveError {
        return .failure(archiveError)
      } catch {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        return .failure(.storageFailed(detail))
      }
    }.value

    return result
  }

  /// Recovers selected validated originals offline after plaintext and watch-folder checks pass.
  func recoverTaskArchiveOriginals(
    from validation: TaskArchiveOfflineValidation,
    taskIDs: Set<String>,
    destinationDirectory: URL,
    acknowledgePlaintextCredentials: Bool,
    additionalWatchFolders: [URL] = []
  ) async -> Result<TaskOriginalRecoveryResult, TaskArchiveError> {
    guard acknowledgePlaintextCredentials else {
      return .failure(.plaintextWarningNotAcknowledged)
    }
    guard !taskIDs.isEmpty else {
      return .failure(
        .validationFailed("Select at least one validated task original to recover.")
      )
    }
    let watchFolders = knownTaskRecoveryWatchFolders(
      additionalWatchFolders: additionalWatchFolders
    )

    let result: Result<TaskOriginalRecoveryResult, TaskArchiveError> = await Task.detached(
      priority: .userInitiated
    ) {
      do {
        let recovery = try TaskMetadataArchiveService.recoverValidatedOriginals(
          from: validation,
          taskIDs: taskIDs,
          destinationDirectory: destinationDirectory,
          acknowledgePlaintextCredentials: acknowledgePlaintextCredentials,
          knownWatchFolders: watchFolders
        )
        return .success(recovery)
      } catch let archiveError as TaskArchiveError {
        return .failure(archiveError)
      } catch {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        return .failure(.storageFailed(detail))
      }
    }.value

    return result
  }

  /// Extracts manifest records and verified embedded SHA-256 digests from an archive validation.
  func verifiedArchiveCoverageInputs(
    from validation: TaskArchiveOfflineValidation
  ) -> (records: [TaskMetadataRecord], verifiedEmbeddedSHAs: Set<String>) {
    (validation.payload.tasks, Set(validation.payload.originals.map(\.sha256Hex)))
  }

  private nonisolated static func computeTrackerAnnounceFingerprint(
    for torrent: Torrent
  ) -> String? {
    guard !torrent.trackerStats.isEmpty else { return nil }
    var groupedByTier: [Int: [String]] = [:]
    for stat in torrent.trackerStats {
      let trimmed = stat.announce.trimmingCharacters(in: .whitespacesAndNewlines)
      // Avoid emitting a partial fingerprint when any tracker row lacks its announce URL.
      guard !trimmed.isEmpty else { return nil }
      groupedByTier[stat.tier, default: []].append(trimmed)
    }
    let tiers = groupedByTier.keys.sorted().compactMap { groupedByTier[$0] }
    guard !tiers.isEmpty else { return nil }
    return TaskMetadataValidator.computeAnnounceSetFingerprint(tiers: tiers)
  }

  private nonisolated static func readBoundedExplicitTorrentFile(
    at fileURL: URL,
    maxItemBytes: Int
  ) throws -> Data {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    let values = try fileURL.resourceValues(forKeys: keys)
    guard values.isSymbolicLink != true, values.isRegularFile == true else {
      throw TaskArchiveError.validationFailed(
        "Only regular .torrent files can be selected (symlinks and special files are rejected)."
      )
    }
    if let fileSize = values.fileSize, fileSize > maxItemBytes {
      throw TaskArchiveError.validationFailed(
        "Selected .torrent file exceeds the maximum allowed size."
      )
    }
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maxItemBytes + 1) ?? Data()
    guard data.count <= maxItemBytes else {
      throw TaskArchiveError.validationFailed(
        "Selected .torrent file exceeds the maximum allowed size."
      )
    }
    return data
  }
}
