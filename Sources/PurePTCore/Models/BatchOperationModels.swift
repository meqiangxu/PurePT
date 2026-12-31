import CryptoKit
import Foundation

/// User-initiated batch operation category recorded in the redacted operation history.
public enum BatchOperationKind: String, Codable, CaseIterable, Identifiable, Sendable {
  /// Adding one or more torrents or magnet links to a server.
  case importTorrent = "import"
  /// Adding, removing, replacing, or clearing torrent labels.
  case labelChange = "label_change"
  /// Adding, replacing, or removing tracker announce entries.
  case trackerEdit = "tracker_edit"
  /// Moving torrent data or updating save locations.
  case moveData = "move_data"
  /// Removing torrents with or without deleting local files.
  case removal = "removal"
  /// Pausing one or more torrents across servers.
  case pause = "pause"
  /// Resuming one or more torrents across servers.
  case resume = "resume"
  /// Verifying local data integrity for one or more torrents across servers.
  case verify = "verify"
  /// Reannouncing one or more torrents to trackers across servers.
  case reannounce = "reannounce"

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// True when this operation category can irreversibly destroy data or membership.
  public var isDestructive: Bool {
    self == .removal
  }

  /// Localized human-readable title for the operation category.
  public var localizedTitle: String {
    switch self {
    case .importTorrent:
      return L10n.string("Import")
    case .labelChange:
      return L10n.string("Label Change")
    case .trackerEdit:
      return L10n.string("Tracker Edit")
    case .moveData:
      return L10n.string("Move Data")
    case .removal:
      return L10n.string("Removal")
    case .pause:
      return L10n.string("Pause")
    case .resume:
      return L10n.string("Resume")
    case .verify:
      return L10n.string("Verify")
    case .reannounce:
      return L10n.string("Reannounce")
    }
  }

  /// SF Symbol name representing this operation category.
  public var symbolName: String {
    switch self {
    case .importTorrent:
      return "plus.circle"
    case .labelChange:
      return "tag"
    case .trackerEdit:
      return "antenna.radiowaves.left.and.right"
    case .moveData:
      return "folder"
    case .removal:
      return "trash"
    case .pause:
      return "pause.circle"
    case .resume:
      return "play.circle"
    case .verify:
      return "checkmark.shield"
    case .reannounce:
      return "arrow.triangle.2.circlepath"
    }
  }
}

/// Recorded execution state of a single item inside a batch operation.
public enum BatchOutcomeStatus: String, Codable, CaseIterable, Identifiable, Sendable {
  /// Intent was persisted before sending the server request; outcome is not yet confirmed.
  case requested
  /// Server explicitly acknowledged completion of the requested change.
  case confirmed
  /// Item was intentionally not sent or required no change (for example, duplicate or abort).
  case skipped
  /// Server explicitly rejected the change or a pre-send guard failed without mutating state.
  case failed
  /// Outcome could not be verified (for example, timeout, lost connection, or logging failure).
  case unknown

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// True when the item's server-side outcome is not definitively known.
  public var isUncertain: Bool {
    self == .requested || self == .unknown
  }

  /// True when the item has exited the initial in-flight requested state.
  public var isTerminal: Bool {
    self != .requested
  }

  /// Localized label describing this outcome status.
  public var localizedLabel: String {
    switch self {
    case .requested:
      return L10n.string("Requested")
    case .confirmed:
      return L10n.string("Confirmed")
    case .skipped:
      return L10n.string("Skipped")
    case .failed:
      return L10n.string("Failed")
    case .unknown:
      return L10n.string("Unknown")
    }
  }
}

/// Classification of whether an operation record can be safely reversed from local history.
public enum BatchReversibility: String, Codable, Equatable, Sendable {
  /// Confirmed label edit with a sanitized prior/target snapshot and canonical torrent identity.
  case reversibleLabelChange = "reversible_label_change"
  /// Destructive operation (removal) that cannot be reversed from operation history.
  case irreversibleDestructive = "irreversible_destructive"
  /// Operation with uncertain or interrupted outcome that cannot be safely reversed.
  case irreversibleUncertain = "irreversible_uncertain"
  /// Operation without a safe reversible snapshot stored locally.
  case irreversible = "irreversible"

  /// True when the record supports verified reversal preview.
  public var isReversible: Bool {
    self == .reversibleLabelChange
  }

  /// Localized summary label for display in operation history.
  public var localizedLabel: String {
    switch self {
    case .reversibleLabelChange:
      return L10n.string("Reversible")
    case .irreversibleDestructive:
      return L10n.string("Irreversible (Destructive)")
    case .irreversibleUncertain:
      return L10n.string("Irreversible (Uncertain)")
    case .irreversible:
      return L10n.string("Irreversible")
    }
  }
}

