#if canImport(WidgetKit) && canImport(SwiftUI)
  import PurePTWidget
  import SwiftUI
  import WidgetKit

  @main
  struct PurePTWidgetExtensionMain: WidgetBundle {
    var body: some Widget {
      PurePTStatusWidget()
    }
  }
#endif
