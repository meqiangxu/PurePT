import Foundation

/// User preferences controlling local notification delivery per event type.
public struct NotificationSettings: Codable, Equatable, Sendable {
  /// Global toggle enabling or disabling local notifications.
  public var isEnabled: Bool = false
  /// Whether completed downloads emit notifications.
  public var notifyOnDownloadCompleted: Bool = true
  /// Whether tracker announce errors emit notifications.
  public var notifyOnTrackerError: Bool = true
  /// Whether daemon disconnects emit notifications.
  public var notifyOnDaemonDisconnected: Bool = true
  /// Whether RSS rule auto-adds emit notifications.
  public var notifyOnRSSAutoAdd: Bool = true
  /// Whether tracker quota alerts emit notifications.
  public var notifyOnQuotaAlert: Bool = true

  private enum CodingKeys: String, CodingKey {
    case isEnabled
    case notifyOnDownloadCompleted
    case notifyOnTrackerError
    case notifyOnDaemonDisconnected
    case notifyOnRSSAutoAdd
    case notifyOnQuotaAlert
  }

  /// Creates notification settings with optional per-category flags.
  public init(
    isEnabled: Bool = false,
    notifyOnDownloadCompleted: Bool = true,
    notifyOnTrackerError: Bool = true,
    notifyOnDaemonDisconnected: Bool = true,
    notifyOnRSSAutoAdd: Bool = true,
    notifyOnQuotaAlert: Bool = true
  ) {
    self.isEnabled = isEnabled
    self.notifyOnDownloadCompleted = notifyOnDownloadCompleted
    self.notifyOnTrackerError = notifyOnTrackerError
    self.notifyOnDaemonDisconnected = notifyOnDaemonDisconnected
    self.notifyOnRSSAutoAdd = notifyOnRSSAutoAdd
    self.notifyOnQuotaAlert = notifyOnQuotaAlert
  }

  /// Decodes notification settings while defaulting missing keys safely.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
    self.notifyOnDownloadCompleted =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnDownloadCompleted) ?? true
    self.notifyOnTrackerError =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnTrackerError) ?? true
    self.notifyOnDaemonDisconnected =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnDaemonDisconnected) ?? true
    self.notifyOnRSSAutoAdd =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnRSSAutoAdd) ?? true
    self.notifyOnQuotaAlert =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnQuotaAlert) ?? true
  }

  /// True when notifications are enabled and at least one category is active.
  public var hasAnyEnabledEvent: Bool {
    isEnabled
      && (notifyOnDownloadCompleted
        || notifyOnTrackerError
        || notifyOnDaemonDisconnected
        || notifyOnRSSAutoAdd
        || notifyOnQuotaAlert)
  }
}

/// Categories for local notifications produced by PurePT.
public enum AppNotificationCategory: String, Equatable, Hashable, Sendable {
  /// A torrent transitioned to completed.
  case downloadCompleted = "download-completed"
  /// A torrent reported a tracker announce error.
  case trackerError = "tracker-error"
  /// Connection to the daemon was lost.
  case daemonDisconnected = "daemon-disconnected"
  /// An RSS rule automatically queued a torrent.
  case rssAutoAdded = "rss-auto-added"
  /// A tracker quota alert was triggered.
  case trackerQuotaAlert = "tracker-quota-alert"
}

/// Platform-agnostic payload describing a local notification.
public struct AppNotificationPayload: Equatable, Hashable, Sendable {
  /// Unique notification request identifier.
  public let identifier: String
  /// Logical notification category.
  public let category: AppNotificationCategory
  /// Primary title text.
  public let title: String
  /// Optional secondary subtitle text.
  public let subtitle: String?
  /// Redacted notification body text.
  public let body: String

  /// Creates a notification payload.
  public init(
    identifier: String,
    category: AppNotificationCategory,
    title: String,
    subtitle: String?,
    body: String
  ) {
    self.identifier = identifier
    self.category = category
    self.title = title
    self.subtitle = subtitle
    self.body = body
  }
}

/// Authorization status reported by the host platform notification center.
public enum NotificationAuthorizationState: Equatable, Sendable {
  /// Host environment cannot deliver local notifications.
  case unavailable
  /// User has not yet been prompted for notification permission.
  case notDetermined
  /// Notification delivery is authorized.
  case authorized
  /// Notification delivery was denied by the user.
  case denied
}

/// Abstraction over platform notification delivery for testability and cross-platform support.
public protocol UserNotificationDelivering: Sendable {
  /// Returns the current notification authorization state.
  func authorizationStatus() async -> NotificationAuthorizationState
  /// Prompts the user for notification authorization if applicable.
  func requestAuthorization() async throws -> Bool
  /// Delivers a notification payload.
  func deliver(_ payload: AppNotificationPayload) async throws
}

/// No-op notification deliverer used in unit tests and headless contexts.
public final class NoopNotificationDeliverer: UserNotificationDelivering {
  /// Creates a no-op notification deliverer.
  public init() {}

