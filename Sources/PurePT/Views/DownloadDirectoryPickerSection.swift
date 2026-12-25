import PurePTCore
import SwiftUI

enum DownloadDirectoryPresentation {
  static func sourceLabel(for source: DownloadDirectorySource) -> String {
    switch source {
    case .daemonDefault:
      return L10n.string("Daemon Default")
    case .savedPreset:
      return L10n.string("Saved preset")
    case .discovered:
      return L10n.string("Discovered on Server")
    }
  }

  static func torrentCountLabel(_ count: Int) -> String {
    let clamped = Int64(max(0, count))
    return clamped == 1
      ? L10n.format("%lld torrent", clamped)
      : L10n.format("%lld torrents", clamped)
  }

  static func menuItemTitle(for suggestion: DownloadDirectorySuggestion) -> String {
    guard suggestion.torrentCount > 0 else {
      return suggestion.path
    }
    return L10n.format("%@ (%lld)", suggestion.path, Int64(suggestion.torrentCount))
  }

  static func tooltip(for suggestion: DownloadDirectorySuggestion) -> String {
    let sourceText = sourceLabel(for: suggestion.source)
    guard suggestion.torrentCount > 0 else {
      return L10n.format("%@ · %@", suggestion.path, sourceText)
    }
    let countText = torrentCountLabel(suggestion.torrentCount)
    return L10n.format("%@ · %@", suggestion.path, L10n.format("%@ · %@", sourceText, countText))
  }

  static func symbolName(for source: DownloadDirectorySource) -> String {
    switch source {
    case .daemonDefault:
      return "folder.fill"
    case .savedPreset:
      return "bookmark"
    case .discovered:
      return "server.rack"
    }
  }
}

struct DownloadDirectoryMenuContent: View {
  let suggestions: [DownloadDirectorySuggestion]
  var includeDaemonDefaultReset: Bool = false
  var onResetToDefault: (() -> Void)? = nil
  let onSelect: (DownloadDirectorySuggestion) -> Void

  var body: some View {
    let presetItems = suggestions.filter {
      $0.source == .daemonDefault || $0.source == .savedPreset
    }
    let discoveredItems = suggestions.filter { $0.source == .discovered }

    if includeDaemonDefaultReset, let onResetToDefault {
      Button {
        onResetToDefault()
      } label: {
        Text(L10n.string("Daemon Default"))
      }
      if !presetItems.isEmpty || !discoveredItems.isEmpty {
        Divider()
      }
    }

    if !presetItems.isEmpty {
      Section(L10n.string("Default & Presets")) {
        ForEach(presetItems) { item in
          Button {
            onSelect(item)
          } label: {
            Text(verbatim: DownloadDirectoryPresentation.menuItemTitle(for: item))
          }
        }
      }
    }

    if !discoveredItems.isEmpty {
      if !presetItems.isEmpty {
        Divider()
      }
      Section(L10n.string("Discovered on Server")) {
        ForEach(discoveredItems) { item in
          Button {
            onSelect(item)
          } label: {
            Text(verbatim: DownloadDirectoryPresentation.menuItemTitle(for: item))
          }
        }
      }
    }
  }
}

struct DownloadDirectoryPickerSection<TrailingBadge: View, InlineNotice: View>: View {
  let titleKey: String
  let placeholderKey: String
  @Binding var path: String
  let suggestions: [DownloadDirectorySuggestion]
  let canSavePreset: Bool
  let onSavePreset: () -> Void
  let isLocalServer: Bool
  let onBrowse: () -> Void
  var onSelectPath: ((String) -> Void)? = nil
  @ViewBuilder let trailingBadge: () -> TrailingBadge
  @ViewBuilder let inlineNotice: () -> InlineNotice

  init(
    titleKey: String,
    placeholderKey: String,
    path: Binding<String>,
    suggestions: [DownloadDirectorySuggestion],
    canSavePreset: Bool,
    onSavePreset: @escaping () -> Void,
    isLocalServer: Bool,
    onBrowse: @escaping () -> Void,
    onSelectPath: ((String) -> Void)? = nil,
    @ViewBuilder trailingBadge: @escaping () -> TrailingBadge,
    @ViewBuilder inlineNotice: @escaping () -> InlineNotice
  ) {
    self.titleKey = titleKey
    self.placeholderKey = placeholderKey
    self._path = path
    self.suggestions = suggestions
    self.canSavePreset = canSavePreset
    self.onSavePreset = onSavePreset
    self.isLocalServer = isLocalServer
    self.onBrowse = onBrowse
    self.onSelectPath = onSelectPath
    self.trailingBadge = trailingBadge
    self.inlineNotice = inlineNotice
  }

