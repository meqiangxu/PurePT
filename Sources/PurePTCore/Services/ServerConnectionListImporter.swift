import CoreFoundation
import Foundation

/// Field-level, redacted validation error produced while previewing a connection list.
public struct ServerConnectionFieldError: Equatable, Identifiable, Sendable {
  /// Stable identifier for SwiftUI rendering.
  public let id: String
  /// Dot and index path of the offending JSON field.
  public let field: String
  /// Redacted, localized explanation safe to display without echoing secrets.
  public let message: String

  /// Creates a field-level, redacted validation error.
  public init(field: String, message: String) {
    let safeField = String(SensitiveTextRedactor.redactSensitiveText(field).prefix(80))
    let safeMessage = SensitiveTextRedactor.redactSensitiveText(message)
    self.field = safeField
    self.message = safeMessage
    self.id = "\(safeField):\(safeMessage)"
  }
}

/// Normalized, secret-free server connection parsed from a local JSON profile list.
public struct ServerConnectionCandidate: Equatable, Sendable {
  /// Target daemon engine kind.
  public let engine: EngineKind
  /// User-facing display name for the server connection.
  public let name: String
  /// Normalized host string (IPv6 literals bracketed).
  public let host: String
  /// Validated TCP port in `1...65535`.
  public let port: Int
  /// Normalized RPC or WebUI API path including any nested reverse-proxy prefix.
  public let rpcPath: String
  /// Whether `rpcPath` contains percent-encoded sequences that must be preserved verbatim.
  public let rpcPathIsPercentEncoded: Bool
  /// Whether HTTPS transport with strict certificate validation is enabled.
  public let useHTTPS: Bool
  /// Optional normalized download directory presets.
  public let downloadDirPresets: [String]
  /// Canonical comparison key reusing `ServerEndpointNormalizer` with IPv6 compression.
  public let canonicalComparisonKey: String
  /// Canonical comparison origin (`scheme://canonical-host:port`).
  public let canonicalOrigin: String
  /// Canonical comparison host (lowercased, trailing DNS dot removed, IPv6 compressed).
  public let canonicalHost: String
  /// Strictly redacted endpoint URL string safe for display.
  public let redactedEndpoint: String

  /// Creates a validated connection candidate.
  public init(
    engine: EngineKind,
    name: String,
    host: String,
    port: Int,
    rpcPath: String,
    rpcPathIsPercentEncoded: Bool = false,
    useHTTPS: Bool,
    downloadDirPresets: [String] = [],
    canonicalComparisonKey: String,
    canonicalOrigin: String,
    canonicalHost: String,
    redactedEndpoint: String
  ) {
    self.engine = engine
    self.name = name
    self.host = host
    self.port = port
    self.rpcPath = rpcPath
    self.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    self.useHTTPS = useHTTPS
    self.downloadDirPresets = downloadDirPresets
    self.canonicalComparisonKey = canonicalComparisonKey
    self.canonicalOrigin = canonicalOrigin
    self.canonicalHost = canonicalHost
    self.redactedEndpoint = redactedEndpoint
  }

  /// Creates a candidate directly from a validated `ServerProfile`.
  public static func fromProfile(
    _ profile: ServerProfile,
    downloadDirPresets: [String] = []
  ) -> ServerConnectionCandidate {
    let endpoint = profile.primaryEndpoint
    let comparisonKey = ServerConnectionListImporter.endpointComparisonKey(
      engine: profile.engine,
      endpoint: endpoint
    )
    let canonicalHost =
      ServerEndpointNormalizer.canonicalComparisonHost(endpoint.host) ?? endpoint.host.lowercased()
    let canonicalOrigin =
      "\(endpoint.useHTTPS ? "https" : "http")://\(canonicalHost):\(endpoint.port)"
    return ServerConnectionCandidate(
      engine: profile.engine,
      name: profile.name,
      host: profile.host,
      port: profile.port,
      rpcPath: profile.rpcPath,
      rpcPathIsPercentEncoded: profile.rpcPathIsPercentEncoded,
      useHTTPS: profile.useHTTPS,
      downloadDirPresets: downloadDirPresets,
      canonicalComparisonKey: comparisonKey,
      canonicalOrigin: canonicalOrigin,
      canonicalHost: canonicalHost,
      redactedEndpoint: profile.redactedRPCEndpoint
    )
  }

  /// Creates a validated `ServerEndpoint` candidate that always starts unapproved.
  public func makeUnapprovedEndpoint(id: UUID = UUID()) -> ServerEndpoint {
    ServerEndpoint(
      id: id,
      label: name,
      host: host,
      port: port,
      rpcPath: rpcPath,
      rpcPathIsPercentEncoded: rpcPathIsPercentEncoded,
      useHTTPS: useHTTPS,
      isApproved: false,
      isEnabled: true,
      allowStoredCredentials: false
    )
  }

  /// Creates a new `ServerProfile` with monitoring disabled and no copied credentials.
  public func makeNewProfile(
    id: UUID = UUID(),
    username: String = "",
    password: String = ""
  ) -> ServerProfile {
    var profile = ServerProfile(
      id: id,
      name: name,
      host: host,
      port: port,
      rpcPath: rpcPath,
      useHTTPS: useHTTPS,
      username: username.trimmingCharacters(in: .whitespacesAndNewlines),
      password: password,
      downloadDirPresets: downloadDirPresets,
      remotePathMappings: [],
      fleetMonitoringEnabled: false,
      engine: engine,
      alternativeEndpoints: [],
      activeEndpointID: nil
    )
    profile.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    return profile
  }
}

