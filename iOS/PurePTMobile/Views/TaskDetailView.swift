import PurePTCore
import SwiftUI

/// Single-task inspector displaying transfer details, files, trackers, safe error diagnosis,
/// H&R status, transfer controls, and removal confirmation.
struct TaskDetailView: View {
  @Environment(\.dismiss) private var dismiss
  let controller: RemoteTaskController

  var body: some View {
    NavigationStack {
      Group {
        if let detail = controller.detail {
          detailList(detail)
        } else if controller.isLoadingDetail {
          VStack(spacing: 12) {
            ProgressView()
            Text(L10n.string("Loading task details..."))
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = controller.detailError {
          ContentUnavailableView {
            Label(
              L10n.string("Task Unavailable"),
              systemImage: "exclamationmark.triangle.fill"
            )
          } description: {
            Text(error)
          } actions: {
            Button(L10n.string("Retry")) {
              Task {
                await controller.refreshDetail()
              }
            }
            .buttonStyle(.borderedProminent)
          }
        } else {
          ContentUnavailableView {
            Label(L10n.string("No Task Selected"), systemImage: "tray")
          }
        }
      }
      .navigationTitle(controller.detail?.name ?? L10n.string("Task Details"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Done")) {
            controller.close()
            dismiss()
          }
          .disabled(controller.pendingAction != nil)
        }
        if controller.detail != nil {
          ToolbarItem(placement: .primaryAction) {
            Button {
              Task {
                await controller.refreshDetail()
              }
            } label: {
              Label(L10n.string("Refresh"), systemImage: "arrow.clockwise")
            }
            .disabled(controller.isLoadingDetail || controller.isCommandPending)
          }
        }
      }
      .sheet(
        isPresented: Binding(
          get: { controller.removalConfirmation != nil },
          set: { presented in
            if !presented {
              controller.cancelRemoval()
            }
          }
        ),
        onDismiss: {
          if controller.didRemoveInspectedTask {
            dismiss()
          }
        }
      ) {
        if let confirmation = controller.removalConfirmation {
          TaskRemovalConfirmationSheet(
            confirmation: confirmation,
            controller: controller
          )
          .interactiveDismissDisabled(confirmation.isConfirming)
        }
      }
      .sheet(
        isPresented: Binding(
          get: { controller.pauseConfirmation != nil },
          set: { presented in
            if !presented {
              controller.cancelPause()
            }
          }
        )
      ) {
        if let confirmation = controller.pauseConfirmation {
          TaskPauseConfirmationSheet(
            confirmation: confirmation,
            controller: controller
          )
          .interactiveDismissDisabled(confirmation.isConfirming)
        }
      }
    }
    .interactiveDismissDisabled(controller.pendingAction != nil)
  }

  @ViewBuilder
  private func detailList(_ detail: TaskDetailPresentation) -> some View {
    List {
      if let feedback = controller.feedback {
        Section {
          Label(
            feedback.message,
            systemImage: feedback.isError
              ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
          )
          .font(.footnote)
          .foregroundStyle(feedback.isError ? .red : .green)
        }
      }

      if let detailError = controller.detailError {
        Section {
          Label(detailError, systemImage: "wifi.exclamationmark")
            .font(.footnote)
            .foregroundStyle(.orange)
        }
      }

      Section(L10n.string("Controls")) {
        controlButtons(detail)
          .disabled(!detail.id.isCanonicalInfoHash)
        if let reason = detail.reannounceUnavailableReason {
          Text(reason)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      if let diagnosis = detail.errorDiagnosis {
        Section(
          diagnosis.matchedDictionaryEntry
            ? L10n.string("Tracker Error Diagnosis") : L10n.string("Transfer Error")
        ) {
          VStack(alignment: .leading, spacing: 6) {
            Label(diagnosis.title, systemImage: "exclamationmark.triangle.fill")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.red)
            Text(diagnosis.explanation)
              .font(.footnote)
            if let action = diagnosis.action {
              Text(action)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
            }
            if diagnosis.matchedDictionaryEntry {
              Text(diagnosis.redactedSourceMessage)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
          .padding(.vertical, 2)
        }
      }

      Section(L10n.string("Transfer")) {
        LabeledContent(L10n.string("Server"), value: detail.serverName)
        LabeledContent(L10n.string("Status")) {
          Label(detail.stateLabel, systemImage: detail.stateSymbolName)
            .foregroundStyle(detail.hasError ? .red : .primary)
        }
        if let progress = detail.progress {
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              Text(L10n.string("Progress"))
              Spacer()
              Text(detail.progressText)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            ProgressView(value: progress, total: 1.0)
          }
        } else {
          LabeledContent(L10n.string("Progress"), value: detail.progressText)
        }
        LabeledContent(L10n.string("Size"), value: detail.totalSizeText)
        LabeledContent(L10n.string("Downloaded"), value: detail.downloadedText)
        LabeledContent(L10n.string("Uploaded"), value: detail.uploadedText)
        LabeledContent(L10n.string("Download Speed"), value: detail.downloadRateText)
        LabeledContent(L10n.string("Upload Speed"), value: detail.uploadRateText)
        LabeledContent(L10n.string("Ratio"), value: detail.ratioText)
        LabeledContent(L10n.string("ETA"), value: detail.etaText)
        LabeledContent(L10n.string("Peers"), value: detail.peersText)
        if !detail.downloadDir.isEmpty {
          LabeledContent(L10n.string("Location")) {
            Text(detail.downloadDir)
              .font(.caption.monospaced())
              .multilineTextAlignment(.trailing)
              .textSelection(.enabled)
          }
        }
        if !detail.labels.isEmpty {
          LabeledContent(L10n.string("Labels"), value: detail.labels.joined(separator: ", "))
        }
      }

      Section(L10n.string("H&R Status")) {
        let evaluation = detail.hitAndRunEvaluation
        HStack {
          Label(
            evaluation.requiresRemovalWarning
              ? L10n.string("Protected")
              : L10n.string("Not Protected"),
            systemImage: evaluation.requiresRemovalWarning
              ? "clock.badge.exclamationmark" : "checkmark.shield"
          )
          .foregroundStyle(evaluation.requiresRemovalWarning ? .orange : .green)
          Spacer()
          if let host = evaluation.matchedTrackerHost {
            Text(host)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Text(evaluation.tooltipText)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }

      Section(L10n.format("Trackers (%lld)", detail.trackers.count)) {
        if detail.trackers.isEmpty {
          Text(L10n.string("No tracker information reported."))
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          ForEach(detail.trackers) { tracker in
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(tracker.host)
                  .font(.subheadline.weight(.medium))
                Spacer()
                Text(tracker.announceStateLabel)
                  .font(.caption2)
                  .foregroundStyle(tracker.hasError ? .red : .secondary)
              }
              Text(tracker.redactedAnnounceURL)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
              if !tracker.redactedLastAnnounceResult.isEmpty {
                Text(tracker.redactedLastAnnounceResult)
                  .font(.caption)
                  .foregroundStyle(tracker.hasError ? .red : .secondary)
              }
              if let diag = tracker.errorDiagnosis {
                Text("\(diag.title): \(diag.action)")
                  .font(.caption2)
                  .foregroundStyle(.orange)
              }
              HStack(spacing: 12) {
                Text(L10n.format("Tier %lld", tracker.tier))
                Text(L10n.format("S: %@", tracker.seederCountText))
                Text(L10n.format("L: %@", tracker.leecherCountText))
                Text(L10n.format("D: %@", tracker.downloadCountText))
              }
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
          }
        }
      }

      Section(L10n.format("Files (%lld)", detail.files.count)) {
        if !detail.filesLoaded && controller.isLoadingDetail {
          HStack(spacing: 8) {
            ProgressView()
            Text(L10n.string("Loading file list..."))
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else if detail.files.isEmpty {
          Text(L10n.string("No files reported for this task."))
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          ForEach(detail.files) { file in
            VStack(alignment: .leading, spacing: 4) {
              HStack(alignment: .firstTextBaseline) {
                Text(file.name)
                  .font(.caption.weight(.medium))
                  .lineLimit(2)
                Spacer(minLength: 8)
                Text(file.wanted ? file.progressText : L10n.string("Skipped"))
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(file.wanted ? Color.secondary : Color.orange)
              }
              HStack {
                ProgressView(value: file.progress, total: 1.0)
                  .tint(file.wanted ? Color.accentColor : Color.secondary)
                Text("\(file.completedSizeText) / \(file.sizeText)")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }
            .padding(.vertical, 2)
          }
        }
      }

      Section(L10n.string("Danger Zone")) {
        Button {
          Task {
            await controller.prepareRemoval(
              deleteLocalData: false,
              expectedTorrentID: detail.id,
              expectedServerID: detail.serverID
            )
          }
        } label: {
          Label(L10n.string("Remove Task Only"), systemImage: "minus.circle")
        }
        .disabled(controller.isCommandPending)

        Button(role: .destructive) {
          Task {
            await controller.prepareRemoval(
              deleteLocalData: true,
              expectedTorrentID: detail.id,
              expectedServerID: detail.serverID
            )
          }
        } label: {
          Label(L10n.string("Remove Task & Delete Data"), systemImage: "trash")
        }
        .disabled(controller.isCommandPending)
      }
      .disabled(!detail.id.isCanonicalInfoHash)
    }
    .refreshable {
      await controller.refreshDetail()
    }
  }

  @ViewBuilder
  private func controlButtons(_ detail: TaskDetailPresentation) -> some View {
    HStack(spacing: 10) {
      if detail.canPause {
        Button {
          Task {
            await controller.pause(
              expectedTorrentID: detail.id,
              expectedServerID: detail.serverID
            )
          }
        } label: {
          if controller.pendingAction == .pause {
            ProgressView()
              .frame(maxWidth: .infinity)
          } else {
            Label(L10n.string("Pause"), systemImage: "pause.fill")
              .frame(maxWidth: .infinity)
          }
        }
        .buttonStyle(.bordered)
        .disabled(controller.isCommandPending)
      }

      if detail.canResume {
        Button {
          Task {
            await controller.resume(
              expectedTorrentID: detail.id,
              expectedServerID: detail.serverID
            )
          }
        } label: {
          if controller.pendingAction == .resume {
            ProgressView()
              .frame(maxWidth: .infinity)
          } else {
            Label(L10n.string("Resume"), systemImage: "play.fill")
              .frame(maxWidth: .infinity)
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(controller.isCommandPending)
      }

      Button {
        Task {
          await controller.reannounce(
            expectedTorrentID: detail.id,
            expectedServerID: detail.serverID
          )
        }
      } label: {
        if controller.pendingAction == .reannounce {
          ProgressView()
            .frame(maxWidth: .infinity)
        } else {
          Label(L10n.string("Reannounce"), systemImage: "arrow.triangle.2.circlepath")
            .frame(maxWidth: .infinity)
        }
      }
      .buttonStyle(.bordered)
      .disabled(!detail.canReannounce || controller.isCommandPending)
    }
  }
}

/// Confirmation sheet clearly distinguishing removing a task from deleting remote data.
private struct TaskRemovalConfirmationSheet: View {
  let confirmation: TaskRemovalConfirmationState
  let controller: RemoteTaskController

  var body: some View {
    NavigationStack {
      Form {
        Section(L10n.string("Target")) {
          LabeledContent(L10n.string("Server"), value: confirmation.serverName)
          LabeledContent(L10n.string("Engine"), value: confirmation.engine.displayName)
          LabeledContent(L10n.string("Task")) {
            Text(confirmation.redactedTaskName)
              .multilineTextAlignment(.trailing)
          }
        }

        Section(L10n.string("Effect")) {
          Toggle(
            L10n.string("Also delete remote files"),
            isOn: Binding(
              get: { confirmation.deleteLocalData },
              set: { controller.setRemovalDeleteLocalData($0) }
            )
          )
          .disabled(confirmation.isConfirming)

          Label(
            confirmation.effectSummary,
            systemImage: confirmation.deleteLocalData ? "trash.fill" : "minus.circle"
          )
          .font(.footnote)
          .foregroundStyle(confirmation.deleteLocalData ? .red : .secondary)

          if confirmation.isProbingSafety {
            HStack(spacing: 8) {
              ProgressView()
              Text(L10n.string("Checking H&R rules and cross-seed collisions..."))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }

        if confirmation.requiresReconfirmation {
          Section {
            Label(
              L10n.string(
                "Safety conditions changed before removal. Review the updated warning and confirm "
                  + "again."
              ),
              systemImage: "exclamationmark.triangle.fill"
            )
            .font(.footnote)
            .foregroundStyle(.orange)
          }
        }

        if let message = confirmation.feedbackMessage, !confirmation.requiresReconfirmation {
          Section {
            Label(message, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(.orange)
          }
        }

        if !confirmation.safetyReport.summaryExplanation.isEmpty {
          Section(L10n.string("Safety Check")) {
            Text(confirmation.safetyReport.summaryExplanation)
              .font(.footnote)
              .foregroundStyle(
                confirmation.safetyReport.blockedItems.isEmpty ? .orange : .red
              )
            ForEach(confirmation.safetyReport.items) { item in
              Text(item.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }

        Section {
          Button(role: confirmation.deleteLocalData ? .destructive : nil) {
            Task {
              await controller.confirmRemoval()
            }
          } label: {
            if confirmation.isConfirming {
              ProgressView()
                .frame(maxWidth: .infinity)
            } else {
              Text(
                confirmation.deleteLocalData
                  ? L10n.string("Remove Task & Delete Remote Data")
                  : L10n.string("Remove Task Only")
              )
              .frame(maxWidth: .infinity)
            }
          }
          .disabled(confirmation.isConfirmDisabled)
        }
      }
      .navigationTitle(L10n.string("Confirm Removal"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) {
            controller.cancelRemoval()
          }
          .disabled(confirmation.isConfirming)
        }
      }
    }
  }
}

/// Confirmation sheet for pausing an H&R-protected task with full details and reconfirmation.
private struct TaskPauseConfirmationSheet: View {
  let confirmation: TaskPauseConfirmationState
  let controller: RemoteTaskController

  var body: some View {
    NavigationStack {
      Form {
        Section(L10n.string("Target")) {
          LabeledContent(L10n.string("Server"), value: confirmation.serverName)
          LabeledContent(L10n.string("Task")) {
            Text(confirmation.redactedTaskName)
              .multilineTextAlignment(.trailing)
          }
        }

        if confirmation.requiresReconfirmation {
          Section {
            Label(
              L10n.string(
                "Safety conditions changed before pausing. Review the updated warning and confirm "
                  + "again."
              ),
              systemImage: "exclamationmark.triangle.fill"
            )
            .font(.footnote)
            .foregroundStyle(.orange)
          }
        }

        Section(L10n.string("Safety Check")) {
          Text(confirmation.safetyReport.summaryExplanation)
            .font(.footnote)
            .foregroundStyle(.orange)
          ForEach(confirmation.safetyReport.items) { item in
            Text(item.explanation)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        Section {
          Button(role: .destructive) {
            Task {
              await controller.confirmPause(confirmation)
            }
          } label: {
            if confirmation.isConfirming {
              ProgressView()
                .frame(maxWidth: .infinity)
            } else {
              Text(L10n.string("Pause Task"))
                .frame(maxWidth: .infinity)
            }
          }
          .disabled(confirmation.isConfirming)
        }
      }
      .navigationTitle(L10n.string("Pause H&R-Protected Task?"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) {
            controller.cancelPause()
          }
          .disabled(confirmation.isConfirming)
        }
      }
    }
  }
}
