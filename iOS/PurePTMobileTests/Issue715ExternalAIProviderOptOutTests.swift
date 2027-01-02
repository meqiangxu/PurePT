import Foundation
import PurePTCore
import PurePTFoundationModels
import XCTest

@testable import PurePTMobile

/// Regression tests verifying invalid endpoint drafts persist opt-out and restore key presence.
@MainActor
final class Issue715ExternalAIProviderOptOutTests: XCTestCase {
  private struct Fixture {
    let suite: String
    let defaults: UserDefaults
    let configStore: AskPurePTExternalProviderConfigStore
    let credentialStore: AskPurePTExternalProviderCredentialStore
    let initialConfig: AskPurePTExternalProviderConfiguration

    func cleanup() {
      defaults.removePersistentDomain(forName: suite)
    }
  }

  private func makeFixture() throws -> Fixture {
    let suite = "com.purept.ios.tests.issue715.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)
    let credentialStore = AskPurePTExternalProviderCredentialStore(
      secretStore: InMemoryCredentialStore()
    )
    let initialConfig = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://api.example-llm.invalid/v1",
      modelName: "gpt-4o-mini"
    )
    configStore.saveConfiguration(initialConfig)
    try credentialStore.saveAPIKey(
      "sk-synth-ios-715",
      for: .openAICompatible,
      endpointOrigin: initialConfig.normalizedOrigin
    )
    return Fixture(
      suite: suite,
      defaults: defaults,
      configStore: configStore,
      credentialStore: credentialStore,
      initialConfig: initialConfig
    )
  }

  func testInvalidPastePersistsDisabledFlagWithoutPersistingDraft() throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    var state = ExternalAIProviderSettingsState(configuration: fixture.initialConfig)
    state.reload(configStore: fixture.configStore, credentialStore: fixture.credentialStore)
    XCTAssertTrue(state.configuration.isEnabled)
    XCTAssertTrue(state.hasStoredAPIKey)

    state.handleEndpointChange(
      "https://api.example-llm.invalid/v1?api_key=leak",
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    // Simulate SwiftUI firing onChange(of: isEnabled) immediately after handleEndpointChange.
    state.handleEnabledChange(false, configStore: fixture.configStore)

    XCTAssertFalse(state.configuration.isEnabled)
    XCTAssertFalse(state.hasStoredAPIKey)
    XCTAssertTrue(state.hasUnsafeEndpointDraft)
    XCTAssertNotNil(state.statusBannerMessage)

    var reloadedState = ExternalAIProviderSettingsState(
      configuration: fixture.configStore.loadConfiguration()
    )
    reloadedState.reload(
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    XCTAssertFalse(reloadedState.configuration.isEnabled)
    XCTAssertEqual(
      reloadedState.configuration.endpointURLString,
      fixture.initialConfig.endpointURLString
    )
    XCTAssertEqual(reloadedState.configuration.modelName, fixture.initialConfig.modelName)
    XCTAssertTrue(reloadedState.hasStoredAPIKey)
  }

  func testRecoveringSameOriginFromInvalidPasteRestoresStoredAPIKeyPresence() throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    var state = ExternalAIProviderSettingsState(configuration: fixture.initialConfig)
    state.reload(configStore: fixture.configStore, credentialStore: fixture.credentialStore)
    XCTAssertTrue(state.hasStoredAPIKey)

    state.handleEndpointChange(
      "https://api.example-llm.invalid/v1?token=secret",
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    state.handleEnabledChange(false, configStore: fixture.configStore)
    XCTAssertFalse(state.hasStoredAPIKey)
    XCTAssertFalse(state.configuration.isEnabled)

    // Restore the exact original valid origin in one edit.
    state.handleEndpointChange(
      fixture.initialConfig.endpointURLString,
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    XCTAssertTrue(state.hasStoredAPIKey)
    XCTAssertFalse(state.hasUnsafeEndpointDraft)
    XCTAssertFalse(state.configuration.isEnabled)
    XCTAssertNil(state.statusBannerMessage)

    let persisted = fixture.configStore.loadConfiguration()
    XCTAssertFalse(persisted.isEnabled)
    XCTAssertEqual(persisted.endpointURLString, fixture.initialConfig.endpointURLString)
    XCTAssertTrue(
      fixture.credentialStore.hasAPIKey(
        for: .openAICompatible,
        endpointOrigin: fixture.initialConfig.normalizedOrigin
      )
    )
  }

  func testRecoveringDifferentOriginUpdatesOriginAndKeyPresence() throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    var state = ExternalAIProviderSettingsState(configuration: fixture.initialConfig)
    state.reload(configStore: fixture.configStore, credentialStore: fixture.credentialStore)

    state.handleEndpointChange(
      "https://user:pass@api.example-llm.invalid/v1",
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    XCTAssertFalse(state.hasStoredAPIKey)

    let alternateURL = "https://other.example-llm.invalid/v1"
    state.handleEndpointChange(
      alternateURL,
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    XCTAssertFalse(state.hasUnsafeEndpointDraft)
    XCTAssertFalse(state.hasStoredAPIKey)
    XCTAssertFalse(state.configuration.isEnabled)
    XCTAssertEqual(state.lastSavedOrigin, "https://other.example-llm.invalid")
    XCTAssertEqual(fixture.configStore.loadConfiguration().endpointURLString, alternateURL)
    XCTAssertFalse(fixture.configStore.loadConfiguration().isEnabled)
  }

  func testEnablingWhileEndpointDraftIsInvalidDoesNotPersist() throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    var state = ExternalAIProviderSettingsState(configuration: fixture.initialConfig)
    state.reload(configStore: fixture.configStore, credentialStore: fixture.credentialStore)

    state.handleEndpointChange(
      "https://api.example-llm.invalid/v1#fragment",
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    XCTAssertFalse(fixture.configStore.loadConfiguration().isEnabled)

    state.handleEnabledChange(true, configStore: fixture.configStore)
    XCTAssertFalse(state.configuration.isEnabled)
    XCTAssertTrue(state.hasUnsafeEndpointDraft)
    XCTAssertNotNil(state.statusBannerMessage)
    let persisted = fixture.configStore.loadConfiguration()
    XCTAssertFalse(persisted.isEnabled)
    XCTAssertEqual(persisted.endpointURLString, fixture.initialConfig.endpointURLString)

    // Restoring the original valid origin must keep sharing disabled.
    state.handleEndpointChange(
      fixture.initialConfig.endpointURLString,
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    XCTAssertFalse(state.configuration.isEnabled)
    XCTAssertFalse(fixture.configStore.loadConfiguration().isEnabled)
    XCTAssertTrue(state.hasStoredAPIKey)
  }

  func testModelNameEditWhileEndpointDraftIsInvalidPreservesWarningAndSkipsSave() throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }

    var state = ExternalAIProviderSettingsState(configuration: fixture.initialConfig)
    state.reload(configStore: fixture.configStore, credentialStore: fixture.credentialStore)

    state.handleEndpointChange(
      "https://api.example-llm.invalid/v1?api_key=leak",
      configStore: fixture.configStore,
      credentialStore: fixture.credentialStore
    )
    let warning = state.statusBannerMessage
    XCTAssertNotNil(warning)

    state.configuration.modelName = "gpt-4.1-mini"
    state.handleModelNameChange(configStore: fixture.configStore)

    XCTAssertTrue(state.hasUnsafeEndpointDraft)
    XCTAssertEqual(state.statusBannerMessage, warning)
    let persisted = fixture.configStore.loadConfiguration()
    XCTAssertFalse(persisted.isEnabled)
    XCTAssertEqual(persisted.endpointURLString, fixture.initialConfig.endpointURLString)
    XCTAssertEqual(persisted.modelName, fixture.initialConfig.modelName)
  }

  func testPersistDisabledStateHandlesEmptyAndCorruptPayloads() throws {
    let suite = "com.purept.ios.tests.issue715.store.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let configStore = AskPurePTExternalProviderConfigStore(userDefaults: defaults)

    // No saved config -> remains default disabled.
    configStore.persistDisabledState()
    XCTAssertFalse(configStore.loadConfiguration().isEnabled)
    XCTAssertNil(defaults.data(forKey: AskPurePTExternalProviderConfigStore.storageKey))

    // Valid enabled config -> flips only isEnabled to false.
    let valid = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .ollama,
      endpointURLString: "http://localhost:11434",
      modelName: "llama3.2"
    )
    configStore.saveConfiguration(valid)
    configStore.persistDisabledState()
    let disabled = configStore.loadConfiguration()
    XCTAssertFalse(disabled.isEnabled)
    XCTAssertEqual(disabled.endpointURLString, valid.endpointURLString)
    XCTAssertEqual(disabled.modelName, valid.modelName)

    // Corrupt/unsafe stored payload -> persistDisabledState refuses to rewrite it.
    let unsafe = AskPurePTExternalProviderConfiguration(
      isEnabled: true,
      kind: .openAICompatible,
      endpointURLString: "https://example.invalid/v1?key=leak",
      modelName: "gpt-4o-mini"
    )
    let rawUnsafe = try JSONEncoder().encode(unsafe)
    defaults.set(rawUnsafe, forKey: AskPurePTExternalProviderConfigStore.storageKey)
    configStore.persistDisabledState()
    XCTAssertEqual(
      defaults.data(forKey: AskPurePTExternalProviderConfigStore.storageKey), rawUnsafe)
  }
}
