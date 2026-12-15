import Foundation

/// Privacy-safe local Model Context Protocol (MCP) stdio JSON-RPC 2.0 server.
///
/// Exposes exactly 7 read-only and guarded action tools backed by `PurePTAutomationService`.
/// Intentionally omits destructive torrent deletion, raw session mutations, and credential access.
public struct PurePTMCPServer: Sendable {
  /// Advertised MCP server name.
  public static let serverName = "purept-mcp"
  /// Advertised MCP server version.
  public static let serverVersion = "2.0.0"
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

  /// Processes a single JSON-RPC 2.0 request line, returning `nil` for blank lines or
  /// notifications.
  public func handleLine(_ rawLine: String) async -> String? {
    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return nil
    }

    let request: MCPJSONRPCRequest
    do {
      request = try JSONDecoder().decode(MCPJSONRPCRequest.self, from: Data(trimmed.utf8))
    } catch {
      return encodeResponse(
        .failure(
          id: nil,
          code: MCPJSONRPCError.parseFailureCode,
          message: "Parse error: invalid JSON-RPC 2.0 frame."
        )
      )
    }

    guard request.jsonrpc == "2.0" else {
      guard request.id != nil else { return nil }
      return encodeResponse(
        .failure(
          id: request.id,
          code: MCPJSONRPCError.invalidRequestCode,
          message: "Invalid Request: jsonrpc must be '2.0'."
        )
      )
    }

    // Notifications omit `id` and must produce zero stdout response bytes.
    guard let requestID = request.id else {
      return nil
    }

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
      guard let dict = rawArgs.objectValue else {
        return .failure(
          id: id,
          code: MCPJSONRPCError.invalidParamsCode,
          message: "Invalid params: 'arguments' must be a JSON object."
        )
      }
      arguments = dict
    } else {
      arguments = [:]
    }

    guard Self.toolDefinitions.contains(where: { $0.name == toolName }) else {
      return .failure(
        id: id,
        code: MCPJSONRPCError.methodNotFoundCode,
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

    do {
      return .success(id: id, result: try toJSONValue(callResult))
    } catch {
      return .failure(
        id: id,
        code: MCPJSONRPCError.internalFailureCode,
        message: "Failed to serialize tool call result."
      )
    }
  }

  private func executeTool(
    name: String,
    arguments: [String: JSONValue]
  ) async throws -> String {
    let server = arguments["server"]?.stringValue

    switch name {
    case "purept_list_servers":
      let servers = service.listServers()
      return try PurePTAutomationService.encodeRedactedJSON(servers)

    case "purept_list_torrents":
      let filter = TorrentListFilter(
        tracker: arguments["tracker"]?.stringValue,
        status: arguments["status"]?.stringValue,
        hasError: arguments["has_error"]?.boolValue,
        hitAndRunStatus: arguments["hit_and_run_status"]?.stringValue,
        minSizeBytes: arguments["min_size_bytes"]?.intValue.map { Int64(max(0, $0)) },
        maxSizeBytes: arguments["max_size_bytes"]?.intValue.map { Int64(max(0, $0)) },
        search: arguments["search"]?.stringValue,
        limit: arguments["limit"]?.intValue ?? 100
      )
      let report = try await service.listTorrents(server: server, filter: filter)
      return try PurePTAutomationService.encodeRedactedJSON(report)

    case "purept_diagnose_errors":
      let ids = try parseStringArray(arguments["torrent_ids"], fieldName: "torrent_ids")
      let locale = arguments["locale"]?.stringValue ?? L10n.currentLocale
      let report = try await service.diagnoseErrors(
        server: server,
        torrentIDs: ids,
        locale: locale
      )
      return try PurePTAutomationService.encodeRedactedJSON(report)

    case "purept_find_reclaimable_seeds":
      let sortOption: ReclaimSortOption
      if let rawSort = arguments["sort_by"]?.stringValue {
        guard let parsed = ReclaimSortOption(rawValue: rawSort) else {
          throw PurePTAutomationError.invalidArguments("Unsupported sort_by '\(rawSort)'.")
        }
        sortOption = parsed
      } else {
        sortOption = .score
      }

      let criteria = ReclaimCriteria(
        minInactiveDays: arguments["min_inactive_days"]?.intValue
          ?? ReclaimCriteria.defaultMinInactiveDays,
        minSizeBytes: arguments["min_size_bytes"]?.intValue.map { Int64(max(0, $0)) }
          ?? ReclaimCriteria.defaultMinSizeBytes,
        minSeeders: arguments["min_seeders"]?.intValue ?? ReclaimCriteria.defaultMinSeeders,
        includeUnknownSeederCount: arguments["include_unknown_seeder_count"]?.boolValue ?? false,
        minRatio: arguments["min_ratio"]?.doubleValue ?? ReclaimCriteria.defaultMinRatio,
        trackerHostFilter: arguments["tracker"]?.stringValue
      )
      let ascending = arguments["ascending"]?.boolValue ?? false
      let limit = arguments["limit"]?.intValue ?? 50
      let report = try await service.findReclaimableSeeds(
        server: server,
        criteria: criteria,
        sortBy: sortOption,
        ascending: ascending,
        limit: limit
      )
      return try PurePTAutomationService.encodeRedactedJSON(report)

    case "purept_reannounce":
      let ids = try parseStringArray(arguments["torrent_ids"], fieldName: "torrent_ids")
      let errorsOnly = arguments["errors_only"]?.boolValue ?? false
      let result = try await service.reannounce(
        server: server,
        torrentIDs: ids,
        errorsOnly: errorsOnly
      )
      return try PurePTAutomationService.encodeRedactedJSON(result)

    case "purept_toggle_turtle_mode":
      let action: AutomationTurtleAction
      if let rawAction = arguments["action"]?.stringValue {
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
      let ids = try parseStringArray(arguments["torrent_ids"], fieldName: "torrent_ids")
      let pauseAll = arguments["pause_all"]?.boolValue ?? false
      let includeProtected = arguments["include_protected"]?.boolValue ?? false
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

  private func parseStringArray(
    _ value: JSONValue?,
    fieldName: String
  ) throws -> [String]? {
    guard let value else { return nil }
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
