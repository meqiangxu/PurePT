import Foundation

/// Structured stdout/stderr/exit-code result produced by `PurePTCLIRunner`.
public struct PurePTCLIOutput: Equatable, Sendable {
  /// POSIX exit code (`0` success, `1` runtime/RPC/safety error, `2` usage error).
  public let exitCode: Int32
  /// Redacted standard output string.
  public let stdout: String
  /// Redacted standard error string.
  public let stderr: String

  /// Creates a `PurePTCLIOutput` with passkey and credential redaction unless pre-redacted JSON.
  public init(exitCode: Int32, stdout: String = "", stderr: String = "", redact: Bool = true) {
    self.exitCode = exitCode
    self.stdout = redact ? SensitiveTextRedactor.redactSensitiveText(stdout) : stdout
    self.stderr = redact ? SensitiveTextRedactor.redactSensitiveText(stderr) : stderr
  }
}

/// Parsed CLI subcommand and validated options for `purept`.
public enum PurePTCLICommand: Equatable, Sendable {
  /// Show CLI usage help.
  case help
  /// Show CLI version.
  case version
  /// List configured servers without credentials.
  case servers(json: Bool)
  /// Show live server status, speeds, PT Safe state, and H&R timers.
  case status(server: String?, json: Bool)
  /// Diagnose errored torrents on a server.
  case errors(server: String?, json: Bool)
  /// Query or update Turtle Mode (`on` | `off` | `toggle` | `status`).
  case turtle(mode: AutomationTurtleAction?, server: String?, json: Bool)
  /// Add a local `.torrent` file, magnet URI, or HTTP(S) torrent URL.
  case add(
    source: String,
    server: String?,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String? = nil,
    routeByTracker: Bool = false,
    json: Bool
  )
  /// Rate-limited re-announce for errored or explicit torrent IDs.
  case reannounce(errorsOnly: Bool, torrentIDs: [String], server: String?, json: Bool)

  var outputsJSON: Bool {
    switch self {
    case .help, .version:
      return false
    case .servers(let json),
      .status(_, let json),
      .errors(_, let json),
      .turtle(_, _, let json),
      .add(_, _, _, _, _, _, _, let json),
      .reannounce(_, _, _, let json):
      return json
    }
  }
}

/// Strict argument parser for the `purept` CLI.
public enum PurePTCLIParser: Sendable {
  /// Parses CLI arguments (excluding argv[0]) into a `PurePTCLICommand`.
  public static func parse(_ arguments: [String]) throws -> PurePTCLICommand {
    guard let first = arguments.first else {
      return .help
    }

    switch first {
    case "-h", "--help", "help":
      if arguments.count > 1 {
        throw PurePTAutomationError.invalidArguments(
          "Unexpected argument '\(arguments[1])' after help."
        )
      }
      return .help

    case "-v", "--version", "version":
      if arguments.count > 1 {
        throw PurePTAutomationError.invalidArguments(
          "Unexpected argument '\(arguments[1])' after version."
        )
      }
      return .version

    case "servers":
      return try parseServers(Array(arguments.dropFirst()))

    case "status":
      return try parseStatus(Array(arguments.dropFirst()))

    case "errors":
      return try parseErrors(Array(arguments.dropFirst()))

    case "turtle":
      return try parseTurtle(Array(arguments.dropFirst()))

    case "add":
      return try parseAdd(Array(arguments.dropFirst()))

    case "reannounce":
      return try parseReannounce(Array(arguments.dropFirst()))

    default:
      throw PurePTAutomationError.invalidArguments("Unknown command or option: \(first)")
    }
  }

  private static func parseServers(_ args: [String]) throws -> PurePTCLICommand {
    var json = false
    var endOfOptions = false
    for arg in args {
      if endOfOptions {
        throw PurePTAutomationError.invalidArguments("Unexpected argument for 'servers': \(arg)")
      }
      switch arg {
      case "--":
        endOfOptions = true
      case "--json":
        json = true
      case "-h", "--help":
        return .help
      default:
        throw PurePTAutomationError.invalidArguments("Unknown option for 'servers': \(arg)")
      }
    }
    return .servers(json: json)
  }

