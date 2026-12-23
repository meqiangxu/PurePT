import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #175 Cross-Seed Collision Scaling & Equivalence Tests")
struct Issue175CrossSeedScalingTests {
  private func makeTorrent(
    id: String,
    transmissionID: Int? = nil,
    name: String,
    downloadDir: String = "/downloads",
    hashString: String? = nil,
    status: TorrentStatus = .seed,
    files: [TorrentFile] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      transmissionID: transmissionID,
      name: name,
      status: status,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      files: files,
      hashString: hashString ?? id,
      isPrivate: true,
      secondsSeeding: 86_400
    )
  }

  private func makeCollectionFiles(count: Int, prefix: String = "Collection") -> [TorrentFile] {
    (0..<count).map { index in
      let formatted = String(format: "%05d", index)
      return TorrentFile(
        name: "\(prefix)/file-\(formatted).mkv",
        length: 1_000,
        bytesCompleted: 1_000
      )
    }
  }

  @Test("Partially loaded siblings match exact IDs, counts, samples, and reasons")
  func partiallyLoadedSiblingEquivalence() {
    let targetFiles = [
      TorrentFile(name: "Collection/file-00004.mkv", length: 100, bytesCompleted: 100),
      TorrentFile(name: "Collection/file-00001.mkv", length: 100, bytesCompleted: 100),
      TorrentFile(name: "Collection/sub/file-00003.mkv", length: 100, bytesCompleted: 100),
      TorrentFile(name: "Collection/file-00002.mkv", length: 100, bytesCompleted: 100),
      TorrentFile(name: "Collection/shared.mkv", length: 100, bytesCompleted: 100),
    ]
    let targetA = makeTorrent(id: "t-a", name: "Collection", downloadDir: "/downloads")
    let targetB = makeTorrent(
      id: "t-b",
      name: "SharedExtra",
      downloadDir: "/downloads",
      files: [
        TorrentFile(name: "Collection/shared.mkv", length: 100, bytesCompleted: 100),
        TorrentFile(name: "Collection/file-00000.mkv", length: 100, bytesCompleted: 100),
      ]
    )
    let targetUnloaded = makeTorrent(
      id: "t-unloaded",
      name: "NestedUnloaded",
      downloadDir: "/downloads/Collection"
    )

    let unloadedCollection = makeTorrent(
      id: "s-collection",
      name: "Collection",
      downloadDir: "/downloads"
    )
    let unloadedDownloads = makeTorrent(
      id: "s-downloads",
      name: "downloads",
      downloadDir: "/"
    )
    let unloadedSingleFile = makeTorrent(
      id: "s-single",
      name: "file-00002.mkv",
      downloadDir: "/downloads/Collection"
    )
    let loadedPartialSibling = makeTorrent(
      id: "s-loaded",
      name: "LoadedPartial",
      downloadDir: "/downloads",
      files: [
        TorrentFile(name: "Collection/file-00004.mkv", length: 100, bytesCompleted: 100),
        TorrentFile(name: "Collection/NestedUnloaded", length: 100, bytesCompleted: 100),
        TorrentFile(name: "Collection/unrelated.mkv", length: 100, bytesCompleted: 100),
      ]
    )
    let disjointSibling = makeTorrent(
      id: "s-disjoint",
      name: "Collection",
      downloadDir: "/other"
    )

    let targets = [targetA, targetB, targetUnloaded]
    let allTorrents =
      targets + [
        unloadedCollection,
        unloadedDownloads,
        unloadedSingleFile,
        loadedPartialSibling,
        disjointSibling,
      ]
    let report = PayloadCollisionDetector.detectCollisions(
      targets: targets,
      allTorrents: allTorrents,
      filesByTorrentID: [targetA.id: targetFiles]
    )

    #expect(report.affectedSiblingCount == 4)
    #expect(
      report.collisions.map(\.id) == [
        TorrentID("s-collection"),
        TorrentID("s-downloads"),
        TorrentID("s-single"),
        TorrentID("s-loaded"),
      ]
    )

    let byID = Dictionary(uniqueKeysWithValues: report.collisions.map { ($0.id, $0) })

    let collectionCollision = byID[TorrentID("s-collection")]
    #expect(collectionCollision?.affectedTargetIDs == [targetA.id, targetB.id, targetUnloaded.id])
    #expect(
      collectionCollision?.reasons == [
        .identicalPayloadPath("/downloads/Collection"),
        .overlappingFilePaths(
          samplePaths: [
            "/downloads/Collection/NestedUnloaded",
            "/downloads/Collection/file-00000.mkv",
            "/downloads/Collection/file-00001.mkv",
          ],
          totalCount: 7
        ),
      ]
    )

    let downloadsCollision = byID[TorrentID("s-downloads")]
    #expect(downloadsCollision?.affectedTargetIDs == [targetA.id, targetB.id, targetUnloaded.id])
    #expect(
      downloadsCollision?.reasons == [
        .overlappingFilePaths(
          samplePaths: [
            "/downloads/Collection/NestedUnloaded",
            "/downloads/Collection/file-00000.mkv",
            "/downloads/Collection/file-00001.mkv",
          ],
          totalCount: 7
        )
      ]
    )

    let singleCollision = byID[TorrentID("s-single")]
    #expect(singleCollision?.affectedTargetIDs == [targetA.id])
    #expect(
      singleCollision?.reasons == [
        .overlappingFilePaths(
          samplePaths: ["/downloads/Collection/file-00002.mkv"],
          totalCount: 1
        )
      ]
    )

    let loadedCollision = byID[TorrentID("s-loaded")]
    // Both targetA and targetB share top-level payload root /downloads/Collection with s-loaded.
    #expect(loadedCollision?.affectedTargetIDs == [targetA.id, targetB.id, targetUnloaded.id])
    #expect(
      loadedCollision?.reasons == [
        .identicalPayloadPath("/downloads/Collection"),
        .overlappingFilePaths(
          samplePaths: [
            "/downloads/Collection/NestedUnloaded",
            "/downloads/Collection/file-00004.mkv",
          ],
          totalCount: 2
        ),
      ]
    )
  }

  @Test("Cancellation interrupts large file lists and sibling scans without a partial report")
  func cancellationDuringScan() {
    let target = makeTorrent(id: "target", name: "Collection")
    let siblings = (0..<100).map { makeTorrent(id: "sibling-\($0)", name: "Collection") }
    let files = makeCollectionFiles(count: 1_000)
    for (candidates, targetFiles) in [([siblings[0]], files), (siblings, [])] {
      var checks = 0
      #expect(throws: CancellationError.self) {
        try PayloadCollisionDetector.detectCollisions(
          targets: [target],
          allTorrents: [target] + candidates,
          filesByTorrentID: [target.id: targetFiles]
        ) {
          checks += 1
          if checks == 32 { throw CancellationError() }
        }
      }
      #expect(checks == 32)
    }
  }

  @Test("detectCollisions avoids duplicate ancestor scans at 4k and 10k files")
  func nearLinearScalingAt4kAnd10kFiles() {
    func runSingleCollection(count: Int) -> (CrossSeedCollisionReport, Duration) {
      let target = makeTorrent(id: "target", name: "Collection", downloadDir: "/downloads")
      let sibling = makeTorrent(id: "sibling", name: "Collection", downloadDir: "/downloads")
      let files = makeCollectionFiles(count: count)
      let clock = ContinuousClock()
      let start = clock.now
      let report = PayloadCollisionDetector.detectCollisions(
        targets: [target],
        allTorrents: [target, sibling],
        filesByTorrentID: [target.id: files]
      )
      let elapsed = start.duration(to: clock.now)
      return (report, elapsed)
    }

    // Warm up once to reduce cold-path allocator jitter.
    _ = runSingleCollection(count: 256)

    let (report2k, duration2k) = runSingleCollection(count: 2_000)
    let (report4k, duration4k) = runSingleCollection(count: 4_000)
    let (report10k, duration10k) = runSingleCollection(count: 10_000)

    for (count, report) in [(2_000, report2k), (4_000, report4k), (10_000, report10k)] {
      #expect(report.affectedSiblingCount == 1)
      let collision = report.collisions.first
      #expect(collision?.id == TorrentID("sibling"))
      #expect(collision?.affectedTargetIDs == [TorrentID("target")])
      #expect(
        collision?.reasons == [
          .identicalPayloadPath("/downloads/Collection"),
          .overlappingFilePaths(
            samplePaths: [
              "/downloads/Collection/file-00000.mkv",
              "/downloads/Collection/file-00001.mkv",
              "/downloads/Collection/file-00002.mkv",
            ],
            totalCount: count
          ),
        ]
      )
    }

    let seconds = { (duration: Duration) -> Double in
      Double(duration.components.seconds)
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    }
    let t2k = max(seconds(duration2k), 0.001)
    let t4k = seconds(duration4k)
    let t10k = seconds(duration10k)
    // Quadratic scaling grows ~25x from 2k to 10k; linear scaling stays ~5x (allow CI headroom).
    #expect(t4k < max(t2k * 6.0, 0.5))
    #expect(t10k < max(t2k * 12.0, 1.5))
  }

  @Test("detectCollisions indexes multi-directory targets directly across 100 unloaded siblings")
  func multiDirectoryDirectAncestorLookup() {
    let dirCount = 100
    let filesPerDir = 100
    var files: [TorrentFile] = []
    files.reserveCapacity(dirCount * filesPerDir)
    var siblings: [Torrent] = []
    siblings.reserveCapacity(dirCount)

    for dir in 0..<dirCount {
      let dirName = String(format: "dir-%03d", dir)
      for file in 0..<filesPerDir {
        let fileName = String(format: "ep-%03d.mkv", file)
        files.append(
          TorrentFile(
            name: "Pack/\(dirName)/\(fileName)",
            length: 500,
            bytesCompleted: 500
          )
        )
      }
      siblings.append(
        makeTorrent(
          id: "sib-\(dirName)",
          name: dirName,
          downloadDir: "/downloads/Pack"
        )
      )
    }

    let target = makeTorrent(id: "target-pack", name: "Pack", downloadDir: "/downloads")
    let report = PayloadCollisionDetector.detectCollisions(
      targets: [target],
      allTorrents: [target] + siblings,
      filesByTorrentID: [target.id: files]
    )

    #expect(report.affectedSiblingCount == dirCount)
    for collision in report.collisions {
      let dirName = collision.siblingTorrent.name
      #expect(collision.affectedTargetIDs == [target.id])
      #expect(
        collision.reasons == [
          .overlappingFilePaths(
            samplePaths: [
              "/downloads/Pack/\(dirName)/ep-000.mkv",
              "/downloads/Pack/\(dirName)/ep-001.mkv",
              "/downloads/Pack/\(dirName)/ep-002.mkv",
            ],
            totalCount: filesPerDir
          )
        ]
      )
    }
  }
}
