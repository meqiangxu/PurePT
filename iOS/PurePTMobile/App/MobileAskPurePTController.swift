import Foundation
import Observation
import PurePTCore
import PurePTFoundationModels
import SwiftUI

/// Adaptive Ask PurePT presentation mode for iPhone and iPad.
enum MobileAskPurePTLayoutMode: Equatable, Sendable {
  /// Compact modal sheet experience on iPhone and narrow iPad windows.
  case compactSheet
  /// Side-by-side panel displayed alongside the transfer list on iPad.
  case sideBySide

  /// Resolves presentation mode from device idiom and horizontal size class.
  static func resolve(
    isPad: Bool,
    horizontalSizeClass: UserInterfaceSizeClass?
  ) -> MobileAskPurePTLayoutMode {
    if isPad && horizontalSizeClass == .regular {
      return .sideBySide
    }
    return .compactSheet
  }
}

/// Evidence quality classification rendered on every Ask PurePT result card.
enum MobileAskPurePTEvidenceQuality: String, Codable, Equatable, Hashable, Sendable {
  /// All scoped servers and required policy metadata responded cleanly.
  case complete
  /// Some servers failed or results were truncated to query limits.
  case partial
  /// Required H&R rules, tracker metadata, or discovery flags are missing.
  case incomplete
  /// Observation aged past the freshness threshold.
  case stale
  /// Observation completed cleanly with zero matching records.
  case empty
  /// No usable observation could be obtained.
  case unavailable

  /// Maps a core coverage state into a UI evidence quality badge.
  static func from(coverage: AskPurePTCoverage?) -> MobileAskPurePTEvidenceQuality {
    guard let coverage else { return .unavailable }
    switch coverage {
    case .complete: return .complete
    case .partial: return .partial
    case .incomplete: return .incomplete
    case .stale: return .stale
    case .empty: return .empty
    case .unavailable: return .unavailable
    }
  }

  /// Localized short badge title.
  var title: String {
    switch self {
    case .complete: return L10n.string("Complete Evidence")
    case .partial: return L10n.string("Partial Evidence")
    case .incomplete: return L10n.string("Incomplete Evidence")
    case .stale: return L10n.string("Stale Evidence")
    case .empty: return L10n.string("No Matches")
    case .unavailable: return L10n.string("Unavailable")
    }
  }

  /// SF Symbol name representing this quality state.
  var symbolName: String {
    switch self {
    case .complete: return "checkmark.seal.fill"
    case .partial: return "chart.bar.doc.horizontal"
    case .incomplete: return "questionmark.circle.fill"
    case .stale: return "clock.badge.exclamationmark"
    case .empty: return "tray"
    case .unavailable: return "exclamationmark.triangle.fill"
    }
  }

  /// Semantic foreground color token for adaptive light/dark contrast.
  var foregroundColor: MobileAdaptiveColor {
    switch self {
    case .complete: return MobileTheme.successForeground
    case .partial, .incomplete, .stale: return MobileTheme.warningForeground
    case .empty: return MobileTheme.infoForeground
    case .unavailable: return MobileTheme.dangerForeground
    }
  }
}

/// Supported result card categories for Ask PurePT on iPhone and iPad.
enum MobileAskPurePTCardKind: String, Codable, Equatable, Hashable, Sendable {
  /// Live transfer rates, counts, and PT Safe Mode status.
  case transferStatus
  /// Tasks with tracker errors or grouped error diagnostics.
  case trackerErrors
  /// Hit & Run protection summary and protected task list.
  case hitAndRun
  /// Filtered transfer query results.
  case advancedFilter
  /// Single-server disk reclaim candidates and overlap disclaimers.
  case reclaimCandidates
  /// Clarification prompt for ambiguous queries.
  case clarification
  /// Read-only refusal for unsupported or mutating requests.
  case unsupported

  /// Localized short heading describing this card category.
  var badgeTitle: String {
    switch self {
    case .transferStatus: return L10n.string("Transfer Status")
    case .trackerErrors: return L10n.string("Tracker Errors")
    case .hitAndRun: return L10n.string("H&R Protection")
    case .advancedFilter: return L10n.string("Advanced Filter")
    case .reclaimCandidates: return L10n.string("Reclaim Candidates")
    case .clarification: return L10n.string("Clarification")
    case .unsupported: return L10n.string("Read-Only Notice")
    }
  }

  /// SF Symbol matching this card category.
  var symbolName: String {
    switch self {
    case .transferStatus: return "speedometer"
    case .trackerErrors: return "exclamationmark.bubble.fill"
    case .hitAndRun: return "shield.checkered"
    case .advancedFilter: return "line.3.horizontal.decrease.circle"
    case .reclaimCandidates: return "internaldrive"
    case .clarification: return "questionmark.bubble"
    case .unsupported: return "hand.raised.fill"
    }
  }
}

/// Strictly read-only navigation actions triggered by explicit taps on a result card.
enum MobileAskPurePTCardAction: Equatable, Sendable {
  /// Opens the native transfer list with an optional filter and search query.
  case openFilteredList(filter: TorrentFilter?, searchText: String?)
  /// Opens the native task inspector for a single server-scoped task.
  case openTask(ScopedTorrentID)
  /// Navigates to the Safety section for PT Safe Mode and H&R policy review.
  case openSafety
  /// Applies standard search fallback text inside the native transfer list.
  case applyStandardSearch(query: String)

  /// Localized button label for the explicit review action.
  var buttonTitle: String {
    switch self {
    case .openFilteredList: return L10n.string("Open Filtered List")
    case .openTask: return L10n.string("Inspect Task")
    case .openSafety: return L10n.string("Review Safety")
    case .applyStandardSearch: return L10n.string("Use Standard Search")
    }
  }

  /// SF Symbol paired with the review action button.
  var symbolName: String {
    switch self {
    case .openFilteredList: return "list.bullet.indent"
    case .openTask: return "doc.text.magnifyingglass"
    case .openSafety: return "lock.shield"
    case .applyStandardSearch: return "magnifyingglass"
    }
  }

  /// Accessibility hint clarifying that tapping only reviews data without mutations.
  var accessibilityHint: String {
    switch self {
    case .openFilteredList:
      return L10n.string("Opens the matching transfers in read-only review mode.")
    case .openTask:
      return L10n.string("Opens the task inspector without modifying the transfer.")
    case .openSafety:
      return L10n.string("Opens Safety settings to review PT Safe Mode and H&R rules.")
    case .applyStandardSearch:
      return L10n.string("Runs a standard text search in the transfer list.")
    }
  }
}

