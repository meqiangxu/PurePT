import Foundation
import PurePTCore

/// Reason why the on-device Apple Foundation Model is unavailable at runtime.
public enum AskPurePTLocalModelUnavailableReason: String, Codable, Equatable, Hashable, Sendable {
  /// The binary was compiled without the FoundationModels framework.
  case frameworkUnavailable = "framework_unavailable"
  /// The running operating system version is below the required baseline.
  case osVersionUnsupported = "os_version_unsupported"
  /// The hardware does not support Apple Intelligence local models.
  case deviceNotEligible = "device_not_eligible"
  /// Apple Intelligence is disabled in system settings.
  case appleIntelligenceNotEnabled = "apple_intelligence_not_enabled"
  /// The on-device model assets are still downloading or preparing.
  case modelNotReady = "model_not_ready"
  /// The user disabled local model assistance in app settings.
  case disabledByUser = "disabled_by_user"

  /// Plain localized message explaining why the local model is unavailable.
  public func localizedDescription(locale: String = "en") -> String {
    let isChinese = locale.lowercased().hasPrefix("zh")
    switch self {
    case .frameworkUnavailable:
      return isChinese
        ? "当前构建环境不包含系统本地模型框架。"
        : "The local model framework is not available in this build."
    case .osVersionUnsupported:
      return isChinese
        ? "当前系统版本不支持 Apple 本地模型。"
        : "This operating system version does not support Apple local models."
    case .deviceNotEligible:
      return isChinese
        ? "当前设备不支持本地智能模型。"
        : "This device does not support on-device Foundation Models."
    case .appleIntelligenceNotEnabled:
      return isChinese
        ? "请在系统设置中启用 Apple 智能后再使用本地问答。"
        : "Enable Apple Intelligence in System Settings to use local questions."
    case .modelNotReady:
      return isChinese
        ? "本地模型仍在准备中，暂时使用结构化筛选结果。"
        : "The on-device model is still preparing. Using structured filters instead."
    case .disabledByUser:
      return isChinese
        ? "本地模型问答已禁用，当前使用结构化筛选结果。"
        : "Local model assistance is disabled. Using structured filters instead."
    }
  }
}

/// Runtime availability classification for the local on-device model.
public enum AskPurePTLocalModelAvailability: Codable, Equatable, Hashable, Sendable {
  /// On-device model is ready to handle local questions and follow-ups.
  case available
  /// On-device model cannot run and callers must use structured fallback.
  case unavailable(AskPurePTLocalModelUnavailableReason)

  /// True when the local on-device model is ready to execute.
  public var isAvailable: Bool {
    if case .available = self {
      return true
    }
    return false
  }
}

/// Explicit conversational scope bound to a session and its authorized servers.
public struct AskPurePTConversationScope: Codable, Equatable, Hashable, Sendable {
  /// Scoped server selector validated against authorized servers.
  public let serverScope: AskPurePTServerScope
  /// Explicit snapshot of authorized server IDs for this conversation.
  public let authorizedServerIDs: Set<UUID>
  /// Redacted display label describing the current scope.
  public let label: String

  /// Creates an explicit conversation scope with redacted display text.
  public init(
    serverScope: AskPurePTServerScope,
    authorizedServerIDs: Set<UUID>,
    label: String
  ) {
    self.serverScope = serverScope
    self.authorizedServerIDs = authorizedServerIDs
    self.label = SensitiveTextRedactor.redactSensitiveText(label)
  }

  /// Returns true when both scopes target the same servers and authorization set.
  public func matches(_ other: AskPurePTConversationScope) -> Bool {
    serverScope == other.serverScope && authorizedServerIDs == other.authorizedServerIDs
  }
}

