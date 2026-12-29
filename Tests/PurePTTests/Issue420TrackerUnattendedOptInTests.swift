import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue420RPCTransport: RPCTransport, @unchecked Sendable {
  struct AddCall: Equatable, Sendable {
    let host: String
    let port: Int?
    let downloadDir: String?
    let labels: [String]
  }

  private let lock = NSLock()
  private var adds: [AddCall] = []

  var recordedAdds: [AddCall] {
    lock.withLock { adds }
  }

  func resetAdds() {
    lock.withLock { adds.removeAll() }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let fallbackURL = URL(fileURLWithPath: "/transmission/rpc")
    let url = request.url ?? fallbackURL
    let host = url.host ?? ""
    let port = url.port
    var method = ""
    var arguments: [String: Any] = [:]
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      method = json["method"] as? String ?? ""
      arguments = json["arguments"] as? [String: Any] ?? [:]
    }

    if method == "torrent-add" {
      let call = AddCall(
        host: host,
        port: port,
        downloadDir: arguments["download-dir"] as? String,
        labels: arguments["labels"] as? [String] ?? []
      )
      lock.withLock { adds.append(call) }
    }

    let responseJSON: String
    switch method {
    case "session-get":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "download-dir": "/data/default",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "encryption": "required",
            "utp-enabled": true,
            "peer-port": 51413
          }
        }
        """
    case "torrent-get":
      responseJSON = """
        { "result": "success", "arguments": { "torrents": [] } }
        """
    case "torrent-add":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 1,
              "hashString": "0123456789abcdef0123456789abcdef01234567",
              "name": "SampleRelease"
            }
          }
        }
        """
    default:
      responseJSON = #"{ "result": "success", "arguments": {} }"#
    }

    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "sid-test"]
      ) ?? HTTPURLResponse()
    return (Data(responseJSON.utf8), response)
  }
}

private final class Issue420HTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try handler(request)
  }

  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    try await data(for: request)
  }
}

private final class Issue420TrashBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [URL] = []

  func record(_ url: URL) {
    lock.withLock { items.append(url) }
  }

  var urls: [URL] {
    lock.withLock { items }
  }
}

@MainActor
@Suite("Issue #420 — Per-profile unattended tracker routing opt-in")
struct Issue420TrackerUnattendedOptInTests {
  private nonisolated static func makeMinimalTorrentData(
    name: String = "SiteBRelease",
    announce: String = "https://tracker.siteb.example/announce"
  ) -> Data {
    let info =
      "d6:lengthi1024e4:name\(name.utf8.count):\(name)"
      + "12:piece lengthi16384e6:pieces20:12345678901234567890e"
    let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makeTempTorrentFile(name: String) throws -> (dir: URL, file: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue420-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("\(name).torrent")
    try makeMinimalTorrentData(name: name).write(to: file)
    return (dir, file)
  }

  private static func makeAppState(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    defaults: UserDefaults,
    rpc: Issue420RPCTransport,
    rssCredentialStore: InMemoryCredentialStore = InMemoryCredentialStore(),
    rssFileURL: URL? = nil,
    http: Issue420HTTPTransport? = nil,
    trash: Issue420TrashBox? = nil
  ) -> AppState {
    AppState(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      rssCredentialStore: rssCredentialStore,
      rssHTTPTransport: http,
      rssFileURL: rssFileURL,
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      trashFileHandler: { url in trash?.record(url) }
    )
  }

  @Test("Editor policy gates opt-in to resolved hold-free destinations and resets on edits")
  func editorPolicyGatingAndResets() {
    let serverA = ServerProfile(
      name: "Server A",
      host: "a.example.org",
      port: 9091,
      downloadDirPresets: ["/data/site-a", "/data/alt-a"]
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let servers = [serverA, serverB]

    var draft = TrackerProfile(
      displayName: "Site B",
      hostRules: [TrackerHostRule(host: "tracker.siteb.example")]
    )
    #expect(!draft.unattendedRoutingEnabled)

    // Unassigned server cannot enable unattended routing.
    let unassigned = TrackerProfileResolver.resolveDestination(for: draft, servers: servers)
    #expect(!unassigned.canEnableUnattendedRouting)
    #expect(
      !TrackerProfileEditorPolicy.canToggleUnattendedRouting(draft: draft, destination: unassigned))
    draft = TrackerProfileEditorPolicy.setUnattendedRouting(
      true, in: draft, destination: unassigned)
    #expect(!draft.unattendedRoutingEnabled)

    // Assigning a server and saved preset enables toggling, while remaining off by default.
    draft = TrackerProfileEditorPolicy.selectServer(serverB.id, in: draft)
    draft = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-b", in: draft)
    #expect(!draft.unattendedRoutingEnabled)
    let resolved = TrackerProfileResolver.resolveDestination(for: draft, servers: servers)
    #expect(resolved.canEnableUnattendedRouting)
    #expect(
      TrackerProfileEditorPolicy.canToggleUnattendedRouting(draft: draft, destination: resolved))

    // Active hold blocks opt-in; clearing the hold keeps opt-in off until explicitly enabled.
    draft.routingHoldReasons = [.restoredPendingReview]
    let held = TrackerProfileResolver.resolveDestination(for: draft, servers: servers)
    #expect(!held.canEnableUnattendedRouting)
    #expect(!TrackerProfileEditorPolicy.canToggleUnattendedRouting(draft: draft, destination: held))
    draft = TrackerProfileEditorPolicy.setUnattendedRouting(true, in: draft, destination: held)
    #expect(!draft.unattendedRoutingEnabled)

    draft = TrackerProfileEditorPolicy.clearRoutingHold(in: draft)
    #expect(!draft.hasRoutingHold)
    #expect(!draft.unattendedRoutingEnabled)

    // Explicit opt-in succeeds and marks the draft dirty against a saved non-opted-in copy.
    let saved = draft
    let clearedDest = TrackerProfileResolver.resolveDestination(for: draft, servers: servers)
    draft = TrackerProfileEditorPolicy.setUnattendedRouting(
      true, in: draft, destination: clearedDest)
    #expect(draft.unattendedRoutingEnabled)
    #expect(
      TrackerProfileEditorPolicy.hasUnsavedChanges(
        draft: draft, saved: saved, labelsText: "", pendingHostText: ""
      )
    )