/// Allowlisted failure or uncertainty reason code stored instead of raw RPC error strings.
public enum BatchFailureCategory: String, Codable, CaseIterable, Sendable {
  /// Request timed out; server state must be reconciled before retrying.
  case timeout
  /// Network transport failed after dispatch may have begun.
  case network
  /// Operation was canceled locally.
  case cancelled
  /// Active server profile or binding changed before completion.
  case profileChanged = "profile_changed"
  /// Server rejected authentication (HTTP 401).
  case unauthorized
  /// Server denied access (HTTP 403).
  case forbidden
  /// Server explicitly returned an RPC error rejecting the mutation.
  case rpcRejected = "rpc_rejected"
  /// Pre-send validation rejected the request.
  case validation
  /// PT Safe Mode guard blocked submission.
  case ptSafeBlocked = "pt_safe_blocked"
  /// Hit & Run protection blocked pausing the torrent.
  case hitAndRunProtected = "hr_protected"
  /// Reannounce cooldown blocked sending another announce too soon.
  case cooldownActive = "cooldown_active"
  /// Server connection, generation, or target identity changed before dispatch.
  case staleTarget = "stale_target"
  /// Server was disconnected, unmonitored, or unavailable before dispatch.
  case serverUnavailable = "server_unavailable"
  /// Required safety metadata could not be verified before dispatch.
  case unverifiedTarget = "unverified_target"
  /// Persisting operation evidence failed locally.
  case loggingFailed = "logging_failed"
  /// App closed or restarted while the operation was still requested.
  case interrupted
  /// Server reported the torrent already existed.
  case duplicate
  /// Item already matched the desired state so no mutation was needed.
  case noChange = "no_change"
  /// Target item disappeared from live state before dispatch.
  case missingItem = "missing_item"
  /// Unclassified error without persisting raw details.
  case unknown

  /// True when this failure mode cannot prove the server ignored the request.
  public var isUncertainAfterDispatch: Bool {
    switch self {
    case .timeout, .network, .interrupted, .loggingFailed, .cancelled, .profileChanged, .unknown:
      return true
    case .unauthorized, .forbidden, .rpcRejected, .validation, .ptSafeBlocked,
      .hitAndRunProtected, .cooldownActive, .staleTarget, .serverUnavailable,
      .unverifiedTarget, .duplicate, .noChange, .missingItem:
      return false
    }
  }

  /// Localized human-readable description of this allowlisted reason code.
  public var localizedDescription: String {
    switch self {
    case .timeout:
      return L10n.string("Request timed out; outcome unconfirmed")
    case .network:
      return L10n.string("Connection lost; outcome unconfirmed")
    case .cancelled:
      return L10n.string("Cancelled before confirmation")
    case .profileChanged:
      return L10n.string("Server profile changed")
    case .unauthorized:
      return L10n.string("Authentication rejected (HTTP 401)")
    case .forbidden:
      return L10n.string("Access forbidden (HTTP 403)")
    case .rpcRejected:
      return L10n.string("Server rejected the request")
    case .validation:
      return L10n.string("Validation check failed")
    case .ptSafeBlocked:
      return L10n.string("Blocked by PT Safe Mode")
    case .hitAndRunProtected:
      return L10n.string("Blocked by Hit & Run protection")
    case .cooldownActive:
      return L10n.string("Reannounce cooldown active")
    case .staleTarget:
      return L10n.string("Server connection or target changed")
    case .serverUnavailable:
      return L10n.string("Server is disconnected or unavailable")
    case .unverifiedTarget:
      return L10n.string("Safety checks could not be verified")
    case .loggingFailed:
      return L10n.string("Could not record outcome locally")
    case .interrupted:
      return L10n.string("Interrupted before confirmation")
    case .duplicate:
      return L10n.string("Already present on server")
    case .noChange:
      return L10n.string("No change needed")
    case .missingItem:
      return L10n.string("Torrent no longer available")
    case .unknown:
      return L10n.string("Outcome could not be verified")
    }
  }

  /// Classifies an arbitrary runtime error into an allowlisted category without storing raw text.
  public static func classify(error: any Error) -> BatchFailureCategory {
    if error is CancellationError {
      return .cancelled
    }
    if error is BatchOperationLogError {
      return .loggingFailed
    }
    if let urlError = error as? URLError {
      switch urlError.code {
      case .timedOut:
        return .timeout
      case .cancelled:
        return .cancelled
      default:
        return .network
      }
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      if nsError.code == NSURLErrorTimedOut {
        return .timeout
      }
      if nsError.code == NSURLErrorCancelled {
        return .cancelled
      }
      return .network
    }
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .profileChanged:
        return .profileChanged
      case .unauthorized:
        return .unauthorized
      case .forbidden:
        return .forbidden
      case .rpcError:
        return .rpcRejected
      case .invalidArgument, .invalidURL:
        return .validation
      case .missingSessionID:
        return .network
      case .httpError(let statusCode, _):
        if statusCode == 401 { return .unauthorized }
        if statusCode == 403 { return .forbidden }
        if statusCode == 408 || statusCode == 504 { return .timeout }
        if (400..<500).contains(statusCode) { return .rpcRejected }
        return .network
      case .encodingError:
        return .validation
      case .decodingError:
        return .unknown
      case .networkError(let detail):
        let lowered = detail.lowercased()
        if lowered.contains("timed out") || lowered.contains("timeout") {
          return .timeout
        }
        if lowered.contains("cancelled") || lowered.contains("canceled") {
          return .cancelled
        }
        return .network
      case .addedTorrentFileSelectionFailed:
        return .unknown
      }
    }
    return .unknown
  }
}

