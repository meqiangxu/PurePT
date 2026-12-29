import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class HitAndRunMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []
  private var torrentsPayloadJSON: Data

  init(torrentsJSON: String) {
    self.torrentsPayloadJSON = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
    )
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let torrentsData = lock.withLock { () -> Data in
      recordedCalls.append((method: method, arguments: arguments))
      return torrentsPayloadJSON
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      return (torrentsData, okResponse)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 2,
            "downloadSpeed": 0,
            "pausedTorrentCount": 1,
            "torrentCount": 4,
            "uploadSpeed": 1024,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 4,
              "sessionCount": 1,
              "secondsActive": 100
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 4,
              "sessionCount": 1,
              "secondsActive": 100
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
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/Volumes/PT/Media",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413,
            "seedRatioLimit": 2.0,
            "seedRatioLimited": false,
            "idle-seeding-limit": 30,
            "idle-seeding-limit-enabled": false
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("AppState Hit & Run Guardrails Tests")
@MainActor
struct AppStateHitAndRunTests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "hitAndRun")
  }

  private static let sampleTorrentsJSON = """
    [
      {
        "id": 1,
        "name": "Protected.Movie.2026",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 10000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 512000,
        "uploadRatio": 0.30,
        "uploadedEver": 3000000000,
        "downloadedEver": 10000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1733000000,
        "isPrivate": true,
        "secondsSeeding": 36000,
        "doneDate": 1733005000,
        "seedRatioLimit": 2.0,
        "seedRatioMode": 0,
        "seedIdleLimit": 30,
        "seedIdleMode": 0,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://tracker.example.com/announce?passkey=secret with spaces",
            "host": "",
            "tier": 0
          }
        ]
      },
      {
        "id": 2,
        "name": "Cleared.Archive.2025",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 5000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 128000,
        "uploadRatio": 1.85,
        "uploadedEver": 9250000000,
        "downloadedEver": 5000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1732000000,
        "isPrivate": true,
        "secondsSeeding": 360000,
        "doneDate": 1732005000,
        "seedRatioLimit": 2.0,
        "seedRatioMode": 2,
        "seedIdleLimit": 30,
        "seedIdleMode": 2,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://tracker.example.com/announce?passkey=secret",
            "host": "https://tracker.example.com:443",
            "tier": 0
          }
        ]
      },
      {
        "id": 3,
        "name": "Already.Paused.Protected",
        "status": 0,
        "percentDone": 1.0,
        "totalSize": 4000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 0.10,
        "uploadedEver": 400000000,
        "downloadedEver": 4000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1732500000,
        "isPrivate": true,
        "secondsSeeding": 7200,
        "doneDate": 1732505000,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://tracker.example.com/announce?passkey=secret",
            "host": "https://tracker.example.com:443",
            "tier": 0
          }
        ]
      },
      {
        "id": 4,
        "name": "ZeroByte.Queued.Private",
        "status": 3,
        "percentDone": 0.0,
        "totalSize": 8000000000,
        "leftUntilDone": 8000000000,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": -1.0,
        "uploadedEver": 0,
        "downloadedEver": 0,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/Media",
        "addedDate": 1733100000,
        "isPrivate": true,
        "secondsSeeding": 0,
        "doneDate": 0,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://unparseable.example.org/announce?passkey=never leak me",
            "host": "https://unparseable.example.org/announce?passkey=never leak me",
            "tier": 0
          }
        ]
      }
    ]
    """

  @Test("Policy persists, filters H&R Protected, sorts Seeding Time, and redacts knownTrackerHosts")
  func testPersistenceFilteringSortingAndHostRedaction() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    #expect(state.torrents.count == 4)
    #expect(state.protectedTorrentCount == 2)
    #expect(state.count(for: .hitAndRun) == 2)

    // knownTrackerHosts extracts clean domains and never leaks passkey/query characters
    let hosts = state.knownTrackerHosts
    #expect(hosts == ["tracker.example.com", "unparseable.example.org"])
    for host in hosts {
      #expect(!host.contains("passkey"))
      #expect(!host.contains("/"))
      #expect(!host.contains("?"))
      #expect(!host.contains("="))
    }

    state.selectedFilter = .hitAndRun
    #expect(
      Set(state.filteredTorrents.map(\.id))
        == Set([.fallback(transmissionID: 1), .fallback(transmissionID: 3)])
    )

    state.selectedFilter = .all
    state.sortOption = .seedingTime
    state.sortAscending = false
    #expect(
      state.filteredTorrents.map(\.id) == [
        .fallback(transmissionID: 2),
        .fallback(transmissionID: 1),
        .fallback(transmissionID: 3),
        .fallback(transmissionID: 4),
      ]
    )

    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        trackerHost: "strict.example.org",
        rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
      )
    )

    let reloaded = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(reloaded.hitAndRunPolicy.confirmBeforePausingProtected)
    #expect(reloaded.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(reloaded.hitAndRunPolicy.trackerOverrides.first?.trackerHost == "strict.example.org")
  }

  @Test("upsertTrackerOverride deduplicates IDs and hosts when renaming in either array order")
  func testUpsertTrackerOverrideCollisionInBothOrders() throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: "[]")
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let idA = UUID()
    let idB = UUID()

    // Order 1: [A(alpha), B(beta)] -> edit A's host to beta
    state.hitAndRunPolicy.trackerOverrides = [
      TrackerHitAndRunOverride(id: idA, trackerHost: "alpha.example.org", rule: .defaultPTRule),
      TrackerHitAndRunOverride(id: idB, trackerHost: "beta.example.org", rule: .defaultPTRule),
    ]
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        id: idA,
        trackerHost: "beta.example.org",
        rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 168, targetRatio: nil)
      )
    )
    #expect(state.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].id == idA)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].trackerHost == "beta.example.org")

    // Order 2: [B(beta), A(alpha)] -> edit A's host to beta
    state.hitAndRunPolicy.trackerOverrides = [
      TrackerHitAndRunOverride(id: idB, trackerHost: "beta.example.org", rule: .defaultPTRule),
      TrackerHitAndRunOverride(id: idA, trackerHost: "alpha.example.org", rule: .defaultPTRule),
    ]
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        id: idA,
        trackerHost: "beta.example.org",
        rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 120, targetRatio: nil)
      )
    )
    #expect(state.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].id == idA)
    #expect(state.hitAndRunPolicy.trackerOverrides[0].trackerHost == "beta.example.org")
    #expect(state.hitAndRunPolicy.trackerOverrides[0].rule.minimumSeedHours == 120)
  }

  @Test(
    "Removal guardrail warns on protected torrents but skips 0-byte incomplete when confirm off")
  func testRemovalGuardrailProtectedVsZeroByteIncomplete() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    state.confirmBeforeDelete = false

    // Protected torrent forces sheet
    let protectedTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 1) })
    )
    state.requestRemoveTorrent(protectedTorrent)
    #expect(state.torrentPendingRemoval?.id == .fallback(transmissionID: 1))
    state.torrentPendingRemoval = nil

    // 0-byte incomplete torrent does NOT force warning sheet when confirmBeforeDelete == false
    let zeroByteTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 4) })
    )
    state.requestRemoveTorrent(zeroByteTorrent)
    #expect(state.torrentPendingRemoval == nil)
  }

  @Test("Unreadable tracker links cannot silently bypass pause and removal protection")
  func unreadableTrackerLinks() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true, defaultRule: HitAndRunRule(isEnabled: false),
      trackerOverrides: [TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)]
    )
    let target = try #require(state.torrents.first { $0.id == .fallback(transmissionID: 1) })
    await state.pauseNonProtectedTorrents(from: [target])
    #expect(state.actionNotice?.style == .error)
    await state.pauseTorrents([target])
    await state.pauseAllTorrents()
    await state.removeTorrents([target], deleteLocalData: false)
    #expect(state.actionNotice?.style == .error)
    #expect(!transport.calls.contains { ["torrent-stop", "torrent-remove"].contains($0.method) })

    state.hitAndRunPolicy.isEnabled = false
    await state.pauseNonProtectedTorrents(from: [target])
    #expect(transport.calls.contains { $0.method == "torrent-stop" })
  }

  @Test("Pause guardrail counts only running protected torrents and bypass sends nil ids")
  func testPauseGuardrailToastConfirmationAndBypass() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let protectedTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 1) })
    )

    // Default mode: stops immediately with warning toast
    await state.toggleStartPause(for: protectedTorrent)
    #expect(state.pendingPauseConfirmation == nil)
    #expect(state.actionNotice?.style == .warning)

    let stopCountAfterDefault = transport.calls.filter { $0.method == "torrent-stop" }.count

    // Confirmation mode: id=1 is running & protected, id=3 is ALREADY paused & protected -> count 1
    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    await state.pauseAllTorrents()
    #expect(state.pendingPauseConfirmation == .all)
    #expect(state.resolvePauseConfirmation(.all).protectedTargets.count == 1)
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.count == stopCountAfterDefault)

    // pauseNonProtectedTorrents stops running non-protected ids [2, 4], skipping running id=1
    state.pendingPauseConfirmation = nil
    await state.pauseNonProtectedTorrents()
    let nonProtectedCall = try #require(
      transport.calls.last(where: { $0.method == "torrent-stop" })
    )
    #expect(Set(nonProtectedCall.arguments["ids"] as? [Int] ?? []) == Set([2, 4]))

    // pauseAllTorrents(bypassHitAndRunConfirmation: true) sends torrent-stop with nil ids
    await state.pauseAllTorrents(bypassHitAndRunConfirmation: true)
    let bypassCall = try #require(transport.calls.last(where: { $0.method == "torrent-stop" }))
    #expect(bypassCall.arguments["ids"] == nil)
    #expect(state.actionNotice?.message.contains("1 H&R-protected torrent") == true)
  }

  @Test("updateTorrentSeedingLimits sends torrent-set and updates notice")
  func testUpdateTorrentSeedingLimits() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "NAS", host: "192.168.1.30", port: 9091)
    let transport = HitAndRunMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let protectedTorrent = try #require(
      state.torrents.first(where: { $0.id == .fallback(transmissionID: 1) })
    )
    await state.updateTorrentSeedingLimits(
      for: protectedTorrent,
      update: TorrentSeedingLimitsUpdate(
        seedRatioMode: .unlimited,
        seedIdleMode: .unlimited
      )
    )

    let setCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(setCall.arguments["ids"] as? [Int] == [1])
    #expect(setCall.arguments["seedRatioMode"] as? Int == 2)
    #expect(setCall.arguments["seedIdleMode"] as? Int == 2)
    #expect(state.actionNotice?.style == .success)
  }
}
