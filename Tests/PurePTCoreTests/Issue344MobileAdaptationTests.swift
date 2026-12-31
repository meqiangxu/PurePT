import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #344 Mobile Navigation, Formatting & Localization")
struct Issue344MobileAdaptationTests {
  @Test("Re-localizing classified failures preserves endpoint reasons and sanitized details")
  func relocalizedConnectionFailures() {
    let profile = ServerProfile(name: "NAS", host: "192.168.1.25", password: "private-password")
    let failures: [TransmissionRPCError] = [
      .invalidURL("invalid"), .httpError(statusCode: 503, message: profile.password),
      .decodingError("unexpected response"), .profileChanged, .unauthorized, .forbidden,
      .missingSessionID,
    ]
    for failure in failures {
      let original = L10n.withLanguageMode(.english) {
        ServerConnectionErrorClassifier.classify(
          error: failure, rawTransportError: nil, profile: profile)
      }
      L10n.withLanguageMode(.simplifiedChinese) {
        let localized = ServerConnectionErrorClassifier.relocalized(original, for: profile)
        let expected = ServerConnectionErrorClassifier.classify(
          error: failure, rawTransportError: nil, profile: profile)
        #expect(localized.title == expected.title)
        #expect(localized.message == expected.message)
        #expect(localized.recoverySteps == expected.recoverySteps)
        #expect(localized.actions == original.actions)
        #expect(localized.detail == original.detail)
        #expect(!localized.detail.contains(profile.password))
      }
    }
  }

