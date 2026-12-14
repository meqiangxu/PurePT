import Darwin
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue83MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsJSON: String
  private var filesByID: [Int: [[String: Any]]]
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []

  init(torrentsJSON: String, filesByID: [Int: [[String: Any]]] = [:]) {
    self.torrentsJSON = torrentsJSON
    self.filesByID = filesByID
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let arguments = json["arguments"] as? [String: Any] ?? [:]

    lock.withLock {
      recordedCalls.append((method: method, arguments: arguments))
    }

    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )

    let payload: Data
    switch method {
    case "session-get":
      let sessionObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "version": "4.0.5",
          "download-dir": "/data",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "peer-port": 51413,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: sessionObj)
    case "session-stats":
      let statsObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "uploadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": 0,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: statsObj)
    case "torrent-get":
      let fields = arguments["fields"] as? [String] ?? []
      if fields == ["id", "hashString", "files"] {
        let ids = arguments["ids"] as? [Int] ?? []
        let matched = ids.compactMap { id -> [String: Any]? in
          guard let files = lock.withLock({ filesByID[id] }) else { return nil }
          return ["id": id, "hashString": "hash\(id)", "files": files]
        }
        let obj: [String: Any] = [
          "result": "success",
          "arguments": ["torrents": matched],
        ]
        payload = try JSONSerialization.data(withJSONObject: obj)
      } else {
        let raw = #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#
        payload = Data(raw.utf8)
      }
    default:
      payload = Data(#"{"result":"success","arguments":{}}"#.utf8)
    }

    return (payload, response)
  }
}

private func makeTestTorrent(
  id: TorrentID,
  transmissionID: Int? = nil,
  name: String,
  downloadDir: String = "/data/downloads",
  hashString: String = "",
  status: TorrentStatus = .seed,
  error: Int = 0,
  errorString: String = "",
  trackerStats: [TrackerStat] = [],
  files: [TorrentFile] = []
) -> Torrent {
  Torrent(
    id: id,
    transmissionID: transmissionID,
    name: name,
    status: status,
    percentDone: 1.0,
    totalSize: 1_000,
    leftUntilDone: 0,
    rateDownload: 0,
    rateUpload: 0,
    uploadRatio: 1.5,
    uploadedEver: 1_500,
    downloadedEver: 1_000,
    eta: -1,
    error: error,
    errorString: errorString,
    downloadDir: downloadDir,
    addedDate: 1_700_000_000,
    trackerStats: trackerStats,
    files: files,
    hashString: hashString,
    isPrivate: true
  )
}

@Suite("Issue 83: Cross-Seed, Hardlink & Tracker Dictionary")
struct Issue83SafetyAndTrackerDictionaryTests {
  // MARK: - Cross-Seed Collision Detection

  @Test("Detects matching hashString (case-insensitive) and ignores empty hashes")
  func crossSeedHashDetection() {
    let target = makeTestTorrent(
      id: TorrentID("t1"),
      name: "Release.A",
      downloadDir: "/downloads/a",
      hashString: "AABBCC112233"
    )
    let siblingSameHash = makeTestTorrent(
      id: TorrentID("t2"),
      name: "Release.B",
      downloadDir: "/downloads/b",
      hashString: "aabbcc112233"
    )
    let emptyHashA = makeTestTorrent(
      id: TorrentID("t3"),
      name: "Other.A",
      downloadDir: "/downloads/c",
      hashString: ""
    )
    let emptyHashB = makeTestTorrent(
      id: TorrentID("t4"),
      name: "Other.B",
      downloadDir: "/downloads/d",
      hashString: ""
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target, emptyHashA],
      allTorrents: [target, siblingSameHash, emptyHashA, emptyHashB]
    )

