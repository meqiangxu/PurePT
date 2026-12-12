import AppKit
import Foundation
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
