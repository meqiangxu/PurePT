import Foundation
import PurePTCore
import SwiftUI
import Testing
import UIKit

@testable import PurePTMobile

@Suite("Issue #579 Active Server Identity Layout")
struct Issue579ServerIdentityLayoutTests {
  private actor RefreshGate {
    private var shouldGate = true
    private var hasEntered = false
    private var isReleased = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(shouldGate: Bool = true) {
      self.shouldGate = shouldGate
    }

    func setShouldGate(_ value: Bool) {
      shouldGate = value
      if value {
        hasEntered = false
        isReleased = false
      }
    }

    func enterAndWait() async {
      guard shouldGate else { return }
      hasEntered = true
      let pending = enterWaiters
      enterWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
      if isReleased { return }
      await withCheckedContinuation { continuation in
        if isReleased {
          continuation.resume()
        } else {
          releaseWaiters.append(continuation)
        }
      }
    }

    func waitUntilEntered() async {
      if hasEntered { return }
      await withCheckedContinuation { continuation in
        if hasEntered {
          continuation.resume()
        } else {
          enterWaiters.append(continuation)
        }
      }
    }

    func release() {
      isReleased = true
      let pending = releaseWaiters
      releaseWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }
  }

  private actor GatedRefreshBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    private let gate: RefreshGate
    private(set) var currentProfile: ServerProfile
    private(set) var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(
      sessionID: "issue-579-session",
      rotationCount: 0
    )

