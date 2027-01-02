import Foundation
import Observation
import PurePTCore
import PurePTFoundationModels

/// Thread-safe box exposing the live authorized server set to Ask PurePT guardrails.
private final class AskPurePTLiveAuthBox: @unchecked Sendable {
  private let lock = NSLock()
  private var authorizedIDs: Set<UUID> = []

  func set(_ ids: Set<UUID>) {
    lock.withLock { authorizedIDs = ids }
  }

  func current() -> Set<UUID> {
    lock.withLock { authorizedIDs }
  }
}

/// Per-turn read cache ensuring authoritative facts and local details share one RPC snapshot.
private actor AskPurePTSnapshotCachingBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind
  nonisolated var capabilities: BackendCapabilities { wrapped.capabilities }

  private let wrapped: any TorrentBackend
  private let currentTurnProvider: @Sendable () -> UInt64
  private var profile: ServerProfile
  private var cachedTurnGeneration: UInt64?
  private var cachedSession: Result<SessionConfig, any Error>?
  private var cachedStats: Result<SessionStats, any Error>?
  private var cachedAllTorrents: Result<[Torrent], any Error>?

  init(
    profile: ServerProfile,
    wrapped: any TorrentBackend,
    currentTurnProvider: @escaping @Sendable () -> UInt64
  ) {
    self.profile = profile
    self.wrapped = wrapped
    self.engineKind = wrapped.engineKind
    self.currentTurnProvider = currentTurnProvider
  }

  private func syncTurnCache() -> UInt64 {
    let current = currentTurnProvider()
    if cachedTurnGeneration != current {
      cachedTurnGeneration = current
      cachedSession = nil
      cachedStats = nil
      cachedAllTorrents = nil
    }
    return current
  }

  private func isCurrentTurn(_ turn: UInt64) -> Bool {
    currentTurnProvider() == turn
  }

  var currentProfile: ServerProfile {
    profile
  }

  var currentProfileEpoch: UInt64 {
    1
  }

  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "ask-purept-\(profile.id.uuidString)", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) {
    profile = newProfile
    let target = wrapped
    Task { await target.updateProfile(newProfile) }
  }

  func clearSession() {
    cachedSession = nil
    cachedStats = nil
    cachedAllTorrents = nil
    let target = wrapped
    Task { await target.clearSession() }
  }

  func getSession() async throws -> SessionConfig {
    let requestTurn = syncTurnCache()
    if let cachedSession { return try cachedSession.get() }
    do {
      let value = try await wrapped.getSession()
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedSession = .success(value)
      }
      return value
    } catch {
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedSession = .failure(error)
      }
      throw error
    }
  }

  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    let requestTurn = syncTurnCache()
    if let cachedSession { return try cachedSession.get() }
    do {
      let value = try await wrapped.getSession(timeout: timeout)
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedSession = .success(value)
      }
      return value
    } catch {
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedSession = .failure(error)
      }
      throw error
    }
  }

  func setSession(_ updates: SessionUpdate) async throws {
    try await wrapped.setSession(updates)
  }

  func enforcePTSafeMode() async throws {
    try await wrapped.enforcePTSafeMode()
  }

  func enforcePTSafeMode(timeout: TimeInterval) async throws {
    try await wrapped.enforcePTSafeMode(timeout: timeout)
  }

  func getSessionStats() async throws -> SessionStats {
    let requestTurn = syncTurnCache()
    if let cachedStats { return try cachedStats.get() }
    do {
      let value = try await wrapped.getSessionStats()
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedStats = .success(value)
      }
      return value
    } catch {
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedStats = .failure(error)
      }
      throw error
    }
  }

  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    let requestTurn = syncTurnCache()
    if let cachedStats { return try cachedStats.get() }
    do {
      let value = try await wrapped.getSessionStats(timeout: timeout)
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedStats = .success(value)
      }
      return value
    } catch {
      if isCurrentTurn(requestTurn) {
        cachedTurnGeneration = requestTurn
        cachedStats = .failure(error)
      }
      throw error
    }
  }

  func getTransferSpeeds(timeout: TimeInterval) async throws -> SessionTransferSpeeds {
    try await wrapped.getTransferSpeeds(timeout: timeout)
  }

  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
    try await wrapped.getFleetTorrentSummaries(timeout: timeout)
  }

  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    try await wrapped.getFleetTelemetry(timeout: timeout)
  }

  func portTest() async throws -> Bool {
    try await wrapped.portTest()
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    try await wrapped.getFreeSpace(path: path)
  }

  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    if ids == nil && !includeFiles && !includePeers && !includePieces {
      let requestTurn = syncTurnCache()
      if let cachedAllTorrents { return try cachedAllTorrents.get() }
      do {
        let value = try await wrapped.getTorrents(
          ids: nil,
          includeFiles: false,
          includeFileStats: includeFileStats,
          includePeers: false,
          includePieces: false
        )
        if isCurrentTurn(requestTurn) {
          cachedTurnGeneration = requestTurn
          cachedAllTorrents = .success(value)
        }
        return value
      } catch {
        if isCurrentTurn(requestTurn) {
          cachedTurnGeneration = requestTurn
          cachedAllTorrents = .failure(error)
        }
        throw error
      }
    }
    return try await wrapped.getTorrents(
      ids: ids,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats,
      includePeers: includePeers,
      includePieces: includePieces
    )
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    try await wrapped.getRecentlyActiveTorrents()
  }

  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    try await wrapped.getTorrentDelta(
      target: target,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats,
      includePeers: includePeers,
      includePieces: includePieces
    )
  }

  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    try await wrapped.getTorrentFileLists(ids: ids)
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    try await wrapped.addTorrent(
      metainfoBase64: metainfoBase64,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      filesUnwanted: filesUnwanted,
      canSubmit: canSubmit
    )
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    try await wrapped.addTorrent(
      filenameOrMagnet: filenameOrMagnet,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      canSubmit: canSubmit
    )
  }

  func startTorrents(ids: [TorrentID]?) async throws {
    try await wrapped.startTorrents(ids: ids)
  }

  func stopTorrents(ids: [TorrentID]?) async throws {
    try await wrapped.stopTorrents(ids: ids)
  }

  func verifyTorrents(ids: [TorrentID]) async throws {
    try await wrapped.verifyTorrents(ids: ids)
  }

  func reannounceTorrents(ids: [TorrentID]) async throws {
    try await wrapped.reannounceTorrents(ids: ids)
  }

  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    try await wrapped.removeTorrents(ids: ids, deleteLocalData: deleteLocalData)
  }

  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    try await wrapped.setFilesWanted(torrentID: torrentID, fileIndices: fileIndices, wanted: wanted)
  }

  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    try await wrapped.setFilesPriority(
      torrentID: torrentID,
      fileIndices: fileIndices,
      priority: priority
    )
  }

  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    try await wrapped.setTorrentSeedingLimits(ids: ids, update: update)
  }

  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    try await wrapped.setTorrentLabels(ids: ids, labels: labels)
  }

  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    try await wrapped.setLocation(ids: ids, location: location, move: move)
  }

  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    try await wrapped.setTorrentBandwidth(ids: ids, update: update)
  }

  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    try await wrapped.moveTorrentQueue(ids: ids, action: action)
  }

  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
    try await wrapped.setTorrentTrackers(ids: ids, update: update)
  }

  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    try await wrapped.updateTorrentTrackers(
      ids: ids,
      trackerList: trackerList,
      fallbackUpdate: fallbackUpdate,
      preferTrackerList: preferTrackerList
    )
  }
}