/// Candidate existing profile matched as a possible alias using endpoint signals only.
public struct ServerConnectionAliasMatch: Equatable, Identifiable, Sendable {
  /// Matching existing profile UUID.
  public let profileID: UUID
  /// Display name of the matching existing profile.
  public let profileName: String
  /// Redacted explanation of the endpoint overlap (never inferred from profile name).
  public let reason: String
  /// Whether the candidate shares the exact same scheme, canonical host, and port.
  public let isSameOrigin: Bool
  /// Whether attaching this candidate to an HTTPS profile would target plaintext HTTP.
  public let isHTTPSDowngrade: Bool

  /// Stable identifier matching the existing profile UUID.
  public var id: UUID { profileID }

  /// Creates a possible-alias match descriptor.
  public init(
    profileID: UUID,
    profileName: String,
    reason: String,
    isSameOrigin: Bool,
    isHTTPSDowngrade: Bool
  ) {
    self.profileID = profileID
    self.profileName = profileName
    self.reason = SensitiveTextRedactor.redactSensitiveText(reason)
    self.isSameOrigin = isSameOrigin
    self.isHTTPSDowngrade = isHTTPSDowngrade
  }
}

/// Classification assigned to each proposed connection during offline preview.
public enum ServerConnectionClassification: Equatable, Sendable {
  /// Valid connection not matching any existing profile endpoint or earlier file row.
  case new
  /// Valid connection matching an existing profile endpoint or an earlier row in this list.
  case alreadyPresent(
    existingProfileID: UUID?,
    existingProfileName: String?,
    duplicateOfRowIndex: Int?,
    isAlternativeEndpoint: Bool
  )
  /// Valid connection sharing host or origin with an existing same-engine profile.
  case possibleAlias(matches: [ServerConnectionAliasMatch])
  /// Record rejected due to schema, secret/session, engine, or URL validation errors.
  case invalid
}

/// Default or user-chosen import action for one previewed connection row.
public enum ServerConnectionRowAction: Equatable, Hashable, Sendable {
  /// Do not import or modify anything for this row.
  case skip
  /// Save as an independent new `ServerProfile` (never migrates daemon data).
  case addAsNewProfile
  /// Append as an unapproved `ServerEndpoint` alias on the specified existing profile.
  case addAsAlias(targetProfileID: UUID)
}

/// Credential input decision made by the user inside PurePT for a new profile row.
public enum ServerConnectionCredentialDecision: Equatable, Sendable {
  /// Connect without authentication credentials.
  case none
  /// User entered credentials inside PurePT to be stored in Keychain.
  case entered(username: String, password: String)
  /// User cancelled credential entry; row must not be saved.
  case cancelled
}

/// Complete confirmed decision supplied for one row during import commit.
public struct ServerConnectionRowDecision: Equatable, Sendable {
  /// Chosen action for the row.
  public let action: ServerConnectionRowAction
  /// Credential decision applied when `action` is `.addAsNewProfile`.
  public let credentialDecision: ServerConnectionCredentialDecision

  /// Creates a confirmed row decision.
  public init(
    action: ServerConnectionRowAction,
    credentialDecision: ServerConnectionCredentialDecision = .none
  ) {
    self.action = action
    self.credentialDecision = credentialDecision
  }
}

/// Single row produced by an offline connection list preview.
public struct ServerConnectionPreviewRow: Equatable, Identifiable, Sendable {
  /// Zero-based index inside the input `connections` array.
  public let rowIndex: Int
  /// Redacted display name extracted for preview (falls back to row number when invalid).
  public let displayName: String
  /// Raw redacted engine string if supplied.
  public let rawEngine: String?
  /// Parsed candidate when the row is valid.
  public let candidate: ServerConnectionCandidate?
  /// Offline classification against existing profiles and earlier valid rows.
  public let classification: ServerConnectionClassification
  /// Field-level redacted errors (non-empty when `classification == .invalid`).
  public let errors: [ServerConnectionFieldError]
  /// Recommended initial action (`new` defaults to `.addAsNewProfile`; others to `.skip`).
  public var defaultAction: ServerConnectionRowAction {
    switch classification {
    case .new:
      return .addAsNewProfile
    case .alreadyPresent, .possibleAlias, .invalid:
      return .skip
    }
  }

  /// Stable row identifier matching `rowIndex`.
  public var id: Int { rowIndex }
}

/// Result of offline parsing, validation, and classification of a local JSON connection list.
public struct ServerConnectionImportPreview: Equatable, Sendable {
  /// Schema version parsed from the JSON document (when valid).
  public let schemaVersion: Int?
  /// Document-level field errors preventing record import.
  public let globalErrors: [ServerConnectionFieldError]
  /// Preview rows in original document order.
  public let rows: [ServerConnectionPreviewRow]

  /// Number of rows classified as new.
  public var newCount: Int {
    rows.filter { $0.classification == .new }.count
  }

  /// Number of rows classified as already present or duplicate.
  public var alreadyPresentCount: Int {
    rows.filter {
      if case .alreadyPresent = $0.classification { return true }
      return false
    }.count
  }

  /// Number of rows classified as possible aliases.
  public var possibleAliasCount: Int {
    rows.filter {
      if case .possibleAlias = $0.classification { return true }
      return false
    }.count
  }

  /// Number of invalid rows rejected during validation.
  public var invalidCount: Int {
    rows.filter { $0.classification == .invalid }.count
  }

  /// Returns `true` when there are no document-level errors blocking import of valid rows.
  public var canImportValidRows: Bool {
    globalErrors.isEmpty
      && rows.contains {
        if case .invalid = $0.classification { return false }
        if case .alreadyPresent = $0.classification { return false }
        return true
      }
  }
}

