import Darwin
import Foundation

/// Service for read-only task archive capture, offline validation, and manual recovery.
public enum TaskMetadataArchiveService: Sendable {
  /// Builds a redaction-safe preview before capturing a task metadata archive.
  public static func previewCapture(
    engineKind: EngineKind,
    sourceVersion: String?,
    tasks: [Torrent],
    scope: TaskArchiveCaptureScope,
    includeValidatedOriginals: Bool
  ) -> TaskArchiveCapturePreview {
    let scoped = filterTasks(tasks, scope: scope)
    var warnings: [TaskArchiveWarning] = [.archiveDoesNotProveRestore]
    if includeValidatedOriginals {
      warnings.append(.originalsMayContainCredentials)
    }
    return TaskArchiveCapturePreview(
      sourceEngine: engineKind.rawValue,
      sourceVersion: sourceVersion,
      scope: scope,
      expectedTaskCount: scoped.count,
      includeValidatedOriginals: includeValidatedOriginals,
      warnings: warnings,
      locationHints: TaskMetadataLocationHints.hints(for: engineKind)
    )
  }

  /// Captures a read-only task metadata archive payload without mutating any daemon state.
  public static func capturePayload(
    engineKind: EngineKind,
    sourceVersion: String?,
    tasks: [Torrent],
    scope: TaskArchiveCaptureScope,
    includeValidatedOriginals: Bool,
    capturedAt: Date = Date(),
    daemonTorrentFilePaths: [TorrentID: String] = [:],
    resolvedEntries: [TaskResolvedEntry] = [],
    incompleteReasons: [String] = []
  ) -> TaskArchivePayload {
    let scoped = filterTasks(tasks, scope: scope)
    var seenTaskIDs = Set<String>()
    var uniqueScoped: [Torrent] = []
    uniqueScoped.reserveCapacity(scoped.count)
    var allIncomplete = incompleteReasons
    for torrent in scoped {
      if seenTaskIDs.insert(torrent.id.rawValue).inserted {
        uniqueScoped.append(torrent)
      } else {
        allIncomplete.append("Duplicate task identity skipped during capture.")
      }
    }
    let resolvedByID = Dictionary(
      resolvedEntries.map { (TorrentID.normalize($0.result.taskID), $0) },
      uniquingKeysWith: { first, _ in first }
    )

    var records: [TaskMetadataRecord] = []
    var originals: [EmbeddedOriginalTorrent] = []
    var resolutions: [TaskOriginalResolutionResult] = []
    records.reserveCapacity(uniqueScoped.count)
    resolutions.reserveCapacity(uniqueScoped.count)

    var validatedCount = 0
    var inventoryOnlyCount = 0
    var conflictCount = 0
    var skippedCount = 0
    var unavailableSourceCount = 0

    for torrent in uniqueScoped {
      let idKey = torrent.id.rawValue
      let resolved = resolvedByID[idKey]
      let daemonPath = daemonTorrentFilePaths[torrent.id]
      let isCanonical = !torrent.id.isFallbackTransmissionID && torrent.id.isCanonicalInfoHash
      let v1: String? = isCanonical && idKey.count == 40 ? idKey : nil
      let v2: String? = isCanonical && idKey.count == 64 ? idKey : resolved?.result.infoHashV2
      let isPrivate: Bool? = torrent.isPrivateUnknown ? nil : torrent.isPrivate
      let fileNames = torrent.files.map(\.name)
      let totalSize: Int64? = torrent.totalSize >= 0 ? torrent.totalSize : nil

      let status: TaskMetadataStatus
      var confirmation: TaskConfirmationStatus
      let provenance: TaskMetadataProvenance
      var embeddedSHA: String?
      var statusNote: String?

      if !isCanonical {
        status = .skipped
        confirmation = .rejected
        provenance = .liveDaemonInventory
        statusNote = "Task lacked a canonical v1 or v2 infohash."
        skippedCount += 1
        resolutions.append(
          resolved?.result
            ?? TaskOriginalResolutionResult(
              taskID: idKey,
              status: .unresolvedIdentity,
              confirmation: .rejected,
              provenance: .liveDaemonInventory,
              reason: "Task identifier is not a canonical v1 or v2 infohash.",
              nextAction: "Refresh daemon metadata or supply a validated original file."
            )
        )
      } else if let resolved {
        provenance = resolved.result.provenance
        confirmation = resolved.result.confirmation

        switch resolved.result.status {
        case .validated:
          if includeValidatedOriginals, let candidate = resolved.candidate {
            resolutions.append(resolved.result)
            status = .validatedOriginal
            embeddedSHA = candidate.rawSHA256
            originals.append(
              EmbeddedOriginalTorrent(
                taskID: idKey,
                sha256Hex: candidate.rawSHA256,
                infoHashV1: candidate.infoHashV1,
                infoHashV2: candidate.infoHashV2,
                suggestedFilename: candidate.suggestedFilename,
                rawData: candidate.rawData
              )
            )
            validatedCount += 1
          } else {
            status = .inventoryOnly
            confirmation = .rejected
            let note =
              includeValidatedOriginals
              ? "Original bytes were unavailable during capture."
              : "Originals were not included in this inventory-only capture."
            statusNote = note
            resolutions.append(
              TaskOriginalResolutionResult(
                taskID: idKey,
                status: .needsOriginalFile,
                confirmation: .rejected,
                provenance: resolved.result.provenance,
                reason: note,
                nextAction: "Capture with originals enabled or supply a trusted .torrent file.",
                infoHashV1: resolved.result.infoHashV1,
                infoHashV2: resolved.result.infoHashV2,
                sanitizedTrackerHosts: resolved.result.sanitizedTrackerHosts
              )
            )
            inventoryOnlyCount += 1
          }
        case .conflict, .trackerMismatch:
          resolutions.append(resolved.result)
          status = .conflict
          statusNote = resolved.result.reason
          conflictCount += 1
        case .needsOriginalFile:
          resolutions.append(resolved.result)
          status = .inventoryOnly
          statusNote = resolved.result.reason
          inventoryOnlyCount += 1
        case .unavailableSource:
          resolutions.append(resolved.result)
          status = .inventoryOnly
          statusNote = resolved.result.reason
          inventoryOnlyCount += 1
          if includeValidatedOriginals {
            unavailableSourceCount += 1
          }
        case .unresolvedIdentity, .unsupportedFormat:
          resolutions.append(resolved.result)
          status = .skipped
          statusNote = resolved.result.reason
          skippedCount += 1
        }
      } else {
        status = .inventoryOnly
        confirmation = .rejected
        provenance = .liveDaemonInventory
        statusNote =
          includeValidatedOriginals
          ? "No original torrent file was resolved for this task."
          : "Originals were not included in this inventory-only capture."
        inventoryOnlyCount += 1
        resolutions.append(
          TaskOriginalResolutionResult(
            taskID: idKey,
            status: .needsOriginalFile,
            confirmation: .rejected,
            provenance: .liveDaemonInventory,
            reason: statusNote ?? "Original torrent file was not included.",
            nextAction: "Run original discovery or supply a trusted .torrent file."
          )
        )
      }

      records.append(
        TaskMetadataRecord(
          taskID: idKey,
          infoHashV1: v1 ?? resolved?.result.infoHashV1,
          infoHashV2: v2 ?? resolved?.result.infoHashV2,
          wireID: torrent.transmissionID,
          name: torrent.name,
          downloadDir: torrent.downloadDir,
          fileNames: fileNames,
          daemonTorrentFilePath: daemonPath,
          totalSize: totalSize,
          labels: torrent.labels,
          category: torrent.category,
          autoManaged: torrent.autoManaged,
          limits: TaskArchiveLimits(torrent: torrent),
          isPrivate: isPrivate,
          sanitizedTrackerHosts: torrent.allTrackerHosts,
          provenance: provenance,
          status: status,
          confirmation: confirmation,
          embeddedOriginalSHA256: embeddedSHA,
          statusNote: statusNote
        )
      )
    }

    switch scope {
    case .server:
      if uniqueScoped.isEmpty {
        allIncomplete.append("Server snapshot contained zero tasks.")
      }
    case .selection(let selectedIDs):
      let capturedSet = Set(uniqueScoped.map { $0.id.rawValue })
      let missing = selectedIDs.map(TorrentID.normalize).filter { !capturedSet.contains($0) }
      if !missing.isEmpty {
        allIncomplete.append("\(missing.count) selected task(s) missing from source snapshot.")
      }
    }

    if unavailableSourceCount > 0 {
      allIncomplete.append(
        "\(unavailableSourceCount) task(s) had an unavailable metadata source."
      )
    }

    let counts = TaskArchiveCounts(
      selectedCount: records.count,
      validatedOriginalsCount: validatedCount,
      inventoryOnlyCount: inventoryOnlyCount,
      conflictCount: conflictCount,
      skippedCount: skippedCount
    )

    return TaskArchivePayload(
      schemaVersion: TaskArchivePayload.currentSchemaVersion,
      sourceEngine: engineKind.rawValue,
      sourceVersion: sourceVersion,
      capturedAt: capturedAt,
      scope: scope,
      includedOriginals: includeValidatedOriginals,
      isComplete: allIncomplete.isEmpty,
      incompleteReasons: allIncomplete,
      counts: counts,
      tasks: records,
      originals: originals,
      resolutions: resolutions
    )
  }

