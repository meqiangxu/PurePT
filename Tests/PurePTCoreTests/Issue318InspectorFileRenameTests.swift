import Foundation
import Testing

@testable import PurePTCore

private final class Issue318MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try lock.withLock { handler }(request)
  }
}

private final class Issue318MutableFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Bool

  init(_ initial: Bool) {
    value = initial
  }

  func get() -> Bool {
    lock.withLock { value }
  }

  func set(_ next: Bool) {
    lock.withLock { value = next }
  }
}

private func makeIssue318HTTPResponse(
  url: URL,
  statusCode: Int = 200,
  headers: [String: String] = [:]
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
  )
}

@Suite("Issue 318 Inspector File Rename Tests")
struct Issue318InspectorFileRenameTests {
  @Test("Middle-file rename invalidates topology, view, search, and stats caches")
  @MainActor
  func middleFileRenameInvalidatesCacheAndSearch() {
    let store = InspectorFileTreeCacheStore()
    let initialFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 0),
      TorrentFile(name: "old.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 0),
    ]

    let first = store.resolve(
      identityKey: "hash-318",
      files: initialFiles,
      fileStats: [],
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 1)
    #expect(store.statsBuildCountForTesting == 1)
    #expect(first.visibleRows.map(\.node.name) == ["A", "old.mp4", "Z"])

