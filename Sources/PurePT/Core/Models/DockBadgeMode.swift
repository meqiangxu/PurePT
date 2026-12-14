import Foundation
import PurePTCore

/// Presentation styles for the macOS Dock icon progress and download badge.
enum DockBadgeMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case off
  case activeDownloadCount
  case speedAndProgress
  case countAndProgress

  var id: String { rawValue }

  var label: String {
    switch self {
    case .off:
      return L10n.string("Off")
    case .activeDownloadCount:
      return L10n.string("Active Download Count")
    case .speedAndProgress:
      return L10n.string("Download Speed & Progress Bar")
    case .countAndProgress:
      return L10n.string("Download Count & Progress Bar")
    }
  }

  var subtitle: String {
    switch self {
    case .off:
      return L10n.string(
        "Keep the Dock icon clean with no download badge or progress overlay."
      )
    case .activeDownloadCount:
      return L10n.string(
        "Show the red macOS badge count while torrents are actively downloading."
      )
    case .speedAndProgress:
      return L10n.string(
        "Overlay live aggregate download speed and progress on the Dock icon."
      )
    case .countAndProgress:
      return L10n.string(
        "Combine the active download count badge with a subtle bottom progress bar."
      )
    }
  }
}

/// Immutable value describing how the macOS Dock icon should currently be rendered.
struct DockTilePresentation: Equatable, Hashable, Sendable {
  let badgeLabel: String?
  let progress: Double?
  let quantizedProgressPercent: Int?
  let speedText: String?
  let showsCustomOverlay: Bool
  let accessibilityDescription: String

  static let cleared = DockTilePresentation(
    badgeLabel: nil,
    progress: nil,
    quantizedProgressPercent: nil,
    speedText: nil,
    showsCustomOverlay: false,
    accessibilityDescription: "PurePT"
  )

  static func == (lhs: DockTilePresentation, rhs: DockTilePresentation) -> Bool {
    // Compare quantized percent rather than raw float progress so sub-percent jitter
    // does not force redundant off-screen Dock tile redraws.
    lhs.badgeLabel == rhs.badgeLabel
      && lhs.quantizedProgressPercent == rhs.quantizedProgressPercent
      && lhs.speedText == rhs.speedText
      && lhs.showsCustomOverlay == rhs.showsCustomOverlay
      && lhs.accessibilityDescription == rhs.accessibilityDescription
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(badgeLabel)
    hasher.combine(quantizedProgressPercent)
    hasher.combine(speedText)
    hasher.combine(showsCustomOverlay)
    hasher.combine(accessibilityDescription)
  }

  static func build(
    mode: DockBadgeMode,
    isConnected: Bool,
    torrents: [Torrent],
    totalDownloadSpeed: Int64
  ) -> DockTilePresentation {
    guard mode != .off, isConnected else {
      return .cleared
    }

    let activeDownloads = torrents.filter { $0.status == .download }
    guard !activeDownloads.isEmpty else {
      return .cleared
    }

    let sizedDownloads = activeDownloads.filter { $0.effectiveTotalBytes > 0 }
    let rawProgress: Double
    if !sizedDownloads.isEmpty {
      let totalBytes = sizedDownloads.reduce(0.0) { $0 + Double($1.effectiveTotalBytes) }
      let completedBytes = sizedDownloads.reduce(0.0) { partial, torrent in
        let clamped = min(max(0, torrent.completedBytes), torrent.effectiveTotalBytes)
        return partial + Double(clamped)
      }
      rawProgress = totalBytes > 0 ? (completedBytes / totalBytes) : 0
    } else {
      let totalProgress = activeDownloads.reduce(0.0) { $0 + $1.displayedProgress }
      rawProgress = totalProgress / Double(activeDownloads.count)
    }

    let clampedProgress = rawProgress.isFinite ? min(max(rawProgress, 0), 1) : 0
    let quantizedPercent = Int((clampedProgress * 100.0).rounded())
    let count = activeDownloads.count
    let formattedSpeed = Formatters.compactSpeed(max(0, totalDownloadSpeed))

    switch mode {
    case .off:
      return .cleared
    case .activeDownloadCount:
      let description =
        count == 1
        ? L10n.format("PurePT — %lld active download", count)
        : L10n.format("PurePT — %lld active downloads", count)
      return DockTilePresentation(
        badgeLabel: "\(count)",
        progress: nil,
        quantizedProgressPercent: nil,
        speedText: nil,
        showsCustomOverlay: false,
        accessibilityDescription: description
      )
    case .speedAndProgress:
      return DockTilePresentation(
        badgeLabel: nil,
        progress: clampedProgress,
        quantizedProgressPercent: quantizedPercent,
        speedText: formattedSpeed,
        showsCustomOverlay: true,
        accessibilityDescription: L10n.format(
          "PurePT — Downloading at %@ (%lld%%)",
          formattedSpeed,
          quantizedPercent
        )
      )
    case .countAndProgress:
      let description =
        count == 1
        ? L10n.format("PurePT — %lld active download (%lld%%)", count, quantizedPercent)
        : L10n.format("PurePT — %lld active downloads (%lld%%)", count, quantizedPercent)
      return DockTilePresentation(
        badgeLabel: "\(count)",
        progress: clampedProgress,
        quantizedProgressPercent: quantizedPercent,
        speedText: nil,
        showsCustomOverlay: true,
        accessibilityDescription: description
      )
    }
  }
}
