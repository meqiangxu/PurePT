import Foundation

/// Presentation styles for the macOS menu bar speed indicator.
enum MenuBarDisplayMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case compactStacked
  case iconOnlyWhenIdle
  case inlineMonospaced

  var id: String { rawValue }

  var label: String {
    switch self {
    case .compactStacked:
      return "Compact Stacked"
    case .iconOnlyWhenIdle:
      return "Icon Only When Idle"
    case .inlineMonospaced:
      return "Inline Monospaced"
    }
  }

  var subtitle: String {
    switch self {
    case .compactStacked:
      return "Always shows a fixed-width two-line ↑ / ↓ speed readout."
    case .iconOnlyWhenIdle:
      return "Collapses to the PurePT icon at 0 B/s and expands when transferring."
    case .inlineMonospaced:
      return "Single-line fixed-width monospaced ↑ and ↓ speed readout."
    }
  }
}
