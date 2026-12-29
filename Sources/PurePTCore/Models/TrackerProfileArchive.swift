import Foundation

/// Portable archive payload for tracker profiles and H&R policy used by offline backups.
public struct TrackerProfilesArchiveSection: Codable, Equatable, Sendable {
  /// Current schema version for `TrackerProfilesArchiveSection`.
  public static let currentSchemaVersion = 1

  /// Schema version identifying the structure of this archive section.
  public var schemaVersion: Int
  /// Optional tracker profiles array (`nil` preserves existing local profiles on restore).
  public var trackerProfiles: [TrackerProfile]?
  /// Optional H&R policy snapshot (`nil` preserves existing local H&R policy on restore).
  public var hitAndRunPolicy: HitAndRunPolicy?

  /// Creates an archive section snapshot for tracker profiles and H&R configuration.
  public init(
    schemaVersion: Int = Self.currentSchemaVersion,
    trackerProfiles: [TrackerProfile]? = nil,
    hitAndRunPolicy: HitAndRunPolicy? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.trackerProfiles = trackerProfiles
    self.hitAndRunPolicy = hitAndRunPolicy
  }
}

/// Outcome of preparing a `TrackerProfilesArchiveSection` for restore onto the current host.
public struct TrackerProfileRestoreResult: Equatable, Sendable {
  /// Prepared tracker profiles ready to persist after user review.
  public let profiles: [TrackerProfile]
  /// Resolved H&R policy to apply (existing policy when omitted from the archive).
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Profile IDs placed on routing hold pending user review.
  public let heldProfileIDs: Set<UUID>
  /// Profile IDs whose restored server or directory preset does not resolve cleanly.
  public let unresolvedProfileIDs: Set<UUID>
  /// Duplicate host ownership errors detected inside the restored profile set.
  public let duplicateHostConflicts: [TrackerProfileValidationError]

  /// Creates a restore preparation summary.
  public init(
    profiles: [TrackerProfile],
    hitAndRunPolicy: HitAndRunPolicy,
    heldProfileIDs: Set<UUID>,
    unresolvedProfileIDs: Set<UUID>,
    duplicateHostConflicts: [TrackerProfileValidationError]
  ) {
    self.profiles = profiles
    self.hitAndRunPolicy = hitAndRunPolicy
    self.heldProfileIDs = heldProfileIDs
    self.unresolvedProfileIDs = unresolvedProfileIDs
    self.duplicateHostConflicts = duplicateHostConflicts
  }
}

