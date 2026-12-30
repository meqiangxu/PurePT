import CryptoKit
import Foundation

/// Supported external push notification provider types.
public enum PushProviderKind: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// Bark iOS push server.
  case bark
  /// Telegram Bot API.
  case telegram
  /// ntfy pub/sub server.
  case ntfy
  /// Pushover service.
  case pushover
  /// Custom HTTP webhook endpoint.
  case genericWebhook

  /// Raw string identifier.
  public var id: String { rawValue }

  /// Localized display name for this provider.
  public var displayName: String {
    switch self {
    case .bark:
      return L10n.string("Bark")
    case .telegram:
      return L10n.string("Telegram Bot")
    case .ntfy:
      return L10n.string("ntfy")
    case .pushover:
      return L10n.string("Pushover")
    case .genericWebhook:
      return L10n.string("Generic Webhook")
    }
  }

  /// SF Symbol name representing this provider.
  public var symbolName: String {
    switch self {
    case .bark:
      return "bell.badge.fill"
    case .telegram:
      return "paperplane.fill"
    case .ntfy:
      return "antenna.radiowaves.left.and.right"
    case .pushover:
      return "iphone.radiowaves.left.and.right"
    case .genericWebhook:
      return "network"
    }
  }

  /// Whether the redacted destination summary uniquely identifies the recipient for confirmation.
  ///
  /// Every supported provider stores at least one recipient-identifying field outside its redacted
  /// summary (device key, topic, webhook path/query/headers, chat ID, or user key), so post-restore
  /// confirmation requires fresh secret entry for all providers.
  public var supportsDestinationConfirmation: Bool {
    switch self {
    case .bark, .ntfy, .genericWebhook, .telegram, .pushover:
      return false
    }
  }
}

/// Notification urgency level supported by Bark.
public enum BarkNotificationLevel: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// Standard active push notification.
  case active
  /// Time-sensitive push notification.
  case timeSensitive
  /// Silent/passive push notification.
  case passive

  /// Raw string identifier.
  public var id: String { rawValue }

  /// API string value expected by Bark servers.
  public var apiValue: String {
    switch self {
    case .active: return "active"
    case .timeSensitive: return "timeSensitive"
    case .passive: return "passive"
    }
  }

  /// Localized display name.
  public var displayName: String {
    switch self {
    case .active:
      return L10n.string("Active (Bark Level)")
    case .timeSensitive:
      return L10n.string("Time Sensitive")
    case .passive:
      return L10n.string("Passive")
    }
  }
}

/// Message formatting mode supported by Telegram Bot API.
public enum TelegramParseMode: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// HTML markup formatting.
  case html
  /// Telegram MarkdownV2 formatting.
  case markdownV2

  /// Raw string identifier.
  public var id: String { rawValue }

  /// API `parse_mode` value expected by Telegram.
  public var apiValue: String {
    switch self {
    case .html: return "HTML"
    case .markdownV2: return "MarkdownV2"
    }
  }

  /// Display name for UI pickers.
  public var displayName: String {
    switch self {
    case .html: return "HTML"
    case .markdownV2: return "MarkdownV2"
    }
  }
}

/// Notification priority levels supported by ntfy.
public enum NtfyPriority: Int, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// Minimum priority (`1`).
  case min = 1
  /// Low priority (`2`).
  case low = 2
  /// Default priority (`3`).
  case `default` = 3
  /// High priority (`4`).
  case high = 4
  /// Urgent priority (`5`).
  case urgent = 5

  /// Raw integer identifier.
  public var id: Int { rawValue }

  /// HTTP header string value for ntfy priority.
  public var headerValue: String { String(rawValue) }

  /// Localized display name.
  public var displayName: String {
    switch self {
    case .min:
      return L10n.string("Min (1)")
    case .low:
      return L10n.string("Low (2)")
    case .default:
      return L10n.string("Default (3)")
    case .high:
      return L10n.string("High (4)")
    case .urgent:
      return L10n.string("Urgent (5)")
    }
  }
}

/// Authentication scheme used for ntfy HTTP requests.
public enum NtfyAuthMode: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// No authentication.
  case none
  /// HTTP Bearer token authentication.
  case bearer
  /// HTTP Basic username/password authentication.
  case basic

  /// Raw string identifier.
  public var id: String { rawValue }

  /// Localized display name.
  public var displayName: String {
    switch self {
    case .none:
      return L10n.string("None")
    case .bearer:
      return L10n.string("Bearer Token")
    case .basic:
      return L10n.string("Basic Auth")
    }
  }
}

/// Notification priority values supported by Pushover.
public enum PushoverPriority: Int, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// Normal priority (`0`).
  case normal = 0
  /// High priority (`1`).
  case high = 1

  /// Raw integer identifier.
  public var id: Int { rawValue }

  /// Localized display name.
  public var displayName: String {
    switch self {
    case .normal:
      return L10n.string("Normal (0)")
    case .high:
      return L10n.string("High (1)")
    }
  }
}

/// Payload template presets for generic JSON webhooks.
public enum GenericWebhookPreset: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// Default PurePT JSON payload.
  case standard
  /// WeCom markdown webhook payload.
  case wecom
  /// Feishu text webhook payload.
  case feishu
  /// DingTalk text webhook payload.
  case dingtalk
  /// Discord webhook payload.
  case discord
  /// Home Assistant webhook payload.
  case homeAssistant

  /// Raw string identifier.
  public var id: String { rawValue }

  /// Localized display name.
  public var displayName: String {
    switch self {
    case .standard:
      return L10n.string("Standard JSON")
    case .wecom:
      return L10n.string("WeCom")
    case .feishu:
      return L10n.string("Feishu")
    case .dingtalk:
      return L10n.string("DingTalk")
    case .discord:
      return L10n.string("Discord")
    case .homeAssistant:
      return L10n.string("Home Assistant")
    }
  }

  /// Default Mustache-style JSON payload template for this preset.
  public var defaultPayloadTemplate: String {
    switch self {
    case .standard:
      return ""
    case .wecom:
      return """
        {"msgtype":"markdown","markdown":{"content":"**{{title}}**\\n> {{subtitle}}\\n{{body}}"}}
        """
    case .feishu:
      return """
        {"msg_type":"text","content":{"text":"[{{server}}] {{title}}\\n{{subtitle}}\\n{{body}}"}}
        """
    case .dingtalk:
      return """
        {"msgtype":"text","text":{"content":"[{{server}}] {{title}}\\n{{subtitle}}\\n{{body}}"}}
        """
    case .discord:
      return """
        {"content":"**{{title}}** ({{server}})\\n{{subtitle}}\\n{{body}}"}
        """
    case .homeAssistant:
      return """
        {"event":"{{event}}","title":"{{title}}","subtitle":"{{subtitle}}",\
        "message":"{{body}}","server":"{{server}}","severity":"{{severity}}"}
        """
    }
  }
}

