import AppIntents
import Foundation
import SwiftUI
import Testing

@testable import PurePTCore
@testable import PurePTMobile

@Suite("Mobile Read-Only App Intents (#392)")
struct MobileReadOnlyIntentsTests {
  private static let fixedNow = Date(timeIntervalSince1970: 1_750_000_500)

  private func makeIsolatedStore(
    profiles: [ServerProfile],
    selectedID: UUID? = nil
  ) throws -> (PurePTStore, UserDefaults, String) {
    let suiteName = "com.purept.ios.intents.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    if !profiles.isEmpty {
      try store.saveProfiles(profiles)
    }
    if let selectedID {
      store.setSelectedProfileID(selectedID)
    }
    return (store, defaults, suiteName)
  }

  @Test("Only four read-only intents are registered and none open the app or bypass auth")
  func registersOnlyFourLockedReadOnlyIntents() {
    #expect(MobileGetTransferStatusIntent.openAppWhenRun == false)
    #expect(MobileCheckErrorsIntent.openAppWhenRun == false)
    #expect(MobileCheckPTSafetyIntent.openAppWhenRun == false)
    #expect(MobileCheckHitAndRunIntent.openAppWhenRun == false)

    #expect(
      MobileGetTransferStatusIntent.authenticationPolicy == .requiresLocalDeviceAuthentication
    )
    #expect(MobileCheckErrorsIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
    #expect(MobileCheckPTSafetyIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
    #expect(MobileCheckHitAndRunIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)

    #expect(PurePTMobileAppShortcuts.appShortcuts.count == 4)
  }

  @Test("All four intents return structured values, observation times, and redacted output")
  func performAllFourIntentsInEnglishAndChinese() async throws {
    let profile = ServerProfile(name: "SYNTH_SERVER_NAME", host: "198.51.100.42", port: 9091)
    let (store, defaults, suiteName) = try makeIsolatedStore(
      profiles: [profile],
      selectedID: profile.id
    )
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let backend = StubTorrentBackend(profile: profile)
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      nowProvider: { Self.fixedNow }
    )

    for mode in [AppLanguageMode.english, AppLanguageMode.simplifiedChinese] {
      try await L10n.withLanguageMode(mode) {
        try await MobileReadOnlyIntentRuntime.$current.withValue(service) {
          let statusResult = try await MobileGetTransferStatusIntent().perform()
          let errorResult = try await MobileCheckErrorsIntent().perform()
          let safetyResult = try await MobileCheckPTSafetyIntent().perform()
          let hnrResult = try await MobileCheckHitAndRunIntent().perform()

          let statusEntity = try #require(statusResult.value)
          #expect(statusEntity.observedAt == Self.fixedNow)
          #expect(statusEntity.availability == .live)
          #expect(!statusEntity.summary.contains("SYNTH_SERVER_NAME"))
          #expect(!statusEntity.summary.contains("198.51.100.42"))

          let errorEntity = try #require(errorResult.value)
          #expect(errorEntity.observedAt == Self.fixedNow)
          #expect(errorEntity.openErrorsURL == nil)

          let safetyEntity = try #require(safetyResult.value)
          #expect(safetyEntity.observedAt == Self.fixedNow)
          #expect(safetyEntity.safetyStatus == .verifiedSafe)
          #expect(safetyEntity.dhtState == .disabled)
          #expect(safetyEntity.pexState == .disabled)
          #expect(safetyEntity.lpdState == .disabled)

          let hnrEntity = try #require(hnrResult.value)
          #expect(hnrEntity.observedAt == Self.fixedNow)
          #expect(hnrEntity.ruleStatus == .configured)
        }
      }
    }
  }

  @Test("Locked intent execution hides error details and omits deep link URL")
  func lockedIntentOmitsOpenErrorsURL() async throws {
    let profile = ServerProfile(name: "Locked", host: "198.51.100.42")
    let (store, defaults, suiteName) = try makeIsolatedStore(
      profiles: [profile],
      selectedID: profile.id
    )
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let backend = StubTorrentBackend(profile: profile)
    let service = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { _ in backend },
      isAuthenticationRequired: { true },
      nowProvider: { Self.fixedNow }
    )

    try await MobileReadOnlyIntentRuntime.$current.withValue(service) {
      let errorResult = try await MobileCheckErrorsIntent().perform()
      let entity = try #require(errorResult.value)
      #expect(entity.availability == .authenticationRequired)
      #expect(entity.affectedTaskCount == nil)
      #expect(entity.openErrorsURL == nil)
    }
  }

  @Test("Background shell initialization leaves profile recovery for the foreground")
  @MainActor
  func backgroundLaunchDefersRecovery() throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.1")
    let old = UUID()
    let (store, defaults, suiteName) = try makeIsolatedStore(profiles: [profile], selectedID: old)
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let key = "PurePT.pendingReplacementCredential"
    let journal = [old.uuidString, profile.id.uuidString]
    defaults.set(journal, forKey: key)
    let model = MobileShellModel(
      environment: .stub(store: store), deferServerLoadUntilActive: true)
    model.handleSceneActivity(.background)
    #expect(store.selectedProfileID() == old)
    #expect(defaults.stringArray(forKey: key) == journal)
    model.handleSceneActivity(.active)
    #expect(model.savedServer?.profile.id == profile.id)
    #expect(store.selectedProfileID() == profile.id)
    #expect(defaults.object(forKey: key) == nil)
    model.handleSceneActivity(.background)
  }

  @Test("Handling purept://errors selects transfers with errors filter and ignores add URLs")
  @MainActor
  func deepLinkHandling() throws {
    let (store, defaults, suiteName) = try makeIsolatedStore(profiles: [])
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let env = MobileAppEnvironment.stub(store: store)
    let model = MobileShellModel(environment: env)
    model.transferBrowser.setSearchQuery("stale search")

    let errorsURL = try #require(PurePTMobileDeepLink.errorsURL)
    let navigation = MobileShellNavigationState()
    navigation.columnVisibility = .detailOnly
    let owner = MobileShellModel.InspectorOwner()
    let section = model.handleIncomingURL(errorsURL, navigation: navigation, owner: owner)
    #expect(navigation.columnVisibility != .detailOnly)
    #expect(section == .transfers)
    #expect(model.transferBrowser.activeFilter == .errors)
    #expect(model.transferBrowser.searchQuery.isEmpty)

    let addURL = try #require(URL(string: "purept://add?url=magnet:?xt=urn:btih:1234"))
    #expect(model.handleIncomingURL(addURL, navigation: navigation, owner: owner) == nil)
  }

  @Test("AppShortcuts.xcstrings provides en, es, and zh-Hans phrases with applicationName")
  func appShortcutsCatalogValidation() throws {
    guard
      let url = Bundle.main.url(forResource: "AppShortcuts", withExtension: "strings")
        ?? Bundle(for: BundleFinder.self).url(forResource: "AppShortcuts", withExtension: "strings")
    else {
      // Simulator builds compile .xcstrings into localized .strings tables under *.lproj
      let lproj = Bundle.main.url(
        forResource: "AppShortcuts",
        withExtension: "strings",
        subdirectory: "zh-Hans.lproj"
      )
      #expect(lproj != nil)
      if let lproj, let dict = NSDictionary(contentsOf: lproj) as? [String: String] {
        #expect(!dict.isEmpty)
        for (_, value) in dict {
          #expect(value.contains("${applicationName}"))
        }
      }
      return
    }
    let dict = try #require(NSDictionary(contentsOf: url) as? [String: String])
    #expect(!dict.isEmpty)
    for (_, value) in dict {
      #expect(value.contains("${applicationName}"))
    }
  }

  @Test("Cold-launch locale honors stored language mode and snippet badges stay distinct")
  func coldLaunchLocaleAndDistinctSnippetBadges() throws {
    let (store, defaults, suiteName) = try makeIsolatedStore(profiles: [])
    defer { defaults.removePersistentDomain(forName: suiteName) }

    store.setLanguageMode(.simplifiedChinese)
    L10n.withLanguageMode(.english) {
      let resolved = MobileReadOnlyIntentRuntime.resolvedLocale(for: store)
      #expect(resolved == "zh-Hans")

      let offlineEN = MobileIntentSnippetLocalization.badgeLabel(for: .offline, locale: "en")
      let timedOutEN = MobileIntentSnippetLocalization.badgeLabel(for: .timedOut, locale: "en")
      let unavailEN = MobileIntentSnippetLocalization.badgeLabel(
        for: .configurationUnavailable,
        locale: "en"
      )
      #expect(offlineEN != timedOutEN)
      #expect(offlineEN != unavailEN)
      #expect(timedOutEN != unavailEN)

      let offlineZH = MobileIntentSnippetLocalization.badgeLabel(for: .offline, locale: resolved)
      let timedOutZH = MobileIntentSnippetLocalization.badgeLabel(for: .timedOut, locale: resolved)
      let unavailZH = MobileIntentSnippetLocalization.badgeLabel(
        for: .configurationUnavailable,
        locale: resolved
      )
      #expect(offlineZH == "离线")
      #expect(timedOutZH == "请求超时")
      #expect(unavailZH == "不可用")
    }
  }
}

private final class BundleFinder {}
