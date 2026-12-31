import Foundation

/// Validation and persistence errors emitted when managing per-server directory presets.
public enum MobileDirectoryPresetError: LocalizedError, Equatable, Sendable {
  /// The supplied preset path was empty or whitespace-only.
  case emptyPath
  /// The supplied preset path failed remote path safety validation.
  case unsafePath(String)
  /// An equivalent normalized preset already exists on this server.
  case duplicatePreset(String)
  /// The requested preset could not be found on this server.
  case presetNotFound(String)
  /// The target server profile does not exist.
  case serverNotFound
  /// Managing saved directory presets requires Mobile Pro access.
  case proRequired
  /// Reading or writing persisted profiles failed.
  case persistenceFailed(String)

  /// Localized, redacted error description safe for user-facing alerts.
  public var errorDescription: String? {
    switch self {
    case .emptyPath:
      return L10n.string("Enter a remote directory path.")
    case .unsafePath(let path):
      return L10n.format(
        "The remote path \"%@\" is invalid or unsafe. Use an absolute path without '..' segments.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .duplicatePreset(let path):
      return L10n.format(
        "\"%@\" is already saved as a preset for this server.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .presetNotFound(let path):
      return L10n.format(
        "Preset \"%@\" was not found on this server.",
        SensitiveTextRedactor.redactSensitiveText(path)
      )
    case .serverNotFound:
      return L10n.string("The selected server could not be found.")
    case .proRequired:
      return L10n.string("PurePT Mobile Pro is required to manage saved directory presets.")
    case .persistenceFailed(let detail):
      return SensitiveTextRedactor.redactSensitiveText(detail)
    }
  }
}

/// Resolution status describing how the active destination directory relates to server presets.
public enum MobilePresetResolutionStatus: Equatable, Sendable {
  /// No preset or manual directory override is active; using the daemon's default directory.
  case serverDefault
  /// Destination matches an existing saved preset on the target server.
  case matchedPreset(path: String)
  /// A rule requested a preset that no longer exists on the target server; falling back safely.
  case missingPreset(requestedPath: String, fallbackDir: String?)
  /// User entered a manual remote directory path directly.
  case manualEntry(path: String)
}

/// Displayable preset or discovered directory choice shared by `AddTorrentSheet` and Share
/// Extension (`#350`).
public struct MobileDirectoryPresetOption: Identifiable, Equatable, Hashable, Sendable {
  /// Normalized remote directory path sent to the daemon.
  public let path: String
  /// Disambiguated compact display label safe for compact mobile layouts.
  public let shortLabel: String
  /// Origin source distinguishing default, saved presets, and discovered paths.
  public let source: DownloadDirectorySource

  /// Stable identifier matching `path`.
  public var id: String { path }

  /// Creates a `MobileDirectoryPresetOption`.
  public init(path: String, shortLabel: String, source: DownloadDirectorySource) {
    self.path = path
    self.shortLabel = shortLabel
    self.source = source
  }
}

/// Reusable, pure-Swift picker model shared by manual imports and the Share Extension (`#350`).
///
/// Free users always retain manual directory entry while Pro users also pick from saved presets.
public struct MobileDirectoryPresetPickerModel: Equatable, Sendable {
  /// Target server profile identifier.
  public let serverID: UUID
  /// Daemon default download directory, if known.
  public let serverDefaultPath: String?
  /// Explicitly saved presets configured for this server.
  public let savedPresetOptions: [MobileDirectoryPresetOption]
  /// Additional directories discovered from existing remote tasks.
  public let discoveredOptions: [MobileDirectoryPresetOption]
  /// Whether Mobile Pro features (saved presets) are unlocked.
  public let hasProAccess: Bool
  /// Optional localized warning when an automatic rule references a missing preset.
  public let missingPresetNotice: String?

  /// Manual directory entry is always permitted for both Free and Pro users.
  public var allowsManualEntry: Bool { true }

  /// Creates a reusable directory preset picker model for the target server.
  public init(
    serverProfile: ServerProfile,
    sessionDownloadDir: String? = nil,
    suggestions: [DownloadDirectorySuggestion] = [],
    hasProAccess: Bool,
    missingPresetNotice: String? = nil
  ) {
    self.serverID = serverProfile.id
    self.serverDefaultPath = sessionDownloadDir.flatMap(DownloadDirectoryCatalog.normalizePath)
    self.hasProAccess = hasProAccess
    self.missingPresetNotice = missingPresetNotice.map(SensitiveTextRedactor.redactSensitiveText)

    let mergedSuggestions: [DownloadDirectorySuggestion]
    if suggestions.isEmpty {
      mergedSuggestions = DownloadDirectoryCatalog.buildSuggestions(
        sessionDownloadDir: sessionDownloadDir,
        savedPresets: serverProfile.downloadDirPresets,
        discovered: []
      )
    } else {
      mergedSuggestions = suggestions
    }

    let allPaths = mergedSuggestions.map(\.path)
    let shortLabels = DownloadDirectoryCatalog.shortDisplayLabels(for: allPaths)

    // The catalog deduplicates the daemon default ahead of saved presets. Users
    // still need to select that path explicitly to override category routing.
    let savedPaths = Set(
      serverProfile.downloadDirPresets.compactMap(DownloadDirectoryCatalog.normalizePath))
    self.savedPresetOptions =
      mergedSuggestions
      .filter {
        $0.source == .savedPreset || ($0.source == .daemonDefault && savedPaths.contains($0.path))
      }
      .map {
        MobileDirectoryPresetOption(
          path: $0.path,
          shortLabel: shortLabels[$0.path] ?? $0.path,
          source: .savedPreset
        )
      }
    self.discoveredOptions =
      mergedSuggestions
      .filter { $0.source == .discovered }
      .map {
        MobileDirectoryPresetOption(
          path: $0.path,
          shortLabel: shortLabels[$0.path] ?? $0.path,
          source: $0.source
        )
      }
  }

  /// Resolves whether `destinationDir` matches a saved preset, manual entry, missing rule preset,
  /// or the daemon default directory.
  public func resolveStatus(
    for destinationDir: String?,
    ruleRequestedPreset: String? = nil
  ) -> MobilePresetResolutionStatus {
    let savedSet = Set(savedPresetOptions.map(\.path))
    if let normalizedDest = destinationDir.flatMap(DownloadDirectoryCatalog.normalizePath) {
      if savedSet.contains(normalizedDest) {
        return .matchedPreset(path: normalizedDest)
      }
      if let serverDefaultPath, normalizedDest == serverDefaultPath {
        if let requested = ruleRequestedPreset.flatMap(DownloadDirectoryCatalog.normalizePath),
          !savedSet.contains(requested)
        {
          return .missingPreset(requestedPath: requested, fallbackDir: serverDefaultPath)
        }
        return .serverDefault
      }
      return .manualEntry(path: normalizedDest)
    }
    if let requested = ruleRequestedPreset.flatMap(DownloadDirectoryCatalog.normalizePath),
      !savedSet.contains(requested)
    {
      return .missingPreset(requestedPath: requested, fallbackDir: serverDefaultPath)
    }
    return .serverDefault
  }
}

/// Manages validated per-server remote directory preset CRUD backed by `PurePTStore`.
public struct MobileDirectoryPresetManager: Sendable {
  /// Underlying persistence store.
  public let store: PurePTStore

  /// Creates a preset manager wrapping `store`.
  public init(store: PurePTStore) {
    self.store = store
  }

  /// Returns saved presets for `serverID`, or an empty array when unavailable.
  public func presets(for serverID: UUID) -> [String] {
    guard let profiles = try? store.loadStoredProfilesStrict(),
      let profile = profiles.first(where: { $0.id == serverID })
    else {
      return []
    }
    return profile.downloadDirPresets
  }

  /// Validates and appends a new remote directory preset to `serverID`.
  @discardableResult
  public func addPreset(_ rawPath: String, to serverID: UUID) throws -> [String] {
    let normalized = try Self.validatePresetPath(rawPath)
    return try mutatePresets(for: serverID) { existing in
      let normalizedExisting = existing.compactMap(DownloadDirectoryCatalog.normalizePath)
      if normalizedExisting.contains(normalized) {
        throw MobileDirectoryPresetError.duplicatePreset(normalized)
      }
      return existing + [normalized]
    }
  }

  /// Validates and replaces `oldPath` with `rawNewPath` in place for `serverID`.
  @discardableResult
  public func editPreset(
    oldPath: String,
    to rawNewPath: String,
    for serverID: UUID
  ) throws -> [String] {
    guard let normalizedOld = DownloadDirectoryCatalog.normalizePath(oldPath) else {
      throw MobileDirectoryPresetError.presetNotFound(oldPath)
    }
    let normalizedNew = try Self.validatePresetPath(rawNewPath)
    return try mutatePresets(for: serverID) { existing in
      guard
        let targetIndex = existing.firstIndex(where: {
          DownloadDirectoryCatalog.normalizePath($0) == normalizedOld
        })
      else {
        throw MobileDirectoryPresetError.presetNotFound(normalizedOld)
      }
      let collidesWithOther = existing.enumerated().contains { index, path in
        index != targetIndex && DownloadDirectoryCatalog.normalizePath(path) == normalizedNew
      }
      if collidesWithOther {
        throw MobileDirectoryPresetError.duplicatePreset(normalizedNew)
      }
      var updated = existing
      updated[targetIndex] = normalizedNew
      return updated
    }
  }

  /// Deletes the matching normalized preset from `serverID`.
  @discardableResult
  public func deletePreset(_ path: String, from serverID: UUID) throws -> [String] {
    guard let normalizedTarget = DownloadDirectoryCatalog.normalizePath(path) else {
      throw MobileDirectoryPresetError.presetNotFound(path)
    }
    return try mutatePresets(for: serverID) { existing in
      guard
        let targetIndex = existing.firstIndex(where: {
          DownloadDirectoryCatalog.normalizePath($0) == normalizedTarget
        })
      else {
        throw MobileDirectoryPresetError.presetNotFound(normalizedTarget)
      }
      var updated = existing
      updated.remove(at: targetIndex)
      return updated
    }
  }

  /// Validates a remote preset path using shared path safety rules.
  public static func validatePresetPath(_ rawPath: String) throws -> String {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw MobileDirectoryPresetError.emptyPath
    }
    guard let safe = ImportRoutingResolver.validatePathSafety(trimmed) else {
      throw MobileDirectoryPresetError.unsafePath(trimmed)
    }
    return safe
  }

  private func mutatePresets(
    for serverID: UUID,
    transform: ([String]) throws -> [String]
  ) throws -> [String] {
    do {
      let updatedProfile = try store.updateProfileDirectoryPresets(
        id: serverID, transform: transform)
      return updatedProfile.downloadDirPresets
    } catch let error as MobileDirectoryPresetError {
      throw error
    } catch let error as PurePTStoreError {
      if case .profileNotFound = error {
        throw MobileDirectoryPresetError.serverNotFound
      }
      throw MobileDirectoryPresetError.persistenceFailed(
        error.errorDescription ?? error.localizedDescription
      )
    } catch {
      throw MobileDirectoryPresetError.persistenceFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }
}
