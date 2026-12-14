import Darwin
import Foundation
import PurePTCore

@testable import PurePT

enum IntegrationTestEnvironment {
  static var isIntegrationRequired: Bool {
    ProcessInfo.processInfo.environment["PUREPT_REQUIRE_INTEGRATION"] == "1"
  }

  static var isIntegrationSkipped: Bool {
    ProcessInfo.processInfo.environment["PUREPT_SKIP_INTEGRATION"] == "1"
  }

  static func findDaemonBinaryPath() -> String? {
    let fm = FileManager.default
    let env = ProcessInfo.processInfo.environment

    if let customPath = env["PUREPT_TRANSMISSION_DAEMON"]?.trimmingCharacters(
      in: .whitespacesAndNewlines
    ), !customPath.isEmpty, fm.isExecutableFile(atPath: customPath) {
      return customPath
    }

    let standardPaths = [
      "/opt/homebrew/bin/transmission-daemon",
      "/usr/local/bin/transmission-daemon",
      "/opt/local/bin/transmission-daemon",
    ]
    for candidate in standardPaths where fm.isExecutableFile(atPath: candidate) {
      return candidate
    }

    if let pathEnv = env["PATH"] {
      for dir in pathEnv.split(separator: ":") {
        let candidate = URL(fileURLWithPath: String(dir))
          .appendingPathComponent("transmission-daemon").path
        if fm.isExecutableFile(atPath: candidate) {
          return candidate
        }
      }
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
        "transmission-daemon not found. Install via 'brew install transmission-cli' "
          + "or set PUREPT_TRANSMISSION_DAEMON."
      )
    }
    return path
  }
}

enum HarnessError: LocalizedError, Sendable {
  case daemonNotFound(String)
  case portAllocationFailed(String)
  case daemonExitedEarly(status: Int32, logTail: String)
  case startupTimeout(port: Int, logTail: String)

  var errorDescription: String? {
    switch self {
    case .daemonNotFound(let detail):
      return detail
    case .portAllocationFailed(let detail):
      return "Failed to allocate ephemeral TCP port: \(detail)"
    case .daemonExitedEarly(let status, let logTail):
      return "transmission-daemon exited early with status \(status). Log:\n\(logTail)"
    case .startupTimeout(let port, let logTail):
      return "Timed out waiting for transmission-daemon on port \(port). Log:\n\(logTail)"
    }
  }
}

