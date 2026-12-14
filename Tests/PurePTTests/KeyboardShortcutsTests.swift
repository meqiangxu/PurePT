import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Keyboard Shortcuts Cheat Sheet")
struct KeyboardShortcutsTests {
  private static func makeUserDefaults(
    suffix: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "keyboardShortcuts.\(suffix)")
  }

  @Test("Shortcut catalog has non-empty sections, expected shortcuts, and zero duplicate keycaps")
  func catalogCompletenessAndUniqueness() {
    let sections = KeyboardShortcutsCatalog.sections
    #expect(!sections.isEmpty)
    #expect(sections.count == 4)

    var seenSectionIDs: Set<String> = []
    var seenItemIDs: Set<String> = []
    var seenKeycapSignatures: Set<String> = []

    for section in sections {
      #expect(!section.id.isEmpty)
      #expect(!section.titleKey.isEmpty)
      #expect(!section.symbolName.isEmpty)
      #expect(!section.items.isEmpty, "Section '\(section.id)' must not be empty")
      #expect(
        seenSectionIDs.insert(section.id).inserted,
        "Duplicate section id: \(section.id)"
      )

      for item in section.items {
        #expect(!item.id.isEmpty)
        #expect(!item.titleKey.isEmpty)
        #expect(!item.keycaps.isEmpty, "Shortcut '\(item.id)' must declare keycaps")
        for token in item.keycaps {
          #expect(!token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        #expect(
          seenItemIDs.insert(item.id).inserted,
          "Duplicate shortcut item id: \(item.id)"
        )
        #expect(
          seenKeycapSignatures.insert(item.keycapSignature).inserted,
          "Duplicate keycap combination '\(item.keycapSignature)' on '\(item.id)'"
        )
      }
    }

    let expectedKeycaps: Set<String> = [
      "⌘+N",
      "⌘+O",
      "⌘+,",
      "⌘+/",
      "⌘+F",
      "⌘+K",
      "⌘+A",
      "↑",
      "↓",
      "⇧+↑",
      "⇧+↓",
      "Esc",
      "⌘+Q",
      "⌘+I",
      "↩",
      "⌘+1",
      "⌘+2",
      "⇧+⌘+S",
      "⌘+P",
      "Space",
      "⇧+⌘+R",
      "⇧+⌘+V",
      "⇧+⌘+L",
      "⇧+⌘+M",
      "⌘+⌫",
      "⇧+⌘+T",
      "⌘+R",
    ]
    #expect(seenKeycapSignatures == expectedKeycaps)
    #expect(KeyboardShortcutsCatalog.allItems.count == expectedKeycaps.count)
  }

  @Test(
    "AppState keyboard shortcuts sheet toggles cleanly and ignores overlap with other modals"
  )
  @MainActor
  func appStatePresentationAndModalTracking() throws {
    let (defaults, suiteName) = try Self.makeUserDefaults(suffix: "presentation")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      profiles: [.defaultLocal],
      selectedProfileID: ServerProfile.defaultLocal.id,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier()
    )

    #expect(!state.isKeyboardShortcutsPresented)
    #expect(!state.isAnyModalSheetPresented)

    state.openKeyboardShortcutsSheet()
    #expect(state.isKeyboardShortcutsPresented)
    #expect(state.isAnyModalSheetPresented)

    // Calling toggle while already open closes the sheet.
    state.toggleKeyboardShortcutsSheet()
    #expect(!state.isKeyboardShortcutsPresented)
    #expect(!state.isAnyModalSheetPresented)

    // Calling toggle while closed opens the sheet.
    state.toggleKeyboardShortcutsSheet()
    #expect(state.isKeyboardShortcutsPresented)
    #expect(state.isAnyModalSheetPresented)

    state.isKeyboardShortcutsPresented = false
    #expect(!state.isKeyboardShortcutsPresented)
    #expect(!state.isAnyModalSheetPresented)

    // Opening or toggling must be ignored when another modal sheet is already presented.
    state.isAddTorrentSheetPresented = true
    #expect(state.isAnyModalSheetPresented)
    state.openKeyboardShortcutsSheet()
    #expect(!state.isKeyboardShortcutsPresented)
    state.toggleKeyboardShortcutsSheet()
    #expect(!state.isKeyboardShortcutsPresented)

    state.isAddTorrentSheetPresented = false
    #expect(!state.isAnyModalSheetPresented)

    // Once the other modal dismisses, opening works again.
    state.openKeyboardShortcutsSheet()
    #expect(state.isKeyboardShortcutsPresented)
    #expect(state.isAnyModalSheetPresented)
  }

  @Test("Every shortcut catalog localization key has en, es, and zh-Hans translations")
  func localizationKeysPresentInAllSupportedLanguages() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let allKeys = KeyboardShortcutsCatalog.allLocalizationKeys
    #expect(!allKeys.isEmpty)

    for key in allKeys {
      let entry = try #require(
        catalog.strings[key],
        "Missing Localizable.xcstrings entry for key: \(key)"
      )
      let localizations = try #require(
        entry.localizations,
        "Missing localizations dictionary for key: \(key)"
      )
      for locale in L10n.supportedLocales {
        let value = localizations[locale]?.stringUnit?.value.trimmingCharacters(
          in: .whitespacesAndNewlines
        )
        #expect(value?.isEmpty == false, "Missing \(locale) translation for key: \(key)")
      }
    }

    #expect(L10n.string("Keyboard Shortcuts", locale: "en") == "Keyboard Shortcuts")
    #expect(L10n.string("Keyboard Shortcuts", locale: "es") == "Atajos de teclado")
    #expect(L10n.string("Keyboard Shortcuts", locale: "zh-Hans") == "键盘快捷键")
    #expect(
      L10n.string("Toggle Turtle Mode (Alt-Speed)", locale: "es")
        == "Alternar Modo Tortuga (Alt-Speed)"
    )
    #expect(
      L10n.string("Toggle Turtle Mode (Alt-Speed)", locale: "zh-Hans")
        == "切换限速模式（乌龟模式）"
    )
  }
}
