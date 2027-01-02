import AppKit
import Foundation
import Observation
import PurePTCore

struct KeyboardScrollRequest: Equatable, Sendable {
  let torrentID: TorrentID
  let token: UInt64
}

enum PTSafeModeGuardError: LocalizedError, Equatable, Sendable {
  case blockedAdd(unsafeProtocols: [String])

  var errorDescription: String? {
    switch self {
    case .blockedAdd(let unsafeProtocols):
      if unsafeProtocols.isEmpty {
        return L10n.string(
          "Blocked adding unpaused torrent because PT Safe Mode could not be verified."
        )
      }
      return L10n.format(
        "Blocked adding unpaused torrent because PT Safe Mode could not disable %@.",
        unsafeProtocols.joined(separator: ", ")
      )
    }
  }
}

final class NotificationObserverBag: @unchecked Sendable {
  private let lock = NSLock()
  private let center: NotificationCenter
  private var tokens: [NSObjectProtocol] = []

  init(center: NotificationCenter = .default) {
    self.center = center
  }

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return tokens.count
  }

  func replace(with newTokens: [NSObjectProtocol]) {
    let oldTokens: [NSObjectProtocol]
    lock.lock()
    oldTokens = tokens
    tokens = newTokens
    lock.unlock()
    for token in oldTokens {
      center.removeObserver(token)
    }
  }

  func removeAll() {
    replace(with: [])
  }

  deinit {
    removeAll()
  }
}

@MainActor
protocol ClipboardWriting: AnyObject {
  func copy(_ text: String) -> Bool
}

@MainActor
final class SystemClipboardWriter: ClipboardWriting {
  func copy(_ text: String) -> Bool {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    return pasteboard.setString(text, forType: .string)
  }
}

@MainActor
final class NoopClipboardWriter: ClipboardWriting {
  func copy(_ text: String) -> Bool { true }
}

@MainActor
protocol ExternalURLOpening: AnyObject {
  func open(_ url: URL) -> Bool
}

@MainActor
final class SystemExternalURLOpener: ExternalURLOpening {
  func open(_ url: URL) -> Bool {
    NSWorkspace.shared.open(url)
  }
}

@MainActor
final class NoopExternalURLOpener: ExternalURLOpening {
  func open(_ url: URL) -> Bool { true }
}

enum PendingMainWindowSheet: Equatable, Sendable {
  case addTorrent
  case onboarding
  case updateCheck
  case keyboardShortcuts
  case feedback(FeedbackReportKind)
  case labelEditor(Set<TorrentID>)
  case moveData(Set<TorrentID>)
  case diskReclaimer
  case createTorrent
  case rssManager
  case trackerEditor(TrackerEditorRequest)
  case batchTrackerReplace(Set<TorrentID>)
  case batchHistory
  case trackerFailureGroups
  case hitAndRunForecast
  case fleetBatchAction
  case multiServerImportReview
  case removal(PendingRemovalRequest)
  case pauseConfirmation(PendingPauseConfirmation)
  case quickSwitcher
}

enum FleetOverviewTab: String, CaseIterable, Identifiable, Equatable, Sendable {
  case overview
  case torrents

  var id: String { rawValue }
}

struct PendingFleetJumpTarget: Equatable, Sendable {
  let profileID: UUID
  let torrentID: TorrentID
  let openInspector: Bool
  let expectedConnectionToken: String?
  let expectedConnectionGeneration: UInt64?
  let expectedFallbackName: String?

  init(
    profileID: UUID,
    torrentID: TorrentID,
    openInspector: Bool,
    expectedConnectionToken: String? = nil,
    expectedConnectionGeneration: UInt64? = nil,
    expectedFallbackName: String? = nil
  ) {
    self.profileID = profileID
    self.torrentID = torrentID
    self.openInspector = openInspector
    self.expectedConnectionToken = expectedConnectionToken
    self.expectedConnectionGeneration = expectedConnectionGeneration
    self.expectedFallbackName = expectedFallbackName
  }
}