/// Per-row outcome emitted after committing confirmed connection list imports.
public enum ServerConnectionImportOutcome: Equatable, Sendable {
  /// Saved a new independent server profile (Keychain updated if password was supplied).
  case savedNewProfile(profileID: UUID)
  /// Saved an unapproved alternative endpoint alias on an existing profile.
  case savedAlias(targetProfileID: UUID, endpointID: UUID)
  /// Row was not selected for import.
  case skipped
  /// Row matched an existing endpoint or earlier imported row and was not duplicated.
  case skippedAlreadyPresent
  /// Row was skipped because credential entry was cancelled by the user.
  case skippedCredentialsCancelled
  /// Row was invalid and rejected during validation.
  case skippedInvalid
  /// Saving the profile or its Keychain credential failed.
  case failed(reason: String)
}

/// Result reported for a single row after import commit.
public struct ServerConnectionImportRowResult: Equatable, Identifiable, Sendable {
  /// Row index from the preview.
  public let rowIndex: Int
  /// Display name of the row.
  public let displayName: String
  /// Strictly redacted endpoint URL string, if parsed.
  public let redactedEndpoint: String?
  /// Outcome for this row.
  public let outcome: ServerConnectionImportOutcome

  /// Stable identifier matching `rowIndex`.
  public var id: Int { rowIndex }

  /// Creates a per-row import result.
  public init(
    rowIndex: Int,
    displayName: String,
    redactedEndpoint: String?,
    outcome: ServerConnectionImportOutcome
  ) {
    self.rowIndex = rowIndex
    self.displayName = displayName
    self.redactedEndpoint = redactedEndpoint.map { SensitiveTextRedactor.redactSensitiveText($0) }
    self.outcome = outcome
  }

  /// Profile UUID associated with a saved new profile or alias target, when applicable.
  public var savedProfileID: UUID? {
    switch outcome {
    case .savedNewProfile(let profileID):
      return profileID
    case .savedAlias(let targetProfileID, _):
      return targetProfileID
    case .skipped, .skippedAlreadyPresent, .skippedCredentialsCancelled, .skippedInvalid, .failed:
      return nil
    }
  }

  /// Endpoint UUID created when this row was saved as an alias.
  public var savedAliasEndpointID: UUID? {
    if case .savedAlias(_, let endpointID) = outcome {
      return endpointID
    }
    return nil
  }
}

/// Aggregated result of committing confirmed connection list rows.
public struct ServerConnectionImportResult: Equatable, Sendable {
  /// Per-row outcomes in document order.
  public let rows: [ServerConnectionImportRowResult]

  /// Creates an import result.
  public init(rows: [ServerConnectionImportRowResult]) {
    self.rows = rows
  }

  /// Number of newly saved profiles.
  public var savedProfileCount: Int {
    rows.filter {
      if case .savedNewProfile = $0.outcome { return true }
      return false
    }.count
  }

  /// Number of saved alias endpoints.
  public var savedAliasCount: Int {
    rows.filter {
      if case .savedAlias = $0.outcome { return true }
      return false
    }.count
  }

  /// Number of rows that failed to save.
  public var failedCount: Int {
    rows.filter {
      if case .failed = $0.outcome { return true }
      return false
    }.count
  }

  /// Number of rows skipped because credential entry was cancelled.
  public var cancelledCount: Int {
    rows.filter { $0.outcome == .skippedCredentialsCancelled }.count
  }
}

/// Offline parser, validator, and classifier for PurePT's versioned local JSON connection list.
public enum ServerConnectionListImporter: Sendable {
  /// Currently supported schema version for neutral connection lists.
  public static let supportedSchemaVersion = 1
  /// Maximum JSON payload size accepted for offline preview (2 MiB).
  public static let maxPayloadBytes = 2 * 1024 * 1024
  /// Maximum display name length accepted per connection entry.
  public static let maxDisplayNameLength = 120

  private static let allowedRootKeys: Set<String> = ["schemaVersion", "connections"]
  private static let allowedRecordKeys: Set<String> = [
    "engine",
    "name",
    "endpoint",
    "downloadDirPresets",
  ]

  private static let forbiddenExactKeys: Set<String> = [
    "password",
    "passwd",
    "pwd",
    "pass",
    "passphrase",
    "secret",
    "token",
    "apikey",
    "auth",
    "authkey",
    "authorization",
    "bearer",
    "basicauth",
    "credential",
    "credentials",
    "cred",
    "creds",
    "username",
    "user",
    "login",
    "cookie",
    "cookies",
    "setcookie",
    "session",
    "sessionid",
    "sessiondata",
    "sessioncookie",
    "sid",
    "csrf",
    "csrftoken",
    "xsrf",
    "xsrftoken",
    "passkey",
    "torrentpass",
    "rsskey",
    "dlkey",
    "passhash",
    "downhash",
    "header",
    "headers",
    "privatekey",
    "cert",
    "certificate",
    "clientcert",
    "rpcsessionid",
    "xtransmissionsessionid",
    "torrents",
    "tasks",
    "history",
    "trackeraccounts",
    "trackers",
  ]

  private static let forbiddenKeySubstrings: [String] = [
    "password",
    "passwd",
    "secret",
    "token",
    "cookie",
    "session",
    "passkey",
    "credential",
    "apikey",
    "authheader",
    "authorization",
    "qbtsid",
  ]

  /// Safe synthetic connection list example using documentation-only domains and IPv6 addresses.
  public static let syntheticExampleJSON: String = """
    {
      "schemaVersion": 1,
      "connections": [
        {
          "engine": "transmission",
          "name": "Home NAS (HTTPS Proxy)",
          "endpoint": "https://nas.example.com/apps/transmission/rpc",
          "downloadDirPresets": [
            "/volume1/Media/Movies",
            "/volume1/Media/TV"
          ]
        },
        {
          "engine": "qbittorrent",
          "name": "VPN Seedbox (IPv6)",
          "endpoint": "http://[2001:db8::10]:8080/proxy/qbit/api/v2",
          "downloadDirPresets": [
            "/srv/downloads/complete"
          ]
        }
      ]
    }
    """