/// Sanitization and allowlist validators preventing secrets, paths, or URLs from entering logs.
public enum BatchOperationSanitizer: Sendable {
  /// Maximum allowed length for a single label stored for undo preview.
  public static let maxLabelLength = 64
  /// Maximum allowed number of labels per delta snapshot stored for undo preview.
  public static let maxLabelCount = 32
  /// Maximum allowed contiguous hex length in a stored label before treating it as a token/key.
  private static let maxContiguousHexLength = 16
  /// Maximum allowed contiguous mixed letter-and-digit run before treating it as an opaque token.
  private static let maxOpaqueAlphanumericLength = 20

  private static let forbiddenSubstrings: [String] = [
    "://",
    "%2f",
    "%5c",
    "%3a",
    "%3d",
    "%3f",
    "%40",
    "%00",
    "passkey",
    "torrent_pass",
    "authkey",
    "rsskey",
    "dlkey",
    "passhash",
    "downhash",
    "apikey",
    "api_key",
    "secret",
    "password",
    "passwd",
    "bearer ",
    "basic ",
    "sid=",
    "qbt_sid",
    "cookie:",
    "token=",
  ]

  private static let secretTokenPrefixes: [String] = [
    "pk_",
    "auth_",
    "token_",
    "sid_",
    "sig_",
    "key_",
    "sk_",
    "ak_",
    "sec_",
    "pat_",
    "ghp_",
    "glpat-",
  ]

  /// Returns `true` when `raw` is a benign, bounded label safe to persist for undo inspection.
  public static func isSafeLabel(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= maxLabelLength else {
      return false
    }
    if trimmed.unicodeScalars.contains(where: {
      $0.value == 0 || CharacterSet.controlCharacters.contains($0)
    }) {
      return false
    }
    // Exclude URLs, remote/local paths, and query/credential delimiters.
    if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("?")
      || trimmed.contains("=") || trimmed.contains("@") || trimmed.contains(":")
    {
      return false
    }
    let lowered = trimmed.lowercased()
    for token in forbiddenSubstrings where lowered.contains(token) {
      return false
    }
    for prefix in secretTokenPrefixes where lowered.contains(prefix) {
      return false
    }
    if containsLongHexRun(lowered) || containsOpaqueAlphanumericToken(lowered) {
      return false
    }
    // Reject anything modified by the centralized passkey/credential redactor.
    if SensitiveTextRedactor.redactSensitiveText(trimmed) != trimmed {
      return false
    }
    return true
  }

  /// Returns `true` when `value` is a valid 64-character lowercase SHA-256 hex digest.
  public static func isValidSHA256Hex(_ value: String) -> Bool {
    guard value.count == 64 else { return false }
    return value.unicodeScalars.allSatisfy { scalar in
      (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f")
    }
  }

  /// Validates a stable torrent identity key so arbitrary text cannot be persisted in that slot.
  public static func isValidTorrentIdentityKey(_ value: String) -> Bool {
    if value.hasPrefix("hash:") {
      let suffix = String(value.dropFirst(5))
      return TorrentID(suffix).isCanonicalInfoHash
    }
    if value.hasPrefix("id:") {
      let suffix = String(value.dropFirst(3))
      return Int(suffix) != nil
    }
    if value.hasPrefix("pending:") {
      let suffix = String(value.dropFirst(8))
      return UUID(uuidString: suffix) != nil
    }
    return false
  }

  /// Validates a `TorrentID` so only canonical infohashes, numeric fallbacks, or pending UUIDs
  /// are written to persistent logs.
  public static func isAllowlistedTorrentID(_ id: TorrentID) -> Bool {
    if id.isCanonicalInfoHash || id.isFallbackTransmissionID {
      return true
    }
    let raw = id.rawValue
    if raw.hasPrefix("pending:") {
      return UUID(uuidString: String(raw.dropFirst(8))) != nil
    }
    return false
  }

  /// Creates a synthetic placeholder `TorrentID` used before an import returns its real infohash.
  public static func makePendingImportTorrentID(token: UUID = UUID()) -> TorrentID {
    TorrentID("pending:\(token.uuidString.lowercased())")
  }

  static func identityKey(for id: TorrentID) -> String {
    if id.rawValue.hasPrefix("pending:") {
      return id.rawValue
    }
    return id.stableIdentityKey
  }

  /// Attempts to extract a canonical infohash from a magnet URI without persisting the URI.
  public static func extractInfoHash(fromMagnet raw: String) -> TorrentID? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?"),
      let components = URLComponents(string: trimmed),
      let items = components.queryItems
    else {
      return nil
    }
    for item in items where item.name.lowercased() == "xt" {
      guard let value = item.value else { continue }
      let lowered = value.lowercased()
      if lowered.hasPrefix("urn:btih:") {
        let hash = String(lowered.dropFirst("urn:btih:".count))
        let candidate = TorrentID(hash)
        if candidate.isCanonicalInfoHash {
          return candidate
        }
      } else if lowered.hasPrefix("urn:btmh:1220") {
        let hash = String(lowered.dropFirst("urn:btmh:1220".count))
        let candidate = TorrentID(hash)
        if candidate.isCanonicalInfoHash {
          return candidate
        }
      }
    }
    return nil
  }

