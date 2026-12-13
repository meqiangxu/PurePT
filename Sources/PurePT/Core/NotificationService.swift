import Foundation
import UserNotifications

struct NotificationSettings: Codable, Equatable, Sendable {
  var isEnabled: Bool = false
  var notifyOnDownloadCompleted: Bool = true
  var notifyOnTrackerError: Bool = true
  var notifyOnDaemonDisconnected: Bool = true
  var notifyOnRSSAutoAdd: Bool = true
  var notifyOnQuotaAlert: Bool = true

  private enum CodingKeys: String, CodingKey {
    case isEnabled
    case notifyOnDownloadCompleted
    case notifyOnTrackerError
    case notifyOnDaemonDisconnected
    case notifyOnRSSAutoAdd
    case notifyOnQuotaAlert
  }

  init(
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

  init(from decoder: any Decoder) throws {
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

  var hasAnyEnabledEvent: Bool {
    isEnabled
      && (notifyOnDownloadCompleted
        || notifyOnTrackerError
        || notifyOnDaemonDisconnected
        || notifyOnRSSAutoAdd
        || notifyOnQuotaAlert)
  }
}

enum AppNotificationCategory: String, Equatable, Hashable, Sendable {
  case downloadCompleted = "download-completed"
  case trackerError = "tracker-error"
  case daemonDisconnected = "daemon-disconnected"
  case rssAutoAdded = "rss-auto-added"
  case trackerQuotaAlert = "tracker-quota-alert"
}

struct AppNotificationPayload: Equatable, Hashable, Sendable {
  let identifier: String
  let category: AppNotificationCategory
  let title: String
  let subtitle: String?
  let body: String
}

enum NotificationAuthorizationState: Equatable, Sendable {
  case unavailable
  case notDetermined
  case authorized
  case denied
}

protocol UserNotificationDelivering: Sendable {
  func authorizationStatus() async -> NotificationAuthorizationState
  func requestAuthorization() async throws -> Bool
  func deliver(_ payload: AppNotificationPayload) async throws
}

final class NoopNotificationDeliverer: UserNotificationDelivering {
  func authorizationStatus() async -> NotificationAuthorizationState {
    .unavailable
  }

  func requestAuthorization() async throws -> Bool {
    false
  }

  func deliver(_ payload: AppNotificationPayload) async throws {}
}

final class SystemNotificationDeliverer: UserNotificationDelivering, @unchecked Sendable {
  private final class ForegroundPresentationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
      _ center: UNUserNotificationCenter,
      willPresent notification: UNNotification,
      withCompletionHandler completionHandler:
        @escaping (UNNotificationPresentationOptions) -> Void
    ) {
      completionHandler([.banner, .list, .sound])
    }
  }

  private let lock = NSLock()
  private var delegateInstalled = false
  private let presentationDelegate = ForegroundPresentationDelegate()
  private let isBundleSupportedProvider: @Sendable () -> Bool

  init(
    isBundleSupportedProvider: @escaping @Sendable () -> Bool = {
      SystemNotificationDeliverer.isRunningInAppBundle
    }
  ) {
    self.isBundleSupportedProvider = isBundleSupportedProvider
  }

  static var isRunningInAppBundle: Bool {
    guard Bundle.main.bundleURL.pathExtension.lowercased() == "app" else {
      return false
    }
    guard let identifier = Bundle.main.bundleIdentifier, !identifier.isEmpty else {
      return false
    }
    return true
  }

  func authorizationStatus() async -> NotificationAuthorizationState {
    guard isBundleSupportedProvider() else {
      return .unavailable
    }
    let center = notificationCenter()
    let settings = await center.notificationSettings()
    switch settings.authorizationStatus {
    case .authorized, .provisional:
      return .authorized
    case .denied:
      return .denied
    case .notDetermined:
      return .notDetermined
    @unknown default:
      return .unavailable
    }
  }

  func requestAuthorization() async throws -> Bool {
    guard isBundleSupportedProvider() else {
      return false
    }
    let center = notificationCenter()
    return try await center.requestAuthorization(options: [.alert, .sound])
  }

  func deliver(_ payload: AppNotificationPayload) async throws {
    guard isBundleSupportedProvider() else {
      return
    }
    let status = await authorizationStatus()
    guard status == .authorized else {
      return
    }

    let content = UNMutableNotificationContent()
    content.title = payload.title
    if let subtitle = payload.subtitle, !subtitle.isEmpty {
      content.subtitle = subtitle
    }
    content.body = payload.body
    content.sound = .default

    let request = UNNotificationRequest(
      identifier: payload.identifier,
      content: content,
      trigger: nil
    )
    try await notificationCenter().add(request)
  }

  private func notificationCenter() -> UNUserNotificationCenter {
    let center = UNUserNotificationCenter.current()
    lock.withLock {
      if !delegateInstalled {
        center.delegate = presentationDelegate
        delegateInstalled = true
      }
    }
    return center
  }
}

struct NotificationEventTracker: Equatable, Sendable {
  private struct TorrentSnapshot: Equatable, Sendable {
    let isCompleted: Bool
    let wasVerifying: Bool
    let hasTrackerError: Bool
  }

