import Foundation

/// HTTP transport abstraction used by `PushNotificationDispatcher`.
public protocol PushHTTPTransport: Sendable {
  /// Executes an HTTP request and returns its response body and metadata.
  func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// Ephemeral, cookie-free HTTP transport enforcing same-origin redirects for push delivery.
public final class LivePushHTTPTransport: PushHTTPTransport, @unchecked Sendable {
  private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(
        LivePushHTTPTransport.redirectedRequest(
          original: task.originalRequest?.url,
          proposed: request
        )
      )
    }
  }

  private let session: URLSession

  /// Creates an ephemeral `URLSession`-backed push transport.
  public init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 20
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    self.session = URLSession(
      configuration: configuration,
      delegate: RedirectDelegate(),
      delegateQueue: nil
    )
  }

  deinit {
    session.finishTasksAndInvalidate()
  }

  /// Dispatches the HTTP request and returns response data and metadata.
  public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await session.data(for: request)
  }

  /// Validates HTTP redirects, allowing only same-origin HTTP(S) destinations.
  public static func redirectedRequest(original: URL?, proposed request: URLRequest) -> URLRequest?
  {
    guard
      let original,
      let targetURL = request.url,
      let scheme = targetURL.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      isSameOrigin(original, targetURL)
    else {
      return nil
    }
    return request
  }

  private static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
    lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
      && lhs.host?.lowercased() == rhs.host?.lowercased()
      && effectivePort(for: lhs) == effectivePort(for: rhs)
  }

  private static func effectivePort(for url: URL) -> Int? {
    if let port = url.port {
      return port
    }
    switch url.scheme?.lowercased() {
    case "http": return 80
    case "https": return 443
    default: return nil
    }
  }
}

/// Errors returned while constructing requests or parsing push provider responses.
public enum PushDeliveryError: LocalizedError, Equatable, Sendable {
  /// Channel configuration or secrets failed validation.
  case invalidConfiguration(String)
  /// Provider returned a non-HTTP response.
  case invalidResponse
  /// Provider responded with a non-2xx HTTP status code and sanitized message.
  case httpStatus(Int, String)
  /// Provider returned an application-level rejection in JSON.
  case providerRejected(String)
  /// Required channel secrets were missing from Keychain.
  case missingSecrets

  /// Localized human-readable error message.
  public var errorDescription: String? {
    switch self {
    case .invalidConfiguration(let detail):
      return detail
    case .invalidResponse:
      return L10n.string("Received an invalid HTTP response from push provider.")
    case .httpStatus(let code, let detail):
      if detail.isEmpty {
        return L10n.format("Push provider returned HTTP %lld.", Int64(code))
      }
      return L10n.format("Push provider returned HTTP %lld: %@", Int64(code), detail)
    case .providerRejected(let detail):
      return detail
    case .missingSecrets:
      return L10n.string("Push channel credentials could not be loaded from Keychain.")
    }
  }
}

/// Outcome of delivering one push notification event to one configured channel.
public struct PushDeliveryResult: Equatable, Sendable {
  /// Identifier of the target push channel.
  public let channelID: UUID
  /// Display name of the target push channel.
  public let channelName: String
  /// Push provider kind.
  public let provider: PushProviderKind
  /// Whether the delivery request succeeded.
  public let succeeded: Bool
  /// Sanitized status or error summary.
  public let message: String
  /// Timestamp of the event that triggered delivery.
  public let timestamp: Date
  /// Classified Keychain access failure when credential loading failed.
  public let credentialFailure: KeychainAccessFailure?

  /// Creates a push delivery result.
  public init(
    channelID: UUID,
    channelName: String,
    provider: PushProviderKind,
    succeeded: Bool,
    message: String,
    timestamp: Date,
    credentialFailure: KeychainAccessFailure? = nil
  ) {
    self.channelID = channelID
    self.channelName = channelName
    self.provider = provider
    self.succeeded = succeeded
    self.message = message
    self.timestamp = timestamp
    self.credentialFailure = credentialFailure
  }
}

