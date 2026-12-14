import Foundation

/// Compact bitfield representation of a torrent's piece availability.
public struct TorrentPieceMap: Equatable, Hashable, Sendable {
  /// Maximum supported piece count (`4,194,304`).
  public static let maxPieceCount: Int = 4_194_304
  /// Maximum decoded bitfield byte size.
  public static let maxBitfieldBytes: Int = (maxPieceCount - 1) / 8 + 1
  /// Maximum accepted base64-encoded bitfield length in bytes.
  public static let maxEncodedBase64Bytes: Int = 1_048_576

  /// Canonical identifier of the torrent owning this piece map.
  public let torrentID: TorrentID
  /// Total number of pieces in the torrent.
  public let pieceCount: Int
  /// Byte size of each piece.
  public let pieceSize: Int64
  /// Raw big-endian bitfield data trimmed to `pieceCount` bits.
  public let bitfieldData: Data
  /// Number of completed pieces.
  public let completedCount: Int

  /// Decodes a Transmission base64 `pieces` bitfield, returning `nil` if malformed or oversized.
  public init?(torrentID: TorrentID, piecesBase64: String, pieceCount: Int, pieceSize: Int64 = 0) {
    guard pieceCount > 0, pieceCount <= Self.maxPieceCount else { return nil }
    guard piecesBase64.utf8.count <= Self.maxEncodedBase64Bytes else { return nil }

    let cleanedBase64 = piecesBase64.components(separatedBy: .whitespacesAndNewlines).joined()
    let expectedBytes = (pieceCount - 1) / 8 + 1
    guard !cleanedBase64.isEmpty,
      let decoded = Data(base64Encoded: cleanedBase64),
      decoded.count >= expectedBytes,
      decoded.count <= Self.maxBitfieldBytes
    else {
      return nil
    }

    let trimmedData = decoded.count == expectedBytes ? decoded : Data(decoded.prefix(expectedBytes))

    self.torrentID = torrentID
    self.pieceCount = pieceCount
    self.pieceSize = max(0, pieceSize)
    self.bitfieldData = trimmedData

    let trailingBits = pieceCount % 8
    var completed = 0

    for byteIndex in 0..<expectedBytes {
      let byte = trimmedData[trimmedData.startIndex + byteIndex]
      if byteIndex == expectedBytes - 1, trailingBits != 0 {
        let validMask = UInt8(0xFF) << (8 - trailingBits)
        completed += (byte & validMask).nonzeroBitCount
      } else {
        completed += byte.nonzeroBitCount
      }
    }

    self.completedCount = min(completed, pieceCount)
  }

  /// True when all pieces are present.
  public var isComplete: Bool {
    completedCount >= pieceCount
  }

  /// Fraction of completed pieces in `0...1`.
  public var completionFraction: Double {
    guard pieceCount > 0 else { return 0 }
    return min(max(Double(completedCount) / Double(pieceCount), 0), 1)
  }

  /// Returns true if the piece at `index` is completed.
  public func hasPiece(at index: Int) -> Bool {
    guard index >= 0, index < pieceCount else { return false }
    let byteIndex = index / 8
    guard byteIndex < bitfieldData.count else { return false }
    let mask = UInt8(1) << (7 - (index % 8))
    return (bitfieldData[bitfieldData.startIndex + byteIndex] & mask) != 0
  }

  /// Downsamples piece completion into `bucketCount` fractional buckets in `0...1`.
  public func completionBuckets(bucketCount: Int) -> [Double] {
    guard pieceCount > 0, bucketCount > 0 else { return [] }
    if pieceCount <= bucketCount {
      return (0..<pieceCount).map { hasPiece(at: $0) ? 1.0 : 0.0 }
    }

    var buckets: [Double] = []
    buckets.reserveCapacity(bucketCount)

    for bucketIndex in 0..<bucketCount {
      let start = Self.scaledBoundary(
        bucketIndex: bucketIndex,
        pieceCount: pieceCount,
        bucketCount: bucketCount
      )
      let rawEnd = Self.scaledBoundary(
        bucketIndex: bucketIndex + 1,
        pieceCount: pieceCount,
        bucketCount: bucketCount
      )
      let end = min(pieceCount, max(start + 1, rawEnd))
      let present = countPresentPieces(in: start..<end)
      let span = max(1, end - start)
      buckets.append(Double(present) / Double(span))
    }

    return buckets
  }

  private static func scaledBoundary(
    bucketIndex: Int,
    pieceCount: Int,
    bucketCount: Int
  ) -> Int {
    if bucketIndex <= 0 { return 0 }
    if bucketIndex >= bucketCount { return pieceCount }
    let product = UInt(bucketIndex).multipliedFullWidth(by: UInt(pieceCount))
    let (quotient, _) = UInt(bucketCount).dividingFullWidth(product)
    return Int(quotient)
  }

  private func countPresentPieces(in range: Range<Int>) -> Int {
    guard range.lowerBound < range.upperBound else { return 0 }
    let firstByte = range.lowerBound / 8
    let lastPiece = range.upperBound - 1
    let lastByte = lastPiece / 8
    let startBit = range.lowerBound % 8
    let endBit = lastPiece % 8
    let headMask = UInt8(0xFF) >> startBit
    let tailMask = UInt8(0xFF) << (7 - endBit)

    if firstByte == lastByte {
      let byte = bitfieldData[bitfieldData.startIndex + firstByte]
      return (byte & headMask & tailMask).nonzeroBitCount
    }

    var count = (bitfieldData[bitfieldData.startIndex + firstByte] & headMask).nonzeroBitCount
    if firstByte + 1 < lastByte {
      for byteIndex in (firstByte + 1)..<lastByte {
        count += bitfieldData[bitfieldData.startIndex + byteIndex].nonzeroBitCount
      }
    }
    count += (bitfieldData[bitfieldData.startIndex + lastByte] & tailMask).nonzeroBitCount
    return count
  }
}