    // Selecting the same server or normalized preset is a no-op.
    draft = TrackerProfileEditorPolicy.selectServer(serverB.id, in: draft)
    draft = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-b/", in: draft)
    #expect(draft.unattendedRoutingEnabled)

    // Changing directory preset resets opt-in.
    draft = TrackerProfileEditorPolicy.selectDirectoryPreset(nil, in: draft)
    #expect(!draft.unattendedRoutingEnabled)

    // Re-enable, then changing server resets opt-in; clearing server also clears preset.
    let defaultDest = TrackerProfileResolver.resolveDestination(for: draft, servers: servers)
    draft = TrackerProfileEditorPolicy.setUnattendedRouting(
      true, in: draft, destination: defaultDest)
    draft = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-b", in: draft)
    let presetDest = TrackerProfileResolver.resolveDestination(for: draft, servers: servers)
    draft = TrackerProfileEditorPolicy.setUnattendedRouting(
      true, in: draft, destination: presetDest)
    #expect(draft.unattendedRoutingEnabled)

    draft = TrackerProfileEditorPolicy.selectServer(serverA.id, in: draft)
    #expect(!draft.unattendedRoutingEnabled)
    draft = TrackerProfileEditorPolicy.selectServer(nil, in: draft)
    #expect(draft.serverID == nil)
    #expect(draft.downloadDirectoryPreset == nil)
    #expect(!draft.unattendedRoutingEnabled)

