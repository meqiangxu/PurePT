import Foundation

/// Kind of GitHub feedback template to prefill.
public enum FeedbackReportKind: String, CaseIterable, Identifiable, Sendable {
  /// Bug report template.
  case bugReport
  /// Feature request template.
  case featureRequest

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display title for the feedback kind.
  public var title: String {
    switch self {
    case .bugReport:
      return L10n.string("Bug Report")
    case .featureRequest:
      return L10n.string("Feature Request")
    }
  }

  /// SF Symbol name representing this feedback kind.
  public var symbolName: String {
    switch self {
    case .bugReport:
      return "ladybug.fill"
    case .featureRequest:
      return "lightbulb.fill"
    }
  }

  /// GitHub issue template filename associated with this kind.
  public var templateFilename: String {
    switch self {
    case .bugReport:
      return "bug_report.yml"
    case .featureRequest:
      return "feature_request.yml"
    }
  }
}

/// Whether the active profile targets a local or remote daemon.
public enum DaemonProfileKind: String, Equatable, Sendable {
  /// Locally managed or loopback daemon profile.
  case local
  /// Remote server daemon profile.
  case remote

  /// Human-readable label used in sanitized diagnostics.
  public var label: String {
    switch self {
    case .local:
      return "Local"
    case .remote:
      return "Remote"
    }
  }
}

/// High-level daemon connection state included in diagnostics.
public enum DiagnosticConnectionKind: String, Equatable, Sendable {
  /// Connected and receiving session state.
  case connected
  /// Connection attempt is currently in progress.
  case connecting
  /// Not currently connected to the daemon.
  case disconnected
}

/// Exact option strings defined in `.github/ISSUE_TEMPLATE/bug_report.yml`.
public enum PTSafeModeDiagnosticOption: String, CaseIterable, Equatable, Sendable {
  /// PT Safe Mode is enabled and daemon flags are safe.
  case enabledSafe = "Enabled (PT Safe green shield)"
  /// PT Safe Mode detected unsafe daemon discovery flags.
  case warningShown = "Warning shown (DHT/PEX/LPD enabled)"
  /// PT Safe Mode is turned off in settings.
  case disabledInSettings = "Disabled in Settings"
  /// Connection state prevents verifying daemon flags.
  case disconnectedOrUnknown = "Disconnected / Unknown"
}

/// Normalized error category emitted in sanitized bug reports.
public enum DiagnosticErrorCategory: Equatable, Sendable {
  /// No recent error recorded.
  case none
  /// Configured RPC URL is invalid.
  case invalidURL
  /// RPC call received invalid arguments.
  case invalidArgument
  /// HTTP 401 authentication failure.
  case unauthorized
  /// HTTP 403 access forbidden.
  case forbidden
  /// HTTP 409 missing Transmission session ID.
  case missingSessionID
  /// Non-success HTTP status code.
  case httpStatusError(Int)
  /// Daemon returned an RPC-level failure.
  case rpcError
  /// Failed to encode an RPC request.
  case encodingError
  /// Failed to decode an RPC response.
  case decodingError
  /// Network request timed out.
  case timeout
  /// Host was unreachable or refused connection.
  case networkUnreachable
  /// Device appears offline.
  case networkOffline
  /// Active network connection dropped.
  case connectionLost
  /// TLS or certificate validation failed.
  case tlsError
  /// Unclassified network transport error.
  case networkError
  /// Active profile switched mid-request.
  case profileChanged
  /// Any other unclassified error.
  case unknown

  /// Human-readable diagnostic description for the category.
  public var diagnosticLabel: String {
    switch self {
    case .none:
      return "None"
    case .invalidURL:
      return "Invalid RPC URL"
    case .invalidArgument:
      return "Invalid RPC Argument"
    case .unauthorized:
      return "Authentication Failed (HTTP 401)"
    case .forbidden:
      return "Access Forbidden (HTTP 403)"
    case .missingSessionID:
      return "Missing Session ID (HTTP 409)"
    case .httpStatusError(let code):
      return "HTTP Error (\(code))"
    case .rpcError:
      return "Daemon RPC Error"
    case .encodingError:
      return "RPC Request Encoding Error"
    case .decodingError:
      return "RPC Response Decoding Error"
    case .timeout:
      return "Request Timed Out"
    case .networkUnreachable:
      return "Host Unreachable / Connection Refused"
    case .networkOffline:
      return "Network Offline"
    case .connectionLost:
      return "Network Connection Lost"
    case .tlsError:
      return "TLS / Certificate Error"
    case .networkError:
      return "Network Error"
    case .profileChanged:
      return "Server Profile Changed"
    case .unknown:
      return "Unknown Error"
    }
  }

