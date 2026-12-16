import Foundation

/// Zero-dependency recursive JSON value representation for MCP JSON-RPC 2.0 payloads.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
  /// JSON `null`.
  case null
  /// JSON boolean.
  case bool(Bool)
  /// JSON integer.
  case int(Int)
  /// JSON floating-point number.
  case double(Double)
  /// JSON string.
  case string(String)
  /// JSON array.
  case array([JSONValue])
  /// JSON object.
  case object([String: JSONValue])

  /// Decodes any JSON value.
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let boolValue = try? container.decode(Bool.self) {
      self = .bool(boolValue)
    } else if let intValue = try? container.decode(Int.self) {
      self = .int(intValue)
    } else if let doubleValue = try? container.decode(Double.self) {
      self = .double(doubleValue)
    } else if let stringValue = try? container.decode(String.self) {
      self = .string(stringValue)
    } else if let arrayValue = try? container.decode([JSONValue].self) {
      self = .array(arrayValue)
    } else if let objectValue = try? container.decode([String: JSONValue].self) {
      self = .object(objectValue)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Unsupported JSON value."
      )
    }
  }

  /// Encodes the JSON value.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null:
      try container.encodeNil()
    case .bool(let value):
      try container.encode(value)
    case .int(let value):
      try container.encode(value)
    case .double(let value):
      try container.encode(value.isFinite ? value : 0)
    case .string(let value):
      try container.encode(value)
    case .array(let value):
      try container.encode(value)
    case .object(let value):
      try container.encode(value)
    }
  }

  /// Extracts string value when `.string`.
  public var stringValue: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  /// Extracts boolean value when `.bool`.
  public var boolValue: Bool? {
    if case .bool(let value) = self { return value }
    return nil
  }

  /// Extracts integer value when `.int` or integral `.double`.
  public var intValue: Int? {
    switch self {
    case .int(let value):
      return value
    case .double(let value):
      guard value.isFinite else { return nil }
      return Int(exactly: value)
    default:
      return nil
    }
  }

  /// Extracts double value when `.double` or `.int`.
  public var doubleValue: Double? {
    switch self {
    case .double(let value):
      return value.isFinite ? value : nil
    case .int(let value):
      return Double(value)
    default:
      return nil
    }
  }

  /// Extracts array value when `.array`.
  public var arrayValue: [JSONValue]? {
    if case .array(let value) = self { return value }
    return nil
  }

  /// Extracts object dictionary when `.object`.
  public var objectValue: [String: JSONValue]? {
    if case .object(let value) = self { return value }
    return nil
  }

  /// Recursively redacts string keys and values in this JSON tree without corrupting escaping.
  public func redactingStrings() -> JSONValue {
    switch self {
    case .null, .bool, .int, .double:
      return self
    case .string(let value):
      return .string(SensitiveTextRedactor.redactSensitiveText(value))
    case .array(let items):
      return .array(items.map { $0.redactingStrings() })
    case .object(let dict):
      var redacted: [String: JSONValue] = [:]
      redacted.reserveCapacity(dict.count)
      for key in dict.keys.sorted() {
        guard let value = dict[key] else { continue }
        let redactedKey = SensitiveTextRedactor.redactSensitiveText(key)
        redacted[redactedKey] = value.redactingStrings()
      }
      return .object(redacted)
    }
  }
}

/// JSON-RPC 2.0 request identifier supporting integer or string IDs.
public enum MCPRequestID: Codable, Equatable, Hashable, Sendable {
  /// Integer request ID.
  case int(Int)
  /// String request ID.
  case string(String)

  /// Decodes either an integer or string request ID.
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let intValue = try? container.decode(Int.self) {
      self = .int(intValue)
    } else if let stringValue = try? container.decode(String.self) {
      self = .string(stringValue)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "JSON-RPC id must be an integer or string."
      )
    }
  }

  /// Encodes the request ID.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .int(let value):
      try container.encode(value)
    case .string(let value):
      try container.encode(value)
    }
  }
}

/// JSON-RPC 2.0 error payload returned by MCP servers.
public struct MCPJSONRPCError: Codable, Equatable, Sendable {
  /// Standard JSON-RPC parse error code (`-32700`).
  public static let parseFailureCode = -32700
  /// Standard JSON-RPC invalid request code (`-32600`).
  public static let invalidRequestCode = -32600
  /// Standard JSON-RPC method not found code (`-32601`).
  public static let methodNotFoundCode = -32601
  /// Standard JSON-RPC invalid params code (`-32602`).
  public static let invalidParamsCode = -32602
  /// Standard JSON-RPC internal error code (`-32603`).
  public static let internalFailureCode = -32603

  /// JSON-RPC numeric error code.
  public let code: Int
  /// Redacted error message.
  public let message: String

  /// Creates an `MCPJSONRPCError` with message redaction.
  public init(code: Int, message: String) {
    self.code = code
    self.message = SensitiveTextRedactor.redactSensitiveText(message)
  }
}