/// Tracks the active turn generation so cached backend snapshots expire between turns.
private final class AskPurePTPerTurnBackendPool: @unchecked Sendable {
  private let lock = NSLock()
  private let baseFactory: @Sendable (ServerProfile) -> any TorrentBackend
  private var turnGeneration: UInt64 = 0

  init(baseFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend) {
    self.baseFactory = baseFactory
  }

  func backend(for profile: ServerProfile) -> any TorrentBackend {
    AskPurePTSnapshotCachingBackend(
      profile: profile,
      wrapped: baseFactory(profile),
      currentTurnProvider: { self.currentTurn() }
    )
  }

  func reset() {
    lock.withLock { turnGeneration &+= 1 }
  }

  private func currentTurn() -> UInt64 {
    lock.withLock { turnGeneration }
  }
}

/// Manages Ask PurePT conversation state, scope resets, cancellation, and local ref resolution.
@MainActor
@Observable
final class AskPurePTStore {
  private static let localModelEnabledDefaultsKey = "askPurePT.localModelEnabled"

  private struct SessionEntry {
    let scope: AskPurePTConversationScope
    let session: AskPurePTLocalSession
    let registry: AskPurePTReferenceRegistry
    let backendPool: AskPurePTPerTurnBackendPool
    let queryService: AskPurePTQueryService
  }