  /// Parses and classifies a UTF-8 JSON string completely offline with zero network calls.
  public static func preview(
    jsonText: String,
    existingProfiles: [ServerProfile]
  ) -> ServerConnectionImportPreview {
    preview(data: Data(jsonText.utf8), existingProfiles: existingProfiles)
  }

  /// Parses and classifies raw JSON bytes completely offline with zero network calls.
  public static func preview(
    data: Data,
    existingProfiles: [ServerProfile]
  ) -> ServerConnectionImportPreview {
    guard !data.isEmpty else {
      return ServerConnectionImportPreview(
        schemaVersion: nil,
        globalErrors: [
          ServerConnectionFieldError(
            field: "root",
            message: L10n.string("The connection list is empty.")
          )
        ],
        rows: []
      )
    }

    guard data.count <= maxPayloadBytes else {
      return ServerConnectionImportPreview(
        schemaVersion: nil,
        globalErrors: [
          ServerConnectionFieldError(
            field: "root",
            message: L10n.string("The connection list exceeds the 2 MB size limit.")
          )
        ],
        rows: []
      )
    }

    let rootObject: Any
    do {
      rootObject = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
      return ServerConnectionImportPreview(
        schemaVersion: nil,
        globalErrors: [
          ServerConnectionFieldError(
            field: "root",
            message: L10n.string("Invalid JSON syntax.")
          )
        ],
        rows: []
      )
    }

    guard let root = rootObject as? [String: Any] else {
      return ServerConnectionImportPreview(
        schemaVersion: nil,
        globalErrors: [
          ServerConnectionFieldError(
            field: "root",
            message: L10n.string("Top-level value must be a JSON object.")
          )
        ],
        rows: []
      )
    }

    var globalErrors: [ServerConnectionFieldError] = []
    for key in root.keys.sorted() where !allowedRootKeys.contains(key) {
      globalErrors.append(unexpectedFieldError(field: key, keyName: key))
    }

    let parsedVersion: Int?
    if let rawVersion = root["schemaVersion"] {
      if let intVersion = strictInt(from: rawVersion) {
        parsedVersion = intVersion
        if intVersion != supportedSchemaVersion {
          globalErrors.append(
            ServerConnectionFieldError(
              field: "schemaVersion",
              message: L10n.format(
                "Unsupported schemaVersion %lld. Expected %lld.",
                Int64(intVersion),
                Int64(supportedSchemaVersion)
              )
            )
          )
        }
      } else {
        parsedVersion = nil
        globalErrors.append(
          ServerConnectionFieldError(
            field: "schemaVersion",
            message: L10n.string("schemaVersion must be an integer.")
          )
        )
      }
    } else {
      parsedVersion = nil
      globalErrors.append(
        ServerConnectionFieldError(
          field: "schemaVersion",
          message: L10n.string("Missing required schemaVersion field.")
        )
      )
    }

    guard let rawConnections = root["connections"] else {
      globalErrors.append(
        ServerConnectionFieldError(
          field: "connections",
          message: L10n.string("Missing required connections array.")
        )
      )
      return ServerConnectionImportPreview(
        schemaVersion: parsedVersion,
        globalErrors: globalErrors,
        rows: []
      )
    }

    guard let connections = rawConnections as? [Any] else {
      globalErrors.append(
        ServerConnectionFieldError(
          field: "connections",
          message: L10n.string("connections must be a JSON array.")
        )
      )
      return ServerConnectionImportPreview(
        schemaVersion: parsedVersion,
        globalErrors: globalErrors,
        rows: []
      )
    }

    var seenKeys: [String: Int] = [:]
    let indexedExisting = buildExistingIndex(from: existingProfiles)
    var rows: [ServerConnectionPreviewRow] = []
    rows.reserveCapacity(connections.count)

    for (index, element) in connections.enumerated() {
      let row = parseAndClassifyRow(
        element: element,
        index: index,
        existingIndex: indexedExisting,
        seenKeys: &seenKeys
      )
      rows.append(row)
    }

    return ServerConnectionImportPreview(
      schemaVersion: parsedVersion,
      globalErrors: globalErrors,
      rows: rows
    )
  }

  /// Computes a canonical engine-scoped comparison key for an existing or candidate endpoint.
  public static func endpointComparisonKey(
    engine: EngineKind,
    endpoint: ServerEndpoint
  ) -> String {
    ServerEndpointNormalizer.canonicalComparisonKey(
      useHTTPS: endpoint.useHTTPS,
      host: endpoint.host,
      port: endpoint.port,
      rpcPath: endpoint.rpcPath,
      engine: engine,
      isPercentEncoded: endpoint.rpcPathIsPercentEncoded
    )
  }

  // MARK: - Indexing & Classification

  private struct ExistingEndpointEntry {
    let profileID: UUID
    let profileName: String
    let engine: EngineKind
    let endpoint: ServerEndpoint
    let comparisonKey: String
    let canonicalOrigin: String?
    let canonicalHost: String?
    let isAlternative: Bool
  }

  private static func buildExistingIndex(
    from profiles: [ServerProfile]
  ) -> [ExistingEndpointEntry] {
    var entries: [ExistingEndpointEntry] = []
    for profile in profiles {
      let primary = profile.primaryEndpoint
      entries.append(
        makeExistingEntry(profile: profile, endpoint: primary, isAlternative: false)
      )
      for alternative in profile.alternativeEndpoints {
        entries.append(
          makeExistingEntry(profile: profile, endpoint: alternative, isAlternative: true)
        )
      }
    }
    return entries
  }

