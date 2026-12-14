import CoreGraphics
import Foundation
import SwiftUI
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue131MockRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var fullTorrentsJSON: String
  private var deltaTorrentsJSON: String = "[]"
  private var deltaRemovedIDs: [Int] = []
  private var useDeltaResponse: Bool = false
  private var torrentCount: Int

  init(fullTorrentsJSON: String, torrentCount: Int) {
    self.fullTorrentsJSON = fullTorrentsJSON
    self.torrentCount = torrentCount
  }

  func setDeltaResponse(torrentsJSON: String, removedIDs: [Int], torrentCount: Int) {
    lock.withLock {
      self.useDeltaResponse = true
      self.deltaTorrentsJSON = torrentsJSON
      self.deltaRemovedIDs = removedIDs
      self.torrentCount = torrentCount
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObject =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObject?["method"] as? String ?? ""
    let arguments = bodyObject?["arguments"] as? [String: Any] ?? [:]

    let (useDelta, fullJSON, deltaJSON, removedIDs, count) = lock.withLock {
      (useDeltaResponse, fullTorrentsJSON, deltaTorrentsJSON, deltaRemovedIDs, torrentCount)
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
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
      let idsString = arguments["ids"] as? String
      if idsString == "recently-active", useDelta {
        let payload =
          #"{"result":"success","arguments":{"torrents":\#(deltaJSON),"removed":\#(removedIDs)}}"#
        return (Data(payload.utf8), response)
      }
      let payload = #"{"result":"success","arguments":{"torrents":\#(fullJSON)}}"#
      return (Data(payload.utf8), response)

    case "session-stats":
      let payload = """
        {
          "result":"success",
          "arguments":{
            "activeTorrentCount":\(count),
            "downloadSpeed":1024,
            "pausedTorrentCount":0,
            "torrentCount":\(count),
            "uploadSpeed":2048
          }
        }
        """
      return (Data(payload.utf8), response)

    case "session-get":
      let payload = """
        {
          "result":"success",
          "arguments":{
            "version":"4.0.6",
            "rpc-version":17,
            "download-dir":"/downloads",
            "dht-enabled":false,
            "pex-enabled":false,
            "lpd-enabled":false,
            "peer-port":51413,
            "speed-limit-down-enabled":false,
            "speed-limit-down":5000,
            "speed-limit-up-enabled":false,
            "speed-limit-up":2000,
            "alt-speed-enabled":false,
            "alt-speed-down":500,
            "alt-speed-up":250
          }
        }
        """
      return (Data(payload.utf8), response)

    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
    }
  }
}

@Suite("Issue 131 P0 UI Smoothness")
struct Issue131PerformanceSmoothnessTests {
  private func makeTorrent(
    id: Int,
    name: String,
    downloadDir: String = "/downloads/movies",
    error: Int = 0,
    errorString: String = "",
    trackerHost: String? = "tracker.example.org",
    labels: [String] = []
  ) -> Torrent {
    let trackerStats: [TrackerStat] =
      trackerHost.map { host in
        [
          TrackerStat(
            id: id * 10,
            announce: "https://\(host)/announce?passkey=supersecretkey12345",
            host: host,
            tier: 0
          )
        ]
      } ?? []

    return Torrent(
      id: TorrentID.fallback(transmissionID: id),
      transmissionID: id,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_048_576,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 1_024,
      uploadRatio: 1.5,
      uploadedEver: 1_572_864,
      downloadedEver: 1_048_576,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      trackerStats: trackerStats,
      labels: labels
    )
  }

  private func matches(
    index: TorrentSearchIndex,
    torrent: Torrent,
    query: String,
    localeID: String = "en"
  ) -> Bool {
    let locale = Locale(identifier: localeID)
    let rawTrimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = TorrentSearchIndex.normalizeQuery(rawTrimmed, locale: locale)
    return index.matches(
      torrent: torrent,
      normalizedQuery: normalized,
      rawTrimmedQuery: rawTrimmed,
      locale: locale
    )
  }

