import Foundation

/// Sanitized, bounded metadata snapshot prepared for offline Finder Quick Look previews.
public struct TorrentQuickLookPreview: Equatable, Sendable {
  /// High-level outcome of inspecting a candidate torrent file.
  public enum Status: String, Equatable, Sendable {
    /// Metadata parsed cleanly with a known file layout.
    case ready
    /// The referenced file does not exist on disk.
    case missing
    /// Metadata parsed, but the file layout is missing or unsupported.
    case unsupported
    /// Input bytes are not valid BitTorrent bencode metadata.
    case malformed
    /// Input file exceeds the configured Quick Look byte limit.
    case tooLarge
  }

  /// BitTorrent metainfo format version inferred from parsed metadata.
  public enum FormatVersion: String, Equatable, Sendable {
    /// BitTorrent v1 metainfo using SHA-1 pieces.
    case v1
    /// Pure BitTorrent v2 metainfo using a BEP 52 file tree.
    case v2
    /// Hybrid v1 and v2 metainfo carrying both SHA-1 pieces and a v2 hash.
    case hybrid
    /// Version could not be determined.
    case unknown

    /// Human-readable label for the metainfo format version.
    public var displayLabel: String {
      switch self {
      case .v1:
        return L10n.string("v1")
      case .v2:
        return L10n.string("v2")
      case .hybrid:
        return L10n.string("Hybrid (v1+v2)")
      case .unknown:
        return L10n.string("Unknown")
      }
    }
  }

  /// Single bounded row displayed inside the Quick Look file tree.
  public struct TreeRow: Equatable, Sendable {
    /// Display name of the file or directory.
    public let name: String
    /// Zero-based indentation depth inside the tree.
    public let depth: Int
    /// Whether this row represents a directory.
    public let isDirectory: Bool
    /// Total byte size of the file or subtree when known.
    public let sizeBytes: Int64
    /// Whether this file is a BEP 47 padding entry.
    public let isPadding: Bool
    /// Whether descendants below this directory were omitted by the depth limit.
    public let isDepthTruncated: Bool

    /// Creates a bounded Quick Look file tree row.
    public init(
      name: String,
      depth: Int,
      isDirectory: Bool,
      sizeBytes: Int64,
      isPadding: Bool = false,
      isDepthTruncated: Bool = false
    ) {
      self.name = name
      self.depth = depth
      self.isDirectory = isDirectory
      self.sizeBytes = sizeBytes
      self.isPadding = isPadding
      self.isDepthTruncated = isDepthTruncated
    }
  }

  /// Inspection outcome status.
  public let status: Status
  /// Truncated display name of the torrent when available.
  public let name: String?
  /// Inferred BitTorrent metainfo format version.
  public let formatVersion: FormatVersion
  /// Total byte size across all entries, or nil when layout is unknown or unsupported.
  public let totalSizeBytes: Int64?
  /// Payload byte size excluding BEP 47 padding files, or nil when layout is unknown.
  public let payloadSizeBytes: Int64?
  /// Number of BEP 47 padding files present in the layout.
  public let paddingFileCount: Int
  /// Total file count, or nil when layout is unknown or unsupported.
  public let fileCount: Int?
  /// Declared private flag, or nil when missing or unsupported.
  public let privateFlag: Bool?
  /// Deduplicated, normalized tracker hosts with no paths, userinfo, or query values.
  public let trackerHosts: [String]
  /// Number of additional tracker hosts omitted after reaching the display limit.
  public let omittedTrackerHostCount: Int
  /// Bounded flattened rows representing the torrent file tree.
  public let fileTreeRows: [TreeRow]
  /// Number of file entries omitted after reaching the row or HTML budget.
  public let omittedFileCount: Int
  /// Whether any branch in the file tree exceeded the configured maximum depth.
  public let truncatedByDepth: Bool
  /// Redacted, user-facing failure reason when status indicates an error.
  public let errorMessage: String?