/// Custom HTTP header key/value pair stored in Keychain for webhook channels.
public struct PushWebhookHeader: Codable, Equatable, Hashable, Identifiable, Sendable {
  /// Unique header entry identifier.
  public var id: UUID
  /// HTTP header field name.
  public var name: String
  /// HTTP header field value.
  public var value: String

  /// Creates a `PushWebhookHeader`.
  public init(id: UUID = UUID(), name: String = "", value: String = "") {
    self.id = id
    self.name = name
    self.value = value
  }
}

/// Non-secret metadata for a push/webhook channel persisted in UserDefaults.
///
/// All URLs, tokens, keys, topics, and custom headers live exclusively in Keychain.
public struct PushChannelConfig: Codable, Equatable, Hashable, Identifiable, Sendable {
  /// Unique channel identifier.
  public var id: UUID
  /// User-visible channel label.
  public var name: String
  /// Provider adapter kind.
  public var kind: PushProviderKind
  /// Whether this channel is active.
  public var isEnabled: Bool

  /// Bark notification sound name.
  public var barkSound: String
  /// Bark notification group name.
  public var barkGroup: String
  /// Bark notification urgency level.
  public var barkLevel: BarkNotificationLevel

  /// Telegram parse mode (`HTML` or `MarkdownV2`).
  public var telegramParseMode: TelegramParseMode
  /// Whether Telegram messages are sent silently.
  public var telegramDisableNotification: Bool

  /// ntfy priority level.
  public var ntfyPriority: NtfyPriority
  /// ntfy HTTP authentication mode.
  public var ntfyAuthMode: NtfyAuthMode
  /// Comma-separated ntfy tag list.
  public var ntfyTags: String

  /// Pushover priority level.
  public var pushoverPriority: PushoverPriority

  /// Generic webhook preset kind.
  public var webhookPreset: GenericWebhookPreset
  /// Custom JSON payload template for generic webhooks.
  public var webhookPayloadTemplate: String

  /// Creates a `PushChannelConfig`.
  public init(
    id: UUID = UUID(),
    name: String = "",
    kind: PushProviderKind = .bark,
    isEnabled: Bool = true,
    barkSound: String = "",
    barkGroup: String = "PurePT",
    barkLevel: BarkNotificationLevel = .active,
    telegramParseMode: TelegramParseMode = .html,
    telegramDisableNotification: Bool = false,
    ntfyPriority: NtfyPriority = .default,
    ntfyAuthMode: NtfyAuthMode = .none,
    ntfyTags: String = "",
    pushoverPriority: PushoverPriority = .normal,
    webhookPreset: GenericWebhookPreset = .standard,
    webhookPayloadTemplate: String = ""
  ) {
    self.id = id
    self.name = name
    self.kind = kind
    self.isEnabled = isEnabled
    self.barkSound = barkSound
    self.barkGroup = barkGroup
    self.barkLevel = barkLevel
    self.telegramParseMode = telegramParseMode
    self.telegramDisableNotification = telegramDisableNotification
    self.ntfyPriority = ntfyPriority
    self.ntfyAuthMode = ntfyAuthMode
    self.ntfyTags = ntfyTags
    self.pushoverPriority = pushoverPriority
    self.webhookPreset = webhookPreset
    self.webhookPayloadTemplate = webhookPayloadTemplate
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case kind
    case isEnabled
    case barkSound
    case barkGroup
    case barkLevel
    case telegramParseMode
    case telegramDisableNotification
    case ntfyPriority
    case ntfyAuthMode
    case ntfyTags
    case pushoverPriority
    case webhookPreset
    case webhookPayloadTemplate
  }

  /// Decodes a `PushChannelConfig` with safe defaults for missing optional keys.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    kind = try container.decodeIfPresent(PushProviderKind.self, forKey: .kind) ?? .bark
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    barkSound = try container.decodeIfPresent(String.self, forKey: .barkSound) ?? ""
    barkGroup = try container.decodeIfPresent(String.self, forKey: .barkGroup) ?? "PurePT"
    barkLevel =
      try container.decodeIfPresent(BarkNotificationLevel.self, forKey: .barkLevel) ?? .active
    telegramParseMode =
      try container.decodeIfPresent(TelegramParseMode.self, forKey: .telegramParseMode) ?? .html
    telegramDisableNotification =
      try container.decodeIfPresent(Bool.self, forKey: .telegramDisableNotification) ?? false
    ntfyPriority =
      try container.decodeIfPresent(NtfyPriority.self, forKey: .ntfyPriority) ?? .default
    ntfyAuthMode = try container.decodeIfPresent(NtfyAuthMode.self, forKey: .ntfyAuthMode) ?? .none
    ntfyTags = try container.decodeIfPresent(String.self, forKey: .ntfyTags) ?? ""
    pushoverPriority =
      try container.decodeIfPresent(PushoverPriority.self, forKey: .pushoverPriority) ?? .normal
    webhookPreset =
      try container.decodeIfPresent(GenericWebhookPreset.self, forKey: .webhookPreset) ?? .standard
    webhookPayloadTemplate =
      try container.decodeIfPresent(String.self, forKey: .webhookPayloadTemplate) ?? ""
  }
}

/// Validation error raised when configuring a push notification channel.
public enum PushValidationError: LocalizedError, Equatable, Sendable {
  /// Channel display name is empty.
  case missingChannelName
  /// Channel URL is invalid for the named field.
  case invalidURL(String)
  /// Bark device key is missing.
  case missingBarkDeviceKey
  /// Telegram bot token is empty or malformed.
  case invalidTelegramBotToken
  /// Telegram chat ID is missing.
  case missingTelegramChatID
  /// ntfy topic is empty or contains invalid characters.
  case invalidNtfyTopic
  /// Required ntfy authentication credentials are missing.
  case missingNtfyAuthCredentials
  /// Pushover application token is missing.
  case missingPushoverAppToken
  /// Pushover user or group key is missing.
  case missingPushoverUserKey
  /// Custom webhook payload template fails JSON validation.
  case invalidWebhookTemplate

  /// Localized human-readable validation message.
  public var errorDescription: String? {
    switch self {
    case .missingChannelName:
      return L10n.string("Enter a channel name.")
    case .invalidURL(let field):
      return L10n.format("Enter a valid http:// or https:// URL for %@.", field)
    case .missingBarkDeviceKey:
      return L10n.string("Enter a Bark device key.")
    case .invalidTelegramBotToken:
      return L10n.string("Enter a valid Telegram bot token.")
    case .missingTelegramChatID:
      return L10n.string("Enter a Telegram chat ID.")
    case .invalidNtfyTopic:
      return L10n.string("Enter a valid ntfy topic without slashes.")
    case .missingNtfyAuthCredentials:
      return L10n.string("Enter authentication credentials for ntfy.")
    case .missingPushoverAppToken:
      return L10n.string("Enter a Pushover application API token.")
    case .missingPushoverUserKey:
      return L10n.string("Enter a Pushover user or group key.")
    case .invalidWebhookTemplate:
      return L10n.string("Webhook payload template must produce valid JSON.")
    }
  }
}