    let renamedFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 0),
      TorrentFile(name: "renamed.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 0),
    ]

    let second = store.resolve(
      identityKey: "hash-318",
      files: renamedFiles,
      fileStats: [],
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
    #expect(store.viewBuildCountForTesting == 2)
    #expect(store.statsBuildCountForTesting == 2)
    #expect(second.visibleRows.map(\.node.name) == ["A", "renamed.mp4", "Z"])

    let renamedSearch = store.resolve(
      identityKey: "hash-318",
      files: renamedFiles,
      fileStats: [],
      searchQuery: "renamed",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
    #expect(store.viewBuildCountForTesting == 3)
    #expect(renamedSearch.matchingIndices == [1])

    let oldSearch = store.resolve(
      identityKey: "hash-318",
      files: renamedFiles,
      fileStats: [],
      searchQuery: "old",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
    #expect(store.viewBuildCountForTesting == 4)
    #expect(oldSearch.matchingIndices.isEmpty)
  }

  @Test("Reordered paths with unchanged endpoints, count, and length invalidate search indices")
  @MainActor
  func reorderedPathsInvalidateCacheAndAlignSearchIndices() {
    let store = InspectorFileTreeCacheStore()
    let initialFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 0),
      TorrentFile(name: "b.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "c.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 0),
    ]

    let initialSearch = store.resolve(
      identityKey: "hash-reorder",
      files: initialFiles,
      fileStats: [],
      searchQuery: "b.mp4",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(initialSearch.matchingIndices == [1])

    let reorderedFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 0),
      TorrentFile(name: "c.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "b.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 0),
    ]

    let reorderedSearchB = store.resolve(
      identityKey: "hash-reorder",
      files: reorderedFiles,
      fileStats: [],
      searchQuery: "b.mp4",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
    #expect(reorderedSearchB.matchingIndices == [2])

    let reorderedSearchC = store.resolve(
      identityKey: "hash-reorder",
      files: reorderedFiles,
      fileStats: [],
      searchQuery: "c.mp4",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
    #expect(reorderedSearchC.matchingIndices == [1])
  }

  @Test("Per-file length swap with identical aggregate length invalidates topology")
  @MainActor
  func perFileLengthSwapInvalidatesTopology() {
    let store = InspectorFileTreeCacheStore()
    let initialFiles = [
      TorrentFile(name: "A", length: 10, bytesCompleted: 0),
      TorrentFile(name: "mid.bin", length: 20, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 30, bytesCompleted: 0),
    ]
    let first = store.resolve(
      identityKey: "hash-len",
      files: initialFiles,
      fileStats: [],
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(first.stats.metricsByNodeID["file:1"]?.totalBytes == 20)

    let swappedLengthFiles = [
      TorrentFile(name: "A", length: 10, bytesCompleted: 0),
      TorrentFile(name: "mid.bin", length: 25, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 25, bytesCompleted: 0),
    ]
    let second = store.resolve(
      identityKey: "hash-len",
      files: swappedLengthFiles,
      fileStats: [],
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 2)
    #expect(store.viewBuildCountForTesting == 2)
    #expect(store.statsBuildCountForTesting == 2)
    #expect(second.stats.metricsByNodeID["file:1"]?.totalBytes == 25)
    #expect(second.stats.metricsByNodeID["file:2"]?.totalBytes == 25)
  }

  @Test("Unchanged topology hits cache on identical and progress-only refreshes")
  @MainActor
  func unchangedTopologyHitsCacheOnProgressOnlyRefresh() {
    let store = InspectorFileTreeCacheStore()
    let files = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 0),
      TorrentFile(name: "mid.mp4", length: 42, bytesCompleted: 0),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 0),
    ]
    let stats = [
      TorrentFileStat(bytesCompleted: 0, wanted: true, priority: 0),
      TorrentFileStat(bytesCompleted: 0, wanted: true, priority: 0),
      TorrentFileStat(bytesCompleted: 0, wanted: true, priority: 0),
    ]

    _ = store.resolve(
      identityKey: "hash-cache",
      files: files,
      fileStats: stats,
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 1)
    #expect(store.statsBuildCountForTesting == 1)

    // Identical input hits all three cache tiers.
    _ = store.resolve(
      identityKey: "hash-cache",
      files: files,
      fileStats: stats,
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 1)
    #expect(store.statsBuildCountForTesting == 1)

    // Progress-only update skips topology and view rebuilds.
    let progressedFiles = [
      TorrentFile(name: "A", length: 42, bytesCompleted: 42),
      TorrentFile(name: "mid.mp4", length: 42, bytesCompleted: 21),
      TorrentFile(name: "Z", length: 42, bytesCompleted: 0),
    ]
    let progressedStats = [
      TorrentFileStat(bytesCompleted: 42, wanted: true, priority: 0),
      TorrentFileStat(bytesCompleted: 21, wanted: true, priority: 0),
      TorrentFileStat(bytesCompleted: 0, wanted: false, priority: 0),
    ]
    let refreshed = store.resolve(
      identityKey: "hash-cache",
      files: progressedFiles,
      fileStats: progressedStats,
      searchQuery: "",
      expandedDirIDs: []
    )
    #expect(store.topologyBuildCountForTesting == 1)
    #expect(store.viewBuildCountForTesting == 1)
    #expect(store.statsBuildCountForTesting == 2)
    #expect(refreshed.stats.wantedCount == 2)
    #expect(refreshed.stats.metricsByNodeID["file:1"]?.completedBytes == 21)
  }

  @Test("qBittorrent file-stat fetch reuses decoded file paths")
  func qbittorrentFileStatsFetchReusesFilePaths() async throws {
    let hash = "0123456789abcdef0123456789abcdef01234567"
    let renamed = Issue318MutableFlag(false)
    let profile = ServerProfile(
      name: "qBit-318",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )

    let transport = Issue318MockTransport { request in
      let url = try #require(request.url)
      let path = url.path
      if path.hasSuffix("/api/v2/auth/login") {
        return (
          Data("Ok.".utf8),
          try makeIssue318HTTPResponse(url: url, headers: ["Set-Cookie": "SID=test-sid; Path=/"])
        )
      }
      if path.hasSuffix("/api/v2/sync/maindata") {
        let payload = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(hash)": {
                "name": "Sample",
                "size": 126,
                "progress": 0.5,
                "state": "downloading",
                "save_path": "/downloads"
              }
            },
            "server_state": {}
          }
          """
        return (Data(payload.utf8), try makeIssue318HTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/info") {
        let payload = """
          [
            {
              "hash": "\(hash)",
              "name": "Sample",
              "size": 126,
              "progress": 0.5,
              "state": "downloading",
              "save_path": "/downloads"
            }
          ]
          """
        return (Data(payload.utf8), try makeIssue318HTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/properties") {
        let payload =
          #"{"save_path":"/downloads","piece_size":64,"pieces_num":2,"is_private":true}"#
        return (Data(payload.utf8), try makeIssue318HTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/files") {
        let midName = renamed.get() ? "renamed.mp4" : "old.mp4"
        let payload = """
          [
            {"index": 0, "name": "A", "size": 42, "progress": 1.0, "priority": 1},
            {"index": 1, "name": "\(midName)", "size": 42, "progress": 0.5, "priority": 1},
            {"index": 2, "name": "Z", "size": 42, "progress": 0.0, "priority": 0}
          ]
          """
        return (Data(payload.utf8), try makeIssue318HTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/trackers") {
        return (Data("[]".utf8), try makeIssue318HTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/torrents/pieceStates") {
        return (Data("[]".utf8), try makeIssue318HTTPResponse(url: url))
      }
      if path.hasSuffix("/api/v2/sync/torrentPeers") {
        return (Data("{\"peers\":{}}".utf8), try makeIssue318HTTPResponse(url: url))
      }
      return (Data("{}".utf8), try makeIssue318HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrents()

    let first = try await backend.getTorrents(
      ids: [TorrentID(hash)],
      includeFiles: false,
      includeFileStats: true,
      includePeers: false,
      includePieces: false
    )
    let firstTorrent = try #require(first.first)
    #expect(firstTorrent.files.map(\.name) == ["A", "old.mp4", "Z"])
    #expect(firstTorrent.fileStats.count == 3)

    renamed.set(true)
    let second = try await backend.getTorrents(
      ids: [TorrentID(hash)],
      includeFiles: false,
      includeFileStats: true,
      includePeers: false,
      includePieces: false
    )
    let secondTorrent = try #require(second.first)
    #expect(secondTorrent.files.map(\.name) == ["A", "renamed.mp4", "Z"])
    #expect(secondTorrent.fileStats.count == 3)
  }
}
