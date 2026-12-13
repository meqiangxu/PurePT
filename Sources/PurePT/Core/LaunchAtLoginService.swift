import Foundation
import ServiceManagement

enum LaunchAtLoginStatus: Equatable, Sendable {
  case enabled
  case disabled
  case requiresApproval
  case unavailable

  var isEnabled: Bool {
    self == .enabled || self == .requiresApproval
  }

  var summary: String {
    switch self {
    case .enabled:
      return L10n.string("PurePT will launch automatically when you log in.")
    case .disabled:
      return L10n.string("PurePT does not launch automatically at login.")
    case .requiresApproval:
      return L10n.string("Approval required in System Settings → General → Login Items.")
    case .unavailable:
      return L10n.string("Available when running from the packaged PurePT.app bundle.")
    }
  }
}

protocol LaunchAtLoginManaging: Sendable {
  var status: LaunchAtLoginStatus { get }
  func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus
  func openSystemSettingsLoginItems()
}

struct SystemLaunchAtLoginService: LaunchAtLoginManaging {
  private let isAppBundleProvider: @Sendable () -> Bool

  init(
    isAppBundleProvider: @escaping @Sendable () -> Bool = {
      SystemNotificationDeliverer.isRunningInAppBundle
    }
  ) {
    self.isAppBundleProvider = isAppBundleProvider
  }

  var status: LaunchAtLoginStatus {
    guard isAppBundleProvider() else { return .unavailable }
    return Self.mapStatus(SMAppService.mainApp.status)
  }

  func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
    guard isAppBundleProvider() else { return .unavailable }
    if enabled {
      try SMAppService.mainApp.register()
    } else {
      try SMAppService.mainApp.unregister()
    }
    return Self.mapStatus(SMAppService.mainApp.status)
  }

  func openSystemSettingsLoginItems() {
    guard isAppBundleProvider() else { return }
    SMAppService.openSystemSettingsLoginItems()
  }

  private static func mapStatus(_ status: SMAppService.Status) -> LaunchAtLoginStatus {
    switch status {
    case .enabled:
      return .enabled
    case .requiresApproval:
      return .requiresApproval
    case .notRegistered, .notFound:
      return .disabled
    @unknown default:
      return .disabled
    }
  }
}

struct NoopLaunchAtLoginService: LaunchAtLoginManaging {
  var status: LaunchAtLoginStatus { .unavailable }

  func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
    .unavailable
  }

  func openSystemSettingsLoginItems() {}
}