  @Test("L10n.plural selects singular and plural forms cleanly across en, es, and zh-Hans")
  func pluralSelectionAcrossLocales() {
    let singularTask = "%lld task requires H&R or collision review."
    let pluralTask = "%lld tasks require H&R or collision review."

    L10n.withLanguageMode(.english) {
      #expect(
        L10n.plural(1, singular: singularTask, plural: pluralTask)
          == "1 task requires H&R or collision review."
      )
      #expect(
        L10n.plural(0, singular: singularTask, plural: pluralTask)
          == "0 tasks require H&R or collision review."
      )
      #expect(
        L10n.plural(3, singular: singularTask, plural: pluralTask)
          == "3 tasks require H&R or collision review."
      )
    }

    L10n.withLanguageMode(.spanish) {
      let one = L10n.plural(1, singular: singularTask, plural: pluralTask)
      let two = L10n.plural(2, singular: singularTask, plural: pluralTask)
      #expect(one.contains("1 tarea requiere"))
      #expect(two.contains("2 tareas requieren"))
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      let one = L10n.plural(1, singular: singularTask, plural: pluralTask)
      let two = L10n.plural(2, singular: singularTask, plural: pluralTask)
      #expect(one.contains("1 个任务"))
      #expect(two.contains("2 个任务"))
    }
  }

  @Test("MobileSafetyGuard emits singular/plural summaries and cross-seed messages")
  func safetyGuardPluralMessages() async throws {
    let server = ServerProfile(name: "NAS", host: "10.0.0.10")
    let id1 = TorrentID("1111111111111111111111111111111111111111")
    let id2 = TorrentID("2222222222222222222222222222222222222222")
    let backend = StaticIssue344Backend(profile: server, torrents: [])
    let guardService = MobileSafetyGuard()

    let singleMissing = await L10n.withLanguageMode(.english) {
      await guardService.prepareTransferAction(
        targetIDs: [id1],
        action: .remove(deleteLocalData: false),
        entryPoint: .singleTaskAction,
        using: backend
      )
    }
    #expect(singleMissing.summaryExplanation == "1 task is no longer on the server.")

    let twoMissing = await L10n.withLanguageMode(.english) {
      await guardService.prepareTransferAction(
        targetIDs: [id1, id2],
        action: .remove(deleteLocalData: false),
        entryPoint: .batchAction,
        using: backend
      )
    }
    #expect(twoMissing.summaryExplanation == "2 tasks are no longer on the server.")
  }

  @Test("Formatters.count and dates format consistently across English and Simplified Chinese")
  func formattersAcrossLocales() {
    let enCount = Formatters.count(1_234, locale: "en")
    let zhCount = Formatters.count(1_234, locale: "zh-Hans")
    #expect(enCount == "1,234")
    #expect(zhCount == "1,234")

    let sampleTimestamp: TimeInterval = 1_750_000_000
    let enDate = Formatters.absoluteDate(sampleTimestamp, locale: "en")
    let zhDate = Formatters.absoluteDate(sampleTimestamp, locale: "zh-Hans")
    #expect(enDate != "—")
    #expect(zhDate != "—")
    #expect(enDate != zhDate)

    let now = Date(timeIntervalSince1970: 1_750_000_600)
    let enRel = Formatters.compactRelativeDate(sampleTimestamp, now: now, locale: "en")
    let zhRel = Formatters.compactRelativeDate(sampleTimestamp, now: now, locale: "zh-Hans")
    #expect(enRel == "10m ago")
    #expect(zhRel == "10分钟前")
  }

  @Test("PurePTStore persists language and appearance preferences in isolated defaults")
  func storePersistsLanguageAndAppearance() throws {
    let defaults = try #require(
      CoreInMemoryUserDefaults(suiteName: "com.purept.tests.issue344.\(UUID().uuidString)")
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: Issue344CredentialStore())

    #expect(store.loadLanguageMode() == .system)
    #expect(store.loadAppearanceModeRawValue() == nil)

    store.setLanguageMode(.simplifiedChinese)
    store.setAppearanceModeRawValue("dark")

    #expect(store.loadLanguageMode() == .simplifiedChinese)
    #expect(store.loadAppearanceModeRawValue() == "dark")
  }

  @Test("RemoteTransferBrowser.refreshLocalization updates state labels while keeping selection")
  @MainActor
  func transferBrowserRefreshLocalizationPreservesSelection() async throws {
    let torrentID = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let torrent = Torrent(
      id: torrentID,
      name: "debian-12.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_024 * 1_024 * 500,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 512_000,
      uploadRatio: 2.0,
      uploadedEver: 1_024 * 1_024 * 1_000,
      downloadedEver: 1_024 * 1_024 * 500,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [],
      labels: ["linux"],
      isPrivate: true,
      secondsSeeding: 3600
    )
    let profile = ServerProfile(name: "NAS", host: "10.0.0.10")
    let backend = StaticIssue344Backend(profile: profile, torrents: [torrent])
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      initialSceneActivity: .inactive
    )
    browser.configureServer(profile)
    browser.setFilter(.seeding)
    browser.setSearchQuery("debian")

    await L10n.withLanguageMode(.english) {
      await browser.refreshNow(forceFullSync: true)
    }
    await browser.searchIndexBuildTaskForTesting?.value
    browser.selectTorrent(torrentID)
    #expect(browser.visibleRows.first?.stateLabel == "Seeding")
    #expect(browser.selectedTorrentID == torrentID)

    L10n.withLanguageMode(.simplifiedChinese) {
      browser.refreshLocalization()
    }
    await browser.searchIndexBuildTaskForTesting?.value
    #expect(browser.visibleRows.first?.stateLabel == "做种中")
    #expect(browser.activeFilter == .seeding)
    #expect(browser.searchQuery == "debian")
    #expect(browser.selectedTorrentID == torrentID)
  }

  @Test("TaskDetailPresentation formats addedDateText and peersText with explicit locale")
  func taskDetailPresentationFormatting() {
    let torrent = Torrent(
      id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
      name: "ubuntu-24.04.iso",
      status: .download,
      percentDone: 0.4,
      totalSize: 2_000_000_000,
      leftUntilDone: 1_200_000_000,
      rateDownload: 1_000_000,
      rateUpload: 250_000,
      uploadRatio: 0.25,
      uploadedEver: 200_000_000,
      downloadedEver: 800_000_000,
      eta: 1_200,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [],
      labels: [],
      isPrivate: true,
      peersConnected: 1_024,
      secondsSeeding: 0
    )
    let en = TaskDetailPresentation(
      torrent: torrent,
      serverID: UUID(),
      serverName: "NAS",
      engine: .transmission,
      capabilities: .transmission,
      locale: "en"
    )
    let zh = TaskDetailPresentation(
      torrent: torrent,
      serverID: UUID(),
      serverName: "NAS",
      engine: .transmission,
      capabilities: .transmission,
      locale: "zh-Hans"
    )
    #expect(en.peersText == "1,024")
    #expect(en.addedDateText != "—")
    #expect(zh.addedDateText != "—")
    #expect(en.addedDateText != zh.addedDateText)
  }

  @Test("All new mobile localization keys resolve in English, Spanish, and Simplified Chinese")
  func newMobileLocalizationKeysPresent() {
    let translatableKeys = [
      "Settings",
      "Diagnostics",
      "Connected Server",
      "Connection Verified",
      "Manage Server",
      "Storage Error",
      "Deletion Blocked",
      "Safety Warning",
      "Select a Transfer",
      "Choose a transfer from the list to inspect details, trackers, files, and controls.",
      "Always uses the Light appearance across all screens.",
      "Always uses the Dark appearance across all screens.",
      "Automatically matches your device appearance settings.",
      "Automatically matches your device language settings.",
      "Double tap to inspect details and controls.",
      "Double tap to include this file.",
      "Double tap to skip this file.",
      "Live, updated %@",
      "Priority for %@",
      "Seeders: %@",
      "Leechers: %@",
      "Downloads: %@",
      "%lld transfer",
      "%lld transfers",
      "%lld padding file excluded automatically.",
      "%lld padding files excluded automatically.",
    ]

    for key in translatableKeys {
      let en = L10n.withLanguageMode(.english) { L10n.string(key) }
      let es = L10n.withLanguageMode(.spanish) { L10n.string(key) }
      let zh = L10n.withLanguageMode(.simplifiedChinese) { L10n.string(key) }
      #expect(en == key)
      #expect(!es.isEmpty)
      #expect(!zh.isEmpty)
      #expect(zh != en, "Expected Simplified Chinese translation for '\(key)'")
    }
  }
}

