import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Download Directory Discovery in AppState")
struct DownloadDirectoryDiscoveryAppStateTests {
  private static func makeTorrent(
    id: String,
    downloadDir: String,
    addedDate: TimeInterval
  ) -> Torrent {
    let paddedHash = id.padding(toLength: 40, withPad: "0", startingAt: 0)
    return Torrent(
      id: TorrentID(paddedHash),
      name: "Torrent-\(id)",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4_096,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.5,
      uploadedEver: 6_144,
      downloadedEver: 4_096,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: addedDate
    )
  }

  @Test("Remote profile discovers paths, promotes presets without duplicates, and isolates switch")
  func testDiscoveryPresetPromotionAndProfileIsolation() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "DownloadDirectoryDiscoveryAppStateTests"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let remoteA = ServerProfile(
      id: UUID(),
      name: "Remote NAS",
      host: "192.168.1.50",
      port: 9091,
      downloadDirPresets: ["/volume1/PT/Saved"]
    )
    let remoteB = ServerProfile(
      id: UUID(),
      name: "Seedbox",
      host: "192.168.1.60",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    state.addProfile(remoteA, selectImmediately: true)
    state.addProfile(remoteB, selectImmediately: false)

    state.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/PT/Default/",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    state.torrents = [
      Self.makeTorrent(id: "1", downloadDir: "/volume1/PT/Movies/", addedDate: 100),
      Self.makeTorrent(id: "2", downloadDir: "/volume1/PT/Movies", addedDate: 200),
      Self.makeTorrent(id: "3", downloadDir: "/volume1/PT/TV", addedDate: 150),
      Self.makeTorrent(id: "4", downloadDir: "/volume1/PT/Default", addedDate: 300),
    ]

    #expect(
      state.discoveredDownloadDirs.map(\.path) == [
        "/volume1/PT/Movies",
        "/volume1/PT/Default",
        "/volume1/PT/TV",
      ])

    let suggestions = state.downloadDirSuggestionsForActiveServer
    #expect(
      suggestions.map(\.path) == [
        "/volume1/PT/Default",
        "/volume1/PT/Saved",
        "/volume1/PT/Movies",
        "/volume1/PT/TV",
      ])
    #expect(
      suggestions.map(\.source) == [
        .daemonDefault,
        .savedPreset,
        .discovered,
        .discovered,
      ])
    #expect(suggestions.map(\.torrentCount) == [1, 0, 2, 1])

    #expect(!state.isSavedDownloadDirPreset("/volume1/PT/Movies"))
    #expect(state.isSavedDownloadDirPreset("/volume1/PT/Default"))
    #expect(state.isSavedDownloadDirPreset("/volume1/PT/Saved/"))

    state.addDownloadDirPreset(" /volume1/PT/Movies/ ")
    state.addDownloadDirPreset("/volume1/PT/Movies")
    #expect(
      state.selectedProfile.downloadDirPresets == [
        "/volume1/PT/Saved",
        "/volume1/PT/Movies",
      ])
    #expect(state.isSavedDownloadDirPreset("/volume1/PT/Movies"))

    let updatedSuggestions = state.downloadDirSuggestionsForActiveServer
    #expect(updatedSuggestions.first { $0.path == "/volume1/PT/Movies" }?.source == .savedPreset)
    #expect(updatedSuggestions.first { $0.path == "/volume1/PT/Movies" }?.torrentCount == 2)

    // Switching server profiles must clear discovered paths immediately.
    state.selectProfile(remoteB.id)
    #expect(state.discoveredDownloadDirs.isEmpty)
    #expect(state.downloadDirSuggestionsForActiveServer.isEmpty)
  }

  @Test("Add keeps a directory only for the same profile, backend and endpoint")
  func addDirectoryTargetIdentity() {
    typealias Target = AddTorrentSheetPolicy.DirectoryTarget
    let profile = ServerProfile(name: "NAS", host: "a.example.org", port: 9091)
    let original = Target(profile)
    var edited = profile
    edited.name = "Renamed"
    edited.downloadDirPresets = ["/a/private"]
    #expect(Target(edited) == original)

    edited.host = "b.example.org"
    #expect(Target(edited) != original)
    edited = profile
    edited.port = 9092
    #expect(Target(edited) != original)
    edited = profile
    edited.rpcPath = "/other/rpc"
    #expect(Target(edited) != original)
    edited = profile
    edited.useHTTPS.toggle()
    #expect(Target(edited) != original)
    edited = profile
    edited.engine = .qbittorrent
    #expect(Target(edited) != original)
    edited = profile
    edited.id = UUID()
    #expect(Target(edited) != original)
  }

  @Test("Directory picker localization keys resolve in en, es, and zh-Hans")
  func testDirectoryPickerLocalizationKeys() {
    let keys = [
      "Paths",
      "Server Paths",
      "Choose from server paths",
      "Default & Presets",
      "Discovered on Server",
      "Saved preset",
    ]
    for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          let value = L10n.string(key)
          #expect(!value.isEmpty, "Missing translation for \(key) in \(mode.rawValue)")
        }
        let singular = L10n.format("%lld torrent", Int64(1))
        let plural = L10n.format("%lld torrents", Int64(3))
        let menuItem = L10n.format("%@ (%lld)", "/volume1/PT", Int64(3))
        #expect(singular.contains("1"))
        #expect(plural.contains("3"))
        #expect(menuItem.contains("/volume1/PT"))
        #expect(menuItem.contains("3"))
      }
    }
  }
}
