import PurePTCore
import SwiftUI

/// Lightweight transfer row rendering preformatted `TransferRowPresentation` telemetry.
struct TransferRowView: View {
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
          .lineLimit(2)
          .multilineTextAlignment(.leading)

        Spacer(minLength: 4)

        if isSelected {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.tint)
            .accessibilityLabel(L10n.string("Selected"))
        }
      }

      HStack(spacing: 8) {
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
          .frame(minWidth: 44, alignment: .trailing)
      }

      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          state
          rates
          Spacer(minLength: 4)
          ratioAndETA
        }
        .fixedSize(horizontal: true, vertical: false)

        VStack(alignment: .leading, spacing: 4) {
          state
          adaptivePair { rates }
          adaptivePair { ratioAndETA }
        }
      }

      if row.hitAndRunEvaluation.requiresRemovalWarning {
        Label(
          row.hitAndRunEvaluation.compactBadgeLabel,
          systemImage: "clock.badge.exclamationmark"
        )
        .font(.caption2.weight(.medium))
        .foregroundStyle(.orange)
        .lineLimit(1)
        .accessibilityLabel(row.hitAndRunEvaluation.detailedRemainingDescription)
      }

      if row.hasError, let errorMessage = row.redactedErrorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
          .lineLimit(2)
      }
    }
    .padding(.vertical, 4)
    .contentShape(Rectangle())
    .listRowBackground(
      isSelected ? Color.accentColor.opacity(0.12) : Color.clear
    )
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
      .foregroundStyle(row.ratio == nil ? .tertiary : .secondary)

    Text(L10n.format("ETA %@", row.etaText))
      .font(.caption.monospacedDigit())
      .foregroundStyle(row.etaSeconds == nil ? .tertiary : .secondary)
  }

  private var statusColor: Color {
    if row.hasError {
      return .red
    }
    switch row.status {
    case .download, .downloadWait:
      return .blue
    case .seed, .seedWait:
      return .green
    case .check, .checkWait:
      return .orange
    case .stopped:
      return .secondary
    }
  }
}
