import Foundation

/// Torrent file or magnet URI source reviewed across multiple explicitly selected servers.
public enum MultiServerImportSource: Equatable, Sendable {
  /// Parsed `.torrent` file metadata and user file selection.
  case torrentFile(metadata: TorrentFileMetadata, selectedFileIndices: Set<Int>)
  /// Magnet URI whose file layout and size may not yet be known.
  case magnet(
    uri: String,
    infoHash: String?,
    hybridInfoHashV2: String?,
    trackerHosts: [String],
    displayName: String?
  )

  /// Builds a magnet import source by extracting canonical infohashes, trackers, and name.
  public static func makeMagnet(uri: String) -> MultiServerImportSource? {
    let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?") else {
      return nil
    }
    let hashes = extractMagnetInfoHashes(from: trimmed)
    let trackerHosts = ImportRoutingResolver.extractTrackerHosts(fromSource: trimmed)
    let displayName = extractMagnetDisplayName(from: trimmed)
    return .magnet(
      uri: trimmed,
      infoHash: hashes.primary,
      hybridInfoHashV2: hashes.v2,
      trackerHosts: trackerHosts,
      displayName: displayName
    )
  }

  /// Extracts canonical lowercase hex infohashes from a magnet URI, including base32 SHA-1.
  public static func extractMagnetInfoHashes(from uri: String) -> (primary: String?, v2: String?) {
    let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?"),
      let components = URLComponents(string: trimmed),
      let queryItems = components.queryItems
    else {
      return (nil, nil)
    }

    var v1Hash: String?
    var v2Hash: String?
    for item in queryItems where item.name.lowercased() == "xt" {
      guard let rawValue = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
        !rawValue.isEmpty
      else {
        continue
      }
      let lowered = rawValue.lowercased()
      if lowered.hasPrefix("urn:btih:") {
        let token = String(lowered.dropFirst("urn:btih:".count))
        if token.count == 40, TorrentID(token).isCanonicalInfoHash {
          v1Hash = v1Hash ?? token
        } else if token.count == 32, let decoded = decodeBase32ToHex(token),
          TorrentID(decoded).isCanonicalInfoHash
        {
          v1Hash = v1Hash ?? decoded
        }
      } else if lowered.hasPrefix("urn:btmh:1220") {
        let token = String(lowered.dropFirst("urn:btmh:1220".count))
        if token.count == 64, TorrentID(token).isCanonicalInfoHash {
          v2Hash = v2Hash ?? token
        }
      }
    }

    if let v1Hash {
      return (v1Hash, v2Hash)
    }
    return (v2Hash, nil)
  }

  /// Extracts the redacted `dn` display name from a magnet URI, if present.
  public static func extractMagnetDisplayName(from uri: String) -> String? {
    let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?"),
      let components = URLComponents(string: trimmed),
      let queryItems = components.queryItems,
      let rawName = queryItems.first(where: { $0.name.lowercased() == "dn" })?.value
    else {
      return nil
    }
    let cleaned = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return nil }
    return SensitiveTextRedactor.redactSensitiveText(cleaned)
  }

  /// Canonical lowercase infohashes available for preflight duplicate checks.
  public var canonicalInfoHashes: [String] {
    var result: [String] = []
    switch self {
    case .torrentFile(let metadata, _):
      if let hash = metadata.infoHash?.lowercased(), TorrentID(hash).isCanonicalInfoHash {
        result.append(hash)
      }
      if let hybrid = metadata.hybridInfoHashV2?.lowercased(),
        TorrentID(hybrid).isCanonicalInfoHash,
        !result.contains(hybrid)
      {
        result.append(hybrid)
      }
    case .magnet(_, let infoHash, let hybridInfoHashV2, _, _):
      if let hash = infoHash?.lowercased(), TorrentID(hash).isCanonicalInfoHash {
        result.append(hash)
      }
      if let hybrid = hybridInfoHashV2?.lowercased(),
        TorrentID(hybrid).isCanonicalInfoHash,
        !result.contains(hybrid)
      {
        result.append(hybrid)
      }
    }
    return result
  }

  /// Normalized trusted tracker hosts extracted from this source.
  public var trackerInputs: [String] {
    switch self {
    case .torrentFile(let metadata, _):
      return ImportRoutingResolver.extractTrackerHosts(from: metadata)
    case .magnet(_, _, _, let trackerHosts, _):
      return TrackerProfileResolver.normalizeStructuredHosts(trackerHosts)
    }
  }

  /// Whether file layout metadata is known before contacting a server.
  public var hasFileMetadata: Bool {
    switch self {
    case .torrentFile(let metadata, _):
      return metadata.hasKnownFileLayout
    case .magnet:
      return false
    }
  }

  /// Whether the torrent declares the private flag (`nil` for magnets lacking metadata).
  public var isPrivate: Bool? {
    switch self {
    case .torrentFile(let metadata, _):
      return metadata.isPrivate
    case .magnet:
      return nil
    }
  }

  /// Total number of files when metadata is available, otherwise `nil`.
  public var totalFileCount: Int? {
    switch self {
    case .torrentFile(let metadata, _):
      return metadata.hasKnownFileLayout ? metadata.fileCount : nil
    case .magnet:
      return nil
    }
  }

  /// Selected file count when metadata is available, otherwise `nil`.
  public var selectedFileCount: Int? {
    switch self {
    case .torrentFile(let metadata, let selectedIndices):
      guard metadata.hasKnownFileLayout else { return nil }
      if metadata.files.isEmpty {
        return metadata.fileCount
      }
      return metadata.files.reduce(0) { partial, file in
        partial + (selectedIndices.contains(file.index) && !file.isPadding ? 1 : 0)
      }
    case .magnet:
      return nil
    }
  }

  /// Required payload size in bytes for the selected non-padding files, or `nil` if unknown.
  public var requiredBytes: Int64? {
    switch self {
    case .torrentFile(let metadata, let selectedIndices):
      guard metadata.hasKnownFileLayout else { return nil }
      if metadata.files.isEmpty {
        return metadata.totalSize
      }
      var total: Int64 = 0
      for file in metadata.files {
        guard !file.isPadding, selectedIndices.contains(file.index) else { continue }
        let (sum, overflow) = total.addingReportingOverflow(max(0, file.length))
        if overflow {
          return Int64.max
        }
        total = sum
      }
      return total
    case .magnet:
      return nil
    }
  }

  /// Unwanted file indices computed for `.torrent` sources (always empty for magnets).
  public var unwantedFileIndices: [Int] {
    switch self {
    case .torrentFile(let metadata, let selectedIndices):
      guard !metadata.files.isEmpty else { return [] }
      return TorrentFileTreeBuilder.unwantedFileIndices(
        for: metadata.files,
        selectedIndices: selectedIndices
      )
    case .magnet:
      return []
    }
  }

  /// Redacted display title safe for UI and logs.
  public var redactedDisplayName: String {
    switch self {
    case .torrentFile(let metadata, _):
      return SensitiveTextRedactor.redactSensitiveText(metadata.name)
    case .magnet(_, let infoHash, _, _, let displayName):
      if let displayName, !displayName.isEmpty {
        return displayName
      }
      if let infoHash, !infoHash.isEmpty {
        return L10n.format("Magnet (%@…)", String(infoHash.prefix(8)))
      }
      return L10n.string("Magnet Link")
    }
  }

  /// Stable source kind string used for redacted batch operation digests.
  public var digestSourceKind: String {
    switch self {
    case .torrentFile:
      return "multi_server_metainfo"
    case .magnet:
      return "multi_server_magnet"
    }
  }

  /// Localized summary describing file selection state for display on each target card.
  public var localizedFileSelectionSummary: String {
    switch self {
    case .torrentFile(let metadata, let selectedIndices):
      guard metadata.hasKnownFileLayout else {
        return L10n.string("File layout unavailable")
      }
      let nonPadding = metadata.files.filter { !$0.isPadding }
      if nonPadding.isEmpty {
        if let bytes = requiredBytes {
          return L10n.format(
            "%lld file(s) · %@",
            metadata.fileCount,
            Formatters.bytes(bytes)
          )
        }
        return L10n.format("%lld file(s)", metadata.fileCount)
      }
      let selectedCount = nonPadding.reduce(0) { partial, file in
        partial + (selectedIndices.contains(file.index) ? 1 : 0)
      }
      let sizeText = requiredBytes.map(Formatters.bytes) ?? L10n.string("Unknown")
      return L10n.format(
        "%lld of %lld selected · %@",
        selectedCount,
        nonPadding.count,
        sizeText
      )
    case .magnet:
      return L10n.string("Metadata unavailable until magnet resolves")
    }
  }

  private static func decodeBase32ToHex(_ input: String) -> String? {
    let alphabet: [Character: UInt8] = [
      "a": 0, "b": 1, "c": 2, "d": 3, "e": 4, "f": 5, "g": 6, "h": 7,
      "i": 8, "j": 9, "k": 10, "l": 11, "m": 12, "n": 13, "o": 14, "p": 15,
      "q": 16, "r": 17, "s": 18, "t": 19, "u": 20, "v": 21, "w": 22, "x": 23,
      "y": 24, "z": 25, "2": 26, "3": 27, "4": 28, "5": 29, "6": 30, "7": 31,
    ]
    var buffer = 0
    var bitsLeft = 0
    var bytes: [UInt8] = []
    bytes.reserveCapacity(20)
    for char in input.lowercased() {
      guard let value = alphabet[char] else { return nil }
      buffer = (buffer << 5) | Int(value)
      bitsLeft += 5
      if bitsLeft >= 8 {
        bitsLeft -= 8
        bytes.append(UInt8((buffer >> bitsLeft) & 0xFF))
      }
    }
    guard bytes.count == 20 else { return nil }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }
}

