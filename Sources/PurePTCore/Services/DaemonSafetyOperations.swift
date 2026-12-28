import Foundation

/// Shared daemon safety helpers for Turtle Mode, PT Safe Mode enforcement, and H&R pause guards.
public enum DaemonSafetyOperations: Sendable {
  /// Validation failure thrown when Turtle Mode caps are not configured before enabling.
  public enum TurtleModeError: Error, Equatable, Sendable {
    /// Download or upload Turtle Mode speed cap is below 1 KB/s.
    case invalidLimits
  }

  /// Result of partitioning candidate torrents against a `HitAndRunPolicy` before pausing.
  public struct HitAndRunPausePartition: Sendable {
    /// Active torrents that are safe to pause under the current policy and override flag.
    public let pausable: [Torrent]
    /// Torrents that were already paused.
    public let alreadyPaused: [Torrent]
    /// Active torrents blocked from pausing due to H&R protection.
    public let blockedProtected: [(torrent: Torrent, evaluation: HitAndRunEvaluation)]

    /// Creates a pause partition value.
    public init(
      pausable: [Torrent],
      alreadyPaused: [Torrent],
      blockedProtected: [(torrent: Torrent, evaluation: HitAndRunEvaluation)]
    ) {
      self.pausable = pausable
      self.alreadyPaused = alreadyPaused
      self.blockedProtected = blockedProtected
    }
  }

  /// Resolves the target Turtle Mode boolean for `action`, validating non-zero caps when enabling.
  public static func resolveTurtleModeTarget(
    action: AutomationTurtleAction,
    current: SessionConfig
  ) throws -> Bool {
    switch action {
    case .enable:
      guard current.altSpeedDown >= 1 && current.altSpeedUp >= 1 else {
        throw TurtleModeError.invalidLimits
      }
      return true
    case .disable:
      return false
    case .toggle:
      let nextEnabled = !current.altSpeedEnabled
      if nextEnabled {
        guard current.altSpeedDown >= 1 && current.altSpeedUp >= 1 else {
          throw TurtleModeError.invalidLimits
        }
      }
      return nextEnabled
    }
  }

  /// Applies a Turtle Mode action on `backend` without modifying DHT/PEX/LPD flags and re-verifies.
  public static func applyTurtleMode(
    action: AutomationTurtleAction,
    using backend: any TorrentBackend,
    skipInitialFetchOnDisable: Bool = false
  ) async throws -> SessionConfig {
    let targetEnabled: Bool
    if action == .disable && skipInitialFetchOnDisable {
      targetEnabled = false
    } else {
      let current = try await backend.getSession()
      targetEnabled = try resolveTurtleModeTarget(action: action, current: current)
    }

    // Preserve PT Safe Mode: send ONLY altSpeedEnabled in SessionUpdate.
    try await backend.setSession(SessionUpdate(altSpeedEnabled: targetEnabled))
    return try await backend.getSession()
  }

  /// Verifies that the daemon is PT-safe, enforcing PT Safe Mode if needed and re-fetching config.
  public static func verifyOrEnforcePTSafeMode(
    using backend: any TorrentBackend
  ) async throws -> SessionConfig {
    var config = try await backend.getSession()
    if !config.isPTSafe {
      try await backend.enforcePTSafeMode()
      config = try await backend.getSession()
    }
    return config
  }

  /// Loads full tracker lists for qBittorrent targets before checking linked protection.
  ///
  /// The summary can report only the working tracker. Preserve selection and order.
  public static func loadTargetsWithTrackers(
    _ targets: [Torrent], using backend: any TorrentBackend, includePaused: Bool = false
  ) async throws -> [Torrent] {
    let ids = targets.filter { includePaused || !$0.status.isPaused }.map(\.id)
    guard !ids.isEmpty else { return targets }
    let details = try await backend.getTorrents(ids: ids)
    let byID = Dictionary(grouping: details, by: \.id)
    return try targets.map { target in
      if !includePaused && target.status.isPaused { return target }
      guard let matches = byID[target.id], matches.count == 1, let torrent = matches.first else {
        throw TransmissionRPCError.decodingError(
          L10n.string("Could not verify all trackers.")
        )
      }
      // The inspector may reuse a cached snapshot. Keep the fresh list's progress,
      // ratio and status. Fill unknown privacy only when the inspector can confirm it.
      return target.withInspectorDetails(
        files: target.files, fileStats: target.fileStats, peers: target.peers,
        trackerStats: torrent.trackerStats,
        confirmedPrivacy: target.isPrivateUnknown && !torrent.isPrivateUnknown
          ? torrent.isPrivate : nil
      )
    }
  }

  /// Partitions `targets` into pausable, already-paused, and H&R-blocked torrents.
  public static func partitionForPause(
    targets: [Torrent],
    policy: HitAndRunPolicy,
    includeProtected: Bool = false,
    trackerProfiles: [TrackerProfile] = []
  ) -> HitAndRunPausePartition {
    var pausable: [Torrent] = []
    var alreadyPaused: [Torrent] = []
    var blockedProtected: [(torrent: Torrent, evaluation: HitAndRunEvaluation)] = []

    let allowProtected = policy.allowExternalPauseOfProtected && includeProtected
    for torrent in targets {
      if torrent.status.isPaused {
        alreadyPaused.append(torrent)
        continue
      }
      let evaluation = policy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
      if evaluation.isProtected && !allowProtected {
        blockedProtected.append((torrent, evaluation))
        continue
      }
      pausable.append(torrent)
    }

    return HitAndRunPausePartition(
      pausable: pausable,
      alreadyPaused: alreadyPaused,
      blockedProtected: blockedProtected
    )
  }
}