enum PendingPauseConfirmation: Identifiable, Equatable, Sendable {
  case single(torrentID: TorrentID)
  case batch(torrentIDs: [TorrentID])
  case all

  var id: String {
    switch self {
    case .single(let torrentID):
      return "single-\(torrentID)"
    case .batch:
      return "batch"
    case .all:
      return "all"
    }
  }
}

struct ResolvedPauseConfirmation: Equatable, Sendable {
  let runningTargets: [Torrent]
  let protectedTargets: [Torrent]
  let nonProtectedTargets: [Torrent]
}

struct PendingRemovalRequest: Identifiable, Equatable, Sendable {
  let id: UUID
  let torrentIDs: [TorrentID]
  let defaultDeleteLocalData: Bool
  let reclaimConnectionEpoch: Int?

  init(
    id: UUID = UUID(),
    torrentIDs: [TorrentID],
    defaultDeleteLocalData: Bool = false,
    reclaimConnectionEpoch: Int? = nil
  ) {
    self.reclaimConnectionEpoch = reclaimConnectionEpoch
    self.id = id
    self.torrentIDs = torrentIDs
    self.defaultDeleteLocalData = defaultDeleteLocalData
  }

  var isBatch: Bool { torrentIDs.count > 1 }
}

enum BatchLabelMembership: Equatable, Sendable {
  case none
  case partial
  case all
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

enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
  case servers
  case trackers
  case daemon
  case bandwidth
  case ptSafety
  case general

  var id: String { rawValue }

  var titleKey: String {
    switch self {
    case .servers: return "Servers"
    case .trackers: return "Trackers"
    case .daemon: return "Daemon"
    case .bandwidth: return "Bandwidth"
    case .ptSafety: return "PT Safety"
    case .general: return "General"
    }
  }

  var symbolName: String {
    switch self {
    case .servers: return "server.rack"
    case .trackers: return "globe"
    case .daemon: return "network"
    case .bandwidth: return "speedometer"
    case .ptSafety: return "checkmark.shield"
    case .general: return "gearshape"
    }
  }

