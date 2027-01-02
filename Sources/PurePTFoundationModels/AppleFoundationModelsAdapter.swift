import Foundation
import PurePTCore

#if canImport(FoundationModels)
  import FoundationModels
#endif

/// Fallback local model stub used when Foundation Models cannot run.
public struct AskPurePTUnavailableLocalModel: AskPurePTLocalModelProtocol, Sendable {
  /// Stable name identifying the unavailable runtime stub.
  public let modelName: String
  /// Availability status reporting why the local model cannot run.
  public let availability: AskPurePTLocalModelAvailability

  /// Creates an unavailable local model stub with the given reason.
  public init(reason: AskPurePTLocalModelUnavailableReason) {
    self.modelName = "unavailable"
    self.availability = .unavailable(reason)
  }

  /// Throws because the local model runtime is unavailable.
  public func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan {
    if case .unavailable(let reason) = availability {
      throw AskPurePTGuardError.localModelFailedNoFallback(
        reason: reason.localizedDescription(locale: locale)
      )
    }
    throw AskPurePTGuardError.localModelFailedNoFallback(reason: "Local model is unavailable.")
  }

  /// Throws because the local model runtime is unavailable.
  public func explain(
    input: AskPurePTModelInput,
    locale: String
  ) async throws -> String {
    if case .unavailable(let reason) = availability {
      throw AskPurePTGuardError.localModelFailedNoFallback(
        reason: reason.localizedDescription(locale: locale)
      )
    }
    throw AskPurePTGuardError.localModelFailedNoFallback(reason: "Local model is unavailable.")
  }
}

/// Factory returning the shared on-device Apple Foundation Models adapter.
public enum AppleFoundationModelsAdapterFactory: Sendable {
  /// Returns an on-device adapter when supported or an unavailable stub otherwise.
  public static func makeDefault() -> any AskPurePTLocalModelProtocol {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, iOS 26.0, *) {
        return AppleFoundationModelsAdapter()
      }
      return AskPurePTUnavailableLocalModel(reason: .osVersionUnsupported)
    #else
      return AskPurePTUnavailableLocalModel(reason: .frameworkUnavailable)
    #endif
  }

  /// Checks runtime availability without creating a persistent model session.
  public static func currentAvailability() -> AskPurePTLocalModelAvailability {
    makeDefault().availability
  }
}