  /// Creates a Quick Look preview snapshot.
  public init(
    status: Status,
    name: String? = nil,
    formatVersion: FormatVersion = .unknown,
    totalSizeBytes: Int64? = nil,
    payloadSizeBytes: Int64? = nil,
    paddingFileCount: Int = 0,
    fileCount: Int? = nil,
    privateFlag: Bool? = nil,
    trackerHosts: [String] = [],
    omittedTrackerHostCount: Int = 0,
    fileTreeRows: [TreeRow] = [],
    omittedFileCount: Int = 0,
    truncatedByDepth: Bool = false,
    errorMessage: String? = nil
  ) {
    self.status = status
    self.name = name
    self.formatVersion = formatVersion
    self.totalSizeBytes = totalSizeBytes
    self.payloadSizeBytes = payloadSizeBytes
    self.paddingFileCount = paddingFileCount
    self.fileCount = fileCount
    self.privateFlag = privateFlag
    self.trackerHosts = trackerHosts
    self.omittedTrackerHostCount = omittedTrackerHostCount
    self.fileTreeRows = fileTreeRows
    self.omittedFileCount = omittedFileCount
    self.truncatedByDepth = truncatedByDepth
    self.errorMessage = errorMessage
  }
}

/// Builds bounded offline Quick Look metadata previews and HTML from local torrent files.
public enum TorrentQuickLookPreviewBuilder {
  /// Default maximum torrent file size read for Quick Look previews.
  public static let maxInputBytes: Int = 16 * 1024 * 1024
  /// Default maximum nested bencode container depth allowed while parsing.
  public static let maxBencodeDepth: Int = TorrentFileParser.maxBencodeDepth
  /// Default maximum directory nesting depth rendered in the preview tree.
  public static let maxTreeDepth: Int = 12
  /// Default maximum number of file tree rows included in the preview.
  public static let maxTreeEntries: Int = 200
  /// Default maximum number of normalized tracker hosts listed in the preview.
  public static let maxTrackerHosts: Int = 32
  /// Maximum character count kept for any single display name.
  public static let maxDisplayStringLength: Int = 512
  /// Hard byte ceiling for rendered offline HTML documents.
  public static let maxHTMLBytes: Int = 256 * 1024

