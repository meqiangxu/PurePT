import Darwin
import Foundation

/// Errors raised when validating or persisting `WidgetStatusSnapshot` files.
public enum WidgetSnapshotStoreError: LocalizedError, Equatable, Sendable {
  /// Stored snapshot declared an incompatible schema version.
  case unsupportedSchemaVersion(Int)

  /// Localized error message.
  public var errorDescription: String? {
    switch self {
    case .unsupportedSchemaVersion(let version):
      return "Unsupported widget snapshot schema version: \(version)."
    }
  }
}

/// Atomic, restrictive-permission persistence store for redacted `WidgetStatusSnapshot` files.
public struct WidgetSnapshotStore: Sendable {
  /// Default JSON filename used in App Group or Application Support storage.
  public static let defaultFileName = "widget-snapshot.json"

  /// Destination JSON file URL.
  public let fileURL: URL

  /// Creates a store writing to an explicit file URL (ideal for tests and CLI overrides).
  public init(fileURL: URL) {
    self.fileURL = fileURL
  }

  /// Creates a store targeting the shared App Group container or Application Support fallback.
  public init(
    appGroupIdentifier: String = PurePTStore.resolveAppGroupIdentifier(),
    fileName: String = WidgetSnapshotStore.defaultFileName,
    fileManager: FileManager = .default
  ) {
    self.fileURL = Self.defaultFileURL(
      appGroupIdentifier: appGroupIdentifier,
      fileName: fileName,
      fileManager: fileManager
    )
  }

  /// Returns the resolved App Group container directory URL when entitlements permit access.
  public static func resolvedAppGroupContainerURL(
    appGroupIdentifier: String = PurePTStore.resolveAppGroupIdentifier(),
    fileManager: FileManager = .default
  ) -> URL? {
    let trimmed = appGroupIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("$(") else {
      return nil
    }
    return fileManager.containerURL(forSecurityApplicationGroupIdentifier: trimmed)
  }