/// Suggested starter question or conversational follow-up chip.
struct MobileAskPurePTSuggestion: Identifiable, Equatable, Hashable, Sendable {
  let id: String
  let title: String
  let question: String
  let kind: MobileAskPurePTCardKind
  let symbolName: String
  let isSingleServerOnly: Bool
}

/// Provenance describing how an Ask PurePT result card's explanation was produced.
enum MobileAskPurePTProvenance: Equatable, Sendable {
  /// Verified local facts only without any model-generated explanation.
  case localFallback
  /// Verified local facts paired with an on-device Foundation Model explanation.
  case onDevice(modelName: String)
  /// Verified local facts paired with an approved opt-in external provider explanation.
  case externalProvider(providerID: String, modelName: String)

  /// True when an external AI provider contributed the explanation.
  var isExternal: Bool {
    if case .externalProvider = self { return true }
    return false
  }

  /// Localized short badge describing result provenance.
  var badgeTitle: String {
    switch self {
    case .localFallback:
      return L10n.string("Local Facts")
    case .onDevice:
      return L10n.string("On-Device")
    case .externalProvider(let providerID, let modelName):
      let providerLabel =
        AskPurePTExternalProviderKind(rawValue: providerID)?.displayName ?? providerID
      return modelName.isEmpty
        ? providerLabel
        : L10n.format("%@ · %@", providerLabel, modelName)
    }
  }

  /// Localized heading shown above the explanation block.
  var explanationHeading: String {
    switch self {
    case .localFallback:
      return L10n.string("Local Summary")
    case .onDevice:
      return L10n.string("On-Device Summary")
    case .externalProvider(let providerID, let modelName):
      let providerLabel =
        AskPurePTExternalProviderKind(rawValue: providerID)?.displayName ?? providerID
      return L10n.format("External AI Summary (%@ · %@)", providerLabel, modelName)
    }
  }

  /// SF Symbol corresponding to this provenance source.
  var symbolName: String {
    switch self {
    case .localFallback: return "checkmark.shield"
    case .onDevice: return "cpu"
    case .externalProvider: return "network"
    }
  }

  /// Maps a core session response source to UI provenance.
  static func from(source: AskPurePTResponseSource) -> MobileAskPurePTProvenance {
    switch source {
    case .fallbackStructured:
      return .localFallback
    case .localModel(let modelName):
      return .onDevice(modelName: modelName)
    case .externalProvider(let providerID, let modelName):
      return .externalProvider(providerID: providerID, modelName: modelName)
    }
  }
}

/// Read-only Ask PurePT result card displaying scope, units, time, and evidence quality.
struct MobileAskPurePTResultCard: Identifiable, Equatable, Sendable {
  let id: UUID
  let kind: MobileAskPurePTCardKind
  let title: String
  var summary: String
  let serverScopeLabel: String
  let unitsLabel: String
  var observedAt: Date
  var evidenceQuality: MobileAskPurePTEvidenceQuality
  var limitationNote: String?
  var facts: [AskPurePTFactItem]
  var explanation: String?
  var provenance: MobileAskPurePTProvenance = .localFallback
  var externalShareRequest: AskPurePTQueryRequest?
  var externalShareQuestion: String?
  var externalShareFollowUps: [String] = []
  var externalProviderNote: String?
  var reviewAction: MobileAskPurePTCardAction?
  let followUpSuggestions: [MobileAskPurePTSuggestion]
  let isReadOnly: Bool
  var isInvalidated: Bool
  var invalidationReason: String?

  /// Formatted observation timestamp suitable for compact labels and VoiceOver.
  var formattedObservedAt: String {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .medium
    let localeID = L10n.currentLocale
    formatter.locale = Locale(identifier: localeID)
    return formatter.string(from: observedAt)
  }

  /// Combined VoiceOver readout containing scope, units, timestamp, and evidence quality.
  var voiceOverSummary: String {
    var parts: [String] = [
      title,
      summary,
      L10n.format("Scope: %@", serverScopeLabel),
      L10n.format("Units: %@", unitsLabel),
      L10n.format("Observed: %@", formattedObservedAt),
      L10n.format("Evidence: %@", evidenceQuality.title),
      L10n.format("Source: %@", provenance.badgeTitle),
    ]
    if let externalProviderNote, !externalProviderNote.isEmpty {
      parts.append(externalProviderNote)
    }
    for fact in facts {
      parts.append("\(fact.label): \(fact.value)")
    }
    if let limitationNote, !limitationNote.isEmpty {
      parts.append(limitationNote)
    }
    if isInvalidated, let invalidationReason, !invalidationReason.isEmpty {
      parts.append(invalidationReason)
    }
    return parts.joined(separator: ". ")
  }
}

/// Conversation entry pairing a sanitized user question with its resulting card.
struct MobileAskPurePTConversationTurn: Identifiable, Equatable, Sendable {
  let id: UUID
  let question: String
  var card: MobileAskPurePTResultCard
}

/// Strictly local, StoreKit-gated controller for Ask PurePT on iPhone and iPad.
@MainActor
@Observable
final class MobileAskPurePTController {
  /// Controls sheet presentation on iPhone or side-by-side panel visibility on iPad.
  var isPresented: Bool = false
  /// Current draft question or conversational follow-up entered by the user.
  var inputText: String = ""
  /// True while a local Ask PurePT query is executing.
  private(set) var isRunning: Bool = false
  /// Active result cards shown in the current session.
  private(set) var cards: [MobileAskPurePTResultCard] = []
  /// Ordered conversation turns for follow-up context inspection.
  private(set) var conversationTurns: [MobileAskPurePTConversationTurn] = []
  /// Redacted label describing the current server scope.
  private(set) var activeScopeLabel: String
  /// Currently scoped single server identifier, or `nil` when in combined scope.
  private(set) var activeScopeServerID: UUID?
  /// True when the controller is scoped to all authorized servers.
  private(set) var isCombinedScope: Bool = false
  /// Current runtime availability of the on-device Foundation Model.
  private(set) var modelAvailability: AskPurePTLocalModelAvailability
  /// Banner message explaining why the app fell back to standard search/filters.
  private(set) var fallbackNotice: String?
  /// Banner message shown when prior results were invalidated.
  private(set) var invalidationNotice: String?
  /// Inline error message shown inside the Ask PurePT sheet when a card action cannot complete.
  private(set) var actionErrorMessage: String?
  /// True when the user currently holds verified Mobile Pro access via StoreKit.
  private(set) var hasProAccess: Bool
  /// Pending minimized external share awaiting explicit user approval.
  private(set) var pendingExternalShare: AskPurePTPendingExternalShare?
  /// Identifier of the card linked to `pendingExternalShare`.
  private(set) var pendingExternalShareCardID: UUID?
  /// True while preparing a redacted external share preview.
  private(set) var isPreparingExternalShare: Bool = false
  /// True while transmitting a user-approved external share request.
  private(set) var isSendingExternalShare: Bool = false
  /// Redacted error banner shown when an external share fails while preserving local results.
  private(set) var externalShareErrorMessage: String?

