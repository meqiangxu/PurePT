import Foundation

enum TorrentFileSelectionState: Equatable, Sendable {
  case all
  case some
  case none
}

struct TorrentFileTreeNode: Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let isDirectory: Bool
  let fileIndex: Int?
  let sizeBytes: Int64
  let descendantFileIndices: [Int]
  let children: [TorrentFileTreeNode]

  func selectionState(in selectedIndices: Set<Int>) -> TorrentFileSelectionState {
    guard !descendantFileIndices.isEmpty else { return .none }
    var selectedCount = 0
    for index in descendantFileIndices where selectedIndices.contains(index) {
      selectedCount += 1
    }
    if selectedCount == 0 {
      return .none
    }
    if selectedCount == descendantFileIndices.count {
      return .all
    }
    return .some
  }

  func selectedFileCount(in selectedIndices: Set<Int>) -> Int {
    descendantFileIndices.reduce(0) { partial, index in
      partial + (selectedIndices.contains(index) ? 1 : 0)
    }
  }

  func selectedSizeBytes(in selectedIndices: Set<Int>, fileSizesByIndex: [Int: Int64]) -> Int64 {
    descendantFileIndices.reduce(0) { partial, index in
      guard selectedIndices.contains(index) else { return partial }
      return partial.saturatingAdding(max(0, fileSizesByIndex[index] ?? 0))
    }
  }
}

struct TorrentFileNodeSelectionMetrics: Equatable, Sendable {
  let state: TorrentFileSelectionState
  let selectedFileCount: Int
  let selectedBytes: Int64
}

struct TorrentFileSelectionSummary: Equatable, Sendable {
  let metricsByNodeID: [String: TorrentFileNodeSelectionMetrics]
  let totalSelectedBytes: Int64

  static let empty = TorrentFileSelectionSummary(
    metricsByNodeID: [:],
    totalSelectedBytes: 0
  )
}

struct FlattenedTorrentFileRow: Identifiable, Hashable, Sendable {
  let node: TorrentFileTreeNode
  let depth: Int

  var id: String { node.id }
}

struct FlattenedInspectorFileRow: Identifiable, Hashable, Sendable {
  let node: InspectorFileTreeNode
  let depth: Int

  var id: String { node.id }
}

enum TorrentFileTreeBuilder {
  private final class MutableDirectory {
    let id: String
    let name: String
    var subdirectories: [String: MutableDirectory] = [:]
    var files: [TorrentFileTreeNode] = []

    init(id: String, name: String) {
      self.id = id
      self.name = name
    }

    func freeze() -> TorrentFileTreeNode {
      let childDirs = subdirectories.values.map { $0.freeze() }
      let sortedChildren = (childDirs + files).sorted(by: Self.compareNodes)
      let totalSize = sortedChildren.reduce(Int64(0)) { $0.saturatingAdding($1.sizeBytes) }
      let indices = sortedChildren.flatMap(\.descendantFileIndices)
      return TorrentFileTreeNode(
        id: id,
        name: name,
        isDirectory: true,
        fileIndex: nil,
        sizeBytes: totalSize,
        descendantFileIndices: indices,
        children: sortedChildren
      )
    }

    static func compareNodes(_ lhs: TorrentFileTreeNode, _ rhs: TorrentFileTreeNode) -> Bool {
      if lhs.isDirectory != rhs.isDirectory {
        return lhs.isDirectory
      }
      let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
      if nameOrder != .orderedSame {
        return nameOrder == .orderedAscending
      }
      return lhs.id < rhs.id
    }
  }

