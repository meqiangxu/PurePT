import CryptoKit
import Darwin
import Foundation

/// Warning surfaced when choosing an encrypted copy destination.
public enum BackupCopyDestinationWarning: Equatable, Hashable, Sendable {
  /// The destination is on the same physical volume as the local backup.
  case sameVolumeAsLocalBackup
  /// The destination appears to be inside a cloud-synced folder.
  case cloudSyncedLocation(String)
  /// Folder protection or volume identity could not be fully verified.
  case uncertainProtection
}

/// Outcome of copying a verified local encrypted backup to another location.
public struct BackupCopyResult: Equatable, Sendable {
  /// Destination URL of the verified encrypted copy.
  public let destinationURL: URL
  /// Size of the copied ciphertext file in bytes.
  public let byteSize: Int64
  /// SHA-256 hex digest verified across both source and copied files.
  public let sha256Hex: String
  /// Non-fatal warnings detected for the chosen destination.
  public let warnings: [BackupCopyDestinationWarning]

  /// Creates a copy verification result.
  public init(
    destinationURL: URL,
    byteSize: Int64,
    sha256Hex: String,
    warnings: [BackupCopyDestinationWarning]
  ) {
    self.destinationURL = destinationURL
    self.byteSize = byteSize
    self.sha256Hex = sha256Hex
    self.warnings = warnings
  }
}

/// Manages private local backup storage, atomic generation promotion, and encrypted copy export.
public struct SettingsBackupStorage: Sendable {
  private static let indexLock = NSLock()

  /// Filename of the non-secret metadata index stored in the local backups folder.
  public static let indexFilename = "backup-index.json"
  /// File extension for encrypted PurePT settings backup archives.
  public static let archiveExtension = "pureptbackup"

  /// Root directory holding managed local backups and rollback metadata.
  public let directoryURL: URL

  /// Creates storage rooted at `directoryURL` (defaults to Application Support/PurePT/Backups).
  public init(directoryURL: URL = SettingsBackupStorage.defaultDirectoryURL()) {
    self.directoryURL = directoryURL.standardizedFileURL
  }