  private static func parseStatus(_ args: [String]) throws -> PurePTCLICommand {
    let parsed = try parseServerAndJSONFlags(args, commandName: "status")
    if parsed.showHelp { return .help }
    return .status(server: parsed.server, json: parsed.json)
  }

  private static func parseErrors(_ args: [String]) throws -> PurePTCLICommand {
    let parsed = try parseServerAndJSONFlags(args, commandName: "errors")
    if parsed.showHelp { return .help }
    return .errors(server: parsed.server, json: parsed.json)
  }

  private static func parseTurtle(_ args: [String]) throws -> PurePTCLICommand {
    var server: String?
    var json = false
    var modeToken: String?
    var endOfOptions = false
    var idx = 0

    while idx < args.count {
      let arg = args[idx]
      if !endOfOptions {
        if arg == "--" {
          endOfOptions = true
          idx += 1
          continue
        } else if arg == "-h" || arg == "--help" {
          return .help
        } else if arg == "--json" {
          json = true
          idx += 1
          continue
        } else if let value = try consumeOption("--server", args: args, index: &idx) {
          server = value
          continue
        } else if arg.hasPrefix("-") {
          throw PurePTAutomationError.invalidArguments("Unknown option for 'turtle': \(arg)")
        }
      }
      guard modeToken == nil else {
        throw PurePTAutomationError.invalidArguments("Unexpected argument for 'turtle': \(arg)")
      }
      modeToken = arg
      idx += 1
    }

    let action: AutomationTurtleAction?
    if let modeToken {
      switch modeToken.lowercased() {
      case "on", "enable":
        action = .enable
      case "off", "disable":
        action = .disable
      case "toggle":
        action = .toggle
      case "status":
        action = nil
      default:
        throw PurePTAutomationError.invalidArguments(
          "Invalid turtle mode '\(modeToken)'. Expected status, on, off, or toggle."
        )
      }
    } else {
      action = nil
    }

    return .turtle(mode: action, server: server, json: json)
  }

  private static func parseAdd(_ args: [String]) throws -> PurePTCLICommand {
    var source: String?
    var server: String?
    var downloadDir: String?
    var paused = false
    var labels: [String] = []
    var category: String?
    var routeByTracker = false
    var json = false
    var endOfOptions = false
    var idx = 0

    while idx < args.count {
      let arg = args[idx]
      if !endOfOptions {
        if arg == "--" {
          endOfOptions = true
          idx += 1
          continue
        } else if arg == "-h" || arg == "--help" {
          return .help
        } else if arg == "--json" {
          json = true
          idx += 1
          continue
        } else if arg == "--paused" {
          paused = true
          idx += 1
          continue
        } else if arg == "--route-by-tracker" {
          routeByTracker = true
          idx += 1
          continue
        } else if let value = try consumeOption("--server", args: args, index: &idx) {
          server = value
          continue
        } else if let value = try consumeOption("--dir", args: args, index: &idx) {
          downloadDir = value
          continue
        } else if let value = try consumeOption("--category", args: args, index: &idx) {
          category = value
          continue
        } else if let value = try consumeOption("--label", args: args, index: &idx) {
          labels.append(contentsOf: TorrentLabelUtility.parseInput(value))
          continue
        } else if let value = try consumeOption("--labels", args: args, index: &idx) {
          labels.append(contentsOf: TorrentLabelUtility.parseInput(value))
          continue
        } else if arg.hasPrefix("-") {
          throw PurePTAutomationError.invalidArguments("Unknown option for 'add': \(arg)")
        }
      }
      guard source == nil else {
        throw PurePTAutomationError.invalidArguments("Unexpected extra argument for 'add': \(arg)")
      }
      source = arg
      idx += 1
    }

    guard let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PurePTAutomationError.invalidArguments(
        "Missing <source> path or magnet URI for 'add'."
      )
    }