  private static func makeExistingEntry(
    profile: ServerProfile,
    endpoint: ServerEndpoint,
    isAlternative: Bool
  ) -> ExistingEndpointEntry {
    let canonicalHost = ServerEndpointNormalizer.canonicalComparisonHost(endpoint.host)
    let canonicalOrigin = canonicalHost.map {
      "\(endpoint.useHTTPS ? "https" : "http")://\($0):\(endpoint.port)"
    }
    return ExistingEndpointEntry(
      profileID: profile.id,
      profileName: profile.name,
      engine: profile.engine,
      endpoint: endpoint,
      comparisonKey: endpointComparisonKey(engine: profile.engine, endpoint: endpoint),
      canonicalOrigin: canonicalOrigin,
      canonicalHost: canonicalHost,
      isAlternative: isAlternative
    )
  }

  private static func parseAndClassifyRow(
    element: Any,
    index: Int,
    existingIndex: [ExistingEndpointEntry],
    seenKeys: inout [String: Int]
  ) -> ServerConnectionPreviewRow {
    let prefix = "connections[\(index)]"
    guard let record = element as? [String: Any] else {
      return ServerConnectionPreviewRow(
        rowIndex: index,
        displayName: L10n.format("Entry %lld", Int64(index + 1)),
        rawEngine: nil,
        candidate: nil,
        classification: .invalid,
        errors: [
          ServerConnectionFieldError(
            field: prefix,
            message: L10n.string("Each connection entry must be a JSON object.")
          )
        ]
      )
    }

    var errors: [ServerConnectionFieldError] = []
    for key in record.keys.sorted() where !allowedRecordKeys.contains(key) {
      errors.append(unexpectedFieldError(field: "\(prefix).\(key)", keyName: key))
    }

    let rawEngineString = record["engine"] as? String
    let parsedEngine = parseEngine(
      rawValue: record["engine"],
      field: "\(prefix).engine",
      errors: &errors
    )
    let parsedName = parseDisplayName(
      rawValue: record["name"],
      field: "\(prefix).name",
      errors: &errors
    )
    let parsedEndpoint = parseEndpoint(
      rawValue: record["endpoint"],
      engine: parsedEngine,
      field: "\(prefix).endpoint",
      errors: &errors
    )
    let parsedPresets = parseDirectoryPresets(
      rawValue: record["downloadDirPresets"],
      field: "\(prefix).downloadDirPresets",
      errors: &errors
    )

    let fallbackName = parsedName ?? L10n.format("Entry %lld", Int64(index + 1))
    let redactedEngine = rawEngineString.map {
      String(SensitiveTextRedactor.redactSensitiveText($0).prefix(40))
    }

    guard errors.isEmpty,
      let engine = parsedEngine,
      let name = parsedName,
      let endpoint = parsedEndpoint
    else {
      return ServerConnectionPreviewRow(
        rowIndex: index,
        displayName: fallbackName,
        rawEngine: redactedEngine,
        candidate: nil,
        classification: .invalid,
        errors: errors
      )
    }

    let candidate = ServerConnectionCandidate(
      engine: engine,
      name: name,
      host: endpoint.host,
      port: endpoint.port,
      rpcPath: endpoint.rpcPath,
      rpcPathIsPercentEncoded: endpoint.rpcPathIsPercentEncoded,
      useHTTPS: endpoint.useHTTPS,
      downloadDirPresets: parsedPresets,
      canonicalComparisonKey: endpoint.comparisonKey,
      canonicalOrigin: endpoint.canonicalOrigin,
      canonicalHost: endpoint.canonicalHost,
      redactedEndpoint: endpoint.redactedEndpoint
    )

    if let exact = existingIndex.first(where: {
      $0.engine == engine && $0.comparisonKey == candidate.canonicalComparisonKey
    }) {
      return ServerConnectionPreviewRow(
        rowIndex: index,
        displayName: name,
        rawEngine: engine.rawValue,
        candidate: candidate,
        classification: .alreadyPresent(
          existingProfileID: exact.profileID,
          existingProfileName: exact.profileName,
          duplicateOfRowIndex: nil,
          isAlternativeEndpoint: exact.isAlternative
        ),
        errors: []
      )
    }

    let fileDuplicateKey = "\(engine.rawValue)\0\(candidate.canonicalComparisonKey)"
    if let firstRowIndex = seenKeys[fileDuplicateKey] {
      return ServerConnectionPreviewRow(
        rowIndex: index,
        displayName: name,
        rawEngine: engine.rawValue,
        candidate: candidate,
        classification: .alreadyPresent(
          existingProfileID: nil,
          existingProfileName: nil,
          duplicateOfRowIndex: firstRowIndex,
          isAlternativeEndpoint: false
        ),
        errors: []
      )
    }
    seenKeys[fileDuplicateKey] = index

    let aliasMatches = findPossibleAliasMatches(
      for: candidate,
      in: existingIndex
    )
    if !aliasMatches.isEmpty {
      return ServerConnectionPreviewRow(
        rowIndex: index,
        displayName: name,
        rawEngine: engine.rawValue,
        candidate: candidate,
        classification: .possibleAlias(matches: aliasMatches),
        errors: []
      )
    }

    return ServerConnectionPreviewRow(
      rowIndex: index,
      displayName: name,
      rawEngine: engine.rawValue,
      candidate: candidate,
      classification: .new,
      errors: []
    )
  }

