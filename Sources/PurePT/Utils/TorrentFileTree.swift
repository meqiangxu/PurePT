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

struct InspectorFileTopologyNode: Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let relativePath: String
  let isDirectory: Bool
  let fileIndex: Int?
  let fileCategory: TorrentFileCategory
  let totalBytes: Int64
  let totalFileCount: Int
  let descendantFileIndices: [Int]
  let children: [InspectorFileTopologyNode]
}

struct InspectorFileTreeTopology: Equatable, Sendable {
  let roots: [InspectorFileTopologyNode]
  let allIndices: [Int]
  let allDirIDs: Set<String>
  let topLevelDirIDs: Set<String>
  let totalBytes: Int64
  let fileCount: Int

  static let empty = InspectorFileTreeTopology(
    roots: [],
    allIndices: [],
    allDirIDs: [],
    topLevelDirIDs: [],
    totalBytes: 0,
    fileCount: 0
  )
}

struct FlattenedInspectorTopologyRow: Identifiable, Hashable, Sendable {
  let node: InspectorFileTopologyNode
  let depth: Int

  var id: String { node.id }
}

struct InspectorFileNodeMetrics: Equatable, Hashable, Sendable {
  let completedBytes: Int64
  let totalBytes: Int64
  let wantedState: TorrentFileSelectionState
  let wantedFileCount: Int
  let totalFileCount: Int
  let priorityState: InspectorFilePriorityState

  var progress: Double {
    guard totalBytes > 0 else { return 1.0 }
    return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
  }

  var isCompleted: Bool {
    totalBytes >= 0 && completedBytes >= totalBytes
  }

  static let empty = InspectorFileNodeMetrics(
    completedBytes: 0,
    totalBytes: 0,
    wantedState: .none,
    wantedFileCount: 0,
    totalFileCount: 0,
    priorityState: .uniform(.normal)
  )
}

struct InspectorFileStatsSnapshot: Equatable, Sendable {
  let metricsByNodeID: [String: InspectorFileNodeMetrics]
  let wantedCount: Int
  let wantedBytes: Int64
  let totalBytes: Int64
  let matchingWantedCount: Int

  static let empty = InspectorFileStatsSnapshot(
    metricsByNodeID: [:],
    wantedCount: 0,
    wantedBytes: 0,
    totalBytes: 0,
    matchingWantedCount: 0
  )
}

extension InspectorFileTreeBuilder {
  private final class MutableTopologyDirectory {
    let id: String
    let name: String
    let relativePath: String
    var subdirectories: [String: MutableTopologyDirectory] = [:]
    var files: [InspectorFileTopologyNode] = []

    init(id: String, name: String, relativePath: String) {
      self.id = id
      self.name = name
      self.relativePath = relativePath
    }

    func freeze(collectingDirIDs allDirIDs: inout Set<String>) -> InspectorFileTopologyNode {
      let childDirs = subdirectories.values.map { $0.freeze(collectingDirIDs: &allDirIDs) }
      let sortedChildren = (childDirs + files).sorted(by: Self.compareNodes)
      let totalBytes = sortedChildren.reduce(Int64(0)) { $0.saturatingAdding($1.totalBytes) }
      let totalCount = sortedChildren.reduce(0) { $0 + $1.totalFileCount }
      let indices = sortedChildren.flatMap(\.descendantFileIndices)

      if !id.isEmpty, id != "dir:" {
        allDirIDs.insert(id)
      }

      return InspectorFileTopologyNode(
        id: id,
        name: name,
        relativePath: relativePath,
        isDirectory: true,
        fileIndex: nil,
        fileCategory: .other,
        totalBytes: totalBytes,
        totalFileCount: totalCount,
        descendantFileIndices: indices,
        children: sortedChildren
      )
    }

    private static func compareNodes(
      _ lhs: InspectorFileTopologyNode,
      _ rhs: InspectorFileTopologyNode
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

  static func buildTopology(from files: [TorrentFile]) -> InspectorFileTreeTopology {
    guard !files.isEmpty else { return .empty }
    let root = MutableTopologyDirectory(id: "dir:", name: "", relativePath: "")
    var allIndices: [Int] = []
    allIndices.reserveCapacity(files.count)
    var totalBytes: Int64 = 0

    for (index, file) in files.enumerated() {
      allIndices.append(index)
      let safeLength = max(0, file.length)
      totalBytes = totalBytes.saturatingAdding(safeLength)

      let parsed = splitPathComponents(file.name)
      let components = parsed.isEmpty ? ["File \(index + 1)"] : parsed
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
            let next = MutableTopologyDirectory(
              id: folderID,
              name: folderName,
              relativePath: folderRelativePath
            )
            current.subdirectories[folderName] = next
            current = next
          }
        }
      }

