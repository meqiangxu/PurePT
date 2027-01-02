import Foundation
import PurePTCore
import QuickLookUI
import UniformTypeIdentifiers

/// Sandboxed, offline Quick Look data-based preview provider for torrent files.
final class TorrentPreviewProvider: QLPreviewProvider, QLPreviewingController {
  /// Generates an offline HTML metadata preview for the requested torrent file.
  func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
    let preview = TorrentQuickLookPreviewBuilder.build(url: request.fileURL)
    let html = TorrentQuickLookPreviewBuilder.renderHTML(for: preview)
    let data = Data(html.utf8)

    let reply = QLPreviewReply(
      dataOfContentType: .html,
      contentSize: CGSize(width: 640, height: 520)
    ) { _ in
      data
    }
    reply.stringEncoding = .utf8
    reply.title = preview.name ?? request.fileURL.lastPathComponent
    return reply
  }
}
