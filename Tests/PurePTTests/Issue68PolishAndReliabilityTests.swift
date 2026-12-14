import AppKit
import Foundation
import PurePTCore
import SwiftUI
import Testing

@testable import PurePT

private actor Issue68UpdateGate {
  private var invocationCount = 0
  private var arrivalContinuations: [CheckedContinuation<Void, Never>] = []
  private var releaseContinuations: [CheckedContinuation<UpdateCheckResult, Error>] = []

  var calls: Int { invocationCount }

  func waitForCall() async {
    if invocationCount > 0 { return }
    await withCheckedContinuation { continuation in
      arrivalContinuations.append(continuation)
    }
  }

  func awaitResult() async throws -> UpdateCheckResult {
    invocationCount += 1
    let arrivals = arrivalContinuations
    arrivalContinuations.removeAll()
    for continuation in arrivals {
      continuation.resume()
    }
    return try await withCheckedThrowingContinuation { continuation in
      releaseContinuations.append(continuation)
    }
  }

  func resolve(with result: Result<UpdateCheckResult, Error>) {
    guard !releaseContinuations.isEmpty else { return }
    let continuation = releaseContinuations.removeFirst()
    switch result {
    case .success(let value):
      continuation.resume(returning: value)
    case .failure(let error):
      continuation.resume(throwing: error)
    }
  }
}

private struct Issue68MockUpdateChecker: UpdateChecking {
  let handler: @Sendable () async throws -> UpdateCheckResult

  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult {
    try await handler()
  }
}

private struct Issue68NoopTransport: RPCTransport {
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    throw URLError(.cannotConnectToHost)
  }
}

