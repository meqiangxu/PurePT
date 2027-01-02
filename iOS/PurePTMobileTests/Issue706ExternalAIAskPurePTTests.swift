import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@testable import PurePTMobile

private final class Issue706MockExternalTransport:
  AskPurePTExternalHTTPTransport, @unchecked Sendable
{
  private let lock = NSLock()
  private var recordedRequests: [AskPurePTExternalHTTPRequest] = []
  private var handler:
    @Sendable (AskPurePTExternalHTTPRequest) async throws -> AskPurePTExternalHTTPResponse

  init(
    handler:
      @escaping @Sendable (AskPurePTExternalHTTPRequest) async throws ->
      AskPurePTExternalHTTPResponse
  ) {
    self.handler = handler
  }

  func setHandler(
    _ next:
      @escaping @Sendable (AskPurePTExternalHTTPRequest) async throws ->
      AskPurePTExternalHTTPResponse
  ) {
    lock.withLock { handler = next }
  }

  var requests: [AskPurePTExternalHTTPRequest] {
    lock.withLock { recordedRequests }
  }

  func perform(
    _ request: AskPurePTExternalHTTPRequest
  ) async throws -> AskPurePTExternalHTTPResponse {
    let activeHandler = lock.withLock {
      recordedRequests.append(request)
      return handler
    }
    return try await activeHandler(request)
  }
}

private struct Issue706UnavailableLocalModel: AskPurePTLocalModelProtocol {
  let modelName: String = "issue706-unavailable"
  let availability: AskPurePTLocalModelAvailability = .unavailable(.deviceNotEligible)

  func planToolCall(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String
  ) async throws -> AskPurePTLocalToolPlan {
    .clarify(prompt: "unused", options: [])
  }

  func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
    ""
  }
}

/// App-level regression tests connecting the opt-in external provider to Ask PurePT on iOS.
@Suite("Issue #706 — External AI Provider in Ask PurePT", .serialized)
@MainActor
struct Issue706ExternalAIAskPurePTTests {
  private struct Fixture {
    let suite: String
    let defaults: UserDefaults
    let store: PurePTStore
    let profile: ServerProfile
    let configStore: AskPurePTExternalProviderConfigStore
    let credStore: AskPurePTExternalProviderCredentialStore
    let transport: Issue706MockExternalTransport
    let configuration: AskPurePTExternalProviderConfiguration
    let controller: MobileAskPurePTController

    func cleanup() {
      defaults.removePersistentDomain(forName: suite)
    }
  }

