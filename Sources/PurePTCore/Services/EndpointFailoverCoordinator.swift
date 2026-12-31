import Foundation

/// High-level failure classification governing whether endpoint failover may proceed.
public enum EndpointFailureClassification: String, Codable, Equatable, Sendable {
  /// Transient transport error (timeout, unreachable host, DNS failure, dropped connection).
  case transportFailure
  /// TLS handshake or certificate trust error; failover must stop immediately.
  case trustError
  /// Authentication or authorization error (HTTP 401/403); failover must stop immediately.
  case authenticationError
  /// Task cancellation or profile/epoch change; failover must stop immediately.
  case cancelled
  /// Application-level RPC, decoding, or invalid URL error; failover must not proceed blindly.
  case other

  /// Whether automatic failover to the next approved endpoint is permitted for this failure.
  public var allowsFailover: Bool {
    self == .transportFailure
  }

  /// Classifies `error` and an optional observed `NSURLError` code for failover decisions.
  public static func classify(
    error: Error,
    observedURLErrorCode: Int? = nil
  ) -> EndpointFailureClassification {
    if Task.isCancelled || error is CancellationError {
      return .cancelled
    }
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .profileChanged:
        return .cancelled
      case .unauthorized, .forbidden:
        return .authenticationError
      case .httpError(let statusCode, _):
        if statusCode == 401 || statusCode == 403 {
          return .authenticationError
        }
        return .other
      case .invalidURL, .invalidArgument, .rpcError, .encodingError, .decodingError,
        .missingSessionID, .addedTorrentFileSelectionFailed:
        return .other
      case .networkError:
        break
      }
    }

    let rawCode =
      observedURLErrorCode
      ?? ServerConnectionErrorClassifier.extractURLErrorCode(from: error)?.rawValue
    if let rawCode {
      let code = URLError.Code(rawValue: rawCode)
      if code == .cancelled {
        return .cancelled
      }
      if isTrustError(code) {
        return .trustError
      }
      if isTransportFailure(code) {
        return .transportFailure
      }
    }

    switch DiagnosticErrorCategory.classify(error) {
    case .tlsError:
      return .trustError
    case .unauthorized, .forbidden:
      return .authenticationError
    case .timeout, .networkUnreachable, .networkOffline, .connectionLost:
      return .transportFailure
    case .networkError:
      return rawCode == nil ? .other : .transportFailure
    case .profileChanged:
      return .cancelled
    case .invalidURL, .invalidArgument, .missingSessionID, .httpStatusError, .rpcError,
      .encodingError, .decodingError, .none, .unknown:
      return .other
    }
  }

  private static func isTrustError(_ code: URLError.Code) -> Bool {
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

  private static func isTransportFailure(_ code: URLError.Code) -> Bool {
    switch code {
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
      .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
      .internationalRoamingOff, .resourceUnavailable:
      return true
    default:
      return false
    }
  }
}

/// Candidate endpoint paired with an optional skip reason when ineligible for failover.
public struct EndpointFailoverCandidate: Equatable, Sendable {
  /// Normalized candidate endpoint.
  public let endpoint: ServerEndpoint
  /// Non-nil localized redacted reason when skipped without network contact.
  public let skipReason: String?

  /// Creates a candidate descriptor.
  public init(endpoint: ServerEndpoint, skipReason: String? = nil) {
    self.endpoint = endpoint
    self.skipReason = skipReason
  }
}

/// Bounded backoff and candidate-filtering policy for single-server endpoint failover.
public struct EndpointFailoverPolicy: Equatable, Sendable {
  /// Default bounded backoff delays (in seconds) between consecutive failover attempts.
  public static let defaultBackoffSchedule: [TimeInterval] = [1.0, 2.0, 5.0, 10.0]

