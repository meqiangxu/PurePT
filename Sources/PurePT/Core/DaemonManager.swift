import Foundation

struct DaemonManager: Sendable {
  enum LocalDaemonStatus: Equatable, Sendable {
    case unknown
    case running(binaryPath: String?)
    case installedNotRunning(binaryPath: String)
    case notInstalled

    var summary: String {
      switch self {
      case .unknown:
        return L10n.string("Checking local transmission-daemon...")
      case .running:
        return L10n.string("Local transmission-daemon is running")
      case .installedNotRunning:
        return L10n.string("transmission-daemon is installed but not running")
      case .notInstalled:
        return L10n.string("transmission-daemon is not installed locally")
      }
    }
  }

  static let installCommand =
    "brew install transmission-cli && brew services start transmission-cli"
  static let startCommand = "brew services start transmission-cli"

  static func detectLocalDaemon() async -> LocalDaemonStatus {
    await Task.detached(priority: .utility) {
      let binaryPath = findTransmissionDaemonBinary()
      let isRunning = isDaemonProcessRunning()

      if isRunning {
        return .running(binaryPath: binaryPath)
      }
      if let binaryPath {
        return .installedNotRunning(binaryPath: binaryPath)
      }
      return .notInstalled
    }.value
  }

  static func startLocalServiceViaBrew() async -> (success: Bool, output: String) {
    await Task.detached(priority: .userInitiated) {
      guard let brewPath = findBrewBinary() else {
        return (false, "Homebrew (brew) was not found in /opt/homebrew/bin or /usr/local/bin.")
      }

      let process = Process()
      process.executableURL = URL(fileURLWithPath: brewPath)
      process.arguments = ["services", "start", "transmission-cli"]

      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = pipe

      do {
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output =
          String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus == 0, output)
      } catch {
        return (false, error.localizedDescription)
      }
    }.value
  }

  private static func findTransmissionDaemonBinary() -> String? {
    let candidates = [
      "/opt/homebrew/bin/transmission-daemon",
      "/usr/local/bin/transmission-daemon",
      "/opt/local/bin/transmission-daemon",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    return nil
  }

  private static func findBrewBinary() -> String? {
    let candidates = [
      "/opt/homebrew/bin/brew",
      "/usr/local/bin/brew",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    return nil
  }

  private static func isDaemonProcessRunning() -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-x", "transmission-daemon"]
    process.standardOutput = Pipe()
    process.standardError = Pipe()

    do {
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus == 0
    } catch {
      return false
    }
  }
}