  private static func findPossibleAliasMatches(
    for candidate: ServerConnectionCandidate,
    in existingIndex: [ExistingEndpointEntry]
  ) -> [ServerConnectionAliasMatch] {
    var matchesByProfileID: [UUID: ServerConnectionAliasMatch] = [:]
    var orderedProfileIDs: [UUID] = []
    let candidateEndpoint = candidate.makeUnapprovedEndpoint()

    for entry in existingIndex where entry.engine == candidate.engine {
      let sameOrigin = entry.canonicalOrigin == candidate.canonicalOrigin
      let sameHost = entry.canonicalHost == candidate.canonicalHost
      guard sameOrigin || sameHost else { continue }

      let isDowngrade = ServerEndpointNormalizer.isHTTPSDowngrade(
        from: entry.endpoint,
        to: candidateEndpoint
      )
      let reason: String
      if sameOrigin {
        reason = L10n.string(
          "Shares the same origin (scheme, host, and port) with a different path.")
      } else if isDowngrade {
        reason = L10n.string(
          "Shares the same host over unencrypted HTTP while the existing profile uses HTTPS."
        )
      } else {
        reason = L10n.string("Shares the same host with a different port or scheme.")
      }

      if let existing = matchesByProfileID[entry.profileID] {
        // Prefer same-origin matches and preserve HTTPS downgrade warnings.
        let betterOrigin = sameOrigin && !existing.isSameOrigin
        let nextDowngrade = existing.isHTTPSDowngrade || isDowngrade
        if betterOrigin || (nextDowngrade && !existing.isHTTPSDowngrade) {
          matchesByProfileID[entry.profileID] = ServerConnectionAliasMatch(
            profileID: entry.profileID,
            profileName: entry.profileName,
            reason: betterOrigin ? reason : existing.reason,
            isSameOrigin: existing.isSameOrigin || sameOrigin,
            isHTTPSDowngrade: nextDowngrade
          )
        }
      } else {
        matchesByProfileID[entry.profileID] = ServerConnectionAliasMatch(
          profileID: entry.profileID,
          profileName: entry.profileName,
          reason: reason,
          isSameOrigin: sameOrigin,
          isHTTPSDowngrade: isDowngrade
        )
        orderedProfileIDs.append(entry.profileID)
      }
    }

    return orderedProfileIDs.compactMap { matchesByProfileID[$0] }
  }

  // MARK: - Field Parsers