  /// Ordered backoff delays applied before retrying each subsequent endpoint.
  public let backoffSchedule: [TimeInterval]
  /// Maximum number of network probes permitted in a single failover pass.
  public let maxAttemptsPerPass: Int
  /// Per-request timeout applied to failover probes.
  public let probeTimeout: TimeInterval

  /// Creates an endpoint failover policy with bounded delays and attempt cap.
  public init(
    backoffSchedule: [TimeInterval] = EndpointFailoverPolicy.defaultBackoffSchedule,
    maxAttemptsPerPass: Int = 6,
    probeTimeout: TimeInterval = 6.0
  ) {
    let validSchedule = backoffSchedule.filter { $0.isFinite && $0 >= 0 }
    self.backoffSchedule = validSchedule.isEmpty ? Self.defaultBackoffSchedule : validSchedule
    self.maxAttemptsPerPass = max(1, maxAttemptsPerPass)
    self.probeTimeout = probeTimeout.isFinite && probeTimeout > 0 ? probeTimeout : 6.0
  }

  /// Returns the bounded backoff delay for zero-based attempt index `attemptIndex`.
  public func backoffDelay(forAttempt attemptIndex: Int) -> TimeInterval {
    guard attemptIndex >= 0, !backoffSchedule.isEmpty else { return 0 }
    let clampedIndex = min(attemptIndex, backoffSchedule.count - 1)
    return backoffSchedule[clampedIndex]
  }

  /// Returns ordered candidates other than `currentEndpoint`, annotating skipped entries.
  public static func failoverCandidates(
    for profile: ServerProfile,
    currentEndpoint: ServerEndpoint,
    includeCurrentEndpoint: Bool = false,
    prioritizeCurrentEndpoint: Bool = false
  ) -> [EndpointFailoverCandidate] {
    let ordered = profile.orderedEndpoints
    let currentKey = currentEndpoint.normalizedEndpointKey(for: profile.engine)
    let primary = profile.primaryEndpoint
    let requireHTTPS = profile.useHTTPS || currentEndpoint.useHTTPS

    // Preserve configured priority order: start at current when requested, else wrap after it.
    let currentIndex = ordered.firstIndex(where: {
      $0.id == currentEndpoint.id || $0.normalizedEndpointKey(for: profile.engine) == currentKey
    })
    let startIndex: Int
    if let currentIndex {
      startIndex =
        (includeCurrentEndpoint && prioritizeCurrentEndpoint) ? currentIndex : (currentIndex + 1)
    } else {
      startIndex = 0
    }

    var rotated: [ServerEndpoint] = []
    if !ordered.isEmpty {
      for offset in 0..<ordered.count {
        let index = (startIndex + offset) % ordered.count
        let candidate = ordered[index]
        let isCurrent =
          candidate.id == currentEndpoint.id
          || candidate.normalizedEndpointKey(for: profile.engine) == currentKey
        if isCurrent && !includeCurrentEndpoint {
          continue
        }
        rotated.append(candidate)
      }
    }

    return rotated.map { candidate in
      let isPrimary = candidate.id == primary.id
      if !candidate.isEnabled {
        return EndpointFailoverCandidate(
          endpoint: candidate,
          skipReason: L10n.string("Disabled.")
        )
      }
      if !isPrimary && !candidate.isApproved {
        return EndpointFailoverCandidate(
          endpoint: candidate,
          skipReason: L10n.string("Waiting for review and approval.")
        )
      }
      if requireHTTPS && !candidate.useHTTPS {
        return EndpointFailoverCandidate(
          endpoint: candidate,
          skipReason: L10n.string("Skipped to avoid downgrading from HTTPS to HTTP.")
        )
      }
      return EndpointFailoverCandidate(endpoint: candidate, skipReason: nil)
    }
  }
}

