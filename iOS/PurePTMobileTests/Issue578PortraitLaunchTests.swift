import Foundation
import PurePTCore
import SwiftUI
import Testing
import UIKit

@testable import PurePTMobile

@Suite("Issue #578 Portrait iPad Launch Navigation")
struct Issue578PortraitLaunchTests {
  private static func makeIsolatedStore(
    profiles: [ServerProfile] = []
  ) throws -> (PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue578.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    for profile in profiles {
      try store.upsertProfile(profile, credentialUpdate: .set)
    }
    if let first = profiles.first {
      store.setSelectedProfileID(first.id)
    }
    return (store, defaults, suite)
  }

  private static func makeCorruptStore() throws -> (PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue578.corrupt.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(Data("{not valid json".utf8), forKey: AppPersistenceKeys.profiles)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    return (store, defaults, suite)
  }

  private static func makeSampleTorrent(id: TorrentID) -> Torrent {
    Torrent(
      id: id,
      name: "Sample ISO",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 50_000,
      uploadRatio: 1.5,
      uploadedEver: 1_500_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [],
      labels: [],
      isPrivate: true,
      secondsSeeding: 3600
    )
  }

  private struct FailingCredentialStore: CredentialStoring {
    func loadPassword(for profileID: UUID) throws -> String? { throw URLError(.cannotOpenFile) }
    func savePassword(_ password: String, for profileID: UUID) throws {}
    func deletePassword(for profileID: UUID) throws {}
  }

  @MainActor
  private static func findSplitViewController(in root: UIViewController) -> UISplitViewController? {
    if let split = root as? UISplitViewController {
      return split
    }
    for child in root.children {
      if let found = findSplitViewController(in: child) {
        return found
      }
    }
    if let presented = root.presentedViewController {
      return findSplitViewController(in: presented)
    }
    return nil
  }

  @MainActor
  private static func exposesSupplementaryColumn(_ splitVC: UISplitViewController) -> Bool {
    guard splitVC.style == .tripleColumn else { return false }
    guard splitVC.viewController(for: .supplementary) != nil else { return false }
    switch splitVC.displayMode {
    case .oneBesideSecondary, .oneOverSecondary,
      .twoBesideSecondary, .twoOverSecondary, .twoDisplaceSecondary:
      return true
    case .secondaryOnly, .automatic:
      return false
    @unknown default:
      return false
    }
  }

  @MainActor
  private static func flushLayout(_ host: UIViewController, window: UIWindow) {
    host.view.frame = window.bounds
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    host.view.layoutIfNeeded()
  }

  @MainActor
  private static func makeHostedWindow(
    model: MobileShellModel,
    navigation: MobileShellNavigationState,
    inspectorOwner: MobileShellModel.InspectorOwner,
    frame: CGRect,
    horizontalSizeClass: UIUserInterfaceSizeClass,
    colorScheme: ColorScheme = .dark
  ) -> (UIWindow, UIHostingController<AnyView>) {
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first
    let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
    window.frame = frame
    window.traitOverrides.horizontalSizeClass = horizontalSizeClass
    let rootView = AnyView(
      MobileShellView(model: model, navigation: navigation, inspectorOwner: inspectorOwner)
        .preferredColorScheme(colorScheme)
        .environment(\.locale, model.languageMode.effectiveLocale)
    )
    let host = UIHostingController(rootView: rootView)
    host.traitOverrides.horizontalSizeClass = horizontalSizeClass
    window.rootViewController = host
    window.makeKeyAndVisible()
    flushLayout(host, window: window)
    return (window, host)
  }

  @Test("Default navigation state exposes transfers content and keeps 2-column sections automatic")
  @MainActor
  func testDefaultColumnVisibility() {
    let nav = MobileShellNavigationState()
    #expect(nav.activeSection == .transfers)
    #expect(nav.columnVisibility == .doubleColumn)
    #expect(nav.sectionColumnVisibility == .automatic)
    #expect(!nav.shouldOfferShowTransfersAction)
    #expect(nav.inspectedTask == nil)
  }