  private static func containsLongHexRun(_ lowered: String) -> Bool {
    var run = 0
    for scalar in lowered.unicodeScalars {
      let isHex = (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f")
      if isHex {
        run += 1
        if run >= maxContiguousHexLength {
          return true
        }
      } else {
        run = 0
      }
    }
    return false
  }

  private static func containsOpaqueAlphanumericToken(_ lowered: String) -> Bool {
    var run = 0
    var hasLetter = false
    var hasDigit = false
    for scalar in lowered.unicodeScalars {
      let isLetter = scalar >= "a" && scalar <= "z"
      let isDigit = scalar >= "0" && scalar <= "9"
      if isLetter || isDigit {
        run += 1
        if isLetter { hasLetter = true }
        if isDigit { hasDigit = true }
        if run >= maxOpaqueAlphanumericLength && hasLetter && hasDigit {
          return true
        }
      } else {
        run = 0
        hasLetter = false
        hasDigit = false
      }
    }
    return false
  }
}

/// Deterministic SHA-256 digest helpers keeping raw paths, URLs, and credentials out of logs.
public enum BatchOperationDigest: Sendable {
  /// Returns the lowercase 64-character SHA-256 hex digest of `value`.
  public static func sha256Hex(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  /// Computes a non-reversible digest identifying a move destination and mode.
  public static func forMove(location: String, moveFiles: Bool) -> String {
    let mode = moveFiles ? "move" : "relink"
    return sha256Hex("move\0\(mode)\0\(location.trimmingCharacters(in: .whitespacesAndNewlines))")
  }

  /// Computes a non-reversible digest identifying a tracker edit without storing URLs or keys.
  public static func forTrackerChange(action: String, urls: [String]) -> String {
    let normalized = urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(
      separator: "\u{1F}"
    )
    return sha256Hex("tracker\0\(action)\0\(normalized)")
  }

  /// Computes a non-reversible digest identifying an import request target.
  public static func forImport(sourceKind: String, destinationPath: String?) -> String {
    let dest = destinationPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return sha256Hex("import\0\(sourceKind)\0\(dest)")
  }
}

/// Sanitized prior-and-target label snapshot supporting verified P1 label undo previews.
public struct BatchLabelDelta: Codable, Equatable, Sendable {
  /// Normalized labels present immediately before the edit.
  public let priorLabels: [String]
  /// Normalized labels intended by the edit.
  public let targetLabels: [String]
  /// True when every stored label passed `BatchOperationSanitizer.isSafeLabel`.
  public let isSanitizedForStorage: Bool

  /// Creates a sanitized label delta, returning `nil` if any label looks sensitive or oversized.
  public static func makeSafe(prior: [String], target: [String]) -> BatchLabelDelta? {
    let normalizedPrior = TorrentLabelUtility.normalizeList(prior)
    let normalizedTarget = TorrentLabelUtility.normalizeList(target)
    guard normalizedPrior.count <= BatchOperationSanitizer.maxLabelCount,
      normalizedTarget.count <= BatchOperationSanitizer.maxLabelCount
    else {
      return nil
    }
    guard normalizedPrior.allSatisfy(BatchOperationSanitizer.isSafeLabel),
      normalizedTarget.allSatisfy(BatchOperationSanitizer.isSafeLabel)
    else {
      return nil
    }
    return BatchLabelDelta(
      priorLabels: normalizedPrior,
      targetLabels: normalizedTarget,
      isSanitizedForStorage: true
    )
  }

  /// True when prior and target label sets are identical.
  public var isNoOp: Bool {
    priorLabels == targetLabels
  }

  /// Labels added relative to `priorLabels`.
  public var addedLabels: [String] {
    let priorSet = Set(priorLabels)
    return targetLabels.filter { !priorSet.contains($0) }
  }

  /// Labels removed relative to `priorLabels`.
  public var removedLabels: [String] {
    let targetSet = Set(targetLabels)
    return priorLabels.filter { !targetSet.contains($0) }
  }

  private enum CodingKeys: String, CodingKey {
    case priorLabels
    case targetLabels
    case isSanitizedForStorage
  }

  /// Decodes a label delta while refusing unsafe label strings.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let prior = try container.decode([String].self, forKey: .priorLabels)
    let target = try container.decode([String].self, forKey: .targetLabels)
    let sanitized =
      try container.decodeIfPresent(Bool.self, forKey: .isSanitizedForStorage) ?? false
    guard sanitized,
      let safe = Self.makeSafe(prior: prior, target: target)
    else {
      throw DecodingError.dataCorruptedError(
        forKey: .priorLabels,
        in: container,
        debugDescription: "Label delta failed sanitization checks."
      )
    }
    self = safe
  }

