import PurePTCore
import SwiftUI

/// Reusable label assignment menu shared by the main toolbar and torrent context menus.
struct TorrentLabelsMenuView: View {
  @Environment(AppState.self) private var appState

  let targets: [Torrent]
  let titleKey: LocalizedStringKey
  var includeHelpTooltip: Bool = false

  var body: some View {
    let availableLabels = TorrentLabelUtility.normalizeList(
      appState.knownLabels + targets.flatMap(\.labels)
    )
    .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    let hasAnyLabels = targets.contains { !$0.labels.isEmpty }

    let menu = Menu {
      ForEach(availableLabels, id: \.self) { label in
        let membership = appState.labelMembership(label, in: targets)
        Button {
          Task { await appState.toggleLabel(label, for: targets) }
        } label: {
          switch membership {
          case .all:
            Label(label, systemImage: "checkmark")
          case .partial:
            Label(label, systemImage: "minus")
          case .none:
            Text(label)
          }
        }
      }

      if !availableLabels.isEmpty {
        Divider()
      }

      Button {
        appState.openLabelEditor(for: targets)
      } label: {
        Label("Assign / Edit Labels...", systemImage: "tag.fill")
      }

      if hasAnyLabels {
        Button(role: .destructive) {
          Task { await appState.clearLabels(for: targets) }
        } label: {
          Label("Clear All Labels", systemImage: "xmark.circle")
        }
      }
    } label: {
      Label(titleKey, systemImage: "tag")
    }
    .disabled(!appState.supportsLabels)

    if includeHelpTooltip {
      menu.help(
        appState.supportsLabels
          ? L10n.string("Assign Labels")
          : L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)")
      )
    } else {
      menu
    }
  }
}
