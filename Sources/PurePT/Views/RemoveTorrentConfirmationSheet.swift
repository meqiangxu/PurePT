import PurePTCore
import SwiftUI

struct RemoveTorrentConfirmationSheet: View {
  @Environment(AppState.self) private var appState

  let request: PendingRemovalRequest
  let initialRequiresRemovalWarning: Bool
  let onCancel: () -> Void
  let onConfirm: (Bool, RemovalSafetyKey) -> Void

  @State private var probe: RemovalSafetyProbe?
  @State private var reclaimGroups: RemovalReclaimGroups?
  @State private var reclaimEstimate: RemovalReclaimEstimate?
  @State private var hasStarted = false
  @State private var deleteLocalData = false
  @State private var confirmation: RemovalSafetyKey?

  static func refreshedCollisionReport(
    from rawReport: CrossSeedCollisionReport,
    appState: AppState
  ) -> CrossSeedCollisionReport {
    _ = appState.reclaimInputsRevision
    _ = appState.hitAndRunWarningRevision
    return rawReport.refreshingSiblings(appState.torrentSnapshot(withID:transmissionID:))
  }

  var body: some View {
    let key = appState.removalSafetyKey(for: request)
    // Do not display stale clearance while SwiftUI schedules the replacement task.
    let current = probe?.key == key ? probe : nil
    let canDelete = current?.permitsDeletion(for: key) == true
    let isProbingSafety = current == nil || confirmation != nil
    let groupingKey = current?.reclaimGroupingKey(
      deleteLocalData: deleteLocalData, isProbingSafety: isProbingSafety
    )
    let estimateKey = groupingKey.flatMap { liveKey in
      reclaimGroups.flatMap { appState.removalReclaimEstimateKey(for: $0, liveKey: liveKey) }
    }
    let currentEstimateBytes = estimateKey.flatMap { reclaimEstimate?.bytes(for: $0) }
    RemovalConfirmationContent(
      request: request,
      onCancel: {
        confirmation = nil
        onCancel()
      },
      onConfirm: { deleteFiles in
        if deleteFiles {
          guard canDelete, deleteLocalData, key == appState.removalSafetyKey(for: request)
          else { return }
          confirmation = key
        } else {
          onConfirm(false, key)
        }
      },
      deleteLocalData: Binding(
        get: { canDelete && deleteLocalData },
        set: { deleteLocalData = canDelete && $0 }
      ),
      probe: current,
      rawCollisionReport: current?.collisionReport ?? .empty,
      reclaimEstimateBytes: currentEstimateBytes,
      isProbingSafety: isProbingSafety
    )
    .task(id: key) {
      let allowDefault = !hasStarted && !initialRequiresRemovalWarning
      hasStarted = true
      confirmation = nil
      deleteLocalData = false
      probe = nil
      reclaimGroups = nil
      reclaimEstimate = nil
      guard let completed = await appState.checkRemovalSafety(for: key) else { return }
      probe = completed
      if allowDefault {
        deleteLocalData = completed.shouldPreselectDeletion(
          for: key, hasCollisions: completed.collisionReport.hasCollisions)
      }
    }
    .task(id: groupingKey) {
      guard let groupingKey, let current, reclaimGroups?.key != groupingKey else { return }
      guard
        let groups = await appState.removalReclaimGroupsOffMainActor(
          for: groupingKey, filesByTorrentID: current.result.filesByTorrentID
        ),
        !Task.isCancelled
      else { return }
      reclaimGroups = groups
    }
    .task(id: estimateKey) {
      // Preserve a matching cached estimate if the user toggles deleteLocalData off and back on.
      guard let estimateKey else { return }
      if reclaimEstimate?.key == estimateKey { return }
      reclaimEstimate = nil
      guard
        let computed = await appState.estimateReclaimableBytesOffMainActor(for: estimateKey),
        !Task.isCancelled
      else { return }
      reclaimEstimate = computed
    }
    .task(id: confirmation) {
      guard let confirmation, let previous = probe, previous.permitsDeletion(for: confirmation)
      else { return }
      // File lists fetched only for this sheet can change without a normal polling update.
      guard let fresh = await appState.checkRemovalSafety(for: confirmation),
        self.confirmation == confirmation, !Task.isCancelled
      else { return }
      self.confirmation = nil
      guard fresh.confirms(previous), deleteLocalData else {
        deleteLocalData = false
        probe = fresh
        return
      }
      onConfirm(true, confirmation)
    }
  }
}

