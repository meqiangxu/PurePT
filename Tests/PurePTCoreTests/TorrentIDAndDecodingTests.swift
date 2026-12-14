import Foundation
import PurePTCore
import Testing

@Suite("TorrentID & Decoding")
struct TorrentIDAndDecodingTests {
  @Test("TorrentID normalizes casing/whitespace and validates canonical infohashes")
  func testNormalizationAndValidation() {
    let sha1 = TorrentID("  ABCDEF0123456789ABCDEF0123456789ABCDEF01  ")
    #expect(sha1.rawValue == "abcdef0123456789abcdef0123456789abcdef01")
    #expect(sha1.isCanonicalInfoHash)
    #expect(!sha1.isFallbackTransmissionID)
    #expect(sha1.fallbackTransmissionID == nil)

    let sha256 = TorrentID(String(repeating: "A1", count: 32))
    #expect(sha256.isCanonicalInfoHash)

    let invalidShort = TorrentID("deadbeef")
    #expect(!invalidShort.isCanonicalInfoHash)

    #expect(TorrentID(validating: "   ") == nil)
    #expect(TorrentID(validating: "  0123  ")?.rawValue == "0123")
  }

  @Test("TorrentID fallback handles numeric transmission IDs and Codable round-trips")
  func testFallbackAndCodable() throws {
    let fallback = TorrentID.fallback(transmissionID: 42)
    #expect(fallback.rawValue == "transmission-id:42")
    #expect(fallback.isFallbackTransmissionID)
    #expect(fallback.fallbackTransmissionID == 42)
    #expect(!fallback.isCanonicalInfoHash)

    let encoded = try JSONEncoder().encode(fallback)
    #expect(String(data: encoded, encoding: .utf8) == "\"transmission-id:42\"")
    let decoded = try JSONDecoder().decode(TorrentID.self, from: encoded)
    #expect(decoded == fallback)

    #expect(throws: DecodingError.self) {
      _ = try JSONDecoder().decode(TorrentID.self, from: Data("\"   \"".utf8))
    }

    #expect(TorrentID("aaa") < TorrentID("bbb"))
  }

  @Test("Torrent decodes Transmission JSON with hashString or fallback numeric id")
  func testTorrentDecoding() throws {
    let transmissionJSON = Data(
      """
      {
        "id": 7,
        "hashString": "0123456789ABCDEF0123456789ABCDEF01234567",
        "name": "Debian ISO",
        "status": 6,
        "totalSize": 1024
      }
      """.utf8
    )
    let torrent = try JSONDecoder().decode(Torrent.self, from: transmissionJSON)
    #expect(torrent.id == TorrentID("0123456789abcdef0123456789abcdef01234567"))
    #expect(torrent.transmissionID == 7)
    #expect(torrent.hashString == "0123456789ABCDEF0123456789ABCDEF01234567")

    let roundTrippedData = try JSONEncoder().encode(torrent)
    let roundTripped = try JSONDecoder().decode(Torrent.self, from: roundTrippedData)
    #expect(roundTripped.id == torrent.id)
    #expect(roundTripped.transmissionID == 7)

    let missingHashJSON = Data(
      """
      {
        "id": 99,
        "hashString": "",
        "name": "Magnet Metadata Pending",
        "status": 4,
        "totalSize": 0
      }
      """.utf8
    )
    let fallbackTorrent = try JSONDecoder().decode(Torrent.self, from: missingHashJSON)
    #expect(fallbackTorrent.id == .fallback(transmissionID: 99))
    #expect(fallbackTorrent.transmissionID == 99)

    let missingBothJSON = Data(
      """
      {
        "name": "Invalid",
        "status": 0
      }
      """.utf8
    )
    #expect(throws: DecodingError.self) {
      _ = try JSONDecoder().decode(Torrent.self, from: missingBothJSON)
    }
  }
}