  /// Encrypts a task archive payload using the shared container with a distinct archive type.
  public static func seal(
    payload: TaskArchivePayload,
    password: String,
    iterations: Int = EncryptedArchiveContainer.defaultPBKDF2Iterations
  ) throws -> Data {
    try validatePayload(payload)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let plaintext: Data
    do {
      plaintext = try encoder.encode(payload)
    } catch {
      throw TaskArchiveError.storageFailed("Failed to encode task archive payload.")
    }
    do {
      return try EncryptedArchiveContainer.seal(
        plaintext: plaintext,
        password: password,
        archiveType: EncryptedArchiveContainer.taskArchiveType,
        iterations: iterations
      )
    } catch let backupError as SettingsBackupError {
      throw mapContainerError(backupError)
    }
  }

  /// Opens and validates an encrypted task archive file offline with zero network access.
  public static func openAndValidateOffline(
    at fileURL: URL,
    password: String
  ) throws -> TaskArchiveOfflineValidation {
    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch {
      throw TaskArchiveError.storageFailed(error.localizedDescription)
    }
    return try openAndValidateOffline(data: data, password: password)
  }

  /// Opens and validates encrypted task archive bytes offline with zero network access.
  public static func openAndValidateOffline(
    data: Data,
    password: String
  ) throws -> TaskArchiveOfflineValidation {
    let opened: (header: EncryptedArchiveHeader, plaintext: Data)
    do {
      opened = try EncryptedArchiveContainer.open(
        data,
        password: password,
        expectedArchiveType: EncryptedArchiveContainer.taskArchiveType
      )
    } catch let backupError as SettingsBackupError {
      throw mapContainerError(backupError)
    }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let payload: TaskArchivePayload
    do {
      payload = try decoder.decode(TaskArchivePayload.self, from: opened.plaintext)
    } catch {
      throw TaskArchiveError.validationFailed("Task archive manifest JSON could not be decoded.")
    }

    try validatePayload(payload)

    var warnings: [TaskArchiveWarning] = [.archiveDoesNotProveRestore]
    if !payload.isComplete {
      warnings.append(.incompleteSourceCapture)
    }
    if !payload.originals.isEmpty {
      warnings.append(.originalsMayContainCredentials)
    }
    return TaskArchiveOfflineValidation(
      header: opened.header,
      payload: payload,
      warnings: warnings
    )
  }

