import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class UXWave3MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsPayloadJSON: Data

  init(torrentsJSON: String) {
    self.torrentsPayloadJSON = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
    )
  }

  func setTorrentsJSON(_ torrentsJSON: String) {
    lock.withLock {
      torrentsPayloadJSON = Data(
        #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
      )
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let payload = lock.withLock { torrentsPayloadJSON }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      return (payload, response)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.5",
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """.utf8
      )
      return (json, response)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 2,
            "pausedTorrentCount": 0,
            "torrentCount": 2,
            "downloadSpeed": 0,
            "uploadSpeed": 0
          }
        }
        """.utf8
      )
      return (json, response)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
    }
  }
}

@Suite("UX Wave 3")
@MainActor
struct UXWave3Tests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "uxWave3")
  }

  private static func makeTorrentJSON(
    id: Int,
    name: String,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    addedDate: Int64 = 1_700_000_000,
    trackerHost: String = "alpha.tracker.example",
    labels: [String] = []
  ) -> [String: Any] {
    [
      "id": id,
      "name": name,
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1_000_000,
      "sizeWhenDone": 1_000_000,
      "leftUntilDone": 0,
      "rateDownload": rateDownload,
      "rateUpload": rateUpload,
      "uploadRatio": 1.5,
      "uploadedEver": 1_500_000,
      "downloadedEver": 1_000_000,
      "eta": -1,
      "addedDate": addedDate,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "isFinished": true,
      "isPrivate": true,
      "secondsSeeding": 7200,
      "queuePosition": id,
      "labels": labels,
      "trackerStats": [
        [
          "id": 1,
          "announce": "https://\(trackerHost)/announce",
          "host": trackerHost,
          "hasAnnounced": true,
          "lastAnnounceSucceeded": true,
          "lastAnnounceResult": "Success",
          "seederCount": 10,
          "leecherCount": 2,
        ]
      ],
    ]
  }

  private static func encodeTorrentsJSON(_ items: [[String: Any]]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: items)
    return try #require(String(data: data, encoding: .utf8))
  }

  private static func makeState(
    defaults: UserDefaults,
    torrents: [[String: Any]] = []
  ) throws -> (AppState, UXWave3MockTransport) {
    let json = try encodeTorrentsJSON(torrents)
    let transport = UXWave3MockTransport(torrentsJSON: json)
    let profile = ServerProfile(name: "NAS", host: "192.168.1.50", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    return (state, transport)
  }

  // MARK: - 1. Live-Sort Freeze

  @Test("Volatile sort freezes on hover, updates metrics in-place, and re-sorts on unhover")
  func liveSortFreezeOnHoverAndContextMenu() async throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let t1 = Self.makeTorrentJSON(id: 1, name: "Alpha", rateDownload: 500)
    let t2 = Self.makeTorrentJSON(id: 2, name: "Beta", rateDownload: 200)
    let (state, transport) = try Self.makeState(defaults: defaults, torrents: [t1, t2])
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    state.sortOption = .downloadSpeed
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id1, id2])
    #expect(!state.isLiveSortOrderFrozen)

    // Hover freezes order
    state.setTorrentListHovered(true)
    #expect(state.isLiveSortOrderFrozen)

    // Speed flips on poll tick, but order remains [1, 2] while hovered and metrics update in-place
    transport.setTorrentsJSON(
      try Self.encodeTorrentsJSON([
        Self.makeTorrentJSON(id: 1, name: "Alpha", rateDownload: 100),
        Self.makeTorrentJSON(id: 2, name: "Beta", rateDownload: 900),
      ])
    )
    await state.refresh(forceFullSync: true)
    #expect(state.filteredTorrents.map(\.id) == [id1, id2])
    #expect(state.filteredTorrents.first(where: { $0.id == id2 })?.rateDownload == 900)

    // Open context menu keeps order frozen even when hover ends
    state.setTorrentContextMenuOpen(true)
    state.setTorrentListHovered(false)
    #expect(state.isLiveSortOrderFrozen)
    #expect(state.filteredTorrents.map(\.id) == [id1, id2])

    // Closing context menu unfreezes and re-sorts immediately
    state.endCardContextMenu()
    #expect(!state.isLiveSortOrderFrozen)
    #expect(state.filteredTorrents.map(\.id) == [id2, id1])
  }

  @Test(
    "Frozen sort appends newly matching torrents, drops removed, and re-sorts on sort change"
  )
  func liveSortFreezeAppendRemoveAndExplicitSort() async throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (state, transport) = try Self.makeState(
      defaults: defaults,
      torrents: [
        Self.makeTorrentJSON(id: 1, name: "Alpha", rateUpload: 500),
        Self.makeTorrentJSON(id: 2, name: "Beta", rateUpload: 200),
      ]
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let id3 = TorrentID.fallback(transmissionID: 3)
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    state.setTorrentListHovered(true)
    #expect(state.filteredTorrents.map(\.id) == [id1, id2])

    // Remove id 1, add id 3 with highest speed -> id 3 appends after id 2 without jumping ahead
    transport.setTorrentsJSON(
      try Self.encodeTorrentsJSON([
        Self.makeTorrentJSON(id: 2, name: "Beta", rateUpload: 200),
        Self.makeTorrentJSON(id: 3, name: "Gamma", rateUpload: 999),
      ])
    )
    await state.refresh(forceFullSync: true)
    #expect(state.filteredTorrents.map(\.id) == [id2, id3])

    // Explicit sort direction flip re-sorts immediately even while hovered
    state.sortAscending = true
    #expect(state.filteredTorrents.map(\.id) == [id2, id3])
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id3, id2])

    // Non-volatile columns do not freeze
    state.sortOption = .name
    #expect(!state.isLiveSortOrderFrozen)
    state.sortOption = .addedDate
    #expect(!state.isLiveSortOrderFrozen)
  }

  // MARK: - 2. Non-Destructive Selection & Card Right-Click

  @Test(
    "Search typos preserve multi-selection and single visible torrent updates Inspector target"
  )
  func nonDestructiveSelectionAndCardContextMenu() async throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (state, _) = try Self.makeState(
      defaults: defaults,
      torrents: [
        Self.makeTorrentJSON(id: 10, name: "Linux ISO"),
        Self.makeTorrentJSON(id: 20, name: "Ubuntu Server"),
        Self.makeTorrentJSON(id: 30, name: "Debian Live"),
      ]
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    let id10 = TorrentID.fallback(transmissionID: 10)
    let id20 = TorrentID.fallback(transmissionID: 20)
    let id30 = TorrentID.fallback(transmissionID: 30)
    state.selectedTorrentIDs = [id10, id20]
    #expect(state.selectedTorrentID == nil)

    // Search typo hides everything without wiping selectedTorrentIDs
    state.searchQuery = "zzz"
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.selectedTorrents.isEmpty)
    #expect(state.selectedTorrentID == nil)
    #expect(state.selectedTorrent == nil)

    // Narrowing to single visible item resolves selectedTorrentID and selectedTorrent
    state.searchQuery = "Linux"
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.selectedTorrents.map(\.id) == [id10])
    #expect(state.selectedTorrentID == id10)
    #expect(state.selectedTorrent?.id == id10)

    // Clearing search restores full multi-selection
    state.searchQuery = ""
    #expect(state.selectedTorrents.map(\.id).sorted() == [id10, id20])

    // Right-clicking unselected card selects it and sets contextMenuHighlightedTorrentID
    state.prepareCardContextMenu(for: id30)
    #expect(state.selectedTorrentIDs == [id30])
    #expect(state.contextMenuHighlightedTorrentID == id30)
    state.endCardContextMenu()
    #expect(state.contextMenuHighlightedTorrentID == nil)

    // Right-clicking already-selected card preserves multi-selection
    state.selectedTorrentIDs = [id10, id20]
    state.prepareCardContextMenu(for: id20)
    #expect(state.selectedTorrentIDs == [id10, id20])
    #expect(state.contextMenuHighlightedTorrentID == id20)
    state.endCardContextMenu()
  }

  // MARK: - 3. Keyboard Flow

  @Test("Keyboard helpers handle search focus, Esc dismiss, and Return Inspector toggle")
  func keyboardFocusDismissAndInspectorToggle() async throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (state, _) = try Self.makeState(
      defaults: defaults,
      torrents: [Self.makeTorrentJSON(id: 10, name: "Linux ISO")]
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)

    let initialReq = state.searchFocusRequestID
    state.requestSearchFieldFocus()
    #expect(state.searchFocusRequestID == initialReq + 1)

    state.isAddTorrentSheetPresented = true
    state.requestSearchFieldFocus()
    #expect(state.searchFocusRequestID == initialReq + 1)
    #expect(!state.toggleInspectorForSelection())
    state.isAddTorrentSheetPresented = false

    // Esc inside search clears query without clearing torrent selection
    let id10 = TorrentID.fallback(transmissionID: 10)
    state.selectedTorrentIDs = [id10]
    state.searchQuery = "Linux"
    state.isSearchFieldFocused = true
    #expect(state.dismissSearchField())
    #expect(state.searchQuery.isEmpty)
    #expect(!state.isSearchFieldFocused)
    #expect(state.selectedTorrentIDs == [id10])
    #expect(!state.dismissSearchField())

    // Return toggles Inspector when visible selection exists
    #expect(!state.isInspectorPresented)
    #expect(state.toggleInspectorForSelection())
    #expect(state.isInspectorPresented)
    #expect(state.toggleInspectorForSelection())
    #expect(!state.isInspectorPresented)

    // Hidden selection does not toggle Inspector
    state.searchQuery = "zzz"
    #expect(!state.toggleInspectorForSelection())
  }

  // MARK: - 4. Settings Dirty-State & Non-Disconnecting Path Persistence

  @Test(
    "ServerProfileDraftPolicy detects diffs and updateProfilePaths persists without disconnecting")
  func settingsDirtyPolicyAndImmediatePathPersistence() async throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (state, _) = try Self.makeState(defaults: defaults, torrents: [])
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.connectionState.isConnected)

    let saved = state.selectedProfile
    var draft = saved
    #expect(!ServerProfileDraftPolicy.hasUnsavedChanges(draft: draft, saved: saved))
    #expect(!ServerProfileDraftPolicy.hasConnectionFieldChanges(draft: draft, saved: saved))

    draft.host = "10.0.0.5"
    #expect(ServerProfileDraftPolicy.hasUnsavedChanges(draft: draft, saved: saved))
    #expect(ServerProfileDraftPolicy.hasConnectionFieldChanges(draft: draft, saved: saved))

    let mapping = RemotePathMapping(remotePrefix: "/data", localMountPrefix: "/Volumes/data")
    state.updateProfilePaths(
      id: saved.id,
      downloadDirPresets: ["/downloads/movies"],
      remotePathMappings: [mapping]
    )
    #expect(state.connectionState.isConnected)
    #expect(state.selectedProfile.downloadDirPresets == ["/downloads/movies"])
    #expect(state.selectedProfile.remotePathMappings == [mapping])

    let reloaded = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    #expect(reloaded.selectedProfile.downloadDirPresets == ["/downloads/movies"])
    #expect(reloaded.selectedProfile.remotePathMappings == [mapping])
  }

  // MARK: - 5. Inspector Speed-Limit Auto-Apply Policy

  @Test("InspectorSpeedLimitPolicy validates >= 1 KB/s and suppresses redundant or 0 KB/s RPCs")
  func inspectorSpeedLimitPolicy() {
    #expect(InspectorSpeedLimitPolicy.parsePositiveKBps("500") == 500)
    #expect(InspectorSpeedLimitPolicy.parsePositiveKBps(" 42 ") == 42)
    #expect(InspectorSpeedLimitPolicy.parsePositiveKBps("0") == nil)
    #expect(InspectorSpeedLimitPolicy.parsePositiveKBps("-5") == nil)
    #expect(InspectorSpeedLimitPolicy.parsePositiveKBps("abc") == nil)

    #expect(InspectorSpeedLimitPolicy.autoApplyValueOnToggleOn(draftText: "250") == 250)
    #expect(InspectorSpeedLimitPolicy.autoApplyValueOnToggleOn(draftText: "0") == nil)

    #expect(
      InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
        isLimited: true,
        draftText: "250",
        appliedLimited: true,
        appliedLimit: 250
      ) == nil
    )
    #expect(
      InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
        isLimited: true,
        draftText: "300",
        appliedLimited: true,
        appliedLimit: 250
      ) == 300
    )
    #expect(
      InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
        isLimited: true,
        draftText: "300",
        appliedLimited: false,
        appliedLimit: 300
      ) == 300
    )
    #expect(
      InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
        isLimited: false,
        draftText: "300",
        appliedLimited: false,
        appliedLimit: 300
      ) == nil
    )
  }

  // MARK: - 6. File Tree Filtering & Flattened Virtualization

  @Test("File tree filtering and flattened row virtualization work for AddTorrent and Inspector")
  func fileTreeFilteringAndFlattening() {
    let parsedFiles = [
      TorrentParsedFile(index: 0, pathComponents: ["Season 1", "Ep01.mkv"], length: 1_000),
      TorrentParsedFile(index: 1, pathComponents: ["Season 1", "Subs", "Ep01.srt"], length: 50),
      TorrentParsedFile(index: 2, pathComponents: ["Extras", "Trailer.mkv"], length: 300),
    ]
    let addTree = TorrentFileTreeBuilder.buildTree(from: parsedFiles)
    #expect(
      TorrentFileTreeBuilder.flattenedVisibleRows(from: addTree, expandedDirectoryIDs: []).count
        == 2
    )
    #expect(
      TorrentFileTreeBuilder.flattenedVisibleRows(
        from: addTree,
        expandedDirectoryIDs: TorrentFileTreeBuilder.allDirectoryIDs(in: addTree)
      ).count == 6
    )

    let filteredAdd = TorrentFileTreeBuilder.filterTree(addTree, query: "srt")
    #expect(filteredAdd.count == 1)
    #expect(filteredAdd[0].sizeBytes == 50)
    #expect(TorrentFileTreeBuilder.fileIndices(in: filteredAdd) == [1])
    #expect(TorrentFileTreeBuilder.filterTree(addTree, query: "nonexistent").isEmpty)

    let inspectorEntries = [
      TorrentFileEntry(
        id: 0, name: "Season 1/Ep01.mkv", length: 1_000, bytesCompleted: 1_000,
        wanted: true, priority: 0
      ),
      TorrentFileEntry(
        id: 1, name: "Season 1/Subs/Ep01.srt", length: 50, bytesCompleted: 0,
        wanted: false, priority: -1
      ),
      TorrentFileEntry(
        id: 2, name: "Extras/Trailer.mkv", length: 300, bytesCompleted: 300,
        wanted: true, priority: 1
      ),
    ]
    let inspectorTree = InspectorFileTreeBuilder.buildTree(from: inspectorEntries)
    #expect(InspectorFileTreeBuilder.topLevelDirectoryIDs(in: inspectorTree).count == 2)
    #expect(InspectorFileTreeBuilder.allDirectoryIDs(in: inspectorTree).count == 3)

    let filteredInspector = InspectorFileTreeBuilder.filterTree(inspectorTree, query: "Extras")
    #expect(filteredInspector.count == 1)
    #expect(filteredInspector[0].totalBytes == 300)
    #expect(InspectorFileTreeBuilder.fileIndices(in: filteredInspector) == [2])
  }

  // MARK: - 7. Clickable Tracker / Label Pill Toggles

  @Test("Tracker and label pill toggles filter case-insensitively and toggle off on second tap")
  func trackerAndLabelPillToggles() throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (state, _) = try Self.makeState(defaults: defaults, torrents: [])

    state.toggleTrackerFilter("Alpha.Tracker.Example")
    #expect(state.sidebarFilter == .tracker("alpha.tracker.example"))
    state.toggleTrackerFilter("ALPHA.TRACKER.EXAMPLE")
    #expect(state.sidebarFilter == .status(.all))

    state.toggleLabelFilter("  Movies ")
    #expect(state.sidebarFilter == .label("Movies"))
    state.toggleLabelFilter("movies")
    #expect(state.sidebarFilter == .status(.all))
  }

  // MARK: - 8. Layout Persistence

  @Test("Inspector visibility, active tab, and sidebar disclosure states persist across launches")
  func layoutPersistenceRoundTrip() throws {
    let (defaults, suite) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (state, _) = try Self.makeState(defaults: defaults, torrents: [])
    #expect(!state.isInspectorPresented)
    #expect(state.selectedInspectorTab == .overview)
    #expect(state.isSidebarTrackersExpanded)
    #expect(state.isSidebarLabelsExpanded)

    state.isInspectorPresented = true
    state.selectedInspectorTab = .files
    state.isSidebarTrackersExpanded = false
    state.isSidebarLabelsExpanded = false

    let reloaded = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore()
    )
    #expect(reloaded.isInspectorPresented)
    #expect(reloaded.selectedInspectorTab == .files)
    #expect(!reloaded.isSidebarTrackersExpanded)
    #expect(!reloaded.isSidebarLabelsExpanded)
  }

  // MARK: - 9. ServerProfileDraftPolicy Validation, Pending Paths & Credential Guards

  @Test("ServerProfileDraftPolicy validates host, port, and RPC URL strictly")
  func serverProfileDraftValidation() {
    let validIPv4 = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "9091") == nil)

    let validHostname = ServerProfile(name: "NAS", host: "nas.example.com", port: 443)
    #expect(ServerProfileDraftPolicy.validate(validHostname, portText: "443") == nil)

    let validIPv6 = ServerProfile(name: "IPv6", host: "::1", port: 9091)
    #expect(ServerProfileDraftPolicy.validate(validIPv6, portText: "9091") == nil)

    let bracketedIPv6 = ServerProfile(name: "IPv6", host: "[fe80::1]", port: 65535)
    #expect(ServerProfileDraftPolicy.validate(bracketedIPv6, portText: "65535") == nil)

    var emptyHost = validIPv4
    emptyHost.host = "   "
    #expect(ServerProfileDraftPolicy.validate(emptyHost, portText: "9091") == .emptyHost)

    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "0") == .invalidPort)
    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "-1") == .invalidPort)
    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "65536") == .invalidPort)
    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "99999") == .invalidPort)
    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "abc") == .invalidPort)
    #expect(ServerProfileDraftPolicy.validate(validIPv4, portText: "") == .invalidPort)

    var badPortModel = validIPv4
    badPortModel.port = 0
    #expect(ServerProfileDraftPolicy.validate(badPortModel) == .invalidPort)

    var badURL = validIPv4
    badURL.host = "bad host"
    #expect(ServerProfileDraftPolicy.validate(badURL, portText: "9091") == .invalidRPCURL)
  }

  @Test("ServerProfileDraftPolicy commits valid pending paths and rejects incomplete mappings")
  func serverProfileDraftPendingPaths() {
    let base = ServerProfile(
      name: "NAS",
      host: "nas.local",
      port: 9091,
      downloadDirPresets: ["/volume1/Existing"]
    )

    let validResult = ServerProfileDraftPolicy.applyPendingPathInputs(
      to: base,
      pendingPresetPath: "  /volume1/Movies  ",
      pendingRemotePrefix: "/volume1/Media/",
      pendingLocalMountPrefix: "/Volumes/Media/"
    )
    guard case .committed(let updated, let didPreset, let didMapping) = validResult else {
      Issue.record("Expected committed pending path result")
      return
    }
    #expect(didPreset)
    #expect(didMapping)
    #expect(updated.downloadDirPresets == ["/volume1/Existing", "/volume1/Movies"])
    #expect(updated.remotePathMappings.count == 1)
    #expect(updated.remotePathMappings.first?.remotePrefix == "/volume1/Media")
    #expect(updated.remotePathMappings.first?.localMountPrefix == "/Volumes/Media")

    // Deduplicates existing preset and updates existing mapping for same remote prefix
    let updateResult = ServerProfileDraftPolicy.applyPendingPathInputs(
      to: updated,
      pendingPresetPath: "/volume1/Movies",
      pendingRemotePrefix: "/volume1/Media",
      pendingLocalMountPrefix: "/Volumes/NASMedia"
    )
    guard case .committed(let updated2, _, _) = updateResult else {
      Issue.record("Expected committed update result")
      return
    }
    #expect(updated2.downloadDirPresets == ["/volume1/Existing", "/volume1/Movies"])
    #expect(updated2.remotePathMappings.count == 1)
    #expect(updated2.remotePathMappings.first?.localMountPrefix == "/Volumes/NASMedia")

    #expect(
      ServerProfileDraftPolicy.applyPendingPathInputs(
        to: base,
        pendingPresetPath: "",
        pendingRemotePrefix: "/volume1/Media",
        pendingLocalMountPrefix: ""
      ) == .incompleteMapping
    )

    #expect(
      ServerProfileDraftPolicy.applyPendingPathInputs(
        to: base,
        pendingPresetPath: "",
        pendingRemotePrefix: "relative/path",
        pendingLocalMountPrefix: "/Volumes/Media"
      ) == .invalidMappingPath
    )

    #expect(
      ServerProfileDraftPolicy.applyPendingPathInputs(
        to: base,
        pendingPresetPath: "",
        pendingRemotePrefix: "/volume1/../etc",
        pendingLocalMountPrefix: "/Volumes/Media"
      ) == .invalidMappingPath
    )
  }

  @Test("ServerProfileDraftPolicy syncExternalPaths preserves external paths and draft edits")
  func serverProfileDraftSyncExternalPaths() {
    let mapping = RemotePathMapping(remotePrefix: "/data", localMountPrefix: "/Volumes/Data")
    let saved = ServerProfile(
      name: "NAS",
      host: "nas.local",
      port: 9091,
      downloadDirPresets: ["/data/downloads", "/data/added-from-sheet"],
      remotePathMappings: [mapping]
    )
    var draft = ServerProfile(
      id: saved.id,
      name: "NAS Edited",
      host: "10.0.0.10",
      port: 9443,
      downloadDirPresets: ["/data/downloads"],
      remotePathMappings: []
    )

    draft = ServerProfileDraftPolicy.syncExternalPaths(into: draft, from: saved)
    #expect(draft.name == "NAS Edited")
    #expect(draft.host == "10.0.0.10")
    #expect(draft.port == 9443)
    #expect(draft.downloadDirPresets == ["/data/downloads", "/data/added-from-sheet"])
    #expect(draft.remotePathMappings == [mapping])
  }

  @Test("ServerProfileDraftPolicy detects host change, HTTP downgrade, and cleared username")
  func serverProfileDraftCredentialConfirmation() {
    let savedRemote = ServerProfile(
      name: "Seedbox",
      host: "old.example.com",
      port: 443,
      useHTTPS: true,
      username: "pt",
      password: "secret"
    )

    var hostChanged = savedRemote
    hostChanged.host = "new.example.com"
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: hostChanged,
        saved: savedRemote
      ) == .hostChanged(oldHost: "old.example.com", newHost: "new.example.com")
    )

    hostChanged.password = "brand-new-secret"
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: hostChanged,
        saved: savedRemote
      ) == nil
    )

    var downgradedRemote = savedRemote
    downgradedRemote.useHTTPS = false
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: downgradedRemote,
        saved: savedRemote
      ) == .downgradedToPlaintextHTTP(host: "old.example.com")
    )

    let savedLocal = ServerProfile(
      name: "Local",
      host: "127.0.0.1",
      port: 9091,
      useHTTPS: true,
      username: "pt",
      password: "secret"
    )
    var downgradedLocal = savedLocal
    downgradedLocal.useHTTPS = false
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: downgradedLocal,
        saved: savedLocal
      ) == nil
    )

    var clearedUser = savedRemote
    clearedUser.username = ""
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: clearedUser,
        saved: savedRemote
      ) == .usernameClearedWithPassword
    )
  }

  @Test("ServerProfileDraftPolicy dirty state tracks port text, pending paths, and Keychain retry")
  func serverProfileDraftExtendedDirtyState() {
    let saved = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    #expect(
      !ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        portText: "9091",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: false,
        didRequestClearStoredPassword: false
      )
    )

    #expect(
      ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        portText: "99999",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: false,
        didRequestClearStoredPassword: false
      )
    )

    #expect(
      ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        portText: "9091",
        pendingPresetPath: "/Volumes/PT/New",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: false,
        didRequestClearStoredPassword: false
      )
    )

    #expect(
      ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        portText: "9091",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: true,
        didRequestClearStoredPassword: false
      )
    )

    #expect(
      ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: saved,
        saved: saved,
        portText: "9091",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: false,
        didRequestClearStoredPassword: false,
        hasPendingRestoredPasswordConfirmation: true
      )
    )
  }

  @Test("ServerProfilePasswordDraftState tracks explicit same-value reentry safely")
  func serverProfilePasswordDraftStateHelpers() {
    var passwordDraft = ServerProfilePasswordDraftState()
    passwordDraft.load(password: "pw")

    #expect(!passwordDraft.hasPasswordEdit(draftPassword: "pw"))
    #expect(
      !passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: "pw",
        hasPendingRestoredPasswordReentry: true
      )
    )

    // Non-pending same-value edit does not latch confirmation or block external updates.
    passwordDraft.recordEdit(newValue: "pw", hasPendingRestoredPasswordReentry: false)
    #expect(!passwordDraft.didConfirmPendingReentryEdit)
    #expect(!passwordDraft.hasPasswordEdit(draftPassword: "pw"))

    let draft = ServerProfile(name: "NAS", host: "nas.example", port: 9091, password: "pw")
    var saved = draft
    saved.password = "concurrent-pw"
    #expect(
      ServerProfileDraftPolicy.syncExternalPaths(
        into: draft,
        from: saved,
        originalPassword: passwordDraft.originalPassword,
        clearRequested: passwordDraft.didRequestClearStoredPassword,
        passwordEdited: passwordDraft.hasPasswordEdit(draftPassword: draft.password)
      ).password == "concurrent-pw"
    )

    // Pending same-value edit confirms reentry and preserves the draft password.
    passwordDraft.recordEdit(newValue: "pw", hasPendingRestoredPasswordReentry: true)
    #expect(passwordDraft.didConfirmPendingReentryEdit)
    #expect(passwordDraft.hasPasswordEdit(draftPassword: "pw"))
    #expect(
      passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: "pw",
        hasPendingRestoredPasswordReentry: true
      )
    )
    #expect(
      !passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: "pw",
        hasPendingRestoredPasswordReentry: false
      )
    )
    #expect(
      ServerProfileDraftPolicy.syncExternalPaths(
        into: draft,
        from: saved,
        originalPassword: passwordDraft.originalPassword,
        clearRequested: passwordDraft.didRequestClearStoredPassword,
        passwordEdited: passwordDraft.hasPasswordEdit(draftPassword: draft.password)
      ).password == "pw"
    )

    // Pending reentry transition resets the edit latch in both directions.
    passwordDraft.handlePendingReentryChange()
    #expect(!passwordDraft.didConfirmPendingReentryEdit)

    // Failed or skipped saves keep the latch until .saved.
    passwordDraft.recordEdit(newValue: "pw", hasPendingRestoredPasswordReentry: true)
    passwordDraft.recordSaveResult(.failed("denied"), installedPassword: nil)
    #expect(passwordDraft.didConfirmPendingReentryEdit)
    passwordDraft.recordSaveResult(.skippedUnchangedDueToLoadFailure, installedPassword: nil)
    #expect(passwordDraft.didConfirmPendingReentryEdit)
    passwordDraft.recordSaveResult(.saved, installedPassword: "pw")
    #expect(!passwordDraft.didConfirmPendingReentryEdit)

    // Empty password never counts as reentry confirmation or empty-to-empty edit.
    passwordDraft.load(password: "")
    passwordDraft.didRequestClearStoredPassword = true
    passwordDraft.recordEdit(newValue: "", hasPendingRestoredPasswordReentry: true)
    #expect(passwordDraft.didRequestClearStoredPassword)
    #expect(!passwordDraft.hasPasswordEdit(draftPassword: ""))
    #expect(
      !passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: "",
        hasPendingRestoredPasswordReentry: true
      )
    )

    // Typing a non-empty password clears a prior clear-stored-password request.
    passwordDraft.recordEdit(newValue: "new-pw", hasPendingRestoredPasswordReentry: true)
    #expect(!passwordDraft.didRequestClearStoredPassword)
    #expect(passwordDraft.hasPasswordEdit(draftPassword: "new-pw"))
    #expect(
      passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: "new-pw",
        hasPendingRestoredPasswordReentry: true
      )
    )

    // Recovery refresh updates originalPassword and clears any prior edit latch.
    passwordDraft.applyRecoveredPassword("recovered-pw")
    #expect(passwordDraft.originalPassword == "recovered-pw")
    #expect(!passwordDraft.didConfirmPendingReentryEdit)
  }
}