  private func makeFixture(
    hasProAccess: Bool = true,
    isEnabled: Bool = true,
    responseHandler:
      @escaping @Sendable (AskPurePTExternalHTTPRequest) async throws ->
      AskPurePTExternalHTTPResponse = { _ in
        let body =
          #"{"message":{"role":"assistant","content":"External summary ready."},"done":true}"#
        return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
      }
  ) throws -> Fixture {
    let suite = "com.purept.ios.tests.issue706.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = ServerProfile(
      id: UUID(),
      name: "Lab-Box",
      host: "192.0.2.10",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    try store.saveProfiles([profile])
    store.setSelectedProfileID(profile.id)

    let configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
    let credStore = AskPurePTExternalProviderCredentialStore(
      secretStore: InMemoryCredentialStore()
    )
    let configuration = AskPurePTExternalProviderConfiguration(
      isEnabled: isEnabled,
      kind: .ollama,
      endpointURLString: "https://ollama.example.invalid:11434",
      modelName: "llama3.2"
    )
    configStore.saveConfiguration(configuration)
    try credStore.saveAPIKey(
      "sk-synth-ios-706",
      for: .ollama,
      endpointOrigin: configuration.normalizedOrigin
    )

    let transport = Issue706MockExternalTransport(handler: responseHandler)
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      hasProAccess: hasProAccess,
      model: Issue706UnavailableLocalModel(),
      externalConfigStore: configStore,
      externalCredentialStore: credStore,
      externalHTTPTransport: transport
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id],
      connectionFingerprint: "fp-706"
    )
    return Fixture(
      suite: suite,
      defaults: defaults,
      store: store,
      profile: profile,
      configStore: configStore,
      credStore: credStore,
      transport: transport,
      configuration: configuration,
      controller: controller
    )
  }

  @Test("Zero automatic requests, zero on decline, one request to approved target on confirm")
  func previewDeclineAndApproveFlow() async throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    await fixture.controller.ask("Show tasks with tracker errors")
    let localCard = try #require(fixture.controller.cards.first)
    #expect(fixture.transport.requests.isEmpty)
    #expect(!localCard.provenance.isExternal)
    #expect(fixture.controller.canRequestExternalSummary(for: localCard))

    // Preparing the minimized preview must not transmit any HTTP request.
    await fixture.controller.prepareExternalShare(for: localCard.id)
    let pending = try #require(fixture.controller.pendingExternalShare)
    #expect(fixture.transport.requests.isEmpty)
    #expect(pending.preview.destination.displayLabel.contains("Ollama"))
    #expect(
      pending.configurationSnapshot.redactedEndpointLabel.contains("ollama.example.invalid")
    )
    #expect(!pending.preview.sanitizedPayloadJSON.contains("sk-synth-ios-706"))
    #expect(!pending.preview.sanitizedPayloadJSON.contains("192.0.2.10"))

    // Declining must keep the local card and perform zero network requests.
    fixture.controller.declinePendingExternalShare()
    #expect(fixture.controller.pendingExternalShare == nil)
    #expect(fixture.transport.requests.isEmpty)
    let cardAfterDecline = try #require(fixture.controller.cards.first)
    #expect(cardAfterDecline.facts == localCard.facts)
    #expect(!cardAfterDecline.provenance.isExternal)

    // Re-prepare and explicitly approve: exactly one request to the configured target.
    await fixture.controller.prepareExternalShare(for: localCard.id)
    #expect(fixture.controller.pendingExternalShare != nil)
    await fixture.controller.approvePendingExternalShare()

    #expect(fixture.transport.requests.count == 1)
    let sent = try #require(fixture.transport.requests.first)
    #expect(sent.url.host == "ollama.example.invalid")
    #expect(sent.url.port == 11434)
    #expect(fixture.controller.pendingExternalShare == nil)

    let updated = try #require(fixture.controller.cards.first)
    #expect(
      updated.provenance
        == .externalProvider(providerID: "ollama", modelName: "llama3.2")
    )
    #expect(updated.explanation == "External summary ready.")
    #expect(updated.externalProviderNote == nil)
    #expect(!updated.facts.isEmpty)
    #expect(!fixture.controller.canRequestExternalSummary(for: updated))
  }

  @Test("External provider failure preserves local results and records redacted notice")
  func failurePreservesLocalResults() async throws {
    let fixture = try makeFixture { _ in
      AskPurePTExternalHTTPResponse(statusCode: 503, body: Data("unavailable".utf8))
    }
    defer { fixture.cleanup() }

    await fixture.controller.ask("Show tasks with tracker errors")
    let localCard = try #require(fixture.controller.cards.first)
    let originalSummary = localCard.summary
    let originalFacts = localCard.facts

    await fixture.controller.prepareExternalShare(for: localCard.id)
    await fixture.controller.approvePendingExternalShare()

    #expect(fixture.transport.requests.count == 1)
    let preserved = try #require(fixture.controller.cards.first)
    #expect(preserved.summary == originalSummary)
    #expect(preserved.facts == originalFacts)
    #expect(!preserved.provenance.isExternal)
    #expect(preserved.externalProviderNote != nil)
    #expect(fixture.controller.externalShareErrorMessage != nil)
  }

  @Test("Free tier and Pro revocation block external previews with zero network requests")
  func proGatingAndRevocation() async throws {
    let freeFixture = try makeFixture(hasProAccess: false)
    defer { freeFixture.cleanup() }
    #expect(!freeFixture.controller.isExternalProviderConfigured)
    await freeFixture.controller.ask("Show live transfer status")
    #expect(freeFixture.controller.cards.isEmpty)
    #expect(freeFixture.transport.requests.isEmpty)

    let proFixture = try makeFixture(hasProAccess: true)
    defer { proFixture.cleanup() }
    await proFixture.controller.ask("Show tasks with tracker errors")
    let card = try #require(proFixture.controller.cards.first)
    await proFixture.controller.prepareExternalShare(for: card.id)
    #expect(proFixture.controller.pendingExternalShare != nil)

    // Revoking Pro clears pending preview and prevents sending.
    proFixture.controller.handleEntitlementChange(hasProAccess: false)
    #expect(proFixture.controller.pendingExternalShare == nil)
    #expect(!proFixture.controller.isExternalProviderConfigured)
    await proFixture.controller.approvePendingExternalShare()
    #expect(proFixture.transport.requests.isEmpty)
  }

  @Test("Scope change clears pending external preview with zero network requests")
  func scopeChangeClearsPendingPreview() async throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    await fixture.controller.ask("Show tasks with tracker errors")
    let card = try #require(fixture.controller.cards.first)
    await fixture.controller.prepareExternalShare(for: card.id)
    #expect(fixture.controller.pendingExternalShare != nil)

    let otherServerID = UUID()
    fixture.controller.handleScopeChange(
      serverID: otherServerID,
      isCombined: false,
      serverName: "Other-Box",
      authorizedServerIDs: [otherServerID],
      connectionFingerprint: "fp-other"
    )
    #expect(fixture.controller.pendingExternalShare == nil)
    #expect(fixture.transport.requests.isEmpty)
  }

  @Test("Concurrent double-approval sends once and preserves succeeded provenance")
  func concurrentDoubleApprovalSendsOnceAndPreservesSuccess() async throws {
    let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
    let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
    let fixture = try makeFixture { _ in
      enteredContinuation.yield()
      for await _ in releaseStream {
        break
      }
      let body =
        #"{"message":{"role":"assistant","content":"Single approved reply."},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    defer {
      releaseContinuation.finish()
      enteredContinuation.finish()
      fixture.cleanup()
    }

    await fixture.controller.ask("Show tasks with tracker errors")
    let card = try #require(fixture.controller.cards.first)
    await fixture.controller.prepareExternalShare(for: card.id)
    #expect(fixture.controller.pendingExternalShare != nil)

    let firstApproval = Task { @MainActor in
      await fixture.controller.approvePendingExternalShare()
    }
    for await _ in enteredStream {
      break
    }

    // Re-entrant approval and prepare while in-flight must be ignored.
    let secondApproval = Task { @MainActor in
      await fixture.controller.approvePendingExternalShare()
    }
    let concurrentPrepare = Task { @MainActor in
      await fixture.controller.prepareExternalShare(for: card.id)
    }
    await secondApproval.value
    await concurrentPrepare.value

    releaseContinuation.yield()
    releaseContinuation.finish()
    await firstApproval.value

    #expect(fixture.transport.requests.count == 1)
    #expect(fixture.controller.externalShareErrorMessage == nil)
    #expect(fixture.controller.pendingExternalShare == nil)
    let updated = try #require(fixture.controller.cards.first)
    #expect(
      updated.provenance
        == .externalProvider(providerID: "ollama", modelName: "llama3.2")
    )
    #expect(updated.explanation == "Single approved reply.")
  }

  @Test("Empty or sanitized-to-empty provider reply preserves local result")
  func emptySanitizedReplyPreservesLocalResult() async throws {
    let fixture = try makeFixture { _ in
      let body = #"{"message":{"role":"assistant","content":"   "},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    defer { fixture.cleanup() }

    await fixture.controller.ask("Show tasks with tracker errors")
    let localCard = try #require(fixture.controller.cards.first)
    let originalSummary = localCard.summary
    let originalFacts = localCard.facts
    let originalExplanation = localCard.explanation

    await fixture.controller.prepareExternalShare(for: localCard.id)
    await fixture.controller.approvePendingExternalShare()

    #expect(fixture.transport.requests.count == 1)
    let preserved = try #require(fixture.controller.cards.first)
    #expect(preserved.summary == originalSummary)
    #expect(preserved.facts == originalFacts)
    #expect(preserved.explanation == originalExplanation)
    #expect(!preserved.provenance.isExternal)
    #expect(preserved.externalProviderNote != nil)
    #expect(fixture.controller.externalShareErrorMessage != nil)
  }

  @Test("Updated observation timestamp and metadata apply consistently on external success")
  func changedObservationUpdatesCardConsistently() async throws {
    final class ClockBox: @unchecked Sendable {
      private let lock = NSLock()
      private var date: Date

      init(_ initial: Date) {
        self.date = initial
      }

      func now() -> Date {
        lock.withLock { date }
      }

      func set(_ next: Date) {
        lock.withLock { date = next }
      }
    }

    let t1 = Date(timeIntervalSince1970: 1_700_000_000)
    let t2 = Date(timeIntervalSince1970: 1_700_000_600)
    let clock = ClockBox(t1)

    let suite = "com.purept.ios.tests.issue706.clock.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = ServerProfile(
      id: UUID(),
      name: "Lab-Clock",
      host: "192.0.2.20",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    try store.saveProfiles([profile])
    store.setSelectedProfileID(profile.id)

    let configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
    let credStore = AskPurePTExternalProviderCredentialStore(
      secretStore: InMemoryCredentialStore()
    )
    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "https://ollama.example.invalid:11434",
      modelName: "llama3.2"
    )
    configStore.saveConfiguration(config)
    try credStore.saveAPIKey(
      "sk-synth-ios-706-clock",
      for: .ollama,
      endpointOrigin: config.normalizedOrigin
    )
    let transport = Issue706MockExternalTransport { _ in
      let body =
        #"{"message":{"role":"assistant","content":"Updated external reply."},"done":true}"#
      return AskPurePTExternalHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      hasProAccess: true,
      model: Issue706UnavailableLocalModel(),
      externalConfigStore: configStore,
      externalCredentialStore: credStore,
      externalHTTPTransport: transport,
      nowProvider: { clock.now() }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id],
      connectionFingerprint: "fp-clock"
    )

    await controller.ask("Show tasks with tracker errors")
    let localCard = try #require(controller.cards.first)
    #expect(localCard.observedAt == t1)

    clock.set(t2)
    await controller.prepareExternalShare(for: localCard.id)
    await controller.approvePendingExternalShare()

    let updated = try #require(controller.cards.first)
    #expect(updated.observedAt == t2)
    #expect(
      updated.provenance
        == .externalProvider(providerID: "ollama", modelName: "llama3.2")
    )
    #expect(updated.explanation == "Updated external reply.")
  }
}
