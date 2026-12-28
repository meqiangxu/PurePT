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
            .accessibilityLabel("Selected")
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

      HStack(spacing: 10) {
        Text(row.stateLabel)
          .font(.caption.weight(.medium))
          .foregroundStyle(statusColor)

        Text("↓ \(row.downloadRateText)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(row.rateDownload > 0 ? .primary : .secondary)

        Text("↑ \(row.uploadRateText)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(row.rateUpload > 0 ? .primary : .secondary)

        Spacer(minLength: 4)

        Text("R \(row.ratioText)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(row.ratio == nil ? .tertiary : .secondary)

        Text("ETA \(row.etaText)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(row.etaSeconds == nil ? .tertiary : .secondary)
      }
      .lineLimit(1)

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
