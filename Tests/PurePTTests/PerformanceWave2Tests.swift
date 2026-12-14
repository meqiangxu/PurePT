import Foundation
import PurePTCore
import SwiftUI
import Testing

@testable import PurePT

@Suite("Performance Wave 2 Optimizations")
struct PerformanceWave2Tests {
  private func makeTorrent(
    id: Int = 1,
    name: String = "Ubuntu.24.04.iso",
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    trackerStats: [TrackerStat] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: 1_024_000,
      leftUntilDone: status == .seed ? 0 : 512_000,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: 1.5,
      uploadedEver: 1_536_000,
      downloadedEver: 1_024_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: trackerStats
    )
  }

  @MainActor
  private func makeAppState(
    localFileOpener: LocalFileOpening = NoopLocalFileOpener()
  ) throws -> (appState: AppState, cleanup: () -> Void) {
    let profile = ServerProfile(name: "Test", host: "127.0.0.1")
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "wave2")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      localFileOpener: localFileOpener
    )
    return (appState, { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) })
  }

  // MARK: - 1. Precomputed Tracker Hosts

  @Test("Torrent precomputes primaryTrackerHost and allTrackerHosts on init and decode")
  func precomputedTrackerHosts() throws {
    let stats = [
      TrackerStat(
        id: 1,
        announce: "https://tracker.alpha.org:8443/announce?passkey=SECRET123",
        host: "fallback.alpha.org",
        tier: 0
      ),
      TrackerStat(
        id: 2,
        announce: "",
        host: "tracker.beta.net:6969",
        tier: 1
      ),
      TrackerStat(
        id: 3,
        announce: "https://tracker.alpha.org/announce?passkey=OTHER",
        host: "",
        tier: 2
      ),
    ]

    let direct = makeTorrent(id: 10, trackerStats: stats)
    #expect(direct.primaryTrackerHost == "tracker.alpha.org")
    #expect(direct.allTrackerHosts == ["tracker.alpha.org", "tracker.beta.net"])

    let empty = makeTorrent(id: 11, trackerStats: [])
    #expect(empty.primaryTrackerHost == nil)
    #expect(empty.allTrackerHosts.isEmpty)

    let encoded = try JSONEncoder().encode(direct)
    let decoded = try JSONDecoder().decode(Torrent.self, from: encoded)
    #expect(decoded.primaryTrackerHost == "tracker.alpha.org")
    #expect(decoded.allTrackerHosts == ["tracker.alpha.org", "tracker.beta.net"])

    let comparator = TorrentSortComparator(column: .tracker, order: .forward)
    let tBeta = makeTorrent(
      id: 12,
      trackerStats: [TrackerStat(id: 1, announce: "https://beta.example.com/announce")]
    )
    let tAlpha = makeTorrent(
      id: 13,
      trackerStats: [TrackerStat(id: 1, announce: "https://alpha.example.com/announce")]
    )
    #expect(comparator.compare(tAlpha, tBeta) == .orderedAscending)
  }

  // MARK: - 2. TrackerMonogram Memoization

  @Test("TrackerMonogramUtility memoizes identities across concurrent calls")
  func trackerMonogramMemoization() async {
    let inputs = [
      "https://sub.tracker-one.co.uk:8443/announce?passkey=SECRETKEY",
      "sub.tracker-one.co.uk",
      "192.168.1.50",
      "https://alpha-beta.org/announce",
    ]

    let baseline = inputs.map { TrackerMonogramUtility.identity(for: $0) }
    #expect(baseline[0].displayHost == "sub.tracker-one.co.uk")
    #expect(!baseline[0].displayHost.contains("SECRETKEY"))
    #expect(baseline[2].monogram == "IP")

    await withTaskGroup(of: [TrackerMonogramIdentity].self) { group in
      for _ in 0..<8 {
        group.addTask {
          inputs.map { TrackerMonogramUtility.identity(for: $0) }
        }
      }
      for await result in group {
        #expect(result == baseline)
      }
    }
  }

  // MARK: - 3. Formatter & Localization Caching

  @Test("Formatters and L10n caching produce consistent thread-safe outputs")
  func formattersAndLocalizationCaching() async {
    #expect(Formatters.bytes(0) == "0 B")
    #expect(Formatters.bytes(-10) == "0 B")
    #expect(Formatters.bytes(1_048_576).contains("MB"))
    #expect(Formatters.absoluteDate(0) == "—")
    #expect(Formatters.relativeDate(0) == "—")
    #expect(Formatters.absoluteDate(1_700_000_000) != "—")

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let twoMinutesAgo = now.addingTimeInterval(-120)
    let enDesc = Formatters.lastCheckedDescription(twoMinutesAgo, now: now, locale: "en")
    let esDesc = Formatters.lastCheckedDescription(twoMinutesAgo, now: now, locale: "es")
    let zhDesc = Formatters.lastCheckedDescription(twoMinutesAgo, now: now, locale: "zh-Hans")
    #expect(enDesc.contains("Last checked:"))
    #expect(esDesc.contains("Última comprobación:"))
    #expect(zhDesc.contains("上次检查"))
    #expect(Formatters.lastCheckedDescription(nil, now: now, locale: "en") == "Last checked: Never")
    #expect(
      Formatters.lastCheckedDescription(nil, now: now, locale: "es")
        == "Última comprobación: Nunca"
    )

    #expect(L10n.normalizeLocale("en") == "en")
    #expect(L10n.normalizeLocale("es-419") == "es")
    #expect(L10n.normalizeLocale("zh-Hans") == "zh-Hans")
    #expect(L10n.normalizeLocale("zh_CN") == "zh-Hans")
    #expect(L10n.locale(for: "en").identifier == "en")
    #expect(L10n.locale(for: "es").identifier == "es")
    #expect(L10n.locale(for: "zh-Hans").identifier == "zh-Hans")

    let runtime = LocalizationRuntime()
    runtime.languageMode = .simplifiedChinese
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: false, preferredLocalizations: ["en"])
        == "zh-Hans")
    #expect(
      runtime.format(
        "Last checked: %@",
        locale: "en",
        arguments: ["Just now"]
      ) == "Last checked: Just now"
    )

    await withTaskGroup(of: String.self) { group in
      for i in 1...16 {
        group.addTask {
          Formatters.bytes(Int64(i) * 1_048_576)
        }
      }
      var outputs: [String] = []
      for await out in group {
        outputs.append(out)
      }
      #expect(outputs.count == 16)
    }
  }

  // MARK: - 4. Quantized Minute, Selection Store, Equatable Row & Shape

  @Test("AppState quantizedMinuteDate buckets timestamps to 60s boundaries")
  @MainActor
  func quantizedMinuteDateBucketing() {
    let t1 = Date(timeIntervalSince1970: 1_700_000_005)
    let t2 = Date(timeIntervalSince1970: 1_700_000_039)
    let t3 = Date(timeIntervalSince1970: 1_700_000_040)
    #expect(AppState.quantizedMinuteDate(t1) == AppState.quantizedMinuteDate(t2))
    #expect(AppState.quantizedMinuteDate(t3) > AppState.quantizedMinuteDate(t1))
  }

  @Test("TorrentSelectionObservationStore updates only changed IDs and prunes removed IDs")
  @MainActor
  func selectionObservationStore() throws {
    let id1 = TorrentID("t1")
    let id2 = TorrentID("t2")
    let id3 = TorrentID("t3")
    let store = TorrentSelectionObservationStore()
    store.updateSelection(oldValue: [], newValue: [id2])
    let s1 = store.state(for: id1)
    let s2 = store.state(for: id2)
    let s3 = store.state(for: id3)

    store.updateSelection(oldValue: [id2], newValue: [id1, id2])
    #expect(s1.isSelected == true)
    #expect(s2.isSelected == true)
    #expect(s3.isSelected == false)

    store.prune(validIDs: [id1, id3])
    let s2Recreated = store.state(for: id2)
    #expect(s2Recreated !== s2)
    #expect(s2Recreated.isSelected == false)

    let (appState, cleanup) = try makeAppState()
    defer { cleanup() }
    appState.torrents = [makeTorrent(id: 1), makeTorrent(id: 2)]

    final class AtomicFlag: @unchecked Sendable {
      private let lock = NSLock()
      private var storage = false
      var value: Bool {
        get {
          lock.lock()
          defer { lock.unlock() }
          return storage
        }
        set {
          lock.lock()
          defer { lock.unlock() }
          storage = newValue
        }
      }
    }

    let trackedSelectedIDsDidChange = AtomicFlag()
    let rowState = withObservationTracking {
      appState.rowSelectionState(for: id1)
    } onChange: {
      trackedSelectedIDsDidChange.value = true
    }

    let trackedRowStateDidChange = AtomicFlag()
    let initialSelected = withObservationTracking {
      rowState.isSelected
    } onChange: {
      trackedRowStateDidChange.value = true
    }
    #expect(initialSelected == false)

    appState.selectedTorrentIDs = [id1]
    #expect(trackedSelectedIDsDidChange.value == false)
    #expect(trackedRowStateDidChange.value == true)
    #expect(rowState.isSelected == true)
  }

  @Test("TorrentRowView Equatable ignores closure identity and detects state changes")
  @MainActor
  func torrentRowViewEquatable() {
    let torrentA = makeTorrent(id: 1, name: "Alpha")
    let torrentB = makeTorrent(id: 2, name: "Beta")
    let eval = HitAndRunPolicy().evaluate(for: torrentA)

    let row1 = TorrentRowView(
      torrent: torrentA,
      hitAndRunEvaluation: eval,
      isSelected: false,
      density: .comfortable,
      onToggleStartPause: {},
      onReannounce: {}
    )
    let row2 = TorrentRowView(
      torrent: torrentA,
      hitAndRunEvaluation: eval,
      isSelected: false,
      density: .comfortable,
      onToggleStartPause: {},
      onReannounce: {}
    )
    let rowSelected = TorrentRowView(
      torrent: torrentA,
      hitAndRunEvaluation: eval,
      isSelected: true,
      density: .comfortable,
      onToggleStartPause: {},
      onReannounce: {}
    )
    let rowDifferentTorrent = TorrentRowView(
      torrent: torrentB,
      hitAndRunEvaluation: eval,
      isSelected: false,
      density: .comfortable,
      onToggleStartPause: {},
      onReannounce: {}
    )
    let rowCompact = TorrentRowView(
      torrent: torrentA,
      hitAndRunEvaluation: eval,
      isSelected: false,
      density: .compact,
      onToggleStartPause: {},
      onReannounce: {}
    )

    #expect(row1 == row2)
    #expect(row1 != rowSelected)
    #expect(row1 != rowDifferentTorrent)
    #expect(row1 != rowCompact)
  }

  @Test("CapsuleProgressFillShape computes clamped progress widths")
  func capsuleProgressFillShapeWidths() {
    let bounds = CGRect(x: 0, y: 0, width: 100, height: 4)
    #expect(CapsuleProgressFillShape(progress: 0).path(in: bounds).isEmpty)
    #expect(
      abs(
        CapsuleProgressFillShape(progress: 0.001, minVisibleWidth: 4).path(in: bounds).boundingRect
          .width - 4)
        < 0.001
    )
    #expect(
      abs(CapsuleProgressFillShape(progress: 0.5).path(in: bounds).boundingRect.width - 50)
        < 0.001
    )
    #expect(
      abs(CapsuleProgressFillShape(progress: 1.0).path(in: bounds).boundingRect.width - 100)
        < 0.001
    )
    #expect(
      abs(CapsuleProgressFillShape(progress: 1.5).path(in: bounds).boundingRect.width - 100)
        < 0.001
    )
  }

  // MARK: - 5. Cached IINA Lookup, Async File Opener & Offloaded .torrent Parsing

  @Test("SystemLocalFileOpener caches IINA URL within TTL and invalidates on demand")
  @MainActor
  func systemLocalFileOpenerCaching() {
    var currentTime = Date(timeIntervalSince1970: 1_000)
    var resolverCalls = 0
    let fakeIINA = URL(fileURLWithPath: "/Applications/IINA.app")

    let opener = SystemLocalFileOpener(
      nowProvider: { currentTime },
      urlResolver: {
        resolverCalls += 1
        return fakeIINA
      }
    )

    #expect(opener.iinaApplicationURL() == fakeIINA)
    #expect(opener.isIINAInstalled == true)
    #expect(resolverCalls == 1)

    currentTime = currentTime.addingTimeInterval(30)
    #expect(opener.iinaApplicationURL() == fakeIINA)
    #expect(resolverCalls == 1)

    currentTime = currentTime.addingTimeInterval(35)
    #expect(opener.iinaApplicationURL() == fakeIINA)
    #expect(resolverCalls == 2)

    opener.invalidateIINACache()
    #expect(opener.iinaApplicationURL() == fakeIINA)
    #expect(resolverCalls == 3)
  }

  @Test("AppState openTorrentRootWithDefaultApp dispatches file vs directory vs missing")
  @MainActor
  func openTorrentRootWithDefaultAppDispatch() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-Wave2-Root-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fileURL = tempRoot.appendingPathComponent("video.mkv", isDirectory: false)
    try Data("hello".utf8).write(to: fileURL)
    let dirURL = tempRoot.appendingPathComponent("Season1", isDirectory: true)
    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
    let missingURL = tempRoot.appendingPathComponent("missing.mkv", isDirectory: false)

    let opener = NoopLocalFileOpener(isIINAInstalled: false)
    let (appState, cleanup) = try makeAppState(localFileOpener: opener)
    defer { cleanup() }

    await appState.openTorrentRootWithDefaultApp(fileURL)
    #expect(appState.actionNotice == nil)

    await appState.openTorrentRootWithDefaultApp(dirURL)
    #expect(appState.actionNotice == nil)

    await appState.openTorrentRootWithDefaultApp(missingURL)
    #expect(appState.actionNotice?.style == .warning)
  }

  @Test("ParsedTorrentFileLoader parses valid .torrent off MainActor and throws on missing")
  func parsedTorrentFileLoader() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-Wave2-Parse-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let bencode =
      "d8:announce24:https://tracker.test/ann4:infod6:lengthi1024e4:name10:sample.bin"
      + "12:piece lengthi16384e6:pieces20:01234567890123456789ee"
    let torrentURL = tempRoot.appendingPathComponent("sample.torrent")
    try Data(bencode.utf8).write(to: torrentURL)

    let bundle = try await ParsedTorrentFileLoader.load(url: torrentURL)
    #expect(bundle.metadata.name == "sample.bin")
    #expect(bundle.metadata.totalSize == 1_024)
    #expect(bundle.selectedFileIndices == [0])

    let missingURL = tempRoot.appendingPathComponent("does-not-exist.torrent")
    await #expect(throws: Error.self) {
      _ = try await ParsedTorrentFileLoader.load(url: missingURL)
    }
  }

  // MARK: - 6. MenuBar Chart Gating & Adaptive Polling

  @Test("MenuBarChartRenderingPolicy requires both visible popover and connected state")
  func menuBarChartRenderingPolicy() {
    #expect(
      MenuBarChartRenderingPolicy.shouldRenderCharts(isPopoverVisible: false, isConnected: true)
        == false
    )
    #expect(
      MenuBarChartRenderingPolicy.shouldRenderCharts(isPopoverVisible: true, isConnected: false)
        == false
    )
    #expect(
      MenuBarChartRenderingPolicy.shouldRenderCharts(isPopoverVisible: true, isConnected: true)
        == true
    )
  }

  @Test("PollingBackoffPolicy and AppState adapt polling interval when occluded and idle")
  @MainActor
  func adaptivePollingPolicy() throws {
    var policy = PollingBackoffPolicy()
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: false, isIdle: true) == 1.5)
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: true, isIdle: false) == 1.5)
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: true, isIdle: true) == 10.0)
    #expect(policy.nextDelay(baseInterval: 15.0, isOccluded: true, isIdle: true) == 15.0)

    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: true, isIdle: true) == 1.5)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: true, isIdle: true) == 3.0)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: true, isIdle: true) == 6.0)
    policy.recordFailure()
    #expect(policy.nextDelay(baseInterval: 1.5, isOccluded: true, isIdle: true) == 15.0)

    let (appState, cleanup) = try makeAppState()
    defer { cleanup() }

    appState.pollingInterval = 1.5
    appState.torrents = [makeTorrent(id: 1, status: .seed, rateDownload: 0, rateUpload: 0)]
    appState.isAppActive = false
    appState.isWindowOccluded = true
    appState.isMenuBarPopoverVisible = false
    #expect(appState.isUIOccluded == true)
    #expect(appState.isPollingIdle == true)
    #expect(appState.effectivePollingDelay == 10.0)

    appState.setMenuBarPopoverVisible(true)
    #expect(appState.isUIOccluded == false)
    #expect(appState.effectivePollingDelay == 1.5)

    appState.setMenuBarPopoverVisible(false)
    appState.torrents = [makeTorrent(id: 1, status: .download, rateDownload: 5_000, rateUpload: 0)]
    #expect(appState.isPollingIdle == false)
    #expect(appState.effectivePollingDelay == 1.5)
  }
}
