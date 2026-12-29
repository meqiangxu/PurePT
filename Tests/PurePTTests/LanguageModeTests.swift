import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
private final class MockLanguageApplier: AppLanguageApplying {
  struct Call: Equatable {
    let mode: AppLanguageMode
    let syncAppleLanguages: Bool
  }

  var calls: [Call] = []

  func apply(_ mode: AppLanguageMode, syncAppleLanguages: Bool) {
    calls.append(Call(mode: mode, syncAppleLanguages: syncAppleLanguages))
  }
}

private final class LockedModeBox: @unchecked Sendable {
  private let lock = NSLock()
  private var modes: [AppLanguageMode] = []

  func append(_ mode: AppLanguageMode) {
    lock.lock()
    defer { lock.unlock() }
    modes.append(mode)
  }

  var recordedModes: [AppLanguageMode] {
    lock.lock()
    defer { lock.unlock() }
    return modes
  }
}

private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
  try TestUserDefaults.makeIsolated(scope: "language")
}

struct LanguageModeTests {
  @Test("AppLanguageMode properties, labels, locales, and Codable round-trip")
  func languageModePropertiesAndCodable() throws {
    #expect(AppLanguageMode.allCases == [.system, .english, .spanish, .simplifiedChinese])
    #expect(AppLanguageMode.system.rawValue == "system")
    #expect(AppLanguageMode.english.rawValue == "en")
    #expect(AppLanguageMode.spanish.rawValue == "es")
    #expect(AppLanguageMode.simplifiedChinese.rawValue == "zh-Hans")

    #expect(AppLanguageMode.system.localeIdentifier == nil)
    #expect(AppLanguageMode.english.localeIdentifier == "en")
    #expect(AppLanguageMode.spanish.localeIdentifier == "es")
    #expect(AppLanguageMode.simplifiedChinese.localeIdentifier == "zh-Hans")

    #expect(AppLanguageMode.system.locale == .autoupdatingCurrent)
    #expect(AppLanguageMode.english.locale == Locale(identifier: "en"))
    #expect(AppLanguageMode.spanish.locale == Locale(identifier: "es"))
    #expect(AppLanguageMode.simplifiedChinese.locale == Locale(identifier: "zh-Hans"))

    #expect(AppLanguageMode.system.appleLanguagesOverride == nil)
    #expect(AppLanguageMode.english.appleLanguagesOverride == ["en"])
    #expect(AppLanguageMode.spanish.appleLanguagesOverride == ["es"])
    #expect(AppLanguageMode.simplifiedChinese.appleLanguagesOverride == ["zh-Hans"])

    #expect(AppLanguageMode.system.label == "Follow System")
    #expect(AppLanguageMode.english.label == "English")
    #expect(AppLanguageMode.spanish.label == "Español")
    #expect(AppLanguageMode.simplifiedChinese.label == "简体中文")

    for mode in AppLanguageMode.allCases {
      #expect(!mode.subtitle.isEmpty)
      let data = try JSONEncoder().encode(mode)
      let decoded = try JSONDecoder().decode(AppLanguageMode.self, from: data)
      #expect(decoded == mode)
    }
  }

