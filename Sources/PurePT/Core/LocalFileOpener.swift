import AppKit
import Foundation

enum LocalFileOpenError: LocalizedError, Equatable, Sendable {
  case fileNotFound(String)
  case iinaNotInstalled
  case failedToOpenWithDefaultApp(String)
  case failedToOpenInIINA(String)

  var errorDescription: String? {
    switch self {
    case .fileNotFound(let name):
      return L10n.format("File not found locally: %@", name)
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
  func openWithDefaultApp(_ fileURL: URL) -> Result<Void, LocalFileOpenError>
  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError>
  func revealInFinder(_ url: URL) -> Result<Void, LocalFileOpenError>
}

@MainActor
final class SystemLocalFileOpener: LocalFileOpening {
  static let iinaBundleIdentifier = "com.colliderli.iina"

  var isIINAInstalled: Bool {
    iinaApplicationURL() != nil
  }

  func iinaApplicationURL() -> URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.iinaBundleIdentifier)
  }

  func openWithDefaultApp(_ fileURL: URL) -> Result<Void, LocalFileOpenError> {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return .failure(.fileNotFound(fileURL.lastPathComponent))
    }
    if NSWorkspace.shared.open(fileURL) {
      return .success(())
    }
    return .failure(.failedToOpenWithDefaultApp(fileURL.lastPathComponent))
  }

  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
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

  func revealInFinder(_ url: URL) -> Result<Void, LocalFileOpenError> {
    guard FileManager.default.fileExists(atPath: url.path) else {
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

  func openWithDefaultApp(_ fileURL: URL) -> Result<Void, LocalFileOpenError> {
    .success(())
  }

  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    isIINAInstalled ? .success(()) : .failure(.iinaNotInstalled)
  }

  func revealInFinder(_ url: URL) -> Result<Void, LocalFileOpenError> {
    .success(())
  }
}