  private let store: PurePTStore
  private let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  private let model: any AskPurePTLocalModelProtocol
  private let externalConfigStore: AskPurePTExternalProviderConfigStore
  private let externalCredentialStore: AskPurePTExternalProviderCredentialStore
  private let externalHTTPTransport: any AskPurePTExternalHTTPTransport
  private let externalSharingGate: ExternalSharingGate
  private let nowProvider: @Sendable () -> Date
  private let references = AskPurePTReferenceRegistry()
  private var session: AskPurePTLocalSession?
  private var externalCoordinator: AskPurePTExternalProviderCoordinator?
  private var externalCoordinatorScope: AskPurePTConversationScope?
  private var activeRequestID: UInt64 = 0
  private var activeTask: Task<Void, Never>?
  private var activeExternalRequestID: UInt64 = 0
  private var activeExternalTask: Task<Void, Never>?
  private var cachedScopeServerIDs: Set<UUID> = []
  private var cachedConnectionFingerprint: String = ""
  private var cachedTaskTargetByRef: [String: ScopedTorrentID] = [:]

  /// Thread-safe gate allowing dynamic rechecks of Pro access and opt-in status.
  private final class ExternalSharingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasProAccess: Bool

    init(hasProAccess: Bool) {
      self.hasProAccess = hasProAccess
    }

    func setProAccess(_ value: Bool) {
      lock.withLock { hasProAccess = value }
    }