/// Outcome of a single read-only failover pass across approved alternative endpoints.
public enum EndpointFailoverOutcome: Sendable {
  /// Verified failover target matching the baseline daemon identity.
  case switched(
    endpoint: ServerEndpoint,
    session: SessionConfig,
    stats: SessionStats,
    identity: ServerIdentitySnapshot,
    summaries: [FleetTorrentSummary],
    records: [ServerEndpointConnectionRecord]
  )
  /// Reachable target whose identity is uncertain or mismatched; requires user confirmation.
  case needsConfirmation(
    request: ServerEndpointSwitchConfirmationRequest,
    records: [ServerEndpointConnectionRecord]
  )
  /// Failover halted immediately due to a trust, authentication, or non-transport error.
  case stopped(
    classification: EndpointFailureClassification,
    endpoint: ServerEndpoint,
    redactedMessage: String,
    records: [ServerEndpointConnectionRecord]
  )
  /// All eligible endpoints were exhausted without finding a verified target.
  case exhausted(records: [ServerEndpointConnectionRecord])
  /// Failover was canceled or superseded by a profile/epoch change.
  case cancelled
}

/// Shared read-only probe and failover coordinator used by `AppState` and `FleetMonitor`.
public enum EndpointFailoverCoordinator: Sendable {
  /// Evaluates whether a candidate endpoint should receive stored profile credentials.
  public static func shouldSendStoredCredentials(
    for profile: ServerProfile,
    to endpoint: ServerEndpoint
  ) -> Bool {
    if endpoint.id == profile.primaryEndpoint.id {
      return true
    }
    if ServerEndpointNormalizer.hasSameOrigin(profile.primaryEndpoint, endpoint) {
      return true
    }
    return endpoint.isApproved && endpoint.allowStoredCredentials
  }

  /// Resolves `candidate` against `profile` when enabled, approved, and non-downgrading.
  public static func authorizedEndpoint(
    matching candidate: ServerEndpoint,
    in profile: ServerProfile,
    currentEndpoint: ServerEndpoint
  ) -> ServerEndpoint? {
    let requireHTTPS = profile.useHTTPS || currentEndpoint.useHTTPS
    let liveEndpoint: ServerEndpoint
    if candidate.id == profile.primaryEndpoint.id {
      liveEndpoint = profile.primaryEndpoint
    } else if let alternative = profile.alternativeEndpoints.first(where: { $0.id == candidate.id })
    {
      guard alternative.isApproved else { return nil }
      liveEndpoint = alternative
    } else {
      return nil
    }
    guard liveEndpoint.isEnabled else { return nil }
    if requireHTTPS && !liveEndpoint.useHTTPS {
      return nil
    }
    guard
      liveEndpoint.normalizedEndpointKey(for: profile.engine)
        == candidate.normalizedEndpointKey(for: profile.engine),
      liveEndpoint.useHTTPS == candidate.useHTTPS,
      liveEndpoint.rpcPathIsPercentEncoded == candidate.rpcPathIsPercentEncoded
    else {
      return nil
    }
    return liveEndpoint
  }

  private static func isProbeAuthorized(
    candidate: ServerEndpoint,
    expectedProfile: ServerProfile,
    expectedSendCredentials: Bool,
    currentEndpoint: ServerEndpoint,
    isCurrent: @Sendable () async -> Bool,
    currentProfile: (@Sendable () async -> ServerProfile?)?
  ) async -> Bool {
    guard !Task.isCancelled, await isCurrent() else { return false }
    guard let currentProfile else { return true }
    guard let liveProfile = await currentProfile(),
      liveProfile.matchesEndpointConfiguration(of: expectedProfile),
      let liveEndpoint = authorizedEndpoint(
        matching: candidate,
        in: liveProfile,
        currentEndpoint: currentEndpoint
      )
    else {
      return false
    }
    return shouldSendStoredCredentials(for: liveProfile, to: liveEndpoint)
      == expectedSendCredentials
  }