  static func sanitizePathComponents(_ rawComponents: [String]) -> [String] {
    rawComponents.flatMap { component in
      component
        .split(separator: "/", omittingEmptySubsequences: true)
        .map(String.init)
        .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
  }

  static func buildTree(from files: [TorrentParsedFile]) -> [TorrentFileTreeNode] {
    guard !files.isEmpty else { return [] }
    let root = MutableDirectory(id: "dir:", name: "")

    for file in files {
      let sanitized = sanitizePathComponents(file.pathComponents)
      let components = sanitized.isEmpty ? ["File \(file.index + 1)"] : sanitized
      var current = root
      var pathPrefix: [String] = []

      if components.count > 1 {
        for folderName in components.dropLast() {
          pathPrefix.append(folderName)
          let folderID = "dir:\(pathPrefix.joined(separator: "/"))"
          if let existing = current.subdirectories[folderName] {
            current = existing
          } else {
            let next = MutableDirectory(id: folderID, name: folderName)
            current.subdirectories[folderName] = next
            current = next
          }
        }
      }

      let fileName = components.last ?? file.fileName
      let fileNode = TorrentFileTreeNode(
        id: "file:\(file.index)",
        name: fileName,
        isDirectory: false,
        fileIndex: file.index,
        sizeBytes: max(0, file.length),
        descendantFileIndices: [file.index],
        children: []
      )
      current.files.append(fileNode)
    }

    return root.freeze().children
  }

  static func topLevelDirectoryIDs(in nodes: [TorrentFileTreeNode]) -> Set<String> {
    Set(nodes.filter(\.isDirectory).map(\.id))
  }

  static func allDirectoryIDs(in nodes: [TorrentFileTreeNode]) -> Set<String> {
    var ids = Set<String>()
    func visit(_ list: [TorrentFileTreeNode]) {
      for node in list where node.isDirectory {
        ids.insert(node.id)
        visit(node.children)
      }
    }
    visit(nodes)
    return ids
  }

  static func selectedSizeBytes(
    for files: [TorrentParsedFile],
    selectedIndices: Set<Int>
  ) -> Int64 {
    files.reduce(0) { partial, file in
      selectedIndices.contains(file.index)
        ? partial.saturatingAdding(max(0, file.length)) : partial
    }
  }

  static func unwantedFileIndices(
    for files: [TorrentParsedFile],
    selectedIndices: Set<Int>
  ) -> [Int] {
    files
      .filter { !selectedIndices.contains($0.index) }
      .map(\.index)
      .sorted()
  }

  static func toggling(
    node: TorrentFileTreeNode,
    in selectedIndices: Set<Int>
  ) -> Set<Int> {
    var updated = selectedIndices
    if node.selectionState(in: selectedIndices) == .all {
      updated.subtract(node.descendantFileIndices)
    } else {
      updated.formUnion(node.descendantFileIndices)
    }
    return updated
  }

  static func filterTree(_ nodes: [TorrentFileTreeNode], query: String) -> [TorrentFileTreeNode] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nodes }

    var result: [TorrentFileTreeNode] = []
    for node in nodes {
      if node.name.localizedCaseInsensitiveContains(trimmed) {
        result.append(node)
        continue
      }
      if node.isDirectory {
        let filteredChildren = filterTree(node.children, query: trimmed)
        if !filteredChildren.isEmpty {
          let totalSize = filteredChildren.reduce(Int64(0)) { $0.saturatingAdding($1.sizeBytes) }
          let indices = filteredChildren.flatMap(\.descendantFileIndices)
          result.append(
            TorrentFileTreeNode(
              id: node.id,
              name: node.name,
              isDirectory: true,
              fileIndex: nil,
              sizeBytes: totalSize,
              descendantFileIndices: indices,
              children: filteredChildren
            )
          )
        }
      }
    }
    return result
  }

  static func flattenedVisibleRows(
    from nodes: [TorrentFileTreeNode],
    expandedDirectoryIDs: Set<String>
  ) -> [FlattenedTorrentFileRow] {
    var rows: [FlattenedTorrentFileRow] = []
    func visit(_ list: [TorrentFileTreeNode], depth: Int) {
      for node in list {
        rows.append(FlattenedTorrentFileRow(node: node, depth: depth))
        if node.isDirectory, expandedDirectoryIDs.contains(node.id) {
          visit(node.children, depth: depth + 1)
        }
      }
    }
    visit(nodes, depth: 0)
    return rows
  }

  static func fileIndices(in nodes: [TorrentFileTreeNode]) -> [Int] {
    nodes.flatMap(\.descendantFileIndices)
  }

  static func selectionSummary(
    for nodes: [TorrentFileTreeNode],
    selectedIndices: Set<Int>,
    fileSizesByIndex: [Int: Int64]
  ) -> TorrentFileSelectionSummary {
    var metricsByNodeID: [String: TorrentFileNodeSelectionMetrics] = [:]

    @discardableResult
    func visit(
      _ node: TorrentFileTreeNode
    ) -> (selectedCount: Int, totalCount: Int, selectedBytes: Int64) {
      if !node.isDirectory {
        let isSelected = node.fileIndex.map { selectedIndices.contains($0) } ?? false
        let selectedCount = isSelected ? 1 : 0
        let selectedBytes: Int64 =
          isSelected
          ? max(0, node.fileIndex.flatMap { fileSizesByIndex[$0] } ?? node.sizeBytes)
          : 0
        metricsByNodeID[node.id] = TorrentFileNodeSelectionMetrics(
          state: isSelected ? .all : .none,
          selectedFileCount: selectedCount,
          selectedBytes: selectedBytes
        )
        return (selectedCount, 1, selectedBytes)
      }

      var selectedCount = 0
      var totalCount = 0
      var selectedBytes: Int64 = 0
      for child in node.children {
        let childStats = visit(child)
        selectedCount += childStats.selectedCount
        totalCount += childStats.totalCount
        selectedBytes = selectedBytes.saturatingAdding(childStats.selectedBytes)
      }

      let state: TorrentFileSelectionState
      if totalCount == 0 || selectedCount == 0 {
        state = .none
      } else if selectedCount == totalCount {
        state = .all
      } else {
        state = .some
      }

      metricsByNodeID[node.id] = TorrentFileNodeSelectionMetrics(
        state: state,
        selectedFileCount: selectedCount,
        selectedBytes: selectedBytes
      )
      return (selectedCount, totalCount, selectedBytes)
    }

    var totalSelectedBytes: Int64 = 0
    for node in nodes {
      totalSelectedBytes = totalSelectedBytes.saturatingAdding(visit(node).selectedBytes)
    }
    return TorrentFileSelectionSummary(
      metricsByNodeID: metricsByNodeID,
      totalSelectedBytes: totalSelectedBytes
    )
  }
}

