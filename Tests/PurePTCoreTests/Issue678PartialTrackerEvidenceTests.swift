import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 678 Partial Tracker Evidence Confirmation")
struct Issue678PartialTrackerEvidenceTests {
  // MARK: - Helpers

  private static func bencodeString(_ value: String) -> Data {
    let bytes = Data(value.utf8)
    var out = Data("\(bytes.count):".utf8)
    out.append(bytes)
    return out
  }

  private static func bencodeBytes(_ bytes: Data) -> Data {
    var out = Data("\(bytes.count):".utf8)
    out.append(bytes)
    return out
  }

  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
  }

  private static func bencodeDict(_ entries: [(String, Data)]) -> Data {
    let sorted = entries.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
    var out = Data("d".utf8)
    for (key, value) in sorted {
      out.append(bencodeString(key))
      out.append(value)
    }
    out.append(UInt8(ascii: "e"))
    return out
  }

  private static func makeV1Torrent(
    name: String,
    announce: String,
    isPrivate: Bool = true,
    length: Int64 = 1024,
    pieceLength: Int64 = 16_384,
    pieceSeed: UInt8 = 0x42
  ) -> (data: Data, infoHashV1: String) {
    let pieceCount = max(1, Int(1 + (length - 1) / pieceLength))
    let pieces = Data(repeating: pieceSeed, count: pieceCount * 20)
    let infoEntries: [(String, Data)] = [
      ("length", bencodeInt(length)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("pieces", bencodeBytes(pieces)),
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ]
    let infoData = bencodeDict(infoEntries)
    let hash = Insecure.SHA1.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    let rootEntries: [(String, Data)] = [
      ("announce", bencodeString(announce)),
      ("info", infoData),
    ]
    return (bencodeDict(rootEntries), hash)
  }

  private static func makeTorrentModel(id: TorrentID, name: String) -> Torrent {
    Torrent(
      id: id,
      transmissionID: 1,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2048,
      downloadedEver: 1024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://tracker.example/announce",
          scrape: "",
          host: "tracker.example",
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 0,
          lastAnnouncePeerCount: 5,
          nextAnnounceTime: 0,
          seederCount: 5,
          leecherCount: 0,
          downloadCount: 10,
          hasAnnounced: true,
          announceState: 0
        )
      ],
      labels: ["pt"],
      category: "movies",
      autoManaged: true,
      hashString: id.rawValue,
      isPrivate: true
    )
  }

  private static func archiveAndEvaluateCoverage(
    torrent: Torrent,
    resolved: [TaskResolvedEntry]
  ) throws -> (payload: TaskArchivePayload, coverage: TrackerCleanupRecoveryCoverageStatus) {
    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .qbittorrent,
      sourceVersion: "5.0.0",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )
    try TaskMetadataArchiveService.validatePayload(payload)
    let verifiedSHAs = Set(payload.originals.map(\.sha256Hex))
    let coverage = TrackerCleanupRecoveryCoverage.evaluate(
      torrentID: torrent.id,
      archiveRecords: payload.tasks,
      verifiedEmbeddedSHAs: verifiedSHAs
    )
    return (payload, coverage)
  }

  // MARK: - Tests

  @Test("Empty tracker evidence stays structurally valid and does not verify coverage")
  func emptyEvidenceDoesNotConfirm() async throws {
    let announce = "https://tracker.example/announce?passkey=OLDKEY"
    let built = Self.makeV1Torrent(name: "empty-ev.mkv", announce: announce)
    let tid = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: tid, name: "empty-ev.mkv")
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: built.data,
      suggestedFilename: "empty-ev.torrent",
      provenance: .approvedMetadataFolder
    )
    let emptyEvidence = TaskTrackerEvidence(isPrivate: nil, sanitizedHosts: [])

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [tid],
      sourceEvidenceByTaskID: [built.infoHashV1: emptyEvidence],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )

    let entry = try #require(resolved.first)
    #expect(entry.result.status == .validated)
    #expect(entry.result.confirmation == .structurallyValid)
    #expect(entry.candidate != nil)

    let archived = try Self.archiveAndEvaluateCoverage(torrent: torrent, resolved: resolved)
    #expect(archived.payload.tasks.first?.status == .validatedOriginal)
    #expect(archived.payload.tasks.first?.confirmation == .structurallyValid)
    #expect(archived.coverage == .inventoryOnlyNeedsOriginal)
  }

  @Test("Host-only evidence after passkey rotation stays structurally valid")
  func hostOnlyEvidenceAfterPasskeyRotationDoesNotConfirm() async throws {
    let oldAnnounce = "https://tracker.example/announce?passkey=OLDPASSKEY"
    let built = Self.makeV1Torrent(name: "rotated-host-only.mkv", announce: oldAnnounce)
    let tid = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: tid, name: "rotated-host-only.mkv")
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: built.data,
      suggestedFilename: "rotated-host-only.torrent",
      provenance: .approvedMetadataFolder
    )
    // Live source rotated passkey, but only host + private flag were supplied.
    let hostOnlyEvidence = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: ["tracker.example"],
      announceSetFingerprint: nil
    )

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [tid],
      sourceEvidenceByTaskID: [built.infoHashV1: hostOnlyEvidence],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )

    let entry = try #require(resolved.first)
    #expect(entry.result.status == .validated)
    #expect(entry.result.confirmation == .structurallyValid)
    #expect(entry.result.reason.contains("OLDPASSKEY") == false)

    let archived = try Self.archiveAndEvaluateCoverage(torrent: torrent, resolved: resolved)
    #expect(archived.payload.tasks.first?.confirmation == .structurallyValid)
    #expect(archived.coverage == .inventoryOnlyNeedsOriginal)
  }

  @Test("Evidence missing private flag or hosts stays structurally valid")
  func partialEvidenceMissingPrivateOrHostsDoesNotConfirm() async throws {
    let announce = "https://tracker.example/announce?passkey=KEY123"
    let built = Self.makeV1Torrent(name: "partial.mkv", announce: announce)
    let tid = TorrentID(built.infoHashV1)
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: built.data,
      suggestedFilename: "partial.torrent",
      provenance: .approvedMetadataFolder
    )
    let fingerprint = try #require(
      TaskMetadataValidator.computeAnnounceSetFingerprint(urls: [announce])
    )

    let missingPrivate = TaskTrackerEvidence(
      isPrivate: nil,
      sanitizedHosts: ["tracker.example"],
      announceSetFingerprint: fingerprint
    )
    let resolvedMissingPrivate = try await TaskMetadataResolver.resolve(
      taskIDs: [tid],
      sourceEvidenceByTaskID: [built.infoHashV1: missingPrivate],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )
    #expect(resolvedMissingPrivate.first?.result.status == .validated)
    #expect(resolvedMissingPrivate.first?.result.confirmation == .structurallyValid)

    let missingHosts = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: [],
      announceSetFingerprint: fingerprint
    )
    let resolvedMissingHosts = try await TaskMetadataResolver.resolve(
      taskIDs: [tid],
      sourceEvidenceByTaskID: [built.infoHashV1: missingHosts],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )
    #expect(resolvedMissingHosts.first?.result.status == .validated)
    #expect(resolvedMissingHosts.first?.result.confirmation == .structurallyValid)

    let whitespaceFingerprint = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: ["tracker.example"],
      announceSetFingerprint: "   "
    )
    let resolvedWhitespace = try await TaskMetadataResolver.resolve(
      taskIDs: [tid],
      sourceEvidenceByTaskID: [built.infoHashV1: whitespaceFingerprint],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )
    #expect(resolvedWhitespace.first?.result.status == .trackerMismatch)
    #expect(resolvedWhitespace.first?.result.confirmation == .rejected)
    #expect(resolvedWhitespace.first?.candidate == nil)
  }

  @Test("Fully matching evidence confirms original and verifies archive coverage")
  func fullyMatchingEvidenceConfirmsAndVerifiesCoverage() async throws {
    let announce = "https://tracker.example/announce?passkey=ACTIVEKEY"
    let built = Self.makeV1Torrent(name: "verified.mkv", announce: announce)
    let tid = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: tid, name: "verified.mkv")
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: built.data,
      suggestedFilename: "verified.torrent",
      provenance: .qbittorrentExport
    )
    let fingerprint = try #require(
      TaskMetadataValidator.computeAnnounceSetFingerprint(urls: [announce])
    )
    let completeEvidence = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: ["tracker.example"],
      announceSetFingerprint: fingerprint
    )

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [tid],
      sourceEvidenceByTaskID: [built.infoHashV1: completeEvidence],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )

    let entry = try #require(resolved.first)
    #expect(entry.result.status == .validated)
    #expect(entry.result.confirmation == .independentlyConfirmed)

    let archived = try Self.archiveAndEvaluateCoverage(torrent: torrent, resolved: resolved)
    #expect(archived.payload.tasks.first?.status == .validatedOriginal)
    #expect(archived.payload.tasks.first?.confirmation == .independentlyConfirmed)
    #expect(archived.coverage == .verifiedArchiveCopy(sha256Hex: candidate.rawSHA256))
  }
}