    #expect(report.hasCollisions)
    #expect(report.affectedSiblingCount == 1)
    #expect(report.collisions.first?.id == TorrentID("t2"))
    #expect(report.collisions.first?.reasons == [.matchingInfoHash])
  }

  @Test("Detects identical normalized downloadDir and topLevelName")
  func crossSeedNormalizedPathDetection() {
    let target = makeTestTorrent(
      id: TorrentID("t1"),
      name: "Movie.2025.1080p",
      downloadDir: "/data//media/movies/",
      hashString: "1111"
    )
    let siblingSamePath = makeTestTorrent(
      id: TorrentID("t2"),
      name: "Movie.2025.1080p",
      downloadDir: "/data/media/movies",
      hashString: "2222"
    )
    let distinctDir = makeTestTorrent(
      id: TorrentID("t3"),
      name: "Movie.2025.1080p",
      downloadDir: "/data/other",
      hashString: "3333"
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, siblingSamePath, distinctDir]
    )

    #expect(report.affectedSiblingCount == 1)
    #expect(report.collisions.first?.id == TorrentID("t2"))
    #expect(
      report.collisions.first?.reasons
        == [.identicalPayloadPath("/data/media/movies/Movie.2025.1080p")]
    )
  }

  @Test("Detects overlapping file paths across nested downloadDirs and renamed torrents")
  func crossSeedNestedFilePathOverlap() {
    let target = makeTestTorrent(
      id: TorrentID("t10"),
      name: "Movie.Release",
      downloadDir: "/data",
      hashString: "aaaa",
      files: [
        TorrentFile(name: "Movie.Release/feature.mkv", length: 500, bytesCompleted: 500),
        TorrentFile(name: "Movie.Release/sub.srt", length: 50, bytesCompleted: 50),
      ]
    )
    let nestedSibling = makeTestTorrent(
      id: TorrentID("t11"),
      name: "Renamed.SingleFile.mkv",
      downloadDir: "/data/Movie.Release",
      hashString: "bbbb",
      files: [
        TorrentFile(name: "feature.mkv", length: 500, bytesCompleted: 500)
      ]
    )
    let unrelatedSibling = makeTestTorrent(
      id: TorrentID("t12"),
      name: "Other.Release",
      downloadDir: "/data",
      hashString: "cccc",
      files: [
        TorrentFile(name: "Other.Release/feature.mkv", length: 500, bytesCompleted: 500)
      ]
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, nestedSibling, unrelatedSibling]
    )

    #expect(report.affectedSiblingCount == 1)
    #expect(report.collisions.first?.id == TorrentID("t11"))
    #expect(
      report.collisions.first?.reasons == [
        .overlappingFilePaths(samplePaths: ["/data/Movie.Release/feature.mkv"], totalCount: 1)
      ]
    )
  }

  @Test("Batch removal excludes same-batch targets and keeps unremoved siblings")
  func crossSeedBatchExclusion() {
    let t1 = makeTestTorrent(
      id: TorrentID("t1"),
      name: "Pack",
      downloadDir: "/data",
      hashString: "deadbeef"
    )
    let t2 = makeTestTorrent(
      id: TorrentID("t2"),
      name: "Pack",
      downloadDir: "/data",
      hashString: "deadbeef"
    )
    let t3 = makeTestTorrent(
      id: TorrentID("t3"),
      name: "Pack",
      downloadDir: "/data",
      hashString: "deadbeef"
    )

    let removingTwo = PayloadCollisionDetector.detectCollisions(
      targets: [t1, t2],
      allTorrents: [t1, t2, t3]
    )
    #expect(removingTwo.collisions.map(\.id) == [TorrentID("t3")])

    let removingAll = PayloadCollisionDetector.detectCollisions(
      targets: [t1, t2, t3],
      allTorrents: [t1, t2, t3]
    )
    #expect(!removingAll.hasCollisions)
  }

  @Test("candidateSiblingIDsForFileInspection filters to compatible directory prefixes")
  func candidateSiblingFiltering() {
    let target = makeTestTorrent(id: TorrentID("t1"), name: "A", downloadDir: "/data/movies")
    let sameDir = makeTestTorrent(id: TorrentID("t2"), name: "B", downloadDir: "/data/movies/")
    let parentDir = makeTestTorrent(id: TorrentID("t3"), name: "C", downloadDir: "/data")
    let childDir = makeTestTorrent(id: TorrentID("t4"), name: "D", downloadDir: "/data/movies/4k")
    let unrelatedDir = makeTestTorrent(id: TorrentID("t5"), name: "E", downloadDir: "/data/music")
    let alreadyLoaded = makeTestTorrent(
      id: TorrentID("t6"),
      name: "F",
      downloadDir: "/data/movies",
      files: [TorrentFile(name: "f.mkv", length: 10, bytesCompleted: 10)]
    )

    let ids = PayloadCollisionDetector.candidateSiblingIDsForFileInspection(
      targets: [target],
      allTorrents: [target, sameDir, parentDir, childDir, unrelatedDir, alreadyLoaded]
    )

    #expect(ids == [TorrentID("t1"), TorrentID("t3"), TorrentID("t4"), TorrentID("t2")])
  }

  @Test("AppState fetches candidate file lists over RPC and detects file-level cross-seed")
  @MainActor
  func appStateCrossSeedRPCIntegration() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue83-cross-seed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let torrentsJSON = """
      [
        {
          "id": 1,
          "name": "Movie.2025",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 1.2,
          "uploadedEver": 1200,
          "downloadedEver": 1000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/data",
          "addedDate": 1700000000,
          "hashString": "hash1",
          "isPrivate": true
        },
        {
          "id": 2,
          "name": "Renamed.Release",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 2.0,
          "uploadedEver": 2000,
          "downloadedEver": 1000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/data/Movie.2025",
          "addedDate": 1700000000,
          "hashString": "hash2",
          "isPrivate": true
        }
      ]
      """
    let transport = Issue83MockTransport(
      torrentsJSON: torrentsJSON,
      filesByID: [
        1: [["name": "Movie.2025/video.mkv", "length": 1000, "bytesCompleted": 1000]],
        2: [["name": "video.mkv", "length": 1000, "bytesCompleted": 1000]],
      ]
    )
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true)

    let target = try #require(state.torrents.first(where: { $0.id == TorrentID("hash1") }))
    let fetchResult = await state.fetchCandidateFilesForCollisionCheck(targets: [target])
    #expect(fetchResult.status == .succeeded)
    #expect(!fetchResult.didFailClosed)
    let fetched = fetchResult.filesByTorrentID
    #expect(fetched.keys.sorted() == [TorrentID("hash1"), TorrentID("hash2")])

    let report = state.crossSeedCollisions(for: [target], extraFilesByTorrentID: fetched)
    #expect(report.affectedSiblingCount == 1)
    #expect(report.collisions.first?.id == TorrentID("hash2"))
    #expect(
      transport.calls.contains { call in
        call.method == "torrent-get"
          && (call.arguments["fields"] as? [String]) == ["id", "hashString", "files"]
      }
    )
  }

  // MARK: - POSIX Hardlink Detection

  @Test("HardlinkDetector detects POSIX link(2) hardlinks and ignores directories/symlinks")
  func hardlinkDetectionBehavior() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(
      "purept-issue83-hardlinks-\(UUID().uuidString)",
      isDirectory: true
    )
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let downloadDir = root.appendingPathComponent("downloads", isDirectory: true)
    let mediaDir = root.appendingPathComponent("media", isDirectory: true)
    let releaseDir = downloadDir.appendingPathComponent("Release.Folder", isDirectory: true)
    try fm.createDirectory(at: releaseDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)

    let singleFile = downloadDir.appendingPathComponent("solo.mkv")
    try Data("solo".utf8).write(to: singleFile)

    let folderFile = releaseDir.appendingPathComponent("episode.mkv")
    try Data("episode".utf8).write(to: folderFile)

    let symlinkFile = downloadDir.appendingPathComponent("symlink.mkv")
    try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: singleFile)

    // Directory st_nlink >= 2 must return nil, and symlink must return nil.
    #expect(HardlinkDetector.regularFileLinkCount(atPath: releaseDir.path) == nil)
    #expect(HardlinkDetector.regularFileLinkCount(atPath: symlinkFile.path) == nil)
    #expect(HardlinkDetector.regularFileLinkCount(atPath: singleFile.path) == 1)

    let localProfile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)

    let soloTorrent = makeTestTorrent(
      id: TorrentID("t1"),
      name: "solo.mkv",
      downloadDir: downloadDir.path,
      files: [TorrentFile(name: "solo.mkv", length: 4, bytesCompleted: 4)]
    )
    let soloSummary = await HardlinkDetector.inspectTorrent(soloTorrent, profile: localProfile)
    #expect(soloSummary.availability == .inspected)
    #expect(soloSummary.inspectedFileCount == 1)
    #expect(!soloSummary.hasHardlinks)
    #expect(soloSummary.maxLinkCount == 1)

    // Directory without explicit files list must NOT report directory st_nlink >= 2 as a hardlink.
    let folderTorrent = makeTestTorrent(
      id: TorrentID("t2"),
      name: "Release.Folder",
      downloadDir: downloadDir.path
    )
    let preLinkFolderSummary = await HardlinkDetector.inspectTorrent(
      folderTorrent,
      profile: localProfile
    )
    #expect(preLinkFolderSummary.availability == .inspected)
    #expect(preLinkFolderSummary.inspectedFileCount == 1)
    #expect(!preLinkFolderSummary.hasHardlinks)

    // Create real POSIX hardlink into mediaDir and verify detection.
    let linkedMedia = mediaDir.appendingPathComponent("episode.mkv")
    let linkResult = Darwin.link(folderFile.path, linkedMedia.path)
    #expect(linkResult == 0)

    let postLinkSummary = await HardlinkDetector.inspectTorrent(
      folderTorrent,
      profile: localProfile
    )
    #expect(postLinkSummary.availability == .inspected)
    #expect(postLinkSummary.hasHardlinks)
    #expect(postLinkSummary.hardlinkedFileCount == 1)
    #expect(postLinkSummary.maxLinkCount == 2)
    #expect(postLinkSummary.sampleHardlinkedFiles == ["episode.mkv"])

    // Symlink-only torrent returns .notFound rather than falsely reporting regular file links.
    let symlinkTorrent = makeTestTorrent(
      id: TorrentID("t3"),
      name: "symlink.mkv",
      downloadDir: downloadDir.path
    )
    let symlinkSummary = await HardlinkDetector.inspectTorrent(
      symlinkTorrent,
      profile: localProfile
    )
    #expect(symlinkSummary.availability == .notFound)
    #expect(!symlinkSummary.hasHardlinks)

    // Remote profile without mapping returns .unavailable; with mapping detects hardlink.
    let unmappedRemote = ServerProfile(name: "NAS", host: "192.168.1.50", port: 9091)
    let mappedRemote = ServerProfile(
      name: "NAS",
      host: "192.168.1.50",
      port: 9091,
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/remote/pt", localMountPrefix: downloadDir.path)
      ]
    )
    let remoteTorrent = makeTestTorrent(
      id: TorrentID("t4"),
      name: "Release.Folder",
      downloadDir: "/remote/pt"
    )
    let unmappedSummary = await HardlinkDetector.inspectTorrent(
      remoteTorrent,
      profile: unmappedRemote
    )
    #expect(unmappedSummary.availability == .unavailable)

    let mappedSummary = await HardlinkDetector.inspectTorrent(remoteTorrent, profile: mappedRemote)
    #expect(mappedSummary.availability == .inspected)
    #expect(mappedSummary.hasHardlinks)
    #expect(mappedSummary.maxLinkCount == 2)

    let batch = await HardlinkDetector.inspectBatch(
      torrents: [soloTorrent, folderTorrent],
      profile: localProfile
    )
    #expect(batch.hasAnyInspected)
    #expect(batch.totalInspectedFiles == 2)
    #expect(batch.totalHardlinkedFiles == 1)
    #expect(batch.hardlinkedTorrentCount == 1)
    #expect(batch.maxLinkCount == 2)
  }

  // MARK: - Static Tracker Error Dictionary & Redaction

  @Test("Bundled TrackerErrorDictionary.json loads cleanly with full en and zh-Hans coverage")
  func trackerDictionaryCompleteness() throws {
    let url = try #require(
      TrackerErrorDictionary.dictionaryURL(),
      "TrackerErrorDictionary.json must be discoverable"
    )
    let dictionary = try TrackerErrorDictionary.load(from: url)
    #expect(dictionary.version == "1.0")
    #expect(dictionary.entries.count >= 12)

    var seenIDs = Set<String>()
    for entry in dictionary.entries {
      #expect(seenIDs.insert(entry.id).inserted, "Duplicate entry id: \(entry.id)")
      #expect(!entry.patterns.isEmpty || !(entry.regexPatterns ?? []).isEmpty)

      for regexPattern in entry.regexPatterns ?? [] {
        let compiled = try? NSRegularExpression(pattern: regexPattern)
        #expect(compiled != nil, "Invalid regex pattern in \(entry.id): \(regexPattern)")
      }

      for locale in L10n.supportedLocales {
        let copy = try #require(
          entry.localizations[locale],
          "Missing \(locale) localization in \(entry.id)"
        )
        #expect(!copy.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!copy.explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!copy.action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
  }

  @Test("Matches NexusPHP/Gazelle/UNIT3D errors across locales while preserving passkey redaction")
  func trackerErrorDiagnosisAndRedaction() throws {
    let dict = TrackerErrorDictionary.shared
    #expect(!dict.entries.isEmpty)

    let cases: [(error: String, expectedID: String)] = [
      ("Unregistered torrent", "unregistered_torrent"),
      ("Unregistered torrent pass", "passkey_invalid"),
      ("Invalid passkey provided", "passkey_invalid"),
      ("Client is not whitelisted on this tracker", "client_not_whitelisted"),
      ("Duplicate announce / minimum interval not met", "duplicate_announce"),
      ("You have reached your download slot limit due to H&R", "slot_or_hnr_limit"),
      ("Tracker returned HTTP error 502: Bad Gateway", "tracker_http_5xx"),
      ("Tracker returned HTTP error 429: Too Many Requests", "duplicate_announce"),
      ("HTTP 429", "duplicate_announce"),
      (
        "Could not connect to tracker.example.org:54290 (Connection timed out)",
        "tracker_timeout_or_unreachable"
      ),
      ("Could not connect to tracker: Connection timed out", "tracker_timeout_or_unreachable"),
      ("Permission denied writing to disk", "local_storage_error"),
    ]

    for testCase in cases {
      let enDiagnosis = try #require(dict.diagnose(rawError: testCase.error, locale: "en"))
      #expect(enDiagnosis.entryID == testCase.expectedID)
      let zhDiagnosis = try #require(dict.diagnose(rawError: testCase.error, locale: "zh-Hans"))
      #expect(zhDiagnosis.entryID == testCase.expectedID)
      #expect(enDiagnosis.title != zhDiagnosis.title)
    }

    #expect(dict.diagnose(rawError: "   ", locale: "en") == nil)
    #expect(
      dict.diagnose(rawError: "Everything is totally fine custom notice", locale: "en") == nil)

    // Strict passkey / credential redaction across dictionary + presentation layers.
    let secretPasskey = "supersecretpasskey1234567890abcd"
    let secretHexPath = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4"
    let secretCreds = "alice_user:hunter2secret"
    let rawError =
      "Tracker https://\(secretCreds)@tracker.example.org/\(secretHexPath)/announce"
      + "?passkey=\(secretPasskey) returned: Unregistered torrent"

    let diagnosis = try #require(
      L10n.withLanguageMode(.simplifiedChinese) {
        dict.diagnose(rawError: rawError)
      }
    )
    #expect(diagnosis.entryID == "unregistered_torrent")
    #expect(diagnosis.redactedSourceMessage.contains("REDACTED"))
    #expect(!diagnosis.redactedSourceMessage.contains(secretPasskey))
    #expect(!diagnosis.redactedSourceMessage.contains(secretHexPath))
    #expect(!diagnosis.redactedSourceMessage.contains("hunter2secret"))
    #expect(!diagnosis.title.contains(secretPasskey))
    #expect(!diagnosis.explanation.contains(secretPasskey))
    #expect(!diagnosis.action.contains(secretPasskey))

    let failingTracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.org/announce?passkey=\(secretPasskey)",
      lastAnnounceSucceeded: false,
      lastAnnounceResult: rawError,
      hasAnnounced: true
    )
    let torrent = makeTestTorrent(
      id: TorrentID("t99"),
      name: "Test.Torrent",
      error: 2,
      errorString: rawError,
      trackerStats: [failingTracker]
    )

    let rowDiag = try #require(
      TorrentRowPresentation.errorDiagnosis(for: torrent, dictionary: dict, locale: "en")
    )
    #expect(!rowDiag.redactedSourceMessage.contains(secretPasskey))

    let inspectorOverviewDiag = try #require(
      TorrentInspectorPresentation.overviewErrorDiagnosis(
        for: torrent,
        dictionary: dict,
        locale: "en"
      )
    )
    #expect(!inspectorOverviewDiag.redactedSourceMessage.contains(secretPasskey))

    let inspectorTrackerDiag = try #require(
      TorrentInspectorPresentation.trackerErrorDiagnosis(
        for: failingTracker,
        dictionary: dict,
        locale: "en"
      )
    )
    #expect(!inspectorTrackerDiag.redactedSourceMessage.contains(secretPasskey))

    let tooltip = try #require(
      TorrentTableCellPresentation.errorTooltip(for: torrent, dictionary: dict, locale: "en")
    )
    #expect(!tooltip.contains(secretPasskey))
    #expect(!tooltip.contains(secretHexPath))
    #expect(!tooltip.contains("hunter2secret"))
    #expect(tooltip.contains("REDACTED"))
    #expect(tooltip.contains(rowDiag.title))
  }

  // MARK: - Generic H&R Presets & Inspector Policy

  @Test("HitAndRunPreset provides generic NexusPHP/UNIT3D/Gazelle templates and matches rules")
  func hitAndRunPresetsBehavior() {
    let presets = HitAndRunPreset.builtInPresets
    #expect(presets.count >= 5)

    let architectures = Set(presets.map(\.architecture))
    #expect(architectures.contains("NexusPHP"))
    #expect(architectures.contains("UNIT3D"))
    #expect(architectures.contains("Gazelle"))

    for preset in presets {
      #expect(preset.rule.isEnabled)
      #expect(preset.rule.hasActiveTargets)
      let enTitle = L10n.withLanguageMode(.english) { preset.title }
      let zhTitle = L10n.withLanguageMode(.simplifiedChinese) { preset.title }
      #expect(!enTitle.isEmpty)
      #expect(!zhTitle.isEmpty)
      #expect(enTitle != zhTitle)
      #expect(HitAndRunPreset.matchingPreset(for: preset.rule)?.id == preset.id)
    }

    let gazelleRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: nil,
      targetRatio: 1.0,
      conditionMode: .both
    )
    #expect(HitAndRunPreset.matchingPreset(for: gazelleRule)?.id == "gazelle-ratio")

    let strictBothRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 72,
      targetRatio: 1.0,
      conditionMode: .both
    )
    #expect(HitAndRunPreset.matchingPreset(for: strictBothRule)?.id == "strict-both")

    let customRule = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 240,
      targetRatio: 1.5,
      conditionMode: .either
    )
    #expect(HitAndRunPreset.matchingPreset(for: customRule) == nil)
  }

  @Test("InspectorProbePolicy.shouldInspectHardlinks requires open inspector and local base dir")
  func inspectorHardlinkProbePolicy() {
    #expect(
      InspectorProbePolicy.shouldInspectHardlinks(
        isInspectorPresented: true,
        hasLocalBaseDirectory: true
      )
    )
    #expect(
      !InspectorProbePolicy.shouldInspectHardlinks(
        isInspectorPresented: false,
        hasLocalBaseDirectory: true
      )
    )
    #expect(
      !InspectorProbePolicy.shouldInspectHardlinks(
        isInspectorPresented: true,
        hasLocalBaseDirectory: false
      )
    )
  }

  @Test("TrackerErrorDictionary disambiguates SSL/TLS/DNS and unregistered variants")
  func trackerErrorDictionaryDisambiguation() {
    let dict = TrackerErrorDictionary.shared
    #expect(dict.diagnose(rawError: "Only lossless FLAC releases allowed", locale: "en") == nil)
    #expect(dict.diagnose(rawError: "No results returned", locale: "en") == nil)

    for networkMsg in [
      "SSL connect error",
      "TLS handshake failed",
      "TLSv1.3 handshake alert",
      "OpenSSL SSL_connect",
      "DNS resolution failed",
    ] {
      #expect(
        dict.diagnose(rawError: networkMsg, locale: "en")?.entryID
          == "tracker_timeout_or_unreachable",
        "Expected tracker_timeout_or_unreachable for \(networkMsg)"
      )
    }

    #expect(
      dict.diagnose(rawError: "Unregistered passkey", locale: "en")?.entryID == "passkey_invalid")
    #expect(
      dict.diagnose(rawError: "Passkey is unregistered", locale: "en")?.entryID == "passkey_invalid"
    )

    #expect(
      dict.diagnose(rawError: "Unregistered client", locale: "en")?.entryID
        == "client_not_whitelisted"
    )
    #expect(
      dict.diagnose(rawError: "Client is unregistered", locale: "en")?.entryID
        == "client_not_whitelisted"
    )

    for torrentMsg in ["Unregistered", "Unregistered torrent", "Torrent is unregistered"] {
      #expect(
        dict.diagnose(rawError: torrentMsg, locale: "en")?.entryID == "unregistered_torrent",
        "Expected unregistered_torrent for \(torrentMsg)"
      )
    }
  }
}
