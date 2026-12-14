import AppKit
import Foundation
import PurePTCore
import ServiceManagement
import Testing

@testable import PurePT

private final class CallRecorder<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Value] = []

  func append(_ value: Value) {
    lock.withLock { values.append(value) }
  }

  var all: [Value] {
    lock.withLock { values }
  }
}

private final class AtomicCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Int = 0

  @discardableResult
  func increment() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }

  var current: Int {
    lock.withLock { value }
  }
}

private final class MockStatusBox: @unchecked Sendable {
  private let lock = NSLock()
  private var statusValue: SMAppService.Status

  init(_ initial: SMAppService.Status) {
    self.statusValue = initial
  }

  var status: SMAppService.Status {
    get { lock.withLock { statusValue } }
    set { lock.withLock { statusValue = newValue } }
  }
}

private struct MockUpdateChecker: UpdateChecking {
  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult {
    let parsed = SemanticVersion(currentVersion) ?? SemanticVersion(major: 1, minor: 0, patch: 0)
    return .upToDate(currentVersion: parsed, latestVersion: parsed)
  }
}

private final class HnRMockTransport: RPCTransport, @unchecked Sendable {
  private let torrentsJSON: String

  init(torrentsJSON: String) {
    self.torrentsJSON = torrentsJSON
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "session-get":
      let json = """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """
      return (Data(json.utf8), response)
    case "session-stats":
      let json = """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 100
          }
        }
        """
      return (Data(json.utf8), response)
    case "torrent-get":
      return (Data(torrentsJSON.utf8), response)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
    }
  }
}

@Suite("Issue 65 Window Lifecycle, Process Pipes, LaunchAtLogin, WatchFolder & Opener Hardening")
struct Issue65WindowLifecycleAndHardeningTests {
  private static func makeUserDefaults() throws -> (UserDefaults, String) {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue65")
    return (isolated.defaults, isolated.suiteName)
  }

  private static func bencodeString(_ value: String) -> String {
    let bytes = Data(value.utf8)
    return "\(bytes.count):\(value)"
  }

  private static func makeSingleFileTorrentData(
    name: String,
    announce: String = "https://tracker.example.com/announce"
  ) -> Data {
    let info =
      "d\(bencodeString("length"))i4096e"
      + "\(bencodeString("name"))\(bencodeString(name))"
      + "\(bencodeString("piece length"))i16384e"
      + "\(bencodeString("pieces"))20:12345678901234567890"
      + "\(bencodeString("private"))i1ee"
    let root =
      "d\(bencodeString("announce"))\(bencodeString(announce))"
      + "\(bencodeString("info"))\(info)e"
    return Data(root.utf8)
  }

  // MARK: - Bug Group 1: AppDelegate URL Buffering & Main Window / Sheet Lifecycle

  @Test("PurePTAppDelegate buffers cold-launch URLs and drains them when onOpenURLs is set")
  @MainActor
  func testAppDelegateEarlyURLBufferingAndReopen() {
    let delegate = PurePTAppDelegate()
    let url1 = URL(fileURLWithPath: "/tmp/first.torrent")
    let url2 = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
    let url3 = URL(fileURLWithPath: "/tmp/third.torrent")

    guard let magnetURL = url2 else {
      Issue.record("Expected valid magnet URL")
      return
    }

    // Before handler is registered, URLs are buffered in order.
    delegate.handleOpenURLs([])
    delegate.handleOpenURLs([url1])
    delegate.handleOpenURLs([magnetURL])

    var deliveredBatches: [[URL]] = []
    delegate.onOpenURLs = { urls in
      deliveredBatches.append(urls)
    }

    #expect(deliveredBatches.count == 1)
    #expect(deliveredBatches[0] == [url1, magnetURL])

    // Subsequent URLs dispatch immediately without re-delivering earlier ones.
    delegate.handleOpenURLs([url3])
    #expect(deliveredBatches.count == 2)
    #expect(deliveredBatches[1] == [url3])

    // Reopen forwards to onReopen and returns true.
    var reopenCount = 0
    delegate.onReopen = { reopenCount += 1 }
    let handled = delegate.applicationShouldHandleReopen(
      NSApplication.shared, hasVisibleWindows: false)
    #expect(handled)
    #expect(reopenCount == 1)
  }