/// Builds provider-specific HTTP requests and validates responses for push providers.
public enum PushAdapterBuilder {
  /// Constructs an authenticated HTTP `URLRequest` for a push event and channel.
  public static func buildRequest(
    for event: RedactedPushEvent,
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) throws -> URLRequest {
    if let validationError = secrets.validate(for: config.kind, ntfyAuthMode: config.ntfyAuthMode) {
      throw PushDeliveryError.invalidConfiguration(
        validationError.localizedDescription
      )
    }

    switch config.kind {
    case .bark:
      return try buildBarkRequest(for: event, config: config, secrets: secrets)
    case .telegram:
      return try buildTelegramRequest(for: event, config: config, secrets: secrets)
    case .ntfy:
      return try buildNtfyRequest(for: event, config: config, secrets: secrets)
    case .pushover:
      return try buildPushoverRequest(for: event, config: config, secrets: secrets)
    case .genericWebhook:
      return try buildGenericWebhookRequest(for: event, config: config, secrets: secrets)
    }
  }

  /// Validates HTTP status and JSON API response envelopes from push providers.
  public static func validateResponse(
    data: Data,
    response: URLResponse,
    kind: PushProviderKind,
    secrets: PushChannelSecrets
  ) throws {
    guard let httpResponse = response as? HTTPURLResponse else {
      throw PushDeliveryError.invalidResponse
    }
    let bodyText = String(data: data, encoding: .utf8) ?? ""
    guard (200...299).contains(httpResponse.statusCode) else {
      let detail = sanitizeErrorMessage(bodyText, secrets: secrets)
      throw PushDeliveryError.httpStatus(httpResponse.statusCode, String(detail.prefix(240)))
    }

    guard !data.isEmpty,
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return
    }

