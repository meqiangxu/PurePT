import CommonCrypto
import Darwin
import Foundation
import PurePTCore

enum QBittorrentIntegrationEnvironment {
  static var isIntegrationRequired: Bool {
    ProcessInfo.processInfo.environment["PUREPT_REQUIRE_QBITTORRENT_INTEGRATION"] == "1"
  }

  static var isIntegrationSkipped: Bool {
    ProcessInfo.processInfo.environment["PUREPT_SKIP_INTEGRATION"] == "1"
  }

  static func isExecutableRegularFile(
    atPath path: String,
    fileManager: FileManager = .default
  ) -> Bool {
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue
    else {
      return false
    }
    return fileManager.isExecutableFile(atPath: path)
  }

  static func findDaemonBinaryPath(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectoryPath: String = NSHomeDirectory(),
    isExecutable: (String) -> Bool = { isExecutableRegularFile(atPath: $0) }
  ) -> String? {
    if let customPath = environment["PUREPT_QBITTORRENT_DAEMON"]?.trimmingCharacters(
      in: .whitespacesAndNewlines
    ), !customPath.isEmpty, isExecutable(customPath) {
      return customPath
    }

    let standardNoxPaths = [
      "/opt/homebrew/bin/qbittorrent-nox",
      "/usr/local/bin/qbittorrent-nox",
      "/opt/local/bin/qbittorrent-nox",
    ]
    for candidate in standardNoxPaths where isExecutable(candidate) {
      return candidate
    }

    if let pathEnv = environment["PATH"] {
      for dir in pathEnv.split(separator: ":") {
        let candidate = URL(fileURLWithPath: String(dir))
          .appendingPathComponent("qbittorrent-nox").path
        if isExecutable(candidate) {
          return candidate
        }
      }
    }

    var appBundlePaths = [
      "/Applications/qbittorrent.app/Contents/MacOS/qbittorrent",
      "/Applications/qBittorrent.app/Contents/MacOS/qbittorrent",
    ]
    let trimmedHome = homeDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedHome.isEmpty {
      let homeApps = URL(fileURLWithPath: trimmedHome, isDirectory: true)
        .appendingPathComponent("Applications", isDirectory: true)
      appBundlePaths.append(
        homeApps
          .appendingPathComponent("qbittorrent.app/Contents/MacOS/qbittorrent")
          .path
      )
      appBundlePaths.append(
        homeApps
          .appendingPathComponent("qBittorrent.app/Contents/MacOS/qbittorrent")
          .path
      )
    }

    for candidate in appBundlePaths where isExecutable(candidate) {
      return candidate
    }

    return nil
  }

  static var shouldRunIntegrationSuite: Bool {
    if isIntegrationSkipped {
      return false
    }
    if isIntegrationRequired {
      return true
    }
    return findDaemonBinaryPath() != nil
  }

  static func requireDaemonBinaryPath() throws -> String {
    guard let path = findDaemonBinaryPath() else {
      throw HarnessError.daemonNotFound(
        "qBittorrent daemon not found. Install qbittorrent.app in /Applications, "
          + "install qbittorrent-nox, or set PUREPT_QBITTORRENT_DAEMON=/path/to/qbittorrent."
      )
    }
    return path
  }
}

final class QBittorrentDaemonHarness: @unchecked Sendable {
  let rootDir: URL
  let downloadDir: URL
  let logFileURL: URL
  let webUIPort: Int
  let peerPort: Int
  let username: String
  let password: String

  private let process: Process
  private let watchdogProcess: Process?
  private let watchdogWriteHandle: FileHandle?
  private let lock = NSLock()
  private var isStopped = false

  var profile: ServerProfile {
    ServerProfile(
      name: "qBittorrent Integration (\(webUIPort))",
      host: "127.0.0.1",
      port: webUIPort,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: username,
      password: password,
      downloadDirPresets: [downloadDir.path],
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
  }

  private init(
    rootDir: URL,
    downloadDir: URL,
    logFileURL: URL,
    webUIPort: Int,
    peerPort: Int,
    username: String,
    password: String,
    process: Process,
    watchdogProcess: Process?,
    watchdogWriteHandle: FileHandle?
  ) {
    self.rootDir = rootDir
    self.downloadDir = downloadDir
    self.logFileURL = logFileURL
    self.webUIPort = webUIPort
    self.peerPort = peerPort
    self.username = username
    self.password = password
    self.process = process
    self.watchdogProcess = watchdogProcess
    self.watchdogWriteHandle = watchdogWriteHandle
  }

  deinit {
    stop()
  }

  static func start() async throws -> QBittorrentDaemonHarness {
    let daemonPath = try QBittorrentIntegrationEnvironment.requireDaemonBinaryPath()
    var lastError: Error?

    for attempt in 1...3 {
      do {
        return try await launchOnce(daemonPath: daemonPath)
      } catch {
        lastError = error
        if attempt < 3 {
          try? await Task.sleep(nanoseconds: 250_000_000)
        }
      }
    }

    throw lastError
      ?? HarnessError.portAllocationFailed("Unknown failure starting qBittorrent daemon.")
  }

  func stop() {
    let shouldCleanup: Bool = lock.withLock {
      if isStopped {
        return false
      }
      isStopped = true
      return true
    }
    guard shouldCleanup else { return }

    if let watchdogProcess {
      Self.terminateProcess(watchdogProcess, timeout: 0.5)
    }
    try? watchdogWriteHandle?.close()

    Self.terminateProcess(process, timeout: 4.0)

    try? FileManager.default.removeItem(at: rootDir)
  }

  private static func terminateProcess(_ process: Process, timeout: TimeInterval) {
    guard process.isRunning else { return }
    process.terminate()
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
      usleep(50_000)
    }
    if process.isRunning {
      Darwin.kill(process.processIdentifier, SIGKILL)
      process.waitUntilExit()
    }
  }

