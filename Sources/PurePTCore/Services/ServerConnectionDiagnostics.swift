import Foundation

#if canImport(Network)
  import Network
#endif

/// Wrapping `RPCTransport` that captures the last underlying transport error for diagnosis.
///
/// Always wraps a transport with certificate validation enabled (such as
/// `TransmissionRPCClient.defaultSession` or `QBittorrentBackend.defaultSession`).
public final class CapturingRPCTransport: RPCTransport, @unchecked Sendable {
  private let wrapped: any RPCTransport
  private let lock = NSLock()
  private var lastError: Error?

  /// Wraps `transport` while preserving its TLS, timeout, and cookie settings verbatim.
  public init(wrapping transport: any RPCTransport) {
    self.wrapped = transport
  }

  /// Most recent error thrown by the wrapped transport, if any.
  public var recordedTransportError: Error? {
    lock.lock()
    defer { lock.unlock() }
    return lastError
  }

  /// Returns and clears the most recently recorded transport error.
  public func consumeLastTransportError() -> Error? {
    lock.lock()
    defer { lock.unlock() }
    let current = lastError
    lastError = nil
    return current
  }

  /// Executes `request` through the wrapped transport, recording non-cancellation failures.
  public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    do {
      return try await wrapped.data(for: request)
    } catch {
      if !ServerConnectionErrorClassifier.isCancellationError(error) {
        recordErrorIfAbsentOrPreferred(error)
      }
      throw error
    }
  }

  private func recordErrorIfAbsentOrPreferred(_ error: Error) {
    lock.lock()
    defer { lock.unlock() }
    if lastError == nil {
      lastError = error
    }
  }
}

/// Result of checking whether iOS/macOS Local Network permission blocked a LAN connection.
public enum LocalNetworkAccessStatus: String, Equatable, Sendable {
  /// Connection reached or was permitted by the local network path.
  case allowed
  /// Operating system reported Local Network permission denied.
  case denied
  /// Permission status could not be determined.
  case unknown
}

/// Abstraction for probing OS Local Network permission status without bypassing security checks.
public protocol LocalNetworkPermissionProbing: Sendable {
  /// Probes whether local network access is currently denied for `host` and `port`.
  func checkLocalNetworkAccess(host: String, port: Int) async -> LocalNetworkAccessStatus
}

/// Live `Network.framework` prober inspecting `NWPath.UnsatisfiedReason.localNetworkDenied`.
public struct SystemLocalNetworkPermissionProber: LocalNetworkPermissionProbing {
  private let timeoutNanoseconds: UInt64

  /// Creates a local network permission prober with a bounded timeout.
  public init(timeoutNanoseconds: UInt64 = 1_500_000_000) {
    self.timeoutNanoseconds = timeoutNanoseconds
  }

