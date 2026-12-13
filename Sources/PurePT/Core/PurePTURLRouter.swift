import Foundation

struct AddTorrentURLPrefill: Equatable, Sendable {
  let sourceURL: String?
  let downloadDir: String?
  let labels: [String]
  let startPaused: Bool?
}

enum PurePTURLAction: Equatable, Sendable {
  case openMainWindow
  case openAddTorrent(AddTorrentURLPrefill)
  case openCreateTorrent
}

enum PurePTURLRouteError: LocalizedError, Equatable, Sendable {
  case unsupportedScheme
  case unsupportedAction(String)
  case invalidTargetURL
  case invalidDownloadDirectory
  case urlTooLong

  var errorDescription: String? {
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
    case .urlTooLong:
      return L10n.string("The PurePT URL target exceeds the maximum allowed length.")
    }
  }
}

enum PurePTURLRouter: Sendable {
  static let scheme = "purept"
  static let maxTargetURLLength = 16_384

  static func parse(_ url: URL) -> Result<PurePTURLAction, PurePTURLRouteError> {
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

    let parsedLabels = TorrentLabelUtility.parseInput(rawLabelInputs.joined(separator: ","))

    return .success(
      .openAddTorrent(
        AddTorrentURLPrefill(
          sourceURL: validatedTarget,
          downloadDir: validatedDir,
          labels: parsedLabels,
          startPaused: startPaused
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