  private static func parseEngine(
    rawValue: Any?,
    field: String,
    errors: inout [ServerConnectionFieldError]
  ) -> EngineKind? {
    guard let rawValue else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("Missing required engine field.")
        )
      )
      return nil
    }
    guard let rawString = rawValue as? String else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("engine must be a string (\"transmission\" or \"qbittorrent\").")
        )
      )
      return nil
    }
    let normalized = rawString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let engine = EngineKind(rawValue: normalized) else {
      let safeValue = String(SensitiveTextRedactor.redactSensitiveText(rawString).prefix(40))
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.format(
            "Unsupported engine \"%@\". Expected \"transmission\" or \"qbittorrent\".",
            safeValue
          )
        )
      )
      return nil
    }
    return engine
  }

  private static func parseDisplayName(
    rawValue: Any?,
    field: String,
    errors: inout [ServerConnectionFieldError]
  ) -> String? {
    guard let rawValue else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("Missing required name field.")
        )
      )
      return nil
    }
    guard let rawString = rawValue as? String else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("name must be a string.")
        )
      )
      return nil
    }
    if containsControlCharacters(rawString) {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("name cannot contain control characters.")
        )
      )
      return nil
    }
    let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("name cannot be empty.")
        )
      )
      return nil
    }
    guard trimmed.count <= maxDisplayNameLength else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.format(
            "name must be %lld characters or fewer.",
            Int64(maxDisplayNameLength)
          )
        )
      )
      return nil
    }
    return trimmed
  }

  private struct ParsedEndpointComponents {
    let host: String
    let port: Int
    let rpcPath: String
    let rpcPathIsPercentEncoded: Bool
    let useHTTPS: Bool
    let comparisonKey: String
    let canonicalOrigin: String
    let canonicalHost: String
    let redactedEndpoint: String
  }

  private static func parseEndpoint(
    rawValue: Any?,
    engine: EngineKind?,
    field: String,
    errors: inout [ServerConnectionFieldError]
  ) -> ParsedEndpointComponents? {
    guard let rawValue else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("Missing required endpoint field.")
        )
      )
      return nil
    }
    guard let rawString = rawValue as? String else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint must be a URL string.")
        )
      )
      return nil
    }
    let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint cannot be empty.")
        )
      )
      return nil
    }
    if containsControlCharacters(trimmed) || trimmed.contains(where: \.isWhitespace) {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint cannot contain spaces or control characters.")
        )
      )
      return nil
    }
    if trimmed.contains("#") {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint cannot contain URL fragments (#).")
        )
      )
      return nil
    }
    if trimmed.contains("@") {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string(
            "Embedded credentials are not allowed in endpoint URLs. Enter credentials in PurePT."
          )
        )
      )
      return nil
    }
    guard trimmed.contains("://") else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint must include an explicit http:// or https:// scheme.")
        )
      )
      return nil
    }

    // Handle bare zone IDs like [fe80::1%en0] by encoding % -> %25 only for URLComponents parsing.
    let urlStringForParsing = percentEncodeIPv6ZoneIfNeeded(trimmed)
    guard let components = URLComponents(string: urlStringForParsing) else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint is not a valid HTTP or HTTPS URL.")
        )
      )
      return nil
    }
    if components.user != nil || components.password != nil {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string(
            "Embedded credentials are not allowed in endpoint URLs. Enter credentials in PurePT."
          )
        )
      )
      return nil
    }
    guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
      let safeScheme = String(
        SensitiveTextRedactor.redactSensitiveText(components.scheme ?? "").prefix(24)
      )
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.format(
            "Unsupported URL scheme \"%@\". Use http or https.",
            safeScheme
          )
        )
      )
      return nil
    }

    let useHTTPS = scheme == "https"
    let port = components.port ?? (useHTTPS ? 443 : 80)
    guard (1...65535).contains(port) else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("Port must be a number between 1 and 65535.")
        )
      )
      return nil
    }

    guard let rawHost = components.host, !rawHost.isEmpty else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint must include a valid host.")
        )
      )
      return nil
    }
    let decodedHost = decodeIPv6ZoneIfNeeded(rawHost)
    guard let normalizedHost = ServerEndpointNormalizer.normalizedHostForURL(decodedHost),
      let canonicalHost = ServerEndpointNormalizer.canonicalComparisonHost(decodedHost)
    else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint host or IPv6 literal is invalid.")
        )
      )
      return nil
    }

    guard let engine else {
      // Engine error already recorded; skip engine-specific path validation.
      return nil
    }

    let encodedPath = components.percentEncodedPath
    let lowerEncodedPath = encodedPath.lowercased()
    let decodedPath = encodedPath.removingPercentEncoding ?? encodedPath
    if lowerEncodedPath.contains("%3f") || lowerEncodedPath.contains("%23")
      || decodedPath.contains("?") || decodedPath.contains("#")
    {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string(
            "endpoint path cannot contain encoded query or fragment delimiters."
          )
        )
      )
      return nil
    }

    var rawPath = encodedPath
    if let query = components.percentEncodedQuery, !query.isEmpty {
      if let queryErrorMessage = validateQueryString(query) {
        errors.append(ServerConnectionFieldError(field: field, message: queryErrorMessage))
        return nil
      }
      rawPath += "?\(query)"
    }
    let normalizedPath: String
    do {
      normalizedPath = try ServerEndpointDraft.normalizedRPCPath(rawPath, engine: engine)
    } catch let error as ServerEndpointValidationError {
      let message: String
      switch error {
      case .embeddedCredentialsNotAllowed:
        message = L10n.string(
          "Embedded credentials, tokens, or passkey-like segments are not allowed in endpoint."
        )
      case .invalidBasePath:
        message = L10n.string("endpoint path contains invalid characters or fragments.")
      default:
        message = error.errorDescription ?? L10n.string("endpoint path is invalid.")
      }
      errors.append(ServerConnectionFieldError(field: field, message: message))
      return nil
    } catch {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint path is invalid.")
        )
      )
      return nil
    }

    if containsHighEntropyProxySegment(normalizedPath, engine: engine) {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string(
            "Embedded credentials, tokens, or passkey-like segments are not allowed in endpoint."
          )
        )
      )
      return nil
    }

    let isPercentEncoded = normalizedPath.prefix(while: { $0 != "?" }).contains("%")
    guard
      ServerEndpointNormalizer.resolveRPCURL(
        useHTTPS: useHTTPS,
        host: normalizedHost,
        port: port,
        rpcPath: normalizedPath,
        engine: engine,
        isPercentEncoded: isPercentEncoded
      ) != nil
    else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("endpoint does not form a valid HTTP or HTTPS URL.")
        )
      )
      return nil
    }

    let comparisonKey = ServerEndpointNormalizer.canonicalComparisonKey(
      useHTTPS: useHTTPS,
      host: normalizedHost,
      port: port,
      rpcPath: normalizedPath,
      engine: engine,
      isPercentEncoded: isPercentEncoded
    )
    let canonicalOrigin = "\(scheme)://\(canonicalHost):\(port)"
    var previewProfile = ServerProfile(
      name: "",
      host: normalizedHost,
      port: port,
      rpcPath: normalizedPath,
      useHTTPS: useHTTPS,
      engine: engine
    )
    previewProfile.rpcPathIsPercentEncoded = isPercentEncoded
    let redactedEndpoint = previewProfile.redactedRPCEndpoint

    return ParsedEndpointComponents(
      host: normalizedHost,
      port: port,
      rpcPath: normalizedPath,
      rpcPathIsPercentEncoded: isPercentEncoded,
      useHTTPS: useHTTPS,
      comparisonKey: comparisonKey,
      canonicalOrigin: canonicalOrigin,
      canonicalHost: canonicalHost,
      redactedEndpoint: redactedEndpoint
    )
  }

  /// Validation failure reason for a saved server download directory preset.
  public enum DirectoryPresetValidationError: LocalizedError, Equatable, Sendable {
    /// Input is empty or contains only whitespace.
    case empty
    /// Input contains ASCII or Unicode control characters.
    case containsControlCharacters
    /// Input contains a URL scheme delimiter.
    case urlNotAllowed
    /// Input is not a valid absolute POSIX, Windows drive, or UNC directory path.
    case notAbsolutePath
    /// Input contains a parent-directory traversal segment.
    case containsTraversalSegment

    /// Localized explanation suitable for inline editor and import validation errors.
    public var errorDescription: String? {
      switch self {
      case .empty:
        return L10n.string("Directory preset cannot be empty.")
      case .containsControlCharacters:
        return L10n.string("Directory preset cannot contain control characters.")
      case .urlNotAllowed:
        return L10n.string("Directory preset cannot be a URL.")
      case .notAbsolutePath:
        return L10n.string("Directory preset must be an absolute path.")
      case .containsTraversalSegment:
        return L10n.string("Directory preset cannot contain '..' path traversal segments.")
      }
    }
  }

  /// Validates and normalizes a single saved directory preset path.
  public static func validateDirectoryPreset(
    _ rawPath: String
  ) -> Result<String, DirectoryPresetValidationError> {
    if containsControlCharacters(rawPath) {
      return .failure(.containsControlCharacters)
    }
    if rawPath.contains("://") {
      return .failure(.urlNotAllowed)
    }
    guard let trimmed = DownloadDirectoryCatalog.normalizePath(rawPath) else {
      return .failure(.empty)
    }
    if let safePath = ImportRoutingResolver.validatePathSafety(rawPath) {
      return .success(safePath)
    }
    let segments = trimmed.unicodeScalars.split(
      omittingEmptySubsequences: true,
      whereSeparator: { $0 == "/" || $0 == "\\" }
    )
    if segments.contains(where: { $0.elementsEqual("..".unicodeScalars) }) {
      return .failure(.containsTraversalSegment)
    }
    return .failure(.notAbsolutePath)
  }

  private static func parseDirectoryPresets(
    rawValue: Any?,
    field: String,
    errors: inout [ServerConnectionFieldError]
  ) -> [String] {
    guard let rawValue else { return [] }
    guard let array = rawValue as? [Any] else {
      errors.append(
        ServerConnectionFieldError(
          field: field,
          message: L10n.string("downloadDirPresets must be an array of directory paths.")
        )
      )
      return []
    }

    var results: [String] = []
    var seen: Set<String> = []
    for (index, item) in array.enumerated() {
      let itemField = "\(field)[\(index)]"
      guard let rawPath = item as? String else {
        errors.append(
          ServerConnectionFieldError(
            field: itemField,
            message: L10n.string("Directory preset must be a string.")
          )
        )
        continue
      }
      switch validateDirectoryPreset(rawPath) {
      case .success(let normalized):
        if seen.insert(normalized).inserted {
          results.append(normalized)
        }
      case .failure(let error):
        errors.append(
          ServerConnectionFieldError(
            field: itemField,
            message: error.errorDescription
              ?? L10n.string("Directory preset must be an absolute path.")
          )
        )
      }
    }
    return results
  }

  // MARK: - Helpers

  private static func unexpectedFieldError(
    field: String,
    keyName: String
  ) -> ServerConnectionFieldError {
    if isForbiddenSecretOrSessionKey(keyName) {
      return ServerConnectionFieldError(
        field: field,
        message: L10n.string(
          "Embedded secrets, credentials, and session data are not allowed in connection lists."
        )
      )
    }
    return ServerConnectionFieldError(
      field: field,
      message: L10n.string("Unsupported field in schemaVersion 1 connection list.")
    )
  }

  private static func validateQueryString(_ rawQuery: String) -> String? {
    guard let queryComponents = URLComponents(string: "https://example.invalid/?" + rawQuery),
      let queryItems = queryComponents.queryItems
    else {
      return L10n.string("endpoint query parameters are invalid.")
    }
    for item in queryItems {
      let decodedName = item.name.removingPercentEncoding ?? item.name
      if containsControlCharacters(item.name) || containsControlCharacters(decodedName) {
        return L10n.string("endpoint query parameters are invalid.")
      }
      if isForbiddenSecretOrSessionKey(item.name) || isForbiddenSecretOrSessionKey(decodedName) {
        return L10n.string(
          "Embedded credentials, tokens, or session data are not allowed in endpoint."
        )
      }
      if let value = item.value {
        let decodedValue = value.removingPercentEncoding ?? value
        if containsControlCharacters(value) || containsControlCharacters(decodedValue) {
          return L10n.string("endpoint query parameters are invalid.")
        }
        if SensitiveTextRedactor.redactSensitiveText(value) != value
          || SensitiveTextRedactor.redactSensitiveText(decodedValue) != decodedValue
        {
          return L10n.string(
            "Embedded credentials, tokens, or session data are not allowed in endpoint."
          )
        }
      }
    }
    return nil
  }

  private static func containsHighEntropyProxySegment(
    _ normalizedPath: String,
    engine: EngineKind
  ) -> Bool {
    let pathOnly = String(normalizedPath.prefix { $0 != "?" })
    let decoded = pathOnly.removingPercentEncoding ?? pathOnly
    let lower = decoded.lowercased()
    let suffix = engine.defaultRPCPath.lowercased()
    let prefix: String
    if lower.hasSuffix(suffix) {
      prefix = String(decoded.dropLast(suffix.count))
    } else {
      prefix = decoded
    }
    guard !prefix.isEmpty, prefix != "/" else { return false }
    return SensitiveTextRedactor.redactPath(prefix, isKnownTrackerURL: true) != prefix
  }

  private static func isForbiddenSecretOrSessionKey(_ rawKey: String) -> Bool {
    if SensitiveTextRedactor.isSensitiveParamName(rawKey) {
      return true
    }
    let lowered = rawKey.lowercased()
    let compact = lowered.filter { $0 != "_" && $0 != "-" && $0 != " " }
    if forbiddenExactKeys.contains(compact) {
      return true
    }
    return forbiddenKeySubstrings.contains { compact.contains($0) }
  }

  private static func strictInt(from raw: Any) -> Int? {
    guard let number = raw as? NSNumber else { return nil }
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
      return nil
    }
    let doubleValue = number.doubleValue
    guard doubleValue.isFinite, doubleValue.rounded() == doubleValue else { return nil }
    return Int(exactly: doubleValue)
  }

  private static func containsControlCharacters(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  private static func percentEncodeIPv6ZoneIfNeeded(_ rawURL: String) -> String {
    guard let openBracket = rawURL.firstIndex(of: "["),
      let closeBracket = rawURL[openBracket...].firstIndex(of: "]")
    else {
      return rawURL
    }
    let inside = String(rawURL[rawURL.index(after: openBracket)..<closeBracket])
    guard inside.contains("%"), !inside.lowercased().contains("%25") else {
      return rawURL
    }
    let encoded = inside.replacingOccurrences(of: "%", with: "%25")
    return String(rawURL[..<rawURL.index(after: openBracket)])
      + encoded
      + String(rawURL[closeBracket...])
  }

  private static func decodeIPv6ZoneIfNeeded(_ host: String) -> String {
    guard host.contains(":") else { return host }
    if host.lowercased().contains("%25") {
      return host.replacingOccurrences(of: "%25", with: "%", options: .caseInsensitive)
    }
    return host
  }
}
