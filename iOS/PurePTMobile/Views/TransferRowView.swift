import PurePTCore
import SwiftUI

/// Lightweight transfer row rendering preformatted `TransferRowPresentation` telemetry with
/// non-color status indicators, Dynamic Type support, and localized VoiceOver summaries.
struct TransferRowView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let row: TransferRowPresentation
  let isSelected: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: row.stateSymbolName)
          .foregroundStyle(statusColor)
          .accessibilityHidden(true)

        Text(row.name)
          .font(.subheadline.weight(.semibold))
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
          .multilineTextAlignment(.leading)
          .foregroundStyle(.primary)

        Spacer(minLength: 4)

        if isSelected {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(MobileTheme.infoForeground.color(for: colorScheme))
            .accessibilityHidden(true)
        }
      }

      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
        if let progress = row.progress {
          ProgressView(value: progress, total: 1.0)
            .tint(statusColor)
        } else {
          ProgressView(value: 0, total: 1.0)
            .tint(.secondary)
            .opacity(0.35)
        }

        Text(row.progressText)
          .font(.caption.monospacedDigit())
          .foregroundStyle(row.progress == nil ? .secondary : .primary)
          .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? nil : 44, alignment: .trailing)
      }

      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 4) {
          state
          adaptivePair { rates }
          adaptivePair { ratioAndETA }
        }
      } else {
        // Keep metadata on two fixed rows so changing speeds, ratio, or ETA never flip the row
        // height between one line and three lines during refresh ticks.
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 8) {
            state
              .lineLimit(1, reservesSpace: true)
              .minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            ratioAndETA
              .lineLimit(1)
              .layoutPriority(1)
          }
          HStack(spacing: 10) {
            rates
              .lineLimit(1)
          }
        }
      }

      if row.hitAndRunEvaluation.requiresRemovalWarning {
        Label(
          row.hitAndRunEvaluation.compactBadgeLabel,
          systemImage: "clock.badge.exclamationmark"
        )
        .font(.caption2.weight(.medium))
        .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
      }

      if row.hasError, let errorMessage = row.redactedErrorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.vertical, 4)
    .contentShape(Rectangle())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(row.name)
    .accessibilityValue(accessibilitySummary)
    .accessibilityHint(L10n.string("Double tap to inspect details and controls."))
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
  }

  private var accessibilitySummary: String {
    var parts: [String] = [
      row.stateLabel,
      row.progressText,
      L10n.format("Download speed %@", row.downloadRateText),
      L10n.format("Upload speed %@", row.uploadRateText),
      L10n.format("Ratio %@", row.ratioText),
      L10n.format("ETA %@", row.etaText),
    ]
    if row.hitAndRunEvaluation.requiresRemovalWarning {
      parts.append(row.hitAndRunEvaluation.detailedRemainingDescription)
    }
    if row.hasError, let errorMessage = row.redactedErrorMessage {
      parts.append(errorMessage)
    }
    if isSelected {
      parts.append(L10n.string("Selected"))
    }
    return parts.joined(separator: ", ")
  }

  private func adaptivePair<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10, content: content)
        .fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 4, content: content)
    }
  }

  private var state: some View {
    Text(row.stateLabel)
      .font(.caption.weight(.medium))
      .foregroundStyle(statusColor)
  }

  @ViewBuilder
  private var rates: some View {
    Text("↓ \(row.downloadRateText)")
      .font(.caption.monospacedDigit())
      .foregroundStyle(row.rateDownload > 0 ? .primary : .secondary)

    Text("↑ \(row.uploadRateText)")
      .font(.caption.monospacedDigit())
      .foregroundStyle(row.rateUpload > 0 ? .primary : .secondary)
  }

  @ViewBuilder
  private var ratioAndETA: some View {
    Text(L10n.format("R %@", row.ratioText))
      .font(.caption.monospacedDigit())
      .foregroundStyle(row.ratio == nil ? .secondary : .primary)

    eta
      .font(.caption.monospacedDigit())
      .foregroundStyle(row.etaSeconds == nil ? .secondary : .primary)
  }

  private var eta: Text {
    if dynamicTypeSize.isAccessibilitySize {
      return Text(L10n.format("ETA %@", row.etaText))
    }
    // Leave room for the value even in languages with a long ETA prefix.
    return Text("\(Image(systemName: "timer")) \(row.etaText)")
  }

  private var statusColor: Color {
    if row.hasError {
      return MobileTheme.dangerForeground.color(for: colorScheme)
    }
    switch row.status {
    case .download, .downloadWait:
      return MobileTheme.infoForeground.color(for: colorScheme)
    case .seed, .seedWait:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .check, .checkWait:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .stopped:
      return .secondary
    }
  }
}