/// Context from the previous read-only turn used to refine follow-up questions.
public struct AskPurePTFollowUpContext: Codable, Equatable, Sendable {
  /// Explicit scope under which the previous turn executed.
  public let scope: AskPurePTConversationScope
  /// Read-only request executed in the previous turn.
  public let previousRequest: AskPurePTQueryRequest
  /// Validated query type executed in the previous turn.
  public let previousQueryType: AskPurePTQueryType
  /// Observation timestamp recorded for the previous turn.
  public let previousObservedAt: Date
  /// Sanitized user question text from the previous turn.
  public let previousQuestion: String

  /// Creates a follow-up context bound to the originating scope.
  public init(
    scope: AskPurePTConversationScope,
    previousRequest: AskPurePTQueryRequest,
    previousQueryType: AskPurePTQueryType,
    previousObservedAt: Date,
    previousQuestion: String
  ) {
    self.scope = scope
    self.previousRequest = previousRequest
    self.previousQueryType = previousQueryType
    self.previousObservedAt = previousObservedAt
    self.previousQuestion = previousQuestion
  }
}

/// Bounded read-only plan produced by a local model or deterministic fallback.
public enum AskPurePTLocalToolPlan: Equatable, Sendable {
  /// Execute a single validated read-only Ask PurePT query request.
  case execute(AskPurePTQueryRequest)
  /// Ask the user to clarify an ambiguous filter or intent.
  case clarify(prompt: String, options: [String])
  /// Decline an unsupported or mutating request without executing any action.
  case unsupported(reason: String)
}

/// Authoritative measured value rendered directly from a tool response.
public struct AskPurePTFactItem: Codable, Equatable, Hashable, Sendable {
  /// Identifier key for stable UI rendering and test assertions.
  public let key: String
  /// Human-readable label for the measured value.
  public let label: String
  /// Authoritative formatted value derived strictly from tool output.
  public let value: String
  /// Optional unit tag corresponding to the measured value.
  public let unit: String?

  /// Creates an authoritative fact entry derived from tool output.
  public init(key: String, label: String, value: String, unit: String? = nil) {
    self.key = key
    self.label = label
    self.value = SensitiveTextRedactor.redactSensitiveText(value)
    self.unit = unit
  }
}

/// Ordinary structured filter offered when the local model is unavailable or fails.
public struct AskPurePTFallbackFilter: Codable, Equatable, Sendable {
  /// Stable identifier for this ordinary filter preset.
  public let id: String
  /// Localized display title for the filter button or chip.
  public let title: String
  /// Bounded read-only query request executed when the filter is selected.
  public let request: AskPurePTQueryRequest

  /// Creates an ordinary structured filter preset.
  public init(id: String, title: String, request: AskPurePTQueryRequest) {
    self.id = id
    self.title = title
    self.request = request
  }
}

/// Reason explaining why a response used structured fallback instead of a model.
public enum AskPurePTFallbackReason: Codable, Equatable, Hashable, Sendable {
  /// Local model runtime reported unavailability.
  case modelUnavailable(AskPurePTLocalModelUnavailableReason)
  /// User disabled local model assistance in settings.
  case modelDisabled
  /// Local model threw an error during planning or explanation.
  case modelFailed
  /// The request was cancelled or superseded by a scope change.
  case cancelled
  /// The request asked for an unsupported or mutating operation.
  case unsupportedRequest
  /// The request was ambiguous and requires clarification.
  case needsClarification
  /// The user directly selected an ordinary structured filter preset.
  case manualFilter
}

/// Provenance indicating whether a response included local or external model output.
public enum AskPurePTResponseSource: Codable, Equatable, Hashable, Sendable {
  /// Response combined authoritative tool facts with local model explanation.
  case localModel(modelName: String)
  /// Response combined authoritative tool facts with an approved external provider explanation.
  case externalProvider(providerID: String, modelName: String)
  /// Response returned structured tool facts without generated explanation.
  case fallbackStructured(reason: AskPurePTFallbackReason)
}

