import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue266MockTransport: RPCTransport, @unchecked Sendable {
  struct Payload: Sendable {
    var deltaTorrentsJSON: String
    var fullTorrentsJSON: String
    var torrentCount: Int
    var sessionID: String = "sess-266"
  }

  private let lock = NSLock()
  private var payload: Payload

  init(initial: Payload) {
    self.payload = initial
  }

  func setPayload(_ next: Payload) {
    lock.withLock {
      payload = next
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let body = request.httpBody else {
      throw URLError(.badURL)
    }
    let jsonObject = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let method = jsonObject?["method"] as? String ?? ""
    let snapshot = lock.withLock { payload }

    let responseJSON: String
    switch method {
    case "session-get":
      responseJSON = """
        {"result":"success","arguments":{
          "version":"4.0.6",
          "dht-enabled":false,
          "pex-enabled":false,
          "lpd-enabled":false,
          "download-dir":"/downloads"
        }}
        """
    case "session-stats":
      responseJSON = """
        {"result":"success","arguments":{
          "activeTorrentCount":\(snapshot.torrentCount),
          "downloadSpeed":0,
          "pausedTorrentCount":0,
          "torrentCount":\(snapshot.torrentCount),
          "uploadSpeed":0
        }}
        """
    case "torrent-get":
      let args = jsonObject?["arguments"] as? [String: Any]
      let torrentsBody =
        args?["ids"] == nil ? snapshot.fullTorrentsJSON : snapshot.deltaTorrentsJSON
      responseJSON = """
        {"result":"success","arguments":{
          "torrents":\(torrentsBody),
          "removed":[]
        }}
        """
    default:
      responseJSON = #"{"result":"success","arguments":{}}"#
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": snapshot.sessionID]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data(responseJSON.utf8), response)
  }
}

@Suite("Issue #266 Search Indexing & Delta Rebind Tests")
@MainActor
struct Issue266SearchAndDeltaAppStateTests {
  private static func makeHash(_ seed: Int) -> String {
    String(format: "%040x", seed)
  }

  private static func makeTorrent(
    index: Int,
    name: String? = nil,
    downloadDir: String = "/Volumes/Archive",
    labels: [String] = ["pt", "hd"],
    rateUpload: Int64 = 0
  ) -> Torrent {
    Torrent(
      id: TorrentID(makeHash(index)),
      transmissionID: index,
      name: name ?? "Release.\(index).Ubuntu.ISO",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_048_576,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: rateUpload,
      uploadRatio: 1.5,
      uploadedEver: 1_572_864,
      downloadedEver: 1_048_576,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      labels: labels
    )
  }

  private static func makeLibrary(count: Int) -> [Torrent] {
    (1...count).map { index in
      if index == count {
        return makeTorrent(
          index: index,
          name: "Caf\u{00E9} \u{7535}\u{5F71} Target-\(count)",
          downloadDir: "/Volumes/Special/Archive",
          labels: ["ＡＢＣ", "VIP"]
        )
      }
      return makeTorrent(index: index)
    }
  }

  private static func torrentJSON(id: Int, name: String, rateUpload: Int) -> String {
    """
    {
      "id": \(id),
      "hashString": "\(makeHash(id))",
      "name": "\(name)",
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": \(rateUpload),
      "uploadRatio": 1.0,
      "uploadedEver": 1024,
      "downloadedEver": 1024,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1700000000
    }
    """
  }

  @Test("PreparedQuery matches legacy matches() across 1k and 10k rows and edge queries")
  func preparedQueryParity() {
    let locale = Locale(identifier: "en")
    let queries = [
      "",
      "   \t\n  ",
      "cafe target-1000",
      "  CAFE   archive   abc  ",
      "\u{7535}\u{5F71} vip",
      "cafe\u{0000}vip",
      "target-1000 missingtoken",
    ]

    for count in [1_000, 10_000] {
      let library = Self.makeLibrary(count: count)
      var index = TorrentSearchIndex(localeIdentifier: "en")
      index.rebuild(from: library, localeIdentifier: "en")

      for rawQuery in queries {
        let prepared = TorrentSearchIndex.prepareQuery(rawQuery, locale: locale)
        let rawTrimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = TorrentSearchIndex.normalizeQuery(rawTrimmed, locale: locale)

        if rawTrimmed.isEmpty {
          #expect(prepared.isEmpty)
        }

        let preparedMatches = library.filter {
          index.matches(torrent: $0, preparedQuery: prepared)
        }.map(\.id)
        let legacyMatches = library.filter {
          index.matches(
            torrent: $0,
            normalizedQuery: normalized,
            rawTrimmedQuery: rawTrimmed,
            locale: locale
          )
        }.map(\.id)

        #expect(preparedMatches == legacyMatches, "Mismatch at \(count) rows for '\(rawQuery)'")
      }
    }
  }

  @Test("Full sync with active search query builds TorrentSearchIndex once at 1k and 10k rows")
  func singlePassSearchIndexingAfterFullSync() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue266-single-pass-search"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    L10n.withLanguageMode(.english) {
      let state = AppState(userDefaults: defaults, autoStartPolling: false)
      state.searchQuery = "cafe vip target"

      for count in [1_000, 10_000] {
        let library = Self.makeLibrary(count: count)
        let targetID = TorrentID(Self.makeHash(count))
        let buildsBefore = state.searchIndexFullRebuildCountForTesting

        // Simulate full sync replacement while search query is active.
        state.torrents = library
        #expect(state.hasFilteredTorrents)
        #expect(state.searchIndexEntryCountForTesting == count)
        #expect(state.searchIndexFullRebuildCountForTesting == buildsBefore + 1)

        // Accessing filteredTorrents immediately after must reuse the already-built index.
        let filtered = state.filteredTorrents
        #expect(filtered.map(\.id) == [targetID])
        #expect(state.searchIndexFullRebuildCountForTesting == buildsBefore + 1)

        // Selected item visibility with active query remains consistent.
        state.selectedTorrentIDs = [targetID]
        #expect(state.hasSelectedTorrents)
        #expect(state.searchIndexFullRebuildCountForTesting == buildsBefore + 1)
      }

      // Clearing search query keeps subsequent full sync lazy (no index rebuild).
      state.searchQuery = ""
      let buildsBeforeEmpty = state.searchIndexFullRebuildCountForTesting
      state.torrents = Self.makeLibrary(count: 1_000)
      #expect(state.searchIndexEntryCountForTesting == 0)
      #expect(state.searchIndexFullRebuildCountForTesting == buildsBeforeEmpty)
    }
  }

  @Test("AppState sparse delta refresh keeps rebound index valid and search single-pass")
  func appStateSparseDeltaAndFullSyncRefresh() async throws {
    let count = 1_000
    let fullJSON =
      "["
      + (1...count).map { index in
        Self.torrentJSON(
          id: index,
          name: index == count ? "Target Release" : "Library Item \(index)",
          rateUpload: 0
        )
      }.joined(separator: ",")
      + "]"
    let initialDelta = Self.torrentJSON(id: count, name: "Target Release", rateUpload: 1_024)
    let transport = Issue266MockTransport(
      initial: .init(
        deltaTorrentsJSON: "[\(initialDelta)]",
        fullTorrentsJSON: fullJSON,
        torrentCount: count
      )
    )

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue266-refresh-lifecycle"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.torrents.count == count)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // Consecutive sparse active delta ticks preserve a valid rebound identity index.
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.last?.rateUpload == 1_024)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    let tick2Delta = Self.torrentJSON(id: count, name: "Target Release", rateUpload: 8_192)
    transport.setPayload(
      .init(
        deltaTorrentsJSON: "[\(tick2Delta)]",
        fullTorrentsJSON: fullJSON,
        torrentCount: count
      )
    )
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.last?.rateUpload == 8_192)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // Full sync with active search query folds the library once.
    state.searchQuery = "target release"
    _ = state.filteredTorrents
    let buildsBeforeFull = state.searchIndexFullRebuildCountForTesting
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.hasFilteredTorrents)
    #expect(state.searchIndexFullRebuildCountForTesting == buildsBeforeFull + 1)
    #expect(state.filteredTorrents.map(\.id) == [TorrentID(Self.makeHash(count))])
    #expect(state.searchIndexFullRebuildCountForTesting == buildsBeforeFull + 1)
  }
}