private struct RemovalConfirmationContent: View {
  @Environment(AppState.self) private var appState

  let request: PendingRemovalRequest
  let onCancel: () -> Void
  let onConfirm: (Bool) -> Void
  @Binding var deleteLocalData: Bool
  let probe: RemovalSafetyProbe?
  let rawCollisionReport: CrossSeedCollisionReport
  let reclaimEstimateBytes: Int64?
  let isProbingSafety: Bool

  private var collisionReport: CrossSeedCollisionReport {
    RemoveTorrentConfirmationSheet.refreshedCollisionReport(
      from: rawCollisionReport,
      appState: appState
    )
  }

  private var hardlinkSummary: BatchHardlinkInspectionSummary {
    probe?.hardlinks ?? .empty
  }

  private var torrents: [Torrent] {
    _ = appState.reclaimInputsRevision
    return appState.liveTorrents(for: request)
  }

  private var isBatch: Bool {
    torrents.count > 1
  }

  private var singleTorrent: Torrent? {
    torrents.count == 1 ? torrents.first : nil
  }

  private var evaluations: [(torrent: Torrent, evaluation: HitAndRunEvaluation)] {
    torrents.map { ($0, appState.hitAndRunEvaluation(for: $0)) }
  }

  private var protectedEvaluations: [(torrent: Torrent, evaluation: HitAndRunEvaluation)] {
    evaluations.filter { $0.evaluation.requiresRemovalWarning }
  }

  private var requiresRemovalWarning: Bool {
    !protectedEvaluations.isEmpty
  }

  private var collisionProbeDidFail: Bool {
    guard let probe else { return false }
    return !probe.key.isConnected || probe.result.didFailClosed
  }

  private var collisionProbeTruncated: Bool {
    probe?.result.truncatedSiblings ?? false
  }

  private var protectedCollidingSiblings: [CrossSeedCollision] {
    collisionReport.collisions.filter {
      appState.hitAndRunEvaluation(for: $0.siblingTorrent).requiresRemovalWarning
    }
  }

  private var hasProtectedCollidingSiblings: Bool {
    !protectedCollidingSiblings.isEmpty
  }

  private var allTargetsSatisfied: Bool {
    !evaluations.isEmpty && evaluations.allSatisfy { $0.evaluation.status == .satisfied }
  }

  private var showGreenReclaimClearedBanner: Bool {
    RemovalConfirmationPolicy.shouldShowGreenReclaimClearedBanner(
      defaultDeleteLocalData: request.defaultDeleteLocalData,
      deleteLocalData: deleteLocalData,
      allTargetsSatisfied: allTargetsSatisfied,
      requiresRemovalWarning: requiresRemovalWarning,
      hasCollisions: collisionReport.hasCollisions,
      hasProtectedCollidingSiblings: hasProtectedCollidingSiblings,
      collisionProbeDidFail: collisionProbeDidFail,
      isProbingSafety: isProbingSafety,
      hasExternalHardlinks: hardlinkSummary.hasHardlinks
    )
  }

  private var showReclaimEstimateBanner: Bool {
    RemovalConfirmationPolicy.shouldShowReclaimEstimateBanner(
      defaultDeleteLocalData: request.defaultDeleteLocalData,
      deleteLocalData: deleteLocalData,
      isProbingSafety: isProbingSafety,
      collisionProbeDidFail: collisionProbeDidFail,
      hasCollisions: collisionReport.hasCollisions,
      hasProtectedCollidingSiblings: hasProtectedCollidingSiblings,
      estimatedBytes: reclaimEstimateBytes
    )
  }

