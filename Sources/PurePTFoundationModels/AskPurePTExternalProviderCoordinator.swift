import Foundation
import PurePTCore

/// Snapshot of a minimized external share awaiting explicit user approval.
public struct AskPurePTPendingExternalShare: Equatable, Sendable {
  /// Redacted destination preview presented to the user before transmission.
  public let preview: AskPurePTExternalSharePreview
  /// Conversation scope bound when the query was executed locally.
  public let scope: AskPurePTConversationScope
  /// Exact provider configuration snapshot bound to this preview.
  public let configurationSnapshot: AskPurePTExternalProviderConfiguration
  /// Sanitized read-only model input matching `preview.payloadDigestSHA256`.
  public let modelInput: AskPurePTModelInput
  /// App-controlled review-only navigation links resolved locally.
  public let reviewLinks: [AskPurePTReviewLink]
  /// App-controlled protected H&R count from local evaluation, when available.
  public let protectedHitAndRunCount: Int?
  /// App-controlled eligible reclaim candidate count from local evaluation, when available.
  public let eligibleReclaimCount: Int?
  /// Native verified fallback facts available if sharing is declined or fails.
  public let nativeFallbackResponse: AskPurePTSessionResponse

  /// Creates a pending external share snapshot.
  public init(
    preview: AskPurePTExternalSharePreview,
    scope: AskPurePTConversationScope,
    configurationSnapshot: AskPurePTExternalProviderConfiguration,
    modelInput: AskPurePTModelInput,
    reviewLinks: [AskPurePTReviewLink],
    protectedHitAndRunCount: Int?,
    eligibleReclaimCount: Int?,
    nativeFallbackResponse: AskPurePTSessionResponse
  ) {
    self.preview = preview
    self.scope = scope
    self.configurationSnapshot = configurationSnapshot
    self.modelInput = modelInput
    self.reviewLinks = reviewLinks
    self.protectedHitAndRunCount = protectedHitAndRunCount
    self.eligibleReclaimCount = eligibleReclaimCount
    self.nativeFallbackResponse = nativeFallbackResponse
  }
}

/// Outcome of an explicitly initiated external sharing attempt with native fallback.
public enum AskPurePTExternalSendOutcome: Equatable, Sendable {
  /// Provider replied after explicit approval; response includes native facts plus narrative.
  case succeeded(AskPurePTSessionResponse)
  /// User declined sharing; native verified results are returned with zero network calls.
  case declined(nativeResponse: AskPurePTSessionResponse)
  /// Provider call failed; typed redacted error and native verified results are returned.
  case failed(error: AskPurePTExternalProviderError, nativeResponse: AskPurePTSessionResponse)

  /// Native or combined session response guaranteed to contain verified local facts.
  public var sessionResponse: AskPurePTSessionResponse {
    switch self {
    case .succeeded(let response):
      return response
    case .declined(let nativeResponse):
      return nativeResponse
    case .failed(_, let nativeResponse):
      return nativeResponse
    }
  }
}