    return .add(
      source: source,
      server: server,
      downloadDir: downloadDir,
      paused: paused,
      labels: TorrentLabelUtility.normalizeList(labels),
      category: category,
      routeByTracker: routeByTracker,
      json: json
    )
  }

  private static func parseReannounce(_ args: [String]) throws -> PurePTCLICommand {
    var errorsOnly = false
    var torrentIDs: [String] = []
    var server: String?
    var json = false
    var endOfOptions = false
    var idx = 0

    while idx < args.count {
      let arg = args[idx]
      if !endOfOptions {
        if arg == "--" {
          endOfOptions = true
          idx += 1
          continue
        } else if arg == "-h" || arg == "--help" {
          return .help
        } else if arg == "--json" {
          json = true
          idx += 1
          continue
        } else if arg == "--errors" {
          errorsOnly = true
          idx += 1
          continue
        } else if let value = try consumeOption("--server", args: args, index: &idx) {
          server = value
          continue
        } else if arg.hasPrefix("-") {
          throw PurePTAutomationError.invalidArguments("Unknown option for 'reannounce': \(arg)")
        }
      }
      torrentIDs.append(arg)
      idx += 1
    }

    guard errorsOnly || !torrentIDs.isEmpty else {
      throw PurePTAutomationError.invalidArguments(
        "Specify torrent IDs or pass --errors to reannounce errored torrents."
      )
    }

    return .reannounce(
      errorsOnly: errorsOnly,
      torrentIDs: torrentIDs,
      server: server,
      json: json
    )
  }

  private static func parseServerAndJSONFlags(
    _ args: [String],
    commandName: String
  ) throws -> (server: String?, json: Bool, showHelp: Bool) {
    var server: String?
    var json = false
    var endOfOptions = false
    var idx = 0

    while idx < args.count {
      let arg = args[idx]
      if endOfOptions {
        throw PurePTAutomationError.invalidArguments(
          "Unexpected argument for '\(commandName)': \(arg)"
        )
      }
      if arg == "--" {
        endOfOptions = true
        idx += 1
      } else if arg == "-h" || arg == "--help" {
        return (nil, false, true)
      } else if arg == "--json" {
        json = true
        idx += 1
      } else if let value = try consumeOption("--server", args: args, index: &idx) {
        server = value
      } else {
        throw PurePTAutomationError.invalidArguments("Unknown option for '\(commandName)': \(arg)")
      }
    }

    return (server, json, false)
  }

  private static func consumeOption(
    _ name: String,
    args: [String],
    index: inout Int
  ) throws -> String? {
    let current = args[index]
    if current == name {
      guard index + 1 < args.count else {
        throw PurePTAutomationError.invalidArguments("Option '\(name)' requires a value.")
      }
      let value = args[index + 1]
      guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw PurePTAutomationError.invalidArguments("Option '\(name)' requires a non-empty value.")
      }
      guard !value.hasPrefix("-") else {
        throw PurePTAutomationError.invalidArguments(
          "Option '\(name)' requires a value (got flag '\(value)'). "
            + "Use '\(name)=<value>' for values starting with '-'."
        )
      }
      index += 2
      return value
    }
    let prefix = "\(name)="
    if current.hasPrefix(prefix) {
      let value = String(current.dropFirst(prefix.count))
      guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw PurePTAutomationError.invalidArguments("Option '\(name)' requires a non-empty value.")
      }
      index += 1
      return value
    }
    return nil
  }
}

/// Executes parsed `purept` CLI commands against `PurePTAutomationService`.
public struct PurePTCLIRunner: Sendable {
  /// CLI semantic version string.
  public static let cliVersion = PurePTBuildInfo.version

  /// Concise usage help text.
  public static let helpText = """
    Usage: purept <command> [options]

    Commands:
      servers [--json]
      status [--server <name|id>] [--json]
      errors [--server <name|id>] [--json]
      turtle [status|on|off|toggle] [--server <name|id>] [--json]
      add <file.torrent|magnet:?...|http(s)://...> [--server <name|id>]
          [--dir <path>] [--category <name>] [--paused] [--label <tag> | --labels <tags>]
          [--route-by-tracker] [--json]
      reannounce [<id>...] [--errors] [--server <name|id>] [--json]
      version | --version | -v
      help | --help | -h
    """

