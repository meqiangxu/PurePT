import Foundation
import PurePTCore
import Testing

@Suite("DownloadDirectoryCatalog")
struct DownloadDirectorySuggestionsTests {
  private static func makeTorrent(
    id: String,
    downloadDir: String,
    addedDate: TimeInterval = 0
  ) -> Torrent {
    let paddedHash = id.padding(toLength: 40, withPad: "0", startingAt: 0)
    return Torrent(
      id: TorrentID(paddedHash),
      name: "Item-\(id)",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_024,
      downloadedEver: 1_024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: addedDate
    )
  }

  @Test("normalizePath trims whitespace, strips trailing slashes, preserves roots, rejects invalid")
  func testNormalizePath() {
    #expect(
      DownloadDirectoryCatalog.normalizePath("  /volume1/PT/Movies/  ") == "/volume1/PT/Movies")
    #expect(DownloadDirectoryCatalog.normalizePath("/volume1/PT/Movies///") == "/volume1/PT/Movies")
    #expect(DownloadDirectoryCatalog.normalizePath("/") == "/")
    #expect(DownloadDirectoryCatalog.normalizePath("///") == "/")
    #expect(DownloadDirectoryCatalog.normalizePath("C:\\") == "C:\\")
    #expect(DownloadDirectoryCatalog.normalizePath("C:\\\\") == "C:\\")
    #expect(DownloadDirectoryCatalog.normalizePath("D:/") == "D:/")
    #expect(DownloadDirectoryCatalog.normalizePath("D:\\PT\\Movies\\") == "D:\\PT\\Movies")
    #expect(DownloadDirectoryCatalog.normalizePath("") == nil)
    #expect(DownloadDirectoryCatalog.normalizePath("   \t ") == nil)
    #expect(DownloadDirectoryCatalog.normalizePath("/volume1/PT\0bad") == nil)
    #expect(DownloadDirectoryCatalog.normalizePath("/volume1/PT\nbad") == nil)
    #expect(DownloadDirectoryCatalog.normalizePath("/volume1/PT\rbad") == nil)
    #expect(DownloadDirectoryCatalog.normalizePath("/volume1/PT\r\nbad") == nil)
  }

  @Test("discoverDirectories aggregates trailing-slash variants and sorts deterministically")
  func testDiscoverDirectoriesSortingAndAggregation() {
    let torrents = [
      Self.makeTorrent(id: "1", downloadDir: "/volume1/PT/TV/", addedDate: 100),
      Self.makeTorrent(id: "2", downloadDir: "/volume1/PT/Movies", addedDate: 200),
      Self.makeTorrent(id: "3", downloadDir: " /volume1/PT/Movies/ ", addedDate: 500),
      Self.makeTorrent(id: "4", downloadDir: "/volume1/PT/Anime", addedDate: 300),
      Self.makeTorrent(id: "5", downloadDir: "/volume1/PT/Music", addedDate: 300),
      Self.makeTorrent(id: "6", downloadDir: "/volume1/PT/Docs", addedDate: .nan),
      Self.makeTorrent(id: "7", downloadDir: "   ", addedDate: 999),
      Self.makeTorrent(id: "8", downloadDir: "/bad\npath", addedDate: 999),
    ]

    let discovered = DownloadDirectoryCatalog.discoverDirectories(from: torrents)

    #expect(discovered.count == 5)
    // Count descending first: Movies (2)
    #expect(discovered[0].path == "/volume1/PT/Movies")
    #expect(discovered[0].torrentCount == 2)
    #expect(discovered[0].latestAddedDate == 500)
    // Equal count (1), recency descending (300), lexical tie-break: Anime before Music
    #expect(discovered[1].path == "/volume1/PT/Anime")
    #expect(discovered[2].path == "/volume1/PT/Music")
    // Then TV (100)
    #expect(discovered[3].path == "/volume1/PT/TV")
    // Then Docs (non-finite date clamped to 0)
    #expect(discovered[4].path == "/volume1/PT/Docs")
    #expect(discovered[4].latestAddedDate == 0)
  }

  @Test("buildSuggestions enforces daemonDefault > savedPreset > discovered and keeps counts")
  func testBuildSuggestionsPrecedenceAndCounts() {
    let torrents = [
      Self.makeTorrent(id: "a", downloadDir: "/volume1/default/", addedDate: 10),
      Self.makeTorrent(id: "b", downloadDir: "/volume1/default", addedDate: 20),
      Self.makeTorrent(id: "c", downloadDir: "/volume1/preset-b", addedDate: 30),
      Self.makeTorrent(id: "d", downloadDir: "/volume1/discovered-1", addedDate: 40),
      Self.makeTorrent(id: "e", downloadDir: "/volume1/discovered-1", addedDate: 50),
      Self.makeTorrent(id: "f", downloadDir: "/volume1/discovered-2", addedDate: 60),
    ]

    let suggestions = DownloadDirectoryCatalog.buildSuggestions(
      sessionDownloadDir: "/volume1/default/",
      savedPresets: [
        "/volume1/default",
        "/volume1/preset-a/",
        "/volume1/preset-b",
        "/volume1/preset-a",
      ],
      torrents: torrents
    )

    #expect(
      suggestions.map(\.path) == [
        "/volume1/default",
        "/volume1/preset-a",
        "/volume1/preset-b",
        "/volume1/discovered-1",
        "/volume1/discovered-2",
      ])
    #expect(
      suggestions.map(\.source) == [
        .daemonDefault,
        .savedPreset,
        .savedPreset,
        .discovered,
        .discovered,
      ])
    #expect(suggestions.map(\.torrentCount) == [2, 0, 1, 2, 1])
    #expect(suggestions[0].latestAddedDate == 20)
    #expect(suggestions[2].latestAddedDate == 30)
  }

  @Test("isSavedPresetOrDefault normalizes paths and excludes discovered-only directories")
  func testIsSavedPresetOrDefault() {
    let defaultDir = "/data/default/"
    let presets = ["/data/movies/", "/data/tv"]

    #expect(
      DownloadDirectoryCatalog.isSavedPresetOrDefault(
        "/data/default",
        sessionDownloadDir: defaultDir,
        savedPresets: presets
      )
    )
    #expect(
      DownloadDirectoryCatalog.isSavedPresetOrDefault(
        " /data/movies/// ",
        sessionDownloadDir: defaultDir,
        savedPresets: presets
      )
    )
    #expect(
      !DownloadDirectoryCatalog.isSavedPresetOrDefault(
        "/data/discovered",
        sessionDownloadDir: defaultDir,
        savedPresets: presets
      )
    )
    #expect(
      !DownloadDirectoryCatalog.isSavedPresetOrDefault(
        "   ",
        sessionDownloadDir: defaultDir,
        savedPresets: presets
      )
    )
  }

  @Test("shortDisplayLabels defaults to two components and disambiguates collisions")
  func testShortDisplayLabelsDisambiguation() {
    let paths = [
      "/volume1/PT/Movies",
      "/volume2/PT/Movies",
      "/srv/a/x/PT/TV",
      "/srv/b/x/PT/TV",
      "/volume1/Anime",
      "/Single",
      "/",
      "D:\\PT\\Music",
    ]

    let labels = DownloadDirectoryCatalog.shortDisplayLabels(for: paths)
    #expect(labels["/volume1/PT/Movies"] == "volume1/PT/Movies")
    #expect(labels["/volume2/PT/Movies"] == "volume2/PT/Movies")
    #expect(labels["/srv/a/x/PT/TV"] == "a/x/PT/TV")
    #expect(labels["/srv/b/x/PT/TV"] == "b/x/PT/TV")
    #expect(labels["/volume1/Anime"] == "volume1/Anime")
    #expect(labels["/Single"] == "Single")
    #expect(labels["/"] == "/")
    #expect(labels["D:\\PT\\Music"] == "PT\\Music")

    #expect(
      DownloadDirectoryCatalog.shortDisplayLabel(
        for: "/volume1/PT/Movies",
        among: ["/volume1/PT/Movies", "/volume2/PT/Movies"]
      ) == "volume1/PT/Movies"
    )
  }

  @Test("filteredSuggestions keeps all items on empty or exact match and ranks partial matches")
  func testFilteredSuggestions() {
    let suggestions = [
      DownloadDirectorySuggestion(path: "/volume1/movies/archive", source: .daemonDefault),
      DownloadDirectorySuggestion(path: "movies/staging/all", source: .savedPreset),
      DownloadDirectorySuggestion(path: "/volume2/pt/Movies", source: .discovered, torrentCount: 3),
      DownloadDirectorySuggestion(path: "/volume2/pt/TV", source: .discovered, torrentCount: 2),
    ]

    // Empty query returns all
    #expect(
      DownloadDirectoryCatalog.filteredSuggestions(suggestions, matchingQuery: "   ") == suggestions
    )
    // Exact normalized match keeps all suggestions visible
    #expect(
      DownloadDirectoryCatalog.filteredSuggestions(suggestions, matchingQuery: "/volume2/pt/TV/")
        == suggestions
    )
    // Partial query prioritizes last-component matches, then prefix, then mid-path
    let filtered = DownloadDirectoryCatalog.filteredSuggestions(
      suggestions,
      matchingQuery: "movies"
    )
    #expect(
      filtered.map(\.path) == [
        "/volume2/pt/Movies",
        "movies/staging/all",
        "/volume1/movies/archive",
      ])
  }
}
