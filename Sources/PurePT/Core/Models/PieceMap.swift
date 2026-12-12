import Foundation

struct TorrentPieceMap: Equatable, Hashable, Sendable {
  let torrentID: Int
  let pieceCount: Int
  let pieceSize: Int64
  let bitfieldData: Data
  let completedCount: Int

  init?(torrentID: Int, piecesBase64: String, pieceCount: Int, pieceSize: Int64 = 0) {
    guard pieceCount > 0 else { return nil }
    let cleanedBase64 = piecesBase64.components(separatedBy: .whitespacesAndNewlines).joined()
    guard !cleanedBase64.isEmpty,
      let decoded = Data(base64Encoded: cleanedBase64),
      !decoded.isEmpty
    else {
      return nil
    }

    self.torrentID = torrentID
    self.pieceCount = pieceCount
    self.pieceSize = max(0, pieceSize)
    self.bitfieldData = decoded

    let expectedBytes = (pieceCount + 7) / 8
    let usableBytes = min(decoded.count, expectedBytes)
    let trailingBits = pieceCount % 8
    var completed = 0

    for byteIndex in 0..<usableBytes {
      let byte = decoded[decoded.startIndex + byteIndex]
      if byteIndex == expectedBytes - 1, trailingBits != 0 {
        let validMask = UInt8(0xFF) << (8 - trailingBits)
        completed += (byte & validMask).nonzeroBitCount
      } else {
        completed += byte.nonzeroBitCount
      }
    }

    self.completedCount = min(completed, pieceCount)
  }

  var isComplete: Bool {
    completedCount >= pieceCount
  }

  var completionFraction: Double {
    guard pieceCount > 0 else { return 0 }
    return min(max(Double(completedCount) / Double(pieceCount), 0), 1)
  }

  func hasPiece(at index: Int) -> Bool {
    guard index >= 0, index < pieceCount else { return false }
    let byteIndex = index / 8
    guard byteIndex < bitfieldData.count else { return false }
    let mask = UInt8(1) << (7 - (index % 8))
    return (bitfieldData[bitfieldData.startIndex + byteIndex] & mask) != 0
  }

  func completionBuckets(bucketCount: Int) -> [Double] {
    guard pieceCount > 0, bucketCount > 0 else { return [] }
    if pieceCount <= bucketCount {
      return (0..<pieceCount).map { hasPiece(at: $0) ? 1.0 : 0.0 }
    }

    var buckets: [Double] = []
    buckets.reserveCapacity(bucketCount)

    for bucketIndex in 0..<bucketCount {
      let start = (bucketIndex * pieceCount) / bucketCount
      let rawEnd = ((bucketIndex + 1) * pieceCount) / bucketCount
      let end = min(pieceCount, max(start + 1, rawEnd))
      var present = 0
      for pieceIndex in start..<end where hasPiece(at: pieceIndex) {
        present += 1
      }
      let span = max(1, end - start)
      buckets.append(Double(present) / Double(span))
    }

    return buckets
  }
}
