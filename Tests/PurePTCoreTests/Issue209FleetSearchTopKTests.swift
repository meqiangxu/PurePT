import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #209 FleetSearchEngine bounded top-K parity")
struct Issue209FleetSearchTopKTests {
  private static func referenceCompare(
    _ lhs: FleetSearchMatch,
    _ rhs: FleetSearchMatch
  ) -> Bool {
    if lhs.score != rhs.score {
      return lhs.score > rhs.score
    }
    if lhs.torrent.isActive != rhs.torrent.isActive {
      return lhs.torrent.isActive && !rhs.torrent.isActive
    }
    let nameOrder = lhs.torrent.name.localizedStandardCompare(rhs.torrent.name)
    if nameOrder != .orderedSame {
      return nameOrder == .orderedAscending
    }
    let serverOrder = lhs.profileName.localizedStandardCompare(rhs.profileName)
    if serverOrder != .orderedSame {
      return serverOrder == .orderedAscending
    }
    return lhs.id < rhs.id
  }

  private static func referenceSearch(
    query: String,
    in snapshots: [FleetServerSnapshot],
    serverFilterID: UUID? = nil,
    errorsOnly: Bool = false,
    limit: Int = 50,
    locale: Locale = Locale(identifier: "en_US")
  ) -> [FleetSearchMatch] {
    guard limit > 0 else { return [] }
    let tokens =
      query
      .components(separatedBy: .whitespacesAndNewlines)
      .map {
        FleetSearchEngine.fold($0.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
      }
      .filter { !$0.isEmpty }

    var matches: [FleetSearchMatch] = []
    for snapshot in snapshots {
      if let serverFilterID, snapshot.id != serverFilterID {
        continue
      }
      for torrent in snapshot.torrentSummaries {
        if errorsOnly && !torrent.hasError {
          continue
        }
        if tokens.isEmpty {
          let score = (torrent.hasError ? 200 : 0) + (torrent.isActive ? 100 : 0)
          matches.append(
            FleetSearchMatch(
              profileID: snapshot.id,
              profileName: snapshot.profileName,
              torrent: torrent,
              matchedField: torrent.hasError ? .error : .name,
              score: score
            )
          )
        } else {
          let lowerName = FleetSearchEngine.fold(torrent.name, locale: locale)
          let lowerHosts = torrent.allTrackerHosts.map {
            FleetSearchEngine.fold($0, locale: locale)
          }
          let lowerLabels = torrent.labels.map { FleetSearchEngine.fold($0, locale: locale) }
          let lowerError =
            torrent.redactedErrorMessage.map { FleetSearchEngine.fold($0, locale: locale) } ?? ""
          var total = 0
          var bestField: FleetSearchMatchedField?
          var matchedAll = true

          for token in tokens {
            let tokenScore: Int
            let field: FleetSearchMatchedField
            if lowerName == token {
              tokenScore = 1000
              field = .name
            } else if lowerName.hasPrefix(token) {
              tokenScore = 800
              field = .name
            } else if lowerName.contains(token) {
              tokenScore = 600
              field = .name
            } else if lowerHosts.contains(where: { $0.contains(token) }) {
              tokenScore = 400
              field = .tracker
            } else if lowerLabels.contains(where: { $0.contains(token) }) {
              tokenScore = 300
              field = .label
            } else if !lowerError.isEmpty && lowerError.contains(token) {
              tokenScore = 200
              field = .error
            } else {
              matchedAll = false
              break
            }
            total += tokenScore
            if let existing = bestField {
              let order: [FleetSearchMatchedField: Int] = [
                .name: 0, .tracker: 1, .label: 2, .error: 3,
              ]
              if (order[field] ?? 9) < (order[existing] ?? 9) {
                bestField = field
              }
            } else {
              bestField = field
            }
          }

          if matchedAll, let bestField {
            matches.append(
              FleetSearchMatch(
                profileID: snapshot.id,
                profileName: snapshot.profileName,
                torrent: torrent,
                matchedField: bestField,
                score: total
              )
            )
          }
        }
      }
    }

    matches.sort(by: referenceCompare)
    return Array(matches.prefix(limit))
  }

  private static func makeFixtureSnapshots() -> (
    snapshots: [FleetServerSnapshot],
    alphaID: UUID,
    betaID: UUID
  ) {
    let alphaID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A") ?? UUID()
    let betaID = UUID(uuidString: "00000000-0000-0000-0000-00000000000B") ?? UUID()

    var alphaSummaries: [FleetTorrentSummary] = []
    var betaSummaries: [FleetTorrentSummary] = []

    for i in 1...120 {
      let n = (i * 37) % 120
      let hasError = (i % 11 == 0)
      let isSeed = (i % 3 != 0)
      let name: String
      switch i % 10 {
      case 0:
        name = "Café.Release.\(n).1080p"
      case 1:
        name = "SameName.Release.1080p"
      default:
        name = "Release.\(n).1080p"
      }
      let labels = (i % 5 == 0) ? ["ＡＢＣ", "Movies"] : ["Movies", "HD"]
      let summary = FleetTorrentSummary(
        id: TorrentID(String(format: "alpha-%04d", i)),
        name: name,
        status: isSeed ? .seed : .stopped,
        percentDone: isSeed ? 1.0 : 0.4,
        totalSize: Int64(i) * 1_000_000,
        rateDownload: 0,
        rateUpload: isSeed ? 1024 : 0,
        hasError: hasError,
        redactedErrorMessage: hasError ? "Unregistered tracker error" : nil,
        primaryTrackerHost: "alpha.tracker.org",
        allTrackerHosts: ["alpha.tracker.org"],
        labels: labels
      )
      alphaSummaries.append(summary)
    }

    for i in 1...60 {
      let n = (i * 29) % 60
      let hasError = (i % 9 == 0)
      let isSeed = (i % 4 != 0)
      let name = (i % 6 == 0) ? "SameName.Release.1080p" : "Beta.Release.\(n).720p"
      let summary = FleetTorrentSummary(
        id: TorrentID(String(format: "beta-%04d", i)),
        name: name,
        status: isSeed ? .seed : .stopped,
        percentDone: 1.0,
        totalSize: Int64(i) * 500_000,
        rateDownload: 0,
        rateUpload: isSeed ? 512 : 0,
        hasError: hasError,
        redactedErrorMessage: hasError ? "Timeout contacting tracker" : nil,
        primaryTrackerHost: "beta.tracker.org",
        allTrackerHosts: ["beta.tracker.org"],
        labels: (i % 4 == 0) ? ["ＡＢＣ", "TV"] : ["TV", "HD"]
      )
      betaSummaries.append(summary)
    }

    let alpha = FleetServerSnapshot(
      id: alphaID,
      profileName: "Alpha Seedbox",
      displayAddress: "10.0.0.1:9091",
      engine: .transmission,
      isSelected: true,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 1000,
      activeTorrentCount: alphaSummaries.filter(\.isActive).count,
      totalTorrentCount: alphaSummaries.count,
      errorTorrentCount: alphaSummaries.filter(\.hasError).count,
      isPTSafe: true,
      torrentSummaries: alphaSummaries
    )

    let beta = FleetServerSnapshot(
      id: betaID,
      profileName: "Beta Seedbox",
      displayAddress: "10.0.0.2:9091",
      engine: .qbittorrent,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 500,
      activeTorrentCount: betaSummaries.filter(\.isActive).count,
      totalTorrentCount: betaSummaries.count,
      errorTorrentCount: betaSummaries.filter(\.hasError).count,
      isPTSafe: true,
      torrentSummaries: betaSummaries
    )

    return ([alpha, beta], alphaID, betaID)
  }

  @Test("Top-50 IDs, matched fields, scores, and ties match reference across query types")
  func top50ParityAcrossQueries() {
    let (snapshots, _, betaID) = Self.makeFixtureSnapshots()
    let locale = Locale(identifier: "en_US")
    let cases:
      [(label: String, query: String, serverFilterID: UUID?, errorsOnly: Bool, limit: Int)] = [
        ("empty", "", nil, false, 50),
        ("empty-errors", "", nil, true, 50),
        ("broad", "release", nil, false, 50),
        ("multi-token", "release tracker", nil, false, 50),
        ("multi-token-error", "release unregistered", nil, false, 50),
        ("accented-width", "cafe abc", nil, false, 50),
        ("server-filtered", "release", betaID, false, 50),
        ("server-filtered-empty", "", betaID, false, 50),
        ("exact-ties", "samename.release.1080p", nil, false, 50),
        ("exact-ties-eviction", "samename.release.1080p", nil, false, 10),
        ("no-match", "definitely-no-match-xyz", nil, false, 50),
      ]

    for testCase in cases {
      let actual = FleetSearchEngine.search(
        query: testCase.query,
        in: snapshots,
        serverFilterID: testCase.serverFilterID,
        errorsOnly: testCase.errorsOnly,
        limit: testCase.limit,
        locale: locale
      )
      let expected = Self.referenceSearch(
        query: testCase.query,
        in: snapshots,
        serverFilterID: testCase.serverFilterID,
        errorsOnly: testCase.errorsOnly,
        limit: testCase.limit,
        locale: locale
      )

      let actualSummary = actual.map { "\($0.id)|\($0.matchedField)|\($0.score)" }
      let expectedSummary = expected.map { "\($0.id)|\($0.matchedField)|\($0.score)" }
      #expect(
        actualSummary == expectedSummary,
        "Mismatch for query case '\(testCase.label)'"
      )
    }

    // Exercise profileName and matchID tie-breaking during BoundedMatchHeap eviction.
    let sameServerA = UUID(uuidString: "00000000-0000-0000-0000-00000000001A") ?? UUID()
    let sameServerB = UUID(uuidString: "00000000-0000-0000-0000-00000000001B") ?? UUID()
    let tiedSummaries = (1...8).reversed().map { i in
      FleetTorrentSummary(
        id: TorrentID(String(format: "tie-%02d", i)),
        name: "Identical.Release",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000,
        rateDownload: 0,
        rateUpload: 100,
        hasError: false
      )
    }
    let tiedSnapshots = [
      FleetServerSnapshot(
        id: sameServerB,
        profileName: "SharedName",
        displayAddress: "10.0.0.2:9091",
        engine: .transmission,
        isSelected: false,
        isMonitoringEnabled: true,
        health: .healthy,
        isConnected: true,
        downloadSpeed: 0,
        uploadSpeed: 100,
        activeTorrentCount: tiedSummaries.count,
        totalTorrentCount: tiedSummaries.count,
        errorTorrentCount: 0,
        isPTSafe: true,
        torrentSummaries: tiedSummaries
      ),
      FleetServerSnapshot(
        id: sameServerA,
        profileName: "SharedName",
        displayAddress: "10.0.0.1:9091",
        engine: .transmission,
        isSelected: true,
        isMonitoringEnabled: true,
        health: .healthy,
        isConnected: true,
        downloadSpeed: 0,
        uploadSpeed: 100,
        activeTorrentCount: tiedSummaries.count,
        totalTorrentCount: tiedSummaries.count,
        errorTorrentCount: 0,
        isPTSafe: true,
        torrentSummaries: tiedSummaries
      ),
    ]
    let actualTies = FleetSearchEngine.search(
      query: "identical.release",
      in: tiedSnapshots,
      limit: 5,
      locale: locale
    )
    let expectedTies = Self.referenceSearch(
      query: "identical.release",
      in: tiedSnapshots,
      limit: 5,
      locale: locale
    )
    #expect(
      actualTies.map { "\($0.id)|\($0.matchedField)|\($0.score)" }
        == expectedTies.map { "\($0.id)|\($0.matchedField)|\($0.score)" }
    )
  }

  @Test("Same-hash siblings and localized ties retain input order at the top-50 cutoff")
  func stableTiesAtCutoff() {
    func row(
      id: String, name: String, active: Bool = false, host: String? = nil,
      error: String? = nil, labels: [String] = []
    ) -> FleetTorrentSummary {
      FleetTorrentSummary(
        id: TorrentID(id), name: name, status: .seed, percentDone: 1, totalSize: 1_000,
        rateDownload: 0, rateUpload: active ? 100 : 0, hasError: error != nil,
        redactedErrorMessage: error, primaryTrackerHost: host, labels: labels
      )
    }
    // Distinct Transmission rows can share a hash. Both score 600 for "alpha beta".
    let first = row(id: "shared", name: "Movie", host: "alpha.test", error: "beta")
    let second = row(id: "shared", name: "Movie", error: "timeout", labels: ["alpha", "beta"])
    let higher = (1...49).map {
      row(id: "other-\($0)", name: "Alpha Beta \($0)", active: true, error: "offline")
    }
    // Some system locales compare the accented and full-width spellings both as descending.
    let accented = row(id: "a", name: "Álpha", error: "timeout")
    let wide = row(id: "b", name: "ａｌｐｈａ", error: "timeout")
    for (pair, query) in [
      ([first, second], ""), ([first, second], "alpha beta"),
      ([accented, wide], ""), ([wide, accented], "alp"),
    ] {
      let snapshot = FleetServerSnapshot(
        id: UUID(), profileName: "Local", displayAddress: "localhost", isSelected: true,
        isMonitoringEnabled: true, health: .warning, isConnected: true, downloadSpeed: 0,
        uploadSpeed: 4_900, activeTorrentCount: 49, totalTorrentCount: 51, errorTorrentCount: 51,
        isPTSafe: true, torrentSummaries: pair + higher
      )
      let matches = FleetSearchEngine.search(
        query: query, in: [snapshot], limit: 50, locale: Locale(identifier: "en_US")
      )
      let expected = Self.referenceSearch(query: query, in: [snapshot])
      #expect(matches.last?.torrent == expected.last?.torrent)
      #expect(matches.last?.matchedField == expected.last?.matchedField)
      #expect(matches.map(\.id) == expected.map(\.id))
    }
  }

  @Test("Pre-cancelled task returns empty results immediately")
  func cancelledTaskReturnsEmpty() async {
    let (snapshots, _, _) = Self.makeFixtureSnapshots()
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()

    let task = Task {
      entered.continuation.yield()
      entered.continuation.finish()
      for await _ in release.stream { break }
      return FleetSearchEngine.search(
        query: "release",
        in: snapshots,
        limit: 50,
        locale: Locale(identifier: "en_US")
      )
    }

    for await _ in entered.stream { break }
    task.cancel()
    release.continuation.yield()
    release.continuation.finish()

    let result = await task.value
    #expect(result.isEmpty)
  }
}