    switch kind {
    case .bark:
      if let code = json["code"] as? Int, code != 200 {
        let message = sanitizeErrorMessage(json["message"] as? String ?? "", secrets: secrets)
        throw PushDeliveryError.providerRejected(
          message.isEmpty ? L10n.format("Bark rejected request (code %lld).", Int64(code)) : message
        )
      }
    case .telegram:
      if let ok = json["ok"] as? Bool, !ok {
        let description = sanitizeErrorMessage(
          json["description"] as? String ?? "",
          secrets: secrets
        )
        throw PushDeliveryError.providerRejected(
          description.isEmpty ? L10n.string("Telegram API rejected request.") : description
        )
      }
    case .pushover:
      if let status = json["status"] as? Int, status != 1 {
        let errors = (json["errors"] as? [String])?.joined(separator: "; ") ?? ""
        let sanitized = sanitizeErrorMessage(errors, secrets: secrets)
        throw PushDeliveryError.providerRejected(
          sanitized.isEmpty ? L10n.string("Pushover API rejected request.") : sanitized
        )
      }
    case .ntfy, .genericWebhook:
      break
    }
  }

  /// Scrubs channel secrets and sensitive tokens from a provider error response.
  public static func sanitizeErrorMessage(_ raw: String, secrets: PushChannelSecrets) -> String {
    var scrubbed = raw
    for secret in secrets.nonEmptySecretValues {
      scrubbed = scrubbed.replacingOccurrences(of: secret, with: "REDACTED")
    }
    return SensitiveTextRedactor.redactSensitiveText(scrubbed)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Bark

  private static func buildBarkRequest(
    for event: RedactedPushEvent,
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) throws -> URLRequest {
    let endpoint = try normalizedEndpointURL(
      base: secrets.barkServerURL,
      appendingPathComponentIfMissing: "push"
    )
    var payload: [String: Any] = [
      "device_key": secrets.barkDeviceKey.trimmingCharacters(in: .whitespacesAndNewlines),
      "title": event.title,
      "body": event.body,
      "level": config.barkLevel.apiValue,
    ]
    if !event.subtitle.isEmpty {
      payload["subtitle"] = event.subtitle
    }
    let group = config.barkGroup.trimmingCharacters(in: .whitespacesAndNewlines)
    if !group.isEmpty {
      payload["group"] = group
    }
    let sound = config.barkSound.trimmingCharacters(in: .whitespacesAndNewlines)
    if !sound.isEmpty {
      payload["sound"] = sound
    }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return request
  }

  // MARK: - Telegram

  private static func buildTelegramRequest(
    for event: RedactedPushEvent,
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) throws -> URLRequest {
    let token = secrets.telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage")
    else {
      throw PushDeliveryError.invalidConfiguration(
        PushValidationError.invalidTelegramBotToken.localizedDescription
      )
    }

    let text = formattedTelegramText(for: event, parseMode: config.telegramParseMode)
    let payload: [String: Any] = [
      "chat_id": secrets.telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines),
      "text": text,
      "parse_mode": config.telegramParseMode.apiValue,
      "disable_notification": config.telegramDisableNotification,
    ]

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return request
  }

  /// Formats event text for Telegram HTML or MarkdownV2 parse modes.
  public static func formattedTelegramText(
    for event: RedactedPushEvent,
    parseMode: TelegramParseMode
  ) -> String {
    switch parseMode {
    case .html:
      let title = escapeHTML(event.title)
      let subtitle = escapeHTML(event.subtitle)
      let body = escapeHTML(event.body)
      if subtitle.isEmpty {
        return "<b>\(title)</b>\n\(body)"
      }
      return "<b>\(title)</b>\n<i>\(subtitle)</i>\n\(body)"
    case .markdownV2:
      let title = escapeMarkdownV2(event.title)
      let subtitle = escapeMarkdownV2(event.subtitle)
      let body = escapeMarkdownV2(event.body)
      if subtitle.isEmpty {
        return "*\(title)*\n\(body)"
      }
      return "*\(title)*\n_\(subtitle)_\n\(body)"
    }
  }

  /// Escapes `&`, `<`, and `>` for Telegram HTML messages.
  public static func escapeHTML(_ text: String) -> String {
    text
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }

  /// Escapes reserved characters for Telegram MarkdownV2 messages.
  public static func escapeMarkdownV2(_ text: String) -> String {
    let reserved: Set<Character> = [
      "_", "*", "[", "]", "(", ")", "~", "`", ">", "#", "+", "-", "=", "|", "{", "}", ".", "!",
      "\\",
    ]
    var result = ""
    result.reserveCapacity(text.count)
    for character in text {
      if reserved.contains(character) {
        result.append("\\")
      }
      result.append(character)
    }
    return result
  }

  // MARK: - ntfy

  private static func buildNtfyRequest(
    for event: RedactedPushEvent,
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) throws -> URLRequest {
    let topic = secrets.ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let baseURL = URL(
        string: secrets.ntfyServerURL.trimmingCharacters(in: .whitespacesAndNewlines))
    else {
      throw PushDeliveryError.invalidConfiguration(
        PushValidationError.invalidURL(L10n.string("ntfy Server URL")).localizedDescription
      )
    }
    let endpoint = baseURL.appendingPathComponent(topic, isDirectory: false)

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue(encodeHeaderTitle(event.title), forHTTPHeaderField: "Title")
    request.setValue(config.ntfyPriority.headerValue, forHTTPHeaderField: "Priority")

    let tags = stripCRLF(config.ntfyTags).trimmingCharacters(in: .whitespacesAndNewlines)
    if !tags.isEmpty {
      request.setValue(tags, forHTTPHeaderField: "Tags")
    }

    switch config.ntfyAuthMode {
    case .none:
      break
    case .bearer:
      let token = stripCRLF(secrets.ntfyPasswordOrToken)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    case .basic:
      let user = stripCRLF(secrets.ntfyUsername).trimmingCharacters(in: .whitespacesAndNewlines)
      let pass = stripCRLF(secrets.ntfyPasswordOrToken)
      let rawCreds = Data("\(user):\(pass)".utf8).base64EncodedString()
      request.setValue("Basic \(rawCreds)", forHTTPHeaderField: "Authorization")
    }

    let bodyString = event.subtitle.isEmpty ? event.body : "\(event.subtitle)\n\(event.body)"
    request.httpBody = Data(bodyString.utf8)
    return request
  }

  /// Encodes non-ASCII header titles using RFC 2047 UTF-8 Base64 encoding for ntfy.
  public static func encodeHeaderTitle(_ rawTitle: String) -> String {
    let singleLine = stripCRLF(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
    let isASCII = singleLine.utf8.allSatisfy { $0 < 0x80 }
    if isASCII {
      return singleLine
    }
    let base64 = Data(singleLine.utf8).base64EncodedString()
    return "=?UTF-8?B?\(base64)?="
  }

  // MARK: - Pushover

  private static func buildPushoverRequest(
    for event: RedactedPushEvent,
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) throws -> URLRequest {
    guard let url = URL(string: "https://api.pushover.net/1/messages.json") else {
      throw PushDeliveryError.invalidConfiguration(L10n.string("Invalid Pushover endpoint."))
    }
    let message = event.subtitle.isEmpty ? event.body : "\(event.subtitle)\n\(event.body)"
    let payload: [String: Any] = [
      "token": secrets.pushoverAppToken.trimmingCharacters(in: .whitespacesAndNewlines),
      "user": secrets.pushoverUserKey.trimmingCharacters(in: .whitespacesAndNewlines),
      "title": event.title,
      "message": message,
      "priority": config.pushoverPriority.rawValue,
      "timestamp": Int(event.timestamp.timeIntervalSince1970),
    ]

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return request
  }

  // MARK: - Generic Webhook

  private static func buildGenericWebhookRequest(
    for event: RedactedPushEvent,
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) throws -> URLRequest {
    let trimmedURL = secrets.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmedURL) else {
      throw PushDeliveryError.invalidConfiguration(
        PushValidationError.invalidURL(L10n.string("Webhook URL")).localizedDescription
      )
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"

    var hasContentType = false
    for header in secrets.webhookCustomHeaders {
      let cleanName = stripCRLF(header.name).trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanValue = stripCRLF(header.value).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanName.isEmpty else { continue }
      if cleanName.caseInsensitiveCompare("Content-Type") == .orderedSame {
        hasContentType = true
      }
      request.setValue(cleanValue, forHTTPHeaderField: cleanName)
    }
    if !hasContentType {
      request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    }

    let customTemplate = config.webhookPayloadTemplate.trimmingCharacters(
      in: .whitespacesAndNewlines
    )
    let template =
      customTemplate.isEmpty ? config.webhookPreset.defaultPayloadTemplate : customTemplate

    if template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let payload: [String: Any] = [
        "event": event.eventType.rawValue,
        "severity": event.severity.rawValue,
        "title": event.title,
        "subtitle": event.subtitle,
        "body": event.body,
        "server": event.serverName,
        "torrent": event.torrentName,
        "torrentHash": event.torrentHash,
        "trackerHost": event.trackerHost,
        "timestamp": event.timestamp.formatted(.iso8601),
      ]
      request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    } else {
      let rendered = renderWebhookTemplate(template, event: event)
      let data = Data(rendered.utf8)
      guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
        throw PushDeliveryError.invalidConfiguration(
          PushValidationError.invalidWebhookTemplate.localizedDescription
        )
      }
      request.httpBody = data
    }

    return request
  }

  /// Renders a generic webhook JSON template using JSON-escaped event placeholders.
  public static func renderWebhookTemplate(_ template: String, event: RedactedPushEvent) -> String {
    let isoTimestamp = event.timestamp.formatted(.iso8601)
    let tokens: [String: String] = [
      "{{title}}": jsonEscapedStringContent(event.title),
      "{{subtitle}}": jsonEscapedStringContent(event.subtitle),
      "{{body}}": jsonEscapedStringContent(event.body),
      "{{event}}": jsonEscapedStringContent(event.eventType.rawValue),
      "{{server}}": jsonEscapedStringContent(event.serverName),
      "{{torrent}}": jsonEscapedStringContent(event.torrentName),
      "{{torrentHash}}": jsonEscapedStringContent(event.torrentHash),
      "{{trackerHost}}": jsonEscapedStringContent(event.trackerHost),
      "{{timestamp}}": jsonEscapedStringContent(isoTimestamp),
      "{{severity}}": jsonEscapedStringContent(event.severity.rawValue),
    ]
    var rendered = ""
    rendered.reserveCapacity(template.count)
    var index = template.startIndex
    while index < template.endIndex {
      if template[index...].hasPrefix("{{"),
        let closeRange = template[index...].range(of: "}}")
      {
        let candidate = String(template[index..<closeRange.upperBound])
        if let replacement = tokens[candidate] {
          rendered.append(replacement)
          index = closeRange.upperBound
          continue
        }
      }
      rendered.append(template[index])
      index = template.index(after: index)
    }
    return rendered
  }

  /// Escapes string contents for safe interpolation inside a JSON string literal.
  public static func jsonEscapedStringContent(_ value: String) -> String {
    var escaped = ""
    escaped.reserveCapacity(value.count)
    for scalar in value.unicodeScalars {
      switch scalar.value {
      case 0x22: escaped.append("\\\"")
      case 0x5C: escaped.append("\\\\")
      case 0x08: escaped.append("\\b")
      case 0x0C: escaped.append("\\f")
      case 0x0A: escaped.append("\\n")
      case 0x0D: escaped.append("\\r")
      case 0x09: escaped.append("\\t")
      case 0x00...0x1F:
        escaped.append(String(format: "\\u%04X", scalar.value))
      default:
        escaped.unicodeScalars.append(scalar)
      }
    }
    return escaped
  }

  // MARK: - Helpers

  private static func normalizedEndpointURL(
    base: String,
    appendingPathComponentIfMissing suffix: String
  ) throws -> URL {
    let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var url = URL(string: trimmed) else {
      throw PushDeliveryError.invalidConfiguration(
        PushValidationError.invalidURL(L10n.string("Bark Server URL")).localizedDescription
      )
    }
    let cleanLast = url.lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if cleanLast.caseInsensitiveCompare(suffix) != .orderedSame {
      url.appendPathComponent(suffix, isDirectory: false)
    }
    return url
  }

  private static func stripCRLF(_ value: String) -> String {
    value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
  }
}