/// Severity classification controlling whether a warning informs, pauses for review, or blocks.
public enum MultiServerImportWarningSeverity: Int, Comparable, Equatable, Sendable {
  /// Informational note that does not block submission.
  case info = 0
  /// Caution surfaced to the user without blocking submission.
  case warning = 1
  /// Uncertainty or conflict requiring explicit user acknowledgement before submission.
  case requiresReview = 2
  /// Hard block or skip condition preventing submission to the affected server.
  case blocking = 3

  /// Compares severities from least to most restrictive.
  public static func < (
    lhs: MultiServerImportWarningSeverity,
    rhs: MultiServerImportWarningSeverity
  ) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// Structured, redacted warning or blocker attached to a multi-server import review or target.
public enum MultiServerImportWarning: Equatable, Hashable, Sendable {
  /// Target resolves to the same normalized endpoint as an earlier selected profile.
  case duplicateEndpoint(
    collidingServerName: String,
    matchedAddress: String,
    isAlternativeAlias: Bool
  )
  /// Target shares a daemon identity snapshot with an earlier selected profile.
  case suspectedSameServer(collidingServerName: String, overlapCount: Int)
  /// Canonical infohash already exists on the target server.
  case duplicateHash(existingName: String?)
  /// Two targets resolve to the same or overlapping local mount or UNC share path.
  case knownSharedPath(otherServerName: String, path: String, isExactMatch: Bool)
  /// Two non-local targets share the same raw path without distinguishing mount mappings.
  case uncertainSharedPath(otherServerName: String, path: String)
  /// Simultaneous multi-server use depends on tracker site rules.
  case siteSimultaneousUseWarning(isPrivate: Bool)
  /// Selected target differs from the matched tracker profile's home server.
  case trackerProfileServerMismatch(profileName: String, configuredServerName: String)
  /// Matched tracker profile carries persisted hold reasons.
  case trackerProfileOnHold(profileName: String, reasons: [TrackerRoutingHoldReason])
  /// Tracker hosts matched multiple conflicting tracker profiles.
  case conflictingTrackerProfiles(profileNames: [String])
  /// Requested category cannot be applied because this server lacks category support.
  case categoryUnsupported(requestedCategory: String)
  /// Requested labels cannot be applied because this server lacks label support.
  case labelsUnsupported(requestedLabels: [String])
  /// PT Safe Mode detected unsafe discovery protocols on this server.
  case ptSafeModeUnsafe(unsafeProtocols: [String])
  /// PT Safe Mode state could not be verified on this server.
  case ptSafeModeUnverified
  /// Live daemon identity does not match the server profile's verified baseline.
  case targetIdentityMismatch(reason: String)
  /// Live daemon identity could not be conclusively verified against baseline.
  case targetIdentityUncertain(reason: String)
  /// Server profile is held for backup/restore review or credential recovery.
  case serverHeldForReview
  /// Server is currently unreachable or failed preflight checks.
  case serverUnavailable(detail: String)
  /// Destination path failed safety validation.
  case unsafeDestination(path: String)
  /// Required payload size exceeds reported available space on the target path.
  case insufficientDiskSpace(required: Int64, available: Int64)
  /// Magnet link does not include file list or byte-size metadata yet.
  case magnetMetadataMissing
  /// Tracker profile data could not be read, so site restrictions could not be verified.
  case unreadableTrackerProfiles
  /// Preflight torrent inventory fetch failed, so duplicate hashes and identity are unverified.
  case duplicateCheckUnverified(detail: String)
  /// Target inventory contains an ambiguous infohash prefix collision and cannot accept submission.
  case ambiguousDuplicateHash(detail: String)

