import PurePTCore
import SwiftUI

/// Single-task inspector displaying transfer details, files, trackers, safe error diagnosis,
/// H&R status, transfer controls, and removal confirmation across modal, pushed, and inline
/// split-view layouts.
struct TaskDetailView: View {
  enum PresentationStyle: Equatable {
    case modal
    case pushed
    case inline
  }

  @Environment(\.locale) private var locale
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let controller: RemoteTaskController
  let presentationStyle: PresentationStyle
  let onRemovalSheetDismissed: (() -> Void)?

  init(
    controller: RemoteTaskController,
    presentationStyle: PresentationStyle = .modal,
    onRemovalSheetDismissed: (() -> Void)? = nil
  ) {
    self.controller = controller
    self.presentationStyle = presentationStyle
    self.onRemovalSheetDismissed = onRemovalSheetDismissed
  }

  var body: some View {
    Group {
      if presentationStyle == .modal {
        NavigationStack {
          detailContainer
        }
        .interactiveDismissDisabled(controller.pendingAction != nil)
      } else {
        detailContainer
          .navigationBarBackButtonHidden(
            presentationStyle == .pushed && controller.pendingAction != nil
          )
      }
    }
  }

  private var detailContainer: some View {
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
          .mobilePrimaryProminentButton()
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
      if presentationStyle == .modal {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Done")) {
            controller.close()
            dismiss()
          }
          .disabled(controller.pendingAction != nil)
        }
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
        if let onRemovalSheetDismissed {
          onRemovalSheetDismissed()
        } else if controller.didRemoveInspectedTask {
          dismiss()
        }
      }
    ) {
      if let confirmation = controller.removalConfirmation {
        TaskRemovalConfirmationSheet(
          confirmation: confirmation,
          controller: controller
        )
        .id(locale.identifier)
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
        .id(locale.identifier)
        .interactiveDismissDisabled(confirmation.isConfirming)
      }
    }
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
          .foregroundStyle(
            feedback.isError
              ? MobileTheme.dangerForeground.color(for: colorScheme)
              : MobileTheme.successForeground.color(for: colorScheme)
          )
          .fixedSize(horizontal: false, vertical: true)
        }
      }

      if let detailError = controller.detailError {
        Section {
          Label(detailError, systemImage: "wifi.exclamationmark")
            .font(.footnote)
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      Section(L10n.string("Controls")) {
        controlButtons(detail)
          .disabled(!detail.id.isCanonicalInfoHash)
        if let reason = detail.reannounceUnavailableReason {
          Text(reason)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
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
              .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
            Text(diagnosis.explanation)
              .font(.footnote)
              .fixedSize(horizontal: false, vertical: true)
            if let action = diagnosis.action {
              Text(action)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if diagnosis.matchedDictionaryEntry {
              Text(diagnosis.redactedSourceMessage)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          .padding(.vertical, 2)
        }
      }

      Section(L10n.string("Transfer")) {
        LabeledContent(L10n.string("Server"), value: detail.serverName)
        LabeledContent(L10n.string("Engine"), value: detail.engine.displayName)
        if !detail.redactedEndpoint.isEmpty {
          LabeledContent(L10n.string("Endpoint")) {
            Text(detail.redactedEndpoint)
              .font(.caption.monospaced())
              .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        LabeledContent(L10n.string("Status")) {
          MobileLabeledStatusValue(detail.stateLabel, systemImage: detail.stateSymbolName)
            .foregroundStyle(
              detail.hasError
                ? MobileTheme.dangerForeground.color(for: colorScheme)
                : .primary
            )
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
              .accessibilityLabel(L10n.string("Progress"))
              .accessibilityValue(detail.progressText)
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
        if detail.addedDate > 0 {
          LabeledContent(L10n.string("Added"), value: detail.addedDateText)
        }
        if !detail.downloadDir.isEmpty {
          LabeledContent(L10n.string("Location")) {
            Text(detail.downloadDir)
              .font(.caption.monospaced())
              .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        if !detail.labels.isEmpty {
          LabeledContent(L10n.string("Labels"), value: detail.labels.joined(separator: ", "))
        }
      }

      Section(L10n.string("H&R Status")) {
        let evaluation = detail.hitAndRunEvaluation
        MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 6) {
          Label(
            evaluation.requiresRemovalWarning
              ? L10n.string("Protected")
              : L10n.string("Not Protected"),
            systemImage: evaluation.requiresRemovalWarning
              ? "clock.badge.exclamationmark" : "checkmark.shield"
          )
          .foregroundStyle(
            evaluation.requiresRemovalWarning
              ? MobileTheme.warningForeground.color(for: colorScheme)
              : MobileTheme.successForeground.color(for: colorScheme)
          )
          .fixedSize(horizontal: false, vertical: true)

          if !dynamicTypeSize.isAccessibilitySize {
            Spacer(minLength: 4)
          }

          if let host = evaluation.matchedTrackerHost {
            Text(host)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Text(evaluation.tooltipText)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      Section(L10n.format("Trackers (%lld)", detail.trackers.count)) {
        if detail.trackers.isEmpty {
          Text(L10n.string("No tracker information reported."))
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          ForEach(detail.trackers) { tracker in
            trackerRow(tracker)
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
            fileRow(file)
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
            .fixedSize(horizontal: false, vertical: true)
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
            .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(controller.isCommandPending)
      }
      .disabled(!detail.id.isCanonicalInfoHash)
    }
    .refreshable {
      await controller.refreshDetail()
    }
  }

  private func trackerRow(_ tracker: TaskTrackerPresentation) -> some View {
    let statusColor: Color =
      tracker.hasError ? MobileTheme.dangerForeground.color(for: colorScheme) : .secondary
    let statusSymbol = tracker.hasError ? "exclamationmark.triangle.fill" : "checkmark.circle"

    return VStack(alignment: .leading, spacing: 4) {
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 6) {
        Text(tracker.host)
          .font(.subheadline.weight(.medium))
          .fixedSize(horizontal: false, vertical: true)
        if !dynamicTypeSize.isAccessibilitySize {
          Spacer(minLength: 4)
        }
        Label(tracker.announceStateLabel, systemImage: statusSymbol)
          .font(.caption2)
          .foregroundStyle(statusColor)
      }
      Text(tracker.redactedAnnounceURL)
        .font(.caption2.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
        .fixedSize(horizontal: false, vertical: true)
      if !tracker.redactedLastAnnounceResult.isEmpty {
        Text(tracker.redactedLastAnnounceResult)
          .font(.caption)
          .foregroundStyle(statusColor)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let diag = tracker.errorDiagnosis {
        Label("\(diag.title): \(diag.action)", systemImage: "info.circle.fill")
          .font(.caption2)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 10) {
        Text(L10n.format("Tier %lld", tracker.tier))
        Text(L10n.format("S: %@", tracker.seederCountText))
          .accessibilityLabel(L10n.format("Seeders: %@", tracker.seederCountText))
        Text(L10n.format("L: %@", tracker.leecherCountText))
          .accessibilityLabel(L10n.format("Leechers: %@", tracker.leecherCountText))
        Text(L10n.format("D: %@", tracker.downloadCountText))
          .accessibilityLabel(L10n.format("Downloads: %@", tracker.downloadCountText))
      }
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.secondary)
    }
    .padding(.vertical, 2)
  }

  private func fileRow(_ file: TaskFilePresentation) -> some View {
    let statusColor: Color =
      file.wanted ? .secondary : MobileTheme.warningForeground.color(for: colorScheme)
    let statusSymbol = file.wanted ? "doc" : "slash.circle"
    let statusText = file.wanted ? file.progressText : L10n.string("Skipped")

    return VStack(alignment: .leading, spacing: 4) {
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .firstTextBaseline) {
        Text(file.name)
          .font(.caption.weight(.medium))
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
          .fixedSize(horizontal: false, vertical: true)
        if !dynamicTypeSize.isAccessibilitySize {
          Spacer(minLength: 8)
        }
        Label(statusText, systemImage: statusSymbol)
          .font(.caption2.monospacedDigit())
          .foregroundStyle(statusColor)
      }
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
        ProgressView(value: file.progress, total: 1.0)
          .tint(file.wanted ? Color.accentColor : .secondary)
          .accessibilityHidden(true)
        Text("\(file.completedSizeText) / \(file.sizeText)")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder
  private func controlButtons(_ detail: TaskDetailPresentation) -> some View {
    if dynamicTypeSize.isAccessibilitySize {
      VStack(alignment: .leading, spacing: 10) {
        actionButtons(detail)
      }
    } else {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          actionButtons(detail)
        }
        VStack(alignment: .leading, spacing: 10) {
          actionButtons(detail)
        }
      }
    }
  }

  @ViewBuilder
  private func actionButtons(_ detail: TaskDetailPresentation) -> some View {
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
            .fixedSize(horizontal: false, vertical: true)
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
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
        }
      }
      .mobilePrimaryProminentButton()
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
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity)
      }
    }
    .buttonStyle(.bordered)
    .disabled(!detail.canReannounce || controller.isCommandPending)
  }
}

/// Confirmation sheet clearly distinguishing removing a task from deleting remote data.
private struct TaskRemovalConfirmationSheet: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let confirmation: TaskRemovalConfirmationState
  let controller: RemoteTaskController

  var body: some View {
    NavigationStack {
      Form {
        Section(L10n.string("Target")) {
          LabeledContent(L10n.string("Server"), value: confirmation.serverName)
          LabeledContent(L10n.string("Engine"), value: confirmation.engine.displayName)
          if !confirmation.redactedEndpoint.isEmpty {
            LabeledContent(L10n.string("Endpoint")) {
              Text(confirmation.redactedEndpoint)
                .font(.caption.monospaced())
                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          LabeledContent(L10n.string("Task")) {
            Text(confirmation.redactedTaskName)
              .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
              .fixedSize(horizontal: false, vertical: true)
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
          .foregroundStyle(
            confirmation.deleteLocalData
              ? MobileTheme.dangerForeground.color(for: colorScheme) : .secondary
          )
          .fixedSize(horizontal: false, vertical: true)

          if confirmation.isProbingSafety {
            HStack(spacing: 8) {
              ProgressView()
              Text(L10n.string("Checking H&R rules and cross-seed collisions..."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
          }
        }

        if let message = confirmation.feedbackMessage, !confirmation.requiresReconfirmation {
          Section {
            Label(message, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }
        }

        if !confirmation.safetyReport.summaryExplanation.isEmpty {
          let isBlocked = !confirmation.safetyReport.blockedItems.isEmpty
          let alertColor =
            isBlocked
            ? MobileTheme.dangerForeground.color(for: colorScheme)
            : MobileTheme.warningForeground.color(for: colorScheme)
          let alertSymbol = isBlocked ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"

          Section(isBlocked ? L10n.string("Deletion Blocked") : L10n.string("Safety Warning")) {
            Label(confirmation.safetyReport.summaryExplanation, systemImage: alertSymbol)
              .font(.footnote.weight(.medium))
              .foregroundStyle(alertColor)
              .fixedSize(horizontal: false, vertical: true)
            ForEach(confirmation.safetyReport.items) { item in
              Text(item.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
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
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let confirmation: TaskPauseConfirmationState
  let controller: RemoteTaskController

  var body: some View {
    NavigationStack {
      Form {
        Section(L10n.string("Target")) {
          LabeledContent(L10n.string("Server"), value: confirmation.serverName)
          LabeledContent(L10n.string("Engine"), value: confirmation.engine.displayName)
          if !confirmation.redactedEndpoint.isEmpty {
            LabeledContent(L10n.string("Endpoint")) {
              Text(confirmation.redactedEndpoint)
                .font(.caption.monospaced())
                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          LabeledContent(L10n.string("Task")) {
            Text(confirmation.redactedTaskName)
              .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
              .fixedSize(horizontal: false, vertical: true)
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
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
          }
        }

        Section(L10n.string("Safety Warning")) {
          Label(
            confirmation.safetyReport.summaryExplanation,
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.footnote.weight(.medium))
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
          ForEach(confirmation.safetyReport.items) { item in
            Text(item.explanation)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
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
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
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