  /// Validates schema version, counts, cross-references, and every embedded original torrent.
  public static func validatePayload(_ payload: TaskArchivePayload) throws {
    guard payload.schemaVersion == TaskArchivePayload.currentSchemaVersion else {
      if payload.schemaVersion > TaskArchivePayload.currentSchemaVersion {
        throw TaskArchiveError.unsupportedSchemaVersion(payload.schemaVersion)
      }
      throw TaskArchiveError.validationFailed("Unsupported legacy task archive schema version.")
    }

    guard payload.counts.selectedCount == payload.tasks.count else {
      throw TaskArchiveError.validationFailed(
        "Manifest selectedCount does not match task record count."
      )
    }
    var seenTaskIDs = Set<String>()
    for record in payload.tasks {
      let normalizedID = TorrentID.normalize(record.taskID)
      guard !normalizedID.isEmpty, seenTaskIDs.insert(normalizedID).inserted else {
        throw TaskArchiveError.validationFailed("Duplicate or empty taskID in manifest.")
      }
      if record.status != .validatedOriginal && record.embeddedOriginalSHA256 != nil {
        throw TaskArchiveError.validationFailed(
          "Non-validated task record must not reference an embedded original."
        )
      }
    }

    let validatedRecords = payload.tasks.filter { $0.status == .validatedOriginal }
    let inventoryRecords = payload.tasks.filter { $0.status == .inventoryOnly }
    let conflictRecords = payload.tasks.filter { $0.status == .conflict }
    let skippedRecords = payload.tasks.filter { $0.status == .skipped }

    guard payload.counts.validatedOriginalsCount == validatedRecords.count,
      payload.counts.inventoryOnlyCount == inventoryRecords.count,
      payload.counts.conflictCount == conflictRecords.count,
      payload.counts.skippedCount == skippedRecords.count
    else {
      throw TaskArchiveError.validationFailed("Manifest status counts do not match task records.")
    }

    let originalsByTaskID = Dictionary(
      payload.originals.map { (TorrentID.normalize($0.taskID), $0) },
      uniquingKeysWith: { first, _ in first }
    )
    guard originalsByTaskID.count == payload.originals.count else {
      throw TaskArchiveError.validationFailed("Duplicate embedded original entries detected.")
    }

    let validatedIDs = Set(validatedRecords.map { TorrentID.normalize($0.taskID) })
    guard Set(originalsByTaskID.keys) == validatedIDs else {
      throw TaskArchiveError.validationFailed(
        "Embedded originals must match validated task records one-to-one."
      )
    }

    for record in validatedRecords {
      let normalizedID = TorrentID.normalize(record.taskID)
      guard let original = originalsByTaskID[normalizedID],
        let expectedSHA = record.embeddedOriginalSHA256,
        original.sha256Hex == expectedSHA
      else {
        throw TaskArchiveError.validationFailed(
          "A validated task record is missing its matching embedded original file."
        )
      }
    }

    for original in payload.originals {
      let actualSHA = TaskMetadataValidator.sha256Hex(original.rawData)
      guard actualSHA == original.sha256Hex else {
        throw TaskArchiveError.validationFailed(
          "An embedded original torrent failed SHA-256 integrity verification."
        )
      }
      let candidate = try TaskMetadataValidator.validateCandidate(
        data: original.rawData,
        suggestedFilename: original.suggestedFilename,
        provenance: .authorizedTaskArchive
      )
      guard candidate.canonicalIdentities.contains(TorrentID.normalize(original.taskID)) else {
        throw TaskArchiveError.validationFailed(
          "An embedded original torrent infohash does not match its task identity."
        )
      }
      guard original.infoHashV1 == candidate.infoHashV1,
        original.infoHashV2 == candidate.infoHashV2
      else {
        throw TaskArchiveError.validationFailed(
          "An embedded original entry infohash metadata did not match parsed torrent bytes."
        )
      }
    }
  }

