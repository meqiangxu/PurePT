import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
private final class MockLocalFileOpener: LocalFileOpening {
  var isIINAInstalled: Bool
  var defaultAppResult: Result<Void, LocalFileOpenError> = .success(())
  var iinaResult: Result<Void, LocalFileOpenError> = .success(())
  var revealResult: Result<Void, LocalFileOpenError> = .success(())

  private(set) var openedDefaultAppURLs: [URL] = []
  private(set) var openedIINAURLs: [URL] = []
  private(set) var revealedFinderURLs: [URL] = []

  init(isIINAInstalled: Bool = true) {
    self.isIINAInstalled = isIINAInstalled
  }

  func iinaApplicationURL() -> URL? {
    isIINAInstalled ? URL(fileURLWithPath: "/Applications/IINA.app") : nil
  }

  func openWithDefaultApp(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    openedDefaultAppURLs.append(fileURL)
    return defaultAppResult
  }

  func openInIINA(_ fileURL: URL) async -> Result<Void, LocalFileOpenError> {
    openedIINAURLs.append(fileURL)
    if !isIINAInstalled {
      return .failure(.iinaNotInstalled)
    }
    return iinaResult
  }

  func revealInFinder(_ url: URL) async -> Result<Void, LocalFileOpenError> {
    revealedFinderURLs.append(url)
    return revealResult
  }
}