  /// Maps an arbitrary `Error` to a canonical diagnostic error category.
  public static func classify(_ error: Error) -> DiagnosticErrorCategory {
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .invalidURL:
        return .invalidURL
      case .invalidArgument:
        return .invalidArgument
      case .unauthorized:
        return .unauthorized
      case .forbidden:
        return .forbidden
      case .missingSessionID:
        return .missingSessionID
      case .httpError(let statusCode, _):
        return .httpStatusError(statusCode)
      case .rpcError:
        return .rpcError
      case .encodingError:
        return .encodingError
      case .decodingError:
        return .decodingError
      case .networkError(let detail):
        let classified = classify(errorMessage: detail)
        return classified == .none ? .networkError : classified
      case .profileChanged:
        return .profileChanged
      case .addedTorrentFileSelectionFailed:
        return .rpcError
      }
    }

    if let urlError = error as? URLError {
      return classify(urlErrorCode: urlError.code)
    }

    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      return classify(urlErrorCode: URLError.Code(rawValue: nsError.code))
    }

    let classified = classify(errorMessage: error.localizedDescription)
    return classified == .none ? .unknown : classified
  }

  /// Maps an error message string to a canonical diagnostic error category.
  public static func classify(errorMessage: String?) -> DiagnosticErrorCategory {
    guard let trimmed = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else {
      return .none
    }

    let lowered = trimmed.lowercased()
    if lowered.contains("401") || lowered.contains("unauthorized")
      || lowered.contains("authentication")
    {
      return .unauthorized
    }
    if lowered.contains("403") || lowered.contains("forbidden") {
      return .forbidden
    }
    if lowered.contains("409") || lowered.contains("session-id")
      || lowered.contains("session id")
    {
      return .missingSessionID
    }
    if lowered.contains("timed out") || lowered.contains("timeout") {
      return .timeout
    }
    if lowered.contains("offline") || lowered.contains("not connected to the internet") {
      return .networkOffline
    }
    if lowered.contains("connection lost") {
      return .connectionLost
    }
    if lowered.contains("could not connect") || lowered.contains("connection refused")
      || lowered.contains("cannot find host") || lowered.contains("cannot connect")
      || lowered.contains("unreachable")
    {
      return .networkUnreachable
    }
    if lowered.contains("ssl") || lowered.contains("tls") || lowered.contains("certificate") {
      return .tlsError
    }
    if lowered.contains("decode") || lowered.contains("json") || lowered.contains("parse") {
      return .decodingError
    }
    if lowered.contains("invalid") && lowered.contains("url") {
      return .invalidURL
    }
    if lowered.contains("rpc") {
      return .rpcError
    }
    return .networkError
  }

  private static func classify(urlErrorCode: URLError.Code) -> DiagnosticErrorCategory {
    switch urlErrorCode {
    case .timedOut:
      return .timeout
    case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
      return .networkUnreachable
    case .notConnectedToInternet, .dataNotAllowed:
      return .networkOffline
    case .networkConnectionLost:
      return .connectionLost
    case .secureConnectionFailed, .serverCertificateHasBadDate,
      .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid, .clientCertificateRejected,
      .clientCertificateRequired:
      return .tlsError
    default:
      return .networkError
    }
  }
}

/// Sanitized runtime environment metadata included in diagnostic summaries.
public struct DiagnosticsEnvironment: Equatable, Sendable {
  /// Host OS platform display name (for example, `"macOS"` or `"iOS"`).
  public let osName: String
  /// Host OS version string.
  public let macOSVersion: String
  /// Host CPU architecture identifier.
  public let cpuArchitecture: String
  /// Active app locale or language identifier.
  public let language: String