    func isAllowed(configStore: AskPurePTExternalProviderConfigStore) -> Bool {
      let proUnlocked = lock.withLock { hasProAccess }
      return proUnlocked && configStore.loadConfiguration().isEnabled
    }
  }

  /// Creates a local Ask PurePT controller gated strictly by StoreKit Mobile Pro access.
  init(
    store: PurePTStore,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend,
    hasProAccess: Bool,
    model: any AskPurePTLocalModelProtocol = AppleFoundationModelsAdapterFactory.makeDefault(),
    externalConfigStore: AskPurePTExternalProviderConfigStore =
      AskPurePTExternalProviderConfigStore(),
    externalCredentialStore: AskPurePTExternalProviderCredentialStore =
      AskPurePTExternalProviderCredentialStore(),
    externalHTTPTransport: any AskPurePTExternalHTTPTransport = URLSessionExternalHTTPTransport(),
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.store = store
    self.backendFactory = backendFactory
    self.hasProAccess = hasProAccess
    self.model = model
    self.externalConfigStore = externalConfigStore
    self.externalCredentialStore = externalCredentialStore
    self.externalHTTPTransport = externalHTTPTransport
    self.externalSharingGate = ExternalSharingGate(hasProAccess: hasProAccess)
    self.nowProvider = nowProvider
    self.modelAvailability = model.availability
    self.activeScopeLabel = L10n.string("No Server")
    updateFallbackNoticeForAvailability()
  }

  /// True when Pro is unlocked and an opt-in external provider is enabled with a valid target.
  var isExternalProviderConfigured: Bool {
    guard hasProAccess else { return false }
    let config = externalConfigStore.loadConfiguration()
    guard config.isEnabled else { return false }
    guard (try? config.destination()) != nil else { return false }
    return (try? config.validatedModelName()) != nil
  }

  /// Returns true when the given card can initiate a user-approved external provider review.
  func canRequestExternalSummary(for card: MobileAskPurePTResultCard) -> Bool {
    guard isExternalProviderConfigured,
      !card.isInvalidated,
      !card.provenance.isExternal,
      card.externalShareRequest != nil,
      card.externalShareQuestion != nil
    else {
      return false
    }
    return true
  }

  /// True when the on-device model is unavailable and standard search fallback is active.
  var isModelUnavailableFallback: Bool {
    !modelAvailability.isAvailable
  }

  /// Updates the active Mobile Pro entitlement flag from StoreKit verification.
  func handleEntitlementChange(hasProAccess: Bool) {
    let wasUnlocked = self.hasProAccess
    self.hasProAccess = hasProAccess
    externalSharingGate.setProAccess(hasProAccess)
    if wasUnlocked && !hasProAccess {
      cancelInFlight()
      clearPendingExternalShareState()
      session = nil
      externalCoordinator = nil
      externalCoordinatorScope = nil
      invalidateResults(
        reason: L10n.string(
          "Ask PurePT results were cleared because PurePT Mobile Pro access was revoked."
        )
      )
      isPresented = false
      inputText = ""
      actionErrorMessage = nil
      externalShareErrorMessage = nil
    }
  }

  /// Refreshes on-device model availability and syncs fallback state.
  func refreshModelAvailability() {
    let latest = model.availability
    let didChange = latest != modelAvailability
    modelAvailability = latest
    updateFallbackNoticeForAvailability()
    if didChange, let session {
      Task {
        await session.setLocalModelEnabled(latest.isAvailable)
      }
    }
  }

  /// Synchronizes the active server scope and invalidates stale results if it changed.
  func handleScopeChange(
    serverID: UUID?,
    isCombined: Bool,
    serverName: String?,
    authorizedServerIDs: Set<UUID>,
    connectionFingerprint: String = ""
  ) {
    let nextLabel: String
    if isCombined {
      nextLabel = L10n.string("All Servers")
    } else if let serverName, !serverName.isEmpty {
      nextLabel = SensitiveTextRedactor.redactSensitiveText(serverName)
    } else {
      nextLabel = L10n.string("No Server")
    }
    let scopeChanged =
      activeScopeServerID != serverID
      || isCombinedScope != isCombined
      || cachedScopeServerIDs != authorizedServerIDs
      || activeScopeLabel != nextLabel
      || cachedConnectionFingerprint != connectionFingerprint
    activeScopeServerID = serverID
    isCombinedScope = isCombined
    activeScopeLabel = nextLabel
    cachedScopeServerIDs = authorizedServerIDs
    cachedConnectionFingerprint = connectionFingerprint

    guard scopeChanged else { return }
    cancelInFlight()
    clearPendingExternalShareState()
    session = nil
    externalCoordinator = nil
    externalCoordinatorScope = nil
    externalShareErrorMessage = nil
    cachedTaskTargetByRef.removeAll()
    if !cards.isEmpty {
      invalidateResults(
        reason: L10n.string(
          "Server scope changed. Previous Ask PurePT results are no longer valid."
        )
      )
    }
  }

  /// Marks all displayed result cards as invalidated and clears follow-up state.
  func invalidateResults(reason: String) {
    clearPendingExternalShareState()
    invalidationNotice = reason
    cachedTaskTargetByRef.removeAll()
    for index in cards.indices {
      cards[index].isInvalidated = true
      cards[index].invalidationReason = reason
    }
    for index in conversationTurns.indices {
      conversationTurns[index].card.isInvalidated = true
      conversationTurns[index].card.invalidationReason = reason
    }
    if let session {
      Task {
        await session.endSession()
      }
    }
  }

  /// Sets an inline action error message displayed inside the Ask PurePT view.
  func setActionError(_ message: String) {
    actionErrorMessage = SensitiveTextRedactor.redactSensitiveText(message)
  }

  /// Clears any inline action error message.
  func clearActionError() {
    actionErrorMessage = nil
  }

  /// Clears all cards, conversation turns, and invalidation banners.
  func clearSession() {
    cancelInFlight()
    clearPendingExternalShareState()
    cards.removeAll()
    conversationTurns.removeAll()
    invalidationNotice = nil
    actionErrorMessage = nil
    externalShareErrorMessage = nil
    cachedTaskTargetByRef.removeAll()
    inputText = ""
    if let session {
      Task {
        await session.endSession()
      }
    }
  }

  /// Returns suggested starter questions covering all five required domains.
  func suggestedQuestions() -> [MobileAskPurePTSuggestion] {
    let isChinese = L10n.currentLocale.lowercased().hasPrefix("zh")
    return [
      MobileAskPurePTSuggestion(
        id: "status",
        title: L10n.string("Transfer Status"),
        question: isChinese ? "当前实时状态和安全情况" : "Show live transfer status and safety",
        kind: .transferStatus,
        symbolName: "speedometer",
        isSingleServerOnly: false
      ),
      MobileAskPurePTSuggestion(
        id: "tracker_errors",
        title: L10n.string("Tracker Errors"),
        question: isChinese ? "哪些任务有 Tracker 错误" : "Show tasks with tracker errors",
        kind: .trackerErrors,
        symbolName: "exclamationmark.bubble.fill",
        isSingleServerOnly: false
      ),
      MobileAskPurePTSuggestion(
        id: "hnr",
        title: L10n.string("H&R Protected"),
        question: isChinese ? "查看受 H&R 保护的任务" : "Show H&R protected tasks",
        kind: .hitAndRun,
        symbolName: "shield.checkered",
        isSingleServerOnly: false
      ),
      MobileAskPurePTSuggestion(
        id: "advanced_filter",
        title: L10n.string("Stalled & Errors"),
        question: isChinese
          ? "筛选下载中或停滞的任务"
          : "Filter downloading or stalled tasks",
        kind: .advancedFilter,
        symbolName: "line.3.horizontal.decrease.circle",
        isSingleServerOnly: false
      ),
      MobileAskPurePTSuggestion(
        id: "reclaim",
        title: L10n.string("Reclaim Candidates"),
        question: isChinese
          ? "查看当前服务器的可回收空间候选"
          : "Show single-server reclaim candidates",
        kind: .reclaimCandidates,
        symbolName: "internaldrive",
        isSingleServerOnly: true
      ),
    ]
  }

  /// Returns conversational follow-up suggestions tailored to a card category.
  func followUpSuggestions(for kind: MobileAskPurePTCardKind) -> [MobileAskPurePTSuggestion] {
    let isChinese = L10n.currentLocale.lowercased().hasPrefix("zh")
    switch kind {
    case .transferStatus:
      // Transfer status queries execute `.liveStatus`/`.listServers`, not `.queryTasks`,
      // so follow-ups must be standalone filter questions instead of "Only ..." refinements.
      return [
        MobileAskPurePTSuggestion(
          id: "followup_errors",
          title: L10n.string("Tracker Errors"),
          question: isChinese ? "查看有 Tracker 错误的任务" : "Show tasks with tracker errors",
          kind: .trackerErrors,
          symbolName: "exclamationmark.triangle",
          isSingleServerOnly: false
        ),
        MobileAskPurePTSuggestion(
          id: "followup_hnr",
          title: L10n.string("H&R Protected"),
          question: isChinese ? "查看受 H&R 保护的任务" : "Show H&R protected tasks",
          kind: .hitAndRun,
          symbolName: "shield.checkered",
          isSingleServerOnly: false
        ),
      ]
    case .advancedFilter:
      return [
        MobileAskPurePTSuggestion(
          id: "followup_errors",
          title: L10n.string("Only Tracker Errors"),
          question: isChinese ? "只看有错误的项目" : "Only the ones with tracker errors",
          kind: .trackerErrors,
          symbolName: "exclamationmark.triangle",
          isSingleServerOnly: false
        ),
        MobileAskPurePTSuggestion(
          id: "followup_hnr",
          title: L10n.string("Only H&R Protected"),
          question: isChinese ? "只看受 H&R 保护的任务" : "Only H&R protected tasks",
          kind: .hitAndRun,
          symbolName: "shield.checkered",
          isSingleServerOnly: false
        ),
      ]
    case .trackerErrors:
      return [
        MobileAskPurePTSuggestion(
          id: "followup_diagnostics",
          title: L10n.string("Group Errors"),
          question: isChinese ? "按错误诊断分组查看" : "Group error diagnostics",
          kind: .trackerErrors,
          symbolName: "square.stack.3d.down.right",
          isSingleServerOnly: false
        )
      ]
    case .hitAndRun:
      return [
        MobileAskPurePTSuggestion(
          id: "followup_seeding",
          title: L10n.string("Only Seeding"),
          question: isChinese ? "只看正在做种的任务" : "Only seeding tasks",
          kind: .advancedFilter,
          symbolName: "arrow.up.circle",
          isSingleServerOnly: false
        )
      ]
    case .reclaimCandidates:
      return [
        MobileAskPurePTSuggestion(
          id: "followup_status",
          title: L10n.string("Check Live Status"),
          question: isChinese ? "检查当前实时状态" : "Show live transfer status",
          kind: .transferStatus,
          symbolName: "speedometer",
          isSingleServerOnly: false
        )
      ]
    case .clarification, .unsupported:
      return []
    }
  }

  /// Executes a local read-only question and appends its result card.
  func ask(_ rawQuestion: String) async {
    guard hasProAccess else { return }
    let trimmed = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    refreshModelAvailability()

    // Fail closed if a reclaim query is requested in multi-server combined scope.
    if isCombinedScope && Self.isReclaimQuestion(trimmed) {
      let card = MobileAskPurePTResultCard(
        id: UUID(),
        kind: .unsupported,
        title: L10n.string("Single Server Required"),
        summary: L10n.string(
          "Reclaim candidates are evaluated per server. Switch to a single server to review "
            + "local reclaim estimates."
        ),
        serverScopeLabel: activeScopeLabel,
        unitsLabel: L10n.string("bytes, B/s, seconds, ratio"),
        observedAt: nowProvider(),
        evidenceQuality: .unavailable,
        limitationNote: L10n.string(
          "Estimates are computed locally. Physical storage overlap and hardlink sharing are "
            + "unknown until verified on the host; reclaim cards never delete files."
        ),
        facts: [],
        explanation: nil,
        reviewAction: nil,
        followUpSuggestions: [],
        isReadOnly: true,
        isInvalidated: false,
        invalidationReason: nil
      )
      cards.insert(card, at: 0)
      conversationTurns.insert(
        MobileAskPurePTConversationTurn(id: card.id, question: trimmed, card: card),
        at: 0
      )
      return
    }

    cancelInFlight()
    activeRequestID &+= 1
    let requestID = activeRequestID
    isRunning = true
    invalidationNotice = nil
    actionErrorMessage = nil

    let task = Task { [weak self] in
      guard let self else { return }
      let activeSession = await self.ensureSession()
      await activeSession.setLocalModelEnabled(self.modelAvailability.isAvailable)
      let locale = L10n.currentLocale
      let response = await activeSession.ask(trimmed, locale: locale)
      let followUpContext = await activeSession.currentFollowUpContext()
      let currentScope = currentConversationScope()
      guard self.activeRequestID == requestID, !Task.isCancelled, self.hasProAccess else {
        return
      }
      let shareContext =
        (followUpContext?.scope.matches(currentScope) == true
          && response.authoritativeResult != nil
          && response.source != .fallbackStructured(reason: .cancelled)
          && response.unsupportedReason == nil
          && response.clarificationPrompt == nil)
        ? followUpContext
        : nil
      let card = await self.buildCard(
        from: response,
        question: trimmed,
        shareContext: shareContext
      )
      // Re-check after awaiting `references.resolveTask(...)` so revocation, scope changes,
      // clearSession(), or newer requests cannot be overwritten by a stale card.
      guard self.activeRequestID == requestID, !Task.isCancelled, self.hasProAccess else {
        return
      }
      self.cards.insert(card, at: 0)
      self.conversationTurns.insert(
        MobileAskPurePTConversationTurn(id: card.id, question: trimmed, card: card),
        at: 0
      )
      self.updateFallbackNotice(for: response)
      self.isRunning = false
    }
    activeTask = task
    await task.value
  }

  private static func isReclaimQuestion(_ question: String) -> Bool {
    let lower = question.lowercased()
    return lower.contains("reclaim")
      || lower.contains("free space")
      || lower.contains("cleanup")
      || question.contains("回收")
      || question.contains("释放")
      || question.contains("清理")
  }

  /// Submits a suggested starter question or follow-up chip.
  func submitSuggestion(_ suggestion: MobileAskPurePTSuggestion) async {
    inputText = suggestion.question
    await ask(suggestion.question)
  }

  /// Resolves the explicit read-only action for a card, failing closed if invalid or locked.
  func resolveAction(for card: MobileAskPurePTResultCard) -> MobileAskPurePTCardAction? {
    guard hasProAccess, !card.isInvalidated else { return nil }
    return card.reviewAction
  }

  /// Cancels any currently running local query.
  func cancelInFlight() {
    activeRequestID &+= 1
    activeTask?.cancel()
    activeTask = nil
    isRunning = false
  }

  /// Prepares a minimized, redacted preview for explicit user approval without network calls.
  func prepareExternalShare(for cardID: UUID) async {
    guard !isSendingExternalShare else { return }
    guard hasProAccess else {
      externalShareErrorMessage = L10n.string(
        "External AI provider summaries require PurePT Mobile Pro."
      )
      return
    }
    guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
    let card = cards[cardIndex]
    guard !card.isInvalidated,
      let request = card.externalShareRequest,
      let question = card.externalShareQuestion
    else {
      return
    }

    let configuration = externalConfigStore.loadConfiguration()
    guard configuration.isEnabled else {
      let message = L10n.string("Opt-in external provider is disabled in Settings.")
      externalShareErrorMessage = message
      updateExternalNote(message, for: cardID)
      return
    }

    clearPendingExternalShareState()
    externalShareErrorMessage = nil
    activeExternalRequestID &+= 1
    let requestID = activeExternalRequestID
    isPreparingExternalShare = true
    let followUps = card.externalShareFollowUps
    let scope = currentConversationScope()
    let locale = L10n.currentLocale
    let coordinator = ensureExternalCoordinator(for: scope)

    let task = Task { [weak self] in
      guard let self else { return }
      do {
        let pending = try await coordinator.prepareExternalShare(
          request: request,
          question: question,
          followUps: followUps,
          scope: scope,
          configuration: configuration,
          locale: locale
        )
        guard self.activeExternalRequestID == requestID, !Task.isCancelled, self.hasProAccess
        else {
          return
        }
        guard self.cards.contains(where: { $0.id == cardID && !$0.isInvalidated }) else {
          self.isPreparingExternalShare = false
          return
        }
        self.pendingExternalShare = pending
        self.pendingExternalShareCardID = cardID
        self.isPreparingExternalShare = false
      } catch {
        guard self.activeExternalRequestID == requestID, !Task.isCancelled, self.hasProAccess
        else {
          return
        }
        let message = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
        let notice = L10n.format(
          "Could not prepare external preview (%@). Local results were preserved.",
          message
        )
        self.externalShareErrorMessage = notice
        self.updateExternalNote(notice, for: cardID)
        self.isPreparingExternalShare = false
      }
    }
    activeExternalTask = task
    await task.value
  }

  /// Sends the currently previewed payload after explicit approval and updates card provenance.
  func approvePendingExternalShare() async {
    guard !isSendingExternalShare else { return }
    guard hasProAccess,
      let pending = pendingExternalShare,
      let cardID = pendingExternalShareCardID
    else {
      clearPendingExternalShareState()
      return
    }
    guard cards.contains(where: { $0.id == cardID && !$0.isInvalidated }) else {
      clearPendingExternalShareState()
      return
    }

    let currentConfiguration = externalConfigStore.loadConfiguration()
    let coordinator = ensureExternalCoordinator(for: pending.scope)
    activeExternalRequestID &+= 1
    let requestID = activeExternalRequestID
    isSendingExternalShare = true
    externalShareErrorMessage = nil
    let locale = L10n.currentLocale

    let task = Task { [weak self] in
      guard let self else { return }
      let outcome = await coordinator.approveAndSend(
        pending: pending,
        currentConfiguration: currentConfiguration,
        locale: locale
      )
      guard self.activeExternalRequestID == requestID, !Task.isCancelled, self.hasProAccess
      else {
        return
      }
      switch outcome {
      case .succeeded(let response):
        let trimmedExplanation =
          response.generatedExplanation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedExplanation.isEmpty else {
          self.clearPendingExternalShareState()
          let notice = L10n.string(
            "External AI returned an empty summary. Local results were preserved."
          )
          self.externalShareErrorMessage = notice
          self.updateExternalNote(notice, for: cardID)
          return
        }
        guard let card = self.cards.first(where: { $0.id == cardID && !$0.isInvalidated }) else {
          self.clearPendingExternalShareState()
          return
        }
        let updatedQuestion = card.externalShareQuestion ?? ""
        let updatedAction = await self.makeReviewAction(
          for: card.kind,
          response: response,
          question: updatedQuestion
        )
        guard self.activeExternalRequestID == requestID, !Task.isCancelled, self.hasProAccess
        else {
          return
        }
        self.clearPendingExternalShareState()
        self.applyExternalResponse(
          response,
          explanation: trimmedExplanation,
          reviewAction: updatedAction,
          to: cardID
        )
      case .declined:
        self.clearPendingExternalShareState()
      case .failed(let error, _):
        self.clearPendingExternalShareState()
        let reason = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
        let notice = L10n.format(
          "External AI request failed (%@). Local results were preserved.",
          reason
        )
        self.externalShareErrorMessage = notice
        self.updateExternalNote(notice, for: cardID)
      }
    }
    activeExternalTask = task
    await task.value
  }

  /// Declines the pending external share and keeps local results with zero network requests.
  func declinePendingExternalShare() {
    let pending = pendingExternalShare
    clearPendingExternalShareState()
    externalShareErrorMessage = nil
    if let pending, let coordinator = externalCoordinator {
      Task {
        _ = await coordinator.declineShare(pending: pending)
      }
    }
  }

  private func clearPendingExternalShareState() {
    activeExternalRequestID &+= 1
    activeExternalTask?.cancel()
    activeExternalTask = nil
    pendingExternalShare = nil
    pendingExternalShareCardID = nil
    isPreparingExternalShare = false
    isSendingExternalShare = false
  }

  private func applyExternalResponse(
    _ response: AskPurePTSessionResponse,
    explanation: String,
    reviewAction: MobileAskPurePTCardAction,
    to cardID: UUID
  ) {
    let provenance = MobileAskPurePTProvenance.from(source: response.source)
    let evidence = MobileAskPurePTEvidenceQuality.from(coverage: response.coverage)
    if let index = cards.firstIndex(where: { $0.id == cardID }) {
      let kind = cards[index].kind
      let summary = makeSummaryText(for: kind, response: response)
      let limitation = makeLimitationNote(for: kind, response: response)
      cards[index].summary = summary
      cards[index].observedAt = response.observedAt ?? cards[index].observedAt
      cards[index].evidenceQuality = evidence
      cards[index].limitationNote = limitation
      cards[index].facts = response.authoritativeFacts
      cards[index].explanation = explanation
      cards[index].provenance = provenance
      cards[index].reviewAction = reviewAction
      cards[index].externalProviderNote = nil
    }
    if let turnIndex = conversationTurns.firstIndex(where: { $0.card.id == cardID }) {
      let kind = conversationTurns[turnIndex].card.kind
      let summary = makeSummaryText(for: kind, response: response)
      let limitation = makeLimitationNote(for: kind, response: response)
      conversationTurns[turnIndex].card.summary = summary
      conversationTurns[turnIndex].card.observedAt =
        response.observedAt ?? conversationTurns[turnIndex].card.observedAt
      conversationTurns[turnIndex].card.evidenceQuality = evidence
      conversationTurns[turnIndex].card.limitationNote = limitation
      conversationTurns[turnIndex].card.facts = response.authoritativeFacts
      conversationTurns[turnIndex].card.explanation = explanation
      conversationTurns[turnIndex].card.provenance = provenance
      conversationTurns[turnIndex].card.reviewAction = reviewAction
      conversationTurns[turnIndex].card.externalProviderNote = nil
    }
  }

  private func updateExternalNote(_ note: String, for cardID: UUID) {
    if let index = cards.firstIndex(where: { $0.id == cardID }) {
      cards[index].externalProviderNote = note
    }
    if let turnIndex = conversationTurns.firstIndex(where: { $0.card.id == cardID }) {
      conversationTurns[turnIndex].card.externalProviderNote = note
    }
  }

  private func ensureExternalCoordinator(
    for scope: AskPurePTConversationScope
  ) -> AskPurePTExternalProviderCoordinator {
    if let externalCoordinator, externalCoordinatorScope?.matches(scope) == true {
      return externalCoordinator
    }
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: backendFactory,
      authorizedServerIDs: scope.authorizedServerIDs,
      nowProvider: nowProvider
    )
    let configStore = externalConfigStore
    let gate = externalSharingGate
    let authPolicy = AskPurePTAuthorizationPolicy(
      approvedServerIDs: { scope.authorizedServerIDs },
      externalSharingAllowed: { gate.isAllowed(configStore: configStore) }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: authPolicy,
      references: references,
      nowProvider: nowProvider
    )
    let coordinator = AskPurePTExternalProviderCoordinator(
      dispatcher: dispatcher,
      credentialStore: externalCredentialStore,
      configStore: externalConfigStore,
      httpTransport: externalHTTPTransport,
      nowProvider: nowProvider
    )
    externalCoordinator = coordinator
    externalCoordinatorScope = scope
    return coordinator
  }

  // MARK: - Private Helpers

  private func updateFallbackNoticeForAvailability() {
    if case .unavailable(let reason) = modelAvailability {
      let detail = reason.localizedDescription(locale: L10n.currentLocale)
      fallbackNotice = detail
    } else {
      fallbackNotice = nil
    }
  }

  private func updateFallbackNotice(for response: AskPurePTSessionResponse) {
    switch response.source {
    case .fallbackStructured(let reason):
      switch reason {
      case .modelUnavailable(let unavailable):
        fallbackNotice = unavailable.localizedDescription(locale: L10n.currentLocale)
      case .modelDisabled:
        fallbackNotice = AskPurePTLocalModelUnavailableReason.disabledByUser
          .localizedDescription(locale: L10n.currentLocale)
      case .modelFailed:
        fallbackNotice = L10n.string(
          "On-device model could not answer. Showing structured local results instead."
        )
      default:
        updateFallbackNoticeForAvailability()
      }
    case .localModel:
      fallbackNotice = nil
    case .externalProvider:
      fallbackNotice = nil
    }
  }

  private func ensureSession() async -> AskPurePTLocalSession {
    let scope = currentConversationScope()
    if let session {
      let existing = await session.activeScope()
      if existing.matches(scope) {
        return session
      }
      await session.changeScope(scope)
      return session
    }
    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: backendFactory,
      authorizedServerIDs: scope.authorizedServerIDs,
      nowProvider: nowProvider
    )
    let authPolicy = AskPurePTAuthorizationPolicy(
      approvedServerIDs: { scope.authorizedServerIDs },
      externalSharingAllowed: { false }
    )
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: store,
      authorization: authPolicy,
      references: references,
      nowProvider: nowProvider
    )
    let newSession = AskPurePTLocalSession(
      dispatcher: dispatcher,
      initialScope: scope,
      model: model,
      isLocalModelEnabled: modelAvailability.isAvailable,
      nowProvider: nowProvider
    )
    session = newSession
    return newSession
  }

  private func currentConversationScope() -> AskPurePTConversationScope {
    let serverScope: AskPurePTServerScope
    let authorized: Set<UUID>
    if isCombinedScope {
      let sorted = cachedScopeServerIDs.sorted { $0.uuidString < $1.uuidString }
      serverScope = sorted.isEmpty ? .active : .servers(sorted)
      authorized = cachedScopeServerIDs
    } else if let serverID = activeScopeServerID {
      serverScope = .server(serverID)
      authorized = [serverID]
    } else {
      serverScope = .active
      authorized = cachedScopeServerIDs
    }
    return AskPurePTConversationScope(
      serverScope: serverScope,
      authorizedServerIDs: authorized,
      label: activeScopeLabel
    )
  }

  private func buildCard(
    from response: AskPurePTSessionResponse,
    question: String,
    shareContext: AskPurePTFollowUpContext? = nil
  ) async -> MobileAskPurePTResultCard {
    let observedAt = response.observedAt ?? nowProvider()
    let evidence = MobileAskPurePTEvidenceQuality.from(coverage: response.coverage)
    let unitsLabel = L10n.string("bytes, B/s, seconds, ratio")
    let scopeLabel = response.scope.label.isEmpty ? activeScopeLabel : response.scope.label

    if let unsupported = response.unsupportedReason {
      return MobileAskPurePTResultCard(
        id: UUID(),
        kind: .unsupported,
        title: L10n.string("Read-Only Query Only"),
        summary: unsupported,
        serverScopeLabel: scopeLabel,
        unitsLabel: unitsLabel,
        observedAt: observedAt,
        evidenceQuality: .unavailable,
        limitationNote: L10n.string(
          "Ask PurePT cards never pause, resume, remove, add, or modify transfers."
        ),
        facts: [],
        explanation: nil,
        reviewAction: .applyStandardSearch(query: ""),
        followUpSuggestions: [],
        isReadOnly: true,
        isInvalidated: false,
        invalidationReason: nil
      )
    }

    if let clarification = response.clarificationPrompt {
      return MobileAskPurePTResultCard(
        id: UUID(),
        kind: .clarification,
        title: L10n.string("Refine Your Question"),
        summary: clarification,
        serverScopeLabel: scopeLabel,
        unitsLabel: unitsLabel,
        observedAt: observedAt,
        evidenceQuality: .incomplete,
        limitationNote: L10n.string(
          "Choose a suggested filter or use standard search when the model is unavailable."
        ),
        facts: [],
        explanation: nil,
        reviewAction: .applyStandardSearch(query: question),
        followUpSuggestions: suggestedQuestions().prefix(3).map { $0 },
        isReadOnly: true,
        isInvalidated: false,
        invalidationReason: nil
      )
    }

    let kind = classifyCardKind(from: response, question: question)
    let summary = makeSummaryText(for: kind, response: response)
    let limitation = makeLimitationNote(for: kind, response: response)
    let action = await makeReviewAction(for: kind, response: response, question: question)

    return MobileAskPurePTResultCard(
      id: UUID(),
      kind: kind,
      title: kind.badgeTitle,
      summary: summary,
      serverScopeLabel: scopeLabel,
      unitsLabel: unitsLabel,
      observedAt: observedAt,
      evidenceQuality: evidence,
      limitationNote: limitation,
      facts: response.authoritativeFacts,
      explanation: response.generatedExplanation,
      provenance: MobileAskPurePTProvenance.from(source: response.source),
      externalShareRequest: shareContext?.previousRequest,
      externalShareQuestion: shareContext?.previousQuestion,
      externalShareFollowUps: [],
      externalProviderNote: nil,
      reviewAction: action,
      followUpSuggestions: followUpSuggestions(for: kind),
      isReadOnly: true,
      isInvalidated: false,
      invalidationReason: nil
    )
  }

  private func classifyCardKind(
    from response: AskPurePTSessionResponse,
    question: String
  ) -> MobileAskPurePTCardKind {
    let lower = question.lowercased()
    if let queryType = response.authoritativeResult?.queryType {
      switch queryType {
      case .liveStatus, .listServers:
        return .transferStatus
      case .groupedDiagnostics:
        return .trackerErrors
      case .reclaimCandidates:
        return .reclaimCandidates
      case .queryTasks:
        if lower.contains("h&r") || lower.contains("hit and run") || lower.contains("protected")
          || question.contains("保护")
        {
          return .hitAndRun
        }
        if lower.contains("error") || question.contains("错误") || question.contains("报错") {
          return .trackerErrors
        }
        return .advancedFilter
      }
    }
    return .advancedFilter
  }

  private func makeSummaryText(
    for kind: MobileAskPurePTCardKind,
    response: AskPurePTSessionResponse
  ) -> String {
    let matched = response.matchedCount ?? 0
    let returned = response.returnedCount ?? 0
    switch kind {
    case .transferStatus:
      if let liveSummary = makeLiveStatusSummary(from: response) {
        return liveSummary
      }
      if let protected = response.authoritativeResult?.protectedHitAndRunCount {
        return L10n.format(
          "Observed %lld server status entries (%lld H&R protected).",
          Int64(matched),
          Int64(protected)
        )
      }
      return L10n.format("Observed %lld server status entries.", Int64(matched))
    case .trackerErrors:
      return L10n.format(
        "Found %lld matching error entries (showing %lld).",
        Int64(matched),
        Int64(returned)
      )
    case .hitAndRun:
      return L10n.format(
        "Found %lld H&R-related entries (showing %lld).",
        Int64(matched),
        Int64(returned)
      )
    case .reclaimCandidates:
      return L10n.format(
        "Identified %lld single-server reclaim candidates locally.",
        Int64(matched)
      )
    case .advancedFilter:
      return L10n.format(
        "Matched %lld transfers (showing %lld).",
        Int64(matched),
        Int64(returned)
      )
    case .clarification, .unsupported:
      return L10n.string("No changes were made.")
    }
  }

  private func makeLiveStatusSummary(from response: AskPurePTSessionResponse) -> String? {
    guard let verified = response.authoritativeResult, verified.queryType == .liveStatus else {
      return nil
    }
    let factsByKey = Dictionary(
      response.authoritativeFacts.map { ($0.key, $0.value) },
      uniquingKeysWith: { first, _ in first }
    )
    guard let download = factsByKey["download_speed"],
      let upload = factsByKey["upload_speed"],
      let safety = factsByKey["pt_safety"]
    else {
      return nil
    }
    let isChinese = L10n.currentLocale.lowercased().hasPrefix("zh")
    var parts = [
      isChinese
        ? "下载 \(download) · 上传 \(upload)"
        : "↓ \(download) · ↑ \(upload)",
      isChinese ? "PT 安全状态：\(safety)" : "PT Safety: \(safety)",
    ]
    if let protected = verified.protectedHitAndRunCount {
      parts.append(
        isChinese ? "\(protected) 个 H&R 受保护" : "\(protected) H&R protected"
      )
    }
    return parts.joined(separator: " · ")
  }

  private func makeLimitationNote(
    for kind: MobileAskPurePTCardKind,
    response: AskPurePTSessionResponse
  ) -> String? {
    var notes: [String] = []
    if kind == .reclaimCandidates {
      notes.append(
        L10n.string(
          "Estimates are computed locally. Physical storage overlap and hardlink sharing are "
            + "unknown until verified on the host; reclaim cards never delete files."
        )
      )
    }
    if response.coverage == .incomplete {
      notes.append(
        L10n.string("Some policy or tracker metadata is incomplete or unavailable.")
      )
    } else if response.coverage == .partial {
      notes.append(
        L10n.string("Results are partial or truncated; refine filters to narrow further.")
      )
    } else if response.coverage == .stale {
      notes.append(
        L10n.string("Observation is stale; refresh transfers for current state.")
      )
    }
    return notes.isEmpty ? nil : notes.joined(separator: " ")
  }

  private func makeReviewAction(
    for kind: MobileAskPurePTCardKind,
    response: AskPurePTSessionResponse,
    question: String
  ) async -> MobileAskPurePTCardAction {
    if let firstTaskLink = response.reviewLinks.first(where: { $0.destination == .taskDetail }),
      let resolved = try? await references.resolveTask(
        firstTaskLink.opaqueRef,
        authorizedServerIDs: currentConversationScope().authorizedServerIDs
      ),
      let rawTorrentID = resolved.torrentID,
      let torrentID = TorrentID(validating: rawTorrentID)
    {
      let scoped = ScopedTorrentID(serverID: resolved.serverID, torrentID: torrentID)
      if kind == .reclaimCandidates || response.matchedCount == 1 {
        return .openTask(scoped)
      }
    }

    switch kind {
    case .transferStatus:
      return .openSafety
    case .trackerErrors:
      return .openFilteredList(filter: .errors, searchText: nil)
    case .hitAndRun:
      return .openFilteredList(filter: .hitAndRun, searchText: nil)
    case .reclaimCandidates:
      return .openFilteredList(filter: .seeding, searchText: nil)
    case .advancedFilter:
      let lower = question.lowercased()
      if lower.contains("stalled") || lower.contains("downloading") || question.contains("停滞") {
        return .openFilteredList(filter: .downloading, searchText: nil)
      }
      if lower.contains("seeding") || question.contains("做种") {
        return .openFilteredList(filter: .seeding, searchText: nil)
      }
      if lower.contains("paused") || question.contains("暂停") {
        return .openFilteredList(filter: .paused, searchText: nil)
      }
      return .openFilteredList(filter: .all, searchText: nil)
    case .clarification, .unsupported:
      return .applyStandardSearch(query: question)
    }
  }
}
