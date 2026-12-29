import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #330 AppState Categories")
struct Issue330AppStateCategoryTests {
  private func makeTorrent(
    hash: String,
    name: String,
    labels: [String] = [],
    category: String? = nil,
    autoManaged: Bool? = nil
  ) throws -> Torrent {
    let id = try #require(TorrentID(validating: hash))
    return Torrent(
      id: id,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 100,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 100,
      downloadedEver: 100,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 0,
      labels: labels,
      category: category,
      autoManaged: autoManaged
    )
  }

  @Test("Category filtering and counts stay independent of same-name labels")
  func filteringAndCountsIndependentOfLabels() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue330-filter")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbitProfile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.profiles = [qbitProfile]
    state.selectedProfileID = qbitProfile.id
    state.serverCategories = [
      TorrentCategory(name: "Movies", savePath: "/movies"),
      TorrentCategory(name: "Empty", savePath: "/empty"),
    ]
    let t1 = try makeTorrent(
      hash: "0000000000000000000000000000000000000001",
      name: "InCatAndLabel",
      labels: ["Movies"],
      category: "Movies",
      autoManaged: true
    )
    let t2 = try makeTorrent(
      hash: "0000000000000000000000000000000000000002",
      name: "OnlyLabel",
      labels: ["Movies"],
      category: nil,
      autoManaged: false
    )
    state.torrents = [t1, t2]
    state.recomputeCategoryGroups()

    #expect(state.supportsCategories == true)
    #expect(state.categoryGroups.count == 3)
    #expect(state.categoryGroups.first(where: { $0.isUncategorized })?.torrentCount == 1)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.torrentCount == 1)
    #expect(state.categoryGroups.first(where: { $0.name == "Empty" })?.torrentCount == 0)

    state.selectSidebarFilter(.category("Movies"))
    #expect(state.filteredTorrents.map(\.name) == ["InCatAndLabel"])

    state.selectSidebarFilter(.uncategorized)
    #expect(state.filteredTorrents.map(\.name) == ["OnlyLabel"])

    state.selectSidebarFilter(.label("Movies"))
    #expect(Set(state.filteredTorrents.map(\.name)) == ["InCatAndLabel", "OnlyLabel"])

