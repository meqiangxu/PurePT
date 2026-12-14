import Foundation
import PurePTCore
import UserNotifications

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