  private var hasAnyWarningBanner: Bool {
    isProbingSafety
      || collisionProbeDidFail
      || collisionProbeTruncated
      || requiresRemovalWarning
      || showGreenReclaimClearedBanner
      || showReclaimEstimateBanner
      || (singleTorrent != nil && evaluations.first?.evaluation.status == .satisfied)
      || collisionReport.hasCollisions
      || hardlinkSummary.hasHardlinks
      || (hardlinkSummary.hasAnyInspected && !hardlinkSummary.hasHardlinks && deleteLocalData)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(
          systemName: (requiresRemovalWarning
            || collisionReport.hasCollisions
            || collisionProbeDidFail)
            ? "exclamationmark.shield.fill" : "trash.circle.fill"
        )
        .font(.system(size: 28))
        .foregroundStyle(headerIconTint)
        VStack(alignment: .leading, spacing: 2) {
          Text(
            isBatch
              ? L10n.format("Remove %lld Torrents?", torrents.count)
              : L10n.string("Remove Torrent?")
          )
          .font(.headline)
          if let single = singleTorrent {
            Text(single.name)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          } else {
            let previewNames = torrents.prefix(3).map(\.name).joined(separator: ", ")
            let suffix =
              torrents.count > 3 ? L10n.format(" and %lld more", torrents.count - 3) : ""
            Text("\(previewNames)\(suffix)")
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }
        }
      }

      if hasAnyWarningBanner {
        ViewThatFits(in: .vertical) {
          safetyBannersStack
          ScrollView {
            safetyBannersStack
          }
          .frame(maxHeight: 290)
        }
      }