/// Result of inspecting stored Keychain secrets for a restored push channel.
public struct PushChannelDestinationInspection: Equatable, Sendable {
  /// Redacted, non-secret summary of the stored destination.
  public let summary: String
  /// Whether the stored destination can be approved without entering fresh secrets.
  public let canConfirmStoredDestination: Bool
  /// SHA-256 fingerprint binding approval to the inspected channel settings and secret payload.
  public let approvalFingerprint: String?

  /// Creates a `PushChannelDestinationInspection` value.
  public init(
    summary: String,
    canConfirmStoredDestination: Bool,
    approvalFingerprint: String?
  ) {
    self.summary = summary
    self.canConfirmStoredDestination = canConfirmStoredDestination
    self.approvalFingerprint = approvalFingerprint
  }
}

/// Sensitive credentials and URLs for a push notification channel stored only in Keychain.
public struct PushChannelSecrets: Codable, Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// Bark server base URL.
  public var barkServerURL: String
  /// Bark device key.
  public var barkDeviceKey: String
  /// Telegram bot token.
  public var telegramBotToken: String
  /// Telegram destination chat ID.
  public var telegramChatID: String
  /// ntfy server base URL.
  public var ntfyServerURL: String
  /// ntfy topic name.
  public var ntfyTopic: String
  /// ntfy basic-auth username.
  public var ntfyUsername: String
  /// ntfy basic-auth password or bearer token.
  public var ntfyPasswordOrToken: String
  /// Pushover application API token.
  public var pushoverAppToken: String
  /// Pushover user or group key.
  public var pushoverUserKey: String
  /// Generic webhook endpoint URL.
  public var webhookURL: String
  /// Custom HTTP headers for generic webhooks.
  public var webhookCustomHeaders: [PushWebhookHeader]

  /// Creates a `PushChannelSecrets` container.
  public init(
    barkServerURL: String = "https://api.day.app",
    barkDeviceKey: String = "",
    telegramBotToken: String = "",
    telegramChatID: String = "",
    ntfyServerURL: String = "https://ntfy.sh",
    ntfyTopic: String = "",
    ntfyUsername: String = "",
    ntfyPasswordOrToken: String = "",
    pushoverAppToken: String = "",
    pushoverUserKey: String = "",
    webhookURL: String = "",
    webhookCustomHeaders: [PushWebhookHeader] = []
  ) {
    self.barkServerURL = barkServerURL
    self.barkDeviceKey = barkDeviceKey
    self.telegramBotToken = telegramBotToken
    self.telegramChatID = telegramChatID
    self.ntfyServerURL = ntfyServerURL
    self.ntfyTopic = ntfyTopic
    self.ntfyUsername = ntfyUsername
    self.ntfyPasswordOrToken = ntfyPasswordOrToken
    self.pushoverAppToken = pushoverAppToken
    self.pushoverUserKey = pushoverUserKey
    self.webhookURL = webhookURL
    self.webhookCustomHeaders = webhookCustomHeaders
  }

  /// Redacted string description preventing accidental secret logging.
  public var description: String { "[REDACTED]" }
  /// Redacted debug description preventing accidental secret logging.
  public var debugDescription: String { "[REDACTED]" }

  /// Safe, non-secret summary of the stored destination (origin only; never paths/tokens/headers).
  public func redactedDestinationSummary(for kind: PushProviderKind) -> String {
    func originSummary(from rawURL: String, fallback: String) -> String {
      let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty,
        let components = URLComponents(string: trimmed),
        let scheme = components.scheme?.lowercased(),
        ["http", "https"].contains(scheme),
        let host = components.host,
        !host.isEmpty
      else {
        return fallback
      }
      var origin = "\(scheme)://\(host)"
      if let port = components.port {
        origin += ":\(port)"
      }
      return SensitiveTextRedactor.redactSensitiveText(origin)
    }

    switch kind {
    case .genericWebhook:
      let origin = originSummary(from: webhookURL, fallback: L10n.string("Webhook destination"))
      let headerCount = webhookCustomHeaders.filter {
        !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }.count
      if headerCount > 0 {
        return L10n.format("%@ (%lld custom header(s))", origin, Int64(headerCount))
      }
      return origin
    case .bark:
      return originSummary(from: barkServerURL, fallback: L10n.string("Bark destination"))
    case .ntfy:
      return originSummary(from: ntfyServerURL, fallback: L10n.string("ntfy destination"))
    case .telegram:
      return L10n.string("Telegram bot destination stored in Keychain")
    case .pushover:
      return L10n.string("Pushover destination stored in Keychain")
    }
  }

  /// Validates stored fields for `kind` and `ntfyAuthMode` and builds a redacted inspection.
  public func inspectDestination(
    channelID: UUID,
    kind: PushProviderKind,
    ntfyAuthMode: NtfyAuthMode = .none,
    rawSecretJSON: String
  ) throws -> PushChannelDestinationInspection {
    if let validationError = validate(for: kind, ntfyAuthMode: ntfyAuthMode) {
      throw PushDeliveryError.invalidConfiguration(validationError.localizedDescription)
    }
    let summary = redactedDestinationSummary(for: kind)
    let canConfirm = kind.supportsDestinationConfirmation
    let fingerprint =
      canConfirm
      ? Self.destinationApprovalFingerprint(
        channelID: channelID,
        kind: kind,
        ntfyAuthMode: ntfyAuthMode,
        rawSecretJSON: rawSecretJSON
      )
      : nil
    return PushChannelDestinationInspection(
      summary: summary,
      canConfirmStoredDestination: canConfirm,
      approvalFingerprint: fingerprint
    )
  }

  /// Computes a SHA-256 fingerprint binding approval to channel settings and raw Keychain data.
  public static func destinationApprovalFingerprint(
    channelID: UUID,
    kind: PushProviderKind,
    ntfyAuthMode: NtfyAuthMode,
    rawSecretJSON: String
  ) -> String {
    var hasher = SHA256()
    for field in [channelID.uuidString, kind.rawValue, ntfyAuthMode.rawValue] {
      hasher.update(data: Data(field.utf8))
      hasher.update(data: Data([0]))
    }
    hasher.update(data: Data(rawSecretJSON.utf8))
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Trimmed non-empty secret values ordered longest-first for redaction scrubbing.
  public var nonEmptySecretValues: [String] {
    var values: [String] = [
      barkServerURL,
      barkDeviceKey,
      telegramBotToken,
      telegramChatID,
      ntfyServerURL,
      ntfyTopic,
      ntfyUsername,
      ntfyPasswordOrToken,
      pushoverAppToken,
      pushoverUserKey,
      webhookURL,
    ]
    for header in webhookCustomHeaders {
      values.append(header.value)
    }
    return
      values
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .sorted { $0.count > $1.count }
  }

  /// Validates required secret fields for `kind` and `ntfyAuthMode`.
  public func validate(
    for kind: PushProviderKind,
    ntfyAuthMode: NtfyAuthMode = .none
  ) -> PushValidationError? {
    switch kind {
    case .bark:
      if !Self.isValidHTTPURL(barkServerURL) {
        return .invalidURL(L10n.string("Bark Server URL"))
      }
      if barkDeviceKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .missingBarkDeviceKey
      }
      return nil

    case .telegram:
      let token = telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
      let hasInvalidTokenChars =
        token.isEmpty
        || token.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "?" || $0 == "#" })
      if hasInvalidTokenChars {
        return .invalidTelegramBotToken
      }
      if telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .missingTelegramChatID
      }
      return nil

    case .ntfy:
      if !Self.isValidHTTPURL(ntfyServerURL) {
        return .invalidURL(L10n.string("ntfy Server URL"))
      }
      let topic = ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
      if topic.isEmpty || topic.contains("/") || topic.contains("?") || topic.contains("#") {
        return .invalidNtfyTopic
      }
      switch ntfyAuthMode {
      case .none:
        break
      case .bearer:
        if ntfyPasswordOrToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          return .missingNtfyAuthCredentials
        }
      case .basic:
        let user = ntfyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = ntfyPasswordOrToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty || pass.isEmpty {
          return .missingNtfyAuthCredentials
        }
      }
      return nil

    case .pushover:
      if pushoverAppToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .missingPushoverAppToken
      }
      if pushoverUserKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .missingPushoverUserKey
      }
      return nil

    case .genericWebhook:
      if !Self.isValidHTTPURL(webhookURL) {
        return .invalidURL(L10n.string("Webhook URL"))
      }
      return nil
    }
  }

  /// Returns true when the input parses as an HTTP or HTTPS URL with a non-empty host.
  public static func isValidHTTPURL(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let components = URLComponents(string: trimmed),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = components.host,
      !host.isEmpty
    else {
      return false
    }
    return true
  }
}