  @Test("Detail placeholder fails closed on storage or credential errors")
  func testDetailPlaceholderStateResolution() {
    #expect(
      MobileDetailPlaceholderState.resolve(hasSavedServers: false, configurationError: nil)
        == .noServer
    )
    #expect(
      MobileDetailPlaceholderState.resolve(
        hasSavedServers: false, configurationError: "Corrupt profile store"
      ) == .serverAttention(message: "Corrupt profile store")
    )
    // Error must take precedence even when saved servers are present.
    #expect(
      MobileDetailPlaceholderState.resolve(
        hasSavedServers: true, configurationError: "Keychain unavailable"
      ) == .serverAttention(message: "Keychain unavailable")
    )
    #expect(
      MobileDetailPlaceholderState.resolve(hasSavedServers: true, configurationError: "   ")
        == .serverAttention(message: L10n.string("Server Attention Required"))
    )
    #expect(
      MobileDetailPlaceholderState.resolve(hasSavedServers: true, configurationError: nil)
        == .selectTransfer
    )
  }

  @Test("showTransferList reveals hidden content without toggling the sidebar")
  @MainActor
  func testShowTransferListBehavior() {
    let nav = MobileShellNavigationState()
    let scoped = ScopedTorrentID(
      serverID: UUID(),
      torrentID: TorrentID("1111111111111111111111111111111111111111")
    )
    nav.selectTask(scoped)

    nav.columnVisibility = .detailOnly
    #expect(nav.shouldOfferShowTransfersAction)
    nav.showTransferList()
    #expect(nav.columnVisibility == .doubleColumn)
    #expect(!nav.shouldOfferShowTransfersAction)
    #expect(nav.inspectedTask == scoped)
    #expect(nav.activeSection == .transfers)

    nav.columnVisibility = .automatic
    #expect(nav.shouldOfferShowTransfersAction)
    nav.showTransferList()
    #expect(nav.columnVisibility == .doubleColumn)
    #expect(nav.inspectedTask == scoped)

    // Already showing content + detail side-by-side: must NOT open sidebar.
    nav.showTransferList(isContentActuallyHidden: false)
    #expect(nav.columnVisibility == .doubleColumn)

    // Recovery only when system reports content hidden while binding is stuck at `.doubleColumn`.
    nav.showTransferList(isContentActuallyHidden: true)
    #expect(nav.columnVisibility == .all)

    // Calling from `.all` when visible must NOT hide the sidebar.
    nav.showTransferList(isContentActuallyHidden: false)
    #expect(nav.columnVisibility == .all)
    #expect(nav.inspectedTask == scoped)

    // Recovery when system reports content hidden while binding is stuck at `.all`.
    nav.showTransferList(isContentActuallyHidden: true)
    #expect(nav.columnVisibility == .doubleColumn)
    #expect(nav.inspectedTask == scoped)
  }

  @Test("Switching to non-transfer sections resets 2-column visibility to automatic")
  @MainActor
  func testSectionSwitchResetsTwoColumnVisibility() {
    let nav = MobileShellNavigationState()
    nav.columnVisibility = .doubleColumn
    nav.sectionColumnVisibility = .all

    nav.selectSection(.server)
    #expect(nav.activeSection == .server)
    #expect(nav.sectionColumnVisibility == .automatic)
    #expect(nav.columnVisibility == .doubleColumn)

    nav.sectionColumnVisibility = .doubleColumn
    nav.selectSection(.safety)
    #expect(nav.activeSection == .safety)
    #expect(nav.sectionColumnVisibility == .automatic)

    nav.selectSection(.transfers)
    #expect(nav.activeSection == .transfers)
    #expect(nav.columnVisibility == .doubleColumn)
  }

  @Test("Show Transfers and placeholder labels are localized in en, es, and zh-Hans")
  func testPlaceholderLocalization() {
    let english = L10n.withLanguageMode(.english) { L10n.string("Show Transfers") }
    let spanish = L10n.withLanguageMode(.spanish) { L10n.string("Show Transfers") }
    let chinese = L10n.withLanguageMode(.simplifiedChinese) { L10n.string("Show Transfers") }
    #expect(english == "Show Transfers")
    #expect(spanish == "Mostrar transferencias")
    #expect(chinese == "显示传输列表")

    let reusedKeys = [
      "No Server Configured",
      "Server Attention Required",
      "Review Server",
      "Add Server",
      "Select a Transfer",
      "Task Details",
    ]
    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in reusedKeys {
          #expect(L10n.string(key) != key)
        }
      }
    }
  }

  @Test("Zero-profile portrait iPad launch exposes setup and Review Server collapses 2-col view")
  @MainActor
  func testZeroProfileAndErrorRecoveryHosted() throws {
    let portraitFrame = CGRect(x: 0, y: 0, width: 744, height: 1133)

    let (emptyStore, emptyDefaults, emptySuite) = try Self.makeIsolatedStore()
    defer { emptyDefaults.removePersistentDomain(forName: emptySuite) }
    let emptyModel = MobileShellModel(
      environment: .stub(store: emptyStore),
      enableAutomaticEntitlementRefresh: false
    )
    let emptyNav = MobileShellNavigationState()
    let emptyOwner = MobileShellModel.InspectorOwner()
    let (emptyWindow, emptyHost) = Self.makeHostedWindow(
      model: emptyModel,
      navigation: emptyNav,
      inspectorOwner: emptyOwner,
      frame: portraitFrame,
      horizontalSizeClass: .regular,
      colorScheme: .dark
    )
    defer {
      emptyWindow.isHidden = true
      emptyWindow.rootViewController = nil
    }
    #expect(emptyModel.savedServers.isEmpty)
    if UIDevice.current.userInterfaceIdiom == .pad {
      let splitVC = try #require(Self.findSplitViewController(in: emptyHost))
      #expect(Self.exposesSupplementaryColumn(splitVC))
    }

    // Corrupt store fails closed and switching to Server uses 2-column `.automatic` visibility.
    let (corruptStore, corruptDefaults, corruptSuite) = try Self.makeCorruptStore()
    defer { corruptDefaults.removePersistentDomain(forName: corruptSuite) }
    let corruptModel = MobileShellModel(
      environment: .stub(store: corruptStore),
      enableAutomaticEntitlementRefresh: false
    )
    let corruptNav = MobileShellNavigationState()
    let corruptOwner = MobileShellModel.InspectorOwner()
    let (corruptWindow, corruptHost) = Self.makeHostedWindow(
      model: corruptModel,
      navigation: corruptNav,
      inspectorOwner: corruptOwner,
      frame: portraitFrame,
      horizontalSizeClass: .regular,
      colorScheme: .dark
    )
    defer {
      corruptWindow.isHidden = true
      corruptWindow.rootViewController = nil
    }
    #expect(corruptModel.storeLoadError != nil)
    corruptNav.selectSection(.server)
    Self.flushLayout(corruptHost, window: corruptWindow)
    #expect(corruptNav.sectionColumnVisibility == .automatic)
    if UIDevice.current.userInterfaceIdiom == .pad {
      let splitVC = try #require(Self.findSplitViewController(in: corruptHost))
      #expect(splitVC.style == .doubleColumn)
      #expect(splitVC.displayMode != .oneOverSecondary)
    }

    // Single profile with a credential load warning also surfaces `.serverAttention`.
    let warnProfile = ServerProfile(name: "Locked NAS", host: "192.168.1.99")
    let warnSuite = "com.purept.ios.tests.issue578.warn.\(UUID().uuidString)"
    let warnDefaults = try #require(UserDefaults(suiteName: warnSuite))
    defer { warnDefaults.removePersistentDomain(forName: warnSuite) }
    let seedStore = PurePTStore(
      userDefaults: warnDefaults,
      credentialStore: InMemoryCredentialStore()
    )
    try seedStore.upsertProfile(warnProfile, credentialUpdate: .set)
    seedStore.setSelectedProfileID(warnProfile.id)
    let warnStore = PurePTStore(
      userDefaults: warnDefaults,
      credentialStore: FailingCredentialStore()
    )
    let warnModel = MobileShellModel(
      environment: .stub(store: warnStore),
      enableAutomaticEntitlementRefresh: false
    )
    let warning = try #require(warnModel.savedServer?.credentialLoadWarning)
    #expect(
      MobileDetailPlaceholderState.resolve(
        hasSavedServers: !warnModel.savedServers.isEmpty,
        configurationError: warnModel.storeLoadError
          ?? (warnModel.isCombinedViewActive ? nil : warnModel.savedServer?.credentialLoadWarning)
      ) == .serverAttention(message: warning)
    )
    let warnNav = MobileShellNavigationState()
    let warnOwner = MobileShellModel.InspectorOwner()
    let (warnWindow, warnHost) = Self.makeHostedWindow(
      model: warnModel,
      navigation: warnNav,
      inspectorOwner: warnOwner,
      frame: portraitFrame,
      horizontalSizeClass: .regular,
      colorScheme: .dark
    )
    defer {
      warnWindow.isHidden = true
      warnWindow.rootViewController = nil
    }
    guard case .configurationUnavailable = warnModel.transferBrowser.viewState else {
      Issue.record(
        "Expected .configurationUnavailable, got \(warnModel.transferBrowser.viewState)"
      )
      return
    }
    if UIDevice.current.userInterfaceIdiom == .pad {
      let splitVC = try #require(Self.findSplitViewController(in: warnHost))
      #expect(Self.exposesSupplementaryColumn(splitVC))
    }
  }

  @Test("One-profile zh-Hans portrait launch exposes list and keeps real selection across resize")
  @MainActor
  func testOneProfileRotationAndResizePreservesOwnedSelection() async throws {
    let portraitFrame = CGRect(x: 0, y: 0, width: 744, height: 1133)
    let landscapeFrame = CGRect(x: 0, y: 0, width: 1133, height: 744)
    let compactFrame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let profile = ServerProfile(name: "Portrait NAS", host: "192.168.1.50")
    let taskID = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let stub = StubTorrentBackend(
      profile: profile,
      torrents: [Self.makeSampleTorrent(id: taskID)]
    )
    let (singleStore, singleDefaults, singleSuite) = try Self.makeIsolatedStore(
      profiles: [profile]
    )
    defer { singleDefaults.removePersistentDomain(forName: singleSuite) }
    let singleModel = MobileShellModel(
      environment: .stub(backend: stub, store: singleStore),
      enableAutomaticEntitlementRefresh: false
    )
    singleModel.setLanguageMode(.simplifiedChinese)
    await singleModel.transferBrowser.refreshNow(forceFullSync: true)

    let navigation = MobileShellNavigationState()
    let owner = MobileShellModel.InspectorOwner()
    let (window, host) = Self.makeHostedWindow(
      model: singleModel,
      navigation: navigation,
      inspectorOwner: owner,
      frame: portraitFrame,
      horizontalSizeClass: .regular,
      colorScheme: .light
    )
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    if UIDevice.current.userInterfaceIdiom == .pad {
      let splitVC = try #require(Self.findSplitViewController(in: host))
      #expect(Self.exposesSupplementaryColumn(splitVC))
    }

    // Select a real task through the exact same `InspectorOwner` bound to the hosted view.
    #expect(singleModel.inspectTask(serverID: profile.id, torrentID: taskID, owner: owner))
    let expectedTask = ScopedTorrentID(serverID: profile.id, torrentID: taskID)
    Self.flushLayout(host, window: window)
    #expect(singleModel.inspectorOwner === owner)
    #expect(singleModel.inspectedTask == expectedTask)
    #expect(navigation.inspectedTask == expectedTask)

    // Resize the single retained window/host across portrait -> landscape -> compact -> portrait.
    let transitions: [(CGRect, UIUserInterfaceSizeClass)] = [
      (landscapeFrame, .regular),
      (compactFrame, .compact),
      (portraitFrame, .regular),
    ]
    for (frame, sizeClass) in transitions {
      window.frame = frame
      window.traitOverrides.horizontalSizeClass = sizeClass
      host.traitOverrides.horizontalSizeClass = sizeClass
      Self.flushLayout(host, window: window)
      #expect(singleModel.inspectorOwner === owner)
      #expect(singleModel.inspectedTask == expectedTask)
      #expect(navigation.inspectedTask == expectedTask)
      if UIDevice.current.userInterfaceIdiom == .pad, sizeClass == .regular {
        let splitVC = try #require(Self.findSplitViewController(in: host))
        #expect(Self.exposesSupplementaryColumn(splitVC))
      }
    }

    // Compact dismissal clears the selection; split-view dismissal leaves it untouched.
    navigation.handleCompactDetailDismiss(in: .splitView)
    #expect(navigation.inspectedTask == expectedTask)
    navigation.handleCompactDetailDismiss(in: .tabs)
    #expect(navigation.inspectedTask == nil)
  }
}
