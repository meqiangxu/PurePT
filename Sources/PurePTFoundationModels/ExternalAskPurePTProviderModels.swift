import CryptoKit
import Foundation
import PurePTCore

/// Supported opt-in external model provider protocols for Ask PurePT.
public enum AskPurePTExternalProviderKind: String, Codable, CaseIterable, Identifiable, Hashable,
  Sendable
{
  /// Self-hosted Ollama chat endpoint (`/api/chat`).
  case ollama
  /// OpenAI-compatible chat completions endpoint (`/v1/chat/completions`).
  case openAICompatible = "openai_compatible"

  /// Stable identifier for SwiftUI and persistence.
  public var id: String { rawValue }

  /// Human-readable name describing the provider protocol.
  public var displayName: String {
    switch self {
    case .ollama:
      return "Ollama"
    case .openAICompatible:
      return "OpenAI-Compatible"
    }
  }

  /// Whether this provider protocol requires a Keychain-stored API key.
  public var requiresAPIKey: Bool {
    switch self {
    case .ollama:
      return false
    case .openAICompatible:
      return true
    }
  }

  /// Suggested default endpoint URL shown when configuring the provider.
  public var defaultEndpointURLString: String {
    switch self {
    case .ollama:
      return "http://localhost:11434"
    case .openAICompatible:
      return "https://api.openai.com/v1"
    }
  }

  /// Legacy Keychain account key retained for cleanup during disconnect and redaction.
  public var credentialStorageKey: String {
    "external-ai-provider:\(rawValue)"
  }

  /// Origin-bound Keychain account key isolating stored secrets per `(kind, origin)`.
  public func credentialStorageKey(forOrigin endpointOrigin: String?) -> String {
    guard let origin = endpointOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
      !origin.isEmpty
    else {
      return credentialStorageKey
    }
    let digest = SHA256.hash(data: Data(origin.lowercased().utf8))
    let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    return "external-ai-provider:\(rawValue):\(hex)"
  }

  /// Explains potential charges associated with sending requests to this provider.
  public func billingNotice(locale: String = "en") -> String {
    let isChinese = locale.lowercased().hasPrefix("zh")
    switch self {
    case .ollama:
      return isChinese
        ? "请求仅发送到您配置的 Ollama 地址，无 PurePT 订阅费用，但可能产生本地或云主机成本。"
        : "Requests go only to your configured Ollama endpoint. No PurePT fee applies, "
          + "though hosting costs may apply."
    case .openAICompatible:
      return isChinese
        ? "请求将发送到您配置的第三方服务，可能按该提供商的 API 计费标准产生费用。"
        : "Requests go to your configured third-party endpoint and may incur API charges "
          + "billed directly by that provider."
    }
  }
}

/// Non-secret configuration for an opt-in external Ask PurePT model provider.
public struct AskPurePTExternalProviderConfiguration: Codable, Equatable, Hashable, Sendable {
  /// Default request timeout in seconds for external model requests.
  public static let defaultTimeoutSeconds: TimeInterval = 30
  /// Minimum allowed request timeout in seconds.
  public static let minTimeoutSeconds: TimeInterval = 5
  /// Maximum allowed request timeout in seconds.
  public static let maxTimeoutSeconds: TimeInterval = 120

  /// Whether external provider sharing is opted in; always false by default.
  public var isEnabled: Bool
  /// Selected provider protocol format.
  public var kind: AskPurePTExternalProviderKind
  /// Explicit user-configured base endpoint URL; never silently substituted.
  public var endpointURLString: String
  /// Explicit model identifier requested from the provider.
  public var modelName: String
  /// Optional human-readable label for preview and destination banners.
  public var displayName: String
  /// Per-request timeout in seconds, clamped to safe bounds.
  public var requestTimeoutSeconds: TimeInterval

  /// Creates an opt-in external provider configuration defaulting to disabled.
  public init(
    isEnabled: Bool = false,
    kind: AskPurePTExternalProviderKind = .ollama,
    endpointURLString: String = "",
    modelName: String = "",
    displayName: String = "",
    requestTimeoutSeconds: TimeInterval = defaultTimeoutSeconds
  ) {
    self.isEnabled = isEnabled
    self.kind = kind
    self.endpointURLString = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    self.modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
    self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    self.requestTimeoutSeconds = Self.clampTimeout(requestTimeoutSeconds)
  }