  private var hasTorrentBaseline: Bool = false
  private var previousTorrentsByKey: [String: TorrentSnapshot] = [:]
  private var identityKeyByTorrentID: [Int: String] = [:]
  private var hasBeenConnected: Bool = false
  private var didNotifyCurrentDisconnect: Bool = false
  private var activeQuotaAlertIDs: Set<String> = []

  var hasBaseline: Bool {
    hasTorrentBaseline
  }

  mutating func reset() {
    hasTorrentBaseline = false
    previousTorrentsByKey = [:]
    identityKeyByTorrentID = [:]
    hasBeenConnected = false
    didNotifyCurrentDisconnect = false
    activeQuotaAlertIDs = []
  }

  mutating func removeTorrents(_ torrents: [Torrent]) {
    for torrent in torrents {
      let key = torrent.stableIdentityKey
      previousTorrentsByKey.removeValue(forKey: key)
      if let mappedKey = identityKeyByTorrentID[torrent.id], mappedKey == key {
        identityKeyByTorrentID.removeValue(forKey: torrent.id)
      }
    }
  }

  mutating func recordConnected() {
    hasBeenConnected = true
    didNotifyCurrentDisconnect = false
  }

  mutating func recordDisconnected(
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

    let sanitizedBody = Self.redactSensitiveText(
      errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    let body =
      sanitizedBody.isEmpty
      ? L10n.format("Lost connection to %@.", address)
      : sanitizedBody
    return AppNotificationPayload(
      identifier: "daemon-disconnected-\(UUID().uuidString)",
      category: .daemonDisconnected,
      title: L10n.string("Daemon Disconnected"),
      subtitle: "\(profileName) (\(address))",
      body: body
    )
  }

  mutating func processTorrentSnapshot(
    _ torrents: [Torrent],
    profileName: String,
    settings: NotificationSettings
  ) -> [AppNotificationPayload] {
    var nextSnapshots: [String: TorrentSnapshot] = [:]
    nextSnapshots.reserveCapacity(torrents.count)
    var nextIdentityKeysByID: [Int: String] = [:]
    nextIdentityKeysByID.reserveCapacity(torrents.count)

    var payloads: [AppNotificationPayload] = []

    for torrent in torrents {
      let key = torrent.stableIdentityKey
      let currentSnapshot = TorrentSnapshot(
        isCompleted: torrent.isCompleted,
        wasVerifying: torrent.status == .check || torrent.status == .checkWait,
        hasTrackerError: torrent.hasTrackerAnnounceError
      )
      nextSnapshots[key] = currentSnapshot
      nextIdentityKeysByID[torrent.id] = key

      guard hasTorrentBaseline else { continue }
      let previous = previousTorrentsByKey[key]
      Self.evaluateTransitions(
        for: torrent,
        previous: previous,
        current: currentSnapshot,
        profileName: profileName,
        settings: settings,
        into: &payloads
      )
    }

    previousTorrentsByKey = nextSnapshots
    identityKeyByTorrentID = nextIdentityKeysByID
    hasTorrentBaseline = true
    return payloads
  }

  mutating func processTorrentDelta(
    updated: [Torrent],
    removedIDs: [Int],
    profileName: String,
    settings: NotificationSettings
  ) -> [AppNotificationPayload] {
    guard !updated.isEmpty || !removedIDs.isEmpty else { return [] }

    for id in removedIDs {
      if let key = identityKeyByTorrentID.removeValue(forKey: id) {
        previousTorrentsByKey.removeValue(forKey: key)
      }
    }

    var payloads: [AppNotificationPayload] = []
    for torrent in updated {
      let key = torrent.stableIdentityKey
      let currentSnapshot = TorrentSnapshot(
        isCompleted: torrent.isCompleted,
        wasVerifying: torrent.status == .check || torrent.status == .checkWait,
        hasTrackerError: torrent.hasTrackerAnnounceError
      )
      let previous = previousTorrentsByKey[key]
      previousTorrentsByKey[key] = currentSnapshot
      identityKeyByTorrentID[torrent.id] = key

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
        let sizeLabel =
          torrent.effectiveTotalBytes > 0
          ? " (\(Formatters.bytes(torrent.effectiveTotalBytes)))" : ""
        payloads.append(
          AppNotificationPayload(
            identifier: "download-completed-\(torrent.id)-\(UUID().uuidString)",
            category: .downloadCompleted,
            title: L10n.string("Download Completed"),
            subtitle: profileName,
            body: "\(torrent.name)\(sizeLabel)"
          )
        )
      }
    }

    if settings.notifyOnTrackerError,
      current.hasTrackerError,
      previous?.hasTrackerError != true,
      let errorMessage = trackerErrorMessage(for: torrent)
    {
      let subtitle = torrent.primaryTrackerHost ?? profileName
      payloads.append(
        AppNotificationPayload(
          identifier: "tracker-error-\(torrent.id)-\(UUID().uuidString)",
          category: .trackerError,
          title: L10n.string("Tracker Error Detected"),
          subtitle: subtitle,
          body: "\(torrent.name): \(errorMessage)"
        )
      )
    }
  }

  mutating func processQuotaAlerts(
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

  static func trackerErrorMessage(for torrent: Torrent) -> String? {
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

  static func rssAutoAddedPayload(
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

  static func redactSensitiveText(_ text: String) -> String {
    SensitiveTextRedactor.redactSensitiveText(text)
  }
}
