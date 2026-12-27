import PurePTCore
import SwiftUI

enum LabelPalette {
  static func style(for label: String) -> AdaptivePillPalette {
    let palette = ThemePalette.labelPalette
    let index = TorrentLabelUtility.stableColorIndex(for: label, paletteCount: palette.count)
    return palette[index]
  }

  static func tint(for label: String, colorScheme: ColorScheme = .light) -> Color {
    style(for: label).foregroundColor(for: colorScheme)
  }
}

struct TorrentLabelChip: View {
  @Environment(\.colorScheme) private var colorScheme

  let label: String
  var suffix: String?
  var compact: Bool = true
  var isActiveFilter: Bool = false
  var onTap: (() -> Void)? = nil
  var onRemove: (() -> Void)?

  var body: some View {
    let style = LabelPalette.style(for: label)
    let borderColor =
      isActiveFilter ? Color.accentColor : style.borderColor(for: colorScheme)
    let borderWidth: CGFloat = isActiveFilter ? 1.25 : 0.6

    let chipContent = HStack(spacing: 3.5) {
      Image(systemName: "tag.fill")
        .font(.system(size: compact ? 8 : 9, weight: .semibold))
      Text(suffix.map { "\(label) \($0)" } ?? label)
        .font(.system(size: compact ? 10 : 11, weight: isActiveFilter ? .semibold : .medium))
        .lineLimit(1)

      if let onRemove {
        Button(action: onRemove) {
          Image(systemName: "xmark")
            .font(.system(size: 8, weight: .bold))
        }
        .buttonStyle(.plain)
        .help(L10n.format("Remove label %@", label))
        .accessibilityLabel(L10n.format("Remove label %@", label))
      }
    }
    .foregroundStyle(style.foregroundColor(for: colorScheme))
    .padding(.horizontal, compact ? 6 : 7.5)
    .padding(.vertical, compact ? 2 : 3)
    .background(Capsule().fill(style.fillColor(for: colorScheme)))
    .overlay(Capsule().strokeBorder(borderColor, lineWidth: borderWidth))

    if let onTap, onRemove == nil {
      let tooltip =
        isActiveFilter
        ? L10n.format("Clear label filter %@", label)
        : L10n.format("Filter by label %@", label)
      Button(action: onTap) {
        chipContent
      }
      .buttonStyle(.plain)
      .help(tooltip)
      .accessibilityHint(tooltip)
    } else {
      chipContent
    }
  }
}