/// Actor coordinating secret loading and concurrent delivery across enabled push channels.
public actor PushNotificationDispatcher {
  private let transport: any PushHTTPTransport
  private let secretStore: any PushSecretStoring
  // A second batch can enter this actor while a healthy sibling is delivering.
  private var paused: [UUID: (revision: UUID, failure: KeychainAccessFailure)] = [:]

  /// Creates a push notification dispatcher.
  public init(
    transport: any PushHTTPTransport = LivePushHTTPTransport(),
    secretStore: any PushSecretStoring
  ) {
    self.transport = transport
    self.secretStore = secretStore
  }

  /// Redacts and dispatches push events across all enabled channels.
  public func dispatch(
    _ events: [PushNotificationEvent],
    settings: PushNotificationSettings,
    credentialRevisions: [UUID: UUID] = [:],
    onFailure: (@Sendable (UUID, KeychainAccessFailure) async -> Void)? = nil
  ) async -> [PushDeliveryResult] {
    guard settings.hasActiveDeliveryTarget, !events.isEmpty else {
      return []
    }

    let enabledChannels = settings.channels.filter(\.isEnabled)
    let redactedEvents = events.map { RedactedPushEvent(sanitizing: $0) }
    paused = paused.filter { credentialRevisions[$0.key] == $0.value.revision }
    let preloadedSecretsByChannel = preloadSecrets(
      for: enabledChannels, revisions: credentialRevisions)
    if let onFailure {
      for (id, result) in preloadedSecretsByChannel {
        if case .failed(_, let failure?) = result {
          await onFailure(id, failure)
        }
      }
    }
    var results: [PushDeliveryResult] = []

    for event in redactedEvents {
      if Task.isCancelled { break }
      let batchResults = await withTaskGroup(of: PushDeliveryResult.self) { group in
        for channel in enabledChannels {
          let preloaded = preloadedSecretsByChannel[channel.id]
          group.addTask {
            switch preloaded {
            case .loaded(let secrets):
              return await self.deliver(event: event, config: channel, preloadedSecrets: secrets)
            case .failed(let message, let failure):
              return PushDeliveryResult(
                channelID: channel.id,
                channelName: channel.name,
                provider: channel.kind,
                succeeded: false,
                message: message,
                timestamp: event.timestamp,
                credentialFailure: failure
              )
            case nil:
              return await self.deliver(event: event, config: channel)
            }
          }
        }
        var collected: [PushDeliveryResult] = []
        for await result in group {
          collected.append(result)
        }
        return collected
      }
      results.append(contentsOf: batchResults)
    }

    return results
  }

  private enum PreloadedChannelSecrets: Sendable {
    case loaded(PushChannelSecrets)
    case failed(String, KeychainAccessFailure?)
  }

  private func preloadSecrets(
    for channels: [PushChannelConfig], revisions: [UUID: UUID]
  ) -> [UUID: PreloadedChannelSecrets] {
    var result: [UUID: PreloadedChannelSecrets] = [:]
    result.reserveCapacity(channels.count)
    let decoder = JSONDecoder()
    for channel in channels {
      if let failure = paused[channel.id]?.failure {
        result[channel.id] = .failed(failure.redactedMessage, failure)
        continue
      }
      do {
        guard
          let rawJSON = try secretStore.loadSecret(forKey: channel.id.uuidString),
          let data = rawJSON.data(using: .utf8)
        else {
          result[channel.id] = .failed(PushDeliveryError.missingSecrets.localizedDescription, nil)
          continue
        }
        let secrets = try decoder.decode(PushChannelSecrets.self, from: data)
        result[channel.id] = .loaded(secrets)
      } catch {
        let failure = KeychainAccessFailure.classify(error)
        if let revision = revisions[channel.id], let failure {
          paused[channel.id] = (revision, failure)
        }
        result[channel.id] = .failed(
          SensitiveTextRedactor.redactSensitiveText(error.localizedDescription),
          failure
        )
      }
    }
    return result
  }

  /// Sends a synthetic test notification to verify channel configuration and credentials.
  public func sendTestNotification(
    config: PushChannelConfig,
    secrets: PushChannelSecrets,
    serverName: String,
    now: Date = Date()
  ) async -> PushDeliveryResult {
    let rawEvent = PushNotificationEvent(
      eventType: .downloadCompleted,
      severity: .info,
      serverID: UUID(),
      serverName: serverName,
      torrentName: "PurePT.Test.Notification",
      title: L10n.string("PurePT Test Notification"),
      subtitle: serverName,
      body: L10n.string("Your push notification channel is configured correctly."),
      timestamp: now
    )
    let event = RedactedPushEvent(sanitizing: rawEvent)
    return await deliver(event: event, config: config, preloadedSecrets: secrets)
  }

  private func deliver(
    event: RedactedPushEvent,
    config: PushChannelConfig,
    preloadedSecrets: PushChannelSecrets? = nil
  ) async -> PushDeliveryResult {
    let secrets: PushChannelSecrets
    if let preloadedSecrets {
      secrets = preloadedSecrets
    } else {
      do {
        guard
          let rawJSON = try secretStore.loadSecret(forKey: config.id.uuidString),
          let data = rawJSON.data(using: .utf8)
        else {
          return PushDeliveryResult(
            channelID: config.id,
            channelName: config.name,
            provider: config.kind,
            succeeded: false,
            message: PushDeliveryError.missingSecrets.localizedDescription,
            timestamp: event.timestamp
          )
        }
        secrets = try JSONDecoder().decode(PushChannelSecrets.self, from: data)
      } catch {
        let failure = KeychainAccessFailure.classify(error)
        return PushDeliveryResult(
          channelID: config.id,
          channelName: config.name,
          provider: config.kind,
          succeeded: false,
          message: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription),
          timestamp: event.timestamp,
          credentialFailure: failure
        )
      }
    }

    do {
      let request = try PushAdapterBuilder.buildRequest(
        for: event, config: config, secrets: secrets)
      let (data, response) = try await transport.data(for: request)
      try PushAdapterBuilder.validateResponse(
        data: data,
        response: response,
        kind: config.kind,
        secrets: secrets
      )
      return PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: true,
        message: L10n.string("Delivered"),
        timestamp: event.timestamp
      )
    } catch {
      let sanitized = PushAdapterBuilder.sanitizeErrorMessage(
        error.localizedDescription,
        secrets: secrets
      )
      return PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: false,
        message: sanitized.isEmpty ? L10n.string("Push delivery failed.") : sanitized,
        timestamp: event.timestamp
      )
    }
  }
}
