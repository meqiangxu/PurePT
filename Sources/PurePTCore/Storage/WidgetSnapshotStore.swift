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
    appGroupIdentifier: String = PurePTStore.sharedAppGroupIdentifier,
    fileName: String = WidgetSnapshotStore.defaultFileName,
    fileManager: FileManager = .default
  ) {
    self.fileURL = Self.defaultFileURL(
      appGroupIdentifier: appGroupIdentifier,
      fileName: fileName,
      fileManager: fileManager
    )
  }

  /// Resolves the App Group container snapshot path with an Application Support fallback.
  public static func defaultFileURL(
    appGroupIdentifier: String = PurePTStore.sharedAppGroupIdentifier,
    fileName: String = WidgetSnapshotStore.defaultFileName,
    fileManager: FileManager = .default
  ) -> URL {
    if let containerURL = fileManager.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupIdentifier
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
    try data.write(to: fileURL, options: [.atomic])
    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
  }

  /// Loads and validates `WidgetStatusSnapshot`, returning `nil` when no file exists.
  public func loadStrict() throws -> WidgetStatusSnapshot? {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return nil
    }
    let data = try Data(contentsOf: fileURL)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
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
