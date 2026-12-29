import PurePTCore
import SwiftUI

/// Entry point for the PurePT iPhone and iPad application.
@main
struct PurePTMobileApp: App {
  @Environment(\.scenePhase) private var scenePhase
  @State private var model = MobileShellModel(
    environment: .live(), deferServerLoadUntilActive: true)

  var body: some Scene {
    WindowGroup {
      MobileShellView(model: model)
        .preferredColorScheme(model.appearanceMode.colorScheme)
        .environment(\.locale, model.languageMode.effectiveLocale)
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
