import PurePTCore
import SwiftUI

/// Single-pass O(N * K) case-insensitive label frequency index for a torrent batch.
struct BatchLabelIndex: Equatable, Sendable {
  struct Builder: Sendable {
    private var targetCount: Int = 0
    private var hasAnyLabels: Bool = false
    private var countsByLowercasedLabel: [String: Int] = [:]
    private var canonicalLabels: [String] = []
    private var seenCanonicalKeys = Set<String>()
    private var seenInCurrentTorrent = Set<String>()

    mutating func record(labels: [String]) {
      targetCount += 1
      guard !labels.isEmpty else { return }
      hasAnyLabels = true
      seenInCurrentTorrent.removeAll(keepingCapacity: true)
      for raw in labels {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let key = trimmed.lowercased()
        if seenInCurrentTorrent.insert(key).inserted {
          countsByLowercasedLabel[key, default: 0] += 1
        }
        if !trimmed.contains(","), seenCanonicalKeys.insert(key).inserted {
          canonicalLabels.append(trimmed)
        }
      }
    }

    func build() -> BatchLabelIndex {
      let sortedLabels = canonicalLabels.sorted {
        $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
      }
      return BatchLabelIndex(
        targetCount: targetCount,
        hasAnyLabels: hasAnyLabels,
        sortedLabels: sortedLabels,
        countsByLowercasedLabel: countsByLowercasedLabel
      )
    }
  }

  static let empty = BatchLabelIndex(
    targetCount: 0,
    hasAnyLabels: false,
    sortedLabels: [],
    countsByLowercasedLabel: [:]
  )

  let targetCount: Int
  let hasAnyLabels: Bool
  let sortedLabels: [String]
  private let countsByLowercasedLabel: [String: Int]

  init(targets: [Torrent]) {
    guard !targets.isEmpty else {
      self = .empty
      return
    }
    var builder = Builder()
    for torrent in targets {
      builder.record(labels: torrent.labels)
    }
    self = builder.build()
  }

  private init(
    targetCount: Int,
    hasAnyLabels: Bool,
    sortedLabels: [String],
    countsByLowercasedLabel: [String: Int]
  ) {
    self.targetCount = targetCount
    self.hasAnyLabels = hasAnyLabels
    self.sortedLabels = sortedLabels
    self.countsByLowercasedLabel = countsByLowercasedLabel
  }

  func membership(for label: String) -> BatchLabelMembership {
    guard targetCount > 0 else { return .none }
    let key = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !key.isEmpty, let count = countsByLowercasedLabel[key], count > 0 else {
      return .none
    }
    return count >= targetCount ? .all : .partial
  }

  /// Returns deduplicated, sorted candidate labels merging `knownLabels` (first-seen casing
  /// preferred) with labels already present on the indexed targets.
  func candidateLabels(including knownLabels: [String]) -> [String] {
    guard !knownLabels.isEmpty else { return sortedLabels }
    var seenKeys = Set<String>()
    seenKeys.reserveCapacity(knownLabels.count + sortedLabels.count)
    var merged: [String] = []
    merged.reserveCapacity(knownLabels.count + sortedLabels.count)
    for raw in knownLabels {
      guard let normalized = TorrentLabelUtility.normalizeSingleLabel(raw) else { continue }
      if seenKeys.insert(normalized.lowercased()).inserted {
        merged.append(normalized)
      }
    }
    for label in sortedLabels where seenKeys.insert(label.lowercased()).inserted {
      merged.append(label)
    }
    return merged.sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }
  }
}

/// Reusable label assignment menu shared by torrent context menus and explicit target lists.
struct TorrentLabelsMenuView: View {
  @Environment(AppState.self) private var appState

  let targets: [Torrent]
  let titleKey: LocalizedStringKey
  var includeHelpTooltip: Bool = false

  var body: some View {
    let labelIndex = BatchLabelIndex(targets: targets)
    TorrentLabelsMenuContent(
      labelIndex: labelIndex,
      knownLabels: appState.knownLabels,
      supportsLabels: appState.supportsLabels,
      titleKey: titleKey,
      includeHelpTooltip: includeHelpTooltip,
      onToggle: { label in
        Task { await appState.toggleLabel(label, for: targets) }
      },
      onOpenEditor: {
        appState.openLabelEditor(for: targets)
      },
      onClearAll: {
        Task { await appState.clearLabels(for: targets) }
      }
    )
  }
}

/// Toolbar label menu bound only to `selectedLabelsRevision`, `knownLabels`, and `supportsLabels`
/// so speed-only poll ticks do not invalidate the menu while it is closed.
struct SelectionLabelsToolbarMenuView: View {
  @Environment(AppState.self) private var appState

  let revision: UInt64
  let titleKey: LocalizedStringKey
  var includeHelpTooltip: Bool = false

  var body: some View {
    let _ = revision
    let labelIndex = appState.selectedTorrentsLabelIndex
    TorrentLabelsMenuContent(
      labelIndex: labelIndex,
      knownLabels: appState.knownLabels,
      supportsLabels: appState.supportsLabels,
      titleKey: titleKey,
      includeHelpTooltip: includeHelpTooltip,
      onToggle: { label in
        let liveTargets = appState.selectedTorrents
        Task { await appState.toggleLabel(label, for: liveTargets) }
      },
      onOpenEditor: {
        appState.openLabelEditor(for: appState.selectedTorrents)
      },
      onClearAll: {
        let liveTargets = appState.selectedTorrents
        Task { await appState.clearLabels(for: liveTargets) }
      }
    )
  }
}

private struct TorrentLabelsMenuContent: View {
  let labelIndex: BatchLabelIndex
  let knownLabels: [String]
  let supportsLabels: Bool
  let titleKey: LocalizedStringKey
  let includeHelpTooltip: Bool
  let onToggle: (String) -> Void
  let onOpenEditor: () -> Void
  let onClearAll: () -> Void

  var body: some View {
    let availableLabels = labelIndex.candidateLabels(including: knownLabels)
    let menu = Menu {
      ForEach(availableLabels, id: \.self) { label in
        let membership = labelIndex.membership(for: label)
        Button {
          onToggle(label)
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

      Button(action: onOpenEditor) {
        Label("Assign / Edit Labels...", systemImage: "tag.fill")
      }

      if labelIndex.hasAnyLabels {
        Button(role: .destructive, action: onClearAll) {
          Label("Clear All Labels", systemImage: "xmark.circle")
        }
      }
    } label: {
      Label(titleKey, systemImage: "tag")
    }
    .disabled(!supportsLabels)

    if includeHelpTooltip {
      menu.help(
        supportsLabels
          ? L10n.string("Assign Labels")
          : L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)")
      )
    } else {
      menu
    }
  }
}
