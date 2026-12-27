import AppKit
import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #274 App Lifecycle, Sparkle & DaemonManager Coverage")
struct Issue274AppLifecycleCoverageTests {
  @Test("PurePTAppDelegate handles smoke-test launch, incoming URLs, and termination")
  @MainActor
  func testAppDelegateLifecyclePaths() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue274-delegate")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let delegate = PurePTAppDelegate()
    var received: [[URL]] = []
    var terminated = 0

    let magnet = try #require(
      URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
    )
    let fileURL = URL(fileURLWithPath: "/tmp/issue274.torrent")

    // application(_:open:) buffers before onOpenURLs is set, then drains on assignment.
    delegate.application(NSApplication.shared, open: [fileURL])
    delegate.onOpenURLs = { urls in
      received.append(urls)
    }
    #expect(received == [[fileURL]])

    // handleIncomingURL routes to onOpenURLs when set.
    delegate.handleIncomingURL(magnet)
    #expect(received == [[fileURL], [magnet]])

    // handleIncomingURL falls back to fallbackAppState when onOpenURLs is nil.
    delegate.onOpenURLs = nil
    let appState = AppState(userDefaults: defaults, autoStartPolling: false)
    appState.setMainWindowOpen(true)
    delegate.handleIncomingURL(magnet, fallbackAppState: appState)
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingMagnetURL == magnet.absoluteString)

    // applicationDidBecomeActive and promoteToInteractiveGUIIfNeeded are safe no-ops when
    // not in a headless background session.
    delegate.applicationDidBecomeActive(
      Notification(name: NSApplication.didBecomeActiveNotification)
    )
    delegate.promoteToInteractiveGUIIfNeeded()

    // applicationWillTerminate invokes onWillTerminate callback.
    delegate.onWillTerminate = { terminated += 1 }
    delegate.applicationWillTerminate(
      Notification(name: NSApplication.willTerminateNotification)
    )
    #expect(terminated == 1)

    // Smoke-test launch path sets .regular policy and clears appearance without GUI prompts.
    let savedBoundState = PurePTAppDelegate.snapshotBoundStateForTesting()
    let savedPolicy = NSApp.activationPolicy()
    let savedAppearance = NSApp.appearance
    defer {
      PurePTAppDelegate.restoreBoundStateForTesting(savedBoundState)
      NSApp.appearance = savedAppearance
      if NSApp.activationPolicy() != savedPolicy {
        NSApp.setActivationPolicy(savedPolicy)
      }
    }
    PurePTAppDelegate.bindAppState(
      appState,
      launchConfig: AppLaunchConfiguration(isSmokeTest: true, smokeDefaultsSuiteName: nil)
    )
    delegate.applicationDidFinishLaunching(
      Notification(name: NSApplication.didFinishLaunchingNotification)
    )
    #expect(NSApp.activationPolicy() == .regular)
    #expect(NSApp.appearance == nil)
  }

  @Test("SparkleUpdateConfiguration rejects non-.app bundles, whitespace feeds, and bad keys")
  func testSparkleUpdateConfigurationEdgeCases() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-sparkle-edge-\(UUID().uuidString)")
    let nonAppDir = tempRoot.appendingPathComponent("PlainFolder")
    let contentsURL = nonAppDir.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let validKey = Data(repeating: 0x1F, count: 32).base64EncodedString()
    let plist: [String: Any] = [
      "CFBundleIdentifier": "com.purept.edge",
      "CFBundleShortVersionString": "1.0.0",
      "CFBundleVersion": "1",
      "SUFeedURL": "   \(SparkleUpdateConfiguration.defaultFeedURLString)   ",
      "SUPublicEDKey": "  \(validKey)  ",
    ]
    let plistData = try PropertyListSerialization.data(
      fromPropertyList: plist,
      format: .xml,
      options: 0
    )
    try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
    let nonAppBundle = try #require(Bundle(url: nonAppDir))

    #expect(
      SparkleUpdateConfiguration.resolve(
        bundle: nonAppBundle,
        environment: [:],
        sparkleCompiledIn: true,
        frameworkExists: true
      ) == nil
    )

    // Trimmed whitespace feed URL and key succeed on a proper .app bundle.
    let appDir = tempRoot.appendingPathComponent("Trimmed.app")
    try FileManager.default.copyItem(at: nonAppDir, to: appDir)
    let appBundle = try #require(Bundle(url: appDir))
    let resolved = try #require(
      SparkleUpdateConfiguration.resolve(
        bundle: appBundle,
        environment: [:],
        sparkleCompiledIn: true,
        frameworkExists: true
      )
    )
    #expect(resolved.feedURL.absoluteString == SparkleUpdateConfiguration.defaultFeedURLString)
    #expect(resolved.publicEDKey == validKey)

    // Password-bearing and blank-feed URLs are rejected.
    let pwURL = try #require(
      URL(string: "https://user:pass@github.com/meqiangxu/PurePT/appcast.xml")
    )
    #expect(!SparkleUpdateConfiguration.isAllowedFeedURL(pwURL))
    #expect(!SparkleUpdateConfiguration.hasEmbeddedSparkleFramework(in: appBundle))

    // 31-byte and 33-byte base64 keys fail EdDSA length check.
    #expect(
      !SparkleUpdateConfiguration.isValidPublicEDKey(
        Data(repeating: 0x01, count: 31).base64EncodedString()
      )
    )
    #expect(
      !SparkleUpdateConfiguration.isValidPublicEDKey(
        Data(repeating: 0x01, count: 33).base64EncodedString()
      )
    )
  }

  @Test("DaemonManager status summaries, detection, and runProcess error handling")
  func testDaemonManagerCorePaths() async {
    #expect(!DaemonManager.installCommand.isEmpty)
    #expect(!DaemonManager.startCommand.isEmpty)

    let statuses: [DaemonManager.LocalDaemonStatus] = [
      .unknown,
      .running(binaryPath: "/opt/homebrew/bin/transmission-daemon"),
      .installedNotRunning(binaryPath: "/opt/homebrew/bin/transmission-daemon"),
      .notInstalled,
    ]
    L10n.withLanguageMode(.english) {
      let summaries = statuses.map(\.summary)
      #expect(summaries.allSatisfy { !$0.isEmpty })
      #expect(Set(summaries).count == 4)
    }

    let detected = await DaemonManager.detectLocalDaemon()
    #expect(detected != .unknown)

    let okEmpty = DaemonManager.runProcess(
      executableURL: URL(fileURLWithPath: "/usr/bin/true"),
      arguments: []
    )
    #expect(okEmpty.success)
    #expect(okEmpty.output.isEmpty)

    let missingBinary = DaemonManager.runProcess(
      executableURL: URL(fileURLWithPath: "/nonexistent/purept-missing-binary"),
      arguments: []
    )
    #expect(!missingBinary.success)
    #expect(!missingBinary.output.isEmpty)
  }
}
