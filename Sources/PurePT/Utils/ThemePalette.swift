import AppKit
import PurePTCore
import SwiftUI

/// Light/Dark RGB color pair backed by `TrackerRGB` for deterministic contrast verification.
struct AdaptiveColorPair: Equatable, Hashable, Sendable {
  let light: TrackerRGB
  let dark: TrackerRGB

  func rgb(for colorScheme: ColorScheme) -> TrackerRGB {
    colorScheme == .dark ? dark : light
  }

  func color(for colorScheme: ColorScheme) -> Color {
    rgb(for: colorScheme).swiftUIColor
  }
}

/// Light/Dark pill styling with WCAG-verified foreground, fill, and border colors.
struct AdaptivePillPalette: Equatable, Hashable, Sendable {
  let name: String
  let lightForeground: TrackerRGB
  let darkForeground: TrackerRGB
  let lightFill: TrackerRGB
  let darkFill: TrackerRGB
  let lightBorder: TrackerRGB
  let darkBorder: TrackerRGB

  func foregroundRGB(for colorScheme: ColorScheme) -> TrackerRGB {
    colorScheme == .dark ? darkForeground : lightForeground
  }

  func fillRGB(for colorScheme: ColorScheme) -> TrackerRGB {
    colorScheme == .dark ? darkFill : lightFill
  }

  func borderRGB(for colorScheme: ColorScheme) -> TrackerRGB {
    colorScheme == .dark ? darkBorder : lightBorder
  }

  func foregroundColor(for colorScheme: ColorScheme) -> Color {
    foregroundRGB(for: colorScheme).swiftUIColor
  }

  func fillColor(for colorScheme: ColorScheme) -> Color {
    fillRGB(for: colorScheme).swiftUIColor
  }

  func borderColor(for colorScheme: ColorScheme) -> Color {
    borderRGB(for: colorScheme).swiftUIColor
  }
}

/// Centralized adaptive surfaces, borders, and semantic colors for Light and Dark Mode.
enum ThemePalette {
  // MARK: - Throughput Colors

  static let throughputUpload = AdaptiveColorPair(
    light: TrackerRGB(red: 0.04, green: 0.47, blue: 0.24),
    dark: TrackerRGB(red: 0.28, green: 0.84, blue: 0.52)
  )

  static let throughputDownload = AdaptiveColorPair(
    light: TrackerRGB(red: 0.08, green: 0.36, blue: 0.78),
    dark: TrackerRGB(red: 0.38, green: 0.72, blue: 1.00)
  )

  // MARK: - Semantic Badge & Banner Colors

