import Foundation
import PurePTCore
import Testing

@Suite("PurePTCore Module Boundaries & Resources")
struct PurePTCoreBoundaryTests {
  private static func repoRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  @Test("Sources/PurePTCore contains zero GUI or macOS-only AppIntents/Sparkle imports")
  func testPurePTCoreHasZeroForbiddenImports() throws {
    let coreDir = Self.repoRootURL().appendingPathComponent("Sources/PurePTCore", isDirectory: true)
    let fileManager = FileManager.default
    let enumerator = try #require(
      fileManager.enumerator(
        at: coreDir,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    )

    let forbiddenImports = [
      "import AppKit",
      "import SwiftUI",
      "import Sparkle",
      "import ServiceManagement",
      "import UserNotifications",
      "import AppIntents",
    ]

    var scannedCount = 0
    while let fileURL = enumerator.nextObject() as? URL {
      guard fileURL.pathExtension == "swift" else { continue }
      scannedCount += 1
      let contents = try String(contentsOf: fileURL, encoding: .utf8)
      for line in contents.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for forbidden in forbiddenImports {
          #expect(
            !trimmed.hasPrefix(forbidden),
            "Unexpected \(forbidden) in \(fileURL.path)"
          )
        }
      }
    }

    #expect(scannedCount >= 20)
  }

  @Test("L10n catalog and TrackerErrorDictionary resolve inside PurePTCore without PurePT")
  func testResourcesAndLocalizationResolveInPurePTCore() async {
    let catalogURL = L10n.catalogURL()
    #expect(catalogURL != nil)

    let dictURL = TrackerErrorDictionary.dictionaryURL()
    #expect(dictURL != nil)
    #expect(!TrackerErrorDictionary.shared.entries.isEmpty)

    let english = L10n.withLanguageMode(.english) {
      L10n.string("PT Safe")
    }
    let spanish = L10n.withLanguageMode(.spanish) {
      L10n.string("PT Safe")
    }
    let chinese = L10n.withLanguageMode(.simplifiedChinese) {
      L10n.string("PT Safe")
    }

    #expect(!english.isEmpty)
    #expect(!spanish.isEmpty)
    #expect(!chinese.isEmpty)
  }
}
