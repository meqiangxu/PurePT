import Foundation
import PurePTCore

/// Local transport wrapper invoking an injectable model inside the guardrail.
private final class AskPurePTLocalTransportBridge: AskPurePTModelTransport, @unchecked Sendable {
  private let model: (any AskPurePTLocalModelProtocol)?
  private let locale: String
  private let lock = NSLock()
  private var observedInput: AskPurePTModelInput?
  private var explanationDidFail = false

  init(model: (any AskPurePTLocalModelProtocol)?, locale: String) {
    self.model = model
    self.locale = locale
  }

  func send(
    input: AskPurePTModelInput,
    destination: AskPurePTDestination
  ) async throws -> AskPurePTModelResponse {
    lock.withLock { observedInput = input }
    guard let model else {
      return AskPurePTModelResponse(rawText: "")
    }
    do {
      let text = try await model.explain(input: input, locale: locale)
      return AskPurePTModelResponse(rawText: text)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      lock.withLock { explanationDidFail = true }
      return AskPurePTModelResponse(rawText: "")
    }
  }

  func capturedInput() -> AskPurePTModelInput? {
    lock.withLock { observedInput }
  }

  func didExplainFail() -> Bool {
    lock.withLock { explanationDidFail }
  }
}

/// Manages local Ask PurePT questions, follow-ups, scope changes, and fallbacks.
public actor AskPurePTLocalSession {
  private let dispatcher: AskPurePTGuardedDispatcher
  private let model: any AskPurePTLocalModelProtocol
  private let nowProvider: @Sendable () -> Date

  private var currentScope: AskPurePTConversationScope
  private var followUpContext: AskPurePTFollowUpContext?
  private var lastResponse: AskPurePTSessionResponse?
  private var isLocalModelEnabled: Bool
  private var generation: UInt64 = 0

  /// Creates a local Ask PurePT session bound to an explicit starting scope.
  public init(
    dispatcher: AskPurePTGuardedDispatcher,
    initialScope: AskPurePTConversationScope,
    model: any AskPurePTLocalModelProtocol = AppleFoundationModelsAdapterFactory.makeDefault(),
    isLocalModelEnabled: Bool = true,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.dispatcher = dispatcher
    self.currentScope = initialScope
    self.model = model
    self.isLocalModelEnabled = isLocalModelEnabled
    self.nowProvider = nowProvider
  }

  /// Returns the explicit conversational scope active for this session.
  public func activeScope() -> AskPurePTConversationScope {
    currentScope
  }

  /// Returns the most recent response for the current scope, if any.
  public func currentResponse() -> AskPurePTSessionResponse? {
    lastResponse
  }

  /// Returns the retained follow-up context for the current scope, if any.
  public func currentFollowUpContext() -> AskPurePTFollowUpContext? {
    followUpContext
  }

  /// Enables or disables local model execution while keeping structured fallback active.
  public func setLocalModelEnabled(_ enabled: Bool) {
    isLocalModelEnabled = enabled
  }

  /// Changes conversational scope and discards all prior results and follow-up state.
  public func changeScope(_ newScope: AskPurePTConversationScope) {
    generation &+= 1
    currentScope = newScope
    followUpContext = nil
    lastResponse = nil
  }

  /// Ends the session and discards all prior results and follow-up context.
  public func endSession() {
    generation &+= 1
    followUpContext = nil
    lastResponse = nil
  }

  /// Asks a local question or follow-up with strict scope checks and graceful fallback.
  public func ask(
    _ question: String,
    locale: String = "en"
  ) async -> AskPurePTSessionResponse {
    let requestGeneration = generation
    let requestScope = currentScope
    let priorContext = followUpContext
    let filters = AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
      scope: requestScope.serverScope,
      locale: locale
    )

    if Task.isCancelled {
      return makeCancelledResponse(scope: requestScope, filters: filters)
    }

    let safeQuestion: String
    do {
      safeQuestion = try AskPurePTTextSanitizer.sanitizeUserPrompt(question)
    } catch {
      return AskPurePTSessionResponse(
        source: .fallbackStructured(reason: .unsupportedRequest),
        scope: requestScope,
        unsupportedReason: AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription),
        fallbackFilters: filters
      )
    }

    let activeModel = model
    let modelAvailability = activeModel.availability
    let shouldUseModel = isLocalModelEnabled && modelAvailability.isAvailable

    if !shouldUseModel {
      let reason: AskPurePTFallbackReason
      if !isLocalModelEnabled {
        reason = .modelDisabled
      } else if case .unavailable(let unavailableReason) = modelAvailability {
        reason = .modelUnavailable(unavailableReason)
      } else {
        reason = .modelUnavailable(.modelNotReady)
      }
      return await runFallbackPlan(
        question: safeQuestion,
        priorContext: priorContext,
        scope: requestScope,
        requestGeneration: requestGeneration,
        fallbackReason: reason,
        filters: filters,
        locale: locale
      )
    }

    let plan: AskPurePTLocalToolPlan
    do {
      plan = try await activeModel.planToolCall(
        question: safeQuestion,
        previousContext: priorContext,
        scope: requestScope,
        locale: locale
      )
    } catch is CancellationError {
      return makeCancelledResponse(scope: requestScope, filters: filters)
    } catch {
      if isStale(requestGeneration) || Task.isCancelled {
        return makeCancelledResponse(scope: requestScope, filters: filters)
      }
      return await runFallbackPlan(
        question: safeQuestion,
        priorContext: priorContext,
        scope: requestScope,
        requestGeneration: requestGeneration,
        fallbackReason: .modelFailed,
        filters: filters,
        locale: locale
      )
    }

    if isStale(requestGeneration) || Task.isCancelled {
      return makeCancelledResponse(scope: requestScope, filters: filters)
    }

    if !isLocalModelEnabled {
      return await runFallbackPlan(
        question: safeQuestion,
        priorContext: priorContext,
        scope: requestScope,
        requestGeneration: requestGeneration,
        fallbackReason: .modelDisabled,
        filters: filters,
        locale: locale
      )
    }

    return await executePlan(
      plan,
      question: safeQuestion,
      priorContext: priorContext,
      scope: requestScope,
      requestGeneration: requestGeneration,
      model: activeModel,
      filters: filters,
      locale: locale
    )
  }

  /// Directly executes an ordinary structured filter without calling any model.
  public func applyFallbackFilter(
    _ filter: AskPurePTFallbackFilter,
    locale: String = "en"
  ) async -> AskPurePTSessionResponse {
    let requestGeneration = generation
    let requestScope = currentScope
    let filters = AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
      scope: requestScope.serverScope,
      locale: locale
    )
    if Task.isCancelled {
      return makeCancelledResponse(scope: requestScope, filters: filters)
    }
    let scopedRequest = AskPurePTQueryRequest(
      operation: filter.request.operation,
      scope: requestScope.serverScope,
      limit: filter.request.limit,
      filter: filter.request.filter,
      locale: filter.request.locale,
      reclaimCriteria: filter.request.reclaimCriteria,
      reclaimSortBy: filter.request.reclaimSortBy,
      reclaimAscending: filter.request.reclaimAscending,
      extraParameters: filter.request.extraParameters
    )
    return await executeReadOnlyRequest(
      scopedRequest,
      question: filter.title,
      priorContext: nil,
      scope: requestScope,
      requestGeneration: requestGeneration,
      model: nil,
      source: .fallbackStructured(reason: .manualFilter),
      filters: filters,
      locale: locale
    )
  }

  // MARK: - Private Helpers

  private func isStale(_ requestGeneration: UInt64) -> Bool {
    generation != requestGeneration
  }

  private func runFallbackPlan(
    question: String,
    priorContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    requestGeneration: UInt64,
    fallbackReason: AskPurePTFallbackReason,
    filters: [AskPurePTFallbackFilter],
    locale: String
  ) async -> AskPurePTSessionResponse {
    let plan = AskPurePTLocalFallbackPlanner.plan(
      question: question,
      previousContext: priorContext,
      scope: scope,
      locale: locale
    )
    switch plan {
    case .clarify(let prompt, let options):
      let response = AskPurePTSessionResponse(
        source: .fallbackStructured(reason: fallbackReason),
        scope: scope,
        clarificationPrompt: prompt,
        clarificationOptions: options,
        fallbackFilters: filters
      )
      if !isStale(requestGeneration) {
        lastResponse = response
      }
      return response

    case .unsupported(let reason):
      let response = AskPurePTSessionResponse(
        source: .fallbackStructured(reason: .unsupportedRequest),
        scope: scope,
        unsupportedReason: reason,
        fallbackFilters: filters
      )
      if !isStale(requestGeneration) {
        lastResponse = response
      }
      return response

    case .execute(let request):
      return await executeReadOnlyRequest(
        request,
        question: question,
        priorContext: priorContext,
        scope: scope,
        requestGeneration: requestGeneration,
        model: nil,
        source: .fallbackStructured(reason: fallbackReason),
        filters: filters,
        locale: locale
      )
    }
  }

  private func executePlan(
    _ plan: AskPurePTLocalToolPlan,
    question: String,
    priorContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    requestGeneration: UInt64,
    model: any AskPurePTLocalModelProtocol,
    filters: [AskPurePTFallbackFilter],
    locale: String
  ) async -> AskPurePTSessionResponse {
    switch plan {
    case .clarify(let prompt, let options):
      let response = AskPurePTSessionResponse(
        source: .localModel(modelName: model.modelName),
        scope: scope,
        clarificationPrompt: AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(prompt),
        clarificationOptions: options.map {
          AskPurePTTextSanitizer.sanitizeUntrustedModelOutput($0)
        },
        fallbackFilters: filters
      )
      if !isStale(requestGeneration) {
        lastResponse = response
      }
      return response

    case .unsupported(let reason):
      let response = AskPurePTSessionResponse(
        source: .fallbackStructured(reason: .unsupportedRequest),
        scope: scope,
        unsupportedReason: AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(reason),
        fallbackFilters: filters
      )
      if !isStale(requestGeneration) {
        lastResponse = response
      }
      return response

    case .execute(let request):
      let scopedRequest = AskPurePTQueryRequest(
        operation: request.operation,
        scope: scope.serverScope,
        limit: request.limit,
        filter: request.filter,
        locale: request.locale,
        reclaimCriteria: request.reclaimCriteria,
        reclaimSortBy: request.reclaimSortBy,
        reclaimAscending: request.reclaimAscending,
        extraParameters: request.extraParameters
      )
      return await executeReadOnlyRequest(
        scopedRequest,
        question: question,
        priorContext: priorContext,
        scope: scope,
        requestGeneration: requestGeneration,
        model: model,
        source: .localModel(modelName: model.modelName),
        filters: filters,
        locale: locale
      )
    }
  }

  private func executeReadOnlyRequest(
    _ request: AskPurePTQueryRequest,
    question: String,
    priorContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    requestGeneration: UInt64,
    model: (any AskPurePTLocalModelProtocol)?,
    source: AskPurePTResponseSource,
    filters: [AskPurePTFallbackFilter],
    locale: String
  ) async -> AskPurePTSessionResponse {
    do {
      let effectiveRequest = try Self.enforceConversationScope(request, scope: scope)
      let queryType = try dispatcher.validateRequest(effectiveRequest)
      let followUps: [String]
      if let priorContext, priorContext.scope.matches(scope) {
        followUps = [priorContext.previousQuestion]
      } else {
        followUps = []
      }
      let bridge = AskPurePTLocalTransportBridge(model: model, locale: locale)
      let destination: AskPurePTDestination = .local(
        modelName: model?.modelName ?? "structured-fallback"
      )
      let verified = try await dispatcher.execute(
        request: effectiveRequest,
        question: question,
        followUps: followUps,
        destination: destination,
        transport: bridge
      )
      if isStale(requestGeneration) || Task.isCancelled {
        return makeCancelledResponse(scope: scope, filters: filters)
      }

      let observedAt = bridge.capturedInput()?.observedAt ?? nowProvider()
      let facts = Self.buildAuthoritativeFacts(
        observedAt: observedAt,
        verified: verified,
        locale: locale
      )

      let finalSource: AskPurePTResponseSource
      let explanation: String?
      if bridge.didExplainFail() {
        finalSource = .fallbackStructured(reason: .modelFailed)
        explanation = nil
      } else if model != nil {
        finalSource = source
        explanation = verified.untrustedNarrative.isEmpty ? nil : verified.untrustedNarrative
      } else {
        finalSource = source
        explanation = nil
      }

      let response = AskPurePTSessionResponse(
        source: finalSource,
        scope: scope,
        observedAt: observedAt,
        availability: verified.availability,
        coverage: verified.coverage,
        matchedCount: verified.matchedCount,
        returnedCount: verified.returnedCount,
        truncated: verified.truncated,
        authoritativeFacts: facts,
        authoritativeResult: verified,
        generatedExplanation: explanation,
        fallbackFilters: filters,
        reviewLinks: verified.reviewLinks,
        isExternalProviderUsed: false
      )
      followUpContext = AskPurePTFollowUpContext(
        scope: scope,
        previousRequest: request,
        previousQueryType: queryType,
        previousObservedAt: observedAt,
        previousQuestion: question
      )
      lastResponse = response
      return response
    } catch is CancellationError {
      return makeCancelledResponse(scope: scope, filters: filters)
    } catch AskPurePTGuardError.cancelled {
      return makeCancelledResponse(scope: scope, filters: filters)
    } catch {
      if isStale(requestGeneration) || Task.isCancelled {
        return makeCancelledResponse(scope: scope, filters: filters)
      }
      let safeReason = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
      let response = AskPurePTSessionResponse(
        source: .fallbackStructured(reason: .unsupportedRequest),
        scope: scope,
        observedAt: nowProvider(),
        unsupportedReason: safeReason,
        fallbackFilters: filters
      )
      lastResponse = response
      return response
    }
  }

  private static func enforceConversationScope(
    _ request: AskPurePTQueryRequest,
    scope: AskPurePTConversationScope
  ) throws -> AskPurePTQueryRequest {
    guard !scope.authorizedServerIDs.isEmpty else {
      throw AskPurePTGuardError.emptyAuthorizedScope
    }
    let narrowedScope: AskPurePTServerScope
    switch request.scope {
    case .allAuthorized:
      let sortedIDs = scope.authorizedServerIDs.sorted { $0.uuidString < $1.uuidString }
      narrowedScope = .servers(sortedIDs)
    case .active:
      narrowedScope = .active
    case .server(let serverID):
      guard scope.authorizedServerIDs.contains(serverID) else {
        throw AskPurePTGuardError.unauthorizedServer(serverID)
      }
      narrowedScope = .server(serverID)
    case .servers(let serverIDs):
      for serverID in serverIDs where !scope.authorizedServerIDs.contains(serverID) {
        throw AskPurePTGuardError.unauthorizedServer(serverID)
      }
      narrowedScope = .servers(serverIDs)
    }
    return AskPurePTQueryRequest(
      operation: request.operation,
      scope: narrowedScope,
      limit: request.limit,
      filter: request.filter,
      locale: request.locale,
      reclaimCriteria: request.reclaimCriteria,
      reclaimSortBy: request.reclaimSortBy,
      reclaimAscending: request.reclaimAscending,
      extraParameters: request.extraParameters
    )
  }

  private func makeCancelledResponse(
    scope: AskPurePTConversationScope,
    filters: [AskPurePTFallbackFilter]
  ) -> AskPurePTSessionResponse {
    AskPurePTSessionResponse(
      source: .fallbackStructured(reason: .cancelled),
      scope: scope,
      fallbackFilters: filters
    )
  }

  private static func buildAuthoritativeFacts(
    observedAt: Date,
    verified: AskPurePTVerifiedAnswer,
    locale: String
  ) -> [AskPurePTFactItem] {
    let isChinese = locale.lowercased().hasPrefix("zh")
    let formatter = ISO8601DateFormatter()
    var facts: [AskPurePTFactItem] = [
      AskPurePTFactItem(
        key: "availability",
        label: isChinese ? "数据状态" : "Availability",
        value: verified.availability.rawValue
      ),
      AskPurePTFactItem(
        key: "coverage",
        label: isChinese ? "覆盖范围" : "Coverage",
        value: verified.coverage.rawValue
      ),
      AskPurePTFactItem(
        key: "observed_at",
        label: isChinese ? "观测时间" : "Observed at",
        value: formatter.string(from: observedAt)
      ),
      AskPurePTFactItem(
        key: "matched_count",
        label: isChinese ? "匹配数量" : "Matched count",
        value: "\(verified.matchedCount)"
      ),
      AskPurePTFactItem(
        key: "returned_count",
        label: isChinese ? "返回数量" : "Returned count",
        value: "\(verified.returnedCount)"
      ),
    ]
    if verified.truncated {
      facts.append(
        AskPurePTFactItem(
          key: "truncated",
          label: isChinese ? "是否截断" : "Truncated",
          value: isChinese ? "是" : "true"
        )
      )
    }
    if let protectedCount = verified.protectedHitAndRunCount {
      facts.append(
        AskPurePTFactItem(
          key: "protected_hnr_count",
          label: isChinese ? "H&R 受保护数量" : "Protected H&R count",
          value: "\(protectedCount)"
        )
      )
    }
    if let reclaimCount = verified.eligibleReclaimCount {
      facts.append(
        AskPurePTFactItem(
          key: "eligible_reclaim_count",
          label: isChinese ? "可回收候选数" : "Eligible reclaim count",
          value: "\(reclaimCount)"
        )
      )
    }
    return facts
  }
}