      let fileName = components.last ?? "File \(index + 1)"
      let fileNode = InspectorFileTopologyNode(
        id: "file:\(index)",
        name: fileName,
        relativePath: file.name,
        isDirectory: false,
        fileIndex: index,
        fileCategory: TorrentFileCategory.detect(forFileName: fileName),
        totalBytes: safeLength,
        totalFileCount: 1,
        descendantFileIndices: [index],
        children: []
      )
      current.files.append(fileNode)
    }

    var allDirIDs = Set<String>()
    let frozenRoot = root.freeze(collectingDirIDs: &allDirIDs)
    let topLevelDirIDs = Set(frozenRoot.children.filter(\.isDirectory).map(\.id))
    return InspectorFileTreeTopology(
      roots: frozenRoot.children,
      allIndices: allIndices,
      allDirIDs: allDirIDs,
      topLevelDirIDs: topLevelDirIDs,
      totalBytes: totalBytes,
      fileCount: files.count
    )
  }

  static func targetWantedValue(forToggling metrics: InspectorFileNodeMetrics) -> Bool {
    metrics.wantedState != .all
  }

  static func allDirectoryIDs(in nodes: [InspectorFileTopologyNode]) -> Set<String> {
    var ids = Set<String>()
    func visit(_ list: [InspectorFileTopologyNode]) {
      for node in list where node.isDirectory {
        ids.insert(node.id)
        visit(node.children)
      }
    }
    visit(nodes)
    return ids
  }

  static func filterTopology(
    _ nodes: [InspectorFileTopologyNode],
    query: String
  ) -> [InspectorFileTopologyNode] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nodes }

    var result: [InspectorFileTopologyNode] = []
    for node in nodes {
      if node.name.localizedCaseInsensitiveContains(trimmed)
        || node.relativePath.localizedCaseInsensitiveContains(trimmed)
      {
        result.append(node)
        continue
      }
      if node.isDirectory {
        let filteredChildren = filterTopology(node.children, query: trimmed)
        if !filteredChildren.isEmpty {
          let totalBytes = filteredChildren.reduce(Int64(0)) { $0.saturatingAdding($1.totalBytes) }
          let totalCount = filteredChildren.reduce(0) { $0 + $1.totalFileCount }
          let indices = filteredChildren.flatMap(\.descendantFileIndices)

          result.append(
            InspectorFileTopologyNode(
              id: node.id,
              name: node.name,
              relativePath: node.relativePath,
              isDirectory: true,
              fileIndex: nil,
              fileCategory: .other,
              totalBytes: totalBytes,
              totalFileCount: totalCount,
              descendantFileIndices: indices,
              children: filteredChildren
            )
          )
        }
      }
    }
    return result
  }

  static func flattenedVisibleTopologyRows(
    from nodes: [InspectorFileTopologyNode],
    expandedDirectoryIDs: Set<String>
  ) -> [FlattenedInspectorTopologyRow] {
    var rows: [FlattenedInspectorTopologyRow] = []
    func visit(_ list: [InspectorFileTopologyNode], depth: Int) {
      for node in list {
        rows.append(FlattenedInspectorTopologyRow(node: node, depth: depth))
        if node.isDirectory, expandedDirectoryIDs.contains(node.id) {
          visit(node.children, depth: depth + 1)
        }
      }
    }
    visit(nodes, depth: 0)
    return rows
  }

  static func fileIndices(in nodes: [InspectorFileTopologyNode]) -> [Int] {
    nodes.flatMap(\.descendantFileIndices)
  }

  static func computeStats(
    for displayedNodes: [InspectorFileTopologyNode],
    files: [TorrentFile],
    fileStats: [TorrentFileStat],
    matchingIndices: [Int]
  ) -> InspectorFileStatsSnapshot {
    guard !files.isEmpty else { return .empty }

    var wantedCount = 0
    var wantedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    for index in files.indices {
      let safeLength = max(0, files[index].length)
      totalBytes = totalBytes.saturatingAdding(safeLength)
      let wanted = index < fileStats.count ? fileStats[index].wanted : true
      if wanted {
        wantedCount += 1
        wantedBytes = wantedBytes.saturatingAdding(safeLength)
      }
    }

    var matchingWantedCount = 0
    for index in matchingIndices where index >= 0 && index < files.count {
      let wanted = index < fileStats.count ? fileStats[index].wanted : true
      if wanted {
        matchingWantedCount += 1
      }
    }

    var metricsByNodeID: [String: InspectorFileNodeMetrics] = [:]
    metricsByNodeID.reserveCapacity(displayedNodes.count)

    @discardableResult
    func visit(_ node: InspectorFileTopologyNode) -> InspectorFileNodeMetrics {
      if !node.isDirectory, let fileIndex = node.fileIndex,
        fileIndex >= 0, fileIndex < files.count
      {
        let file = files[fileIndex]
        let stat =
          fileIndex < fileStats.count
          ? fileStats[fileIndex] : TorrentFileStat(bytesCompleted: file.bytesCompleted)
        let safeTotal = max(0, file.length)
        let rawCompleted = max(file.bytesCompleted, stat.bytesCompleted)
        let safeCompleted = min(max(0, rawCompleted), safeTotal)
        let priority = TorrentFilePriority(rawValue: stat.priority) ?? .normal
        let metrics = InspectorFileNodeMetrics(
          completedBytes: safeCompleted,
          totalBytes: safeTotal,
          wantedState: stat.wanted ? .all : .none,
          wantedFileCount: stat.wanted ? 1 : 0,
          totalFileCount: 1,
          priorityState: .uniform(priority)
        )
        metricsByNodeID[node.id] = metrics
        return metrics
      }

      var dirTotalBytes: Int64 = 0
      var dirCompletedBytes: Int64 = 0
      var dirWantedCount = 0
      var dirTotalCount = 0
      var firstPriority: TorrentFilePriority?
      var isMixedPriority = false

      for child in node.children {
        let childMetrics = visit(child)
        dirTotalBytes = dirTotalBytes.saturatingAdding(childMetrics.totalBytes)
        dirCompletedBytes = dirCompletedBytes.saturatingAdding(childMetrics.completedBytes)
        dirWantedCount += childMetrics.wantedFileCount
        dirTotalCount += childMetrics.totalFileCount
        if !isMixedPriority {
          switch childMetrics.priorityState {
          case .mixed:
            isMixedPriority = true
          case .uniform(let p):
            if let existing = firstPriority {
              if existing != p {
                isMixedPriority = true
              }
            } else {
              firstPriority = p
            }
          }
        }
      }

      let wantedState: TorrentFileSelectionState
      if dirTotalCount == 0 || dirWantedCount == 0 {
        wantedState = .none
      } else if dirWantedCount == dirTotalCount {
        wantedState = .all
      } else {
        wantedState = .some
      }

      let priorityState: InspectorFilePriorityState =
        isMixedPriority ? .mixed : .uniform(firstPriority ?? .normal)

      let metrics = InspectorFileNodeMetrics(
        completedBytes: dirCompletedBytes,
        totalBytes: dirTotalBytes,
        wantedState: wantedState,
        wantedFileCount: dirWantedCount,
        totalFileCount: dirTotalCount,
        priorityState: priorityState
      )
      metricsByNodeID[node.id] = metrics
      return metrics
    }

    for node in displayedNodes {
      visit(node)
    }

    return InspectorFileStatsSnapshot(
      metricsByNodeID: metricsByNodeID,
      wantedCount: wantedCount,
      wantedBytes: wantedBytes,
      totalBytes: totalBytes,
      matchingWantedCount: matchingWantedCount
    )
  }
}