/// Incoming JSON-RPC 2.0 request or notification frame.
public struct MCPJSONRPCRequest: Codable, Equatable, Sendable {
  /// JSON-RPC protocol version string required by the server.
  public let jsonrpc: String
  /// Request identifier, or `nil` for notifications.
  public let id: MCPRequestID?
  /// Method name.
  public let method: String
  /// Optional structured parameters object.
  public let params: [String: JSONValue]?

  /// Creates an `MCPJSONRPCRequest`.
  public init(
    jsonrpc: String = "2.0",
    id: MCPRequestID? = nil,
    method: String,
    params: [String: JSONValue]? = nil
  ) {
    self.jsonrpc = jsonrpc
    self.id = id
    self.method = method
    self.params = params
  }
}

/// Outgoing JSON-RPC 2.0 response frame.
public struct MCPJSONRPCResponse: Codable, Equatable, Sendable {
  /// JSON-RPC protocol version string emitted in responses.
  public let jsonrpc: String
  /// Matching request identifier, or `nil` on parse errors.
  public let id: MCPRequestID?
  /// Success result payload, if present.
  public let result: JSONValue?
  /// Error payload, if present.
  public let error: MCPJSONRPCError?

  private enum CodingKeys: String, CodingKey {
    case jsonrpc, id, result, error
  }

  /// Creates an `MCPJSONRPCResponse`.
  public init(
    jsonrpc: String = "2.0",
    id: MCPRequestID?,
    result: JSONValue?,
    error: MCPJSONRPCError?
  ) {
    self.jsonrpc = jsonrpc
    self.id = id
    self.result = result
    self.error = error
  }

  /// Encodes the JSON-RPC response, always preserving `"id": null` when `id` is `nil`.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(jsonrpc, forKey: .jsonrpc)
    if let id {
      try container.encode(id, forKey: .id)
    } else {
      try container.encodeNil(forKey: .id)
    }
    try container.encodeIfPresent(result, forKey: .result)
    try container.encodeIfPresent(error, forKey: .error)
  }

  /// Creates a success response.
  public static func success(id: MCPRequestID?, result: JSONValue) -> MCPJSONRPCResponse {
    MCPJSONRPCResponse(jsonrpc: "2.0", id: id, result: result, error: nil)
  }

  /// Creates an error response.
  public static func failure(
    id: MCPRequestID?,
    code: Int,
    message: String
  ) -> MCPJSONRPCResponse {
    MCPJSONRPCResponse(
      jsonrpc: "2.0",
      id: id,
      result: nil,
      error: MCPJSONRPCError(code: code, message: message)
    )
  }
}

/// MCP behavioral hints describing whether a tool is read-only or destructive.
public struct MCPToolAnnotations: Codable, Equatable, Sendable {
  /// Whether the tool only reads state without side effects.
  public let readOnlyHint: Bool
  /// Whether the tool can perform destructive operations.
  public let destructiveHint: Bool
  /// Whether repeated identical calls have no additional effect.
  public let idempotentHint: Bool

  /// Creates `MCPToolAnnotations`.
  public init(readOnlyHint: Bool, destructiveHint: Bool, idempotentHint: Bool) {
    self.readOnlyHint = readOnlyHint
    self.destructiveHint = destructiveHint
    self.idempotentHint = idempotentHint
  }
}

/// MCP tool catalog entry advertised by `tools/list`.
public struct MCPToolDefinition: Codable, Equatable, Sendable {
  /// Unique MCP tool identifier.
  public let name: String
  /// Human-readable description for AI clients.
  public let description: String
  /// JSON Schema describing accepted parameters.
  public let inputSchema: JSONValue
  /// Safety and idempotency hints.
  public let annotations: MCPToolAnnotations

  /// Creates an `MCPToolDefinition`.
  public init(
    name: String,
    description: String,
    inputSchema: JSONValue,
    annotations: MCPToolAnnotations
  ) {
    self.name = name
    self.description = description
    self.inputSchema = inputSchema
    self.annotations = annotations
  }
}

/// Text content item inside an MCP `tools/call` response.
public struct MCPTextContent: Codable, Equatable, Sendable {
  /// Content item type identifier for text responses.
  public let type: String
  /// Redacted UTF-8 text payload.
  public let text: String

  /// Creates an `MCPTextContent` item with passkey/credential redaction unless already redacted.
  public init(text: String, redact: Bool = true) {
    self.type = "text"
    self.text = redact ? SensitiveTextRedactor.redactSensitiveText(text) : text
  }
}

/// Result payload returned by MCP `tools/call`.
public struct MCPToolCallResult: Codable, Equatable, Sendable {
  /// Content items returned to the client.
  public let content: [MCPTextContent]
  /// Whether the tool call failed.
  public let isError: Bool

  /// Creates a successful `MCPToolCallResult`.
  public static func ok(_ text: String, redact: Bool = true) -> MCPToolCallResult {
    MCPToolCallResult(content: [MCPTextContent(text: text, redact: redact)], isError: false)
  }

  /// Creates an error `MCPToolCallResult`.
  public static func error(_ message: String) -> MCPToolCallResult {
    MCPToolCallResult(content: [MCPTextContent(text: message)], isError: true)
  }
}
