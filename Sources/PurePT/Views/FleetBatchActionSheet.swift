import PurePTCore
import SwiftUI

/// Sheet previewing, executing, cancelling, and reporting cross-server batch actions (#339).
struct FleetBatchActionSheet: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      content
      Divider()
      footer
    }
    .frame(minWidth: 640, minHeight: 460)
  }

  private var header: some View {
    let title: String
    let subtitle: String
    let symbolName: String

    if let result = appState.activeFleetBatchResult {
      title = L10n.format("%@ Results", result.action.localizedTitle)
      subtitle = L10n.string(
        "Active server was not switched. No torrents or local files were removed."
      )
      symbolName = result.action.symbolName
    } else if let preview = appState.activeFleetBatchPreview {
      if preview.isRetryPreview {
        title = L10n.format("Retry Failed %@", preview.action.localizedTitle)
      } else {
        title = L10n.format("Preview %@", preview.action.localizedTitle)
      }
      subtitle = L10n.string(
        "Selection is frozen. Safety checks re-run per server before sending. "
          + "Active server will not switch."
      )
      symbolName = preview.action.symbolName
    } else {
      title = L10n.string("Cross-Server Batch Action")
      subtitle = L10n.string("Select torrents in the fleet table to preview an action.")
      symbolName = "square.stack.3d.up"
    }

    return HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbolName)
        .font(.title2)
        .foregroundStyle(Color.accentColor)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 4) {
        Text(title)
          .font(.title3.weight(.semibold))
        Text(subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()

      if appState.isFleetBatchRunning {
        ProgressView()
          .controlSize(.small)
      }
    }
    .padding(16)
  }

  @ViewBuilder
  private var content: some View {
    if let result = appState.activeFleetBatchResult {
      resultsView(result)
    } else if appState.isFleetBatchRunning, let preview = appState.activeFleetBatchPreview {
      runningView(preview)
    } else if let preview = appState.activeFleetBatchPreview {
      previewView(preview)
    } else {
      emptyView
    }
  }

  private var emptyView: some View {
    VStack(spacing: 8) {
      Image(systemName: "tray")
        .font(.system(size: 28))
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
      Text(L10n.string("No torrents selected."))
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func previewView(_ preview: FleetBatchPreview) -> some View {
    Group {
      if preview.isEmptySelection {
        emptyView
      } else {
        List {
          ForEach(preview.serverGroups) { group in
            Section {
              if let serverSkip = group.serverSkipReason {
                HStack(spacing: 6) {
                  Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                  Text(serverSkip.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                .padding(.vertical, 2)
              }

              ForEach(group.items) { item in
                FleetBatchPreviewItemRow(item: item)
              }
            } header: {
              HStack(spacing: 8) {
                Text(group.serverName)
                  .font(.subheadline.weight(.semibold))
                Text(AccessibilityFormatter.fleetAvailabilityLabel(group.availability))
                  .font(.caption2.weight(.medium))
                  .padding(.horizontal, 6)
                  .padding(.vertical, 1)
                  .background(
                    Capsule().fill(availabilityTint(group.availability).opacity(0.16))
                  )
                  .foregroundStyle(availabilityTint(group.availability))
                Spacer()
                Text(
                  L10n.format(
                    "%lld eligible · %lld skipped",
                    group.eligibleCount,
                    group.skippedCount
                  )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
              }
            }
          }
        }
        .listStyle(.inset)
      }
    }
  }

  private func runningView(_ preview: FleetBatchPreview) -> some View {
    VStack(spacing: 14) {
      ProgressView()
        .controlSize(.large)
      Text(
        L10n.format(
          "Applying %@ across %lld server(s)…",
          preview.action.localizedTitle,
          preview.affectedServerCount
        )
      )
      .font(.headline)
      Text(
        L10n.string(
          "Cancelling stops unsent requests without rolling back completed servers."
        )
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(24)
  }

  private func resultsView(_ result: FleetBatchExecutionResult) -> some View {
    VStack(spacing: 0) {
      if let blockedMessage = appState.fleetBatchRetryBlockedMessage {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text(blockedMessage)
            .font(.caption)
            .foregroundStyle(.orange)
          Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
        Divider()
      }

      List {
        ForEach(result.serverResults) { serverResult in
          Section {
            ForEach(serverResult.outcomes) { outcome in
              FleetBatchOutcomeRow(outcome: outcome)
            }
          } header: {
            let c = serverResult.counts
            HStack(spacing: 8) {
              Text(serverResult.serverName)
                .font(.subheadline.weight(.semibold))
              if serverResult.wasCancelled {
                Text(L10n.string("Cancelled"))
                  .font(.caption2.weight(.medium))
                  .padding(.horizontal, 6)
                  .padding(.vertical, 1)
                  .background(Capsule().fill(Color.orange.opacity(0.16)))
                  .foregroundStyle(.orange)
              }
              Spacer()
              Text(
                L10n.format(
                  "%lld confirmed · %lld skipped · %lld failed · %lld unknown",
                  c.confirmed,
                  c.skipped,
                  c.failed,
                  c.unknown
                )
              )
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
            }
          }
        }
      }
      .listStyle(.inset)
    }
  }

  private var footer: some View {
    HStack(spacing: 10) {
      if let result = appState.activeFleetBatchResult {
        Button(L10n.string("Operation History…")) {
          appState.openOperationHistoryFromFleetBatch()
        }
        .disabled(appState.isFleetBatchReconciling || appState.isFleetBatchRunning)

        if result.hasUnknownItems || result.hasFailedItems {
          Button(L10n.string("Reconcile & Retry Failed")) {
            let recordIDs = result.recordIDs
            Task {
              _ = await appState.prepareFleetBatchRetryPreview(for: recordIDs)
            }
          }
          .disabled(
            result.recordIDs.isEmpty
              || appState.isFleetBatchReconciling
              || appState.isFleetBatchRunning
          )
        }

        Spacer()

        Button(L10n.string("Done")) {
          appState.dismissFleetBatchSheet()
        }
        .keyboardShortcut(.defaultAction)
      } else if appState.isFleetBatchRunning {
        Text(L10n.string("Per-server concurrency limited."))
          .font(.caption)
          .foregroundStyle(.secondary)

        Spacer()

        Button(L10n.string("Cancel Unsent")) {
          appState.cancelActiveFleetBatch()
        }
        .keyboardShortcut(.cancelAction)
      } else if let preview = appState.activeFleetBatchPreview {
        Text(
          L10n.format(
            "%lld eligible · %lld skipped · %lld server(s)",
            preview.totalEligibleCount,
            preview.totalSkippedCount,
            preview.affectedServerCount
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)

        Spacer()

        Button(L10n.string("Cancel")) {
          appState.dismissFleetBatchSheet()
        }
        .keyboardShortcut(.cancelAction)

        Button(
          L10n.format(
            "Apply %@ (%lld)",
            preview.action.localizedTitle,
            preview.totalEligibleCount
          )
        ) {
          Task {
            _ = await appState.applyActiveFleetBatch()
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!preview.canExecute)
      } else {
        Spacer()
        Button(L10n.string("Done")) {
          appState.dismissFleetBatchSheet()
        }
        .keyboardShortcut(.cancelAction)
      }
    }
    .padding(16)
  }

  private func availabilityTint(_ availability: FleetServerAvailability) -> Color {
    switch availability {
    case .live: return .green
    case .stale: return .orange
    case .connecting: return .blue
    case .disconnected: return .red
    case .unmonitored: return .secondary
    }
  }
}

private struct FleetBatchPreviewItemRow: View {
  let item: FleetBatchPreviewItem

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: item.isEligible ? "checkmark.circle.fill" : "minus.circle")
        .foregroundStyle(item.isEligible ? .green : .secondary)
        .font(.caption)
        .accessibilityHidden(true)

      Text(item.target.displayName)
        .font(.caption)
        .foregroundStyle(item.isEligible ? .primary : .secondary)
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer()

      if let reason = item.skipReason {
        Text(reason.localizedDescription)
          .font(.caption2)
          .foregroundStyle(.orange)
          .lineLimit(1)
      } else {
        Text(L10n.string("Eligible"))
          .font(.caption2.weight(.medium))
          .foregroundStyle(.green)
      }
    }
  }
}

private struct FleetBatchOutcomeRow: View {
  let outcome: FleetBatchItemOutcome

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: symbolForStatus(outcome.status))
        .foregroundStyle(colorForStatus(outcome.status))
        .font(.caption)
        .accessibilityHidden(true)

      Text(outcome.displayName)
        .font(.caption)
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer()

      if let skipReason = outcome.skipReason {
        Text(skipReason.localizedDescription)
          .font(.caption2)
          .foregroundStyle(outcome.status == .unknown ? .orange : .secondary)
          .lineLimit(1)
      } else if let category = outcome.failureCategory {
        Text(category.localizedDescription)
          .font(.caption2)
          .foregroundStyle(outcome.status == .unknown ? .orange : .secondary)
          .lineLimit(1)
      }

      Text(outcome.status.localizedLabel)
        .font(.caption2.weight(.medium))
        .foregroundStyle(colorForStatus(outcome.status))
    }
  }

  private func symbolForStatus(_ status: BatchOutcomeStatus) -> String {
    switch status {
    case .confirmed: return "checkmark.circle.fill"
    case .requested: return "clock.fill"
    case .skipped: return "minus.circle"
    case .failed: return "xmark.circle.fill"
    case .unknown: return "questionmark.circle.fill"
    }
  }

  private func colorForStatus(_ status: BatchOutcomeStatus) -> Color {
    switch status {
    case .confirmed: return .green
    case .requested: return .blue
    case .skipped: return .secondary
    case .failed: return .red
    case .unknown: return .orange
    }
  }
}
