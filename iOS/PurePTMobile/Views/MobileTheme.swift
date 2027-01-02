import SwiftUI

/// sRGB color representation with WCAG 2.1 relative luminance and contrast helpers.
struct MobileRGB: Equatable, Sendable {
  let red: Double
  let green: Double
  let blue: Double

  init(red: Double, green: Double, blue: Double) {
    self.red = min(max(red, 0), 1)
    self.green = min(max(green, 0), 1)
    self.blue = min(max(blue, 0), 1)
  }

  init(hex: UInt32) {
    self.init(
      red: Double((hex >> 16) & 0xFF) / 255.0,
      green: Double((hex >> 8) & 0xFF) / 255.0,
      blue: Double(hex & 0xFF) / 255.0
    )
  }

  var color: Color {
    Color(red: red, green: green, blue: blue)
  }

  var relativeLuminance: Double {
    func linearize(_ component: Double) -> Double {
      component <= 0.03928
        ? component / 12.92
        : pow((component + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
  }

  func contrastRatio(with other: MobileRGB) -> Double {
    let lighter = max(relativeLuminance, other.relativeLuminance)
    let darker = min(relativeLuminance, other.relativeLuminance)
    return (lighter + 0.05) / (darker + 0.05)
  }
}

/// Paired light and dark colors providing accessible contrast across both appearances.
struct MobileAdaptiveColor: Equatable, Sendable {
  let light: MobileRGB
  let dark: MobileRGB

  func rgb(for colorScheme: ColorScheme) -> MobileRGB {
    colorScheme == .dark ? dark : light
  }

  func color(for colorScheme: ColorScheme) -> Color {
    rgb(for: colorScheme).color
  }
}

/// High-contrast semantic palette for iPhone and iPad surfaces in Light and Dark appearances.
enum MobileTheme {
  static let lightBaseSurface = MobileRGB(hex: 0xFFFFFF)
  static let darkBaseSurface = MobileRGB(hex: 0x1C1C1E)

  static let successForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0x0E6B3A),
    dark: MobileRGB(hex: 0x5CD693)
  )
  static let successSurface = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xE8F5EE),
    dark: MobileRGB(hex: 0x142B1F)
  )

  static let warningForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0x9A4300),
    dark: MobileRGB(hex: 0xFFB366)
  )
  static let warningSurface = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xFFF1E5),
    dark: MobileRGB(hex: 0x33200F)
  )

  static let dangerForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xB31B1B),
    dark: MobileRGB(hex: 0xFF8A8A)
  )
  static let dangerSurface = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xFDECEC),
    dark: MobileRGB(hex: 0x361616)
  )

  static let infoForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0x0F52BA),
    dark: MobileRGB(hex: 0x75B3FF)
  )
  static let infoSurface = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xEAF2FE),
    dark: MobileRGB(hex: 0x14243B)
  )

  static let activeFilterFill = MobileAdaptiveColor(
    light: MobileRGB(hex: 0x0F52BA),
    dark: MobileRGB(hex: 0x1D68C4)
  )
  static let activeFilterForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xFFFFFF),
    dark: MobileRGB(hex: 0xFFFFFF)
  )
  static let inactiveFilterSurface = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xEEF0F3),
    dark: MobileRGB(hex: 0x2C2C2E)
  )
  static let inactiveFilterBorder = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xC5CBD3),
    dark: MobileRGB(hex: 0x525258)
  )
  static let selectedRowSurface = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xE6F0FD),
    dark: MobileRGB(hex: 0x182D49)
  )

  /// High-contrast fill/foreground pairs for `.borderedProminent` buttons.
  static let primaryActionFill = MobileAdaptiveColor(
    light: MobileRGB(hex: 0x0F52BA),
    dark: MobileRGB(hex: 0x1D68C4)
  )
  static let primaryActionForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xFFFFFF),
    dark: MobileRGB(hex: 0xFFFFFF)
  )
  static let warningActionFill = MobileAdaptiveColor(
    light: MobileRGB(hex: 0x9A4300),
    dark: MobileRGB(hex: 0x9A4300)
  )
  static let warningActionForeground = MobileAdaptiveColor(
    light: MobileRGB(hex: 0xFFFFFF),
    dark: MobileRGB(hex: 0xFFFFFF)
  )
}

private struct MobileProminentButtonModifier: ViewModifier {
  @Environment(\.colorScheme) private var colorScheme

  let fill: MobileAdaptiveColor
  let foreground: MobileAdaptiveColor

  func body(content: Content) -> some View {
    content
      .buttonStyle(.borderedProminent)
      .tint(fill.color(for: colorScheme))
      .foregroundStyle(foreground.color(for: colorScheme))
  }
}

extension View {
  /// Applies a WCAG AA-verified prominent primary button style in Light and Dark appearances.
  func mobilePrimaryProminentButton() -> some View {
    modifier(
      MobileProminentButtonModifier(
        fill: MobileTheme.primaryActionFill,
        foreground: MobileTheme.primaryActionForeground
      )
    )
  }

  /// Applies a WCAG AA-verified prominent warning button style in Light and Dark appearances.
  func mobileWarningProminentButton() -> some View {
    modifier(
      MobileProminentButtonModifier(
        fill: MobileTheme.warningActionFill,
        foreground: MobileTheme.warningActionForeground
      )
    )
  }
}

/// Switches between a horizontal and vertical stack when accessibility Dynamic Type sizes are
/// active so safety messages, controls, and metadata stay readable without truncation.
struct MobileAdaptiveStack<Content: View>: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let horizontalAlignment: HorizontalAlignment
  let verticalAlignment: VerticalAlignment
  let spacing: CGFloat
  let content: Content

  init(
    horizontalAlignment: HorizontalAlignment = .leading,
    verticalAlignment: VerticalAlignment = .center,
    spacing: CGFloat = 8,
    @ViewBuilder content: () -> Content
  ) {
    self.horizontalAlignment = horizontalAlignment
    self.verticalAlignment = verticalAlignment
    self.spacing = spacing
    self.content = content()
  }

  var body: some View {
    if dynamicTypeSize.isAccessibilitySize {
      VStack(alignment: horizontalAlignment, spacing: spacing) {
        content
      }
    } else {
      HStack(alignment: verticalAlignment, spacing: spacing) {
        content
      }
    }
  }
}

/// Compact icon-and-text value for `LabeledContent` rows avoiding iOS 27 `Label` height glitches.
struct MobileLabeledStatusValue: View {
  let title: String
  let systemImage: String

  init(_ title: String, systemImage: String) {
    self.title = title
    self.systemImage = systemImage
  }

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: systemImage)
        .accessibilityHidden(true)
      Text(title)
    }
    .accessibilityElement(children: .combine)
  }
}
