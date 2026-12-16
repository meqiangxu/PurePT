import Foundation

/// Outcome of reading a single bounded UTF-8 JSON-RPC 2.0 line from standard input.
public enum MCPStdioLineResult: Equatable, Sendable {
  /// Valid UTF-8 line payload (without trailing CR/LF) within `maxLineUTF8Bytes`.
  case line(String)
  /// Input frame exceeded `maxLineUTF8Bytes` before the line terminator.
  case oversized
  /// Input frame contained invalid UTF-8 byte sequences.
  case invalidUTF8
  /// End-of-file was reached with no additional bytes read.
  case eof
}

/// Privacy-safe local Model Context Protocol (MCP) stdio JSON-RPC 2.0 server.
///
/// Exposes exactly 7 read-only and guarded action tools backed by `PurePTAutomationService`.
/// Intentionally omits destructive torrent deletion, raw session mutations, and credential access.
public struct PurePTMCPServer: Sendable {
  /// Advertised MCP server name.
  public static let serverName = "purept-mcp"
  /// Advertised MCP server version.
  public static let serverVersion = PurePTBuildInfo.version
  /// Supported MCP protocol versions ordered by preference.
  public static let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]

  private let service: PurePTAutomationService

  /// Creates an MCP server backed by `service`.
  public init(service: PurePTAutomationService = PurePTAutomationService()) {
    self.service = service
  }

  /// Static catalog of the 7 allowed privacy-safe MCP tools.
  public static let toolDefinitions: [MCPToolDefinition] = [
    MCPToolDefinition(
      name: "purept_list_servers",
      description:
        "List configured PurePT BitTorrent server profiles (transmission/qbittorrent) "
        + "without exposing usernames, passwords, or Keychain secrets.",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([:]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true
      )
    ),
    MCPToolDefinition(
      name: "purept_list_torrents",
      description:
        "List torrents with optional filters for tracker host, status, errors, H&R state, "
        + "byte size bounds, or search text. Passkeys and credentials are always redacted.",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([
          "server": .object([
            "type": .string("string"),
            "description": .string("Optional server profile name, address, or UUID."),
          ]),
          "tracker": .object([
            "type": .string("string"),
            "description": .string("Filter by normalized tracker host."),
          ]),
          "status": .object([
            "type": .string("string"),
            "enum": .array([
              .string("all"),
              .string("active"),
              .string("downloading"),
              .string("seeding"),
              .string("paused"),
              .string("verifying"),
              .string("error"),
            ]),
          ]),
          "has_error": .object(["type": .string("boolean")]),
          "hit_and_run_status": .object([
            "type": .string("string"),
            "enum": .array([
              .string("protected"),
              .string("satisfied"),
              .string("pending_completion"),
              .string("not_applicable"),
            ]),
          ]),
          "min_size_bytes": .object(["type": .string("integer"), "minimum": .int(0)]),
          "max_size_bytes": .object(["type": .string("integer"), "minimum": .int(0)]),
          "search": .object(["type": .string("string")]),
          "limit": .object([
            "type": .string("integer"),
            "minimum": .int(1),
            "maximum": .int(500),
          ]),
        ]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true
      )
    ),
    MCPToolDefinition(
      name: "purept_diagnose_errors",
      description:
        "Diagnose tracker and local torrent errors offline using PurePT's Tracker Error "
        + "Dictionary, with strict passkey and credential redaction.",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([
          "server": .object(["type": .string("string")]),
          "torrent_ids": .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
          ]),
          "locale": .object([
            "type": .string("string"),
            "description": .string("Optional locale ('en', 'es', or 'zh-Hans')."),
          ]),
        ]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true
      )
    ),
    MCPToolDefinition(
      name: "purept_find_reclaimable_seeds",
      description:
        "Rank disk-reclaimable seeding torrents using SeedingReclaimer while strictly "
        + "locking out all Hit & Run protected torrents.",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([
          "server": .object(["type": .string("string")]),
          "min_inactive_days": .object(["type": .string("integer"), "minimum": .int(0)]),
          "min_size_bytes": .object(["type": .string("integer"), "minimum": .int(0)]),
          "min_seeders": .object(["type": .string("integer"), "minimum": .int(0)]),
          "include_unknown_seeder_count": .object(["type": .string("boolean")]),
          "min_ratio": .object(["type": .string("number"), "minimum": .int(0)]),
          "tracker": .object(["type": .string("string")]),
          "sort_by": .object([
            "type": .string("string"),
            "enum": .array([
              .string("score"),
              .string("size"),
              .string("inactivity"),
              .string("seeders"),
              .string("ratio"),
            ]),
          ]),
          "ascending": .object(["type": .string("boolean")]),
          "limit": .object([
            "type": .string("integer"),
            "minimum": .int(1),
            "maximum": .int(500),
          ]),
        ]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true
      )
    ),
    MCPToolDefinition(
      name: "purept_reannounce",
      description:
        "Rate-limited tracker re-announce for explicit torrent IDs or errored torrents "
        + "(enforces per-torrent cooldown and batch size caps).",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([
          "server": .object(["type": .string("string")]),
          "torrent_ids": .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
          ]),
          "errors_only": .object(["type": .string("boolean")]),
        ]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false
      )
    ),
    MCPToolDefinition(
      name: "purept_toggle_turtle_mode",
      description:
        "Enable, disable, or toggle daemon Turtle Mode (Alt-Speed) after validating caps "
        + ">= 1 KB/s, without modifying DHT/PEX/LPD discovery flags.",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([
          "server": .object(["type": .string("string")]),
          "action": .object([
            "type": .string("string"),
            "enum": .array([
              .string("enable"),
              .string("disable"),
              .string("toggle"),
            ]),
          ]),
        ]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false
      )
    ),
    MCPToolDefinition(
      name: "purept_pause_torrents",
      description:
        "Pause torrents with Hit & Run policy enforcement. H&R-protected torrents are blocked "
        + "by default unless HitAndRunPolicy.allowExternalPauseOfProtected is explicitly enabled.",
      inputSchema: .object([
        "type": .string("object"),
        "properties": .object([
          "server": .object(["type": .string("string")]),
          "torrent_ids": .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
          ]),
          "pause_all": .object(["type": .string("boolean")]),
          "include_protected": .object(["type": .string("boolean")]),
        ]),
        "additionalProperties": .bool(false),
      ]),
      annotations: MCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: true
      )
    ),
  ]

  /// Maximum accepted UTF-8 byte length for a single stdio JSON-RPC line (1 MiB).
  public static let maxLineUTF8Bytes = 1_048_576

  /// Reads one newline-delimited frame from a byte stream with strict UTF-8 and size caps.
  public static func readBoundedLine(
    maxBytes: Int = PurePTMCPServer.maxLineUTF8Bytes,
    readByte: () -> UInt8?
  ) -> MCPStdioLineResult {
    let limit = max(1, maxBytes)
    var bytes: [UInt8] = []
    bytes.reserveCapacity(min(limit, 4096))
    var sawAnyByte = false
    var exceededCap = false

    while let byte = readByte() {
      sawAnyByte = true
      if byte == 0x0A {  // '\n'
        break
      }
      if exceededCap {
        continue
      }
      bytes.append(byte)
      if bytes.count > limit + 1 {
        exceededCap = true
        bytes.removeAll(keepingCapacity: false)
      }
    }

    guard sawAnyByte else { return .eof }
    guard !exceededCap else { return .oversized }
    if let last = bytes.last, last == 0x0D {  // '\r'
      bytes.removeLast()
    }
    guard bytes.count <= limit else { return .oversized }
    guard let line = String(bytes: bytes, encoding: .utf8) else {
      return .invalidUTF8
    }
    return .line(line)
  }

  /// Runs a line-delimited JSON-RPC 2.0 stdio loop until EOF.
  public func runStdioLoop(
    readLine: @Sendable () -> String?,
    writeLine: @Sendable (String) -> Void
  ) async {
    while let line = readLine() {
      if let response = await handleLine(line) {
        writeLine(response)
      }
    }
  }

  /// Runs a bounded JSON-RPC 2.0 stdio loop using `MCPStdioLineResult` framing until EOF.
  public func runBoundedStdioLoop(
    readNext: @Sendable () -> MCPStdioLineResult,
    writeLine: @Sendable (String) -> Void
  ) async {
    while true {
      let frame = readNext()
      if case .eof = frame {
        return
      }
      if let response = await handleStdioLine(frame) {
        writeLine(response)
      }
    }
  }

  /// Processes a bounded stdio line framing result into an optional JSON-RPC 2.0 response.
  public func handleStdioLine(_ result: MCPStdioLineResult) async -> String? {
    switch result {
    case .eof:
      return nil
    case .oversized:
      return encodeResponse(
        .failure(
          id: nil,
          code: MCPJSONRPCError.invalidRequestCode,
          message: "Invalid Request: frame exceeds maximum size of \(Self.maxLineUTF8Bytes) bytes."
        )
      )
    case .invalidUTF8:
      return encodeResponse(
        .failure(
          id: nil,
          code: MCPJSONRPCError.parseFailureCode,
          message: "Parse error: invalid UTF-8 in JSON-RPC 2.0 frame."
        )
      )
    case .line(let rawLine):
      return await handleLine(rawLine)
    }
  }

  /// Processes a single JSON-RPC 2.0 request line, returning `nil` for blank lines or
  /// notifications.
  public func handleLine(_ rawLine: String) async -> String? {
    if rawLine.utf8.count > Self.maxLineUTF8Bytes {
      return encodeResponse(
        .failure(
          id: nil,
          code: MCPJSONRPCError.invalidRequestCode,
          message: "Invalid Request: frame exceeds maximum size of \(Self.maxLineUTF8Bytes) bytes."
        )
      )
    }

    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return nil
    }

    let decodedFrame: JSONValue
    do {
      decodedFrame = try JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8))
    } catch {
      return encodeResponse(
        .failure(
          id: nil,
          code: MCPJSONRPCError.parseFailureCode,
          message: "Parse error: invalid JSON-RPC 2.0 frame."
        )
      )
    }

    guard case .object(let obj) = decodedFrame else {
      return encodeResponse(
        .failure(
          id: nil,
          code: MCPJSONRPCError.invalidRequestCode,
          message: "Invalid Request: JSON-RPC frame must be an object."
        )
      )
    }

    let requestID: MCPRequestID?
    if let rawID = obj["id"] {
      switch rawID {
      case .int(let intID):
        requestID = .int(intID)
      case .string(let stringID):
        requestID = .string(stringID)
      default:
        return encodeResponse(
          .failure(
            id: nil,
            code: MCPJSONRPCError.invalidRequestCode,
            message: "Invalid Request: 'id' must be an integer or string."
          )
        )
      }
    } else {
      requestID = nil
    }

    guard obj["jsonrpc"]?.stringValue == "2.0" else {
      return encodeResponse(
        .failure(
          id: requestID,
          code: MCPJSONRPCError.invalidRequestCode,
          message: "Invalid Request: jsonrpc must be '2.0'."
        )
      )
    }

    guard let method = obj["method"]?.stringValue, !method.isEmpty else {
      return encodeResponse(
        .failure(
          id: requestID,
          code: MCPJSONRPCError.invalidRequestCode,
          message: "Invalid Request: 'method' must be a non-empty string."
        )
      )
    }

    let params: [String: JSONValue]?
    if let rawParams = obj["params"] {
      switch rawParams {
      case .object(let dict):
        params = dict
      case .null:
        params = nil
      default:
        return encodeResponse(
          .failure(
            id: requestID,
            code: MCPJSONRPCError.invalidRequestCode,
            message: "Invalid Request: 'params' must be a JSON object."
          )
        )
      }
    } else {
      params = nil
    }

    // Notifications omit `id` entirely and must produce zero stdout response bytes.
    guard let requestID else {
      return nil
    }

    let request = MCPJSONRPCRequest(jsonrpc: "2.0", id: requestID, method: method, params: params)
    let response = await dispatch(request, id: requestID)
    return encodeResponse(response)
  }

  private func dispatch(_ request: MCPJSONRPCRequest, id: MCPRequestID) async -> MCPJSONRPCResponse
  {
    switch request.method {
    case "initialize":
      let requestedVersion = request.params?["protocolVersion"]?.stringValue
      let negotiatedVersion: String
      if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
        negotiatedVersion = requestedVersion
      } else {
        negotiatedVersion = Self.supportedProtocolVersions[0]
      }
      return .success(
        id: id,
        result: .object([
          "protocolVersion": .string(negotiatedVersion),
          "capabilities": .object([
            "tools": .object(["listChanged": .bool(false)])
          ]),
          "serverInfo": .object([
            "name": .string(Self.serverName),
            "version": .string(Self.serverVersion),
          ]),
        ])
      )

    case "ping":
      return .success(id: id, result: .object([:]))

    case "tools/list":
      do {
        let toolsValue = try toJSONValue(Self.toolDefinitions)
        return .success(id: id, result: .object(["tools": toolsValue]))
      } catch {
        return .failure(
          id: id,
          code: MCPJSONRPCError.internalFailureCode,
          message: "Failed to encode tool catalog."
        )
      }

    case "tools/call":
      return await handleToolCall(params: request.params, id: id)

    default:
      return .failure(
        id: id,
        code: MCPJSONRPCError.methodNotFoundCode,
        message: "Method not found: \(request.method)"
      )
    }
  }

  private func handleToolCall(
    params: [String: JSONValue]?,
    id: MCPRequestID
  ) async -> MCPJSONRPCResponse {
    guard let params, let toolName = params["name"]?.stringValue, !toolName.isEmpty else {
      return .failure(
        id: id,
        code: MCPJSONRPCError.invalidParamsCode,
        message: "Invalid params: missing tool name."
      )
    }

    let arguments: [String: JSONValue]
    if let rawArgs = params["arguments"] {
      switch rawArgs {
      case .object(let dict):
        arguments = dict
      case .null:
        arguments = [:]
      default:
        return .failure(
          id: id,
          code: MCPJSONRPCError.invalidParamsCode,
          message: "Invalid params: 'arguments' must be a JSON object."
        )
      }
    } else {
      arguments = [:]
    }

    guard Self.toolDefinitions.contains(where: { $0.name == toolName }) else {
      return .failure(
        id: id,
        code: MCPJSONRPCError.invalidParamsCode,
        message: "Unknown or disallowed MCP tool: \(toolName)"
      )
    }

    let callResult: MCPToolCallResult
    do {
      let jsonText = try await executeTool(name: toolName, arguments: arguments)
      callResult = .ok(jsonText, redact: false)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      callResult = .error(SensitiveTextRedactor.redactSensitiveText(rawDetail))
    }

    let resultValue: JSONValue = .object([
      "content": .array(
        callResult.content.map { item in
          .object([
            "type": .string(item.type),
            "text": .string(item.text),
          ])
        }
      ),
      "isError": .bool(callResult.isError),
    ])
    return .success(id: id, result: resultValue)
  }

  private func executeTool(
    name: String,
    arguments: [String: JSONValue]
  ) async throws -> String {
    switch name {
    case "purept_list_servers":
      try validateAllowedKeys(arguments, allowed: [], toolName: name)
      let servers = service.listServers()
      return try PurePTAutomationService.encodeRedactedJSON(servers)

    case "purept_list_torrents":
      try validateAllowedKeys(
        arguments,
        allowed: [
          "server",
          "tracker",
          "status",
          "has_error",
          "hit_and_run_status",
          "min_size_bytes",
          "max_size_bytes",
          "search",
          "limit",
        ],
        toolName: name
      )
      let server = try parseOptionalString(arguments, key: "server")
      let status = try parseOptionalString(arguments, key: "status")
      if let status, status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw PurePTAutomationError.invalidArguments("Unsupported status filter ''.")
      }
      let hitAndRunStatus = try parseOptionalString(arguments, key: "hit_and_run_status")
      if let hitAndRunStatus,
        hitAndRunStatus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        throw PurePTAutomationError.invalidArguments("Unsupported H&R status filter ''.")
      }
      let minSize = try parseOptionalInt64(arguments, key: "min_size_bytes", min: 0)
      let maxSize = try parseOptionalInt64(arguments, key: "max_size_bytes", min: 0)
      if let minSize, let maxSize, minSize > maxSize {
        throw PurePTAutomationError.invalidArguments(
          "'min_size_bytes' cannot exceed 'max_size_bytes'."
        )
      }
      let limit = try parseOptionalInt(arguments, key: "limit", min: 1, max: 500) ?? 100
      let filter = TorrentListFilter(
        tracker: try parseOptionalString(arguments, key: "tracker"),
        status: status,
        hasError: try parseOptionalBool(arguments, key: "has_error"),
        hitAndRunStatus: hitAndRunStatus,
        minSizeBytes: minSize,
        maxSizeBytes: maxSize,
        search: try parseOptionalString(arguments, key: "search"),
        limit: limit
      )
      let report = try await service.listTorrents(server: server, filter: filter)
      return try PurePTAutomationService.encodeRedactedJSON(report)

    case "purept_diagnose_errors":
      try validateAllowedKeys(
        arguments,
        allowed: ["server", "torrent_ids", "locale"],
        toolName: name
      )
      let server = try parseOptionalString(arguments, key: "server")
      let ids = try parseStringArray(arguments["torrent_ids"], fieldName: "torrent_ids")
      let locale = try parseOptionalString(arguments, key: "locale") ?? L10n.currentLocale
      let report = try await service.diagnoseErrors(
        server: server,
        torrentIDs: ids,
        locale: locale
      )
      return try PurePTAutomationService.encodeRedactedJSON(report)

    case "purept_find_reclaimable_seeds":
      try validateAllowedKeys(
        arguments,
        allowed: [
          "server",
          "min_inactive_days",
          "min_size_bytes",
          "min_seeders",
          "include_unknown_seeder_count",
          "min_ratio",
          "tracker",
          "sort_by",
          "ascending",
          "limit",
        ],
        toolName: name
      )
      let server = try parseOptionalString(arguments, key: "server")
      let sortOption: ReclaimSortOption
      if let rawSort = try parseOptionalString(arguments, key: "sort_by") {
        let normalizedSort = rawSort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let parsed = ReclaimSortOption(rawValue: normalizedSort) else {
          throw PurePTAutomationError.invalidArguments("Unsupported sort_by '\(rawSort)'.")
        }
        sortOption = parsed
      } else {
        sortOption = .score
      }

      let criteria = ReclaimCriteria(
        minInactiveDays: try parseOptionalInt(arguments, key: "min_inactive_days", min: 0)
          ?? ReclaimCriteria.defaultMinInactiveDays,
        minSizeBytes: try parseOptionalInt64(arguments, key: "min_size_bytes", min: 0)
          ?? ReclaimCriteria.defaultMinSizeBytes,
        minSeeders: try parseOptionalInt(arguments, key: "min_seeders", min: 0)
          ?? ReclaimCriteria.defaultMinSeeders,
        includeUnknownSeederCount: try parseOptionalBool(
          arguments,
          key: "include_unknown_seeder_count"
        ) ?? false,
        minRatio: try parseOptionalDouble(arguments, key: "min_ratio", min: 0)
          ?? ReclaimCriteria.defaultMinRatio,
        trackerHostFilter: try parseOptionalString(arguments, key: "tracker")
      )
      let ascending = try parseOptionalBool(arguments, key: "ascending") ?? false
      let limit = try parseOptionalInt(arguments, key: "limit", min: 1, max: 500) ?? 50
      let report = try await service.findReclaimableSeeds(
        server: server,
        criteria: criteria,
        sortBy: sortOption,
        ascending: ascending,
        limit: limit
      )
      return try PurePTAutomationService.encodeRedactedJSON(report)

    case "purept_reannounce":
      try validateAllowedKeys(
        arguments,
        allowed: ["server", "torrent_ids", "errors_only"],
        toolName: name
      )
      let server = try parseOptionalString(arguments, key: "server")
      let ids = try parseStringArray(arguments["torrent_ids"], fieldName: "torrent_ids")
      let errorsOnly = try parseOptionalBool(arguments, key: "errors_only") ?? false
      let result = try await service.reannounce(
        server: server,
        torrentIDs: ids,
        errorsOnly: errorsOnly
      )
      return try PurePTAutomationService.encodeRedactedJSON(result)

    case "purept_toggle_turtle_mode":
      try validateAllowedKeys(
        arguments,
        allowed: ["server", "action"],
        toolName: name
      )
      let server = try parseOptionalString(arguments, key: "server")
      let action: AutomationTurtleAction
      if let rawAction = try parseOptionalString(arguments, key: "action") {
        guard let parsed = AutomationTurtleAction(rawValue: rawAction.lowercased()) else {
          throw PurePTAutomationError.invalidArguments(
            "Unsupported turtle action '\(rawAction)'. Expected enable, disable, or toggle."
          )
        }
        action = parsed
      } else {
        action = .toggle
      }
      let result = try await service.setTurtleMode(server: server, action: action)
      return try PurePTAutomationService.encodeRedactedJSON(result)

    case "purept_pause_torrents":
      try validateAllowedKeys(
        arguments,
        allowed: ["server", "torrent_ids", "pause_all", "include_protected"],
        toolName: name
      )
      let server = try parseOptionalString(arguments, key: "server")
      let ids = try parseStringArray(arguments["torrent_ids"], fieldName: "torrent_ids")
      let pauseAll = try parseOptionalBool(arguments, key: "pause_all") ?? false
      let includeProtected = try parseOptionalBool(arguments, key: "include_protected") ?? false
      let result = try await service.pauseTorrents(
        server: server,
        torrentIDs: ids,
        pauseAll: pauseAll,
        includeProtected: includeProtected
      )
      return try PurePTAutomationService.encodeRedactedJSON(result)

    default:
      throw PurePTAutomationError.invalidArguments("Unsupported tool: \(name)")
    }
  }

  private func validateAllowedKeys(
    _ arguments: [String: JSONValue],
    allowed: Set<String>,
    toolName: String
  ) throws {
    for key in arguments.keys.sorted() where !allowed.contains(key) {
      throw PurePTAutomationError.invalidArguments(
        "Unexpected argument '\(key)' for '\(toolName)'."
      )
    }
  }

  private func parseOptionalString(
    _ arguments: [String: JSONValue],
    key: String
  ) throws -> String? {
    guard let value = arguments[key] else { return nil }
    if case .null = value { return nil }
    guard let str = value.stringValue else {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be a string.")
    }
    return str
  }

  private func parseOptionalBool(
    _ arguments: [String: JSONValue],
    key: String
  ) throws -> Bool? {
    guard let value = arguments[key] else { return nil }
    if case .null = value { return nil }
    guard let flag = value.boolValue else {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be a boolean.")
    }
    return flag
  }

  private func parseOptionalInt(
    _ arguments: [String: JSONValue],
    key: String,
    min minValue: Int? = nil,
    max maxValue: Int? = nil
  ) throws -> Int? {
    guard let value = arguments[key] else { return nil }
    if case .null = value { return nil }
    guard let parsed = value.intValue else {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be an integer.")
    }
    if let minValue, parsed < minValue {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be at least \(minValue).")
    }
    if let maxValue, parsed > maxValue {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be at most \(maxValue).")
    }
    return parsed
  }

  private func parseOptionalInt64(
    _ arguments: [String: JSONValue],
    key: String,
    min minValue: Int64? = nil
  ) throws -> Int64? {
    guard let value = arguments[key] else { return nil }
    if case .null = value { return nil }
    guard let parsed = value.intValue else {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be an integer.")
    }
    let int64Val = Int64(parsed)
    if let minValue, int64Val < minValue {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be at least \(minValue).")
    }
    return int64Val
  }

  private func parseOptionalDouble(
    _ arguments: [String: JSONValue],
    key: String,
    min minValue: Double? = nil
  ) throws -> Double? {
    guard let value = arguments[key] else { return nil }
    if case .null = value { return nil }
    guard let parsed = value.doubleValue else {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be a finite number.")
    }
    if let minValue, parsed < minValue {
      throw PurePTAutomationError.invalidArguments("'\(key)' must be at least \(minValue).")
    }
    return parsed
  }

  private func parseStringArray(
    _ value: JSONValue?,
    fieldName: String
  ) throws -> [String]? {
    guard let value else { return nil }
    if case .null = value { return nil }
    guard let items = value.arrayValue else {
      throw PurePTAutomationError.invalidArguments("'\(fieldName)' must be an array of strings.")
    }
    var result: [String] = []
    for item in items {
      guard let str = item.stringValue else {
        throw PurePTAutomationError.invalidArguments("'\(fieldName)' elements must be strings.")
      }
      result.append(str)
    }
    return result
  }

  private func toJSONValue<T: Encodable>(_ value: T) throws -> JSONValue {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.nonConformingFloatEncodingStrategy = .convertToString(
      positiveInfinity: "Infinity",
      negativeInfinity: "-Infinity",
      nan: "NaN"
    )
    let data = try encoder.encode(value)
    return try JSONDecoder().decode(JSONValue.self, from: data)
  }

  private func encodeResponse(_ response: MCPJSONRPCResponse) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.nonConformingFloatEncodingStrategy = .convertToString(
      positiveInfinity: "Infinity",
      negativeInfinity: "-Infinity",
      nan: "NaN"
    )
    do {
      let data = try encoder.encode(response)
      return String(decoding: data, as: UTF8.self)
    } catch {
      return "{\"error\":{\"code\":-32603,\"message\":\"Internal serialization error\"},"
        + "\"id\":null,\"jsonrpc\":\"2.0\"}"
    }
  }
}