enum TorrentFileCategory: Equatable, Hashable, Sendable {
  case video
  case audio
  case subtitle
  case archive
  case textNFO
  case image
  case other

  private static let videoExtensions: Set<String> = [
    "mkv", "mp4", "m4v", "avi", "mov", "wmv", "ts", "m2ts", "mts", "vob",
    "iso", "webm", "flv", "mpg", "mpeg", "rmvb", "3gp",
  ]
  private static let audioExtensions: Set<String> = [
    "flac", "mp3", "aac", "m4a", "ogg", "opus", "wav", "alac", "aiff", "ape",
    "wv", "dsf", "dff", "dts", "ac3", "eac3", "mka",
  ]
  private static let subtitleExtensions: Set<String> = [
    "srt", "ass", "ssa", "sub", "idx", "vtt", "sup", "smi", "pgs",
  ]
  private static let archiveExtensions: Set<String> = [
    "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "zst", "tgz", "tbz2",
    "cab", "lzh",
  ]
  private static let textNFOExtensions: Set<String> = [
    "nfo", "txt", "md", "sfv", "md5", "sha1", "sha256", "cue", "log", "diz",
    "xml", "json", "pdf", "epub", "m3u", "m3u8",
  ]
  private static let imageExtensions: Set<String> = [
    "jpg", "jpeg", "png", "webp", "gif", "bmp", "tiff", "tif", "svg", "heic",
    "avif",
  ]

  static func detect(forFileName fileName: String) -> TorrentFileCategory {
    let lastComponent =
      fileName.split(separator: "/").last.map(String.init) ?? fileName
    guard let dotIndex = lastComponent.lastIndex(of: "."),
      dotIndex != lastComponent.startIndex
    else {
      return .other
    }
    let ext = String(lastComponent[lastComponent.index(after: dotIndex)...]).lowercased()
    guard !ext.isEmpty else { return .other }

    if videoExtensions.contains(ext) { return .video }
    if audioExtensions.contains(ext) { return .audio }
    if subtitleExtensions.contains(ext) { return .subtitle }
    if archiveExtensions.contains(ext) || isSplitArchiveExtension(ext) { return .archive }
    if textNFOExtensions.contains(ext) { return .textNFO }
    if imageExtensions.contains(ext) { return .image }
    return .other
  }

  var symbolName: String {
    switch self {
    case .video: return "film"
    case .audio: return "music.note"
    case .subtitle: return "captions.bubble"
    case .archive: return "archivebox"
    case .textNFO: return "doc.text"
    case .image: return "photo"
    case .other: return "doc"
    }
  }

  private static func isSplitArchiveExtension(_ ext: String) -> Bool {
    guard ext.count == 3 else { return false }
    let chars = Array(ext.utf8)
    if chars[0] == 0x72,  // 'r'
      (0x30...0x39).contains(chars[1]),
      (0x30...0x39).contains(chars[2])
    {
      return true
    }
    if chars.allSatisfy({ (0x30...0x39).contains($0) }) {
      return true
    }
    return false
  }
}

enum InspectorFilePriorityState: Equatable, Hashable, Sendable {
  case uniform(TorrentFilePriority)
  case mixed