  /// Checks whether Local Network access is denied for a LAN host.
  public func checkLocalNetworkAccess(host: String, port: Int) async -> LocalNetworkAccessStatus {
    #if canImport(Network)
      guard ServerEndpointScope.classify(host: host) == .localNetwork,
        let portValue = UInt16(exactly: port),
        portValue > 0,
        let nwPort = NWEndpoint.Port(rawValue: portValue)
      else {
        return .unknown
      }

      var normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
      if normalizedHost.hasPrefix("[") && normalizedHost.hasSuffix("]") && normalizedHost.count > 2
      {
        normalizedHost = String(normalizedHost.dropFirst().dropLast())
      }
      guard !normalizedHost.isEmpty else { return .unknown }

      let state = ProbeContinuationState()
      let connection = NWConnection(
        host: NWEndpoint.Host(normalizedHost),
        port: nwPort,
        using: .tcp
      )
      let queue = DispatchQueue(label: "com.purept.local-network-probe")
      let timeout = timeoutNanoseconds

      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          state.setContinuation(continuation)

          connection.pathUpdateHandler = { path in
            if #available(iOS 14.2, macOS 11.0, *),
              path.unsatisfiedReason == .localNetworkDenied
            {
              connection.cancel()
              state.finish(with: .denied)
            }
          }

          connection.stateUpdateHandler = { connectionState in
            switch connectionState {
            case .ready:
              connection.cancel()
              state.finish(with: .allowed)
            case .waiting(let nwError), .failed(let nwError):
              if #available(iOS 14.2, macOS 11.0, *),
                connection.currentPath?.unsatisfiedReason == .localNetworkDenied
              {
                connection.cancel()
                state.finish(with: .denied)
              } else if ServerConnectionErrorClassifier.inspectLocalNetworkDenial(in: nwError) {
                connection.cancel()
                state.finish(with: .denied)
              } else if case .failed = connectionState {
                connection.cancel()
                state.finish(with: .unknown)
              }
            case .cancelled:
              state.finish(with: .unknown)
            default:
              break
            }
          }

          connection.start(queue: queue)
          let clampedTimeout = Int(clamping: timeout)
          queue.asyncAfter(deadline: .now() + .nanoseconds(clampedTimeout)) {
            connection.cancel()
            state.finish(with: .unknown)
          }
        }
      } onCancel: {
        connection.cancel()
        state.finish(with: .unknown)
      }
    #else
      return .unknown
    #endif
  }
}

private final class ProbeContinuationState: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<LocalNetworkAccessStatus, Never>?
  private var resolvedValue: LocalNetworkAccessStatus?

  func setContinuation(_ continuation: CheckedContinuation<LocalNetworkAccessStatus, Never>) {
    lock.lock()
    if let resolvedValue {
      lock.unlock()
      continuation.resume(returning: resolvedValue)
      return
    }
    self.continuation = continuation
    lock.unlock()
  }

  func finish(with status: LocalNetworkAccessStatus) {
    lock.lock()
    guard resolvedValue == nil else {
      lock.unlock()
      return
    }
    resolvedValue = status
    let cont = continuation
    continuation = nil
    lock.unlock()
    cont?.resume(returning: status)
  }
}

/// High-level categories for actionable server connectivity error messaging.
public enum ServerConnectionFailureKind: String, Equatable, Sendable {
  /// OS Local Network permission prevented reaching a LAN server.
  case localNetworkPermissionDenied
  /// Server rejected the supplied username or password (HTTP 401 or qBittorrent `Fails.`).
  case invalidCredentials
  /// Server refused access (HTTP 403, whitelist rejection, or temporary ban).
  case accessForbidden
  /// TLS handshake or certificate validation failed.
  case certificateFailure
  /// Connection or RPC request timed out.
  case timeout
  /// Host could not be resolved or reached on the current network.
  case unreachableHost
  /// URL, reverse-proxy base path, or response payload did not match the selected engine.
  case invalidEndpoint
  /// Daemon returned an application-level RPC or HTTP error.
  case daemonError
  /// Any other unclassified error.
  case unknown
}

/// Actionable follow-up actions offered alongside a connectivity error diagnosis.
public enum ServerConnectionRecoveryAction: String, Equatable, Hashable, Sendable {
  /// Retry testing the connection.
  case retry
  /// Focus or open server host, port, path, or HTTPS settings.
  case editServer
  /// Focus or open username and password fields.
  case editCredentials
  /// Open the OS Settings screen for PurePT (for example to enable Local Network permission).
  case openSystemSettings
}

/// User-facing, strictly redacted connectivity failure diagnosis with recovery guidance.
public struct ServerConnectionDiagnosis: LocalizedError, Equatable, Sendable {
  // Preserve only the non-sensitive distinctions needed to translate a cached failure.
  fileprivate enum EndpointFailure: Equatable, Sendable {
    case invalidURL
    case httpStatus(Int)
    case decoding
  }
  fileprivate var endpointFailure: EndpointFailure?
  fileprivate var profileChanged = false

