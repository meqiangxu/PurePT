import AppKit
import Foundation
import PurePTCore
import UniformTypeIdentifiers

enum LocalFileOpenError: LocalizedError, Equatable, Sendable {
  case fileNotFound(String)
  case unsafeExecutableBlocked(String)
  case iinaNotInstalled
  case failedToOpenWithDefaultApp(String)
  case failedToOpenInIINA(String)

  var errorDescription: String? {
    switch self {
    case .fileNotFound(let name):
      return L10n.format("File not found locally: %@", name)
    case .unsafeExecutableBlocked(let name):
      return L10n.format(
        "Blocked opening executable or script \"%@\" for safety. Use Reveal in Finder to "
          + "inspect it first.",
        name
      )
    case .iinaNotInstalled:
      return L10n.string("IINA is not installed on this Mac.")
    case .failedToOpenWithDefaultApp(let name):
      return L10n.format("Could not open %@ with the default app.", name)
    case .failedToOpenInIINA(let detail):
      return L10n.format("Could not open in IINA: %@", detail)
    }
  }
}

@MainActor
protocol LocalFileOpening: AnyObject {
  var isIINAInstalled: Bool { get }
  func iinaApplicationURL() -> URL?
  func openWithDefaultApp(_ fileURL: URL) async -> Result<Void, LocalFileOpenError>
  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError>
  func revealInFinder(_ url: URL) async -> Result<Void, LocalFileOpenError>
}

@MainActor
final class SystemLocalFileOpener: LocalFileOpening {
  static let iinaBundleIdentifier = "com.colliderli.iina"
  static let iinaCacheTTL: TimeInterval = 60
  nonisolated static let blockedExecutableExtensions: Set<String> = [
    "app", "command", "terminal", "term", "tool", "pkg", "mpkg", "workflow", "action",
    "scpt", "scptd", "applescript", "sh", "bash", "zsh", "csh", "ksh", "fish", "jar",
    "jnlp", "inetloc", "fileloc", "mobileconfig", "prefpane", "saver", "service", "xpc",
    "kext", "plugin", "bundle", "appex",
  ]

  private let nowProvider: () -> Date
  private let urlResolver: () -> URL?
  private let workspaceOpener: (URL) -> Bool
  private var cachedIINAURL: URL?
  private var iinaCacheTimestamp: Date?

  init(
    nowProvider: @escaping () -> Date = Date.init,
    urlResolver: @escaping () -> URL? = {
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: iinaBundleIdentifier)
    },
    workspaceOpener: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }
  ) {
    self.nowProvider = nowProvider
    self.urlResolver = urlResolver
    self.workspaceOpener = workspaceOpener
  }

  var isIINAInstalled: Bool {
    iinaApplicationURL() != nil
  }

  func invalidateIINACache() {
    cachedIINAURL = nil
    iinaCacheTimestamp = nil
  }

  func iinaApplicationURL() -> URL? {
    let now = nowProvider()
    if let timestamp = iinaCacheTimestamp,
      now.timeIntervalSince(timestamp) < Self.iinaCacheTTL
    {
      return cachedIINAURL
    }
    let resolved = urlResolver()
    cachedIINAURL = resolved
    iinaCacheTimestamp = now
    return resolved
  }

  private static func fileExistsOffMainActor(_ path: String) async -> Bool {
    await Task.detached(priority: .userInitiated) {
      FileManager.default.fileExists(atPath: path)
    }.value
  }

  private static func isBlockedExecutableOffMainActor(_ fileURL: URL) async -> Bool {
    await Task.detached(priority: .userInitiated) {
      isBlockedExecutable(fileURL)
    }.value
  }

  nonisolated static func isBlockedExecutable(_ fileURL: URL) -> Bool {
    if blockedExecutableExtensions.contains(fileURL.pathExtension.lowercased()) {
      return true
    }

    do {
      let linkValues = try fileURL.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
      if linkValues.isAliasFile == true && linkValues.isSymbolicLink != true {
        return true
      }
    } catch {
      return true
    }

    let resolvedURL = fileURL.resolvingSymlinksInPath()
    if blockedExecutableExtensions.contains(resolvedURL.pathExtension.lowercased()) {
      return true
    }

    let values: URLResourceValues
    do {
      values = try resolvedURL.resourceValues(
        forKeys: [.isApplicationKey, .isAliasFileKey, .contentTypeKey]
      )
    } catch {
      return true
    }

    if values.isApplication == true || values.isAliasFile == true {
      return true
    }

    if let contentType = values.contentType {
      let blockedTypes: [UTType] = [
        .application,
        .executable,
        .unixExecutable,
        .script,
        .shellScript,
        .appleScript,
        .osaScript,
        .osaScriptBundle,
      ]
      if blockedTypes.contains(where: { contentType.conforms(to: $0) }) {
        return true
      }
    }

    return false
  }

  func openWithDefaultApp(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    guard await Self.fileExistsOffMainActor(fileURL.path) else {
      return .failure(.fileNotFound(fileURL.lastPathComponent))
    }
    if await Self.isBlockedExecutableOffMainActor(fileURL) {
      return .failure(.unsafeExecutableBlocked(fileURL.lastPathComponent))
    }
    if workspaceOpener(fileURL) {
      return .success(())
    }
    return .failure(.failedToOpenWithDefaultApp(fileURL.lastPathComponent))
  }

  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    guard await Self.fileExistsOffMainActor(fileURL.path) else {
      return .failure(.fileNotFound(fileURL.lastPathComponent))
    }
    guard let iinaURL = iinaApplicationURL() else {
      return .failure(.iinaNotInstalled)
    }
    do {
      try await NSWorkspace.shared.open(
        [fileURL],
        withApplicationAt: iinaURL,
        configuration: NSWorkspace.OpenConfiguration()
      )
      return .success(())
    } catch {
      return .failure(.failedToOpenInIINA(error.localizedDescription))
    }
  }

  func revealInFinder(_ url: URL) async -> Result<Void, LocalFileOpenError> {
    guard await Self.fileExistsOffMainActor(url.path) else {
      return .failure(.fileNotFound(url.lastPathComponent))
    }
    NSWorkspace.shared.activateFileViewerSelecting([url])
    return .success(())
  }
}

@MainActor
final class NoopLocalFileOpener: LocalFileOpening {
  var isIINAInstalled: Bool

  init(isIINAInstalled: Bool = false) {
    self.isIINAInstalled = isIINAInstalled
  }

  func iinaApplicationURL() -> URL? {
    isIINAInstalled ? URL(fileURLWithPath: "/Applications/IINA.app") : nil
  }

  func openWithDefaultApp(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    .success(())
  }

  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    isIINAInstalled ? .success(()) : .failure(.iinaNotInstalled)
  }

  func revealInFinder(_ url: URL) async -> Result<Void, LocalFileOpenError> {
    .success(())
  }
}