@MainActor
final class InspectorFileTreeCacheStore {
  struct Snapshot: Equatable {
    let topology: InspectorFileTreeTopology
    let displayedTreeNodes: [InspectorFileTopologyNode]
    let effectiveExpandedIDs: Set<String>
    let visibleRows: [FlattenedInspectorTopologyRow]
    let matchingIndices: [Int]
    let stats: InspectorFileStatsSnapshot
  }

  private struct TopologyKey: Equatable {
    let identityKey: String
    let fileCount: Int
    let firstFileName: String?
    let lastFileName: String?
    let totalLengthSignature: Int64
  }

  private struct ViewKey: Equatable {
    let topologyGeneration: Int
    let searchQuery: String
    let expandedDirIDs: Set<String>
  }

  private struct StatsKey: Equatable {
    let viewGeneration: Int
    let fileStats: [TorrentFileStat]
    let filesBytesSignature: Int
  }

  private var topologyKey: TopologyKey?
  private var topology: InspectorFileTreeTopology = .empty
  private var topologyGeneration: Int = 0

  private var viewKey: ViewKey?
  private var displayedTreeNodes: [InspectorFileTopologyNode] = []
  private var effectiveExpandedIDs: Set<String> = []
  private var visibleRows: [FlattenedInspectorTopologyRow] = []
  private var matchingIndices: [Int] = []
  private var viewGeneration: Int = 0

  private var statsKey: StatsKey?
  private var stats: InspectorFileStatsSnapshot = .empty

  internal private(set) var topologyBuildCountForTesting: Int = 0
  internal private(set) var viewBuildCountForTesting: Int = 0
  internal private(set) var statsBuildCountForTesting: Int = 0

