import Foundation
import PurePTCore
import Testing

@testable import PurePTFoundationModels
@testable import PurePTMobile

/// Regression tests for live transfer rates and PT safety in Ask PurePT fallback cards (#708).
@Suite("Issue #708 Ask PurePT Status Fallback")
@MainActor
struct Issue708AskPurePTStatusFallbackTests {
  private nonisolated static let fixedNow = Date(timeIntervalSince1970: 1_750_002_000)

  private struct UnavailableTestModel: AskPurePTLocalModelProtocol {
    let reason: AskPurePTLocalModelUnavailableReason
    var modelName: String { "unavailable-test" }
    var availability: AskPurePTLocalModelAvailability { .unavailable(reason) }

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
    profiles: [ServerProfile]
  ) throws -> (PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue708.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
      throw NSError(domain: "Issue708Tests", code: 1)
    }
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    if !profiles.isEmpty {
      try store.saveProfiles(profiles)
      store.setSelectedProfileID(profiles[0].id)
    }
    return (store, defaults, suite)
  }

  private func fact(for key: String, in card: MobileAskPurePTResultCard) -> AskPurePTFactItem? {
    card.facts.first { $0.key == key }
  }

  @Test("Unavailable model shows distinct nonzero rates, unsafe PT status, and VoiceOver facts")
  func unavailableModelShowsActualRatesAndUnsafeSafety() async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let uploadBytesPerSecond: Int64 = 1_572_864
    let downloadBytesPerSecond: Int64 = 5_242_880
    let expectedUpload = Formatters.speed(uploadBytesPerSecond)
    let expectedDownload = Formatters.speed(downloadBytesPerSecond)
    #expect(expectedUpload != expectedDownload)

    let unsafeConfig = SessionConfig(
      version: "Transmission 4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: true,
      pexEnabled: true,
      lpdEnabled: false,
      altSpeedEnabled: true
    )
    let stats = SessionStats(
      activeTorrentCount: 3,
      downloadSpeed: downloadBytesPerSecond,
      pausedTorrentCount: 1,
      torrentCount: 5,
      uploadSpeed: uploadBytesPerSecond
    )
    let backend = StubTorrentBackend(
      profile: profile,
      sessionConfig: unsafeConfig,
      sessionStats: stats,
      torrents: StubTorrentBackend.defaultTorrents
    )

    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { _ in backend },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    await L10n.withLanguageMode(.english) {
      let starter = controller.suggestedQuestions().first {
        $0.kind == MobileAskPurePTCardKind.transferStatus
      }
      #expect(starter != nil)
      if let starter {
        await controller.submitSuggestion(starter)
      }
      guard let starterCard = controller.cards.first else {
        Issue.record("Expected transfer status card from starter suggestion")
        return
      }
      #expect(starterCard.kind == .transferStatus)
      #expect(starterCard.provenance == .localFallback)
      #expect(starterCard.explanation == nil)

      let uploadFact = fact(for: "upload_speed", in: starterCard)
      let downloadFact = fact(for: "download_speed", in: starterCard)
      let safetyFact = fact(for: "pt_safety", in: starterCard)
      let turtleFact = fact(for: "turtle_mode", in: starterCard)

      #expect(uploadFact?.value == expectedUpload)
      #expect(uploadFact?.unit == "bytes_per_second")
      #expect(downloadFact?.value == expectedDownload)
      #expect(downloadFact?.unit == "bytes_per_second")
      #expect(safetyFact?.value.contains("Unsafe") == true)
      #expect(safetyFact?.value.contains("DHT") == true)
      #expect(safetyFact?.value.contains("PEX") == true)
      #expect(turtleFact?.value == "On")
      #expect(fact(for: "active_tasks", in: starterCard)?.value == "1")
      #expect(fact(for: "seeding_tasks", in: starterCard)?.value == "1")
      #expect(fact(for: "paused_tasks", in: starterCard)?.value == "0")
      #expect(fact(for: "total_tasks", in: starterCard)?.value == "1")
      #expect(fact(for: "error_tasks", in: starterCard)?.value == "0")

      #expect(starterCard.summary.contains(expectedDownload))
      #expect(starterCard.summary.contains(expectedUpload))
      #expect(starterCard.summary.contains("Unsafe"))

      let voiceOver = starterCard.voiceOverSummary
      #expect(voiceOver.contains(expectedDownload))
      #expect(voiceOver.contains(expectedUpload))
      #expect(voiceOver.contains("Unsafe"))
      #expect(voiceOver.contains("DHT"))
      #expect(voiceOver.contains("PEX"))

      // Direct "Show speed" question must also report the actual rates and safety.
      await controller.ask("Show speed")
      guard let speedCard = controller.cards.first else {
        Issue.record("Expected card for direct speed query")
        return
      }
      #expect(speedCard.kind == .transferStatus)
      #expect(fact(for: "upload_speed", in: speedCard)?.value == expectedUpload)
      #expect(fact(for: "download_speed", in: speedCard)?.value == expectedDownload)
      #expect(fact(for: "pt_safety", in: speedCard)?.value.contains("Unsafe") == true)
      #expect(speedCard.summary.contains(expectedDownload))
      #expect(speedCard.summary.contains(expectedUpload))
      #expect(speedCard.voiceOverSummary.contains(expectedDownload))
      #expect(speedCard.voiceOverSummary.contains(expectedUpload))
    }
  }

  @Test("Verified safe session localizes transfer rates and PT safety in English and Chinese")
  func verifiedSafeSessionLocalizesFacts() async throws {
    let profile = ServerProfile(name: "NAS Safe", host: "198.51.100.21", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let uploadRate: Int64 = 786_432
    let downloadRate: Int64 = 3_145_728
    let expectedUpload = Formatters.speed(uploadRate)
    let expectedDownload = Formatters.speed(downloadRate)

    let backend = StubTorrentBackend(
      profile: profile,
      sessionStats: SessionStats(
        activeTorrentCount: 2,
        downloadSpeed: downloadRate,
        pausedTorrentCount: 0,
        torrentCount: 2,
        uploadSpeed: uploadRate
      )
    )
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { _ in backend },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .modelNotReady),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    await L10n.withLanguageMode(.english) {
      await controller.ask("Show live transfer status")
      guard let card = controller.cards.first else {
        Issue.record("Expected English card")
        return
      }
      #expect(fact(for: "upload_speed", in: card)?.value == expectedUpload)
      #expect(fact(for: "download_speed", in: card)?.value == expectedDownload)
      #expect(fact(for: "pt_safety", in: card)?.value == "Verified Safe")
      #expect(card.summary.contains("Verified Safe"))
      #expect(card.voiceOverSummary.contains("Verified Safe"))
    }

    await L10n.withLanguageMode(.simplifiedChinese) {
      await controller.ask("查看实时传输状态")
      guard let card = controller.cards.first else {
        Issue.record("Expected Chinese card")
        return
      }
      #expect(fact(for: "upload_speed", in: card)?.value == expectedUpload)
      #expect(fact(for: "download_speed", in: card)?.value == expectedDownload)
      #expect(fact(for: "pt_safety", in: card)?.value == "已验证安全")
      #expect(card.summary.contains("已验证安全"))
      #expect(card.voiceOverSummary.contains("已验证安全"))
    }
  }

  @Test("Offline server reports Unknown speeds and safety instead of fabricated zeros or safe")
  func offlineServerReportsUnknownStates() async throws {
    let profile = ServerProfile(name: "NAS Offline", host: "198.51.100.22", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let backend = StubTorrentBackend(
      profile: profile,
      forcedError: URLError(.cannotConnectToHost)
    )
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { _ in backend },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    await L10n.withLanguageMode(.english) {
      await controller.ask("Show live transfer status")
      guard let card = controller.cards.first else {
        Issue.record("Expected offline card")
        return
      }
      #expect(card.kind == .transferStatus)
      #expect(fact(for: "upload_speed", in: card)?.value == "Unknown")
      #expect(fact(for: "download_speed", in: card)?.value == "Unknown")
      #expect(fact(for: "pt_safety", in: card)?.value == "Unknown")
      #expect(fact(for: "active_tasks", in: card) == nil)
      #expect(card.summary.contains("Unknown"))
      #expect(!card.summary.contains("Verified Safe"))
      #expect(!card.summary.contains("0 B/s"))
    }
  }

  @Test("Multi-server partial failure keeps safe fail-closed and preserves unsafe warnings")
  func multiServerPartialFailureSafetySemantics() async throws {
    let safeProfile = ServerProfile(name: "Safe Node", host: "198.51.100.30", port: 9091)
    let offlineProfile = ServerProfile(name: "Offline Node", host: "198.51.100.31", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [safeProfile, offlineProfile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let uploadRate: Int64 = 1_048_576
    let downloadRate: Int64 = 2_097_152
    let safeBackend = StubTorrentBackend(
      profile: safeProfile,
      sessionStats: SessionStats(
        activeTorrentCount: 1,
        downloadSpeed: downloadRate,
        pausedTorrentCount: 0,
        torrentCount: 1,
        uploadSpeed: uploadRate
      )
    )
    let offlineBackend = StubTorrentBackend(
      profile: offlineProfile,
      forcedError: URLError(.timedOut)
    )

    let safeController = MobileAskPurePTController(
      store: store,
      backendFactory: { profile in
        profile.id == safeProfile.id ? safeBackend : offlineBackend
      },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      nowProvider: { Self.fixedNow }
    )
    safeController.handleScopeChange(
      serverID: nil,
      isCombined: true,
      serverName: "All Servers",
      authorizedServerIDs: [safeProfile.id, offlineProfile.id]
    )

    await L10n.withLanguageMode(.english) {
      await safeController.ask("Show live transfer status")
      guard let card = safeController.cards.first else {
        Issue.record("Expected partial multi-server card")
        return
      }
      #expect(fact(for: "observed_servers", in: card)?.value == "1/2")
      #expect(
        fact(for: "upload_speed", in: card)?.value
          == "\(Formatters.speed(uploadRate)) (observed)"
      )
      #expect(
        fact(for: "download_speed", in: card)?.value
          == "\(Formatters.speed(downloadRate)) (observed)"
      )
      // Fail-closed: cannot claim Verified Safe when one scoped server failed.
      #expect(fact(for: "pt_safety", in: card)?.value == "Unknown")
    }

    let unsafeBackend = StubTorrentBackend(
      profile: safeProfile,
      sessionConfig: SessionConfig(
        version: "Transmission 4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: true
      ),
      sessionStats: SessionStats(
        activeTorrentCount: 1,
        downloadSpeed: downloadRate,
        pausedTorrentCount: 0,
        torrentCount: 1,
        uploadSpeed: uploadRate
      )
    )
    let unsafeController = MobileAskPurePTController(
      store: store,
      backendFactory: { profile in
        profile.id == safeProfile.id ? unsafeBackend : offlineBackend
      },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      nowProvider: { Self.fixedNow }
    )
    unsafeController.handleScopeChange(
      serverID: nil,
      isCombined: true,
      serverName: "All Servers",
      authorizedServerIDs: [safeProfile.id, offlineProfile.id]
    )

    await L10n.withLanguageMode(.english) {
      await unsafeController.ask("Show live transfer status")
      guard let card = unsafeController.cards.first else {
        Issue.record("Expected unsafe partial multi-server card")
        return
      }
      #expect(fact(for: "pt_safety", in: card)?.value == "Unsafe (LPD)")
      #expect(card.voiceOverSummary.contains("Unsafe (LPD)"))
    }
  }

  @Test("AskPurePTVerifiedAnswer decodes legacy JSON without liveStatuses or failedServerCount")
  func verifiedAnswerLegacyCodableCompatibility() throws {
    let legacyJSON = """
      {
        "destination": {"local": {"modelName": "on-device"}},
        "queryType": "live_status",
        "availability": "live",
        "coverage": "complete",
        "matchedCount": 1,
        "returnedCount": 1,
        "truncated": false,
        "untrustedNarrative": "",
        "reviewLinks": []
      }
      """
    let data = Data(legacyJSON.utf8)
    let decoded = try JSONDecoder().decode(AskPurePTVerifiedAnswer.self, from: data)
    #expect(decoded.liveStatuses.isEmpty)
    #expect(decoded.failedServerCount == 0)
  }

  @Test("Unknown availability row with live snapshot still displays speeds, counts, and safety")
  func unknownAvailabilityLiveRowShowsMetrics() async throws {
    let profile = ServerProfile(name: "NAS NoHR", host: "198.51.100.40", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    // Disable H&R policy so AskPurePTQueryService sets perServerAvailability = .unknown.
    try store.saveHitAndRunPolicy(HitAndRunPolicy(isEnabled: false))

    let uploadRate: Int64 = 1_048_576
    let downloadRate: Int64 = 4_194_304
    let backend = StubTorrentBackend(
      profile: profile,
      sessionConfig: SessionConfig(
        version: "Transmission 4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: true,
        pexEnabled: false,
        lpdEnabled: false,
        altSpeedEnabled: false
      ),
      sessionStats: SessionStats(
        activeTorrentCount: 1,
        downloadSpeed: downloadRate,
        pausedTorrentCount: 0,
        torrentCount: 1,
        uploadSpeed: uploadRate
      )
    )
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { _ in backend },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    await L10n.withLanguageMode(.english) {
      await controller.ask("Show live transfer status")
      guard let card = controller.cards.first else {
        Issue.record("Expected card for unknown-availability live row")
        return
      }
      #expect(fact(for: "availability", in: card)?.value == "unknown")
      #expect(fact(for: "upload_speed", in: card)?.value == Formatters.speed(uploadRate))
      #expect(fact(for: "download_speed", in: card)?.value == Formatters.speed(downloadRate))
      #expect(fact(for: "pt_safety", in: card)?.value == "Unsafe (DHT)")
      #expect(fact(for: "active_tasks", in: card)?.value == "1")
      #expect(fact(for: "turtle_mode", in: card)?.value == "Off")
    }
  }

  @Test("Stale safety fails closed and truncation plus failure computes exact denominator")
  func staleSafetyAndTruncationDenominator() throws {
    let safeJSON = """
      {
        "serverRef": "srv_1",
        "engine": "transmission",
        "availability": "live",
        "ptSafetyStatus": "verifiedSafe",
        "unsafeProtocols": [],
        "isTurtleModeEnabled": false,
        "uploadSpeedBytesPerSecond": 1048576,
        "downloadSpeedBytesPerSecond": 2097152,
        "activeTaskCount": 1,
        "seedingTaskCount": 1,
        "pausedTaskCount": 0,
        "totalTaskCount": 1,
        "errorTaskCount": 0,
        "hitAndRunRuleStatus": "configured",
        "protectedHitAndRunCount": 0
      }
      """
    let unsafeJSON = """
      {
        "serverRef": "srv_2",
        "engine": "transmission",
        "availability": "live",
        "ptSafetyStatus": "unsafe",
        "unsafeProtocols": ["DHT"],
        "isTurtleModeEnabled": false,
        "uploadSpeedBytesPerSecond": 524288,
        "downloadSpeedBytesPerSecond": 1048576,
        "activeTaskCount": 1,
        "seedingTaskCount": 1,
        "pausedTaskCount": 0,
        "totalTaskCount": 1,
        "errorTaskCount": 0,
        "hitAndRunRuleStatus": "configured",
        "protectedHitAndRunCount": 0
      }
      """
    let decoder = JSONDecoder()
    let safeRow = try decoder.decode(AskPurePTModelLiveStatus.self, from: Data(safeJSON.utf8))
    let unsafeRow = try decoder.decode(AskPurePTModelLiveStatus.self, from: Data(unsafeJSON.utf8))

    var staleSafeFacts: [AskPurePTFactItem] = []
    AskPurePTLocalSession.appendLiveStatusFacts(
      availability: .stale,
      coverage: .stale,
      matchedCount: 1,
      truncated: false,
      liveStatuses: [safeRow],
      failedServerCount: 0,
      isChinese: false,
      into: &staleSafeFacts
    )
    #expect(staleSafeFacts.first { $0.key == "pt_safety" }?.value == "Unknown")

    var staleUnsafeFacts: [AskPurePTFactItem] = []
    AskPurePTLocalSession.appendLiveStatusFacts(
      availability: .stale,
      coverage: .stale,
      matchedCount: 1,
      truncated: false,
      liveStatuses: [unsafeRow],
      failedServerCount: 0,
      isChinese: false,
      into: &staleUnsafeFacts
    )
    #expect(staleUnsafeFacts.first { $0.key == "pt_safety" }?.value == "Unsafe (DHT)")

    // 2 matched succeeded servers truncated to 1 row + 1 failed server => 1/3 expected.
    var truncatedFacts: [AskPurePTFactItem] = []
    AskPurePTLocalSession.appendLiveStatusFacts(
      availability: .live,
      coverage: .partial,
      matchedCount: 2,
      truncated: true,
      liveStatuses: [safeRow],
      failedServerCount: 1,
      isChinese: false,
      into: &truncatedFacts
    )
    #expect(truncatedFacts.first { $0.key == "observed_servers" }?.value == "1/3")
    #expect(truncatedFacts.first { $0.key == "pt_safety" }?.value == "Unknown")
  }

  @Test("External AI summary approval preserves live transfer rates and PT safety facts")
  func externalSummaryPreservesLiveStatusFacts() async throws {
    let profile = ServerProfile(name: "NAS Ext", host: "198.51.100.50", port: 9091)
    let (store, defaults, suite) = try makeIsolatedStore(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let uploadRate: Int64 = 1_572_864
    let downloadRate: Int64 = 3_145_728
    let backend = StubTorrentBackend(
      profile: profile,
      sessionConfig: SessionConfig(
        version: "Transmission 4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: true,
        pexEnabled: true,
        lpdEnabled: false
      ),
      sessionStats: SessionStats(
        activeTorrentCount: 1,
        downloadSpeed: downloadRate,
        pausedTorrentCount: 0,
        torrentCount: 1,
        uploadSpeed: uploadRate
      )
    )
    let configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
    let credentialStore = AskPurePTExternalProviderCredentialStore(
      secretStore: InMemoryCredentialStore()
    )
    let configuration = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "https://ollama.example.invalid:11434",
      modelName: "llama3.2"
    )
    configStore.saveConfiguration(configuration)
    try credentialStore.saveAPIKey(
      "sk-synth-ios-708",
      for: .ollama,
      endpointOrigin: configuration.normalizedOrigin
    )
    let transport = StubExternalTransport { _ in
      let body =
        #"{"message":{"role":"assistant","content":"External summary ready."},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { _ in backend },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      externalConfigStore: configStore,
      externalCredentialStore: credentialStore,
      externalHTTPTransport: transport,
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    await L10n.withLanguageMode(.english) {
      await controller.ask("Show live transfer status")
      guard let card = controller.cards.first else {
        Issue.record("Expected initial card")
        return
      }
      await controller.prepareExternalShare(for: card.id)
      guard controller.pendingExternalShare != nil else {
        Issue.record("Expected pending external share preview")
        return
      }
      await controller.approvePendingExternalShare()
      guard let updated = controller.cards.first else {
        Issue.record("Expected updated card after external approval")
        return
      }
      #expect(fact(for: "upload_speed", in: updated)?.value == Formatters.speed(uploadRate))
      #expect(fact(for: "download_speed", in: updated)?.value == Formatters.speed(downloadRate))
      #expect(fact(for: "pt_safety", in: updated)?.value == "Unsafe (DHT, PEX)")
      #expect(updated.summary.contains(Formatters.speed(downloadRate)))
      #expect(updated.summary.contains(Formatters.speed(uploadRate)))
      #expect(updated.summary.contains("Unsafe (DHT, PEX)"))
      #expect(updated.voiceOverSummary.contains("Unsafe (DHT, PEX)"))
    }
  }
}

private struct StubExternalTransport: AskPurePTExternalHTTPTransport, Sendable {
  let handler:
    @Sendable (AskPurePTExternalHTTPRequest) async throws -> AskPurePTExternalHTTPResponse

  func perform(
    _ request: AskPurePTExternalHTTPRequest
  ) async throws -> AskPurePTExternalHTTPResponse {
    try await handler(request)
  }
}