      Toggle(isOn: $deleteLocalData) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Also delete downloaded local files")
            .font(.callout.weight(.medium))
          Text(deleteDataCaption)
            .font(.caption)
            .foregroundStyle(deleteLocalData ? Color.red : Color.secondary)
        }
      }
      .toggleStyle(.checkbox)
      .disabled(isProbingSafety || collisionProbeDidFail)

      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: onCancel)
          .keyboardShortcut(.cancelAction)
        if isProbingSafety
          || collisionProbeDidFail
          || requiresRemovalWarning
          || collisionReport.hasCollisions
          || deleteLocalData
        {
          removeActionButton
        } else {
          removeActionButton
            .keyboardShortcut(.defaultAction)
        }
      }
    }
    .padding(20)
    .frame(width: 470)
    .onChange(of: requiresRemovalWarning) { _, isProtected in
      if isProtected && deleteLocalData {
        deleteLocalData = false
      }
    }
    .onChange(of: collisionReport.hasCollisions) { _, hasCollisions in
      if hasCollisions && deleteLocalData {
        deleteLocalData = false
      }
    }
    .onChange(of: collisionProbeDidFail) { _, didFail in
      if didFail && deleteLocalData {
        deleteLocalData = false
      }
    }
  }

  private var safetyBannersStack: some View {
    VStack(alignment: .leading, spacing: 10) {
      if isProbingSafety {
        probingSafetyBanner
      }

      if requiresRemovalWarning {
        hitAndRunAlertBanner
      } else if showGreenReclaimClearedBanner {
        reclaimClearedBanner
      } else if showReclaimEstimateBanner, let reclaimEstimateBytes {
        reclaimEstimateBanner(bytes: reclaimEstimateBytes)
      } else if !isProbingSafety, !collisionProbeDidFail, !collisionReport.hasCollisions,
        let single = singleTorrent, let eval = evaluations.first?.evaluation,
        eval.status == .satisfied
      {
        greenStatusBanner(
          L10n.format(
            "H&R target satisfied · Seeded %@ · Ratio %@",
            Formatters.hoursDuration(single.secondsSeeding),
            Formatters.ratio(single.uploadRatio)
          )
        )
      }

      if collisionProbeDidFail {
        collisionProbeFailedBanner
      }

      if collisionReport.hasCollisions {
        crossSeedAlertBanner(for: collisionReport)
      }

      if collisionProbeTruncated {
        siblingCapTruncatedBanner
      }

      if hardlinkSummary.hasHardlinks {
        hardlinkInfoBanner
      } else if hardlinkSummary.hasAnyInspected && !hardlinkSummary.hasHardlinks && deleteLocalData
      {
        HStack(alignment: .top, spacing: 7) {
          Image(systemName: "info.circle")
            .foregroundStyle(.secondary)
          Text(
            (hardlinkSummary.truncated || hardlinkSummary.hasUnavailableTargets)
              ? L10n.string(
                "No external hardlinks detected in the inspected files, but inspection was "
                  + "incomplete (file limit reached or some target paths were unavailable locally)."
              )
              : L10n.string(
                "No external hardlinks detected on the local path — deleting local files removes "
                  + "the sole copy on disk."
              )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
      }
    }
  }

  private var reclaimClearedBanner: some View {
    greenStatusBanner(
      L10n.format(
        "H&R cleared · Estimated %@ to reclaim",
        reclaimEstimateBytes.map(Formatters.bytes) ?? "—"
      )
    )
  }

  private func reclaimEstimateBanner(bytes: Int64) -> some View {
    HStack(spacing: 7) {
      Image(systemName: "externaldrive.badge.minus")
        .foregroundStyle(.secondary)
      Text(L10n.format("Estimated %@ to reclaim", Formatters.bytes(bytes)))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
    )
  }

  private func greenStatusBanner(_ text: String) -> some View {
    HStack(spacing: 7) {
      Image(systemName: "checkmark.shield.fill")
        .foregroundStyle(.green)
      Text(text)
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.1)))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Color.green.opacity(0.28), lineWidth: 0.75)
    )
  }

  private var removeActionButton: some View {
    let title: String
    if !deleteLocalData && collisionReport.hasCollisions {
      title =
        isBatch
        ? L10n.format("Remove %lld Only (Keep Files)", torrents.count)
        : L10n.string("Remove Torrent Only (Keep Files)")
    } else if isBatch {
      title =
        deleteLocalData
        ? L10n.format("Remove %lld & Delete Data", torrents.count)
        : L10n.format("Remove %lld from List", torrents.count)
    } else {
      title =
        deleteLocalData
        ? L10n.string("Remove & Delete Data") : L10n.string("Remove from List")
    }
    let deleteFiles = deleteLocalData
    return Button(title, role: .destructive) {
      onConfirm(deleteFiles)
    }
    .buttonStyle(.borderedProminent)
    .tint(removeButtonTint)
    .disabled(
      RemovalConfirmationPolicy.isConfirmDisabled(
        torrentCount: torrents.count,
        deleteLocalData: deleteLocalData,
        isProbingSafety: isProbingSafety
      )
    )
  }

  private var removeButtonTint: Color {
    if (requiresRemovalWarning || collisionReport.hasCollisions || collisionProbeDidFail)
      && !deleteLocalData
    {
      return .orange
    }
    return .red
  }

  private var headerIconTint: Color {
    if deleteLocalData { return .red }
    if requiresRemovalWarning || collisionReport.hasCollisions || collisionProbeDidFail {
      return .orange
    }
    return .red
  }

  private var deleteDataCaption: String {
    if isProbingSafety && deleteLocalData {
      return L10n.string("Checking cross-seed collisions & hardlinks…")
    }
    if collisionProbeDidFail {
      return deleteLocalData
        ? L10n.string(
          "Warning: cross-seed file verification could not complete; deleting files may affect "
            + "uninspected siblings."
        )
        : L10n.string(
          "Recommended: keep local files until cross-seed file verification succeeds."
        )
    }
    if collisionReport.hasCollisions {
      return deleteLocalData
        ? L10n.string(
          "Warning: local payload files are shared with sibling torrents on this server."
        )
        : L10n.string(
          "Recommended: keep local files on disk so cross-seeded sibling torrents keep seeding."
        )
    }
    if requiresRemovalWarning {
      return deleteLocalData
        ? L10n.string(
          "Deleting local files permanently prevents resuming seeding to clear H&R rules."
        )
        : L10n.string(
          "Keep local files on disk if you plan to re-add and finish seeding later."
        )
    }
    return L10n.string("Permanently deletes downloaded files from the daemon's storage path.")
  }

  private func crossSeedAlertBanner(for report: CrossSeedCollisionReport) -> some View {
    let isCritical = deleteLocalData
    let tint: Color = isCritical ? .red : .orange
    let count = report.affectedSiblingCount

    let title: String = {
      if isCritical {
        return L10n.string("Cross-Seed Collision — Deleting Files Breaks Other Torrents")
      }
      let key =
        count == 1
        ? "%lld Sibling Torrent Shares This Payload"
        : "%lld Sibling Torrents Share This Payload"
      return L10n.format(key, count)
    }()

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "square.stack.3d.up.fill")
          .foregroundStyle(tint)
        Text(title)
          .font(.callout.weight(.semibold))
          .foregroundStyle(tint)
      }

      Text(
        isCritical
          ? L10n.string(
            "Deleting local data will erase payload files used by the sibling torrent(s) below. "
              + "Remove torrent only to keep seeding them."
          )
          : L10n.string(
            "Other torrents on this server reference the same payload path or info hash. "
              + "Keep local files to preserve cross-seeding."
          )
      )
      .font(.caption)
      .foregroundStyle(.primary)
      .fixedSize(horizontal: false, vertical: true)

      VStack(alignment: .leading, spacing: 4) {
        ForEach(report.collisions.prefix(4)) { collision in
          HStack(alignment: .top, spacing: 6) {
            Text("•")
              .font(.caption)
              .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
              HStack(spacing: 5) {
                Text(collision.siblingTorrent.name)
                  .font(.caption.weight(.medium))
                  .lineLimit(1)
                if appState.hitAndRunEvaluation(for: collision.siblingTorrent)
                  .requiresRemovalWarning
                {
                  Text("H&R Protected")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.red.opacity(0.14)))
                }
              }
              let reasonText =
                collision.reasons.map(\.localizedBadgeLabel).joined(separator: " · ")
              let hostSuffix =
                collision.siblingTorrent.primaryTrackerHost.map { " · \($0)" } ?? ""
              Text("\(collision.siblingTorrent.status.label)\(hostSuffix) · \(reasonText)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
        }
        if report.collisions.count > 4 {
          Text(L10n.format("%lld more sibling torrent(s) affected", report.collisions.count - 4))
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      if isCritical {
        Button {
          deleteLocalData = false
        } label: {
          Label("Keep Files (Recommended)", systemImage: "checkmark.shield")
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
        .controlSize(.small)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9).fill(tint.opacity(0.12)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(tint.opacity(0.4), lineWidth: 0.9)
    )
  }

  private var hardlinkInfoBanner: some View {
    let fileKey =
      hardlinkSummary.totalHardlinkedFiles == 1
      ? "%lld Hardlinked File Detected (×%lld Links)"
      : "%lld Hardlinked Files Detected (Up to ×%lld Links)"
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Image(systemName: "link.circle.fill")
          .foregroundStyle(.teal)
        Text(
          L10n.format(
            fileKey,
            hardlinkSummary.totalHardlinkedFiles,
            hardlinkSummary.maxLinkCount
          )
        )
        .font(.callout.weight(.semibold))
        .foregroundStyle(.teal)
      }

      Text(
        L10n.string(
          "Files are hardlinked elsewhere on this volume (such as a media library). Deleting "
            + "local data unlinks only this torrent's path and leaves other hardlinks intact; disk "
            + "space is reclaimed only after all links are removed."
        )
      )
      .font(.caption)
      .foregroundStyle(.primary)
      .fixedSize(horizontal: false, vertical: true)

      if !hardlinkSummary.sampleHardlinkedFiles.isEmpty {
        Text(hardlinkSummary.sampleHardlinkedFiles.joined(separator: ", "))
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      if hardlinkSummary.truncated || hardlinkSummary.hasUnavailableTargets {
        Text(
          L10n.string(
            "Inspection was partial (file limit reached or some target paths were unavailable "
              + "locally); other files in this selection may not have external hardlinks."
          )
        )
        .font(.caption2)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9).fill(Color.teal.opacity(0.1)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(Color.teal.opacity(0.32), lineWidth: 0.85)
    )
  }

  private var probingSafetyBanner: some View {
    HStack(spacing: 8) {
      ProgressView()
        .controlSize(.small)
      Text("Checking cross-seed collisions & hardlinks…")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
  }

  private var collisionProbeFailedBanner: some View {
    let tint: Color = deleteLocalData ? .red : .orange
    let failureDetail: String? = {
      if case .failed(let detail) = probe?.result.status, !detail.isEmpty {
        return detail
      }
      return nil
    }()

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(tint)
        Text("Cross-Seed Verification Incomplete — Local Deletion Disabled")
          .font(.callout.weight(.semibold))
          .foregroundStyle(tint)
      }

      Text(
        L10n.string(
          "Could not fetch sibling file lists to verify cross-seed safety. Keep local files "
            + "unless you are certain no other torrent shares this payload."
        )
      )
      .font(.caption)
      .foregroundStyle(.primary)
      .fixedSize(horizontal: false, vertical: true)

      if let failureDetail {
        Text(failureDetail)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }

      if deleteLocalData {
        Button {
          deleteLocalData = false
        } label: {
          Label("Keep Files (Recommended)", systemImage: "checkmark.shield")
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
        .controlSize(.small)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9).fill(tint.opacity(0.12)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(tint.opacity(0.4), lineWidth: 0.9)
    )
  }

  private var siblingCapTruncatedBanner: some View {
    HStack(alignment: .top, spacing: 7) {
      Image(systemName: "info.circle.fill")
        .foregroundStyle(.orange)
      Text(
        L10n.string(
          "Sibling file inspection reached the cap; only the highest-priority siblings were "
            + "checked."
        )
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
  }

  private var hitAndRunAlertBanner: some View {
    let isCritical = deleteLocalData
    let tint: Color = isCritical ? .red : .orange
    let count = protectedEvaluations.count

    let title: String = {
      if isCritical {
        return L10n.string("Critical H&R Risk — Local Files Will Be Deleted")
      }
      if isBatch {
        let key =
          count == 1
          ? "%lld Selected Torrent Under H&R Protection"
          : "%lld Selected Torrents Under H&R Protection"
        return L10n.format(key, count)
      }
      if protectedEvaluations.first?.evaluation.status == .pendingCompletion {
        return L10n.string("Incomplete Torrent Under H&R Policy")
      }
      return L10n.string("Hit & Run (H&R) Target Not Met")
    }()

    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(tint)
        Text(title)
          .font(.callout.weight(.semibold))
          .foregroundStyle(tint)
      }

      if let first = protectedEvaluations.first, !isBatch {
        Text(first.evaluation.detailedRemainingDescription)
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)

        Text(
          L10n.format(
            "Seeded %@ · Ratio %@ · %@",
            Formatters.hoursDuration(first.torrent.secondsSeeding),
            first.evaluation.formattedCurrentRatio,
            first.evaluation.ruleSourceLabel
          )
        )
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
      } else {
        let key =
          count == 1
          ? "%lld of %lld selected torrent has not yet met configured H&R seeding requirements. "
            + "Removing them may trigger tracker Hit & Run warnings."
          : "%lld of %lld selected torrents have not yet met configured H&R seeding requirements. "
            + "Removing them may trigger tracker Hit & Run warnings."
        Text(L10n.format(key, count, torrents.count))
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9).fill(tint.opacity(0.12)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(tint.opacity(0.4), lineWidth: 0.9)
    )
  }
}