/// Logical categories of push notification events emitted by PurePT.
public enum PushEventType: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
  /// Torrent completed downloading.
  case downloadCompleted = "download_completed"
  /// Tracker announce errors persisted past the grace window.
  case persistentTrackerError = "persistent_tracker_error"
  /// Peer listening port is closed/unreachable.
  case portUnreachable = "port_unreachable"
  /// Free disk space dropped below configured threshold.
  case lowDiskSpace = "low_disk_space"
  /// A torrent satisfied its Hit & Run seeding obligation.
  case hitAndRunSatisfied = "hr_satisfied"
  /// Daemon RPC connection was lost.
  case daemonDisconnected = "daemon_disconnected"

  /// Raw string identifier.
  public var id: String { rawValue }
}

/// Urgency severity attached to a `PushNotificationEvent`.
public enum PushEventSeverity: String, Codable, Equatable, Hashable, Sendable {
  /// Informational notice.
  case info
  /// Non-fatal warning condition.
  case warning
  /// Critical condition requiring attention.
  case critical
}

/// Per-event trigger toggles and thresholds for push notifications.
public struct PushEventTriggers: Codable, Equatable, Sendable {
  /// Emit push notifications when downloads complete.
  public var notifyOnDownloadCompleted: Bool
  /// Emit push notifications for persistent tracker announce errors.
  public var notifyOnPersistentTrackerError: Bool
  /// Minutes a tracker error must persist before triggering a push alert.
  public var trackerErrorGraceMinutes: Int
  /// Emit push notifications when the peer port is unreachable.
  public var notifyOnPortUnreachable: Bool
  /// Emit push notifications when free disk space drops below threshold.
  public var notifyOnLowDiskSpace: Bool
  /// Free disk space alert threshold in gigabytes.
  public var lowDiskSpaceThresholdGB: Double {
    didSet {
      let clamped = Self.clampedLowDiskSpaceThresholdGB(lowDiskSpaceThresholdGB)
      if lowDiskSpaceThresholdGB != clamped {
        lowDiskSpaceThresholdGB = clamped
      }
    }
  }
  /// Emit push notifications when a torrent satisfies Hit & Run obligations.
  public var notifyOnHitAndRunSatisfied: Bool
  /// Emit push notifications when connection to the daemon drops.
  public var notifyOnDaemonDisconnected: Bool

  /// Clamps a disk-space threshold in gigabytes to valid finite bounds (`1...10_000`).
  public static func clampedLowDiskSpaceThresholdGB(_ value: Double) -> Double {
    guard value.isFinite else { return 20 }
    return min(max(value, 1), 10_000)
  }

  /// Creates a `PushEventTriggers` configuration.
  public init(
    notifyOnDownloadCompleted: Bool = true,
    notifyOnPersistentTrackerError: Bool = true,
    trackerErrorGraceMinutes: Int = 5,
    notifyOnPortUnreachable: Bool = true,
    notifyOnLowDiskSpace: Bool = true,
    lowDiskSpaceThresholdGB: Double = 20,
    notifyOnHitAndRunSatisfied: Bool = true,
    notifyOnDaemonDisconnected: Bool = true
  ) {
    self.notifyOnDownloadCompleted = notifyOnDownloadCompleted
    self.notifyOnPersistentTrackerError = notifyOnPersistentTrackerError
    self.trackerErrorGraceMinutes = min(max(trackerErrorGraceMinutes, 0), 120)
    self.notifyOnPortUnreachable = notifyOnPortUnreachable
    self.notifyOnLowDiskSpace = notifyOnLowDiskSpace
    self.lowDiskSpaceThresholdGB = Self.clampedLowDiskSpaceThresholdGB(lowDiskSpaceThresholdGB)
    self.notifyOnHitAndRunSatisfied = notifyOnHitAndRunSatisfied
    self.notifyOnDaemonDisconnected = notifyOnDaemonDisconnected
  }

  private enum CodingKeys: String, CodingKey {
    case notifyOnDownloadCompleted
    case notifyOnPersistentTrackerError
    case trackerErrorGraceMinutes
    case notifyOnPortUnreachable
    case notifyOnLowDiskSpace
    case lowDiskSpaceThresholdGB
    case notifyOnHitAndRunSatisfied
    case notifyOnDaemonDisconnected
  }

