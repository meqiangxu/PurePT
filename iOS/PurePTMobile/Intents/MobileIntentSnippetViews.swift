import PurePTCore
import SwiftUI

private struct SnippetHeaderView: View {
  @Environment(\.colorScheme) private var colorScheme

  let title: String
  let symbolName: String
  let availability: MobileQueryAvailability
  let observedAt: Date
  let locale: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Label(title, systemImage: symbolName)
          .font(.headline)
        Spacer(minLength: 0)
        availabilityBadge
      }
      Text(
        L10n.format(
          "Observed %@",
          locale: locale,
          Formatters.absoluteDate(observedAt.timeIntervalSince1970, locale: locale)
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  private var availabilityBadge: some View {
    let style = MobileIntentSnippetLocalization.badgeStyle(for: availability, locale: locale)
    return Text(style.label)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(style.surface.color(for: colorScheme), in: Capsule())
      .foregroundStyle(style.foreground.color(for: colorScheme))
  }
}

/// Exposes localized badge styles and labels for testing without rendering SwiftUI views.
enum MobileIntentSnippetLocalization {
  static func badgeStyle(
    for availability: MobileQueryAvailability,
    locale: String
  ) -> (label: String, foreground: MobileAdaptiveColor, surface: MobileAdaptiveColor) {
    switch availability {
    case .live:
      return (
        L10n.string("Live", locale: locale),
        MobileTheme.successForeground,
        MobileTheme.successSurface
      )
    case .empty:
      return (
        L10n.string("Empty", locale: locale),
        MobileTheme.infoForeground,
        MobileTheme.infoSurface
      )
    case .stale:
      return (
        L10n.string("Stale", locale: locale),
        MobileTheme.warningForeground,
        MobileTheme.warningSurface
      )
    case .offline:
      return (
        L10n.string("Offline", locale: locale),
        MobileTheme.dangerForeground,
        MobileTheme.dangerSurface
      )
    case .timedOut:
      return (
        L10n.string("Timed Out", locale: locale),
        MobileTheme.warningForeground,
        MobileTheme.warningSurface
      )
    case .configurationUnavailable:
      return (
        L10n.string("Unavailable", locale: locale),
        MobileTheme.dangerForeground,
        MobileTheme.dangerSurface
      )
    case .authenticationRequired:
      return (
        L10n.string("Locked", locale: locale),
        MobileTheme.warningForeground,
        MobileTheme.warningSurface
      )
    case .unknown, .unconfigured, .selectionRequired:
      return (
        L10n.string("Unknown", locale: locale),
        MobileTheme.warningForeground,
        MobileTheme.warningSurface
      )
    }
  }

  static func badgeLabel(for availability: MobileQueryAvailability, locale: String) -> String {
    badgeStyle(for: availability, locale: locale).label
  }
}

/// Visual snippet for `MobileGetTransferStatusIntent`.
struct MobileTransferStatusSnippetView: View {
  let result: MobileTransferStatusResult
  let locale: String

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SnippetHeaderView(
        title: L10n.string("Transfer Status", locale: locale),
        symbolName: "arrow.up.arrow.down.circle",
        availability: result.availability,
        observedAt: result.observedAt,
        locale: locale
      )
      if let upload = result.uploadSpeedText, let download = result.downloadSpeedText {
        HStack(spacing: 16) {
          metric(title: L10n.string("Upload", locale: locale), value: upload)
          metric(title: L10n.string("Download", locale: locale), value: download)
        }
      }
      if let active = result.activeTaskCount, let total = result.totalTaskCount {
        Text(
          L10n.format(
            "%lld active of %lld total",
            locale: locale,
            Int64(active),
            Int64(total)
          )
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
      }
      if let turtle = result.isTurtleModeEnabled {
        Text(
          turtle
            ? L10n.string("Turtle Mode is on.", locale: locale)
            : L10n.string("Turtle Mode is off.", locale: locale)
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      if result.uploadSpeedText == nil {
        Text(result.accessibleSummary)
          .font(.subheadline)
      }
    }
    .padding()
    .environment(\.locale, L10n.locale(for: locale))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(result.accessibleSummary)
  }

  private func metric(title: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.subheadline.monospacedDigit().weight(.semibold))
    }
  }
}

/// Visual snippet for `MobileCheckErrorsIntent`.
struct MobileErrorCheckSnippetView: View {
  let result: MobileErrorCheckResult
  let locale: String

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SnippetHeaderView(
        title: L10n.string("Error Check", locale: locale),
        symbolName: "exclamationmark.triangle",
        availability: result.availability,
        observedAt: result.observedAt,
        locale: locale
      )
      Text(result.accessibleSummary)
        .font(.subheadline)
      if let tracker = result.trackerErrorCount, let local = result.localErrorCount,
        (result.affectedTaskCount ?? 0) > 0
      {
        HStack(spacing: 16) {
          Text(L10n.format("Tracker: %lld", locale: locale, Int64(tracker)))
          Text(L10n.format("Local: %lld", locale: locale, Int64(local)))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
      }
      if result.canOpenFilteredErrorsInApp, let url = PurePTMobileDeepLink.errorsURL {
        Link(destination: url) {
          Label(
            L10n.string("Open Errors in PurePT", locale: locale),
            systemImage: "arrow.up.forward.app"
          )
          .font(.subheadline.weight(.semibold))
        }
      }
    }
    .padding()
    .environment(\.locale, L10n.locale(for: locale))
  }
}

/// Visual snippet for `MobileCheckPTSafetyIntent`.
struct MobilePTSafetySnippetView: View {
  let result: MobilePTSafetyResult
  let locale: String

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SnippetHeaderView(
        title: L10n.string("PT Safety", locale: locale),
        symbolName: "lock.shield",
        availability: result.availability,
        observedAt: result.observedAt,
        locale: locale
      )
      Text(result.accessibleSummary)
        .font(.subheadline)
      if result.dhtState != nil || result.pexState != nil || result.lpdState != nil {
        HStack(spacing: 12) {
          if let dht = result.dhtState {
            protocolBadge(label: "DHT", state: dht)
          }
          if let pex = result.pexState {
            protocolBadge(label: "PEX", state: pex)
          }
          if let lpd = result.lpdState {
            protocolBadge(label: "LPD", state: lpd)
          }
        }
      }
    }
    .padding()
    .environment(\.locale, L10n.locale(for: locale))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(result.accessibleSummary)
  }

  private func protocolBadge(label: String, state: PeerDiscoveryFlagState) -> some View {
    let stateText: String
    switch state {
    case .disabled: stateText = L10n.string("off", locale: locale)
    case .enabled: stateText = L10n.string("on", locale: locale)
    case .unknown: stateText = L10n.string("unknown", locale: locale)
    case .unsupported: stateText = L10n.string("unsupported", locale: locale)
    }
    return Text("\(label): \(stateText)")
      .font(.caption.weight(.medium))
      .foregroundStyle(.secondary)
  }
}

/// Visual snippet for `MobileCheckHitAndRunIntent`.
struct MobileHitAndRunSnippetView: View {
  let result: MobileHitAndRunResult
  let locale: String

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SnippetHeaderView(
        title: L10n.string("H&R Protection", locale: locale),
        symbolName: "clock.badge.exclamationmark",
        availability: result.availability,
        observedAt: result.observedAt,
        locale: locale
      )
      Text(result.accessibleSummary)
        .font(.subheadline)
      if let nearest = result.nearestObligationSummary, !nearest.isEmpty {
        Text(L10n.format("Nearest obligation: %@", locale: locale, nearest))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .environment(\.locale, L10n.locale(for: locale))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(result.accessibleSummary)
  }
}