  /// Recovers selected validated originals offline to an explicit private local folder.
  public static func recoverValidatedOriginals(
    from validation: TaskArchiveOfflineValidation,
    taskIDs: Set<String>,
    destinationDirectory: URL,
    acknowledgePlaintextCredentials: Bool,
    knownWatchFolders: [URL] = [],
    fileManager: FileManager = .default
  ) throws -> TaskOriginalRecoveryResult {
    guard acknowledgePlaintextCredentials else {
      throw TaskArchiveError.plaintextWarningNotAcknowledged
    }

    let resolvedDest = destinationDirectory.resolvingSymlinksInPath().standardizedFileURL
    var isDir: ObjCBool = false
    guard fileManager.fileExists(atPath: resolvedDest.path, isDirectory: &isDir),
      isDir.boolValue
    else {
      throw TaskArchiveError.destinationUnavailable(
        "Destination folder does not exist or is not a directory."
      )
    }

    let caseSensitiveVolume =
      (try? resolvedDest.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        .volumeSupportsCaseSensitiveNames) ?? false

    for watchFolder in knownWatchFolders {
      let resolvedWatch = watchFolder.resolvingSymlinksInPath().standardizedFileURL
      if isSameOrSubpath(
        resolvedDest.path,
        of: resolvedWatch.path,
        caseSensitive: caseSensitiveVolume
      ) {
        throw TaskArchiveError.watchFolderRejected(resolvedDest.lastPathComponent)
      }
    }

    var warnings: [TaskArchiveWarning] = [.plaintextCredentialsOnDisk]
    if isAutoImportOrCloudLocation(resolvedDest.path) {
      warnings.append(.autoImportOrCloudSyncedDestination)
    }

    let validatedRecordIDs = Set(
      validation.payload.tasks
        .filter { $0.status == .validatedOriginal }
        .map { TorrentID.normalize($0.taskID) }
    )
    let originalsByTaskID = Dictionary(
      validation.payload.originals.map { (TorrentID.normalize($0.taskID), $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let normalizedSelection = Set(taskIDs.map(TorrentID.normalize))
    let missingRequested = normalizedSelection.filter {
      !validatedRecordIDs.contains($0) || originalsByTaskID[$0] == nil
    }
    guard missingRequested.isEmpty else {
      throw TaskArchiveError.validationFailed(
        "\(missingRequested.count) requested task(s) lack validated originals in this archive."
      )
    }

    // Pre-validate every candidate, sanitized basename, uniqueness, and target non-existence
    // before writing any plaintext file to disk.
    var plannedWrites: [(url: URL, filename: String, data: Data)] = []
    var usedFilenames = Set<String>()
    for taskID in normalizedSelection.sorted() {
      guard let entry = originalsByTaskID[taskID] else { continue }
      let candidate = try TaskMetadataValidator.validateCandidate(
        data: entry.rawData,
        suggestedFilename: entry.suggestedFilename,
        provenance: .authorizedTaskArchive
      )
      guard candidate.canonicalIdentities.contains(taskID),
        candidate.rawSHA256 == entry.sha256Hex,
        entry.infoHashV1 == candidate.infoHashV1,
        entry.infoHashV2 == candidate.infoHashV2
      else {
        throw TaskArchiveError.validationFailed(
          "Selected original failed offline integrity verification before recovery."
        )
      }

      let safeFallback = candidate.infoHashV1 ?? candidate.infoHashV2 ?? candidate.rawSHA256
      var filename = TaskMetadataValidator.sanitizeFilename(
        entry.suggestedFilename,
        fallbackStem: safeFallback
      )
      if usedFilenames.contains(filename.lowercased()) {
        filename = TaskMetadataValidator.sanitizeFilename(
          "\(String(safeFallback.prefix(16)))-\(filename)",
          fallbackStem: safeFallback
        )
      }
      usedFilenames.insert(filename.lowercased())

      let targetURL = resolvedDest.appendingPathComponent(filename, isDirectory: false)
        .standardizedFileURL
      guard targetURL.deletingLastPathComponent().path == resolvedDest.path else {
        throw TaskArchiveError.validationFailed(
          "Resolved recovery filename escaped the destination folder."
        )
      }
      if fileManager.fileExists(atPath: targetURL.path) {
        throw TaskArchiveError.destinationFileExists(filename)
      }
      plannedWrites.append((targetURL, filename, entry.rawData))
    }

    var writtenURLs: [URL] = []
    writtenURLs.reserveCapacity(plannedWrites.count)
    do {
      for write in plannedWrites {
        try writeExclusivePrivateFile(write.data, to: write.url, displayName: write.filename)
        writtenURLs.append(write.url)
      }
    } catch {
      for writtenURL in writtenURLs {
        _ = Darwin.unlink(writtenURL.path)
      }
      throw error
    }

    return TaskOriginalRecoveryResult(
      destinationURL: resolvedDest,
      recoveredFiles: writtenURLs,
      warnings: warnings
    )
  }

  private static func filterTasks(
    _ tasks: [Torrent],
    scope: TaskArchiveCaptureScope
  ) -> [Torrent] {
    switch scope {
    case .server:
      return tasks
    case .selection(let ids):
      let normalized = Set(ids.map(TorrentID.normalize))
      return tasks.filter { normalized.contains($0.id.rawValue) }
    }
  }

  private static func mapContainerError(_ error: SettingsBackupError) -> TaskArchiveError {
    switch error {
    case .unexpectedArchiveType(let found):
      return .invalidContainer("Unexpected archive type \"\(found)\".")
    case .unsupportedFormatVersion(let version):
      return .invalidContainer("Unsupported archive format version \(version).")
    case .authenticationFailed:
      return .invalidContainer(
        "Could not unlock archive. The password may be incorrect or the file was modified."
      )
    case .emptyPassword:
      return .invalidContainer("Enter a backup password to unlock or encrypt the archive.")
    case .corruptedArchive(let detail):
      return .invalidContainer(detail)
    case .cryptoFailure(let detail):
      return .invalidContainer(detail)
    default:
      return .invalidContainer(error.localizedDescription)
    }
  }

  private static func isSameOrSubpath(
    _ candidatePath: String,
    of rootPath: String,
    caseSensitive: Bool
  ) -> Bool {
    let candidate = caseSensitive ? candidatePath : candidatePath.lowercased()
    let root = caseSensitive ? rootPath : rootPath.lowercased()
    if candidate == root {
      return true
    }
    let prefix = root.hasSuffix("/") ? root : root + "/"
    return candidate.hasPrefix(prefix)
  }

  private static func isAutoImportOrCloudLocation(_ path: String) -> Bool {
    if SettingsBackupStorage.detectCloudSyncProvider(forPath: path) != nil {
      return true
    }
    let lower = path.lowercased()
    return lower.contains("/watch") || lower.contains("auto-import") || lower.contains("autoimport")
  }

  private static func writeExclusivePrivateFile(
    _ data: Data,
    to url: URL,
    displayName: String
  ) throws {
    let flags = O_WRONLY | O_CREAT | O_EXCL
    let fd = Darwin.open(url.path, flags, 0o600)
    guard fd >= 0 else {
      if errno == EEXIST {
        throw TaskArchiveError.destinationFileExists(displayName)
      }
      throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
    }
    var writeSucceeded = false
    defer {
      Darwin.close(fd)
      if !writeSucceeded {
        _ = Darwin.unlink(url.path)
      }
    }
    try data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return }
      var remaining = rawBuffer.count
      var offset = 0
      while remaining > 0 {
        let written = Darwin.write(fd, base.advanced(by: offset), remaining)
        if written < 0 {
          if errno == EINTR { continue }
          throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
        }
        offset += written
        remaining -= written
      }
    }
    guard Darwin.fsync(fd) == 0 else {
      throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
    }
    _ = Darwin.chmod(url.path, 0o600)
    writeSucceeded = true
  }
}

/// Manages private local storage and atomic promotion for encrypted task archive generations.
public struct TaskMetadataArchiveStorage: Sendable {
  /// File extension for encrypted task metadata archives.
  public static let archiveExtension = "purepttasks"
  /// Filename of the active verified archive pointer.
  public static let indexFilename = "task-backup-index.json"

