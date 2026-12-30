import AppIntents
import Foundation
import PurePTCore
import SwiftUI
import UIKit

/// Deep links offered exclusively on explicit user tap from App Intent snippets.
enum PurePTMobileDeepLink {
  /// Opens the Errors-filtered transfer list privately inside PurePT.
  static let errorsURL: URL? = URL(string: "purept://errors")
}

/// Task-local runtime allowing parallel tests to inject isolated read-only query services.
enum MobileReadOnlyIntentRuntime: Sendable {
  @TaskLocal static var current: MobileReadOnlyQueryService?

  static func resolvedService() -> MobileReadOnlyQueryService {
    current ?? makeLiveService()
  }

  static func makeLiveService() -> MobileReadOnlyQueryService {
    let environment = MobileAppEnvironment.live()
    return MobileReadOnlyQueryService(
      store: environment.store,
      backendFactory: environment.backendFactory,
      isAuthenticationRequired: {
        await MainActor.run {
          !UIApplication.shared.isProtectedDataAvailable
        }
      }
    )
  }

  static func resolvedLocale() -> String {
    if current != nil {
      return L10n.currentLocale
    }
    return resolvedLocale(for: MobileAppEnvironment.live().store)
  }

  static func resolvedLocale(for store: PurePTStore) -> String {
    store.loadLanguageMode().effectiveLocale.identifier
  }
}

/// Read-only query returning upload/download speeds, active/total task counts, and Turtle Mode.
struct MobileGetTransferStatusIntent: AppIntent {
  static var title: LocalizedStringResource { "Get Transfer Status" }

  static var description: IntentDescription {
    IntentDescription(
      "Check upload and download rates, active and total task counts, and Turtle Mode status."
    )
  }

  static var openAppWhenRun: Bool { false }
  static var authenticationPolicy: IntentAuthenticationPolicy {
    .requiresLocalDeviceAuthentication
  }

  func perform() async throws
    -> some IntentResult & ReturnsValue<MobileTransferStatusEntity> & ProvidesDialog
    & ShowsSnippetView
  {
    let locale = MobileReadOnlyIntentRuntime.resolvedLocale()
    let result = await MobileReadOnlyIntentRuntime.resolvedService().getTransferStatus(
      locale: locale
    )
    let entity = MobileTransferStatusEntity(from: result)
    return .result(
      value: entity,
      dialog: IntentDialog("\(result.spokenDialog)"),
      view: MobileTransferStatusSnippetView(result: result, locale: locale)
    )
  }
}

/// Read-only query returning affected task count and tracker/local error breakdown.
struct MobileCheckErrorsIntent: AppIntent {
  static var title: LocalizedStringResource { "Check Errors" }

  static var description: IntentDescription {
    IntentDescription(
      "Check affected task count and a tracker versus local error breakdown on the selected server."
    )
  }

  static var openAppWhenRun: Bool { false }
  static var authenticationPolicy: IntentAuthenticationPolicy {
    .requiresLocalDeviceAuthentication
  }

  func perform() async throws
    -> some IntentResult & ReturnsValue<MobileErrorCheckEntity> & ProvidesDialog
    & ShowsSnippetView
  {
    let locale = MobileReadOnlyIntentRuntime.resolvedLocale()
    let result = await MobileReadOnlyIntentRuntime.resolvedService().checkErrors(
      locale: locale
    )
    let entity = MobileErrorCheckEntity(from: result)
    return .result(
      value: entity,
      dialog: IntentDialog("\(result.spokenDialog)"),
      view: MobileErrorCheckSnippetView(result: result, locale: locale)
    )
  }
}

/// Read-only query checking PT Safe Mode and DHT, PEX, and LPD states where known.
struct MobileCheckPTSafetyIntent: AppIntent {
  static var title: LocalizedStringResource { "Check PT Safety" }

  static var description: IntentDescription {
    IntentDescription(
      "Check whether PT Safe Mode is verified safe, unsafe, or unavailable on the selected server."
    )
  }

  static var openAppWhenRun: Bool { false }
  static var authenticationPolicy: IntentAuthenticationPolicy {
    .requiresLocalDeviceAuthentication
  }

  func perform() async throws
    -> some IntentResult & ReturnsValue<MobilePTSafetyEntity> & ProvidesDialog
    & ShowsSnippetView
  {
    let locale = MobileReadOnlyIntentRuntime.resolvedLocale()
    let result = await MobileReadOnlyIntentRuntime.resolvedService().checkPTSafety(
      locale: locale
    )
    let entity = MobilePTSafetyEntity(from: result)
    return .result(
      value: entity,
      dialog: IntentDialog("\(result.spokenDialog)"),
      view: MobilePTSafetySnippetView(result: result, locale: locale)
    )
  }
}

/// Read-only query reporting H&R protected task count and nearest remaining seeding obligation.
struct MobileCheckHitAndRunIntent: AppIntent {
  static var title: LocalizedStringResource { "Check H&R Protection" }

  static var description: IntentDescription {
    IntentDescription(
      "Check H&R protected task count and nearest remaining seeding obligation."
    )
  }

  static var openAppWhenRun: Bool { false }
  static var authenticationPolicy: IntentAuthenticationPolicy {
    .requiresLocalDeviceAuthentication
  }

  func perform() async throws
    -> some IntentResult & ReturnsValue<MobileHitAndRunEntity> & ProvidesDialog
    & ShowsSnippetView
  {
    let locale = MobileReadOnlyIntentRuntime.resolvedLocale()
    let result = await MobileReadOnlyIntentRuntime.resolvedService().checkHitAndRunProtection(
      locale: locale
    )
    let entity = MobileHitAndRunEntity(from: result)
    return .result(
      value: entity,
      dialog: IntentDialog("\(result.spokenDialog)"),
      view: MobileHitAndRunSnippetView(result: result, locale: locale)
    )
  }
}

/// Registers only the four read-only PurePT queries for Siri and Shortcuts on iOS/iPadOS.
struct PurePTMobileAppShortcuts: AppShortcutsProvider {
  static var shortcutTileColor: ShortcutTileColor { .blue }

  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: MobileGetTransferStatusIntent(),
      phrases: [
        "Check \(.applicationName) status",
        "Get \(.applicationName) transfer status",
      ],
      shortTitle: "Get Transfer Status",
      systemImageName: "arrow.up.arrow.down.circle"
    )

    AppShortcut(
      intent: MobileCheckErrorsIntent(),
      phrases: [
        "Check \(.applicationName) errors",
        "Check \(.applicationName) issues",
      ],
      shortTitle: "Check Errors",
      systemImageName: "exclamationmark.triangle"
    )

    AppShortcut(
      intent: MobileCheckPTSafetyIntent(),
      phrases: [
        "Check \(.applicationName) PT safety",
        "Is \(.applicationName) PT safe",
      ],
      shortTitle: "Check PT Safety",
      systemImageName: "lock.shield"
    )

    AppShortcut(
      intent: MobileCheckHitAndRunIntent(),
      phrases: [
        "Check \(.applicationName) H and R protection",
        "Check \(.applicationName) seeding rules",
      ],
      shortTitle: "Check H&R Protection",
      systemImageName: "clock.badge.exclamationmark"
    )
  }
}
