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
      return partial + (fileSizesByIndex[index] ?? 0)
    }
  }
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
      let totalSize = sortedChildren.reduce(Int64(0)) { $0 + $1.sizeBytes }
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

  static func buildTree(from files: [TorrentParsedFile]) -> [TorrentFileTreeNode] {
    guard !files.isEmpty else { return [] }
    let root = MutableDirectory(id: "dir:", name: "")

    for file in files {
      let components =
        file.pathComponents.isEmpty ? ["File \(file.index + 1)"] : file.pathComponents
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
      selectedIndices.contains(file.index) ? partial + max(0, file.length) : partial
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
}