  /// Non-secret metadata pointing to the latest verified task archive generation.
  public struct IndexRecord: Codable, Equatable, Sendable {
    /// Filename of the active verified archive inside the storage directory.
    public let activeFilename: String
    /// Timestamp when the active archive was captured.
    public let capturedAt: Date
    /// Summary counts recorded for the active verified generation.
    public let counts: TaskArchiveCounts
    /// SHA-256 hex digest of the encrypted archive file bytes.
    public let archiveSHA256: String

    /// Creates a task archive index record.
    public init(
      activeFilename: String,
      capturedAt: Date,
      counts: TaskArchiveCounts,
      archiveSHA256: String
    ) {
      self.activeFilename = activeFilename
      self.capturedAt = capturedAt
      self.counts = counts
      self.archiveSHA256 = archiveSHA256
    }
  }

  /// Root directory holding encrypted task archives.
  public let directoryURL: URL

  /// Creates storage rooted at the supplied private directory.
  public init(directoryURL: URL = TaskMetadataArchiveStorage.defaultDirectoryURL()) {
    self.directoryURL = directoryURL.standardizedFileURL
  }

  /// Returns the default private local task backups directory.
  public static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("TaskBackups", isDirectory: true)
  }

  /// Loads the non-secret active generation index when present.
  public func loadIndex() -> IndexRecord? {
    let url = directoryURL.appendingPathComponent(Self.indexFilename, isDirectory: false)
    guard let data = try? Data(contentsOf: url) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(IndexRecord.self, from: data)
  }

