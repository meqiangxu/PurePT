import PurePTCore
import SwiftUI

/// Sheet grouping persistent tracker failures with safe retry, replacement, and removal review.
struct TrackerFailureGroupsSheet: View {
  @Environment(AppState.self) private var appState
  @State private var retainedTaskIDs: Set<TrackerCleanupRemovalItem.ID> = []
  @State private var expandedGroupIDs: Set<TrackerFailureGroupKey> = []

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      content
      Divider()
      footer
    }
    .frame(minWidth: 700, minHeight: 480)
  }

  private var header: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: headerSymbol)
        .font(.title2)
        .foregroundStyle(headerColor)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 4) {
        Text(headerTitle)
          .font(.title3.weight(.semibold))
        Text(headerSubtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()

      if appState.isTrackerCleanupRunning {
        ProgressView()
          .controlSize(.small)
      } else if appState.activeTrackerCleanupPreview == nil
        && appState.activeTrackerCleanupResult == nil
      {
        Button {
          appState.refreshTrackerFailureGroups()
        } label: {
          Label(L10n.string("Refresh"), systemImage: "arrow.clockwise")
        }
        .buttonStyle(.bordered)
      }
    }
    .padding(16)
  }

  private var headerTitle: String {
    if appState.activeTrackerCleanupResult != nil {
      return L10n.string("Task-Only Removal Results")
    }
    if appState.activeTrackerCleanupPreview != nil {
      return L10n.string("Review Task-Only Removal")
    }
    return L10n.string("Grouped Tracker Failures")
  }

  private var headerSubtitle: String {
    if appState.activeTrackerCleanupResult != nil {
      return L10n.string(
        "Downloaded files were retained. Unknown outcomes are never retried automatically."
      )
    }
    if appState.activeTrackerCleanupPreview != nil {
      return L10n.string(
        "Verify recovery coverage, H&R rules, and shared payload warnings. "
          + "Downloaded files are always kept."
      )
    }
    return L10n.string(
      "Failures are grouped by site, server, and cause. Site outages resolve on recovery."
    )
  }

  private var headerSymbol: String {
    if appState.activeTrackerCleanupResult != nil {
      return "checkmark.shield"
    }
    if appState.activeTrackerCleanupPreview != nil {
      return "exclamationmark.triangle.fill"
    }
    return "antenna.radiowaves.left.and.right.slash"
  }

  private var headerColor: Color {
    if appState.activeTrackerCleanupPreview != nil {
      return .orange
    }
    return .accentColor
  }

  @ViewBuilder
  private var content: some View {
    if let result = appState.activeTrackerCleanupResult {
      cleanupResultView(result)
    } else if let preview = appState.activeTrackerCleanupPreview {
      cleanupPreviewView(preview)
    } else {
      groupsListView
    }
  }

  private var groupsListView: some View {
    let snapshot = appState.activeTrackerFailureSnapshot
    return Group {
      if snapshot.groups.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "checkmark.circle")
            .font(.system(size: 28))
            .foregroundStyle(.green)
            .accessibilityHidden(true)
          Text(L10n.string("No active tracker failures detected."))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          ForEach(snapshot.groups) { group in
            failureGroupSection(group)
          }
        }
      }
    }
  }

  private func failureGroupSection(_ group: TrackerFailureGroup) -> some View {
    let isExpanded = expandedGroupIDs.contains(group.id)
    return Section {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          incidentBadge(group.incidentKind)
          Text(group.site)
            .font(.headline)
          Text("· \(group.serverName)")
            .font(.subheadline)
            .foregroundStyle(.secondary)
          Spacer()
          Text(L10n.format("%lld affected", Int64(group.affectedCount)))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }

        Text(group.cause.localizedTitle)
          .font(.subheadline.weight(.medium))

        Text(group.redactedEvidence)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(3)

        HStack(spacing: 16) {
          timestampLabel(L10n.string("First"), date: group.firstObservedAt)
          timestampLabel(L10n.string("Last"), date: group.lastObservedAt)
          if let lastSuccess = group.lastSucceededAt {
            timestampLabel(L10n.string("Last Success"), date: lastSuccess)
          }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)

        HStack(spacing: 8) {
          ForEach(group.recommendedActions, id: \.self) { action in
            actionButton(action, group: group)
          }
          Spacer()
          Button {
            if isExpanded {
              expandedGroupIDs.remove(group.id)
            } else {
              expandedGroupIDs.insert(group.id)
            }
          } label: {
            Text(
              isExpanded
                ? L10n.string("Hide Tasks")
                : L10n.string("Show Tasks")
            )
          }
          .buttonStyle(.borderless)
          .font(.caption)
        }

        if isExpanded {
          Divider()
          ForEach(group.tasks) { task in
            HStack(spacing: 8) {
              VStack(alignment: .leading, spacing: 2) {
                Text(task.torrentName)
                  .font(.caption.weight(.medium))
                HStack(spacing: 8) {
                  Text(task.redactedEvidence)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                  if task.hasHealthyTracker {
                    Text(L10n.string("Healthy alternate tracker"))
                      .font(.caption2)
                      .foregroundStyle(.green)
                  }
                }
              }
              Spacer()
              Button(L10n.string("Retry")) {
                Task { @MainActor in
                  await appState.retrySingleTrackerFailure(
                    serverID: task.serverID,
                    torrentID: task.torrentID
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
            .padding(.vertical, 2)
          }
        }
      }
      .padding(.vertical, 4)
    }
  }

  @ViewBuilder
  private func actionButton(
    _ action: TrackerFailureAction,
    group: TrackerFailureGroup
  ) -> some View {
    switch action {
    case .retryWithCooldown:
      Button(action.localizedLabel) {
        Task { @MainActor in
          await appState.retryTrackerFailureGroup(group)
        }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    case .openTrackerReplaceSheet:
      Button(action.localizedLabel) {
        appState.openTrackerReplacement(for: group)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    case .reviewRemovalCandidates:
      Button(action.localizedLabel) {
        retainedTaskIDs.removeAll()
        Task { @MainActor in
          await appState.prepareTrackerCleanupRemovalPreview(for: group)
        }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    case .inspectLocalData, .checkSitePolicy:
      Text(action.localizedLabel)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func cleanupPreviewView(_ preview: TrackerCleanupRemovalPreview) -> some View {
    List {
      if preview.collisionProbeDidFail {
        Section {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text(L10n.string("Shared payload check was incomplete. Downloaded files remain safe."))
              .font(.caption)
          }
        }
      }

      if preview.missingCoverageCount > 0 {
        Section {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text(
              L10n.format(
                "%lld eligible task(s) lack a verified archive copy of their original metadata.",
                Int64(preview.missingCoverageCount)
              )
            )
            .font(.caption)
          }
        }
      }

      Section {
        ForEach(preview.items) { item in
          cleanupPreviewRow(item)
        }
      }
    }
  }

  private func cleanupPreviewRow(_ item: TrackerCleanupRemovalItem) -> some View {
    let isRetained = retainedTaskIDs.contains(item.id)
    return HStack(alignment: .top, spacing: 10) {
      if item.canRemoveTaskOnly {
        Toggle(
          "",
          isOn: Binding(
            get: { !isRetained },
            set: { shouldRemove in
              if shouldRemove {
                retainedTaskIDs.remove(item.id)
              } else {
                retainedTaskIDs.insert(item.id)
              }
            }
          )
        )
        .labelsHidden()
      } else {
        Image(systemName: "hand.raised.fill")
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(item.torrentName)
            .font(.subheadline.weight(.medium))
          Text(item.site)
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        HStack(spacing: 8) {
          Text(item.recoveryCoverage.localizedLabel)
            .font(.caption2.weight(.medium))
            .foregroundStyle(
              item.recoveryCoverage.hasVerifiedOriginalCopy ? .green : .orange
            )
          if item.hasSharedPayloadWarning {
            Text(L10n.string("Shared payload detected"))
              .font(.caption2)
              .foregroundStyle(.orange)
          }
          if let skip = item.skipReason {
            Text(skip.localizedDescription)
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
        }
      }
      Spacer()
    }
    .padding(.vertical, 2)
  }

  private func cleanupResultView(_ result: TrackerCleanupRemovalResult) -> some View {
    List {
      Section {
        Text(
          L10n.format(
            "Confirmed: %lld · Skipped: %lld · Failed: %lld · Unknown: %lld",
            Int64(result.confirmedCount),
            Int64(result.skippedCount),
            Int64(result.failedCount),
            Int64(result.unknownCount)
          )
        )
        .font(.subheadline.weight(.medium))
      }
      Section {
        ForEach(result.outcomes) { outcome in
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              if !outcome.torrentName.isEmpty {
                Text(outcome.torrentName)
                  .font(.caption.weight(.medium))
              }
              Text(outcome.torrentID.rawValue)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(outcome.status.localizedLabel)
              .font(.caption.weight(.medium))
            if let reason = outcome.skipReason {
              Text(reason.localizedDescription)
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
        }
      }
    }
  }

  private func incidentBadge(_ kind: TrackerFailureIncidentKind) -> some View {
    Text(kind.localizedLabel)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(
        kind == .siteOutage ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.15)
      )
      .foregroundStyle(kind == .siteOutage ? .orange : .secondary)
      .clipShape(Capsule())
  }

  private func timestampLabel(_ label: String, date: Date) -> some View {
    Text("\(label): \(date.formatted(date: .abbreviated, time: .shortened))")
  }

  private var footer: some View {
    HStack {
      if let preview = appState.activeTrackerCleanupPreview,
        appState.activeTrackerCleanupResult == nil
      {
        Button(L10n.string("Back")) {
          appState.fleetBridge.activeTrackerCleanupPreview = nil
        }
        Spacer()
        let selectedTaskIDs = Set(
          preview.items.compactMap { item -> TrackerCleanupRemovalItem.ID? in
            guard item.canRemoveTaskOnly, !retainedTaskIDs.contains(item.id) else {
              return nil
            }
            return item.id
          }
        )
        let selectedCount = selectedTaskIDs.count
        Button(L10n.format("Remove %lld Task(s) Only", Int64(selectedCount))) {
          Task { @MainActor in
            await appState.executeTrackerCleanupTaskOnlyRemoval(
              preview: preview,
              retainedTaskIDs: retainedTaskIDs,
              confirmedTaskIDs: selectedTaskIDs,
              archiveWasCancelled: false
            )
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(selectedCount == 0 || appState.isTrackerCleanupRunning)
      } else {
        Spacer()
        Button(L10n.string("Done")) {
          appState.dismissTrackerFailureGroupsSheet()
        }
        .buttonStyle(.borderedProminent)
        .disabled(appState.isTrackerCleanupRunning)
      }
    }
    .padding(16)
  }
}
