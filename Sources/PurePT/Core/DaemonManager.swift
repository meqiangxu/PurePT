import Foundation
import PurePTCore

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
        return (
          false,
          L10n.string("Homebrew (brew) was not found in /opt/homebrew/bin or /usr/local/bin.")
        )
      }

      return Self.runProcess(
        executableURL: URL(fileURLWithPath: brewPath),
        arguments: ["services", "start", "transmission-cli"]
      )
    }.value
  }

  static func runProcess(
    executableURL: URL,
    arguments: [String]
  ) -> (success: Bool, output: String) {
    let process = Process()
    process.executableURL = executableURL
    process.arguments = arguments

    let pipe = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = pipe

    do {
      try process.run()
      try? pipe.fileHandleForWriting.close()
      let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
      try? pipe.fileHandleForReading.close()
      process.waitUntilExit()
      let output =
        String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return (process.terminationStatus == 0, output)
    } catch {
      try? pipe.fileHandleForWriting.close()
      try? pipe.fileHandleForReading.close()
      return (false, error.localizedDescription)
    }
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
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice

    do {
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus == 0
    } catch {
      return false
    }
  }
}
