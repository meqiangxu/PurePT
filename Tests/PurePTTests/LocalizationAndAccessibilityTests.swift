import Foundation
import Testing

@testable import PurePT

@Suite("Localization & Accessibility")
struct LocalizationAndAccessibilityTests {
  @Test("StringCatalog decodes and has 100% en, es, and zh-Hans coverage")
  func catalogCompleteness() throws {
    #expect(L10n.supportedLocales == ["en", "es", "zh-Hans"])
    let url = try #require(L10n.catalogURL(), "Localizable.xcstrings must be discoverable")
    let catalog = try StringCatalog.load(from: url)

    #expect(catalog.sourceLanguage == "en")
    #expect(catalog.version == "1.0")
    #expect(!catalog.strings.isEmpty)

    for (key, entry) in catalog.strings {
      let localizations = try #require(
        entry.localizations,
        "Missing localizations dictionary for key: \(key)"
      )
      let enRaw = try #require(
        localizations["en"]?.stringUnit?.value,
        "Missing en localization for key: \(key)"
      )
      let enSpecifiers = StringCatalog.formatSpecifiers(in: enRaw)

      for locale in L10n.supportedLocales {
        let raw = localizations[locale]?.stringUnit?.value
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(trimmed?.isEmpty == false, "Missing \(locale) translation for key: \(key)")

        if let raw {
          let specifiers = StringCatalog.formatSpecifiers(in: raw)
          #expect(
            enSpecifiers == specifiers,
            Comment(
              rawValue: "Format specifier mismatch for key '\(key)': "
                + "en=\(enSpecifiers) vs \(locale)=\(specifiers)"
            )
          )
        }
      }
    }
  }

  @Test("Core PT Chinese terminology and UI keys are translated accurately")
  func corePTTerminology() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let expected: [(String, String)] = [
      ("PT Safe", "PT 合规保护"),
      ("PT Safe Mode (Recommended)", "PT 合规保护模式（推荐）"),
      ("Reannounce", "重新汇报"),
      ("Reannounce to Tracker", "向 Tracker 重新汇报"),
      ("Verify Local Data", "校验本地数据"),
      ("Share Ratio", "分享率"),
      ("Seeding", "做种中"),
      ("Downloading", "下载中"),
      ("Paused", "已暂停"),
      ("Verifying", "校验中"),
      ("Queued", "排队中"),
      ("H&R Protected", "H&R 保护中"),
      ("Piece Map", "分块分布图"),
      ("Tracker Warning", "Tracker 警告"),
      ("Tracker Error", "Tracker 错误"),
      ("Local Error", "本地错误"),
      ("Servers", "服务器"),
      ("Bandwidth", "带宽"),
      ("PT Safety", "PT 合规"),
      ("General", "通用"),
    ]

    for (key, expectedZh) in expected {
      #expect(catalog.localizedString(forKey: key, locale: "zh-Hans") == expectedZh)
    }
  }

  @Test("Core PT Spanish terminology and UI keys are translated accurately")
  func coreSpanishPTTerminology() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let expected: [(String, String)] = [
      ("PT Safe", "PT Seguro"),
      ("PT Safe Mode (Recommended)", "Modo PT Seguro (Recomendado)"),
      ("Reannounce", "Reanunciar"),
      ("Reannounce to Tracker", "Reanunciar al tracker"),
      ("Verify Local Data", "Verificar datos locales"),
      ("Share Ratio", "Ratio de compartición"),
      ("Seeding", "Sembrando"),
      ("Downloading", "Descargando"),
      ("Paused", "Pausado"),
      ("Verifying", "Verificando"),
      ("Queued", "En cola"),
      ("H&R Protected", "Protegido por H&R"),
      ("Piece Map", "Mapa de piezas"),
      ("Tracker Warning", "Advertencia del tracker"),
      ("Tracker Error", "Error del tracker"),
      ("Local Error", "Error local"),
      ("Servers", "Servidores"),
      ("Bandwidth", "Ancho de banda"),
      ("PT Safety", "Seguridad PT"),
      ("General", "General"),
    ]

    for (key, expectedEs) in expected {
      #expect(catalog.localizedString(forKey: key, locale: "es") == expectedEs)
    }
  }

  @Test("StringCatalog renderDotStrings escapes quotes, backslashes, and newlines")
  func dotStringsEscaping() throws {
    let catalog = StringCatalog(
      sourceLanguage: "en",
      version: "1.0",
      strings: [
        "Line 1\nLine \"2\" \\ end": StringCatalog.StringEntry(
          extractionState: "manual",
          localizations: [
            "zh-Hans": StringCatalog.LocalizationValue(
              stringUnit: StringCatalog.StringUnit(
                state: "translated",
                value: "第一行\n第 \"2\" 行 \\ 结束"
              )
            )
          ]
        )
      ]
    )

    let rendered = catalog.renderDotStrings(forLocale: "zh-Hans")
    #expect(
      rendered.contains(
        "\"Line 1\\nLine \\\"2\\\" \\\\ end\" = \"第一行\\n第 \\\"2\\\" 行 \\\\ 结束\";"
      )
    )
  }

  @Test("L10n normalizes locale identifiers and formats positional arguments")
  func localeNormalizationAndFormatting() {
    #expect(L10n.normalizeLocale("zh-Hans") == "zh-Hans")
    #expect(L10n.normalizeLocale("zh-Hans-CN") == "zh-Hans")
    #expect(L10n.normalizeLocale("zh-CN") == "zh-Hans")
    #expect(L10n.normalizeLocale("zh_Hans_SG") == "zh-Hans")
    #expect(L10n.normalizeLocale("en") == "en")
    #expect(L10n.normalizeLocale("en-US") == "en")
    #expect(L10n.normalizeLocale("es") == "es")
    #expect(L10n.normalizeLocale("es-419") == "es")
    #expect(L10n.normalizeLocale("es-MX") == "es")
    #expect(L10n.normalizeLocale("es-US") == "es")
    #expect(L10n.normalizeLocale("es-ES") == "es")
    #expect(L10n.normalizeLocale("es_419") == "es")
    #expect(L10n.normalizeLocale("ES_MX") == "es")
    #expect(L10n.normalizeLocale("et-EE") == "en")
    #expect(L10n.normalizeLocale("ja-JP") == "en")
    #expect(L10n.resolvePreferredLocale(from: ["fr-FR", "es-419", "en-US"]) == "es")

    #expect(L10n.string("PT Safe", locale: "en") == "PT Safe")
    #expect(L10n.string("PT Safe", locale: "es") == "PT Seguro")
    #expect(L10n.string("PT Safe", locale: "zh-Hans") == "PT 合规保护")
    #expect(L10n.string("__nonexistent_key__", locale: "es") == "__nonexistent_key__")
    #expect(L10n.string("__nonexistent_key__", locale: "zh-Hans") == "__nonexistent_key__")

    let enFormatted = L10n.format("%@ available on %@", locale: "en", "12 GB", "/Volumes/PT")
    let esFormatted = L10n.format("%@ available on %@", locale: "es", "12 GB", "/Volumes/PT")
    let zhFormatted = L10n.format("%@ available on %@", locale: "zh-Hans", "12 GB", "/Volumes/PT")
    #expect(enFormatted == "12 GB available on /Volumes/PT")
    #expect(esFormatted == "12 GB disponibles en /Volumes/PT")
    #expect(zhFormatted == "/Volumes/PT 上可用 12 GB")
  }

  @Test("L10n.catalogURL locates SwiftPM sibling PurePT_PurePT.bundle next to .xctest")
  func catalogURLFindsSwiftPMSiblingBundle() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-swiftpm-layout-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let xctestDir = tempRoot.appendingPathComponent("PurePTPackageTests.xctest")
    let siblingResourceBundle = tempRoot.appendingPathComponent("PurePT_PurePT.bundle")
    try FileManager.default.createDirectory(at: xctestDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: siblingResourceBundle,
      withIntermediateDirectories: true
    )

    let catalogFile = siblingResourceBundle.appendingPathComponent("Localizable.xcstrings")
    try "{}".write(to: catalogFile, atomically: true, encoding: .utf8)

    let fakeXCTestBundle = try #require(Bundle(url: xctestDir))
    let discovered = L10n.catalogURL(mainBundle: fakeXCTestBundle, bundles: [fakeXCTestBundle])
    #expect(discovered?.standardizedFileURL == catalogFile.standardizedFileURL)
  }

  @Test("L10n.catalogURL locates Contents/Resources/Localizable.xcstrings in .app bundle")
  func catalogURLFindsDirectAppBundleResourceWithoutSwiftPMBundle() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-app-layout-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let appDir = tempRoot.appendingPathComponent("PurePT.app")
    let macosDir = appDir.appendingPathComponent("Contents/MacOS")
    let resourcesDir = appDir.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

    let plistXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" \
      "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>com.purept.app.test</string>
        <key>CFBundleExecutable</key><string>PurePT</string>
        <key>CFBundlePackageType</key><string>APPL</string>
      </dict></plist>
      """
    try plistXML.write(
      to: appDir.appendingPathComponent("Contents/Info.plist"),
      atomically: true,
      encoding: .utf8
    )
    let catalogFile = resourcesDir.appendingPathComponent("Localizable.xcstrings")
    try "{}".write(to: catalogFile, atomically: true, encoding: .utf8)

    let fakeAppBundle = try #require(Bundle(url: appDir))
    let discovered = L10n.catalogURL(mainBundle: fakeAppBundle, bundles: [])
    #expect(discovered?.standardizedFileURL == catalogFile.standardizedFileURL)
  }

  @Test("MotionPolicy disables animations and slide transitions when reduceMotion is true")
  func motionPolicyReduceMotion() {
    #expect(MotionPolicy.toastAnimation(reduceMotion: true) == nil)
    #expect(MotionPolicy.hoverAnimation(reduceMotion: true) == nil)
    #expect(MotionPolicy.disclosureAnimation(reduceMotion: true) == nil)
    #expect(MotionPolicy.scrollAnimation(reduceMotion: true) == nil)
    #expect(MotionPolicy.usesSlideToastTransition(reduceMotion: true) == false)

    #expect(MotionPolicy.toastAnimation(reduceMotion: false) != nil)
    #expect(MotionPolicy.hoverAnimation(reduceMotion: false) != nil)
    #expect(MotionPolicy.disclosureAnimation(reduceMotion: false) != nil)
    #expect(MotionPolicy.scrollAnimation(reduceMotion: false) != nil)
    #expect(MotionPolicy.usesSlideToastTransition(reduceMotion: false) == true)
  }

  @Test("AccessibilityFormatter produces localized VoiceOver labels and values")
  func accessibilityFormatterLabels() {
    #expect(
      AccessibilityFormatter.torrentPauseResumeLabel(
        isPaused: true,
        torrentName: "Ubuntu.iso",
        locale: "en"
      ) == "Resume Ubuntu.iso"
    )
    #expect(
      AccessibilityFormatter.torrentPauseResumeLabel(
        isPaused: false,
        torrentName: "Ubuntu.iso",
        locale: "zh-Hans"
      ) == "暂停 Ubuntu.iso"
    )

    #expect(
      AccessibilityFormatter.progressValue(percentDone: 0.75, locale: "en") == "75.0% complete")
    let zhProgress = AccessibilityFormatter.progressValue(percentDone: 0.75, locale: "zh-Hans")
    #expect(zhProgress == "已完成 75.0%")

    #expect(
      AccessibilityFormatter.connectionStatusValue(
        isActiveProfile: true,
        isConnected: true,
        isConnecting: false,
        locale: "zh-Hans"
      ) == "已连接"
    )
    #expect(
      AccessibilityFormatter.connectionStatusValue(
        isActiveProfile: true,
        isConnected: false,
        isConnecting: true,
        locale: "zh-Hans"
      ) == "连接中"
    )
    #expect(
      AccessibilityFormatter.connectionStatusValue(
        isActiveProfile: false,
        isConnected: true,
        isConnecting: false,
        locale: "zh-Hans"
      ) == "未激活"
    )

    #expect(
      AccessibilityFormatter.ptSafetyValue(isConnected: true, isPTSafe: true, locale: "zh-Hans")
        == "PT 合规保护"
    )
    #expect(
      AccessibilityFormatter.ptSafetyValue(isConnected: false, isPTSafe: nil, locale: "zh-Hans")
        == "未连接"
    )

    #expect(
      AccessibilityFormatter.fileSelectionStateValue(
        wantedCount: 2, totalCount: 5, locale: "zh-Hans")
        == "部分选中"
    )
    #expect(
      AccessibilityFormatter.pieceMapLabel(
        pieceCount: 128,
        completionFraction: 0.5,
        locale: "zh-Hans"
      ) == "分块可用性分布图，共 128 个分块，已下载 50.0%"
    )
    #expect(
      AccessibilityFormatter.trackerErrorDotLabel(errorCount: 3, locale: "zh-Hans")
        == "3 个种子存在 Tracker 错误"
    )

    #expect(
      AccessibilityFormatter.torrentPauseResumeLabel(
        isPaused: true,
        torrentName: "Ubuntu.iso",
        locale: "es"
      ) == "Reanudar Ubuntu.iso"
    )
    #expect(
      AccessibilityFormatter.torrentPauseResumeLabel(
        isPaused: false,
        torrentName: "Ubuntu.iso",
        locale: "es"
      ) == "Pausar Ubuntu.iso"
    )
    #expect(
      AccessibilityFormatter.progressValue(percentDone: 0.75, locale: "es") == "75.0% completado"
    )
    #expect(
      AccessibilityFormatter.connectionStatusValue(
        isActiveProfile: true,
        isConnected: true,
        isConnecting: false,
        locale: "es"
      ) == "Conectado"
    )
    #expect(
      AccessibilityFormatter.connectionStatusValue(
        isActiveProfile: true,
        isConnected: false,
        isConnecting: true,
        locale: "es"
      ) == "Conectando"
    )
    #expect(
      AccessibilityFormatter.connectionStatusValue(
        isActiveProfile: false,
        isConnected: true,
        isConnecting: false,
        locale: "es"
      ) == "Inactivo"
    )
    #expect(
      AccessibilityFormatter.ptSafetyValue(isConnected: true, isPTSafe: true, locale: "es")
        == "PT Seguro"
    )
    #expect(
      AccessibilityFormatter.ptSafetyValue(isConnected: false, isPTSafe: nil, locale: "es")
        == "No conectado"
    )
    #expect(
      AccessibilityFormatter.fileSelectionStateValue(wantedCount: 2, totalCount: 5, locale: "es")
        == "Parcialmente seleccionado"
    )
    #expect(
      AccessibilityFormatter.pieceMapLabel(
        pieceCount: 128,
        completionFraction: 0.5,
        locale: "es"
      ) == "Mapa de disponibilidad de piezas, 128 piezas, 50.0% descargado"
    )
    #expect(
      AccessibilityFormatter.trackerErrorDotLabel(errorCount: 3, locale: "es")
        == "3 torrents con errores del tracker"
    )
  }

  @Test("TorrentTableCellPresentation.errorTooltip redacts passkeys")
  func errorTooltipRedactsPasskey() {
    let torrent = Torrent(
      id: 99,
      name: "Secret Release",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 2,
      errorString:
        "Could not connect to https://tracker.example.com/announce?passkey=supersecret99",
      downloadDir: "/tmp",
      addedDate: 1_700_000_000,
      trackerStats: [],
      files: [],
      fileStats: [],
      labels: []
    )

    let tooltip = TorrentTableCellPresentation.errorTooltip(for: torrent) ?? ""
    #expect(!tooltip.contains("supersecret99"))
    #expect(tooltip.contains("passkey=REDACTED"))
  }
}