  /// Always reports `.unavailable`.
  public func authorizationStatus() async -> NotificationAuthorizationState {
    .unavailable
  }

  /// Always returns `false` without prompting.
  public func requestAuthorization() async throws -> Bool {
    false
  }

  /// Ignores all notification deliveries.
  public func deliver(_ payload: AppNotificationPayload) async throws {}
}

/// Pure state-transition tracker emitting deduplicated local notification payloads.
public struct NotificationEventTracker: Equatable, Sendable {
  private struct TorrentSnapshot: Equatable, Sendable {
    let isCompleted: Bool
    let wasVerifying: Bool
    let hasTrackerError: Bool
  }

  private var hasTorrentBaseline: Bool = false
  private var previousTorrentsByID: [TorrentID: TorrentSnapshot] = [:]
  private var hasBeenConnected: Bool = false
  private var didNotifyCurrentDisconnect: Bool = false
  private var activeQuotaAlertIDs: Set<String> = []

  /// Creates an empty notification event tracker.
  public init() {}

  /// True after an initial torrent snapshot has established a baseline.
  public var hasBaseline: Bool {
    hasTorrentBaseline
  }

  /// Resets all tracked torrent and connection state.
  public mutating func reset() {
    hasTorrentBaseline = false
    previousTorrentsByID = [:]
    hasBeenConnected = false
    didNotifyCurrentDisconnect = false
    activeQuotaAlertIDs = []
  }

  /// Removes tracked state for the specified torrents.
  public mutating func removeTorrents(_ torrents: [Torrent]) {
    for torrent in torrents {
      previousTorrentsByID.removeValue(forKey: torrent.id)
    }
  }

  /// Records that the daemon connection succeeded, re-arming disconnect alerts.
  public mutating func recordConnected() {
    hasBeenConnected = true
    didNotifyCurrentDisconnect = false
  }

  /// Emits a redacted disconnect payload once per connection drop when enabled.
  public mutating func recordDisconnected(
    profileName: String,
    address: String,
    errorMessage: String,
    settings: NotificationSettings
  ) -> AppNotificationPayload? {
    guard hasBeenConnected, !didNotifyCurrentDisconnect else {
      return nil
    }
    didNotifyCurrentDisconnect = true

    guard settings.isEnabled, settings.notifyOnDaemonDisconnected else {
      return nil
    }

    let safeProfileName = Self.redactSensitiveText(profileName)
    let safeAddress = Self.redactSensitiveText(address)
    let sanitizedBody = Self.redactSensitiveText(
      errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    let body =
      sanitizedBody.isEmpty
      ? L10n.format("Lost connection to %@.", safeAddress)
      : sanitizedBody
    return AppNotificationPayload(
      identifier: "daemon-disconnected-\(UUID().uuidString)",
      category: .daemonDisconnected,
      title: L10n.string("Daemon Disconnected"),
      subtitle: "\(safeProfileName) (\(safeAddress))",
      body: body
    )
  }

  /// Evaluates a full torrent snapshot against prior state and emits transition notifications.
  public mutating func processTorrentSnapshot(
    _ torrents: [Torrent],
    profileName: String,
    settings: NotificationSettings
  ) -> [AppNotificationPayload] {
    var nextSnapshots: [TorrentID: TorrentSnapshot] = [:]
    nextSnapshots.reserveCapacity(torrents.count)

    var payloads: [AppNotificationPayload] = []

    for torrent in torrents {
      let currentSnapshot = TorrentSnapshot(
        isCompleted: torrent.isCompleted,
        wasVerifying: torrent.status == .check || torrent.status == .checkWait,
        hasTrackerError: torrent.hasTrackerAnnounceError
      )
      nextSnapshots[torrent.id] = currentSnapshot

      guard hasTorrentBaseline else { continue }
      let previous = previousTorrentsByID[torrent.id]
      Self.evaluateTransitions(
        for: torrent,
        previous: previous,
        current: currentSnapshot,
        profileName: profileName,
        settings: settings,
        into: &payloads
      )
    }

    previousTorrentsByID = nextSnapshots
    hasTorrentBaseline = true
    return payloads
  }

  /// Evaluates an incremental torrent delta and emits transition notifications.
  public mutating func processTorrentDelta(
    updated: [Torrent],
    removedIDs: [TorrentID],
    profileName: String,
    settings: NotificationSettings
  ) -> [AppNotificationPayload] {
    guard !updated.isEmpty || !removedIDs.isEmpty else { return [] }

    for id in removedIDs {
      previousTorrentsByID.removeValue(forKey: id)
    }

    var payloads: [AppNotificationPayload] = []
    for torrent in updated {
      let currentSnapshot = TorrentSnapshot(
        isCompleted: torrent.isCompleted,
        wasVerifying: torrent.status == .check || torrent.status == .checkWait,
        hasTrackerError: torrent.hasTrackerAnnounceError
      )
      let previous = previousTorrentsByID[torrent.id]
      previousTorrentsByID[torrent.id] = currentSnapshot

      guard hasTorrentBaseline else { continue }
      Self.evaluateTransitions(
        for: torrent,
        previous: previous,
        current: currentSnapshot,
        profileName: profileName,
        settings: settings,
        into: &payloads
      )
    }

    return payloads
  }

  private static func evaluateTransitions(
    for torrent: Torrent,
    previous: TorrentSnapshot?,
    current: TorrentSnapshot,
    profileName: String,
    settings: NotificationSettings,
    into payloads: inout [AppNotificationPayload]
  ) {
    guard settings.isEnabled else { return }

    if settings.notifyOnDownloadCompleted,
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
        let safeProfileName = Self.redactSensitiveText(profileName)
        let safeTorrentName = Self.redactSensitiveText(torrent.name)
        let sizeLabel =
          torrent.effectiveTotalBytes > 0
          ? " (\(Formatters.bytes(torrent.effectiveTotalBytes)))" : ""
        payloads.append(
          AppNotificationPayload(
            identifier: "download-completed-\(torrent.id)-\(UUID().uuidString)",
            category: .downloadCompleted,
            title: L10n.string("Download Completed"),
            subtitle: safeProfileName,
            body: "\(safeTorrentName)\(sizeLabel)"
          )
        )
      }
    }

