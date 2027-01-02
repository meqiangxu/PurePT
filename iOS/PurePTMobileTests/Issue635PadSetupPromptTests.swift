import Foundation
import PurePTCore
import SwiftUI
import Testing
import UIKit

@testable import PurePTMobile

@Suite("Issue #635 iPad Single Add Server Setup Prompt")
struct Issue635PadSetupPromptTests {
  private static func makeIsolatedStore(
    profiles: [ServerProfile] = []
  ) throws -> (PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue635.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    for profile in profiles {
      try store.upsertProfile(profile, credentialUpdate: .set)
    }
    if let first = profiles.first {
      store.setSelectedProfileID(first.id)
    }
    return (store, defaults, suite)
  }

  @MainActor
  private static func findSplitViewController(in root: UIViewController) -> UISplitViewController? {
    if let split = root as? UISplitViewController {
      return split
    }
    for child in root.children {
      if let found = findSplitViewController(in: child) {
        return found
      }
    }
    if let presented = root.presentedViewController {
      return findSplitViewController(in: presented)
    }
    return nil
  }

  @MainActor
  private static func isSupplementaryVisible(_ splitVC: UISplitViewController) -> Bool {
    guard splitVC.style == .tripleColumn else { return false }
    guard splitVC.viewController(for: .supplementary) != nil else { return false }
    switch splitVC.displayMode {
    case .oneBesideSecondary, .oneOverSecondary,
      .twoBesideSecondary, .twoOverSecondary, .twoDisplaceSecondary:
      return true
    case .secondaryOnly, .automatic:
      return false
    @unknown default:
      return false
    }
  }

  @MainActor
  private static func viewMatchesTarget(_ view: UIView, target: String) -> Bool {
    if view.accessibilityLabel == target {
      return true
    }
    if let label = view as? UILabel, label.text == target {
      return true
    }
    if let button = view as? UIButton {
      if button.currentTitle == target || button.configuration?.title == target {
        return true
      }
    }
    return false
  }

  @MainActor
  private static func countMatchingLabels(
    in root: UIView,
    matching target: String
  ) -> Int {
    var count = 0
    var visited = Set<ObjectIdentifier>()

    func visitChildren(of object: NSObject) {
      if let elements = object.accessibilityElements {
        for element in elements {
          visit(element as AnyObject)
        }
        return
      }
      let elementCount = object.accessibilityElementCount()
      if elementCount != NSNotFound && elementCount > 0 {
        for index in 0..<elementCount {
          if let child = object.accessibilityElement(at: index) {
            visit(child as AnyObject)
          }
        }
      }
    }

    func visit(_ object: AnyObject) {
      let identifier = ObjectIdentifier(object)
      guard visited.insert(identifier).inserted else { return }

      if let view = object as? UIView {
        if view.isHidden || view.alpha <= 0.01 {
          return
        }
        if viewMatchesTarget(view, target: target) {
          count += 1
        }
        visitChildren(of: view)
        for subview in view.subviews {
          visit(subview)
        }
      } else if let element = object as? NSObject {
        if element.accessibilityLabel == target {
          count += 1
        }
        visitChildren(of: element)
      }
    }

    visit(root)
    return count
  }

  @MainActor
  private static func flushLayout(_ host: UIViewController, window: UIWindow) {
    host.view.frame = window.bounds
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    host.view.layoutIfNeeded()
  }

  @MainActor
  private static func makeHostedWindow(
    model: MobileShellModel,
    navigation: MobileShellNavigationState,
    inspectorOwner: MobileShellModel.InspectorOwner,
    frame: CGRect,
    horizontalSizeClass: UIUserInterfaceSizeClass,
    colorScheme: ColorScheme = .light
  ) -> (UIWindow, UIHostingController<AnyView>) {
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first
    let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
    window.frame = frame
    window.traitOverrides.horizontalSizeClass = horizontalSizeClass
    let rootView = AnyView(
      MobileShellView(model: model, navigation: navigation, inspectorOwner: inspectorOwner)
        .preferredColorScheme(colorScheme)
        .environment(\.locale, model.languageMode.effectiveLocale)
    )
    let host = UIHostingController(rootView: rootView)
    host.traitOverrides.horizontalSizeClass = horizontalSizeClass
    window.rootViewController = host
    window.makeKeyAndVisible()
    flushLayout(host, window: window)
    return (window, host)
  }

