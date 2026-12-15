#if canImport(WidgetKit) && canImport(SwiftUI)
  import PurePTWidget
  import SwiftUI
  import WidgetKit

  @main
  struct PurePTWidgetExtensionMain {
    static func main() {
      PurePTWidgetBundle.main()
    }
  }
#endif
