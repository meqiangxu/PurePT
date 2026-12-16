import AppIntents
import Foundation
import PurePTCore

/// Action options for setting or toggling PurePT Turtle Mode (Alt-Speed).
enum TurtleModeAction: String, AppEnum, Sendable {
  case enable
  case disable
  case toggle

  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Turtle Mode Action")
  }

  static var caseDisplayRepresentations: [TurtleModeAction: DisplayRepresentation] {
    [
      .enable: DisplayRepresentation(
        title: "Enable",
        image: .init(systemName: "tortoise.fill")
      ),
      .disable: DisplayRepresentation(
        title: "Disable",
        image: .init(systemName: "hare.fill")
      ),
      .toggle: DisplayRepresentation(
        title: "Toggle",
        image: .init(systemName: "tortoise")
      ),
    ]
  }
}

/// Live transfer speeds, torrent counts, and PT compliance status exposed to Shortcuts.
struct TransferStatusEntity: AppEntity, Sendable {
  static let idPrefix = "transfer-status-"

  static func identifier(for profileID: UUID) -> String {
    "\(idPrefix)\(profileID.uuidString)"
  }

  static func profileID(from identifier: String) -> UUID? {
    guard identifier.hasPrefix(idPrefix) else { return nil }
    return UUID(uuidString: String(identifier.dropFirst(idPrefix.count)))
  }

  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Transfer Status")
  }

  static var defaultQuery: TransferStatusEntityQuery {
    TransferStatusEntityQuery()
  }

  let id: String

  @Property(title: "Server Name")
  var serverName: String

  @Property(title: "Upload Speed")
  var uploadSpeed: String

  @Property(title: "Download Speed")
  var downloadSpeed: String

  @Property(title: "Upload Speed (Bytes/s)")
  var uploadSpeedBytesPerSecond: Int

  @Property(title: "Download Speed (Bytes/s)")
  var downloadSpeedBytesPerSecond: Int

  @Property(title: "Active Torrents")
  var activeTorrentCount: Int

  @Property(title: "Paused Torrents")
  var pausedTorrentCount: Int

  @Property(title: "Total Torrents")
  var totalTorrentCount: Int

  @Property(title: "PT Safe Mode")
  var isPTSafe: Bool

  @Property(title: "PT Safe Status")
  var ptSafeStatus: String

  @Property(title: "Turtle Mode")
  var isTurtleModeEnabled: Bool

  @Property(title: "Status Summary")
  var summary: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(
      title: "↑ \(uploadSpeed) · ↓ \(downloadSpeed)",
      subtitle: "\(serverName) · \(ptSafeStatus)",
      image: .init(systemName: "arrow.up.arrow.down.circle")
    )
  }

  init(
    id: String,
    serverName: String,
    uploadSpeed: String,
    downloadSpeed: String,
    uploadSpeedBytesPerSecond: Int,
    downloadSpeedBytesPerSecond: Int,
    activeTorrentCount: Int,
    pausedTorrentCount: Int,
    totalTorrentCount: Int,
    isPTSafe: Bool,
    ptSafeStatus: String,
    isTurtleModeEnabled: Bool,
    summary: String
  ) {
    self.id = id
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.uploadSpeed = uploadSpeed
    self.downloadSpeed = downloadSpeed
    self.uploadSpeedBytesPerSecond = uploadSpeedBytesPerSecond
    self.downloadSpeedBytesPerSecond = downloadSpeedBytesPerSecond
    self.activeTorrentCount = activeTorrentCount
    self.pausedTorrentCount = pausedTorrentCount
    self.totalTorrentCount = totalTorrentCount
    self.isPTSafe = isPTSafe
    self.ptSafeStatus = ptSafeStatus
    self.isTurtleModeEnabled = isTurtleModeEnabled
    self.summary = SensitiveTextRedactor.redactSensitiveText(summary)
  }
}

/// Entity query resolving live `TransferStatusEntity` snapshots by identifier.
struct TransferStatusEntityQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [TransferStatusEntity] {
    try await PurePTIntentRuntime.resolvedService().transferStatusEntities(for: identifiers)
  }
}

/// Non-secret server profile representation exposed to macOS Shortcuts and Spotlight.
struct ServerProfileEntity: AppEntity, Sendable {
  static var typeDisplayRepresentation: TypeDisplayRepresentation {
    TypeDisplayRepresentation(name: "Server Profile")
  }

  static var defaultQuery: ServerProfileEntityQuery {
    ServerProfileEntityQuery()
  }

  let id: UUID

  @Property(title: "Name")
  var name: String

  @Property(title: "Address")
  var address: String

  @Property(title: "Local Server")
  var isLocal: Bool

  @Property(title: "Active")
  var isActive: Bool

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(
      title: "\(name)",
      subtitle: "\(address)",
      image: .init(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
    )
  }

  init(
    id: UUID,
    name: String,
    address: String,
    isLocal: Bool,
    isActive: Bool
  ) {
    self.id = id
    self.name = SensitiveTextRedactor.redactSensitiveText(name)
    self.address = SensitiveTextRedactor.redactSensitiveText(address)
    self.isLocal = isLocal
    self.isActive = isActive
  }
}

/// String-searchable entity query for saved `ServerProfile` entries.
struct ServerProfileEntityQuery: EntityStringQuery {
  func entities(for identifiers: [UUID]) async throws -> [ServerProfileEntity] {
    PurePTIntentRuntime.resolvedService().serverProfileEntities(for: identifiers)
  }

  func entities(matching string: String) async throws -> [ServerProfileEntity] {
    PurePTIntentRuntime.resolvedService().serverProfileEntities(matching: string)
  }

  func suggestedEntities() async throws -> [ServerProfileEntity] {
    PurePTIntentRuntime.resolvedService().allServerProfileEntities()
  }
}