  /// Default disabled configuration with zero pre-configured external calls.
  public static let disabledDefault = AskPurePTExternalProviderConfiguration(isEnabled: false)

  /// Clamps a timeout value to finite safe bounds.
  public static func clampTimeout(_ raw: TimeInterval) -> TimeInterval {
    guard raw.isFinite else { return defaultTimeoutSeconds }
    return min(max(raw, minTimeoutSeconds), maxTimeoutSeconds)
  }

  /// Returns true when the host refers strictly to the local loopback interface.
  public static func isLoopbackHost(_ host: String) -> Bool {
    let normalized =
      host
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      .lowercased()
    return normalized == "localhost"
      || normalized == "127.0.0.1"
      || normalized == "::1"
      || normalized == "0:0:0:0:0:0:0:1"
  }

  /// Returns true when `rawURL` contains embedded userinfo, query, or fragment components.
  public static func containsUnsafeURLComponents(_ rawURL: String) -> Bool {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if trimmed.contains("?") || trimmed.contains("#") || trimmed.contains("@") {
      return true
    }
    guard let components = URLComponents(string: trimmed) else {
      return false
    }
    return components.user != nil
      || components.password != nil
      || components.query != nil
      || components.fragment != nil
  }

  /// Effective display label shown to the user before approving external sharing.
  public var effectiveDisplayName: String {
    let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? kind.displayName : trimmed
  }

  /// Normalized `scheme://host[:port]` origin string used to bind API keys to one host.
  public var normalizedOrigin: String? {
    guard let url = try? validatedEndpointURL(),
      let scheme = url.scheme?.lowercased(),
      let host = url.host?.lowercased(),
      !host.isEmpty
    else {
      return nil
    }
    if let port = url.port {
      return "\(scheme)://\(host):\(port)"
    }
    return "\(scheme)://\(host)"
  }

  /// Validated base endpoint URL rejecting missing hosts, invalid schemes, or embedded secrets.
  public func validatedEndpointURL() throws -> URL {
    let trimmed = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw AskPurePTExternalProviderError.invalidEndpoint(reason: "Endpoint URL is empty.")
    }
    guard let components = URLComponents(string: trimmed),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = components.host,
      !host.isEmpty
    else {
      throw AskPurePTExternalProviderError.invalidEndpoint(
        reason: "Endpoint URL must use http or https with an explicit host."
      )
    }
    if components.user != nil || components.password != nil {
      throw AskPurePTExternalProviderError.invalidEndpoint(
        reason: "Do not embed credentials inside the endpoint URL. Store API keys in Keychain."
      )
    }
    if components.query != nil || components.fragment != nil {
      throw AskPurePTExternalProviderError.invalidEndpoint(
        reason: "Endpoint URL must not include query parameters or fragments."
      )
    }
    guard let url = components.url else {
      throw AskPurePTExternalProviderError.invalidEndpoint(reason: "Endpoint URL is malformed.")
    }
    return url
  }

  /// Validated non-empty model name.
  public func validatedModelName() throws -> String {
    let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw AskPurePTExternalProviderError.missingModelName
    }
    return trimmed
  }

  /// Resolves the explicit external destination used for preview and approval binding.
  public func destination() throws -> AskPurePTDestination {
    let url = try validatedEndpointURL()
    let host = Self.formatHostLabel(from: url)
    return .external(
      providerID: kind.rawValue,
      displayName: effectiveDisplayName,
      endpointHost: host
    )
  }

  /// Redacted scheme, host, and path summary safe for UI display and logs.
  public var redactedEndpointLabel: String {
    guard let url = try? validatedEndpointURL(),
      let scheme = url.scheme?.lowercased()
    else {
      let trimmed = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? "" : SensitiveTextRedactor.redactSensitiveText(trimmed)
    }
    let hostLabel = Self.formatHostLabel(from: url)
    let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !rawPath.isEmpty else {
      return "\(scheme)://\(hostLabel)"
    }
    let redactedURL = SensitiveTextRedactor.redactTrackerURL("\(scheme)://\(hostLabel)/\(rawPath)")
    return SensitiveTextRedactor.redactSensitiveText(redactedURL)
  }

  /// Returns true when both configurations point to the exact same provider, endpoint, and model.
  public func matchesTarget(of other: AskPurePTExternalProviderConfiguration) -> Bool {
    kind == other.kind
      && endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        == other.endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
      && modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        == other.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func formatHostLabel(from url: URL) -> String {
    let host = url.host ?? ""
    if let port = url.port {
      return "\(host):\(port)"
    }
    return host
  }
}