  /// Canonical failure category.
  public let kind: ServerConnectionFailureKind
  /// Short localized title describing what failed.
  public let title: String
  /// Actionable localized explanation of the problem.
  public let message: String
  /// Redacted technical error detail for troubleshooting.
  public let detail: String
  /// Ordered checklist of recovery steps tailored to engine and endpoint scope.
  public let recoverySteps: [String]
  /// Available recovery actions (always includes `.retry`).
  public let actions: [ServerConnectionRecoveryAction]
  /// Optional note emphasizing that TLS certificate validation remains strictly enabled.
  public let certificateValidationNote: String?

  /// Human-readable error summary safe for logs and UI alerts.
  public var errorDescription: String? {
    message
  }

  /// Concise, actionable next-step hint tailored to this failure category.
  public var quickNextStepHint: String? {
    switch kind {
    case .localNetworkPermissionDenied:
      return L10n.string(
        "Next step: Settings -> PurePT -> Local Network, then confirm same Wi-Fi."
      )
    case .unreachableHost:
      return L10n.string(
        "Off-LAN? Connect Tailscale/VPN first, or switch to your HTTPS domain."
      )
    case .timeout:
      return L10n.string(
        "If remote, verify Tailscale/VPN is active and the server port is reachable."
      )
    case .certificateFailure:
      return L10n.string(
        "Self-signed TLS? Install and trust your CA in iOS Settings, or use a valid cert."
      )
    case .invalidCredentials:
      return L10n.string(
        "Re-enter username and password below; never embed credentials in the URL."
      )
    case .accessForbidden:
      return L10n.string(
        "Check 401/403 auth, rpc-whitelist, CSRF headers, or reverse-proxy access rules."
      )
    case .invalidEndpoint, .daemonError, .unknown:
      return nil
    }
  }

  /// Creates a redacted connectivity failure diagnosis.
  public init(
    kind: ServerConnectionFailureKind,
    title: String,
    message: String,
    detail: String,
    recoverySteps: [String],
    actions: [ServerConnectionRecoveryAction],
    certificateValidationNote: String? = nil
  ) {
    self.kind = kind
    self.title = title
    self.message = message
    self.detail = detail
    self.recoverySteps = recoverySteps
    self.actions = actions.contains(.retry) ? actions : actions + [.retry]
    self.certificateValidationNote = certificateValidationNote
  }
}

/// Summary returned after a successful server connectivity test.
public struct ServerConnectionTestSummary: Equatable, Sendable {
  /// Display name of the tested server profile.
  public let serverName: String
  /// Engine kind of the tested server.
  public let engine: EngineKind
  /// Strictly redacted RPC/API endpoint string.
  public let redactedEndpoint: String
  /// Version string reported by the daemon.
  public let daemonVersion: String
  /// Whether DHT, PeX, and LPD are all verified disabled on the daemon.
  public let isPTSafe: Bool
  /// Full fail-closed PT Safe Mode assessment derived from daemon flags and capabilities.
  public let ptSafeAssessment: PTSafeModeAssessment
  /// Number of active torrents reported by session stats.
  public let activeTorrentCount: Int
  /// Total number of torrents reported by session stats.
  public let totalTorrentCount: Int
  /// Whether the probe executed against a stub backend.
  public let usedStubBackend: Bool