  static let warningForegroundPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.54, green: 0.28, blue: 0.02),
    dark: TrackerRGB(red: 0.98, green: 0.74, blue: 0.32)
  )

  static let warningFillPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.99, green: 0.94, blue: 0.86),
    dark: TrackerRGB(red: 0.27, green: 0.18, blue: 0.07)
  )

  static let warningBorderPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.84, green: 0.56, blue: 0.22),
    dark: TrackerRGB(red: 0.64, green: 0.44, blue: 0.16)
  )

  static let successForegroundPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.05, green: 0.41, blue: 0.20),
    dark: TrackerRGB(red: 0.44, green: 0.88, blue: 0.60)
  )

  static let successFillPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.89, green: 0.97, blue: 0.92),
    dark: TrackerRGB(red: 0.10, green: 0.24, blue: 0.16)
  )

  static let successBorderPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.28, green: 0.68, blue: 0.44),
    dark: TrackerRGB(red: 0.22, green: 0.54, blue: 0.34)
  )

  static let dangerForegroundPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.64, green: 0.10, blue: 0.12),
    dark: TrackerRGB(red: 0.99, green: 0.56, blue: 0.56)
  )

  static let dangerFillPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.99, green: 0.91, blue: 0.91),
    dark: TrackerRGB(red: 0.29, green: 0.11, blue: 0.12)
  )

  static let dangerBorderPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.84, green: 0.36, blue: 0.36),
    dark: TrackerRGB(red: 0.66, green: 0.24, blue: 0.25)
  )

  static let criticalBannerFillPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.74, green: 0.11, blue: 0.14),
    dark: TrackerRGB(red: 0.62, green: 0.12, blue: 0.15)
  )

  static let criticalBannerBorderPair = AdaptiveColorPair(
    light: TrackerRGB(red: 0.56, green: 0.08, blue: 0.10),
    dark: TrackerRGB(red: 0.86, green: 0.28, blue: 0.30)
  )

  // MARK: - Curated Label Pill Palette (8 WCAG AA Pairs)

  static let labelPalette: [AdaptivePillPalette] = [
    AdaptivePillPalette(
      name: "Cobalt",
      lightForeground: TrackerRGB(red: 0.09, green: 0.30, blue: 0.72),
      darkForeground: TrackerRGB(red: 0.55, green: 0.76, blue: 1.00),
      lightFill: TrackerRGB(red: 0.90, green: 0.94, blue: 0.99),
      darkFill: TrackerRGB(red: 0.13, green: 0.21, blue: 0.34),
      lightBorder: TrackerRGB(red: 0.62, green: 0.76, blue: 0.94),
      darkBorder: TrackerRGB(red: 0.26, green: 0.42, blue: 0.66)
    ),
    AdaptivePillPalette(
      name: "Teal",
      lightForeground: TrackerRGB(red: 0.04, green: 0.40, blue: 0.44),
      darkForeground: TrackerRGB(red: 0.40, green: 0.84, blue: 0.86),
      lightFill: TrackerRGB(red: 0.89, green: 0.96, blue: 0.97),
      darkFill: TrackerRGB(red: 0.11, green: 0.24, blue: 0.26),
      lightBorder: TrackerRGB(red: 0.56, green: 0.80, blue: 0.82),
      darkBorder: TrackerRGB(red: 0.22, green: 0.48, blue: 0.52)
    ),
    AdaptivePillPalette(
      name: "Indigo",
      lightForeground: TrackerRGB(red: 0.24, green: 0.20, blue: 0.68),
      darkForeground: TrackerRGB(red: 0.70, green: 0.69, blue: 1.00),
      lightFill: TrackerRGB(red: 0.92, green: 0.91, blue: 0.99),
      darkFill: TrackerRGB(red: 0.17, green: 0.16, blue: 0.32),
      lightBorder: TrackerRGB(red: 0.68, green: 0.66, blue: 0.92),
      darkBorder: TrackerRGB(red: 0.34, green: 0.33, blue: 0.62)
    ),
    AdaptivePillPalette(
      name: "Purple",
      lightForeground: TrackerRGB(red: 0.42, green: 0.16, blue: 0.64),
      darkForeground: TrackerRGB(red: 0.80, green: 0.66, blue: 1.00),
      lightFill: TrackerRGB(red: 0.95, green: 0.91, blue: 0.99),
      darkFill: TrackerRGB(red: 0.22, green: 0.14, blue: 0.31),
      lightBorder: TrackerRGB(red: 0.78, green: 0.64, blue: 0.92),
      darkBorder: TrackerRGB(red: 0.44, green: 0.28, blue: 0.60)
    ),
    AdaptivePillPalette(
      name: "Emerald",
      lightForeground: TrackerRGB(red: 0.05, green: 0.43, blue: 0.26),
      darkForeground: TrackerRGB(red: 0.42, green: 0.86, blue: 0.62),
      lightFill: TrackerRGB(red: 0.89, green: 0.97, blue: 0.93),
      darkFill: TrackerRGB(red: 0.11, green: 0.24, blue: 0.17),
      lightBorder: TrackerRGB(red: 0.56, green: 0.82, blue: 0.68),
      darkBorder: TrackerRGB(red: 0.22, green: 0.48, blue: 0.34)
    ),
    AdaptivePillPalette(
      name: "Amber",
      lightForeground: TrackerRGB(red: 0.48, green: 0.32, blue: 0.03),
      darkForeground: TrackerRGB(red: 0.94, green: 0.74, blue: 0.34),
      lightFill: TrackerRGB(red: 0.98, green: 0.95, blue: 0.88),
      darkFill: TrackerRGB(red: 0.26, green: 0.19, blue: 0.09),
      lightBorder: TrackerRGB(red: 0.84, green: 0.70, blue: 0.42),
      darkBorder: TrackerRGB(red: 0.52, green: 0.38, blue: 0.18)
    ),
    AdaptivePillPalette(
      name: "Orange",
      lightForeground: TrackerRGB(red: 0.56, green: 0.26, blue: 0.05),
      darkForeground: TrackerRGB(red: 0.98, green: 0.69, blue: 0.42),
      lightFill: TrackerRGB(red: 0.99, green: 0.93, blue: 0.88),
      darkFill: TrackerRGB(red: 0.28, green: 0.17, blue: 0.10),
      lightBorder: TrackerRGB(red: 0.88, green: 0.64, blue: 0.46),
      darkBorder: TrackerRGB(red: 0.56, green: 0.34, blue: 0.20)
    ),
    AdaptivePillPalette(
      name: "Rose",
      lightForeground: TrackerRGB(red: 0.58, green: 0.13, blue: 0.31),
      darkForeground: TrackerRGB(red: 0.98, green: 0.62, blue: 0.76),
      lightFill: TrackerRGB(red: 0.99, green: 0.91, blue: 0.94),
      darkFill: TrackerRGB(red: 0.28, green: 0.13, blue: 0.19),
      lightBorder: TrackerRGB(red: 0.88, green: 0.60, blue: 0.70),
      darkBorder: TrackerRGB(red: 0.56, green: 0.26, blue: 0.38)
    ),
  ]

  // MARK: - Adaptive Surfaces & Borders

  static func cardFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.white.opacity(0.055)
      : Color(nsColor: .controlBackgroundColor).opacity(0.90)
  }

  static func cardBorder(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.white.opacity(0.12)
      : Color.black.opacity(0.09)
  }

  static func subtleTrackFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.white.opacity(0.14)
      : Color.black.opacity(0.09)
  }

  static func selectedCardFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.accentColor.opacity(0.16)
      : Color.accentColor.opacity(0.10)
  }

  static func selectedCardBorder(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.accentColor.opacity(0.65)
      : Color.accentColor.opacity(0.45)
  }

  static func hoveredCardFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.white.opacity(0.09)
      : Color(nsColor: .controlBackgroundColor)
  }

  static func errorCardFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.red.opacity(0.12)
      : Color.red.opacity(0.06)
  }

  static func hoveredErrorCardFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.red.opacity(0.18)
      : Color.red.opacity(0.10)
  }

  static func errorCardBorder(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.red.opacity(0.36)
      : Color.red.opacity(0.24)
  }

  static func tableErrorRowFill(for colorScheme: ColorScheme) -> Color {
    colorScheme == .dark
      ? Color.red.opacity(0.16)
      : Color.red.opacity(0.10)
  }

  // MARK: - Semantic Color Convenience

  static func warningForeground(for colorScheme: ColorScheme) -> Color {
    warningForegroundPair.color(for: colorScheme)
  }

  static func warningFill(for colorScheme: ColorScheme) -> Color {
    warningFillPair.color(for: colorScheme)
  }

  static func warningBorder(for colorScheme: ColorScheme) -> Color {
    warningBorderPair.color(for: colorScheme)
  }

  static func successForeground(for colorScheme: ColorScheme) -> Color {
    successForegroundPair.color(for: colorScheme)
  }

  static func successFill(for colorScheme: ColorScheme) -> Color {
    successFillPair.color(for: colorScheme)
  }

  static func successBorder(for colorScheme: ColorScheme) -> Color {
    successBorderPair.color(for: colorScheme)
  }

  static func dangerForeground(for colorScheme: ColorScheme) -> Color {
    dangerForegroundPair.color(for: colorScheme)
  }

  static func dangerFill(for colorScheme: ColorScheme) -> Color {
    dangerFillPair.color(for: colorScheme)
  }

  static func dangerBorder(for colorScheme: ColorScheme) -> Color {
    dangerBorderPair.color(for: colorScheme)
  }

  static func criticalBannerFill(for colorScheme: ColorScheme) -> Color {
    criticalBannerFillPair.color(for: colorScheme)
  }

  static func criticalBannerBorder(for colorScheme: ColorScheme) -> Color {
    criticalBannerBorderPair.color(for: colorScheme)
  }
}
