import Foundation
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
            "pausedTorrentCount": 0,
            "torrentCount": 2,
            "uploadSpeed": 1024,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 2,
              "sessionCount": 1,
              "secondsActive": 100
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 2,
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
    let suiteName = "PurePTTests.HR.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    return (defaults, suiteName)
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
            "announce": "https://tracker.example.com/announce?passkey=secret",
            "host": "https://tracker.example.com:443",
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
      }
    ]
    """

  @Test("Policy persists to UserDefaults, filters H&R Protected, and sorts by Seeding Time")
  func testPersistenceFilteringAndSorting() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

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
    #expect(state.torrents.count == 2)
    #expect(state.protectedTorrentCount == 1)
    #expect(state.count(for: .hitAndRun) == 1)

    state.selectedFilter = .hitAndRun
    #expect(state.filteredTorrents.map(\.id) == [1])

    state.selectedFilter = .all
    state.sortOption = .seedingTime
    state.sortAscending = false
    #expect(state.filteredTorrents.map(\.id) == [2, 1])

    // Mutate policy and verify persistence across a fresh AppState instance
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

  @Test(
    "Removal guardrail forces confirmation for H&R torrents even when confirmBeforeDelete is off"
  )
  func testRemovalGuardrailBypassesConfirmBeforeDeleteOff() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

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
    let protectedTorrent = try #require(state.torrents.first(where: { $0.id == 1 }))
    state.requestRemoveTorrent(protectedTorrent)
    #expect(state.torrentPendingRemoval?.id == 1)
  }

  @Test(
    "Pause guardrail emits warning toast by default and prompts when confirmation toggle is enabled"
  )
  func testPauseGuardrailToastAndConfirmationModes() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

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

    let protectedTorrent = try #require(state.torrents.first(where: { $0.id == 1 }))

    // Default mode (confirmBeforePausingProtected == false): stops immediately with warning toast
    await state.toggleStartPause(for: protectedTorrent)
    #expect(state.pendingPauseConfirmation == nil)
    #expect(state.actionNotice?.style == .warning)
    #expect(transport.calls.contains(where: { $0.method == "torrent-stop" }))

    let stopCountAfterDefault = transport.calls.filter { $0.method == "torrent-stop" }.count

    // Confirmation mode enabled: intercepts single pause and Pause All without calling RPC
    state.hitAndRunPolicy.confirmBeforePausingProtected = true
    await state.toggleStartPause(for: protectedTorrent)
    #expect(state.pendingPauseConfirmation == .single(protectedTorrent))
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.count == stopCountAfterDefault)

    state.pendingPauseConfirmation = nil
    await state.pauseAllTorrents()
    #expect(state.pendingPauseConfirmation == .all(protectedCount: 1))
    #expect(transport.calls.filter { $0.method == "torrent-stop" }.count == stopCountAfterDefault)

    // pauseNonProtectedTorrents stops only id=2 (cleared), keeping id=1 seeding
    await state.pauseNonProtectedTorrents()
    let stopCalls = transport.calls.filter { $0.method == "torrent-stop" }
    #expect(stopCalls.count == stopCountAfterDefault + 1)
    #expect(stopCalls.last?.arguments["ids"] as? [Int] == [2])
  }

  @Test("updateTorrentSeedingLimits sends torrent-set and updates notice")
  func testUpdateTorrentSeedingLimits() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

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

    let protectedTorrent = try #require(state.torrents.first(where: { $0.id == 1 }))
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