  private let service: PurePTAutomationService

  /// Creates a CLI runner backed by `service`.
  public init(service: PurePTAutomationService = PurePTAutomationService()) {
    self.service = service
  }

  /// Parses `arguments` and executes the requested command.
  public func run(arguments: [String]) async -> PurePTCLIOutput {
    let parseErrorWantsJSON = arguments.prefix(while: { $0 != "--" }).contains("--json")
    let command: PurePTCLICommand
    do {
      command = try PurePTCLIParser.parse(arguments)
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return makeErrorOutput(exitCode: 2, message: detail, asJSON: parseErrorWantsJSON)
    }

    do {
      switch command {
      case .help:
        return PurePTCLIOutput(exitCode: 0, stdout: Self.helpText + "\n")

      case .version:
        return PurePTCLIOutput(exitCode: 0, stdout: "purept \(Self.cliVersion)\n")

      case .servers(let json):
        let servers = service.listServers()
        if json {
          let payload = try PurePTAutomationService.encodeRedactedJSON(servers, prettyPrinted: true)
          return PurePTCLIOutput(exitCode: 0, stdout: payload + "\n", redact: false)
        }
        return PurePTCLIOutput(exitCode: 0, stdout: formatServers(servers))

      case .status(let server, let json):
        let report = try await service.getStatus(server: server)
        if json {
          let payload = try PurePTAutomationService.encodeRedactedJSON(report, prettyPrinted: true)
          return PurePTCLIOutput(exitCode: 0, stdout: payload + "\n", redact: false)
        }
        return PurePTCLIOutput(exitCode: 0, stdout: formatStatus(report))

      case .errors(let server, let json):
        let report = try await service.diagnoseErrors(server: server)
        if json {
          let payload = try PurePTAutomationService.encodeRedactedJSON(report, prettyPrinted: true)
          return PurePTCLIOutput(exitCode: 0, stdout: payload + "\n", redact: false)
        }
        return PurePTCLIOutput(exitCode: 0, stdout: formatErrors(report))

      case .turtle(let mode, let server, let json):
        let result = try await service.setTurtleMode(server: server, action: mode)
        if json {
          let payload = try PurePTAutomationService.encodeRedactedJSON(result, prettyPrinted: true)
          return PurePTCLIOutput(exitCode: 0, stdout: payload + "\n", redact: false)
        }
        return PurePTCLIOutput(exitCode: 0, stdout: formatTurtle(result))

      case .add(
        let source, let server, let downloadDir, let paused, let labels, let category,
        let routeByTracker, let json
      ):
        let result = try await service.addTorrent(
          server: server,
          source: source,
          downloadDir: downloadDir,
          paused: paused,
          labels: labels,
          category: category,
          routeByTracker: routeByTracker
        )
        if json {
          let payload = try PurePTAutomationService.encodeRedactedJSON(result, prettyPrinted: true)
          return PurePTCLIOutput(exitCode: 0, stdout: payload + "\n", redact: false)
        }
        return PurePTCLIOutput(exitCode: 0, stdout: formatAdd(result))

      case .reannounce(let errorsOnly, let torrentIDs, let server, let json):
        let result = try await service.reannounce(
          server: server,
          torrentIDs: torrentIDs.isEmpty ? nil : torrentIDs,
          errorsOnly: errorsOnly
        )
        if json {
          let payload = try PurePTAutomationService.encodeRedactedJSON(result, prettyPrinted: true)
          return PurePTCLIOutput(exitCode: 0, stdout: payload + "\n", redact: false)
        }
        return PurePTCLIOutput(exitCode: 0, stdout: formatReannounce(result))
      }
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      return makeErrorOutput(exitCode: 1, message: detail, asJSON: command.outputsJSON)
    }
  }

  private func makeErrorOutput(exitCode: Int32, message: String, asJSON: Bool) -> PurePTCLIOutput {
    let redacted = SensitiveTextRedactor.redactSensitiveText(message)
    if asJSON,
      let encoded = try? PurePTAutomationService.encodeRedactedJSON(
        ["error": redacted],
        prettyPrinted: false
      )
    {
      return PurePTCLIOutput(exitCode: exitCode, stderr: encoded + "\n", redact: false)
    }
    return PurePTCLIOutput(exitCode: exitCode, stderr: "error: \(redacted)\n")
  }