  var scopeChoice: AskPurePTScopeChoice = .activeServer
  var draftQuestion: String = ""
  var turns: [AskPurePTTurn] = []
  var isQueryInFlight: Bool = false
  var lastErrorMessage: String?
  var statusNotice: String?
  var isLocalModelEnabled: Bool {
    didSet {
      userDefaults.set(isLocalModelEnabled, forKey: Self.localModelEnabledDefaultsKey)
      if let entry = activeSessionEntry {
        let enabled = isLocalModelEnabled
        Task {
          await entry.session.setLocalModelEnabled(enabled)
        }
      }
    }
  }

  /// Current runtime availability reported by the configured local model adapter.
  private(set) var modelAvailability: AskPurePTLocalModelAvailability

  @ObservationIgnored private let userDefaults: UserDefaults
  @ObservationIgnored private let profileStore: PurePTStore
  @ObservationIgnored private let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  @ObservationIgnored private let modelProvider: @Sendable () -> any AskPurePTLocalModelProtocol
  @ObservationIgnored private let nowProvider: @Sendable () -> Date
  @ObservationIgnored private let errorDictionary: TrackerErrorDictionary
  @ObservationIgnored private let authorizedProfilesProvider: @MainActor () -> [ServerProfile]
  @ObservationIgnored private let activeProfileIDProvider: @MainActor () -> UUID
  @ObservationIgnored private let liveAuthBox = AskPurePTLiveAuthBox()
  @ObservationIgnored private var activeSessionEntry: SessionEntry?
  @ObservationIgnored private var activeQueryTask: Task<Void, Never>?
  @ObservationIgnored private var generation: UInt64 = 0

  /// Creates a store wired to PurePT's isolated persistence and profile selection.
  init(
    userDefaults: UserDefaults,
    profileStore: PurePTStore,
    authorizedProfilesProvider: @escaping @MainActor () -> [ServerProfile],
    activeProfileIDProvider: @escaping @MainActor () -> UUID,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend = {
      TorrentBackendFactory.makeBackend(profile: $0)
    },
    modelProvider: @escaping @Sendable () -> any AskPurePTLocalModelProtocol = {
      AppleFoundationModelsAdapterFactory.makeDefault()
    },
    errorDictionary: TrackerErrorDictionary = .shared,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.userDefaults = userDefaults
    self.profileStore = profileStore
    self.authorizedProfilesProvider = authorizedProfilesProvider
    self.activeProfileIDProvider = activeProfileIDProvider
    self.backendFactory = backendFactory
    self.modelProvider = modelProvider
    self.errorDictionary = errorDictionary
    self.nowProvider = nowProvider
    if userDefaults.object(forKey: Self.localModelEnabledDefaultsKey) != nil {
      self.isLocalModelEnabled = userDefaults.bool(forKey: Self.localModelEnabledDefaultsKey)
    } else {
      self.isLocalModelEnabled = true
    }
    self.modelAvailability = modelProvider().availability
    syncLiveAuthorization()
  }

  /// Refreshes local model availability metadata without starting a query.
  func refreshModelAvailability() {
    modelAvailability = modelProvider().availability
  }

  /// Synchronizes the thread-safe authorized server snapshot with live profiles.
  func syncLiveAuthorization() {
    let ids = Set(authorizedProfilesProvider().map(\.id))
    liveAuthBox.set(ids)
  }

