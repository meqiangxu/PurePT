import Foundation
import PurePTCore
import Testing

@testable import PurePTFoundationModels
@testable import PurePTMobile

/// Regression tests keeping concrete on-device availability reasons after fallback queries (#716).
@Suite("Issue #716 Ask PurePT Availability Reason")
@MainActor
struct Issue716AskPurePTAvailabilityReasonTests {
  private nonisolated static let fixedNow = Date(timeIntervalSince1970: 1_750_002_000)

  private final class DynamicAvailabilityModel: AskPurePTLocalModelProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentAvailability: AskPurePTLocalModelAvailability

    init(initialAvailability: AskPurePTLocalModelAvailability) {
      self.currentAvailability = initialAvailability
    }

    var modelName: String { "dynamic-issue716" }

    var availability: AskPurePTLocalModelAvailability {
      lock.withLock { currentAvailability }
    }

    func setAvailability(_ value: AskPurePTLocalModelAvailability) {
      lock.withLock { currentAvailability = value }
    }

    func planToolCall(
      question: String,
      previousContext: AskPurePTFollowUpContext?,
      scope: AskPurePTConversationScope,
      locale: String
    ) async throws -> AskPurePTLocalToolPlan {
      .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.liveStatus.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      )
    }

    func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
      "Synthetic on-device explanation"
    }
  }

  private func makeIsolatedStore(
    profiles: [ServerProfile]
  ) throws -> (PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue716.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
      throw NSError(domain: "Issue716Tests", code: 1)
    }
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    if !profiles.isEmpty {
      try store.saveProfiles(profiles)
      store.setSelectedProfileID(profiles[0].id)
    }
    return (store, defaults, suite)
  }

  @Test(
    "Structured Transfer Status query preserves concrete unavailability reason",
    arguments: [
      AskPurePTLocalModelUnavailableReason.deviceNotEligible,
      AskPurePTLocalModelUnavailableReason.modelNotReady,
      AskPurePTLocalModelUnavailableReason.appleIntelligenceNotEnabled,
    ]
  )
  func transferStatusPreservesConcreteUnavailabilityReason(
    reason: AskPurePTLocalModelUnavailableReason
  ) async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      hasProAccess: true,
      model: DynamicAvailabilityModel(initialAvailability: .unavailable(reason)),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    for mode in [AppLanguageMode.english, AppLanguageMode.simplifiedChinese] {
      await L10n.withLanguageMode(mode) {
        let locale = L10n.currentLocale
        let expectedNotice = reason.localizedDescription(locale: locale)
        let disabledNotice = AskPurePTLocalModelUnavailableReason.disabledByUser
          .localizedDescription(locale: locale)

        controller.refreshModelAvailability()
        #expect(controller.isModelUnavailableFallback)
        #expect(controller.fallbackNotice == expectedNotice)
        #expect(controller.fallbackNotice != disabledNotice)

        let starter = controller.suggestedQuestions().first {
          $0.kind == MobileAskPurePTCardKind.transferStatus
        }
        #expect(starter != nil)
        if let starter {
          await controller.submitSuggestion(starter)
        }

        #expect(controller.cards.first?.kind == .transferStatus)
        #expect(controller.cards.first?.provenance == .localFallback)
        #expect(controller.fallbackNotice == expectedNotice)
        #expect(controller.fallbackNotice != disabledNotice)
      }
    }
  }

  @Test("Banner updates accurately across unavailable and available transitions")
  func dynamicAvailabilityTransitionsPreserveReasonAndRecover() async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = DynamicAvailabilityModel(initialAvailability: .unavailable(.deviceNotEligible))
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      hasProAccess: true,
      model: model,
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    await L10n.withLanguageMode(.english) {
      let locale = L10n.currentLocale
      let disabledNotice = AskPurePTLocalModelUnavailableReason.disabledByUser
        .localizedDescription(locale: locale)

      // Unavailable (.deviceNotEligible) -> ask -> banner stays .deviceNotEligible.
      await controller.ask("Show live transfer status")
      #expect(
        controller.fallbackNotice
          == AskPurePTLocalModelUnavailableReason.deviceNotEligible
          .localizedDescription(locale: locale)
      )
      #expect(controller.fallbackNotice != disabledNotice)

      // Transition to another unavailable reason (.modelNotReady) -> ask.
      model.setAvailability(.unavailable(.modelNotReady))
      controller.refreshModelAvailability()
      await controller.ask("Show live transfer status")
      #expect(controller.isModelUnavailableFallback)
      #expect(
        controller.fallbackNotice
          == AskPurePTLocalModelUnavailableReason.modelNotReady
          .localizedDescription(locale: locale)
      )
      #expect(controller.fallbackNotice != disabledNotice)

      // Recover to .available -> refresh -> ask succeeds with on-device explanation.
      model.setAvailability(.available)
      controller.refreshModelAvailability()
      #expect(!controller.isModelUnavailableFallback)
      #expect(controller.fallbackNotice == nil)
      await controller.ask("Show live transfer status")
      #expect(controller.fallbackNotice == nil)
      #expect(controller.cards.first?.explanation == "Synthetic on-device explanation")

      // Transition back to unavailable (.appleIntelligenceNotEnabled) -> ask.
      model.setAvailability(.unavailable(.appleIntelligenceNotEnabled))
      controller.refreshModelAvailability()
      #expect(controller.isModelUnavailableFallback)
      await controller.ask("Show live transfer status")
      #expect(
        controller.fallbackNotice
          == AskPurePTLocalModelUnavailableReason.appleIntelligenceNotEnabled
          .localizedDescription(locale: locale)
      )
      #expect(controller.fallbackNotice != disabledNotice)
    }
  }
}