  /// Probes eligible approved endpoints using fresh isolated backends and zero write replay.
  public static func attemptFailover(
    profile: ServerProfile,
    currentEndpoint: ServerEndpoint,
    baselineIdentity: ServerIdentitySnapshot?,
    policy: EndpointFailoverPolicy = EndpointFailoverPolicy(),
    includeCurrentEndpoint: Bool = false,
    prioritizeCurrentEndpoint: Bool = false,
    sleepHandler: @Sendable (TimeInterval) async throws -> Void = {
      try await Task.sleep(for: .seconds($0))
    },
    isCurrent: @escaping @Sendable () async -> Bool = { true },
    currentProfile: (@Sendable () async -> ServerProfile?)? = nil,
    nowProvider: @Sendable () -> Date = Date.init,
    backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  ) async -> EndpointFailoverOutcome {
    guard !Task.isCancelled, await isCurrent() else { return .cancelled }

    let candidates = EndpointFailoverPolicy.failoverCandidates(
      for: profile,
      currentEndpoint: currentEndpoint,
      includeCurrentEndpoint: includeCurrentEndpoint,
      prioritizeCurrentEndpoint: prioritizeCurrentEndpoint
    )
    var records: [ServerEndpointConnectionRecord] = []
    var attemptCount = 0

    for candidate in candidates {
      guard !Task.isCancelled, await isCurrent() else { return .cancelled }

      if let skipReason = candidate.skipReason {
        records.append(
          ServerEndpointConnectionRecord(
            endpointID: candidate.endpoint.id,
            displayAddress: candidate.endpoint.displayAddress,
            succeeded: false,
            timestamp: nowProvider(),
            redactedMessage: skipReason,
            failureKind: nil
          )
        )
        continue
      }

      guard attemptCount < policy.maxAttemptsPerPass else { break }

      let delay = policy.backoffDelay(forAttempt: attemptCount)
      if delay > 0 {
        do {
          try await sleepHandler(delay)
        } catch {
          return .cancelled
        }
      }
      guard !Task.isCancelled, await isCurrent() else { return .cancelled }
      let authorizedProfile: ServerProfile
      let authorizedTarget: ServerEndpoint
      if let currentProfile {
        guard let liveProfile = await currentProfile(),
          liveProfile.matchesEndpointConfiguration(of: profile),
          let liveEndpoint = authorizedEndpoint(
            matching: candidate.endpoint,
            in: liveProfile,
            currentEndpoint: currentEndpoint
          )
        else {
          return .cancelled
        }
        authorizedProfile = liveProfile
        authorizedTarget = liveEndpoint
      } else {
        authorizedProfile = profile
        authorizedTarget = candidate.endpoint
      }
      attemptCount += 1

      let includeCredentials = shouldSendStoredCredentials(
        for: authorizedProfile,
        to: authorizedTarget
      )
      let probeProfile = authorizedProfile.profile(
        using: authorizedTarget,
        includeStoredCredentials: includeCredentials
      )
      let backend = backendFactory(probeProfile)
      let errorBox = NetworkErrorObservation.Box()

      do {
        let result: (SessionConfig, SessionStats, [Torrent])? =
          try await NetworkErrorObservation.$current.withValue(errorBox) {
            try await BackendProfileBinding.withSubmissionCheck {
              await isProbeAuthorized(
                candidate: authorizedTarget,
                expectedProfile: authorizedProfile,
                expectedSendCredentials: includeCredentials,
                currentEndpoint: currentEndpoint,
                isCurrent: isCurrent,
                currentProfile: currentProfile
              )
            } operation: {
              let session = try await DaemonSafetyOperations.readSafetySession(
                using: backend,
                timeout: policy.probeTimeout
              )
              guard
                await isProbeAuthorized(
                  candidate: authorizedTarget,
                  expectedProfile: authorizedProfile,
                  expectedSendCredentials: includeCredentials,
                  currentEndpoint: currentEndpoint,
                  isCurrent: isCurrent,
                  currentProfile: currentProfile
                )
              else {
                return nil
              }
              let stats = try await backend.getSessionStats(timeout: policy.probeTimeout)
              guard
                await isProbeAuthorized(
                  candidate: authorizedTarget,
                  expectedProfile: authorizedProfile,
                  expectedSendCredentials: includeCredentials,
                  currentEndpoint: currentEndpoint,
                  isCurrent: isCurrent,
                  currentProfile: currentProfile
                )
              else {
                return nil
              }
              let torrents = try await backend.getTorrents()
              return (session, stats, torrents)
            }
          }
        guard let (session, stats, torrents) = result,
          await isProbeAuthorized(
            candidate: authorizedTarget,
            expectedProfile: authorizedProfile,
            expectedSendCredentials: includeCredentials,
            currentEndpoint: currentEndpoint,
            isCurrent: isCurrent,
            currentProfile: currentProfile
          )
        else {
          return .cancelled
        }
        let identity = ServerIdentitySnapshot.capture(
          engine: profile.engine,
          session: session,
          stats: stats,
          torrents: torrents
        )
        let match = ServerIdentityVerifier.compare(
          baseline: baselineIdentity,
          candidate: identity
        )

        switch match {
        case .match:
          let safetySummary =
            session.isPTSafe
            ? L10n.string("PT Safe")
            : L10n.format("Unsafe: %@", session.unsafeProtocols.joined(separator: ", "))
          records.append(
            ServerEndpointConnectionRecord(
              endpointID: candidate.endpoint.id,
              displayAddress: candidate.endpoint.displayAddress,
              succeeded: true,
              timestamp: nowProvider(),
              redactedMessage: L10n.format(
                "Connected · %@ · %@",
                session.version.isEmpty ? L10n.string("Unknown") : session.version,
                safetySummary
              ),
              daemonVersion: session.version,
              isPTSafe: session.isPTSafe
            )
          )
          return .switched(
            endpoint: candidate.endpoint,
            session: session,
            stats: stats,
            identity: identity,
            summaries: torrents.map(FleetTorrentSummary.init(torrent:)),
            records: records
          )

        case .uncertain(let reason):
          let overlapCount =
            baselineIdentity?.sampleInfoHashes.intersection(identity.sampleInfoHashes).count ?? 0
          records.append(
            ServerEndpointConnectionRecord(
              endpointID: candidate.endpoint.id,
              displayAddress: candidate.endpoint.displayAddress,
              succeeded: false,
              timestamp: nowProvider(),
              redactedMessage: reason,
              daemonVersion: session.version,
              isPTSafe: session.isPTSafe
            )
          )
          let request = ServerEndpointSwitchConfirmationRequest(
            profileID: profile.id,
            fromEndpoint: currentEndpoint,
            candidateEndpoint: candidate.endpoint,
            reason: reason,
            candidateVersion: session.version,
            candidateTorrentCount: identity.torrentCount,
            baselineTorrentCount: baselineIdentity?.torrentCount ?? 0,
            overlappingTorrentCount: overlapCount,
            isPTSafe: session.isPTSafe,
            candidateIdentity: identity
          )
          return .needsConfirmation(request: request, records: records)

        case .mismatch(let reason, let overlapCount):
          records.append(
            ServerEndpointConnectionRecord(
              endpointID: candidate.endpoint.id,
              displayAddress: candidate.endpoint.displayAddress,
              succeeded: false,
              timestamp: nowProvider(),
              redactedMessage: reason,
              daemonVersion: session.version,
              isPTSafe: session.isPTSafe
            )
          )
          let request = ServerEndpointSwitchConfirmationRequest(
            profileID: profile.id,
            fromEndpoint: currentEndpoint,
            candidateEndpoint: candidate.endpoint,
            reason: reason,
            candidateVersion: session.version,
            candidateTorrentCount: identity.torrentCount,
            baselineTorrentCount: baselineIdentity?.torrentCount ?? 0,
            overlappingTorrentCount: overlapCount,
            isPTSafe: session.isPTSafe,
            candidateIdentity: identity
          )
          return .needsConfirmation(request: request, records: records)
        }
      } catch {
        guard
          await isProbeAuthorized(
            candidate: authorizedTarget,
            expectedProfile: authorizedProfile,
            expectedSendCredentials: includeCredentials,
            currentEndpoint: currentEndpoint,
            isCurrent: isCurrent,
            currentProfile: currentProfile
          )
        else {
          return .cancelled
        }
        let classification = EndpointFailureClassification.classify(
          error: error,
          observedURLErrorCode: errorBox.lastURLErrorCode
        )
        if classification == .cancelled {
          return .cancelled
        }
        let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let redacted = ServerConnectionErrorClassifier.redact(
          rawMessage,
          secrets: [probeProfile.password]
        )
        records.append(
          ServerEndpointConnectionRecord(
            endpointID: candidate.endpoint.id,
            displayAddress: candidate.endpoint.displayAddress,
            succeeded: false,
            timestamp: nowProvider(),
            redactedMessage: redacted,
            failureKind: classification
          )
        )
        if !classification.allowsFailover {
          return .stopped(
            classification: classification,
            endpoint: candidate.endpoint,
            redactedMessage: redacted,
            records: records
          )
        }
      }
    }

    return .exhausted(records: records)
  }