    init(profile: ServerProfile, gate: RefreshGate) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.gate = gate
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }
    func clearSession() {}
    func getSession() async throws -> SessionConfig {
      SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        dhtEnabled: true,
        pexEnabled: false,
        lpdEnabled: false
      )
    }
    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }
    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}
    func getSessionStats() async throws -> SessionStats { SessionStats() }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
    func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
      FleetPollTelemetry(stats: SessionStats(), summaries: [])
    }
    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      []
    }
    func portTest() async throws -> Bool { true }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 0)
    }
    func getTorrents(
      ids: [TorrentID]?, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      await gate.enterAndWait()
      return []
    }
    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      await gate.enterAndWait()
      return TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    func getTorrentDelta(
      target: TorrentQueryTarget, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      await gate.enterAndWait()
      return TorrentDeltaResponse(torrents: [], removedIDs: [])
    }
    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
    func addTorrent(
      metainfoBase64: String, downloadDir: String?, paused: Bool, labels: [String],
      filesUnwanted: [Int], canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("a"), transmissionID: 1, name: "a", hashString: "a", isDuplicate: false
      )
    }
    func addTorrent(
      filenameOrMagnet: String, downloadDir: String?, paused: Bool, labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: TorrentID("a"), transmissionID: 1, name: "a", hashString: "a", isDuplicate: false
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
    func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate) async throws
    {}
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

  private final class FrameBox {
    var frames: [String: CGRect] = [:]
  }

  private static func unsafeAssessment(for engine: EngineKind) -> PTSafeModeAssessment {
    PTSafeModeAssessment(
      state: .unsafe(enabledProtocols: [.dht], unknownProtocols: []),
      engine: engine,
      policyEnabled: true,
      protocols: [
        PeerDiscoveryProtocolStatus(
          protocolKind: .dht,
          state: .enabled,
          engineKeyLabel: PeerDiscoveryProtocol.dht.keyLabel(for: engine)
        ),
        PeerDiscoveryProtocolStatus(
          protocolKind: .pex,
          state: .disabled,
          engineKeyLabel: PeerDiscoveryProtocol.pex.keyLabel(for: engine)
        ),
        PeerDiscoveryProtocolStatus(
          protocolKind: .lpd,
          state: .disabled,
          engineKeyLabel: PeerDiscoveryProtocol.lpd.keyLabel(for: engine)
        ),
      ],
      canEnforce: true
    )
  }

  private static func makeProfile(name: String, engine: EngineKind) -> ServerProfile {
    ServerProfile(name: name, host: "127.0.0.1", port: 9091, engine: engine)
  }

  @MainActor
  private static func singleLineHeight(
    for style: UIFont.TextStyle,
    weight: UIFont.Weight,
    category: UIContentSizeCategory
  ) -> CGFloat {
    let traits = UITraitCollection(preferredContentSizeCategory: category)
    let descriptor = UIFontDescriptor.preferredFontDescriptor(
      withTextStyle: style,
      compatibleWith: traits
    )
    let font = UIFont.systemFont(ofSize: descriptor.pointSize, weight: weight)
    return ceil(font.lineHeight)
  }

  @MainActor
  private static func singleLineWidth(
    text: String,
    style: UIFont.TextStyle,
    weight: UIFont.Weight,
    category: UIContentSizeCategory
  ) -> CGFloat {
    let traits = UITraitCollection(preferredContentSizeCategory: category)
    let descriptor = UIFontDescriptor.preferredFontDescriptor(
      withTextStyle: style,
      compatibleWith: traits
    )
    let font = UIFont.systemFont(ofSize: descriptor.pointSize, weight: weight)
    let rect = (text as NSString).boundingRect(
      with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: font.lineHeight),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: font],
      context: nil
    )
    return ceil(rect.width)
  }

  @MainActor
  private static func hostStatusBar(
    browser: RemoteTransferBrowser,
    assessment: PTSafeModeAssessment,
    serverName: String?,
    serverBadge: String?,
    width: CGFloat,
    dynamicTypeSize: DynamicTypeSize,
    sizeCategory: UIContentSizeCategory,
    languageMode: AppLanguageMode
  ) -> (UIWindow, UIHostingController<AnyView>, [String: CGRect]) {
    let frame = CGRect(x: 0, y: 0, width: width, height: 844)
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first
    let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
    window.frame = frame
    window.traitOverrides.preferredContentSizeCategory = sizeCategory

    let box = FrameBox()
    let statusView = AnyView(
      VStack(spacing: 0) {
        TransferStatusBar(
          browser: browser,
          ptSafeAssessment: assessment,
          activeServerName: serverName,
          activeServerBadge: serverBadge
        )
        .onPreferenceChange(TransferStatusBarFramePreferenceKey.self) { next in
          box.frames = next
        }
        Spacer(minLength: 0)
      }
      .frame(width: width, height: frame.height, alignment: .top)
      .background(Color.black)
      .preferredColorScheme(.dark)
      .environment(\.dynamicTypeSize, dynamicTypeSize)
      .environment(\.locale, languageMode.effectiveLocale)
    )

    let host = UIHostingController(rootView: statusView)
    host.traitOverrides.preferredContentSizeCategory = sizeCategory
    window.rootViewController = host
    window.makeKeyAndVisible()

    L10n.withLanguageMode(languageMode) {
      host.view.frame = window.bounds
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.2))
      host.view.layoutIfNeeded()
    }

    return (window, host, box.frames)
  }

  @MainActor
  private static func startRefreshingBrowser(
    profile: ServerProfile,
    seedFreshState: Bool = false
  ) async -> (RemoteTransferBrowser, RefreshGate, Task<Void, Never>) {
    let gate = RefreshGate(shouldGate: !seedFreshState)
    let backend = GatedRefreshBackend(profile: profile, gate: gate)
    let browser = RemoteTransferBrowser(
      backendFactory: { _ in backend },
      basePollingInterval: 60
    )
    browser.configureServer(profile)
    if seedFreshState {
      await browser.refreshNow(forceFullSync: true)
      await gate.setShouldGate(true)
    }
    let refreshTask = Task { @MainActor in
      await browser.refreshNow(forceFullSync: true)
    }
    await gate.waitUntilEntered()
    return (browser, gate, refreshTask)
  }

  @MainActor
  private static func assertStackedStatusBarGeometry(
    frames: [String: CGRect],
    width: CGFloat,
    badgeText: String,
    category: UIContentSizeCategory,
    minNameWidthFraction: CGFloat,
    maxNameLines: Int,
    expectVerticalStatusRow: Bool = false
  ) throws {
    let refreshingFrame = try #require(frames["refreshing"])
    let freshnessFrame = try #require(frames["freshness"])
    let ptSafeFrame = try #require(frames["ptSafe"])
    let nameFrame = try #require(frames["serverName"])
    let badgeFrame = try #require(frames["serverBadge"])
    let identityFrame = try #require(frames["serverIdentity"])

    #expect(!refreshingFrame.isEmpty)
    #expect(!freshnessFrame.isEmpty)
    #expect(!ptSafeFrame.isEmpty)
    #expect(!nameFrame.isEmpty)
    #expect(!badgeFrame.isEmpty)
    #expect(!identityFrame.isEmpty)

    // Keep all elements within horizontal bounds (allow 1pt rounding tolerance).
    for rect in [
      refreshingFrame, freshnessFrame, ptSafeFrame, identityFrame, nameFrame, badgeFrame,
    ] {
      #expect(rect.minX >= -1)
      #expect(rect.maxX <= width + 1)
    }

    // Status row elements must not overlap one another or the server identity row.
    #expect(!refreshingFrame.intersects(freshnessFrame))
    #expect(!refreshingFrame.intersects(ptSafeFrame))
    #expect(!freshnessFrame.intersects(ptSafeFrame))
    #expect(!freshnessFrame.intersects(identityFrame))
    #expect(!ptSafeFrame.intersects(identityFrame))
    #expect(!refreshingFrame.intersects(identityFrame))

    if expectVerticalStatusRow {
      #expect(ptSafeFrame.minY >= freshnessFrame.maxY - 1)
    }

    // Server identity must sit on its own row strictly below freshness and PT status.
    #expect(identityFrame.minY >= freshnessFrame.maxY - 1)
    #expect(identityFrame.minY >= ptSafeFrame.maxY - 1)

    // Engine badge (TR/QB) must remain on a single line and wide enough for both characters.
    let badgeLineHeight = Self.singleLineHeight(
      for: .caption2,
      weight: .bold,
      category: category
    )
    let expectedBadgeWidth = Self.singleLineWidth(
      text: badgeText,
      style: .caption2,
      weight: .bold,
      category: category
    )
    #expect(badgeFrame.height <= badgeLineHeight * 1.35)
    #expect(badgeFrame.width >= expectedBadgeWidth * 0.9)

    // Server name must get substantial width and stay within its line-limit height bound.
    #expect(nameFrame.width >= width * minNameWidthFraction)
    #expect(nameFrame.height >= badgeLineHeight * 0.9)
    #expect(nameFrame.height <= badgeLineHeight * (CGFloat(maxNameLines) + 0.6))
    #expect(!nameFrame.intersects(badgeFrame))
  }

  @Test(
    "Long server names occupy their own row with intact TR/QB badges at AX5 in English and zh-Hans",
    arguments: [
      (
        "Home Linux ISO archive (Transmission)",
        EngineKind.transmission,
        AppLanguageMode.english
      ),
      (
        "Home Linux ISO archive (Transmission)",
        EngineKind.transmission,
        AppLanguageMode.simplifiedChinese
      ),
      (
        "家庭 Linux ISO 归档服务器（Transmission）",
        EngineKind.transmission,
        AppLanguageMode.simplifiedChinese
      ),
      (
        "Seedbox Europe Archive Primary (qBittorrent)",
        EngineKind.qbittorrent,
        AppLanguageMode.english
      ),
      (
        "欧洲主要种子箱归档服务器（qBittorrent）",
        EngineKind.qbittorrent,
        AppLanguageMode.simplifiedChinese
      ),
    ]
  )
  @MainActor
  func testLongServerIdentityAtAccessibilitySize(
    serverName: String,
    engine: EngineKind,
    languageMode: AppLanguageMode
  ) async throws {
    let profile = Self.makeProfile(name: serverName, engine: engine)
    let (browser, gate, refreshTask) = await Self.startRefreshingBrowser(profile: profile)
    defer {
      Task { await gate.release() }
      refreshTask.cancel()
      browser.stopPolling()
    }

    #expect(browser.isRefreshing)

    let assessment = Self.unsafeAssessment(for: engine)
    let width: CGFloat = 402
    let (window, _, frames) = Self.hostStatusBar(
      browser: browser,
      assessment: assessment,
      serverName: serverName,
      serverBadge: engine.shortBadge,
      width: width,
      dynamicTypeSize: .accessibility5,
      sizeCategory: .accessibilityExtraExtraExtraLarge,
      languageMode: languageMode
    )
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    try Self.assertStackedStatusBarGeometry(
      frames: frames,
      width: width,
      badgeText: engine.shortBadge,
      category: .accessibilityExtraExtraExtraLarge,
      minNameWidthFraction: 0.5,
      maxNameLines: 3
    )
  }

  @Test(
    "Fresh 'Just now' state with refresh in progress keeps server identity intact at AX5",
    arguments: [AppLanguageMode.english, AppLanguageMode.simplifiedChinese]
  )
  @MainActor
  func testFreshStateWhileRefreshingAtAX5(languageMode: AppLanguageMode) async throws {
    let serverName = "Home Linux ISO archive (Transmission)"
    let profile = Self.makeProfile(name: serverName, engine: .transmission)
    let (browser, gate, refreshTask) = await Self.startRefreshingBrowser(
      profile: profile,
      seedFreshState: true
    )
    defer {
      Task { await gate.release() }
      refreshTask.cancel()
      browser.stopPolling()
    }

    guard case .fresh = browser.freshnessState else {
      Issue.record("Expected fresh state before gated refresh, got \(browser.freshnessState)")
      return
    }
    #expect(browser.isRefreshing)

    let width: CGFloat = 402
    let (window, _, frames) = Self.hostStatusBar(
      browser: browser,
      assessment: Self.unsafeAssessment(for: .transmission),
      serverName: serverName,
      serverBadge: EngineKind.transmission.shortBadge,
      width: width,
      dynamicTypeSize: .accessibility5,
      sizeCategory: .accessibilityExtraExtraExtraLarge,
      languageMode: languageMode
    )
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    try Self.assertStackedStatusBarGeometry(
      frames: frames,
      width: width,
      badgeText: EngineKind.transmission.shortBadge,
      category: .accessibilityExtraExtraExtraLarge,
      minNameWidthFraction: 0.5,
      maxNameLines: 3
    )
  }

  @Test(
    "Narrow width at AX5 exercises status-row vertical wrap fallback without clipping",
    arguments: [AppLanguageMode.english, AppLanguageMode.simplifiedChinese]
  )
  @MainActor
  func testNarrowAccessibilityWidthWrapsStatusRowVertically(
    languageMode: AppLanguageMode
  ) async throws {
    let serverName = "Home Linux ISO archive (Transmission)"
    let profile = Self.makeProfile(name: serverName, engine: .transmission)
    let (browser, gate, refreshTask) = await Self.startRefreshingBrowser(profile: profile)
    defer {
      Task { await gate.release() }
      refreshTask.cancel()
      browser.stopPolling()
    }

    let width: CGFloat = 320
    let (window, _, frames) = Self.hostStatusBar(
      browser: browser,
      assessment: Self.unsafeAssessment(for: .transmission),
      serverName: serverName,
      serverBadge: EngineKind.transmission.shortBadge,
      width: width,
      dynamicTypeSize: .accessibility5,
      sizeCategory: .accessibilityExtraExtraExtraLarge,
      languageMode: languageMode
    )
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    try Self.assertStackedStatusBarGeometry(
      frames: frames,
      width: width,
      badgeText: EngineKind.transmission.shortBadge,
      category: .accessibilityExtraExtraExtraLarge,
      minNameWidthFraction: 0.45,
      maxNameLines: 3,
      expectVerticalStatusRow: true
    )
  }

  @Test(
    "Constrained width at default text size moves long server identity onto its own row",
    arguments: [AppLanguageMode.english, AppLanguageMode.simplifiedChinese]
  )
  @MainActor
  func testConstrainedWidthStacksServerIdentity(languageMode: AppLanguageMode) async throws {
    let serverName = "Home Linux ISO archive (Transmission)"
    let profile = Self.makeProfile(name: serverName, engine: .transmission)
    let (browser, gate, refreshTask) = await Self.startRefreshingBrowser(profile: profile)
    defer {
      Task { await gate.release() }
      refreshTask.cancel()
      browser.stopPolling()
    }

    let width: CGFloat = 320
    let (window, _, frames) = Self.hostStatusBar(
      browser: browser,
      assessment: Self.unsafeAssessment(for: .transmission),
      serverName: serverName,
      serverBadge: EngineKind.transmission.shortBadge,
      width: width,
      dynamicTypeSize: .large,
      sizeCategory: .large,
      languageMode: languageMode
    )
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    try Self.assertStackedStatusBarGeometry(
      frames: frames,
      width: width,
      badgeText: EngineKind.transmission.shortBadge,
      category: .large,
      minNameWidthFraction: 0.55,
      maxNameLines: 2
    )
  }

  @Test("Short server name stays inline on a single row when horizontal space permits")
  @MainActor
  func testShortServerIdentityRemainsInline() async throws {
    let profile = Self.makeProfile(name: "Home", engine: .transmission)
    let browser = RemoteTransferBrowser(
      backendFactory: { StubTorrentBackend(profile: $0) },
      basePollingInterval: 60
    )
    browser.configureServer(profile)
    defer { browser.stopPolling() }

    await browser.refreshNow(forceFullSync: true)

    let verified = PTSafeModeAssessment(
      state: .verified,
      engine: .transmission,
      policyEnabled: true,
      protocols: [
        PeerDiscoveryProtocolStatus(
          protocolKind: .dht,
          state: .disabled,
          engineKeyLabel: PeerDiscoveryProtocol.dht.keyLabel(for: .transmission)
        ),
        PeerDiscoveryProtocolStatus(
          protocolKind: .pex,
          state: .disabled,
          engineKeyLabel: PeerDiscoveryProtocol.pex.keyLabel(for: .transmission)
        ),
        PeerDiscoveryProtocolStatus(
          protocolKind: .lpd,
          state: .disabled,
          engineKeyLabel: PeerDiscoveryProtocol.lpd.keyLabel(for: .transmission)
        ),
      ]
    )

    let (window, _, frames) = Self.hostStatusBar(
      browser: browser,
      assessment: verified,
      serverName: "Home",
      serverBadge: "TR",
      width: 390,
      dynamicTypeSize: .large,
      sizeCategory: .large,
      languageMode: .english
    )
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    let freshnessFrame = try #require(frames["freshness"])
    let nameFrame = try #require(frames["serverName"])
    let badgeFrame = try #require(frames["serverBadge"])

    #expect(abs(nameFrame.midY - freshnessFrame.midY) <= 4)
    #expect(nameFrame.minX >= freshnessFrame.maxX - 1)
    #expect(badgeFrame.minX >= nameFrame.maxX - 1)
    #expect(frames["ptSafe"] == nil)
  }

  @Test("Empty server name omits identity pill and nil badge keeps name visible")
  @MainActor
  func testServerIdentityEdgeCases() throws {
    let browser = RemoteTransferBrowser(basePollingInterval: 60)
    defer { browser.stopPolling() }
    let assessment = Self.unsafeAssessment(for: .transmission)

    let (emptyWindow, _, emptyFrames) = Self.hostStatusBar(
      browser: browser,
      assessment: assessment,
      serverName: "",
      serverBadge: "TR",
      width: 390,
      dynamicTypeSize: .accessibility5,
      sizeCategory: .accessibilityExtraExtraExtraLarge,
      languageMode: .english
    )
    defer {
      emptyWindow.isHidden = true
      emptyWindow.rootViewController = nil
    }

    #expect(emptyFrames["serverIdentity"] == nil)
    #expect(emptyFrames["serverName"] == nil)
    #expect(emptyFrames["serverBadge"] == nil)

    let (noBadgeWindow, _, noBadgeFrames) = Self.hostStatusBar(
      browser: browser,
      assessment: assessment,
      serverName: "Archive Server",
      serverBadge: nil,
      width: 390,
      dynamicTypeSize: .accessibility5,
      sizeCategory: .accessibilityExtraExtraExtraLarge,
      languageMode: .english
    )
    defer {
      noBadgeWindow.isHidden = true
      noBadgeWindow.rootViewController = nil
    }

    let nameFrame = try #require(noBadgeFrames["serverName"])
    #expect(nameFrame.width > 100)
    #expect(noBadgeFrames["serverBadge"] == nil)
  }

  @Test("TransferBrowserView wires active server identity onto its own row at AX5")
  @MainActor
  func testTransferBrowserViewIntegrationAtAX5() async throws {
    let serverName = "Home Linux ISO archive (Transmission)"
    let profile = Self.makeProfile(name: serverName, engine: .transmission)
    let (browser, gate, refreshTask) = await Self.startRefreshingBrowser(profile: profile)
    defer {
      Task { await gate.release() }
      refreshTask.cancel()
      browser.stopPolling()
    }

    let frame = CGRect(x: 0, y: 0, width: 402, height: 874)
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first
    let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
    window.frame = frame
    window.traitOverrides.preferredContentSizeCategory =
      UIContentSizeCategory.accessibilityExtraExtraExtraLarge

    let box = FrameBox()
    let view = AnyView(
      NavigationStack {
        TransferBrowserView(
          browser: browser,
          ptSafeAssessment: Self.unsafeAssessment(for: .transmission),
          onAddServer: {},
          onAddTransfer: {},
          onOpenServerSettings: {},
          onOpenSafety: {},
          onEnforcePTSafeMode: {},
          canInspectTask: true,
          onInspectTask: { _ in }
        )
        .onPreferenceChange(TransferStatusBarFramePreferenceKey.self) { next in
          box.frames = next
        }
      }
      .preferredColorScheme(.dark)
      .environment(\.dynamicTypeSize, .accessibility5)
      .environment(\.locale, AppLanguageMode.english.effectiveLocale)
    )

    let host = UIHostingController(rootView: view)
    host.traitOverrides.preferredContentSizeCategory =
      UIContentSizeCategory.accessibilityExtraExtraExtraLarge
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    L10n.withLanguageMode(.english) {
      host.view.frame = window.bounds
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.2))
      host.view.layoutIfNeeded()
    }

    try Self.assertStackedStatusBarGeometry(
      frames: box.frames,
      width: frame.width,
      badgeText: EngineKind.transmission.shortBadge,
      category: .accessibilityExtraExtraExtraLarge,
      minNameWidthFraction: 0.5,
      maxNameLines: 3
    )
  }
}