  /// Returns the active verified archive URL when it exists on disk.
  public func activeArchiveURL(fileManager: FileManager = .default) -> URL? {
    guard let index = loadIndex(),
      !index.activeFilename.isEmpty,
      !index.activeFilename.contains("/"),
      !index.activeFilename.contains("\\")
    else {
      return nil
    }
    let url = directoryURL.appendingPathComponent(index.activeFilename, isDirectory: false)
    return fileManager.fileExists(atPath: url.path) ? url : nil
  }

  /// Encrypts, verifies offline, and atomically promotes a complete non-empty generation.
  public func writeAndVerifyGeneration(
    payload: TaskArchivePayload,
    password: String,
    iterations: Int = EncryptedArchiveContainer.defaultPBKDF2Iterations,
    fileManager: FileManager = .default
  ) throws -> IndexRecord {
    guard payload.isComplete else {
      throw TaskArchiveError.incompleteCapture(
        payload.incompleteReasons.joined(separator: "; ")
      )
    }
    guard !payload.tasks.isEmpty else {
      throw TaskArchiveError.incompleteCapture("Capture contains zero tasks.")
    }

    do {
      try fileManager.createDirectory(
        at: directoryURL,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
    } catch {
      throw TaskArchiveError.storageFailed(error.localizedDescription)
    }

    let ciphertext = try TaskMetadataArchiveService.seal(
      payload: payload,
      password: password,
      iterations: iterations
    )
    let archiveSHA = TaskMetadataValidator.sha256Hex(ciphertext)
    let stagingURL = directoryURL.appendingPathComponent(
      ".staging-\(UUID().uuidString).\(Self.archiveExtension)",
      isDirectory: false
    )
    let finalFilename = "tasks-\(String(archiveSHA.prefix(16))).\(Self.archiveExtension)"
    let finalURL = directoryURL.appendingPathComponent(finalFilename, isDirectory: false)

    defer {
      if fileManager.fileExists(atPath: stagingURL.path) {
        try? fileManager.removeItem(at: stagingURL)
      }
    }

    try Self.writePrivateFile(ciphertext, to: stagingURL)

    // Reopen and validate the staged ciphertext offline before promoting.
    let verified = try TaskMetadataArchiveService.openAndValidateOffline(
      at: stagingURL,
      password: password
    )
    guard verified.payload.counts == payload.counts else {
      throw TaskArchiveError.validationFailed("Staged task archive counts did not match.")
    }

    guard Darwin.rename(stagingURL.path, finalURL.path) == 0 else {
      throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
    }

    let normalizedCapturedAt = Date(
      timeIntervalSince1970: payload.capturedAt.timeIntervalSince1970.rounded(.down)
    )
    let record = IndexRecord(
      activeFilename: finalFilename,
      capturedAt: normalizedCapturedAt,
      counts: payload.counts,
      archiveSHA256: archiveSHA
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let indexData: Data
    do {
      indexData = try encoder.encode(record)
    } catch {
      throw TaskArchiveError.storageFailed("Failed to encode task backup index.")
    }

    let indexStagingURL = directoryURL.appendingPathComponent(
      ".staging-index-\(UUID().uuidString).json",
      isDirectory: false
    )
    let indexURL = directoryURL.appendingPathComponent(Self.indexFilename, isDirectory: false)
    defer {
      if fileManager.fileExists(atPath: indexStagingURL.path) {
        try? fileManager.removeItem(at: indexStagingURL)
      }
    }
    try Self.writePrivateFile(indexData, to: indexStagingURL)
    guard Darwin.rename(indexStagingURL.path, indexURL.path) == 0 else {
      throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
    }
    return record
  }

  private static func writePrivateFile(_ data: Data, to url: URL) throws {
    let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else {
      throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
    }
    defer { Darwin.close(fd) }
    try data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return }
      var remaining = rawBuffer.count
      var offset = 0
      while remaining > 0 {
        let written = Darwin.write(fd, base.advanced(by: offset), remaining)
        if written < 0 {
          if errno == EINTR { continue }
          throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
        }
        offset += written
        remaining -= written
      }
    }
    guard Darwin.fsync(fd) == 0 else {
      throw TaskArchiveError.storageFailed(String(cString: strerror(errno)))
    }
    _ = Darwin.chmod(url.path, 0o600)
  }
}
