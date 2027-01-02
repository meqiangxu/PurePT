import Foundation
import PurePTCore
import Testing

@testable import PurePTFoundationModels
@testable import PurePTMobile

/// Regression tests ensuring empty/incomplete reclaim cards do not open `.seeding` (#712).
@Suite("Issue #712 Empty Reclaim Action")
@MainActor
struct Issue712EmptyReclaimActionTests {
  private nonisolated static let fixedNow = Date(timeIntervalSince1970: 1_750_002_000)
  private nonisolated static let eligibleHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  private nonisolated static let protectedHash = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  private struct UnavailableTestModel: AskPurePTLocalModelProtocol {
    var modelName: String { "unavailable-test" }
    var availability: AskPurePTLocalModelAvailability { .unavailable(.deviceNotEligible) }

    func planToolCall(
      question: String,
      previousContext: AskPurePTFollowUpContext?,
      scope: AskPurePTConversationScope,
      locale: String
    ) async throws -> AskPurePTLocalToolPlan {
      .unsupported(reason: "Should not be invoked when unavailable.")
    }

    func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
      ""
    }
  }

  private func makeIsolatedStore(
    profile: ServerProfile,
    policy: HitAndRunPolicy?
  ) throws -> (PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue712.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
      throw NSError(domain: "Issue712Tests", code: 1)
    }
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    store.setSelectedProfileID(profile.id)
    if let policy {
      try store.saveHitAndRunPolicy(policy)
    }
    return (store, defaults, suite)
  }

  private func makeController(
    profile: ServerProfile,
    store: PurePTStore,
    torrents: [Torrent]
  ) -> MobileAskPurePTController {
    let backend = StubTorrentBackend(profile: profile, torrents: torrents)
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { _ in backend },
      hasProAccess: true,
      model: UnavailableTestModel(),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )
    return controller
  }

  private func makeSeeder(
    hash: String,
    name: String,
    secondsSeeding: Int64,
    uploadRatio: Double,
    daysInactive: TimeInterval
  ) -> Torrent {
    let totalSize: Int64 = 10 * 1_024 * 1_024 * 1_024
    let uploadedEver = Int64(Double(totalSize) * uploadRatio)
    let tracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.test/announce",
      host: "tracker.example.test",
      seederCount: 20,
      leecherCount: 1,
      hasAnnounced: true
    )
    return Torrent(
      id: TorrentID(hash),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: uploadedEver,
      downloadedEver: totalSize,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: Self.fixedNow.timeIntervalSince1970 - 60 * 86_400,
      trackerStats: [tracker],
      isPrivate: true,
      secondsSeeding: secondsSeeding,
      doneDate: Self.fixedNow.timeIntervalSince1970 - 50 * 86_400,
      activityDate: Self.fixedNow.timeIntervalSince1970 - daysInactive * 86_400
    )
  }

  private func submitReclaimSuggestion(
    on controller: MobileAskPurePTController
  ) async -> MobileAskPurePTResultCard? {
    guard
      let suggestion = controller.suggestedQuestions().first(where: {
        $0.kind == .reclaimCandidates
      })
    else {
      Issue.record("Expected reclaimCandidates starter suggestion")
      return nil
    }
    await controller.submitSuggestion(suggestion)
    return controller.cards.first
  }

  @Test("Empty reclaim result with active seeders omits review action")
  func emptyReclaimResultWithActiveSeedersOmitsAction() async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true
    )
    let (store, defaults, suite) = try makeIsolatedStore(profile: profile, policy: policy)
    defer { defaults.removePersistentDomain(forName: suite) }

    // Active seeder is protected by H&R (low seeding time and ratio), so zero eligible.
    let ineligibleSeeder = makeSeeder(
      hash: Self.protectedHash,
      name: "protected-release.mkv",
      secondsSeeding: 3_600,
      uploadRatio: 0.2,
      daysInactive: 0
    )
    let controller = makeController(profile: profile, store: store, torrents: [ineligibleSeeder])

    await L10n.withLanguageMode(.english) {
      guard let card = await submitReclaimSuggestion(on: controller) else {
        Issue.record("Expected reclaim result card")
        return
      }
      #expect(card.kind == .reclaimCandidates)
      #expect(card.summary.contains("0"))
      #expect(card.reviewAction == nil)
      #expect(controller.resolveAction(for: card) == nil)
      #expect(card.reviewAction != .openFilteredList(filter: .seeding, searchText: nil))
    }
  }

  @Test("Incomplete reclaim result with unknown rules omits review action")
  func incompleteReclaimResultWithUnknownRulesOmitsAction() async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let disabledPolicy = HitAndRunPolicy(
      isEnabled: false,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true
    )
    let (store, defaults, suite) = try makeIsolatedStore(profile: profile, policy: disabledPolicy)
    defer { defaults.removePersistentDomain(forName: suite) }

    let activeSeeder = makeSeeder(
      hash: Self.eligibleHash,
      name: "active-seeder.mkv",
      secondsSeeding: 20 * 86_400,
      uploadRatio: 4.0,
      daysInactive: 30
    )
    let controller = makeController(profile: profile, store: store, torrents: [activeSeeder])

    await L10n.withLanguageMode(.english) {
      guard let card = await submitReclaimSuggestion(on: controller) else {
        Issue.record("Expected reclaim result card")
        return
      }
      #expect(card.kind == .reclaimCandidates)
      #expect(card.evidenceQuality == .incomplete)
      #expect(card.reviewAction == nil)
      #expect(controller.resolveAction(for: card) == nil)
      #expect(card.reviewAction != .openFilteredList(filter: .seeding, searchText: nil))
    }
  }

  @Test("Verified reclaim candidate keeps direct openTask review action")
  func verifiedReclaimCandidateKeepsOpenTaskAction() async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true
    )
    let (store, defaults, suite) = try makeIsolatedStore(profile: profile, policy: policy)
    defer { defaults.removePersistentDomain(forName: suite) }

    let eligibleSeeder = makeSeeder(
      hash: Self.eligibleHash,
      name: "eligible-release.mkv",
      secondsSeeding: 30 * 86_400,
      uploadRatio: 5.0,
      daysInactive: 30
    )
    let controller = makeController(profile: profile, store: store, torrents: [eligibleSeeder])

    await L10n.withLanguageMode(.english) {
      guard let card = await submitReclaimSuggestion(on: controller) else {
        Issue.record("Expected reclaim result card")
        return
      }
      let expected = ScopedTorrentID(
        serverID: profile.id,
        torrentID: TorrentID(Self.eligibleHash)
      )
      #expect(card.kind == .reclaimCandidates)
      #expect(card.reviewAction == .openTask(expected))
      #expect(controller.resolveAction(for: card) == .openTask(expected))
    }
  }
}