#if canImport(FoundationModels)
  @available(macOS 26.0, iOS 26.0, *)
  struct AskPurePTModelPlannedCommand: Decodable, Sendable {
    let action: String
    let operation: String?
    let status: String?
    let hasError: Bool?
    let tracker: String?
    let hitAndRunStatus: String?
    let search: String?
    let limit: Int?
    let prompt: String?
    let options: [String]?
    let reason: String?
  }

  /// On-device Apple Foundation Models adapter restricted to local read-only plans.
  @available(macOS 26.0, iOS 26.0, *)
  public struct AppleFoundationModelsAdapter: AskPurePTLocalModelProtocol, Sendable {
    /// Stable model identifier for on-device Apple Foundation Models.
    public let modelName: String = "apple-foundation-models-local"

    /// Creates an adapter backed strictly by the on-device system language model.
    public init() {}

    /// Evaluates the current runtime availability of the on-device system model.
    public var availability: AskPurePTLocalModelAvailability {
      Self.mapAvailability(SystemLanguageModel.default.availability)
    }

    /// Maps the question and follow-up context into a validated read-only tool plan.
    public func planToolCall(
      question: String,
      previousContext: AskPurePTFollowUpContext?,
      scope: AskPurePTConversationScope,
      locale: String
    ) async throws -> AskPurePTLocalToolPlan {
      try Task.checkCancellation()
      guard case .available = availability else {
        let reason: AskPurePTLocalModelUnavailableReason
        if case .unavailable(let inner) = availability {
          reason = inner
        } else {
          reason = .modelNotReady
        }
        throw AskPurePTGuardError.localModelFailedNoFallback(
          reason: reason.localizedDescription(locale: locale)
        )
      }

      let instructions = Self.plannerInstructions()
      let session = LanguageModelSession(
        model: SystemLanguageModel.default,
        instructions: instructions
      )
      let prompt = Self.buildPlannerPrompt(
        question: question,
        previousContext: previousContext,
        scope: scope,
        locale: locale
      )
      let options = GenerationOptions(temperature: 0.0)
      let response = try await session.respond(to: prompt, options: options)
      try Task.checkCancellation()
      return Self.decodeAndValidatePlan(
        rawText: response.content,
        scope: scope,
        locale: locale
      )
    }

    /// Produces a sanitized untrusted explanation from allowlisted tool output.
    public func explain(
      input: AskPurePTModelInput,
      locale: String
    ) async throws -> String {
      try Task.checkCancellation()
      guard case .available = availability else {
        throw AskPurePTGuardError.localModelFailedNoFallback(
          reason: "Local model is unavailable."
        )
      }

      let instructions = Self.explainerInstructions(locale: locale)
      let session = LanguageModelSession(
        model: SystemLanguageModel.default,
        instructions: instructions
      )
      let payloadJSON = try Self.makeCompactExplainJSON(from: input)
      let prompt = "Locale: \(locale)\nVerified tool data JSON:\n\(payloadJSON)"
      let options = GenerationOptions(temperature: 0.1)
      let response = try await session.respond(to: prompt, options: options)
      try Task.checkCancellation()
      return AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(response.content)
    }

    static func mapAvailability(
      _ systemAvailability: SystemLanguageModel.Availability
    ) -> AskPurePTLocalModelAvailability {
      switch systemAvailability {
      case .available:
        return .available
      case .unavailable(let reason):
        switch reason {
        case .deviceNotEligible:
          return .unavailable(.deviceNotEligible)
        case .appleIntelligenceNotEnabled:
          return .unavailable(.appleIntelligenceNotEnabled)
        case .modelNotReady:
          return .unavailable(.modelNotReady)
        @unknown default:
          return .unavailable(.modelNotReady)
        }
      }
    }

    static func decodeAndValidatePlan(
      rawText: String,
      scope: AskPurePTConversationScope,
      locale: String
    ) -> AskPurePTLocalToolPlan {
      let jsonText = extractJSONObject(from: rawText)
      guard let data = jsonText.data(using: .utf8),
        let decoded = try? JSONDecoder().decode(AskPurePTModelPlannedCommand.self, from: data)
      else {
        return .clarify(
          prompt: locale.lowercased().hasPrefix("zh")
            ? "无法确定您的查询意图，请明确筛选条件。"
            : "Could not determine a unique filter. Please clarify.",
          options: AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
            scope: scope.serverScope,
            locale: locale
          ).prefix(4).map(\.title)
        )
      }

      switch decoded.action.lowercased() {
      case "unsupported":
        let rawReason =
          decoded.reason
          ?? (locale.lowercased().hasPrefix("zh")
            ? "Ask PurePT 仅支持只读查询。"
            : "Ask PurePT supports read-only queries only.")
        return .unsupported(reason: AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(rawReason))

      case "clarify":
        let rawPrompt =
          decoded.prompt
          ?? (locale.lowercased().hasPrefix("zh")
            ? "请明确您要筛选的条件。"
            : "Please clarify which filter you want to apply.")
        let cleanOptions = (decoded.options ?? [])
          .prefix(6)
          .map { AskPurePTTextSanitizer.sanitizeUntrustedModelOutput($0) }
          .filter { !$0.isEmpty }
        return .clarify(
          prompt: AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(rawPrompt),
          options: cleanOptions
        )

      case "execute":
        guard let opName = decoded.operation,
          let queryType = AskPurePTQueryType(rawValue: opName)
        else {
          return .unsupported(
            reason: locale.lowercased().hasPrefix("zh")
              ? "请求的操作不受支持，仅允许只读查询。"
              : "The requested operation is not permitted. Only read-only queries are allowed."
          )
        }
        let requestedLimit = decoded.limit ?? AskPurePTQueryLimits.defaultLimit
        let boundedLimit = min(max(1, requestedLimit), AskPurePTQueryLimits.maxLimit)
        let filter: AskPurePTTaskFilter?
        if queryType == .queryTasks {
          let normalizedStatus: String?
          switch normalizeTaskStatus(decoded.status) {
          case .valid(let status):
            normalizedStatus = status
          case .unrecognized(let raw):
            return .clarify(
              prompt: locale.lowercased().hasPrefix("zh")
                ? "无法识别状态筛选条件“\(raw)”，请明确选择。"
                : "Unrecognized status filter '\(raw)'. Please clarify.",
              options: AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
                scope: scope.serverScope,
                locale: locale
              ).prefix(4).map(\.title)
            )
          }
          let normalizedHNR: String?
          switch normalizeHitAndRunStatus(decoded.hitAndRunStatus) {
          case .valid(let hnr):
            normalizedHNR = hnr
          case .unrecognized(let raw):
            return .clarify(
              prompt: locale.lowercased().hasPrefix("zh")
                ? "无法识别 H&R 筛选条件“\(raw)”，请明确选择。"
                : "Unrecognized H&R status filter '\(raw)'. Please clarify.",
              options: ["protected", "pending_completion", "satisfied", "not_applicable"]
            )
          }
          filter = AskPurePTTaskFilter(
            tracker: decoded.tracker,
            status: normalizedStatus,
            hasError: decoded.hasError,
            hitAndRunStatus: normalizedHNR,
            search: decoded.search,
            limit: boundedLimit
          )
        } else {
          filter = nil
        }
        let diagLocale: String? =
          queryType == .groupedDiagnostics
          ? (locale.lowercased().hasPrefix("zh") ? "zh-Hans" : "en")
          : nil
        return .execute(
          AskPurePTQueryRequest(
            operation: queryType.rawValue,
            scope: scope.serverScope,
            limit: boundedLimit,
            filter: filter,
            locale: diagLocale
          )
        )

      default:
        return .unsupported(
          reason: locale.lowercased().hasPrefix("zh")
            ? "仅允许执行只读查询。"
            : "Only read-only queries are permitted."
        )
      }
    }

    private static func plannerInstructions() -> String {
      """
      You translate Ask PurePT user questions into a single JSON object.
      Allowed actions: execute, clarify, unsupported.
      Allowed read-only operations: list_servers, live_status, query_tasks, \
      grouped_diagnostics, reclaim_candidates.
      Allowed status values: all, active, downloading, seeding, paused, \
      verifying, error.
      Allowed hitAndRunStatus values: not_applicable, pending_completion, \
      protected, satisfied.
      Never emit delete, pause, add, edit, or external network actions.
      Return ONLY raw JSON with keys: action, operation, status, hasError, \
      tracker, hitAndRunStatus, search, limit, prompt, options, reason.
      """
    }

    private static func explainerInstructions(locale: String) -> String {
      if locale.lowercased().hasPrefix("zh") {
        return """
          请用简洁中文解释已验证的查询结果。不要编造数字、任务名称、哈希或操作。
          """
      }
      return """
        Explain the verified tool data concisely in plain English.
        Do not invent counts, identifiers, task names, or actions.
        """
    }

    static func buildPlannerPrompt(
      question: String,
      previousContext: AskPurePTFollowUpContext?,
      scope: AskPurePTConversationScope,
      locale: String
    ) -> String {
      let safeQuestion = AskPurePTTextSanitizer.redactForExternalModel(question)
      var lines = ["Locale: \(locale)", "Question: \(safeQuestion)"]
      if let previousContext, previousContext.scope.matches(scope) {
        let priorOp = previousContext.previousQueryType.rawValue
        lines.append("Previous operation: \(priorOp)")
        if let filter = previousContext.previousRequest.filter {
          if let status = filter.status {
            lines.append("Previous status filter: \(status)")
          }
          if let hasError = filter.hasError {
            lines.append("Previous hasError filter: \(hasError)")
          }
          if let hnr = filter.hitAndRunStatus {
            lines.append("Previous hitAndRunStatus filter: \(hnr)")
          }
          if let tracker = filter.tracker {
            let safeTracker = AskPurePTTextSanitizer.redactForExternalModel(tracker)
            lines.append("Previous tracker filter: \(safeTracker)")
          }
          if let search = filter.search {
            let safeSearch = AskPurePTTextSanitizer.redactForExternalModel(search)
            lines.append("Previous search filter: \(safeSearch)")
          }
          if let minSize = filter.minSizeBytes {
            lines.append("Previous minSizeBytes filter: \(minSize)")
          }
          if let maxSize = filter.maxSizeBytes {
            lines.append("Previous maxSizeBytes filter: \(maxSize)")
          }
          lines.append("Previous limit: \(filter.limit)")
        }
      }
      return lines.joined(separator: "\n")
    }

    private enum FilterValidationResult: Equatable {
      case valid(String?)
      case unrecognized(String)
    }

    private static func normalizeTaskStatus(_ raw: String?) -> FilterValidationResult {
      guard let raw else { return .valid(nil) }
      let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if normalized.isEmpty {
        return .valid(nil)
      }
      switch normalized {
      case "all", "active", "downloading", "seeding", "paused", "verifying", "error":
        return .valid(normalized)
      case "stalled", "stuck":
        return .valid("downloading")
      case "stopped":
        return .valid("paused")
      case "checking":
        return .valid("verifying")
      case "errors":
        return .valid("error")
      default:
        return .unrecognized(AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(raw))
      }
    }

    private static func normalizeHitAndRunStatus(_ raw: String?) -> FilterValidationResult {
      guard let raw else { return .valid(nil) }
      let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if normalized.isEmpty {
        return .valid(nil)
      }
      switch normalized {
      case "not_applicable", "pending_completion", "protected", "satisfied":
        return .valid(normalized)
      default:
        return .unrecognized(AskPurePTTextSanitizer.sanitizeUntrustedModelOutput(raw))
      }
    }

    private struct CompactReclaimPayload: Encodable {
      let hitAndRunRuleStatus: MobileHitAndRunRuleStatus
      let totalReclaimableBytes: Int64?
      let lockedHitAndRunCount: Int?
      let lockedHitAndRunBytes: Int64?
      let candidates: [AskPurePTModelReclaimCandidate]
    }

    private struct CompactExplainEnvelope<P: Encodable>: Encodable {
      let queryType: AskPurePTQueryType
      let sanitizedQuestion: String
      let sanitizedFollowUps: [String]
      let availability: MobileQueryAvailability
      let coverage: AskPurePTCoverage
      let observedAt: Date
      let matchedCount: Int
      let returnedCount: Int
      let truncated: Bool
      let units: AskPurePTUnits
      let failedServerCount: Int
      let payload: P
    }

    static func makeCompactExplainJSON(
      from input: AskPurePTModelInput,
      maxRows: Int = 8,
      maxCharacters: Int = 6_000
    ) throws -> String {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      encoder.dateEncodingStrategy = .iso8601
      let data: Data
      switch input.payload {
      case .servers(let rows):
        data = try encoder.encode(
          CompactExplainEnvelope(
            queryType: input.queryType,
            sanitizedQuestion: input.sanitizedQuestion,
            sanitizedFollowUps: input.sanitizedFollowUps,
            availability: input.availability,
            coverage: input.coverage,
            observedAt: input.observedAt,
            matchedCount: input.matchedCount,
            returnedCount: input.returnedCount,
            truncated: input.truncated || rows.count > maxRows,
            units: input.units,
            failedServerCount: input.failedServerCount,
            payload: Array(rows.prefix(maxRows))
          )
        )
      case .liveStatus(let rows):
        data = try encoder.encode(
          CompactExplainEnvelope(
            queryType: input.queryType,
            sanitizedQuestion: input.sanitizedQuestion,
            sanitizedFollowUps: input.sanitizedFollowUps,
            availability: input.availability,
            coverage: input.coverage,
            observedAt: input.observedAt,
            matchedCount: input.matchedCount,
            returnedCount: input.returnedCount,
            truncated: input.truncated || rows.count > maxRows,
            units: input.units,
            failedServerCount: input.failedServerCount,
            payload: Array(rows.prefix(maxRows))
          )
        )
      case .tasks(let rows):
        data = try encoder.encode(
          CompactExplainEnvelope(
            queryType: input.queryType,
            sanitizedQuestion: input.sanitizedQuestion,
            sanitizedFollowUps: input.sanitizedFollowUps,
            availability: input.availability,
            coverage: input.coverage,
            observedAt: input.observedAt,
            matchedCount: input.matchedCount,
            returnedCount: input.returnedCount,
            truncated: input.truncated || rows.count > maxRows,
            units: input.units,
            failedServerCount: input.failedServerCount,
            payload: Array(rows.prefix(maxRows))
          )
        )
      case .diagnostics(let groups):
        data = try encoder.encode(
          CompactExplainEnvelope(
            queryType: input.queryType,
            sanitizedQuestion: input.sanitizedQuestion,
            sanitizedFollowUps: input.sanitizedFollowUps,
            availability: input.availability,
            coverage: input.coverage,
            observedAt: input.observedAt,
            matchedCount: input.matchedCount,
            returnedCount: input.returnedCount,
            truncated: input.truncated || groups.count > maxRows,
            units: input.units,
            failedServerCount: input.failedServerCount,
            payload: Array(groups.prefix(maxRows))
          )
        )
      case .reclaim(let payload):
        let compactReclaim = CompactReclaimPayload(
          hitAndRunRuleStatus: payload.hitAndRunRuleStatus,
          totalReclaimableBytes: payload.totalReclaimableBytes,
          lockedHitAndRunCount: payload.lockedHitAndRunCount,
          lockedHitAndRunBytes: payload.lockedHitAndRunBytes,
          candidates: Array(payload.candidates.prefix(maxRows))
        )
        data = try encoder.encode(
          CompactExplainEnvelope(
            queryType: input.queryType,
            sanitizedQuestion: input.sanitizedQuestion,
            sanitizedFollowUps: input.sanitizedFollowUps,
            availability: input.availability,
            coverage: input.coverage,
            observedAt: input.observedAt,
            matchedCount: input.matchedCount,
            returnedCount: input.returnedCount,
            truncated: input.truncated || payload.candidates.count > maxRows,
            units: input.units,
            failedServerCount: input.failedServerCount,
            payload: compactReclaim
          )
        )
      }
      let json = String(decoding: data, as: UTF8.self)
      if json.count <= maxCharacters {
        return json
      }
      return String(json.prefix(maxCharacters))
    }

    private static func extractJSONObject(from text: String) -> String {
      guard let start = text.firstIndex(of: "{"),
        let end = text.lastIndex(of: "}"),
        start <= end
      else {
        return text
      }
      return String(text[start...end])
    }
  }
#endif
