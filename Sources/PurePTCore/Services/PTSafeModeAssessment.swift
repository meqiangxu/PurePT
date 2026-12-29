import Foundation

/// Peer discovery protocols monitored by PT Safe Mode.
public enum PeerDiscoveryProtocol: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
  /// Distributed Hash Table (DHT).
  case dht
  /// Peer Exchange (PEX).
  case pex
  /// Local Peer Discovery / Local Service Discovery (LPD/LSD).
  case lpd

  /// Stable identifier matching the raw protocol string.
  public var id: String { rawValue }

  /// Short uppercase label for badges and compact rows.
  public var shortName: String {
    switch self {
    case .dht: return "DHT"
    case .pex: return "PEX"
    case .lpd: return "LPD"
    }
  }

  /// Localized descriptive protocol title.
  public var displayName: String {
    switch self {
    case .dht: return L10n.string("DHT (Distributed Hash Table)")
    case .pex: return L10n.string("PEX (Peer Exchange)")
    case .lpd: return L10n.string("LPD (Local Peer Discovery)")
    }
  }

  /// Engine-specific JSON key name reported by the daemon.
  public func keyLabel(for engine: EngineKind?) -> String {
    switch (engine, self) {
    case (.qbittorrent, .dht): return "dht"
    case (.qbittorrent, .pex): return "pex"
    case (.qbittorrent, .lpd): return "lsd"
    case (.transmission, .dht), (nil, .dht): return "dht-enabled"
    case (.transmission, .pex), (nil, .pex): return "pex-enabled"
    case (.transmission, .lpd), (nil, .lpd): return "lpd-enabled"
    }
  }
}

/// Verified state of an individual peer discovery protocol.
public enum PeerDiscoveryFlagState: String, Codable, Equatable, Hashable, Sendable {
  /// Protocol was explicitly reported as disabled by the daemon.
  case disabled
  /// Protocol was explicitly reported as enabled by the daemon.
  case enabled
  /// Protocol state was omitted, unreadable, or not yet queried.
  case unknown
  /// Backend capabilities do not support controlling or verifying this protocol.
  case unsupported

  /// Localized display label for this flag state.
  public var localizedLabel: String {
    switch self {
    case .disabled: return L10n.string("Disabled")
    case .enabled: return L10n.string("Enabled")
    case .unknown: return L10n.string("Unknown")
    case .unsupported: return L10n.string("Unsupported by daemon")
    }
  }

  /// SF Symbol name representing this flag state without relying on color alone.
  public var symbolName: String {
    switch self {
    case .disabled: return "checkmark.shield.fill"
    case .enabled: return "exclamationmark.triangle.fill"
    case .unknown: return "questionmark.circle.fill"
    case .unsupported: return "slash.circle.fill"
    }
  }
}

/// Per-protocol PT Safe Mode status entry for display and diagnostics.
public struct PeerDiscoveryProtocolStatus: Identifiable, Codable, Equatable, Hashable, Sendable {
  /// Discovery protocol kind.
  public let protocolKind: PeerDiscoveryProtocol
  /// Current verified state of the protocol.
  public let state: PeerDiscoveryFlagState
  /// Engine-specific setting key name.
  public let engineKeyLabel: String

  /// Stable identifier matching `protocolKind`.
  public var id: PeerDiscoveryProtocol { protocolKind }

  /// Creates a protocol status snapshot.
  public init(
    protocolKind: PeerDiscoveryProtocol,
    state: PeerDiscoveryFlagState,
    engineKeyLabel: String
  ) {
    self.protocolKind = protocolKind
    self.state = state
    self.engineKeyLabel = engineKeyLabel
  }
}

/// Reason why PT Safe Mode verification could not be completed.
public enum PTSafeModeUnavailableReason: Equatable, Hashable, Sendable {
  /// No server profile is configured.
  case noServerConfigured
  /// Daemon session flags have not been checked yet.
  case notChecked
  /// Daemon could not be reached or returned a redacted error.
  case disconnected(message: String?)
  /// Daemon payload omitted one or more discovery flags.
  case missingDaemonFlags([PeerDiscoveryProtocol])
  /// Backend capabilities do not support verifying one or more protocols.
  case unsupportedCapabilities([PeerDiscoveryProtocol])
}

/// Fail-closed PT Safe Mode state distinguishing verified, unsafe, and unavailable results.
public enum PTSafeModeState: Equatable, Hashable, Sendable {
  /// All discovery protocols are supported, explicitly reported, and disabled.
  case verified
  /// One or more discovery protocols are enabled (and possibly others are unknown).
  case unsafe(
    enabledProtocols: [PeerDiscoveryProtocol],
    unknownProtocols: [PeerDiscoveryProtocol]
  )
  /// Safety could not be verified due to missing flags, unsupported backend, or connectivity.
  case unavailable(PTSafeModeUnavailableReason)
}