  var label: String {
    switch self {
    case .uniform(let priority):
      return priority.label
    case .mixed:
      return L10n.string("Mixed")
    }
  }

  var uniformPriority: TorrentFilePriority? {
    switch self {
    case .uniform(let priority):
      return priority
    case .mixed:
      return nil
    }
  }
}

struct InspectorFileTreeNode: Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let relativePath: String
  let isDirectory: Bool
  let fileIndex: Int?
  let fileCategory: TorrentFileCategory
  let totalBytes: Int64
  let completedBytes: Int64
  let wantedState: TorrentFileSelectionState
  let wantedFileCount: Int
  let totalFileCount: Int
  let priorityState: InspectorFilePriorityState
  let descendantFileIndices: [Int]
  let children: [InspectorFileTreeNode]

  var optionalChildren: [InspectorFileTreeNode]? {
    isDirectory ? children : nil
  }

  var progress: Double {
    guard totalBytes > 0 else { return 1.0 }
    return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
  }

  var isCompleted: Bool {
    totalBytes >= 0 && completedBytes >= totalBytes
  }
}

enum InspectorFileTreeBuilder {
  private final class MutableDirectory {
    let id: String
    let name: String
    let relativePath: String
    var subdirectories: [String: MutableDirectory] = [:]
    var files: [InspectorFileTreeNode] = []

    init(id: String, name: String, relativePath: String) {
      self.id = id
      self.name = name
      self.relativePath = relativePath
    }

    func freeze() -> InspectorFileTreeNode {
      let childDirs = subdirectories.values.map { $0.freeze() }
      let sortedChildren = (childDirs + files).sorted(by: Self.compareNodes)
      let totalBytes = sortedChildren.reduce(Int64(0)) { $0.saturatingAdding($1.totalBytes) }
      let completedBytes = sortedChildren.reduce(Int64(0)) {
        $0.saturatingAdding($1.completedBytes)
      }
      let wantedCount = sortedChildren.reduce(0) { $0 + $1.wantedFileCount }
      let totalCount = sortedChildren.reduce(0) { $0 + $1.totalFileCount }
      let indices = sortedChildren.flatMap(\.descendantFileIndices)

      let wantedState: TorrentFileSelectionState
      if totalCount == 0 || wantedCount == 0 {
        wantedState = .none
      } else if wantedCount == totalCount {
        wantedState = .all
      } else {
        wantedState = .some
      }

      let priorityState = InspectorFileTreeBuilder.aggregatePriorityState(for: sortedChildren)

      return InspectorFileTreeNode(
        id: id,
        name: name,
        relativePath: relativePath,
        isDirectory: true,
        fileIndex: nil,
        fileCategory: .other,
        totalBytes: totalBytes,
        completedBytes: completedBytes,
        wantedState: wantedState,
        wantedFileCount: wantedCount,
        totalFileCount: totalCount,
        priorityState: priorityState,
        descendantFileIndices: indices,
        children: sortedChildren
      )
    }

    private static func compareNodes(
      _ lhs: InspectorFileTreeNode,
      _ rhs: InspectorFileTreeNode
    ) -> Bool {
      if lhs.isDirectory != rhs.isDirectory {
        return lhs.isDirectory
      }
      let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
      if nameOrder != .orderedSame {
        return nameOrder == .orderedAscending
      }
      return lhs.id < rhs.id
    }
  }

  static func splitPathComponents(_ rawPath: String) -> [String] {
    TorrentFileTreeBuilder.sanitizePathComponents([rawPath])
  }

  static func buildTree(from entries: [TorrentFileEntry]) -> [InspectorFileTreeNode] {
    guard !entries.isEmpty else { return [] }
    let root = MutableDirectory(id: "dir:", name: "", relativePath: "")

    for entry in entries {
      let parsed = splitPathComponents(entry.name)
      let components = parsed.isEmpty ? ["File \(entry.id + 1)"] : parsed
      var current = root
      var pathPrefix: [String] = []

      if components.count > 1 {
        for folderName in components.dropLast() {
          pathPrefix.append(folderName)
          let folderRelativePath = pathPrefix.joined(separator: "/")
          let folderID = "dir:\(folderRelativePath)"
          if let existing = current.subdirectories[folderName] {
            current = existing
          } else {
            let next = MutableDirectory(
              id: folderID,
              name: folderName,
              relativePath: folderRelativePath
            )
            current.subdirectories[folderName] = next
            current = next
          }
        }
      }

      let fileName = components.last ?? "File \(entry.id + 1)"
      let safeTotal = max(0, entry.length)
      let safeCompleted = min(max(0, entry.bytesCompleted), safeTotal)
      let fileNode = InspectorFileTreeNode(
        id: "file:\(entry.id)",
        name: fileName,
        relativePath: entry.name,
        isDirectory: false,
        fileIndex: entry.id,
        fileCategory: TorrentFileCategory.detect(forFileName: fileName),
        totalBytes: safeTotal,
        completedBytes: safeCompleted,
        wantedState: entry.wanted ? .all : .none,
        wantedFileCount: entry.wanted ? 1 : 0,
        totalFileCount: 1,
        priorityState: .uniform(entry.filePriority),
        descendantFileIndices: [entry.id],
        children: []
      )
      current.files.append(fileNode)
    }

    return root.freeze().children
  }

