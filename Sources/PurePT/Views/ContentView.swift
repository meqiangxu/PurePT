import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
  @Environment(AppState.self) private var appState
  @State private var isDropTargeted = false
  @State private var deleteLocalDataOnConfirm = false

  var body: some View {
    @Bindable var state = appState

    NavigationSplitView {
      SidebarView()
    } detail: {
      ZStack(alignment: .bottom) {
        TorrentListView()

        if let notice = appState.actionNotice {
          noticeToast(notice)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
      }
    }
    .inspector(isPresented: $state.isInspectorPresented) {
      TorrentInspectorView()
        .inspectorColumnWidth(min: 280, ideal: 330, max: 460)
    }
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        Button {
          appState.openAddTorrentSheet()
        } label: {
          Label("Add Torrent", systemImage: "plus")
        }
        .help("Add Torrent or Magnet Link (⌘O)")

        if let selected = appState.selectedTorrent {
          Button {
            Task { await appState.toggleStartPause(for: selected) }
          } label: {
            Label(
              selected.status.isPaused ? "Resume" : "Pause",
              systemImage: selected.status.isPaused ? "play.fill" : "pause.fill"
            )
          }
          .help(selected.status.isPaused ? "Resume Selected (Space)" : "Pause Selected (Space)")

          Button {
            Task { await appState.reannounceTorrent(selected) }
          } label: {
            Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
          }
          .help("Reannounce Selected Torrent to Tracker")

          Button(role: .destructive) {
            appState.requestRemoveTorrent(selected)
          } label: {
            Label("Remove", systemImage: "trash")
          }
          .help("Remove Selected Torrent")
        }

        Button {
          appState.refreshNow()
        } label: {
          Label("Refresh", systemImage: "arrow.clockwise")
        }
        .help("Refresh Now (⌘R)")

        Button {
          appState.isInspectorPresented.toggle()
        } label: {
          Label("Inspector", systemImage: "sidebar.right")
        }
        .help("Toggle Inspector (⌘I)")
      }
    }
    .overlay {
      if isDropTargeted {
        dropTargetOverlay
      }
    }
    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
      handleFileDrop(providers: providers)
    }
    .sheet(isPresented: $state.isAddTorrentSheetPresented) {
      AddTorrentSheet()
        .environment(appState)
    }
    .sheet(item: $state.torrentPendingRemoval) { torrent in
      RemoveTorrentConfirmationSheet(
        torrent: torrent,
        evaluation: appState.hitAndRunEvaluation(for: torrent),
        deleteLocalData: $deleteLocalDataOnConfirm,
        onCancel: {
          deleteLocalDataOnConfirm = false
          appState.torrentPendingRemoval = nil
        },
        onConfirm: { deleteFiles in
          deleteLocalDataOnConfirm = false
          appState.torrentPendingRemoval = nil
          Task { await appState.removeTorrent(torrent, deleteLocalData: deleteFiles) }
        }
      )
    }
    .sheet(item: $state.pendingPauseConfirmation) { pending in
      PauseHitAndRunConfirmationSheet(
        pending: pending,
        evaluationProvider: { torrent in
          appState.hitAndRunEvaluation(for: torrent)
        },
        onCancel: {
          appState.pendingPauseConfirmation = nil
        },
        onPauseAnyway: {
          appState.pendingPauseConfirmation = nil
          switch pending {
          case .single(let torrent):
            Task {
              await appState.toggleStartPause(for: torrent, bypassHitAndRunConfirmation: true)
            }
          case .all:
            Task { await appState.pauseAllTorrents(bypassHitAndRunConfirmation: true) }
          }
        },
        onPauseNonProtectedOnly: {
          appState.pendingPauseConfirmation = nil
          Task { await appState.pauseNonProtectedTorrents() }
        }
      )
    }
    .onKeyPress(.space) {
      if NSApp.keyWindow?.firstResponder is NSTextView {
        return .ignored
      }
      guard appState.selectedTorrent != nil,
        !appState.isAddTorrentSheetPresented,
        appState.torrentPendingRemoval == nil,
        appState.pendingPauseConfirmation == nil
      else {
        return .ignored
      }
      Task { await appState.toggleStartPauseSelected() }
      return .handled
    }
    .frame(minWidth: 820, minHeight: 520)
  }

  private var dropTargetOverlay: some View {
    ZStack {
      Color.accentColor.opacity(0.12)
        .ignoresSafeArea()
      VStack(spacing: 10) {
        Image(systemName: "arrow.down.doc.fill")
          .font(.system(size: 38))
          .foregroundStyle(Color.accentColor)
        Text("Drop .torrent File to Add")
          .font(.title3.weight(.semibold))
        Text("Opens Add Torrent with parsed metadata & download path presets")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(28)
      .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
      )
    }
  }

  private func noticeToast(_ notice: ActionNotice) -> some View {
    let icon: String
    let tint: Color
    switch notice.style {
    case .info:
      icon = "info.circle.fill"
      tint = .blue
    case .success:
      icon = "checkmark.circle.fill"
      tint = .green
    case .warning:
      icon = "exclamationmark.triangle.fill"
      tint = .orange
    case .error:
      icon = "xmark.octagon.fill"
      tint = .red
    }

    return HStack(spacing: 8) {
      Image(systemName: icon)
        .foregroundStyle(tint)
      Text(notice.message)
        .font(.system(size: 12, weight: .medium))
        .lineLimit(2)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(tint.opacity(0.3), lineWidth: 0.75))
    .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
  }

  private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
    let matching = providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
    guard !matching.isEmpty else { return false }

    for provider in matching {
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        let url: URL?
        if let data = item as? Data {
          url = URL(dataRepresentation: data, relativeTo: nil)
        } else if let directURL = item as? URL {
          url = directURL
        } else if let str = item as? String {
          url = URL(string: str)
        } else {
          url = nil
        }

        guard let url, url.pathExtension.lowercased() == "torrent" else { return }
        Task { @MainActor in
          _ = appState.handleDroppedFileURLs([url])
        }
      }
    }
    return true
  }
}