  private init(priorLabels: [String], targetLabels: [String], isSanitizedForStorage: Bool) {
    self.priorLabels = priorLabels
    self.targetLabels = targetLabels
    self.isSanitizedForStorage = isSanitizedForStorage
  }
}

/// Strictly allowlisted per-torrent outcome recorded inside a `BatchOperationRecord`.
public struct BatchOperationItem: Codable, Equatable, Identifiable, Sendable {
  /// Stable identifier for this operation item.
  public let id: UUID
  /// Allowlisted torrent identifier (canonical infohash, fallback numeric ID, or pending UUID).
  public var torrentID: TorrentID
  /// Validated stable identity key (`hash:<hex>`, `id:<n>`, or `pending:<uuid>`).
  public var torrentIdentityKey: String
  /// Current recorded outcome status for this item.
  public var status: BatchOutcomeStatus
  /// Allowlisted reason code when skipped, failed, or unknown.
  public var failureCategory: BatchFailureCategory?
  /// Optional SHA-256 hex digest describing non-persisted arguments (path/tracker/import target).
  public let evidenceDigest: String?
  /// Optional sanitized label delta used strictly for P1 label undo preview.
  public let labelDelta: BatchLabelDelta?
  /// True when a removal requested deleting local files on disk (never implies recoverability).
  public let wasLocalDataDeletionRequested: Bool
  /// Timestamp of the last reconciliation against live server state, if any.
  public var reconciledAt: Date?
  /// Timestamp of the most recent status update for this item.
  public var updatedAt: Date
  /// True when a verified label undo has already been applied for this item.
  public var isUndone: Bool
  /// Timestamp when the verified label undo completed, if applied.
  public var undoneAt: Date?

  /// Creates an allowlisted batch operation item.
  public init(
    id: UUID = UUID(),
    torrentID: TorrentID,
    torrentIdentityKey: String? = nil,
    status: BatchOutcomeStatus = .requested,
    failureCategory: BatchFailureCategory? = nil,
    evidenceDigest: String? = nil,
    labelDelta: BatchLabelDelta? = nil,
    wasLocalDataDeletionRequested: Bool = false,
    reconciledAt: Date? = nil,
    updatedAt: Date = Date(),
    isUndone: Bool = false,
    undoneAt: Date? = nil
  ) {
    let safeID =
      BatchOperationSanitizer.isAllowlistedTorrentID(torrentID)
      ? torrentID
      : BatchOperationSanitizer.makePendingImportTorrentID()
    let candidateKey = torrentIdentityKey ?? BatchOperationSanitizer.identityKey(for: safeID)
    let safeKey =
      BatchOperationSanitizer.isValidTorrentIdentityKey(candidateKey)
      ? candidateKey
      : BatchOperationSanitizer.identityKey(for: safeID)
    let safeDigest =
      evidenceDigest.flatMap { BatchOperationSanitizer.isValidSHA256Hex($0) ? $0 : nil }

    self.id = id
    self.torrentID = safeID
    self.torrentIdentityKey = safeKey
    self.status = status
    self.failureCategory = failureCategory
    self.evidenceDigest = safeDigest
    self.labelDelta = labelDelta
    self.wasLocalDataDeletionRequested = wasLocalDataDeletionRequested
    self.reconciledAt = reconciledAt
    self.updatedAt = updatedAt
    self.isUndone = isUndone
    self.undoneAt = undoneAt
  }

  /// Short non-sensitive display identifier when a live torrent name is unavailable.
  public var redactedIdentifierLabel: String {
    if torrentID.isCanonicalInfoHash {
      let raw = torrentID.rawValue
      let prefix = raw.prefix(8)
      let suffix = raw.suffix(4)
      return "\(prefix)…\(suffix)"
    }
    if let txID = torrentID.fallbackTransmissionID {
      return "#\(txID)"
    }
    return L10n.string("Pending import")
  }

  /// Returns the effective reversibility classification for this item.
  public func effectiveReversibility(operationKind: BatchOperationKind) -> BatchReversibility {
    if operationKind.isDestructive {
      return .irreversibleDestructive
    }
    if status.isUncertain {
      return .irreversibleUncertain
    }
    if operationKind == .labelChange,
      status == .confirmed,
      !isUndone,
      let labelDelta,
      labelDelta.isSanitizedForStorage,
      !labelDelta.isNoOp,
      torrentID.isCanonicalInfoHash
    {
      return .reversibleLabelChange
    }
    return .irreversible
  }

  /// Updates the item's torrent identifier after an import returns a canonical infohash.
  public mutating func resolveImportedTorrentID(_ resolvedID: TorrentID) {
    guard BatchOperationSanitizer.isAllowlistedTorrentID(resolvedID) else { return }
    torrentID = resolvedID
    torrentIdentityKey = BatchOperationSanitizer.identityKey(for: resolvedID)
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case torrentID
    case torrentIdentityKey
    case status
    case failureCategory
    case evidenceDigest
    case labelDelta
    case wasLocalDataDeletionRequested
    case reconciledAt
    case updatedAt
    case isUndone
    case undoneAt
  }

