import Foundation
import UserNotifications

struct NotificationSettings: Codable, Equatable, Sendable {
  var isEnabled: Bool = false
  var notifyOnDownloadCompleted: Bool = true
  var notifyOnTrackerError: Bool = true
  var notifyOnDaemonDisconnected: Bool = true

  var hasAnyEnabledEvent: Bool {
    isEnabled
      && (notifyOnDownloadCompleted || notifyOnTrackerError || notifyOnDaemonDisconnected)
  }
}

enum AppNotificationCategory: String, Equatable, Hashable, Sendable {
  case downloadCompleted = "download-completed"
  case trackerError = "tracker-error"
  case daemonDisconnected = "daemon-disconnected"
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
  private var previousTorrentsByID: [Int: TorrentSnapshot] = [:]
  private var hasBeenConnected: Bool = false
  private var didNotifyCurrentDisconnect: Bool = false

  var hasBaseline: Bool {
    hasTorrentBaseline
  }

  mutating func reset() {
    hasTorrentBaseline = false
    previousTorrentsByID = [:]
    hasBeenConnected = false
    didNotifyCurrentDisconnect = false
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
    var nextSnapshots: [Int: TorrentSnapshot] = [:]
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

  mutating func processTorrentDelta(
    updated: [Torrent],
    removedIDs: [Int],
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
      let previous,
      !previous.isCompleted,
      !previous.wasVerifying,
      current.isCompleted
    {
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

  static func trackerErrorMessage(for torrent: Torrent) -> String? {
    guard torrent.hasTrackerAnnounceError else { return nil }

    let rawMessage: String
    if !torrent.trimmedErrorString.isEmpty && torrent.error != 3 {
      rawMessage = torrent.trimmedErrorString
    } else if let failing = torrent.trackerStats.first(where: {
      $0.hasAnnounced && !$0.lastAnnounceSucceeded
    }) {
      let result = failing.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
      rawMessage = result.isEmpty ? "Tracker announce failed (\(failing.displayHost))" : result
    } else if let fallback = torrent.displayErrorMessage, !fallback.isEmpty {
      rawMessage = fallback
    } else {
      rawMessage = torrent.errorCategoryLabel
    }

    return redactSensitiveText(rawMessage)
  }

  private static let sensitiveTextRegex: NSRegularExpression? = {
    let pattern =
      #"(?i)((?:^|[?&\s,(])(?:[a-z0-9_-]*(?:passkey|key|token|auth|torrent_pass)"#
      + #"[a-z0-9_-]*)=)([^&\s"',)]+)"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  static func redactSensitiveText(_ text: String) -> String {
    guard !text.isEmpty, let regex = sensitiveTextRegex else { return text }
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.stringByReplacingMatches(
      in: text,
      options: [],
      range: fullRange,
      withTemplate: "$1REDACTED"
    )
  }
}