private struct RemoveTorrentConfirmationSheet: View {
  let torrent: Torrent
  let evaluation: HitAndRunEvaluation
  @Binding var deleteLocalData: Bool
  let onCancel: () -> Void
  let onConfirm: (Bool) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(
          systemName: evaluation.requiresRemovalWarning
            ? "exclamationmark.shield.fill" : "trash.circle.fill"
        )
        .font(.system(size: 28))
        .foregroundStyle(headerIconTint)
        VStack(alignment: .leading, spacing: 2) {
          Text("Remove Torrent?")
            .font(.headline)
          Text(torrent.name)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }

      if evaluation.requiresRemovalWarning {
        hitAndRunAlertBanner
      } else if evaluation.status == .satisfied {
        HStack(spacing: 7) {
          Image(systemName: "checkmark.shield.fill")
            .foregroundStyle(.green)
          Text(
            "H&R target satisfied · Seeded \(Formatters.hoursDuration(torrent.secondsSeeding)) · "
              + "Ratio \(Formatters.ratio(torrent.uploadRatio))"
          )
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
        if evaluation.requiresRemovalWarning {
          removeActionButton
        } else {
          removeActionButton
            .keyboardShortcut(.defaultAction)
        }
      }
    }
    .padding(20)
    .frame(width: 450)
  }

  private var removeActionButton: some View {
    Button(deleteLocalData ? "Remove & Delete Data" : "Remove from List", role: .destructive) {
      onConfirm(deleteLocalData)
    }
    .buttonStyle(.borderedProminent)
    .tint(removeButtonTint)
  }

  private var removeButtonTint: Color {
    if evaluation.requiresRemovalWarning && !deleteLocalData {
      return .orange
    }
    return .red
  }

  private var headerIconTint: Color {
    if deleteLocalData { return .red }
    if evaluation.requiresRemovalWarning { return .orange }
    return .red
  }

  private var deleteDataCaption: String {
    if evaluation.requiresRemovalWarning {
      return deleteLocalData
        ? "Deleting local files permanently prevents resuming seeding to clear this H&R rule."
        : "Keep local files on disk if you plan to re-add and finish seeding later."
    }
    return "Permanently deletes downloaded files from the daemon's storage path."
  }

  private var hitAndRunAlertBanner: some View {
    let isCritical = deleteLocalData
    let tint: Color = isCritical ? .red : .orange
    let title: String = {
      if isCritical {
        return "Critical H&R Risk — Local Files Will Be Deleted"
      }
      if evaluation.status == .pendingCompletion {
        return "Incomplete Torrent Under H&R Policy"
      }
      return "Hit & Run (H&R) Target Not Met"
    }()

    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(tint)
        Text(title)
          .font(.callout.weight(.semibold))
          .foregroundStyle(tint)
      }

      Text(evaluation.detailedRemainingDescription)
        .font(.caption)
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)

      Text(
        "Seeded \(Formatters.hoursDuration(torrent.secondsSeeding)) · "
          + "Ratio \(Formatters.ratio(torrent.uploadRatio)) · \(evaluation.ruleSourceLabel)"
      )
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.secondary)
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

private struct PauseHitAndRunConfirmationSheet: View {
  let pending: PendingPauseConfirmation
  let evaluationProvider: (Torrent) -> HitAndRunEvaluation
  let onCancel: () -> Void
  let onPauseAnyway: () -> Void
  let onPauseNonProtectedOnly: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(systemName: "pause.circle.fill")
          .font(.system(size: 28))
          .foregroundStyle(.orange)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.headline)
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }

      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text("H&R Guardrail Active")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.orange)
        }
        Text(detailMessage)
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 9).fill(Color.orange.opacity(0.12)))
      .overlay(
        RoundedRectangle(cornerRadius: 9)
          .strokeBorder(Color.orange.opacity(0.38), lineWidth: 0.9)
      )

      HStack(spacing: 8) {
        Spacer()
        Button("Cancel", role: .cancel, action: onCancel)
          .keyboardShortcut(.cancelAction)

        if case .all = pending {
          Button("Pause Non-H&R Only", action: onPauseNonProtectedOnly)
            .buttonStyle(.bordered)
        }

        Button(confirmButtonTitle, action: onPauseAnyway)
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 440)
  }

  private var title: String {
    switch pending {
    case .single: return "Pause H&R-Protected Torrent?"
    case .all: return "Pause All Torrents?"
    }
  }

  private var subtitle: String {
    switch pending {
    case .single(let torrent):
      return torrent.name
    case .all(let count):
      let noun = count == 1 ? "torrent" : "torrents"
      return "\(count) active H&R-protected \(noun) will stop accumulating seeding time."
    }
  }

  private var detailMessage: String {
    switch pending {
    case .single(let torrent):
      let eval = evaluationProvider(torrent)
      return "Pausing stops seeding time accrual. \(eval.detailedRemainingDescription)"
    case .all(let count):
      let noun = count == 1 ? "torrent has" : "torrents have"
      return "\(count) running \(noun) not yet met configured H&R requirements. You can pause "
        + "only non-H&R torrents to keep required seeds active."
    }
  }

  private var confirmButtonTitle: String {
    switch pending {
    case .single: return "Pause Anyway"
    case .all: return "Pause All Anyway"
    }
  }
}
