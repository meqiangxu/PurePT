import Foundation
import PurePTCore

/// Presentation styles for the macOS menu bar speed indicator.
enum MenuBarDisplayMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case compactStacked
  case iconOnlyWhenIdle
  case inlineMonospaced

  var id: String { rawValue }

  var label: String {
    switch self {
    case .compactStacked:
      return L10n.string("Compact Stacked")
    case .iconOnlyWhenIdle:
      return L10n.string("Icon Only When Idle")
    case .inlineMonospaced:
      return L10n.string("Inline Monospaced")
    }
  }

  var subtitle: String {
    switch self {
    case .compactStacked:
      return L10n.string("Always shows a fixed-width two-line ↑ / ↓ speed readout.")
    case .iconOnlyWhenIdle:
      return L10n.string("Collapses to the PurePT icon at 0 B/s and expands when transferring.")
    case .inlineMonospaced:
      return L10n.string("Single-line fixed-width monospaced ↑ and ↓ speed readout.")
    }
  }
}