  @Test("AppState persists languageMode, falls back safely, and notifies languageApplier")
  @MainActor
  func appStatePersistenceAndSynchronization() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let applier = MockLanguageApplier()
    let initialState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: applier
    )
    #expect(initialState.languageMode == .system)
    #expect(applier.calls == [.init(mode: .system, syncAppleLanguages: false)])

    initialState.languageMode = .simplifiedChinese
    #expect(defaults.string(forKey: AppLanguageMode.userDefaultsKey) == "zh-Hans")
    #expect(
      applier.calls == [
        .init(mode: .system, syncAppleLanguages: false),
        .init(mode: .simplifiedChinese, syncAppleLanguages: true),
      ]
    )

    let restoredApplier = MockLanguageApplier()
    let restoredState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: restoredApplier
    )
    #expect(restoredState.languageMode == .simplifiedChinese)
    #expect(restoredApplier.calls == [.init(mode: .simplifiedChinese, syncAppleLanguages: true)])

    restoredState.languageMode = .spanish
    #expect(defaults.string(forKey: AppLanguageMode.userDefaultsKey) == "es")
    #expect(
      restoredApplier.calls == [
        .init(mode: .simplifiedChinese, syncAppleLanguages: true),
        .init(mode: .spanish, syncAppleLanguages: true),
      ]
    )

    restoredState.languageMode = .system
    #expect(defaults.string(forKey: AppLanguageMode.userDefaultsKey) == "system")
    #expect(
      restoredApplier.calls == [
        .init(mode: .simplifiedChinese, syncAppleLanguages: true),
        .init(mode: .spanish, syncAppleLanguages: true),
        .init(mode: .system, syncAppleLanguages: true),
      ]
    )

    defaults.set("fr-CA", forKey: AppLanguageMode.userDefaultsKey)
    #expect(AppLanguageMode.loadPersisted(from: defaults) == .system)
  }

  @Test(
    "SystemLanguageController preserves AppleLanguages on initial system launch and syncs changes")
  @MainActor
  func systemLanguageControllerSync() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    defaults.set(["zh-Hans"], forKey: SystemLanguageController.appleLanguagesKey)
    let box = LockedModeBox()
    let controller = SystemLanguageController(
      userDefaults: defaults,
      applyOverride: { mode in box.append(mode) }
    )

    controller.apply(.system, syncAppleLanguages: false)
    #expect(box.recordedModes == [.system])
    #expect(defaults.stringArray(forKey: SystemLanguageController.appleLanguagesKey) == ["zh-Hans"])

    controller.apply(.simplifiedChinese, syncAppleLanguages: true)
    #expect(box.recordedModes == [.system, .simplifiedChinese])
    #expect(defaults.stringArray(forKey: SystemLanguageController.appleLanguagesKey) == ["zh-Hans"])

    controller.apply(.english, syncAppleLanguages: true)
    #expect(box.recordedModes == [.system, .simplifiedChinese, .english])
    #expect(defaults.stringArray(forKey: SystemLanguageController.appleLanguagesKey) == ["en"])

    controller.apply(.spanish, syncAppleLanguages: true)
    #expect(box.recordedModes == [.system, .simplifiedChinese, .english, .spanish])
    #expect(defaults.stringArray(forKey: SystemLanguageController.appleLanguagesKey) == ["es"])

    controller.apply(.system, syncAppleLanguages: true)
    #expect(box.recordedModes == [.system, .simplifiedChinese, .english, .spanish, .system])
    #expect(
      defaults.persistentDomain(forName: suiteName)?[SystemLanguageController.appleLanguagesKey]
        == nil
    )
  }

  @Test("LocalizationRuntime resolves overrides, explicit locales, and formatted strings")
  func localizationRuntimeResolutionAndLookup() throws {
    let catalog = try #require(L10n.cachedCatalog())
    let runtime = LocalizationRuntime()

    // Explicit .simplifiedChinese override beats bundle preferredLocalizations ["en"].
    runtime.languageMode = .simplifiedChinese
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: true, preferredLocalizations: ["en"])
        == "zh-Hans"
    )
    #expect(
      runtime.string(
        "PT Safe",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: ["en"],
        bundleLookup: { _ in "Should Not Use Bundle Fast Path" }
      ) == "PT 合规保护"
    )

    // Explicit .spanish override beats bundle preferredLocalizations ["en"].
    runtime.languageMode = .spanish
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: true, preferredLocalizations: ["en"])
        == "es"
    )
    #expect(
      runtime.string(
        "PT Safe",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: ["en"],
        bundleLookup: { _ in "Should Not Use Bundle Fast Path" }
      ) == "PT Seguro"
    )

    // Explicit .english override beats bundle preferredLocalizations ["zh-Hans"].
    runtime.languageMode = .english
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: true, preferredLocalizations: ["zh-Hans"])
        == "en"
    )
    #expect(
      runtime.string(
        "PT Safe",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: ["zh-Hans"],
        bundleLookup: { _ in "Should Not Use Bundle Fast Path" }
      ) == "PT Safe"
    )

    // .system follows preferredLocalizations inside a localized app bundle and defaults to "en".
    runtime.languageMode = .system
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: true, preferredLocalizations: ["zh-Hans"])
        == "zh-Hans"
    )
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: true, preferredLocalizations: ["es-419"])
        == "es"
    )
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: true, preferredLocalizations: ["es-MX"])
        == "es"
    )
    #expect(
      runtime.resolvedLocale(isLocalizedAppBundle: false, preferredLocalizations: ["zh-Hans"])
        == "en"
    )

    // Explicit locale parameter takes highest precedence over active languageMode.
    runtime.languageMode = .simplifiedChinese
    #expect(
      runtime.string(
        "PT Safe",
        locale: "en",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: ["zh-Hans"]
      ) == "PT Safe"
    )
    #expect(
      runtime.format(
        "%@ available on %@",
        catalog: catalog,
        isLocalizedAppBundle: true,
        preferredLocalizations: ["en"],
        arguments: ["12 GB", "/Volumes/PT"]
      ) == "/Volumes/PT 上可用 12 GB"
    )
  }

  @Test("L10n.withLanguageMode isolates task-local overrides across concurrent tasks")
  func scopedLanguageModeIsolatesConcurrentTasks() async {
    #expect(L10n.languageMode == .system)
    #expect(L10n.currentLocale == "en")
    #expect(L10n.string("PT Safe") == "PT Safe")

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(L10n.languageMode == .simplifiedChinese)
      #expect(L10n.currentLocale == "zh-Hans")
      #expect(L10n.string("PT Safe") == "PT 合规保护")
      #expect(L10n.string("PT Safe", locale: "en") == "PT Safe")
      #expect(
        L10n.format("%@ available on %@", "12 GB", "/Volumes/PT") == "/Volumes/PT 上可用 12 GB"
      )

      L10n.withLanguageMode(.english) {
        #expect(L10n.languageMode == .english)
        #expect(L10n.currentLocale == "en")
        #expect(L10n.string("PT Safe") == "PT Safe")
      }

      L10n.withLanguageMode(.system) {
        #expect(L10n.languageMode == .system)
        #expect(L10n.currentLocale == "en")
        #expect(L10n.string("PT Safe") == "PT Safe")
      }

      #expect(L10n.languageMode == .simplifiedChinese)
      #expect(L10n.string("PT Safe") == "PT 合规保护")
    }

    #expect(L10n.languageMode == .system)
    #expect(L10n.string("PT Safe") == "PT Safe")

    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        await L10n.withLanguageMode(.simplifiedChinese) {
          for _ in 0..<25 {
            #expect(L10n.languageMode == .simplifiedChinese)
            #expect(L10n.currentLocale == "zh-Hans")
            #expect(L10n.string("PT Safe") == "PT 合规保护")
            let inherited = await Task { L10n.string("PT Safe") }.value
            #expect(inherited == "PT 合规保护")
            await Task.yield()
          }
        }
      }
      group.addTask {
        for _ in 0..<25 {
          #expect(L10n.languageMode == .system)
          #expect(L10n.currentLocale == "en")
          #expect(L10n.string("PT Safe") == "PT Safe")
          await Task.yield()
        }
      }
      group.addTask {
        await L10n.withLanguageMode(.english) {
          for _ in 0..<25 {
            #expect(L10n.languageMode == .english)
            #expect(L10n.currentLocale == "en")
            #expect(L10n.string("PT Safe") == "PT Safe")
            await Task.yield()
          }
        }
      }
      group.addTask {
        await L10n.withLanguageMode(.spanish) {
          for _ in 0..<25 {
            #expect(L10n.languageMode == .spanish)
            #expect(L10n.currentLocale == "es")
            #expect(L10n.string("PT Safe") == "PT Seguro")
            let inherited = await Task { L10n.string("PT Safe") }.value
            #expect(inherited == "PT Seguro")
            await Task.yield()
          }
        }
      }
    }
  }

  @Test("Localizable.xcstrings contains es and zh-Hans translations for Language and Appearance")
  func catalogLanguageAndAppearanceTranslations() throws {
    let catalog = try #require(L10n.cachedCatalog())
    #expect(catalog.localizedString(forKey: "Language", locale: "zh-Hans") == "语言")
    #expect(catalog.localizedString(forKey: "Follow System", locale: "zh-Hans") == "跟随系统")
    #expect(catalog.localizedString(forKey: "Appearance", locale: "zh-Hans") == "外观")
    #expect(catalog.localizedString(forKey: "Light", locale: "zh-Hans") == "浅色")
    #expect(catalog.localizedString(forKey: "Dark", locale: "zh-Hans") == "深色")
    #expect(
      catalog.localizedString(
        forKey:
          "Applies immediately to PurePT windows. System menu bar items update on next launch.",
        locale: "zh-Hans"
      ) == "立即生效于 PurePT 窗口；系统菜单栏项目将在下次启动时更新。"
    )

    #expect(catalog.localizedString(forKey: "Language", locale: "es") == "Idioma")
    #expect(catalog.localizedString(forKey: "Follow System", locale: "es") == "Seguir el sistema")
    #expect(catalog.localizedString(forKey: "Appearance", locale: "es") == "Apariencia")
    #expect(catalog.localizedString(forKey: "Light", locale: "es") == "Claro")
    #expect(catalog.localizedString(forKey: "Dark", locale: "es") == "Oscuro")
    #expect(
      catalog.localizedString(forKey: "Always displays PurePT in Spanish.", locale: "es")
        == "Muestra PurePT siempre en español."
    )
    #expect(
      catalog.localizedString(
        forKey:
          "Applies immediately to PurePT windows. System menu bar items update on next launch.",
        locale: "es"
      )
        == "Se aplica de inmediato a las ventanas de PurePT. "
        + "Los elementos de la barra de menús del sistema se actualizan en el próximo inicio."
    )
  }

  @Test("SettingsTab entries keep distinct IDs, icons, and localized titles")
  func settingsTabsHaveDistinctIconsAndLocalizedTitles() throws {
    let tabs = SettingsTab.allCases
    #expect(tabs == [.servers, .trackers, .daemon, .bandwidth, .ptSafety, .general])
    #expect(tabs.count == 6)
    #expect(Set(tabs.map(\.id)).count == 6)
    #expect(Set(tabs.map(\.titleKey)).count == 6)
    #expect(Set(tabs.map(\.symbolName)).count == 6)
    #expect(
      tabs.map(\.symbolName) == [
        "server.rack",
        "globe",
        "network",
        "speedometer",
        "checkmark.shield",
        "gearshape",
      ]
    )

    let englishTitles = tabs.map { $0.localizedTitle(for: .english) }
    #expect(
      englishTitles == ["Servers", "Trackers", "Daemon", "Bandwidth", "PT Safety", "General"]
    )
    #expect(Set(englishTitles).count == 6)

    let chineseTitles = tabs.map { $0.localizedTitle(for: .simplifiedChinese) }
    #expect(chineseTitles == ["服务器", "Tracker", "后台服务", "带宽", "PT 合规", "通用"])
    #expect(Set(chineseTitles).count == 6)

    let spanishTitles = tabs.map { $0.localizedTitle(for: .spanish) }
    #expect(
      spanishTitles == [
        "Servidores", "Trackers", "Daemon", "Ancho de banda", "Seguridad PT", "General",
      ]
    )
    #expect(Set(spanishTitles).count == 6)

    let systemTitles = tabs.map { $0.localizedTitle(for: .system) }
    #expect(Set(systemTitles).count == 6)
    #expect(systemTitles.allSatisfy { !$0.isEmpty })

    let catalog = try #require(L10n.cachedCatalog())
    for tab in tabs {
      #expect(
        catalog.localizedString(forKey: tab.titleKey, locale: "en")
          == tab.localizedTitle(for: .english)
      )
      #expect(
        catalog.localizedString(forKey: tab.titleKey, locale: "es")
          == tab.localizedTitle(for: .spanish)
      )
      #expect(
        catalog.localizedString(forKey: tab.titleKey, locale: "zh-Hans")
          == tab.localizedTitle(for: .simplifiedChinese)
      )
    }
  }

  @Test("AppState preserves selectedSettingsTab across language changes")
  @MainActor
  func appStatePreservesSelectedSettingsTabAcrossLanguageChanges() throws {
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: MockLanguageApplier()
    )

    state.selectedSettingsTab = .general
    for mode in [AppLanguageMode.spanish, .simplifiedChinese, .english, .system] {
      state.languageMode = mode
      #expect(state.selectedSettingsTab == .general)
    }

    for tab in SettingsTab.allCases {
      state.selectedSettingsTab = tab
      state.languageMode = .spanish
      #expect(state.selectedSettingsTab == tab)
      state.languageMode = .simplifiedChinese
      #expect(state.selectedSettingsTab == tab)
      state.languageMode = .english
      #expect(state.selectedSettingsTab == tab)
    }
  }
}