/// Errors emitted by opt-in external Ask PurePT provider adapters and stores.
public enum AskPurePTExternalProviderError: LocalizedError, Equatable, Sendable {
  /// External provider is disabled in settings.
  case providerDisabled
  /// Configured endpoint URL failed validation.
  case invalidEndpoint(reason: String)
  /// Model identifier was not provided.
  case missingModelName
  /// Required API key was not found in Keychain.
  case missingAPIKey
  /// Provider rejected the API key with HTTP 401 or 403.
  case invalidAPIKey
  /// Provider rate-limited the request with HTTP 429.
  case rateLimited(retryAfterSeconds: Int?)
  /// Provider endpoint could not be reached or returned an error status.
  case endpointUnavailable(statusCode: Int?)
  /// Provider returned an incomplete, empty, or malformed reply.
  case interruptedReply
  /// Provider request exceeded the configured timeout.
  case timedOut
  /// Provider request was cancelled by the user or calling task.
  case cancelled
  /// Keychain credential storage failed with a redacted reason.
  case credentialStoreFailure(String)
  /// Active provider endpoint or model changed after the preview was generated.
  case configurationMismatch
  /// External sharing approval expired before transmission.
  case approvalExpired
  /// External sharing approval was already consumed.
  case approvalAlreadyUsed
  /// Payload digest no longer matches the approved preview.
  case payloadMismatch
  /// Authorized server access was revoked before or during the request.
  case accessRevoked
  /// Transport layer failed with a redacted diagnostic reason.
  case transportFailure(reason: String)

  /// Redacted, user-facing description without exposing API keys or URL secrets.
  public var errorDescription: String? {
    let raw: String
    switch self {
    case .providerDisabled:
      raw = "External model provider is disabled."
    case .invalidEndpoint(let reason):
      raw = "Invalid provider endpoint: \(reason)"
    case .missingModelName:
      raw = "Select or enter a model name before connecting."
    case .missingAPIKey:
      raw = "An API key is required for this provider. Save one in Keychain first."
    case .invalidAPIKey:
      raw = "The provider rejected the API key (HTTP 401/403). Update or remove it in Keychain."
    case .rateLimited(let retryAfter):
      if let retryAfter, retryAfter > 0 {
        raw = "The provider rate-limited this request. Retry after \(retryAfter)s."
      } else {
        raw = "The provider rate-limited this request (HTTP 429). Try again later."
      }
    case .endpointUnavailable(let statusCode):
      if let statusCode {
        raw = "The provider endpoint returned HTTP \(statusCode)."
      } else {
        raw = "The provider endpoint is unreachable or offline."
      }
    case .interruptedReply:
      raw = "The provider reply was incomplete or interrupted before finishing."
    case .timedOut:
      raw = "The provider request timed out before returning a reply."
    case .cancelled:
      raw = "The provider request was cancelled."
    case .credentialStoreFailure(let reason):
      raw = "Keychain credential operation failed: \(reason)"
    case .configurationMismatch:
      raw = "The provider endpoint or model changed. Review and approve a new preview first."
    case .approvalExpired:
      raw = "External sharing approval expired. Review and approve a new preview."
    case .approvalAlreadyUsed:
      raw = "External sharing approval was already used. Approve a new preview to share again."
    case .payloadMismatch:
      raw = "The minimized payload changed after approval. Review a new preview first."
    case .accessRevoked:
      raw = "Access to the requested server was revoked."
    case .transportFailure(let reason):
      raw = "External provider request failed: \(reason)"
    }
    return AskPurePTTextSanitizer.sanitizeLogText(raw)
  }
}

