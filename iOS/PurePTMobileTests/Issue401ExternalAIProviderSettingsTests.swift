import Foundation
import PurePTCore
import PurePTFoundationModels
import XCTest

@testable import PurePTMobile

/// Tests verifying iOS Pro gating, stub isolation, and origin-bound credential lifecycle.
@MainActor
final class Issue401ExternalAIProviderSettingsTests: XCTestCase {
  func testStubEnvironmentIsolatesConfigAndUsesOfflineTransport() async throws {
    let envA = MobileAppEnvironment.stub()
    let envB = MobileAppEnvironment.stub()

    let saved = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://localhost:11434",
      modelName: "llama3.2"
    )
    envA.externalAIConfigStore.saveConfiguration(saved)

    // Stub environments must not leak provider config across instances.
    XCTAssertFalse(envB.externalAIConfigStore.loadConfiguration().isEnabled)
    XCTAssertTrue(envB.externalAIConfigStore.loadConfiguration().endpointURLString.isEmpty)

    // Default stub HTTP transport must stay offline instead of using live URLSession.
    let url = try XCTUnwrap(URL(string: "http://localhost:11434/api/chat"))
    let request = AskPurePTExternalHTTPRequest(
      url: url,
      headers: ["Content-Type": "application/json"],
      body: Data("{}".utf8),
      timeoutSeconds: 10
    )
    do {
      _ = try await envA.externalAIHTTPTransport.perform(request)
      XCTFail("Expected offline stub transport to throw endpointUnavailable.")
    } catch let error as AskPurePTExternalProviderError {
      XCTAssertEqual(error, .endpointUnavailable(statusCode: nil))
    }
  }

  func testConfigStoreRejectsUnsafeEndpointComponents() {
    let suite = "com.purept.ios.tests.issue401.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
    XCTAssertFalse(store.loadConfiguration().isEnabled)

    let unsafeUserinfo = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://user:secret@example.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    store.saveConfiguration(unsafeUserinfo)
    XCTAssertTrue(store.loadConfiguration().endpointURLString.isEmpty)

    let unsafeQuery = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://example.invalid/v1?api_key=leak",
      modelName: "gpt-4o-mini"
    )
    store.saveConfiguration(unsafeQuery)
    XCTAssertTrue(store.loadConfiguration().endpointURLString.isEmpty)
  }

  func testCredentialLifecycleAndDisconnectResetState() throws {
    let suite = "com.purept.ios.tests.issue401.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    defer { defaults.removePersistentDomain(forName: suite) }

    let configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
    let credStore = AskPurePTExternalProviderCredentialStore(
      secretStore: InMemoryCredentialStore()
    )

    let config = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://api.example-llm.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    configStore.saveConfiguration(config)
    try credStore.saveAPIKey(
      "sk-synth-ios-401",
      for: .openAICompatible,
      endpointOrigin: config.normalizedOrigin
    )
    XCTAssertTrue(
      credStore.hasAPIKey(
        for: .openAICompatible,
        endpointOrigin: config.normalizedOrigin
      )
    )

    // Replace key and verify origin isolation.
    try credStore.replaceAPIKey(
      "sk-synth-ios-401-v2",
      for: .openAICompatible,
      endpointOrigin: config.normalizedOrigin
    )
    XCTAssertEqual(
      try credStore.loadAPIKey(
        for: .openAICompatible,
        endpointOrigin: config.normalizedOrigin
      ),
      "sk-synth-ios-401-v2"
    )
    XCTAssertFalse(
      credStore.hasAPIKey(
        for: .openAICompatible,
        endpointOrigin: "https://other.example.invalid"
      )
    )

    // Disconnect disables config and clears all stored keys.
    let reset = try configStore.disconnect(credentialStore: credStore)
    XCTAssertFalse(reset.isEnabled)
    XCTAssertTrue(reset.endpointURLString.isEmpty)
    XCTAssertTrue(try credStore.loadAllAPIKeys().isEmpty)
  }

  func testExternalAIProviderSettingsViewSupportsFreeAndProStates() {
    let env = MobileAppEnvironment.stub()
    let freeView = ExternalAIProviderSettingsView(
      hasProAccess: false,
      configStore: env.externalAIConfigStore,
      credentialStore: env.externalAICredentialStore,
      httpTransport: env.externalAIHTTPTransport,
      onOpenProOptions: {}
    )
    XCTAssertFalse(freeView.hasProAccess)

    let proView = ExternalAIProviderSettingsView(
      hasProAccess: true,
      configStore: env.externalAIConfigStore,
      credentialStore: env.externalAICredentialStore,
      httpTransport: env.externalAIHTTPTransport,
      onOpenProOptions: {}
    )
    XCTAssertTrue(proView.hasProAccess)
  }
}
