import PurePTCore
import SwiftUI

/// Server-grouped confirmation, progress, and partial-failure retry sheet for batch actions.
struct BatchActionConfirmationSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let coordinator: MobileBatchActionCoordinator

  var body: some View {
    NavigationStack {
      Group {
        switch coordinator.state {
        case .idle:
          EmptyView()
        case .preparing(let action, let targetCount):
          preparingView(action: action, targetCount: targetCount)
        case .preview(let preview):
          previewView(preview)
        case .executing(let preview):
          executingView(preview)
        case .completed(let result):
          completedView(result)
        }
      }
      .navigationTitle(navigationTitle)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(cancelButtonTitle) {
            coordinator.cancel()
            dismiss()
          }
          .disabled(isExecuting)
        }
        if case .preview(let preview) = coordinator.state {
          ToolbarItem(placement: .confirmationAction) {
            Button(preview.action.confirmButtonTitle) {
              Task {
                await coordinator.executeConfirmedPreview()
              }
            }
            .fontWeight(.semibold)
            .tint(preview.action.deletesLocalData ? .red : .accentColor)
            .disabled(coordinator.isUpdatingPreview || !preview.canExecute)
          }
        }
      }
      .interactiveDismissDisabled(isExecuting || coordinator.isUpdatingPreview)
    }
  }

  private var isExecuting: Bool {
    if case .executing = coordinator.state { return true }
    return false
  }

  private var cancelButtonTitle: String {
    if case .completed = coordinator.state {
      return L10n.string("Done")
    }
    return L10n.string("Cancel")
  }

  private var navigationTitle: String {
    switch coordinator.state {
    case .idle:
      return L10n.string("Batch Action")
    case .preparing(let action, _):
      return action.localizedTitle
    case .preview(let preview):
      return preview.isRetryPreview
        ? L10n.format("Retry: %@", preview.action.localizedTitle)
        : preview.action.localizedTitle
    case .executing(let preview):
      return preview.action.localizedTitle
    case .completed:
      return L10n.string("Batch Results")
    }
  }

  private func preparingView(action: MobileBatchAction, targetCount: Int) -> some View {
    VStack(spacing: 12) {
      ProgressView()
      Text(
        L10n.format(
          "Checking PT Safe Mode and H&R rules for %lld selected tasks...",
          targetCount
        )
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .padding(.horizontal)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func previewView(_ preview: MobileBatchPreview) -> some View {
    List {
      if case .remove(let deleteLocalData) = preview.action {
        Section {
          Picker(
            L10n.string("Removal Mode"),
            selection: Binding(
              get: { deleteLocalData },
              set: { nextDelete in
                Task {
                  await coordinator.switchRemovalDeleteLocalData(nextDelete)
                }
              }
            )
          ) {
            Text(L10n.string("Remove Tasks Only (Keep Files)")).tag(false)
            Text(L10n.string("Remove Tasks & Delete Data")).tag(true)
          }
          .pickerStyle(.inline)
          .disabled(coordinator.isUpdatingPreview)

          if coordinator.isUpdatingPreview {
            HStack(spacing: 8) {
              ProgressView()
                .controlSize(.small)
              Text(L10n.string("Re-checking cross-seed collisions and H&R rules..."))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          } else if deleteLocalData {
            Label(
              L10n.string("Eligible tasks will permanently delete remote files on their servers."),
              systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
          } else {
            Label(
              L10n.string("Remote files remain untouched on disk."),
              systemImage: "checkmark.shield"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        } header: {
          Text(L10n.string("Action Scope"))
        }
      }

      Section(L10n.string("Summary")) {
        LabeledContent(
          L10n.string("Selected"),
          value: Formatters.count(preview.totalSelectedCount)
        )
        LabeledContent(
          L10n.string("Eligible to Run"),
          value: Formatters.count(preview.totalEligibleCount)
        )
        if preview.totalBlockedCount > 0 {
          LabeledContent(L10n.string("Blocked")) {
            Text(Formatters.count(preview.totalBlockedCount))
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          }
        }
        if preview.totalAlreadySatisfiedCount > 0 {
          LabeledContent(
            L10n.string("Already Done"),
            value: Formatters.count(preview.totalAlreadySatisfiedCount)
          )
        }
      }

      if preview.isRetryPreview && preview.totalBlockedCount > 0 {
        Button {
          Task { await coordinator.prepareRetryForFailedItems() }
        } label: {
          Label(L10n.string("Recheck"), systemImage: "arrow.clockwise")
        }
        .disabled(coordinator.isUpdatingPreview)
      }

      ForEach(preview.serverGroups) { group in
        Section {
          if let message = group.serverMessage {
            Label(message, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }

          ForEach(group.items) { item in
            previewItemRow(item)
          }
        } header: {
          HStack(spacing: 6) {
            Text(group.serverName)
            Text(group.engine.shortBadge)
              .font(.caption2.weight(.bold))
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.secondary.opacity(0.16), in: Capsule())
            Spacer()
            if !group.isServerReachable {
              Text(L10n.string("Offline"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
            }
          }
        } footer: {
          if !group.redactedEndpoint.isEmpty {
            Text(group.redactedEndpoint)
              .font(.caption2.monospaced())
          }
        }
      }
    }
  }

  private func previewItemRow(_ item: MobileBatchPreviewItem) -> some View {
    HStack(alignment: .top, spacing: 8) {
      switch item.disposition {
      case .eligible:
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
      case .blocked:
        Image(systemName: "hand.raised.fill")
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
      case .alreadySatisfied:
        Image(systemName: "minus.circle")
          .foregroundStyle(.secondary)
      }

      VStack(alignment: .leading, spacing: 2) {
        Text(item.target.redactedName)
          .font(.footnote.weight(.medium))
          .lineLimit(2)
        if !item.blockReasons.isEmpty {
          ForEach(Array(item.blockReasons.enumerated()), id: \.offset) { _, reason in
            Text(reason.localizedDescription)
              .font(.caption)
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }
        } else if case .alreadySatisfied = item.disposition {
          Text(L10n.string("Already in target state."))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding(.vertical, 2)
  }

  private func executingView(_ preview: MobileBatchPreview) -> some View {
    VStack(spacing: 12) {
      ProgressView()
      Text(
        L10n.format(
          "Applying %@ across %lld server(s)...",
          preview.action.localizedTitle,
          preview.serverGroups.count
        )
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .padding(.horizontal)
      Button(L10n.string("Cancel Remaining"), role: .cancel) {
        coordinator.cancelRemaining()
      }
      .buttonStyle(.bordered)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func completedView(_ result: MobileBatchExecutionResult) -> some View {
    List {
      Section(L10n.string("Outcome Summary")) {
        LabeledContent(
          L10n.string("Succeeded"),
          value: Formatters.count(result.succeededCount)
        )
        if result.failedCount > 0 {
          LabeledContent(L10n.string("Failed")) {
            Text(Formatters.count(result.failedCount))
              .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          }
        }
        if result.blockedCount > 0 {
          LabeledContent(L10n.string("Blocked")) {
            Text(Formatters.count(result.blockedCount))
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          }
        }
        if result.skippedCount > 0 {
          LabeledContent(
            L10n.string("Already Done"),
            value: Formatters.count(result.skippedCount)
          )
        }
        if result.cancelledCount > 0 {
          LabeledContent(
            L10n.string("Cancelled"),
            value: Formatters.count(result.cancelledCount)
          )
        }

        if result.hasPartialFailure {
          Label(
            L10n.string(
              "Some tasks succeeded while others failed or were blocked. Retrying will only run "
                + "failed items."
            ),
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.caption)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
        }
      }

      if !result.retryableTargets.isEmpty {
        Section {
          Button {
            Task {
              await coordinator.prepareRetryForFailedItems()
            }
          } label: {
            Label(
              L10n.format(
                "Retry Failed Items (%lld)",
                result.retryableTargets.count
              ),
              systemImage: "arrow.clockwise"
            )
            .frame(maxWidth: .infinity, alignment: .center)
          }
          .mobilePrimaryProminentButton()
        }
      }

      ForEach(result.serverResults) { serverResult in
        Section("\(serverResult.serverName) (\(serverResult.engine.shortBadge))") {
          ForEach(serverResult.outcomes) { outcome in
            outcomeRow(outcome)
          }
        }
      }
    }
  }

  private func outcomeRow(_ outcome: MobileBatchItemOutcome) -> some View {
    HStack(alignment: .top, spacing: 8) {
      switch outcome.status {
      case .succeeded:
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
      case .blocked:
        Image(systemName: "hand.raised.fill")
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
      case .skippedAlreadySatisfied:
        Image(systemName: "minus.circle")
          .foregroundStyle(.secondary)
      case .failed:
        Image(systemName: "xmark.circle.fill")
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
      case .cancelled:
        Image(systemName: "slash.circle")
          .foregroundStyle(.secondary)
      }

      VStack(alignment: .leading, spacing: 2) {
        Text(outcome.target.redactedName)
          .font(.footnote.weight(.medium))
          .lineLimit(2)
        switch outcome.status {
        case .succeeded:
          Text(L10n.string("Completed"))
            .font(.caption)
            .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
        case .blocked(let reason):
          let reasons = outcome.blockReasons.isEmpty ? [reason] : outcome.blockReasons
          ForEach(Array(reasons.enumerated()), id: \.offset) { _, entry in
            Text(entry.localizedDescription)
              .font(.caption)
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }
        case .skippedAlreadySatisfied:
          Text(L10n.string("Already in target state."))
            .font(.caption)
            .foregroundStyle(.secondary)
        case .failed(let message, let isUncertain):
          Text(
            isUncertain
              ? L10n.format("Uncertain outcome — refresh before retrying: %@", message)
              : message
          )
          .font(.caption)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
        case .cancelled:
          Text(L10n.string("Cancelled before sending."))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding(.vertical, 2)
  }
}