  /// Decodes `PushEventTriggers` with safe defaults.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let download =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnDownloadCompleted) ?? true
    let tracker =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnPersistentTrackerError) ?? true
    let grace = try container.decodeIfPresent(Int.self, forKey: .trackerErrorGraceMinutes) ?? 5
    let port = try container.decodeIfPresent(Bool.self, forKey: .notifyOnPortUnreachable) ?? true
    let disk = try container.decodeIfPresent(Bool.self, forKey: .notifyOnLowDiskSpace) ?? true
    let diskGB = try container.decodeIfPresent(Double.self, forKey: .lowDiskSpaceThresholdGB) ?? 20
    let hr = try container.decodeIfPresent(Bool.self, forKey: .notifyOnHitAndRunSatisfied) ?? true
    let disconnect =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnDaemonDisconnected) ?? true
    self.init(
      notifyOnDownloadCompleted: download,
      notifyOnPersistentTrackerError: tracker,
      trackerErrorGraceMinutes: grace,
      notifyOnPortUnreachable: port,
      notifyOnLowDiskSpace: disk,
      lowDiskSpaceThresholdGB: diskGB,
      notifyOnHitAndRunSatisfied: hr,
      notifyOnDaemonDisconnected: disconnect
    )
  }
}

/// Top-level persisted configuration for external push notifications.
public struct PushNotificationSettings: Codable, Equatable, Sendable {
  /// Global push notifications master toggle.
  public var isEnabled: Bool
  /// Configured external push/webhook channels.
  public var channels: [PushChannelConfig]
  /// Event trigger rules and thresholds.
  public var triggers: PushEventTriggers
  /// Per-event cooldown window in minutes.
  public var cooldownMinutes: Int

  /// Creates a `PushNotificationSettings` value.
  public init(
    isEnabled: Bool = false,
    channels: [PushChannelConfig] = [],
    triggers: PushEventTriggers = PushEventTriggers(),
    cooldownMinutes: Int = 15
  ) {
    self.isEnabled = isEnabled
    self.channels = channels
    self.triggers = triggers
    self.cooldownMinutes = min(max(cooldownMinutes, 0), 1_440)
  }

  /// True when push notifications are enabled and at least one channel is enabled.
  public var hasActiveDeliveryTarget: Bool {
    isEnabled && channels.contains(where: \.isEnabled)
  }

  private enum CodingKeys: String, CodingKey {
    case isEnabled
    case channels
    case triggers
    case cooldownMinutes
  }

  /// Decodes `PushNotificationSettings` with safe defaults.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
    let channels = try container.decodeIfPresent([PushChannelConfig].self, forKey: .channels) ?? []
    let triggers =
      try container.decodeIfPresent(PushEventTriggers.self, forKey: .triggers)
      ?? PushEventTriggers()
    let cooldown = try container.decodeIfPresent(Int.self, forKey: .cooldownMinutes) ?? 15
    self.init(
      isEnabled: isEnabled,
      channels: channels,
      triggers: triggers,
      cooldownMinutes: cooldown
    )
  }
}

/// Unredacted push event emitted by `PushNotificationEventTracker` before sanitization.
public struct PushNotificationEvent: Equatable, Hashable, Sendable {
  /// Unique event identifier.
  public let id: UUID
  /// Event category.
  public let eventType: PushEventType
  /// Severity level.
  public let severity: PushEventSeverity
  /// Originating server profile identifier.
  public let serverID: UUID
  /// Originating server profile name.
  public let serverName: String
  /// Stable torrent identity hash or synthetic marker.
  public let torrentHash: String
  /// Torrent display name.
  public let torrentName: String
  /// Normalized tracker host, if applicable.
  public let trackerHost: String
  /// Event title.
  public let title: String
  /// Event subtitle.
  public let subtitle: String
  /// Event body message.
  public let body: String
  /// Event creation timestamp.
  public let timestamp: Date

  /// Creates a `PushNotificationEvent`.
  public init(
    id: UUID = UUID(),
    eventType: PushEventType,
    severity: PushEventSeverity,
    serverID: UUID,
    serverName: String,
    torrentHash: String = "",
    torrentName: String = "",
    trackerHost: String = "",
    title: String,
    subtitle: String,
    body: String,
    timestamp: Date = Date()
  ) {
    self.id = id
    self.eventType = eventType
    self.severity = severity
    self.serverID = serverID
    self.serverName = serverName
    self.torrentHash = torrentHash
    self.torrentName = torrentName
    self.trackerHost = trackerHost
    self.title = title
    self.subtitle = subtitle
    self.body = body
    self.timestamp = timestamp
  }
}

/// Compile-time redaction gate: push adapters only accept `RedactedPushEvent`.
public struct RedactedPushEvent: Equatable, Hashable, Sendable {
  /// Unique event identifier.
  public let id: UUID
  /// Event category.
  public let eventType: PushEventType
  /// Severity level.
  public let severity: PushEventSeverity
  /// Originating server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Stable torrent identity hash or synthetic marker.
  public let torrentHash: String
  /// Redacted torrent display name.
  public let torrentName: String
  /// Redacted tracker host.
  public let trackerHost: String
  /// Redacted event title.
  public let title: String
  /// Redacted event subtitle.
  public let subtitle: String
  /// Redacted event body message.
  public let body: String
  /// Event creation timestamp.
  public let timestamp: Date

  /// Sanitizes `raw` using `SensitiveTextRedactor` so passkeys never reach push providers.
  public init(sanitizing raw: PushNotificationEvent) {
    self.id = raw.id
    self.eventType = raw.eventType
    self.severity = raw.severity
    self.serverID = raw.serverID
    self.serverName = NotificationEventTracker.redactSensitiveText(raw.serverName)
    self.torrentHash = raw.torrentHash
    self.torrentName = NotificationEventTracker.redactSensitiveText(raw.torrentName)
    self.trackerHost = NotificationEventTracker.redactSensitiveText(raw.trackerHost)
    self.title = NotificationEventTracker.redactSensitiveText(raw.title)
    self.subtitle = NotificationEventTracker.redactSensitiveText(raw.subtitle)
    self.body = NotificationEventTracker.redactSensitiveText(raw.body)
    self.timestamp = raw.timestamp
  }
}

/// Deduplication key governing per-event push cooldown windows.
public struct PushCooldownKey: Hashable, Sendable {
  /// Originating server profile identifier.
  public let serverID: UUID
  /// Torrent identity hash or synthetic global marker.
  public let torrentHash: String
  /// Event category.
  public let eventType: PushEventType

  /// Creates a `PushCooldownKey`.
  public init(serverID: UUID, torrentHash: String, eventType: PushEventType) {
    self.serverID = serverID
    self.torrentHash = torrentHash
    self.eventType = eventType
  }
}

/// Stateful transition and cooldown tracker emitting `PushNotificationEvent` values.
public struct PushNotificationEventTracker: Equatable, Sendable {
  private struct TrackedTorrentState: Equatable, Sendable {
    let isCompleted: Bool
    let wasVerifying: Bool
    let hasTrackerError: Bool
    let hitAndRunStatus: HitAndRunStatus
  }

  private struct ActiveTrackerErrorEpisode: Equatable, Sendable {
    let firstSeenAt: Date
    let torrentHash: String
    let torrentName: String
    let trackerHost: String
    let errorMessage: String
    var hasEmitted: Bool
  }

