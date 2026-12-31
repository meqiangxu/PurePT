import Foundation
import PurePTCore
import UniformTypeIdentifiers

/// Loads Safari and Files share attachments safely inside the Share Extension memory budget.
@MainActor
enum ShareExtensionAttachmentLoader {
  private static let torrentTypeIdentifier = "org.bittorrent.torrent"
  private static let maxTextBytes = 64 * 1024

  static func load(
    from extensionContext: NSExtensionContext?,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) async -> MobileShareLoadBatch {
    guard let items = extensionContext?.inputItems as? [NSExtensionItem], !items.isEmpty else {
      return MobileShareLoadBatch(candidates: [], loadErrors: [])
    }

    var candidates: [MobileSharePayloadCandidate] = []
    var loadErrors: [String] = []
    var createdTempFiles: [URL] = []

    for item in items {
      if Task.isCancelled {
        MobileImportTempFileCleaner.removeTemporaryFiles(createdTempFiles)
        return MobileShareLoadBatch(candidates: [], loadErrors: [])
      }
      if let attributed = item.attributedContentText?.string,
        !attributed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        candidates.append(.text(boundedText(attributed)))
      }
      guard let attachments = item.attachments else { continue }
      for provider in attachments {
        if Task.isCancelled {
          MobileImportTempFileCleaner.removeTemporaryFiles(createdTempFiles)
          return MobileShareLoadBatch(candidates: [], loadErrors: [])
        }
        let outcome = await loadProvider(provider, maxTorrentBytes: maxTorrentBytes)
        switch outcome {
        case .loaded(let candidate):
          if case .torrentFileURL(let url, let cleanup) = candidate, cleanup {
            createdTempFiles.append(url)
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

  private static func loadFileRepresentation(
    from provider: NSItemProvider,
    typeIdentifier: String,
    maxBytes: Int
  ) async -> ProviderLoadOutcome {
    await withCheckedContinuation { continuation in
      provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
        if let url {
          do {
            let copied = try MobileImportTempFileCleaner.copyToTemporaryFile(
              from: url,
              maxBytes: maxBytes
            )
            continuation.resume(
              returning: .loaded(.torrentFileURL(copied, cleanupTemporaryFile: true))
            )
          } catch {
            continuation.resume(returning: .failed(SafetyRedactor.redactError(error)))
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
    let copiedResult = await loadFileRepresentation(
      from: provider,
      typeIdentifier: UTType.fileURL.identifier,
      maxBytes: maxBytes
    )
    if case .loaded = copiedResult {
      return copiedResult
    }
    if case .failed = copiedResult {
      return copiedResult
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
            do {
              let copied = try MobileImportTempFileCleaner.copyToTemporaryFile(
                from: url,
                maxBytes: maxBytes
              )
              continuation.resume(
                returning: .loaded(.torrentFileURL(copied, cleanupTemporaryFile: true))
              )
            } catch {
              continuation.resume(returning: .failed(SafetyRedactor.redactError(error)))
            }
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
          rawText = String(decoding: data.prefix(maxTextBytes), as: UTF8.self)
        } else if let url = item as? URL {
          rawText = url.absoluteString
        } else {
          rawText = nil
        }

        if let rawText, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          continuation.resume(returning: .loaded(.text(boundedText(rawText))))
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

  private static func boundedText(_ raw: String) -> String {
    guard raw.utf8.count > maxTextBytes else { return raw }
    return String(decoding: raw.utf8.prefix(maxTextBytes), as: UTF8.self)
  }
}
