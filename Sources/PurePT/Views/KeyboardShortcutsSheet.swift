import PurePTCore
import SwiftUI

/// A single keyboard shortcut entry displayed in the Keyboard Shortcuts cheat sheet.
struct KeyboardShortcutItem: Identifiable, Equatable, Hashable, Sendable {
  let id: String
  let titleKey: String
  let keycaps: [String]

  var localizedTitle: String {
    L10n.string(titleKey)
  }

  /// Canonical signature used to detect duplicate shortcut combinations across the catalog.
  var keycapSignature: String {
    keycaps.joined(separator: "+")
  }
}

/// A categorized group of keyboard shortcuts.
struct KeyboardShortcutSection: Identifiable, Equatable, Hashable, Sendable {
  let id: String
  let titleKey: String
  let symbolName: String
  let items: [KeyboardShortcutItem]

  var localizedTitle: String {
    L10n.string(titleKey)
  }
}

/// Structured catalog of keyboard shortcuts supported by PurePT.
enum KeyboardShortcutsCatalog {
  static let sheetTitleKey = "Keyboard Shortcuts"
  static let sheetSubtitleKey =
    "Quick reference for PurePT menu commands and keyboard navigation."
  static let footerHintKey = "Press Esc to close this window."
  static let closeButtonKey = "Done"

  static let sections: [KeyboardShortcutSection] = [
    KeyboardShortcutSection(
      id: "general-navigation",
      titleKey: "General & Navigation",
      symbolName: "command.square",
      items: [
        KeyboardShortcutItem(
          id: "create-torrent",
          titleKey: "Create Torrent...",
          keycaps: ["⌘", "N"]
        ),
        KeyboardShortcutItem(
          id: "add-torrent",
          titleKey: "Add Torrent...",
          keycaps: ["⌘", "O"]
        ),
        KeyboardShortcutItem(
          id: "settings",
          titleKey: "Settings...",
          keycaps: ["⌘", ","]
        ),
        KeyboardShortcutItem(
          id: "keyboard-shortcuts",
          titleKey: "Keyboard Shortcuts",
          keycaps: ["⌘", "/"]
        ),
        KeyboardShortcutItem(
          id: "focus-search",
          titleKey: "Focus Search",
          keycaps: ["⌘", "F"]
        ),
        KeyboardShortcutItem(
          id: "quick-switcher",
          titleKey: "Quick Switcher...",
          keycaps: ["⌘", "K"]
        ),
        KeyboardShortcutItem(
          id: "select-all",
          titleKey: "Select All in Current View",
          keycaps: ["⌘", "A"]
        ),
        KeyboardShortcutItem(
          id: "move-selection-up",
          titleKey: "Move Selection Up",
          keycaps: ["↑"]
        ),
        KeyboardShortcutItem(
          id: "move-selection-down",
          titleKey: "Move Selection Down",
          keycaps: ["↓"]
        ),
        KeyboardShortcutItem(
          id: "extend-selection-up",
          titleKey: "Extend Selection Up",
          keycaps: ["⇧", "↑"]
        ),
        KeyboardShortcutItem(
          id: "extend-selection-down",
          titleKey: "Extend Selection Down",
          keycaps: ["⇧", "↓"]
        ),
        KeyboardShortcutItem(
          id: "deselect-all",
          titleKey: "Clear Search / Deselect All",
          keycaps: ["Esc"]
        ),
        KeyboardShortcutItem(
          id: "quit",
          titleKey: "Quit PurePT",
          keycaps: ["⌘", "Q"]
        ),
      ]
    ),
    KeyboardShortcutSection(
      id: "view-layout",
      titleKey: "View & Layout",
      symbolName: "rectangle.3.group",
      items: [
        KeyboardShortcutItem(
          id: "toggle-inspector",
          titleKey: "Show / Hide Inspector",
          keycaps: ["⌘", "I"]
        ),
        KeyboardShortcutItem(
          id: "inspect-selected",
          titleKey: "Toggle Inspector for Selection",
          keycaps: ["↩"]
        ),
        KeyboardShortcutItem(
          id: "cards-view",
          titleKey: "Cards View",
          keycaps: ["⌘", "1"]
        ),
        KeyboardShortcutItem(
          id: "compact-table-view",
          titleKey: "Compact Table View",
          keycaps: ["⌘", "2"]
        ),
        KeyboardShortcutItem(
          id: "seeding-statistics",
          titleKey: "Seeding Statistics",
          keycaps: ["⇧", "⌘", "S"]
        ),
      ]
    ),
    KeyboardShortcutSection(
      id: "torrent-actions",
      titleKey: "Torrent Actions",
      symbolName: "bolt.circle",
      items: [
        KeyboardShortcutItem(
          id: "toggle-pause-resume",
          titleKey: "Pause / Resume Selected",
          keycaps: ["⌘", "P"]
        ),
        KeyboardShortcutItem(
          id: "quick-pause-resume",
          titleKey: "Quick Pause / Resume Selected",
          keycaps: ["Space"]
        ),
        KeyboardShortcutItem(
          id: "reannounce",
          titleKey: "Reannounce to Tracker",
          keycaps: ["⇧", "⌘", "R"]
        ),
        KeyboardShortcutItem(
          id: "verify-data",
          titleKey: "Verify Local Data",
          keycaps: ["⇧", "⌘", "V"]
        ),
        KeyboardShortcutItem(
          id: "assign-labels",
          titleKey: "Assign Labels...",
          keycaps: ["⇧", "⌘", "L"]
        ),
        KeyboardShortcutItem(
          id: "move-data",
          titleKey: "Move Data...",
          keycaps: ["⇧", "⌘", "M"]
        ),
        KeyboardShortcutItem(
          id: "remove-selected",
          titleKey: "Remove Selected...",
          keycaps: ["⌘", "⌫"]
        ),
      ]
    ),
    KeyboardShortcutSection(
      id: "transfer-global",
      titleKey: "Transfer & Global Controls",
      symbolName: "speedometer",
      items: [
        KeyboardShortcutItem(
          id: "toggle-turtle-mode",
          titleKey: "Toggle Turtle Mode (Alt-Speed)",
          keycaps: ["⇧", "⌘", "T"]
        ),
        KeyboardShortcutItem(
          id: "refresh-now",
          titleKey: "Refresh Now",
          keycaps: ["⌘", "R"]
        ),
      ]
    ),
  ]

