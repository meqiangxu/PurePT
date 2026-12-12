import AppKit
import Foundation
import SwiftUI
import Testing

@testable import PurePT

@MainActor
private final class MockAppearanceApplier: AppAppearanceApplying {
  var appliedModes: [AppAppearanceMode] = []

  func apply(_ mode: AppAppearanceMode) {
    appliedModes.append(mode)
  }
}

private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
  let suiteName = "com.purept.tests.appearance.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: suiteName))
  defaults.removePersistentDomain(forName: suiteName)
  return (defaults, suiteName)
}

private func imageHasVisiblePixels(_ image: NSImage) -> Bool {
  guard let tiffData = image.tiffRepresentation,
    let bitmap = NSBitmapImageRep(data: tiffData)
  else {
    return false
  }
  let width = bitmap.pixelsWide
  let height = bitmap.pixelsHigh
  guard width > 0, height > 0 else { return false }

  for y in 0..<height {
    for x in 0..<width {
      if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.05 {
        return true
      }
    }
  }
  return false
}

struct AppearanceModeAndContrastTests {
  @Test("AppAppearanceMode case order, labels, symbols, ColorScheme, and NSAppearance mapping")
  func appearanceModePropertiesAndMappings() throws {
    #expect(AppAppearanceMode.allCases == [.system, .light, .dark])

    #expect(AppAppearanceMode.system.label == "Follow System")
    #expect(AppAppearanceMode.system.symbolName == "circle.lefthalf.filled")
    #expect(AppAppearanceMode.system.colorScheme == nil)
    #expect(AppAppearanceMode.system.nsAppearanceName == nil)
    #expect(AppAppearanceMode.system.nsAppearance == nil)

    #expect(AppAppearanceMode.light.label == "Light")
    #expect(AppAppearanceMode.light.symbolName == "sun.max.fill")
    #expect(AppAppearanceMode.light.colorScheme == .light)
    #expect(AppAppearanceMode.light.nsAppearanceName == .aqua)
    #expect(AppAppearanceMode.light.nsAppearance?.name == .aqua)

    #expect(AppAppearanceMode.dark.label == "Dark")
    #expect(AppAppearanceMode.dark.symbolName == "moon.stars.fill")
    #expect(AppAppearanceMode.dark.colorScheme == .dark)
    #expect(AppAppearanceMode.dark.nsAppearanceName == .darkAqua)
    #expect(AppAppearanceMode.dark.nsAppearance?.name == .darkAqua)

    for mode in AppAppearanceMode.allCases {
      let data = try JSONEncoder().encode(mode)
      let decoded = try JSONDecoder().decode(AppAppearanceMode.self, from: data)
      #expect(decoded == mode)
    }
  }

