import Foundation

/// Prefill parameters extracted from a `purept://add` deep link.
public struct AddTorrentURLPrefill: Equatable, Sendable {
  /// Magnet or HTTP(S) `.torrent` URL to prefill, if provided.
  public let sourceURL: String?
  /// Validated POSIX download directory path, if provided.
  public let downloadDir: String?
  /// Normalized labels extracted from the URL.
  public let labels: [String]
  /// Optional initial paused state override.
  public let startPaused: Bool?
  /// Optional explicit server profile name or UUID override.
  public let server: String?
  /// Optional explicit category requested by the handoff caller.
  public let category: String?

  /// Creates an `AddTorrentURLPrefill`.
  public init(
    sourceURL: String?,
    downloadDir: String?,
    labels: [String],
    startPaused: Bool?,
    server: String? = nil,
    category: String? = nil
  ) {
    self.sourceURL = sourceURL
    self.downloadDir = downloadDir
    self.labels = labels
    self.startPaused = startPaused
    self.server = server
    self.category = category
  }
}

/// Parsed deep-link actions supported by the PurePT URL scheme.
public enum PurePTURLAction: Equatable, Sendable {
  /// Focus or open the main window.
  case openMainWindow
  /// Focus the main window and filter to errored torrents.
  case openErrors
  /// Focus the main window to show live transfer status.
  case openStatus
  /// Open the Add Torrent sheet prefilled with parameters.
  case openAddTorrent(AddTorrentURLPrefill)
  /// Open the Create Torrent sheet.
  case openCreateTorrent
}

/// Validation errors raised when parsing malformed or unsafe PurePT URLs.
public enum PurePTURLRouteError: LocalizedError, Equatable, Sendable {
  /// URL did not use the PurePT custom scheme.
  case unsupportedScheme
  /// URL specified an unrecognized action host/path.
  case unsupportedAction(String)
  /// Target torrent URL was malformed or used a disallowed scheme.
  case invalidTargetURL
  /// Download directory path contained control characters or failed POSIX normalization.
  case invalidDownloadDirectory
  /// Server override contained control characters.
  case invalidServer
  /// Category override contained control characters.
  case invalidCategory
  /// Target URL exceeded `PurePTURLRouter.maxTargetURLLength`.
  case urlTooLong

  /// Localized, redacted error description.
  public var errorDescription: String? {
    switch self {
    case .unsupportedScheme:
      return L10n.string("Unsupported URL scheme.")
    case .unsupportedAction(let action):
      return L10n.format(
        "Unsupported PurePT URL action '%@'.",
        SensitiveTextRedactor.redactSensitiveText(action)
      )
    case .invalidTargetURL:
      return L10n.string(
        "The PurePT URL contains an invalid or unsupported torrent target URL."
      )
    case .invalidDownloadDirectory:
      return L10n.string("The PurePT URL contains an invalid download directory path.")
    case .invalidServer:
      return L10n.string("The PurePT URL contains an invalid server override.")
    case .invalidCategory:
      return L10n.string("The PurePT URL contains an invalid category.")
    case .urlTooLong:
      return L10n.string("The PurePT URL target exceeds the maximum allowed length.")
    }
  }
}

/// Parses and validates PurePT custom scheme URLs.
public enum PurePTURLRouter: Sendable {
  /// Custom URL scheme handled by PurePT.
  public static let scheme = "purept"
  /// Maximum permitted length for a `url`/`uri`/`magnet` query target (`16,384`).
  public static let maxTargetURLLength = 16_384

  /// Parses `url` into a validated `PurePTURLAction` or returns a `PurePTURLRouteError`.
  public static func parse(_ url: URL) -> Result<PurePTURLAction, PurePTURLRouteError> {
    guard let urlScheme = url.scheme?.lowercased(), urlScheme == scheme else {
      return .failure(.unsupportedScheme)
    }

    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return .failure(.unsupportedAction(""))
    }

    let rawAction: String
    if let host = components.host?.lowercased(), !host.isEmpty {
      rawAction = host
    } else {
      let trimmedPath = components.path
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        .lowercased()
      let firstSegment = trimmedPath.split(separator: "/").first.map(String.init) ?? ""
      rawAction = firstSegment
    }