  /// Enforcement severity for this warning.
  public var severity: MultiServerImportWarningSeverity {
    switch self {
    case .siteSimultaneousUseWarning(let isPrivate):
      return isPrivate ? .warning : .info
    case .magnetMetadataMissing:
      return .info
    case .trackerProfileServerMismatch, .categoryUnsupported, .labelsUnsupported,
      .insufficientDiskSpace, .unreadableTrackerProfiles:
      return .warning
    case .suspectedSameServer, .knownSharedPath, .uncertainSharedPath,
      .trackerProfileOnHold, .conflictingTrackerProfiles, .targetIdentityUncertain,
      .duplicateCheckUnverified:
      return .requiresReview
    case .duplicateEndpoint, .duplicateHash, .ambiguousDuplicateHash, .ptSafeModeUnsafe,
      .ptSafeModeUnverified, .targetIdentityMismatch, .serverHeldForReview, .serverUnavailable,
      .unsafeDestination:
      return .blocking
    }
  }

  /// Localized, redacted message explaining this warning or blocker.
  public var localizedDescription: String {
    switch self {
    case .duplicateEndpoint(let serverName, let matchedAddress, let isAlternativeAlias):
      let safeName = SensitiveTextRedactor.redactSensitiveText(serverName)
      let safeAddr = SensitiveTextRedactor.redactSensitiveText(matchedAddress)
      if isAlternativeAlias {
        return L10n.format(
          "Duplicate server address: matches an alternative endpoint of %@ (%@). Skipped.",
          safeName,
          safeAddr
        )
      }
      return L10n.format(
        "Duplicate server address: resolves to the same endpoint as %@ (%@). Skipped.",
        safeName,
        safeAddr
      )
    case .suspectedSameServer(let serverName, let overlapCount):
      return L10n.format(
        "Possible duplicate server: daemon identity matches %@ (%lld overlapping torrents). "
          + "Review before submitting.",
        SensitiveTextRedactor.redactSensitiveText(serverName),
        overlapCount
      )
    case .duplicateHash(let existingName):
      if let existingName, !existingName.isEmpty {
        return L10n.format(
          "Already on server (%@). This target will be skipped.",
          SensitiveTextRedactor.redactSensitiveText(existingName)
        )
      }
      return L10n.string("Torrent infohash already exists on this server. Skipped.")
    case .knownSharedPath(let otherServerName, let path, let isExactMatch):
      let safeOther = SensitiveTextRedactor.redactSensitiveText(otherServerName)
      let safePath = SensitiveTextRedactor.redactSensitiveText(path)
      if isExactMatch {
        return L10n.format(
          "Shared destination path with %@ (%@). Confirm both copies will not overwrite "
            + "each other.",
          safeOther,
          safePath
        )
      }
      return L10n.format(
        "Overlapping destination path with %@ (%@). Confirm both copies are intended.",
        safeOther,
        safePath
      )
    case .uncertainSharedPath(let otherServerName, let path):
      return L10n.format(
        "Uncertain shared destination: %@ also uses %@. Confirm these are separate volumes.",
        SensitiveTextRedactor.redactSensitiveText(otherServerName),
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .siteSimultaneousUseWarning(let isPrivate):
      if isPrivate {
        return L10n.string(
          "Private tracker notice: simultaneous use from multiple servers or IPs depends on "
            + "site rules. Additional copies default to paused."
        )
      }
      return L10n.string(
        "Simultaneous use across multiple servers may depend on tracker site rules. "
          + "Additional copies default to paused."
      )
    case .trackerProfileServerMismatch(let profileName, let configuredServerName):
      return L10n.format(
        "Tracker profile \"%@\" is configured for %@, not this server.",
        SensitiveTextRedactor.redactSensitiveText(profileName),
        SensitiveTextRedactor.redactSensitiveText(configuredServerName)
      )
    case .trackerProfileOnHold(let profileName, let reasons):
      let detail = reasons.map(\.localizedDescription).joined(separator: " ")
      return L10n.format(
        "Tracker profile \"%@\" is on hold for review. %@",
        SensitiveTextRedactor.redactSensitiveText(profileName),
        detail
      )
    case .conflictingTrackerProfiles(let names):
      let redacted = names.map { SensitiveTextRedactor.redactSensitiveText($0) }
      return L10n.format(
        "Trackers match multiple profiles (%@). Confirm each target explicitly.",
        redacted.joined(separator: ", ")
      )
    case .categoryUnsupported(let category):
      return L10n.format(
        "Category \"%@\" is not supported by this server and will be omitted.",
        SensitiveTextRedactor.redactSensitiveText(category)
      )
    case .labelsUnsupported(let requestedLabels):
      let redacted = requestedLabels.map(SensitiveTextRedactor.redactSensitiveText)
      return L10n.format(
        "Labels (%@) are not supported by this server and will be omitted.",
        redacted.joined(separator: ", ")
      )
    case .ptSafeModeUnsafe(let protocols):
      if protocols.isEmpty {
        return L10n.string(
          "PT Safe Mode is unsafe on this server. Start paused or enforce PT Safe Mode first."
        )
      }
      return L10n.format(
        "PT Safe Mode is unsafe (%@ enabled). Start paused or enforce PT Safe Mode first.",
        protocols.joined(separator: ", ")
      )
    case .ptSafeModeUnverified:
      return L10n.string(
        "PT Safe Mode could not be verified on this server. Start paused or re-check."
      )
    case .targetIdentityMismatch(let reason):
      return L10n.format(
        "Target identity mismatch: %@",
        SensitiveTextRedactor.redactSensitiveText(reason)
      )
    case .targetIdentityUncertain(let reason):
      return L10n.format(
        "Target identity unverified: %@",
        SensitiveTextRedactor.redactSensitiveText(reason)
      )
    case .serverHeldForReview:
      return L10n.string("Server is held for restore review or credential recovery.")
    case .serverUnavailable(let detail):
      return L10n.format(
        "Server unavailable: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .unsafeDestination(let path):
      return L10n.format(
        "Destination path \"%@\" is invalid or unsafe.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .insufficientDiskSpace(let required, let available):
      return L10n.format(
        "Insufficient free space: requires %@, available %@.",
        Formatters.bytes(required),
        Formatters.bytes(available)
      )
    case .magnetMetadataMissing:
      return L10n.string(
        "Magnet lacks file and size metadata. File selection and disk-space checks apply after "
          + "metadata downloads."
      )
    case .unreadableTrackerProfiles:
      return L10n.string(
        "Saved tracker profiles could not be read. Verify site rules manually before starting."
      )
    case .duplicateCheckUnverified(let detail):
      return L10n.format(
        "Could not verify existing torrents or daemon identity (%@). Review before submitting.",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .ambiguousDuplicateHash(let detail):
      return SensitiveTextRedactor.redactSensitiveText(detail)
    }
  }
}

/// Preflight duplicate-inventory and identity snapshot returned by `probeInventory`.
public struct MultiServerImportInventoryProbeResult: Sendable {
  /// Existing torrent names keyed by canonical lowercase source infohash.
  public let existingTorrentNamesByHash: [String: String]
  /// Redacted error detail when inventory could not be fetched.
  public let inventoryError: String?
  /// Redacted error detail when inventory contained an ambiguous wire-ID prefix collision.
  public let ambiguousInventoryError: String?
  /// Live daemon identity snapshot captured during inventory probing, if available.
  public let identitySnapshot: ServerIdentitySnapshot?

  /// Creates an inventory probe result.
  public init(
    existingTorrentNamesByHash: [String: String] = [:],
    inventoryError: String? = nil,
    ambiguousInventoryError: String? = nil,
    identitySnapshot: ServerIdentitySnapshot? = nil
  ) {
    self.existingTorrentNamesByHash = existingTorrentNamesByHash
    self.inventoryError = inventoryError.map(SensitiveTextRedactor.redactSensitiveText)
    self.ambiguousInventoryError = ambiguousInventoryError.map(
      SensitiveTextRedactor.redactSensitiveText
    )
    self.identitySnapshot = identitySnapshot
  }
}

/// Available disk space reported for one target server path.
public enum MultiServerImportAvailableSpace: Equatable, Sendable {
  /// Free byte count reported by the daemon for the resolved target path.
  case known(bytes: Int64, path: String)
  /// Free space could not be queried or is not reported for this path.
  case unknown(reason: String?)

  /// Localized display text showing formatted free bytes or `Unknown`.
  public var localizedSummary: String {
    switch self {
    case .known(let bytes, _):
      return Formatters.bytes(bytes)
    case .unknown(let reason):
      if let reason, !reason.isEmpty {
        return L10n.format("Unknown (%@)", SensitiveTextRedactor.redactSensitiveText(reason))
      }
      return L10n.string("Unknown")
    }
  }
}

/// Independent PT Safe Mode status captured for a target server.
public enum MultiServerImportPTSafeStatus: Equatable, Sendable {
  /// All discovery protocols (DHT, PEX, LPD/LSD) are verified disabled.
  case verifiedSafe
  /// One or more discovery protocols are enabled.
  case unsafe(protocols: [String])
  /// PT Safe Mode state has not yet been verified on this server.
  case unverified

  /// Localized compact badge label.
  public var localizedLabel: String {
    switch self {
    case .verifiedSafe:
      return L10n.string("PT Safe")
    case .unsafe(let protocols):
      if protocols.isEmpty {
        return L10n.string("PT Unsafe")
      }
      return L10n.format("Unsafe (%@)", protocols.joined(separator: ", "))
    case .unverified:
      return L10n.string("Unverified")
    }
  }
}

/// Independent target identity check result captured for a server profile.
public enum MultiServerImportIdentityStatus: Equatable, Sendable {
  /// Live daemon identity matches the server profile's verified baseline.
  case verified(overlapCount: Int)
  /// No prior verified baseline exists yet for this server profile.
  case noBaseline
  /// Live daemon identity is uncertain compared to baseline.
  case uncertain(reason: String)
  /// Live daemon identity contradicts the expected baseline.
  case mismatch(reason: String)

  /// Localized compact badge label.
  public var localizedLabel: String {
    switch self {
    case .verified:
      return L10n.string("Identity Verified")
    case .noBaseline:
      return L10n.string("No Prior Baseline")
    case .uncertain:
      return L10n.string("Identity Uncertain")
    case .mismatch:
      return L10n.string("Identity Mismatch")
    }
  }
}

/// Review disposition determining whether a target is ready, needs confirmation, or is skipped.
public enum MultiServerImportTargetDisposition: Equatable, Sendable {
  /// Ready to submit once with no unresolved blockers.
  case ready
  /// Has review-level warnings requiring explicit user acknowledgement before submission.
  case needsReview
  /// Skipped because the canonical infohash already exists on this server.
  case skippedDuplicate
  /// Skipped because this profile resolves to an already selected server endpoint.
  case skippedDuplicateEndpoint
  /// Blocked from submission until the issue is resolved (or start paused is enabled).
  case blocked(reason: String)
  /// Explicitly excluded by the user in the review sheet.
  case excludedByUser

  /// True when the target will be submitted upon confirmation.
  public var willSubmit: Bool {
    self == .ready
  }

  /// Localized short badge label.
  public var localizedLabel: String {
    switch self {
    case .ready:
      return L10n.string("Ready")
    case .needsReview:
      return L10n.string("Review Required")
    case .skippedDuplicate:
      return L10n.string("Skipped (Duplicate)")
    case .skippedDuplicateEndpoint:
      return L10n.string("Skipped (Same Address)")
    case .blocked:
      return L10n.string("Blocked")
    case .excludedByUser:
      return L10n.string("Excluded")
    }
  }
}

/// Controls how a target server resolves its category in multi-server import review.
public enum MultiServerImportCategoryOverride: Equatable, Sendable {
  /// Inherit the default category from the review configuration.
  case inherit
  /// Explicitly clear any inherited category for this target.
  case clear
  /// Override with an explicit category name for this target.
  case set(String)

  /// Resolves the requested category against an optional inherited default category.
  public func resolvedCategory(defaultCategory: String?) -> String? {
    switch self {
    case .inherit:
      return Self.nonBlank(defaultCategory)
    case .clear:
      return nil
    case .set(let rawCategory):
      return Self.nonBlank(rawCategory)
    }
  }

  private static func nonBlank(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// Editable per-server choices maintained while reviewing a multi-server import.
public struct MultiServerImportTargetDraft: Identifiable, Equatable, Sendable {
  /// Owning server profile ID.
  public let serverID: UUID
  /// Whether this server is currently included in the review plan.
  public var isIncluded: Bool
  /// Optional explicit download directory override for this server.
  public var downloadDirOverride: String?
  /// Explicit category resolution mode for this server.
  public var categoryOverride: MultiServerImportCategoryOverride
  /// Optional explicit label list override for this server (`nil` inherits source/profile labels).
  public var labelsOverride: [String]?
  /// Proposed paused state override (`nil` applies default: first target inherits, extras paused).
  public var pausedOverride: Bool?
  /// Specific review-required warnings explicitly acknowledged by the user for this server.
  public var acknowledgedWarnings: Set<MultiServerImportWarning>

  /// Stable identifier matching `serverID`.
  public var id: UUID { serverID }

  /// Creates an editable per-server import draft.
  public init(
    serverID: UUID,
    isIncluded: Bool = true,
    downloadDirOverride: String? = nil,
    categoryOverride: MultiServerImportCategoryOverride = .inherit,
    labelsOverride: [String]? = nil,
    pausedOverride: Bool? = nil,
    acknowledgedWarnings: Set<MultiServerImportWarning> = []
  ) {
    self.serverID = serverID
    self.isIncluded = isIncluded
    self.downloadDirOverride = downloadDirOverride
    self.categoryOverride = categoryOverride
    self.labelsOverride = labelsOverride
    self.pausedOverride = pausedOverride
    self.acknowledgedWarnings = acknowledgedWarnings
  }
}

/// Independent preflight snapshot collected from one server without switching active selection.
public struct MultiServerImportServerProbe: Sendable {
  /// Configured server profile metadata.
  public let profile: ServerProfile
  /// Monotonic connection generation observed when probing.
  public let connectionGeneration: UInt64
  /// Whether the server responded to preflight checks.
  public let isAvailable: Bool
  /// Redacted reason when `isAvailable` is `false`.
  public let unavailableReason: String?
  /// Whether the server is held for backup/restore review or credential recovery.
  public let isHeld: Bool
  /// Daemon's default download directory reported by `getSession`, if known.
  public let sessionDownloadDir: String?
  /// PT Safe Mode state reported by `getSession` (`nil` when unverified).
  public let isPTSafe: Bool?
  /// Unsafe discovery protocol names reported by `getSession`.
  public let unsafeProtocols: [String]
  /// Available free disk space for the target path (or `.unknown`).
  public let availableSpace: MultiServerImportAvailableSpace
  /// Existing torrent names keyed by lowercase canonical infohash found on this server.
  public let existingTorrentNamesByHash: [String: String]
  /// Redacted error detail when existing-torrent inventory could not be fetched during preflight.
  public let inventoryError: String?
  /// Redacted error detail when inventory contained an ambiguous wire-ID prefix collision.
  public let ambiguousInventoryError: String?
  /// Live identity snapshot captured from this server, if available.
  public let identitySnapshot: ServerIdentitySnapshot?
  /// Previously verified baseline identity snapshot for this profile, if any.
  public let baselineIdentity: ServerIdentitySnapshot?
  /// Categories loaded from this server when category support is enabled.
  public let supportedCategories: [TorrentCategory]
  /// Whether `supportedCategories` reflects a live/authoritative fetch.
  public let categoriesLoaded: Bool
  /// Whether the daemon supports labels or tags such as Transmission v16+ or qBittorrent.
  public let supportsLabels: Bool

  /// Creates a preflight snapshot for one server profile.
  public init(
    profile: ServerProfile,
    connectionGeneration: UInt64 = 0,
    isAvailable: Bool,
    unavailableReason: String? = nil,
    isHeld: Bool = false,
    sessionDownloadDir: String? = nil,
    isPTSafe: Bool? = nil,
    unsafeProtocols: [String] = [],
    availableSpace: MultiServerImportAvailableSpace = .unknown(reason: nil),
    existingTorrentNamesByHash: [String: String] = [:],
    inventoryError: String? = nil,
    ambiguousInventoryError: String? = nil,
    identitySnapshot: ServerIdentitySnapshot? = nil,
    baselineIdentity: ServerIdentitySnapshot? = nil,
    supportedCategories: [TorrentCategory] = [],
    categoriesLoaded: Bool = false,
    supportsLabels: Bool = true
  ) {
    self.profile = profile
    self.connectionGeneration = connectionGeneration
    self.isAvailable = isAvailable
    self.unavailableReason = unavailableReason.map(SensitiveTextRedactor.redactSensitiveText)
    self.isHeld = isHeld
    self.sessionDownloadDir = sessionDownloadDir
    self.isPTSafe = isPTSafe
    self.unsafeProtocols = unsafeProtocols
    self.availableSpace = availableSpace
    self.existingTorrentNamesByHash = existingTorrentNamesByHash
    self.inventoryError = inventoryError.map(SensitiveTextRedactor.redactSensitiveText)
    self.ambiguousInventoryError = ambiguousInventoryError.map(
      SensitiveTextRedactor.redactSensitiveText
    )
    self.identitySnapshot = identitySnapshot
    self.baselineIdentity = baselineIdentity
    self.supportedCategories = supportedCategories
    self.categoriesLoaded = categoriesLoaded
    self.supportsLabels = supportsLabels
  }
}

/// Reviewed per-server import plan shown to the user before submission.
public struct MultiServerImportTargetReview: Identifiable, Equatable, Sendable {
  /// Owning server profile ID.
  public let serverID: UUID
  /// Redacted server profile display name.
  public let serverName: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Redacted active `host:port` display address.
  public let displayAddress: String
  /// Canonical deduplication key derived via `ServerEndpointNormalizer`.
  public let endpointDedupKey: String
  /// Connection generation observed during review.
  public let connectionGeneration: UInt64
  /// SHA-256 connection token observed during review.
  public let connectionToken: String
  /// Immutable routing binding checked again immediately before submission.
  public let binding: ImportTargetBinding?
  /// True when this copy is an additional copy beyond the primary target (defaults to paused).
  public let isAdditionalCopy: Bool
  /// Resolved target download directory (`nil` means server default / unknown).
  public let targetPath: String?
  /// Origin explaining where `targetPath` came from.
  public let targetPathSource: ImportDownloadDirSource
  /// Available free space on `targetPath` or `.unknown`.
  public let availableSpace: MultiServerImportAvailableSpace
  /// Whether this server engine supports categories.
  public let supportsCategories: Bool
  /// Effective category to pass on add (`nil` when unsupported or unset).
  public let effectiveCategory: String?
  /// Categories loaded from this server for picker display.
  public let availableCategories: [TorrentCategory]
  /// Whether loaded category list is authoritative.
  public let categoriesLoaded: Bool
  /// Whether this server supports labels/tags.
  public let supportsLabels: Bool
  /// Effective normalized labels to apply.
  public let effectiveLabels: [String]
  /// Localized file selection summary (or magnet metadata-missing notice).
  public let fileSelectionSummary: String
  /// Whether file metadata is known before submission.
  public let hasFileMetadata: Bool
  /// Unwanted file indices sent for `.torrent` imports (empty for magnets).
  public let unwantedFileIndices: [Int]
  /// Proposed paused state (`true` by default for all additional copies).
  public let proposedPaused: Bool
  /// Independent PT Safe Mode verification state for this server.
  public let ptSafeStatus: MultiServerImportPTSafeStatus
  /// Independent target identity verification state for this server.
  public let identityStatus: MultiServerImportIdentityStatus
  /// Baseline identity snapshot compared during execution re-verification.
  public let baselineIdentity: ServerIdentitySnapshot?
  /// Daemon identity snapshot observed during preflight review, if captured.
  public let reviewedIdentity: ServerIdentitySnapshot?
  /// Warnings and blockers evaluated for this target.
  public let warnings: [MultiServerImportWarning]
  /// Final review disposition for this target.
  public let disposition: MultiServerImportTargetDisposition
  /// True when at least one warning requires explicit user confirmation.
  public let requiresReviewAcknowledgement: Bool
  /// True when the user explicitly acknowledged review-required warnings.
  public let reviewAcknowledged: Bool

  /// Stable identifier matching `serverID`.
  public var id: UUID { serverID }

  /// Localized summary of the target path (showing server default when unknown).
  public var localizedTargetPathSummary: String {
    if let targetPath, !targetPath.isEmpty {
      return SensitiveTextRedactor.redactSensitiveText(targetPath)
    }
    return L10n.string("Server default (unknown)")
  }

  /// Localized summary of effective labels for this target server.
  public var localizedLabelsSummary: String {
    if !supportsLabels {
      return L10n.string("Unsupported")
    }
    if effectiveLabels.isEmpty {
      return L10n.string("None")
    }
    return
      effectiveLabels
      .map(SensitiveTextRedactor.redactSensitiveText)
      .joined(separator: ", ")
  }

  /// Creates a per-server import review entry.
  public init(
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    displayAddress: String,
    endpointDedupKey: String,
    connectionGeneration: UInt64,
    connectionToken: String,
    binding: ImportTargetBinding?,
    isAdditionalCopy: Bool,
    targetPath: String?,
    targetPathSource: ImportDownloadDirSource,
    availableSpace: MultiServerImportAvailableSpace,
    supportsCategories: Bool,
    effectiveCategory: String?,
    availableCategories: [TorrentCategory],
    categoriesLoaded: Bool,
    supportsLabels: Bool,
    effectiveLabels: [String],
    fileSelectionSummary: String,
    hasFileMetadata: Bool,
    unwantedFileIndices: [Int],
    proposedPaused: Bool,
    ptSafeStatus: MultiServerImportPTSafeStatus,
    identityStatus: MultiServerImportIdentityStatus,
    baselineIdentity: ServerIdentitySnapshot?,
    reviewedIdentity: ServerIdentitySnapshot? = nil,
    warnings: [MultiServerImportWarning],
    disposition: MultiServerImportTargetDisposition,
    requiresReviewAcknowledgement: Bool,
    reviewAcknowledged: Bool
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.engine = engine
    self.displayAddress = SensitiveTextRedactor.redactSensitiveText(displayAddress)
    self.endpointDedupKey = endpointDedupKey
    self.connectionGeneration = connectionGeneration
    self.connectionToken = connectionToken
    self.binding = binding
    self.isAdditionalCopy = isAdditionalCopy
    self.targetPath = targetPath
    self.targetPathSource = targetPathSource
    self.availableSpace = availableSpace
    self.supportsCategories = supportsCategories
    self.effectiveCategory = effectiveCategory
    self.availableCategories = availableCategories
    self.categoriesLoaded = categoriesLoaded
    self.supportsLabels = supportsLabels
    self.effectiveLabels = effectiveLabels
    self.fileSelectionSummary = fileSelectionSummary
    self.hasFileMetadata = hasFileMetadata
    self.unwantedFileIndices = unwantedFileIndices
    self.proposedPaused = proposedPaused
    self.ptSafeStatus = ptSafeStatus
    self.identityStatus = identityStatus
    self.baselineIdentity = baselineIdentity
    self.reviewedIdentity = reviewedIdentity
    self.warnings = warnings
    self.disposition = disposition
    self.requiresReviewAcknowledgement = requiresReviewAcknowledgement
    self.reviewAcknowledged = reviewAcknowledged
  }
}

/// Complete frozen review plan spanning all explicitly selected target servers.
public struct MultiServerImportReviewPlan: Identifiable, Equatable, Sendable {
  /// Stable identifier for this review plan.
  public let id: UUID
  /// Source `.torrent` file or magnet URI under review.
  public let source: MultiServerImportSource
  /// Timestamp when this review plan was assembled.
  public let createdAt: Date
  /// Per-server review entries in explicit selection order.
  public let targets: [MultiServerImportTargetReview]
  /// Global warnings applying across the entire multi-server import.
  public let globalWarnings: [MultiServerImportWarning]

  /// Targets ready to receive exactly one submission.
  public var readyTargets: [MultiServerImportTargetReview] {
    targets.filter { $0.disposition == .ready }
  }

  /// Number of targets ready to submit.
  public var readyCount: Int { readyTargets.count }

  /// Number of targets awaiting explicit review acknowledgement.
  public var needsReviewCount: Int {
    targets.filter { $0.disposition == .needsReview }.count
  }

  /// Number of targets skipped due to duplicate hash or duplicate endpoint.
  public var skippedCount: Int {
    targets.filter {
      $0.disposition == .skippedDuplicate || $0.disposition == .skippedDuplicateEndpoint
    }.count
  }

  /// Number of targets blocked from submission.
  public var blockedCount: Int {
    targets.filter {
      if case .blocked = $0.disposition { return true }
      return false
    }.count
  }

  /// True when at least one target is ready to submit.
  public var canExecute: Bool {
    readyCount > 0
  }

  /// Creates a multi-server import review plan.
  public init(
    id: UUID = UUID(),
    source: MultiServerImportSource,
    createdAt: Date = Date(),
    targets: [MultiServerImportTargetReview],
    globalWarnings: [MultiServerImportWarning]
  ) {
    self.id = id
    self.source = source
    self.createdAt = createdAt
    self.targets = targets
    self.globalWarnings = globalWarnings
  }
}

/// Per-server execution result produced by `MultiServerImportCoordinator.execute`.
public struct MultiServerImportTargetOutcome: Identifiable, Equatable, Sendable {
  /// Owning server profile ID.
  public let serverID: UUID
  /// Redacted server profile display name.
  public let serverName: String
  /// Redacted active endpoint display address.
  public let displayAddress: String
  /// Identifier of the `#338` `BatchOperationRecord` written for this server, if any.
  public let recordID: UUID?
  /// Outcome status aligned with `#338` / `#339` batch reporting.
  public let status: BatchOutcomeStatus
  /// Allowlisted failure or skip category, if applicable.
  public let failureCategory: BatchFailureCategory?
  /// Redacted human-readable outcome message.
  public let redactedMessage: String
  /// Resolved canonical or fallback torrent ID when returned by the daemon.
  public let resolvedTorrentID: TorrentID?
  /// True when the daemon or preflight identified an existing copy.
  public let wasDuplicate: Bool
  /// Number of `addTorrent` RPC submissions attempted for this server (always 0 or 1).
  public let submissionAttemptCount: Int

  /// Stable identifier matching `serverID`.
  public var id: UUID { serverID }

  /// Creates a per-server execution outcome.
  public init(
    serverID: UUID,
    serverName: String,
    displayAddress: String,
    recordID: UUID?,
    status: BatchOutcomeStatus,
    failureCategory: BatchFailureCategory?,
    redactedMessage: String,
    resolvedTorrentID: TorrentID? = nil,
    wasDuplicate: Bool = false,
    submissionAttemptCount: Int
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.displayAddress = SensitiveTextRedactor.redactSensitiveText(displayAddress)
    self.recordID = recordID
    self.status = status
    self.failureCategory = failureCategory
    self.redactedMessage = SensitiveTextRedactor.redactSensitiveText(redactedMessage)
    self.resolvedTorrentID = resolvedTorrentID
    self.wasDuplicate = wasDuplicate
    self.submissionAttemptCount = submissionAttemptCount
  }
}

/// Aggregated result of executing a multi-server import review without switching active profile.
public struct MultiServerImportExecutionResult: Identifiable, Equatable, Sendable {
  /// Matches `parentBatchID`.
  public var id: UUID { parentBatchID }
  /// Correlation UUID shared by all `#338` `BatchOperationRecord` entries in this execution.
  public let parentBatchID: UUID
  /// Timestamp when execution started.
  public let startedAt: Date
  /// Timestamp when execution finished.
  public let finishedAt: Date
  /// Per-server outcomes in submission order.
  public let targetOutcomes: [MultiServerImportTargetOutcome]

  /// All persisted `#338` record IDs created during execution.
  public var recordIDs: [UUID] {
    targetOutcomes.compactMap(\.recordID)
  }

  /// Aggregate outcome counts across all reviewed targets.
  public var totalCounts: BatchOutcomeCounts {
    var requested = 0
    var confirmed = 0
    var skipped = 0
    var failed = 0
    var unknown = 0
    for outcome in targetOutcomes {
      switch outcome.status {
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

  /// True when at least one server succeeded and at least one other failed or stayed unknown.
  public var isMixedResult: Bool {
    let counts = totalCounts
    return counts.confirmed > 0 && (counts.failed > 0 || counts.unknown > 0 || counts.requested > 0)
  }

  /// True when any target has an uncertain outcome requiring verification before retrying.
  public var hasUnknownItems: Bool {
    let counts = totalCounts
    return counts.unknown > 0 || counts.requested > 0
  }

  /// Creates an aggregated multi-server import execution result.
  public init(
    parentBatchID: UUID,
    startedAt: Date,
    finishedAt: Date,
    targetOutcomes: [MultiServerImportTargetOutcome]
  ) {
    self.parentBatchID = parentBatchID
    self.startedAt = startedAt
    self.finishedAt = finishedAt
    self.targetOutcomes = targetOutcomes
  }
}