final class TransmissionDaemonHarness: @unchecked Sendable {
  let rootDir: URL
  let configDir: URL
  let downloadDir: URL
  let movedDir: URL
  let logFileURL: URL
  let rpcPort: Int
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
      name: "Integration Daemon (\(rpcPort))",
      host: "127.0.0.1",
      port: rpcPort,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: username,
      password: password,
      downloadDirPresets: [downloadDir.path]
    )
  }

  private init(
    rootDir: URL,
    configDir: URL,
    downloadDir: URL,
    movedDir: URL,
    logFileURL: URL,
    rpcPort: Int,
    peerPort: Int,
    username: String,
    password: String,
    process: Process,
    watchdogProcess: Process?,
    watchdogWriteHandle: FileHandle?
  ) {
    self.rootDir = rootDir
    self.configDir = configDir
    self.downloadDir = downloadDir
    self.movedDir = movedDir
    self.logFileURL = logFileURL
    self.rpcPort = rpcPort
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

  static func start(initialUnsafeProtocols: Bool = true) async throws -> TransmissionDaemonHarness {
    let daemonPath = try IntegrationTestEnvironment.requireDaemonBinaryPath()
    var lastError: Error?

    for attempt in 1...3 {
      do {
        return try await launchOnce(
          daemonPath: daemonPath,
          initialUnsafeProtocols: initialUnsafeProtocols
        )
      } catch {
        lastError = error
        if attempt < 3 {
          try? await Task.sleep(nanoseconds: 150_000_000)
        }
      }
    }

    throw lastError
      ?? HarnessError.portAllocationFailed("Unknown failure starting transmission-daemon.")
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

    Self.terminateProcess(process, timeout: 3.0)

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

  private static func launchOnce(
    daemonPath: String,
    initialUnsafeProtocols: Bool
  ) async throws -> TransmissionDaemonHarness {
    let fm = FileManager.default
    let prefix =
      ProcessInfo.processInfo.environment["PUREPT_IT_PREFIX"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let dirPrefix = (prefix?.isEmpty == false) ? (prefix ?? "purept-it") : "purept-it"
    let rawRoot = fm.temporaryDirectory.appendingPathComponent(
      "\(dirPrefix)-\(UUID().uuidString)",
      isDirectory: true
    )
    try fm.createDirectory(at: rawRoot, withIntermediateDirectories: true)

    let rootDir = rawRoot.resolvingSymlinksInPath()
    let configDir = rootDir.appendingPathComponent("config", isDirectory: true)
    let downloadDir = rootDir.appendingPathComponent("downloads", isDirectory: true)
    let movedDir = rootDir.appendingPathComponent("moved", isDirectory: true)
    let logFileURL = rootDir.appendingPathComponent("daemon.log", isDirectory: false)

    do {
      try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
      try fm.createDirectory(at: downloadDir, withIntermediateDirectories: true)
      try fm.createDirectory(at: movedDir, withIntermediateDirectories: true)

      let (rpcPort, peerPort) = try allocateDistinctEphemeralPortPair()

      let username = "purept-test"
      let password = "pt-secret-pass-\(UUID().uuidString.prefix(8))"

      let settings: [String: Any] = [
        "download-dir": downloadDir.path,
        "incomplete-dir-enabled": false,
        "dht-enabled": initialUnsafeProtocols,
        "pex-enabled": initialUnsafeProtocols,
        "lpd-enabled": initialUnsafeProtocols,
        "port-forwarding-enabled": false,
        "peer-port": peerPort,
        "peer-port-random-on-start": false,
        "bind-address-ipv4": "127.0.0.1",
        "rpc-enabled": true,
        "rpc-bind-address": "127.0.0.1",
        "rpc-port": rpcPort,
        "rpc-url": "/transmission/",
        "rpc-authentication-required": true,
        "rpc-username": username,
        "rpc-password": password,
        "rpc-whitelist-enabled": true,
        "rpc-whitelist": "127.0.0.1,::1",
        "rpc-host-whitelist-enabled": false,
        "utp-enabled": false,
        "alt-speed-enabled": false,
        "alt-speed-down": 50,
        "alt-speed-up": 50,
        "start-added-torrents": false,
        "watch-dir-enabled": false,
      ]

      let settingsData = try JSONSerialization.data(
        withJSONObject: settings,
        options: [.prettyPrinted, .sortedKeys]
      )
      let settingsURL = configDir.appendingPathComponent("settings.json")
      try settingsData.write(to: settingsURL, options: .atomic)

      let process = Process()
      process.executableURL = URL(fileURLWithPath: daemonPath)
      process.arguments = [
        "--foreground",
        "--config-dir", configDir.path,
        "--logfile", logFileURL.path,
        "--log-level=error",
        "--no-portmap",
      ]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice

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

      let harness = TransmissionDaemonHarness(
        rootDir: rootDir,
        configDir: configDir,
        downloadDir: downloadDir,
        movedDir: movedDir,
        logFileURL: logFileURL,
        rpcPort: rpcPort,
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
        *transmission-daemon*)
          kill -TERM "$pid" 2>/dev/null || true
          sleep 0.2
          if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
          fi
          ;;
      esac
      rm -rf "$dir"
      """

    let watchdog = Process()
    watchdog.executableURL = URL(fileURLWithPath: "/bin/sh")
    watchdog.arguments = ["-c", script, "purept-daemon-watchdog", "\(daemonPID)", rootDir.path]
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

  static func isTransmissionReadinessResponse(_ response: HTTPURLResponse) -> Bool {
    guard response.statusCode == 409 else { return false }
    let sessionID = response.value(forHTTPHeaderField: "X-Transmission-Session-Id")?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return sessionID?.isEmpty == false
  }

  private static func waitForReadiness(harness: TransmissionDaemonHarness) async throws {
    guard let rpcURL = harness.profile.rpcURL else {
      throw HarnessError.portAllocationFailed("Invalid RPC URL for port \(harness.rpcPort)")
    }

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 2
    config.timeoutIntervalForResource = 2
    config.waitsForConnectivity = false
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(url: rpcURL)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let credentials = Data("\(harness.username):\(harness.password)".utf8).base64EncodedString()
    request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
    request.httpBody = Data(#"{"method":"session-get"}"#.utf8)

    let deadline = Date().addingTimeInterval(10.0)
    while Date() < deadline {
      if !harness.process.isRunning {
        throw HarnessError.daemonExitedEarly(
          status: harness.process.terminationStatus,
          logTail: readLogTail(at: harness.logFileURL)
        )
      }

      do {
        let (_, response) = try await session.data(for: request)
        if let httpResponse = response as? HTTPURLResponse,
          isTransmissionReadinessResponse(httpResponse)
        {
          return
        }
      } catch {
        // Daemon is still binding its RPC listener; continue polling.
      }

      try await Task.sleep(nanoseconds: 100_000_000)
    }

    throw HarnessError.startupTimeout(
      port: harness.rpcPort,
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

  static func allocateDistinctEphemeralPortPair() throws -> (rpcPort: Int, peerPort: Int) {
    let first = try bindEphemeralSocket()
    defer { Darwin.close(first.fd) }

    var attempt = 0
    while attempt < 16 {
      attempt += 1
      let second = try bindEphemeralSocket()
      let secondPort = second.port
      Darwin.close(second.fd)
      if secondPort != first.port {
        return (rpcPort: first.port, peerPort: secondPort)
      }
    }

    throw HarnessError.portAllocationFailed(
      "Failed to allocate two distinct ephemeral ports after 16 attempts."
    )
  }

  private static func bindEphemeralSocket() throws -> (fd: Int32, port: Int) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw HarnessError.portAllocationFailed(String(cString: strerror(errno)))
    }

    var reuse: Int32 = 1
    Darwin.setsockopt(
      fd,
      SOL_SOCKET,
      SO_REUSEADDR,
      &reuse,
      socklen_t(MemoryLayout<Int32>.size)
    )

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindResult == 0 else {
      let message = String(cString: strerror(errno))
      Darwin.close(fd)
      throw HarnessError.portAllocationFailed(message)
    }

    var boundAddr = sockaddr_in()
    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        Darwin.getsockname(fd, sockPtr, &addrLen)
      }
    }
    guard nameResult == 0 else {
      let message = String(cString: strerror(errno))
      Darwin.close(fd)
      throw HarnessError.portAllocationFailed(message)
    }

    let port = Int(UInt16(bigEndian: boundAddr.sin_port))
    guard port > 0 else {
      Darwin.close(fd)
      throw HarnessError.portAllocationFailed("Bound port was 0")
    }
    return (fd: fd, port: port)
  }
}
