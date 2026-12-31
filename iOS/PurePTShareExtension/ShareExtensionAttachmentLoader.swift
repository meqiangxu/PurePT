import Foundation
import PurePTCore
import UniformTypeIdentifiers

/// Loads Safari and Files share attachments safely inside the Share Extension memory budget.
@MainActor
enum ShareExtensionAttachmentLoader {
  private static let torrentTypeIdentifier = "org.bittorrent.torrent"
  private nonisolated static let maxTextBytes = 64 * 1024

  static func load(
    from extensionContext: NSExtensionContext?,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) async -> MobileShareLoadBatch {
    guard let items = extensionContext?.inputItems as? [NSExtensionItem], !items.isEmpty else {
      return MobileShareLoadBatch(candidates: [], loadErrors: [])
    }

    var candidates: [MobileSharePayloadCandidate] = []
    var loadErrors: [String] = []

    for item in items {
      if Task.isCancelled {
        return MobileShareLoadBatch(candidates: [], loadErrors: [])
      }
      if let attributed = item.attributedContentText?.string,
        !attributed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        if attributed.utf8.count <= maxTextBytes {
          candidates.append(.text(attributed))
        } else {
          loadErrors.append(textTooLarge)
        }
      }
      guard let attachments = item.attachments else { continue }
      for provider in attachments {
        if Task.isCancelled {
          return MobileShareLoadBatch(candidates: [], loadErrors: [])
        }
        let outcome = await loadProvider(provider, maxTorrentBytes: maxTorrentBytes)
        switch outcome {
        case .loaded(let candidate):
          if case .torrentData(let bytes, let name) = candidate {
            // Stop at the first valid torrent. Never accumulate large attachments or write
            // tracker-bearing data to the extension sandbox, even if the process is killed.
            do {
              _ = try MobileTorrentImporter.parseInput(
                .torrentData(bytes, sourceName: name, temporaryFileURL: nil))
              return MobileShareLoadBatch(candidates: [candidate])
            } catch {
              loadErrors.append(SafetyRedactor.redactError(error))
              continue
            }
          }
          candidates.append(candidate)
        case .failed(let message):
          loadErrors.append(SafetyRedactor.redactForLog(message))
        case .ignored:
          continue
        }
      }
    }