    if settings.notifyOnTrackerError,
      current.hasTrackerError,
      previous?.hasTrackerError != true,
      let errorMessage = trackerErrorMessage(for: torrent)
    {
      let subtitle = Self.redactSensitiveText(torrent.primaryTrackerHost ?? profileName)
      let safeTorrentName = Self.redactSensitiveText(torrent.name)
      payloads.append(
        AppNotificationPayload(
          identifier: "tracker-error-\(torrent.id)-\(UUID().uuidString)",
          category: .trackerError,
          title: L10n.string("Tracker Error Detected"),
          subtitle: subtitle,
          body: "\(safeTorrentName): \(errorMessage)"
        )
      )
    }
  }

  /// Emits newly triggered tracker quota alerts while deduplicating active alerts.
  public mutating func processQuotaAlerts(
    _ alerts: [TrackerQuotaAlert],
    profileName: String,
    settings: NotificationSettings
  ) -> [AppNotificationPayload] {
    let currentIDs = Set(alerts.map(\.id))
    let newlyTriggered = alerts.filter { !activeQuotaAlertIDs.contains($0.id) }
    activeQuotaAlertIDs = currentIDs

    guard settings.isEnabled, settings.notifyOnQuotaAlert, !newlyTriggered.isEmpty else {
      return []
    }

    let safeProfile = Self.redactSensitiveText(profileName)
    return newlyTriggered.map { alert in
      let safeSubtitle = Self.redactSensitiveText(alert.subtitle)
      let safeDetail = Self.redactSensitiveText(alert.detail)
      return AppNotificationPayload(
        identifier: "tracker-quota-alert-\(alert.id)-\(UUID().uuidString)",
        category: .trackerQuotaAlert,
        title: Self.redactSensitiveText(alert.title),
        subtitle: "\(safeProfile) · \(safeSubtitle)",
        body: safeDetail
      )
    }
  }

  /// Builds a redacted tracker error message for a torrent if it has an active error.
  public static func trackerErrorMessage(for torrent: Torrent) -> String? {
    guard torrent.hasTrackerAnnounceError else { return nil }

    let rawMessage: String
    if !torrent.trimmedErrorString.isEmpty && torrent.error != 3 {
      rawMessage = torrent.trimmedErrorString
    } else if let failing = torrent.trackerStats.first(where: {
      $0.hasAnnounced && !$0.lastAnnounceSucceeded
    }) {
      let result = failing.redactedLastAnnounceResult
      rawMessage =
        result.isEmpty
        ? L10n.format("Tracker announce failed (%@)", failing.displayHost)
        : result
    } else if let fallback = torrent.displayErrorMessage, !fallback.isEmpty {
      rawMessage = fallback
    } else {
      rawMessage = torrent.errorCategoryLabel
    }

    return redactSensitiveText(rawMessage)
  }

  /// Builds a notification payload for an RSS rule auto-add event when enabled.
  public static func rssAutoAddedPayload(
    torrentName: String,
    feedName: String,
    ruleName: String,
    settings: NotificationSettings
  ) -> AppNotificationPayload? {
    guard settings.isEnabled, settings.notifyOnRSSAutoAdd else { return nil }
    let safeTorrentName = redactSensitiveText(torrentName)
    let safeFeedName = redactSensitiveText(feedName)
    let safeRuleName = redactSensitiveText(ruleName)
    return AppNotificationPayload(
      identifier: "rss-auto-added-\(UUID().uuidString)",
      category: .rssAutoAdded,
      title: L10n.string("RSS Rule Auto-Added Torrent"),
      subtitle: "\(safeFeedName) · \(safeRuleName)",
      body: safeTorrentName
    )
  }

  /// Redacts passkeys, credentials, and sensitive URLs from notification text.
  public static func redactSensitiveText(_ text: String) -> String {
    SensitiveTextRedactor.redactSensitiveText(text)
  }
}
