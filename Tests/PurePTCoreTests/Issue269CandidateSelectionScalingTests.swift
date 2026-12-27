import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #269 PayloadCollisionDetector candidate selection scaling & parity")
struct Issue269CandidateSelectionScalingTests {
  private struct ReferenceDescriptor {
    let dirComponents: [String]
    let rootComponentsList: [[String]]
    let positiveTotalSize: Int64?
  }

  private struct ReferenceIdentity: Hashable {
    let id: TorrentID
    let transmissionID: Int?
  }

  private struct CancelError: Error {}

  private static func makeTorrent(
    id: String,
    name: String,
    downloadDir: String,
    totalSize: Int64 = 1_000_000,
    files: [TorrentFile] = [],
    transmissionID: Int? = nil
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      transmissionID: transmissionID,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: max(0, totalSize),
      downloadedEver: max(0, totalSize),
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 0,
      files: files,
      hashString: id
    )
  }

  private static func referenceSelect(
    targets: [Torrent],
    allTorrents: [Torrent],
    maxSiblings: Int = 200
  ) -> FileInspectionCandidateSelection {
    guard !targets.isEmpty else {
      return FileInspectionCandidateSelection(
        targetIDs: [],
        siblingIDs: [],
        totalCompatibleSiblings: 0
      )
    }

    func parse(_ raw: String) -> (components: [String], caseInsensitive: Bool)? {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
      if trimmed.hasPrefix("\\\\") {
        let after = trimmed.dropFirst(2)
        let parts = after.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }
        guard parts.count >= 2 else { return nil }
        let server = String(parts[0]).lowercased()
        let share = String(parts[1]).lowercased()
        let rest = parts.dropFirst(2).map { $0.lowercased() }.filter { !$0.isEmpty && $0 != "." }
        return (["//\(server)/\(share)"] + rest, true)
      }
      if trimmed.count >= 3,
        let first = trimmed.first,
        first.isASCII && first.isLetter,
        trimmed[trimmed.index(after: trimmed.startIndex)] == ":"
      {
        let drive = "\(first.lowercased()):/"
        let rest = trimmed.dropFirst(3)
          .split { $0 == "/" || $0 == "\\" }
          .map { $0.lowercased() }
          .filter { !$0.isEmpty && $0 != "." }
        return ([drive] + rest, true)
      }
      guard trimmed.hasPrefix("/") else { return nil }
      let parts =
        trimmed
        .split(separator: "/")
        .map(String.init)
        .filter { !$0.isEmpty && $0 != "." }
      return (parts, false)
    }

    var targetIDs: [TorrentID] = []
    var seenTargetIDs = Set<TorrentID>()
    var descriptors: [ReferenceDescriptor] = []
    var hasUninspectable = false

    for target in targets {
      guard let parsed = parse(target.downloadDir) else {
        hasUninspectable = true
        continue
      }
      if target.files.isEmpty, seenTargetIDs.insert(target.id).inserted {
        targetIDs.append(target.id)
      }
      var roots: [[String]] = []
      let trimmedName = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmedName.isEmpty && trimmedName != "." && trimmedName != ".."
        && !trimmedName.contains("/") && !trimmedName.contains("\\")
      {
        let folded = parsed.caseInsensitive ? trimmedName.lowercased() : trimmedName
        roots.append(parsed.components + [folded])
      }
      for file in target.files {
        let components =
          file.name
          .split { $0 == "/" || $0 == "\\" }
          .map(String.init)
          .filter { !$0.isEmpty && $0 != "." }
        guard let top = components.first, !components.contains("..") else {
          hasUninspectable = true
          continue
        }
        let folded = parsed.caseInsensitive ? top.lowercased() : top
        let root = parsed.components + [folded]
        if !roots.contains(root) {
          roots.append(root)
        }
      }
      descriptors.append(
        ReferenceDescriptor(
          dirComponents: parsed.components,
          rootComponentsList: roots,
          positiveTotalSize: target.totalSize > 0 ? target.totalSize : nil
        )
      )
    }

    guard !descriptors.isEmpty else {
      return FileInspectionCandidateSelection(
        targetIDs: targetIDs,
        siblingIDs: [],
        totalCompatibleSiblings: 0,
        hasUninspectablePaths: hasUninspectable
      )
    }

    let targetIdentities = Set(
      targets.map { ReferenceIdentity(id: $0.id, transmissionID: $0.transmissionID) }
    )
    var seenSiblingIDs = Set<TorrentID>()
    var ranked: [(id: TorrentID, tier: Int, index: Int)] = []

    for (index, candidate) in allTorrents.enumerated()
    where !targetIdentities.contains(
      ReferenceIdentity(id: candidate.id, transmissionID: candidate.transmissionID)
    ) {
      guard let parsed = parse(candidate.downloadDir) else {
        hasUninspectable = true
        continue
      }
      if !candidate.files.isEmpty {
        let compatible = descriptors.contains {
          $0.dirComponents.starts(with: parsed.components)
            || parsed.components.starts(with: $0.dirComponents)
        }
        let inspectable = candidate.files.allSatisfy { file in
          !file.name.isEmpty && !file.name.contains("../") && !file.name.hasPrefix("/")
        }
        if compatible && !inspectable {
          hasUninspectable = true
        }
        continue
      }
      let trimmedName = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let candidateRoot: [String]? =
        (!trimmedName.isEmpty && trimmedName != "." && trimmedName != ".."
          && !trimmedName.contains("/") && !trimmedName.contains("\\"))
        ? parsed.components + [parsed.caseInsensitive ? trimmedName.lowercased() : trimmedName]
        : nil

      var bestTier: Int?
      for desc in descriptors {
        guard
          desc.dirComponents.starts(with: parsed.components)
            || parsed.components.starts(with: desc.dirComponents)
        else {
          continue
        }
        let tier: Int
        let isTargetRootNested = desc.rootComponentsList.contains {
          parsed.components.starts(with: $0)
        }
        let isCandidateRootNested =
          candidateRoot.map { desc.dirComponents.starts(with: $0) } ?? false
        if isTargetRootNested || isCandidateRootNested {
          tier = 0
        } else {
          let isStrictlyNested = parsed.components != desc.dirComponents
          let matchesSize =
            desc.positiveTotalSize != nil
            && candidate.totalSize > 0
            && candidate.totalSize == desc.positiveTotalSize
          if isStrictlyNested && matchesSize {
            tier = 1
          } else if isStrictlyNested {
            tier = 2
          } else if matchesSize {
            tier = 3
          } else {
            tier = 4
          }
        }
        bestTier = bestTier.map { min($0, tier) } ?? tier
      }

      if let bestTier, seenSiblingIDs.insert(candidate.id).inserted {
        ranked.append((id: candidate.id, tier: bestTier, index: index))
      }
    }

    ranked.sort { lhs, rhs in
      if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
      return lhs.index < rhs.index
    }
    return FileInspectionCandidateSelection(
      targetIDs: targetIDs,
      siblingIDs: Array(ranked.prefix(max(0, maxSiblings)).map(\.id)),
      totalCompatibleSiblings: ranked.count,
      hasUninspectablePaths: hasUninspectable
    )
  }

  @Test("Indexed trie matches reference tier ranking across POSIX, root, Windows, and UNC paths")
  func parityAcrossAllTiersAndPathFamilies() {
    let targets: [Torrent] = [
      Self.makeTorrent(
        id: "t-root",
        name: "RootPack",
        downloadDir: "/",
        totalSize: 700
      ),
      Self.makeTorrent(
        id: "t-posix",
        name: "Show.S01",
        downloadDir: "/data/tv",
        totalSize: 1_000,
        files: [
          TorrentFile(name: "ExtraRoot/ep1.mkv", length: 500, bytesCompleted: 500),
          TorrentFile(name: "ExtraRoot/ep2.mkv", length: 500, bytesCompleted: 500),
        ]
      ),
      Self.makeTorrent(
        id: "t-deep",
        name: "Disc1",
        downloadDir: "/data/movies/Series/BoxSet",
        totalSize: 2_000
      ),
      Self.makeTorrent(
        id: "t-zero",
        name: "ZeroSize",
        downloadDir: "/data/zero",
        totalSize: 0
      ),
      Self.makeTorrent(
        id: "t-win",
        name: "WinPack",
        downloadDir: "D:\\Downloads\\Movies",
        totalSize: 3_000
      ),
      Self.makeTorrent(
        id: "t-unc",
        name: "UNCPack",
        downloadDir: "\\\\NAS\\Media\\Archive",
        totalSize: 4_000
      ),
    ]

    let siblings: [Torrent] = [
      // Tier 0: nested under root target's payload root.
      Self.makeTorrent(
        id: "s-root-t0", name: "item.mkv", downloadDir: "/RootPack/sub", totalSize: 1),
      // Tier 0: nested under target's file-derived root.
      Self.makeTorrent(
        id: "s-file-t0", name: "item.mkv", downloadDir: "/data/tv/ExtraRoot/sub", totalSize: 1),
      // Tier 0: candidate root wraps target directory (reverse nesting).
      Self.makeTorrent(id: "s-cand-t0", name: "Series", downloadDir: "/data/movies", totalSize: 99),
      // Tier 0: Windows case-insensitive root nesting.
      Self.makeTorrent(
        id: "s-win-t0", name: "part.mkv", downloadDir: "d:/downloads/movies/winpack/cd1",
        totalSize: 1),
      // Tier 0: UNC case-insensitive candidate root wrapping target (unambiguous backslash prefix).
      Self.makeTorrent(
        id: "s-unc-t0", name: "archive", downloadDir: "\\\\nas\\media", totalSize: 1),
      // Tier 1: strictly nested ancestor/descendant + matching positive size.
      Self.makeTorrent(
        id: "s-desc-t1", name: "other", downloadDir: "/data/tv/4k", totalSize: 1_000),
      Self.makeTorrent(
        id: "s-anc-t1", name: "unrelated", downloadDir: "/data/movies", totalSize: 2_000),
      // Tier 2: strictly nested without matching size (including zero-size pair).
      Self.makeTorrent(id: "s-zero-t2", name: "other", downloadDir: "/data/zero/sub", totalSize: 0),
      Self.makeTorrent(
        id: "s-win-t2", name: "other", downloadDir: "D:\\Downloads\\Movies\\Other", totalSize: 5),
      // Tier 3: exact same directory + matching positive size.
      Self.makeTorrent(id: "s-same-t3", name: "same", downloadDir: "/data/tv", totalSize: 1_000),
      // Tier 4: exact same directory without matching size (and zero == zero stays tier 4).
      Self.makeTorrent(id: "s-same-t4", name: "other", downloadDir: "/data/tv", totalSize: 999),
      Self.makeTorrent(id: "s-zero-t4", name: "other", downloadDir: "/data/zero", totalSize: 0),
      // Non-overlapping sibling (still overlaps with root "/" target as tier 2!).
      Self.makeTorrent(id: "s-other-root", name: "iso", downloadDir: "/var/isos", totalSize: 5),
      // Duplicate sibling ID keeps first occurrence's tier and position.
      Self.makeTorrent(
        id: "s-same-t4", name: "dup", downloadDir: "/data/tv/ExtraRoot", totalSize: 1_000),
      // Pre-populated inspectable candidate should be excluded from siblingIDs.
      Self.makeTorrent(
        id: "s-has-files",
        name: "loaded",
        downloadDir: "/data/tv",
        totalSize: 1_000,
        files: [
          TorrentFile(name: "loaded/file.mkv", length: 1_000, bytesCompleted: 1_000)
        ]
      ),
    ]

    let allTorrents = targets + siblings
    let actual = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: 200
    )
    let expected = Self.referenceSelect(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: 200
    )

    #expect(actual == expected)
    #expect(!actual.hasUninspectablePaths)

    let cappedActual = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: 5
    )
    let cappedExpected = Self.referenceSelect(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: 5
    )
    #expect(cappedActual == cappedExpected)
    #expect(cappedActual.truncatedSiblings)
  }

  @Test("Candidate selection preserves hasUninspectablePaths fail-closed parity")
  func uninspectablePathsFailClosed() {
    let targetWithBadFile = Self.makeTorrent(
      id: "t-bad-file",
      name: "GoodName",
      downloadDir: "/data/movies",
      files: [TorrentFile(name: "../escape.mkv", length: 100, bytesCompleted: 100)]
    )
    let okSibling = Self.makeTorrent(
      id: "s-ok",
      name: "Other",
      downloadDir: "/data/movies/GoodName",
      totalSize: 100
    )
    let selectionWithBadTargetFile = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [targetWithBadFile],
      allTorrents: [targetWithBadFile, okSibling]
    )
    #expect(selectionWithBadTargetFile.hasUninspectablePaths)
    #expect(selectionWithBadTargetFile.siblingIDs == [okSibling.id])

    let validTarget = Self.makeTorrent(id: "t-valid", name: "Movie", downloadDir: "/data/movies")
    let incompatibleBadFiles = Self.makeTorrent(
      id: "s-incompat",
      name: "Elsewhere",
      downloadDir: "/srv/backups",
      files: [TorrentFile(name: "../bad.bin", length: 1, bytesCompleted: 1)]
    )
    let incompatibleSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [validTarget],
      allTorrents: [validTarget, incompatibleBadFiles]
    )
    #expect(!incompatibleSelection.hasUninspectablePaths)

    let compatibleBadFiles = Self.makeTorrent(
      id: "s-compat",
      name: "Nested",
      downloadDir: "/data/movies/nested",
      files: [TorrentFile(name: "../bad.bin", length: 1, bytesCompleted: 1)]
    )
    let compatibleSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [validTarget],
      allTorrents: [validTarget, compatibleBadFiles]
    )
    #expect(compatibleSelection.hasUninspectablePaths)

    // Reverse-nested ancestor directory wrapping the target with uninspectable files.
    let ancestorBadFiles = Self.makeTorrent(
      id: "s-ancestor-bad",
      name: "Ancestor",
      downloadDir: "/data",
      files: [TorrentFile(name: "../bad.bin", length: 1, bytesCompleted: 1)]
    )
    let ancestorSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [validTarget],
      allTorrents: [validTarget, ancestorBadFiles]
    )
    #expect(ancestorSelection.hasUninspectablePaths)

    let badDirSibling = Self.makeTorrent(
      id: "s-baddir",
      name: "Relative",
      downloadDir: "../escape"
    )
    let badDirSelection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: [validTarget],
      allTorrents: [validTarget, badDirSibling]
    )
    #expect(badDirSelection.hasUninspectablePaths)
  }

  @Test("Candidate selection scales for multi-hundred targets and flat multi-thousand-file targets")
  func scalingMultiHundredTargetsAndFlatThousandsOfFiles() {
    let flatFiles = (0..<5_000).map { idx in
      TorrentFile(
        name: "file_\(idx).bin",
        length: 100,
        bytesCompleted: 100
      )
    }
    let flatTarget = Self.makeTorrent(
      id: "flat-target",
      name: "FlatPack",
      downloadDir: "/library/bulk",
      totalSize: 500_000,
      files: flatFiles
    )
    let extraTargets = (0..<299).map { idx in
      Self.makeTorrent(
        id: "target-\(idx)",
        name: "Pack.\(idx)",
        downloadDir: "/library/cat_\(idx % 10)/sub_\(idx % 3)",
        totalSize: Int64(1_000_000 + idx)
      )
    }
    let targets = [flatTarget] + extraTargets

    let tier0Hit = Self.makeTorrent(
      id: "hit-tier0",
      name: "sub.mkv",
      downloadDir: "/library/bulk/file_4999.bin",
      totalSize: 42
    )
    let unrelatedAndNestedSiblings = (0..<600).map { idx in
      Self.makeTorrent(
        id: "sib-\(idx)",
        name: "Sibling.\(idx)",
        downloadDir: idx % 3 == 0 ? "/library/cat_\(idx % 10)" : "/other/pool_\(idx % 20)",
        totalSize: Int64(2_000_000 + idx)
      )
    }
    let allTorrents = targets + unrelatedAndNestedSiblings + [tier0Hit]

    let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents,
      maxSiblings: 200
    )

    #expect(selection.targetIDs.count == 299)
    #expect(!selection.hasUninspectablePaths)
    #expect(selection.siblingIDs.first == tier0Hit.id)
    #expect(selection.siblingIDs.count == 200)
    #expect(selection.truncatedSiblings)
  }

  @Test("Candidate selection stops promptly when checkCancellation throws")
  func checkCancellationStopsExecution() {
    let targets = (0..<100).map { idx in
      Self.makeTorrent(id: "t-\(idx)", name: "T.\(idx)", downloadDir: "/data/\(idx)")
    }
    var calls = 0
    #expect(throws: CancelError.self) {
      _ = try PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: targets,
        allTorrents: targets,
        checkCancellation: {
          calls += 1
          if calls >= 2 {
            throw CancelError()
          }
        }
      )
    }
  }
}