/// Outgoing HTTP request constructed by an external Ask PurePT provider adapter.
public struct AskPurePTExternalHTTPRequest: Equatable, Sendable {
  /// Target URL resolved strictly from the explicit user configuration.
  public let url: URL
  /// HTTP method (typically `POST`).
  public let method: String
  /// HTTP request headers (including sensitive `Authorization` never logged).
  public let headers: [String: String]
  /// Minimized JSON request body.
  public let body: Data
  /// Timeout interval in seconds.
  public let timeoutSeconds: TimeInterval

  /// Creates an outgoing HTTP request envelope.
  public init(
    url: URL,
    method: String = "POST",
    headers: [String: String],
    body: Data,
    timeoutSeconds: TimeInterval
  ) {
    self.url = url
    self.method = method
    self.headers = headers
    self.body = body
    self.timeoutSeconds = AskPurePTExternalProviderConfiguration.clampTimeout(timeoutSeconds)
  }
}

/// HTTP response returned by an external Ask PurePT provider transport.
public struct AskPurePTExternalHTTPResponse: Equatable, Sendable {
  /// HTTP status code returned by the provider.
  public let statusCode: Int
  /// Lowercased or raw HTTP response headers.
  public let headers: [String: String]
  /// Raw response body data.
  public let body: Data

  /// Creates an HTTP response envelope.
  public init(statusCode: Int, headers: [String: String] = [:], body: Data) {
    self.statusCode = statusCode
    self.headers = headers
    self.body = body
  }

  /// Looks up a response header value case-insensitively.
  public func headerValue(for name: String) -> String? {
    let target = name.lowercased()
    return headers.first { $0.key.lowercased() == target }?.value
  }
}

/// Injectable HTTP transport protocol for external Ask PurePT provider adapters.
public protocol AskPurePTExternalHTTPTransport: Sendable {
  /// Executes an HTTP request and returns the raw status, headers, and body.
  func perform(
    _ request: AskPurePTExternalHTTPRequest
  ) async throws -> AskPurePTExternalHTTPResponse
}

/// Per-task delegate refusing all HTTP redirects to enforce the explicit-endpoint invariant.
private final class RedirectBlockingTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

/// Default ephemeral `URLSession` transport with cookies, caching, and redirects disabled.
public final class URLSessionExternalHTTPTransport: AskPurePTExternalHTTPTransport, Sendable {
  private let session: URLSession

  /// Creates a transport backed by an isolated ephemeral `URLSession`.
  public init(sessionConfiguration: URLSessionConfiguration? = nil) {
    let configuration =
      sessionConfiguration.map { $0.copy() as? URLSessionConfiguration ?? .ephemeral }
      ?? .ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.waitsForConnectivity = false
    self.session = URLSession(configuration: configuration)
  }

  /// Performs the HTTP request with explicit timeout, cancellation, and redirect blocking.
  public func perform(
    _ request: AskPurePTExternalHTTPRequest
  ) async throws -> AskPurePTExternalHTTPResponse {
    try Task.checkCancellation()
    var urlRequest = URLRequest(url: request.url)
    urlRequest.httpMethod = request.method
    urlRequest.httpBody = request.body
    urlRequest.timeoutInterval = request.timeoutSeconds
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    urlRequest.httpShouldHandleCookies = false
    for (header, value) in request.headers {
      urlRequest.setValue(value, forHTTPHeaderField: header)
    }

    let redirectBlocker = RedirectBlockingTaskDelegate()
    do {
      let (data, response) = try await session.data(for: urlRequest, delegate: redirectBlocker)
      guard let httpResponse = response as? HTTPURLResponse else {
        throw AskPurePTExternalProviderError.interruptedReply
      }
      var headers: [String: String] = [:]
      for (key, value) in httpResponse.allHeaderFields {
        if let keyString = key as? String, let valueString = value as? String {
          headers[keyString] = valueString
        }
      }
      return AskPurePTExternalHTTPResponse(
        statusCode: httpResponse.statusCode,
        headers: headers,
        body: data
      )
    } catch is CancellationError {
      throw AskPurePTExternalProviderError.cancelled
    } catch let error as URLError {
      switch error.code {
      case .cancelled:
        throw AskPurePTExternalProviderError.cancelled
      case .timedOut:
        throw AskPurePTExternalProviderError.timedOut
      case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
        .cannotConnectToHost, .dnsLookupFailed:
        throw AskPurePTExternalProviderError.endpointUnavailable(statusCode: nil)
      default:
        let clean = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
        throw AskPurePTExternalProviderError.transportFailure(reason: clean)
      }
    }
  }
}