  /// Encodes an item while omitting default `false` boolean flags to reduce persisted log size.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(torrentID, forKey: .torrentID)
    try container.encode(torrentIdentityKey, forKey: .torrentIdentityKey)
    try container.encode(status, forKey: .status)
    try container.encodeIfPresent(failureCategory, forKey: .failureCategory)
    try container.encodeIfPresent(evidenceDigest, forKey: .evidenceDigest)
    try container.encodeIfPresent(labelDelta, forKey: .labelDelta)
    if wasLocalDataDeletionRequested {
      try container.encode(true, forKey: .wasLocalDataDeletionRequested)
    }
    try container.encodeIfPresent(reconciledAt, forKey: .reconciledAt)
    try container.encode(updatedAt, forKey: .updatedAt)
    if isUndone {
      try container.encode(true, forKey: .isUndone)
    }
    try container.encodeIfPresent(undoneAt, forKey: .undoneAt)
  }

  /// Decodes an item while rejecting non-allowlisted identifiers or digests.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let id = try container.decode(UUID.self, forKey: .id)
    let torrentID = try container.decode(TorrentID.self, forKey: .torrentID)
    guard BatchOperationSanitizer.isAllowlistedTorrentID(torrentID) else {
      throw DecodingError.dataCorruptedError(
        forKey: .torrentID,
        in: container,
        debugDescription: "Torrent identifier is not allowlisted."
      )
    }
    let identityKey = try container.decode(String.self, forKey: .torrentIdentityKey)
    guard BatchOperationSanitizer.isValidTorrentIdentityKey(identityKey) else {
      throw DecodingError.dataCorruptedError(
        forKey: .torrentIdentityKey,
        in: container,
        debugDescription: "Torrent identity key is not allowlisted."
      )
    }
    let digest = try container.decodeIfPresent(String.self, forKey: .evidenceDigest)
    if let digest, !BatchOperationSanitizer.isValidSHA256Hex(digest) {
      throw DecodingError.dataCorruptedError(
        forKey: .evidenceDigest,
        in: container,
        debugDescription: "Evidence digest must be a 64-character lowercase SHA-256 hex string."
      )
    }
    self.id = id
    self.torrentID = torrentID
    self.torrentIdentityKey = identityKey
    self.status = try container.decode(BatchOutcomeStatus.self, forKey: .status)
    self.failureCategory = try container.decodeIfPresent(
      BatchFailureCategory.self,
      forKey: .failureCategory
    )
    self.evidenceDigest = digest
    self.labelDelta = try container.decodeIfPresent(BatchLabelDelta.self, forKey: .labelDelta)
    self.wasLocalDataDeletionRequested =
      try container.decodeIfPresent(Bool.self, forKey: .wasLocalDataDeletionRequested) ?? false
    self.reconciledAt = try container.decodeIfPresent(Date.self, forKey: .reconciledAt)
    self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    self.isUndone = try container.decodeIfPresent(Bool.self, forKey: .isUndone) ?? false
    self.undoneAt = try container.decodeIfPresent(Date.self, forKey: .undoneAt)
  }
}

/// Per-status item count summary for a batch operation record.
public struct BatchOutcomeCounts: Equatable, Sendable {
  /// Number of items still in `requested` state.
  public let requested: Int
  /// Number of items confirmed applied.
  public let confirmed: Int
  /// Number of items skipped.
  public let skipped: Int
  /// Number of items explicitly failed.
  public let failed: Int
  /// Number of items with unknown outcome.
  public let unknown: Int

  /// Total number of items across all outcome states.
  public var total: Int {
    requested + confirmed + skipped + failed + unknown
  }

  /// Creates an outcome count summary.
  public init(requested: Int, confirmed: Int, skipped: Int, failed: Int, unknown: Int) {
    self.requested = requested
    self.confirmed = confirmed
    self.skipped = skipped
    self.failed = failed
    self.unknown = unknown
  }
}

/// Grouped, redacted record of a user-initiated batch operation targeting a single server binding.
public struct BatchOperationRecord: Codable, Equatable, Identifiable, Sendable {
  /// Stable identifier for this batch record.
  public let id: UUID
  /// Timestamp when write-ahead intent was recorded.
  public let createdAt: Date
  /// Timestamp when the record was last updated.
  public var updatedAt: Date
  /// Identifier of the targeted server profile.
  public let serverID: UUID
  /// Engine kind of the targeted server at the time of execution.
  public let serverEngine: EngineKind
  /// SHA-256 connection token binding engine, endpoint, and credentials without storing secrets.
  public let serverConnectionToken: String
  /// Category of operation performed.
  public let kind: BatchOperationKind
  /// True when the operation is destructive (always irreversible).
  public let isDestructive: Bool
  /// Per-torrent outcomes inside this operation group.
  public var items: [BatchOperationItem]
  /// Optional correlation identifier linking records in a multi-server batch.
  public let parentBatchID: UUID?
  /// True when this record represents a verified label undo operation.
  public let isUndoRecord: Bool
  /// Original record identifier when `isUndoRecord` is true.
  public let undoneFromRecordID: UUID?