  /// Creates an explicit diagnostics environment snapshot.
  public init(
    macOSVersion: String,
    cpuArchitecture: String,
    language: String,
    osName: String = CorePlatformAdapter.operatingSystemName
  ) {
    self.osName = osName
    self.macOSVersion = macOSVersion
    self.cpuArchitecture = cpuArchitecture
    self.language = language
  }

  /// Captures the current host environment metadata.
  public static func current() -> DiagnosticsEnvironment {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    let macOSVersion: String
    if version.patchVersion > 0 {
      macOSVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    } else {
      macOSVersion = "\(version.majorVersion).\(version.minorVersion)"
    }

    let cpuArchitecture: String
    #if arch(arm64)
      cpuArchitecture = "arm64"
    #elseif arch(x86_64)
      cpuArchitecture = "x86_64"
    #else
      cpuArchitecture = "unknown"
    #endif

    return DiagnosticsEnvironment(
      macOSVersion: macOSVersion,
      cpuArchitecture: cpuArchitecture,
      language: L10n.currentLocale,
      osName: CorePlatformAdapter.operatingSystemName
    )
  }
}

/// Allowlist-only fleet summary counts for diagnostics without names, hosts, IPs, or URLs.
public struct DiagnosticsFleetSummary: Equatable, Sendable {
  /// Total number of configured server profiles.
  public let totalServerCount: Int
  /// Number of profiles actively monitored (selected profile or fleet-monitoring opt-in).
  public let monitoredServerCount: Int
  /// Number of Transmission profiles.
  public let transmissionCount: Int
  /// Number of qBittorrent profiles.
  public let qbittorrentCount: Int

  /// Creates an allowlist-only fleet summary with clamped non-negative counts.
  public init(
    totalServerCount: Int = 0,
    monitoredServerCount: Int = 0,
    transmissionCount: Int = 0,
    qbittorrentCount: Int = 0
  ) {
    let clampedTotal = max(0, totalServerCount)
    self.totalServerCount = clampedTotal
    self.monitoredServerCount = min(max(0, monitoredServerCount), clampedTotal)
    self.transmissionCount = max(0, transmissionCount)
    self.qbittorrentCount = max(0, qbittorrentCount)
  }

  /// Derives fleet counts and engine mix from configured server profiles without exposing metadata.
  public static func from(
    profiles: [ServerProfile],
    selectedProfileID: UUID
  ) -> DiagnosticsFleetSummary {
    let total = profiles.count
    let monitored = profiles.filter {
      $0.id == selectedProfileID || $0.fleetMonitoringEnabled
    }.count
    let transmissionCount = profiles.filter { $0.engine == .transmission }.count
    let qbittorrentCount = profiles.filter { $0.engine == .qbittorrent }.count
    return DiagnosticsFleetSummary(
      totalServerCount: total,
      monitoredServerCount: monitored,
      transmissionCount: transmissionCount,
      qbittorrentCount: qbittorrentCount
    )
  }

  /// Formatted allowlist-only summary line, or `nil` when no profiles are configured.
  public var formattedLine: String? {
    guard totalServerCount > 0 else { return nil }
    var engineParts: [String] = []
    if transmissionCount > 0 {
      engineParts.append("Transmission: \(transmissionCount)")
    }
    if qbittorrentCount > 0 {
      engineParts.append("qBittorrent: \(qbittorrentCount)")
    }
    let base = "Fleet: \(monitoredServerCount)/\(totalServerCount) monitored"
    guard !engineParts.isEmpty else { return base }
    return "\(base) (\(engineParts.joined(separator: ", ")))"
  }
}

/// Allowlist-only diagnostics input excluding hosts, IPs, credentials, paths, and torrents.
public struct DiagnosticsInput: Equatable, Sendable {
  /// Marketing application version string.
  public let appVersion: String
  /// Application build number string.
  public let appBuildNumber: String
  /// Runtime environment metadata.
  public let environment: DiagnosticsEnvironment
  /// Whether the active profile is local or remote.
  public let profileKind: DaemonProfileKind
  /// Backend daemon engine kind.
  public let engineKind: EngineKind
  /// Current daemon connection state.
  public let connectionKind: DiagnosticConnectionKind
  /// Sanitized daemon version string, if connected.
  public let daemonVersion: String?
  /// Negotiated Transmission RPC version, if known.
  public let rpcVersion: Int?
  /// Whether PT Safe Mode enforcement is enabled in settings.
  public let ptSafeModeEnabled: Bool
  /// Whether the connected daemon reports DHT, PEX, and LPD disabled.
  public let isDaemonPTSafe: Bool?
  /// Canonical appearance mode label supplied by the UI layer.
  public let appearanceLabel: String
  /// Canonical view mode label supplied by the UI layer.
  public let viewModeLabel: String
  /// Category of the last surfaced error.
  public let lastErrorCategory: DiagnosticErrorCategory
  /// Optional allowlist-only fleet summary counts.
  public let fleetSummary: DiagnosticsFleetSummary?