/// Offline test-stub transport that never contacts the network.
public struct OfflineStubExternalHTTPTransport: AskPurePTExternalHTTPTransport, Sendable {
  /// Creates an offline stub transport returning `.endpointUnavailable(statusCode: nil)`.
  public init() {}

  /// Always throws `.endpointUnavailable(statusCode: nil)` without issuing any network call.
  public func perform(
    _ request: AskPurePTExternalHTTPRequest
  ) async throws -> AskPurePTExternalHTTPResponse {
    throw AskPurePTExternalProviderError.endpointUnavailable(statusCode: nil)
  }
}

/// Result of a user-initiated synthetic connectivity test against an external provider.
public struct AskPurePTExternalConnectionTestResult: Equatable, Sendable {
  /// Provider protocol tested.
  public let kind: AskPurePTExternalProviderKind
  /// Redacted host tested.
  public let endpointHost: String
  /// Model identifier tested.
  public let modelName: String
  /// Measured round-trip latency in milliseconds.
  public let latencyMilliseconds: Int
  /// Always true to confirm zero user or torrent data was transmitted.
  public let usedSyntheticInputOnly: Bool

  /// Creates a synthetic connection test result.
  public init(
    kind: AskPurePTExternalProviderKind,
    endpointHost: String,
    modelName: String,
    latencyMilliseconds: Int
  ) {
    self.kind = kind
    self.endpointHost = SensitiveTextRedactor.redactSensitiveText(endpointHost)
    self.modelName = SensitiveTextRedactor.redactSensitiveText(modelName)
    self.latencyMilliseconds = max(0, latencyMilliseconds)
    self.usedSyntheticInputOnly = true
  }
}

/// Keychain-backed store isolating external AI provider API keys by provider and endpoint origin.
public final class AskPurePTExternalProviderCredentialStore: Sendable {
  private static let indexStorageKey = "external-ai-provider:key-index:v1"

  private let secretStore: any PushSecretStoring
  private let indexLock = NSLock()

  /// Creates a credential store backed by `KeychainCredentialStore` or a test double.
  public init(
    secretStore: any PushSecretStoring = KeychainCredentialStore(
      service: KeychainCredentialStore.externalAIProviderService
    )
  ) {
    self.secretStore = secretStore
  }