  private enum CodingKeys: String, CodingKey {
    case id
    case createdAt
    case updatedAt
    case serverID
    case serverEngine
    case serverConnectionToken
    case kind
    case isDestructive
    case items
    case parentBatchID
    case isUndoRecord
    case undoneFromRecordID
  }

  /// Encodes a record while omitting default `false` for `isUndoRecord`.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(createdAt, forKey: .createdAt)
    try container.encode(updatedAt, forKey: .updatedAt)
    try container.encode(serverID, forKey: .serverID)
    try container.encode(serverEngine, forKey: .serverEngine)
    try container.encode(serverConnectionToken, forKey: .serverConnectionToken)
    try container.encode(kind, forKey: .kind)
    try container.encode(isDestructive, forKey: .isDestructive)
    try container.encode(items, forKey: .items)
    try container.encodeIfPresent(parentBatchID, forKey: .parentBatchID)
    if isUndoRecord {
      try container.encode(true, forKey: .isUndoRecord)
    }
    try container.encodeIfPresent(undoneFromRecordID, forKey: .undoneFromRecordID)
  }

  /// Decodes a batch operation record while rejecting non-SHA-256 `serverConnectionToken` values.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let token = try container.decode(String.self, forKey: .serverConnectionToken)
    guard BatchOperationSanitizer.isValidSHA256Hex(token) else {
      throw DecodingError.dataCorruptedError(
        forKey: .serverConnectionToken,
        in: container,
        debugDescription:
          "serverConnectionToken must be a 64-character lowercase SHA-256 hex digest."
      )
    }
    self.id = try container.decode(UUID.self, forKey: .id)
    self.createdAt = try container.decode(Date.self, forKey: .createdAt)
    self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    self.serverID = try container.decode(UUID.self, forKey: .serverID)
    self.serverEngine = try container.decode(EngineKind.self, forKey: .serverEngine)
    self.serverConnectionToken = token
    self.kind = try container.decode(BatchOperationKind.self, forKey: .kind)
    self.isDestructive = try container.decode(Bool.self, forKey: .isDestructive)
    self.items = try container.decode([BatchOperationItem].self, forKey: .items)
    self.parentBatchID = try container.decodeIfPresent(UUID.self, forKey: .parentBatchID)
    self.isUndoRecord = try container.decodeIfPresent(Bool.self, forKey: .isUndoRecord) ?? false
    self.undoneFromRecordID = try container.decodeIfPresent(
      UUID.self,
      forKey: .undoneFromRecordID
    )
  }

  /// Creates a batch operation record bound to a server snapshot token.
  public init(
    id: UUID = UUID(),
    createdAt: Date = Date(),
    updatedAt: Date? = nil,
    serverID: UUID,
    serverEngine: EngineKind,
    serverConnectionToken: String,
    kind: BatchOperationKind,
    isDestructive: Bool? = nil,
    items: [BatchOperationItem],
    parentBatchID: UUID? = nil,
    isUndoRecord: Bool = false,
    undoneFromRecordID: UUID? = nil
  ) {
    self.id = id
    self.createdAt = createdAt
    self.updatedAt = updatedAt ?? createdAt
    self.serverID = serverID
    self.serverEngine = serverEngine
    self.serverConnectionToken =
      BatchOperationSanitizer.isValidSHA256Hex(serverConnectionToken)
      ? serverConnectionToken
      : BatchOperationDigest.sha256Hex(serverConnectionToken)
    self.kind = kind
    self.isDestructive = isDestructive ?? kind.isDestructive
    self.items = items
    self.parentBatchID = parentBatchID
    self.isUndoRecord = isUndoRecord
    self.undoneFromRecordID = undoneFromRecordID
  }

  /// Counts of items by outcome status.
  public var statusCounts: BatchOutcomeCounts {
    var requested = 0
    var confirmed = 0
    var skipped = 0
    var failed = 0
    var unknown = 0
    for item in items {
      switch item.status {
      case .requested: requested += 1
      case .confirmed: confirmed += 1
      case .skipped: skipped += 1
      case .failed: failed += 1
      case .unknown: unknown += 1
      }
    }
    return BatchOutcomeCounts(
      requested: requested,
      confirmed: confirmed,
      skipped: skipped,
      failed: failed,
      unknown: unknown
    )
  }

  /// Aggregate status prioritizing uncertain outcomes over confirmed success.
  public var overallStatus: BatchOutcomeStatus {
    let counts = statusCounts
    if counts.unknown > 0 { return .unknown }
    if counts.requested > 0 { return .requested }
    if counts.confirmed > 0 { return .confirmed }
    if counts.failed > 0 { return .failed }
    return .skipped
  }

  /// True when the batch achieved confirmed success on some items while others failed or stayed
  /// uncertain.
  public var isPartialSuccess: Bool {
    let counts = statusCounts
    return counts.confirmed > 0 && (counts.failed > 0 || counts.unknown > 0 || counts.requested > 0)
  }

  /// True when any item in the batch is still `requested` or `unknown`.
  public var needsReconciliation: Bool {
    items.contains { $0.status.isUncertain }
  }

  /// True when any item in the batch reports `unknown`.
  public var hasUnknownItems: Bool {
    items.contains { $0.status == .unknown }
  }

  /// True when the record represents a removal requesting local file deletion.
  public var requestedLocalDataDeletion: Bool {
    isDestructive && items.contains { $0.wasLocalDataDeletionRequested }
  }

  /// Overall reversibility badge for this batch record.
  public var reversibility: BatchReversibility {
    if isDestructive || kind.isDestructive {
      return .irreversibleDestructive
    }
    if needsReconciliation {
      return .irreversibleUncertain
    }
    if items.contains(where: { $0.effectiveReversibility(operationKind: kind).isReversible }) {
      return .reversibleLabelChange
    }
    return .irreversible
  }

  /// True when this record matches the live server's ID, engine, and SHA-256 connection token.
  public func matchesServerBinding(_ profile: ServerProfile) -> Bool {
    profile.id == serverID
      && profile.engine == serverEngine
      && profile.fleetConnectionToken == serverConnectionToken
  }
}