  /// Builds the explicit conversation scope matching the current picker selection.
  func currentConversationScope() -> AskPurePTConversationScope {
    let profiles = authorizedProfilesProvider()
    let activeID = activeProfileIDProvider()
    let authorizedIDs = Set(profiles.map(\.id))
    liveAuthBox.set(authorizedIDs)

    switch scopeChoice {
    case .activeServer:
      let activeProfile = profiles.first(where: { $0.id == activeID })
      let label: String
      if let activeProfile {
        let safeName = SensitiveTextRedactor.redactSensitiveText(activeProfile.name)
        label = safeName.isEmpty ? L10n.string("Active Server") : safeName
      } else {
        label = L10n.string("Active Server")
      }
      return AskPurePTConversationScope(
        serverScope: activeProfile.map { .server($0.id) } ?? .active,
        authorizedServerIDs: activeProfile.map { [$0.id] } ?? authorizedIDs,
        label: label
      )
    case .allAuthorized:
      let count = authorizedIDs.count
      let label = L10n.format("All Authorized Servers (%lld)", count)
      return AskPurePTConversationScope(
        serverScope: .allAuthorized,
        authorizedServerIDs: authorizedIDs,
        label: label
      )
    case .server(let serverID):
      if let profile = profiles.first(where: { $0.id == serverID }) {
        let safeName = SensitiveTextRedactor.redactSensitiveText(profile.name)
        return AskPurePTConversationScope(
          serverScope: .server(serverID),
          authorizedServerIDs: [serverID],
          label: safeName.isEmpty ? L10n.string("Selected Server") : safeName
        )
      }
      return AskPurePTConversationScope(
        serverScope: .server(serverID),
        authorizedServerIDs: [],
        label: L10n.string("Unavailable Server")
      )
    }
  }

  /// Returns ordinary structured filter presets available regardless of model status.
  func fallbackFilters(locale: String = L10n.currentLocale) -> [AskPurePTFallbackFilter] {
    let scope = currentConversationScope()
    return AskPurePTLocalFallbackPlanner.defaultFallbackFilters(
      scope: scope.serverScope,
      locale: locale
    )
  }

  /// Returns localized suggested starter questions for the current UI locale.
  func suggestedQuestions(locale: String = L10n.currentLocale) -> [AskPurePTSuggestedQuestion] {
    AskPurePTSuggestedQuestion.defaults(locale: locale)
  }

  /// Changes the selected scope and resets conversation state and opaque refs.
  func setScopeChoice(_ newChoice: AskPurePTScopeChoice) {
    guard newChoice != scopeChoice else { return }
    scopeChoice = newChoice
    resetConversation(clearDraft: false, reason: L10n.string("Conversation reset for new scope."))
  }

  /// Synchronizes scope when the active server changes in the main window.
  func handleActiveServerChanged() {
    syncLiveAuthorization()
    guard scopeChoice == .activeServer else { return }
    resetConversation(
      clearDraft: false,
      reason: L10n.string("Conversation reset after server switch.")
    )
  }

  /// Revokes authorization immediately when a server profile is deleted.
  func handleProfileDeleted(_ deletedID: UUID) {
    syncLiveAuthorization()
    if let entry = activeSessionEntry {
      let registry = entry.registry
      Task {
        await registry.revokeServer(deletedID)
      }
    }
    if scopeChoice == .server(deletedID) {
      scopeChoice = .activeServer
      resetConversation(
        clearDraft: false,
        reason: L10n.string("Conversation reset after server removal.")
      )
    } else if scopeChoice == .allAuthorized {
      resetConversation(
        clearDraft: false,
        reason: L10n.string("Conversation reset after server removal.")
      )
    }
  }

  /// Cancels any active in-flight query without overwriting previous completed turns.
  func cancelActiveQuery() {
    guard isQueryInFlight || activeQueryTask != nil else { return }
    generation &+= 1
    activeQueryTask?.cancel()
    activeQueryTask = nil
    isQueryInFlight = false
    statusNotice = L10n.string("Query cancelled.")
  }

  /// Clears conversation turns, draft input, errors, notices, and cached opaque refs.
  func clearConversation() {
    resetConversation(clearDraft: true, reason: nil)
  }

