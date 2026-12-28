import PurePTCore
import SwiftUI

/// Displays verified, unsafe, and unavailable PT Safe Mode states with per-protocol breakdown.
struct PTSafeModeStatusCard: View {
  let assessment: PTSafeModeAssessment
  let isChecking: Bool
  let isEnforcing: Bool
  let onRecheck: () -> Void
  let onEnforce: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: assessment.symbolName)
          .font(.title3)
          .foregroundStyle(statusColor)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          Text(assessment.badgeTitle)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(statusColor)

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
        }
      }

      Text(assessment.explanation)
        .font(.footnote)
        .foregroundStyle(.primary)

      VStack(alignment: .leading, spacing: 6) {
        ForEach(assessment.protocols) { status in
          HStack(spacing: 8) {
            Image(systemName: status.state.symbolName)
              .font(.caption)
              .foregroundStyle(flagColor(for: status.state))
              .accessibilityHidden(true)

            Text("\(status.protocolKind.shortName) (\(status.engineKeyLabel))")
              .font(.caption.monospaced())
              .foregroundStyle(.primary)

            Spacer()

            Text(status.state.localizedLabel)
              .font(.caption.weight(.medium))
              .foregroundStyle(flagColor(for: status.state))
          }
        }
      }
      .padding(8)
      .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

      if let lastError = assessment.lastErrorMessage, !lastError.isEmpty {
        Label(lastError, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
      }

      if let checkedAt = assessment.checkedAt {
        Text(
          L10n.format(
            "Last verified %@",
            Formatters.compactRelativeDate(checkedAt.timeIntervalSince1970, now: Date())
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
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
      }
      .buttonStyle(.borderedProminent)
      .tint(.orange)
      .controlSize(.small)
      .disabled(isEnforcing || isChecking)
    }

    Button(action: onRecheck) {
      Label(L10n.string("Re-check Safety"), systemImage: "arrow.clockwise")
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
    .disabled(isChecking || isEnforcing)
  }

  private var statusColor: Color {
    switch assessment.state {
    case .verified:
      return .green
    case .unsafe:
      return .orange
    case .unavailable:
      return .secondary
    }
  }

  private func flagColor(for state: PeerDiscoveryFlagState) -> Color {
    switch state {
    case .disabled:
      return .green
    case .enabled:
      return .orange
    case .unknown, .unsupported:
      return .secondary
    }
  }
}