    #expect(state.affectedTorrents(forCategory: "Movies").count == 1)
    #expect(state.autoManagedCount(forCategory: "Movies") == 1)
  }

  @Test("Switching to Transmission disables supportsCategories and clears category state")
  func switchingToTransmissionClearsCategories() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue330-switch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbit = ServerProfile(name: "qBit", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let tr = ServerProfile(name: "TR", host: "127.0.0.1", port: 9091, engine: .transmission)
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.profiles = [qbit, tr]
    state.selectedProfileID = qbit.id
    state.serverCategories = [TorrentCategory(name: "Movies", savePath: "/movies")]
    state.recomputeCategoryGroups()
    state.selectSidebarFilter(.category("Movies"))

    state.selectProfile(tr.id)
    #expect(state.supportsCategories == false)
    #expect(state.serverCategories.isEmpty)
    #expect(state.categoryGroups.isEmpty)
    #expect(state.sidebarFilter == .status(.all))
  }

  @Test("setCategory rejects newline category names instead of clearing them")
  func setCategoryRejectsInvalidNewlineName() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue330-invalid")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbit = ServerProfile(name: "qBit", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.profiles = [qbit]
    state.selectedProfileID = qbit.id
    let t1 = try makeTorrent(
      hash: "0000000000000000000000000000000000000003",
      name: "KeepCat",
      labels: ["Movies"],
      category: "Movies",
      autoManaged: true
    )
    state.torrents = [t1]
    await state.setCategory("Bad\nName", for: [t1])
    #expect(state.torrents.first?.category == "Movies")
    #expect(state.torrents.first?.labels == ["Movies"])
    #expect(state.categoryErrorMessage != nil)
  }

  @Test("isAnyModalSheetPresented includes isCategoryManagerPresented")
  func modalSheetTrackingIncludesCategoryManager() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue330-modal")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    #expect(state.isAnyModalSheetPresented == false)
    state.isCategoryManagerPresented = true
    #expect(state.isAnyModalSheetPresented == true)
  }

  @Test("AppState category CRUD, setCategory partial failure, setAutoManagement, and addTorrent")
  func asyncCategoryLifecycleAndPartialFailure() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue330-async")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = AppStateCategoryMockTransport()
    let qbit = ServerProfile(name: "qBit", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let state = AppState(
      profiles: [qbit],
      selectedProfileID: qbit.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    // (1) refreshCategories works without a prior syncClientProfileIfNeeded
    await state.refreshCategories()
    #expect(state.serverCategories == [TorrentCategory(name: "Movies", savePath: "/movies")])
    let recomputesAfterFirstRefresh = state.categoryGroupsRecomputeCountForTesting
    #expect(recomputesAfterFirstRefresh == 1)

    // Unchanged refreshCategories skips redundant category group recompute
    await state.refreshCategories()
    #expect(state.categoryGroupsRecomputeCountForTesting == recomputesAfterFirstRefresh)

    // Edited category savePath on server recomputes and updates group metadata
    transport.categoriesJSON = #"{"Movies":{"name":"Movies","savePath":"/media/movies"}}"#
    await state.refreshCategories()
    #expect(state.categoryGroupsRecomputeCountForTesting == recomputesAfterFirstRefresh + 1)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.savePath == "/media/movies")
    transport.categoriesJSON = #"{"Movies":{"name":"Movies","savePath":"/movies"}}"#
    await state.refreshCategories()

    // Credential failure short-circuits refreshCategories
    let beforeFailCount = transport.requestCount(matching: "/torrents/categories")
    state.serverCredentialFailures[qbit.id] = KeychainAccessFailure(
      kind: .locked,
      status: nil,
      redactedMessage: "locked"
    )
    await state.refreshCategories()
    #expect(transport.requestCount(matching: "/torrents/categories") == beforeFailCount)
    state.serverCredentialFailures.removeValue(forKey: qbit.id)

    // (2) createCategory, editCategory, removeCategories (resets active .category filter)
    let created = await state.createCategory(name: "TV", savePath: "/tv")
    #expect(created == true)
    let edited = await state.editCategory(name: "TV", savePath: "/series")
    #expect(edited == true)
    state.selectSidebarFilter(.category("TV"))
    let removed = await state.removeCategories(["TV"])
    #expect(removed == true)
    #expect(state.sidebarFilter == SidebarFilter.status(.all))

    // (3) setCategory preserves autoManaged when nil and handles partial failure
    let t1 = try makeTorrent(
      hash: "0000000000000000000000000000000000000004",
      name: "Sample",
      labels: ["KeepTag"],
      category: nil,
      autoManaged: false
    )
    state.torrents = [t1]
    let recomputesBeforeSetCategory = state.categoryGroupsRecomputeCountForTesting
    await state.setCategory("Movies", for: [t1], autoManaged: nil)
    #expect(state.torrents.first?.category == "Movies")
    #expect(state.torrents.first?.autoManaged == false)
    #expect(state.torrents.first?.labels == ["KeepTag"])
    #expect(state.categoryGroupsRecomputeCountForTesting == recomputesBeforeSetCategory + 1)
    #expect(transport.requestCount(matching: "/torrents/setAutoManagement") == 0)

    transport.failSetAutoManagement = true
    await state.setCategory(nil, for: [t1], autoManaged: true)
    #expect(state.actionNotice?.style == .error)
    #expect(state.actionNotice?.message.contains("automatic management") == true)

    // (4) setAutoManagement succeeds once endpoint recovers without rebuilding categories
    transport.failSetAutoManagement = false
    let recomputesBeforeAutoMgmt = state.categoryGroupsRecomputeCountForTesting
    await state.setAutoManagement(true, for: [t1])
    #expect(state.torrents.first?.autoManaged == true)
    #expect(state.categoryGroupsRecomputeCountForTesting == recomputesBeforeAutoMgmt)

    // (5) addTorrent forwards category & autoManaged on qBittorrent
    _ = try await state.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:0000000000000000000000000000000000000005&dn=Cat",
      downloadDir: nil,
      paused: true,
      labels: ["KeepTag"],
      category: "Movies",
      autoManaged: true,
      refreshAfterAdd: false,
      showSafetyWarning: false
    )
    let addBody = transport.lastBody(matching: "/torrents/add") ?? ""
    #expect(addBody.contains("category=Movies"))
    #expect(addBody.contains("autoTMM=true"))
    #expect(addBody.contains("tags=KeepTag"))
  }

  @Test(
    "Selected inspector merges and linked H&R tracker verification preserve category and autoTMM")
  func inspectorAndTrackerVerificationPreserveCategoryState() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue421-preserve")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hash = "0000000000000000000000000000000000000421"
    let transport = AppStateCategoryMockTransport()
    transport.torrentsInfoJSON = """
      [{"hash":"\(hash)","name":"CatMovie","state":"uploading","progress":1.0,
        "size":4096,"total_size":4096,"amount_left":0,"seeding_time":288000,
        "ratio":1.0,"category":"Movies","auto_tmm":true,"tags":"KeepTag",
        "tracker":"https://main.test/announce","trackers_count":2}]
      """
    transport.trackersJSON = """
      [{"url":"https://main.test/announce","status":2,"tier":0},
       {"url":"https://secondary.test/announce","status":2,"tier":1}]
      """
    let qbit = ServerProfile(name: "qBit", host: "127.0.0.1", port: 8080, engine: .qbittorrent)
    let state = AppState(
      profiles: [qbit],
      selectedProfileID: qbit.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let link = TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: true, trackerOverrides: [link])
    state.trackerProfiles = [
      TrackerProfile(
        displayName: "Site",
        hostRules: [TrackerHostRule(host: "secondary.test")],
        linkedHitAndRunOverrideID: link.id
      )
    ]
    state.serverCategories = [TorrentCategory(name: "Movies", savePath: "/movies")]

    let base = try makeTorrent(
      hash: hash,
      name: "CatMovie",
      labels: ["KeepTag"],
      category: "Movies",
      autoManaged: true
    )
    state.torrents = [base]
    state.recomputeCategoryGroups()
    state.selectSingleTorrent(base.id)

    let cachedFile = TorrentFile(name: "cat.mkv", length: 100, bytesCompleted: 100)
    let cachedFileStat = TorrentFileStat(bytesCompleted: 100, wanted: true, priority: 0)
    let cachedPeer = TorrentPeer(
      address: "198.51.100.42",
      port: 51413,
      clientName: "qBittorrent",
      progress: 1.0,
      rateToClient: 0,
      rateToPeer: 0
    )

    // Files only
    state.selectedTorrentFilesID = base.id
    state.selectedTorrentFilesIdentityKey = base.stableIdentityKey
    state.selectedTorrentFiles = [cachedFile]
    state.selectedTorrentFileStats = [cachedFileStat]
    #expect(state.selectedTorrent?.files == [cachedFile])
    #expect(state.selectedTorrent?.category == "Movies")
    #expect(state.selectedTorrent?.autoManaged == true)
    #expect(state.selectedTorrent?.labels == ["KeepTag"])

    // Peers only
    state.selectedTorrentFiles = []
    state.selectedTorrentFileStats = []
    state.selectedTorrentPeersIdentityKey = base.stableIdentityKey
    state.selectedTorrentPeers = [cachedPeer]
    #expect(state.selectedTorrent?.peers == [cachedPeer])
    #expect(state.selectedTorrent?.category == "Movies")
    #expect(state.selectedTorrent?.autoManaged == true)

    // Files + Peers
    state.selectedTorrentFiles = [cachedFile]
    state.selectedTorrentFileStats = [cachedFileStat]
    #expect(state.selectedTorrent?.files == [cachedFile])
    #expect(state.selectedTorrent?.peers == [cachedPeer])
    #expect(state.selectedTorrent?.category == "Movies")
    #expect(state.selectedTorrent?.autoManaged == true)

    // Linked H&R tracker verification writes merged copy back into live torrents
    let verified = try #require(
      await state.verifiedTrackerTargets([base], epoch: state.connectionEpoch))
    #expect(verified.first?.trackerStats.count == 2)
    #expect(verified.first?.category == "Movies")
    #expect(verified.first?.autoManaged == true)
    #expect(state.torrents.first?.trackerStats.count == 2)
    #expect(state.torrents.first?.category == "Movies")
    #expect(state.torrents.first?.autoManaged == true)
    #expect(state.selectedTorrent?.category == "Movies")
    #expect(state.selectedTorrent?.autoManaged == true)
    #expect(state.categoryGroups.first(where: { $0.name == "Movies" })?.torrentCount == 1)
    #expect(state.categoryGroups.first(where: { $0.isUncategorized })?.torrentCount == 0)
    #expect(state.autoManagedCount(forCategory: "Movies") == 1)
  }
}