/// Full fail-closed PT Safe Mode evaluation snapshot shared across mobile UI and guards.
public struct PTSafeModeAssessment: Equatable, Hashable, Sendable {
  /// High-level PT Safe Mode verification state.
  public let state: PTSafeModeState
  /// Backend engine evaluated, if a server profile is configured.
  public let engine: EngineKind?
  /// Whether the local PT Safe Mode enforcement preference is enabled.
  public let policyEnabled: Bool
  /// Per-protocol status breakdown covering DHT, PEX, and LPD/LSD.
  public let protocols: [PeerDiscoveryProtocolStatus]
  /// Timestamp of the last live session check, if any.
  public let checkedAt: Date?
  /// Daemon version string reported by the last session check, if any.
  public let daemonVersion: String?
  /// Whether the app can attempt to enforce PT Safe Mode on the backend right now.
  public let canEnforce: Bool
  /// Redacted error message from the most recent check or enforcement attempt, if any.
  public let lastErrorMessage: String?

  /// Creates a PT Safe Mode assessment snapshot.
  public init(
    state: PTSafeModeState,
    engine: EngineKind?,
    policyEnabled: Bool,
    protocols: [PeerDiscoveryProtocolStatus],
    checkedAt: Date? = nil,
    daemonVersion: String? = nil,
    canEnforce: Bool = false,
    lastErrorMessage: String? = nil
  ) {
    self.state = state
    self.engine = engine
    self.policyEnabled = policyEnabled
    self.protocols = protocols
    self.checkedAt = checkedAt
    self.daemonVersion = daemonVersion
    self.canEnforce = canEnforce
    self.lastErrorMessage = lastErrorMessage
  }

  /// True strictly when all three discovery protocols were verified disabled.
  public var isVerified: Bool {
    state == .verified
  }

  /// True when at least one discovery protocol is explicitly reported enabled.
  public var isUnsafe: Bool {
    if case .unsafe = state { return true }
    return false
  }

  /// True when safety status could not be verified.
  public var isUnavailable: Bool {
    if case .unavailable = state { return true }
    return false
  }

  /// Localized concise badge label matching the assessment state.
  public var badgeTitle: String {
    switch state {
    case .verified:
      return L10n.string("PT Safe Verified")
    case .unsafe:
      return L10n.string("PT Safe Warning")
    case .unavailable:
      return L10n.string("PT Safe Unavailable")
    }
  }

  /// SF Symbol name representing the state without relying on color alone.
  public var symbolName: String {
    switch state {
    case .verified:
      return "lock.shield.fill"
    case .unsafe:
      return "exclamationmark.shield.fill"
    case .unavailable:
      return "shield.slash"
    }
  }

  /// Localized, redacted explanation of the current PT Safe Mode assessment.
  public var explanation: String {
    Self.explanation(for: state)
  }

  static func explanation(for state: PTSafeModeState) -> String {
    switch state {
    case .verified:
      return L10n.string("DHT, PEX, and LPD are verified disabled on the daemon.")
    case .unsafe(let enabled, let unknown):
      let enabledList = enabled.map(\.shortName).joined(separator: ", ")
      if unknown.isEmpty {
        return L10n.format(
          "Unsafe peer discovery enabled: %@. Disable DHT, PEX, and LPD before active transfers.",
          enabledList
        )
      }
      let unknownList = unknown.map(\.shortName).joined(separator: ", ")
      return L10n.format(
        "Unsafe peer discovery enabled: %@ (unreported: %@).",
        enabledList,
        unknownList
      )
    case .unavailable(let reason):
      switch reason {
      case .noServerConfigured:
        return L10n.string("No server configured. PT Safe Mode cannot be verified yet.")
      case .notChecked:
        return L10n.string("Daemon settings have not been verified yet.")
      case .disconnected(let message):
        if let message, !message.isEmpty {
          return L10n.format("Could not verify PT Safe Mode: %@", message)
        }
        return L10n.string("Server unreachable. PT Safe Mode cannot be verified.")
      case .missingDaemonFlags(let missing):
        let names = missing.map(\.shortName).joined(separator: ", ")
        return L10n.format(
          "Daemon did not report %@. Unknown status is never treated as verified.",
          names
        )
      case .unsupportedCapabilities(let unsupported):
        let names = unsupported.map(\.shortName).joined(separator: ", ")
        return L10n.format(
          "This backend does not support verifying %@. PT Safe Mode is unavailable.",
          names
        )
      }
    }
  }

  /// Maps this assessment into the allowlisted diagnostics template option.
  public var diagnosticOption: PTSafeModeDiagnosticOption {
    guard policyEnabled else { return .disabledInSettings }
    switch state {
    case .verified:
      return .enabledSafe
    case .unsafe:
      return .warningShown
    case .unavailable:
      return .disconnectedOrUnknown
    }
  }
}