  @Test("AppState persists appearanceMode, falls back safely, and notifies appearanceApplier")
  @MainActor
  func appStatePersistenceAndSynchronization() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let applier = MockAppearanceApplier()
    let initialState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      appearanceApplier: applier
    )
    #expect(initialState.appearanceMode == .system)
    #expect(applier.appliedModes == [.system])

    initialState.appearanceMode = .dark
    #expect(defaults.string(forKey: AppAppearanceMode.userDefaultsKey) == "dark")
    #expect(applier.appliedModes == [.system, .dark])

    initialState.appearanceMode = .light
    #expect(defaults.string(forKey: AppAppearanceMode.userDefaultsKey) == "light")
    #expect(applier.appliedModes == [.system, .dark, .light])

    initialState.syncAppearance()
    #expect(applier.appliedModes == [.system, .dark, .light, .light])

    let restoredApplier = MockAppearanceApplier()
    let restoredState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      appearanceApplier: restoredApplier
    )
    #expect(restoredState.appearanceMode == .light)
    #expect(restoredApplier.appliedModes == [.light])

    restoredState.appearanceMode = .system
    #expect(defaults.string(forKey: AppAppearanceMode.userDefaultsKey) == "system")

    defaults.set("invalid_theme_value", forKey: AppAppearanceMode.userDefaultsKey)
    #expect(AppAppearanceMode.loadPersisted(from: defaults) == .system)

    let fallbackState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      appearanceApplier: MockAppearanceApplier()
    )
    #expect(fallbackState.appearanceMode == .system)
  }

  @Test("MenuBarStatusImageRenderer always emits template NSImages including Offline state")
  @MainActor
  func menuBarTemplateGuardrail() {
    let specs: [MenuBarRenderSpec] = [
      MenuBarRenderSpec(
        mode: .compactStacked,
        isConnected: true,
        uploadSpeed: 1_240_000,
        downloadSpeed: 4_560_000,
        isPTSafe: true,
        isTurtleModeEnabled: false,
        backingScale: 2.0
      ),
      MenuBarRenderSpec(
        mode: .inlineMonospaced,
        isConnected: true,
        uploadSpeed: 512_000,
        downloadSpeed: 2_048_000,
        isPTSafe: false,
        isTurtleModeEnabled: true,
        backingScale: 2.0
      ),
      MenuBarRenderSpec(
        mode: .compactStacked,
        isConnected: false,
        uploadSpeed: 0,
        downloadSpeed: 0,
        isPTSafe: nil,
        isTurtleModeEnabled: false,
        backingScale: 2.0
      ),
    ]

    for spec in specs {
      let image = MenuBarStatusImageRenderer.renderImage(for: spec)
      #expect(image.isTemplate)
      #expect(imageHasVisiblePixels(image))

      var darkAquaImage: NSImage?
      NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
        darkAquaImage = MenuBarStatusImageRenderer.renderImage(for: spec)
      }
      var aquaImage: NSImage?
      NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
        aquaImage = MenuBarStatusImageRenderer.renderImage(for: spec)
      }

      #expect(darkAquaImage?.isTemplate == true)
      #expect(aquaImage?.isTemplate == true)
      #expect(darkAquaImage?.size == aquaImage?.size)
    }
  }

  @Test("ThemePalette meets WCAG AA contrast across Light and Dark surfaces")
  func themePaletteWCAGContrastAudit() {
    for entry in ThemePalette.labelPalette {
      let lightContrast = entry.lightForeground.contrastRatio(with: entry.lightFill)
      let darkContrast = entry.darkForeground.contrastRatio(with: entry.darkFill)
      #expect(lightContrast >= 4.5, "Light label \(entry.name) contrast \(lightContrast) < 4.5")
      #expect(darkContrast >= 4.5, "Dark label \(entry.name) contrast \(darkContrast) < 4.5")
    }

    let lightCardSurface = TrackerRGB(red: 0.96, green: 0.96, blue: 0.96)
    let darkCardSurface = TrackerRGB(red: 0.14, green: 0.14, blue: 0.14)

    #expect(ThemePalette.throughputUpload.light.contrastRatio(with: lightCardSurface) >= 4.5)
    #expect(ThemePalette.throughputUpload.dark.contrastRatio(with: darkCardSurface) >= 4.5)
    #expect(ThemePalette.throughputDownload.light.contrastRatio(with: lightCardSurface) >= 4.5)
    #expect(ThemePalette.throughputDownload.dark.contrastRatio(with: darkCardSurface) >= 4.5)

    let lightPairs: [(String, AdaptiveColorPair, AdaptiveColorPair)] = [
      ("warning", ThemePalette.warningForegroundPair, ThemePalette.warningFillPair),
      ("success", ThemePalette.successForegroundPair, ThemePalette.successFillPair),
      ("danger", ThemePalette.dangerForegroundPair, ThemePalette.dangerFillPair),
    ]
    for (name, fgPair, fillPair) in lightPairs {
      let lightRatio = fgPair.light.contrastRatio(with: fillPair.light)
      let darkRatio = fgPair.dark.contrastRatio(with: fillPair.dark)
      #expect(lightRatio >= 4.5, "Light \(name) contrast \(lightRatio) < 4.5")
      #expect(darkRatio >= 4.5, "Dark \(name) contrast \(darkRatio) < 4.5")
    }

    let white = TrackerRGB(red: 1.0, green: 1.0, blue: 1.0)
    #expect(ThemePalette.criticalBannerFillPair.light.contrastRatio(with: white) >= 4.5)
    #expect(ThemePalette.criticalBannerFillPair.dark.contrastRatio(with: white) >= 4.5)
  }
}