private final class AppStateCategoryMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var bodies: [(path: String, body: String)] = []
  var failSetAutoManagement = false
  private var storedCategoriesJSON = #"{"Movies":{"name":"Movies","savePath":"/movies"}}"#
  private var storedTorrentsInfoJSON = "[]"
  private var storedTrackersJSON = "[]"
  var categoriesJSON: String {
    get { lock.withLock { storedCategoriesJSON } }
    set { lock.withLock { storedCategoriesJSON = newValue } }
  }
  var torrentsInfoJSON: String {
    get { lock.withLock { storedTorrentsInfoJSON } }
    set { lock.withLock { storedTorrentsInfoJSON = newValue } }
  }
  var trackersJSON: String {
    get { lock.withLock { storedTrackersJSON } }
    set { lock.withLock { storedTrackersJSON = newValue } }
  }

  func requestCount(matching suffix: String) -> Int {
    lock.withLock { paths.filter { $0.hasSuffix(suffix) }.count }
  }

  func lastBody(matching suffix: String) -> String? {
    lock.withLock { bodies.last { $0.path.hasSuffix(suffix) }?.body }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path
    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
    let shouldFailAuto = lock.withLock {
      paths.append(path)
      bodies.append((path, body))
      return failSetAutoManagement
    }
    func ok(_ data: Data = Data(), headers: [String: String] = [:]) throws -> (Data, URLResponse) {
      let resp = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
      )
      return (data, resp)
    }
    if path.hasSuffix("/auth/login") {
      return try ok(Data("Ok.".utf8), headers: ["Set-Cookie": "SID=test; Path=/"])
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try ok(Data("2.11.0".utf8))
    }
    if path.hasSuffix("/app/version") {
      return try ok(Data("v5.0.3".utf8))
    }
    if path.hasSuffix("/torrents/categories") {
      let json = lock.withLock { storedCategoriesJSON }
      return try ok(Data(json.utf8))
    }
    if path.hasSuffix("/torrents/info") {
      let json = lock.withLock { storedTorrentsInfoJSON }
      return try ok(Data(json.utf8))
    }
    if path.hasSuffix("/torrents/trackers") {
      let json = lock.withLock { storedTrackersJSON }
      return try ok(Data(json.utf8))
    }
    if path.hasSuffix("/torrents/properties") {
      return try ok(Data(#"{"is_private":true}"#.utf8))
    }
    if path.hasSuffix("/torrents/setAutoManagement"), shouldFailAuto {
      let resp = try #require(
        HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)
      )
      return (Data("fail".utf8), resp)
    }
    if path.hasSuffix("/sync/maindata") {
      return try ok(Data(#"{"rid":1,"full_update":true,"torrents":{}}"#.utf8))
    }
    return try ok()
  }
}