    return MobileShareLoadBatch(candidates: candidates, loadErrors: loadErrors)
  }

  private enum ProviderLoadOutcome: Sendable {
    case loaded(MobileSharePayloadCandidate)
    case failed(String)
    case ignored
  }

  private static func loadProvider(
    _ provider: NSItemProvider,
    maxTorrentBytes: Int
  ) async -> ProviderLoadOutcome {
    if provider.hasItemConformingToTypeIdentifier(torrentTypeIdentifier) {
      let fileResult = await loadFileRepresentation(
        from: provider,
        typeIdentifier: torrentTypeIdentifier,
        maxBytes: maxTorrentBytes
      )
      switch fileResult {
      case .loaded, .failed:
        return fileResult
      case .ignored:
        return await loadDataRepresentation(
          from: provider,
          typeIdentifier: torrentTypeIdentifier,
          suggestedName: provider.suggestedName,
          maxBytes: maxTorrentBytes
        )
      }
    }

    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      let result = await loadFileURLItem(from: provider, maxBytes: maxTorrentBytes)
      if case .loaded = result {
        return result
      }
      if case .failed = result {
        return result
      }
    }

    if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
      let result = await loadURLItem(from: provider, maxBytes: maxTorrentBytes)
      if case .loaded = result {
        return result
      }
      if case .failed = result {
        return result
      }
    }

    if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      let result = await loadTextItem(from: provider)
      if case .loaded = result {
        return result
      }
      if case .failed = result {
        return result
      }
    }

    if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
      let result = await loadFileRepresentation(
        from: provider,
        typeIdentifier: UTType.data.identifier,
        maxBytes: maxTorrentBytes
      )
      if case .loaded = result {
        return result
      }
      return result
    }

    return .ignored
  }

  private nonisolated static func readFile(_ url: URL, maxBytes: Int) -> ProviderLoadOutcome {
    do {
      let bytes = try MobileImportTempFileCleaner.readTorrentData(from: url, maxBytes: maxBytes)
      return .loaded(.torrentData(bytes, suggestedName: url.lastPathComponent))
    } catch {
      return .failed(SafetyRedactor.redactError(error))
    }
  }

  private static func loadFileRepresentation(
    from provider: NSItemProvider,
    typeIdentifier: String,
    maxBytes: Int
  ) async -> ProviderLoadOutcome {
    await withCheckedContinuation { continuation in
      provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
        if let url {
          continuation.resume(returning: readFile(url, maxBytes: maxBytes))
          return
        }
        if let error {
          continuation.resume(returning: .failed(SafetyRedactor.redactError(error)))
        } else {
          continuation.resume(returning: .ignored)
        }
      }
    }
  }

  private static func loadDataRepresentation(
    from provider: NSItemProvider,
    typeIdentifier: String,
    suggestedName: String?,
    maxBytes: Int
  ) async -> ProviderLoadOutcome {
    await withCheckedContinuation { continuation in
      provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
        if let data {
          guard data.count <= maxBytes else {
            continuation.resume(
              returning: .failed(
                MobileShareInputFailure.fileTooLarge(maxBytes: maxBytes).errorDescription ?? ""
              )
            )
            return
          }
          continuation.resume(
            returning: .loaded(.torrentData(data, suggestedName: suggestedName))
          )
          return
        }
        if let error {
          continuation.resume(returning: .failed(SafetyRedactor.redactError(error)))
        } else {
          continuation.resume(returning: .ignored)
        }
      }
    }
  }

  private static func loadFileURLItem(
    from provider: NSItemProvider,
    maxBytes: Int
  ) async -> ProviderLoadOutcome {
    // public.file-url represents a URL. Its file representation can be the URL string.
    if provider.canLoadObject(ofClass: NSURL.self) {
      let result: ProviderLoadOutcome = await withCheckedContinuation { continuation in
        provider.loadObject(ofClass: NSURL.self) { item, _ in
          guard let url = item as? URL, url.isFileURL else {
            continuation.resume(returning: .ignored)
            return
          }
          continuation.resume(returning: readFile(url, maxBytes: maxBytes))
        }
      }
      switch result {
      case .ignored: break
      case .loaded, .failed: return result
      }
    }
    return await loadItemAsURL(
      from: provider,
      typeIdentifier: UTType.fileURL.identifier,
      maxBytes: maxBytes
    )
  }

  private static func loadURLItem(
    from provider: NSItemProvider,
    maxBytes: Int
  ) async -> ProviderLoadOutcome {
    await loadItemAsURL(
      from: provider,
      typeIdentifier: UTType.url.identifier,
      maxBytes: maxBytes
    )
  }

  private static func loadItemAsURL(
    from provider: NSItemProvider,
    typeIdentifier: String,
    maxBytes: Int
  ) async -> ProviderLoadOutcome {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
        let resolvedURL: URL?
        if let url = item as? URL {
          resolvedURL = url
        } else if let nsURL = item as? NSURL {
          resolvedURL = nsURL as URL
        } else if let data = item as? Data,
          let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          let parsed = URL(string: text)
        {
          resolvedURL = parsed
        } else if let text = item as? String,
          let parsed = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        {
          resolvedURL = parsed
        } else {
          resolvedURL = nil
        }

        if let url = resolvedURL {
          if url.isFileURL {
            continuation.resume(returning: readFile(url, maxBytes: maxBytes))
          } else {
            continuation.resume(returning: .loaded(.url(url)))
          }
          return
        }

        if let error {
          continuation.resume(returning: .failed(SafetyRedactor.redactError(error)))
        } else {
          continuation.resume(returning: .ignored)
        }
      }
    }
  }

  private static func loadTextItem(from provider: NSItemProvider) async -> ProviderLoadOutcome {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) {
        item, error in
        let rawText: String?
        if let string = item as? String {
          rawText = string
        } else if let attributed = item as? NSAttributedString {
          rawText = attributed.string
        } else if let data = item as? Data {
          guard data.count <= maxTextBytes else {
            continuation.resume(returning: .failed(textTooLarge))
            return
          }
          rawText = String(decoding: data, as: UTF8.self)
        } else if let url = item as? URL {
          rawText = url.absoluteString
        } else {
          rawText = nil
        }

        if let rawText, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          guard rawText.utf8.count <= maxTextBytes else {
            continuation.resume(returning: .failed(textTooLarge))
            return
          }
          continuation.resume(returning: .loaded(.text(rawText)))
          return
        }
        if let error {
          continuation.resume(returning: .failed(SafetyRedactor.redactError(error)))
        } else {
          continuation.resume(returning: .ignored)
        }
      }
    }
  }

  // A truncated magnet can retain a valid hash but lose its private tracker.
  private nonisolated static var textTooLarge: String {
    L10n.string("The shared attachment could not be read. Try saving and importing it.")
  }
}