/// Response separating authoritative tool facts from generated explanations.
public struct AskPurePTSessionResponse: Codable, Equatable, Sendable {
  /// Provenance describing how this response was produced.
  public let source: AskPurePTResponseSource
  /// Explicit scope under which this response was computed.
  public let scope: AskPurePTConversationScope
  /// Observation timestamp reported by the tool response, when queried.
  public let observedAt: Date?
  /// Availability status reported by the tool response, when queried.
  public let availability: MobileQueryAvailability?
  /// Coverage status reported by the tool response, when queried.
  public let coverage: AskPurePTCoverage?
  /// Total matching count reported by the tool response, when queried.
  public let matchedCount: Int?
  /// Returned item count reported by the tool response, when queried.
  public let returnedCount: Int?
  /// True when matching records exceeded the bounded result limit.
  public let truncated: Bool
  /// Authoritative measured facts derived strictly from the tool response.
  public let authoritativeFacts: [AskPurePTFactItem]
  /// App-controlled verified query answer produced by the guardrail dispatcher.
  public let authoritativeResult: AskPurePTVerifiedAnswer?
  /// Sanitized local model explanation kept strictly separate from facts.
  public let generatedExplanation: String?
  /// Prompt shown when user clarification is needed before running a query.
  public let clarificationPrompt: String?
  /// Suggested clarification choices when a filter is ambiguous.
  public let clarificationOptions: [String]
  /// Safe explanation shown when a request is unsupported or mutating.
  public let unsupportedReason: String?
  /// Ordinary structured filter presets available as fallback actions.
  public let fallbackFilters: [AskPurePTFallbackFilter]
  /// App-controlled review-only navigation links resolved locally.
  public let reviewLinks: [AskPurePTReviewLink]
  /// Always false for the local Foundation Models adapter.
  public let isExternalProviderUsed: Bool

  /// Creates a session response with explicit provenance and fact separation.
  public init(
    source: AskPurePTResponseSource,
    scope: AskPurePTConversationScope,
    observedAt: Date? = nil,
    availability: MobileQueryAvailability? = nil,
    coverage: AskPurePTCoverage? = nil,
    matchedCount: Int? = nil,
    returnedCount: Int? = nil,
    truncated: Bool = false,
    authoritativeFacts: [AskPurePTFactItem] = [],
    authoritativeResult: AskPurePTVerifiedAnswer? = nil,
    generatedExplanation: String? = nil,
    clarificationPrompt: String? = nil,
    clarificationOptions: [String] = [],
    unsupportedReason: String? = nil,
    fallbackFilters: [AskPurePTFallbackFilter] = [],
    reviewLinks: [AskPurePTReviewLink] = [],
    isExternalProviderUsed: Bool = false
  ) {
    self.source = source
    self.scope = scope
    self.observedAt = observedAt
    self.availability = availability
    self.coverage = coverage
    self.matchedCount = matchedCount
    self.returnedCount = returnedCount
    self.truncated = truncated
    self.authoritativeFacts = authoritativeFacts
    self.authoritativeResult = authoritativeResult
    self.generatedExplanation = generatedExplanation
    self.clarificationPrompt = clarificationPrompt
    self.clarificationOptions = clarificationOptions
    self.unsupportedReason = unsupportedReason
    self.fallbackFilters = fallbackFilters
    self.reviewLinks = reviewLinks
    self.isExternalProviderUsed = isExternalProviderUsed
  }
}

/// Injectable local model interface backed by Apple Foundation Models or test mocks.
public protocol AskPurePTLocalModelProtocol: Sendable {
  /// Stable name identifying the local model implementation.
  var modelName: String { get }
  /// Current runtime availability of the local model.
  var availability: AskPurePTLocalModelAvailability { get }
  /// Translates a question and optional follow-up context into a bounded plan.
  func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan
  /// Generates an untrusted explanation from a sanitized tool input envelope.
  func explain(
    input: AskPurePTModelInput,
    locale: String
  ) async throws -> String
}