  /// Creates a server connectivity test summary.
  public init(
    serverName: String,
    engine: EngineKind,
    redactedEndpoint: String,
    daemonVersion: String,
    isPTSafe: Bool,
    activeTorrentCount: Int,
    totalTorrentCount: Int,
    usedStubBackend: Bool,
    ptSafeAssessment: PTSafeModeAssessment? = nil
  ) {
    self.serverName = serverName
    self.engine = engine
    self.redactedEndpoint = redactedEndpoint
    self.daemonVersion = daemonVersion
    if let ptSafeAssessment {
      self.ptSafeAssessment = ptSafeAssessment
      self.isPTSafe = ptSafeAssessment.isVerified
    } else {
      let state: PTSafeModeState =
        isPTSafe ? .verified : .unavailable(.missingDaemonFlags(PeerDiscoveryProtocol.allCases))
      let protocols = PeerDiscoveryProtocol.allCases.map { proto in
        PeerDiscoveryProtocolStatus(
          protocolKind: proto,
          state: isPTSafe ? .disabled : .unknown,
          engineKeyLabel: proto.keyLabel(for: engine)
        )
      }
      self.ptSafeAssessment = PTSafeModeAssessment(
        state: state,
        engine: engine,
        policyEnabled: true,
        protocols: protocols,
        daemonVersion: daemonVersion,
        canEnforce: false
      )
      self.isPTSafe = isPTSafe
    }
    self.activeTorrentCount = activeTorrentCount
    self.totalTorrentCount = totalTorrentCount
    self.usedStubBackend = usedStubBackend
  }
}

/// Classifies RPC and transport errors into redacted, actionable diagnoses.
public enum ServerConnectionErrorClassifier {
  /// Redacts explicit secrets as well as passkeys, cookies, and sensitive URLs.
  public static func redact(_ text: String, secrets: [String] = []) -> String {
    var sanitized = text
    for secret in secrets where !secret.isEmpty {
      sanitized = sanitized.replacingOccurrences(of: secret, with: "REDACTED")
    }
    return SensitiveTextRedactor.redactSensitiveText(sanitized)
  }

  /// Returns `true` when an error chain indicates iOS/macOS Local Network permission denial.
  public static func inspectLocalNetworkDenial(in error: Error?) -> Bool {
    guard let error else { return false }
    return inspectLocalNetworkDenial(in: error, remainingDepth: 8)
  }

  /// Extracts the first `URLError.Code` found in `error` or its underlying error chain.
  public static func extractURLErrorCode(from error: Error?) -> URLError.Code? {
    guard let error else { return nil }
    return extractURLErrorCode(from: error, remainingDepth: 8)
  }

  /// Returns `true` when `error` (or its underlying chain) represents task/URL cancellation.
  public static func isCancellationError(_ error: Error?) -> Bool {
    guard let error else { return false }
    return isCancellationError(error, remainingDepth: 8)
  }