    switch rawAction {
    case "", "open":
      return .success(.openMainWindow)

    case "errors":
      return .success(.openErrors)

    case "status":
      return .success(.openStatus)

    case "create", "create-torrent":
      return .success(.openCreateTorrent)

    case "add":
      return parseAddAction(queryItems: components.queryItems ?? [])

    default:
      return .failure(.unsupportedAction(rawAction))
    }
  }

  private static func parseAddAction(
    queryItems: [URLQueryItem]
  ) -> Result<PurePTURLAction, PurePTURLRouteError> {
    var rawTarget: String?
    var rawDir: String?
    var rawLabelInputs: [String] = []
    var startPaused: Bool?
    var rawServer: String?
    var rawCategory: String?
    var hasInvalidServer = false
    var hasInvalidCategory = false

    for item in queryItems {
      let name = item.name.lowercased()
      guard let value = item.value else { continue }
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)

      switch name {
      case "url", "uri", "magnet":
        if rawTarget == nil, !trimmed.isEmpty {
          rawTarget = trimmed
        }

      case "dir", "download-dir", "downloaddir":
        if rawDir == nil, !trimmed.isEmpty {
          rawDir = trimmed
        }

      case "labels", "label":
        if !trimmed.isEmpty {
          rawLabelInputs.append(trimmed)
        }

      case "paused":
        if let parsed = parseBool(trimmed) {
          startPaused = parsed
        }

      case "server":
        if containsControlCharacters(value) {
          hasInvalidServer = true
        } else if rawServer == nil, !trimmed.isEmpty {
          rawServer = trimmed
        }

      case "category":
        if containsControlCharacters(value) {
          hasInvalidCategory = true
        } else if rawCategory == nil, !trimmed.isEmpty {
          rawCategory = trimmed
        }

      default:
        // Ignore unrecognized parameters for forward compatibility.
        break
      }
    }

    let validatedTarget: String?
    if let rawTarget {
      switch validateTargetURL(rawTarget) {
      case .success(let valid):
        validatedTarget = valid
      case .failure(let error):
        return .failure(error)
      }
    } else {
      validatedTarget = nil
    }

    let validatedDir: String?
    if let rawDir {
      guard !containsControlCharacters(rawDir),
        let normalized = LocalFilePathResolver.normalizePOSIXPath(rawDir, expandTilde: false)
      else {
        return .failure(.invalidDownloadDirectory)
      }
      validatedDir = normalized
    } else {
      validatedDir = nil
    }

    if hasInvalidServer {
      return .failure(.invalidServer)
    }

    if hasInvalidCategory {
      return .failure(.invalidCategory)
    }

    let parsedLabels = TorrentLabelUtility.parseInput(rawLabelInputs.joined(separator: ","))

    return .success(
      .openAddTorrent(
        AddTorrentURLPrefill(
          sourceURL: validatedTarget,
          downloadDir: validatedDir,
          labels: parsedLabels,
          startPaused: startPaused,
          server: rawServer,
          category: rawCategory
        )
      )
    )
  }

  private static func validateTargetURL(_ raw: String) -> Result<String, PurePTURLRouteError> {
    guard raw.count <= maxTargetURLLength else {
      return .failure(.urlTooLong)
    }
    guard !containsControlCharacters(raw) else {
      return .failure(.invalidTargetURL)
    }

    let lower = raw.lowercased()
    if lower.hasPrefix("magnet:?") {
      return .success(raw)
    }

    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      guard let components = URLComponents(string: raw),
        let scheme = components.scheme?.lowercased(),
        scheme == "http" || scheme == "https",
        let host = components.host,
        !host.isEmpty
      else {
        return .failure(.invalidTargetURL)
      }
      return .success(raw)
    }

    return .failure(.invalidTargetURL)
  }

  private static func containsControlCharacters(_ value: String) -> Bool {
    value.unicodeScalars.contains { scalar in
      scalar.value == 0 || CharacterSet.controlCharacters.contains(scalar)
    }
  }

  private static func parseBool(_ raw: String) -> Bool? {
    switch raw.lowercased() {
    case "1", "true", "yes":
      return true
    case "0", "false", "no":
      return false
    default:
      return nil
    }
  }
}
