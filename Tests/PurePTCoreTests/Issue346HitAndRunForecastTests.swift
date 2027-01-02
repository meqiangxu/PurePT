import Foundation
import PurePTCore
import Testing

@Suite("Issue #346 Hit & Run Forecast")
struct Issue346HitAndRunForecastTests {
  private let serverA = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
  private let serverB = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()

  private func makeCalendar(timeZoneID: String) throws -> Calendar {
    let timeZone = try #require(TimeZone(identifier: timeZoneID))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar
  }

  private func makeDate(
    year: Int,
    month: Int,
    day: Int,
    hour: Int,
    minute: Int = 0,
    calendar: Calendar
  ) throws -> Date {
    let components = DateComponents(
      calendar: calendar,
      timeZone: calendar.timeZone,
      year: year,
      month: month,
      day: day,
      hour: hour,
      minute: minute
    )
    return try #require(calendar.date(from: components))
  }

  private func makeTorrent(
    hash: String,
    name: String,
    status: TorrentStatus = .seed,
    percentDone: Double = 1.0,
    totalSize: Int64 = 10_000_000_000,
    uploadRatio: Double = 0.25,
    secondsSeeding: Int64 = 0,
    isPrivate: Bool = true,
    trackerAnnounce: String = "https://tracker.example.org/announce/secretpasskey12345"
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: percentDone >= 1.0 ? 0 : totalSize / 2,
      rateDownload: 0,
      rateUpload: status == .seed ? 1_024 : 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * max(0, uploadRatio)),
      downloadedEver: percentDone >= 1.0 ? totalSize : totalSize / 2,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data/media",
      addedDate: 1_700_000_000,
      trackerStats: [TrackerStat(id: 0, announce: trackerAnnounce)],
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding
    )
  }

  @Test("Groups tasks across midnight into today, tomorrow, next seven days, and unknown")
  func groupsAcrossMidnight() throws {
    let calendar = try makeCalendar(timeZoneID: "UTC")
    let now = try makeDate(year: 2027, month: 3, day: 10, hour: 23, minute: 0, calendar: calendar)
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )

    let todayTorrent = makeTorrent(
      hash: "0000000000000000000000000000000000000001",
      name: "Finishes Tonight",
      secondsSeeding: 71 * 3_600 + 1_800
    )
    let tomorrowTorrent = makeTorrent(
      hash: "0000000000000000000000000000000000000002",
      name: "Finishes Tomorrow",
      secondsSeeding: 70 * 3_600
    )
    let weekTorrent = makeTorrent(
      hash: "0000000000000000000000000000000000000003",
      name: "Finishes In 3 Days",
      secondsSeeding: 0
    )
    let satisfiedTorrent = makeTorrent(
      hash: "0000000000000000000000000000000000000004",
      name: "Already Satisfied",
      uploadRatio: 1.2,
      secondsSeeding: 10 * 3_600
    )

    let inputs = [todayTorrent, tomorrowTorrent, weekTorrent, satisfiedTorrent].map {
      HitAndRunForecastTaskInput(
        torrent: $0,
        serverID: serverA,
        serverName: "Alpha",
        observedAt: now
      )
    }

    let snapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: policy,
      now: now,
      calendar: calendar
    )

    #expect(snapshot.isPolicyEnabled)
    #expect(snapshot.totalCount == 3)
    #expect(snapshot.group(for: .today)?.items.map(\.torrentName) == ["Finishes Tonight"])
    #expect(snapshot.group(for: .tomorrow)?.items.map(\.torrentName) == ["Finishes Tomorrow"])
    #expect(snapshot.group(for: .nextSevenDays)?.items.map(\.torrentName) == ["Finishes In 3 Days"])
    #expect(snapshot.group(for: .unknown)?.items.isEmpty == true)

    // Cross-check every forecasted item matches HitAndRunPolicy.evaluate directly.
    for item in snapshot.allItems {
      let source = try #require(inputs.first { $0.torrent.id == item.torrentID }?.torrent)
      #expect(item.evaluation == policy.evaluate(for: source))
      #expect(item.siteHost == "tracker.example.org")
      #expect(item.siteHost?.contains("secretpasskey12345") == false)
    }
  }

  @Test("Respects DST spring-forward and fall-back boundaries with fixed clock")
  func respectsDSTAndTimezoneChanges() throws {
    let nyCalendar = try makeCalendar(timeZoneID: "America/New_York")
    // Spring-forward: 2027-03-14 skips 02:00 -> 03:00 (23-hour day).
    let springNow = try makeDate(
      year: 2027,
      month: 3,
      day: 14,
      hour: 0,
      minute: 30,
      calendar: nyCalendar
    )
    let rule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 23,
      targetRatio: nil,
      conditionMode: .either
    )
    let policy = HitAndRunPolicy(isEnabled: true, defaultRule: rule)

    // 22h30m remaining from 00:30 EDT-transition day lands at 00:00 March 15 (tomorrow).
    let torrent = makeTorrent(
      hash: "0000000000000000000000000000000000000010",
      name: "DST Boundary",
      secondsSeeding: 1_800
    )
    let inputs = [
      HitAndRunForecastTaskInput(
        torrent: torrent,
        serverID: serverA,
        serverName: "NYC",
        observedAt: springNow
      )
    ]

    let nySnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: policy,
      now: springNow,
      calendar: nyCalendar
    )
    #expect(nySnapshot.group(for: .tomorrow)?.items.count == 1)

    // Same instant viewed in Tokyo is already afternoon of March 14; +22.5h lands on March 15.
    let tokyoCalendar = try makeCalendar(timeZoneID: "Asia/Tokyo")
    let tokyoSnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: policy,
      now: springNow,
      calendar: tokyoCalendar
    )
    #expect(tokyoSnapshot.timeZoneIdentifier == "Asia/Tokyo")
    #expect(tokyoSnapshot.group(for: .tomorrow)?.items.count == 1)

    // Fall-back: 2027-11-07 repeats 01:00 (25-hour day); 24h remaining still lands on Nov 7.
    let fallNow = try makeDate(
      year: 2027,
      month: 11,
      day: 7,
      hour: 0,
      minute: 30,
      calendar: nyCalendar
    )
    let fallPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 24,
        targetRatio: nil,
        conditionMode: .either
      )
    )
    let fallTorrent = makeTorrent(
      hash: "0000000000000000000000000000000000000011",
      name: "Fall Back",
      secondsSeeding: 0
    )
    let fallSnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: [
        HitAndRunForecastTaskInput(
          torrent: fallTorrent,
          serverID: serverA,
          serverName: "NYC",
          observedAt: fallNow
        )
      ],
      policy: fallPolicy,
      now: fallNow,
      calendar: nyCalendar
    )
    #expect(fallSnapshot.group(for: .today)?.items.count == 1)
  }

  @Test("Handles AND/OR rules, ratio-only targets, paused, incomplete, and stale telemetry")
  func handlesUncertaintyCases() throws {
    let calendar = try makeCalendar(timeZoneID: "UTC")
    let now = try makeDate(year: 2027, month: 4, day: 1, hour: 12, calendar: calendar)

    let ratioOnlyOverride = TrackerHitAndRunOverride(
      trackerHost: "ratio-only.example",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: nil,
        targetRatio: 2.0,
        conditionMode: .either
      )
    )
    let andOverride = TrackerHitAndRunOverride(
      trackerHost: "and-rule.example",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 24,
        targetRatio: 1.5,
        conditionMode: .both
      )
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 24,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      trackerOverrides: [ratioOnlyOverride, andOverride]
    )

    let ratioOnly = makeTorrent(
      hash: "0000000000000000000000000000000000000020",
      name: "Ratio Only",
      uploadRatio: 0.4,
      secondsSeeding: 5 * 3_600,
      trackerAnnounce: "https://ratio-only.example/announce"
    )
    let andUnmetRatio = makeTorrent(
      hash: "0000000000000000000000000000000000000021",
      name: "AND Unmet Ratio",
      uploadRatio: 0.8,
      secondsSeeding: 20 * 3_600,
      trackerAnnounce: "https://and-rule.example/announce"
    )
    let andMetRatio = makeTorrent(
      hash: "0000000000000000000000000000000000000022",
      name: "AND Met Ratio",
      uploadRatio: 1.6,
      secondsSeeding: 20 * 3_600,
      trackerAnnounce: "https://and-rule.example/announce"
    )
    let paused = makeTorrent(
      hash: "0000000000000000000000000000000000000023",
      name: "Paused Task",
      status: .stopped,
      secondsSeeding: 20 * 3_600
    )
    let incomplete = makeTorrent(
      hash: "0000000000000000000000000000000000000024",
      name: "Incomplete Task",
      status: .download,
      percentDone: 0.5
    )
    let stale = makeTorrent(
      hash: "0000000000000000000000000000000000000025",
      name: "Stale Task",
      secondsSeeding: 20 * 3_600
    )
    let queued = makeTorrent(
      hash: "0000000000000000000000000000000000000026",
      name: "Queued Task",
      status: .seedWait,
      secondsSeeding: 20 * 3_600
    )

    let inputs: [HitAndRunForecastTaskInput] = [
      .init(torrent: ratioOnly, serverID: serverA, serverName: "A", observedAt: now),
      .init(torrent: andUnmetRatio, serverID: serverA, serverName: "A", observedAt: now),
      .init(torrent: andMetRatio, serverID: serverA, serverName: "A", observedAt: now),
      .init(torrent: paused, serverID: serverA, serverName: "A", observedAt: now),
      .init(torrent: incomplete, serverID: serverA, serverName: "A", observedAt: now),
      .init(
        torrent: stale,
        serverID: serverB,
        serverName: "B",
        observedAt: now.addingTimeInterval(-900)
      ),
      .init(torrent: queued, serverID: serverA, serverName: "A", observedAt: now),
    ]

    let snapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: policy,
      now: now,
      calendar: calendar
    )

    #expect(snapshot.group(for: .today)?.items.map(\.torrentName) == ["AND Met Ratio"])

    let unknownItems = try #require(snapshot.group(for: .unknown)?.items)
    let byName = Dictionary(uniqueKeysWithValues: unknownItems.map { ($0.torrentName, $0) })

    #expect(byName["Ratio Only"]?.uncertaintyReasons.contains(.ratioOnlyTarget) == true)
    #expect(byName["Ratio Only"]?.projectedDate == nil)

    #expect(byName["AND Unmet Ratio"]?.uncertaintyReasons.contains(.unmetRequiredRatio) == true)
    #expect(byName["AND Unmet Ratio"]?.projectedDate == nil)

    #expect(byName["Paused Task"]?.uncertaintyReasons.contains(.paused) == true)
    #expect(byName["Paused Task"]?.isPaused == true)

    #expect(byName["Incomplete Task"]?.uncertaintyReasons.contains(.incompleteDownload) == true)

    #expect(byName["Stale Task"]?.uncertaintyReasons.contains(.staleTelemetry) == true)
    #expect(byName["Stale Task"]?.isTelemetryStale == true)
    #expect(byName["Stale Task"]?.serverName == "B")

    #expect(byName["Queued Task"]?.uncertaintyReasons.contains(.queuedToSeed) == true)
  }

  @Test("Separates logical bytes from reclaimable bytes and handles disabled policy")
  func separatesLogicalAndReclaimableBytes() throws {
    let calendar = try makeCalendar(timeZoneID: "UTC")
    let now = try makeDate(year: 2027, month: 4, day: 1, hour: 12, calendar: calendar)
    let torrentA = makeTorrent(
      hash: "0000000000000000000000000000000000000030",
      name: "Shared Cross-Seed",
      totalSize: 20_000_000_000,
      secondsSeeding: 70 * 3_600
    )
    let torrentB = makeTorrent(
      hash: "0000000000000000000000000000000000000031",
      name: "Unverified Reclaim",
      totalSize: 10_000_000_000,
      secondsSeeding: 70 * 3_600
    )

    let inputs = [
      HitAndRunForecastTaskInput(
        torrent: torrentA,
        serverID: serverA,
        serverName: "Primary",
        observedAt: now,
        reclaimableBytes: 4_000_000_000
      ),
      HitAndRunForecastTaskInput(
        torrent: torrentB,
        serverID: serverA,
        serverName: "Primary",
        observedAt: now,
        reclaimableBytes: nil
      ),
    ]

    let enabledSnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: HitAndRunPolicy(isEnabled: true),
      now: now,
      calendar: calendar
    )
    #expect(enabledSnapshot.totalLogicalBytes == 30_000_000_000)
    #expect(enabledSnapshot.totalKnownReclaimableBytes == 4_000_000_000)
    #expect(enabledSnapshot.unverifiedReclaimableCount == 1)

    let disabledSnapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: inputs,
      policy: HitAndRunPolicy(isEnabled: false),
      now: now,
      calendar: calendar
    )
    #expect(!disabledSnapshot.isPolicyEnabled)
    #expect(disabledSnapshot.totalCount == 0)
  }

  @Test("Marks duration beyond seven days as unknown with beyondHorizon reason")
  func marksBeyondHorizon() throws {
    let calendar = try makeCalendar(timeZoneID: "UTC")
    let now = try makeDate(year: 2027, month: 4, day: 1, hour: 12, calendar: calendar)
    let longPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 240,
        targetRatio: nil,
        conditionMode: .either
      )
    )
    let torrent = makeTorrent(
      hash: "0000000000000000000000000000000000000040",
      name: "Ten Day Seed",
      secondsSeeding: 0
    )
    let snapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: [
        HitAndRunForecastTaskInput(
          torrent: torrent,
          serverID: serverA,
          serverName: "Primary",
          observedAt: now
        )
      ],
      policy: longPolicy,
      now: now,
      calendar: calendar
    )
    let item = try #require(snapshot.group(for: .unknown)?.items.first)
    #expect(item.uncertaintyReasons.contains(.beyondHorizon))
    #expect(item.projectedDate != nil)
  }

  @Test("Disambiguates duplicate infohash rows by transmissionID and flags unavailable snapshots")
  func disambiguatesDuplicateHashesAndUnavailableSnapshots() throws {
    let calendar = try makeCalendar(timeZoneID: "UTC")
    let now = try makeDate(year: 2027, month: 4, day: 1, hour: 12, calendar: calendar)
    let sharedHash = "0000000000000000000000000000000000000050"

    let first = Torrent(
      id: TorrentID(sharedHash),
      transmissionID: 1,
      name: "Dup Row 1",
      status: .seed,
      percentDone: 1.0,
      totalSize: 5_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 1_000,
      uploadRatio: 0.2,
      uploadedEver: 1_000_000_000,
      downloadedEver: 5_000_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: [TrackerStat(id: 0, announce: "https://tracker.example.org/announce")],
      isPrivate: true,
      secondsSeeding: 70 * 3_600
    )
    let second = Torrent(
      id: TorrentID(sharedHash),
      transmissionID: 2,
      name: "Dup Row 2",
      status: .seed,
      percentDone: 1.0,
      totalSize: 5_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 1_000,
      uploadRatio: 0.2,
      uploadedEver: 1_000_000_000,
      downloadedEver: 5_000_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: [TrackerStat(id: 0, announce: "https://tracker.example.org/announce")],
      isPrivate: true,
      secondsSeeding: 70 * 3_600
    )
    let unavailable = makeTorrent(
      hash: "0000000000000000000000000000000000000051",
      name: "Incomplete Summary"
    )

    let snapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: [
        .init(torrent: first, serverID: serverA, serverName: "A", observedAt: now),
        .init(torrent: second, serverID: serverA, serverName: "A", observedAt: now),
        .init(
          torrent: unavailable,
          serverID: serverB,
          serverName: "B",
          observedAt: now,
          hasUnavailableSnapshot: true
        ),
      ],
      policy: HitAndRunPolicy(isEnabled: true),
      now: now,
      calendar: calendar
    )

    let todayIDs = Set(snapshot.group(for: .today)?.items.map(\.id) ?? [])
    #expect(todayIDs.count == 2)
    let unknownItem = try #require(snapshot.group(for: .unknown)?.items.first)
    #expect(unknownItem.uncertaintyReasons.contains(.unavailableSnapshot))
    #expect(unknownItem.projectedDate == nil)
  }

  @Test("Ignores stale precomputed evaluations whose seeding time, ratio, or completion differ")
  func ignoresStalePrecomputedEvaluations() throws {
    let calendar = try makeCalendar(timeZoneID: "UTC")
    let now = try makeDate(year: 2027, month: 4, day: 1, hour: 12, calendar: calendar)
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )
    let staleTorrent = makeTorrent(
      hash: "0000000000000000000000000000000000000060",
      name: "Stale Cache",
      uploadRatio: 0.2,
      secondsSeeding: 70 * 3_600
    )
    let freshSnapshot = makeTorrent(
      hash: "0000000000000000000000000000000000000060",
      name: "Fresh Torrent",
      uploadRatio: 0.2,
      secondsSeeding: 71 * 3_600
    )
    let staleEvaluation = policy.evaluate(for: staleTorrent)

    let snapshot = HitAndRunForecastPlanner.buildForecast(
      inputs: [
        .init(
          torrent: freshSnapshot,
          serverID: serverA,
          serverName: "A",
          observedAt: now
        )
      ],
      policy: policy,
      precomputedEvaluations: [freshSnapshot.id: staleEvaluation],
      now: now,
      calendar: calendar
    )
    let item = try #require(snapshot.group(for: .today)?.items.first)
    #expect(item.remainingSeedSeconds == 3_600)
  }
}