  private static let maxCooldownEntries = 1_000
  private static let cooldownPruneBatchSize = 256
  /// Maximum individual tracker-error alerts per host per tick before burst collapse.
  public static let maxIndividualTrackerErrorsPerHostPerTick = 3

  private var hasTorrentBaseline: Bool = false
  private var previousTorrentsByID: [TorrentID: TrackedTorrentState] = [:]
  private var activeTrackerErrorsByID: [TorrentID: ActiveTrackerErrorEpisode] = [:]
  private var hasBeenConnected: Bool = false
  private var didNotifyCurrentDisconnect: Bool = false
  private var lastPortClosedNotified: Bool = false
  private var activeLowDiskPaths: Set<String> = []
  private var lastEmittedAt: [PushCooldownKey: Date] = [:]

  /// Creates an empty push notification event tracker.
  public init() {}

  /// True after an initial torrent snapshot establishes a baseline.
  public var hasBaseline: Bool {
    hasTorrentBaseline
  }

  /// Resets active-server state when switching profiles or reconnecting from scratch.
  public mutating func resetActiveServerBaseline() {
    hasTorrentBaseline = false
    previousTorrentsByID = [:]
    activeTrackerErrorsByID = [:]
    hasBeenConnected = false
    didNotifyCurrentDisconnect = false
    lastPortClosedNotified = false
    activeLowDiskPaths = []
  }

  /// Recomputes cached Hit & Run statuses after policy edits without triggering spurious alerts.
  public mutating func rebaselineHitAndRunStatuses(
    _ torrents: [Torrent],
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = []
  ) {
    for torrent in torrents {
      guard let existing = previousTorrentsByID[torrent.id] else { continue }
      let updatedStatus = policy.evaluate(for: torrent, trackerProfiles: trackerProfiles).status
      previousTorrentsByID[torrent.id] = TrackedTorrentState(
        isCompleted: existing.isCompleted,
        wasVerifying: existing.wasVerifying,
        hasTrackerError: existing.hasTrackerError,
        hitAndRunStatus: updatedStatus
      )
    }
  }

  /// Drops tracked state for removed torrents.
  public mutating func removeTorrents(_ torrents: [Torrent]) {
    for torrent in torrents {
      previousTorrentsByID.removeValue(forKey: torrent.id)
      activeTrackerErrorsByID.removeValue(forKey: torrent.id)
    }
  }

  /// Marks the active server as connected, re-arming disconnect alerts.
  public mutating func recordConnected() {
    hasBeenConnected = true
    didNotifyCurrentDisconnect = false
  }