/// Remaps and safety-holds tracker profiles restored from portable backup archives.
public enum TrackerProfileRestoreAdapter: Sendable {
  /// Prepares restored tracker profiles while preserving omitted sections and enforcing holds.
  public static func prepareRestore(
    archiveSection: TrackerProfilesArchiveSection,
    existingProfiles: [TrackerProfile],
    existingHitAndRunPolicy: HitAndRunPolicy,
    availableServers: [ServerProfile],
    serverIDMap: [UUID: UUID] = [:],
    hitAndRunOverrideIDMap: [UUID: UUID] = [:]
  ) -> TrackerProfileRestoreResult {
    // Older archives without `trackerProfiles` must leave existing profiles untouched.
    guard let archivedProfiles = archiveSection.trackerProfiles else {
      return TrackerProfileRestoreResult(
        profiles: existingProfiles,
        hitAndRunPolicy: existingHitAndRunPolicy,
        heldProfileIDs: [],
        unresolvedProfileIDs: [],
        duplicateHostConflicts: []
      )
    }

    var resolvedPolicy = archiveSection.hitAndRunPolicy ?? existingHitAndRunPolicy
    // A remap can fall back to the original IDs only if those IDs are unambiguous.
    let originalIDs = resolvedPolicy.trackerOverrides.map(\.id)
    guard Set(originalIDs).count == originalIDs.count else {
      return TrackerProfileRestoreResult(
        profiles: existingProfiles, hitAndRunPolicy: existingHitAndRunPolicy,
        heldProfileIDs: [], unresolvedProfileIDs: [], duplicateHostConflicts: [.duplicateOverrideID]
      )
    }
    var overrideMap = hitAndRunOverrideIDMap
    if let archivedPolicy = archiveSection.hitAndRunPolicy {
      let mapped = archivedPolicy.trackerOverrides.map { item in
        guard let mappedID = hitAndRunOverrideIDMap[item.id] else { return item }
        return TrackerHitAndRunOverride(
          id: mappedID, trackerHost: item.trackerHost, rule: item.rule)
      }
      if Set(mapped.map(\.id)).count == mapped.count {
        resolvedPolicy.trackerOverrides = mapped
      } else {
        // Keep the original policy and its links together if the map would merge rules.
        // References absent from the original policy may already have been
        // remapped by the importer. Keep those independent translations.
        let known = Set(originalIDs)
        overrideMap = hitAndRunOverrideIDMap.filter {
          !known.contains($0.key) && known.contains($0.value)
        }
      }
    }

    var prepared: [TrackerProfile] = []
    prepared.reserveCapacity(archivedProfiles.count)
    var heldIDs = Set<UUID>()
    var unresolvedIDs = Set<UUID>()
    var duplicateConflicts: [TrackerProfileValidationError] = []

    var owners: [TrackerHostRule: TrackerProfile] = [:]
    var seenProfileIDs = Set<UUID>()
    for original in archivedProfiles {
      if !seenProfileIDs.insert(original.id).inserted {
        duplicateConflicts.append(.duplicateProfileID)
      }
      var profile = original
      var holds = profile.routingHoldReasons
      holds.append(.restoredPendingReview)

      if let originalServerID = profile.serverID,
        let mappedServerID = serverIDMap[originalServerID]
      {
        profile.serverID = mappedServerID
        if mappedServerID != originalServerID {
          holds.append(.remappedDestination)
        }
      }

      if let originalOverrideID = profile.linkedHitAndRunOverrideID,
        let mappedOverrideID = overrideMap[originalOverrideID]
      {
        profile.linkedHitAndRunOverrideID = mappedOverrideID
      }

      let destination = TrackerProfileResolver.resolveDestination(
        for: profile,
        servers: availableServers
      )
      if !destination.serverStatus.isResolved
        || destination.directoryStatus.isMissingPreset
      {
        holds.append(.unresolvedDestination)
        unresolvedIDs.insert(profile.id)
      }

      profile.routingHoldReasons = TrackerProfile.deduplicateHoldReasons(holds)
      profile.unattendedRoutingEnabled = false
      heldIDs.insert(profile.id)

      // Ownership must be checked even when other validation (such as name) would fail first.
      var seenRules = Set<TrackerHostRule>()
      for rule in profile.hostRules {
        if !seenRules.insert(rule).inserted {
          duplicateConflicts.append(.duplicateHostInProfile(rule))
        } else if let owner = owners[rule] {
          duplicateConflicts.append(
            .duplicateHostOwnership(
              rule: rule, existingProfileID: owner.id, existingProfileName: owner.displayName
            )
          )
        } else {
          owners[rule] = profile
        }
      }

      prepared.append(profile)
    }

    // Never install a partial set of owners or detach local profiles from their policy.
    if !duplicateConflicts.isEmpty {
      return TrackerProfileRestoreResult(
        profiles: existingProfiles, hitAndRunPolicy: existingHitAndRunPolicy,
        heldProfileIDs: [], unresolvedProfileIDs: [], duplicateHostConflicts: duplicateConflicts
      )
    }
    return TrackerProfileRestoreResult(
      profiles: prepared,
      hitAndRunPolicy: resolvedPolicy,
      heldProfileIDs: heldIDs,
      unresolvedProfileIDs: unresolvedIDs,
      duplicateHostConflicts: duplicateConflicts
    )
  }
}