@Suite("Issue #68 Polish & Reliability Tests")
struct Issue68PolishAndReliabilityTests {
  private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "issue68")
  }

  private func makeTorrent(
    id: Int,
    name: String = "Release",
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 1_000_000_000,
    sizeWhenDone: Int64? = nil,
    leftUntilDone: Int64 = 0,
    downloadedEver: Int64 = 0,
    doneDate: TimeInterval = 0,
    error: Int = 0,
    errorString: String = "",
    trackerStats: [TrackerStat] = [],
    fileStats: [TorrentFileStat] = [],
    pieceCount: Int = 0,
    pieceSize: Int64 = 0,
    pieces: String? = nil
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000_000,
      downloadedEver: downloadedEver,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/Volumes/PT",
      addedDate: 1_733_000_000,
      trackerStats: trackerStats,
      fileStats: fileStats,
      sizeWhenDone: sizeWhenDone,
      pieces: pieces,
      pieceCount: pieceCount,
      pieceSize: pieceSize,
      doneDate: doneDate
    )
  }

  // MARK: - 1. Keyboard, Mouse & Boundary Scroll

  @Test("KeyboardEventPolicy ignores Caps Lock / Fn for Cmd+A and Esc and gates Space by responder")
  @MainActor
  func keyboardEventPolicyCapsLockAndSpaceGating() {
    #expect(
      KeyboardEventPolicy.isSelectAll(
        charactersIgnoringModifiers: "A",
        modifierFlags: [.command, .capsLock, .function]
      )
    )
    #expect(
      !KeyboardEventPolicy.isSelectAll(
        charactersIgnoringModifiers: "a",
        modifierFlags: [.command, .shift]
      )
    )
    #expect(
      KeyboardEventPolicy.isEscapeKey(
        keyCode: 53,
        modifierFlags: [.capsLock, .function]
      )
    )
    #expect(
      !KeyboardEventPolicy.isEscapeKey(
        keyCode: 53,
        modifierFlags: [.command]
      )
    )
    #expect(
      KeyboardEventPolicy.isSpaceKey(
        keyCode: 49,
        modifierFlags: [.capsLock, .function]
      )
    )

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    let hostingView = NSHostingView(rootView: EmptyView())
    let tableView = NSTableView()

    #expect(!KeyboardEventPolicy.shouldIgnoreSpace(for: nil))
    #expect(!KeyboardEventPolicy.shouldIgnoreSpace(for: window))
    #expect(!KeyboardEventPolicy.shouldIgnoreSpace(for: hostingView))
    #expect(!KeyboardEventPolicy.shouldIgnoreSpace(for: tableView))

    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSTextView()))
    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSTextField()))
    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSButton()))
    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSSegmentedControl()))
    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSPopUpButton()))
    #expect(KeyboardEventPolicy.shouldIgnoreSpace(for: NSSlider()))
  }

  @Test("CardClickTracker and CardClickResolver preserve fast Cmd/Shift modifiers")
  @MainActor
  func cardClickTrackerAndResolver() {
    #expect(
      CardClickResolver.resolve(clickCount: 1, isCommandPressed: false, isShiftPressed: false)
        == .updateSelection(isCommandPressed: false, isShiftPressed: false)
    )
    #expect(
      CardClickResolver.resolve(clickCount: 2, isCommandPressed: false, isShiftPressed: false)
        == .openInspector
    )
    #expect(
      CardClickResolver.resolve(clickCount: 2, isCommandPressed: true, isShiftPressed: false)
        == .updateSelection(isCommandPressed: true, isShiftPressed: false)
    )
    #expect(
      CardClickResolver.resolve(clickCount: 2, isCommandPressed: false, isShiftPressed: true)
        == .updateSelection(isCommandPressed: false, isShiftPressed: true)
    )

    let id42 = TorrentID("t42")
    let tracker = CardClickTracker()
    tracker.record(
      CardClickSnapshot(
        torrentID: id42,
        clickCount: 1,
        modifierFlags: [.command, .shift],
        timestamp: 10.0
      )
    )
    #expect(tracker.consume(for: TorrentID("t99")) == nil)
    #expect(tracker.consume(for: id42) == nil)

    tracker.record(
      CardClickSnapshot(
        torrentID: id42,
        clickCount: 2,
        modifierFlags: [.command],
        timestamp: 12.0
      )
    )
    let consumed = tracker.consume(for: id42)
    #expect(consumed?.clickCount == 2)
    #expect(consumed?.modifierFlags.contains(.command) == true)
    #expect(tracker.consume(for: id42) == nil)
  }

  @Test("AppState.moveSelection emits new keyboardScrollRequest tokens at list boundaries")
  @MainActor
  func moveSelectionBoundaryScrollTokens() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater()
    )
    state.sortOption = .name
    state.sortAscending = true
    state.torrents = [
      makeTorrent(id: 1, name: "Alpha"),
      makeTorrent(id: 2, name: "Beta"),
    ]

    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    state.selectSingleTorrent(id1)
    #expect(state.moveSelection(.up) == id1)
    let firstTopToken = state.keyboardScrollRequest?.token
    #expect(firstTopToken != nil)

    #expect(state.moveSelection(.up) == id1)
    let secondTopToken = state.keyboardScrollRequest?.token
    #expect(secondTopToken != nil)
    #expect(secondTopToken != firstTopToken)

    state.selectSingleTorrent(id2)
    #expect(state.moveSelection(.down) == id2)
    let firstBottomToken = state.keyboardScrollRequest?.token
    #expect(state.moveSelection(.down) == id2)
    let secondBottomToken = state.keyboardScrollRequest?.token
    #expect(firstBottomToken != nil)
    #expect(secondBottomToken != nil)
    #expect(secondBottomToken != firstBottomToken)
  }

  // MARK: - 2. Localization & Format Specifier Parity

  @Test(
    "System language resolution bypasses stale app-domain overrides and matches effectiveLocale")
  func systemLanguageResolutionAndEffectiveLocale() throws {
    let globalLanguages = L10n.systemPreferredLanguages(
      globalDomain: ["AppleLanguages": ["en-US", "zh-Hans-CN"]],
      localePreferredLanguages: ["zh-Hans-CN"]
    )
    #expect(globalLanguages == ["en-US", "zh-Hans-CN"])
    #expect(L10n.resolvePreferredLocale(from: ["fr-FR", "zh-Hans-CN", "en-US"]) == "zh-Hans")
    #expect(L10n.resolvePreferredLocale(from: globalLanguages) == "en")
    #expect(L10n.resolvePreferredLocale(from: ["de-DE"]) == "en")

    let catalog = try #require(L10n.cachedCatalog())
    let runtime = LocalizationRuntime()
    runtime.languageMode = .simplifiedChinese
    #expect(
      runtime.string(
        "PT Safe",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: ["en"]
      ) == "PT 合规保护"
    )
    runtime.languageMode = .system
    #expect(
      runtime.resolvedLocale(
        isLocalizedAppBundle: true,
        preferredLocalizations: globalLanguages
      ) == "en"
    )
    #expect(
      runtime.string(
        "PT Safe",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: globalLanguages
      ) == "PT Safe"
    )

    #expect(
      AppLanguageMode.system.effectiveLocale(systemLocale: "zh-Hans")
        == Locale(identifier: "zh-Hans"))
    #expect(AppLanguageMode.system.effectiveLocale(systemLocale: "en") == Locale(identifier: "en"))
    #expect(
      AppLanguageMode.english.effectiveLocale(systemLocale: "zh-Hans") == Locale(identifier: "en"))
    #expect(
      AppLanguageMode.simplifiedChinese.effectiveLocale(systemLocale: "en")
        == Locale(identifier: "zh-Hans")
    )
  }

  @Test("StringCatalog.formatSpecifiers detects unindexed swaps, missing slots, and conflicts")
  func formatSpecifierOrderingAndValidation() {
    #expect(StringCatalog.formatSpecifiers(in: "%lld %@") == ["%lld", "%@"])
    #expect(StringCatalog.formatSpecifiers(in: "%2$@ %1$lld") == ["%lld", "%@"])
    #expect(StringCatalog.formatSpecifiers(in: "%@ %lld") == ["%@", "%lld"])
    #expect(
      StringCatalog.formatSpecifiers(in: "%@ %lld")
        != StringCatalog.formatSpecifiers(in: "%lld %@")
    )
    #expect(StringCatalog.formatSpecifiers(in: "%2$@") == ["<missing:1>", "%@"])
    #expect(StringCatalog.formatSpecifiers(in: "%1$@ %1$lld") == ["%@|%lld"])
  }

  @Test("Newly localized strings, dates, LaunchAtLoginStatus, and MenuBar Offline badge work")
  @MainActor
  func localizedStringsAndDateFormatters() throws {
    let catalog = try #require(L10n.cachedCatalog())
    let requiredKeys = [
      "Files",
      "Loading file list...",
      "File Actions",
      "Startup & Setup",
      "Launch PurePT at Login",
      "Select",
      "Server Setup",
      "PT Safety & Save Folder",
      "Offline",
      "Turtle Mode enabled",
      "Turtle Mode disabled",
      "Turtle Mode enabled (↓ %@ · ↑ %@)",
      "Retrying automatically in %.1fs (exponential backoff)...",
    ]
    for key in requiredKeys {
      #expect(catalog.localizedString(forKey: key, locale: "en") != nil)
      #expect(catalog.localizedString(forKey: key, locale: "zh-Hans") != nil)
    }

    let now = Date(timeIntervalSince1970: 1_750_000_000)
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 300, now: now, locale: "en")
        == "5m ago"
    )
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 300, now: now, locale: "zh-Hans")
        == "5分钟前"
    )
    let enRel = Formatters.relativeDate(now.timeIntervalSince1970 - 3600, now: now, locale: "en")
    let zhRel = Formatters.relativeDate(
      now.timeIntervalSince1970 - 3600,
      now: now,
      locale: "zh-Hans"
    )
    #expect(enRel != zhRel)

    let enAbs = Formatters.absoluteDate(1_750_000_000, locale: "en")
    let zhAbs = Formatters.absoluteDate(1_750_000_000, locale: "zh-Hans")
    #expect(!enAbs.isEmpty && !zhAbs.isEmpty)
    #expect(enAbs != zhAbs)

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(
        LaunchAtLoginStatus.enabled.summary
          != "PurePT will launch automatically when you log in."
      )
      #expect(MenuBarStatusImageRenderer.offlineSize(for: "离线").width >= 62)
      let offlineImage = MenuBarStatusImageRenderer.renderImage(
        for: MenuBarRenderSpec(
          mode: .compactStacked,
          isConnected: false,
          uploadSpeed: 0,
          downloadSpeed: 0,
          isPTSafe: nil,
          isTurtleModeEnabled: false
        )
      )
      #expect(offlineImage.size.width >= 62)
    }
  }

  // MARK: - 3. 10k-File Tree & Path Sanitization

  @Test("Path sanitization splits embedded slashes and strips traversal without losing raw path")
  func pathSanitizationAndTraversalPreservation() {
    let parsedFiles = [
      TorrentParsedFile(index: 0, pathComponents: ["A/B", "1.mkv"], length: 100),
      TorrentParsedFile(index: 1, pathComponents: ["A", "B", "2.mkv"], length: 200),
      TorrentParsedFile(index: 2, pathComponents: ["..", ".", "C", "3.mkv"], length: 300),
    ]
    let parsedTree = TorrentFileTreeBuilder.buildTree(from: parsedFiles)
    let dirNames = parsedTree.map(\.name)
    #expect(dirNames == ["A", "C"])
    let aNode = parsedTree.first { $0.name == "A" }
    let bNode = aNode?.children.first { $0.name == "B" }
    #expect(bNode?.id == "dir:A/B")
    #expect(bNode?.children.map(\.name) == ["1.mkv", "2.mkv"])

    let inspectorEntries = [
      TorrentFileEntry(
        id: 0,
        name: "../outside.mkv",
        length: 500,
        bytesCompleted: 500,
        wanted: true,
        priority: 0
      ),
      TorrentFileEntry(
        id: 1,
        name: "Season1/./ep01.mkv",
        length: 600,
        bytesCompleted: 0,
        wanted: true,
        priority: 0
      ),
    ]
    let inspectorTree = InspectorFileTreeBuilder.buildTree(from: inspectorEntries)
    #expect(!inspectorTree.contains { $0.name == ".." || $0.id == "dir:.." })
    let outsideNode = inspectorTree.first { $0.fileIndex == 0 }
    #expect(outsideNode?.name == "outside.mkv")
    #expect(outsideNode?.relativePath == "../outside.mkv")
    #expect(
      LocalFilePathResolver.resolveRelativePath(
        outsideNode?.relativePath ?? "",
        within: URL(fileURLWithPath: "/Volumes/PT")
      ) == nil
    )
  }

  @Test("selectionSummary computes 10,000-file selection metrics in single pass")
  func tenThousandFileTreeSelectionSummary() {
    let files = (0..<10_000).map { index in
      TorrentParsedFile(
        index: index,
        pathComponents: ["Folder_\(index / 100)", "Sub_\((index / 10) % 10)", "file_\(index).bin"],
        length: Int64(index + 1) * 1024
      )
    }
    let tree = TorrentFileTreeBuilder.buildTree(from: files)
    let sizesByIndex = Dictionary(uniqueKeysWithValues: files.map { ($0.index, $0.length) })
    let selected = Set(files.map(\.index).filter { $0.isMultiple(of: 2) })

    let summary = TorrentFileTreeBuilder.selectionSummary(
      for: tree,
      selectedIndices: selected,
      fileSizesByIndex: sizesByIndex
    )

    let expectedTotal = TorrentFileTreeBuilder.selectedSizeBytes(
      for: files,
      selectedIndices: selected
    )
    #expect(summary.totalSelectedBytes == expectedTotal)
    #expect(summary.metricsByNodeID.count > 10_000)

    for folder in tree.prefix(5) {
      let metrics = summary.metricsByNodeID[folder.id]
      #expect(metrics?.state == folder.selectionState(in: selected))
      #expect(metrics?.selectedFileCount == folder.selectedFileCount(in: selected))
      #expect(
        metrics?.selectedBytes
          == folder.selectedSizeBytes(in: selected, fileSizesByIndex: sizesByIndex)
      )
    }
  }

  // MARK: - 4. Models, Formatters, Ring Buffer, PieceMap, Observers & Updates

  @Test("All-files-unwanted torrent (sizeWhenDone == 0) is not completed, notified, or H&R locked")
  func allFilesUnwantedTorrentHandling() {
    let tenGB: Int64 = 10_000_000_000
    let unwanted = makeTorrent(
      id: 77,
      name: "SkippedTorrent",
      status: .stopped,
      percentDone: 1.0,
      totalSize: tenGB,
      sizeWhenDone: 0,
      leftUntilDone: 0,
      downloadedEver: 0,
      doneDate: 1_733_100_000,
      fileStats: [TorrentFileStat(bytesCompleted: 0, wanted: false, priority: 0)]
    )

    #expect(unwanted.hasAllFilesUnwanted)
    #expect(unwanted.effectiveTotalBytes == 0)
    #expect(unwanted.completedBytes == 0)
    #expect(!unwanted.isCompleted)
    #expect(unwanted.displayedProgress == 0)

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: false
    )
    let evaluation = policy.evaluate(for: unwanted)
    #expect(!evaluation.isProtected)

    let analytics = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: [unwanted])
    #expect(analytics.totalSeedingFootprintBytes == 0)

    var tracker = NotificationEventTracker()
    let initial = makeTorrent(
      id: 77,
      name: "SkippedTorrent",
      status: .download,
      percentDone: 0.2,
      totalSize: tenGB,
      sizeWhenDone: tenGB,
      leftUntilDone: tenGB - 100
    )
    let notificationSettings = NotificationSettings(
      isEnabled: true,
      notifyOnDownloadCompleted: true
    )
    _ = tracker.processTorrentSnapshot(
      [initial],
      profileName: "PT",
      settings: notificationSettings
    )
    let payloads = tracker.processTorrentDelta(
      updated: [unwanted],
      removedIDs: [],
      profileName: "PT",
      settings: notificationSettings
    )
    #expect(payloads.isEmpty)
  }

  @Test("Negative RPC integers clamp while sentinel fields are preserved")
  func negativeRPCIntegerClampingAndSentinels() throws {
    let json = Data(
      """
      {
        "id": 9,
        "name": "NegativeFields",
        "status": 4,
        "percentDone": -0.5,
        "totalSize": -100,
        "leftUntilDone": -50,
        "rateDownload": -12,
        "rateUpload": -34,
        "uploadRatio": -2,
        "uploadedEver": -99,
        "downloadedEver": -88,
        "eta": -1,
        "error": 0,
        "sizeWhenDone": -40,
        "recheckProgress": 2.5,
        "peersConnected": -3,
        "peersSendingToUs": -1,
        "peersGettingFromUs": -2,
        "pieceCount": -5,
        "pieceSize": -4096,
        "secondsSeeding": -10,
        "secondsDownloading": -20,
        "doneDate": -100,
        "activityDate": -200,
        "seedIdleLimit": -5,
        "downloadLimit": -10,
        "uploadLimit": -20,
        "queuePosition": -3,
        "addedDate": -500,
        "files": [{"name": "a.mkv", "length": -100, "bytesCompleted": -50}],
        "fileStats": [{"bytesCompleted": -10, "wanted": true, "priority": 0}],
        "peers": [{
          "address": "2001:db8::1",
          "port": -51413,
          "clientName": "qBittorrent",
          "progress": -0.2,
          "rateToClient": -100,
          "rateToPeer": -200,
          "isUTP": true
        }]
      }
      """.utf8
    )

    let decoded = try JSONDecoder().decode(Torrent.self, from: json)
    #expect(decoded.percentDone == 0)
    #expect(decoded.totalSize == 0)
    #expect(decoded.leftUntilDone == 0)
    #expect(decoded.rateDownload == 0)
    #expect(decoded.rateUpload == 0)
    #expect(decoded.uploadedEver == 0)
    #expect(decoded.downloadedEver == 0)
    #expect(decoded.sizeWhenDone == 0)
    #expect(decoded.recheckProgress == 1)
    #expect(decoded.peersConnected == 0)
    #expect(decoded.pieceCount == 0)
    #expect(decoded.pieceSize == 0)
    #expect(decoded.secondsSeeding == 0)
    #expect(decoded.secondsDownloading == 0)
    #expect(decoded.doneDate == 0)
    #expect(decoded.activityDate == 0)
    #expect(decoded.seedIdleLimit == 0)
    #expect(decoded.downloadLimit == 0)
    #expect(decoded.uploadLimit == 0)
    #expect(decoded.queuePosition == 0)
    #expect(decoded.addedDate == 0)
    // Sentinel fields preserved
    #expect(decoded.eta == -1)
    #expect(decoded.uploadRatio == -2)
    // File & peer clamping
    #expect(decoded.files[0].length == 0)
    #expect(decoded.files[0].bytesCompleted == 0)
    #expect(decoded.fileStats[0].bytesCompleted == 0)
    #expect(decoded.peers[0].port == 0)
    #expect(decoded.peers[0].progress == 0)
    #expect(decoded.peers[0].rateToClient == 0)
    #expect(decoded.peers[0].rateToPeer == 0)
  }

  @Test("Multi-tracker errors, Local Error fallback isolation, tracker sort, peer IDs, and details")
  func trackerErrorsSortPeersAndDetails() {
    let failingTracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.com/announce?passkey=secret123",
      host: "tracker.example.com",
      tier: 0,
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "Unregistered torrent passkey=secret123",
      hasAnnounced: true
    )
    let multiTrackerFail = makeTorrent(
      id: 1,
      error: 0,
      errorString: "",
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://ok.example.com/announce",
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          hasAnnounced: true
        ),
        failingTracker,
      ]
    )
    #expect(multiTrackerFail.hasTrackerAnnounceError)
    #expect(multiTrackerFail.hasError)
    let banner = multiTrackerFail.displayErrorMessage
    #expect(banner != nil)
    #expect(banner?.contains("secret123") == false)

    // Local error (error == 3) must NOT substitute tracker's lastAnnounceResult.
    let localError = makeTorrent(
      id: 2,
      error: 3,
      errorString: "",
      trackerStats: [failingTracker]
    )
    #expect(localError.displayErrorMessage == "Local Error (code 3)")

    // Descending .tracker sort keeps empty-tracker rows at the bottom.
    let emptyTrackerTorrent = makeTorrent(id: 3, name: "NoTracker", trackerStats: [])
    let alphaTrackerTorrent = makeTorrent(
      id: 4,
      name: "AlphaTracker",
      trackerStats: [
        TrackerStat(id: 0, announce: "https://alpha.org/announce", host: "alpha.org")
      ]
    )
    let zetaTrackerTorrent = makeTorrent(
      id: 5,
      name: "ZetaTracker",
      trackerStats: [
        TrackerStat(id: 0, announce: "https://zeta.org/announce", host: "zeta.org")
      ]
    )
    let comparator = TorrentSortComparator(column: .tracker, order: .reverse)
    let sorted = [emptyTrackerTorrent, alphaTrackerTorrent, zetaTrackerTorrent].sorted(
      using: comparator
    )
    #expect(sorted.map(\.id) == [TorrentID("t5"), TorrentID("t4"), TorrentID("t3")])

    // TorrentPeer.id disambiguates TCP vs uTP and formats IPv6 brackets.
    let tcpPeer = TorrentPeer(
      address: "2001:db8::1",
      port: 51413,
      clientName: "Transmission",
      progress: 0.5,
      rateToClient: 0,
      rateToPeer: 0,
      isUTP: false
    )
    let utpPeer = TorrentPeer(
      address: "2001:db8::1",
      port: 51413,
      clientName: "Transmission",
      progress: 0.5,
      rateToClient: 0,
      rateToPeer: 0,
      isUTP: true
    )
    #expect(tcpPeer.formattedEndpoint == "[2001:db8::1]:51413")
    #expect(tcpPeer.id != utpPeer.id)

    // withInspectorDetails & withPeers preserve pieceCount, pieceSize, and pieces.
    let base = makeTorrent(
      id: 6,
      pieceCount: 128,
      pieceSize: 4_194_304,
      pieces: "AAAA"
    )
    let updatedPeers = base.withPeers([tcpPeer])
    #expect(updatedPeers.pieceCount == 128)
    #expect(updatedPeers.pieceSize == 4_194_304)
    #expect(updatedPeers.pieces == "AAAA")
    let updatedDetails = base.withInspectorDetails(files: [], fileStats: [], peers: [utpPeer])
    #expect(updatedDetails.pieceCount == 128)
    #expect(updatedDetails.pieceSize == 4_194_304)
    #expect(updatedDetails.pieces == "AAAA")
  }

  @Test("ThroughputRingBuffer recovers from backward clock step and compares logically")
  func throughputRingBufferClockStepAndEquality() {
    var buffer = ThroughputRingBuffer(capacity: 3)
    let t0 = Date(timeIntervalSince1970: 1_000)
    buffer.record(at: t0, uploadSpeed: 100, downloadSpeed: 200, minInterval: 1.0)
    buffer.record(
      at: t0.addingTimeInterval(-60), uploadSpeed: 300, downloadSpeed: 400, minInterval: 1.0)
    #expect(buffer.count == 1)
    #expect(buffer.latest?.timestamp == t0.addingTimeInterval(-60))

    // Next tick 1.5s after the stepped-back timestamp appends immediately.
    buffer.record(
      at: t0.addingTimeInterval(-58.5), uploadSpeed: 500, downloadSpeed: 600, minInterval: 1.0)
    #expect(buffer.count == 2)

    // Wrapped vs unwrapped equality with identical chronological samples.
    var wrapped = ThroughputRingBuffer(capacity: 2)
    let t1 = Date(timeIntervalSince1970: 2_000)
    let t2 = Date(timeIntervalSince1970: 2_002)
    let t3 = Date(timeIntervalSince1970: 2_004)
    wrapped.append(timestamp: t1, uploadSpeed: 10, downloadSpeed: 20)
    wrapped.append(timestamp: t2, uploadSpeed: 30, downloadSpeed: 40)
    wrapped.append(timestamp: t3, uploadSpeed: 50, downloadSpeed: 60)

    var unwrapped = ThroughputRingBuffer(capacity: 2)
    unwrapped.append(timestamp: t2, uploadSpeed: 30, downloadSpeed: 40)
    unwrapped.append(timestamp: t3, uploadSpeed: 50, downloadSpeed: 60)

    #expect(wrapped == unwrapped)
  }

  @Test("Formatters, AccessibilityFormatter, and PieceMapLayout handle edge cases")
  func formattersAccessibilityAndPieceMapLayout() {
    #expect(Formatters.compactBytes(1_048_575) == "1.0 MB")
    #expect(Formatters.compactBytes(102_395) == "100 KB")
    #expect(Formatters.compactSpeed(1_048_575) == "1.0 MB/s")
    #expect(Formatters.menuBarSpeed(1_048_575) == "1.0 MB/s")
    #expect(Formatters.menuBarSpeed(1_023 * 1024).count <= 9)
    #expect(Formatters.menuBarSpeed(1_023 * 1024 * 1024).count <= 9)

    #expect(Formatters.speedLimitKBps(1_000) == "1000 KB/s")
    #expect(Formatters.speedLimitKBps(1_024) == "1 MB/s")
    #expect(Formatters.speedLimitKBps(2_560) == "2.5 MB/s")

    #expect(Formatters.percent(.nan) == "0.0%")
    #expect(Formatters.percent(-.infinity) == "0.0%")
    #expect(Formatters.percent(.infinity) == "100%")

    #expect(
      AccessibilityFormatter.progressValue(percentDone: .nan, locale: "en") == "0.0% complete")
    #expect(
      AccessibilityFormatter.progressValue(percentDone: .infinity, locale: "en")
        == "100.0% complete"
    )
    #expect(
      AccessibilityFormatter.pieceMapLabel(pieceCount: 16, completionFraction: .nan, locale: "en")
        == "Piece availability map, 16 pieces, 0.0% downloaded"
    )

    #expect(PieceMapLayout.usesDiscreteCells(pieceCount: 64, width: 300))
    #expect(!PieceMapLayout.usesDiscreteCells(pieceCount: 64, width: 40))
    #expect(!PieceMapLayout.usesDiscreteCells(pieceCount: 64, width: 90))
    #expect(!PieceMapLayout.usesDiscreteCells(pieceCount: 65, width: 500))
  }

  @Test("AppState cleans up lifecycle observers on deinit and awaits promoted update checks")
  @MainActor
  func observerCleanupAndPromotedUpdateAwait() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    defaults.set(false, forKey: "PurePT.autoCheckForUpdates")
    defaults.set(true, forKey: "PurePT.hasCompletedOnboarding")

    let noopChecker = Issue68MockUpdateChecker {
      .upToDate(
        currentVersion: SemanticVersion(major: 1, minor: 0, patch: 0),
        latestVersion: SemanticVersion(major: 1, minor: 0, patch: 0)
      )
    }
    var state: AppState? = AppState(
      transport: Issue68NoopTransport(),
      userDefaults: defaults,
      autoStartPolling: true,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      rssCredentialStore: InMemoryCredentialStore(),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      updateChecker: noopChecker,
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      localFileOpener: NoopLocalFileOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore()
    )
    #expect(state?.activeLifecycleObserverCountForTesting == 6)
    let weakBox = WeakAppStateBox(state)
    state?.stopPolling()
    state?.stopBackgroundUpdateChecks()
    state = nil
    for _ in 0..<5 where weakBox.value != nil {
      await Task.yield()
    }
    #expect(weakBox.value == nil)

    let (updateDefaults, updateSuiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: updateDefaults, suiteName: updateSuiteName) }
    let clock = Date(timeIntervalSince1970: 1_750_000_000)
    let gate = Issue68UpdateGate()
    let checker = Issue68MockUpdateChecker {
      try await gate.awaitResult()
    }
    let updateState = AppState(
      userDefaults: updateDefaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      updateChecker: checker,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "1",
      nowProvider: { clock }
    )

    let bgTask = Task {
      await updateState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
    }
    await gate.waitForCall()

    let flagBox = MainActorFlag()
    let manualTask = Task {
      await updateState.checkForUpdates(presentSheet: true)
      flagBox.completed = true
    }
    await Task.yield()
    #expect(!flagBox.completed)
    #expect(updateState.updateCheckState == .checking)

    await gate.resolve(
      with: .success(
        .upToDate(
          currentVersion: SemanticVersion(major: 1, minor: 0, patch: 0),
          latestVersion: SemanticVersion(major: 1, minor: 0, patch: 0)
        )
      )
    )
    _ = await bgTask.value
    await manualTask.value
    #expect(flagBox.completed)
    if case .upToDate = updateState.updateCheckState {
      // Expected
    } else {
      Issue.record("Expected upToDate after promoted update check completed")
    }
  }
}

@MainActor
private final class MainActorFlag {
  var completed = false
}

@MainActor
private final class WeakAppStateBox {
  weak var value: AppState?

  init(_ value: AppState?) {
    self.value = value
  }
}