  /// Performs a single read-only probe against `endpoint` without mutating profile state.
  public static func probeEndpoint(
    _ endpoint: ServerEndpoint,
    for profile: ServerProfile,
    includeStoredCredentials: Bool? = nil,
    timeout: TimeInterval = 8.0,
    nowProvider: @Sendable () -> Date = Date.init,
    backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  ) async -> (
    record: ServerEndpointConnectionRecord,
    session: SessionConfig?,
    stats: SessionStats?,
    identity: ServerIdentitySnapshot?
  ) {
    let sendCredentials =
      includeStoredCredentials ?? shouldSendStoredCredentials(for: profile, to: endpoint)
    let probeProfile = profile.profile(
      using: endpoint,
      includeStoredCredentials: sendCredentials
    )
    let backend = backendFactory(probeProfile)
    let errorBox = NetworkErrorObservation.Box()

    do {
      let session = try await NetworkErrorObservation.$current.withValue(errorBox) {
        try await DaemonSafetyOperations.readSafetySession(using: backend, timeout: timeout)
      }
      let stats = try await backend.getSessionStats(timeout: timeout)
      let torrents = try await backend.getTorrents()
      let identity = ServerIdentitySnapshot.capture(
        engine: profile.engine,
        session: session,
        stats: stats,
        torrents: torrents
      )
      let safetySummary =
        session.isPTSafe
        ? L10n.string("PT Safe")
        : L10n.format("Unsafe: %@", session.unsafeProtocols.joined(separator: ", "))
      let version = session.version.isEmpty ? L10n.string("Unknown") : session.version
      let record = ServerEndpointConnectionRecord(
        endpointID: endpoint.id,
        displayAddress: endpoint.displayAddress,
        succeeded: true,
        timestamp: nowProvider(),
        redactedMessage: L10n.format("Connected · %@ · %@", version, safetySummary),
        daemonVersion: session.version,
        isPTSafe: session.isPTSafe
      )
      return (record, session, stats, identity)
    } catch {
      let classification = EndpointFailureClassification.classify(
        error: error,
        observedURLErrorCode: errorBox.lastURLErrorCode
      )
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let redacted = ServerConnectionErrorClassifier.redact(
        rawMessage,
        secrets: [probeProfile.password]
      )
      let record = ServerEndpointConnectionRecord(
        endpointID: endpoint.id,
        displayAddress: endpoint.displayAddress,
        succeeded: false,
        timestamp: nowProvider(),
        redactedMessage: redacted,
        failureKind: classification
      )
      return (record, nil, nil, nil)
    }
  }
}
