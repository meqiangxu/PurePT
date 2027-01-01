import Foundation

/// Canonical semantic version metadata shared across PurePT binaries and tools.
public enum PurePTBuildInfo: Sendable {
  /// Default semantic version for standalone source builds without embedded bundle metadata.
  ///
  /// Packaged `PurePT.app`, `purept`, and `purept-mcp` binaries derive their active version from
  /// `Info.plist` (or embedded `__TEXT,__info_plist`) written by `Scripts/bundle_app.sh`.
  /// Standalone `swift build` binaries without trusted PurePT bundle metadata fall back to this
  /// value.
  public static let defaultVersion = "2.6.0"

  /// Bundle identifiers trusted to supply PurePT version metadata via `Info.plist`.
  public static let knownBundleIdentifiers: Set<String> = [
    "com.purept.app",
    "com.purept.app.cli",
    "com.purept.app.mcp",
    "com.purept.app.widget",
    "com.purept.ios",
  ]

  /// Canonical semantic version string for the current PurePT app or helper binary.
  public static var version: String {
    resolveVersion()
  }

  /// Resolves the semantic version from trusted PurePT bundle metadata.
  ///
  /// Returns ``defaultVersion`` for standalone source builds, unknown or missing bundle
  /// identifiers, or invalid version strings.
  public static func resolveVersion(
    bundleIdentifier: String? = Bundle.main.bundleIdentifier,
    infoDictionary: [String: Any]? = Bundle.main.infoDictionary
  ) -> String {
    guard
      let bundleIdentifier,
      knownBundleIdentifiers.contains(bundleIdentifier),
      let rawVersion = infoDictionary?["CFBundleShortVersionString"] as? String
    else {
      return defaultVersion
    }
    let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    // The update checker also accepts two-part versions. Bundles require a patch number.
    let core = trimmed.prefix { $0 != "-" && $0 != "+" }
    guard
      core.split(separator: ".").count == 3,
      !trimmed.hasPrefix("v"),
      !trimmed.hasPrefix("V"),
      SemanticVersion(trimmed) != nil
    else {
      return defaultVersion
    }
    return trimmed
  }
}