  /// Returns the localized tab title for the specified language mode.
  func localizedTitle(for languageMode: AppLanguageMode = L10n.languageMode) -> String {
    L10n.string(titleKey, locale: languageMode.localeIdentifier)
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

enum UpdateCheckState: Equatable, Sendable {
  case idle
  case checking
  case updateAvailable(UpdateReleaseInfo)
  case upToDate(currentVersion: SemanticVersion, latestVersion: SemanticVersion)
  case failed(String)
}

struct AppLaunchConfiguration: Equatable, Sendable {
  static let smokeTestEnvKey = "PUREPT_SMOKE_TEST"
  static let smokeDefaultsSuiteEnvKey = "PUREPT_SMOKE_DEFAULTS_SUITE"

  let isSmokeTest: Bool
  let smokeDefaultsSuiteName: String?

  static func from(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> AppLaunchConfiguration {
    let rawFlag = environment[smokeTestEnvKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let isSmoke = rawFlag == "1" || rawFlag == "true" || rawFlag == "yes"
    guard isSmoke else {
      return AppLaunchConfiguration(isSmokeTest: false, smokeDefaultsSuiteName: nil)
    }

    let rawSuite = environment[smokeDefaultsSuiteEnvKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let suiteName: String
    if let rawSuite, !rawSuite.isEmpty {
      suiteName = rawSuite
    } else {
      suiteName = "com.purept.smoke.\(UUID().uuidString)"
    }
    return AppLaunchConfiguration(isSmokeTest: true, smokeDefaultsSuiteName: suiteName)
  }

  func makeUserDefaults() -> UserDefaults {
    guard isSmokeTest, let smokeDefaultsSuiteName,
      let suiteDefaults = UserDefaults(suiteName: smokeDefaultsSuiteName)
    else {
      return .standard
    }
    suiteDefaults.removePersistentDomain(forName: smokeDefaultsSuiteName)
    return suiteDefaults
  }

  /// Returns true when macOS launched the app bundle for a headless background action.
  ///
  /// For example, Shortcuts intents with `openAppWhenRun = false` launch without opening a window
  /// unless a file or URL open is pending.
  static func isHeadlessBackgroundLaunch(
    isAppBundle: Bool,
    isSmokeTest: Bool,
    activationPolicy: NSApplication.ActivationPolicy,
    launchIsDefault: Bool?,
    isAppActive: Bool,
    hasPendingOpenURLs: Bool
  ) -> Bool {
    guard isAppBundle, !isSmokeTest, !hasPendingOpenURLs else {
      return false
    }
    return activationPolicy != .regular || (launchIsDefault == false && !isAppActive)
  }

  /// Returns true when launch should promote the process to `.regular` Dock/menu activation.
  static func shouldSetRegularActivationPolicyOnLaunch(
    isAppBundle: Bool,
    isSmokeTest: Bool,
    activationPolicy: NSApplication.ActivationPolicy,
    launchIsDefault: Bool?,
    isAppActive: Bool,
    hasPendingOpenURLs: Bool
  ) -> Bool {
    if isSmokeTest || !isAppBundle {
      return true
    }
    if isHeadlessBackgroundLaunch(
      isAppBundle: isAppBundle,
      isSmokeTest: isSmokeTest,
      activationPolicy: activationPolicy,
      launchIsDefault: launchIsDefault,
      isAppActive: isAppActive,
      hasPendingOpenURLs: hasPendingOpenURLs
    ) {
      return false
    }
    return activationPolicy != .regular
  }
}

@Observable
@MainActor
final class TorrentRowSelectionState {
  var isSelected: Bool

  init(isSelected: Bool = false) {
    self.isSelected = isSelected
  }
}

@MainActor
final class TorrentSelectionObservationStore {
  private var states: [TorrentID: TorrentRowSelectionState] = [:]
  private var selectedIDs: Set<TorrentID> = []
  internal private(set) var pruneMutationCountForTesting: Int = 0

  func state(for torrentID: TorrentID) -> TorrentRowSelectionState {
    if let existing = states[torrentID] {
      return existing
    }
    let created = TorrentRowSelectionState(isSelected: selectedIDs.contains(torrentID))
    states[torrentID] = created
    return created
  }

  func updateSelection(oldValue: Set<TorrentID>, newValue: Set<TorrentID>) {
    selectedIDs = newValue
    let changed = oldValue.symmetricDifference(newValue)
    for id in changed {
      states[id]?.isSelected = newValue.contains(id)
    }
  }

  func prune(removedIDs: [TorrentID]) {
    guard !removedIDs.isEmpty else { return }
    var mutated = false
    for id in removedIDs {
      if selectedIDs.remove(id) != nil {
        mutated = true
      }
      if states.removeValue(forKey: id) != nil {
        mutated = true
      }
    }
    if mutated {
      pruneMutationCountForTesting += 1
    }
  }

  func prune(retaining isValid: (TorrentID) -> Bool) {
    var mutated = false
    if !selectedIDs.isEmpty {
      let staleSelected = selectedIDs.filter { !isValid($0) }
      if !staleSelected.isEmpty {
        selectedIDs.subtract(staleSelected)
        mutated = true
      }
    }
    if !states.isEmpty {
      let staleKeys = states.keys.filter { !isValid($0) }
      if !staleKeys.isEmpty {
        for key in staleKeys {
          states.removeValue(forKey: key)
        }
        mutated = true
      }
    }
    if mutated {
      pruneMutationCountForTesting += 1
    }
  }

  func prune(validIDs: Set<TorrentID>) {
    prune(retaining: { validIDs.contains($0) })
  }
}

enum CredentialSaveStatus: Equatable, Sendable {
  case saved
  case skippedUnchangedDueToLoadFailure
  case failed(String)
  /// The profile itself was not installed. Onboarding must stay on the server step.
  case notApplied(String)

  var isFailure: Bool { errorMessage != nil }

  var errorMessage: String? {
    switch self {
    case .failed(let message), .notApplied(let message): return message
    case .saved, .skippedUnchangedDueToLoadFailure: return nil
    }
  }
}

enum QueuedAddTorrentSource: Equatable {
  case torrentFile(url: URL, fromWatchFolder: Bool)
  case magnet(String)
  case urlPrefill(AddTorrentURLPrefill)

  var isFromWatchFolder: Bool {
    if case .torrentFile(_, let fromWatchFolder) = self { return fromWatchFolder }
    return false
  }
}

struct FrozenTorrentRowKey: Hashable {
  let id: TorrentID
  let transmissionID: Int?

  init(_ torrent: Torrent) {
    self.id = torrent.id
    self.transmissionID = torrent.transmissionID
  }
}

struct SidebarFilterCounts: Equatable, Sendable {
  var all: Int = 0
  var active: Int = 0
  var downloading: Int = 0
  var seeding: Int = 0
  var hitAndRun: Int = 0
  var paused: Int = 0
  var errors: Int = 0

  func count(for filter: TorrentFilter) -> Int {
    switch filter {
    case .all: return all
    case .active: return active
    case .downloading: return downloading
    case .seeding: return seeding
    case .hitAndRun: return hitAndRun
    case .paused: return paused
    case .errors: return errors
    }
  }
}

struct ReclaimReportRequestKey: Equatable, Sendable {
  let profileID: UUID
  let connectionEpoch: Int
  let payloadGroupingRevision: UInt64
  let reclaimInputsRevision: UInt64
  let criteria: ReclaimCriteria
  let hitAndRunPolicy: HitAndRunPolicy
  let referenceNow: Date
}

struct CachedPayloadGroups {
  let profileID: UUID
  let connectionEpoch: Int
  let revision: UInt64
  let groupsByTorrentID: [TorrentID: TorrentID]
}

struct CachedReclaimReport {
  let key: ReclaimReportRequestKey
  let report: ReclaimReport
}

struct ReclaimBuildOutput: Sendable {
  let report: ReclaimReport?
  let payloadGroups: [TorrentID: TorrentID]?
  let didBuildPayloadGroups: Bool
}

struct ActiveReclaimReportBuild {
  let token: UInt64
  let key: ReclaimReportRequestKey
  let task: Task<ReclaimBuildOutput, Never>
}

struct CachedSeedingAggregation {
  let locale: String
  let aggregation: TrackerSeedingAggregation
}

struct CachedSeedingAnalytics {
  let locale: String
  let sessionStats: SessionStats?
  let snapshot: SeedingAnalyticsSnapshot
}

typealias PayloadGroupingTask = Task<[TorrentID: TorrentID]?, Never>

struct PendingWatchImport {
  let id = UUID()
  let url: URL
  let profileID: UUID
  let engine: EngineKind
  let endpoint: String
  let signature: WatchFolderMonitor.FileSignature
  var retries = 0

  init(file: WatchFolderMonitor.ScannedTorrentFile, profile: ServerProfile) {
    url = file.url
    signature = file.signature
    profileID = profile.id
    engine = profile.engine
    endpoint = profile.normalizedEndpointKey
  }

  func matches(_ profile: ServerProfile) -> Bool {
    profileID == profile.id && engine == profile.engine
      && endpoint == profile.normalizedEndpointKey
  }
}

struct HeldWatchImport: Identifiable, Equatable, Sendable {
  let id: UUID
  let url: URL
  let profileID: UUID
  let engine: EngineKind
  let endpoint: String
  let signature: WatchFolderMonitor.FileSignature
  var hold: ImportRoutingHold
  var failureMessage: String?

  init(
    id: UUID? = nil,
    pending: PendingWatchImport,
    hold: ImportRoutingHold,
    failureMessage: String? = nil
  ) {
    self.id = id ?? pending.id
    self.url = pending.url
    self.profileID = pending.profileID
    self.engine = pending.engine
    self.endpoint = pending.endpoint
    self.signature = pending.signature
    self.hold = hold
    self.failureMessage = failureMessage
  }

  func matches(_ profile: ServerProfile) -> Bool {
    profileID == profile.id && engine == profile.engine
      && endpoint == profile.normalizedEndpointKey
  }

  var displayReason: String {
    failureMessage ?? hold.reason.localizedDescription
  }
}