  /// Emits a daemon-disconnected push event if enabled and past cooldown.
  public mutating func recordDisconnected(
    serverID: UUID,
    profileName: String,
    address: String,
    errorMessage: String,
    settings: PushNotificationSettings,
    now: Date = Date()
  ) -> PushNotificationEvent? {
    guard hasBeenConnected, !didNotifyCurrentDisconnect else {
      return nil
    }
    didNotifyCurrentDisconnect = true

    guard settings.hasActiveDeliveryTarget, settings.triggers.notifyOnDaemonDisconnected else {
      return nil
    }
    let key = PushCooldownKey(
      serverID: serverID,
      torrentHash: "__daemon__",
      eventType: .daemonDisconnected
    )
    guard shouldEmit(key: key, settings: settings, now: now) else {
      return nil
    }

    let sanitizedBody = NotificationEventTracker.redactSensitiveText(
      errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    let body =
      sanitizedBody.isEmpty
      ? L10n.format("Lost connection to %@.", address)
      : sanitizedBody
    return PushNotificationEvent(
      eventType: .daemonDisconnected,
      severity: .critical,
      serverID: serverID,
      serverName: profileName,
      torrentHash: "__daemon__",
      title: L10n.string("Daemon Disconnected"),
      subtitle: "\(profileName) (\(address))",
      body: body,
      timestamp: now
    )
  }

  /// Evaluates a full torrent snapshot against prior state and emits transition push events.
  public mutating func processTorrentSnapshot(
    _ torrents: [Torrent],
    serverID: UUID,
    profileName: String,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = [],
    settings: PushNotificationSettings,
    now: Date = Date()
  ) -> [PushNotificationEvent] {
    var nextStates: [TorrentID: TrackedTorrentState] = [:]
    nextStates.reserveCapacity(torrents.count)
    var seenIDs: Set<TorrentID> = []
    seenIDs.reserveCapacity(torrents.count)

    var events: [PushNotificationEvent] = []

    for torrent in torrents {
      seenIDs.insert(torrent.id)
      let currentState = TrackedTorrentState(
        isCompleted: torrent.isCompleted,
        wasVerifying: torrent.status == .check || torrent.status == .checkWait,
        hasTrackerError: torrent.hasTrackerAnnounceError,
        hitAndRunStatus: hitAndRunPolicy.evaluate(
          for: torrent,
          trackerProfiles: trackerProfiles
        ).status
      )
      nextStates[torrent.id] = currentState

      updateTrackerErrorEpisode(
        for: torrent, hasError: currentState.hasTrackerError, now: now)

      guard hasTorrentBaseline else { continue }
      let previous = previousTorrentsByID[torrent.id]
      evaluateImmediateTransitions(
        for: torrent,
        previous: previous,
        current: currentState,
        serverID: serverID,
        profileName: profileName,
        settings: settings,
        now: now,
        into: &events
      )
    }

    for id in Array(activeTrackerErrorsByID.keys) where !seenIDs.contains(id) {
      activeTrackerErrorsByID.removeValue(forKey: id)
    }

    let hadBaseline = hasTorrentBaseline
    previousTorrentsByID = nextStates
    hasTorrentBaseline = true

    if hadBaseline {
      events.append(
        contentsOf: evaluatePendingPersistentTrackerErrors(
          serverID: serverID,
          profileName: profileName,
          settings: settings,
          now: now
        )
      )
    }

    return events
  }

  /// Evaluates an incremental torrent delta and emits transition push events.
  public mutating func processTorrentDelta(
    updated: [Torrent],
    removedIDs: [TorrentID],
    serverID: UUID,
    profileName: String,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = [],
    settings: PushNotificationSettings,
    now: Date = Date()
  ) -> [PushNotificationEvent] {
    for id in removedIDs {
      previousTorrentsByID.removeValue(forKey: id)
      activeTrackerErrorsByID.removeValue(forKey: id)
    }

    var events: [PushNotificationEvent] = []

    for torrent in updated {
      let currentState = TrackedTorrentState(
        isCompleted: torrent.isCompleted,
        wasVerifying: torrent.status == .check || torrent.status == .checkWait,
        hasTrackerError: torrent.hasTrackerAnnounceError,
        hitAndRunStatus: hitAndRunPolicy.evaluate(
          for: torrent,
          trackerProfiles: trackerProfiles
        ).status
      )
      let previous = previousTorrentsByID[torrent.id]
      previousTorrentsByID[torrent.id] = currentState

      updateTrackerErrorEpisode(
        for: torrent, hasError: currentState.hasTrackerError, now: now)

      guard hasTorrentBaseline else { continue }
      evaluateImmediateTransitions(
        for: torrent,
        previous: previous,
        current: currentState,
        serverID: serverID,
        profileName: profileName,
        settings: settings,
        now: now,
        into: &events
      )
    }

    if hasTorrentBaseline {
      events.append(
        contentsOf: evaluatePendingPersistentTrackerErrors(
          serverID: serverID,
          profileName: profileName,
          settings: settings,
          now: now
        )
      )
    }

    return events
  }

  /// Emits push events for tracker error episodes that have persisted beyond the grace window.
  public mutating func evaluatePendingPersistentTrackerErrors(
    serverID: UUID,
    profileName: String,
    settings: PushNotificationSettings,
    now: Date = Date()
  ) -> [PushNotificationEvent] {
    guard
      hasTorrentBaseline,
      settings.hasActiveDeliveryTarget,
      settings.triggers.notifyOnPersistentTrackerError
    else {
      return []
    }

    let graceInterval = TimeInterval(max(0, settings.triggers.trackerErrorGraceMinutes) * 60)
    var eligibleIDsByHost: [String: [TorrentID]] = [:]
    for (id, episode) in activeTrackerErrorsByID {
      guard !episode.hasEmitted else { continue }
      guard now.timeIntervalSince(episode.firstSeenAt) >= graceInterval else { continue }
      let hostKey = episode.trackerHost.isEmpty ? "__unknown__" : episode.trackerHost
      eligibleIDsByHost[hostKey, default: []].append(id)
    }

    guard !eligibleIDsByHost.isEmpty else { return [] }

    var events: [PushNotificationEvent] = []
    for hostKey in eligibleIDsByHost.keys.sorted() {
      guard let groupIDs = eligibleIDsByHost[hostKey] else { continue }
      let sortedIDs = groupIDs.sorted()

      if sortedIDs.count <= Self.maxIndividualTrackerErrorsPerHostPerTick {
        for id in sortedIDs {
          guard var episode = activeTrackerErrorsByID[id] else { continue }
          episode.hasEmitted = true
          activeTrackerErrorsByID[id] = episode

          let cooldownKey = PushCooldownKey(
            serverID: serverID,
            torrentHash: episode.torrentHash,
            eventType: .persistentTrackerError
          )
          guard shouldEmit(key: cooldownKey, settings: settings, now: now) else { continue }

          let subtitle = episode.trackerHost.isEmpty ? profileName : episode.trackerHost
          events.append(
            PushNotificationEvent(
              eventType: .persistentTrackerError,
              severity: .warning,
              serverID: serverID,
              serverName: profileName,
              torrentHash: episode.torrentHash,
              torrentName: episode.torrentName,
              trackerHost: episode.trackerHost,
              title: L10n.string("Persistent Tracker Error"),
              subtitle: subtitle,
              body: "\(episode.torrentName): \(episode.errorMessage)",
              timestamp: now
            )
          )
        }
      } else {
        var episodes: [ActiveTrackerErrorEpisode] = []
        episodes.reserveCapacity(sortedIDs.count)
        for id in sortedIDs {
          guard var episode = activeTrackerErrorsByID[id] else { continue }
          episode.hasEmitted = true
          activeTrackerErrorsByID[id] = episode
          episodes.append(episode)
        }
        guard !episodes.isEmpty else { continue }

        let cooldownKey = PushCooldownKey(
          serverID: serverID,
          torrentHash: "__tracker_burst__:\(hostKey)",
          eventType: .persistentTrackerError
        )
        guard shouldEmit(key: cooldownKey, settings: settings, now: now) else { continue }

        let resolvedHost = hostKey == "__unknown__" ? "" : hostKey
        let subtitle = resolvedHost.isEmpty ? profileName : resolvedHost
        let sampleNames =
          episodes
          .prefix(2)
          .map { SensitiveTextRedactor.redactSensitiveText($0.torrentName) }
          .joined(separator: ", ")
        let firstError = SensitiveTextRedactor.redactSensitiveText(
          episodes[0].errorMessage
        )
        let hostLabel = resolvedHost.isEmpty ? profileName : resolvedHost
        let body = L10n.format(
          "%lld torrents on %@ reported tracker errors (e.g. %@): %@",
          Int64(episodes.count),
          hostLabel,
          sampleNames,
          firstError
        )

        events.append(
          PushNotificationEvent(
            eventType: .persistentTrackerError,
            severity: .warning,
            serverID: serverID,
            serverName: profileName,
            torrentHash: "",
            torrentName: "",
            trackerHost: resolvedHost,
            title: L10n.string("Persistent Tracker Error"),
            subtitle: subtitle,
            body: body,
            timestamp: now
          )
        )
      }
    }

    return events
  }

  /// Evaluates port reachability changes and emits an unreachable-port alert when applicable.
  public mutating func recordPortReachability(
    _ reachability: PortReachability,
    peerPort: Int?,
    serverID: UUID,
    profileName: String,
    settings: PushNotificationSettings,
    now: Date = Date()
  ) -> PushNotificationEvent? {
    switch reachability {
    case .open:
      lastPortClosedNotified = false
      return nil
    case .closed:
      guard !lastPortClosedNotified else { return nil }
      lastPortClosedNotified = true

      guard settings.hasActiveDeliveryTarget, settings.triggers.notifyOnPortUnreachable else {
        return nil
      }
      let key = PushCooldownKey(
        serverID: serverID,
        torrentHash: "__port__",
        eventType: .portUnreachable
      )
      guard shouldEmit(key: key, settings: settings, now: now) else {
        return nil
      }

      let body: String
      if let peerPort, peerPort > 0 {
        body = L10n.format("Peer listening port %lld is not reachable from peers.", Int64(peerPort))
      } else {
        body = L10n.string("Peer listening port is not reachable from peers.")
      }
      return PushNotificationEvent(
        eventType: .portUnreachable,
        severity: .warning,
        serverID: serverID,
        serverName: profileName,
        torrentHash: "__port__",
        title: L10n.string("Port Unreachable"),
        subtitle: profileName,
        body: body,
        timestamp: now
      )
    case .unknown, .testing, .failed:
      return nil
    }
  }

  /// Evaluates free disk space against threshold and emits a low-disk-space alert if needed.
  public mutating func recordDiskFreeSpace(
    _ freeSpace: FreeSpaceResult,
    serverID: UUID,
    profileName: String,
    settings: PushNotificationSettings,
    now: Date = Date()
  ) -> PushNotificationEvent? {
    guard freeSpace.hasKnownFreeSpace else {
      return nil
    }
    let thresholdGB = settings.triggers.lowDiskSpaceThresholdGB
    let effectiveThresholdGB =
      thresholdGB.isFinite && thresholdGB > 0 ? min(max(thresholdGB, 1), 10_000) : 20
    let thresholdBytes = Int64(effectiveThresholdGB * 1_073_741_824.0)
    let pathKey = freeSpace.path.isEmpty ? "__default__" : freeSpace.path

    if freeSpace.sizeBytes >= thresholdBytes {
      activeLowDiskPaths.remove(pathKey)
      return nil
    }

    guard !activeLowDiskPaths.contains(pathKey) else {
      return nil
    }
    activeLowDiskPaths.insert(pathKey)

    guard settings.hasActiveDeliveryTarget, settings.triggers.notifyOnLowDiskSpace else {
      return nil
    }
    let key = PushCooldownKey(
      serverID: serverID,
      torrentHash: "__disk__:\(pathKey)",
      eventType: .lowDiskSpace
    )
    guard shouldEmit(key: key, settings: settings, now: now) else {
      return nil
    }

    let availableText = Formatters.bytes(max(0, freeSpace.sizeBytes))
    let thresholdText = Formatters.bytes(thresholdBytes)
    let trimmedPath = freeSpace.path.trimmingCharacters(in: .whitespacesAndNewlines)
    let displayLocation: String
    if trimmedPath.isEmpty {
      displayLocation = L10n.string("Download Directory")
    } else {
      let rawComponent = URL(fileURLWithPath: trimmedPath).lastPathComponent
      displayLocation = rawComponent.isEmpty ? "/" : rawComponent
    }
    return PushNotificationEvent(
      eventType: .lowDiskSpace,
      severity: .critical,
      serverID: serverID,
      serverName: profileName,
      torrentHash: "__disk__",
      title: L10n.string("Low Disk Space"),
      subtitle: profileName,
      body: L10n.format(
        "Available space %@ is below threshold %@ (%@).",
        availableText,
        thresholdText,
        displayLocation
      ),
      timestamp: now
    )
  }

  private mutating func updateTrackerErrorEpisode(
    for torrent: Torrent,
    hasError: Bool,
    now: Date
  ) {
    guard hasError, let errorMessage = NotificationEventTracker.trackerErrorMessage(for: torrent)
    else {
      activeTrackerErrorsByID.removeValue(forKey: torrent.id)
      return
    }
    if let existing = activeTrackerErrorsByID[torrent.id] {
      activeTrackerErrorsByID[torrent.id] = ActiveTrackerErrorEpisode(
        firstSeenAt: existing.firstSeenAt,
        torrentHash: torrent.stableIdentityKey,
        torrentName: torrent.name,
        trackerHost: torrent.primaryTrackerHost ?? "",
        errorMessage: errorMessage,
        hasEmitted: existing.hasEmitted
      )
    } else {
      activeTrackerErrorsByID[torrent.id] = ActiveTrackerErrorEpisode(
        firstSeenAt: now,
        torrentHash: torrent.stableIdentityKey,
        torrentName: torrent.name,
        trackerHost: torrent.primaryTrackerHost ?? "",
        errorMessage: errorMessage,
        hasEmitted: false
      )
    }
  }

  private mutating func evaluateImmediateTransitions(
    for torrent: Torrent,
    previous: TrackedTorrentState?,
    current: TrackedTorrentState,
    serverID: UUID,
    profileName: String,
    settings: PushNotificationSettings,
    now: Date,
    into events: inout [PushNotificationEvent]
  ) {
    guard settings.hasActiveDeliveryTarget else { return }

    if settings.triggers.notifyOnDownloadCompleted,
      current.isCompleted,
      !current.wasVerifying,
      torrent.downloadedEver > 0
    {
      let transitionedFromIncomplete: Bool
      if let previous {
        transitionedFromIncomplete = !previous.isCompleted && !previous.wasVerifying
      } else {
        transitionedFromIncomplete = true
      }
      if transitionedFromIncomplete {
        let key = PushCooldownKey(
          serverID: serverID,
          torrentHash: torrent.stableIdentityKey,
          eventType: .downloadCompleted
        )
        if shouldEmit(key: key, settings: settings, now: now) {
          let sizeLabel =
            torrent.effectiveTotalBytes > 0
            ? " (\(Formatters.bytes(torrent.effectiveTotalBytes)))" : ""
          events.append(
            PushNotificationEvent(
              eventType: .downloadCompleted,
              severity: .info,
              serverID: serverID,
              serverName: profileName,
              torrentHash: torrent.stableIdentityKey,
              torrentName: torrent.name,
              trackerHost: torrent.primaryTrackerHost ?? "",
              title: L10n.string("Download Completed"),
              subtitle: profileName,
              body: "\(torrent.name)\(sizeLabel)",
              timestamp: now
            )
          )
        }
      }
    }

    if settings.triggers.notifyOnHitAndRunSatisfied,
      current.hitAndRunStatus == .satisfied,
      let previous,
      previous.hitAndRunStatus == .protected
    {
      let key = PushCooldownKey(
        serverID: serverID,
        torrentHash: torrent.stableIdentityKey,
        eventType: .hitAndRunSatisfied
      )
      if shouldEmit(key: key, settings: settings, now: now) {
        events.append(
          PushNotificationEvent(
            eventType: .hitAndRunSatisfied,
            severity: .info,
            serverID: serverID,
            serverName: profileName,
            torrentHash: torrent.stableIdentityKey,
            torrentName: torrent.name,
            trackerHost: torrent.primaryTrackerHost ?? "",
            title: L10n.string("H&R Requirement Satisfied"),
            subtitle: profileName,
            body: L10n.format("%@ has met its H&R seeding requirement.", torrent.name),
            timestamp: now
          )
        )
      }
    }
  }

  private mutating func shouldEmit(
    key: PushCooldownKey,
    settings: PushNotificationSettings,
    now: Date
  ) -> Bool {
    let cooldownSeconds = TimeInterval(max(0, settings.cooldownMinutes) * 60)
    if cooldownSeconds > 0, let previous = lastEmittedAt[key] {
      if now.timeIntervalSince(previous) < cooldownSeconds {
        return false
      }
    }
    lastEmittedAt[key] = now
    if lastEmittedAt.count > Self.maxCooldownEntries {
      pruneOldestCooldownEntries(cooldownSeconds: cooldownSeconds, now: now)
    }
    return true
  }

  private mutating func pruneOldestCooldownEntries(
    cooldownSeconds: TimeInterval,
    now: Date
  ) {
    let targetCount = max(0, Self.maxCooldownEntries - Self.cooldownPruneBatchSize)
    if cooldownSeconds > 0 {
      lastEmittedAt = lastEmittedAt.filter { _, timestamp in
        now.timeIntervalSince(timestamp) < cooldownSeconds
      }
    }
    let excess = lastEmittedAt.count - targetCount
    guard excess > 0 else { return }
    let sortedKeys = lastEmittedAt.sorted { $0.value < $1.value }.prefix(excess).map(\.key)
    for key in sortedKeys {
      lastEmittedAt.removeValue(forKey: key)
    }
  }
}
