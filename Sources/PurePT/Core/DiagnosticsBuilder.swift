import Foundation

enum FeedbackReportKind: String, CaseIterable, Identifiable, Sendable {
  case bugReport
  case featureRequest

  var id: String { rawValue }

  var title: String {
    switch self {
    case .bugReport:
      return L10n.string("Bug Report")
    case .featureRequest:
      return L10n.string("Feature Request")
    }
  }

  var symbolName: String {
    switch self {
    case .bugReport:
      return "ladybug.fill"
    case .featureRequest:
      return "lightbulb.fill"
    }
  }

  var templateFilename: String {
    switch self {
    case .bugReport:
      return "bug_report.yml"
    case .featureRequest:
      return "feature_request.yml"
    }
  }
}

enum DaemonProfileKind: String, Equatable, Sendable {
  case local
  case remote

  var label: String {
    switch self {
    case .local:
      return "Local"
    case .remote:
      return "Remote"
    }
  }
}

enum DiagnosticConnectionKind: String, Equatable, Sendable {
  case connected
  case connecting
  case disconnected
}

/// Exact option strings defined in `.github/ISSUE_TEMPLATE/bug_report.yml`.
enum PTSafeModeDiagnosticOption: String, CaseIterable, Equatable, Sendable {
  case enabledSafe = "Enabled (PT Safe green shield)"
  case warningShown = "Warning shown (DHT/PEX/LPD enabled)"
  case disabledInSettings = "Disabled in Settings"
  case disconnectedOrUnknown = "Disconnected / Unknown"
}

enum DiagnosticErrorCategory: Equatable, Sendable {
  case none
  case invalidURL
  case invalidArgument
  case unauthorized
  case forbidden
  case missingSessionID
  case httpStatusError(Int)
  case rpcError
  case encodingError
  case decodingError
  case timeout
  case networkUnreachable
  case networkOffline
  case connectionLost
  case tlsError
  case networkError
  case profileChanged
  case unknown