  /// Returns `true` when the error looks like a transport failure eligible for a LAN probe.
  public static func shouldProbeLocalNetwork(
    for error: Error,
    rawTransportError: Error?,
    profile: ServerProfile
  ) -> Bool {
    guard ServerEndpointScope.classify(host: profile.host) == .localNetwork else {
      return false
    }
    if isCancellationError(error) || isCancellationError(rawTransportError) {
      return false
    }
    if inspectLocalNetworkDenial(in: rawTransportError) || inspectLocalNetworkDenial(in: error) {
      return false
    }
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .unauthorized, .forbidden, .invalidURL, .httpError, .rpcError, .encodingError,
        .decodingError, .missingSessionID, .profileChanged, .addedTorrentFileSelectionFailed:
        return false
      case .invalidArgument:
        return false
      case .networkError:
        break
      }
    }
    if let code = extractURLErrorCode(from: rawTransportError ?? error),
      isCertificateError(code)
    {
      return false
    }
    return true
  }

  /// Produces a localized, redacted `ServerConnectionDiagnosis` for any RPC or transport failure.
  public static func classify(
    error: Error,
    rawTransportError: Error?,
    profile: ServerProfile,
    localNetworkStatus: LocalNetworkAccessStatus = .unknown
  ) -> ServerConnectionDiagnosis {
    let secrets = [profile.password]
    let rawDetail =
      (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    let redactedDetail = redact(rawDetail, secrets: secrets)
    let scope = ServerEndpointScope.classify(host: profile.host)
    let urlErrorCode =
      extractURLErrorCode(from: rawTransportError) ?? extractURLErrorCode(from: error)

    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .unauthorized:
        return invalidCredentialsDiagnosis(engine: profile.engine, detail: redactedDetail)
      case .forbidden:
        // The shared error describes Transmission's rpc-whitelist even for qBittorrent.
        return accessForbiddenDiagnosis(
          engine: profile.engine, detail: profile.engine == .transmission ? redactedDetail : ""
        )
      case .invalidURL:
        return invalidEndpointDiagnosis(
          engine: profile.engine,
          detail: redactedDetail,
          reason: .invalidURL
        )
      case .httpError(let statusCode, _):
        if statusCode == 401 {
          return invalidCredentialsDiagnosis(engine: profile.engine, detail: redactedDetail)
        }
        if statusCode == 403 {
          return accessForbiddenDiagnosis(engine: profile.engine, detail: redactedDetail)
        }
        if statusCode == 404 || statusCode == 405 || statusCode == 502 || statusCode == 503 {
          return invalidEndpointDiagnosis(
            engine: profile.engine,
            detail: redactedDetail,
            reason: .httpStatus(statusCode)
          )
        }
        return daemonErrorDiagnosis(detail: redactedDetail)
      case .decodingError:
        return invalidEndpointDiagnosis(
          engine: profile.engine,
          detail: redactedDetail,
          reason: .decoding
        )
      case .rpcError, .missingSessionID, .encodingError, .invalidArgument,
        .addedTorrentFileSelectionFailed:
        return daemonErrorDiagnosis(detail: redactedDetail)
      case .profileChanged:
        return profileChangedDiagnosis(detail: redactedDetail)
      case .networkError:
        break
      }
    }

    if let urlErrorCode, isCertificateError(urlErrorCode) {
      return certificateFailureDiagnosis(detail: redactedDetail)
    }
    if DiagnosticErrorCategory.classify(error) == .tlsError {
      return certificateFailureDiagnosis(detail: redactedDetail)
    }

    if localNetworkStatus == .denied
      || inspectLocalNetworkDenial(in: rawTransportError)
      || inspectLocalNetworkDenial(in: error)
    {
      return localNetworkDeniedDiagnosis(detail: redactedDetail)
    }

    let diagnosticCategory = DiagnosticErrorCategory.classify(error)
    if urlErrorCode == .timedOut || diagnosticCategory == .timeout {
      return timeoutDiagnosis(scope: scope, detail: redactedDetail)
    }

    if let urlErrorCode, isUnreachableCode(urlErrorCode) {
      return unreachableDiagnosis(scope: scope, engine: profile.engine, detail: redactedDetail)
    }
    if diagnosticCategory == .networkUnreachable || diagnosticCategory == .networkOffline
      || diagnosticCategory == .connectionLost
    {
      return unreachableDiagnosis(scope: scope, engine: profile.engine, detail: redactedDetail)
    }

    return unknownDiagnosis(detail: redactedDetail)
  }

  /// Rebuilds the guidance for a classified error without retaining the error or retrying RPC.
  public static func relocalized(
    _ diagnosis: ServerConnectionDiagnosis, for profile: ServerProfile
  ) -> ServerConnectionDiagnosis {
    let detail = diagnosis.detail
    let scope = ServerEndpointScope.classify(host: profile.host)
    switch diagnosis.kind {
    case .invalidCredentials:
      return invalidCredentialsDiagnosis(engine: profile.engine, detail: detail)
    case .accessForbidden:
      return accessForbiddenDiagnosis(engine: profile.engine, detail: detail)
    case .certificateFailure:
      return certificateFailureDiagnosis(detail: detail)
    case .localNetworkPermissionDenied:
      return localNetworkDeniedDiagnosis(detail: detail)
    case .timeout:
      return timeoutDiagnosis(scope: scope, detail: detail)
    case .unreachableHost:
      return unreachableDiagnosis(scope: scope, engine: profile.engine, detail: detail)
    case .invalidEndpoint:
      guard let reason = diagnosis.endpointFailure else { return diagnosis }
      return invalidEndpointDiagnosis(engine: profile.engine, detail: detail, reason: reason)
    case .daemonError:
      return daemonErrorDiagnosis(detail: detail)
    case .unknown:
      return diagnosis.profileChanged
        ? profileChangedDiagnosis(detail: detail) : unknownDiagnosis(detail: detail)
    }
  }

  private static func profileChangedDiagnosis(detail: String) -> ServerConnectionDiagnosis {
    var diagnosis = ServerConnectionDiagnosis(
      kind: .unknown,
      title: L10n.string("Server Changed"),
      message: L10n.string("The server configuration changed while testing. Please try again."),
      detail: detail,
      recoverySteps: [L10n.string("Tap Retry Test to verify the current server settings.")],
      actions: [.retry]
    )
    diagnosis.profileChanged = true
    return diagnosis
  }

  private static func unknownDiagnosis(detail: String) -> ServerConnectionDiagnosis {
    return ServerConnectionDiagnosis(
      kind: .unknown,
      title: L10n.string("Connection Failed"),
      message: L10n.string("PurePT could not complete the connection test."),
      detail: detail,
      recoverySteps: [
        L10n.string("Verify the host, port, base path, and HTTPS setting."),
        L10n.string("Tap Retry Test once the server is reachable."),
      ],
      actions: [.retry, .editServer]
    )
  }

  private static func invalidCredentialsDiagnosis(
    engine: EngineKind,
    detail: String
  ) -> ServerConnectionDiagnosis {
    ServerConnectionDiagnosis(
      kind: .invalidCredentials,
      title: L10n.string("Invalid Credentials"),
      message: L10n.format(
        "%@ rejected your username or password.",
        engine.displayName
      ),
      detail: detail,
      recoverySteps: [
        L10n.string("Confirm the username and password match your server's WebUI/RPC settings."),
        L10n.string("Re-enter the password and test again."),
      ],
      actions: [.editCredentials, .retry]
    )
  }

  private static func accessForbiddenDiagnosis(
    engine: EngineKind,
    detail: String
  ) -> ServerConnectionDiagnosis {
    let message: String
    let firstStep: String
    switch engine {
    case .transmission:
      message = L10n.string("Transmission refused access (HTTP 403).")
      firstStep = L10n.string(
        "Check Transmission's rpc-whitelist or reverse-proxy access rules for this device."
      )
    case .qbittorrent:
      message = L10n.string("qBittorrent refused access (HTTP 403).")
      firstStep = L10n.string(
        "Check your WebUI credentials, CSRF/proxy headers, and temporary IP ban status."
      )
    }
    return ServerConnectionDiagnosis(
      kind: .accessForbidden,
      title: L10n.string("Access Forbidden"),
      message: message,
      detail: detail,
      recoverySteps: [
        firstStep,
        L10n.string("Update credentials or endpoint settings, then retry."),
      ],
      actions: [.editCredentials, .editServer, .retry]
    )
  }

  private static func certificateFailureDiagnosis(detail: String) -> ServerConnectionDiagnosis {
    ServerConnectionDiagnosis(
      kind: .certificateFailure,
      title: L10n.string("Certificate Validation Failed"),
      message: L10n.string(
        "The server's TLS certificate could not be verified by this device."
      ),
      detail: detail,
      recoverySteps: [
        L10n.string("Confirm the certificate matches the hostname and has not expired."),
        L10n.string("Use a trusted CA certificate, or install and trust your private root CA."),
        L10n.string(
          "If connecting directly over plain HTTP on a trusted LAN or Tailscale, turn off HTTPS."),
      ],
      actions: [.retry, .editServer],
      certificateValidationNote: L10n.string(
        "PurePT keeps TLS certificate validation enabled and never bypasses certificate checks."
      )
    )
  }

  private static func localNetworkDeniedDiagnosis(detail: String) -> ServerConnectionDiagnosis {
    ServerConnectionDiagnosis(
      kind: .localNetworkPermissionDenied,
      title: L10n.string("Local Network Access Denied"),
      message: L10n.string(
        "iOS blocked PurePT from reaching devices on your local network."
      ),
      detail: detail,
      recoverySteps: [
        L10n.string("Open Settings and enable Local Network access for PurePT."),
        L10n.string("Confirm this device is connected to the same Wi-Fi/LAN as your server."),
        L10n.string("Return to PurePT and tap Retry Test."),
      ],
      actions: [.openSystemSettings, .retry, .editServer]
    )
  }

  private static func timeoutDiagnosis(
    scope: ServerEndpointScope,
    detail: String
  ) -> ServerConnectionDiagnosis {
    let scopeStep: String
    switch scope {
    case .localNetwork:
      scopeStep = L10n.string(
        "Confirm your server is running and not blocked by a firewall or guest Wi-Fi isolation."
      )
    case .tailscale:
      scopeStep = L10n.string("Confirm Tailscale is connected and ACLs allow access to this port.")
    case .loopback, .remote:
      scopeStep = L10n.string(
        "Confirm the hostname, port, and reverse proxy are reachable over the internet."
      )
    }
    return ServerConnectionDiagnosis(
      kind: .timeout,
      title: L10n.string("Connection Timed Out"),
      message: L10n.string("The server did not respond in time."),
      detail: detail,
      recoverySteps: [
        scopeStep,
        L10n.string("Check that the port and HTTPS setting match your server, then retry."),
      ],
      actions: [.retry, .editServer]
    )
  }

  private static func unreachableDiagnosis(
    scope: ServerEndpointScope,
    engine: EngineKind,
    detail: String
  ) -> ServerConnectionDiagnosis {
    var steps: [String] = []
    var actions: [ServerConnectionRecoveryAction] = [.retry, .editServer]
    switch scope {
    case .localNetwork:
      steps.append(
        L10n.format(
          "Confirm %@ is running and listening on the configured LAN address and port.",
          engine.displayName
        )
      )
      steps.append(
        L10n.string("Make sure Local Network access is enabled for PurePT in iOS Settings.")
      )
      actions.append(.openSystemSettings)
    case .tailscale:
      steps.append(
        L10n.string(
          "Confirm the Tailscale app is connected on this device and the target node is online.")
      )
      steps.append(
        L10n.format(
          "Verify %@ accepts connections on the Tailscale IP and port.", engine.displayName)
      )
    case .loopback, .remote:
      steps.append(
        L10n.string("Check your internet connection, hostname spelling, port, and reverse proxy.")
      )
    }
    return ServerConnectionDiagnosis(
      kind: .unreachableHost,
      title: L10n.string("Host Unreachable"),
      message: L10n.string("PurePT could not reach the configured server."),
      detail: detail,
      recoverySteps: steps,
      actions: actions
    )
  }

  private static func invalidEndpointDiagnosis(
    engine: EngineKind,
    detail: String,
    reason: ServerConnectionDiagnosis.EndpointFailure
  ) -> ServerConnectionDiagnosis {
    let message: String
    switch reason {
    case .invalidURL:
      message = L10n.string("The host, port, or base path does not form a valid URL.")
    case .httpStatus(let statusCode):
      message = L10n.format(
        "The server responded with HTTP %lld. Check your reverse-proxy base path and port.",
        statusCode
      )
    case .decoding:
      message = L10n.format(
        "The server did not return a valid %@ API response. "
          + "Check the engine type and base path.",
        engine.displayName
      )
    }
    var diagnosis = ServerConnectionDiagnosis(
      kind: .invalidEndpoint,
      title: L10n.string("Endpoint Configuration Error"),
      message: message,
      detail: detail,
      recoverySteps: [
        L10n.format("Verify the selected engine is %@.", engine.displayName),
        L10n.format(
          "Default path is %@. For a reverse proxy, include the proxy prefix.",
          engine.defaultRPCPath
        ),
      ],
      actions: [.editServer, .retry]
    )
    diagnosis.endpointFailure = reason
    return diagnosis
  }

  private static func daemonErrorDiagnosis(detail: String) -> ServerConnectionDiagnosis {
    ServerConnectionDiagnosis(
      kind: .daemonError,
      title: L10n.string("Server Error"),
      message: L10n.string("The server returned an unexpected error response."),
      detail: detail,
      recoverySteps: [
        L10n.string("Check the server logs and verify the RPC/WebUI service is healthy."),
        L10n.string("Tap Retry Test to try again."),
      ],
      actions: [.retry, .editServer]
    )
  }

  private static func isCertificateError(_ code: URLError.Code) -> Bool {
    switch code {
    case .secureConnectionFailed, .serverCertificateHasBadDate,
      .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid, .clientCertificateRejected,
      .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
      return true
    default:
      return false
    }
  }

  private static func isUnreachableCode(_ code: URLError.Code) -> Bool {
    switch code {
    case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
      .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
      .internationalRoamingOff:
      return true
    default:
      return false
    }
  }

  private static func inspectLocalNetworkDenial(
    in error: Error,
    remainingDepth: Int
  ) -> Bool {
    guard remainingDepth > 0 else { return false }

    #if canImport(Network)
      if let nwError = error as? NWError {
        let description = String(describing: nwError).lowercased()
        if description.contains("local network") && containsDenialToken(description) {
          return true
        }
      }
    #endif

    let nsError = error as NSError
    if let pathValue = nsError.userInfo["_NSURLErrorNWPathKey"] {
      let pathText = String(describing: pathValue).lowercased()
      if pathText.contains("localnetworkdenied")
        || (pathText.contains("local network") && containsDenialToken(pathText))
      {
        return true
      }
    }

    let message = nsError.localizedDescription.lowercased()
    if message.contains("local network") && containsDenialToken(message) {
      return true
    }

    let debugText = String(describing: error).lowercased()
    if debugText.contains("localnetworkdenied")
      || (debugText.contains("local network") && containsDenialToken(debugText))
    {
      return true
    }

    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
      inspectLocalNetworkDenial(in: underlying, remainingDepth: remainingDepth - 1)
    {
      return true
    }

    if let multiple = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [Error] {
      for child in multiple
      where inspectLocalNetworkDenial(in: child, remainingDepth: remainingDepth - 1) {
        return true
      }
    }

    return false
  }

  private static func containsDenialToken(_ text: String) -> Bool {
    text.contains("denied") || text.contains("prohibited") || text.contains("permission")
  }

  private static func isCancellationError(_ error: Error, remainingDepth: Int) -> Bool {
    guard remainingDepth > 0 else { return false }
    if error is CancellationError {
      return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
      return true
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
      return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
      isCancellationError(underlying, remainingDepth: remainingDepth - 1)
    {
      return true
    }
    return false
  }

  private static func extractURLErrorCode(
    from error: Error,
    remainingDepth: Int
  ) -> URLError.Code? {
    guard remainingDepth > 0 else { return nil }
    if let urlError = error as? URLError {
      return urlError.code
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      return URLError.Code(rawValue: nsError.code)
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
      let nested = extractURLErrorCode(from: underlying, remainingDepth: remainingDepth - 1)
    {
      return nested
    }
    if let multiple = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [Error] {
      for child in multiple {
        if let nested = extractURLErrorCode(from: child, remainingDepth: remainingDepth - 1) {
          return nested
        }
      }
    }
    return nil
  }
}