  /// Loads the stored API key for `(provider, endpointOrigin)`, or returns `nil` when absent.
  public func loadAPIKey(
    for provider: AskPurePTExternalProviderKind,
    endpointOrigin: String? = nil
  ) throws -> String? {
    let storageKey = provider.credentialStorageKey(forOrigin: endpointOrigin)
    do {
      let value = try secretStore.loadSecret(forKey: storageKey)
      let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
      return (trimmed?.isEmpty == false) ? trimmed : nil
    } catch {
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
      )
    }
  }

  /// Loads all stored provider API keys across all kinds and origins, failing closed on error.
  public func loadAllAPIKeys() throws -> [String] {
    var keysToCheck = Set(AskPurePTExternalProviderKind.allCases.map(\.credentialStorageKey))
    let indexed = try indexLock.withLock { try loadIndexedStorageKeysLocked() }
    keysToCheck.formUnion(indexed)
    var loaded: [String] = []
    for storageKey in keysToCheck.sorted() {
      do {
        if let value = try secretStore.loadSecret(forKey: storageKey)?
          .trimmingCharacters(in: .whitespacesAndNewlines),
          !value.isEmpty
        {
          loaded.append(value)
        }
      } catch {
        throw AskPurePTExternalProviderError.credentialStoreFailure(
          AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
        )
      }
    }
    return loaded
  }

  /// Saves an API key bound to `(provider, endpointOrigin)`; empty values delete any existing key.
  public func saveAPIKey(
    _ apiKey: String,
    for provider: AskPurePTExternalProviderKind,
    endpointOrigin: String? = nil
  ) throws {
    let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      try removeAPIKey(for: provider, endpointOrigin: endpointOrigin)
      return
    }
    let storageKey = provider.credentialStorageKey(forOrigin: endpointOrigin)
    let didInsertIndex: Bool
    do {
      didInsertIndex = try indexLock.withLock { try recordIndexedStorageKeyLocked(storageKey) }
    } catch {
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(
          error.localizedDescription,
          knownSensitiveValues: [trimmed]
        )
      )
    }
    do {
      try secretStore.saveSecret(trimmed, forKey: storageKey)
    } catch {
      if didInsertIndex {
        try? indexLock.withLock { try removeIndexedStorageKeyLocked(storageKey) }
      }
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(
          error.localizedDescription,
          knownSensitiveValues: [trimmed]
        )
      )
    }
  }

  /// Explicitly replaces the stored API key bound to `(provider, endpointOrigin)`.
  public func replaceAPIKey(
    _ apiKey: String,
    for provider: AskPurePTExternalProviderKind,
    endpointOrigin: String? = nil
  ) throws {
    let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      try removeAPIKey(for: provider, endpointOrigin: endpointOrigin)
      return
    }
    let storageKey = provider.credentialStorageKey(forOrigin: endpointOrigin)
    let didInsertIndex: Bool
    do {
      didInsertIndex = try indexLock.withLock { try recordIndexedStorageKeyLocked(storageKey) }
    } catch {
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(
          error.localizedDescription,
          knownSensitiveValues: [trimmed]
        )
      )
    }
    do {
      try secretStore.replaceSecret(trimmed, forKey: storageKey)
    } catch {
      if didInsertIndex {
        try? indexLock.withLock { try removeIndexedStorageKeyLocked(storageKey) }
      }
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(
          error.localizedDescription,
          knownSensitiveValues: [trimmed]
        )
      )
    }
  }

  /// Removes any stored API key for `(provider, endpointOrigin)` from Keychain.
  public func removeAPIKey(
    for provider: AskPurePTExternalProviderKind,
    endpointOrigin: String? = nil
  ) throws {
    let storageKey = provider.credentialStorageKey(forOrigin: endpointOrigin)
    do {
      try secretStore.deleteSecret(forKey: storageKey)
      try indexLock.withLock { try removeIndexedStorageKeyLocked(storageKey) }
    } catch {
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
      )
    }
  }

  /// Removes all stored API keys across all provider kinds and origins.
  public func removeAllAPIKeys() throws {
    let legacyKeys = Set(AskPurePTExternalProviderKind.allCases.map(\.credentialStorageKey))
    var keysToDelete = legacyKeys
    var indexLoaded = false
    var firstError: Error?
    do {
      let indexed = try indexLock.withLock { try loadIndexedStorageKeysLocked() }
      keysToDelete.formUnion(indexed)
      indexLoaded = true
    } catch {
      firstError = error
    }
    var remainingIndexedKeys: Set<String> = []
    for storageKey in keysToDelete.sorted() {
      do {
        try secretStore.deleteSecret(forKey: storageKey)
      } catch {
        firstError = firstError ?? error
        if !legacyKeys.contains(storageKey) {
          remainingIndexedKeys.insert(storageKey)
        }
      }
    }
    if indexLoaded {
      do {
        try indexLock.withLock {
          if remainingIndexedKeys.isEmpty && firstError == nil {
            try secretStore.deleteSecret(forKey: Self.indexStorageKey)
          } else if !remainingIndexedKeys.isEmpty {
            try writeIndexedStorageKeysLocked(remainingIndexedKeys)
          }
        }
      } catch {
        firstError = firstError ?? error
      }
    }
    if let firstError {
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(firstError.localizedDescription)
      )
    }
  }

  /// Returns true when a non-empty API key is currently stored for `(provider, endpointOrigin)`.
  public func hasAPIKey(
    for provider: AskPurePTExternalProviderKind,
    endpointOrigin: String? = nil
  ) -> Bool {
    guard let key = try? loadAPIKey(for: provider, endpointOrigin: endpointOrigin) else {
      return false
    }
    return !key.isEmpty
  }

  private func loadIndexedStorageKeysLocked() throws -> Set<String> {
    do {
      guard let raw = try secretStore.loadSecret(forKey: Self.indexStorageKey),
        let data = raw.data(using: .utf8),
        let list = try? JSONDecoder().decode([String].self, from: data)
      else {
        return []
      }
      return Set(list)
    } catch {
      throw AskPurePTExternalProviderError.credentialStoreFailure(
        AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
      )
    }
  }

  private func writeIndexedStorageKeysLocked(_ keys: Set<String>) throws {
    let data = try JSONEncoder().encode(keys.sorted())
    let encoded = String(decoding: data, as: UTF8.self)
    try secretStore.saveSecret(encoded, forKey: Self.indexStorageKey)
  }

  private func recordIndexedStorageKeyLocked(_ key: String) throws -> Bool {
    var existing = try loadIndexedStorageKeysLocked()
    guard !existing.contains(key) else { return false }
    existing.insert(key)
    try writeIndexedStorageKeysLocked(existing)
    return true
  }

  private func removeIndexedStorageKeyLocked(_ key: String) throws {
    var existing = try loadIndexedStorageKeysLocked()
    guard existing.remove(key) != nil else { return }
    if existing.isEmpty {
      try secretStore.deleteSecret(forKey: Self.indexStorageKey)
      return
    }
    try writeIndexedStorageKeysLocked(existing)
  }
}

