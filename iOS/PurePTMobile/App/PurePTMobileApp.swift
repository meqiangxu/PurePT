import PurePTCore
import SwiftUI

/// Entry point for the PurePT iPhone and iPad application.
@main
struct PurePTMobileApp: App {
  private static var isRunningXCTest: Bool {
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
  }

  @Environment(\.scenePhase) private var scenePhase
  @State private var model = MobileShellModel(
    environment: .live(),
    deferServerLoadUntilActive: true,
    enableAutomaticEntitlementRefresh: !PurePTMobileApp.isRunningXCTest
  )

  var body: some Scene {
    WindowGroup {
      MobileShellView(model: model)
        .preferredColorScheme(model.appearanceMode.colorScheme)
        .environment(\.locale, model.languageMode.effectiveLocale)
        .task {
          // Avoid racing SKTestSession or hitting Sandbox when hosted by XCTest.
          guard !Self.isRunningXCTest else {
            return
          }
          await model.startProEntitlementMonitoring()
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
          model.handleSceneActivity(Self.mapScenePhase(newPhase))
        }
    }
  }

  private static func mapScenePhase(_ phase: ScenePhase) -> TransferSceneActivity {
    switch phase {
    case .active:
      return .active
    case .inactive:
      return .inactive
    case .background:
      return .background
    @unknown default:
      return .inactive
    }
  }
}