    // A previously opted-in draft whose preset was later removed can still be toggled off.
    let brokenSaved = TrackerProfile(
      displayName: "Broken",
      hostRules: [TrackerHostRule(host: "broken.example")],
      serverID: serverA.id,
      downloadDirectoryPreset: "/data/removed",
      unattendedRoutingEnabled: true
    )
    let brokenDest = TrackerProfileResolver.resolveDestination(for: brokenSaved, servers: servers)
    #expect(!brokenDest.canEnableUnattendedRouting)
    #expect(
      TrackerProfileEditorPolicy.canToggleUnattendedRouting(
        draft: brokenSaved, destination: brokenDest
      )
    )
    let disabled = TrackerProfileEditorPolicy.setUnattendedRouting(
      false, in: brokenSaved, destination: brokenDest
    )
    #expect(!disabled.unattendedRoutingEnabled)

    // Missing server blocks enabling.
    var missingServerDraft = TrackerProfile(
      displayName: "Missing",
      hostRules: [TrackerHostRule(host: "missing.example")],
      serverID: UUID()
    )
    let missingDest = TrackerProfileResolver.resolveDestination(
      for: missingServerDraft, servers: servers
    )
    #expect(!missingDest.canEnableUnattendedRouting)
    missingServerDraft = TrackerProfileEditorPolicy.setUnattendedRouting(
      true, in: missingServerDraft, destination: missingDest
    )
    #expect(!missingServerDraft.unattendedRoutingEnabled)
  }

  @Test(
    "Editor save and reload gate RSS and Watch Folder auto-add until opt-in",
    arguments: [true, false]
  )
  func rssAndWatchFolderRequireExplicitOptIn(useMagnetForRSS: Bool) async throws {
    let scope = "issue420-e2e-\(useMagnetForRSS)"
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: scope)
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (dir, file) = try Self.makeTempTorrentFile(name: "SiteBRelease")
    defer { try? FileManager.default.removeItem(at: dir) }

    let link =
      useMagnetForRSS
      ? "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        + "&amp;tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
      : "https://example.org/siteb.torrent"
    let xml = """
      <rss version="2.0"><channel><item><title>SiteBRelease</title><link>\(link)</link>
      </item></channel></rss>
      """
    let http = Issue420HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      let data = url.path == "/feed" ? Data(xml.utf8) : Self.makeMinimalTorrentData()
      return (data, response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let servers = [serverA, serverB]
    let rssFileURL = dir.appendingPathComponent("rss-feeds.json")
    let rssCredentialStore = InMemoryCredentialStore()
    let rpc = Issue420RPCTransport()
    let trash = Issue420TrashBox()

    let state = Self.makeAppState(
      profiles: servers,
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      rssCredentialStore: rssCredentialStore,
      rssFileURL: rssFileURL,
      http: http,
      trash: trash
    )
    await state.waitForInitialRSSLoad()

    // 1. Create and save a profile through the editor policy with default opt-in OFF.
    var draft = TrackerProfile(
      displayName: "Site B",
      hostRules: [TrackerHostRule(host: "tracker.siteb.example")]
    )
    draft = TrackerProfileEditorPolicy.selectServer(serverB.id, in: draft)
    draft = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-b", in: draft)
    let initialCandidate = TrackerProfileEditorPolicy.makeDraft(
      from: draft, labelsText: "SiteB"
    )
    let initialSaved = try state.upsertTrackerProfile(initialCandidate).get()
    #expect(!initialSaved.unattendedRoutingEnabled)

    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    // Without opt-in, both RSS and Watch Folder hold.
    let expectedOptInReason = ImportRoutingHoldReason.unattendedOptInRequired(
      profileName: "Site B"
    ).localizedDescription
    let rssHeld = await state.pollRSSFeed(id: feed.id)
    #expect(rssHeld?.addedCount == 0)
    #expect(rssHeld?.failedCount == 1)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    #expect(state.rssFeeds[0].lastErrorMessage?.contains(expectedOptInReason) == true)

    await state.handleWatchFolderDiscovered([file])
    #expect(rpc.recordedAdds.isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(state.actionNotice?.message.contains(expectedOptInReason) == true)

    // 2. Simulate restore hold, then clear the hold without opting in — still held.
    let restored = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: TrackerProfilesArchiveSection(trackerProfiles: [initialSaved]),
      existingProfiles: [],
      existingHitAndRunPolicy: HitAndRunPolicy(),
      availableServers: servers
    )
    var restoredProfile = try #require(restored.profiles.first)
    #expect(restoredProfile.hasRoutingHold)
    #expect(!restoredProfile.unattendedRoutingEnabled)

    restoredProfile = TrackerProfileEditorPolicy.clearRoutingHold(in: restoredProfile)
    #expect(!restoredProfile.hasRoutingHold)
    #expect(!restoredProfile.unattendedRoutingEnabled)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: restoredProfile, labelsText: "SiteB")
    ).get()

    let rssStillHeld = await state.pollRSSFeed(id: feed.id)
    #expect(rssStillHeld?.addedCount == 0)
    #expect(rssStillHeld?.failedCount == 1)
    await state.handleWatchFolderDiscovered([file])
    #expect(rpc.recordedAdds.isEmpty)
    #expect(trash.urls.isEmpty)

    // 3. Deliberately opt in through the editor policy, save, and reload into a fresh AppState.
    let dest = TrackerProfileResolver.resolveDestination(
      for: restoredProfile, servers: servers
    )
    #expect(dest.canEnableUnattendedRouting)
    let optedInDraft = TrackerProfileEditorPolicy.setUnattendedRouting(
      true, in: restoredProfile, destination: dest
    )
    let savedOptedIn = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: optedInDraft, labelsText: "SiteB")
    ).get()
    #expect(savedOptedIn.unattendedRoutingEnabled)

    try state.rssFeedStore.flush()

    let reloaded = Self.makeAppState(
      profiles: servers,
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      rssCredentialStore: rssCredentialStore,
      rssFileURL: rssFileURL,
      http: http,
      trash: trash
    )
    await reloaded.waitForInitialRSSLoad()
    #expect(reloaded.rssFeeds.count == 1)
    let reloadedProfile = try #require(reloaded.trackerProfiles.first)
    #expect(reloadedProfile.unattendedRoutingEnabled)
    #expect(!reloadedProfile.hasRoutingHold)

    await reloaded.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    reloaded.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let rssAdded = await reloaded.pollRSSFeed(id: feed.id)
    #expect(rssAdded?.addedCount == 1)
    #expect(rssAdded?.failedCount == 0)

    await reloaded.handleWatchFolderDiscovered([file])
    let expectedAdd = Issue420RPCTransport.AddCall(
      host: "b.example.org",
      port: 9092,
      downloadDir: "/data/site-b",
      labels: ["SiteB"]
    )
    #expect(rpc.recordedAdds == [expectedAdd, expectedAdd])
    #expect(trash.urls == [file.standardizedFileURL])

    // 4. Changing serverB's endpoint puts the profile on hold and disables opt-in again.
    rpc.resetAdds()
    var movedServerB = serverB
    movedServerB.port = 9093
    reloaded.profiles = [serverA, movedServerB]
    let heldAfterEndpointChange = try #require(reloaded.trackerProfiles.first)
    #expect(heldAfterEndpointChange.routingHoldReasons.contains(.unresolvedDestination))
    #expect(!heldAfterEndpointChange.unattendedRoutingEnabled)

    // Both RSS and Watch Folder hold again after endpoint change.
    reloaded.rssFeeds[0].seenItemKeys = []
    let rssHeldAfterMove = await reloaded.pollRSSFeed(id: feed.id)
    #expect(rssHeldAfterMove?.addedCount == 0)
    #expect(rssHeldAfterMove?.failedCount == 1)

    let (dir2, file2) = try Self.makeTempTorrentFile(name: "SiteBReleaseAfterMove")
    defer { try? FileManager.default.removeItem(at: dir2) }
    reloaded.watchFolderSettings.folderPath = dir2.path
    await reloaded.handleWatchFolderDiscovered([file2])
    #expect(rpc.recordedAdds.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file2.path))
  }

  @Test("Unattended opt-in strings are localized across en, es, and zh-Hans")
  func localizationCoverage() throws {
    let catalog = try #require(L10n.cachedCatalog())
    let keys = [
      "Allow RSS and Watch Folder auto-add to this destination",
      "Off by default and cleared after restore, endpoint changes, or destination edits.",
      "Unattended routing cannot be enabled until the destination is resolved and confirmed.",
    ]
    for key in keys {
      let en = try #require(catalog.localizedString(forKey: key, locale: "en"))
      let es = try #require(catalog.localizedString(forKey: key, locale: "es"))
      let zh = try #require(catalog.localizedString(forKey: key, locale: "zh-Hans"))
      #expect(!en.isEmpty)
      #expect(!es.isEmpty)
      #expect(!zh.isEmpty)
      let enSpecs = StringCatalog.formatSpecifiers(in: en)
      #expect(StringCatalog.formatSpecifiers(in: es) == enSpecs)
      #expect(StringCatalog.formatSpecifiers(in: zh) == enSpecs)
    }
  }
}
