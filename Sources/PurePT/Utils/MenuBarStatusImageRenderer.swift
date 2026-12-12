import AppKit
import Foundation
import OSLog

/// Inputs required to render a zero-jitter menu bar template image.
struct MenuBarRenderSpec: Equatable, Hashable, Sendable {
  let mode: MenuBarDisplayMode
  let isConnected: Bool
  let uploadSpeed: Int64
  let downloadSpeed: Int64
  let isPTSafe: Bool?
  let isTurtleModeEnabled: Bool
  let backingScale: CGFloat

  init(
    mode: MenuBarDisplayMode,
    isConnected: Bool,
    uploadSpeed: Int64,
    downloadSpeed: Int64,
    isPTSafe: Bool?,
    isTurtleModeEnabled: Bool,
    backingScale: CGFloat = 2.0
  ) {
    self.mode = mode
    self.isConnected = isConnected
    self.uploadSpeed = max(0, uploadSpeed)
    self.downloadSpeed = max(0, downloadSpeed)
    self.isPTSafe = isPTSafe
    self.isTurtleModeEnabled = isTurtleModeEnabled
    self.backingScale = max(2.0, backingScale.isFinite ? backingScale : 2.0)
  }
}

/// Renders fixed-width Retina template NSImages for the macOS menu bar item.
enum MenuBarStatusImageRenderer {
  static let compactStackedSize = NSSize(width: 76, height: 18)

  private static let logger = Logger(subsystem: "com.purept.app", category: "MenuBarRenderer")

  private static var stackedFont: NSFont {
    NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
  }

  private static var inlineFont: NSFont {
    NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
  }

  static let inlineMonospacedSize: NSSize = {
    let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
    let sample = "↑ 99.9 MB/s  ↓ 99.9 MB/s"
    let textWidth = (sample as NSString).size(withAttributes: [.font: font]).width
    let width = max(196, ceil(textWidth) + 22)
    return NSSize(width: width, height: 18)
  }()

  private struct RenderCacheKey: Hashable {
    let symbolName: String
    let primaryText: String
    let secondaryText: String
    let isStacked: Bool
    let logicalWidth: CGFloat
    let scale: CGFloat
  }

  @MainActor
  private static var cachedKey: RenderCacheKey?
  @MainActor
  private static var cachedImage: NSImage?

  static func symbolName(
    isConnected: Bool,
    isPTSafe: Bool?,
    isTurtleModeEnabled: Bool
  ) -> String {
    guard isConnected else { return "bolt.horizontal.circle" }
    if isPTSafe == false {
      return "exclamationmark.shield.fill"
    }
    if isTurtleModeEnabled {
      return "tortoise.fill"
    }
    return "arrow.up.arrow.down.circle.fill"
  }

  static func isIdle(uploadSpeed: Int64, downloadSpeed: Int64) -> Bool {
    uploadSpeed <= 0 && downloadSpeed <= 0
  }

  static func shouldCollapseToIconOnly(
    mode: MenuBarDisplayMode,
    isConnected: Bool,
    uploadSpeed: Int64,
    downloadSpeed: Int64
  ) -> Bool {
    mode == .iconOnlyWhenIdle
      && (!isConnected || isIdle(uploadSpeed: uploadSpeed, downloadSpeed: downloadSpeed))
  }

  static func stackedSpeedStrings(
    uploadSpeed: Int64,
    downloadSpeed: Int64
  ) -> (top: String, bottom: String) {
    (Formatters.menuBarSpeed(uploadSpeed), Formatters.menuBarSpeed(downloadSpeed))
  }

  static func inlineMonospacedString(uploadSpeed: Int64, downloadSpeed: Int64) -> String {
    let up = Formatters.fixedWidthSpeed(uploadSpeed)
    let down = Formatters.fixedWidthSpeed(downloadSpeed)
    return "↑ \(up)  ↓ \(down)"
  }

  static func accessibilitySummary(
    isConnected: Bool,
    uploadSpeed: Int64,
    downloadSpeed: Int64,
    isPTSafe: Bool?,
    isTurtleModeEnabled: Bool
  ) -> String {
    guard isConnected else { return L10n.string("PurePT Offline") }
    var parts = [
      "PurePT",
      L10n.format("Upload %@", Formatters.menuBarSpeed(uploadSpeed)),
      L10n.format("Download %@", Formatters.menuBarSpeed(downloadSpeed)),
    ]
    if isPTSafe == false {
      parts.append(L10n.string("PT Warning"))
    }
    if isTurtleModeEnabled {
      parts.append(L10n.string("Turtle Mode"))
    }
    return parts.joined(separator: ", ")
  }

  @MainActor
  static func renderImage(for spec: MenuBarRenderSpec) -> NSImage {
    let resolvedSymbol = symbolName(
      isConnected: spec.isConnected,
      isPTSafe: spec.isPTSafe,
      isTurtleModeEnabled: spec.isTurtleModeEnabled
    )
    let isStacked = spec.mode != .inlineMonospaced
    let logicalSize = isStacked ? compactStackedSize : inlineMonospacedSize
    let primaryText: String
    let secondaryText: String

    if isStacked {
      let stacked = stackedSpeedStrings(
        uploadSpeed: spec.uploadSpeed,
        downloadSpeed: spec.downloadSpeed
      )
      primaryText = stacked.top
      secondaryText = stacked.bottom
    } else {
      primaryText = inlineMonospacedString(
        uploadSpeed: spec.uploadSpeed,
        downloadSpeed: spec.downloadSpeed
      )
      secondaryText = ""
    }

    let key = RenderCacheKey(
      symbolName: resolvedSymbol,
      primaryText: primaryText,
      secondaryText: secondaryText,
      isStacked: isStacked,
      logicalWidth: logicalSize.width,
      scale: spec.backingScale
    )

    if cachedKey == key, let cachedImage {
      return cachedImage
    }

    let image = rasterizeImage(
      symbolName: resolvedSymbol,
      primaryText: primaryText,
      secondaryText: secondaryText,
      isStacked: isStacked,
      logicalSize: logicalSize,
      scale: spec.backingScale
    )
    cachedKey = key
    cachedImage = image
    return image
  }

