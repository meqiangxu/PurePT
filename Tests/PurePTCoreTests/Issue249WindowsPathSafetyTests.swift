import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #249 Windows and UNC Path Normalization Tests")
struct Issue249WindowsPathSafetyTests {
  private static let now = Date(timeIntervalSince1970: 1_750_000_000)
  private static let gib: Int64 = 1_073_741_824

  private func makeTorrent(
    id: String,
    name: String,
    downloadDir: String,
    hashString: String? = nil,
    totalSize: Int64 = 10 * 1_073_741_824,
    uploadRatio: Double = 2.0,
    secondsSeeding: Int64 = 100 * 3_600,
    isPrivate: Bool = true,
    activityDate: TimeInterval = 1_745_000_000,
    files: [TorrentFile] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: uploadRatio,
      uploadedEver: Int64(Double(totalSize) * uploadRatio),
      downloadedEver: totalSize,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_740_000_000,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.org/announce",
          host: "tracker.example.org",
          seederCount: 12
        )
      ],
      files: files,
      hashString: hashString ?? id,
      isPrivate: isPrivate,
      secondsSeeding: secondsSeeding,
      doneDate: 1_740_100_000,
      activityDate: activityDate
    )
  }

  @Test("Windows trailing backslashes, mixed slashes, and case differences collide")
  func windowsDrivePathNormalizationCollisions() {
    let target = makeTorrent(
      id: "win-a",
      name: "Movie.2024",
      downloadDir: "D:\\Torrents\\Movies"
    )
    let trailingBackslash = makeTorrent(
      id: "win-b",
      name: "Movie.2024",
      downloadDir: "D:\\Torrents\\Movies\\"
    )
    let mixedSlashes = makeTorrent(
      id: "win-c",
      name: "movie.2024",
      downloadDir: "d:/Torrents/./Movies/"
    )
    let duplicateSlashes = makeTorrent(
      id: "win-d",
      name: "MOVIE.2024",
      downloadDir: "D:\\\\Torrents\\\\Movies\\\\"
    )
    let differentDrive = makeTorrent(
      id: "win-e",
      name: "Movie.2024",
      downloadDir: "E:\\Torrents\\Movies"
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, trailingBackslash, mixedSlashes, duplicateSlashes, differentDrive]
    )
    #expect(
      Set(report.collisions.map(\.id)) == [
        trailingBackslash.id, mixedSlashes.id, duplicateSlashes.id,
      ])
    #expect(
      report.collisions.allSatisfy {
        $0.reasons.contains(.identicalPayloadPath("d:/torrents/movies/movie.2024"))
      }
    )

    let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [target],
      allTorrents: [target, trailingBackslash, mixedSlashes, duplicateSlashes, differentDrive]
    )
    #expect(!selection.hasUninspectablePaths)
    #expect(
      Set(selection.siblingIDs) == [trailingBackslash.id, mixedSlashes.id, duplicateSlashes.id]
    )
  }

  @Test("POSIX Linux paths remain case-sensitive")
  func posixPathsRemainCaseSensitive() {
    let target = makeTorrent(
      id: "posix-a",
      name: "Movie.2024",
      downloadDir: "/torrents/Movies",
      files: [TorrentFile(name: "Season 1/Ep01.mkv", length: 100, bytesCompleted: 100)]
    )
    let differentDirCase = makeTorrent(
      id: "posix-b",
      name: "Movie.2024",
      downloadDir: "/torrents/movies",
      files: [TorrentFile(name: "Season 1/Ep01.mkv", length: 100, bytesCompleted: 100)]
    )
    let differentFileCase = makeTorrent(
      id: "posix-c",
      name: "movie.2024",
      downloadDir: "/torrents/Movies",
      files: [TorrentFile(name: "season 1/ep01.mkv", length: 100, bytesCompleted: 100)]
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, differentDirCase, differentFileCase]
    )
    #expect(!report.hasCollisions)

    let groups = PayloadCollisionDetector.payloadGroups(
      for: [target, differentDirCase, differentFileCase]
    )
    #expect(Set(groups.values).count == 3)
  }

  @Test("Nested Windows directories and drive roots detect collisions and select siblings")
  func nestedWindowsDirectoriesAndDriveRoot() {
    let parentDirTorrent = makeTorrent(
      id: "parent",
      name: "Movies",
      downloadDir: "D:\\Torrents"
    )
    let nestedUnloaded = makeTorrent(
      id: "nested-unloaded",
      name: "ep01.mkv",
      downloadDir: "d:/torrents/movies/"
    )
    let nestedLoaded = makeTorrent(
      id: "nested-loaded",
      name: "Single",
      downloadDir: "D:\\Torrents\\Movies",
      files: [TorrentFile(name: "Season 1\\ep01.mkv", length: 100, bytesCompleted: 100)]
    )
    let driveRootTorrent = makeTorrent(
      id: "root",
      name: "Torrents",
      downloadDir: "D:\\"
    )
    let siblingSubdir = makeTorrent(
      id: "sibling-subdir",
      name: "Movies",
      downloadDir: "D:\\Torrents2"
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [parentDirTorrent],
      allTorrents: [
        parentDirTorrent, nestedUnloaded, nestedLoaded, driveRootTorrent, siblingSubdir,
      ]
    )
    #expect(
      Set(report.collisions.map(\.id)) == [nestedUnloaded.id, nestedLoaded.id, driveRootTorrent.id]
    )

    let driveRootReport = PayloadCollisionDetector.detectCollisions(
      targets: [driveRootTorrent],
      allTorrents: [driveRootTorrent, nestedUnloaded, nestedLoaded, siblingSubdir]
    )
    #expect(Set(driveRootReport.collisions.map(\.id)) == [nestedUnloaded.id, nestedLoaded.id])

    let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [parentDirTorrent],
      allTorrents: [parentDirTorrent, nestedUnloaded, driveRootTorrent, siblingSubdir]
    )
    #expect(!selection.hasUninspectablePaths)
    #expect(Set(selection.siblingIDs) == [nestedUnloaded.id, driveRootTorrent.id])
  }

  @Test("Relative backslash file lists normalize identically to forward slash lists")
  func relativeBackslashFileLists() {
    let target = makeTorrent(
      id: "files-a",
      name: "Show",
      downloadDir: "D:\\Torrents",
      files: [
        TorrentFile(name: "Show\\Season 1\\Ep01.mkv", length: 100, bytesCompleted: 100)
      ]
    )
    let sibling = makeTorrent(
      id: "files-b",
      name: "OtherDisplayName",
      downloadDir: "d:/torrents/",
      files: [
        TorrentFile(name: "./show/season 1/ep01.mkv", length: 100, bytesCompleted: 100)
      ]
    )
    let siblingNested = makeTorrent(
      id: "files-c",
      name: "NestedDisplay",
      downloadDir: "D:\\Torrents\\Show",
      files: [
        TorrentFile(name: "Season 1\\\\.\\EP01.mkv", length: 100, bytesCompleted: 100)
      ]
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, sibling, siblingNested]
    )
    #expect(Set(report.collisions.map(\.id)) == [sibling.id, siblingNested.id])
    #expect(
      report.collisions.allSatisfy {
        $0.reasons.contains(
          .overlappingFilePaths(
            samplePaths: ["d:/torrents/show/season 1/ep01.mkv"],
            totalCount: 1
          )
        )
      }
    )
  }

  @Test("Windows UNC paths normalize across slashes and case without colliding across shares")
  func windowsUNCNormalization() {
    let target = makeTorrent(
      id: "unc-a",
      name: "Movies",
      downloadDir: "\\\\NAS\\Media"
    )
    let uncForward = makeTorrent(
      id: "unc-b",
      name: "movies",
      downloadDir: "//nas/media/"
    )
    let uncMixedNested = makeTorrent(
      id: "unc-c",
      name: "ep01.mkv",
      downloadDir: "\\\\nas/media/Movies\\",
      files: [TorrentFile(name: "Season 1\\ep01.mkv", length: 100, bytesCompleted: 100)]
    )
    let differentShare = makeTorrent(
      id: "unc-other-share",
      name: "Movies",
      downloadDir: "\\\\NAS\\Backup"
    )
    let driveSameNames = makeTorrent(
      id: "drive-same",
      name: "Movies",
      downloadDir: "D:\\nas\\media"
    )

    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target, uncForward, uncMixedNested, differentShare, driveSameNames]
    )
    #expect(Set(report.collisions.map(\.id)) == [uncForward.id, uncMixedNested.id])

    let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [target],
      allTorrents: [target, uncForward, uncMixedNested, differentShare, driveSameNames]
    )
    #expect(!selection.hasUninspectablePaths)
    #expect(Set(selection.siblingIDs) == [uncForward.id])
  }

  @Test("Distinct path namespaces do not collide")
  func namespaceIsolation() {
    let unc = makeTorrent(id: "unc", name: "Movies", downloadDir: "\\\\NAS\\Media")
    let posix = makeTorrent(id: "posix", name: "Movies", downloadDir: "/nas/media")
    let drive = makeTorrent(id: "drive", name: "Movies", downloadDir: "D:\\nas\\media")
    let posixDrivePrefix = makeTorrent(
      id: "posix-drive",
      name: "Movies",
      downloadDir: "/d:/nas/media"
    )

    let uncReport = PayloadCollisionDetector.detectCollisions(
      targets: [unc],
      allTorrents: [unc, posix, drive, posixDrivePrefix]
    )
    #expect(!uncReport.hasCollisions)

    let driveReport = PayloadCollisionDetector.detectCollisions(
      targets: [drive],
      allTorrents: [drive, posixDrivePrefix, posix, unc]
    )
    #expect(!driveReport.hasCollisions)
  }

  @Test("POSIX double-slash collapses without Windows paths and fails closed when ambiguous")
  func posixDoubleSlashAndMixedLeadingSlashes() {
    let posixSingle = makeTorrent(
      id: "posix-single",
      name: "Movie",
      downloadDir: "/downloads/movies"
    )
    let posixDouble = makeTorrent(
      id: "posix-double",
      name: "Movie",
      downloadDir: "//downloads/movies"
    )
    let posixDoubleDifferentCase = makeTorrent(
      id: "posix-double-case",
      name: "movie",
      downloadDir: "//downloads/Movies"
    )

    let posixReport = PayloadCollisionDetector.detectCollisions(
      targets: [posixSingle],
      allTorrents: [posixSingle, posixDouble, posixDoubleDifferentCase]
    )
    #expect(posixReport.collisions.map(\.id) == [posixDouble.id])

    let posixGroups = PayloadCollisionDetector.payloadGroups(
      for: [posixSingle, posixDouble, posixDoubleDifferentCase]
    )
    #expect(posixGroups[posixSingle.id] == posixGroups[posixDouble.id])
    #expect(posixGroups[posixSingle.id] != posixGroups[posixDoubleDifferentCase.id])

    let uncTorrent = makeTorrent(id: "unc-mix", name: "Movie", downloadDir: "\\\\nas\\media")
    let ambiguousSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [posixSingle],
      allTorrents: [posixSingle, posixDouble, uncTorrent]
    )
    #expect(ambiguousSelection.hasUninspectablePaths)

    for mixedLeading in ["/\\server\\share", "//\\server\\share", "///\\server/share"] {
      let malformed = makeTorrent(id: "mixed-lead", name: "Movie", downloadDir: mixedLeading)
      let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: [posixSingle],
        allTorrents: [posixSingle, malformed]
      )
      #expect(selection.hasUninspectablePaths)
    }
  }

  @Test(
    "Malformed Windows and UNC directory paths fail closed",
    arguments: [
      "D:",
      "D:Torrents",
      "D:Torrents\\Movies",
      "D:\\Torrents\\..\\Other",
      "D:\\Torrents\\.. \\Other",
      "D:\\Torrents\\Movies.",
      "D:\\Torrents \\Movies",
      "D:/Torrents/../Other",
      "D:\\Torrents\\file:stream",
      "\\Torrents\\Movies",
      "\\\\",
      "\\\\\\",
      "\\\\\\server\\share\\dir",
      "\\\\server",
      "\\\\server\\",
      "//server",
      "//server/",
      "\\\\server\\\\share",
      "\\\\server.\\share",
      "\\\\server\\share.",
      "\\\\server\\share ",
      "\\\\.\\C:\\Torrents",
      "\\\\. \\C:\\Torrents",
      "\\\\?\\C:\\Torrents",
      "\\\\?\\UNC\\server\\share",
      "\\\\..\\share\\dir",
      "\\\\.. \\share\\dir",
      "\\\\server\\share\\..\\other",
      "\\\\server\\share\\.. \\other",
      "\\\\server\\share\\file:stream",
      "\\\\server\\share\\dir\0bad",
    ]
  )
  func malformedWindowsDirectoriesFailClosed(directory: String) {
    let target = makeTorrent(
      id: "valid-target",
      name: "Movie",
      downloadDir: "D:\\Torrents\\Movies",
      files: [TorrentFile(name: "Movie\\ep01.mkv", length: 100, bytesCompleted: 100)]
    )
    let malformedSibling = makeTorrent(
      id: "malformed-sibling",
      name: "Sibling",
      downloadDir: directory
    )

    let siblingSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [target],
      allTorrents: [target, malformedSibling]
    )
    #expect(siblingSelection.hasUninspectablePaths)

    let targetSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [malformedSibling],
      allTorrents: [malformedSibling, target]
    )
    #expect(targetSelection.hasUninspectablePaths)
  }

  @Test(
    "Malformed Windows relative file paths fail closed while POSIX colons remain inspectable",
    arguments: [
      "D:\\ep01.mkv",
      "D:/ep01.mkv",
      "D:ep01.mkv",
      "D:",
      "\\ep01.mkv",
      "Season 1\\..\\ep01.mkv",
      "Season 1\\.. \\ep01.mkv",
      "Season 1\\ep01.mkv.",
      "Season 1\\ep01.mkv ",
      "Season 1\\ep01.mkv:zone.identifier",
      "dir\\file\rname.mkv",
    ]
  )
  func malformedWindowsFilePathsFailClosed(filePath: String) {
    let target = makeTorrent(
      id: "win-target",
      name: "Show",
      downloadDir: "D:\\Torrents",
      files: [TorrentFile(name: filePath, length: 100, bytesCompleted: 100)]
    )
    let sibling = makeTorrent(
      id: "win-sibling",
      name: "Show",
      downloadDir: "D:\\Torrents"
    )

    let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [target],
      allTorrents: [target, sibling]
    )
    #expect(selection.hasUninspectablePaths)

    let reverseSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [sibling],
      allTorrents: [
        sibling,
        makeTorrent(
          id: "win-bad-sibling",
          name: "Show",
          downloadDir: "D:\\Torrents",
          files: [TorrentFile(name: filePath, length: 100, bytesCompleted: 100)]
        ),
      ]
    )
    #expect(reverseSelection.hasUninspectablePaths)
  }

  @Test("POSIX relative file names containing colons remain inspectable")
  func posixFileWithColonRemainsInspectable() {
    let sibling = makeTorrent(
      id: "posix-sibling",
      name: "Other",
      downloadDir: "/other",
      files: [TorrentFile(name: "other.mkv", length: 100, bytesCompleted: 100)]
    )

    for fileName in ["Part 1: Intro.mkv", "M: 1931.mkv", "V: The Miniseries/ep01.mkv"] {
      let target = makeTorrent(
        id: "posix-colon",
        name: "Documentary",
        downloadDir: "/torrents",
        files: [TorrentFile(name: fileName, length: 100, bytesCompleted: 100)]
      )
      let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: [target],
        allTorrents: [target, sibling]
      )
      #expect(!selection.hasUninspectablePaths)
      #expect(PayloadCollisionDetector.canInspectFiles(target.files, downloadDir: "/torrents"))
    }
  }

  @Test("canInspectFiles enforces downloadDir-specific Windows and POSIX rules")
  func canInspectFilesWithDownloadDir() {
    let windowsInvalid: [String] = [
      "Season 1\\ep01.mkv:zone.identifier",
      "dir\\file\rname.mkv",
      "dir\\file\nname.mkv",
      "Season 1\\.. \\ep01.mkv",
      "Season 1\\ep01.mkv.",
      "Season 1\\ep01.mkv ",
      "M: 1931.mkv",
    ]
    for path in windowsInvalid {
      let files = [TorrentFile(name: path, length: 100, bytesCompleted: 100)]
      #expect(!PayloadCollisionDetector.canInspectFiles(files, downloadDir: "D:\\Torrents"))
      #expect(!PayloadCollisionDetector.canInspectFiles(files, downloadDir: "\\\\NAS\\Media"))
    }

    let validFiles = [TorrentFile(name: "Season 1\\ep01.mkv", length: 100, bytesCompleted: 100)]
    #expect(PayloadCollisionDetector.canInspectFiles(validFiles, downloadDir: "D:\\Torrents"))
    #expect(!PayloadCollisionDetector.canInspectFiles(validFiles, downloadDir: "D:"))
    #expect(!PayloadCollisionDetector.canInspectFiles(validFiles, downloadDir: "\\\\server"))
  }

  @Test("SeedingReclaimer groups Windows cross-seeds, marks H&R siblings, and avoids double count")
  func seedingReclaimerWindowsGrouping() {
    let satisfied = makeTorrent(
      id: "reclaim-a",
      name: "Show",
      downloadDir: "D:\\Torrents\\Shows",
      totalSize: 10 * Self.gib,
      uploadRatio: 2.0,
      secondsSeeding: 100 * 3_600,
      files: [
        TorrentFile(
          name: "Show\\Season 1\\Ep01.mkv", length: 10 * Self.gib, bytesCompleted: 10 * Self.gib)
      ]
    )
    let satisfiedCrossSeed = makeTorrent(
      id: "reclaim-b",
      name: "show",
      downloadDir: "d:/torrents/shows/",
      totalSize: 10 * Self.gib,
      uploadRatio: 2.0,
      secondsSeeding: 100 * 3_600,
      files: [
        TorrentFile(
          name: "show/season 1/ep01.mkv", length: 10 * Self.gib, bytesCompleted: 10 * Self.gib)
      ]
    )
    let protectedNested = makeTorrent(
      id: "reclaim-protected",
      name: "ep01.mkv",
      downloadDir: "D:\\Torrents\\Shows\\Show\\Season 1",
      totalSize: 10 * Self.gib,
      uploadRatio: 0.2,
      secondsSeeding: 3_600
    )

    let report = SeedingReclaimer.evaluate(
      torrents: [satisfied, satisfiedCrossSeed, protectedNested],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: true),
      criteria: ReclaimCriteria(
        minInactiveDays: 1,
        minSizeBytes: Self.gib,
        minSeeders: 1,
        minRatio: 1.0
      ),
      now: Self.now
    )

    #expect(report.candidates.count == 2)
    #expect(report.candidates.allSatisfy { $0.hasProtectedCrossSeedSibling })
    #expect(report.candidates.allSatisfy { $0.crossSeedSiblingCount == 2 })
    #expect(report.candidates.allSatisfy { $0.nonCandidateSiblingCount == 1 })
    #expect(report.totalReclaimableBytes == 0)

    let unprotectedReport = SeedingReclaimer.evaluate(
      torrents: [satisfied, satisfiedCrossSeed],
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: true),
      criteria: ReclaimCriteria(
        minInactiveDays: 1,
        minSizeBytes: Self.gib,
        minSeeders: 1,
        minRatio: 1.0
      ),
      now: Self.now
    )

    #expect(unprotectedReport.candidates.count == 2)
    #expect(unprotectedReport.candidates.allSatisfy { !$0.hasProtectedCrossSeedSibling })
    #expect(unprotectedReport.candidates.allSatisfy { $0.crossSeedSiblingCount == 1 })
    #expect(unprotectedReport.candidates.allSatisfy { $0.nonCandidateSiblingCount == 0 })
    #expect(unprotectedReport.totalReclaimableBytes == 10 * Self.gib)
  }
}