private final class Issue344CredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [UUID: String] = [:]

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.withLock { values[profileID] }
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.withLock { values[profileID] = password.isEmpty ? nil : password }
  }

  func deletePassword(for profileID: UUID) throws {
    lock.withLock { _ = values.removeValue(forKey: profileID) }
  }
}

private actor StaticIssue344Backend: TorrentBackend {
  nonisolated let engineKind: EngineKind = .transmission
  let currentProfile: ServerProfile
  let currentProfileEpoch: UInt64 = 1
  let sessionSyncState = BackendSessionSyncState(sessionID: "s-344", rotationCount: 0)
  let torrents: [Torrent]

  init(profile: ServerProfile, torrents: [Torrent]) {
    self.currentProfile = profile
    self.torrents = torrents
  }

  func updateProfile(_ newProfile: ServerProfile) {}
  func clearSession() {}
  func getSession() async throws -> SessionConfig {
    SessionConfig(version: "4.0.6", rpcVersion: 17, dhtEnabled: false, pexEnabled: false)
  }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await getSession()
  }
  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}
  func getSessionStats() async throws -> SessionStats { SessionStats() }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }
  func portTest() async throws -> Bool { true }
  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    FreeSpaceResult(path: path, sizeBytes: 1_000_000)
  }
  func getTorrents(
    ids: [TorrentID]?, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] { torrents }
  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }
  func getTorrentDelta(
    target: TorrentQueryTarget, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }
  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
  func addTorrent(
    metainfoBase64: String, downloadDir: String?, paused: Bool, labels: [String],
    filesUnwanted: [Int], canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    AddTorrentResult(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      transmissionID: 1,
      name: "stub",
      hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      isDuplicate: false
    )
  }
  func addTorrent(
    filenameOrMagnet: String, downloadDir: String?, paused: Bool, labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    AddTorrentResult(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      transmissionID: 1,
      name: "stub",
      hashString: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      isDuplicate: false
    )
  }
  func startTorrents(ids: [TorrentID]?) async throws {}
  func stopTorrents(ids: [TorrentID]?) async throws {}
  func verifyTorrents(ids: [TorrentID]) async throws {}
  func reannounceTorrents(ids: [TorrentID]) async throws {}
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
  func setFilesPriority(
    torrentID: TorrentID, fileIndices: [Int], priority: TorrentFilePriority
  ) async throws {}
  func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws {}
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
  func updateTorrentTrackers(
    ids: [TorrentID], trackerList: String?, fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {}
}
