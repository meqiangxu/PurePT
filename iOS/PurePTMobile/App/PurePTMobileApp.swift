import SwiftUI

/// Entry point for the PurePT iPhone and iPad application.
@main
struct PurePTMobileApp: App {
  @State private var model = MobileShellModel(environment: .live())

  var body: some Scene {
    WindowGroup {
      MobileShellView(model: model)
    }
  }
}
