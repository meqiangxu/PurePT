import AppKit
import Foundation

/// Abstraction over macOS Dock tile updates to keep AppState unit-testable.
@MainActor
protocol DockTileUpdating: AnyObject {
  func apply(_ presentation: DockTilePresentation)
  func reset()
}

/// Headless no-op Dock tile updater used when running unit tests without a UI.
@MainActor
final class NoopDockTileUpdater: DockTileUpdating {
  func apply(_ presentation: DockTilePresentation) {}
  func reset() {}
}

/// Applies Dock badge labels and custom progress overlays to `NSApp.dockTile`.
@MainActor
final class SystemDockTileController: DockTileUpdating {
  private var lastAppliedPresentation: DockTilePresentation?

  func apply(_ presentation: DockTilePresentation) {
    guard lastAppliedPresentation != presentation else { return }
    guard let app = NSApp else { return }

    let dockTile = app.dockTile
    if presentation.showsCustomOverlay {
      let badgeView: DockTileBadgeView
      if let existing = dockTile.contentView as? DockTileBadgeView {
        badgeView = existing
      } else {
        let size =
          dockTile.size.width.isFinite && dockTile.size.height.isFinite
            && dockTile.size.width > 0 && dockTile.size.height > 0
          ? dockTile.size
          : NSSize(width: 128, height: 128)
        badgeView = DockTileBadgeView(frame: NSRect(origin: .zero, size: size))
      }
      badgeView.baseIcon = app.applicationIconImage
      badgeView.presentation = presentation
      if dockTile.contentView !== badgeView {
        dockTile.contentView = badgeView
      }
      badgeView.needsDisplay = true
    } else if dockTile.contentView != nil {
      dockTile.contentView = nil
    }

    dockTile.badgeLabel = presentation.badgeLabel
    dockTile.display()
    lastAppliedPresentation = presentation
  }

  func reset() {
    lastAppliedPresentation = nil
    guard let app = NSApp else { return }
    let dockTile = app.dockTile
    dockTile.badgeLabel = nil
    dockTile.contentView = nil
    dockTile.display()
  }
}

/// Pure AppKit view rendered inside `NSDockTile.contentView` (never NSHostingView).
@MainActor
final class DockTileBadgeView: NSView {
  static let maxPreviewDimensionPoints: CGFloat = 1_024
  static let maxPreviewScale: CGFloat = 4.0
  static let maxPreviewPixelDimension: Int = 4_096

