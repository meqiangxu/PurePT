import PurePTCore
import SwiftUI

/// Displays verified, unsafe, and unavailable PT Safe Mode states with per-protocol breakdown.
struct PTSafeModeStatusCard: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let assessment: PTSafeModeAssessment
  let isChecking: Bool
  let isEnforcing: Bool
  let onRecheck: () -> Void
  let onEnforce: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: assessment.symbolName)
          .font(.title3)
          .foregroundStyle(statusColor)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          Text(assessment.badgeTitle)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(statusColor)
            .fixedSize(horizontal: false, vertical: true)

          if let engine = assessment.engine {
            Text(engine.displayName)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        Spacer()

        if isChecking || isEnforcing {
          ProgressView()
            .controlSize(.small)
            .accessibilityLabel(L10n.string("Checking PT Safe Mode"))
        }
      }

      Text(assessment.explanation)
        .font(.footnote)
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)

      VStack(alignment: .leading, spacing: 6) {
        ForEach(assessment.protocols) { status in
          MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 6)
          {
            HStack(spacing: 6) {
              Image(systemName: status.state.symbolName)
                .font(.caption)
                .foregroundStyle(flagColor(for: status.state))
                .accessibilityHidden(true)

              Text("\(status.protocolKind.shortName) (\(status.engineKeyLabel))")
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if !dynamicTypeSize.isAccessibilitySize {
              Spacer(minLength: 4)
            }

            Text(status.state.localizedLabel)
              .font(.caption.weight(.medium))
              .foregroundStyle(flagColor(for: status.state))
          }
          .accessibilityElement(children: .combine)
        }
      }
      .padding(8)
      .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

      if let lastError = assessment.lastErrorMessage, !lastError.isEmpty {
        Label(lastError, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }

      if let checkedAt = assessment.checkedAt {
        TimelineView(.periodic(from: .now, by: 30)) { context in
          let relative = Formatters.compactRelativeDate(
            checkedAt.timeIntervalSince1970,
            now: context.date
          )
          let absolute = Formatters.absoluteDate(checkedAt.timeIntervalSince1970)
          Text(L10n.format("Last verified %@", "\(relative) (\(absolute))"))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          actionButtons
        }
        VStack(alignment: .leading, spacing: 8) {
          actionButtons
        }
      }
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var actionButtons: some View {
    if assessment.canEnforce {
      Button(action: onEnforce) {
        Label(L10n.string("Enforce PT Safe Mode"), systemImage: "lock.shield")
          .fixedSize(horizontal: false, vertical: true)
      }
      .mobileWarningProminentButton()
      .controlSize(dynamicTypeSize.isAccessibilitySize ? .regular : .small)
      .disabled(isEnforcing || isChecking)
    }

    Button(action: onRecheck) {
      Label(L10n.string("Re-check Safety"), systemImage: "arrow.clockwise")
        .fixedSize(horizontal: false, vertical: true)
    }
    .buttonStyle(.bordered)
    .controlSize(dynamicTypeSize.isAccessibilitySize ? .regular : .small)
    .disabled(isChecking || isEnforcing)
  }

  private var statusColor: Color {
    switch assessment.state {
    case .verified:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .unsafe:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .unavailable:
      return .secondary
    }
  }

  private func flagColor(for state: PeerDiscoveryFlagState) -> Color {
    switch state {
    case .disabled:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .enabled:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .unknown, .unsupported:
      return .secondary
    }
  }
}
