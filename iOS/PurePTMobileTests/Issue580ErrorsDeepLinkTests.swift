import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("Issue #580 — iOS Errors deep link coalescing", .serialized)
struct Issue580ErrorsDeepLinkTests {
  private final class RecordingQBitTransport: RPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var fullSyncCount = 0
    private var trackerRequestCount = 0
    private let hash: String

    init(hash: String) {
      self.hash = hash
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: nil,
          headerFields: ["Content-Type": "application/json"]
        )
      )
      if url.path.hasSuffix("/sync/maindata") {
        let isFull = url.query?.contains("rid=0") == true
        if isFull {
          lock.withLock { fullSyncCount += 1 }
        }
        let json =
          isFull
          ? """
          {"rid":1,"full_update":true,"torrents":{"\(hash)":{"state":"uploading",
           "tracker":"https://primary.test/announce","trackers_count":2}}}
          """
          : #"{"rid":2}"#
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        lock.withLock { trackerRequestCount += 1 }
        let json = """
          [{"url":"https://primary.test/announce","status":2,"tier":0},
           {"url":"https://secondary.test/announce","status":4,"tier":1,"msg":"Denied"}]
          """
        return (Data(json.utf8), response)
      }
      let json = """
        {"dht":false,"pex":false,"lsd":false,
         "up_limit":0,"dl_limit":0,"alt_up_limit":0,"alt_dl_limit":0}
        """
      return (Data(json.utf8), response)
    }

    func counts() -> (fullSyncs: Int, trackers: Int) {
      lock.withLock { (fullSyncCount, trackerRequestCount) }
    }
  }

  private static func waitUntil(
    description: String,
    timeout: Duration = .seconds(30),
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while await !condition() {
      guard clock.now < deadline else {
        Issue.record("Timed out waiting for: \(description)")
        return
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test("Opening purept://errors after All sync coalesces to one qBittorrent full sync")
  @MainActor
  func openErrorsDeepLinkCoalescesRefresh() async throws {
    let suiteName = "com.purept.ios.issue580.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let profile = ServerProfile(
      name: "qBit",
      host: "198.51.100.30",
      port: 8080,
      rpcPath: "/",
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    store.setSelectedProfileID(profile.id)

    let hash = String(repeating: "7", count: 40)
    let transport = RecordingQBitTransport(hash: hash)
    let env = MobileAppEnvironment(
      store: store,
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      transportFactory: { _ in transport },
      resourceChecker: MobileCoreResourceStatus.checkLive,
      proStoreClient: StubMobileProStoreClient(),
      usesStubBackendByDefault: true,
      syncGlobalLanguageMode: false
    )
    let model = MobileShellModel(environment: env)
    defer { model.handleSceneActivity(.background) }

    model.handleSceneActivity(.active)
    try await Self.waitUntil(description: "initial All sync") {
      model.transferBrowser.viewState == .populated
        && model.transferBrowser.visibleRows.count == 1
    }
    let before = transport.counts()
    #expect(before.fullSyncs == 1)
    #expect(before.trackers == 0)

    let errorsURL = try #require(PurePTMobileDeepLink.errorsURL)
    let navigation = MobileShellNavigationState()
    let owner = MobileShellModel.InspectorOwner()
    let section = model.handleIncomingURL(errorsURL, navigation: navigation, owner: owner)
    #expect(section == .transfers)
    #expect(model.transferBrowser.activeFilter == .errors)
    #expect(model.transferBrowser.viewState == .loading)

    try await Self.waitUntil(description: "errors inspection completed") {
      !model.transferBrowser.isAwaitingErrorInspectionRefresh
        && model.transferBrowser.viewState == .populated
    }
    // Yield briefly to confirm no duplicate follow-up refresh task fires.
    try await Task.sleep(for: .milliseconds(50))

    let after = transport.counts()
    #expect(model.transferBrowser.visibleRows.count == 1)
    #expect(after.fullSyncs == 2)
    #expect(after.trackers == 1)
  }
}
