import AppKit
import Foundation
import PurePTCore
import SwiftUI
import Testing

@testable import PurePT

@MainActor
private final class MockDockTileUpdater: DockTileUpdating {
  private(set) var appliedPresentations: [DockTilePresentation] = []
  private(set) var resetCount: Int = 0

  var lastApplied: DockTilePresentation? {
    appliedPresentations.last
  }

  func apply(_ presentation: DockTilePresentation) {
    appliedPresentations.append(presentation)
  }

  func reset() {
    resetCount += 1
  }
}

private final class Issue8MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsJSON: String
  private var downloadSpeed: Int64
  private var shouldFail: Bool = false

  init(torrentsJSON: String = "[]", downloadSpeed: Int64 = 0) {
    self.torrentsJSON = torrentsJSON
    self.downloadSpeed = downloadSpeed
  }

  func configure(
    torrentsJSON: String? = nil,
    downloadSpeed: Int64? = nil,
    shouldFail: Bool? = nil
  ) {
    lock.withLock {
      if let torrentsJSON { self.torrentsJSON = torrentsJSON }
      if let downloadSpeed { self.downloadSpeed = downloadSpeed }
      if let shouldFail { self.shouldFail = shouldFail }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""

    let (torrentsStr, downSpeed, failNow) = lock.withLock {
      (torrentsJSON, downloadSpeed, shouldFail)
    }

    if failNow {
      throw URLError(.cannotConnectToHost)
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      let json = Data(#"{"result":"success","arguments":{"torrents":\#(torrentsStr)}}"#.utf8)
      return (json, okResponse)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": \(downSpeed),
            "pausedTorrentCount": 0,
            "torrentCount": 2,
            "uploadSpeed": 0,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 0,
              "sessionCount": 1,
              "secondsActive": 60
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 0,
              "sessionCount": 1,
              "secondsActive": 60
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "rpc-version": 17,
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "download-dir": "/downloads",
            "peer-port": 51413
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      let json = Data(#"{"result":"success","arguments":{}}"#.utf8)
      return (json, okResponse)
    }
  }
}

@Suite("View Mode, Compact Table, Keyboard Nav & Dock Badge Tests")
@MainActor
struct ViewModeTableAndDockTests {
  private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "viewMode")
  }

  private func makeTorrent(
    id: Int,
    name: String,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    recheckProgress: Double = 0,
    totalSize: Int64 = 1_000,
    leftUntilDone: Int64 = 0,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    uploadRatio: Double = 1.0,
    uploadedEver: Int64 = 1_000,
    error: Int = 0,
    errorString: String = "",
    addedDate: TimeInterval = 1_700_000_000,
    trackerStats: [TrackerStat] = [],
    peersConnected: Int = 0,
    peersSendingToUs: Int = 0,
    peersGettingFromUs: Int = 0,
    secondsSeeding: Int64 = 0,
    queuePosition: Int = 0
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: uploadedEver,
      downloadedEver: 0,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/downloads",
      addedDate: addedDate,
      trackerStats: trackerStats,
      recheckProgress: recheckProgress,
      peersConnected: peersConnected,
      peersSendingToUs: peersSendingToUs,
      peersGettingFromUs: peersGettingFromUs,
      secondsSeeding: secondsSeeding,
      queuePosition: queuePosition
    )
  }

  @Test("View mode, card density, Dock badge mode, and table column customization persist")
  func persistenceRoundTripAndReset() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state1 = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater()
    )
    #expect(state1.torrentViewMode == .cards)
    #expect(state1.cardDensity == .comfortable)
    #expect(state1.dockBadgeMode == .countAndProgress)

    state1.torrentViewMode = .compactTable
    state1.cardDensity = .compact
    state1.dockBadgeMode = .speedAndProgress
    var customization = TableColumnCustomization<Torrent>()
    customization[visibility: "added"] = .hidden
    state1.tableColumnCustomization = customization

    let state2 = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater()
    )
    #expect(state2.torrentViewMode == .compactTable)
    #expect(state2.cardDensity == .compact)
    #expect(state2.dockBadgeMode == .speedAndProgress)
    #expect(state2.tableColumnCustomization[visibility: "added"] == .hidden)

    state2.resetTableColumnCustomization()
    #expect(state2.tableColumnCustomization[visibility: "added"] != .hidden)
    #expect(defaults.data(forKey: "PurePT.tableColumnCustomization") == nil)

    let state3 = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater()
    )
    #expect(state3.tableColumnCustomization[visibility: "added"] != .hidden)
  }

  @Test("TorrentSortComparator and filteredTorrents sort all 11 table columns and break ties")
  func tableColumnsSortingAndTieBreak() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater()
    )

    let alphaTracker = TrackerStat(
      id: 1, announce: "https://alpha.tracker.org/announce?passkey=secret1")
    let zetaTracker = TrackerStat(
      id: 2, announce: "https://zeta.tracker.org/announce?passkey=secret2")

    let t1 = makeTorrent(
      id: 10,
      name: "Release 2",
      status: .download,
      percentDone: 0.40,
      totalSize: 2_000,
      leftUntilDone: 1_200,
      rateDownload: 500,
      rateUpload: 100,
      uploadRatio: 0.25,
      uploadedEver: 400,
      addedDate: 200,
      trackerStats: [zetaTracker],
      peersConnected: 5,
      peersSendingToUs: 3,
      peersGettingFromUs: 1
    )
    let t2 = makeTorrent(
      id: 20,
      name: "Release 10",
      status: .seed,
      percentDone: 1.0,
      totalSize: 5_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 900,
      uploadRatio: -2.0,
      uploadedEver: 10_000,
      addedDate: 300,
      trackerStats: [alphaTracker],
      peersConnected: 5,
      peersSendingToUs: 1,
      peersGettingFromUs: 1
    )
    let t3 = makeTorrent(
      id: 30,
      name: "Error Item",
      status: .stopped,
      percentDone: 0.10,
      totalSize: 500,
      leftUntilDone: 450,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: -1.0,
      uploadedEver: 0,
      error: 2,
      errorString: "Unregistered torrent",
      addedDate: 100,
      trackerStats: [],
      peersConnected: 0
    )

    state.torrents = [t1, t2, t3]

    let id10 = TorrentID("t10")
    let id20 = TorrentID("t20")
    let id30 = TorrentID("t30")
    let id5 = TorrentID("t5")
    let id9 = TorrentID("t9")

    // Name (localizedStandardCompare: "Error Item" < "Release 2" < "Release 10")
    state.sortOption = .name
    state.sortAscending = true
    #expect(state.filteredTorrents.map(\.id) == [id30, id10, id20])
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Size
    state.sortOption = .size
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Progress
    state.sortOption = .progress
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Status (errored first, then downloading, then seeding)
    state.sortOption = .status
    state.sortAscending = true
    #expect(state.filteredTorrents.map(\.id) == [id30, id10, id20])

    // Download & Upload speed
    state.sortOption = .downloadSpeed
    state.sortAscending = false
    #expect(state.filteredTorrents.first?.id == id10)
    state.sortOption = .uploadSpeed
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Ratio: -2 (∞) highest, -1 (—) lowest
    state.sortOption = .ratio
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])
    state.sortAscending = true
    #expect(state.filteredTorrents.map(\.id) == [id30, id10, id20])

    // Uploaded
    state.sortOption = .uploaded
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Peers (t1 & t2 both have 5 connected, t1 has 3+1=4 active > t2's 1+1=2)
    state.sortOption = .peers
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id10, id20, id30])

    // Tracker (alpha < zeta < empty)
    state.sortOption = .tracker
    state.sortAscending = true
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Added Date
    state.sortOption = .addedDate
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id20, id10, id30])

    // Deterministic ID tie-breaking regardless of sort direction
    let tieA = makeTorrent(id: 5, name: "Same", totalSize: 1_000)
    let tieB = makeTorrent(id: 9, name: "Same", totalSize: 1_000)
    state.torrents = [tieB, tieA]
    state.sortOption = .name
    state.sortAscending = true
    #expect(state.filteredTorrents.map(\.id) == [id5, id9])
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [id5, id9])
  }

  @Test("Formatters.compactBytes and compactRelativeDate format edge cases without ObjC formatters")
  func compactFormattersEdgeCases() {
    #expect(Formatters.compactBytes(-10) == "0 B")
    #expect(Formatters.compactBytes(0) == "0 B")
    #expect(Formatters.compactBytes(512) == "512 B")
    #expect(Formatters.compactBytes(1_536) == "1.5 KB")
    #expect(Formatters.compactBytes(44_354_764) == "42.3 MB")
    #expect(Formatters.compactBytes(13_743_895_347) == "12.8 GB")
    #expect(Formatters.compactBytes(2_363_950_006_272) == "2.15 TB")
    #expect(Formatters.compactBytes(1_125_899_906_842_624) == "1.00 PB")

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(Formatters.compactRelativeDate(0, now: now) == "—")
    #expect(Formatters.compactRelativeDate(-50, now: now) == "—")
    #expect(Formatters.compactRelativeDate(.nan, now: now) == "—")
    #expect(Formatters.compactRelativeDate(now.timeIntervalSince1970 - 30, now: now) == "Just now")
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 12 * 60, now: now) == "12m ago")
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 5 * 3_600, now: now) == "5h ago")
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 3 * 86_400, now: now) == "3d ago")
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 14 * 86_400, now: now) == "2w ago")
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 120 * 86_400, now: now)
        == "4mo ago"
    )
    #expect(
      Formatters.compactRelativeDate(now.timeIntervalSince1970 - 365 * 86_400, now: now) == "1y ago"
    )
  }

  @Test("TorrentTableCellPresentation detects errors and redacts passkeys in tooltips")
  func tableCellPresentationAndPasskeyRedaction() {
    let secretPasskey = "supersecretpasskey999"
    let secretAuthKey = "gazelleauthsecret456"
    let secretTorrentPass = "torrentpasssecret789"
    let failingTracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.org/announce?passkey=\(secretPasskey)",
      lastAnnounceSucceeded: false,
      lastAnnounceResult:
        "Error from https://tracker.example.org/announce?authkey=\(secretAuthKey)"
        + "&torrent_pass=\(secretTorrentPass)&api_key=\(secretPasskey)",
      hasAnnounced: true
    )

    let announceErrorTorrent = makeTorrent(
      id: 1,
      name: "Announce Failed",
      status: .seed,
      trackerStats: [failingTracker],
      peersConnected: 12,
      peersSendingToUs: 4,
      peersGettingFromUs: 8
    )

    #expect(TorrentTableCellPresentation.hasVisibleError(announceErrorTorrent))
    #expect(TorrentTableCellPresentation.statusLabel(for: announceErrorTorrent) == "Tracker Error")
    let tooltip = TorrentTableCellPresentation.errorTooltip(for: announceErrorTorrent) ?? ""
    #expect(!tooltip.contains(secretPasskey))
    #expect(!tooltip.contains(secretAuthKey))
    #expect(!tooltip.contains(secretTorrentPass))
    #expect(tooltip.contains("REDACTED"))
    #expect(tooltip.contains("tracker.example.org"))

    let errorStringTorrent = makeTorrent(
      id: 3,
      name: "Direct Error",
      status: .stopped,
      error: 2,
      errorString: "Could not reach https://pt.example.org/announce?authkey=\(secretAuthKey)"
    )
    let directTooltip = TorrentTableCellPresentation.errorTooltip(for: errorStringTorrent) ?? ""
    #expect(!directTooltip.contains(secretAuthKey))
    #expect(directTooltip.contains("REDACTED"))

    #expect(TorrentTableCellPresentation.peersLabel(for: announceErrorTorrent) == "12")
    #expect(
      TorrentTableCellPresentation.peersTooltip(for: announceErrorTorrent)
        == "Connected: 12 · Downloading from: 4 · Uploading to: 8"
    )
    #expect(TorrentTableCellPresentation.speedLabel(for: 0) == "—")
    #expect(TorrentTableCellPresentation.speedLabel(for: 2_048) == "2.0 KB/s")

    let healthy = makeTorrent(id: 2, name: "Healthy", status: .seed, peersConnected: 0)
    #expect(!TorrentTableCellPresentation.hasVisibleError(healthy))
    #expect(TorrentTableCellPresentation.errorTooltip(for: healthy) == nil)
    #expect(TorrentTableCellPresentation.statusLabel(for: healthy) == "Seeding")
    #expect(TorrentTableCellPresentation.peersLabel(for: healthy) == "—")
  }

  @Test(
    "AppState.moveSelection handles empty, initial, sequential, Shift-range, and context targets")
  func keyboardNavigationAndContextMenuTargets() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: NoopDockTileUpdater()
    )
    state.sortOption = .name
    state.sortAscending = true

    // Empty list
    #expect(state.moveSelection(.down) == nil)
    #expect(state.moveSelection(.up) == nil)

    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    let id3 = TorrentID("t3")
    let id4 = TorrentID("t4")
    let a = makeTorrent(id: 1, name: "A")
    let b = makeTorrent(id: 2, name: "B")
    let c = makeTorrent(id: 3, name: "C")
    let d = makeTorrent(id: 4, name: "D")
    state.torrents = [d, b, a, c]

    // No selection: down -> first, up -> last
    #expect(state.moveSelection(.down) == id1)
    #expect(state.selectedTorrentIDs == [id1])
    #expect(state.keyboardScrollTargetID == id1)

    state.clearSelection()
    #expect(state.moveSelection(.up) == id4)
    #expect(state.selectedTorrentIDs == [id4])
    #expect(state.keyboardScrollTargetID == id4)

    // Clamping at boundaries
    #expect(state.moveSelection(.down) == id4)
    #expect(state.selectedTorrentIDs == [id4])

    // Stepping up and extending selection around anchor
    state.selectSingleTorrent(id2)
    #expect(state.moveSelection(.down, extendSelection: true) == id3)
    #expect(state.selectedTorrentIDs == [id2, id3])
    #expect(state.selectionAnchorID == id2)
    #expect(state.selectionFocusID == id3)

    #expect(state.moveSelection(.down, extendSelection: true) == id4)
    #expect(state.selectedTorrentIDs == [id2, id3, id4])

    // Contraction back toward anchor
    #expect(state.moveSelection(.up, extendSelection: true) == id3)
    #expect(state.selectedTorrentIDs == [id2, id3])

    // Context menu targets preserve multi-selection when right-clicking a selected item
    #expect(state.contextMenuTargets(forSelectionIDs: []).isEmpty)
    #expect(state.contextMenuTargets(forSelectionIDs: [id2]).map(\.id) == [id2, id3])
    #expect(state.contextMenuTargets(forSelectionIDs: [id4]).map(\.id) == [id4])
    #expect(state.contextMenuTargets(forSelectionIDs: [id4, id2]).map(\.id) == [id2, id4])

    // Plain arrow collapses multi-selection
    #expect(state.moveSelection(.up) == id2)
    #expect(state.selectedTorrentIDs == [id2])
    #expect(state.selectionAnchorID == id2)
    #expect(state.selectionFocusID == id2)

    // External selection mutation (e.g. native Table Shift+Arrow) keeps selectionFocusID in sync
    state.selectedTorrentIDs = [id2, id3]
    #expect(state.selectionFocusID == id3)
    state.selectedTorrentIDs = [id2, id3, id4]
    #expect(state.selectionFocusID == id4)
    state.selectedTorrentIDs = [id2, id3]
    #expect(state.selectionFocusID == id3)
  }

  @Test("DockTilePresentation handles all 4 modes, weighting, magnets, quantization, and idle")
  func dockTilePresentationModes() {
    let dl1 = makeTorrent(
      id: 1,
      name: "DL1",
      status: .download,
      percentDone: 0.5,
      totalSize: 1_000,
      leftUntilDone: 500,
      rateDownload: 1_024
    )
    let dl2 = makeTorrent(
      id: 2,
      name: "DL2",
      status: .download,
      percentDone: 0.0,
      totalSize: 3_000,
      leftUntilDone: 3_000,
      rateDownload: 2_048
    )
    let seeding = makeTorrent(
      id: 3,
      name: "Seed",
      status: .seed,
      percentDone: 1.0,
      totalSize: 10_000,
      leftUntilDone: 0
    )

    // Off & disconnected & idle seeding -> cleared
    #expect(
      DockTilePresentation.build(
        mode: .off, isConnected: true, torrents: [dl1], totalDownloadSpeed: 1_024
      ) == .cleared
    )
    #expect(
      DockTilePresentation.build(
        mode: .countAndProgress, isConnected: false, torrents: [dl1], totalDownloadSpeed: 1_024
      ) == .cleared
    )
    #expect(
      DockTilePresentation.build(
        mode: .speedAndProgress, isConnected: true, torrents: [seeding], totalDownloadSpeed: 0
      ) == .cleared
    )

    // Byte-weighted progress: (500 + 0) / (1000 + 3000) = 0.125 -> 13%
    let countOnly = DockTilePresentation.build(
      mode: .activeDownloadCount,
      isConnected: true,
      torrents: [dl1, dl2, seeding],
      totalDownloadSpeed: 3_072
    )
    #expect(countOnly.badgeLabel == "2")
    #expect(!countOnly.showsCustomOverlay)
    #expect(countOnly.progress == nil)

    let speedAndProgress = DockTilePresentation.build(
      mode: .speedAndProgress,
      isConnected: true,
      torrents: [dl1, dl2, seeding],
      totalDownloadSpeed: -500
    )
    #expect(speedAndProgress.badgeLabel == nil)
    #expect(speedAndProgress.showsCustomOverlay)
    #expect(speedAndProgress.speedText == "0 B/s")
    #expect(speedAndProgress.quantizedProgressPercent == 13)

    let countAndProgress = DockTilePresentation.build(
      mode: .countAndProgress,
      isConnected: true,
      torrents: [dl1, dl2],
      totalDownloadSpeed: 4_096
    )
    #expect(countAndProgress.badgeLabel == "2")
    #expect(countAndProgress.showsCustomOverlay)
    #expect(countAndProgress.speedText == nil)
    #expect(countAndProgress.quantizedProgressPercent == 13)

    // Zero-size magnet download fallback uses displayedProgress without dividing by zero
    let magnet = makeTorrent(
      id: 4,
      name: "Magnet",
      status: .download,
      percentDone: 0.25,
      totalSize: 0,
      leftUntilDone: 0
    )
    let magnetPres = DockTilePresentation.build(
      mode: .countAndProgress,
      isConnected: true,
      torrents: [magnet],
      totalDownloadSpeed: 0
    )
    #expect(magnetPres.quantizedProgressPercent == 25)

    // Sub-percent noise quantizes identically so redundant redraws are skipped
    let pA = DockTilePresentation(
      badgeLabel: "1",
      progress: 0.501,
      quantizedProgressPercent: 50,
      speedText: nil,
      showsCustomOverlay: true,
      accessibilityDescription: "PurePT — 1 active download (50%)"
    )
    let pB = DockTilePresentation(
      badgeLabel: "1",
      progress: 0.504,
      quantizedProgressPercent: 50,
      speedText: nil,
      showsCustomOverlay: true,
      accessibilityDescription: "PurePT — 1 active download (50%)"
    )
    #expect(pA == pB)
  }

  @Test(
    "AppState Dock lifecycle updates on refresh, completion, disconnect, profile switch, and off")
  func appStateDockTileLifecycle() async throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let downloadingJSON = """
      [
        {
          "id": 1,
          "name": "Ubuntu.iso",
          "status": 4,
          "percentDone": 0.5,
          "totalSize": 1000,
          "leftUntilDone": 500,
          "rateDownload": 2048,
          "rateUpload": 0,
          "uploadRatio": 0.0,
          "uploadedEver": 0,
          "eta": 10,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [],
          "files": [],
          "fileStats": [],
          "labels": []
        }
      ]
      """
    let completedJSON = """
      [
        {
          "id": 1,
          "name": "Ubuntu.iso",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 512,
          "uploadRatio": 1.0,
          "uploadedEver": 1000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/downloads",
          "addedDate": 1700000000,
          "trackerStats": [],
          "files": [],
          "fileStats": [],
          "labels": []
        }
      ]
      """

    let transport = Issue8MockTransport(torrentsJSON: downloadingJSON, downloadSpeed: 2_048)
    let updater = MockDockTileUpdater()
    let profileA = ServerProfile(name: "A", host: "127.0.0.1", port: 9091)
    let profileB = ServerProfile(name: "B", host: "127.0.0.1", port: 9092)

    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      dockTileUpdater: updater
    )

    await state.refresh(forceSessionFetch: true)
    #expect(updater.lastApplied?.badgeLabel == "1")
    #expect(updater.lastApplied?.quantizedProgressPercent == 50)
    #expect(updater.lastApplied?.showsCustomOverlay == true)

    // Switch mode to .off clears immediately
    state.dockBadgeMode = .off
    #expect(updater.lastApplied == .cleared)

    // Switch to .speedAndProgress re-applies speed + progress
    state.dockBadgeMode = .speedAndProgress
    #expect(updater.lastApplied?.badgeLabel == nil)
    #expect(updater.lastApplied?.speedText == "2.0 KB/s")
    #expect(updater.lastApplied?.quantizedProgressPercent == 50)

    // Completion clears badge
    transport.configure(torrentsJSON: completedJSON, downloadSpeed: 0)
    await state.refresh(forceSessionFetch: false)
    #expect(updater.lastApplied == .cleared)

    // Resume downloading, then disconnect -> clears
    transport.configure(torrentsJSON: downloadingJSON, downloadSpeed: 2_048)
    await state.refresh(forceSessionFetch: false)
    #expect(updater.lastApplied?.showsCustomOverlay == true)

    transport.configure(shouldFail: true)
    await state.refresh(forceSessionFetch: false)
    #expect(updater.lastApplied == .cleared)

    // Reconnect and verify selectProfile clears immediately
    transport.configure(shouldFail: false)
    await state.refresh(forceSessionFetch: false)
    #expect(updater.lastApplied?.showsCustomOverlay == true)
    state.selectProfile(profileB.id)
    #expect(updater.lastApplied == .cleared)

    state.resetDockTile()
    #expect(updater.resetCount == 1)
  }

  @Test("DockTileBadgeView.renderPreviewBitmap produces valid Retina bitmaps with visible pixels")
  func dockTileBadgeBitmapRendering() {
    let baseIcon = NSImage(size: NSSize(width: 128, height: 128))
    baseIcon.lockFocus()
    NSColor.darkGray.setFill()
    NSBezierPath(rect: NSRect(x: 10, y: 10, width: 108, height: 108)).fill()
    baseIcon.unlockFocus()

    let speedPres = DockTilePresentation(
      badgeLabel: nil,
      progress: 0.65,
      quantizedProgressPercent: 65,
      speedText: "12.4 MB/s",
      showsCustomOverlay: true,
      accessibilityDescription: "PurePT — Downloading at 12.4 MB/s (65%)"
    )
    let speedImage = DockTileBadgeView.renderPreviewBitmap(
      presentation: speedPres,
      baseIcon: baseIcon,
      size: NSSize(width: 128, height: 128),
      scale: 2.0
    )
    #expect(speedImage.size == NSSize(width: 128, height: 128))
    let speedRep = speedImage.representations.compactMap { $0 as? NSBitmapImageRep }.first
    #expect(speedRep?.pixelsWide == 256)
    #expect(speedRep?.pixelsHigh == 256)
    #expect(hasNonTransparentPixels(speedRep))

    // Also render progress-only overlay without a base icon to verify overlay pixels alone
    let progressOnlyPres = DockTilePresentation(
      badgeLabel: "2",
      progress: 0.4,
      quantizedProgressPercent: 40,
      speedText: nil,
      showsCustomOverlay: true,
      accessibilityDescription: "PurePT — 2 active downloads (40%)"
    )
    let overlayImage = DockTileBadgeView.renderPreviewBitmap(
      presentation: progressOnlyPres,
      baseIcon: nil,
      size: NSSize(width: 128, height: 128),
      scale: 2.0
    )
    let overlayRep = overlayImage.representations.compactMap { $0 as? NSBitmapImageRep }.first
    #expect(hasNonTransparentPixels(overlayRep))
  }

  private func hasNonTransparentPixels(_ rep: NSBitmapImageRep?) -> Bool {
    guard let rep, let data = rep.bitmapData else { return false }
    let totalBytes = rep.bytesPerRow * rep.pixelsHigh
    let step = max(4, totalBytes / 4_096)
    var index = 3
    while index < totalBytes {
      if data[index] > 0 {
        return true
      }
      index += step
    }
    return false
  }
}
