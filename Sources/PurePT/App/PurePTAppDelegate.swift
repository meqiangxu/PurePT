import AppKit
import PurePTCore

@MainActor
final class PurePTAppDelegate: NSObject, NSApplicationDelegate {
  private static weak var boundAppState: AppState?
  private static var boundLaunchConfig: AppLaunchConfiguration?

  var onOpenURLs: (@MainActor ([URL]) -> Void)? {
    didSet {
      guard let handler = onOpenURLs, !pendingOpenURLs.isEmpty else { return }
      let buffered = pendingOpenURLs
      pendingOpenURLs.removeAll()
      handler(buffered)
    }
  }
  var onWillTerminate: (@MainActor () -> Void)?
  var onReopen: (@MainActor () -> Void)?

  private var pendingOpenURLs: [URL] = []
  private var isHeadlessBackgroundSession = false
  private var receivedOpenURLs = false

  static func bindAppState(_ appState: AppState, launchConfig: AppLaunchConfiguration) {
    boundAppState = appState
    boundLaunchConfig = launchConfig
  }

  static func snapshotBoundStateForTesting() -> (AppState?, AppLaunchConfiguration?) {
    (boundAppState, boundLaunchConfig)
  }

  static func restoreBoundStateForTesting(_ snapshot: (AppState?, AppLaunchConfiguration?)) {
    boundAppState = snapshot.0
    boundLaunchConfig = snapshot.1
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let launchConfig = Self.boundLaunchConfig ?? AppLaunchConfiguration.from()
    if launchConfig.isSmokeTest {
      NSApp.setActivationPolicy(.regular)
      NSApp.appearance = nil
      return
    }

    L10n.setLanguageMode(AppLanguageMode.loadPersisted(from: .standard))

    let isAppBundle = Bundle.main.bundleURL.pathExtension == "app"
    let launchIsDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
    let activationPolicy = NSApp.activationPolicy()
    let isAppActive = NSApp.isActive
    let hasPendingURLs = receivedOpenURLs || !pendingOpenURLs.isEmpty

    if AppLaunchConfiguration.isHeadlessBackgroundLaunch(
      isAppBundle: isAppBundle,
      isSmokeTest: false,
      activationPolicy: activationPolicy,
      launchIsDefault: launchIsDefault,
      isAppActive: isAppActive,
      hasPendingOpenURLs: hasPendingURLs
    ) {
      isHeadlessBackgroundSession = true
      for window in NSApp.windows where window.canBecomeMain {
        window.orderOut(nil)
      }
      return
    }

    if AppLaunchConfiguration.shouldSetRegularActivationPolicyOnLaunch(
      isAppBundle: isAppBundle,
      isSmokeTest: false,
      activationPolicy: activationPolicy,
      launchIsDefault: launchIsDefault,
      isAppActive: isAppActive,
      hasPendingOpenURLs: hasPendingURLs
    ) {
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.appearance = AppAppearanceMode.loadPersisted(from: .standard).nsAppearance
    Self.boundAppState?.activateInteractiveSessionIfNeeded()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    receivedOpenURLs = true
    promoteToInteractiveGUIIfNeeded()
    handleOpenURLs(urls)
  }

  func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    promoteToInteractiveGUIIfNeeded()
    onReopen?()
    return true
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    promoteToInteractiveGUIIfNeeded()
  }

  func applicationWillTerminate(_ notification: Notification) {
    onWillTerminate?()
  }

  func handleOpenURLs(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    receivedOpenURLs = true
    if let handler = onOpenURLs {
      handler(urls)
    } else {
      pendingOpenURLs.append(contentsOf: urls)
    }
  }

  func handleIncomingURL(_ url: URL, fallbackAppState: AppState? = nil) {
    receivedOpenURLs = true
    promoteToInteractiveGUIIfNeeded()
    if let handler = onOpenURLs {
      handler([url])
    } else {
      (Self.boundAppState ?? fallbackAppState)?.handleIncomingURL(url)
    }
  }

  func promoteToInteractiveGUIIfNeeded() {
    guard isHeadlessBackgroundSession else { return }
    isHeadlessBackgroundSession = false
    if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.appearance = AppAppearanceMode.loadPersisted(from: .standard).nsAppearance
    Self.boundAppState?.activateInteractiveSessionIfNeeded()
    for window in NSApp.windows where window.canBecomeMain {
      window.makeKeyAndOrderFront(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
  }
}