/// Fail-closed evaluator converting daemon session config and capabilities into an assessment.
public enum PTSafeModeEvaluator: Sendable {
  /// Returns an unavailable assessment when no server profile is configured.
  public static func noServer(policyEnabled: Bool = true) -> PTSafeModeAssessment {
    let protocols = PeerDiscoveryProtocol.allCases.map { proto in
      PeerDiscoveryProtocolStatus(
        protocolKind: proto,
        state: .unknown,
        engineKeyLabel: proto.keyLabel(for: nil)
      )
    }
    return PTSafeModeAssessment(
      state: .unavailable(.noServerConfigured),
      engine: nil,
      policyEnabled: policyEnabled,
      protocols: protocols,
      canEnforce: false
    )
  }

  /// Evaluates PT Safe Mode strictly from daemon capabilities and explicitly reported flags.
  public static func evaluate(
    session: SessionConfig?,
    capabilities: BackendCapabilities,
    engine: EngineKind,
    policyEnabled: Bool = true,
    unavailableReason: PTSafeModeUnavailableReason? = nil,
    checkedAt: Date? = nil,
    lastErrorMessage: String? = nil
  ) -> PTSafeModeAssessment {
    var statuses: [PeerDiscoveryProtocolStatus] = []
    var enabledProtocols: [PeerDiscoveryProtocol] = []
    var missingProtocols: [PeerDiscoveryProtocol] = []
    var unsupportedProtocols: [PeerDiscoveryProtocol] = []

    for proto in PeerDiscoveryProtocol.allCases {
      let supported = isSupported(proto, by: capabilities)
      let flagState: PeerDiscoveryFlagState
      if !supported {
        flagState = .unsupported
        unsupportedProtocols.append(proto)
      } else if let session {
        let reported = isReported(proto, in: session.discoveryFlagsAvailability)
        if !reported {
          flagState = .unknown
          missingProtocols.append(proto)
        } else if isEnabled(proto, in: session) {
          flagState = .enabled
          enabledProtocols.append(proto)
        } else {
          flagState = .disabled
        }
      } else {
        flagState = .unknown
        missingProtocols.append(proto)
      }

      statuses.append(
        PeerDiscoveryProtocolStatus(
          protocolKind: proto,
          state: flagState,
          engineKeyLabel: proto.keyLabel(for: engine)
        )
      )
    }

    let redactedError = lastErrorMessage.map { SensitiveTextRedactor.redactSensitiveText($0) }
    let state: PTSafeModeState
    if !enabledProtocols.isEmpty {
      state = .unsafe(
        enabledProtocols: enabledProtocols,
        unknownProtocols: unsupportedProtocols + missingProtocols
      )
    } else if !unsupportedProtocols.isEmpty {
      state = .unavailable(.unsupportedCapabilities(unsupportedProtocols))
    } else if session == nil {
      state = .unavailable(unavailableReason ?? .notChecked)
    } else if !missingProtocols.isEmpty {
      state = .unavailable(.missingDaemonFlags(missingProtocols))
    } else {
      state = .verified
    }

    let canEnforce: Bool
    if let session, capabilities.supportsFullPTSafeModeVerification {
      canEnforce = !enabledProtocols.isEmpty || !missingProtocols.isEmpty || !session.isPTSafe
    } else {
      canEnforce = false
    }

    return PTSafeModeAssessment(
      state: state,
      engine: engine,
      policyEnabled: policyEnabled,
      protocols: statuses,
      checkedAt: checkedAt,
      daemonVersion: session?.version.isEmpty == false ? session?.version : nil,
      canEnforce: canEnforce,
      lastErrorMessage: redactedError
    )
  }

  private static func isSupported(
    _ proto: PeerDiscoveryProtocol,
    by capabilities: BackendCapabilities
  ) -> Bool {
    switch proto {
    case .dht: return capabilities.supportsDHTControl
    case .pex: return capabilities.supportsPEXControl
    case .lpd: return capabilities.supportsLPDControl
    }
  }

  private static func isReported(
    _ proto: PeerDiscoveryProtocol,
    in availability: PeerDiscoveryFlagAvailability
  ) -> Bool {
    switch proto {
    case .dht: return availability.dhtReported
    case .pex: return availability.pexReported
    case .lpd: return availability.lpdReported
    }
  }

  private static func isEnabled(
    _ proto: PeerDiscoveryProtocol,
    in session: SessionConfig
  ) -> Bool {
    switch proto {
    case .dht: return session.dhtEnabled
    case .pex: return session.pexEnabled
    case .lpd: return session.lpdEnabled
    }
  }
}
