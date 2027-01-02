import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

@Suite("Issue 345 Tracker Failure Groups AppState Integration")
@MainActor
struct Issue345TrackerFailureGroupsAppTests {
  private static func makeInfoHash(index: Int) -> String {
    String(format: "%040x", index + 100)
  }

  private static func makeTorrent(
    index: Int,
    name: String,
    result: String,
    succeeded: Bool = false,
    host: String = "tracker.example.org",
    uploadRatio: Double = 1.0,
    secondsSeeding: Int64 = 0
  ) -> Torrent {
    let hash = makeInfoHash(index: index)
    return Torrent(
      id: TorrentID(hash),
      transmissionID: index + 1,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_048,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(2_048) * uploadRatio),
      downloadedEver: 2_048,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://\(host)/announce",
          host: host,
          lastAnnounceSucceeded: succeeded,
          lastAnnounceResult: result,
          lastAnnounceTime: 1_700_000_000,
          hasAnnounced: true
        )
      ],
      secondsSeeding: secondsSeeding
    )
  }

  @Test("Archive cancellation never advances to task-only removal")
  func archiveCancellationBlocksRemoval() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue345-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let torrent = Self.makeTorrent(
      index: 1,
      name: "Deleted Release",
      result: "Unregistered torrent"
    )
    state.torrents = [torrent]
    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)

    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(!preview.deleteLocalData)
    #expect(preview.items.count == 1)
    #expect(preview.items[0].recoveryCoverage == .missingCopy)

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      archiveWasCancelled: true
    )
    #expect(result.wasCancelledBeforeRemoval)
    #expect(!result.deleteLocalData)
    #expect(result.confirmedCount == 0)
    #expect(result.outcomes.first?.skipReason == .archiveCancelled)
    #expect(state.torrents.count == 1)
  }

  @Test("Recovered task before confirmation is excluded from task-only removal")
  func recoveredTaskExcludedBeforeConfirmation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue345-recover")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let failing = Self.makeTorrent(
      index: 2,
      name: "Temporarily Unregistered",
      result: "Unregistered torrent"
    )
    state.torrents = [failing]
    let snapshot = state.refreshTrackerFailureGroups()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.eligibleCount == 1)

    // Simulate tracker recovery before user clicks confirm.
    state.torrents = [
      Self.makeTorrent(
        index: 2,
        name: "Temporarily Unregistered",
        result: "Success",
        succeeded: true
      )
    ]

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(preview: preview)
    #expect(!result.wasCancelledBeforeRemoval)
    #expect(!result.deleteLocalData)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    #expect(result.outcomes.first?.skipReason == .rpcError(category: .serverUnavailable))
  }

  @Test("Site change before confirmation skips the previewed task even if another site fails")
  func siteChangeSkipsPreviewedTask() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue345-sitechange")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let failingSiteA = Self.makeTorrent(
      index: 3,
      name: "Moved Site Release",
      result: "Unregistered torrent",
      host: "site-a.example.org"
    )
    state.torrents = [failingSiteA]
    let snapshot = state.refreshTrackerFailureGroups()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.eligibleCount == 1)

    // site-a recovered, while site-b on the same torrent now reports explicit removal.
    state.torrents = [
      Self.makeTorrent(
        index: 3,
        name: "Moved Site Release",
        result: "Unregistered torrent",
        host: "site-b.example.org"
      )
    ]

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(preview: preview)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    #expect(result.outcomes.first?.skipReason == .rpcError(category: .serverUnavailable))
  }

  @Test("Offline preview flags incomplete collision probe and blocks H&R protected tasks")
  func offlineCollisionProbeAndHitAndRunBlock() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue345-offline-hr")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: false
    )
    let protectedTorrent = Self.makeTorrent(
      index: 4,
      name: "Protected Release",
      result: "Unregistered torrent",
      uploadRatio: 0.2,
      secondsSeeding: 60
    )
    state.torrents = [protectedTorrent]
    let snapshot = state.refreshTrackerFailureGroups()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.collisionProbeDidFail)
    #expect(!preview.deleteLocalData)
    #expect(preview.items.count == 1)
    #expect(preview.items[0].recoveryCoverage == .missingCopy)
    #expect(preview.items[0].skipReason == .hitAndRunProtected)

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(preview: preview)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    #expect(result.outcomes.first?.skipReason == .rpcError(category: .serverUnavailable))
  }

  @Test("Disconnected cleanup fails closed and recovered task check skips safely")
  func disconnectedCleanupFailsClosed() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue345-disc")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let torrent = Self.makeTorrent(
      index: 5,
      name: "Offline Release",
      result: "Unregistered torrent"
    )
    state.torrents = [torrent]
    let snapshot = state.refreshTrackerFailureGroups()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.collisionProbeDidFail)
    #expect(!preview.deleteLocalData)

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(preview: preview)
    #expect(!result.wasCancelledBeforeRemoval)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    #expect(result.outcomes.first?.skipReason == .rpcError(category: .serverUnavailable))
  }
}