@Suite("Local File Playback and Path Mapping")
struct LocalFilePlaybackAndPathMappingTests {
  private func makeTorrent(
    id: Int = 1,
    name: String = "Movie.2024.mkv",
    downloadDir: String = "/downloads",
    files: [TorrentFile] = [],
    fileStats: [TorrentFileStat] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 0,
      files: files,
      fileStats: fileStats
    )
  }

  @Test("Remote-to-local prefix mapping resolves exact, nested, and normalized paths")
  func remoteToLocalMappingBasics() {
    let remoteProfile = ServerProfile(
      name: "NAS",
      host: "192.168.1.50",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/volume1/Media/", localMountPrefix: "/Volumes//Media/")
      ]
    )

    let exact = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/Media",
      profile: remoteProfile
    )
    #expect(exact?.path == "/Volumes/Media")

    let nested = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/Media/Movies/4K/",
      profile: remoteProfile
    )
    #expect(nested?.path == "/Volumes/Media/Movies/4K")

    let nonBoundary = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/Media2/Movies",
      profile: remoteProfile
    )
    #expect(nonBoundary == nil)
  }

  @Test("Longest matching remote prefix wins regardless of mapping order")
  func longestPrefixPrecedence() {
    let general = RemotePathMapping(remotePrefix: "/volume1", localMountPrefix: "/Volumes/Vol1")
    let specific = RemotePathMapping(
      remotePrefix: "/volume1/Media",
      localMountPrefix: "/Volumes/Media"
    )

    let profileOrderA = ServerProfile(
      name: "NAS A",
      host: "192.168.1.50",
      remotePathMappings: [general, specific]
    )
    let profileOrderB = ServerProfile(
      name: "NAS B",
      host: "192.168.1.50",
      remotePathMappings: [specific, general]
    )

    let resolvedA = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/Media/Shows",
      profile: profileOrderA
    )
    let resolvedB = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/Media/Shows",
      profile: profileOrderB
    )

    #expect(resolvedA?.path == "/Volumes/Media/Shows")
    #expect(resolvedB?.path == "/Volumes/Media/Shows")
  }

  @Test("Root mapping fallback, local profile fallback, and invalid mappings")
  func rootAndLocalFallbacks() {
    let rootMappedRemote = ServerProfile(
      name: "Seedbox",
      host: "seedbox.example.com",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/", localMountPrefix: "/Volumes/Seedbox")
      ]
    )
    let mapped = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/data/torrents",
      profile: rootMappedRemote
    )
    #expect(mapped?.path == "/Volumes/Seedbox/data/torrents")

    let unmappedRemote = ServerProfile(
      name: "Unmapped NAS",
      host: "192.168.1.50",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "relative/path", localMountPrefix: "/Volumes/Media"),
        RemotePathMapping(remotePrefix: "/volume1/../etc", localMountPrefix: "/Volumes/Media"),
        RemotePathMapping(remotePrefix: "/volume1/Media", localMountPrefix: "Volumes/Media"),
      ]
    )
    #expect(
      LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: "/volume1/Media",
        profile: unmappedRemote
      ) == nil
    )

    let localProfile = ServerProfile(name: "Local", host: "127.0.0.1")
    let localDir = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/Users/test/Downloads",
      profile: localProfile
    )
    #expect(localDir?.path == "/Users/test/Downloads")

    let dockerLocalProfile = ServerProfile(
      name: "Local Docker",
      host: "localhost",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/downloads", localMountPrefix: "/Users/test/Downloads")
      ]
    )
    let dockerDir = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/downloads/movies",
      profile: dockerLocalProfile
    )
    #expect(dockerDir?.path == "/Users/test/Downloads/movies")
  }

  @Test("Path traversal and malformed paths are rejected while valid names succeed")
  func pathTraversalGuards() {
    let base = URL(fileURLWithPath: "/Volumes/Media/Downloads", isDirectory: true)

    let maliciousRelativePaths = [
      "../secret.mkv",
      "a/../../etc/passwd",
      "/etc/passwd",
      "..",
      ".",
      "",
      "///",
      "..\\secret.mkv",
      "\\etc\\passwd",
      "movie\0.mkv",
    ]

    for badPath in maliciousRelativePaths {
      #expect(LocalFilePathResolver.resolveRelativePath(badPath, within: base) == nil)
    }

    let localProfile = ServerProfile(name: "Local", host: "127.0.0.1")
    #expect(
      LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: "relative/downloads",
        profile: localProfile
      ) == nil
    )
    #expect(
      LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: "/Users/test/../etc",
        profile: localProfile
      ) == nil
    )

    let maliciousTorrent = makeTorrent(
      name: "../../etc/passwd",
      downloadDir: "/Users/test/Downloads"
    )
    let rootResult = LocalFilePathResolver.resolveTorrentRoot(
      torrent: maliciousTorrent,
      profile: localProfile
    )
    #expect(rootResult?.baseDirectory.path == "/Users/test/Downloads")
    #expect(rootResult?.targetURL == nil)

    let benignNames = [
      "Film..2024.mkv",
      "Season 01 [1080p]/Episode 01 (测试).mkv",
      ".hidden-nfo.nfo",
    ]
    for goodPath in benignNames {
      let resolved = LocalFilePathResolver.resolveRelativePath(goodPath, within: base)
      #expect(resolved != nil)
    }
  }

  @Test("Playable file resolution gates on completion and local disk existence")
  func completionAndDiskExistenceGating() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-Issue38-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let movieDir = tempRoot.appendingPathComponent("MoviePack", isDirectory: true)
    try FileManager.default.createDirectory(at: movieDir, withIntermediateDirectories: true)
    let completedFileURL = movieDir.appendingPathComponent("feature.mkv", isDirectory: false)
    try Data("video".utf8).write(to: completedFileURL)

    let incompleteFileURL = movieDir.appendingPathComponent("extras.mkv", isDirectory: false)
    try Data("part".utf8).write(to: incompleteFileURL)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1")
    let torrent = makeTorrent(
      name: "MoviePack",
      downloadDir: tempRoot.path,
      files: [
        TorrentFile(name: "MoviePack/feature.mkv", length: 100, bytesCompleted: 100),
        TorrentFile(name: "MoviePack/extras.mkv", length: 100, bytesCompleted: 50),
        TorrentFile(name: "MoviePack/missing.mkv", length: 100, bytesCompleted: 100),
        TorrentFile(name: "../outside.mkv", length: 100, bytesCompleted: 100),
      ],
      fileStats: [
        TorrentFileStat(bytesCompleted: 100, wanted: true, priority: 0),
        TorrentFileStat(bytesCompleted: 50, wanted: true, priority: 0),
        TorrentFileStat(bytesCompleted: 100, wanted: true, priority: 0),
        TorrentFileStat(bytesCompleted: 100, wanted: true, priority: 0),
      ]
    )

    let entries = torrent.fileEntries
    #expect(entries.count == 4)

    let resolvedCompleted = LocalFilePathResolver.resolvePlayableFile(
      torrent: torrent,
      entry: entries[0],
      profile: profile
    )
    #expect(resolvedCompleted?.standardizedFileURL == completedFileURL.standardizedFileURL)

    #expect(
      LocalFilePathResolver.resolvePlayableFile(
        torrent: torrent,
        entry: entries[1],
        profile: profile
      ) == nil
    )

    #expect(
      LocalFilePathResolver.resolvePlayableFile(
        torrent: torrent,
        entry: entries[2],
        profile: profile
      ) == nil
    )

    let tree = InspectorFileTreeBuilder.buildTree(from: entries)
    func findNode(in nodes: [InspectorFileTreeNode], relativePath: String) -> InspectorFileTreeNode?
    {
      for node in nodes {
        if !node.isDirectory, node.relativePath == relativePath {
          return node
        }
        if let found = findNode(in: node.children, relativePath: relativePath) {
          return found
        }
      }
      return nil
    }
    let traversalNode = findNode(in: tree, relativePath: "../outside.mkv")
    #expect(traversalNode?.relativePath == "../outside.mkv")
    #expect(traversalNode?.isCompleted == true)
    if let traversalPath = traversalNode?.relativePath {
      #expect(LocalFilePathResolver.resolveRelativePath(traversalPath, within: tempRoot) == nil)
    }
  }

  @Test("ServerProfile Codable preserves backward compatibility and remotePathMappings")
  func serverProfileCodableRoundTrip() throws {
    let legacyJSON = """
      {
        "id": "11111111-1111-1111-1111-111111111111",
        "name": "Legacy NAS",
        "host": "192.168.1.20",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": false,
        "username": "",
        "downloadDirPresets": ["/volume1/PT"]
      }
      """
    let legacyData = Data(legacyJSON.utf8)
    let decodedLegacy = try JSONDecoder().decode(ServerProfile.self, from: legacyData)
    #expect(decodedLegacy.remotePathMappings.isEmpty)

    let modern = ServerProfile(
      name: "Modern NAS",
      host: "192.168.1.20",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/volume1/Media", localMountPrefix: "/Volumes/Media")
      ]
    )
    let encoded = try JSONEncoder().encode(modern)
    let decodedModern = try JSONDecoder().decode(ServerProfile.self, from: encoded)
    #expect(decodedModern.remotePathMappings == modern.remotePathMappings)
  }

  @Test("AppState local file actions dispatch to LocalFileOpening and surface errors")
  @MainActor
  func appStateLocalFileActions() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-AppState-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fileURL = tempRoot.appendingPathComponent("sample.mkv", isDirectory: false)
    try Data("data".utf8).write(to: fileURL)

    let opener = MockLocalFileOpener(isIINAInstalled: true)
    let profile = ServerProfile(name: "Local", host: "127.0.0.1")
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "localPlayback")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      localFileOpener: opener
    )

    #expect(appState.isIINAInstalled == true)

    await appState.openLocalFileWithDefaultApp(fileURL)
    #expect(opener.openedDefaultAppURLs == [fileURL])
    #expect(appState.actionNotice == nil)

    await appState.openLocalFileInIINA(fileURL)
    #expect(opener.openedIINAURLs == [fileURL])
    #expect(appState.actionNotice == nil)

    let torrent = makeTorrent(name: "sample.mkv", downloadDir: tempRoot.path)
    await appState.revealTorrentInFinder(torrent)
    #expect(opener.revealedFinderURLs.last?.standardizedFileURL == fileURL.standardizedFileURL)

    opener.defaultAppResult = .failure(.failedToOpenWithDefaultApp("sample.mkv"))
    await appState.openLocalFileWithDefaultApp(fileURL)
    #expect(appState.actionNotice?.style == .error)

    opener.isIINAInstalled = false
    #expect(appState.isIINAInstalled == false)
    await appState.openLocalFileInIINA(fileURL)
    #expect(appState.actionNotice?.style == .error)

    let missingTorrent = makeTorrent(name: "missing.mkv", downloadDir: "/nonexistent/mount/path")
    await appState.revealTorrentInFinder(missingTorrent)
    #expect(appState.actionNotice?.style == .warning)
  }
}
