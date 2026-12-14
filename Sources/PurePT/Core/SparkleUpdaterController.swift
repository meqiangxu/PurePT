import Foundation
import PurePTCore

#if canImport(Sparkle)
  import Sparkle
#endif

/// Validated runtime configuration required to enable Sparkle 2 in-app updates.
struct SparkleUpdateConfiguration: Equatable, Sendable {
  static let defaultFeedURLString =
    "https://github.com/meqiangxu/PurePT/releases/latest/download/appcast.xml"
  static let sparkleFrameworkRelativePath = "Contents/Frameworks/Sparkle.framework"

  let feedURL: URL
  let publicEDKey: String

  static var isSparkleCompiledIn: Bool {
    #if canImport(Sparkle)
      return true
    #else
      return false
    #endif
  }

  static func isAllowedFeedURL(_ url: URL) -> Bool {
    guard
      url.scheme?.lowercased() == "https",
      let host = url.host?.lowercased(),
      !host.isEmpty,
      url.user == nil,
      url.password == nil,
      url.port == nil || url.port == 443
    else {
      return false
    }
    if GitHubUpdateChecker.isAllowedGitHubURL(url) {
      return true
    }
    return host.hasSuffix(".github.io") && host.count > ".github.io".count
  }

  static func isValidPublicEDKey(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let decoded = Data(base64Encoded: trimmed) else {
      return false
    }
    return decoded.count == 32
  }

  static func hasEmbeddedSparkleFramework(in bundle: Bundle) -> Bool {
    let frameworkURL = bundle.bundleURL.appendingPathComponent(sparkleFrameworkRelativePath)
    return FileManager.default.fileExists(atPath: frameworkURL.path)
  }

  static func resolve(
    bundle: Bundle = .main,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    sparkleCompiledIn: Bool = isSparkleCompiledIn,
    frameworkExists: Bool? = nil
  ) -> SparkleUpdateConfiguration? {
    guard sparkleCompiledIn else { return nil }
    guard !AppLaunchConfiguration.from(environment: environment).isSmokeTest else {
      return nil
    }
    guard bundle.bundleURL.pathExtension.lowercased() == "app" else {
      return nil
    }
    let hasFramework = frameworkExists ?? hasEmbeddedSparkleFramework(in: bundle)
    guard hasFramework else { return nil }

    guard
      let rawFeedURL = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
    else {
      return nil
    }
    let trimmedFeedURL = rawFeedURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      !trimmedFeedURL.isEmpty,
      let feedURL = URL(string: trimmedFeedURL),
      isAllowedFeedURL(feedURL)
    else {
      return nil
    }

    guard
      let rawPublicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
    else {
      return nil
    }
    let trimmedKey = rawPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isValidPublicEDKey(trimmedKey) else {
      return nil
    }

    return SparkleUpdateConfiguration(feedURL: feedURL, publicEDKey: trimmedKey)
  }
}

/// Abstraction over an in-app self-updater (Sparkle 2 or mock in unit tests).
@MainActor
protocol InAppUpdating: AnyObject {
  var isActive: Bool { get }
  var canCheckForUpdates: Bool { get }
  var automaticallyChecksForUpdates: Bool { get set }
  var updateCheckInterval: TimeInterval { get set }
  var lastUpdateCheckDate: Date? { get }
  var onStateChange: (@MainActor () -> Void)? { get set }

  func startIfNeeded() -> Bool
  func checkForUpdates()
  func checkForUpdatesInBackground()
}

/// Constructs the runtime in-app updater when Sparkle is embedded and configured.
enum SparkleUpdaterFactory {
  @MainActor
  static func makeDefaultIfConfigured(
    bundle: Bundle = .main,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> (any InAppUpdating)? {
    guard
      let configuration = SparkleUpdateConfiguration.resolve(
        bundle: bundle,
        environment: environment
      )
    else {
      return nil
    }
    #if canImport(Sparkle)
      return SparkleInAppUpdater(configuration: configuration)
    #else
      _ = configuration
      return nil
    #endif
  }
}

#if canImport(Sparkle)
  private final class SparkleUpdaterDelegateBridge:
    NSObject, SPUUpdaterDelegate, @unchecked Sendable
  {
    private let lock = NSLock()
    private weak var owner: SparkleInAppUpdater?
    private let feedURLString: String

    init(feedURLString: String) {
      self.feedURLString = feedURLString
      super.init()
    }

    func setOwner(_ owner: SparkleInAppUpdater) {
      lock.withLock {
        self.owner = owner
      }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
      feedURLString
    }

    func updater(
      _ updater: SPUUpdater,
      didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
      error: (any Error)?
    ) {
      let currentOwner = lock.withLock { owner }
      Task { @MainActor [weak currentOwner] in
        currentOwner?.notifyStateChange()
      }
    }
  }

  /// Sparkle 2 `SPUStandardUpdaterController` wrapper with deferred startup and fallback.
  @MainActor
  final class SparkleInAppUpdater: NSObject, InAppUpdating {
    private let delegateBridge: SparkleUpdaterDelegateBridge
    private let controller: SPUStandardUpdaterController
    private var observations: [NSKeyValueObservation] = []
    private var hasAttemptedStart: Bool = false

    private(set) var isActive: Bool = false
    var onStateChange: (@MainActor () -> Void)?

    var canCheckForUpdates: Bool {
      isActive && controller.updater.canCheckForUpdates
    }

    var automaticallyChecksForUpdates: Bool {
      get { controller.updater.automaticallyChecksForUpdates }
      set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var updateCheckInterval: TimeInterval {
      get { controller.updater.updateCheckInterval }
      set { controller.updater.updateCheckInterval = newValue }
    }

    var lastUpdateCheckDate: Date? {
      controller.updater.lastUpdateCheckDate
    }

    init(configuration: SparkleUpdateConfiguration) {
      let bridge = SparkleUpdaterDelegateBridge(feedURLString: configuration.feedURL.absoluteString)
      self.delegateBridge = bridge
      self.controller = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: bridge,
        userDriverDelegate: nil
      )
      super.init()
      bridge.setOwner(self)
    }

    func startIfNeeded() -> Bool {
      if hasAttemptedStart {
        return isActive
      }
      hasAttemptedStart = true
      do {
        try controller.updater.start()
        isActive = true
        installObservationsIfNeeded()
        notifyStateChange()
        return true
      } catch {
        isActive = false
        observations.removeAll()
        notifyStateChange()
        return false
      }
    }

    func checkForUpdates() {
      guard isActive else { return }
      controller.checkForUpdates(nil)
    }

    func checkForUpdatesInBackground() {
      guard isActive else { return }
      controller.updater.checkForUpdatesInBackground()
    }

    fileprivate func notifyStateChange() {
      onStateChange?()
    }

    private func installObservationsIfNeeded() {
      guard observations.isEmpty else { return }
      let canCheckObservation = controller.updater.observe(
        \.canCheckForUpdates,
        options: [.initial, .new]
      ) { [weak self] _, _ in
        Task { @MainActor [weak self] in
          self?.notifyStateChange()
        }
      }
      let lastCheckObservation = controller.updater.observe(
        \.lastUpdateCheckDate,
        options: [.initial, .new]
      ) { [weak self] _, _ in
        Task { @MainActor [weak self] in
          self?.notifyStateChange()
        }
      }
      observations = [canCheckObservation, lastCheckObservation]
    }
  }
#endif
