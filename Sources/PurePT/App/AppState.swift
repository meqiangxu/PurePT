import AppKit
import Foundation
import Observation
import SwiftUI

enum TorrentFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
  case all = "All"
  case active = "Active"
  case downloading = "Downloading"
  case seeding = "Seeding"
  case hitAndRun = "H&R Protected"
  case paused = "Paused"
  case errors = "Errors"

  var id: String { rawValue }

  var symbolName: String {
    switch self {
    case .all: return "tray.full"
    case .active: return "bolt.fill"
    case .downloading: return "arrow.down.circle"
    case .seeding: return "arrow.up.circle"
    case .hitAndRun: return "clock.badge.exclamationmark"
    case .paused: return "pause.circle"
    case .errors: return "exclamationmark.triangle"
    }
  }

  func matches(_ torrent: Torrent, policy: HitAndRunPolicy) -> Bool {
    switch self {
    case .all:
      return true
    case .active:
      return torrent.isActive
    case .downloading:
      return torrent.status.isDownloadingGroup
    case .seeding:
      return torrent.status.isSeedingGroup
    case .hitAndRun:
      return policy.evaluate(for: torrent).isProtected
    case .paused:
      return torrent.status.isPaused
    case .errors:
      return torrent.hasError
    }
  }
}

enum TorrentSortOption: String, CaseIterable, Identifiable, Hashable, Sendable {
  case addedDate = "Added Date"
  case name = "Name"
  case seedingTime = "Seeding Time"
  case uploadSpeed = "Upload Speed"
  case downloadSpeed = "Download Speed"
  case ratio = "Share Ratio"
  case size = "Size"

  var id: String { rawValue }

  var defaultAscending: Bool {
    switch self {
    case .name: return true
    case .addedDate, .seedingTime, .uploadSpeed, .downloadSpeed, .ratio, .size: return false
    }
  }
}

enum PendingPauseConfirmation: Identifiable, Equatable, Sendable {
  case single(Torrent)
  case all(protectedCount: Int)

  var id: String {
    switch self {
    case .single(let torrent): return "single-\(torrent.id)"
    case .all: return "all"
    }
  }
}

enum ConnectionState: Equatable, Sendable {
  case connecting
  case connected
  case disconnected(String)

  var isConnected: Bool {
    if case .connected = self { return true }
    return false
  }

  var errorMessage: String? {
    if case .disconnected(let message) = self { return message }
    return nil
  }
}

enum PortReachability: Equatable, Sendable {
  case unknown
  case testing
  case open
  case closed
  case failed(String)

  var isTesting: Bool {
    if case .testing = self { return true }
    return false
  }
}

struct ActionNotice: Identifiable, Equatable, Sendable {
  enum Style: Equatable, Sendable {
    case info
    case success
    case warning
    case error
  }

  let id = UUID()
  let message: String
  let style: Style
}

@Observable
@MainActor
final class AppState {
  // MARK: - Persisted Settings
  var profiles: [ServerProfile] {
    didSet { persistProfiles() }
  }

  var selectedProfileID: UUID {
    didSet {
      userDefaults.set(selectedProfileID.uuidString, forKey: Keys.selectedProfileID)
    }
  }

  var pollingInterval: Double {
    didSet {
      let clamped = min(max(pollingInterval, 0.5), 30.0)
      if clamped != pollingInterval {
        pollingInterval = clamped
        return
      }
      userDefaults.set(pollingInterval, forKey: Keys.pollingInterval)
    }
  }

  var pausePollingInBackground: Bool {
    didSet {
      userDefaults.set(pausePollingInBackground, forKey: Keys.pausePollingInBackground)
    }
  }

  var ptSafeModeEnabled: Bool {
    didSet {
      userDefaults.set(ptSafeModeEnabled, forKey: Keys.ptSafeModeEnabled)
      if ptSafeModeEnabled && connectionState.isConnected {
        Task { await enforcePTSafeModeIfNeeded(announceIfChanged: true) }
      }
    }
  }

  var confirmBeforeDelete: Bool {
    didSet {
      userDefaults.set(confirmBeforeDelete, forKey: Keys.confirmBeforeDelete)
    }
  }

  var hitAndRunPolicy: HitAndRunPolicy {
    didSet {
      persistHitAndRunPolicy()
      rebuildHitAndRunEvaluations()
    }
  }