  var baseIcon: NSImage?
  var presentation: DockTilePresentation = .cleared

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)

    let boundsRect = bounds
    guard boundsRect.width.isFinite, boundsRect.height.isFinite,
      boundsRect.width > 0, boundsRect.height > 0
    else {
      return
    }

    if let baseIcon {
      baseIcon.draw(in: boundsRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    guard presentation.showsCustomOverlay, let progress = presentation.progress else { return }

    let horizontalMargin = boundsRect.width * 0.08
    let barWidth = max(12, boundsRect.width - horizontalMargin * 2)
    let barHeight = max(8, boundsRect.height * 0.115)
    let barY = boundsRect.height * 0.085
    let barRect = NSRect(x: horizontalMargin, y: barY, width: barWidth, height: barHeight)

    drawProgressBar(in: barRect, progress: progress)

    if let speedText = presentation.speedText, !speedText.isEmpty {
      drawSpeedPill(
        text: speedText,
        aboveBarMaxY: barRect.maxY,
        canvasBounds: boundsRect,
        horizontalMargin: horizontalMargin
      )
    }
  }

  private func drawProgressBar(in barRect: NSRect, progress: Double) {
    let radius = barRect.height * 0.5
    let trackPath = NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius)

    NSColor.black.withAlphaComponent(0.76).setFill()
    trackPath.fill()

    NSColor.white.withAlphaComponent(0.28).setStroke()
    trackPath.lineWidth = max(1.0, barRect.height * 0.1)
    trackPath.stroke()

    let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
    guard clamped > 0 else { return }

    let inset = max(1.5, barRect.height * 0.14)
    let innerRect = barRect.insetBy(dx: inset, dy: inset)
    guard innerRect.width > 0, innerRect.height > 0 else { return }

    let fillWidth = max(innerRect.height, innerRect.width * CGFloat(clamped))
    let fillRect = NSRect(
      x: innerRect.minX,
      y: innerRect.minY,
      width: min(innerRect.width, fillWidth),
      height: innerRect.height
    )
    let fillRadius = fillRect.height * 0.5
    let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: fillRadius, yRadius: fillRadius)

    if let gradient = NSGradient(colors: [
      NSColor(calibratedRed: 0.24, green: 0.65, blue: 1.0, alpha: 1.0),
      NSColor(calibratedRed: 0.12, green: 0.48, blue: 0.96, alpha: 1.0),
    ]) {
      gradient.draw(in: fillPath, angle: 0)
    } else {
      NSColor.systemBlue.setFill()
      fillPath.fill()
    }
  }

  private func drawSpeedPill(
    text: String,
    aboveBarMaxY: CGFloat,
    canvasBounds: NSRect,
    horizontalMargin: CGFloat
  ) {
    let maxPillWidth = max(24, canvasBounds.width - horizontalMargin * 2)
    var fontSize = max(10, canvasBounds.height * 0.165)
    let nsText = text as NSString

    while fontSize > 8 {
      let probeFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
      let probeSize = nsText.size(withAttributes: [.font: probeFont])
      if probeSize.width + canvasBounds.width * 0.14 <= maxPillWidth {
        break
      }
      fontSize -= 1
    }

    let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: NSColor.white,
    ]
    let textSize = nsText.size(withAttributes: attributes)
    let padX = max(6, canvasBounds.width * 0.065)
    let padY = max(2.5, canvasBounds.height * 0.025)
    let pillWidth = min(maxPillWidth, ceil(textSize.width) + padX * 2)
    let pillHeight = ceil(textSize.height) + padY * 2
    let pillX = (canvasBounds.width - pillWidth) * 0.5
    let pillY = aboveBarMaxY + max(4, canvasBounds.height * 0.045)
    let pillRect = NSRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight)
    let pillRadius = pillHeight * 0.5
    let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillRadius, yRadius: pillRadius)

    NSColor.black.withAlphaComponent(0.80).setFill()
    pillPath.fill()

    NSColor.white.withAlphaComponent(0.24).setStroke()
    pillPath.lineWidth = max(1.0, canvasBounds.height * 0.01)
    pillPath.stroke()

    let drawWidth = min(textSize.width, pillWidth - padX * 1.4)
    let textRect = NSRect(
      x: pillRect.minX + (pillRect.width - drawWidth) * 0.5,
      y: pillRect.minY + (pillRect.height - textSize.height) * 0.5,
      width: drawWidth,
      height: textSize.height
    )
    nsText.draw(
      with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
      attributes: attributes)
  }

  /// Renders a deterministic Retina bitmap preview for unit testing Dock overlays.
  static func renderPreviewBitmap(
    presentation: DockTilePresentation,
    baseIcon: NSImage?,
    size: NSSize = NSSize(width: 128, height: 128),
    scale: CGFloat = 2.0
  ) -> NSImage {
    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
      return NSImage(size: .zero)
    }

    let safeSize = NSSize(
      width: min(size.width, Self.maxPreviewDimensionPoints),
      height: min(size.height, Self.maxPreviewDimensionPoints)
    )
    let safeScale = scale.isFinite ? min(max(scale, 1.0), Self.maxPreviewScale) : 1.0
    let rawWide = (safeSize.width * safeScale).rounded()
    let rawHigh = (safeSize.height * safeScale).rounded()
    let pixelsWide =
      rawWide.isFinite
      ? min(Self.maxPreviewPixelDimension, max(1, Int(rawWide)))
      : Self.maxPreviewPixelDimension
    let pixelsHigh =
      rawHigh.isFinite
      ? min(Self.maxPreviewPixelDimension, max(1, Int(rawHigh)))
      : Self.maxPreviewPixelDimension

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
      return NSImage(size: safeSize)
    }
    rep.size = safeSize

    let badgeView = DockTileBadgeView(frame: NSRect(origin: .zero, size: safeSize))
    badgeView.baseIcon = baseIcon
    badgeView.presentation = presentation

    NSGraphicsContext.saveGraphicsState()
    if let context = NSGraphicsContext(bitmapImageRep: rep) {
      NSGraphicsContext.current = context
      context.shouldAntialias = true
      context.imageInterpolation = .high
      badgeView.draw(badgeView.bounds)
    }
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: safeSize)
    image.addRepresentation(rep)
    return image
  }
}