  /// Resolves the App Group container snapshot path with an Application Support fallback.
  public static func defaultFileURL(
    appGroupIdentifier: String = PurePTStore.resolveAppGroupIdentifier(),
    fileName: String = WidgetSnapshotStore.defaultFileName,
    fileManager: FileManager = .default
  ) -> URL {
    if let containerURL = resolvedAppGroupContainerURL(
      appGroupIdentifier: appGroupIdentifier,
      fileManager: fileManager
    ) {
      return containerURL.appendingPathComponent(fileName)
    }
    let appSupport =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
        "Library/Application Support",
        isDirectory: true
      )
    return
      appSupport
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent(fileName)
  }

  /// Atomically writes `snapshot` to disk with `0o600` POSIX permissions.
  public func save(_ snapshot: WidgetStatusSnapshot) throws {
    let fileManager = FileManager.default
    let parentDir = fileURL.deletingLastPathComponent()
    if !fileManager.fileExists(atPath: parentDir.path) {
      try fileManager.createDirectory(
        at: parentDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
    }

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(snapshot)
    try Self.writeAtomicallyRestrictive(data, to: fileURL, in: parentDir)
  }

  private static func writeAtomicallyRestrictive(
    _ data: Data,
    to destinationURL: URL,
    in parentDir: URL
  ) throws {
    let tempURL = parentDir.appendingPathComponent(
      ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp"
    )
    let fd: Int32 = tempURL.withUnsafeFileSystemRepresentation { pathPtr in
      guard let pathPtr else {
        errno = EINVAL
        return -1
      }
      return Darwin.open(
        pathPtr,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        mode_t(0o600)
      )
    }
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var isClosed = false
    var didRename = false
    defer {
      if !isClosed {
        _ = Darwin.close(fd)
      }
      if !didRename {
        tempURL.withUnsafeFileSystemRepresentation { ptr in
          if let ptr {
            _ = Darwin.unlink(ptr)
          }
        }
      }
    }

    guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    try data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else { return }
      var totalWritten = 0
      while totalWritten < rawBuffer.count {
        let remaining = rawBuffer.count - totalWritten
        let written = Darwin.write(fd, baseAddress.advanced(by: totalWritten), remaining)
        if written < 0 {
          if errno == EINTR {
            continue
          }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if written == 0 {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        totalWritten += written
      }
    }

    let closeStatus = Darwin.close(fd)
    isClosed = true
    if closeStatus != 0 && errno != EINTR {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    let renameStatus = tempURL.withUnsafeFileSystemRepresentation { srcPtr in
      destinationURL.withUnsafeFileSystemRepresentation { dstPtr in
        guard let srcPtr, let dstPtr else {
          errno = EINVAL
          return Int32(-1)
        }
        return Darwin.rename(srcPtr, dstPtr)
      }
    }
    guard renameStatus == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    didRename = true
  }

  private struct SnapshotSchemaHeader: Decodable {
    let schemaVersion: Int
  }

  private static func isFileNotFoundError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain {
      return nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError
    }
    if nsError.domain == NSPOSIXErrorDomain {
      return nsError.code == Int(ENOENT)
    }
    return false
  }

  /// Loads and validates `WidgetStatusSnapshot`, returning `nil` when no file exists.
  public func loadStrict() throws -> WidgetStatusSnapshot? {
    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch {
      if Self.isFileNotFoundError(error) {
        return nil
      }
      throw error
    }
    return try Self.decode(data)
  }

  /// Loads a timeline snapshot and remembers excessive future skew until atomic replacement.
  public func loadForTimeline(
    at date: Date,
    staleAfter: TimeInterval
  ) throws -> (snapshot: WidgetStatusSnapshot, freshness: WidgetStatusSnapshot.Freshness)? {
    // Read and mark the same inode, even if the app publishes a replacement concurrently.
    let fd = fileURL.withUnsafeFileSystemRepresentation { path in
      guard let path else {
        errno = EINVAL
        return Int32(-1)
      }
      return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    }
    guard fd >= 0 else {
      if errno == ENOENT { return nil }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    let snapshot = try Self.decode(file.readToEnd() ?? Data())
    let marker = "com.purept.widget.future-timestamp"
    if fgetxattr(fd, marker, nil, 0, 0, 0) >= 0 {
      return (snapshot, .stale)
    }
    guard errno == ENOATTR else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let skew = snapshot.updatedAt.timeIntervalSince(date)
    if skew.isFinite, skew > WidgetStatusSnapshot.maximumFutureSkewSeconds {
      var flag: UInt8 = 1
      guard fsetxattr(fd, marker, &flag, 1, 0, 0) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      return (snapshot, .stale)
    }
    return (snapshot, snapshot.freshness(at: date, staleAfter: staleAfter))
  }

  private static func decode(_ data: Data) throws -> WidgetStatusSnapshot {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    // Check schema version before decoding v1 fields so incompatible future schemas report
    // unsupportedVersion instead of corrupt.
    if let header = try? decoder.decode(SnapshotSchemaHeader.self, from: data),
      header.schemaVersion != WidgetStatusSnapshot.currentSchemaVersion
    {
      throw WidgetSnapshotStoreError.unsupportedSchemaVersion(header.schemaVersion)
    }
    let snapshot = try decoder.decode(WidgetStatusSnapshot.self, from: data)
    guard snapshot.schemaVersion == WidgetStatusSnapshot.currentSchemaVersion else {
      throw WidgetSnapshotStoreError.unsupportedSchemaVersion(snapshot.schemaVersion)
    }
    return snapshot
  }

  /// Loads `WidgetStatusSnapshot` or returns `nil` when missing or unreadable.
  public func load() -> WidgetStatusSnapshot? {
    try? loadStrict()
  }

  /// Deletes the persisted snapshot file if present.
  public func remove() throws {
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: fileURL.path) {
      try fileManager.removeItem(at: fileURL)
    }
  }
}