  /// Creates a sanitized diagnostics input payload.
  public init(
    appVersion: String,
    appBuildNumber: String,
    environment: DiagnosticsEnvironment,
    profileKind: DaemonProfileKind,
    engineKind: EngineKind = .transmission,
    connectionKind: DiagnosticConnectionKind,
    daemonVersion: String?,
    rpcVersion: Int?,
    ptSafeModeEnabled: Bool,
    isDaemonPTSafe: Bool?,
    appearanceLabel: String,
    viewModeLabel: String,
    lastErrorCategory: DiagnosticErrorCategory,
    fleetSummary: DiagnosticsFleetSummary? = nil
  ) {
    self.appVersion = appVersion
    self.appBuildNumber = appBuildNumber
    self.environment = environment
    self.profileKind = profileKind
    self.engineKind = engineKind
    self.connectionKind = connectionKind
    self.daemonVersion = daemonVersion
    self.rpcVersion = rpcVersion
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.isDaemonPTSafe = isDaemonPTSafe
    self.appearanceLabel = appearanceLabel
    self.viewModeLabel = viewModeLabel
    self.lastErrorCategory = lastErrorCategory
    self.fleetSummary = fleetSummary
  }
}

/// Redacted diagnostics summary ready to display or embed in a GitHub issue URL.
public struct SanitizedDiagnostics: Equatable, Sendable {
  /// Formatted app version and build string.
  public let appVersionSummary: String
  /// Formatted OS and CPU architecture string.
  public let macOSFieldValue: String
  /// Formatted Transmission version and profile kind string.
  public let transmissionFieldValue: String
  /// PT Safe Mode status option matching GitHub issue templates.
  public let ptSafeModeOption: PTSafeModeDiagnosticOption
  /// Optional note describing daemon discovery flag status.
  public let daemonSafetyNote: String?
  /// Normalized appearance label.
  public let appearanceLabel: String
  /// Normalized language code.
  public let languageCode: String
  /// Normalized torrent list view label.
  public let viewModeLabel: String
  /// Category of the last surfaced error.
  public let lastErrorCategory: DiagnosticErrorCategory
  /// Optional formatted fleet summary line.
  public let fleetSummaryLine: String?
  /// Multi-line plain-text summary of sanitized diagnostics.
  public let formattedSummary: String
  /// Prefill body for bug report templates.
  public let bugReportDescriptionPrefill: String
  /// Prefill body for feature request templates.
  public let featureRequestNotesPrefill: String

  /// Creates a sanitized diagnostics output record.
  public init(
    appVersionSummary: String,
    macOSFieldValue: String,
    transmissionFieldValue: String,
    ptSafeModeOption: PTSafeModeDiagnosticOption,
    daemonSafetyNote: String?,
    appearanceLabel: String,
    languageCode: String,
    viewModeLabel: String,
    lastErrorCategory: DiagnosticErrorCategory,
    fleetSummaryLine: String? = nil,
    formattedSummary: String,
    bugReportDescriptionPrefill: String,
    featureRequestNotesPrefill: String
  ) {
    self.appVersionSummary = appVersionSummary
    self.macOSFieldValue = macOSFieldValue
    self.transmissionFieldValue = transmissionFieldValue
    self.ptSafeModeOption = ptSafeModeOption
    self.daemonSafetyNote = daemonSafetyNote
    self.appearanceLabel = appearanceLabel
    self.languageCode = languageCode
    self.viewModeLabel = viewModeLabel
    self.lastErrorCategory = lastErrorCategory
    self.fleetSummaryLine = fleetSummaryLine
    self.formattedSummary = formattedSummary
    self.bugReportDescriptionPrefill = bugReportDescriptionPrefill
    self.featureRequestNotesPrefill = featureRequestNotesPrefill
  }
}

