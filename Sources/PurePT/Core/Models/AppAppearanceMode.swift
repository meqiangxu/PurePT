import AppKit
import Foundation
import PurePTCore
import SwiftUI

/// User-selectable appearance mode for all PurePT windows, sheets, and popovers.
enum AppAppearanceMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case system
  case light
  case dark

  static let userDefaultsKey = "PurePT.appearanceMode"

  var id: String { rawValue }

  var label: String {
    switch self {
    case .system:
      return L10n.string("Follow System")
    case .light:
      return L10n.string("Light")
    case .dark:
      return L10n.string("Dark")
    }
  }

  var subtitle: String {
    switch self {
    case .system:
      return L10n.string("Automatically matches your macOS System Settings appearance.")
    case .light:
      return L10n.string("Always uses the Light theme across all windows and popovers.")
    case .dark:
      return L10n.string("Always uses the Dark theme across all windows and popovers.")
    }
  }

  var symbolName: String {
    switch self {
    case .system:
      return "circle.lefthalf.filled"
    case .light:
      return "sun.max.fill"
    case .dark:
      return "moon.stars.fill"
    }
  }

  var colorScheme: ColorScheme? {
    switch self {
    case .system:
      return nil
    case .light:
      return .light
    case .dark:
      return .dark
    }
  }

  var nsAppearanceName: NSAppearance.Name? {
    switch self {
    case .system:
      return nil
    case .light:
      return .aqua
    case .dark:
      return .darkAqua
    }
  }

  var nsAppearance: NSAppearance? {
    guard let nsAppearanceName else { return nil }
    return NSAppearance(named: nsAppearanceName)
  }

  static func loadPersisted(from userDefaults: UserDefaults = .standard) -> AppAppearanceMode {
    guard let rawValue = userDefaults.string(forKey: userDefaultsKey),
      let mode = AppAppearanceMode(rawValue: rawValue)
    else {
      return .system
    }
    return mode
  }
}

extension DiagnosticsInput {
  init(
    appVersion: String,
    appBuildNumber: String,
    environment: DiagnosticsEnvironment,
    profileKind: DaemonProfileKind,
    engineKind: EngineKind = .transmission,
    connectionKind: DiagnosticConnectionKind,
    daemonVersion: String?,
    rpcVersion: Int?,
    ptSafeModeEnabled: Bool,
    isDaemonPTSafe: Bool?,
    appearanceMode: AppAppearanceMode,
    torrentViewMode: TorrentViewMode,
    cardDensity: CardDensity,
    lastErrorCategory: DiagnosticErrorCategory,
    fleetSummary: DiagnosticsFleetSummary? = nil
  ) {
    let appearanceLabel: String
    switch appearanceMode {
    case .system:
      appearanceLabel = "Follow System"
    case .light:
      appearanceLabel = "Light"
    case .dark:
      appearanceLabel = "Dark"
    }

    let viewModeLabel: String
    switch torrentViewMode {
    case .cards:
      switch cardDensity {
      case .comfortable:
        viewModeLabel = "Cards (Comfortable)"
      case .compact:
        viewModeLabel = "Cards (Compact)"
      }
    case .compactTable:
      viewModeLabel = "Compact Table"
    }

    self.init(
      appVersion: appVersion,
      appBuildNumber: appBuildNumber,
      environment: environment,
      profileKind: profileKind,
      engineKind: engineKind,
      connectionKind: connectionKind,
      daemonVersion: daemonVersion,
      rpcVersion: rpcVersion,
      ptSafeModeEnabled: ptSafeModeEnabled,
      isDaemonPTSafe: isDaemonPTSafe,
      appearanceLabel: appearanceLabel,
      viewModeLabel: viewModeLabel,
      lastErrorCategory: lastErrorCategory,
      fleetSummary: fleetSummary
    )
  }
}