  /// Submits a natural-language question or follow-up filter in the current scope.
  func submitQuestion(_ rawQuestion: String? = nil, locale: String = L10n.currentLocale) {
    let question = (rawQuestion ?? draftQuestion).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty else {
      lastErrorMessage = L10n.string("Enter a question or select a filter preset.")
      return
    }
    draftQuestion = question
    startTurn(question: question, fallbackFilter: nil, locale: locale)
  }

  /// Executes an ordinary structured filter preset without invoking any model.
  func applyFallbackFilter(
    _ filter: AskPurePTFallbackFilter,
    locale: String = L10n.currentLocale
  ) {
    startTurn(question: filter.title, fallbackFilter: filter, locale: locale)
  }

  /// Waits for any currently running query task to finish (useful in tests).
  func waitForActiveQuery() async {
    await activeQueryTask?.value
  }

  /// Resolves an opaque task reference locally against currently authorized servers.
  func resolveTaskReference(_ opaqueRef: String) async throws -> AskPurePTResolvedTarget {
    syncLiveAuthorization()
    let authorizedIDs = liveAuthBox.current()
    guard let registry = activeSessionEntry?.registry else {
      throw AskPurePTGuardError.invalidReference(opaqueRef)
    }
    return try await registry.resolveTask(
      opaqueRef,
      authorizedServerIDs: authorizedIDs
    )
  }

  /// Resolves an opaque server reference locally against currently authorized servers.
  func resolveServerReference(_ opaqueRef: String) async throws -> UUID {
    syncLiveAuthorization()
    let authorizedIDs = liveAuthBox.current()
    guard let registry = activeSessionEntry?.registry else {
      throw AskPurePTGuardError.invalidReference(opaqueRef)
    }
    return try await registry.resolveServer(
      opaqueRef,
      authorizedServerIDs: authorizedIDs
    )
  }

  // MARK: - Private Execution

  private func resetConversation(clearDraft: Bool, reason: String?) {
    generation &+= 1
    activeQueryTask?.cancel()
    activeQueryTask = nil
    isQueryInFlight = false
    turns = []
    lastErrorMessage = nil
    statusNotice = reason
    if clearDraft {
      draftQuestion = ""
    }
    // Each session owns an isolated registry so revoking the old one cannot affect new turns.
    if let oldEntry = activeSessionEntry {
      activeSessionEntry = nil
      Task {
        await oldEntry.session.endSession()
        await oldEntry.registry.revokeAll()
      }
    }
  }