  // MARK: - Live Daemon State
  var connectionState: ConnectionState = .connecting
  var torrents: [Torrent] = [] {
    didSet { rebuildHitAndRunEvaluations() }
  }
  var sessionStats: SessionStats?
  var sessionConfig: SessionConfig?
  var portReachability: PortReachability = .unknown
  var lastPortTestedAt: Date?
  var selectedTorrentPeers: [TorrentPeer] = []
  var localDaemonStatus: DaemonManager.LocalDaemonStatus = .unknown
  var isStartingLocalDaemon: Bool = false
  var isRefreshing: Bool = false
  var lastUpdatedAt: Date?

  // MARK: - UI State
  var selectedFilter: TorrentFilter = .all
  var searchQuery: String = ""
  var sortOption: TorrentSortOption = .addedDate
  var sortAscending: Bool = false
  var selectedTorrentID: Int? {
    didSet {
      if selectedTorrentID != oldValue {
        selectedTorrentPeers = []
        if isInspectorPresented, selectedTorrentID != nil {
          Task { await refreshSelectedTorrentPeers() }
        }
      }
    }
  }
  var isInspectorPresented: Bool = false {
    didSet {
      if isInspectorPresented, selectedTorrentID != nil {
        Task { await refreshSelectedTorrentPeers() }
      }
    }
  }
  var isAddTorrentSheetPresented: Bool = false
  var pendingTorrentFileURL: URL?
  var pendingMagnetURL: String?
  var torrentPendingRemoval: Torrent?
  var pendingPauseConfirmation: PendingPauseConfirmation?
  var actionNotice: ActionNotice?
  var isAppActive: Bool = true

  // MARK: - Private Infrastructure
  private let client: TransmissionRPCClient
  private let userDefaults: UserDefaults
  private var pollingTask: Task<Void, Never>?
  private var portTestTask: Task<Void, Never>?
  private var noticeDismissTask: Task<Void, Never>?
  private var connectionEpoch: Int = 0
  private var pollTickCount: Int = 0
  private var portTestGeneration: Int = 0
  private var lastTestedPeerPort: Int?
  private var nonTestingPortReachability: PortReachability = .unknown
  private var hitAndRunEvaluationsByID: [Int: HitAndRunEvaluation] = [:]
  private var cachedProtectedTorrentCount: Int = 0
  private var activeObservers: [NSObjectProtocol] = []

  private enum Keys {
    static let profiles = "PurePT.serverProfiles"
    static let selectedProfileID = "PurePT.selectedProfileID"
    static let pollingInterval = "PurePT.pollingInterval"
    static let pausePollingInBackground = "PurePT.pausePollingInBackground"
    static let ptSafeModeEnabled = "PurePT.ptSafeModeEnabled"
    static let confirmBeforeDelete = "PurePT.confirmBeforeDelete"
    static let hitAndRunPolicy = "PurePT.hitAndRunPolicy"
  }

  init(
    profiles: [ServerProfile]? = nil,
    selectedProfileID: UUID? = nil,
    transport: (any RPCTransport)? = nil,
    userDefaults: UserDefaults = .standard,
    autoStartPolling: Bool = true
  ) {
    self.userDefaults = userDefaults
    let loadedProfiles =
      if let profiles, !profiles.isEmpty {
        profiles
      } else {
        Self.loadProfiles(from: userDefaults)
      }
    self.profiles = loadedProfiles

    let savedID =
      selectedProfileID
      ?? userDefaults.string(forKey: Keys.selectedProfileID).flatMap(UUID.init(uuidString:))
    let resolvedProfileID: UUID
    if let savedID, loadedProfiles.contains(where: { $0.id == savedID }) {
      resolvedProfileID = savedID
    } else {
      resolvedProfileID = loadedProfiles[0].id
    }
    self.selectedProfileID = resolvedProfileID

    let storedInterval = userDefaults.object(forKey: Keys.pollingInterval) as? Double
    self.pollingInterval = storedInterval ?? 1.5

    self.pausePollingInBackground =
      userDefaults.object(forKey: Keys.pausePollingInBackground) as? Bool ?? false
    self.ptSafeModeEnabled =
      userDefaults.object(forKey: Keys.ptSafeModeEnabled) as? Bool ?? true
    self.confirmBeforeDelete =
      userDefaults.object(forKey: Keys.confirmBeforeDelete) as? Bool ?? true
    self.hitAndRunPolicy = Self.loadHitAndRunPolicy(from: userDefaults)

    let activeProfile =
      loadedProfiles.first(where: { $0.id == resolvedProfileID }) ?? loadedProfiles[0]
    if let transport {
      self.client = TransmissionRPCClient(profile: activeProfile, transport: transport)
    } else {
      self.client = TransmissionRPCClient(profile: activeProfile)
    }

    if autoStartPolling {
      installApplicationLifecycleObservers()
      startPolling()
      Task { await checkLocalDaemonStatus() }
    }
  }