  func resolve(
    identityKey: String,
    files: [TorrentFile],
    fileStats: [TorrentFileStat],
    searchQuery: String,
    expandedDirIDs: Set<String>
  ) -> Snapshot {
    let lengthSig = files.reduce(into: Int64(0)) { $0 &+= $1.length }
    let nextTopologyKey = TopologyKey(
      identityKey: identityKey,
      fileCount: files.count,
      firstFileName: files.first?.name,
      lastFileName: files.last?.name,
      totalLengthSignature: lengthSig
    )

    if topologyKey != nextTopologyKey {
      topologyKey = nextTopologyKey
      topology = InspectorFileTreeBuilder.buildTopology(from: files)
      topologyGeneration += 1
      topologyBuildCountForTesting += 1
    }

    let nextViewKey = ViewKey(
      topologyGeneration: topologyGeneration,
      searchQuery: searchQuery,
      expandedDirIDs: expandedDirIDs
    )
    if viewKey != nextViewKey {
      viewKey = nextViewKey
      let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
      let isFiltering = !trimmedQuery.isEmpty
      displayedTreeNodes =
        isFiltering
        ? InspectorFileTreeBuilder.filterTopology(topology.roots, query: trimmedQuery)
        : topology.roots
      effectiveExpandedIDs =
        isFiltering
        ? InspectorFileTreeBuilder.allDirectoryIDs(in: displayedTreeNodes)
        : expandedDirIDs
      visibleRows = InspectorFileTreeBuilder.flattenedVisibleTopologyRows(
        from: displayedTreeNodes,
        expandedDirectoryIDs: effectiveExpandedIDs
      )
      matchingIndices =
        isFiltering
        ? InspectorFileTreeBuilder.fileIndices(in: displayedTreeNodes)
        : topology.allIndices
      viewGeneration += 1
      viewBuildCountForTesting += 1
    }

    var hasher = Hasher()
    hasher.combine(files.count)
    for file in files {
      hasher.combine(file.bytesCompleted)
    }
    let nextStatsKey = StatsKey(
      viewGeneration: viewGeneration,
      fileStats: fileStats,
      filesBytesSignature: hasher.finalize()
    )
    if statsKey != nextStatsKey {
      statsKey = nextStatsKey
      stats = InspectorFileTreeBuilder.computeStats(
        for: displayedTreeNodes,
        files: files,
        fileStats: fileStats,
        matchingIndices: matchingIndices
      )
      statsBuildCountForTesting += 1
    }

    return Snapshot(
      topology: topology,
      displayedTreeNodes: displayedTreeNodes,
      effectiveExpandedIDs: effectiveExpandedIDs,
      visibleRows: visibleRows,
      matchingIndices: matchingIndices,
      stats: stats
    )
  }
}

struct InspectorLocalFileScanResult: Equatable, Sendable {
  let urls: [String: URL]
  let linkCounts: [String: Int]
  let probedNodeCount: Int
  let truncated: Bool
}

enum InspectorLocalFileScanner: Sendable {
  static let defaultMaxProbedNodes = 500

  static func scan(
    rows: [FlattenedInspectorTopologyRow],
    metricsByNodeID: [String: InspectorFileNodeMetrics],
    baseDirectory: URL,
    maxNodes: Int = defaultMaxProbedNodes
  ) -> InspectorLocalFileScanResult {
    let cap = max(0, maxNodes)
    var urls: [String: URL] = [:]
    var linkCounts: [String: Int] = [:]
    var probedNodeCount = 0
    var truncated = false
    let fileManager = FileManager.default

    for row in rows {
      if Task.isCancelled { break }
      let node = row.node
      if node.isDirectory {
        guard probedNodeCount < cap else {
          truncated = true
          break
        }
        probedNodeCount += 1
        if let url = LocalFilePathResolver.resolveRelativePath(
          node.relativePath,
          within: baseDirectory
        ), fileManager.fileExists(atPath: url.path) {
          urls[node.id] = url
        }
      } else if metricsByNodeID[node.id]?.isCompleted == true {
        guard probedNodeCount < cap else {
          truncated = true
          break
        }
        probedNodeCount += 1
        if let url = LocalFilePathResolver.resolveRelativePath(
          node.relativePath,
          within: baseDirectory
        ), fileManager.fileExists(atPath: url.path) {
          urls[node.id] = url
          if let links = HardlinkDetector.regularFileLinkCount(atPath: url.path), links > 1 {
            linkCounts[node.id] = links
          }
        }
      }
    }

    return InspectorLocalFileScanResult(
      urls: urls,
      linkCounts: linkCounts,
      probedNodeCount: probedNodeCount,
      truncated: truncated
    )
  }
}
