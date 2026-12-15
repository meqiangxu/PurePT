import Foundation
import PurePTCore
import PurePTWidget
import Testing

@testable import PurePT

private final class RecordingWidgetReloader: WidgetCenterReloading, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func reloadStatusWidget() {
    lock.withLock { count += 1 }
  }

  var reloadCount: Int {
    lock.withLock { count }
  }
}

@Suite("Issue #85 WidgetKit & App Ecosystem Tests")
struct Issue85WidgetAndAppEcosystemTests {
  @Test("PurePTURLRouter parses purept://errors and purept://status and AppState focuses errors")
  @MainActor
  func testURLRoutingAndAppStateErrorsFilter() throws {
    let errorsURL = try #require(URL(string: "purept://errors"))
    let statusURL = try #require(URL(string: "purept://status"))
    #expect(PurePTURLRouter.parse(errorsURL) == .success(.openErrors))
    #expect(PurePTURLRouter.parse(statusURL) == .success(.openStatus))

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue85-url")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    var focusCount = 0
    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      mainWindowOpener: { focusCount += 1 }
    )
    appState.handleIncomingURL(errorsURL)
    #expect(focusCount == 1)
    #expect(appState.sidebarFilter == .status(.errors))

    appState.sidebarFilter = .status(.all)
    appState.handleIncomingURL(statusURL)
    #expect(focusCount == 2)
    #expect(appState.sidebarFilter == .status(.all))
  }

  @Test("AppState publishes redacted WidgetStatusSnapshot to injected WidgetSnapshotStore")
  @MainActor
  func testAppStatePublishesWidgetSnapshot() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue85-widget")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-appstate-widget-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let snapshotURL = tempDir.appendingPathComponent("widget-snapshot.json")
    let widgetStore = WidgetSnapshotStore(fileURL: snapshotURL)
    let reloader = RecordingWidgetReloader()

    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      widgetSnapshotStore: widgetStore,
      widgetCenterReloader: reloader
    )

    let config = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: true,
      altSpeedDown: 50,
      altSpeedUp: 50
    )
    appState.applyExternalSessionConfig(config)
    await appState.flushWidgetSnapshotWritesForTesting()

    let loaded = try #require(try widgetStore.loadStrict())
    #expect(loaded.isTurtleModeEnabled)
    #expect(loaded.serverID == ServerProfile.defaultLocal.id)
    #expect(reloader.reloadCount >= 1)
  }

  @Test("Default unit-test AppState keeps WidgetSnapshotStore nil without touching ~/Library")
  @MainActor
  func testUninjectedAppStateDoesNotWriteWidgetSnapshots() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue85-noop")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(appState.isSmokeIsolatedForTesting)
  }

  @Test("PurePTStore.makeSharedAppStore resolves explicit suite without mutating selectedProfileID")
  func testSharedAppStoreAndNonMutatingLookup() throws {
    let (defaults, suiteName) = try CoreTestUserDefaultsHelper.makeIsolated(scope: "issue85-store")
    defer { CoreTestUserDefaultsHelper.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let p1 = ServerProfile(name: "Primary", host: "127.0.0.1", port: 9091, password: "pw1")
    let p2 = ServerProfile(name: "Secondary Seedbox", host: "10.0.0.2", port: 9091, password: "pw2")
    try store.upsertProfile(p1, credentialUpdate: .set)
    try store.upsertProfile(p2, credentialUpdate: .set)
    store.setSelectedProfileID(p1.id)

    let resolved = try store.resolveProfile(matching: "Secondary")
    #expect(resolved.id == p2.id)
    #expect(resolved.password == "pw2")
    #expect(store.selectedProfileID() == p1.id)
  }
}

private enum CoreTestUserDefaultsHelper {
  static func makeIsolated(
    scope: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: scope)
  }

  static func cleanup(defaults: UserDefaults, suiteName: String) {
    TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName)
  }
}