  @MainActor
  private func makeAppState(
    transport: RPCTransport? = nil,
    profiles: [ServerProfile] = [ServerProfile(name: "Test", host: "127.0.0.1")],
    scope: String
  ) throws -> (appState: AppState, cleanup: () -> Void) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let appState = AppState(
      profiles: profiles,
      selectedProfileID: profiles.first?.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    return (appState, { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) })
  }

  // MARK: - 1. TorrentSearchIndex

  @Test("TorrentSearchIndex matches across all five fields, Unicode, CJK, and redacts passkeys")
  func searchIndexFieldMatchingUnicodeAndRedaction() {
    let torrent = makeTorrent(
      id: 1,
      name: "Stra\u{00DF}e Caf\u{00E9} \u{7535}\u{5F71} Alpha",
      downloadDir: "/Volumes/Archive/Cin\u{00E9}ma",
      error: 3,
      errorString: "Could not connect to https://pt.example.com/announce?passkey=MYPASSKEY999",
      trackerHost: "pt.example.com",
      labels: ["Beta", "4K-HDR"]
    )
    var index = TorrentSearchIndex(localeIdentifier: "en")
    index.rebuild(from: [torrent], localeIdentifier: "en")

    #expect(index.count == 1)
    #expect(index.fullRebuildCountForTesting == 1)

    // Matches all 5 searchable fields case-insensitively.
    #expect(matches(index: index, torrent: torrent, query: "alpha"))
    #expect(matches(index: index, torrent: torrent, query: "ARCHIVE"))
    #expect(matches(index: index, torrent: torrent, query: "pt.example.com"))
    #expect(matches(index: index, torrent: torrent, query: "4k-hdr"))
    #expect(matches(index: index, torrent: torrent, query: "could not connect"))

    // German sharp-s, NFC/NFD canonical equivalence, and CJK.
    #expect(matches(index: index, torrent: torrent, query: "STRASSE"))
    #expect(matches(index: index, torrent: torrent, query: "Cafe\u{0301}"))
    #expect(matches(index: index, torrent: torrent, query: "cine\u{0301}ma"))
    #expect(matches(index: index, torrent: torrent, query: "\u{7535}\u{5F71}"))

    // Passkey redaction: raw passkey never matches; redacted marker matches.
    #expect(!matches(index: index, torrent: torrent, query: "MYPASSKEY999"))
    #expect(matches(index: index, torrent: torrent, query: "REDACTED"))

    // No cross-field false positives, including adversarial NUL-containing queries.
    #expect(!matches(index: index, torrent: torrent, query: "AlphaBeta"))
    #expect(!matches(index: index, torrent: torrent, query: "Alpha\u{0000}Beta"))
  }

  @Test("TorrentSearchIndex delta updates mutate only changed entries and handle locale switches")
  func searchIndexDeltaAndLocaleSwitch() {
    let t1 = makeTorrent(id: 1, name: "Ubuntu.24.04", labels: ["Linux"])
    let t2 = makeTorrent(id: 2, name: "Debian.12", error: 3, errorString: "")

    var index = TorrentSearchIndex(localeIdentifier: "en")
    // Cold index ignores delta updates until a search builds it.
    index.applyDelta(
      allTorrents: [t1, t2],
      updated: [t1, t2],
      removedIDs: [],
      localeIdentifier: "en"
    )
    #expect(!index.isBuilt)
    #expect(index.fullRebuildCountForTesting == 0)
    #expect(index.incrementalUpdateCountForTesting == 0)

    index.ensureBuilt(torrents: [t1, t2], localeIdentifier: "en")
    #expect(index.isBuilt)
    #expect(index.fullRebuildCountForTesting == 1)
    #expect(index.incrementalUpdateCountForTesting == 0)

    let updatedT1 = makeTorrent(id: 1, name: "Ubuntu.24.10", labels: ["Linux", "Server"])
    let t3 = makeTorrent(id: 3, name: "Fedora.41", labels: ["RPM"])
    index.applyDelta(
      allTorrents: [updatedT1, t3],
      updated: [updatedT1, t3],
      removedIDs: [t2.id],
      localeIdentifier: "en"
    )

    #expect(index.fullRebuildCountForTesting == 1)
    #expect(index.incrementalUpdateCountForTesting == 1)
    #expect(index.count == 2)
    #expect(matches(index: index, torrent: updatedT1, query: "24.10"))
    #expect(!matches(index: index, torrent: updatedT1, query: "24.04"))
    #expect(matches(index: index, torrent: t3, query: "fedora"))

    // Locale switch triggers rebuild so localized fallback error text becomes searchable.
    L10n.withLanguageMode(.simplifiedChinese) {
      let zhLocale = L10n.currentLocale
      index.ensureBuilt(torrents: [updatedT1, t2], localeIdentifier: zhLocale)
      #expect(index.localeIdentifier == zhLocale)
      #expect(index.fullRebuildCountForTesting == 2)
      let localizedFallback = t2.displayErrorMessage ?? ""
      #expect(!localizedFallback.isEmpty)
      #expect(matches(index: index, torrent: t2, query: localizedFallback, localeID: zhLocale))
    }
  }

  // MARK: - 2. AppState Search Index & Dismiss Integration

  @Test("AppState keeps search index lazy with zero rebuilds or delta work while query is empty")
  @MainActor
  func appStateSearchIndexLazyWhileQueryEmpty() async throws {
    let initialJSON = """
      [{
        "id":1,"name":"Alpha.Release","status":6,"percentDone":1.0,"totalSize":1000,
        "leftUntilDone":0,"rateDownload":0,"rateUpload":10,"uploadRatio":1.0,
        "uploadedEver":1000,"downloadedEver":1000,"eta":-1,"error":0,"errorString":"",
        "downloadDir":"/downloads","addedDate":1700000000,"trackerStats":[],"labels":["Movie"]
      }]
      """
    let transport = Issue131MockRPCTransport(fullTorrentsJSON: initialJSON, torrentCount: 1)
    let (appState, cleanup) = try makeAppState(
      transport: transport,
      scope: "issue131-appstate-lazy-empty"
    )
    defer { cleanup() }

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.filteredTorrents.count == 1)
    #expect(appState.searchIndexFullRebuildCountForTesting == 0)
    #expect(appState.searchIndexIncrementalUpdateCountForTesting == 0)
    #expect(appState.searchIndexEntryCountForTesting == 0)

    let deltaJSON = """
      [{
        "id":1,"name":"Alpha.Release","status":6,"percentDone":1.0,"totalSize":1000,
        "leftUntilDone":0,"rateDownload":0,"rateUpload":500,"uploadRatio":1.2,
        "uploadedEver":1200,"downloadedEver":1000,"eta":-1,"error":0,"errorString":"",
        "downloadDir":"/downloads","addedDate":1700000000,"trackerStats":[],"labels":["Movie"]
      }]
      """
    transport.setDeltaResponse(torrentsJSON: deltaJSON, removedIDs: [], torrentCount: 1)
    await appState.refresh(forceSessionFetch: false)

    #expect(appState.filteredTorrents.count == 1)
    #expect(appState.searchIndexFullRebuildCountForTesting == 0)
    #expect(appState.searchIndexIncrementalUpdateCountForTesting == 0)
    #expect(appState.searchIndexEntryCountForTesting == 0)
  }

  @Test("AppState builds search index lazily, updates searchable deltas, and resets on switch")
  @MainActor
  func appStateSearchIndexLifecycle() async throws {
    let initialJSON = """
      [{
        "id":1,"name":"Alpha.Release","status":6,"percentDone":1.0,"totalSize":1000,
        "leftUntilDone":0,"rateDownload":0,"rateUpload":10,"uploadRatio":1.0,
        "uploadedEver":1000,"downloadedEver":1000,"eta":-1,"error":0,"errorString":"",
        "downloadDir":"/downloads","addedDate":1700000000,"trackerStats":[],"labels":["Movie"]
      }]
      """
    let transport = Issue131MockRPCTransport(fullTorrentsJSON: initialJSON, torrentCount: 1)
    let profileA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "127.0.0.1", port: 9092)

    let (appState, cleanup) = try makeAppState(
      transport: transport,
      profiles: [profileA, profileB],
      scope: "issue131-appstate-lifecycle"
    )
    defer { cleanup() }

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.searchIndexFullRebuildCountForTesting == 0)

    // First non-empty search builds the index lazily.
    appState.searchQuery = "Alpha"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [1])
    let fullBuildsAfterSearch = appState.searchIndexFullRebuildCountForTesting
    #expect(fullBuildsAfterSearch == 1)
    #expect(appState.searchIndexEntryCountForTesting == 1)
    #expect(appState.searchIndexIncrementalUpdateCountForTesting == 0)

    // Speed-only delta tick does not re-fold searchable fields when warm.
    let speedOnlyDeltaJSON = """
      [{
        "id":1,"name":"Alpha.Release","status":6,"percentDone":1.0,"totalSize":1000,
        "leftUntilDone":0,"rateDownload":0,"rateUpload":999,"uploadRatio":1.1,
        "uploadedEver":1100,"downloadedEver":1000,"eta":-1,"error":0,"errorString":"",
        "downloadDir":"/downloads","addedDate":1700000000,"trackerStats":[],"labels":["Movie"]
      }]
      """
    transport.setDeltaResponse(torrentsJSON: speedOnlyDeltaJSON, removedIDs: [], torrentCount: 1)
    await appState.refresh(forceSessionFetch: false)
    #expect(appState.searchIndexFullRebuildCountForTesting == fullBuildsAfterSearch)
    #expect(appState.searchIndexIncrementalUpdateCountForTesting == 0)

    // Searchable field delta updates only changed entries incrementally.
    let deltaJSON = """
      [
        {
          "id":1,"name":"Alpha.Remastered","status":6,"percentDone":1.0,"totalSize":1000,
          "leftUntilDone":0,"rateDownload":0,"rateUpload":10,"uploadRatio":1.0,
          "uploadedEver":1000,"downloadedEver":1000,"eta":-1,"error":0,"errorString":"",
          "downloadDir":"/downloads","addedDate":1700000000,"trackerStats":[],
          "labels":["Movie","HDR"]
        },
        {
          "id":2,"name":"Beta.Release","status":6,"percentDone":1.0,"totalSize":1000,
          "leftUntilDone":0,"rateDownload":0,"rateUpload":10,"uploadRatio":1.0,
          "uploadedEver":1000,"downloadedEver":1000,"eta":-1,"error":0,"errorString":"",
          "downloadDir":"/downloads","addedDate":1700000001,"trackerStats":[],"labels":["Music"]
        }
      ]
      """
    transport.setDeltaResponse(torrentsJSON: deltaJSON, removedIDs: [], torrentCount: 2)
    await appState.refresh(forceSessionFetch: false)

    #expect(appState.searchIndexFullRebuildCountForTesting == fullBuildsAfterSearch)
    #expect(appState.searchIndexIncrementalUpdateCountForTesting == 1)
    #expect(appState.searchIndexEntryCountForTesting == 2)

    appState.searchQuery = "Remastered"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [1])
    appState.searchQuery = "Beta"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [2])

    // Delta removal prunes deleted IDs from the search index.
    transport.setDeltaResponse(torrentsJSON: "[]", removedIDs: [2], torrentCount: 1)
    await appState.refresh(forceSessionFetch: false)
    #expect(appState.searchIndexEntryCountForTesting == 1)
    #expect(appState.filteredTorrents.isEmpty)

    // Profile switch clears torrents and resets search index cleanly.
    appState.selectProfile(profileB.id)
    #expect(appState.searchIndexEntryCountForTesting == 0)
  }

  @Test("AppState dismissSearchField increments searchDismissGeneration even when query is empty")
  @MainActor
  func appStateDismissSearchFieldMidDebounce() throws {
    let (appState, cleanup) = try makeAppState(scope: "issue131-dismiss-generation")
    defer { cleanup() }

    let torrent = makeTorrent(id: 7, name: "Selected.Torrent")
    appState.torrents = [torrent]
    appState.selectSingleTorrent(torrent.id)
    appState.isSearchFieldFocused = true
    let initialGeneration = appState.searchDismissGeneration

    let dismissed = appState.dismissSearchField()
    #expect(dismissed)
    #expect(!appState.isSearchFieldFocused)
    #expect(appState.searchDismissGeneration == initialGeneration + 1)
    #expect(appState.selectedTorrentIDs == [torrent.id])

    // Second dismiss when unfocused and empty is a no-op.
    #expect(!appState.dismissSearchField())
    #expect(appState.searchDismissGeneration == initialGeneration + 1)
  }

  @Test("AppState filters 2,000 torrents accurately across name, tracker, label, and downloadDir")
  @MainActor
  func appStateFiltersTwoThousandTorrents() throws {
    let (appState, cleanup) = try makeAppState(scope: "issue131-2000-torrents")
    defer { cleanup() }

    let torrents = (1...2_000).map { index in
      let isTarget = index == 1_337
      return makeTorrent(
        id: index,
        name: isTarget ? "Special.Target.Release.2026" : "Library.Item.\(index)",
        downloadDir: isTarget ? "/Volumes/FastSSD/SpecialDir" : "/Volumes/Media/Pool\(index % 5)",
        trackerHost: isTarget ? "special.tracker.org" : "common.tracker.org",
        labels: isTarget ? ["VIP-Archive"] : ["Standard"]
      )
    }
    appState.torrents = torrents
    #expect(appState.searchIndexEntryCountForTesting == 0)

    appState.searchQuery = "Target.Release"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [1_337])
    #expect(appState.searchIndexEntryCountForTesting == 2_000)

    appState.searchQuery = "special.tracker.org"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [1_337])

    appState.searchQuery = "vip-archive"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [1_337])

    appState.searchQuery = "FastSSD"
    #expect(appState.filteredTorrents.map(\.transmissionID) == [1_337])

    appState.searchQuery = ""
    #expect(appState.filteredTorrents.count == 2_000)
  }

  // MARK: - 3. SearchInputDebouncer

  private actor ControlledSleepGate {
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var cancelledIDs: Set<UUID> = []
    private var sleepCalls: Int = 0
    private var cancellationCount: Int = 0

    func wait() async throws {
      sleepCalls += 1
      let id = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          if Task.isCancelled || cancelledIDs.remove(id) != nil {
            continuation.resume(throwing: CancellationError())
          } else {
            waiters[id] = continuation
          }
        }
      } onCancel: {
        Task { await self.handleCancel(id: id) }
      }
    }

    private func handleCancel(id: UUID) {
      cancellationCount += 1
      if let waiter = waiters.removeValue(forKey: id) {
        waiter.resume(throwing: CancellationError())
      } else {
        cancelledIDs.insert(id)
      }
    }

    func releaseAll() {
      let pending = Array(waiters.values)
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    func waiterCount() -> Int {
      waiters.count
    }

    func stats() -> (calls: Int, cancellations: Int) {
      (sleepCalls, cancellationCount)
    }
  }

  @Test(
    "SearchInputDebouncer coalesces bursts, commits clears immediately, and supports flush/cancel")
  @MainActor
  func searchInputDebouncerBehavior() async throws {
    let gate = ControlledSleepGate()
    let debouncer = SearchInputDebouncer(
      debounceNanoseconds: 100_000_000,
      sleepOperation: { _ in try await gate.wait() }
    )
    defer { debouncer.cancel() }

    var committedValues: [String] = []

    // Rapid burst coalesces to only the final draft.
    debouncer.schedule("u") { committedValues.append($0) }
    debouncer.schedule("ub") { committedValues.append($0) }
    debouncer.schedule("ubuntu") { committedValues.append($0) }
    #expect(debouncer.hasPendingCommit)
    #expect(committedValues.isEmpty)

    try await TestAsyncWait.waitUntil(description: "ubuntu debouncer waiter") {
      await gate.waiterCount() == 1
    }
    await gate.releaseAll()
    try await TestAsyncWait.waitUntil(description: "ubuntu commit") {
      !debouncer.hasPendingCommit
    }
    #expect(committedValues == ["ubuntu"])

    // Empty/whitespace clear commits synchronously with zero pending timer.
    debouncer.schedule("   ") { committedValues.append($0) }
    #expect(!debouncer.hasPendingCommit)
    #expect(committedValues == ["ubuntu", "   "])

    // Flush commits synchronously and cancels the pending timer.
    debouncer.schedule("debian") { committedValues.append($0) }
    #expect(debouncer.hasPendingCommit)
    debouncer.flush { committedValues.append($0) }
    #expect(!debouncer.hasPendingCommit)
    #expect(committedValues == ["ubuntu", "   ", "debian"])

    // syncExternal and cancel suppress stale pending commits.
    debouncer.schedule("stale") { committedValues.append($0) }
    #expect(debouncer.hasPendingCommit)
    try await TestAsyncWait.waitUntil(description: "stale waiter") {
      await gate.waiterCount() == 1
    }
    debouncer.syncExternal("external")
    #expect(!debouncer.hasPendingCommit)
    await gate.releaseAll()

    debouncer.schedule("cancelled") { committedValues.append($0) }
    #expect(debouncer.hasPendingCommit)
    try await TestAsyncWait.waitUntil(description: "cancelled waiter") {
      await gate.waiterCount() == 1
    }
    debouncer.cancel()
    #expect(!debouncer.hasPendingCommit)
    await gate.releaseAll()

    await Task.yield()
    #expect(committedValues == ["ubuntu", "   ", "debian"])
  }

  @Test("SearchInputDebouncer ignores committed echoes so newer keystrokes are never dropped")
  @MainActor
  func searchInputDebouncerEchoRace() async throws {
    let gate = ControlledSleepGate()
    let debouncer = SearchInputDebouncer(
      debounceNanoseconds: 100_000_000,
      sleepOperation: { _ in try await gate.wait() }
    )
    defer { debouncer.cancel() }

    var committedValues: [String] = []
    debouncer.schedule("a") { committedValues.append($0) }
    try await TestAsyncWait.waitUntil(description: "waiter for 'a'") {
      await gate.waiterCount() == 1
    }
    await gate.releaseAll()
    try await TestAsyncWait.waitUntil(description: "commit for 'a'") {
      !debouncer.hasPendingCommit
    }
    #expect(committedValues == ["a"])
    #expect(debouncer.lastCommittedValue == "a")

    // User types "b" before SwiftUI delivers onChange("a").
    debouncer.schedule("ab") { committedValues.append($0) }
    #expect(debouncer.hasPendingCommit)

    // Echo of our own "a" commit must be ignored and must not cancel "ab".
    #expect(debouncer.consumeCommittedEcho("a"))
    #expect(debouncer.hasPendingCommit)
    #expect(debouncer.lastCommittedValue == nil)

    try await TestAsyncWait.waitUntil(description: "waiter for 'ab'") {
      await gate.waiterCount() == 1
    }
    await gate.releaseAll()
    try await TestAsyncWait.waitUntil(description: "commit for 'ab'") {
      !debouncer.hasPendingCommit
    }
    #expect(committedValues == ["a", "ab"])

    // A genuinely external change (not matching lastCommittedValue) cancels pending drafts.
    debouncer.schedule("abc") { committedValues.append($0) }
    #expect(debouncer.hasPendingCommit)
    try await TestAsyncWait.waitUntil(description: "waiter for 'abc'") {
      await gate.waiterCount() == 1
    }
    #expect(!debouncer.consumeCommittedEcho("external"))
    debouncer.syncExternal("external")
    #expect(!debouncer.hasPendingCommit)
    await gate.releaseAll()

    await Task.yield()
    #expect(committedValues == ["a", "ab"])
  }

  // MARK: - 4. SparklineGeometry

  @Test("SparklineGeometry maps screenPoints safely and guards degenerate inputs")
  func sparklineGeometryScreenPointsAndGuards() {
    let emptySamples = SparklineSeriesBuilder.points(from: [], capacity: 10, metric: .download)
    let size = CGSize(width: 180, height: 42)
    let mappedEmpty = SparklineGeometry.screenPoints(
      from: emptySamples,
      capacity: 10,
      upperBound: 1.0,
      size: size
    )
    #expect(mappedEmpty.count == 2)
    #expect(mappedEmpty[0].x == 0)
    #expect(mappedEmpty[1].x == 180)
    #expect(mappedEmpty[0].y == size.height - SparklineGeometry.defaultVerticalInset)
    #expect(mappedEmpty[1].y == size.height - SparklineGeometry.defaultVerticalInset)

    let single = [ThroughputSample(id: 1, timestamp: Date(), uploadSpeed: 0, downloadSpeed: 1_000)]
    let singlePoints = SparklineSeriesBuilder.points(from: single, capacity: 10, metric: .download)
    let upperBound = SparklineSeriesBuilder.yAxisUpperBound(peakBytesPerSecond: 1_000)
    let mappedSingle = SparklineGeometry.screenPoints(
      from: singlePoints,
      capacity: 10,
      upperBound: upperBound,
      size: size
    )
    #expect(mappedSingle.count == 2)
    #expect(abs(mappedSingle[0].x - 160.0) < 1e-6)
    #expect(abs(mappedSingle[1].x - 180.0) < 1e-6)
    #expect(abs(mappedSingle[0].y - mappedSingle[1].y) < 1e-6)

    // Degenerate / non-finite bounds never crash or produce NaN.
    #expect(
      SparklineGeometry.screenPoints(
        from: singlePoints,
        capacity: 10,
        upperBound: upperBound,
        size: .zero
      ).isEmpty
    )
    #expect(
      SparklineGeometry.screenPoints(
        from: singlePoints,
        capacity: 10,
        upperBound: upperBound,
        size: CGSize(width: CGFloat.nan, height: 40)
      ).isEmpty
    )
    #expect(
      SparklineGeometry.screenPoints(
        from: singlePoints,
        capacity: 10,
        upperBound: .infinity,
        size: size
      ).isEmpty
    )
    #expect(
      SparklineGeometry.screenPoints(
        from: [SparklinePoint(slot: 0, bytesPerSecond: .nan)],
        capacity: 10,
        upperBound: 100,
        size: size
      ).allSatisfy { $0.x.isFinite && $0.y.isFinite }
    )
  }

  @Test("SparklineGeometry monotoneCubicSegments prevents overshoot on plateaus, spikes, and steps")
  func sparklineGeometryMonotoneInterpolation() {
    // Sharp spike surrounded by flat zero baseline.
    let spikePoints = [
      CGPoint(x: 0, y: 40),
      CGPoint(x: 20, y: 40),
      CGPoint(x: 40, y: 2),
      CGPoint(x: 60, y: 40),
      CGPoint(x: 80, y: 40),
    ]
    let spikeSegments = SparklineGeometry.monotoneCubicSegments(for: spikePoints)
    #expect(spikeSegments.count == 4)

    for (index, segment) in spikeSegments.enumerated() {
      let p0 = spikePoints[index]
      let p1 = spikePoints[index + 1]
      let minY = min(p0.y, p1.y)
      let maxY = max(p0.y, p1.y)
      #expect(segment.control1.y >= minY && segment.control1.y <= maxY)
      #expect(segment.control2.y >= minY && segment.control2.y <= maxY)
      #expect(segment.control1.x >= p0.x && segment.control1.x <= p1.x)
      #expect(segment.control2.x >= p0.x && segment.control2.x <= p1.x)
    }

    // Flat segments stay completely flat.
    #expect(spikeSegments[0].control1.y == 40)
    #expect(spikeSegments[0].control2.y == 40)
    #expect(spikeSegments[3].control1.y == 40)
    #expect(spikeSegments[3].control2.y == 40)

    // Step function never overshoots.
    let stepPoints = [
      CGPoint(x: 0, y: 40),
      CGPoint(x: 30, y: 40),
      CGPoint(x: 60, y: 10),
      CGPoint(x: 90, y: 10),
    ]
    let stepSegments = SparklineGeometry.monotoneCubicSegments(for: stepPoints)
    #expect(stepSegments.count == 3)
    for (index, segment) in stepSegments.enumerated() {
      let minY = min(stepPoints[index].y, stepPoints[index + 1].y)
      let maxY = max(stepPoints[index].y, stepPoints[index + 1].y)
      #expect(segment.control1.y >= minY && segment.control1.y <= maxY)
      #expect(segment.control2.y >= minY && segment.control2.y <= maxY)
    }

    // Path builders return empty paths for invalid inputs and bounded paths for valid points.
    #expect(SparklineGeometry.linePath(for: []).isEmpty)
    #expect(SparklineGeometry.linePath(for: [CGPoint(x: 0, y: 0)]).isEmpty)
    #expect(
      SparklineGeometry.linePath(
        for: [CGPoint(x: 0, y: CGFloat.nan), CGPoint(x: 10, y: 10)]
      ).isEmpty
    )
    #expect(SparklineGeometry.areaPath(for: spikePoints, baselineY: .infinity).isEmpty)

    let validLine = SparklineGeometry.linePath(for: spikePoints)
    let validArea = SparklineGeometry.areaPath(for: spikePoints, baselineY: 41)
    #expect(!validLine.isEmpty)
    #expect(!validArea.isEmpty)
    #expect(validArea.boundingRect.minX == 0)
    #expect(validArea.boundingRect.maxX == 80)
    #expect(validArea.boundingRect.minY >= 2 - 1e-4)
    #expect(validArea.boundingRect.maxY <= 41 + 1e-4)
  }
}
