import PurePTCore
import SwiftUI

struct BatchOperationHistorySheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var selectedKind: BatchOperationKind?
  @State private var selectedStatus: BatchOutcomeStatus?
  @State private var selectedServerID: UUID?
  @State private var expandedRecordIDs: Set<UUID> = []
  @State private var showClearConfirmation = false
  @State private var activeUndoPreview: BatchLabelUndoPreview?
  @State private var isApplyingUndo = false

  private let maxRecordOptions = [50, 200, 500, 1_000]
  private let maxAgeDayOptions = [7, 30, 90, 365]

  private var filteredRecords: [BatchOperationRecord] {
    appState.batchOperationRecords.filter { record in
      if let selectedKind, record.kind != selectedKind {
        return false
      }
      if let selectedServerID, record.serverID != selectedServerID {
        return false
      }
      if let selectedStatus, record.overallStatus != selectedStatus {
        return false
      }
      return true
    }
  }

  private var groupedByDay: [(day: Date, records: [BatchOperationRecord])] {
    let calendar = Calendar.current
    let buckets = Dictionary(grouping: filteredRecords) { record in
      calendar.startOfDay(for: record.createdAt)
    }
    return buckets.keys.sorted(by: >).compactMap { day in
      guard let records = buckets[day] else { return nil }
      return (day: day, records: records)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      filterBar
      if let notice = appState.batchHistoryReconciliationNotice {
        Divider()
        reconciliationNoticeBanner(notice)
      }
      Divider()
      content
      Divider()
      footer
    }
    .frame(minWidth: 720, minHeight: 520)
    .onAppear {
      appState.clearBatchHistoryReconciliationNotice()
    }
    .onDisappear {
      appState.clearBatchHistoryReconciliationNotice()
    }
    .alert(
      L10n.string("Clear Operation History?"),
      isPresented: $showClearConfirmation
    ) {
      Button(L10n.string("Cancel"), role: .cancel) {}
      Button(L10n.string("Clear History"), role: .destructive) {
        appState.clearBatchHistory()
      }
    } message: {
      Text(
        L10n.string(
          "This deletes all local operation records. It does not revert or replay server actions."
        )
      )
    }
    .sheet(item: $activeUndoPreview) { preview in
      BatchLabelUndoPreviewSheet(
        preview: preview,
        isApplying: isApplyingUndo,
        onConfirm: {
          Task {
            isApplyingUndo = true
            let didApply = await appState.applyLabelUndo(preview: preview)
            isApplyingUndo = false
            if didApply {
              activeUndoPreview = nil
            } else {
              activeUndoPreview = appState.prepareLabelUndoPreview(for: preview.recordID)
            }
          }
        },
        onCancel: {
          activeUndoPreview = nil
        }
      )
      .environment(appState)
      .environment(\.locale, appState.languageMode.effectiveLocale)
      .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
  }

  private var header: some View {
    HStack(alignment: .top, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.string("Operation History"))
          .font(.title3.weight(.semibold))
        Text(
          L10n.string(
            "Bounded local log of batch outcomes. Raw RPC data, paths, URLs, tokens, "
              + "credentials, and torrent names are excluded."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
      if appState.pendingBatchReconciliationCount > 0 {
        Button {
          Task {
            _ = await appState.reconcileAllPendingBatchRecordsLive()
          }
        } label: {
          Label(
            L10n.format("Reconcile (%lld)", appState.pendingBatchReconciliationCount),
            systemImage: "arrow.triangle.2.circlepath"
          )
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(
          appState.isAnyBatchHistoryReconciling
            || appState.isFleetBatchReconciling
            || appState.isFleetBatchRunning
        )
      }
      Button(L10n.string("Done")) {
        dismiss()
      }
      .keyboardShortcut(.defaultAction)
    }
    .padding(16)
  }

  private var filterBar: some View {
    HStack(spacing: 12) {
      Picker(L10n.string("Operation"), selection: $selectedKind) {
        Text(L10n.string("All Operations")).tag(BatchOperationKind?.none)
        ForEach(BatchOperationKind.allCases) { kind in
          Text(kind.localizedTitle).tag(BatchOperationKind?.some(kind))
        }
      }
      .labelsHidden()
      .frame(width: 150)

      Picker(L10n.string("Outcome"), selection: $selectedStatus) {
        Text(L10n.string("All Outcomes")).tag(BatchOutcomeStatus?.none)
        ForEach(BatchOutcomeStatus.allCases) { status in
          Text(status.localizedLabel).tag(BatchOutcomeStatus?.some(status))
        }
      }
      .labelsHidden()
      .frame(width: 140)

      Picker(L10n.string("Server"), selection: $selectedServerID) {
        Text(L10n.string("All Servers")).tag(UUID?.none)
        ForEach(appState.profiles) { profile in
          Text(SensitiveTextRedactor.redactSensitiveText(profile.name))
            .tag(UUID?.some(profile.id))
        }
      }
      .labelsHidden()
      .frame(width: 160)

      Spacer()

      if let lastError = appState.batchHistoryLastError {
        Label(lastError, systemImage: "exclamationmark.triangle.fill")
          .font(.caption2)
          .foregroundStyle(.orange)
          .lineLimit(1)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }

  private func reconciliationNoticeBanner(_ notice: ActionNotice) -> some View {
    let iconName: String
    let tint: Color
    switch notice.style {
    case .success:
      iconName = "checkmark.circle.fill"
      tint = .green
    case .info:
      iconName = "info.circle.fill"
      tint = .secondary
    case .warning:
      iconName = "exclamationmark.triangle.fill"
      tint = .orange
    case .error:
      iconName = "xmark.octagon.fill"
      tint = .red
    }
    return HStack(spacing: 8) {
      Image(systemName: iconName)
        .foregroundStyle(tint)
      Text(notice.message)
        .font(.caption)
        .foregroundStyle(.primary)
        .lineLimit(2)
      Spacer()
      Button {
        appState.clearBatchHistoryReconciliationNotice()
      } label: {
        Image(systemName: "xmark")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(L10n.string("Dismiss"))
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .background(tint.opacity(0.08))
  }

  @ViewBuilder
  private var content: some View {
    if filteredRecords.isEmpty {
      VStack(spacing: 8) {
        Image(systemName: "clock.arrow.circlepath")
          .font(.system(size: 30))
          .foregroundStyle(.secondary)
        Text(L10n.string("No operation records match the current filter."))
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      List {
        ForEach(groupedByDay, id: \.day) { section in
          Section(section.day.formatted(date: .abbreviated, time: .omitted)) {
            ForEach(section.records) { record in
              BatchOperationRecordRow(
                record: record,
                isExpanded: expandedRecordIDs.contains(record.id),
                onToggleExpanded: {
                  if expandedRecordIDs.contains(record.id) {
                    expandedRecordIDs.remove(record.id)
                  } else {
                    expandedRecordIDs.insert(record.id)
                  }
                },
                onReconcile: {
                  Task {
                    _ = await appState.reconcileBatchRecordLive(record.id)
                  }
                },
                onPreviewUndo: {
                  activeUndoPreview = appState.prepareLabelUndoPreview(for: record.id)
                }
              )
            }
          }
        }
      }
      .listStyle(.inset)
    }
  }

  private var footer: some View {
    HStack(spacing: 12) {
      Picker(
        L10n.string("Max Entries"),
        selection: Binding(
          get: { appState.batchHistoryRetention.maxRecords },
          set: { newValue in
            var policy = appState.batchHistoryRetention
            policy.maxRecords = newValue
            appState.updateBatchHistoryRetention(policy)
          }
        )
      ) {
        ForEach(maxRecordOptions, id: \.self) { count in
          Text(L10n.format("%lld entries", count)).tag(count)
        }
      }
      .frame(width: 185)

      Picker(
        L10n.string("Keep For"),
        selection: Binding(
          get: { appState.batchHistoryRetention.maxAgeDays },
          set: { newValue in
            var policy = appState.batchHistoryRetention
            policy.maxAgeDays = newValue
            appState.updateBatchHistoryRetention(policy)
          }
        )
      ) {
        ForEach(maxAgeDayOptions, id: \.self) { days in
          Text(L10n.format("%lld days", days)).tag(days)
        }
      }
      .frame(width: 165)

      Spacer()

      Button(L10n.string("Clear History"), role: .destructive) {
        showClearConfirmation = true
      }
      .disabled(appState.batchOperationRecords.isEmpty)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }
}

private struct BatchOperationRecordRow: View {
  @Environment(AppState.self) private var appState

  let record: BatchOperationRecord
  let isExpanded: Bool
  let onToggleExpanded: () -> Void
  let onReconcile: () -> Void
  let onPreviewUndo: () -> Void

  private var serverName: String {
    appState.resolveLiveServerDisplayName(for: record.serverID)
  }

  private var liveProfileMatches: Bool {
    guard let profile = appState.profilesByID[record.serverID] else { return false }
    return record.matchesServerBinding(profile)
  }

  private var counts: BatchOutcomeCounts {
    record.statusCounts
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .center, spacing: 10) {
        Button(action: onToggleExpanded) {
          Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 14)
        }
        .buttonStyle(.plain)

        Image(systemName: record.kind.symbolName)
          .foregroundStyle(record.isDestructive ? .red : .accentColor)
          .frame(width: 18)

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(record.isUndoRecord ? L10n.string("Label Undo") : record.kind.localizedTitle)
              .font(.subheadline.weight(.semibold))
            Text("·")
              .foregroundStyle(.tertiary)
            Text(serverName)
              .font(.subheadline)
              .foregroundStyle(.secondary)
            if !liveProfileMatches {
              Text(L10n.string("Profile Changed"))
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(.orange.opacity(0.15), in: Capsule())
                .foregroundStyle(.orange)
            }
          }
          HStack(spacing: 8) {
            Text(record.createdAt.formatted(date: .omitted, time: .standard))
              .font(.caption)
              .foregroundStyle(.secondary)
            Text(record.reversibility.localizedLabel)
              .font(.caption2)
              .foregroundStyle(record.reversibility.isReversible ? .green : .secondary)
          }
        }

        Spacer()

        outcomePills

        if record.needsReconciliation {
          Button(L10n.string("Reconcile")) {
            onReconcile()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(
            appState.isReconcilingBatchRecord(record.id)
              || appState.isFleetBatchReconciling
              || appState.isFleetBatchRunning
          )
        } else if FleetBatchActionKind(batchOperationKind: record.kind) != nil,
          case .allowed = appState.retryEligibility(for: record)
        {
          Button(L10n.string("Retry Failed…")) {
            Task {
              _ = await appState.prepareFleetBatchRetryPreview(for: [record.id])
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(
            appState.isAnyBatchHistoryReconciling
              || appState.isFleetBatchReconciling
              || appState.isFleetBatchRunning
          )
        } else if record.kind == .labelChange && record.reversibility.isReversible {
          Button(L10n.string("Preview Undo…")) {
            onPreviewUndo()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
      }

      if isExpanded {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(record.items) { item in
            BatchOperationItemRow(
              item: item,
              serverID: record.serverID,
              operationKind: record.kind
            )
          }
        }
        .padding(.leading, 32)
        .padding(.top, 2)
      }
    }
    .padding(.vertical, 4)
  }

  private var outcomePills: some View {
    HStack(spacing: 4) {
      if counts.confirmed > 0 {
        StatusCountPill(count: counts.confirmed, label: L10n.string("Confirmed"), color: .green)
      }
      if counts.requested > 0 {
        StatusCountPill(count: counts.requested, label: L10n.string("Requested"), color: .blue)
      }
      if counts.skipped > 0 {
        StatusCountPill(count: counts.skipped, label: L10n.string("Skipped"), color: .secondary)
      }
      if counts.failed > 0 {
        StatusCountPill(count: counts.failed, label: L10n.string("Failed"), color: .red)
      }
      if counts.unknown > 0 {
        StatusCountPill(count: counts.unknown, label: L10n.string("Unknown"), color: .orange)
      }
    }
  }
}

private struct BatchOperationItemRow: View {
  @Environment(AppState.self) private var appState

  let item: BatchOperationItem
  let serverID: UUID
  let operationKind: BatchOperationKind

  private var displayName: String {
    appState.resolveLiveTorrentDisplayName(for: item, serverID: serverID)
      ?? item.redactedIdentifierLabel
  }

  var body: some View {
    HStack(spacing: 8) {
      Text(displayName)
        .font(.caption)
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer()

      if let delta = item.labelDelta, operationKind == .labelChange {
        let before = delta.priorLabels.isEmpty ? "—" : delta.priorLabels.joined(separator: ", ")
        let after = delta.targetLabels.isEmpty ? "—" : delta.targetLabels.joined(separator: ", ")
        Text("\(before) → \(after)")
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      if item.wasLocalDataDeletionRequested {
        Text(L10n.string("Local data"))
          .font(.caption2)
          .foregroundStyle(.red)
      }

      if item.isUndone {
        Text(L10n.string("Undone"))
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      if let reason = item.failureCategory {
        Text(reason.localizedDescription)
          .font(.caption2)
          .foregroundStyle(item.status == .unknown ? .orange : .secondary)
          .lineLimit(1)
      }

      Text(item.status.localizedLabel)
        .font(.caption2.weight(.medium))
        .foregroundStyle(colorForStatus(item.status))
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

private struct StatusCountPill: View {
  let count: Int
  let label: String
  let color: Color

  var body: some View {
    Text("\(count) \(label)")
      .font(.caption2.weight(.medium))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.14), in: Capsule())
      .foregroundStyle(color)
  }
}

private struct BatchLabelUndoPreviewSheet: View {
  @Environment(AppState.self) private var appState

  let preview: BatchLabelUndoPreview
  let isApplying: Bool
  let onConfirm: () -> Void
  let onCancel: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(L10n.string("Preview Label Undo"))
          .font(.title3.weight(.semibold))
        Text(
          L10n.format(
            "Server: %@",
            appState.resolveLiveServerDisplayName(for: preview.serverID)
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(16)

      Divider()

      List(preview.items) { item in
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            let dummyItem = BatchOperationItem(torrentID: item.torrentID)
            Text(
              appState.resolveLiveTorrentDisplayName(for: dummyItem, serverID: preview.serverID)
                ?? dummyItem.redactedIdentifierLabel
            )
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            Spacer()
            if item.isEligible {
              Text(L10n.string("Ready to Revert"))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.green)
            } else {
              Text(L10n.string("Blocked"))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
            }
          }
          if item.isEligible {
            let fromText =
              item.currentLabels.isEmpty ? "—" : item.currentLabels.joined(separator: ", ")
            let toText =
              item.revertToLabels.isEmpty ? "—" : item.revertToLabels.joined(separator: ", ")
            Text("\(fromText) → \(toText)")
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
          } else if let reason = item.blockReason {
            Text(reason.localizedDescription)
              .font(.caption)
              .foregroundStyle(.orange)
          }
        }
        .padding(.vertical, 2)
      }

      Divider()

      HStack {
        Text(
          L10n.format(
            "%lld eligible, %lld blocked",
            preview.eligibleItems.count,
            preview.blockedItems.count
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)

        Spacer()

        Button(L10n.string("Cancel")) {
          onCancel()
        }
        .keyboardShortcut(.cancelAction)
        .disabled(isApplying)

        Button(L10n.string("Revert Labels")) {
          onConfirm()
        }
        .buttonStyle(.borderedProminent)
        .disabled(!preview.canApplyEligible || isApplying)
      }
      .padding(16)
    }
    .frame(minWidth: 520, minHeight: 360)
  }
}
