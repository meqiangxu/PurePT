import SwiftUI

struct RemoveTorrentConfirmationSheet: View {
  @Environment(AppState.self) private var appState

  let request: PendingRemovalRequest
  let initialRequiresRemovalWarning: Bool
  let onCancel: () -> Void
  let onConfirm: (Bool) -> Void

  @State private var deleteLocalData: Bool

  init(
    request: PendingRemovalRequest,
    initialRequiresRemovalWarning: Bool = false,
    onCancel: @escaping () -> Void,
    onConfirm: @escaping (Bool) -> Void
  ) {
    self.request = request
    self.initialRequiresRemovalWarning = initialRequiresRemovalWarning
    self.onCancel = onCancel
    self.onConfirm = onConfirm
    _deleteLocalData = State(
      initialValue: request.defaultDeleteLocalData && !initialRequiresRemovalWarning
    )
  }

  private var torrents: [Torrent] {
    appState.liveTorrents(for: request)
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

  private var totalReclaimableBytes: Int64 {
    torrents.reduce(Int64(0)) { total, torrent in
      SeedingAnalyticsBuilder.saturatingAdd(total, max(0, torrent.completedBytes))
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(
          systemName: requiresRemovalWarning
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

      if requiresRemovalWarning {
        hitAndRunAlertBanner
      } else if request.defaultDeleteLocalData {
        if !evaluations.isEmpty && evaluations.allSatisfy({ $0.evaluation.status == .satisfied }) {
          reclaimClearedBanner
        } else {
          reclaimEstimateBanner
        }
      } else if let single = singleTorrent,
        let eval = evaluations.first?.evaluation,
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

      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: onCancel)
          .keyboardShortcut(.cancelAction)
        if requiresRemovalWarning || deleteLocalData {
          removeActionButton
        } else {
          removeActionButton
            .keyboardShortcut(.defaultAction)
        }
      }
    }
    .padding(20)
    .frame(width: 450)
    .onAppear {
      if requiresRemovalWarning && deleteLocalData {
        deleteLocalData = false
      }
    }
    .onChange(of: requiresRemovalWarning) { _, isProtected in
      if isProtected && deleteLocalData {
        deleteLocalData = false
      }
    }
  }

  private var reclaimClearedBanner: some View {
    greenStatusBanner(
      L10n.format(
        "H&R cleared · Estimated %@ to reclaim",
        Formatters.bytes(totalReclaimableBytes)
      )
    )
  }

  private var reclaimEstimateBanner: some View {
    HStack(spacing: 7) {
      Image(systemName: "externaldrive.badge.minus")
        .foregroundStyle(.secondary)
      Text(L10n.format("Estimated %@ to reclaim", Formatters.bytes(totalReclaimableBytes)))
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
    if isBatch {
      title =
        deleteLocalData
        ? L10n.format("Remove %lld & Delete Data", torrents.count)
        : L10n.format("Remove %lld from List", torrents.count)
    } else {
      title =
        deleteLocalData
        ? L10n.string("Remove & Delete Data") : L10n.string("Remove from List")
    }
    return Button(title, role: .destructive) {
      onConfirm(deleteLocalData)
    }
    .buttonStyle(.borderedProminent)
    .tint(removeButtonTint)
    .disabled(torrents.isEmpty)
  }

  private var removeButtonTint: Color {
    if requiresRemovalWarning && !deleteLocalData {
      return .orange
    }
    return .red
  }

  private var headerIconTint: Color {
    if deleteLocalData { return .red }
    if requiresRemovalWarning { return .orange }
    return .red
  }

  private var deleteDataCaption: String {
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
