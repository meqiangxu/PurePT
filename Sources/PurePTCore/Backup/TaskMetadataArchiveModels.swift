import Foundation

/// Errors thrown during task metadata backup, offline validation, or original recovery.
public enum TaskArchiveError: LocalizedError, Equatable, Sendable {
  /// The requested archive container type or framing was invalid.
  case invalidContainer(String)
  /// The task archive schema version is newer than this app supports.
  case unsupportedSchemaVersion(Int)
  /// The archive manifest failed integrity or reference checks.
  case validationFailed(String)
  /// A capture was incomplete or empty and cannot replace an existing verified generation.
  case incompleteCapture(String)
  /// Manual recovery was attempted without acknowledging plaintext credential exposure.
  case plaintextWarningNotAcknowledged
  /// Recovery destination matched a known watch folder and was rejected.
  case watchFolderRejected(String)
  /// Recovery destination already contains a file with the same name.
  case destinationFileExists(String)
  /// Recovery destination is unavailable or not a writable directory.
  case destinationUnavailable(String)
  /// Storage read or write failed while processing an archive or recovered file.
  case storageFailed(String)
  /// Source profile or epoch changed before an async operation finished.
  case staleSource

  /// Localized human-readable description with sensitive text redacted.
  public var errorDescription: String? {
    switch self {
    case .invalidContainer(let detail):
      return L10n.format(
        "The task archive container is invalid: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .unsupportedSchemaVersion(let version):
      return L10n.format(
        "This task archive uses schema version %lld, which this version of PurePT cannot open.",
        Int64(version)
      )
    case .validationFailed(let detail):
      return L10n.format(
        "Task archive validation failed: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .incompleteCapture(let detail):
      return L10n.format(
        "Cannot replace the last verified task archive with an incomplete capture: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .plaintextWarningNotAcknowledged:
      return L10n.string(
        "Confirm that recovered .torrent files may contain plaintext tracker credentials."
      )
    case .watchFolderRejected(let detail):
      return L10n.format(
        "Cannot recover .torrent files into a watch folder: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .destinationFileExists(let name):
      return L10n.format(
        "A file named \"%@\" already exists in the recovery folder.",
        SensitiveTextRedactor.redactSensitiveText(name)
      )
    case .destinationUnavailable(let detail):
      return L10n.format(
        "The chosen recovery folder is unavailable: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .storageFailed(let detail):
      return L10n.format(
        "Task archive storage operation failed: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .staleSource:
      return L10n.string(
        "The source server changed before metadata capture finished. Retry the capture."
      )
    }
  }
}

/// Scope describing which daemon tasks are included in a capture.
public enum TaskArchiveCaptureScope: Codable, Equatable, Sendable {
  /// Capture every task reported by the source server.
  case server
  /// Capture only the explicitly selected torrent identities.
  case selection([String])

  /// Returns a stable human-readable summary label for this scope.
  public var summaryLabel: String {
    switch self {
    case .server:
      return "server"
    case .selection(let ids):
      return "selection(\(ids.count))"
    }
  }
}

/// Warnings surfaced during capture preview, offline inspection, or recovery.
public enum TaskArchiveWarning: String, Codable, Equatable, Hashable, Sendable {
  /// Embedded original torrent files can contain private tracker credentials.
  case originalsMayContainCredentials
  /// Recovery writes plaintext torrent files containing tracker credentials to disk.
  case plaintextCredentialsOnDisk
  /// Recovery destination appears to be inside a cloud-synced or auto-import folder.
  case autoImportOrCloudSyncedDestination
  /// Source capture is missing entries or changed while reading metadata.
  case incompleteSourceCapture
  /// An archive proves only its contents and not daemon state or tracker acceptance.
  case archiveDoesNotProveRestore
}

/// Metadata provenance describing how a task entry or original file was obtained.
public enum TaskMetadataProvenance: String, Codable, Equatable, Hashable, Sendable {
  /// Metadata was captured from a live daemon RPC listing.
  case liveDaemonInventory
  /// Original bytes were exported directly from a compatible qBittorrent backend.
  case qbittorrentExport
  /// Original bytes were read from an approved local or mounted metadata directory.
  case approvedMetadataFolder
  /// Original bytes were supplied from an explicit user file selection.
  case explicitFileSelection
  /// Original bytes were loaded from an authorized offline task archive.
  case authorizedTaskArchive
  /// Metadata source could not be determined.
  case unknown
}

/// Distinguishes structural validity from confirmation against trusted source evidence.
public enum TaskConfirmationStatus: String, Codable, Equatable, Hashable, Sendable {
  /// Candidate matches canonical identity and trusted tracker and privacy evidence.
  case independentlyConfirmed
  /// Candidate is structurally valid bencode with no live source available for confirmation.
  case structurallyValid
  /// Candidate failed validation or contradicted trusted source evidence.
  case rejected
}

/// Per-task status stored inside a task archive manifest.
public enum TaskMetadataStatus: String, Codable, Equatable, Hashable, Sendable {
  /// Task has a validated original torrent file embedded inside the archive.
  case validatedOriginal
  /// Task has inventory metadata only without an embedded original torrent file.
  case inventoryOnly
  /// Task had conflicting candidates, tracker mismatches, or identity issues.
  case conflict
  /// Task was skipped because its identity or source data could not be resolved safely.
  case skipped
}

/// Explicit resolution outcome for a single task during original file discovery.
public enum TaskOriginalResolutionStatus: String, Codable, Equatable, Hashable, Sendable {
  /// Original file passed format, identity, and tracker consistency checks.
  case validated
  /// No matching original torrent file was found for this task.
  case needsOriginalFile
  /// Task lacked a canonical v1 or v2 infohash identity.
  case unresolvedIdentity
  /// Matching infohash carried a conflicting private flag, host, or announce credential.
  case trackerMismatch
  /// Candidate bytes were corrupt, HTML, magnet text, or an unsupported layout.
  case unsupportedFormat
  /// Backend export or metadata directory was unavailable or denied access.
  case unavailableSource
  /// Multiple distinct candidate variants matched the same identity.
  case conflict
}

/// Safe tracker summary describing hosts and optional announce fingerprint without raw URLs.
public struct TaskTrackerEvidence: Codable, Equatable, Sendable {
  /// Whether the torrent has the BitTorrent private flag enabled.
  public let isPrivate: Bool?
  /// Normalized deduplicated tracker hosts with no paths, userinfo, or query values.
  public let sanitizedHosts: [String]
  /// Optional SHA-256 hex fingerprint of sorted normalized announce URLs for rotation checks.
  public let announceSetFingerprint: String?

  /// Creates redaction-safe tracker comparison evidence.
  public init(
    isPrivate: Bool?,
    sanitizedHosts: [String],
    announceSetFingerprint: String? = nil
  ) {
    self.isPrivate = isPrivate
    self.sanitizedHosts = Array(Set(sanitizedHosts.map { $0.lowercased() })).sorted()
    self.announceSetFingerprint = announceSetFingerprint
  }
}

/// Per-task result emitted by the read-only original file resolver.
public struct TaskOriginalResolutionResult: Codable, Equatable, Sendable {
  /// Canonical task identifier string as requested for resolution.
  public let taskID: String
  /// Explicit outcome status for this task.
  public let status: TaskOriginalResolutionStatus
  /// Indicates whether the candidate was independently confirmed or only structurally valid.
  public let confirmation: TaskConfirmationStatus
  /// Provenance describing where the resolved candidate originated.
  public let provenance: TaskMetadataProvenance
  /// Redacted human-readable explanation of the resolution outcome.
  public let reason: String
  /// Recommended next action for the operator.
  public let nextAction: String
  /// Validated canonical v1 SHA-1 infohash when present.
  public let infoHashV1: String?
  /// Validated canonical v2 SHA-256 infohash when present.
  public let infoHashV2: String?
  /// Sanitized tracker hosts extracted from the candidate when available.
  public let sanitizedTrackerHosts: [String]
  /// SHA-256 hex digest of the validated original bytes when retained.
  public let originalSHA256: String?
  /// Byte count of conflicting variants retained for manual review.
  public let conflictVariantDigests: [String]

  /// Creates a per-task resolution result.
  public init(
    taskID: String,
    status: TaskOriginalResolutionStatus,
    confirmation: TaskConfirmationStatus,
    provenance: TaskMetadataProvenance,
    reason: String,
    nextAction: String,
    infoHashV1: String? = nil,
    infoHashV2: String? = nil,
    sanitizedTrackerHosts: [String] = [],
    originalSHA256: String? = nil,
    conflictVariantDigests: [String] = []
  ) {
    self.taskID = taskID
    self.status = status
    self.confirmation = confirmation
    self.provenance = provenance
    self.reason = SensitiveTextRedactor.redactSensitiveText(reason)
    self.nextAction = SensitiveTextRedactor.redactSensitiveText(nextAction)
    self.infoHashV1 = infoHashV1
    self.infoHashV2 = infoHashV2
    self.sanitizedTrackerHosts = sanitizedTrackerHosts
    self.originalSHA256 = originalSHA256
    self.conflictVariantDigests = conflictVariantDigests
  }
}

/// Separate task counts recorded in previews and archive manifests.
public struct TaskArchiveCounts: Codable, Equatable, Sendable {
  /// Total number of tasks in the capture scope.
  public let selectedCount: Int
  /// Tasks with validated original torrent files embedded inside the archive.
  public let validatedOriginalsCount: Int
  /// Tasks captured with inventory metadata only.
  public let inventoryOnlyCount: Int
  /// Tasks with conflicting variants or tracker mismatches.
  public let conflictCount: Int
  /// Tasks skipped because identity or source data was unresolved.
  public let skippedCount: Int

  /// Creates archive summary counts.
  public init(
    selectedCount: Int,
    validatedOriginalsCount: Int,
    inventoryOnlyCount: Int,
    conflictCount: Int,
    skippedCount: Int
  ) {
    self.selectedCount = selectedCount
    self.validatedOriginalsCount = validatedOriginalsCount
    self.inventoryOnlyCount = inventoryOnlyCount
    self.conflictCount = conflictCount
    self.skippedCount = skippedCount
  }
}

/// Per-task speed, ratio, and idle limits captured without mutating the daemon.
public struct TaskArchiveLimits: Codable, Equatable, Sendable {
  /// Per-torrent share ratio limit value.
  public let seedRatioLimit: Double
  /// Per-torrent share ratio limit mode.
  public let seedRatioMode: Int
  /// Per-torrent idle seeding limit in minutes.
  public let seedIdleLimit: Int
  /// Per-torrent idle seeding limit mode.
  public let seedIdleMode: Int
  /// Per-torrent download cap in kilobytes per second.
  public let downloadLimit: Int
  /// Whether the download cap is enforced.
  public let downloadLimited: Bool
  /// Per-torrent upload cap in kilobytes per second.
  public let uploadLimit: Int
  /// Whether the upload cap is enforced.
  public let uploadLimited: Bool
  /// Whether global daemon speed limits apply to this task.
  public let honorsSessionLimits: Bool
  /// Relative bandwidth priority integer value.
  public let bandwidthPriority: Int

  /// Creates captured task limit values from a live torrent model.
  public init(torrent: Torrent) {
    self.seedRatioLimit = torrent.seedRatioLimit
    self.seedRatioMode = torrent.seedRatioMode.rawValue
    self.seedIdleLimit = torrent.seedIdleLimit
    self.seedIdleMode = torrent.seedIdleMode.rawValue
    self.downloadLimit = torrent.downloadLimit
    self.downloadLimited = torrent.downloadLimited
    self.uploadLimit = torrent.uploadLimit
    self.uploadLimited = torrent.uploadLimited
    self.honorsSessionLimits = torrent.honorsSessionLimits
    self.bandwidthPriority = torrent.bandwidthPriority.rawValue
  }
}

/// Redaction-safe metadata record for a single task inside the encrypted archive manifest.
public struct TaskMetadataRecord: Codable, Equatable, Sendable {
  /// Canonical task identifier string used as the primary lookup key.
  public let taskID: String
  /// Normalized 40-character SHA-1 infohash when known.
  public let infoHashV1: String?
  /// Normalized 64-character SHA-256 infohash when known.
  public let infoHashV2: String?
  /// Optional engine wire identifier recorded strictly separate from canonical identity.
  public let wireID: Int?
  /// Display name of the torrent payload.
  public let name: String
  /// Effective daemon download directory path as reported by the source.
  public let downloadDir: String
  /// Optional relative payload filenames reported by the daemon or validated metainfo.
  public let fileNames: [String]
  /// Optional daemon-side torrent file path reported by Transmission.
  public let daemonTorrentFilePath: String?
  /// Total payload size in bytes when known.
  public let totalSize: Int64?
  /// Normalized deduplicated task labels or tags.
  public let labels: [String]
  /// Optional daemon category name.
  public let category: String?
  /// Optional automatic torrent management flag.
  public let autoManaged: Bool?
  /// Captured per-task ratio, idle, and speed limits.
  public let limits: TaskArchiveLimits?
  /// Whether the private flag is enabled, or nil when unknown.
  public let isPrivate: Bool?
  /// Normalized sanitized tracker hosts with no passkeys or query parameters.
  public let sanitizedTrackerHosts: [String]
  /// Provenance describing how the record metadata was acquired.
  public let provenance: TaskMetadataProvenance
  /// Archive status for this task record.
  public let status: TaskMetadataStatus
  /// Confirmation state relative to trusted source evidence.
  public let confirmation: TaskConfirmationStatus
  /// Optional SHA-256 hex digest linking to an embedded original entry.
  public let embeddedOriginalSHA256: String?
  /// Redacted note explaining skipped, inventory-only, or conflicted status.
  public let statusNote: String?

  /// Creates a redaction-safe task metadata record.
  public init(
    taskID: String,
    infoHashV1: String?,
    infoHashV2: String?,
    wireID: Int?,
    name: String,
    downloadDir: String,
    fileNames: [String],
    daemonTorrentFilePath: String? = nil,
    totalSize: Int64?,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    limits: TaskArchiveLimits?,
    isPrivate: Bool?,
    sanitizedTrackerHosts: [String],
    provenance: TaskMetadataProvenance,
    status: TaskMetadataStatus,
    confirmation: TaskConfirmationStatus,
    embeddedOriginalSHA256: String? = nil,
    statusNote: String? = nil
  ) {
    self.taskID = taskID
    self.infoHashV1 = infoHashV1
    self.infoHashV2 = infoHashV2
    self.wireID = wireID
    self.name = name
    self.downloadDir = downloadDir
    self.fileNames = fileNames
    self.daemonTorrentFilePath = daemonTorrentFilePath
    self.totalSize = totalSize
    self.labels = Array(Set(labels)).sorted()
    self.category = category
    self.autoManaged = autoManaged
    self.limits = limits
    self.isPrivate = isPrivate
    self.sanitizedTrackerHosts = Array(Set(sanitizedTrackerHosts.map { $0.lowercased() })).sorted()
    self.provenance = provenance
    self.status = status
    self.confirmation = confirmation
    self.embeddedOriginalSHA256 = embeddedOriginalSHA256
    self.statusNote = statusNote.map { SensitiveTextRedactor.redactSensitiveText($0) }
  }
}

/// Embedded validated original torrent entry stored strictly inside the encrypted payload.
public struct EmbeddedOriginalTorrent: Codable, Equatable, Sendable {
  /// Task identifier owning this validated original file.
  public let taskID: String
  /// SHA-256 hex digest of the raw original bytes.
  public let sha256Hex: String
  /// Validated 40-character SHA-1 infohash when present.
  public let infoHashV1: String?
  /// Validated 64-character SHA-256 infohash when present.
  public let infoHashV2: String?
  /// Suggested basename for manual recovery; never trusted as a path.
  public let suggestedFilename: String
  /// Exact original torrent file bytes preserved without modification.
  public let rawData: Data

  /// Creates an embedded original torrent entry.
  public init(
    taskID: String,
    sha256Hex: String,
    infoHashV1: String?,
    infoHashV2: String?,
    suggestedFilename: String,
    rawData: Data
  ) {
    self.taskID = taskID
    self.sha256Hex = sha256Hex
    self.infoHashV1 = infoHashV1
    self.infoHashV2 = infoHashV2
    self.suggestedFilename = suggestedFilename
    self.rawData = rawData
  }
}

/// Encrypted payload representing schema version 1 of a PurePT task metadata archive.
public struct TaskArchivePayload: Codable, Equatable, Sendable {
  /// Current payload schema version.
  public static let currentSchemaVersion = 1

  /// Payload schema version integer.
  public let schemaVersion: Int
  /// Source daemon engine identifier.
  public let sourceEngine: String
  /// Source daemon version string when reported.
  public let sourceVersion: String?
  /// Timestamp when this archive payload was captured.
  public let capturedAt: Date
  /// Capture scope defining which tasks were included.
  public let scope: TaskArchiveCaptureScope
  /// Whether original torrent file embedding was explicitly requested.
  public let includedOriginals: Bool
  /// Whether the source capture completed without missing or changing entries.
  public let isComplete: Bool
  /// Redacted reasons explaining why a capture was marked incomplete.
  public let incompleteReasons: [String]
  /// Separate task counts for selection, validated originals, inventory-only, and conflicts.
  public let counts: TaskArchiveCounts
  /// Redaction-safe task inventory records.
  public let tasks: [TaskMetadataRecord]
  /// Validated original torrent bytes stored exclusively inside the encrypted payload.
  public let originals: [EmbeddedOriginalTorrent]
  /// Resolution results corresponding to tasks in the capture scope.
  public let resolutions: [TaskOriginalResolutionResult]

  /// Creates a task metadata archive payload.
  public init(
    schemaVersion: Int = currentSchemaVersion,
    sourceEngine: String,
    sourceVersion: String?,
    capturedAt: Date,
    scope: TaskArchiveCaptureScope,
    includedOriginals: Bool,
    isComplete: Bool,
    incompleteReasons: [String],
    counts: TaskArchiveCounts,
    tasks: [TaskMetadataRecord],
    originals: [EmbeddedOriginalTorrent],
    resolutions: [TaskOriginalResolutionResult]
  ) {
    self.schemaVersion = schemaVersion
    self.sourceEngine = sourceEngine
    self.sourceVersion = sourceVersion
    self.capturedAt = capturedAt
    self.scope = scope
    self.includedOriginals = includedOriginals
    self.isComplete = isComplete
    self.incompleteReasons = incompleteReasons.map {
      SensitiveTextRedactor.redactSensitiveText($0)
    }
    self.counts = counts
    self.tasks = tasks
    self.originals = originals
    self.resolutions = resolutions
  }
}

/// Redaction-safe preview produced before capturing a task metadata archive.
public struct TaskArchiveCapturePreview: Equatable, Sendable {
  /// Source daemon engine identifier.
  public let sourceEngine: String
  /// Source daemon version string when reported.
  public let sourceVersion: String?
  /// Capture scope requested by the user.
  public let scope: TaskArchiveCaptureScope
  /// Number of tasks expected in this capture.
  public let expectedTaskCount: Int
  /// Whether validated original torrent files will be included.
  public let includeValidatedOriginals: Bool
  /// Warnings surfaced before capture starts.
  public let warnings: [TaskArchiveWarning]
  /// Suggested metadata directory hints for offline discovery.
  public let locationHints: [String]

  /// Creates a redaction-safe capture preview.
  public init(
    sourceEngine: String,
    sourceVersion: String?,
    scope: TaskArchiveCaptureScope,
    expectedTaskCount: Int,
    includeValidatedOriginals: Bool,
    warnings: [TaskArchiveWarning],
    locationHints: [String]
  ) {
    self.sourceEngine = sourceEngine
    self.sourceVersion = sourceVersion
    self.scope = scope
    self.expectedTaskCount = expectedTaskCount
    self.includeValidatedOriginals = includeValidatedOriginals
    self.warnings = warnings
    self.locationHints = locationHints
  }
}

/// Read-only location hints explaining where torrent metadata folders typically live.
public enum TaskMetadataLocationHints: Sendable {
  /// Returns informational directory hints for the specified engine without accessing disk.
  public static func hints(for engineKind: EngineKind) -> [String] {
    switch engineKind {
    case .transmission:
      return [
        "torrents (inside Transmission config directory)",
        "Transmission daemon-side torrentFile directory if mounted read-only",
      ]
    case .qbittorrent:
      return [
        "BT_backup (inside qBittorrent local data directory)",
        "Explicitly exported .torrent folder (do not edit live session files)",
      ]
    }
  }
}

/// Summary returned after reopening and validating an encrypted task archive offline.
public struct TaskArchiveOfflineValidation: Equatable, Sendable {
  /// Authenticated container header from the encrypted archive.
  public let header: EncryptedArchiveHeader
  /// Validated decrypted archive payload.
  public let payload: TaskArchivePayload
  /// Warnings reminding operators what an archive does and does not prove.
  public let warnings: [TaskArchiveWarning]

  /// Creates an offline validation summary.
  public init(
    header: EncryptedArchiveHeader,
    payload: TaskArchivePayload,
    warnings: [TaskArchiveWarning]
  ) {
    self.header = header
    self.payload = payload
    self.warnings = warnings
  }
}

/// Result of manually recovering selected validated originals to a local folder.
public struct TaskOriginalRecoveryResult: Equatable, Sendable {
  /// Destination directory chosen explicitly by the user.
  public let destinationURL: URL
  /// URLs of newly written original torrent files.
  public let recoveredFiles: [URL]
  /// Non-fatal warnings detected for the destination folder.
  public let warnings: [TaskArchiveWarning]

  /// Creates a manual recovery result.
  public init(
    destinationURL: URL,
    recoveredFiles: [URL],
    warnings: [TaskArchiveWarning]
  ) {
    self.destinationURL = destinationURL
    self.recoveredFiles = recoveredFiles
    self.warnings = warnings
  }
}
