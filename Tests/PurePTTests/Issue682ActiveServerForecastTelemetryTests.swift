import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #682 Active-Server Forecast Telemetry Evidence")
struct Issue682ActiveServerForecastTelemetryTests {
  private static let referenceNow = Date(timeIntervalSince1970: 1_800_000_000)

  private static var utcCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    return calendar
  }

  private func decodeTransmissionTorrent(
    hash: String,
    name: String,
    secondsSeeding: Int64?,
    uploadRatio: Double? = 0.2
  ) throws -> Torrent {
    var payload: [String: Any] = [
      "id": 1,
      "hashString": hash,
      "name": name,
      "status": TorrentStatus.seed.rawValue,
      "percentDone": 1.0,
      "totalSize": 5_000_000_000,
      "sizeWhenDone": 5_000_000_000,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 512,
      "uploadedEver": 1_000_000_000,
      "downloadedEver": 5_000_000_000,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1_700_000_000,
      "isPrivate": true,
      "trackerStats": [
        [
          "id": 0,
          "announce": "https://tracker.example.org/announce",
        ]
      ],
    ]
    if let secondsSeeding {
      payload["secondsSeeding"] = secondsSeeding
    }
    if let uploadRatio {
      payload["uploadRatio"] = uploadRatio
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return try JSONDecoder().decode(Torrent.self, from: data)
  }

  private func makeAppState(
    scope: String,
    defaultRule: HitAndRunRule,
    torrents: [Torrent]
  ) throws -> (AppState, (defaults: UserDefaults, suiteName: String)) {
    let isolated = try TestUserDefaults.makeIsolated(scope: scope)
    let appState = AppState(userDefaults: isolated.defaults, autoStartPolling: false)
    appState.connectionState = .connected
    appState.lastUpdatedAt = Self.referenceNow
    appState.lastSuccessfulSyncAt = Self.referenceNow
    appState.hitAndRunPolicy = HitAndRunPolicy(isEnabled: true, defaultRule: defaultRule)
    appState.torrents = torrents
    return (appState, isolated)
  }

  private func item(
    for torrentID: TorrentID,
    in snapshot: HitAndRunForecastSnapshot
  ) -> HitAndRunForecastItem? {
    for group in snapshot.groups {
      if let found = group.items.first(where: { $0.torrentID == torrentID }) {
        return found
      }
    }
    return nil
  }

  @Test("Duration rule marks missing seed time unavailable and projects only measured zero")
  func durationRuleMissingVsMeasuredZero() throws {
    let missingSeed = try decodeTransmissionTorrent(
      hash: "1111111111111111111111111111111111111111",
      name: "Missing Seed Time",
      secondsSeeding: nil
    )
    let measuredZero = try decodeTransmissionTorrent(
      hash: "2222222222222222222222222222222222222222",
      name: "Measured Zero Seed Time",
      secondsSeeding: 0
    )

    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 24,
      targetRatio: nil,
      conditionMode: .either
    )
    let (appState, isolated) = try makeAppState(
      scope: "issue682-duration",
      defaultRule: rule,
      torrents: [missingSeed, measuredZero]
    )
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let snapshot = appState.buildHitAndRunForecastSnapshot(
      now: Self.referenceNow,
      calendar: Self.utcCalendar
    )

    let missingItem = try #require(item(for: missingSeed.id, in: snapshot))
    #expect(missingItem.bucket == .unknown)
    #expect(missingItem.projectedDate == nil)
    #expect(missingItem.uncertaintyReasons.contains(.unavailableSnapshot))

    let zeroItem = try #require(item(for: measuredZero.id, in: snapshot))
    #expect(zeroItem.bucket == .tomorrow)
    #expect(zeroItem.projectedDate == Self.referenceNow.addingTimeInterval(24 * 3_600))
    #expect(!zeroItem.uncertaintyReasons.contains(.unavailableSnapshot))
  }

  @Test("Duration-only rule still projects when only unrequired ratio is missing")
  func durationOnlyRuleIgnoresMissingRatio() throws {
    let missingRatio = try decodeTransmissionTorrent(
      hash: "3333333333333333333333333333333333333333",
      name: "Measured Zero Missing Ratio",
      secondsSeeding: 0,
      uploadRatio: nil
    )

    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 24,
      targetRatio: nil,
      conditionMode: .either
    )
    let (appState, isolated) = try makeAppState(
      scope: "issue682-duration-no-ratio",
      defaultRule: rule,
      torrents: [missingRatio]
    )
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let snapshot = appState.buildHitAndRunForecastSnapshot(
      now: Self.referenceNow,
      calendar: Self.utcCalendar
    )

    let forecastItem = try #require(item(for: missingRatio.id, in: snapshot))
    #expect(forecastItem.bucket == .tomorrow)
    #expect(forecastItem.projectedDate == Self.referenceNow.addingTimeInterval(24 * 3_600))
    #expect(!forecastItem.uncertaintyReasons.contains(.unavailableSnapshot))
  }

  @Test("Both-condition rule requires both seed time and ratio evidence before projecting")
  func bothRuleRequiresBothMeasurements() throws {
    let missingSeed = try decodeTransmissionTorrent(
      hash: "4444444444444444444444444444444444444444",
      name: "Both Missing Seed",
      secondsSeeding: nil,
      uploadRatio: 2.0
    )
    let missingRatio = try decodeTransmissionTorrent(
      hash: "5555555555555555555555555555555555555555",
      name: "Both Missing Ratio",
      secondsSeeding: 0,
      uploadRatio: nil
    )
    let measuredBoth = try decodeTransmissionTorrent(
      hash: "6666666666666666666666666666666666666666",
      name: "Both Measured",
      secondsSeeding: 0,
      uploadRatio: 2.0
    )

    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 24,
      targetRatio: 1.0,
      conditionMode: .both
    )
    let (appState, isolated) = try makeAppState(
      scope: "issue682-both",
      defaultRule: rule,
      torrents: [missingSeed, missingRatio, measuredBoth]
    )
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let snapshot = appState.buildHitAndRunForecastSnapshot(
      now: Self.referenceNow,
      calendar: Self.utcCalendar
    )

    let missingSeedItem = try #require(item(for: missingSeed.id, in: snapshot))
    #expect(missingSeedItem.bucket == .unknown)
    #expect(missingSeedItem.projectedDate == nil)
    #expect(missingSeedItem.uncertaintyReasons.contains(.unavailableSnapshot))

    let missingRatioItem = try #require(item(for: missingRatio.id, in: snapshot))
    #expect(missingRatioItem.bucket == .unknown)
    #expect(missingRatioItem.projectedDate == nil)
    #expect(missingRatioItem.uncertaintyReasons.contains(.unavailableSnapshot))
    #expect(!missingRatioItem.uncertaintyReasons.contains(.unmetRequiredRatio))

    let measuredItem = try #require(item(for: measuredBoth.id, in: snapshot))
    #expect(measuredItem.bucket == .tomorrow)
    #expect(measuredItem.projectedDate == Self.referenceNow.addingTimeInterval(24 * 3_600))
    #expect(!measuredItem.uncertaintyReasons.contains(.unavailableSnapshot))
  }

  @Test("Ratio-only rule marks missing ratio unavailable instead of ratioOnlyTarget")
  func ratioOnlyRuleRequiresRatioEvidence() throws {
    let missingRatio = try decodeTransmissionTorrent(
      hash: "7777777777777777777777777777777777777777",
      name: "Ratio Missing",
      secondsSeeding: 3_600,
      uploadRatio: nil
    )
    let measuredRatio = try decodeTransmissionTorrent(
      hash: "8888888888888888888888888888888888888888",
      name: "Ratio Measured",
      secondsSeeding: 3_600,
      uploadRatio: 0.4
    )

    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: nil,
      targetRatio: 1.0,
      conditionMode: .either
    )
    let (appState, isolated) = try makeAppState(
      scope: "issue682-ratio-only",
      defaultRule: rule,
      torrents: [missingRatio, measuredRatio]
    )
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let snapshot = appState.buildHitAndRunForecastSnapshot(
      now: Self.referenceNow,
      calendar: Self.utcCalendar
    )

    let missingItem = try #require(item(for: missingRatio.id, in: snapshot))
    #expect(missingItem.bucket == .unknown)
    #expect(missingItem.projectedDate == nil)
    #expect(missingItem.uncertaintyReasons.contains(.unavailableSnapshot))
    #expect(!missingItem.uncertaintyReasons.contains(.ratioOnlyTarget))

    let measuredItem = try #require(item(for: measuredRatio.id, in: snapshot))
    #expect(measuredItem.bucket == .unknown)
    #expect(measuredItem.projectedDate == nil)
    #expect(measuredItem.uncertaintyReasons.contains(.ratioOnlyTarget))
    #expect(!measuredItem.uncertaintyReasons.contains(.unavailableSnapshot))
  }

  @Test("Either-condition rule marks missing seed time or ratio unavailable when unmet")
  func eitherRuleRequiresMeasurementsWhenProtected() throws {
    let missingSeedUnmetRatio = try decodeTransmissionTorrent(
      hash: "9999999999999999999999999999999999999999",
      name: "Either Missing Seed",
      secondsSeeding: nil,
      uploadRatio: 0.2
    )
    let missingRatioZeroSeed = try decodeTransmissionTorrent(
      hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      name: "Either Missing Ratio",
      secondsSeeding: 0,
      uploadRatio: nil
    )
    let missingSeedMetRatio = try decodeTransmissionTorrent(
      hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      name: "Either Satisfied By Ratio",
      secondsSeeding: nil,
      uploadRatio: 1.5
    )

    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 24,
      targetRatio: 1.0,
      conditionMode: .either
    )
    let (appState, isolated) = try makeAppState(
      scope: "issue682-either",
      defaultRule: rule,
      torrents: [missingSeedUnmetRatio, missingRatioZeroSeed, missingSeedMetRatio]
    )
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let snapshot = appState.buildHitAndRunForecastSnapshot(
      now: Self.referenceNow,
      calendar: Self.utcCalendar
    )

    let missingSeedItem = try #require(item(for: missingSeedUnmetRatio.id, in: snapshot))
    #expect(missingSeedItem.bucket == .unknown)
    #expect(missingSeedItem.projectedDate == nil)
    #expect(missingSeedItem.uncertaintyReasons.contains(.unavailableSnapshot))

    let missingRatioItem = try #require(item(for: missingRatioZeroSeed.id, in: snapshot))
    #expect(missingRatioItem.bucket == .unknown)
    #expect(missingRatioItem.projectedDate == nil)
    #expect(missingRatioItem.uncertaintyReasons.contains(.unavailableSnapshot))

    // Measured ratio already meets the .either rule, so the torrent is satisfied and excluded.
    #expect(item(for: missingSeedMetRatio.id, in: snapshot) == nil)
  }
}