  static var allItems: [KeyboardShortcutItem] {
    sections.flatMap(\.items)
  }

  static var allLocalizationKeys: [String] {
    var keys = [sheetTitleKey, sheetSubtitleKey, footerHintKey, closeButtonKey]
    for section in sections {
      keys.append(section.titleKey)
      for item in section.items {
        keys.append(item.titleKey)
      }
    }
    return keys
  }
}

struct KeyboardShortcutsSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      headerView

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(KeyboardShortcutsCatalog.sections) { section in
            sectionCard(section)
          }
        }
        .padding(.vertical, 2)
        .padding(.trailing, 4)
      }
      .frame(height: 410)

      Divider()

      footerRow
    }
    .padding(20)
    .frame(width: 560)
  }

  private var headerView: some View {
    HStack(alignment: .center, spacing: 12) {
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12))
          .frame(width: 36, height: 36)
        Image(systemName: "keyboard")
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(Color.accentColor)
      }
      .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        Text(L10n.string(KeyboardShortcutsCatalog.sheetTitleKey))
          .font(.title3.weight(.semibold))
        Text(L10n.string(KeyboardShortcutsCatalog.sheetSubtitleKey))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()
    }
  }

  private func sectionCard(_ section: KeyboardShortcutSection) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: section.symbolName)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(section.localizedTitle)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 2)

      VStack(spacing: 0) {
        ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
          shortcutRow(item)
          if index < section.items.count - 1 {
            Divider()
              .padding(.leading, 12)
          }
        }
      }
      .background(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(ThemePalette.cardFill(for: colorScheme))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
      )
    }
  }

  private func shortcutRow(_ item: KeyboardShortcutItem) -> some View {
    HStack(spacing: 12) {
      Text(item.localizedTitle)
        .font(.system(size: 13))
        .foregroundStyle(.primary)
        .lineLimit(1)

      Spacer(minLength: 16)

      HStack(spacing: 4) {
        ForEach(Array(item.keycaps.enumerated()), id: \.offset) { _, token in
          KeycapBadgeView(token: token)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(item.localizedTitle), \(item.keycaps.joined(separator: " "))")
  }

  private var footerRow: some View {
    HStack(spacing: 10) {
      Text(L10n.string(KeyboardShortcutsCatalog.footerHintKey))
        .font(.caption)
        .foregroundStyle(.secondary)

      Spacer()

      Button(L10n.string(KeyboardShortcutsCatalog.closeButtonKey)) {
        dismiss()
      }
      .buttonStyle(.borderedProminent)
      .keyboardShortcut(.cancelAction)
    }
  }
}

private struct KeycapBadgeView: View {
  @Environment(\.colorScheme) private var colorScheme
  let token: String

  var body: some View {
    Text(token)
      .font(
        .system(
          size: token.count > 1 ? 11 : 11.5,
          weight: .semibold,
          design: .rounded
        )
      )
      .foregroundStyle(.primary.opacity(colorScheme == .dark ? 0.92 : 0.85))
      .padding(.horizontal, token.count > 1 ? 7 : 5)
      .frame(minWidth: 23, minHeight: 22)
      .background(
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(keycapFill)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .strokeBorder(keycapBorder, lineWidth: 0.75)
      )
      .shadow(
        color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.08),
        radius: 0.5,
        y: 1
      )
  }

  private var keycapFill: Color {
    colorScheme == .dark
      ? Color.white.opacity(0.11)
      : Color(nsColor: .controlBackgroundColor)
  }

  private var keycapBorder: Color {
    colorScheme == .dark
      ? Color.white.opacity(0.22)
      : Color.black.opacity(0.16)
  }
}