  private func startTurn(
    question: String,
    fallbackFilter: AskPurePTFallbackFilter?,
    locale: String
  ) {
    activeQueryTask?.cancel()
    generation &+= 1
    let turnGeneration = generation
    isQueryInFlight = true
    lastErrorMessage = nil
    statusNotice = nil
    modelAvailability = modelProvider().availability

    let scope = currentConversationScope()
    let entry = ensureSession(for: scope)
    // Reset cached backend reads so this turn takes one fresh observation per server.
    entry.backendPool.reset()
    let safeQuestion = SensitiveTextRedactor.redactSensitiveText(question)
    let enabled = isLocalModelEnabled
    let authBox = liveAuthBox

    activeQueryTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await entry.session.setLocalModelEnabled(enabled)
      let response: AskPurePTSessionResponse
      if let fallbackFilter {
        response = await entry.session.applyFallbackFilter(fallbackFilter, locale: locale)
      } else {
        response = await entry.session.ask(question, locale: locale)
      }

      guard !Task.isCancelled, self.generation == turnGeneration else {
        return
      }

      let followUpContext = await entry.session.currentFollowUpContext()
      let localDetailBundle = await self.loadLocalDetails(
        for: response,
        followUpContext: followUpContext,
        scope: scope,
        queryService: entry.queryService,
        referenceRegistry: entry.registry,
        authBox: authBox,
        locale: locale
      )

      guard !Task.isCancelled, self.generation == turnGeneration else {
        return
      }

      let notice: String?
      if let detailError = localDetailBundle.errorMessage {
        notice = detailError
      } else if case .fallbackStructured(reason: .cancelled) = response.source {
        notice = L10n.string("Query cancelled.")
      } else {
        notice = nil
      }

      let turn = AskPurePTTurn(
        id: UUID(),
        question: safeQuestion,
        createdAt: self.nowProvider(),
        response: response,
        localDetail: localDetailBundle.detail,
        serverFailures: localDetailBundle.failures,
        notice: notice
      )
      self.turns.append(turn)
      if fallbackFilter == nil {
        self.draftQuestion = ""
      }
      self.isQueryInFlight = false
      self.activeQueryTask = nil
    }
  }

  private func ensureSession(for scope: AskPurePTConversationScope) -> SessionEntry {
    if let existing = activeSessionEntry {
      if existing.scope.matches(scope) {
        return existing
      }
      // Scope changed (e.g., profiles added/removed under .allAuthorized): reset cleanly.
      turns = []
      statusNotice = L10n.string("Conversation reset for new scope.")
      activeSessionEntry = nil
      Task {
        await existing.session.endSession()
        await existing.registry.revokeAll()
      }
    }

    let backendPool = AskPurePTPerTurnBackendPool(baseFactory: backendFactory)
    let scopedAuthorizedIDs = scope.authorizedServerIDs
    let queryService = AskPurePTQueryService(
      store: profileStore,
      backendFactory: { profile in backendPool.backend(for: profile) },
      errorDictionary: errorDictionary,
      authorizedServerIDs: scopedAuthorizedIDs,
      nowProvider: nowProvider
    )
    let authBox = liveAuthBox
    let policy = AskPurePTAuthorizationPolicy(
      approvedServerIDs: {
        scopedAuthorizedIDs.intersection(authBox.current())
      },
      externalSharingAllowed: { false }
    )
    let registry = AskPurePTReferenceRegistry()
    let dispatcher = AskPurePTGuardedDispatcher(
      queryService: queryService,
      store: profileStore,
      authorization: policy,
      references: registry,
      nowProvider: nowProvider
    )
    let session = AskPurePTLocalSession(
      dispatcher: dispatcher,
      initialScope: scope,
      model: modelProvider(),
      isLocalModelEnabled: isLocalModelEnabled,
      nowProvider: nowProvider
    )
    let entry = SessionEntry(
      scope: scope,
      session: session,
      registry: registry,
      backendPool: backendPool,
      queryService: queryService
    )
    activeSessionEntry = entry
    return entry
  }

  private struct LocalDetailBundle: Sendable {
    let detail: AskPurePTLocalDetailSnapshot?
    let failures: [AskPurePTServerFailure]
    let errorMessage: String?
  }

  private func loadLocalDetails(
    for response: AskPurePTSessionResponse,
    followUpContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    queryService: AskPurePTQueryService,
    referenceRegistry: AskPurePTReferenceRegistry,
    authBox: AskPurePTLiveAuthBox,
    locale: String
  ) async -> LocalDetailBundle {
    guard let verified = response.authoritativeResult,
      let request = followUpContext?.previousRequest
    else {
      return LocalDetailBundle(detail: nil, failures: [], errorMessage: nil)
    }

    let approvedNow = scope.authorizedServerIDs.intersection(authBox.current())
    guard !approvedNow.isEmpty else {
      return LocalDetailBundle(
        detail: nil,
        failures: [],
        errorMessage: L10n.string("Authorized servers changed before results could be loaded.")
      )
    }

    do {
      switch verified.queryType {
      case .listServers:
        let result = try queryService.listAuthorizedServers(
          scope: scope.serverScope,
          limit: request.limit
        )
        var items: [AskPurePTLinkedTarget] = []
        for server in result.payload where approvedNow.contains(server.serverID) {
          let opaqueRef = await referenceRegistry.opaqueServerRef(for: server.serverID)
          let subtitle = "\(server.engine.displayName) · \(server.address)"
          items.append(
            AskPurePTLinkedTarget(
              opaqueRef: opaqueRef,
              destination: .serverOverview,
              serverID: server.serverID,
              serverName: server.name,
              torrentID: nil,
              displayTitle: server.name,
              subtitle: SensitiveTextRedactor.redactSensitiveText(subtitle),
              statusTag: server.isActive ? L10n.string("Active") : nil,
              hasError: false
            )
          )
        }
        return LocalDetailBundle(
          detail: .servers(items),
          failures: result.serverFailures,
          errorMessage: nil
        )

      case .liveStatus:
        let result = try await queryService.getLiveStatus(
          scope: scope.serverScope,
          limit: request.limit
        )
        let approvedAfter = scope.authorizedServerIDs.intersection(authBox.current())
        var statuses: [AskPurePTLiveStatusPresentation] = []
        for item in result.payload where approvedAfter.contains(item.serverID) {
          let opaqueRef = await referenceRegistry.opaqueServerRef(for: item.serverID)
          statuses.append(
            AskPurePTLiveStatusPresentation(
              opaqueRef: opaqueRef,
              serverID: item.serverID,
              serverName: item.serverName,
              engine: item.engine,
              availability: item.availability,
              observedAt: item.observedAt,
              ptSafetyStatus: item.ptSafetyStatus,
              unsafeProtocols: item.unsafeProtocols,
              isTurtleModeEnabled: item.isTurtleModeEnabled,
              uploadSpeedBytesPerSecond: item.uploadSpeedBytesPerSecond,
              downloadSpeedBytesPerSecond: item.downloadSpeedBytesPerSecond,
              activeTaskCount: item.activeTaskCount,
              seedingTaskCount: item.seedingTaskCount,
              pausedTaskCount: item.pausedTaskCount,
              totalTaskCount: item.totalTaskCount,
              errorTaskCount: item.errorTaskCount,
              hitAndRunRuleStatus: item.hitAndRunRuleStatus,
              protectedHitAndRunCount: item.protectedHitAndRunCount,
              topHitAndRunTimers: item.topHitAndRunTimers
            )
          )
        }
        return LocalDetailBundle(
          detail: .liveStatus(statuses),
          failures: result.serverFailures,
          errorMessage: nil
        )

      case .queryTasks:
        let effectiveFilter: AskPurePTTaskFilter
        if let rawFilter = request.filter {
          effectiveFilter = AskPurePTTaskFilter(
            tracker: rawFilter.tracker,
            status: rawFilter.status,
            hasError: rawFilter.hasError,
            hitAndRunStatus: rawFilter.hitAndRunStatus,
            minSizeBytes: rawFilter.minSizeBytes,
            maxSizeBytes: rawFilter.maxSizeBytes,
            search: rawFilter.search,
            limit: min(request.limit, rawFilter.limit)
          )
        } else {
          effectiveFilter = AskPurePTTaskFilter(limit: request.limit)
        }
        let result = try await queryService.queryTasks(
          scope: scope.serverScope,
          filter: effectiveFilter
        )
        let approvedAfter = scope.authorizedServerIDs.intersection(authBox.current())
        var items: [AskPurePTLinkedTarget] = []
        for task in result.payload where approvedAfter.contains(task.serverID) {
          let opaqueRef = await referenceRegistry.opaqueTaskRef(
            serverID: task.serverID,
            torrentID: task.torrentID
          )
          let progressPct = Int((task.progress * 100).rounded())
          var subtitleParts = [
            task.serverName,
            "\(progressPct)%",
          ]
          if let host = task.trackerHosts.first, !host.isEmpty {
            subtitleParts.append(host)
          }
          if let hnrSummary = task.hitAndRunRemainingSummary, !hnrSummary.isEmpty {
            subtitleParts.append("H&R \(hnrSummary)")
          } else if task.hitAndRunRuleStatus == .unknown {
            subtitleParts.append(L10n.string("H&R unverified"))
          }
          if let errorMsg = task.errorMessage, !errorMsg.isEmpty {
            subtitleParts.append(errorMsg)
          }
          let subtitle = SensitiveTextRedactor.redactSensitiveText(
            subtitleParts.joined(separator: " · ")
          )
          items.append(
            AskPurePTLinkedTarget(
              opaqueRef: opaqueRef,
              destination: .taskDetail,
              serverID: task.serverID,
              serverName: task.serverName,
              torrentID: task.torrentID,
              displayTitle: SensitiveTextRedactor.redactSensitiveText(task.name),
              subtitle: subtitle,
              statusTag: task.status,
              hasError: task.hasError
            )
          )
        }
        return LocalDetailBundle(
          detail: .tasks(items),
          failures: result.serverFailures,
          errorMessage: nil
        )

      case .groupedDiagnostics:
        let result = try await queryService.getGroupedDiagnostics(
          scope: scope.serverScope,
          locale: request.locale ?? locale,
          limit: request.limit
        )
        let approvedAfter = scope.authorizedServerIDs.intersection(authBox.current())
        var groups: [AskPurePTErrorGroupPresentation] = []
        for group in result.payload {
          var samples: [AskPurePTLinkedTarget] = []
          for sample in group.sampleTasks where approvedAfter.contains(sample.serverID) {
            let opaqueRef = await referenceRegistry.opaqueTaskRef(
              serverID: sample.serverID,
              torrentID: sample.torrentID
            )
            let subtitle = SensitiveTextRedactor.redactSensitiveText(
              "\(sample.serverName) · \(sample.redactedErrorMessage)"
            )
            samples.append(
              AskPurePTLinkedTarget(
                opaqueRef: opaqueRef,
                destination: .taskDetail,
                serverID: sample.serverID,
                serverName: sample.serverName,
                torrentID: sample.torrentID,
                displayTitle: SensitiveTextRedactor.redactSensitiveText(sample.torrentName),
                subtitle: subtitle,
                statusTag: "error",
                hasError: true
              )
            )
          }
          groups.append(
            AskPurePTErrorGroupPresentation(
              groupKey: group.groupKey,
              isVerifiedDictionaryMatch: group.matchedEntryID != nil,
              title: SensitiveTextRedactor.redactSensitiveText(group.title),
              category: group.category,
              likelyCauseExplanation: group.explanation.map {
                SensitiveTextRedactor.redactSensitiveText($0)
              },
              recommendedAction: group.recommendedAction.map {
                SensitiveTextRedactor.redactSensitiveText($0)
              },
              affectedTaskCount: group.affectedTaskCount,
              sampleTargets: samples
            )
          )
        }
        return LocalDetailBundle(
          detail: .diagnostics(groups),
          failures: result.serverFailures,
          errorMessage: nil
        )

      case .reclaimCandidates:
        let result = try await queryService.getReclaimCandidates(
          scope: scope.serverScope,
          criteria: request.reclaimCriteria ?? ReclaimCriteria(),
          sortBy: request.reclaimSortBy ?? .score,
          ascending: request.reclaimAscending ?? false,
          limit: request.limit
        )
        let approvedAfter = scope.authorizedServerIDs.intersection(authBox.current())
        var items: [AskPurePTLinkedTarget] = []
        for candidate in result.payload.candidates
        where approvedAfter.contains(candidate.serverID) {
          let opaqueRef = await referenceRegistry.opaqueTaskRef(
            serverID: candidate.serverID,
            torrentID: candidate.torrentID
          )
          let sizeText = ByteCountFormatter.string(
            fromByteCount: candidate.reclaimableBytes,
            countStyle: .file
          )
          var subtitleParts = [candidate.serverName, sizeText]
          if let host = candidate.trackerHost, !host.isEmpty {
            subtitleParts.append(host)
          }
          if candidate.hasProtectedCrossSeedSibling {
            subtitleParts.append(L10n.string("Protected sibling"))
          }
          items.append(
            AskPurePTLinkedTarget(
              opaqueRef: opaqueRef,
              destination: .taskDetail,
              serverID: candidate.serverID,
              serverName: candidate.serverName,
              torrentID: candidate.torrentID,
              displayTitle: SensitiveTextRedactor.redactSensitiveText(candidate.torrentName),
              subtitle: SensitiveTextRedactor.redactSensitiveText(
                subtitleParts.joined(separator: " · ")
              ),
              statusTag: nil,
              hasError: false
            )
          )
        }
        return LocalDetailBundle(
          detail: .reclaim(items),
          failures: result.serverFailures,
          errorMessage: nil
        )
      }
    } catch {
      let safeMessage = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return LocalDetailBundle(
        detail: nil,
        failures: [],
        errorMessage: safeMessage
      )
    }
  }
}