  private static func rasterizeImage(
    symbolName: String,
    primaryText: String,
    secondaryText: String,
    isStacked: Bool,
    logicalSize: NSSize,
    scale: CGFloat
  ) -> NSImage {
    let pixelsWide = max(1, Int((logicalSize.width * scale).rounded()))
    let pixelsHigh = max(1, Int((logicalSize.height * scale).rounded()))

    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelsWide,
        pixelsHigh: pixelsHigh,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      )
    else {
      logger.error(
        "Failed to allocate \(pixelsWide)x\(pixelsHigh) NSBitmapImageRep; using symbol fallback."
      )
      if let symbolFallback = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
        symbolFallback.isTemplate = true
        return symbolFallback
      }
      let fallback = NSImage(size: logicalSize)
      fallback.isTemplate = true
      return fallback
    }

    rep.size = logicalSize

    NSGraphicsContext.saveGraphicsState()
    if let context = NSGraphicsContext(bitmapImageRep: rep) {
      NSGraphicsContext.current = context
      context.shouldAntialias = true
      context.imageInterpolation = .high

      drawSymbol(named: symbolName, isStacked: isStacked, canvasHeight: logicalSize.height)

      if isStacked {
        drawStackedSpeeds(
          uploadText: primaryText,
          downloadText: secondaryText,
          canvasWidth: logicalSize.width
        )
      } else {
        drawInlineSpeed(text: primaryText, canvasHeight: logicalSize.height)
      }
    }
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: logicalSize)
    image.addRepresentation(rep)
    image.isTemplate = true
    return image
  }

  static func fittedSymbolRect(
    symbolSize: NSSize,
    boxSize: CGFloat,
    canvasHeight: CGFloat,
    originX: CGFloat = 1.0
  ) -> NSRect? {
    guard symbolSize.width > 0, symbolSize.height > 0, boxSize > 0 else { return nil }
    let scale = min(boxSize / symbolSize.width, boxSize / symbolSize.height)
    let fittedWidth = symbolSize.width * scale
    let fittedHeight = symbolSize.height * scale
    return NSRect(
      x: originX + (boxSize - fittedWidth) / 2.0,
      y: (canvasHeight - fittedHeight) / 2.0,
      width: fittedWidth,
      height: fittedHeight
    )
  }

  private static func drawSymbol(named name: String, isStacked: Bool, canvasHeight: CGFloat) {
    let pointSize: CGFloat = isStacked ? 12.5 : 13.0
    let boxSize: CGFloat = isStacked ? 14.0 : 14.5
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
      .applying(NSImage.SymbolConfiguration(paletteColors: [.black]))

    guard
      let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(config),
      let rect = fittedSymbolRect(
        symbolSize: symbol.size,
        boxSize: boxSize,
        canvasHeight: canvasHeight
      )
    else {
      return
    }

    symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
  }

  private static func drawStackedSpeeds(
    uploadText: String,
    downloadText: String,
    canvasWidth: CGFloat
  ) {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: stackedFont,
      .foregroundColor: NSColor.black,
    ]
    let columnStartX: CGFloat = 17.5
    let rightEdgeX = canvasWidth - 1.0

    drawStackedRow(
      arrow: "↑",
      speedText: uploadText,
      y: 8.2,
      columnStartX: columnStartX,
      rightEdgeX: rightEdgeX,
      attributes: attributes
    )
    drawStackedRow(
      arrow: "↓",
      speedText: downloadText,
      y: 0.2,
      columnStartX: columnStartX,
      rightEdgeX: rightEdgeX,
      attributes: attributes
    )
  }

  private static func drawStackedRow(
    arrow: String,
    speedText: String,
    y: CGFloat,
    columnStartX: CGFloat,
    rightEdgeX: CGFloat,
    attributes: [NSAttributedString.Key: Any]
  ) {
    let arrowNS = arrow as NSString
    arrowNS.draw(at: NSPoint(x: columnStartX, y: y), withAttributes: attributes)

    let speedNS = speedText as NSString
    let speedWidth = speedNS.size(withAttributes: attributes).width
    let arrowWidth = arrowNS.size(withAttributes: attributes).width
    let minSpeedX = columnStartX + arrowWidth + 1.5
    let speedX = max(minSpeedX, rightEdgeX - speedWidth)
    speedNS.draw(at: NSPoint(x: speedX, y: y), withAttributes: attributes)
  }

  private static func drawInlineSpeed(text: String, canvasHeight: CGFloat) {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: inlineFont,
      .foregroundColor: NSColor.black,
    ]
    let nsText = text as NSString
    let textSize = nsText.size(withAttributes: attributes)
    let y = (canvasHeight - textSize.height) / 2.0
    nsText.draw(at: NSPoint(x: 19.0, y: y), withAttributes: attributes)
  }
}