  // MARK: - Computed Properties

  var selectedProfile: ServerProfile {
    profiles.first(where: { $0.id == selectedProfileID }) ?? profiles.first ?? .defaultLocal
  }

  var filteredTorrents: [Torrent] {
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

    let filtered = torrents.filter { torrent in
      let matchesFilter: Bool
      if selectedFilter == .hitAndRun {
        matchesFilter = hitAndRunEvaluation(for: torrent).isProtected
      } else {
        matchesFilter = selectedFilter.matches(torrent, policy: hitAndRunPolicy)
      }
      guard matchesFilter else { return false }
      guard !query.isEmpty else { return true }
      if torrent.name.localizedCaseInsensitiveContains(query) { return true }
      if torrent.downloadDir.localizedCaseInsensitiveContains(query) { return true }
      if torrent.trimmedErrorString.localizedCaseInsensitiveContains(query) { return true }
      if let host = torrent.primaryTrackerHost, host.localizedCaseInsensitiveContains(query) {
        return true
      }
      return false
    }

    return filtered.sorted { lhs, rhs in
      let comparison: ComparisonResult
      switch sortOption {
      case .addedDate:
        comparison = compareValues(lhs.addedDate, rhs.addedDate)
      case .name:
        comparison = lhs.name.localizedStandardCompare(rhs.name)
      case .seedingTime:
        comparison = compareValues(lhs.secondsSeeding, rhs.secondsSeeding)
      case .uploadSpeed:
        comparison = compareValues(lhs.rateUpload, rhs.rateUpload)
      case .downloadSpeed:
        comparison = compareValues(lhs.rateDownload, rhs.rateDownload)
      case .ratio:
        comparison = compareValues(lhs.uploadRatio, rhs.uploadRatio)
      case .size:
        comparison = compareValues(lhs.effectiveTotalBytes, rhs.effectiveTotalBytes)
      }

      if comparison == .orderedSame {
        return lhs.id < rhs.id
      }
      return sortAscending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
    }
  }

  var selectedTorrent: Torrent? {
    guard let selectedTorrentID,
      let base = torrents.first(where: { $0.id == selectedTorrentID })
    else {
      return nil
    }
    if !selectedTorrentPeers.isEmpty && base.peers.isEmpty {
      return base.withPeers(selectedTorrentPeers)
    }
    return base
  }

  var totalDownloadSpeed: Int64 {
    sessionStats?.downloadSpeed ?? torrents.reduce(0) { $0 + $1.rateDownload }
  }

  var totalUploadSpeed: Int64 {
    sessionStats?.uploadSpeed ?? torrents.reduce(0) { $0 + $1.rateUpload }
  }

  var errorCount: Int {
    torrents.reduce(0) { $0 + ($1.hasError ? 1 : 0) }
  }

  var activeCount: Int {
    torrents.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
  }

  var protectedTorrentCount: Int {
    cachedProtectedTorrentCount
  }

  var knownTrackerHosts: [String] {
    var seen = Set<String>()
    for torrent in torrents {
      for host in torrent.allTrackerHosts where !host.isEmpty {
        seen.insert(host)
      }
    }
    for override in hitAndRunPolicy.trackerOverrides where !override.trackerHost.isEmpty {
      seen.insert(override.trackerHost)
    }
    return seen.sorted()
  }

  func hitAndRunEvaluation(for torrent: Torrent) -> HitAndRunEvaluation {
    if let cached = hitAndRunEvaluationsByID[torrent.id],
      cached.secondsSeeding == max(0, torrent.secondsSeeding),
      cached.currentRatio.bitPattern == torrent.uploadRatio.bitPattern
    {
      return cached
    }
    return hitAndRunPolicy.evaluate(for: torrent)
  }

  func upsertTrackerOverride(_ override: TrackerHitAndRunOverride) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(override.trackerHost)
    guard !normalized.isEmpty else { return }
    var updatedOverride = override
    updatedOverride.trackerHost = normalized

