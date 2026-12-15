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
      "import WidgetKit",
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

  @Test("Sources/PurePTCore contains zero Bundle.module references")
  func testPurePTCoreHasZeroBundleModuleReferences() throws {
    let coreDir = Self.repoRootURL().appendingPathComponent("Sources/PurePTCore", isDirectory: true)
    let enumerator = try #require(
      FileManager.default.enumerator(
        at: coreDir,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    )

    var scannedCount = 0
    while let fileURL = enumerator.nextObject() as? URL {
      guard fileURL.pathExtension == "swift" else { continue }
      scannedCount += 1
      let contents = try String(contentsOf: fileURL, encoding: .utf8)
      let stripped = Self.stripSwiftComments(contents)
      #expect(
        !stripped.contains("Bundle.module"),
        "Unexpected Bundle.module reference in \(fileURL.path)"
      )
    }

    #expect(scannedCount >= 20)
  }

  private static func stripSwiftComments(_ source: String) -> String {
    var result = ""
    let chars = Array(source)
    var index = 0
    var inString = false

    while index < chars.count {
      let current = chars[index]
      let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil

      if inString {
        result.append(current)
        if current == "\\", let escaped = next {
          result.append(escaped)
          index += 2
          continue
        }
        if current == "\"" {
          inString = false
        }
        index += 1
        continue
      }

      if current == "\"" {
        inString = true
        result.append(current)
        index += 1
        continue
      }

      if current == "/" && next == "/" {
        index += 2
        while index < chars.count && chars[index] != "\n" {
          index += 1
        }
        continue
      }

      if current == "/" && next == "*" {
        index += 2
        while index + 1 < chars.count && !(chars[index] == "*" && chars[index + 1] == "/") {
          if chars[index] == "\n" {
            result.append("\n")
          }
          index += 1
        }
        index += 2
        continue
      }

      result.append(current)
      index += 1
    }

    return result
  }
}