  static func targetWantedValue(forToggling node: InspectorFileTreeNode) -> Bool {
    node.wantedState != .all
  }

  static func topLevelDirectoryIDs(in nodes: [InspectorFileTreeNode]) -> Set<String> {
    Set(nodes.filter(\.isDirectory).map(\.id))
  }

  static func allDirectoryIDs(in nodes: [InspectorFileTreeNode]) -> Set<String> {
    var ids = Set<String>()
    func visit(_ list: [InspectorFileTreeNode]) {
      for node in list where node.isDirectory {
        ids.insert(node.id)
        visit(node.children)
      }
    }
    visit(nodes)
    return ids
  }

  static func filterTree(
    _ nodes: [InspectorFileTreeNode],
    query: String
  ) -> [InspectorFileTreeNode] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nodes }

    var result: [InspectorFileTreeNode] = []
    for node in nodes {
      if node.name.localizedCaseInsensitiveContains(trimmed)
        || node.relativePath.localizedCaseInsensitiveContains(trimmed)
      {
        result.append(node)
        continue
      }
      if node.isDirectory {
        let filteredChildren = filterTree(node.children, query: trimmed)
        if !filteredChildren.isEmpty {
          let totalBytes = filteredChildren.reduce(Int64(0)) { $0.saturatingAdding($1.totalBytes) }
          let completedBytes = filteredChildren.reduce(Int64(0)) {
            $0.saturatingAdding($1.completedBytes)
          }
          let wantedCount = filteredChildren.reduce(0) { $0 + $1.wantedFileCount }
          let totalCount = filteredChildren.reduce(0) { $0 + $1.totalFileCount }
          let indices = filteredChildren.flatMap(\.descendantFileIndices)

          let wantedState: TorrentFileSelectionState
          if totalCount == 0 || wantedCount == 0 {
            wantedState = .none
          } else if wantedCount == totalCount {
            wantedState = .all
          } else {
            wantedState = .some
          }

          result.append(
            InspectorFileTreeNode(
              id: node.id,
              name: node.name,
              relativePath: node.relativePath,
              isDirectory: true,
              fileIndex: nil,
              fileCategory: .other,
              totalBytes: totalBytes,
              completedBytes: completedBytes,
              wantedState: wantedState,
              wantedFileCount: wantedCount,
              totalFileCount: totalCount,
              priorityState: aggregatePriorityState(for: filteredChildren),
              descendantFileIndices: indices,
              children: filteredChildren
            )
          )
        }
      }
    }
    return result
  }

  static func flattenedVisibleRows(
    from nodes: [InspectorFileTreeNode],
    expandedDirectoryIDs: Set<String>
  ) -> [FlattenedInspectorFileRow] {
    var rows: [FlattenedInspectorFileRow] = []
    func visit(_ list: [InspectorFileTreeNode], depth: Int) {
      for node in list {
        rows.append(FlattenedInspectorFileRow(node: node, depth: depth))
        if node.isDirectory, expandedDirectoryIDs.contains(node.id) {
          visit(node.children, depth: depth + 1)
        }
      }
    }
    visit(nodes, depth: 0)
    return rows
  }

  static func fileIndices(in nodes: [InspectorFileTreeNode]) -> [Int] {
    nodes.flatMap(\.descendantFileIndices)
  }

  fileprivate static func aggregatePriorityState(
    for children: [InspectorFileTreeNode]
  ) -> InspectorFilePriorityState {
    guard let first = children.first else { return .uniform(.normal) }
    guard case .uniform(let firstPriority) = first.priorityState else {
      return .mixed
    }
    for child in children.dropFirst() {
      guard case .uniform(let childPriority) = child.priorityState,
        childPriority == firstPriority
      else {
        return .mixed
      }
    }
    return .uniform(firstPriority)
  }
}