    var list = hitAndRunPolicy.trackerOverrides
    let rawInsertIndex =
      list.firstIndex(where: { $0.id == updatedOverride.id })
      ?? list.firstIndex(where: { $0.trackerHost == normalized })
      ?? list.endIndex
    let removedBeforeInsert =
      list.prefix(rawInsertIndex)
      .filter { $0.id == updatedOverride.id || $0.trackerHost == normalized }
      .count
    list.removeAll { $0.id == updatedOverride.id || $0.trackerHost == normalized }
    let targetIndex = min(max(0, rawInsertIndex - removedBeforeInsert), list.endIndex)
    list.insert(updatedOverride, at: targetIndex)
    hitAndRunPolicy.trackerOverrides = list
  }

  func removeTrackerOverride(id: UUID) {
    hitAndRunPolicy.trackerOverrides.removeAll { $0.id == id }
  }

  var isPTSafe: Bool? {
    guard connectionState.isConnected else { return nil }
    return sessionConfig?.isPTSafe
  }

  var unsafeProtocols: [String] {
    sessionConfig?.unsafeProtocols ?? []
  }

  var downloadDirPresetsForActiveServer: [String] {
    var result: [String] = []
    var seen = Set<String>()

    if let daemonDir = sessionConfig?.downloadDir, !daemonDir.isEmpty {
      if seen.insert(daemonDir).inserted {
        result.append(daemonDir)
      }
    }
    for preset in selectedProfile.downloadDirPresets {
      let trimmed = preset.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, seen.insert(trimmed).inserted {
        result.append(trimmed)
      }
    }
    return result
  }

  func count(for filter: TorrentFilter) -> Int {
    switch filter {
    case .all:
      return torrents.count
    case .hitAndRun:
      return cachedProtectedTorrentCount
    default:
      return torrents.reduce(0) { $0 + (filter.matches($1, policy: hitAndRunPolicy) ? 1 : 0) }
    }
  }

  // MARK: - Polling Lifecycle

  func startPolling() {
    pollingTask?.cancel()
    pollingTask = Task { [weak self] in
      guard let self else { return }
      await self.refresh(forceSessionFetch: true)

      while !Task.isCancelled {
        let sleepDuration = max(0.5, self.pollingInterval)
        try? await Task.sleep(nanoseconds: UInt64(sleepDuration * 1_000_000_000))
        if Task.isCancelled { break }
        if self.pausePollingInBackground && !self.isAppActive {
          continue
        }
        await self.refresh(forceSessionFetch: false)
      }
    }
  }

  func stopPolling() {
    pollingTask?.cancel()
    pollingTask = nil
    cancelInFlightPortTest()
  }

  func refreshNow() {
    Task {
      if !connectionState.isConnected {
        connectionState = .connecting
      }
      await refresh(forceSessionFetch: true)
      if selectedProfile.isLocal && !connectionState.isConnected {
        await checkLocalDaemonStatus()
      }
    }
  }

  func refresh(forceSessionFetch: Bool = false) async {
    let epoch = connectionEpoch
    isRefreshing = true
    defer { isRefreshing = false }

    do {
      async let fetchedTorrents = client.getTorrents()
      async let fetchedStats = client.getSessionStats()

      let shouldFetchSession = forceSessionFetch || sessionConfig == nil || (pollTickCount % 8 == 0)
      let fetchedConfig: SessionConfig?
      if shouldFetchSession {
        fetchedConfig = try await client.getSession()
      } else {
        fetchedConfig = nil
      }

      let (newTorrents, newStats) = try await (fetchedTorrents, fetchedStats)
      guard epoch == connectionEpoch else { return }

      torrents = newTorrents
      sessionStats = newStats
      if let fetchedConfig {
        sessionConfig = fetchedConfig
      }
      connectionState = .connected
      lastUpdatedAt = Date()
      pollTickCount += 1

      if let config = sessionConfig,
        portReachability == .unknown || lastTestedPeerPort != config.peerPort,
        portTestTask == nil
      {
        schedulePortReachabilityCheck()
      }

      if let selectedTorrentID, !newTorrents.contains(where: { $0.id == selectedTorrentID }) {
        self.selectedTorrentID = nil
        self.selectedTorrentPeers = []
      }

      if ptSafeModeEnabled, let config = sessionConfig, !config.isPTSafe {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true)
      }

      if isInspectorPresented, selectedTorrentID != nil {
        await refreshSelectedTorrentPeers()
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      connectionState = .disconnected(message)
      sessionConfig = nil
      sessionStats = nil
      resetPortReachability()
      if selectedProfile.isLocal {
        await checkLocalDaemonStatus()
      }
    }
  }

  func refreshSelectedTorrentPeers() async {
    guard let torrentID = selectedTorrentID, connectionState.isConnected else { return }
    let epoch = connectionEpoch
    do {
      let detailed = try await client.getTorrents(ids: [torrentID], includePeers: true)
      guard epoch == connectionEpoch, selectedTorrentID == torrentID else { return }
      selectedTorrentPeers = detailed.first?.peers ?? []
    } catch {
      // Peer refresh is supplementary; keep existing peers silently on transient hiccup.
    }
  }

  // MARK: - PT Safe Mode Guard

  func enforcePTSafeModeIfNeeded(announceIfChanged: Bool = true) async {
    guard connectionState.isConnected else { return }
    let epoch = connectionEpoch
    do {
      let currentConfig = try await client.getSession()
      guard epoch == connectionEpoch else { return }
      sessionConfig = currentConfig

      if !currentConfig.isPTSafe {
        let previouslyEnabled = currentConfig.unsafeProtocols
        try await client.enforcePTSafeMode()
        let verified = try await client.getSession()
        guard epoch == connectionEpoch else { return }
        sessionConfig = verified

        if announceIfChanged {
          if verified.isPTSafe {
            showNotice(
              "PT Safe Mode locked: disabled \(previouslyEnabled.joined(separator: ", "))",
              style: .success
            )
          } else {
            showNotice(
              "Daemon still reports \(verified.unsafeProtocols.joined(separator: ", ")) enabled",
              style: .warning
            )
          }
        }
      }
    } catch {
      if announceIfChanged {
        showNotice("Could not enforce PT Safe Mode: \(error.localizedDescription)", style: .error)
      }
    }
  }

  func enforcePTSafeModeNow() async {
    let epoch = connectionEpoch
    do {
      try await client.enforcePTSafeMode()
      let verified = try await client.getSession()
      guard epoch == connectionEpoch else { return }
      sessionConfig = verified
      if verified.isPTSafe {
        showNotice("PT Safe Mode active: DHT, PEX, and LPD are disabled.", style: .success)
      } else {
        showNotice(
          "Warning: \(verified.unsafeProtocols.joined(separator: ", ")) still enabled.",
          style: .warning)
      }
    } catch {
      showNotice("Failed to update daemon settings: \(error.localizedDescription)", style: .error)
    }
  }

  // MARK: - Port Reachability & Disk Space

  func schedulePortReachabilityCheck() {
    guard connectionState.isConnected, portTestTask == nil else { return }
    portTestGeneration += 1
    let generation = portTestGeneration
    portTestTask = Task { [weak self] in
      guard let self else { return }
      await self.performPortReachabilityCheck(generation: generation)
    }
  }

  func testPortReachability() async {
    guard connectionState.isConnected else { return }
    portTestTask?.cancel()
    portTestGeneration += 1
    let generation = portTestGeneration
    let task = Task { [weak self] in
      guard let self else { return }
      await self.performPortReachabilityCheck(generation: generation)
    }
    portTestTask = task
    await task.value
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    let epoch = connectionEpoch
    let result = try await client.getFreeSpace(path: path)
    guard epoch == connectionEpoch else {
      throw CancellationError()
    }
    return result
  }

  private func performPortReachabilityCheck(generation: Int) async {
    let epoch = connectionEpoch
    guard !Task.isCancelled,
      epoch == connectionEpoch,
      generation == portTestGeneration,
      connectionState.isConnected
    else {
      return
    }

    let checkedPort = sessionConfig?.peerPort
    portReachability = .testing
    defer {
      if generation == portTestGeneration {
        portTestTask = nil
        if portReachability.isTesting {
          portReachability = nonTestingPortReachability
        }
      }
    }

    do {
      let isOpen = try await client.portTest()
      guard !Task.isCancelled, epoch == connectionEpoch, generation == portTestGeneration else {
        return
      }
      let resolved: PortReachability = isOpen ? .open : .closed
      lastTestedPeerPort = checkedPort
      lastPortTestedAt = Date()
      nonTestingPortReachability = resolved
      portReachability = resolved
    } catch {
      guard !Task.isCancelled, epoch == connectionEpoch, generation == portTestGeneration else {
        return
      }
      let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let resolved: PortReachability = .failed(message)
      lastTestedPeerPort = checkedPort
      nonTestingPortReachability = resolved
      portReachability = resolved
    }
  }

  private func cancelInFlightPortTest() {
    portTestTask?.cancel()
    portTestTask = nil
    portTestGeneration += 1
    if portReachability.isTesting {
      portReachability = nonTestingPortReachability
    }
  }

  private func resetPortReachability() {
    portTestTask?.cancel()
    portTestTask = nil
    portTestGeneration += 1
    nonTestingPortReachability = .unknown
    portReachability = .unknown
    lastPortTestedAt = nil
    lastTestedPeerPort = nil
  }

  // MARK: - Server Profile Management

  func selectProfile(_ id: UUID) {
    guard let profile = profiles.first(where: { $0.id == id }) else { return }
    selectedProfileID = id
    connectionEpoch += 1
    pollTickCount = 0
    torrents = []
    sessionStats = nil
    sessionConfig = nil
    resetPortReachability()
    selectedTorrentID = nil
    selectedTorrentPeers = []
    connectionState = .connecting

    Task {
      await client.updateProfile(profile)
      await refresh(forceSessionFetch: true)
      if profile.isLocal {
        await checkLocalDaemonStatus()
      }
    }
  }

  func updateProfile(_ updated: ServerProfile) {
    if let index = profiles.firstIndex(where: { $0.id == updated.id }) {
      profiles[index] = updated
    } else {
      profiles.append(updated)
    }

    if updated.id == selectedProfileID {
      connectionEpoch += 1
      resetPortReachability()
      connectionState = .connecting
      Task {
        await client.updateProfile(updated)
        await refresh(forceSessionFetch: true)
      }
    }
  }

  func addProfile(_ profile: ServerProfile, selectImmediately: Bool = false) {
    profiles.append(profile)
    if selectImmediately {
      selectProfile(profile.id)
    }
  }

  func deleteProfile(_ id: UUID) {
    guard profiles.count > 1 else { return }
    profiles.removeAll { $0.id == id }
    if selectedProfileID == id, let first = profiles.first {
      selectProfile(first.id)
    }
  }

  func addDownloadDirPreset(_ path: String) {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      let index = profiles.firstIndex(where: { $0.id == selectedProfileID })
    else { return }
    if !profiles[index].downloadDirPresets.contains(trimmed) {
      profiles[index].downloadDirPresets.append(trimmed)
    }
  }

  func testConnection(for profile: ServerProfile) async -> Result<
    SessionConfig, TransmissionRPCError
  > {
    let testClient = TransmissionRPCClient(profile: profile)
    do {
      let config = try await testClient.getSession()
      return .success(config)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(.networkError(error.localizedDescription))
    }
  }

  // MARK: - Torrent Actions

  func toggleStartPause(for torrent: Torrent, bypassHitAndRunConfirmation: Bool = false) async {
    let evaluation = hitAndRunEvaluation(for: torrent)
    if !torrent.status.isPaused,
      evaluation.isProtected,
      hitAndRunPolicy.confirmBeforePausingProtected,
      !bypassHitAndRunConfirmation
    {
      pendingPauseConfirmation = .single(torrent)
      return
    }

    do {
      if torrent.status.isPaused {
        try await client.startTorrents(ids: [torrent.id])
        showNotice("Resumed \(torrent.name)", style: .info)
      } else {
        try await client.stopTorrents(ids: [torrent.id])
        if evaluation.isProtected {
          showNotice(
            "Paused \(torrent.name) · H&R needs \(evaluation.shortRemainingSummary)",
            style: .warning
          )
        } else {
          showNotice("Paused \(torrent.name)", style: .info)
        }
      }
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Action failed: \(error.localizedDescription)", style: .error)
    }
  }

  func toggleStartPauseSelected() async {
    guard let torrent = selectedTorrent else { return }
    await toggleStartPause(for: torrent)
  }

  func startAllTorrents() async {
    do {
      try await client.startTorrents(ids: nil)
      showNotice("Resumed all torrents", style: .success)
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Failed to resume all: \(error.localizedDescription)", style: .error)
    }
  }

  func pauseAllTorrents(bypassHitAndRunConfirmation: Bool = false) async {
    let protectedRunningCount = torrents.reduce(0) { partial, torrent in
      guard !torrent.status.isPaused else { return partial }
      return partial + (hitAndRunEvaluation(for: torrent).isProtected ? 1 : 0)
    }

    if protectedRunningCount > 0,
      hitAndRunPolicy.confirmBeforePausingProtected,
      !bypassHitAndRunConfirmation
    {
      pendingPauseConfirmation = .all(protectedCount: protectedRunningCount)
      return
    }

    do {
      try await client.stopTorrents(ids: nil)
      if protectedRunningCount > 0 {
        let noun = protectedRunningCount == 1 ? "torrent" : "torrents"
        showNotice(
          "Paused all torrents · \(protectedRunningCount) H&R-protected \(noun) below target",
          style: .warning
        )
      } else {
        showNotice("Paused all torrents", style: .info)
      }
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Failed to pause all: \(error.localizedDescription)", style: .error)
    }
  }

  func pauseNonProtectedTorrents() async {
    let nonProtectedIDs =
      torrents
      .filter { !$0.status.isPaused && !hitAndRunEvaluation(for: $0).isProtected }
      .map(\.id)

    guard !nonProtectedIDs.isEmpty else {
      showNotice("All active torrents are H&R protected", style: .info)
      return
    }

    do {
      try await client.stopTorrents(ids: nonProtectedIDs)
      let noun = nonProtectedIDs.count == 1 ? "torrent" : "torrents"
      showNotice("Paused \(nonProtectedIDs.count) non-H&R \(noun)", style: .success)
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Failed to pause torrents: \(error.localizedDescription)", style: .error)
    }
  }

  func updateTorrentSeedingLimits(for torrent: Torrent, update: TorrentSeedingLimitsUpdate) async {
    do {
      try await client.setTorrentSeedingLimits(ids: [torrent.id], update: update)
      await refresh(forceSessionFetch: false)
      if let refreshed = torrents.first(where: { $0.id == torrent.id }) {
        let eval = hitAndRunEvaluation(for: refreshed)
        if let conflict = eval.daemonLimitConflictWarning(for: refreshed, session: sessionConfig) {
          showNotice("Limits updated · Warning: \(conflict)", style: .warning)
          return
        }
      }
      showNotice("Updated seeding limits for \(torrent.name)", style: .success)
    } catch {
      showNotice("Could not update seeding limits: \(error.localizedDescription)", style: .error)
    }
  }

  func verifyTorrent(_ torrent: Torrent) async {
    do {
      try await client.verifyTorrents(ids: [torrent.id])
      showNotice("Verifying local data for \(torrent.name)", style: .info)
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Verify failed: \(error.localizedDescription)", style: .error)
    }
  }

  func reannounceTorrent(_ torrent: Torrent) async {
    do {
      try await client.reannounceTorrents(ids: [torrent.id])
      showNotice("Reannounced \(torrent.name) to tracker", style: .info)
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Reannounce failed: \(error.localizedDescription)", style: .error)
    }
  }

  func requestRemoveTorrent(_ torrent: Torrent) {
    let evaluation = hitAndRunEvaluation(for: torrent)
    if confirmBeforeDelete || evaluation.requiresRemovalWarning {
      torrentPendingRemoval = torrent
    } else {
      Task { await removeTorrent(torrent, deleteLocalData: false) }
    }
  }

  func removeTorrent(_ torrent: Torrent, deleteLocalData: Bool) async {
    do {
      try await client.removeTorrents(ids: [torrent.id], deleteLocalData: deleteLocalData)
      if selectedTorrentID == torrent.id {
        selectedTorrentID = nil
        selectedTorrentPeers = []
      }
      let suffix = deleteLocalData ? " and local files" : ""
      showNotice("Removed \(torrent.name)\(suffix)", style: .info)
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Failed to remove torrent: \(error.localizedDescription)", style: .error)
    }
  }

  func setFileWanted(torrentID: Int, fileIndex: Int, wanted: Bool) async {
    do {
      try await client.setFilesWanted(
        torrentID: torrentID, fileIndices: [fileIndex], wanted: wanted)
      await refresh(forceSessionFetch: false)
    } catch {
      showNotice("Could not update file selection: \(error.localizedDescription)", style: .error)
    }
  }

  func addTorrent(metainfoBase64: String, downloadDir: String?, paused: Bool) async throws
    -> AddTorrentResult
  {
    let result = try await client.addTorrent(
      metainfoBase64: metainfoBase64, downloadDir: downloadDir, paused: paused)
    if result.isDuplicate {
      showNotice("Already in daemon: \(result.name)", style: .warning)
    } else {
      showNotice("Added \(result.name)", style: .success)
    }
    await refresh(forceSessionFetch: false)
    selectedTorrentID = result.id
    return result
  }

  func addTorrent(filenameOrMagnet: String, downloadDir: String?, paused: Bool) async throws
    -> AddTorrentResult
  {
    let result = try await client.addTorrent(
      filenameOrMagnet: filenameOrMagnet, downloadDir: downloadDir, paused: paused)
    if result.isDuplicate {
      showNotice("Already in daemon: \(result.name)", style: .warning)
    } else {
      showNotice("Added \(result.name)", style: .success)
    }
    await refresh(forceSessionFetch: false)
    selectedTorrentID = result.id
    return result
  }

  // MARK: - Drag & Drop / External Open

  func openAddTorrentSheet(fileURL: URL? = nil, magnetURL: String? = nil) {
    pendingTorrentFileURL = fileURL
    pendingMagnetURL = magnetURL
    isAddTorrentSheetPresented = true
  }

  func handleDroppedFileURLs(_ urls: [URL]) -> Bool {
    if let torrentURL = urls.first(where: { $0.pathExtension.lowercased() == "torrent" }) {
      openAddTorrentSheet(fileURL: torrentURL)
      return true
    }
    return false
  }

  func handleIncomingURL(_ url: URL) {
    if url.scheme?.lowercased() == "magnet" {
      openAddTorrentSheet(magnetURL: url.absoluteString)
    } else if url.isFileURL && url.pathExtension.lowercased() == "torrent" {
      openAddTorrentSheet(fileURL: url)
    }
  }

  // MARK: - Local Daemon Helpers

  func checkLocalDaemonStatus() async {
    localDaemonStatus = await DaemonManager.detectLocalDaemon()
  }

  func startLocalDaemonViaBrew() async {
    isStartingLocalDaemon = true
    defer { isStartingLocalDaemon = false }

    let result = await DaemonManager.startLocalServiceViaBrew()
    if result.success {
      showNotice("Started local transmission-daemon via Homebrew", style: .success)
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      await checkLocalDaemonStatus()
      await refresh(forceSessionFetch: true)
    } else {
      showNotice("Could not start daemon: \(result.output)", style: .error)
    }
  }

  // MARK: - Notices

  func showNotice(_ message: String, style: ActionNotice.Style) {
    noticeDismissTask?.cancel()
    withAnimation(.easeOut(duration: 0.2)) {
      actionNotice = ActionNotice(message: message, style: style)
    }
    noticeDismissTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      guard !Task.isCancelled, let self else { return }
      withAnimation(.easeIn(duration: 0.2)) {
        self.actionNotice = nil
      }
    }
  }

  // MARK: - Persistence & Lifecycle Helpers

  private static func loadProfiles(from userDefaults: UserDefaults) -> [ServerProfile] {
    guard let data = userDefaults.data(forKey: Keys.profiles),
      let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data),
      !decoded.isEmpty
    else {
      return [.defaultLocal]
    }
    return decoded
  }

  private func persistProfiles() {
    if let data = try? JSONEncoder().encode(profiles) {
      userDefaults.set(data, forKey: Keys.profiles)
    }
  }

  private static func loadHitAndRunPolicy(from userDefaults: UserDefaults) -> HitAndRunPolicy {
    guard let data = userDefaults.data(forKey: Keys.hitAndRunPolicy),
      let decoded = try? JSONDecoder().decode(HitAndRunPolicy.self, from: data)
    else {
      return HitAndRunPolicy()
    }
    return decoded
  }

  private func persistHitAndRunPolicy() {
    if let data = try? JSONEncoder().encode(hitAndRunPolicy) {
      userDefaults.set(data, forKey: Keys.hitAndRunPolicy)
    }
  }

  private func rebuildHitAndRunEvaluations() {
    var evaluations: [Int: HitAndRunEvaluation] = [:]
    evaluations.reserveCapacity(torrents.count)
    var protectedCount = 0
    for torrent in torrents {
      let evaluation = hitAndRunPolicy.evaluate(for: torrent)
      evaluations[torrent.id] = evaluation
      if evaluation.isProtected {
        protectedCount += 1
      }
    }
    hitAndRunEvaluationsByID = evaluations
    cachedProtectedTorrentCount = protectedCount
  }

  private func installApplicationLifecycleObservers() {
    let center = NotificationCenter.default
    let becomeActive = center.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let wasInactive = !self.isAppActive
        self.isAppActive = true
        if wasInactive && self.pausePollingInBackground {
          await self.refresh(forceSessionFetch: false)
        }
      }
    }
    let resignActive = center.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.isAppActive = false
      }
    }
    activeObservers = [becomeActive, resignActive]
  }

  private func compareValues<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
    if lhs < rhs { return .orderedAscending }
    if lhs > rhs { return .orderedDescending }
    return .orderedSame
  }
}