  /// Inspects a local torrent file URL strictly read-only and offline.
  public static func build(
    url: URL,
    maxBytes: Int = maxInputBytes,
    maxDepth: Int = maxBencodeDepth,
    maxTreeDepth: Int = maxTreeDepth,
    maxTreeEntries: Int = maxTreeEntries,
    maxTrackerHosts: Int = maxTrackerHosts
  ) -> TorrentQuickLookPreview {
    let safeMaxBytes = max(0, maxBytes)
    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        url.stopAccessingSecurityScopedResource()
      }
    }

    if !FileManager.default.fileExists(atPath: url.path) {
      return TorrentQuickLookPreview(
        status: .missing,
        errorMessage: L10n.string("The .torrent file could not be found.")
      )
    }

    if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
      if values.isSymbolicLink == true {
        let resolved = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path) else {
          return TorrentQuickLookPreview(
            status: .missing,
            errorMessage: L10n.string("The .torrent file could not be found.")
          )
        }
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        else {
          return TorrentQuickLookPreview(
            status: .unsupported,
            errorMessage: L10n.string(
              "This .torrent file uses a missing or unsupported file layout."
            )
          )
        }
      } else if values.isRegularFile == false {
        return TorrentQuickLookPreview(
          status: .unsupported,
          errorMessage: L10n.string(
            "This .torrent file uses a missing or unsupported file layout."
          )
        )
      }
    }

    do {
      let metadata = try TorrentFileParser.parse(
        url: url,
        maxBytes: safeMaxBytes,
        maxDepth: maxDepth,
        requirePayload: false
      )
      return build(
        from: metadata,
        maxTreeDepth: maxTreeDepth,
        maxTreeEntries: maxTreeEntries,
        maxTrackerHosts: maxTrackerHosts
      )
    } catch let error as TorrentFileParser.ParseError {
      if case .unreadableFile = error,
        !FileManager.default.fileExists(atPath: url.path)
      {
        return TorrentQuickLookPreview(
          status: .missing,
          errorMessage: L10n.string("The .torrent file could not be found.")
        )
      }
      return preview(for: error, maxBytes: safeMaxBytes)
    } catch {
      return preview(forUnexpectedError: error)
    }
  }

  /// Inspects raw torrent bencode bytes with strict size, depth, and output bounds.
  public static func build(
    data: Data,
    sourceURL: URL? = nil,
    maxBytes: Int = maxInputBytes,
    maxDepth: Int = maxBencodeDepth,
    maxTreeDepth: Int = maxTreeDepth,
    maxTreeEntries: Int = maxTreeEntries,
    maxTrackerHosts: Int = maxTrackerHosts
  ) -> TorrentQuickLookPreview {
    let safeMaxBytes = max(0, maxBytes)
    do {
      let metadata = try TorrentFileParser.parse(
        data: data,
        sourceURL: sourceURL,
        maxBytes: safeMaxBytes,
        maxDepth: maxDepth,
        requirePayload: false
      )
      return build(
        from: metadata,
        maxTreeDepth: maxTreeDepth,
        maxTreeEntries: maxTreeEntries,
        maxTrackerHosts: maxTrackerHosts
      )
    } catch let error as TorrentFileParser.ParseError {
      return preview(for: error, maxBytes: safeMaxBytes)
    } catch {
      return preview(forUnexpectedError: error)
    }
  }

  /// Converts parsed torrent metadata into a sanitized Quick Look preview snapshot.
  public static func build(
    from metadata: TorrentFileMetadata,
    maxTreeDepth: Int = maxTreeDepth,
    maxTreeEntries: Int = maxTreeEntries,
    maxTrackerHosts: Int = maxTrackerHosts
  ) -> TorrentQuickLookPreview {
    let safeMaxTreeDepth = max(1, maxTreeDepth)
    let safeMaxTreeEntries = max(1, maxTreeEntries)
    let safeMaxTrackerHosts = max(0, maxTrackerHosts)

    let displayName = sanitizeDisplayString(metadata.name)
    let formatVersion = resolveFormatVersion(from: metadata)
    let (hosts, omittedHosts) = normalizeAndBoundHosts(
      metadata.trackerHosts,
      limit: safeMaxTrackerHosts
    )

    guard metadata.hasKnownFileLayout else {
      return TorrentQuickLookPreview(
        status: .unsupported,
        name: displayName,
        formatVersion: formatVersion,
        totalSizeBytes: nil,
        payloadSizeBytes: nil,
        paddingFileCount: 0,
        fileCount: nil,
        privateFlag: metadata.privateFlag,
        trackerHosts: hosts,
        omittedTrackerHostCount: omittedHosts,
        fileTreeRows: [],
        omittedFileCount: 0,
        truncatedByDepth: false,
        errorMessage: L10n.string(
          "This .torrent file uses a missing or unsupported file layout."
        )
      )
    }

    var paddingFileCount = 0
    var payloadSizeBytes: Int64 = 0
    for file in metadata.files {
      if file.isPadding {
        paddingFileCount += 1
      } else {
        payloadSizeBytes = payloadSizeBytes.saturatingAdding(max(0, file.length))
      }
    }

    let boundedTree = buildBoundedTree(
      from: metadata.files,
      maxDepth: safeMaxTreeDepth,
      maxEntries: safeMaxTreeEntries
    )

    return TorrentQuickLookPreview(
      status: .ready,
      name: displayName,
      formatVersion: formatVersion,
      totalSizeBytes: max(0, metadata.totalSize),
      payloadSizeBytes: payloadSizeBytes,
      paddingFileCount: paddingFileCount,
      fileCount: metadata.fileCount,
      privateFlag: metadata.privateFlag,
      trackerHosts: hosts,
      omittedTrackerHostCount: omittedHosts,
      fileTreeRows: boundedTree.rows,
      omittedFileCount: boundedTree.omittedFileCount,
      truncatedByDepth: boundedTree.truncatedByDepth,
      errorMessage: nil
    )
  }

  /// Renders a self-contained, strictly offline HTML5 document for the preview.
  public static func renderHTML(
    for preview: TorrentQuickLookPreview,
    maxBytes: Int = maxHTMLBytes
  ) -> String {
    let safeMaxBytes = max(1024, maxBytes)
    let title = escapeHTML(preview.name ?? L10n.string("Torrent Preview"))

    var header = """
      <!doctype html>
      <html>
      <head>
      <meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" \
      content="default-src 'none'; style-src 'unsafe-inline';">
      <title>\(title)</title>
      <style>
      :root { color-scheme: light dark; }
      body {
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        margin: 0;
        padding: 20px;
        color: #1d1d1f;
        background: #ffffff;
        font-size: 13px;
        line-height: 1.45;
      }
      @media (prefers-color-scheme: dark) {
        body { color: #f5f5f7; background: #1e1e1e; }
        .card { background: #2a2a2c; border-color: #3a3a3c; }
        .muted { color: #a1a1a6; }
        .badge { background: #3a3a3c; color: #f5f5f7; }
        .tree-row { border-color: #333336; }
      }
      h1 { font-size: 17px; margin: 0 0 10px 0; word-break: break-word; }
      .badges { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 14px; }
      .badge {
        display: inline-block;
        padding: 2px 8px;
        border-radius: 999px;
        font-size: 11px;
        font-weight: 600;
        background: #f2f2f7;
        color: #1d1d1f;
      }
      .card {
        border: 1px solid #e5e5ea;
        border-radius: 10px;
        padding: 12px 14px;
        margin-bottom: 14px;
        background: #fafafa;
      }
      .section-title {
        font-size: 11px;
        font-weight: 600;
        text-transform: uppercase;
        letter-spacing: 0.04em;
        margin: 0 0 8px 0;
      }
      dl {
        display: grid;
        grid-template-columns: max-content 1fr;
        gap: 6px 14px;
        margin: 0;
      }
      dt { font-weight: 600; }
      dd { margin: 0; word-break: break-word; }
      .muted { color: #6e6e73; }
      .hosts { margin: 0; padding-left: 18px; }
      .hosts li { margin: 2px 0; word-break: break-all; }
      .tree-row {
        display: flex;
        justify-content: space-between;
        gap: 12px;
        padding: 4px 0;
        border-bottom: 1px solid #ececf1;
      }
      .tree-row:last-child { border-bottom: none; }
      .tree-name { overflow-wrap: anywhere; }
      .tree-size { white-space: nowrap; font-variant-numeric: tabular-nums; }
      .notice { font-style: italic; margin-top: 8px; }
      </style>
      </head>
      <body>
      <h1>\(title)</h1>
      """

    var sections = ""
    sections += renderStatusBadgesHTML(for: preview)
    if let errorMessage = preview.errorMessage, !errorMessage.isEmpty {
      let safeMessage = escapeHTML(SensitiveTextRedactor.redactSensitiveText(errorMessage))
      sections += "<div class=\"card\"><p>\(safeMessage)</p></div>\n"
    }

    if preview.status == .ready || preview.status == .unsupported {
      sections += renderSummaryCardHTML(for: preview)
      sections += renderTrackersCardHTML(for: preview)
    }

    let footer = "</body>\n</html>\n"
    if preview.status == .ready && !preview.fileTreeRows.isEmpty {
      let treePrefix =
        "<div class=\"card\"><p class=\"section-title\">"
        + escapeHTML(L10n.string("Files"))
        + "</p>\n"
      let treeSuffix = "</div>\n"
      var bodyBytes =
        header.utf8.count + sections.utf8.count + treePrefix.utf8.count + treeSuffix.utf8.count
        + footer.utf8.count
      var rowsHTML = ""
      var omittedByBytes = 0
      let reserveForNotice = 256

      for (index, row) in preview.fileTreeRows.enumerated() {
        let rowHTML = renderTreeRowHTML(row)
        if bodyBytes + rowHTML.utf8.count + reserveForNotice > safeMaxBytes {
          for dropped in preview.fileTreeRows[index...] where !dropped.isDirectory {
            omittedByBytes += 1
          }
          break
        }
        rowsHTML += rowHTML
        bodyBytes += rowHTML.utf8.count
      }

      let totalOmitted = preview.omittedFileCount + omittedByBytes
      if totalOmitted > 0 {
        let noticeText = escapeHTML(
          L10n.format("%lld additional file(s) omitted.", Int64(totalOmitted))
        )
        rowsHTML += "<p class=\"muted notice\">\(noticeText)</p>\n"
      }
      if preview.truncatedByDepth {
        let depthText = escapeHTML(
          L10n.string("Some deeply nested folders were collapsed.")
        )
        rowsHTML += "<p class=\"muted notice\">\(depthText)</p>\n"
      }
      sections += treePrefix + rowsHTML + treeSuffix
    } else if preview.status == .ready {
      let emptyText = escapeHTML(L10n.string("No files listed."))
      sections += "<div class=\"card\"><p class=\"muted\">\(emptyText)</p></div>\n"
    }

    header += sections + footer
    return header
  }

  /// Renders a concise plain-text summary suitable for accessibility or diagnostics.
  public static func renderPlainText(for preview: TorrentQuickLookPreview) -> String {
    var lines: [String] = []
    if let name = preview.name {
      lines.append(name)
    }
    lines.append("\(L10n.string("Status")): \(statusLabel(for: preview.status))")
    if let errorMessage = preview.errorMessage, !errorMessage.isEmpty {
      lines.append(SensitiveTextRedactor.redactSensitiveText(errorMessage))
    }
    if preview.status == .ready || preview.status == .unsupported {
      lines.append("\(L10n.string("Format")): \(preview.formatVersion.displayLabel)")
      lines.append("\(L10n.string("Total Size")): \(totalSizeLabel(for: preview))")
      lines.append("\(L10n.string("Files")): \(fileCountLabel(for: preview))")
      lines.append("\(L10n.string("Private")): \(privateFlagLabel(for: preview.privateFlag))")
      if preview.trackerHosts.isEmpty {
        lines.append("\(L10n.string("Trackers")): \(L10n.string("None specified"))")
      } else {
        lines.append(
          "\(L10n.string("Trackers")): \(preview.trackerHosts.joined(separator: ", "))"
        )
        if preview.omittedTrackerHostCount > 0 {
          lines.append(
            L10n.format(
              "%lld additional tracker host(s) omitted.",
              Int64(preview.omittedTrackerHostCount)
            )
          )
        }
      }
    }
    for row in preview.fileTreeRows {
      let indent = String(repeating: "  ", count: row.depth)
      let suffix = row.isDirectory ? "/" : ""
      let padding = row.isPadding ? " [\(L10n.string("padding"))]" : ""
      let depthNote = row.isDepthTruncated ? " [\(L10n.string("truncated"))]" : ""
      let sizeText = Formatters.compactBytes(row.sizeBytes)
      lines.append("\(indent)\(row.name)\(suffix)\(padding)\(depthNote) (\(sizeText))")
    }
    if preview.omittedFileCount > 0 {
      lines.append(
        L10n.format(
          "%lld additional file(s) omitted.",
          Int64(preview.omittedFileCount)
        )
      )
    }
    if preview.truncatedByDepth {
      lines.append(L10n.string("Some deeply nested folders were collapsed."))
    }
    return lines.joined(separator: "\n")
  }

  private static func preview(
    for error: TorrentFileParser.ParseError,
    maxBytes: Int
  ) -> TorrentQuickLookPreview {
    switch error {
    case .fileTooLarge:
      return TorrentQuickLookPreview(
        status: .tooLarge,
        errorMessage: L10n.format(
          "This .torrent file exceeds the Quick Look limit of %@.",
          Formatters.compactBytes(Int64(maxBytes))
        )
      )
    case .invalidBencode:
      return TorrentQuickLookPreview(
        status: .malformed,
        errorMessage: L10n.string("The selected file is not a valid BitTorrent (.torrent) file.")
      )
    case .unreadableFile(let detail):
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      return TorrentQuickLookPreview(
        status: .malformed,
        errorMessage: L10n.format("Could not read .torrent file: %@", redacted)
      )
    }
  }

  private static func preview(forUnexpectedError error: Error) -> TorrentQuickLookPreview {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain
      && (nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError)
    {
      return TorrentQuickLookPreview(
        status: .missing,
        errorMessage: L10n.string("The .torrent file could not be found.")
      )
    }
    let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    return TorrentQuickLookPreview(
      status: .malformed,
      errorMessage: L10n.format("Could not read .torrent file: %@", redacted)
    )
  }

  private static func resolveFormatVersion(
    from metadata: TorrentFileMetadata
  ) -> TorrentQuickLookPreview.FormatVersion {
    if metadata.hybridInfoHashV2 != nil {
      return .hybrid
    }
    if let metaVersion = metadata.metaVersion {
      if metaVersion == 2 {
        return metadata.pieceCount > 0 ? .hybrid : .v2
      }
      if metaVersion == 1 {
        return .v1
      }
      return .unknown
    }
    if metadata.hasKnownFileLayout || metadata.pieceCount > 0 {
      return .v1
    }
    return .unknown
  }

  private static func normalizeAndBoundHosts(
    _ rawHosts: [String],
    limit: Int
  ) -> (hosts: [String], omittedCount: Int) {
    var seen: Set<String> = []
    var unique: [String] = []
    for raw in rawHosts {
      let normalized = TrackerHitAndRunOverride.normalizeHost(raw)
      guard !normalized.isEmpty else { continue }
      let lower = normalized.lowercased()
      if seen.insert(lower).inserted {
        unique.append(lower)
      }
    }
    guard limit > 0 else {
      return ([], unique.count)
    }
    if unique.count <= limit {
      return (unique, 0)
    }
    return (Array(unique.prefix(limit)), unique.count - limit)
  }

  private static func sanitizeDisplayString(_ raw: String) -> String {
    let cleaned = raw.unicodeScalars.filter { scalar in
      scalar.value >= 0x20 || scalar == "\t"
    }
    let text = String(String.UnicodeScalarView(cleaned))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if text.count <= maxDisplayStringLength {
      return text
    }
    return String(text.prefix(maxDisplayStringLength - 1)) + "…"
  }

  private struct BoundedTreeResult {
    let rows: [TorrentQuickLookPreview.TreeRow]
    let omittedFileCount: Int
    let truncatedByDepth: Bool
  }

  private final class BoundedDirectoryNode {
    let name: String
    let depth: Int
    var sizeBytes: Int64 = 0
    var isDepthTruncated = false
    var subdirectories: [String: BoundedDirectoryNode] = [:]
    var files: [BoundedFileLeaf] = []

    init(name: String, depth: Int) {
      self.name = name
      self.depth = depth
    }
  }

  private struct BoundedFileLeaf {
    let index: Int
    let name: String
    let sizeBytes: Int64
    let isPadding: Bool
  }

  private enum FlattenFrame {
    case directory(BoundedDirectoryNode)
    case file(BoundedFileLeaf, depth: Int)
  }

  private static func buildBoundedTree(
    from files: [TorrentParsedFile],
    maxDepth: Int,
    maxEntries: Int
  ) -> BoundedTreeResult {
    guard !files.isEmpty else {
      return BoundedTreeResult(rows: [], omittedFileCount: 0, truncatedByDepth: false)
    }

    let root = BoundedDirectoryNode(name: "", depth: -1)
    var truncatedByDepth = false

    for file in files {
      let safeLength = max(0, file.length)
      let sanitized = sanitizePathComponentsBounded(
        file.pathComponents,
        maxComponents: maxDepth + 1
      )
      let components =
        sanitized.components.isEmpty ? ["File \(file.index + 1)"] : sanitized.components
      let directoryCount = components.count - 1
      var current = root
      current.sizeBytes = current.sizeBytes.saturatingAdding(safeLength)

      let isTruncated = sanitized.truncated || directoryCount >= maxDepth
      let keptDirs = min(directoryCount, maxDepth)
      for dirIndex in 0..<keptDirs {
        let folderName = components[dirIndex]
        let next: BoundedDirectoryNode
        if let existing = current.subdirectories[folderName] {
          next = existing
        } else {
          next = BoundedDirectoryNode(name: folderName, depth: dirIndex)
          current.subdirectories[folderName] = next
        }
        next.sizeBytes = next.sizeBytes.saturatingAdding(safeLength)
        current = next
      }

      if isTruncated {
        current.isDepthTruncated = true
        truncatedByDepth = true
        continue
      }

      let fileName = components.last ?? file.fileName
      current.files.append(
        BoundedFileLeaf(
          index: file.index,
          name: fileName,
          sizeBytes: safeLength,
          isPadding: file.isPadding
        )
      )
    }

    var rows: [TorrentQuickLookPreview.TreeRow] = []
    rows.reserveCapacity(min(maxEntries, files.count))
    var emittedFileCount = 0

    var stack: [FlattenFrame] = sortedFrames(for: root)
    while let frame = stack.popLast() {
      if rows.count >= maxEntries {
        break
      }
      switch frame {
      case .directory(let dir):
        rows.append(
          TorrentQuickLookPreview.TreeRow(
            name: sanitizeDisplayString(dir.name),
            depth: dir.depth,
            isDirectory: true,
            sizeBytes: dir.sizeBytes,
            isPadding: false,
            isDepthTruncated: dir.isDepthTruncated
          )
        )
        let children = sortedFrames(for: dir)
        stack.append(contentsOf: children)
      case .file(let leaf, let depth):
        emittedFileCount += 1
        rows.append(
          TorrentQuickLookPreview.TreeRow(
            name: sanitizeDisplayString(leaf.name),
            depth: depth,
            isDirectory: false,
            sizeBytes: leaf.sizeBytes,
            isPadding: leaf.isPadding,
            isDepthTruncated: false
          )
        )
      }
    }

    let omittedFileCount = max(0, files.count - emittedFileCount)
    return BoundedTreeResult(
      rows: rows,
      omittedFileCount: omittedFileCount,
      truncatedByDepth: truncatedByDepth
    )
  }

  private static func sanitizePathComponentsBounded(
    _ rawComponents: [String],
    maxComponents: Int
  ) -> (components: [String], truncated: Bool) {
    let limit = max(1, maxComponents)
    var result: [String] = []
    result.reserveCapacity(min(limit, rawComponents.count))
    for component in rawComponents {
      for slice in component.split(separator: "/", omittingEmptySubsequences: true) {
        if slice == "." || slice == ".." {
          continue
        }
        if result.count >= limit {
          return (result, true)
        }
        result.append(String(slice))
      }
    }
    return (result, false)
  }

  private static func sortedFrames(for dir: BoundedDirectoryNode) -> [FlattenFrame] {
    let sortedDirs = dir.subdirectories.values.sorted { lhs, rhs in
      let order = lhs.name.localizedStandardCompare(rhs.name)
      if order != .orderedSame {
        return order == .orderedAscending
      }
      return lhs.name < rhs.name
    }
    let sortedFiles = dir.files.sorted { lhs, rhs in
      let order = lhs.name.localizedStandardCompare(rhs.name)
      if order != .orderedSame {
        return order == .orderedAscending
      }
      return lhs.index < rhs.index
    }
    var frames: [FlattenFrame] = []
    frames.reserveCapacity(sortedDirs.count + sortedFiles.count)
    for file in sortedFiles.reversed() {
      frames.append(.file(file, depth: dir.depth + 1))
    }
    for sub in sortedDirs.reversed() {
      frames.append(.directory(sub))
    }
    return frames
  }

  private static func renderStatusBadgesHTML(for preview: TorrentQuickLookPreview) -> String {
    var badges: [String] = []
    if preview.status == .ready || preview.status == .unsupported {
      badges.append(preview.formatVersion.displayLabel)
      badges.append(privateFlagLabel(for: preview.privateFlag))
      if preview.paddingFileCount > 0 {
        badges.append(
          L10n.format("%lld padding file(s)", Int64(preview.paddingFileCount))
        )
      }
    } else {
      badges.append(statusLabel(for: preview.status))
    }
    let spans = badges.map { "<span class=\"badge\">\(escapeHTML($0))</span>" }.joined()
    return "<div class=\"badges\">\(spans)</div>\n"
  }

  private static func renderSummaryCardHTML(for preview: TorrentQuickLookPreview) -> String {
    var items = ""
    items += rowHTML(label: L10n.string("Total Size"), value: totalSizeLabel(for: preview))
    if let payload = preview.payloadSizeBytes, preview.paddingFileCount > 0 {
      items += rowHTML(
        label: L10n.string("Payload Size"),
        value: Formatters.compactBytes(payload)
      )
    }
    items += rowHTML(label: L10n.string("Files"), value: fileCountLabel(for: preview))
    items += rowHTML(
      label: L10n.string("Private"),
      value: privateFlagLabel(for: preview.privateFlag)
    )
    items += rowHTML(
      label: L10n.string("Format"),
      value: preview.formatVersion.displayLabel
    )
    let title = escapeHTML(L10n.string("Summary"))
    return "<div class=\"card\"><p class=\"section-title\">\(title)</p><dl>\(items)</dl></div>\n"
  }

  private static func renderTrackersCardHTML(for preview: TorrentQuickLookPreview) -> String {
    let title = escapeHTML(L10n.string("Trackers"))
    if preview.trackerHosts.isEmpty {
      let noneText = escapeHTML(L10n.string("None specified"))
      return
        "<div class=\"card\"><p class=\"section-title\">\(title)</p>"
        + "<p class=\"muted\">\(noneText)</p></div>\n"
    }
    let items = preview.trackerHosts
      .map { "<li>\(escapeHTML($0))</li>" }
      .joined()
    var notice = ""
    if preview.omittedTrackerHostCount > 0 {
      let text = escapeHTML(
        L10n.format(
          "%lld additional tracker host(s) omitted.",
          Int64(preview.omittedTrackerHostCount)
        )
      )
      notice = "<p class=\"muted notice\">\(text)</p>"
    }
    return
      "<div class=\"card\"><p class=\"section-title\">\(title)</p>"
      + "<ul class=\"hosts\">\(items)</ul>\(notice)</div>\n"
  }

  private static func renderTreeRowHTML(_ row: TorrentQuickLookPreview.TreeRow) -> String {
    let paddingLeft = min(row.depth, maxTreeDepth) * 14
    let suffix = row.isDirectory ? "/" : ""
    let nameText = escapeHTML(row.name + suffix)
    var tag = ""
    if row.isPadding {
      tag = " <span class=\"muted\">[\(escapeHTML(L10n.string("padding")))]</span>"
    } else if row.isDepthTruncated {
      tag = " <span class=\"muted\">[\(escapeHTML(L10n.string("truncated")))]</span>"
    }
    let sizeText = escapeHTML(Formatters.compactBytes(row.sizeBytes))
    return
      "<div class=\"tree-row\" style=\"padding-left:\(paddingLeft)px\">"
      + "<span class=\"tree-name\">\(nameText)\(tag)</span>"
      + "<span class=\"tree-size muted\">\(sizeText)</span></div>\n"
  }

  private static func rowHTML(label: String, value: String) -> String {
    "<dt>\(escapeHTML(label))</dt><dd>\(escapeHTML(value))</dd>"
  }

  private static func statusLabel(for status: TorrentQuickLookPreview.Status) -> String {
    switch status {
    case .ready:
      return L10n.string("Ready")
    case .missing:
      return L10n.string("Missing")
    case .unsupported:
      return L10n.string("Unsupported")
    case .malformed:
      return L10n.string("Malformed")
    case .tooLarge:
      return L10n.string("Too Large")
    }
  }

  private static func totalSizeLabel(for preview: TorrentQuickLookPreview) -> String {
    guard let totalSizeBytes = preview.totalSizeBytes else {
      return L10n.string("Unavailable")
    }
    return Formatters.compactBytes(totalSizeBytes)
  }

  private static func fileCountLabel(for preview: TorrentQuickLookPreview) -> String {
    guard let fileCount = preview.fileCount else {
      return L10n.string("Unavailable")
    }
    return "\(fileCount)"
  }

  private static func privateFlagLabel(for privateFlag: Bool?) -> String {
    switch privateFlag {
    case true:
      return L10n.string("Private")
    case false:
      return L10n.string("Public")
    case nil:
      return L10n.string("Not specified")
    }
  }

  private static func escapeHTML(_ text: String) -> String {
    var escaped = ""
    escaped.reserveCapacity(text.count)
    for scalar in text.unicodeScalars {
      switch scalar {
      case "&": escaped.append("&amp;")
      case "<": escaped.append("&lt;")
      case ">": escaped.append("&gt;")
      case "\"": escaped.append("&quot;")
      case "'": escaped.append("&#39;")
      default: escaped.unicodeScalars.append(scalar)
      }
    }
    return escaped
  }
}