  @Test("shouldShowDetailSetupPrompt defers to observed display mode before binding fallback")
  @MainActor
  func testSetupPromptVisibilityMatrix() {
    let nav = MobileShellNavigationState()

    // Default launch (`.doubleColumn`) hides detail duplicate before and after observer report.
    nav.columnVisibility = .doubleColumn
    #expect(!nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: nil))
    #expect(!nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: false))
    #expect(nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: true))

    // Three-column layout (`.all`) follows the same visibility rule.
    nav.columnVisibility = .all
    #expect(!nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: nil))
    #expect(!nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: false))
    #expect(nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: true))

    // `.automatic` fails safe before observer fires, then defers to observed display mode.
    nav.columnVisibility = .automatic
    #expect(nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: nil))
    #expect(!nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: false))
    #expect(nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: true))

    // `.detailOnly` fails safe before observer fires, then yields if system exposes content.
    nav.columnVisibility = .detailOnly
    #expect(nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: nil))
    #expect(!nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: false))
    #expect(nav.shouldShowDetailSetupPrompt(isDetailOnlyVisible: true))
  }

  @Test("Setup prompt strings are localized in English and Simplified Chinese")
  func testSetupPromptLocalization() {
    let descriptionKey =
      "Add a Transmission or qBittorrent server to browse and filter remote transfers."

    L10n.withLanguageMode(.english) {
      #expect(L10n.string("No Server Configured") == "No Server Configured")
      #expect(L10n.string("Add Server") == "Add Server")
      #expect(L10n.string(descriptionKey) == descriptionKey)
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(L10n.string("No Server Configured") != "No Server Configured")
      #expect(L10n.string("Add Server") != "Add Server")
      #expect(L10n.string(descriptionKey) != descriptionKey)
    }
  }

  @Test("Portrait overlay and side-by-side iPad layouts avoid duplicate setup prompts")
  @MainActor
  func testHostedPadLayoutsInEnglishAndChinese() throws {
    let layouts: [(name: String, frame: CGRect, visibility: NavigationSplitViewVisibility)] = [
      ("portrait overlay", CGRect(x: 0, y: 0, width: 744, height: 1133), .doubleColumn),
      ("side-by-side landscape", CGRect(x: 0, y: 0, width: 1133, height: 744), .doubleColumn),
      ("detail only", CGRect(x: 0, y: 0, width: 744, height: 1133), .detailOnly),
    ]
    let languages: [AppLanguageMode] = [.english, .simplifiedChinese]

    for language in languages {
      let heading = L10n.withLanguageMode(language) { L10n.string("No Server Configured") }
      let actionTitle = L10n.withLanguageMode(language) { L10n.string("Add Server") }

      for layout in layouts {
        try L10n.withLanguageMode(language) {
          let (store, defaults, suite) = try Self.makeIsolatedStore()
          defer { defaults.removePersistentDomain(forName: suite) }

          let model = MobileShellModel(
            environment: .stub(store: store),
            enableAutomaticEntitlementRefresh: false
          )
          model.setLanguageMode(language)
          #expect(model.savedServers.isEmpty)

          let nav = MobileShellNavigationState()
          nav.columnVisibility = layout.visibility
          let owner = MobileShellModel.InspectorOwner()

          let (window, host) = Self.makeHostedWindow(
            model: model,
            navigation: nav,
            inspectorOwner: owner,
            frame: layout.frame,
            horizontalSizeClass: .regular
          )
          defer {
            window.isHidden = true
            window.rootViewController = nil
          }

          if UIDevice.current.userInterfaceIdiom == .pad {
            let splitVC = try #require(Self.findSplitViewController(in: host))
            let secondaryVC = try #require(splitVC.viewController(for: .secondary))
            let supplementaryVisible = Self.isSupplementaryVisible(splitVC)

            if layout.visibility == .detailOnly {
              #expect(splitVC.displayMode == .secondaryOnly)
              #expect(
                Self.countMatchingLabels(in: secondaryVC.view, matching: heading) >= 1,
                "Expected setup heading in detail column for \(layout.name) (\(language))"
              )
              #expect(
                Self.countMatchingLabels(in: secondaryVC.view, matching: actionTitle) >= 1,
                "Expected Add Server action in detail column for \(layout.name) (\(language))"
              )
            } else {
              let supplementaryVC = try #require(splitVC.viewController(for: .supplementary))
              #expect(supplementaryVisible)
              #expect(
                Self.countMatchingLabels(in: supplementaryVC.view, matching: heading) >= 1,
                "Expected setup heading in transfer column for \(layout.name) (\(language))"
              )
              #expect(
                Self.countMatchingLabels(in: supplementaryVC.view, matching: actionTitle) >= 1,
                "Expected Add Server action in transfer column for \(layout.name) (\(language))"
              )
              #expect(
                Self.countMatchingLabels(in: secondaryVC.view, matching: heading) == 0,
                "Unexpected duplicate heading in detail column for \(layout.name) (\(language))"
              )
              #expect(
                Self.countMatchingLabels(in: secondaryVC.view, matching: actionTitle) == 0,
                "Unexpected duplicate button in detail column for \(layout.name) (\(language))"
              )
            }
          }
        }
      }
    }
  }
}