/// Persists non-secret external provider settings locally with StoreKit kept separate.
public final class AskPurePTExternalProviderConfigStore: @unchecked Sendable {
  /// Defaults key holding the JSON-encoded non-secret provider configuration.
  public static let storageKey = "ask_purept.external_provider_config.v1"

  private let userDefaults: UserDefaults
  private let lock = NSLock()

  /// Creates a config store backed by the provided `UserDefaults` instance.
  public init(userDefaults: UserDefaults = .standard) {
    self.userDefaults = userDefaults
  }

  /// Loads the saved non-secret configuration, defaulting to disabled when absent or invalid.
  public func loadConfiguration() -> AskPurePTExternalProviderConfiguration {
    lock.withLock {
      guard let data = userDefaults.data(forKey: Self.storageKey),
        let decoded = try? JSONDecoder().decode(
          AskPurePTExternalProviderConfiguration.self,
          from: data
        )
      else {
        return .disabledDefault
      }
      return decoded
    }
  }

  /// Persists the non-secret provider configuration (never contains API keys or URL secrets).
  public func saveConfiguration(_ configuration: AskPurePTExternalProviderConfiguration) {
    lock.withLock {
      guard
        !AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
          configuration.endpointURLString
        )
      else {
        return
      }
      guard let data = try? JSONEncoder().encode(configuration) else {
        return
      }
      userDefaults.set(data, forKey: Self.storageKey)
    }
  }

  /// Persists `isEnabled = false` against the last saved valid configuration.
  public func persistDisabledState() {
    lock.withLock {
      guard let data = userDefaults.data(forKey: Self.storageKey),
        var decoded = try? JSONDecoder().decode(
          AskPurePTExternalProviderConfiguration.self,
          from: data
        ),
        decoded.isEnabled
      else {
        return
      }
      decoded.isEnabled = false
      guard
        !AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
          decoded.endpointURLString
        ),
        let updated = try? JSONEncoder().encode(decoded)
      else {
        return
      }
      userDefaults.set(updated, forKey: Self.storageKey)
    }
  }

  /// Disables external sharing, removes all stored keys, and resets endpoint configuration.
  public func disconnect(
    credentialStore: AskPurePTExternalProviderCredentialStore
  ) throws -> AskPurePTExternalProviderConfiguration {
    var firstError: Error?
    do {
      try credentialStore.removeAllAPIKeys()
    } catch {
      firstError = error
    }
    let reset = AskPurePTExternalProviderConfiguration.disabledDefault
    saveConfiguration(reset)
    if let firstError {
      throw firstError
    }
    return reset
  }
}
