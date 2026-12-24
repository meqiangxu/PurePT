import Foundation
import PurePTCore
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
      #expect(
        entry.extractionState != "manual",
        Comment(
          rawValue: "Key '\(key)' must omit extractionState 'manual' so Xcode 26 / Swift 6.4+ "
            + "swiftbuild xcstringstool symbol generation does not fail on punctuation or "
            + "case-colliding keys."
        )
      )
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

  @Test("L10n.catalogURL locates SwiftPM sibling PurePT_PurePTCore.bundle next to .xctest")
  func catalogURLFindsSwiftPMSiblingBundle() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-swiftpm-layout-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let xctestDir = tempRoot.appendingPathComponent("PurePTPackageTests.xctest")
    let siblingResourceBundle = tempRoot.appendingPathComponent("PurePT_PurePTCore.bundle")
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
      id: TorrentID("t99"),
      transmissionID: 99,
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

  @Test("No SwiftUI Text/Label/Button/Toggle/Section string concatenation bypasses")
  func noSwiftUIStringConcatenationBypasses() throws {
    let files = try Self.purePTSourceFiles()
    #expect(!files.isEmpty)

    var violations: [String] = []
    for fileURL in files {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let stripped = SwiftLocalizationScanner.stripComments(from: content)
      let found = SwiftLocalizationScanner.findSwiftUIStringConcatenationBypasses(
        in: stripped,
        fileName: fileURL.lastPathComponent
      )
      violations.append(contentsOf: found)
    }

    #expect(
      violations.isEmpty,
      Comment(
        rawValue: "Found SwiftUI localization bypasses:\n\(violations.joined(separator: "\n"))")
    )
  }

  @Test("Every static L10n.string and L10n.format key exists in Localizable.xcstrings")
  func allStaticL10nKeysExistInCatalog() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)
    let files = try Self.purePTSourceFiles()

    var extractedKeys: Set<String> = []
    var missing: [String] = []
    for fileURL in files {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let stripped = SwiftLocalizationScanner.stripComments(from: content)
      let keys = SwiftLocalizationScanner.extractStaticL10nKeys(in: stripped)
      for key in keys {
        extractedKeys.insert(key)
        if catalog.strings[key] == nil {
          missing.append("\(fileURL.lastPathComponent): \(key)")
        }
      }
    }

    #expect(extractedKeys.count >= 500)
    #expect(
      missing.isEmpty,
      Comment(
        rawValue: "Missing keys in Localizable.xcstrings:\n\(missing.joined(separator: "\n"))")
    )
  }

  @Test("Every static SwiftUI Text, Button, and Picker literal key exists in Localizable.xcstrings")
  func allSwiftUILiteralKeysExistInCatalog() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)
    let files = try Self.purePTSourceFiles()

    var extractedKeys: Set<String> = []
    var missing: [String] = []
    for fileURL in files {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let stripped = SwiftLocalizationScanner.stripComments(from: content)
      let keys = SwiftLocalizationScanner.extractSwiftUILiteralKeys(in: stripped)
      for key in keys {
        extractedKeys.insert(key)
        if catalog.strings[key] == nil {
          missing.append("\(fileURL.lastPathComponent): \(key)")
        }
      }
    }

    #expect(!extractedKeys.isEmpty)
    #expect(
      missing.isEmpty,
      Comment(
        rawValue:
          "Missing SwiftUI literal keys in catalog:\n\(missing.joined(separator: "\n"))"
      )
    )
  }

  @Test("Issue #109 multiline UI keys and newly added UI keys translate in es and zh-Hans")
  func issue109UIKeysTranslated() throws {
    let url = try #require(L10n.catalogURL())
    let catalog = try StringCatalog.load(from: url)

    let keys = [
      "PT-Safe Privacy Guarantee: Server hosts, IPs, credentials, local paths, "
        + "torrent names, and tracker URLs are never included.",
      "Existing Keychain password could not be loaded. Save preserves it unless cleared.",
      "Map remote daemon paths (e.g. /volume1/Media) to local SMB/NFS mounts "
        + "(e.g. /Volumes/Media) to enable Open in IINA, Default App, and Reveal in Finder.",
      "Both paths must be absolute POSIX paths starting with / and cannot contain '..'.",
      "Automatically sends session-set on connect to disable DHT, PEX, and LPD for "
        + "full compliance with NexusPHP, Gazelle, and UNIT3D private trackers.",
      "Master switch for tracking per-torrent seeding time and warning before pausing "
        + "or removing torrents under default or per-tracker H&R rules.",
      "When off, pausing an H&R-protected torrent proceeds immediately with an "
        + "amber warning toast.",
      "No tracker overrides yet. Add a tracker host below to enforce stricter hours "
        + "(e.g. 120h / 168h) or exempt a no-H&R tracker.",
      "Set at least a minimum seeding duration or a target share ratio, or uncheck to "
        + "exempt this tracker.",
      "Automatically detects newly downloaded .torrent files without re-importing "
        + "existing files in the folder.",
      "Private trackers require DHT, PEX, and LPD disabled to protect passkeys and prevent "
        + "tracker bans.",
      "PurePT communicates with transmission-daemon on 127.0.0.1:9091 for 100% "
        + "tracker whitelist compliance. Run this in Terminal:",
      "Setup Wizard",
      "Cumulative across all daemon sessions",
      "Since last daemon launch",
      "Temporarily cap global speeds during calls or gaming without pausing active seeding.",
      "Connect to a Transmission daemon to view and configure global speed limits and "
        + "scheduled Turtle Mode.",
    ]

    for key in keys {
      let en = catalog.localizedString(forKey: key, locale: "en")
      let es = try #require(catalog.localizedString(forKey: key, locale: "es"))
      let zh = try #require(catalog.localizedString(forKey: key, locale: "zh-Hans"))
      #expect(en == key)
      #expect(!es.isEmpty && es != en)
      #expect(!zh.isEmpty && zh != en)
    }
  }

  @Test("TransmissionRPCClient validation and network errors localize across languages")
  func rpcErrorsLocalizeAcrossLanguages() async {
    L10n.withLanguageMode(.english) {
      do {
        try TransmissionRPCClient.validateSessionUpdate(SessionUpdate(speedLimitDown: -1))
        Issue.record("Expected invalidArgument error")
      } catch let error as TransmissionRPCError {
        #expect(error == .invalidArgument("Download speed limit cannot be negative."))
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }

    L10n.withLanguageMode(.spanish) {
      do {
        try TransmissionRPCClient.validateTorrentBandwidthUpdate(
          TorrentBandwidthUpdate(downloadLimit: -1)
        )
        Issue.record("Expected invalidArgument error")
      } catch let error as TransmissionRPCError {
        #expect(
          error == .invalidArgument("El límite de descarga no puede ser negativo.")
        )
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      do {
        try TransmissionRPCClient.validateTorrentTrackerUpdate(
          TorrentTrackerUpdate(trackerAdd: [])
        )
        Issue.record("Expected invalidArgument error")
      } catch let error as TransmissionRPCError {
        #expect(error == .invalidArgument("要添加的 Tracker 列表不能为空。"))
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }

    let timeoutClient = TransmissionRPCClient(
      profile: ServerProfile(name: "Local", host: "127.0.0.1", port: 9091),
      transport: LocalizationMockRPCTransport(error: URLError(.timedOut))
    )
    await L10n.withLanguageMode(.simplifiedChinese) {
      do {
        _ = try await timeoutClient.getSession()
        Issue.record("Expected networkError")
      } catch let error as TransmissionRPCError {
        guard case .networkError(let message) = error else {
          Issue.record("Expected networkError, got \(error)")
          return
        }
        #expect(message.contains("超时"))
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }

    let offlineClient = TransmissionRPCClient(
      profile: ServerProfile(name: "Local", host: "127.0.0.1", port: 9091),
      transport: LocalizationMockRPCTransport(error: URLError(.notConnectedToInternet))
    )
    await L10n.withLanguageMode(.spanish) {
      do {
        _ = try await offlineClient.getSession()
        Issue.record("Expected networkError")
      } catch let error as TransmissionRPCError {
        #expect(error == .networkError("La red parece estar sin conexión."))
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }
  }

  @Test("NotificationEventTracker, DaemonManager, and AppState notices localize")
  @MainActor
  func runtimeNoticesLocalize() async throws {
    let failingStat = TrackerStat(
      id: 1,
      announce: "https://tracker.example.com/announce",
      host: "tracker.example.com",
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "",
      hasAnnounced: true
    )
    let torrent = Torrent(
      id: TorrentID("1111111111111111111111111111111111111111"),
      transmissionID: 1,
      name: "Ubuntu.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: -1,
      error: 2,
      errorString: "",
      downloadDir: "/tmp",
      addedDate: 1_700_000_000,
      trackerStats: [failingStat],
      files: [],
      fileStats: [],
      labels: []
    )

    let esTrackerMsg = L10n.withLanguageMode(.spanish) {
      NotificationEventTracker.trackerErrorMessage(for: torrent)
    }
    #expect(esTrackerMsg == "Falló el anuncio al tracker (tracker.example.com)")

    let zhTrackerMsg = L10n.withLanguageMode(.simplifiedChinese) {
      NotificationEventTracker.trackerErrorMessage(for: torrent)
    }
    #expect(zhTrackerMsg == "Tracker 汇报失败（tracker.example.com）")

    let brewKey = "Homebrew (brew) was not found in /opt/homebrew/bin or /usr/local/bin."
    let zhBrewMsg = L10n.withLanguageMode(.simplifiedChinese) { L10n.string(brewKey) }
    #expect(zhBrewMsg == "未在 /opt/homebrew/bin 或 /usr/local/bin 中找到 Homebrew (brew)。")
    let esBrewMsg = L10n.withLanguageMode(.spanish) { L10n.string(brewKey) }
    #expect(
      esBrewMsg == "No se encontró Homebrew (brew) en /opt/homebrew/bin ni en /usr/local/bin.")

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue109-l10n")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: LocalizationMockRPCTransport(error: nil),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: FailingDeleteCredentialStore()
    )

    L10n.withLanguageMode(.simplifiedChinese) {
      _ = appState.clearStoredPassword(for: profile.id)
    }
    #expect(appState.actionNotice?.message.hasPrefix("无法从钥匙串清除 RPC 密码：") == true)

    let secondTorrent = Torrent(
      id: TorrentID("2222222222222222222222222222222222222222"),
      transmissionID: 2,
      name: "Debian.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/tmp",
      addedDate: 1_700_000_000,
      trackerStats: [],
      files: [],
      fileStats: [],
      labels: []
    )

    appState.torrents = [torrent, secondTorrent]
    await L10n.withLanguageMode(.simplifiedChinese) {
      await appState.addLabels(["4K"], to: [torrent])
    }
    #expect(appState.actionNotice?.message == "已为 Ubuntu.iso 添加标签 4K")

    await L10n.withLanguageMode(.spanish) {
      await appState.addLabels(["4K"], to: [torrent, secondTorrent])
    }
    #expect(appState.actionNotice?.message == "Se agregó la etiqueta 4K a 2 torrents")

    let labeledTorrent = Torrent(
      id: TorrentID("1111111111111111111111111111111111111111"),
      transmissionID: 1,
      name: "Ubuntu.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/tmp",
      addedDate: 1_700_000_000,
      trackerStats: [],
      files: [],
      fileStats: [],
      labels: ["4K"]
    )
    appState.torrents = [labeledTorrent]
    await L10n.withLanguageMode(.simplifiedChinese) {
      await appState.removeLabel("4K", from: [labeledTorrent])
    }
    #expect(appState.actionNotice?.message == "已从 Ubuntu.iso 移除标签 4K")
  }

  private static func purePTSourceFiles() throws -> [URL] {
    let sourcesDir = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Sources")
    let enumerator = FileManager.default.enumerator(
      at: sourcesDir,
      includingPropertiesForKeys: [.isRegularFileKey],
      options: [.skipsHiddenFiles]
    )
    var files: [URL] = []
    while let url = enumerator?.nextObject() as? URL {
      if url.pathExtension == "swift" {
        files.append(url)
      }
    }
    return files.sorted { $0.path < $1.path }
  }
}

private struct FailingDeleteCredentialStore: CredentialStoring {
  func loadPassword(for profileID: UUID) throws -> String? { nil }
  func savePassword(_ password: String, for profileID: UUID) throws {}
  func deletePassword(for profileID: UUID) throws {
    throw KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
  }
}

private final class LocalizationMockRPCTransport: RPCTransport, @unchecked Sendable {
  private let error: Error?

  init(error: Error?) {
    self.error = error
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let error {
      throw error
    }
    guard
      let url = request.url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc"),
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    let data = Data(#"{"result":"success","arguments":{}}"#.utf8)
    return (data, response)
  }
}

private enum SwiftLocalizationScanner {
  static func stripComments(from source: String) -> String {
    let chars = Array(source)
    var result: [Character] = []
    result.reserveCapacity(chars.count)

    var i = 0
    var inString = false
    var escaped = false

    while i < chars.count {
      let c = chars[i]
      if inString {
        result.append(c)
        if escaped {
          escaped = false
        } else if c == "\\" {
          escaped = true
        } else if c == "\"" {
          inString = false
        }
        i += 1
        continue
      }

      if c == "\"" {
        inString = true
        result.append(c)
        i += 1
        continue
      }

      if c == "/", i + 1 < chars.count {
        if chars[i + 1] == "/" {
          i += 2
          while i < chars.count, chars[i] != "\n" {
            i += 1
          }
          continue
        }
        if chars[i + 1] == "*" {
          i += 2
          var depth = 1
          while i < chars.count, depth > 0 {
            if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" {
              depth += 1
              i += 2
            } else if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" {
              depth -= 1
              i += 2
            } else {
              if chars[i] == "\n" {
                result.append("\n")
              }
              i += 1
            }
          }
          continue
        }
      }

      result.append(c)
      i += 1
    }

    return String(result)
  }

  static func findSwiftUIStringConcatenationBypasses(
    in source: String,
    fileName: String
  ) -> [String] {
    let targets = ["Text(", "Label(", "Button(", "Toggle(", "Section("]
    let chars = Array(source)
    var violations: [String] = []
    var i = 0
    var inString = false
    var escaped = false

    while i < chars.count {
      let c = chars[i]
      if inString {
        if escaped {
          escaped = false
        } else if c == "\\" {
          escaped = true
        } else if c == "\"" {
          inString = false
        }
        i += 1
        continue
      }

      if c == "\"" {
        inString = true
        i += 1
        continue
      }

      var matchedTarget: String?
      for target in targets {
        let targetChars = Array(target)
        if i + targetChars.count <= chars.count,
          Array(chars[i..<(i + targetChars.count)]) == targetChars
        {
          if i == 0 || (!chars[i - 1].isLetter && !chars[i - 1].isNumber && chars[i - 1] != "_") {
            matchedTarget = target
            break
          }
        }
      }

      if let target = matchedTarget {
        let argStart = i + target.count
        if let firstArg = extractFirstArgument(chars: chars, from: argStart) {
          if isPureStringLiteralConcatenation(firstArg) {
            let line = source[..<source.index(source.startIndex, offsetBy: i)]
              .reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            violations.append("\(fileName):\(line) \(target)...)")
          }
        }
        i = argStart
        continue
      }

      i += 1
    }

    return violations
  }

  static func extractStaticL10nKeys(in source: String) -> [String] {
    let targets = ["L10n.string(", "L10n.format("]
    let chars = Array(source)
    var keys: [String] = []
    var i = 0
    var inString = false
    var escaped = false

    while i < chars.count {
      let c = chars[i]
      if inString {
        if escaped {
          escaped = false
        } else if c == "\\" {
          escaped = true
        } else if c == "\"" {
          inString = false
        }
        i += 1
        continue
      }

      if c == "\"" {
        inString = true
        i += 1
        continue
      }

      var matchedTarget: String?
      for target in targets {
        let targetChars = Array(target)
        if i + targetChars.count <= chars.count,
          Array(chars[i..<(i + targetChars.count)]) == targetChars
        {
          matchedTarget = target
          break
        }
      }

      if let target = matchedTarget {
        let argStart = i + target.count
        if let firstArg = extractFirstArgument(chars: chars, from: argStart),
          let decoded = decodeStaticStringExpression(firstArg)
        {
          keys.append(decoded)
        }
        i = argStart
        continue
      }

      i += 1
    }

    return keys
  }

  static func extractSwiftUILiteralKeys(in source: String) -> [String] {
    let targets = ["Text(", "Button(", "Picker("]
    let nonTranslatableBadges: Set<String> = ["KB/s", "ENC", "uTP", "R"]
    let chars = Array(source)
    var keys: [String] = []
    var i = 0
    var inString = false
    var escaped = false

    while i < chars.count {
      let c = chars[i]
      if inString {
        if escaped {
          escaped = false
        } else if c == "\\" {
          escaped = true
        } else if c == "\"" {
          inString = false
        }
        i += 1
        continue
      }

      if c == "\"" {
        inString = true
        i += 1
        continue
      }

      var matchedTarget: String?
      let isWordBoundary =
        i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_")
      if isWordBoundary {
        for target in targets {
          let targetChars = Array(target)
          if i + targetChars.count <= chars.count,
            Array(chars[i..<(i + targetChars.count)]) == targetChars
          {
            matchedTarget = target
            break
          }
        }
      }

      if let target = matchedTarget {
        let argStart = i + target.count
        if let firstArg = extractFirstArgument(chars: chars, from: argStart),
          !firstArg.hasPrefix("verbatim:"),
          !firstArg.contains("\\("),
          let decoded = decodeStaticStringExpression(firstArg),
          !decoded.isEmpty,
          decoded.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }),
          !decoded.hasPrefix("http://"),
          !decoded.hasPrefix("https://"),
          !decoded.hasPrefix("/"),
          !nonTranslatableBadges.contains(decoded)
        {
          keys.append(decoded)
        }
        i = argStart
        continue
      }

      i += 1
    }

    return keys
  }

  private static func extractFirstArgument(chars: [Character], from start: Int) -> String? {
    var i = start
    var parenDepth = 0
    var bracketDepth = 0
    var braceDepth = 0
    var inString = false
    var escaped = false
    var collected: [Character] = []

    while i < chars.count {
      let c = chars[i]
      if inString {
        collected.append(c)
        if escaped {
          escaped = false
        } else if c == "\\" {
          escaped = true
        } else if c == "\"" {
          inString = false
        }
        i += 1
        continue
      }

      if c == "\"" {
        inString = true
        collected.append(c)
        i += 1
        continue
      }

      if c == "(" {
        parenDepth += 1
      } else if c == ")" {
        if parenDepth == 0 && bracketDepth == 0 && braceDepth == 0 {
          return String(collected).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        parenDepth -= 1
      } else if c == "[" {
        bracketDepth += 1
      } else if c == "]" {
        bracketDepth -= 1
      } else if c == "{" {
        braceDepth += 1
      } else if c == "}" {
        braceDepth -= 1
      } else if c == "," && parenDepth == 0 && bracketDepth == 0 && braceDepth == 0 {
        return String(collected).trimmingCharacters(in: .whitespacesAndNewlines)
      }

      collected.append(c)
      i += 1
    }

    return nil
  }

  private static func isPureStringLiteralConcatenation(_ expr: String) -> Bool {
    guard let parts = parseStringLiteralConcatenationParts(expr) else {
      return false
    }
    return parts.count >= 2
  }

  private static func decodeStaticStringExpression(_ expr: String) -> String? {
    guard let parts = parseStringLiteralConcatenationParts(expr), !parts.isEmpty else {
      return nil
    }
    return parts.joined()
  }

  private static func parseStringLiteralConcatenationParts(_ expr: String) -> [String]? {
    let chars = Array(expr.trimmingCharacters(in: .whitespacesAndNewlines))
    var i = 0
    var parts: [String] = []

    while i < chars.count {
      while i < chars.count, chars[i].isWhitespace {
        i += 1
      }
      guard i < chars.count, chars[i] == "\"" else {
        return nil
      }
      // Exclude multiline string literals """..."""
      if i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
        return nil
      }
      i += 1
      var current: [Character] = []
      var closed = false
      while i < chars.count {
        let c = chars[i]
        if c == "\\" {
          guard i + 1 < chars.count else { return nil }
          let next = chars[i + 1]
          if next == "(" {
            return nil
          }
          switch next {
          case "\"": current.append("\"")
          case "\\": current.append("\\")
          case "n": current.append("\n")
          case "r": current.append("\r")
          case "t": current.append("\t")
          default:
            return nil
          }
          i += 2
          continue
        }
        if c == "\"" {
          closed = true
          i += 1
          break
        }
        current.append(c)
        i += 1
      }
      guard closed else { return nil }
      parts.append(String(current))

      while i < chars.count, chars[i].isWhitespace {
        i += 1
      }
      if i == chars.count {
        break
      }
      guard chars[i] == "+" else {
        return nil
      }
      i += 1
    }

    return parts
  }
}