  @Test("MainWindowAccessor tracks reused NSWindow close/reopen and hidden rebuilds")
  @MainActor
  func testMainWindowAccessorReusedWindowLifecycle() {
    var states: [Bool] = []
    let coordinator = MainWindowAccessor.Coordinator { isOpen in
      if states.last != isOpen {
        states.append(isOpen)
      }
    }

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 180))
    window.contentView = hostView

    // Visible window attach -> open (true).
    window.orderFront(nil)
    coordinator.attach(to: hostView)
    #expect(states == [true])

    // Closing window -> synchronously notifies false via willCloseNotification.
    window.close()
    #expect(states == [true, false])

    // Re-attaching a rebuilt view while window is still hidden must NOT report true.
    let rebuiltCoordinator = MainWindowAccessor.Coordinator { isOpen in
      if states.last != isOpen {
        states.append(isOpen)
      }
    }
    coordinator.removeObservers()
    rebuiltCoordinator.attach(to: hostView)
    #expect(states == [true, false])

    // Reopening the SAME reused NSWindow -> becomes visible and notifies true.
    window.orderFront(nil)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    #expect(states == [true, false, true])

    rebuiltCoordinator.removeObservers()
    window.close()
  }

  @Test("Closed main window defers WatchFolder and modal sheets without wedging state")
  @MainActor
  func testClosedWindowDefersSheetsAndWatchFolderQueue() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue65-ClosedWin-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let watchedFile = tempDir.appendingPathComponent("watch-item.torrent")
    try Self.makeSingleFileTorrentData(name: "WatchItem.mkv").write(to: watchedFile)

    var openerCallCount = 0
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      updateChecker: MockUpdateChecker(),
      mainWindowOpener: { openerCallCount += 1 }
    )
    defer { appState.stopWatchFolderMonitor() }

    appState.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .openAddSheet,
      moveToTrashAfterImport: false
    )

    // Close main window while a modal sheet is open -> clears wedged sheet flags.
    appState.openFeedbackSheet(kind: .bugReport)
    #expect(appState.isAnyModalSheetPresented)
    appState.setMainWindowOpen(false)
    #expect(!appState.isMainWindowOpen)
    #expect(!appState.isAnyModalSheetPresented)

    // WatchFolder discovery while main window is closed must NOT pop or wedge sheet state.
    let openerBeforeWatch = openerCallCount
    await appState.handleWatchFolderDiscovered([watchedFile])
    #expect(!appState.isAddTorrentSheetPresented)
    #expect(!appState.isAnyModalSheetPresented)
    #expect(appState.queuedAddTorrentCount == 1)
    #expect(appState.hasPendingMainWindowSheet)
    #expect(openerCallCount == openerBeforeWatch + 1)

    // Reopening main window flushes the queued WatchFolder torrent cleanly.
    appState.setMainWindowOpen(true)
    #expect(appState.isMainWindowOpen)
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFileURL?.standardizedFileURL == watchedFile.standardizedFileURL)
    #expect(appState.pendingTorrentFromWatchFolder)
    #expect(appState.queuedAddTorrentCount == 0)

    // Dismissing AddTorrentSheet leaves everything clean.
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(!appState.isAnyModalSheetPresented)

    // Verify all other sheet entry points defer cleanly when main window is closed.
    appState.setMainWindowOpen(false)
    let openerBeforeOnboarding = openerCallCount
    appState.openOnboardingWizard()
    #expect(!appState.isOnboardingPresented)
    #expect(!appState.isAnyModalSheetPresented)
    #expect(openerCallCount == openerBeforeOnboarding + 1)
    appState.setMainWindowOpen(true)
    #expect(appState.isOnboardingPresented)
    appState.dismissOnboarding()
    appState.handleModalSheetDismissed()

    appState.setMainWindowOpen(false)
    await appState.checkForUpdates(presentSheet: true)
    #expect(!appState.isUpdateSheetPresented)
    #expect(!appState.isAnyModalSheetPresented)
    appState.setMainWindowOpen(true)
    #expect(appState.isUpdateSheetPresented)
    appState.isUpdateSheetPresented = false
    appState.handleModalSheetDismissed()

    appState.setMainWindowOpen(false)
    appState.toggleKeyboardShortcutsSheet()
    #expect(!appState.isKeyboardShortcutsPresented)
    #expect(!appState.isAnyModalSheetPresented)
    appState.setMainWindowOpen(true)
    #expect(appState.isKeyboardShortcutsPresented)
    appState.isKeyboardShortcutsPresented = false
    appState.handleModalSheetDismissed()

    appState.setMainWindowOpen(false)
    appState.openFeedbackSheet(kind: .featureRequest)
    #expect(appState.feedbackSheetKind == nil)
    appState.setMainWindowOpen(true)
    #expect(appState.feedbackSheetKind == .featureRequest)
    appState.feedbackSheetKind = nil
    appState.handleModalSheetDismissed()

    appState.setMainWindowOpen(false)
    appState.openAddTorrentSheet()
    #expect(!appState.isAddTorrentSheetPresented)
    appState.setMainWindowOpen(true)
    #expect(appState.isAddTorrentSheetPresented)
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
  }

  @Test("Closed main window defers H&R pauseAll confirmation and opens on reopen")
  @MainActor
  func testClosedWindowDefersPauseAllConfirmation() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let torrentsJSON = """
      {
        "result": "success",
        "arguments": {
          "torrents": [
            {
              "id": 42,
              "name": "Protected.Release.mkv",
              "status": 6,
              "percentDone": 1.0,
              "totalSize": 1000000,
              "leftUntilDone": 0,
              "rateDownload": 0,
              "rateUpload": 512,
              "uploadRatio": 0.1,
              "uploadedEver": 100000,
              "downloadedEver": 1000000,
              "eta": -1,
              "error": 0,
              "errorString": "",
              "downloadDir": "/downloads",
              "addedDate": 1733300000,
              "secondsSeeding": 60
            }
          ]
        }
      }
      """
    var openerCount = 0
    let appState = AppState(
      transport: HnRMockTransport(torrentsJSON: torrentsJSON),
      userDefaults: defaults,
      autoStartPolling: false,
      mainWindowOpener: { openerCount += 1 }
    )
    appState.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: false,
      confirmBeforePausingProtected: true
    )
    await appState.refresh(forceSessionFetch: true)
    #expect(appState.torrents.count == 1)

    appState.setMainWindowOpen(false)
    await appState.pauseAllTorrents()
    #expect(appState.pendingPauseConfirmation == nil)
    #expect(!appState.isAnyModalSheetPresented)
    #expect(appState.hasPendingMainWindowSheet)
    #expect(openerCount == 1)

    appState.setMainWindowOpen(true)
    #expect(appState.pendingPauseConfirmation == .all)
    #expect(appState.resolvePauseConfirmation(.all).protectedTargets.count == 1)
  }

  @Test("WatchFolder queue respects other active modal sheets and multi-file drops queue in order")
  @MainActor
  func testQueueRespectsModalSheetAndMultiFileDropsAndMagnetHotSwap() async throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue65-Queue-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileA = tempDir.appendingPathComponent("a.torrent")
    let fileB = tempDir.appendingPathComponent("b.torrent")
    let fileC = tempDir.appendingPathComponent("c.torrent")
    try Self.makeSingleFileTorrentData(name: "A.mkv").write(to: fileA)
    try Self.makeSingleFileTorrentData(name: "B.mkv").write(to: fileB)
    try Self.makeSingleFileTorrentData(name: "C.mkv").write(to: fileC)

    let appState = AppState(userDefaults: defaults, autoStartPolling: false)
    defer { appState.stopWatchFolderMonitor() }

    appState.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .openAddSheet,
      moveToTrashAfterImport: false
    )

    // While another modal sheet is open, WatchFolder does NOT stack AddTorrentSheet on top.
    appState.openKeyboardShortcutsSheet()
    #expect(appState.isKeyboardShortcutsPresented)
    await appState.handleWatchFolderDiscovered([fileA])
    #expect(!appState.isAddTorrentSheetPresented)
    #expect(appState.queuedAddTorrentCount == 1)

    // Dismissing keyboard shortcuts pops WatchFolder fileA.
    appState.isKeyboardShortcutsPresented = false
    appState.handleModalSheetDismissed()
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "a.torrent")
    #expect(appState.pendingTorrentFromWatchFolder)

    // Incoming magnet while AddTorrentSheet is open with WatchFolder fileA switches to magnet
    // and preserves fileA at the front of the queue.
    let magnet = "magnet:?xt=urn:btih:abcdef0123456789abcdef0123456789abcdef01"
    guard let magnetURL = URL(string: magnet) else {
      Issue.record("Expected valid magnet URL")
      return
    }
    appState.handleIncomingURLs([magnetURL])
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingMagnetURL == magnet)
    #expect(appState.pendingTorrentFileURL == nil)
    #expect(appState.queuedAddTorrentCount == 1)

    // Dismissing magnet re-presents displaced WatchFolder fileA.
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "a.torrent")
    #expect(appState.pendingTorrentFromWatchFolder)

    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(!appState.isAddTorrentSheetPresented)

    // Multi-file drop queues all 3 files in order without clobbering.
    let accepted = appState.handleDroppedFileURLs([fileA, fileB, fileC])
    #expect(accepted)
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "a.torrent")
    #expect(appState.queuedAddTorrentCount == 2)

    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "b.torrent")

    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "c.torrent")

    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(!appState.isAddTorrentSheetPresented)

    // Multi-file handleIncomingURLs queues all 3 files in order too.
    appState.handleIncomingURLs([fileC, fileB, fileA])
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "c.torrent")
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "b.torrent")
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(appState.pendingTorrentFileURL?.lastPathComponent == "a.torrent")
    appState.isAddTorrentSheetPresented = false
    appState.handleAddTorrentSheetDismissed()
    #expect(!appState.isAddTorrentSheetPresented)
  }

  // MARK: - Bug Group 2: DaemonManager Pipe Buffer Deadlock

  @Test("DaemonManager.runProcess drains >256 KB combined stdout/stderr without deadlocking")
  func testDaemonManagerRunProcessLargeOutputAndFailure() {
    // Emit >256 KB across stdout and stderr (far above macOS 64 KB pipe buffer).
    let largeResult = DaemonManager.runProcess(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: [
        "-c",
        "/bin/dd if=/dev/zero bs=1000 count=160 2>/dev/null | /usr/bin/tr '\\0' 'A'; "
          + "/bin/dd if=/dev/zero bs=1000 count=160 2>/dev/null | /usr/bin/tr '\\0' 'B' >&2",
      ]
    )
    #expect(largeResult.success)
    #expect(largeResult.output.count == 320_000)

    let failureResult = DaemonManager.runProcess(
      executableURL: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", "echo 'service failed' >&2; exit 1"]
    )
    #expect(!failureResult.success)
    #expect(failureResult.output == "service failed")
  }

  // MARK: - Bug Group 3: SystemLaunchAtLoginService Idempotency & Onboarding Step 2

  @Test(
    "SystemLaunchAtLoginService is idempotent and Onboarding Step 2 avoids redundant unregister")
  @MainActor
  func testLaunchAtLoginIdempotencyAndOnboardingStep2() async throws {
    let statusBox = MockStatusBox(.notRegistered)
    let registerCalls = AtomicCounter()
    let unregisterCalls = AtomicCounter()

    let service = SystemLaunchAtLoginService(
      isAppBundleProvider: { true },
      statusProvider: { statusBox.status },
      registerHandler: {
        registerCalls.increment()
        statusBox.status = .enabled
      },
      unregisterHandler: {
        unregisterCalls.increment()
        statusBox.status = .notRegistered
      }
    )

    // Calling setEnabled(false) when already .notRegistered must not call unregisterHandler.
    let disabledResult = try service.setEnabled(false)
    #expect(disabledResult == .disabled)
    #expect(unregisterCalls.current == 0)

    // .notFound also maps to .disabled and stays idempotent.
    statusBox.status = .notFound
    let notFoundResult = try service.setEnabled(false)
    #expect(notFoundResult == .disabled)
    #expect(unregisterCalls.current == 0)

    // Enable -> calls registerHandler once; calling setEnabled(true) again is a no-op.
    let enabledResult = try service.setEnabled(true)
    #expect(enabledResult == .enabled)
    #expect(registerCalls.current == 1)

    let redundantEnable = try service.setEnabled(true)
    #expect(redundantEnable == .enabled)
    #expect(registerCalls.current == 1)

    // Disable when enabled -> calls unregisterHandler once.
    let disabledAfterEnable = try service.setEnabled(false)
    #expect(disabledAfterEnable == .disabled)
    #expect(unregisterCalls.current == 1)

    // Onboarding Step 2 with launchAtLogin == false when already .notRegistered shows no error.
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let throwingUnregisterService = SystemLaunchAtLoginService(
      isAppBundleProvider: { true },
      statusProvider: { .notRegistered },
      registerHandler: {},
      unregisterHandler: {
        unregisterCalls.increment()
        throw NSError(domain: "SMAppService", code: 1)
      }
    )
    let mockTransport = HnRMockTransport(
      torrentsJSON: #"{"result":"success","arguments":{"torrents":[]}}"#
    )
    let appState = AppState(
      profiles: [.defaultLocal],
      transport: mockTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      launchAtLoginService: throwingUnregisterService
    )
    appState.openOnboardingWizard()
    let completed = await appState.applyOnboardingStep2(
      ptSafeMode: true,
      downloadDir: nil,
      launchAtLogin: false
    )
    appState.stopPolling()
    #expect(completed)
    #expect(appState.actionNotice == nil)
    #expect(unregisterCalls.current == 1)
  }

  // MARK: - Bug Group 4: WatchFolderMonitor TOCTOU, Status Ordering & Symlinks

  @Test(
    "WatchFolderMonitor avoids TOCTOU duplicates, orders status before events, and follows symlinks"
  )
  func testWatchFolderMonitorTOCTOUOrderingAndSymlinks() async throws {
    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue65-Watch-\(UUID().uuidString)",
      isDirectory: true
    )
    let watchDir = tempRoot.appendingPathComponent("watch", isDirectory: true)
    let externalDir = tempRoot.appendingPathComponent("external", isDirectory: true)
    try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    // 1. Symlink handling: valid symlinked .torrent IS discovered; broken, cyclic, and dir ignored.
    let externalTarget = externalDir.appendingPathComponent("linked-target.torrent")
    let initialData = Self.makeSingleFileTorrentData(name: "Linked.mkv")
    try initialData.write(to: externalTarget)

    let validSymlink = watchDir.appendingPathComponent("cross-seed.torrent")
    try FileManager.default.createSymbolicLink(at: validSymlink, withDestinationURL: externalTarget)

    let brokenSymlink = watchDir.appendingPathComponent("broken.torrent")
    try FileManager.default.createSymbolicLink(
      atPath: brokenSymlink.path,
      withDestinationPath: externalDir.appendingPathComponent("does-not-exist.torrent").path
    )

    let loopSymlink = watchDir.appendingPathComponent("loop.torrent")
    try FileManager.default.createSymbolicLink(
      atPath: loopSymlink.path,
      withDestinationPath: "loop.torrent"
    )

    let dirTarget = externalDir.appendingPathComponent("dir-target", isDirectory: true)
    try FileManager.default.createDirectory(at: dirTarget, withIntermediateDirectories: true)
    let dirSymlink = watchDir.appendingPathComponent("bad-dir.torrent")
    try FileManager.default.createSymbolicLink(at: dirSymlink, withDestinationURL: dirTarget)

    // 2. TOCTOU simulation: mid-parse flush updates file size/mtime before parse returns.
    let flushedOnce = AtomicCounter()
    let discovered = CallRecorder<[URL]>()
    let statuses = CallRecorder<WatchFolderStatus>()

    let monitor = WatchFolderMonitor(
      debounceDelay: 0.02,
      retryDelay: 0.03,
      maxParseRetries: 3,
      parseTorrent: { url in
        let metadata = try TorrentFileParser.parse(url: url)
        if url.lastPathComponent == "toctou.torrent", flushedOnce.increment() == 1 {
          var extended = Data(try Data(contentsOf: url))
          extended.append(contentsOf: [0x20, 0x20, 0x20])
          try extended.write(to: url)
        }
        return metadata
      }
    )
    defer { monitor.stop() }

    let startStatus = monitor.start(
      directoryURL: watchDir,
      onDiscovered: { urls in discovered.append(urls) },
      onStatusChange: { status in statuses.append(status) }
    )
    #expect(startStatus == .watching(watchDir.standardizedFileURL.path))

    // Write a new torrent that gets flushed mid-parse, plus touch a second symlinked torrent.
    let toctouFile = watchDir.appendingPathComponent("toctou.torrent")
    try Self.makeSingleFileTorrentData(name: "TOCTOU.mkv").write(to: toctouFile)

    let postStartSymlinkTarget = externalDir.appendingPathComponent("post-start.torrent")
    try Self.makeSingleFileTorrentData(name: "PostStart.mkv").write(to: postStartSymlinkTarget)
    let postStartSymlink = watchDir.appendingPathComponent("post-start.torrent")
    try FileManager.default.createSymbolicLink(
      at: postStartSymlink,
      withDestinationURL: postStartSymlinkTarget
    )

    monitor.triggerManualScanForTesting { urls in discovered.append(urls) }
    try await TestAsyncWait.waitUntil(description: "toctou and post-start discovery") {
      let names = Set(discovered.all.flatMap { $0 }.map(\.lastPathComponent))
      return names.contains("toctou.torrent") && names.contains("post-start.torrent")
    }

    // Second manual scan must NOT re-emit toctou.torrent even though its size changed mid-parse.
    // Brief settle window asserts no duplicate emission occurs.
    monitor.triggerManualScanForTesting { urls in discovered.append(urls) }
    try await Task.sleep(nanoseconds: 120_000_000)

    let discoveredNames = discovered.all.flatMap { $0 }.map(\.lastPathComponent)
    #expect(discoveredNames.filter { $0 == "toctou.torrent" }.count == 1)
    #expect(discoveredNames.filter { $0 == "post-start.torrent" }.count == 1)
    #expect(!discoveredNames.contains("broken.torrent"))
    #expect(!discoveredNames.contains("loop.torrent"))
    #expect(!discoveredNames.contains("bad-dir.torrent"))

    // 3. Status ordering: .watching must appear before .unavailable when folder is deleted.
    try FileManager.default.removeItem(at: watchDir)
    try await TestAsyncWait.waitUntil(description: "watch folder unavailable status") {
      statuses.all.contains {
        if case .unavailable = $0 { return true }
        return false
      }
    }

    let recordedStatuses = statuses.all
    #expect(recordedStatuses.first == .watching(watchDir.standardizedFileURL.path))
    #expect(
      recordedStatuses.contains {
        if case .unavailable = $0 { return true }
        return false
      }
    )
  }

  // MARK: - Bug Group 5: LocalFileOpener Executable Blocking & LocalFilePathResolver Hardening

  @Test("SystemLocalFileOpener blocks executables, disguised symlinks, and +x binaries")
  @MainActor
  func testLocalFileOpenerBlocksExecutablesAndAllowsMedia() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue65-Opener-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var openedURLs: [URL] = []
    let opener = SystemLocalFileOpener(workspaceOpener: { url in
      openedURLs.append(url)
      return true
    })

    // Blocked extensions: .app bundle, .command, .terminal, .pkg, .workflow, .sh, .scpt.
    let blockedBundle = tempDir.appendingPathComponent("FakeMovie.app", isDirectory: true)
    try FileManager.default.createDirectory(at: blockedBundle, withIntermediateDirectories: true)
    let blockedExtensions = [
      "run.command",
      "launch.terminal",
      "installer.pkg",
      "auto.workflow",
      "payload.sh",
      "script.scpt",
      "script.py",
      "script.rb",
    ]
    var blockedURLs: [URL] = [blockedBundle]
    for filename in blockedExtensions {
      let fileURL = tempDir.appendingPathComponent(filename)
      try Data("#!/bin/sh\necho blocked\n".utf8).write(to: fileURL)
      blockedURLs.append(fileURL)
    }

    // Finder Alias pointing to an executable target must be blocked.
    let aliasTarget = tempDir.appendingPathComponent("run.command")
    let finderAlias = tempDir.appendingPathComponent("WatchMovie")
    let bookmarkData = try aliasTarget.bookmarkData(
      options: .suitableForBookmarkFile,
      includingResourceValuesForKeys: nil,
      relativeTo: nil
    )
    try URL.writeBookmarkData(bookmarkData, to: finderAlias)
    blockedURLs.append(finderAlias)

    // Disguised symlink: movie.mkv -> run.command
    let disguisedSymlink = tempDir.appendingPathComponent("movie.mkv")
    try FileManager.default.createSymbolicLink(
      at: disguisedSymlink,
      withDestinationURL: tempDir.appendingPathComponent("run.command")
    )
    blockedURLs.append(disguisedSymlink)

    // Extensionless +x executable script / binary.
    let extensionlessExec = tempDir.appendingPathComponent("ExtensionlessBinary")
    try Data("#!/bin/sh\necho hi\n".utf8).write(to: extensionlessExec)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755],
      ofItemAtPath: extensionlessExec.path
    )
    blockedURLs.append(extensionlessExec)

    for url in blockedURLs {
      let result = await opener.openWithDefaultApp(url)
      if case .failure(let error) = result {
        #expect(error == .unsafeExecutableBlocked(url.lastPathComponent))
      } else {
        Issue.record("Expected unsafeExecutableBlocked for \(url.lastPathComponent)")
      }
    }
    #expect(openedURLs.isEmpty)

    // Fail-closed: non-existent / unreadable metadata returns true from isBlockedExecutable.
    let missingURL = tempDir.appendingPathComponent("does-not-exist.mkv")
    #expect(SystemLocalFileOpener.isBlockedExecutable(missingURL))

    // Benign files (.mkv, .txt, and safe symlink to .mkv) are allowed.
    let benignMKV = tempDir.appendingPathComponent("Sample.mkv")
    let benignTXT = tempDir.appendingPathComponent("Notes.txt")
    let safeSymlink = tempDir.appendingPathComponent("SafeAlias.mkv")
    try Data("video".utf8).write(to: benignMKV)
    try Data("notes".utf8).write(to: benignTXT)
    try FileManager.default.createSymbolicLink(at: safeSymlink, withDestinationURL: benignMKV)

    if case .failure(let error) = await opener.openWithDefaultApp(benignMKV) {
      Issue.record("Unexpected failure opening benign MKV: \(error)")
    }
    if case .failure(let error) = await opener.openWithDefaultApp(benignTXT) {
      Issue.record("Unexpected failure opening benign TXT: \(error)")
    }
    if case .failure(let error) = await opener.openWithDefaultApp(safeSymlink) {
      Issue.record("Unexpected failure opening safe MKV symlink: \(error)")
    }
    #expect(openedURLs == [benignMKV, benignTXT, safeSymlink])
  }

  @Test(
    "LocalFilePathResolver blocks escaping/dangling/loop symlinks while allowing internal links")
  func testLocalFilePathResolverSymlinkContainment() throws {
    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue65-Symlink-\(UUID().uuidString)",
      isDirectory: true
    )
    let baseDir = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
    let outsideDir = tempRoot.appendingPathComponent("Outside", isDirectory: true)
    let innerDir = baseDir.appendingPathComponent("Inner", isDirectory: true)
    try FileManager.default.createDirectory(at: innerDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
    try Data("secret".utf8).write(to: outsideSecret)

    let innerTarget = innerDir.appendingPathComponent("actual.mkv")
    try Data("ok".utf8).write(to: innerTarget)

    // 1. Escaping file symlink.
    let escapingFile = baseDir.appendingPathComponent("escape.mkv")
    try FileManager.default.createSymbolicLink(at: escapingFile, withDestinationURL: outsideSecret)
    #expect(LocalFilePathResolver.resolveRelativePath("escape.mkv", within: baseDir) == nil)
    #expect(!LocalFilePathResolver.isStrictDescendant(escapingFile, of: baseDir))

    // 2. Escaping directory symlink.
    let escapingDir = baseDir.appendingPathComponent("linked_dir")
    try FileManager.default.createSymbolicLink(at: escapingDir, withDestinationURL: outsideDir)
    #expect(
      LocalFilePathResolver.resolveRelativePath("linked_dir/secret.txt", within: baseDir) == nil
    )

    // 3. Dangling symlink pointing outside baseDir.
    let danglingEscape = baseDir.appendingPathComponent("dangling.mkv")
    try FileManager.default.createSymbolicLink(
      atPath: danglingEscape.path,
      withDestinationPath: "../Outside/does-not-exist.mkv"
    )
    #expect(LocalFilePathResolver.resolveRelativePath("dangling.mkv", within: baseDir) == nil)

    // 4. Symlink loop.
    let loopLink = baseDir.appendingPathComponent("loop.mkv")
    try FileManager.default.createSymbolicLink(
      atPath: loopLink.path,
      withDestinationPath: "loop.mkv"
    )
    #expect(LocalFilePathResolver.resolveRelativePath("loop.mkv", within: baseDir) == nil)

    // 5. Symlink pointing back to baseDir itself (not a strict descendant).
    let selfLink = baseDir.appendingPathComponent("self")
    try FileManager.default.createSymbolicLink(atPath: selfLink.path, withDestinationPath: ".")
    #expect(LocalFilePathResolver.resolveRelativePath("self", within: baseDir) == nil)

    // 6. Safe internal symlink staying strictly inside baseDir succeeds.
    let internalLink = baseDir.appendingPathComponent("safe-link.mkv")
    try FileManager.default.createSymbolicLink(
      atPath: internalLink.path,
      withDestinationPath: "Inner/actual.mkv"
    )
    let resolvedInternal = LocalFilePathResolver.resolveRelativePath(
      "safe-link.mkv",
      within: baseDir
    )
    #expect(resolvedInternal?.standardizedFileURL == internalLink.standardizedFileURL)
  }

  @Test("LocalFilePathResolver expands tilde for local paths and mount prefixes only")
  func testTildePathExpansion() {
    let mockHome = "/mock-home"

    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~/Downloads/",
        expandTilde: true,
        homeDirectory: mockHome
      ) == "/mock-home/Downloads"
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~",
        expandTilde: true,
        homeDirectory: mockHome
      ) == "/mock-home"
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~/Downloads/../etc",
        expandTilde: true,
        homeDirectory: mockHome
      ) == nil
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~/Downloads",
        expandTilde: false,
        homeDirectory: mockHome
      ) == nil
    )

    let dirURL = LocalFilePathResolver.expandedLocalDirectoryURL(
      " ~/Movies/PT ",
      homeDirectory: mockHome
    )
    #expect(dirURL?.path == "/mock-home/Movies/PT")

    let localProfile = ServerProfile(name: "Local", host: "127.0.0.1")
    let localBase = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "~/Downloads/PT",
      profile: localProfile,
      homeDirectory: mockHome
    )
    #expect(localBase?.path == "/mock-home/Downloads/PT")

    let remoteProfile = ServerProfile(
      name: "NAS",
      host: "192.168.1.50",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/volume1/PT", localMountPrefix: "~/Mounts/PT")
      ]
    )
    let mappedBase = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/PT/Movies",
      profile: remoteProfile,
      homeDirectory: mockHome
    )
    #expect(mappedBase?.path == "/mock-home/Mounts/PT/Movies")

    // Remote downloadDir with ~ is NOT expanded for remote profiles.
    #expect(
      LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: "~/Downloads",
        profile: remoteProfile,
        homeDirectory: mockHome
      ) == nil
    )

    // RemotePathMapping.isValid allows ~ in localMountPrefix and rejects ~ in remotePrefix.
    #expect(
      RemotePathMapping(remotePrefix: "/volume1/PT", localMountPrefix: "~/Mounts/PT").isValid
    )
    #expect(
      !RemotePathMapping(remotePrefix: "~/volume1/PT", localMountPrefix: "/Volumes/PT").isValid
    )
  }
}
