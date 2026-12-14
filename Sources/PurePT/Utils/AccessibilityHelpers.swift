import Foundation
import PurePTCore
import SwiftUI

/// Centralizes Reduce Motion animation and transition decisions for testability.
enum MotionPolicy: Sendable {
  static func toastAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)
  }

  static func hoverAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.14)
  }

  static func disclosureAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.2)
  }

  static func scrollAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.22)
  }

  static func usesSlideToastTransition(reduceMotion: Bool) -> Bool {
    !reduceMotion
  }
}

/// Pure, localized VoiceOver label and value formatters.
enum AccessibilityFormatter: Sendable {
  static func torrentPauseResumeLabel(
    isPaused: Bool,
    torrentName: String,
    locale: String? = nil
  ) -> String {
    let key = isPaused ? "Resume %@" : "Pause %@"
    return L10n.format(key, locale: locale, torrentName)
  }

  static func progressValue(percentDone: Double, locale: String? = nil) -> String {
    let clamped = sanitizeFraction(percentDone)
    let formatted = String(format: "%.1f%%", clamped * 100.0)
    return L10n.format("%@ complete", locale: locale, formatted)
  }

  static func connectionStatusValue(
    isActiveProfile: Bool,
    isConnected: Bool,
    isConnecting: Bool,
    locale: String? = nil
  ) -> String {
    if !isActiveProfile {
      return L10n.string("Inactive", locale: locale)
    }
    if isConnected {
      return L10n.string("Connected", locale: locale)
    }
    if isConnecting {
      return L10n.string("Connecting", locale: locale)
    }
    return L10n.string("Disconnected", locale: locale)
  }

  static func ptSafetyValue(
    isConnected: Bool,
    isPTSafe: Bool?,
    locale: String? = nil
  ) -> String {
    guard isConnected, let isPTSafe else {
      return L10n.string("Not Connected", locale: locale)
    }
    return L10n.string(isPTSafe ? "PT Safe" : "Check Settings", locale: locale)
  }

  static func fileSelectionStateValue(
    wantedCount: Int,
    totalCount: Int,
    locale: String? = nil
  ) -> String {
    if totalCount <= 0 || wantedCount <= 0 {
      return L10n.string("Unselected", locale: locale)
    }
    if wantedCount >= totalCount {
      return L10n.string("Selected", locale: locale)
    }
    return L10n.string("Partially selected", locale: locale)
  }

  static func pieceMapLabel(
    pieceCount: Int,
    completionFraction: Double,
    locale: String? = nil
  ) -> String {
    let clamped = sanitizeFraction(completionFraction)
    let percent = String(format: "%.1f%%", clamped * 100.0)
    return L10n.format(
      "Piece availability map, %lld pieces, %@ downloaded", locale: locale, pieceCount, percent)
  }

  private static func sanitizeFraction(_ value: Double) -> Double {
    if value.isNaN || value == -.infinity {
      return 0
    }
    if value == .infinity {
      return 1
    }
    return min(max(value, 0), 1)
  }

  static func trackerErrorDotLabel(errorCount: Int, locale: String? = nil) -> String {
    L10n.format("%lld torrents with tracker errors", locale: locale, errorCount)
  }

  static func fleetServerStatusValue(
    snapshot: FleetServerSnapshot,
    locale: String? = nil
  ) -> String {
    fleetServerStatusValue(telemetry: FleetServerTelemetry(snapshot: snapshot), locale: locale)
  }

  static func fleetServerStatusValue(
    telemetry: FleetServerTelemetry,
    locale: String? = nil
  ) -> String {
    if !telemetry.isSelected && !telemetry.isMonitoringEnabled {
      return L10n.string("Monitoring Off", locale: locale)
    }
    guard telemetry.isConnected else {
      return telemetry.health == .error
        ? L10n.string("Disconnected", locale: locale)
        : L10n.string("Connecting", locale: locale)
    }
    if telemetry.isPTSafe == false {
      return L10n.string("Connected, PT Warning", locale: locale)
    }
    if telemetry.errorTorrentCount > 0 {
      return L10n.format("Connected, %lld errors", locale: locale, telemetry.errorTorrentCount)
    }
    return L10n.string("Connected", locale: locale)
  }
}

/// Pure, localized engine-aware daemon branding formatters.
enum DaemonBrandingFormatter: Sendable {
  static func versionSummary(
    engine: EngineKind,
    version: String,
    rpcVersion: Int
  ) -> String {
    let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
    let versionText = trimmed.isEmpty ? engine.displayName : "\(engine.displayName) \(trimmed)"
    if rpcVersion > 0 {
      return "\(versionText) · RPC v\(rpcVersion)"
    }
    return versionText
  }

  static func disconnectedTitle(engine: EngineKind, locale: String? = nil) -> String {
    L10n.format("Disconnected from %@", locale: locale, engine.displayName)
  }

  static func connectedBanner(
    engine: EngineKind,
    version: String,
    locale: String? = nil
  ) -> String {
    let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return L10n.format("Connected to %@", locale: locale, engine.displayName)
    }
    return L10n.format("Connected to %@ %@", locale: locale, engine.displayName, trimmed)
  }

  static func daemonSettingsFooter(
    engine: EngineKind,
    version: String,
    locale: String? = nil
  ) -> String {
    let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return L10n.format("Settings are applied directly to %@.", locale: locale, engine.displayName)
    }
    return L10n.format(
      "Settings are applied directly to %@ %@.",
      locale: locale,
      engine.displayName,
      trimmed
    )
  }
}