struct LabelAssignmentSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dismiss) private var dismiss

  @State private var newLabelInput: String = ""
  @State private var isUpdating: Bool = false

  private var targets: [Torrent] {
    appState.labelEditorTargetTorrents
  }

  private func quickSuggestions(excluding candidateLabels: [String]) -> [String] {
    let existingKeys = Set(candidateLabels.map { $0.lowercased() })
    return TorrentLabelUtility.suggestedLabels.filter { !existingKeys.contains($0.lowercased()) }
  }

  var body: some View {
    let currentTargets = targets
    let labelIndex = BatchLabelIndex(targets: currentTargets)
    let candidateLabels = labelIndex.candidateLabels(including: appState.knownLabels)
    let suggestions = quickSuggestions(excluding: candidateLabels)

    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: "tag.circle.fill")
          .font(.system(size: 26))
          .foregroundStyle(Color.accentColor)

        VStack(alignment: .leading, spacing: 2) {
          Text(
            currentTargets.count == 1
              ? L10n.string("Manage Labels")
              : L10n.format("Assign Labels (%lld Torrents)", currentTargets.count)
          )
          .font(.headline)

          if currentTargets.count == 1, let first = currentTargets.first {
            Text(first.name)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          } else {
            Text("Toggle labels below or enter new comma-separated labels.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        Spacer()
      }

      if !appState.supportsLabels {
        HStack(alignment: .top, spacing: 7) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text(
            L10n.format(
              "Connected daemon reports RPC v%lld. Torrent labels require Transmission 3.0+ "
                + "(RPC v16+).",
              appState.sessionConfig?.rpcVersion ?? 0
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
      }

      // Add new labels
      VStack(alignment: .leading, spacing: 6) {
        Text("Add New Label(s)")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)

        HStack(spacing: 8) {
          TextField("e.g. Movies, Cross-Seed, 4K", text: $newLabelInput)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12.5))
            .disabled(!appState.supportsLabels || isUpdating || currentTargets.isEmpty)
            .onSubmit {
              Task { await submitNewLabels() }
            }

          Button("Add") {
            Task { await submitNewLabels() }
          }
          .buttonStyle(.borderedProminent)
          .disabled(
            !appState.supportsLabels
              || isUpdating
              || currentTargets.isEmpty
              || TorrentLabelUtility.parseInput(newLabelInput).isEmpty
          )
        }
      }

      // Existing labels with tri-state toggle
      if !candidateLabels.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text("Labels")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

          ScrollView {
            VStack(spacing: 5) {
              ForEach(candidateLabels, id: \.self) { label in
                labelToggleRow(
                  label,
                  membership: labelIndex.membership(for: label),
                  targets: currentTargets
                )
              }
            }
          }
          .frame(maxHeight: 190)
        }
      }

      // Quick suggestions for common PT categories
      if !suggestions.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text("Quick Suggestions")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(suggestions, id: \.self) { suggestion in
                Button {
                  Task { await addSingleLabel(suggestion) }
                } label: {
                  HStack(spacing: 3) {
                    Image(systemName: "plus")
                      .font(.system(size: 9, weight: .bold))
                    Text(suggestion)
                      .font(.caption)
                  }
                  .padding(.horizontal, 8)
                  .padding(.vertical, 4)
                  .background(Capsule().fill(Color.primary.opacity(0.06)))
                  .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!appState.supportsLabels || isUpdating || currentTargets.isEmpty)
              }
            }
          }
        }
      }

      Divider()

      HStack {
        if labelIndex.hasAnyLabels {
          Button("Clear All Labels", role: .destructive) {
            Task {
              isUpdating = true
              defer { isUpdating = false }
              await appState.clearLabels(for: targets)
            }
          }
          .buttonStyle(.bordered)
          .disabled(!appState.supportsLabels || isUpdating)
        }

        Spacer()

        if isUpdating {
          ProgressView()
            .controlSize(.small)
            .padding(.trailing, 4)
        }

        Button("Done") {
          closeSheet()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.cancelAction)
      }
    }
    .padding(20)
    .frame(width: 430)
  }

  private func labelToggleRow(
    _ label: String,
    membership: BatchLabelMembership,
    targets currentTargets: [Torrent]
  ) -> some View {
    let tint = LabelPalette.tint(for: label, colorScheme: colorScheme)
    let iconName: String
    switch membership {
    case .all:
      iconName = "checkmark.square.fill"
    case .partial:
      iconName = "minus.square.fill"
    case .none:
      iconName = "square"
    }

    return Button {
      Task {
        isUpdating = true
        defer { isUpdating = false }
        await appState.toggleLabel(label, for: targets)
      }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: iconName)
          .font(.system(size: 13.5))
          .foregroundStyle(membership == .none ? Color.secondary : Color.accentColor)

        Image(systemName: "tag.fill")
          .font(.system(size: 10.5))
          .foregroundStyle(tint)

        Text(label)
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(.primary)

        Spacer()

        if membership == .partial {
          Text("Mixed")
            .font(.caption2)
            .foregroundStyle(.secondary)
        } else if membership == .all {
          Text("Applied")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(Color(nsColor: .controlBackgroundColor))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!appState.supportsLabels || isUpdating || currentTargets.isEmpty)
    .accessibilityLabel(label)
    .accessibilityValue(
      membership == .all
        ? L10n.string("Applied")
        : (membership == .partial ? L10n.string("Mixed") : L10n.string("Unselected"))
    )
  }

  private func submitNewLabels() async {
    let parsed = TorrentLabelUtility.parseInput(newLabelInput)
    guard !parsed.isEmpty, !targets.isEmpty else { return }
    isUpdating = true
    defer { isUpdating = false }
    await appState.addLabels(parsed, to: targets)
    newLabelInput = ""
  }

  private func addSingleLabel(_ label: String) async {
    guard !targets.isEmpty else { return }
    isUpdating = true
    defer { isUpdating = false }
    await appState.addLabels([label], to: targets)
  }

  private func closeSheet() {
    appState.isLabelEditorPresented = false
    dismiss()
  }
}