  private func formatServers(_ servers: [RedactedServerSummary]) -> String {
    guard !servers.isEmpty else {
      return "No servers configured.\n"
    }
    let lines = servers.map { server in
      let marker = server.isActive ? "*" : " "
      return
        "\(marker) \(server.name) [\(server.engine.shortBadge)] "
        + "\(server.address) (\(server.id.uuidString))"
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func formatStatus(_ report: RedactedStatusReport) -> String {
    let ptSafe =
      report.isPTSafe
      ? "PT Safe"
      : "UNSAFE (\(report.unsafeProtocols.joined(separator: ", ")))"
    let turtle =
      report.isTurtleModeEnabled
      ? "Turtle On (↓ \(report.altSpeedDownKBps) KB/s · ↑ \(report.altSpeedUpKBps) KB/s)"
      : "Turtle Off"
    var lines = [
      "\(report.serverName) [\(report.engine.displayName)]",
      "Speed: ↑ \(Formatters.speed(report.uploadSpeedBytesPerSecond)) · "
        + "↓ \(Formatters.speed(report.downloadSpeedBytesPerSecond))",
      "Torrents: \(report.activeTorrentCount) active · \(report.seedingTorrentCount) seeding · "
        + "\(report.pausedTorrentCount) paused · \(report.errorTorrentCount) errors · "
        + "\(report.protectedHitAndRunCount) H&R protected",
      "Safety: \(ptSafe) · \(turtle)",
    ]
    if !report.topHitAndRunTimers.isEmpty {
      lines.append("H&R Timers:")
      for timer in report.topHitAndRunTimers {
        let host = timer.trackerHost.map { " [\($0)]" } ?? ""
        lines.append("  - \(timer.torrentName)\(host): \(timer.remainingSummary)")
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func formatErrors(_ report: RedactedErrorDiagnosisReport) -> String {
    if report.diagnoses.isEmpty {
      return "No errored torrents on \(report.serverName).\n"
    }
    var lines = ["\(report.serverName): \(report.errorCount) errored torrent(s)"]
    for item in report.diagnoses {
      let title = item.title ?? "Error"
      lines.append("- \(item.torrentName) [\(item.torrentID)]: \(title)")
      lines.append("  Message: \(item.redactedErrorMessage)")
      if let action = item.recommendedAction {
        lines.append("  Action: \(action)")
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func formatTurtle(_ result: RedactedTurtleModeResult) -> String {
    let state = result.isEnabled ? "enabled" : "disabled"
    return
      "\(result.serverName): Turtle Mode \(state) "
      + "(↓ \(result.altSpeedDownKBps) KB/s · ↑ \(result.altSpeedUpKBps) KB/s)\n"
  }

  private func formatAdd(_ result: RedactedAddTorrentResult) -> String {
    let status = result.paused ? "paused" : "started"
    let duplicateNote = result.isDuplicate ? " (duplicate)" : ""
    let routeNote: String
    if let profileName = result.matchedProfileName {
      routeNote = " [profile: \(profileName)]"
    } else if let reason = result.routingReason {
      routeNote = " [route: \(reason)]"
    } else {
      routeNote = ""
    }
    return "\(result.serverName): Added '\(result.torrentName)' (\(status))\(duplicateNote)"
      + "\(routeNote)\n"
  }

  private func formatReannounce(_ result: RedactedReannounceResult) -> String {
    var parts = [
      "\(result.serverName): Re-announced \(result.reannouncedIDs.count) torrent(s)"
    ]
    if !result.skippedCooldown.isEmpty {
      parts.append("skipped \(result.skippedCooldown.count) on cooldown")
    }
    if !result.missingIDs.isEmpty {
      parts.append("\(result.missingIDs.count) missing")
    }
    if result.truncatedCount > 0 {
      parts.append("\(result.truncatedCount) truncated")
    }
    return parts.joined(separator: ", ") + ".\n"
  }
}