  var diagnosticLabel: String {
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
      return "Transmission RPC Error"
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

  static func classify(_ error: Error) -> DiagnosticErrorCategory {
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

  static func classify(errorMessage: String?) -> DiagnosticErrorCategory {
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

struct DiagnosticsEnvironment: Equatable, Sendable {
  let macOSVersion: String
  let cpuArchitecture: String
  let language: String

  static func current() -> DiagnosticsEnvironment {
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
      language: L10n.currentLocale
    )
  }
}

/// Allowlist-only diagnostics input excluding hosts, IPs, credentials, paths, and torrents.
struct DiagnosticsInput: Equatable, Sendable {
  let appVersion: String
  let appBuildNumber: String
  let environment: DiagnosticsEnvironment
  let profileKind: DaemonProfileKind
  let connectionKind: DiagnosticConnectionKind
  let daemonVersion: String?
  let rpcVersion: Int?
  let ptSafeModeEnabled: Bool
  let isDaemonPTSafe: Bool?
  let appearanceMode: AppAppearanceMode
  let torrentViewMode: TorrentViewMode
  let cardDensity: CardDensity
  let lastErrorCategory: DiagnosticErrorCategory
}

struct SanitizedDiagnostics: Equatable, Sendable {
  let appVersionSummary: String
  let macOSFieldValue: String
  let transmissionFieldValue: String
  let ptSafeModeOption: PTSafeModeDiagnosticOption
  let daemonSafetyNote: String?
  let appearanceLabel: String
  let languageCode: String
  let viewModeLabel: String
  let lastErrorCategory: DiagnosticErrorCategory
  let formattedSummary: String
  let bugReportDescriptionPrefill: String
  let featureRequestNotesPrefill: String
}

enum DiagnosticsSanitizer: Sendable {
  private static let pathTokenPattern =
    #"(?:[^\s'"<>:;,()]|\([^()\r\n'"<>:;,]*\))+"#
  private static let nextPathBoundaryPattern =
    #"(?!(?:/|~/|[A-Za-z]:\\|\[REDACTED|(?:https?|wss?|udp|ftp)://|magnet:\?))"#

  private static let compiledRedactionRules: [(regex: NSRegularExpression, replacement: String)] =
    [
      // URLs (http, https, ws, wss, udp, ftp, magnet)
      (#"(?i)\b(?:https?|wss?|udp|ftp)://[^\s'"<>]+"#, "[REDACTED_URL]"),
      (#"(?i)\bmagnet:\?[^\s'"<>]+"#, "[REDACTED_URL]"),
      // Authorization headers and bearer/basic tokens
      (#"(?i)\bauthorization\s*:\s*(?:(?:bearer|basic|token)\s+)?[^\s,;\"']+"#, "[REDACTED]"),
      (#"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#, "[REDACTED]"),
      // Credential / token key-value pairs (including prefixed keys and delimited short keys)
      (
        #"(?i)\b(?:[A-Za-z0-9_-]*(?:passkey|authkey|auth|token|torrent_pass|password|"#
          + #"passwd|secret|api_key|apikey)|(?:[A-Za-z0-9_-]+[_-])?"#
          + #"(?:pid|pk|pwd|sig|sign|key))\s*[:=]\s*[^\s&;,"']+"#,
        "[REDACTED]"
      ),
      // IPv4 addresses (4 octets, optional :port) without matching 3-part SemVer (e.g. 4.0.6)
      (
        #"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}"#
          + #"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?::\d{1,5})?(?![\d.])"#,
        "[REDACTED_IP]"
      ),
      // Bracketed IPv6 addresses with optional zone ID (e.g. [::1]:9091 or [fe80::1%en0]:9091)
      (
        #"\[[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*(?:%(?:25)?[A-Za-z0-9_.-]+)?\]"#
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

  static func sanitizeSingleLine(_ text: String) -> String {
    let redacted = applyRedactions(to: text)
    let stripped = redacted.unicodeScalars.map { scalar -> Character in
      if CharacterSet.controlCharacters.contains(scalar) {
        return " "
      }
      return Character(scalar)
    }
    return collapseHorizontalWhitespace(String(stripped))
  }

  static func sanitize(_ text: String) -> String {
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
    for rule in compiledRedactionRules {
      let range = NSRange(result.startIndex..<result.endIndex, in: result)
      result = rule.regex.stringByReplacingMatches(
        in: result,
        options: [],
        range: range,
        withTemplate: rule.replacement
      )
    }
    return result
  }

  private static func collapseHorizontalWhitespace(_ input: String) -> String {
    input
      .split(whereSeparator: { $0 == " " || $0 == "\t" })
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
  }
}

enum DiagnosticsBuilder: Sendable {
  static let defaultRepository = GitHubUpdateChecker.defaultRepository
  static let maxPrefillLength = 2000

  private static let rfc3986Unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  )

  static func build(from input: DiagnosticsInput) -> SanitizedDiagnostics {
    let cleanVersion = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.appVersion),
      fallback: "unknown"
    )
    let cleanBuild = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.appBuildNumber),
      fallback: "unknown"
    )
    let appVersionSummary = "\(cleanVersion) (build \(cleanBuild))"

    let cleanOS = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.environment.macOSVersion),
      fallback: "unknown"
    )
    let cleanArch = nonEmptyOrFallback(
      DiagnosticsSanitizer.sanitizeSingleLine(input.environment.cpuArchitecture),
      fallback: "unknown"
    )
    let macOSFieldValue = "macOS \(cleanOS) (\(cleanArch))"

    let transmissionFieldValue = buildTransmissionFieldValue(from: input)
    let ptSafeModeOption = resolvePTSafeModeOption(from: input)
    let daemonSafetyNote = resolveDaemonSafetyNote(from: input)

    let appearanceLabel = canonicalAppearanceLabel(input.appearanceMode)
    let languageCode = L10n.normalizeLocale(input.environment.language)
    let viewModeLabel = canonicalViewModeLabel(input.torrentViewMode, density: input.cardDensity)

    var summaryLines: [String] = [
      "PurePT: \(appVersionSummary)",
      "macOS: \(macOSFieldValue)",
      "Transmission: \(transmissionFieldValue)",
      "PT Safe Mode: \(ptSafeModeOption.rawValue)",
    ]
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
      formattedSummary: formattedSummary,
      bugReportDescriptionPrefill: bugReportDescriptionPrefill,
      featureRequestNotesPrefill: featureRequestNotesPrefill
    )
  }

  static func issueURL(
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

  static func isAllowedIssueURL(_ url: URL) -> Bool {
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

  static func percentEncodeRFC3986(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? ""
  }

  private static func buildTransmissionFieldValue(from input: DiagnosticsInput) -> String {
    let profileLabel = input.profileKind.label
    switch input.connectionKind {
    case .connected:
      let sanitizedVersion = DiagnosticsSanitizer.sanitizeSingleLine(input.daemonVersion ?? "")
      let versionText = sanitizedVersion.isEmpty ? "unknown" : sanitizedVersion
      if let rpcVersion = input.rpcVersion, rpcVersion > 0 {
        return "transmission-daemon \(versionText) (RPC v\(rpcVersion), \(profileLabel))"
      }
      return "transmission-daemon \(versionText) (\(profileLabel))"
    case .connecting:
      return "Connecting (\(profileLabel) profile)"
    case .disconnected:
      return "Disconnected (\(profileLabel) profile)"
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

  private static func canonicalAppearanceLabel(_ mode: AppAppearanceMode) -> String {
    switch mode {
    case .system:
      return "Follow System"
    case .light:
      return "Light"
    case .dark:
      return "Dark"
    }
  }

  private static func canonicalViewModeLabel(
    _ mode: TorrentViewMode,
    density: CardDensity
  ) -> String {
    switch mode {
    case .cards:
      switch density {
      case .comfortable:
        return "Cards (Comfortable)"
      case .compact:
        return "Cards (Compact)"
      }
    case .compactTable:
      return "Compact Table"
    }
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