  private static func launchOnce(daemonPath: String) async throws -> QBittorrentDaemonHarness {
    let fm = FileManager.default
    let prefix =
      ProcessInfo.processInfo.environment["PUREPT_IT_PREFIX"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let dirPrefix = (prefix?.isEmpty == false) ? (prefix ?? "purept-it") : "purept-it"
    let rawRoot = fm.temporaryDirectory.appendingPathComponent(
      "\(dirPrefix)-qbt-\(UUID().uuidString)",
      isDirectory: true
    )
    try fm.createDirectory(at: rawRoot, withIntermediateDirectories: true)

    let rootDir = rawRoot.resolvingSymlinksInPath()
    let configName = "it\(UUID().uuidString.prefix(8).lowercased())"
    let profileBase = rootDir.appendingPathComponent("qBittorrent_\(configName)", isDirectory: true)
    let configDir = profileBase.appendingPathComponent("config", isDirectory: true)
    let downloadDir = rootDir.appendingPathComponent("downloads", isDirectory: true)
    let logFileURL = rootDir.appendingPathComponent("daemon.log", isDirectory: false)

    do {
      try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
      try fm.createDirectory(at: downloadDir, withIntermediateDirectories: true)

      let (webUIPort, peerPort) = try TransmissionDaemonHarness.allocateDistinctEphemeralPortPair()
      let username = "purept-qbt"
      let password = "qbt-pass-\(UUID().uuidString.prefix(10))"
      let pbkdf2Hash = try generatePBKDF2Hash(password: password)

      let iniContent = """
        [LegalNotice]
        Accepted=true

        [BitTorrent]
        Session\\DHTBootstrapNodes=127.0.0.1:1
        Session\\DHTEnabled=false
        Session\\DefaultSavePath=\(downloadDir.path)
        Session\\InterfaceAddress=127.0.0.1
        Session\\LSDEnabled=false
        Session\\PeXEnabled=false
        Session\\Port=\(peerPort)

        [Preferences]
        Connection\\UPnP=false
        General\\StartMinimized=true
        WebUI\\Address=127.0.0.1
        WebUI\\AuthSubnetWhitelistEnabled=false
        WebUI\\Enabled=true
        WebUI\\LocalHostAuth=true
        WebUI\\Password_PBKDF2="@ByteArray(\(pbkdf2Hash))"
        WebUI\\Port=\(webUIPort)
        WebUI\\UseUPnP=false
        WebUI\\Username=\(username)
        """
      let iniURL = configDir.appendingPathComponent("qBittorrent.ini", isDirectory: false)
      try iniContent.write(to: iniURL, atomically: true, encoding: .utf8)

      fm.createFile(atPath: logFileURL.path, contents: nil)
      let logHandle = try FileHandle(forWritingTo: logFileURL)
      defer { try? logHandle.close() }

      // The profile sets LegalNotice/Accepted. Older daemons reject --confirm-legal-notice.
      var args = [
        "--profile=\(rootDir.path)",
        "--configuration=\(configName)",
        "--webui-port=\(webUIPort)",
      ]
      let binaryName = URL(fileURLWithPath: daemonPath).lastPathComponent.lowercased()
      if !binaryName.contains("nox") {
        args.append("--no-splash")
      }

      let process = Process()
      process.executableURL = URL(fileURLWithPath: daemonPath)
      process.arguments = args
      process.standardOutput = logHandle
      process.standardError = logHandle

      try process.run()
      let pidFileURL = rootDir.appendingPathComponent("daemon.pid", isDirectory: false)
      try? "\(process.processIdentifier)\n".write(to: pidFileURL, atomically: true, encoding: .utf8)

      let watchdogProcess: Process
      let watchdogWriteHandle: FileHandle
      do {
        (watchdogProcess, watchdogWriteHandle) = try launchParentDeathWatchdog(
          daemonPID: process.processIdentifier,
          rootDir: rootDir
        )
      } catch {
        terminateProcess(process, timeout: 1.0)
        throw error
      }

      let harness = QBittorrentDaemonHarness(
        rootDir: rootDir,
        downloadDir: downloadDir,
        logFileURL: logFileURL,
        webUIPort: webUIPort,
        peerPort: peerPort,
        username: username,
        password: password,
        process: process,
        watchdogProcess: watchdogProcess,
        watchdogWriteHandle: watchdogWriteHandle
      )

      do {
        try await waitForReadiness(harness: harness)
        return harness
      } catch {
        harness.stop()
        throw error
      }
    } catch {
      try? fm.removeItem(at: rootDir)
      throw error
    }
  }

  private static func generatePBKDF2Hash(password: String) throws -> String {
    var salt = [UInt8](repeating: 0, count: 16)
    var rng = SystemRandomNumberGenerator()
    for index in salt.indices {
      salt[index] = UInt8.random(in: 0...255, using: &rng)
    }

    let passwordBytes = Array(password.utf8)
    let derivedCount = 64
    var derivedKey = [UInt8](repeating: 0, count: derivedCount)
    let status = derivedKey.withUnsafeMutableBytes { derivedBuf in
      salt.withUnsafeBytes { saltBuf in
        passwordBytes.withUnsafeBytes { passBuf in
          CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passBuf.baseAddress?.assumingMemoryBound(to: Int8.self),
            passwordBytes.count,
            saltBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512),
            100_000,
            derivedBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            derivedCount
          )
        }
      }
    }
    guard status == kCCSuccess else {
      throw HarnessError.portAllocationFailed("PBKDF2 derivation failed with status \(status).")
    }
    let saltB64 = Data(salt).base64EncodedString()
    let keyB64 = Data(derivedKey).base64EncodedString()
    return "\(saltB64):\(keyB64)"
  }

  private static func launchParentDeathWatchdog(
    daemonPID: Int32,
    rootDir: URL
  ) throws -> (Process, FileHandle) {
    let pipe = Pipe()
    let writeHandle = pipe.fileHandleForWriting
    let flags = Darwin.fcntl(writeHandle.fileDescriptor, F_GETFD)
    if flags >= 0 {
      _ = Darwin.fcntl(writeHandle.fileDescriptor, F_SETFD, flags | FD_CLOEXEC)
    }

    let script = """
      trap 'exit 0' TERM INT
      IFS= read -r _ || true
      pid="$1"
      dir="$2"
      case "$(ps -p "$pid" -o comm= 2>/dev/null || true)" in
        *qbittorrent*)
          kill -TERM "$pid" 2>/dev/null || true
          sleep 0.3
          if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
          fi
          ;;
      esac
      rm -rf "$dir"
      """

    let watchdog = Process()
    watchdog.executableURL = URL(fileURLWithPath: "/bin/sh")
    watchdog.arguments = ["-c", script, "purept-qbt-watchdog", "\(daemonPID)", rootDir.path]
    watchdog.standardInput = pipe.fileHandleForReading
    watchdog.standardOutput = FileHandle.nullDevice
    watchdog.standardError = FileHandle.nullDevice

    do {
      try watchdog.run()
    } catch {
      try? pipe.fileHandleForReading.close()
      try? writeHandle.close()
      throw error
    }
    try? pipe.fileHandleForReading.close()
    return (watchdog, writeHandle)
  }

  private static func waitForReadiness(harness: QBittorrentDaemonHarness) async throws {
    guard let probeURL = URL(string: "http://127.0.0.1:\(harness.webUIPort)/api/v2/app/version")
    else {
      throw HarnessError.portAllocationFailed(
        "Invalid qBittorrent probe URL for port \(harness.webUIPort)"
      )
    }

    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpCookieStorage = nil
    config.timeoutIntervalForRequest = 2
    config.timeoutIntervalForResource = 2
    config.waitsForConnectivity = false
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(url: probeURL)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false

    let deadline = Date().addingTimeInterval(15.0)
    while Date() < deadline {
      if !harness.process.isRunning {
        throw HarnessError.daemonExitedEarly(
          status: harness.process.terminationStatus,
          logTail: readLogTail(at: harness.logFileURL)
        )
      }

      do {
        let (_, response) = try await session.data(for: request)
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 403 {
          return
        }
      } catch {
        // Daemon is still starting its WebUI listener.
      }

      try await Task.sleep(nanoseconds: 150_000_000)
    }

    throw HarnessError.startupTimeout(
      port: harness.webUIPort,
      logTail: readLogTail(at: harness.logFileURL)
    )
  }

  private static func readLogTail(at url: URL, maxBytes: Int = 4_096) -> String {
    guard let data = try? Data(contentsOf: url), !data.isEmpty else {
      return "<no daemon log output>"
    }
    let slice = data.suffix(maxBytes)
    return String(decoding: slice, as: UTF8.self)
  }
}