  /// Returns the default private local backups directory (`0700`, outside iCloud/Desktop).
  public static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("Backups", isDirectory: true)
  }

  /// Directory used for transactional restore rollback journals.
  public var rollbackDirectoryURL: URL {
    directoryURL.appendingPathComponent(".rollback", isDirectory: true)
  }

  /// Loads the non-secret local metadata index if present and valid.
  public func loadMetadataIndex() -> BackupMetadataRecord? {
    let indexURL = directoryURL.appendingPathComponent(Self.indexFilename, isDirectory: false)
    guard let data = try? Data(contentsOf: indexURL) else {
      return nil
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(BackupMetadataRecord.self, from: data)
  }

  /// Returns the URL of the active verified local archive file, if it exists on disk.
  public func activeArchiveURL(fileManager: FileManager = .default) -> URL? {
    guard let index = loadMetadataIndex(),
      !index.activeFilename.isEmpty,
      !index.activeFilename.contains("/"),
      !index.activeFilename.contains("\\")
    else {
      return nil
    }
    let url = directoryURL.appendingPathComponent(index.activeFilename, isDirectory: false)
    return fileManager.fileExists(atPath: url.path) ? url : nil
  }

  /// Encrypts, stages, reopens, verifies, and atomically promotes a new backup generation.
  public func writeAndVerifyGeneration(
    payload: SettingsBackupPayload,
    password: String,
    iterations: Int = EncryptedArchiveContainer.defaultPBKDF2Iterations,
    verifyRehearsal: Bool = true,
    beforePromoteHook: (@Sendable () throws -> Void)? = nil,
    fileManager: FileManager = .default
  ) throws -> BackupMetadataRecord {
    try ensurePrivateDirectory(directoryURL, fileManager: fileManager)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let plaintext: Data
    do {
      plaintext = try encoder.encode(payload)
    } catch {
      throw SettingsBackupError.storageFailed("Failed to encode backup payload.")
    }

    let ciphertext = try EncryptedArchiveContainer.seal(
      plaintext: plaintext,
      password: password,
      archiveType: EncryptedArchiveContainer.settingsBackupArchiveType,
      iterations: iterations
    )

    let opaqueID = Self.randomOpaqueHex(byteCount: 12)
    let stagingURL = directoryURL.appendingPathComponent(
      ".staging-\(UUID().uuidString).\(Self.archiveExtension)",
      isDirectory: false
    )
    let finalFilename = "backup-\(opaqueID).\(Self.archiveExtension)"
    let finalURL = directoryURL.appendingPathComponent(finalFilename, isDirectory: false)

    defer {
      if fileManager.fileExists(atPath: stagingURL.path) {
        try? fileManager.removeItem(at: stagingURL)
      }
    }

    do {
      try Self.writePrivateFile(ciphertext, to: stagingURL)
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }

    if verifyRehearsal {
      _ = try SettingsBackupRestoreEngine.testArchive(at: stagingURL, password: password)
    } else {
      let reopenedData = try Data(contentsOf: stagingURL)
      let (_, reopenedPlaintext) = try EncryptedArchiveContainer.open(
        reopenedData,
        password: password,
        expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
      )
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      let decoded = try decoder.decode(SettingsBackupPayload.self, from: reopenedPlaintext)
      try SettingsBackupRestoreEngine.validatePayload(decoded)
    }

    if let beforePromoteHook {
      try beforePromoteHook()
    }

    Self.indexLock.lock()
    defer { Self.indexLock.unlock() }
    let previousFilename = loadMetadataIndex()?.activeFilename
    guard Darwin.rename(stagingURL.path, finalURL.path) == 0 else {
      let message = String(cString: strerror(errno))
      throw SettingsBackupError.storageFailed(message)
    }

    let verifiedAt = Date()
    var record = BackupMetadataRecord(
      activeFilename: finalFilename,
      capturedAt: payload.capturedAt,
      lastVerifiedAt: verifiedAt,
      lastVerificationSucceeded: true,
      recordCounts: payload.recordCounts,
      scope: "mac-settings-offline",
      exclusions: payload.exclusions.excludedCategories,
      byteSize: Int64(ciphertext.count)
    )
    record.verifiedDigest = Self.sha256Hex(ciphertext)
    do {
      try writeMetadataIndex(record, fileManager: fileManager)
    } catch {
      try? fileManager.removeItem(at: finalURL)
      throw error
    }

    if let previousFilename,
      previousFilename != finalFilename,
      !previousFilename.contains("/")
    {
      let oldURL = directoryURL.appendingPathComponent(previousFilename, isDirectory: false)
      try? fileManager.removeItem(at: oldURL)
    }

    return record
  }

  /// Updates the last verification timestamp and outcome in the local metadata index.
  public func recordVerificationResult(
    succeeded: Bool,
    archiveURL: URL? = nil,
    at date: Date = Date(),
    fileManager: FileManager = .default
  ) throws {
    Self.indexLock.lock()
    defer { Self.indexLock.unlock() }
    guard var index = loadMetadataIndex(),
      archiveURL == nil || archiveURL?.lastPathComponent == index.activeFilename
    else { return }
    index.lastVerifiedAt = date
    index.lastVerificationSucceeded = succeeded
    try writeMetadataIndex(index, fileManager: fileManager)
  }

  /// Validates a copy destination and returns any same-disk or cloud-sync warnings.
  public func inspectCopyDestination(
    _ destinationURL: URL,
    overwrite: Bool = false,
    fileManager: FileManager = .default
  ) throws -> [BackupCopyDestinationWarning] {
    let standardized = destinationURL.standardizedFileURL
    let parentURL = standardized.deletingLastPathComponent()

    if let unmountedVolume = Self.detectUnmountedVolumeName(
      for: standardized, fileManager: fileManager)
    {
      throw SettingsBackupError.destinationUnavailable(
        L10n.format("Volume \"%@\" is not mounted.", unmountedVolume)
      )
    }

    var isDir: ObjCBool = false
    guard fileManager.fileExists(atPath: parentURL.path, isDirectory: &isDir), isDir.boolValue
    else {
      throw SettingsBackupError.destinationUnavailable(
        L10n.string("The destination folder does not exist.")
      )
    }

    if fileManager.fileExists(atPath: standardized.path) && !overwrite {
      throw SettingsBackupError.destinationAlreadyExists(standardized.lastPathComponent)
    }

    var warnings: [BackupCopyDestinationWarning] = []
    let localValues = try? directoryURL.resourceValues(forKeys: [.volumeIdentifierKey])
    let destValues = try? parentURL.resourceValues(forKeys: [.volumeIdentifierKey])
    if let localID = localValues?.volumeIdentifier as? NSObject,
      let destID = destValues?.volumeIdentifier as? NSObject
    {
      if localID.isEqual(destID) {
        warnings.append(.sameVolumeAsLocalBackup)
      }
    } else {
      warnings.append(.uncertainProtection)
    }

    if let provider = Self.detectCloudSyncProvider(forPath: standardized.path) {
      warnings.append(.cloudSyncedLocation(provider))
    }

    return warnings
  }

  /// Copies the verified local ciphertext verbatim to `destinationURL` and verifies SHA-256.
  public func saveEncryptedCopy(
    to destinationURL: URL,
    overwrite: Bool = false,
    fileManager: FileManager = .default
  ) throws -> BackupCopyResult {
    guard let sourceURL = activeArchiveURL(fileManager: fileManager) else {
      throw SettingsBackupError.noActiveBackup
    }
    let warnings = try inspectCopyDestination(
      destinationURL,
      overwrite: overwrite,
      fileManager: fileManager
    )
    let standardized = destinationURL.standardizedFileURL
    let sourceData: Data
    do {
      sourceData = try Data(contentsOf: sourceURL)
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }
    let sourceDigest = Self.sha256Hex(sourceData)
    guard let metadata = loadMetadataIndex(),
      metadata.activeFilename == sourceURL.lastPathComponent,
      metadata.verifiedDigest == sourceDigest, metadata.byteSize == Int64(sourceData.count)
    else {
      throw SettingsBackupError.copyVerificationFailed(
        L10n.string("The local backup has changed. Create a new backup before copying."))
    }

    let tempURL = standardized.deletingLastPathComponent().appendingPathComponent(
      ".purept-copy-\(UUID().uuidString).tmp",
      isDirectory: false
    )
    defer {
      if fileManager.fileExists(atPath: tempURL.path) {
        try? fileManager.removeItem(at: tempURL)
      }
    }

    do {
      try Self.writePrivateFile(sourceData, to: tempURL)
      let copiedData = try Data(contentsOf: tempURL)
      let copiedDigest = Self.sha256Hex(copiedData)
      guard copiedDigest == sourceDigest && copiedData.count == sourceData.count else {
        throw SettingsBackupError.copyVerificationFailed(
          L10n.string("Copied file checksum did not match the local backup.")
        )
      }

      if overwrite {
        guard Darwin.rename(tempURL.path, standardized.path) == 0 else {
          let message = String(cString: strerror(errno))
          throw SettingsBackupError.storageFailed(message)
        }
      } else {
        guard Darwin.renamex_np(tempURL.path, standardized.path, UInt32(RENAME_EXCL)) == 0 else {
          if errno == EEXIST {
            throw SettingsBackupError.destinationAlreadyExists(standardized.lastPathComponent)
          }
          let message = String(cString: strerror(errno))
          throw SettingsBackupError.storageFailed(message)
        }
      }
    } catch let backupError as SettingsBackupError {
      throw backupError
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }

    return BackupCopyResult(
      destinationURL: standardized,
      byteSize: Int64(sourceData.count),
      sha256Hex: sourceDigest,
      warnings: warnings
    )
  }

  /// Detects if a path targets `/Volumes/<name>/...` where `<name>` is not currently mounted.
  public static func detectUnmountedVolumeName(
    for url: URL,
    fileManager: FileManager = .default
  ) -> String? {
    let path = url.standardizedFileURL.path
    guard path.hasPrefix("/Volumes/") else { return nil }
    let components = path.split(separator: "/", omittingEmptySubsequences: true)
    guard components.count >= 2, components[0] == "Volumes" else { return nil }
    let volumeName = String(components[1])
    let volumeURL = URL(fileURLWithPath: "/Volumes/\(volumeName)", isDirectory: true)

    guard fileManager.fileExists(atPath: volumeURL.path) else {
      return volumeName
    }
    let mountedVolumes =
      fileManager.mountedVolumeURLs(
        includingResourceValuesForKeys: nil,
        options: []
      ) ?? []
    let standardizedVolumePath = volumeURL.standardizedFileURL.path
    let isMounted = mountedVolumes.contains {
      $0.standardizedFileURL.path == standardizedVolumePath
    }
    if !isMounted {
      return volumeName
    }
    return nil
  }

  /// Returns a cloud-sync provider label when `path` resides inside a known synced folder.
  public static func detectCloudSyncProvider(forPath path: String) -> String? {
    let lower = path.lowercased()
    if lower.contains("/library/mobile documents/") || lower.contains("/icloud drive/") {
      return "iCloud Drive"
    }
    if lower.contains("/dropbox/") || lower.hasSuffix("/dropbox") {
      return "Dropbox"
    }
    if lower.contains("/onedrive") || lower.contains("/library/cloudstorage/onedrive") {
      return "OneDrive"
    }
    if lower.contains("/google drive") || lower.contains("/library/cloudstorage/googledrive") {
      return "Google Drive"
    }
    return nil
  }

  private func writeMetadataIndex(
    _ record: BackupMetadataRecord,
    fileManager: FileManager
  ) throws {
    try ensurePrivateDirectory(directoryURL, fileManager: fileManager)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let data: Data
    do {
      data = try encoder.encode(record)
    } catch {
      throw SettingsBackupError.storageFailed("Failed to encode backup index.")
    }
    let indexURL = directoryURL.appendingPathComponent(Self.indexFilename, isDirectory: false)
    let stagingURL = directoryURL.appendingPathComponent(
      ".index-\(UUID().uuidString).tmp",
      isDirectory: false
    )
    defer {
      if fileManager.fileExists(atPath: stagingURL.path) {
        try? fileManager.removeItem(at: stagingURL)
      }
    }
    do {
      try Self.writePrivateFile(data, to: stagingURL)
      guard Darwin.rename(stagingURL.path, indexURL.path) == 0 else {
        let message = String(cString: strerror(errno))
        throw SettingsBackupError.storageFailed(message)
      }
    } catch let backupError as SettingsBackupError {
      throw backupError
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }
  }

  private func ensurePrivateDirectory(_ url: URL, fileManager: FileManager) throws {
    do {
      try fileManager.createDirectory(
        at: url,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }
  }

  private static func writePrivateFile(_ data: Data, to url: URL) throws {
    let flags = O_WRONLY | O_CREAT | O_TRUNC
    let fd = Darwin.open(url.path, flags, 0o600)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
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
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        offset += written
        remaining -= written
      }
    }
    guard Darwin.fsync(fd) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    _ = Darwin.chmod(url.path, 0o600)
  }

  private static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func randomOpaqueHex(byteCount: Int) -> String {
    var bytes = Data(count: byteCount)
    bytes.withUnsafeMutableBytes { buffer in
      if let base = buffer.baseAddress {
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, base)
      }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }
}
