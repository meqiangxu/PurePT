import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 679 Announce Tier Matching")
struct Issue679AnnounceTierMatchingTests {
  private static let trackerA = "https://tracker-a.example/announce?passkey=AAA"
  private static let trackerB = "https://tracker-b.example/announce?passkey=BBB"
  private static let trackerC = "https://tracker-c.example/announce?passkey=CCC"
  private static let hostsAB = ["tracker-a.example", "tracker-b.example"]
  private static let hostsABC = [
    "tracker-a.example", "tracker-b.example", "tracker-c.example",
  ]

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

  private static func bencodeList(_ items: [Data]) -> Data {
    var out = Data("l".utf8)
    for item in items {
      out.append(item)
    }
    out.append(UInt8(ascii: "e"))
    return out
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
    name: String = "release.mkv",
    announce: String? = nil,
    announceList: [[String]]? = nil,
    isPrivate: Bool = true
  ) -> (data: Data, infoHashV1: String) {
    let infoEntries: [(String, Data)] = [
      ("length", bencodeInt(1024)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(16_384)),
      ("pieces", bencodeBytes(Data(repeating: 0x42, count: 20))),
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ]
    let infoData = bencodeDict(infoEntries)
    let hash = Insecure.SHA1.hash(data: infoData)
      .map { String(format: "%02x", $0) }
      .joined()
    var rootEntries: [(String, Data)] = [("info", infoData)]
    if let announce {
      rootEntries.append(("announce", bencodeString(announce)))
    }
    if let announceList {
      let encodedTiers = announceList.map { tier in
        bencodeList(tier.map(bencodeString))
      }
      rootEntries.append(("announce-list", bencodeList(encodedTiers)))
    }
    return (bencodeDict(rootEntries), hash)
  }

