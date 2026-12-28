import Foundation
import PurePTCore
import Security
import Testing

@Suite("CorePlatformAdapter & iOS 17+ Compatibility")
struct CorePlatformAdapterTests {
  private static func repoRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  @Test("Platform adapter reports expected values for the active OS")
  func testPlatformAdapterValues() {
    #if os(macOS)
      #expect(CorePlatformAdapter.operatingSystemName == "macOS")
      #expect(CorePlatformAdapter.usesDataProtectionKeychainFlagForAccessGroup)
      #expect(CorePlatformAdapter.defaultLocalDownloadsPath != nil)
      let lockedMessage = CorePlatformAdapter.keychainErrorDescription(
        for: errSecInteractionNotAllowed
      )
      #expect(lockedMessage.contains("macOS login Keychain"))
    #elseif os(iOS)
      #expect(CorePlatformAdapter.operatingSystemName == "iOS")
      #expect(!CorePlatformAdapter.usesDataProtectionKeychainFlagForAccessGroup)
      #expect(CorePlatformAdapter.defaultLocalDownloadsPath == nil)
      #expect(CorePlatformAdapter.entitlementStringArray(forKey: "keychain-access-groups").isEmpty)
      let lockedMessage = CorePlatformAdapter.keychainErrorDescription(
        for: errSecInteractionNotAllowed
      )
      #expect(lockedMessage.contains("Unlock the device"))
    #endif
  }

  @Test("PurePTBuildInfo trusts com.purept.ios bundle identifier")
  func testIOSBundleIdentifierVersionResolution() {
    #expect(PurePTBuildInfo.knownBundleIdentifiers.contains("com.purept.ios"))
    let resolved = PurePTBuildInfo.resolveVersion(
      bundleIdentifier: "com.purept.ios",
      infoDictionary: ["CFBundleShortVersionString": "1.0.0"]
    )
    #expect(resolved == "1.0.0")
  }

  @Test("DiagnosticsBuilder preserves macOS output and formats iOS platform label")
  func testDiagnosticsPlatformFormatting() {
    let iOSInput = DiagnosticsInput(
      appVersion: "1.0.0",
      appBuildNumber: "1",
      environment: DiagnosticsEnvironment(
        macOSVersion: "17.5",
        cpuArchitecture: "arm64",
        language: "en",
        osName: "iOS"
      ),
      profileKind: .remote,
      engineKind: .transmission,
      connectionKind: .connected,
      daemonVersion: "4.0.6",
      rpcVersion: 17,
      ptSafeModeEnabled: true,
      isDaemonPTSafe: true,
      appearanceLabel: "System",
      viewModeLabel: "List",
      lastErrorCategory: .none
    )
    let iOSDiagnostics = DiagnosticsBuilder.build(from: iOSInput)
    #expect(iOSDiagnostics.macOSFieldValue == "iOS 17.5 (arm64)")
    #expect(iOSDiagnostics.formattedSummary.contains("Platform: iOS 17.5 (arm64)"))

    let macInput = DiagnosticsInput(
      appVersion: "2.3.0",
      appBuildNumber: "10",
      environment: DiagnosticsEnvironment(
        macOSVersion: "15.2",
        cpuArchitecture: "arm64",
        language: "en",
        osName: "macOS"
      ),
      profileKind: .local,
      engineKind: .transmission,
      connectionKind: .connected,
      daemonVersion: "4.0.6",
      rpcVersion: 17,
      ptSafeModeEnabled: true,
      isDaemonPTSafe: true,
      appearanceLabel: "System",
      viewModeLabel: "Cards",
      lastErrorCategory: .none
    )
    let macDiagnostics = DiagnosticsBuilder.build(from: macInput)
    #expect(macDiagnostics.macOSFieldValue == "macOS 15.2 (arm64)")
    #expect(macDiagnostics.formattedSummary.contains("macOS: macOS 15.2 (arm64)"))
  }

  @Test("iOS/PurePTMobile contains zero forbidden desktop imports")
  func testIOSAppHasZeroForbiddenDesktopImports() throws {
    let mobileDir = Self.repoRootURL().appendingPathComponent("iOS/PurePTMobile", isDirectory: true)
    guard FileManager.default.fileExists(atPath: mobileDir.path) else {
      Issue.record("Expected iOS/PurePTMobile directory at \(mobileDir.path)")
      return
    }
    let enumerator = try #require(
      FileManager.default.enumerator(
        at: mobileDir,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    )
    let forbiddenImports = [
      "import AppKit",
      "import Sparkle",
      "import ServiceManagement",
      "import Cocoa",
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
    #expect(scannedCount >= 4)
  }
}