/// Retention bounds enforced on the local batch operation history archive.
public struct BatchHistoryRetentionPolicy: Codable, Equatable, Sendable {
  /// Default maximum number of retained records.
  public static let defaultMaxRecords = 200
  /// Default maximum age in days for retained records.
  public static let defaultMaxAgeDays = 30
  /// Minimum configurable maximum record count.
  public static let minMaxRecords = 10
  /// Maximum configurable maximum record count.
  public static let maxAllowedRecords = 2_000
  /// Minimum configurable retention age in days.
  public static let minMaxAgeDays = 1
  /// Maximum configurable retention age in days.
  public static let maxAllowedAgeDays = 365

  /// Default bounded retention policy.
  public static let `default` = BatchHistoryRetentionPolicy(
    maxRecords: defaultMaxRecords,
    maxAgeDays: defaultMaxAgeDays
  )

  /// Maximum number of batch records kept locally.
  public var maxRecords: Int
  /// Maximum age in days before records expire.
  public var maxAgeDays: Int

  /// Creates a retention policy clamped to supported bounds.
  public init(maxRecords: Int = defaultMaxRecords, maxAgeDays: Int = defaultMaxAgeDays) {
    self.maxRecords = min(max(maxRecords, Self.minMaxRecords), Self.maxAllowedRecords)
    self.maxAgeDays = min(max(maxAgeDays, Self.minMaxAgeDays), Self.maxAllowedAgeDays)
  }

  /// Returns a clamped copy of this retention policy.
  public var clamped: BatchHistoryRetentionPolicy {
    BatchHistoryRetentionPolicy(maxRecords: maxRecords, maxAgeDays: maxAgeDays)
  }
}

/// On-disk JSON envelope storing bounded redacted batch operation records.
public struct BatchHistoryArchive: Codable, Equatable, Sendable {
  /// Current archive schema version.
  public static let currentSchemaVersion = 1

  /// Schema version stored in the archive.
  public var schemaVersion: Int
  /// User-configured retention bounds.
  public var retention: BatchHistoryRetentionPolicy
  /// Retained records ordered newest-first.
  public var records: [BatchOperationRecord]
  /// Highest delta journal sequence number incorporated into this snapshot, if compacted.
  public var appliedDeltaSequence: UInt64?

  /// Creates a batch history archive.
  public init(
    schemaVersion: Int = BatchHistoryArchive.currentSchemaVersion,
    retention: BatchHistoryRetentionPolicy = .default,
    records: [BatchOperationRecord] = [],
    appliedDeltaSequence: UInt64? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.retention = retention.clamped
    self.records = records
    self.appliedDeltaSequence = appliedDeltaSequence
  }

  /// Decodes an archive while rejecting unsupported newer schema versions.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedSchema =
      try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
      ?? Self.currentSchemaVersion
    guard decodedSchema >= 1 && decodedSchema <= Self.currentSchemaVersion else {
      throw DecodingError.dataCorruptedError(
        forKey: .schemaVersion,
        in: container,
        debugDescription: "Unsupported batch history archive schemaVersion: \(decodedSchema)."
      )
    }
    self.schemaVersion = decodedSchema
    self.retention =
      (try container.decodeIfPresent(BatchHistoryRetentionPolicy.self, forKey: .retention)
      ?? .default).clamped
    self.records =
      try container.decodeIfPresent([BatchOperationRecord].self, forKey: .records) ?? []
    self.appliedDeltaSequence = try container.decodeIfPresent(
      UInt64.self,
      forKey: .appliedDeltaSequence
    )
  }

  /// Applies expiry and max-count bounds, ordering retained records newest-first.
  public mutating func prune(now: Date) {
    let policy = retention.clamped
    retention = policy
    let cutoff = now.addingTimeInterval(-TimeInterval(policy.maxAgeDays) * 86_400)
    records =
      records
      .filter { $0.createdAt >= cutoff }
      .sorted { lhs, rhs in
        if lhs.createdAt != rhs.createdAt {
          return lhs.createdAt > rhs.createdAt
        }
        return lhs.updatedAt > rhs.updatedAt
      }
    if records.count > policy.maxRecords {
      records = Array(records.prefix(policy.maxRecords))
    }
  }
}