  private static func resolveCandidate(
    torrent: (data: Data, infoHashV1: String),
    sourceHosts: [String],
    sourceTiers: [[String]]
  ) async throws -> TaskOriginalResolutionResult {
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: torrent.data,
      suggestedFilename: "release.torrent",
      provenance: .approvedMetadataFolder
    )
    let evidence = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: sourceHosts,
      announceSetFingerprint: TaskMetadataValidator.computeAnnounceSetFingerprint(
        tiers: sourceTiers
      )
    )
    let entries = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(torrent.infoHashV1)],
      sourceEvidenceByTaskID: [torrent.infoHashV1: evidence],
      explicitCandidatesByTaskID: [torrent.infoHashV1: [candidate]]
    )
    return try #require(entries.first?.result)
  }

  // MARK: - Regrouping and Reordering Mismatches

  @Test("Same-tier original [[A, B]] must not match split source [[A], [B]]")
  func sameTierDoesNotMatchSplitTiers() async throws {
    let torrent = Self.makeV1Torrent(announceList: [[Self.trackerA, Self.trackerB]])
    let result = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerA], [Self.trackerB]]
    )
    #expect(result.status == .trackerMismatch)
    #expect(result.confirmation == .rejected)
  }

  @Test("Split original [[A], [B]] must not match same-tier source [[A, B]]")
  func splitTiersDoNotMatchSameTier() async throws {
    let torrent = Self.makeV1Torrent(announceList: [[Self.trackerA], [Self.trackerB]])
    let result = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerA, Self.trackerB]]
    )
    #expect(result.status == .trackerMismatch)
    #expect(result.confirmation == .rejected)
  }

  @Test("Swapped tiers [[A], [B]] must not match [[B], [A]]")
  func swappedTiersDoNotMatch() async throws {
    let torrent = Self.makeV1Torrent(announceList: [[Self.trackerA], [Self.trackerB]])
    let result = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerB], [Self.trackerA]]
    )
    #expect(result.status == .trackerMismatch)
    #expect(result.confirmation == .rejected)
  }

  @Test("Multi-tier regrouping and swapping must not match")
  func multiTierRegroupingAndSwappingFail() async throws {
    let torrent = Self.makeV1Torrent(
      announceList: [[Self.trackerA, Self.trackerB], [Self.trackerC]]
    )
    let regrouped = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsABC,
      sourceTiers: [[Self.trackerA], [Self.trackerB, Self.trackerC]]
    )
    #expect(regrouped.status == .trackerMismatch)

    let swapped = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsABC,
      sourceTiers: [[Self.trackerC], [Self.trackerA, Self.trackerB]]
    )
    #expect(swapped.status == .trackerMismatch)
  }

  // MARK: - Equivalent Representations

  @Test("Equivalent tier orderings, duplicates, whitespace, and empty tiers match")
  func equivalentTierRepresentationsMatch() async throws {
    let reordered = Self.makeV1Torrent(announceList: [[Self.trackerB, Self.trackerA]])
    let reorderedResult = try await Self.resolveCandidate(
      torrent: reordered,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerA, Self.trackerB]]
    )
    #expect(reorderedResult.status == .validated)
    #expect(reorderedResult.confirmation == .independentlyConfirmed)

    let noisy = Self.makeV1Torrent(
      announceList: [[], ["  \(Self.trackerA)  ", Self.trackerB, Self.trackerA], []]
    )
    let noisyResult = try await Self.resolveCandidate(
      torrent: noisy,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerA, Self.trackerB]]
    )
    #expect(noisyResult.status == .validated)
    #expect(noisyResult.confirmation == .independentlyConfirmed)

    let withEmptyGaps = Self.makeV1Torrent(
      announceList: [[], [Self.trackerA], [], [Self.trackerB], []]
    )
    let gapsResult = try await Self.resolveCandidate(
      torrent: withEmptyGaps,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerA], [Self.trackerB]]
    )
    #expect(gapsResult.status == .validated)
    #expect(gapsResult.confirmation == .independentlyConfirmed)
  }

  @Test("Legacy announce key matches equivalent announce-list representations")
  func legacyAnnounceMatchesEquivalentAnnounceList() async throws {
    let singleAnnounce = Self.makeV1Torrent(announce: Self.trackerA)
    let listOnly = Self.makeV1Torrent(announceList: [[Self.trackerA]])
    let both = Self.makeV1Torrent(announce: Self.trackerA, announceList: [[Self.trackerA]])

    let fpSingle = TaskMetadataValidator.computeAnnounceSetFingerprint(
      fromRawTorrent: singleAnnounce.data
    )
    let fpList = TaskMetadataValidator.computeAnnounceSetFingerprint(
      fromRawTorrent: listOnly.data
    )
    let fpBoth = TaskMetadataValidator.computeAnnounceSetFingerprint(
      fromRawTorrent: both.data
    )
    let fpURLs = TaskMetadataValidator.computeAnnounceSetFingerprint(urls: [Self.trackerA])
    let fpTiers = TaskMetadataValidator.computeAnnounceSetFingerprint(tiers: [[Self.trackerA]])

    #expect(fpSingle != nil)
    #expect(fpSingle == fpList)
    #expect(fpSingle == fpBoth)
    #expect(fpSingle == fpURLs)
    #expect(fpSingle == fpTiers)

    let withLegacyPrimary = Self.makeV1Torrent(
      announce: Self.trackerA,
      announceList: [[Self.trackerA, Self.trackerB]]
    )
    let legacyResult = try await Self.resolveCandidate(
      torrent: withLegacyPrimary,
      sourceHosts: Self.hostsAB,
      sourceTiers: [[Self.trackerA, Self.trackerB]]
    )
    #expect(legacyResult.status == .validated)
    #expect(legacyResult.confirmation == .independentlyConfirmed)
  }

  @Test("Unlisted legacy announce URL matches neither [[A, B]] nor [[C], [A, B]]")
  func unlistedLegacyAnnounceCausesMismatch() async throws {
    let torrent = Self.makeV1Torrent(
      announce: Self.trackerC,
      announceList: [[Self.trackerA, Self.trackerB]]
    )
    let againstAB = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsABC,
      sourceTiers: [[Self.trackerA, Self.trackerB]]
    )
    #expect(againstAB.status == .trackerMismatch)
    #expect(againstAB.confirmation == .rejected)

    let againstSyntheticTier0 = try await Self.resolveCandidate(
      torrent: torrent,
      sourceHosts: Self.hostsABC,
      sourceTiers: [[Self.trackerC], [Self.trackerA, Self.trackerB]]
    )
    #expect(againstSyntheticTier0.status == .trackerMismatch)
    #expect(againstSyntheticTier0.confirmation == .rejected)
  }

  @Test("Duplicate root announce or announce-list keys are rejected")
  func duplicateAnnounceKeysRejected() {
    let infoData = Self.bencodeDict([
      ("length", Self.bencodeInt(1024)),
      ("name", Self.bencodeString("dup.mkv")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x42, count: 20))),
      ("private", Self.bencodeInt(1)),
    ])

    var dupAnnounce = Data("d".utf8)
    dupAnnounce.append(Self.bencodeString("announce"))
    dupAnnounce.append(Self.bencodeString(Self.trackerA))
    dupAnnounce.append(Self.bencodeString("announce"))
    dupAnnounce.append(Self.bencodeString(Self.trackerB))
    dupAnnounce.append(Self.bencodeString("info"))
    dupAnnounce.append(infoData)
    dupAnnounce.append(UInt8(ascii: "e"))

    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: dupAnnounce,
        suggestedFilename: "dup-announce.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    var dupList = Data("d".utf8)
    dupList.append(Self.bencodeString("announce-list"))
    dupList.append(Self.bencodeList([Self.bencodeList([Self.bencodeString(Self.trackerA)])]))
    dupList.append(Self.bencodeString("announce-list"))
    dupList.append(Self.bencodeList([Self.bencodeList([Self.bencodeString(Self.trackerB)])]))
    dupList.append(Self.bencodeString("info"))
    dupList.append(infoData)
    dupList.append(UInt8(ascii: "e"))

    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: dupList,
        suggestedFilename: "dup-list.torrent",
        provenance: .approvedMetadataFolder
      )
    }
  }

  @Test("Tier fingerprint avoids delimiter collision and empty tiers return nil")
  func fingerprintDelimiterSafetyAndEmptyInput() {
    #expect(TaskMetadataValidator.computeAnnounceSetFingerprint(tiers: []) == nil)
    #expect(TaskMetadataValidator.computeAnnounceSetFingerprint(tiers: [[], ["   "]]) == nil)

    let fpSplit = TaskMetadataValidator.computeAnnounceSetFingerprint(
      tiers: [["https://a.example/x"], ["https://b.example/y"]]
    )
    let fpJoined = TaskMetadataValidator.computeAnnounceSetFingerprint(
      tiers: [["https://a.example/x;1:1:https://b.example/y"]]
    )
    #expect(fpSplit != nil)
    #expect(fpJoined != nil)
    #expect(fpSplit != fpJoined)
  }
}
