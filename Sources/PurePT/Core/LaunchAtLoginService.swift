import Foundation
import PurePTCore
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
  private let statusProvider: @Sendable () -> SMAppService.Status
  private let registerHandler: @Sendable () throws -> Void
  private let unregisterHandler: @Sendable () throws -> Void

  init(
    isAppBundleProvider: @escaping @Sendable () -> Bool = {
      SystemNotificationDeliverer.isRunningInAppBundle
    },
    statusProvider: @escaping @Sendable () -> SMAppService.Status = {
      SMAppService.mainApp.status
    },
    registerHandler: @escaping @Sendable () throws -> Void = {
      try SMAppService.mainApp.register()
    },
    unregisterHandler: @escaping @Sendable () throws -> Void = {
      try SMAppService.mainApp.unregister()
    }
  ) {
    self.isAppBundleProvider = isAppBundleProvider
    self.statusProvider = statusProvider
    self.registerHandler = registerHandler
    self.unregisterHandler = unregisterHandler
  }

  var status: LaunchAtLoginStatus {
    guard isAppBundleProvider() else { return .unavailable }
    return Self.mapStatus(statusProvider())
  }

  func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
    guard isAppBundleProvider() else { return .unavailable }
    let currentStatus = Self.mapStatus(statusProvider())
    if enabled {
      if currentStatus == .enabled {
        return currentStatus
      }
      try registerHandler()
    } else {
      if currentStatus == .disabled {
        return currentStatus
      }
      try unregisterHandler()
    }
    return Self.mapStatus(statusProvider())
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