/// Redacts URLs, IP addresses, paths, tokens, and control characters from diagnostic text.
public enum DiagnosticsSanitizer: Sendable {
  private static let pathTokenPattern =
    #"(?:[^\s'"<>:;,()]|\([^()\r\n'"<>:;,]*\))+"#
  private static let nextPathBoundaryPattern =
    #"(?!(?:/|~/|[A-Za-z]:\\|\[REDACTED|(?:https?|wss?|udp|ftp|purept)://|magnet:\?))"#

  private static let compiledStructuralRules: [(regex: NSRegularExpression, replacement: String)] =
    [
      // URLs (http, https, ws, wss, udp, ftp, purept, magnet)
      (#"(?i)\b(?:https?|wss?|udp|ftp|purept)://[^\s'"<>]+"#, "[REDACTED_URL]"),
      (#"(?i)\bmagnet:\?[^\s'"<>]+"#, "[REDACTED_URL]"),
      // IPv4 addresses (4 octets, optional :port) without matching 3-part SemVer (e.g. 4.0.6)
      (
        #"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}"#
          + #"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?::\d{1,5})?(?![\d.])"#,
        "[REDACTED_IP]"
      ),
      // Bracketed IPv6 addresses with optional zone ID (e.g. [::1]:9091 or [fe80::1%en0]:9091)
      (
        #"\[[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f:.]*(?:%(?:25)?[A-Za-z0-9_.-]+)?\]"#
          + #"(?::\d{1,5})?"#,
        "[REDACTED_IP]"
      ),
      // Unbracketed IPv6 addresses (at least two colons) with optional zone ID
      (
        #"(?<![A-Za-z0-9_])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}"#
          + #"(?:%(?:25)?[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*)?(?![A-Za-z0-9_])"#,
        "[REDACTED_IP]"
      ),
      // Home-relative paths (~/...) including space-separated segments
      (
        #"~/"# + pathTokenPattern + #"(?: +"# + nextPathBoundaryPattern + pathTokenPattern + #")*"#,
        "[REDACTED_PATH]"
      ),
      // Unix / macOS root filesystem paths including space-separated segments
      (
        #"(?<![A-Za-z0-9_])/(?:Users|Volumes|home|private|var|tmp|mnt|media|"#
          + #"opt|srv|root|Library|Applications)(?:/"# + pathTokenPattern
          + #"(?: +"# + nextPathBoundaryPattern + pathTokenPattern + #")*)?"#,
        "[REDACTED_PATH]"
      ),
      // Windows paths (e.g. C:\Users\...) including space-separated segments
      (
        #"(?<![A-Za-z0-9_])[A-Za-z]:\\"# + pathTokenPattern
          + #"(?: +"# + nextPathBoundaryPattern + pathTokenPattern + #")*"#,
        "[REDACTED_PATH]"
      ),
    ].compactMap { pattern, replacement in
      guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
      return (regex: regex, replacement: replacement)
    }

  /// Redacts sensitive values and collapses the text into a single sanitized line.
  public static func sanitizeSingleLine(_ text: String) -> String {
    let redacted = applyRedactions(to: text)
    let stripped = redacted.unicodeScalars.map { scalar -> Character in
      if CharacterSet.controlCharacters.contains(scalar) {
        return " "
      }
      return Character(scalar)
    }
    return collapseHorizontalWhitespace(String(stripped))
  }

  /// Redacts sensitive values while preserving normalized line breaks.
  public static func sanitize(_ text: String) -> String {
    let normalizedNewlines =
      text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let redacted = applyRedactions(to: normalizedNewlines)
    let lines = redacted.split(separator: "\n", omittingEmptySubsequences: false).map { line in
      let cleaned = line.unicodeScalars.map { scalar -> Character in
        if CharacterSet.controlCharacters.contains(scalar) {
          return " "
        }
        return Character(scalar)
      }
      return collapseHorizontalWhitespace(String(cleaned))
    }
    return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func applyRedactions(to input: String) -> String {
    var result = input
    for rule in compiledStructuralRules {
      let range = NSRange(result.startIndex..<result.endIndex, in: result)
      result = rule.regex.stringByReplacingMatches(
        in: result,
        options: [],
        range: range,
        withTemplate: rule.replacement
      )
    }
    return SensitiveTextRedactor.redactSensitiveText(result)
  }

  private static func collapseHorizontalWhitespace(_ input: String) -> String {
    input
      .split(whereSeparator: { $0 == " " || $0 == "\t" })
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
  }
}

/// Builds sanitized diagnostic reports and prefilled GitHub issue URLs.
public enum DiagnosticsBuilder: Sendable {
  /// Default GitHub repository slug used when generating issue links.
  public static let defaultRepository = GitHubUpdateChecker.defaultRepository
  /// Maximum character count allowed in prefilled GitHub issue fields.
  public static let maxPrefillLength = 2000

  private static let rfc3986Unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  )

  /// Builds a sanitized diagnostics summary from the supplied allowlisted input.
  public static func build(from input: DiagnosticsInput) -> SanitizedDiagnostics {
    let cleanVersion = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.appVersion),
      fallback: "unknown"
    )
    let cleanBuild = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.appBuildNumber),
      fallback: "unknown"
    )
    let appVersionSummary = "\(cleanVersion) (build \(cleanBuild))"

    let cleanOSName = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.environment.osName),
      fallback: "macOS"
    )
    let cleanOS = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.environment.macOSVersion),
      fallback: "unknown"
    )
    let cleanArch = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.environment.cpuArchitecture),
      fallback: "unknown"
    )
    let macOSFieldValue = "\(cleanOSName) \(cleanOS) (\(cleanArch))"
    let platformSummaryLabel = cleanOSName == "macOS" ? "macOS" : "Platform"

    let transmissionFieldValue = buildTransmissionFieldValue(from: input)
    let ptSafeModeOption = resolvePTSafeModeOption(from: input)
    let daemonSafetyNote = resolveDaemonSafetyNote(from: input)

    let appearanceLabel = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.appearanceLabel),
      fallback: "unknown"
    )
    let languageCode = L10n.normalizeLocale(input.environment.language)
    let viewModeLabel = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.viewModeLabel),
      fallback: "unknown"
    )

    let fleetSummaryLine = input.fleetSummary?.formattedLine

    var summaryLines: [String] = [
      "PurePT: \(appVersionSummary)",
      "\(platformSummaryLabel): \(macOSFieldValue)",
      "Daemon: \(transmissionFieldValue)",
      "PT Safe Mode: \(ptSafeModeOption.rawValue)",
    ]
    if let fleetSummaryLine {
      summaryLines.append(fleetSummaryLine)
    }
    if let daemonSafetyNote {
      summaryLines.append("Daemon PT Safety: \(daemonSafetyNote)")
    }
    let uiLine =
      "UI Preferences: Appearance=\(appearanceLabel), "
      + "Language=\(languageCode), View=\(viewModeLabel)"
    summaryLines.append(uiLine)
    summaryLines.append("Last Error Category: \(input.lastErrorCategory.diagnosticLabel)")

    let formattedSummary = summaryLines.joined(separator: "\n")
    let bugReportDescriptionPrefill = truncate(
      """
      Describe what happened:


      ### Sanitized Diagnostics
      ```text
      \(formattedSummary)
      ```
      """,
      maxLength: maxPrefillLength
    )

    let featureRequestNotesPrefill = truncate(
      """
      ### Sanitized Environment
      ```text
      \(formattedSummary)
      ```
      """,
      maxLength: maxPrefillLength
    )

    return SanitizedDiagnostics(
      appVersionSummary: appVersionSummary,
      macOSFieldValue: macOSFieldValue,
      transmissionFieldValue: transmissionFieldValue,
      ptSafeModeOption: ptSafeModeOption,
      daemonSafetyNote: daemonSafetyNote,
      appearanceLabel: appearanceLabel,
      languageCode: languageCode,
      viewModeLabel: viewModeLabel,
      lastErrorCategory: input.lastErrorCategory,
      fleetSummaryLine: fleetSummaryLine,
      formattedSummary: formattedSummary,
      bugReportDescriptionPrefill: bugReportDescriptionPrefill,
      featureRequestNotesPrefill: featureRequestNotesPrefill
    )
  }

  /// Generates a sanitized GitHub new-issue URL for the requested feedback kind.
  public static func issueURL(
    for kind: FeedbackReportKind,
    diagnostics: SanitizedDiagnostics,
    repository: String = defaultRepository,
    includeDiagnosticsInFeatureRequest: Bool = false
  ) -> URL? {
    guard let validatedRepo = GitHubUpdateChecker.normalizedRepository(repository) else {
      return nil
    }

    var components = URLComponents()
    components.scheme = "https"
    components.host = "github.com"
    components.path = "/\(validatedRepo)/issues/new"

    var rawItems: [(name: String, value: String)] = [
      ("template", kind.templateFilename)
    ]

    switch kind {
    case .bugReport:
      rawItems.append(("macos-version", diagnostics.macOSFieldValue))
      rawItems.append(("transmission-version", diagnostics.transmissionFieldValue))
      rawItems.append(("pt-safe-mode", diagnostics.ptSafeModeOption.rawValue))
      rawItems.append(("description", diagnostics.bugReportDescriptionPrefill))
    case .featureRequest:
      if includeDiagnosticsInFeatureRequest {
        rawItems.append(("alternatives", diagnostics.featureRequestNotesPrefill))
      }
    }

    components.percentEncodedQueryItems = rawItems.map { item in
      URLQueryItem(
        name: percentEncodeRFC3986(item.name),
        value: percentEncodeRFC3986(item.value)
      )
    }

    guard let url = components.url, isAllowedIssueURL(url) else {
      return nil
    }
    return url
  }

  /// Validates that an issue URL strictly targets HTTPS `github.com` without credentials.
  public static func isAllowedIssueURL(_ url: URL) -> Bool {
    guard
      url.scheme?.lowercased() == "https",
      url.host?.lowercased() == "github.com",
      url.user == nil,
      url.password == nil,
      url.port == nil || url.port == 443
    else {
      return false
    }
    return true
  }

  /// Percent-encodes a string using the RFC 3986 unreserved character set.
  public static func percentEncodeRFC3986(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? ""
  }

  private static func buildTransmissionFieldValue(from input: DiagnosticsInput) -> String {
    let profileLabel = input.profileKind.label
    switch input.connectionKind {
    case .connected:
      let sanitizedVersion = DiagnosticsSanitizer.sanitizeSingleLine(input.daemonVersion ?? "")
      let versionText = sanitizedVersion.isEmpty ? "unknown" : sanitizedVersion
      switch input.engineKind {
      case .transmission:
        if let rpcVersion = input.rpcVersion, rpcVersion > 0 {
          return "transmission-daemon \(versionText) (RPC v\(rpcVersion), \(profileLabel))"
        }
        return "transmission-daemon \(versionText) (\(profileLabel))"
      case .qbittorrent:
        return "qBittorrent \(versionText) (\(profileLabel))"
      }
    case .connecting:
      return "Connecting (\(input.engineKind.displayName), \(profileLabel) profile)"
    case .disconnected:
      return "Disconnected (\(input.engineKind.displayName), \(profileLabel) profile)"
    }
  }

  private static func resolvePTSafeModeOption(
    from input: DiagnosticsInput
  ) -> PTSafeModeDiagnosticOption {
    guard input.ptSafeModeEnabled else {
      return .disabledInSettings
    }
    guard input.connectionKind == .connected, let isDaemonPTSafe = input.isDaemonPTSafe else {
      return .disconnectedOrUnknown
    }
    return isDaemonPTSafe ? .enabledSafe : .warningShown
  }

  private static func resolveDaemonSafetyNote(from input: DiagnosticsInput) -> String? {
    guard !input.ptSafeModeEnabled,
      input.connectionKind == .connected,
      let isDaemonPTSafe = input.isDaemonPTSafe
    else {
      return nil
    }
    return isDaemonPTSafe ? "PT Safe (DHT/PEX/LPD disabled)" : "DHT/PEX/LPD enabled"
  }

  private static func nonEmptyOrFallback(_ value: String, fallback: String) -> String {
    value.isEmpty ? fallback : value
  }

  private static func truncate(_ value: String, maxLength: Int) -> String {
    guard value.count > maxLength else { return value }
    let endIndex = value.index(value.startIndex, offsetBy: maxLength)
    return String(value[..<endIndex])
  }
}