  var body: some View {
    let normalizedCurrentPath = DownloadDirectoryCatalog.normalizePath(path)
    let shortLabels = DownloadDirectoryCatalog.shortDisplayLabels(
      for: suggestions.map(\.path)
    )
    let filtered = DownloadDirectoryCatalog.filteredSuggestions(
      suggestions,
      matchingQuery: path
    )

    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text(L10n.string(titleKey))
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)

        Spacer()

        trailingBadge()

        if canSavePreset {
          Button(action: onSavePreset) {
            Label {
              Text(L10n.string("Save Preset"))
            } icon: {
              Image(systemName: "bookmark.fill")
            }
            .font(.caption2)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
      }

      HStack(spacing: 8) {
        TextField(L10n.string(placeholderKey), text: $path)
          .textFieldStyle(.roundedBorder)
          .font(.system(size: 12.5, design: .monospaced))

        if !suggestions.isEmpty {
          Menu {
            DownloadDirectoryMenuContent(suggestions: suggestions) { selected in
              selectPath(selected.path)
            }
          } label: {
            Label {
              Text(L10n.string("Paths"))
            } icon: {
              Image(systemName: "folder")
            }
          }
          .fixedSize()
          .help(L10n.string("Choose from server paths"))
          .accessibilityLabel(L10n.string("Server Paths"))
        }

        if isLocalServer {
          Button(action: onBrowse) {
            Text(L10n.string("Browse..."))
          }
          .buttonStyle(.bordered)
        }
      }

      inlineNotice()

      if !filtered.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(filtered) { item in
              suggestionChip(
                for: item,
                label: shortLabels[item.path] ?? item.path,
                isSelected: normalizedCurrentPath == item.path
              )
            }
          }
        }
      }
    }
  }

  private func suggestionChip(
    for item: DownloadDirectorySuggestion,
    label: String,
    isSelected: Bool
  ) -> some View {
    let isDiscovered = item.source == .discovered
    let fillColor: Color =
      isSelected
      ? Color.accentColor.opacity(0.18)
      : (isDiscovered ? Color.primary.opacity(0.035) : Color.primary.opacity(0.06))
    let borderColor: Color =
      isSelected
      ? Color.accentColor
      : (isDiscovered ? Color.primary.opacity(0.12) : Color.clear)
    let labelColor: Color = isSelected ? Color.accentColor : Color.secondary

    return Button {
      selectPath(item.path)
    } label: {
      HStack(spacing: 4) {
        Image(systemName: DownloadDirectoryPresentation.symbolName(for: item.source))
          .font(.system(size: 10))
        Text(verbatim: label)
          .font(.caption)
          .lineLimit(1)
        if isDiscovered && item.torrentCount > 0 {
          Text(verbatim: "\(item.torrentCount)")
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(isSelected ? Color.accentColor.opacity(0.85) : Color.secondary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(Capsule().fill(fillColor))
      .overlay(
        Capsule()
          .strokeBorder(
            borderColor,
            style: StrokeStyle(
              lineWidth: 0.75,
              dash: isDiscovered && !isSelected ? [3, 2] : []
            )
          )
      )
      .foregroundStyle(labelColor)
    }
    .buttonStyle(.plain)
    .help(DownloadDirectoryPresentation.tooltip(for: item))
  }

  private func selectPath(_ selected: String) {
    path = selected
    onSelectPath?(selected)
  }
}

extension DownloadDirectoryPickerSection where InlineNotice == EmptyView {
  init(
    titleKey: String,
    placeholderKey: String,
    path: Binding<String>,
    suggestions: [DownloadDirectorySuggestion],
    canSavePreset: Bool,
    onSavePreset: @escaping () -> Void,
    isLocalServer: Bool,
    onBrowse: @escaping () -> Void,
    onSelectPath: ((String) -> Void)? = nil,
    @ViewBuilder trailingBadge: @escaping () -> TrailingBadge
  ) {
    self.init(
      titleKey: titleKey,
      placeholderKey: placeholderKey,
      path: path,
      suggestions: suggestions,
      canSavePreset: canSavePreset,
      onSavePreset: onSavePreset,
      isLocalServer: isLocalServer,
      onBrowse: onBrowse,
      onSelectPath: onSelectPath,
      trailingBadge: trailingBadge,
      inlineNotice: { EmptyView() }
    )
  }
}