/// Coordinates opt-in external provider previews, approvals, failures, and disconnects.
public actor AskPurePTExternalProviderCoordinator {
  private let dispatcher: AskPurePTGuardedDispatcher
  private let credentialStore: AskPurePTExternalProviderCredentialStore
  private let configStore: AskPurePTExternalProviderConfigStore
  private let httpTransport: any AskPurePTExternalHTTPTransport
  private let nowProvider: @Sendable () -> Date

  /// Creates a coordinator backed by the guarded dispatcher and Keychain secret store.
  public init(
    dispatcher: AskPurePTGuardedDispatcher,
    credentialStore: AskPurePTExternalProviderCredentialStore =
      AskPurePTExternalProviderCredentialStore(),
    configStore: AskPurePTExternalProviderConfigStore = AskPurePTExternalProviderConfigStore(),
    httpTransport: any AskPurePTExternalHTTPTransport = URLSessionExternalHTTPTransport(),
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.dispatcher = dispatcher
    self.credentialStore = credentialStore
    self.configStore = configStore
    self.httpTransport = httpTransport
    self.nowProvider = nowProvider
  }

  /// Prepares a minimized, redacted share preview without contacting any external provider.
  public func prepareExternalShare(
    request: AskPurePTQueryRequest,
    question: String,
    followUps: [String] = [],
    scope: AskPurePTConversationScope,
    configuration: AskPurePTExternalProviderConfiguration,
    locale: String = "en"
  ) async throws -> AskPurePTPendingExternalShare {
    try Task.checkCancellation()
    guard configuration.isEnabled else {
      throw AskPurePTExternalProviderError.providerDisabled
    }
    let destination = try configuration.destination()
    _ = try configuration.validatedModelName()

    let effectiveScope = try enforceConversationScope(
      scope.serverScope,
      authorizedServerIDs: scope.authorizedServerIDs
    )
    let scopedRequest = AskPurePTQueryRequest(
      operation: request.operation,
      scope: effectiveScope,
      limit: request.limit,
      filter: request.filter,
      locale: request.locale,
      reclaimCriteria: request.reclaimCriteria,
      reclaimSortBy: request.reclaimSortBy,
      reclaimAscending: request.reclaimAscending,
      extraParameters: request.extraParameters
    )
    _ = try dispatcher.validateRequest(scopedRequest)

    let prepared = try await dispatcher.prepareModelInput(
      request: scopedRequest,
      question: question,
      followUps: followUps
    )

    let knownSecrets = try credentialStore.loadAllAPIKeys()
    let scrubbedInput = AskPurePTExternalProviderAdapter.sanitizeEnvelope(
      prepared.input,
      knownSecrets: knownSecrets
    )

    let preview = try dispatcher.makeExternalSharePreview(
      input: scrubbedInput,
      destination: destination
    )
    let nativeResponse = Self.makeNativeResponse(
      input: scrubbedInput,
      scope: scope,
      reviewLinks: prepared.reviewLinks,
      protectedHitAndRunCount: prepared.protectedHitAndRunCount,
      eligibleReclaimCount: prepared.eligibleReclaimCount,
      reason: .manualFilter,
      locale: locale
    )
    return AskPurePTPendingExternalShare(
      preview: preview,
      scope: scope,
      configurationSnapshot: configuration,
      modelInput: scrubbedInput,
      reviewLinks: prepared.reviewLinks,
      protectedHitAndRunCount: prepared.protectedHitAndRunCount,
      eligibleReclaimCount: prepared.eligibleReclaimCount,
      nativeFallbackResponse: nativeResponse
    )
  }

  /// Sends a previously previewed payload only after explicit approval and target revalidation.
  public func approveAndSend(
    pending: AskPurePTPendingExternalShare,
    currentConfiguration: AskPurePTExternalProviderConfiguration,
    locale: String = "en"
  ) async -> AskPurePTExternalSendOutcome {
    if Task.isCancelled {
      return .failed(
        error: .cancelled,
        nativeResponse: Self.makeNativeResponse(
          input: pending.modelInput,
          scope: pending.scope,
          reviewLinks: pending.reviewLinks,
          protectedHitAndRunCount: pending.protectedHitAndRunCount,
          eligibleReclaimCount: pending.eligibleReclaimCount,
          reason: .cancelled,
          locale: locale
        )
      )
    }

    guard currentConfiguration.isEnabled else {
      return .failed(
        error: .providerDisabled,
        nativeResponse: pending.nativeFallbackResponse
      )
    }

    guard currentConfiguration.matchesTarget(of: pending.configurationSnapshot) else {
      return .failed(
        error: .configurationMismatch,
        nativeResponse: pending.nativeFallbackResponse
      )
    }

    let destination: AskPurePTDestination
    do {
      destination = try currentConfiguration.destination()
    } catch let error as AskPurePTExternalProviderError {
      return .failed(error: error, nativeResponse: pending.nativeFallbackResponse)
    } catch {
      return .failed(
        error: .invalidEndpoint(
          reason: AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
        ),
        nativeResponse: pending.nativeFallbackResponse
      )
    }

    guard destination == pending.preview.destination else {
      return .failed(
        error: .configurationMismatch,
        nativeResponse: pending.nativeFallbackResponse
      )
    }

    let approval = AskPurePTExternalShareApproval(
      preview: pending.preview,
      approvedAt: nowProvider()
    )
    let adapter = AskPurePTExternalProviderAdapter(
      configuration: currentConfiguration,
      credentialStore: credentialStore,
      transport: httpTransport
    )

    let errorBox = ExternalErrorCaptureBox()
    let capturingTransport = CapturingExternalTransport(
      inner: adapter,
      errorBox: errorBox
    )

    do {
      let verified = try await dispatcher.executeApproved(
        input: pending.modelInput,
        reviewLinks: pending.reviewLinks,
        protectedHitAndRunCount: pending.protectedHitAndRunCount,
        eligibleReclaimCount: pending.eligibleReclaimCount,
        destination: destination,
        externalApproval: approval,
        transport: capturingTransport
      )
      let facts = Self.buildFacts(
        queryType: verified.queryType,
        observedAt: pending.modelInput.observedAt,
        availability: verified.availability,
        coverage: verified.coverage,
        matchedCount: verified.matchedCount,
        returnedCount: verified.returnedCount,
        truncated: verified.truncated,
        protectedHitAndRunCount: verified.protectedHitAndRunCount,
        eligibleReclaimCount: verified.eligibleReclaimCount,
        liveStatuses: verified.liveStatuses,
        failedServerCount: verified.failedServerCount,
        locale: locale
      )
      let response = AskPurePTSessionResponse(
        source: .externalProvider(
          providerID: currentConfiguration.kind.rawValue,
          modelName: currentConfiguration.modelName
        ),
        scope: pending.scope,
        observedAt: pending.modelInput.observedAt,
        availability: verified.availability,
        coverage: verified.coverage,
        matchedCount: verified.matchedCount,
        returnedCount: verified.returnedCount,
        truncated: verified.truncated,
        authoritativeFacts: facts,
        authoritativeResult: verified,
        generatedExplanation: verified.untrustedNarrative.isEmpty
          ? nil : verified.untrustedNarrative,
        fallbackFilters: AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
          scope: pending.scope.serverScope,
          locale: locale
        ),
        reviewLinks: verified.reviewLinks,
        isExternalProviderUsed: true
      )
      return .succeeded(response)
    } catch let error as AskPurePTExternalProviderError {
      let native =
        error == .cancelled
        ? Self.makeNativeResponse(
          input: pending.modelInput,
          scope: pending.scope,
          reviewLinks: pending.reviewLinks,
          protectedHitAndRunCount: pending.protectedHitAndRunCount,
          eligibleReclaimCount: pending.eligibleReclaimCount,
          reason: .cancelled,
          locale: locale
        )
        : pending.nativeFallbackResponse
      return .failed(error: error, nativeResponse: native)
    } catch AskPurePTGuardError.cancelled {
      return .failed(
        error: .cancelled,
        nativeResponse: Self.makeNativeResponse(
          input: pending.modelInput,
          scope: pending.scope,
          reviewLinks: pending.reviewLinks,
          protectedHitAndRunCount: pending.protectedHitAndRunCount,
          eligibleReclaimCount: pending.eligibleReclaimCount,
          reason: .cancelled,
          locale: locale
        )
      )
    } catch AskPurePTGuardError.externalSharingDisabled {
      return .failed(error: .providerDisabled, nativeResponse: pending.nativeFallbackResponse)
    } catch AskPurePTGuardError.externalDestinationMismatch {
      return .failed(error: .configurationMismatch, nativeResponse: pending.nativeFallbackResponse)
    } catch AskPurePTGuardError.externalApprovalExpired {
      return .failed(error: .approvalExpired, nativeResponse: pending.nativeFallbackResponse)
    } catch AskPurePTGuardError.externalApprovalAlreadyUsed {
      return .failed(error: .approvalAlreadyUsed, nativeResponse: pending.nativeFallbackResponse)
    } catch AskPurePTGuardError.externalPayloadMismatch {
      return .failed(error: .payloadMismatch, nativeResponse: pending.nativeFallbackResponse)
    } catch AskPurePTGuardError.accessRevoked, AskPurePTGuardError.emptyAuthorizedScope {
      return .failed(error: .accessRevoked, nativeResponse: pending.nativeFallbackResponse)
    } catch AskPurePTGuardError.externalTransportFailed(let reason) {
      if let captured = errorBox.capturedError {
        let native =
          captured == .cancelled
          ? Self.makeNativeResponse(
            input: pending.modelInput,
            scope: pending.scope,
            reviewLinks: pending.reviewLinks,
            protectedHitAndRunCount: pending.protectedHitAndRunCount,
            eligibleReclaimCount: pending.eligibleReclaimCount,
            reason: .cancelled,
            locale: locale
          )
          : pending.nativeFallbackResponse
        return .failed(error: captured, nativeResponse: native)
      }
      let mapped = Self.classifyExternalError(from: reason)
      let native =
        mapped == .cancelled
        ? Self.makeNativeResponse(
          input: pending.modelInput,
          scope: pending.scope,
          reviewLinks: pending.reviewLinks,
          protectedHitAndRunCount: pending.protectedHitAndRunCount,
          eligibleReclaimCount: pending.eligibleReclaimCount,
          reason: .cancelled,
          locale: locale
        )
        : pending.nativeFallbackResponse
      return .failed(error: mapped, nativeResponse: native)
    } catch {
      let clean = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
      return .failed(
        error: .transportFailure(reason: clean),
        nativeResponse: pending.nativeFallbackResponse
      )
    }
  }

  /// Declines a pending external share and returns native verified results with zero network calls.
  public func declineShare(
    pending: AskPurePTPendingExternalShare
  ) -> AskPurePTExternalSendOutcome {
    .declined(nativeResponse: pending.nativeFallbackResponse)
  }

  /// Disables external sharing, deletes all stored provider API keys, and resets config.
  public func disconnect() throws -> AskPurePTExternalProviderConfiguration {
    try configStore.disconnect(credentialStore: credentialStore)
  }

  /// Runs a user-initiated synthetic connection test without sharing any user data.
  public func testConnection(
    configuration: AskPurePTExternalProviderConfiguration
  ) async throws -> AskPurePTExternalConnectionTestResult {
    try await AskPurePTExternalProviderAdapter.testConnection(
      configuration: configuration,
      credentialStore: credentialStore,
      transport: httpTransport,
      clock: nowProvider
    )
  }

  // MARK: - Private Helpers

  private func enforceConversationScope(
    _ serverScope: AskPurePTServerScope,
    authorizedServerIDs: Set<UUID>
  ) throws -> AskPurePTServerScope {
    guard !authorizedServerIDs.isEmpty else {
      throw AskPurePTGuardError.emptyAuthorizedScope
    }
    switch serverScope {
    case .allAuthorized:
      let sortedIDs = authorizedServerIDs.sorted { $0.uuidString < $1.uuidString }
      return .servers(sortedIDs)
    case .active:
      if let selectedID = try dispatcher.selectedProfileID(),
        !authorizedServerIDs.contains(selectedID)
      {
        throw AskPurePTGuardError.unauthorizedServer(selectedID)
      }
      return .active
    case .server(let serverID):
      guard authorizedServerIDs.contains(serverID) else {
        throw AskPurePTGuardError.unauthorizedServer(serverID)
      }
      return .server(serverID)
    case .servers(let serverIDs):
      guard !serverIDs.isEmpty else {
        throw AskPurePTGuardError.emptyAuthorizedScope
      }
      for serverID in serverIDs where !authorizedServerIDs.contains(serverID) {
        throw AskPurePTGuardError.unauthorizedServer(serverID)
      }
      return .servers(serverIDs)
    }
  }

  private static func classifyExternalError(from reason: String) -> AskPurePTExternalProviderError {
    let lower = reason.lowercased()
    if lower.contains("401") || lower.contains("403") || lower.contains("api key") {
      return .invalidAPIKey
    }
    if lower.contains("429") || lower.contains("rate-limit") || lower.contains("rate limit") {
      return .rateLimited(retryAfterSeconds: nil)
    }
    if lower.contains("incomplete") || lower.contains("interrupted") {
      return .interruptedReply
    }
    if lower.contains("timed out") {
      return .timedOut
    }
    if lower.contains("cancelled") || lower.contains("canceled") {
      return .cancelled
    }
    if lower.contains("unreachable") || lower.contains("offline") {
      return .endpointUnavailable(statusCode: nil)
    }
    return .transportFailure(reason: reason)
  }

  private static func makeNativeResponse(
    input: AskPurePTModelInput,
    scope: AskPurePTConversationScope,
    reviewLinks: [AskPurePTReviewLink],
    protectedHitAndRunCount: Int?,
    eligibleReclaimCount: Int?,
    reason: AskPurePTFallbackReason,
    locale: String
  ) -> AskPurePTSessionResponse {
    let liveStatuses: [AskPurePTModelLiveStatus]
    if case .liveStatus(let rows) = input.payload {
      liveStatuses = rows
    } else {
      liveStatuses = []
    }
    let facts = buildFacts(
      queryType: input.queryType,
      observedAt: input.observedAt,
      availability: input.availability,
      coverage: input.coverage,
      matchedCount: input.matchedCount,
      returnedCount: input.returnedCount,
      truncated: input.truncated,
      protectedHitAndRunCount: protectedHitAndRunCount,
      eligibleReclaimCount: eligibleReclaimCount,
      liveStatuses: liveStatuses,
      failedServerCount: input.failedServerCount,
      locale: locale
    )
    return AskPurePTSessionResponse(
      source: .fallbackStructured(reason: reason),
      scope: scope,
      observedAt: input.observedAt,
      availability: input.availability,
      coverage: input.coverage,
      matchedCount: input.matchedCount,
      returnedCount: input.returnedCount,
      truncated: input.truncated,
      authoritativeFacts: facts,
      authoritativeResult: nil,
      generatedExplanation: nil,
      fallbackFilters: AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
        scope: scope.serverScope,
        locale: locale
      ),
      reviewLinks: reviewLinks,
      isExternalProviderUsed: false
    )
  }

  private static func buildFacts(
    queryType: AskPurePTQueryType,
    observedAt: Date,
    availability: MobileQueryAvailability,
    coverage: AskPurePTCoverage,
    matchedCount: Int,
    returnedCount: Int,
    truncated: Bool,
    protectedHitAndRunCount: Int?,
    eligibleReclaimCount: Int?,
    liveStatuses: [AskPurePTModelLiveStatus],
    failedServerCount: Int,
    locale: String
  ) -> [AskPurePTFactItem] {
    let isChinese = locale.lowercased().hasPrefix("zh")
    let formatter = ISO8601DateFormatter()
    var facts: [AskPurePTFactItem] = [
      AskPurePTFactItem(
        key: "availability",
        label: isChinese ? "数据状态" : "Availability",
        value: availability.rawValue
      ),
      AskPurePTFactItem(
        key: "coverage",
        label: isChinese ? "覆盖范围" : "Coverage",
        value: coverage.rawValue
      ),
      AskPurePTFactItem(
        key: "observed_at",
        label: isChinese ? "观测时间" : "Observed at",
        value: formatter.string(from: observedAt)
      ),
      AskPurePTFactItem(
        key: "matched_count",
        label: isChinese ? "匹配数量" : "Matched count",
        value: "\(matchedCount)"
      ),
      AskPurePTFactItem(
        key: "returned_count",
        label: isChinese ? "返回数量" : "Returned count",
        value: "\(returnedCount)"
      ),
    ]
    if truncated {
      facts.append(
        AskPurePTFactItem(
          key: "truncated",
          label: isChinese ? "是否截断" : "Truncated",
          value: isChinese ? "是" : "true"
        )
      )
    }
    if let protectedHitAndRunCount {
      facts.append(
        AskPurePTFactItem(
          key: "protected_hnr_count",
          label: isChinese ? "H&R 受保护数量" : "Protected H&R count",
          value: "\(protectedHitAndRunCount)"
        )
      )
    }
    if let eligibleReclaimCount {
      facts.append(
        AskPurePTFactItem(
          key: "eligible_reclaim_count",
          label: isChinese ? "可回收候选数" : "Eligible reclaim count",
          value: "\(eligibleReclaimCount)"
        )
      )
    }
    if queryType == .liveStatus {
      AskPurePTLocalSession.appendLiveStatusFacts(
        availability: availability,
        coverage: coverage,
        matchedCount: matchedCount,
        truncated: truncated,
        liveStatuses: liveStatuses,
        failedServerCount: failedServerCount,
        isChinese: isChinese,
        into: &facts
      )
    }
    return facts
  }
}

private final class ExternalErrorCaptureBox: @unchecked Sendable {
  private let lock = NSLock()
  private var error: AskPurePTExternalProviderError?

  var capturedError: AskPurePTExternalProviderError? {
    lock.withLock { error }
  }

  func record(_ value: AskPurePTExternalProviderError) {
    lock.withLock { error = value }
  }
}

private struct CapturingExternalTransport: AskPurePTModelTransport, Sendable {
  let inner: AskPurePTExternalProviderAdapter
  let errorBox: ExternalErrorCaptureBox

  func send(
    input: AskPurePTModelInput,
    destination: AskPurePTDestination
  ) async throws -> AskPurePTModelResponse {
    do {
      return try await inner.send(input: input, destination: destination)
    } catch let error as AskPurePTExternalProviderError {
      errorBox.record(error)
      throw error
    }
  }
}
