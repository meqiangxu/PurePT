import Foundation

/// Canonical torrent identifier backed by a normalized lowercase infohash string.
public struct TorrentID: Hashable, Codable, Comparable, CustomStringConvertible, Sendable {
  private static let fallbackPrefix = "transmission-id:"

  /// Normalized identifier string (trimmed and lowercased).
  public let rawValue: String

  /// Creates a canonical torrent identifier from a raw infohash or fallback string.
  public init(_ rawValue: String) {
    self.rawValue = Self.normalize(rawValue)
  }

  /// Creates a torrent identifier when the normalized input is non-empty.
  public init?(validating rawValue: String) {
    let normalized = Self.normalize(rawValue)
    guard !normalized.isEmpty else { return nil }
    self.rawValue = normalized
  }

  /// Normalizes a raw hash string by trimming whitespace and lowercasing.
  public static func normalize(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  /// Creates a synthetic fallback identifier when a Transmission backend omits `hashString`.
  public static func fallback(transmissionID: Int) -> TorrentID {
    TorrentID("\(fallbackPrefix)\(transmissionID)")
  }

  /// True when this identifier is a fallback wrapper for a Transmission numeric ID.
  public var isFallbackTransmissionID: Bool {
    fallbackTransmissionID != nil
  }

  /// Underlying Transmission numeric ID if this identifier is a synthetic fallback.
  public var fallbackTransmissionID: Int? {
    guard rawValue.hasPrefix(Self.fallbackPrefix) else { return nil }
    let suffix = rawValue.dropFirst(Self.fallbackPrefix.count)
    return Int(suffix)
  }

  /// True when `rawValue` is a valid 40-character SHA-1 or 64-character SHA-256 hex infohash.
  public var isCanonicalInfoHash: Bool {
    guard rawValue.count == 40 || rawValue.count == 64 else { return false }
    return rawValue.unicodeScalars.allSatisfy { scalar in
      (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f")
    }
  }

  /// Stable cross-session key used by trackers and persistence.
  public var stableIdentityKey: String {
    if let txID = fallbackTransmissionID {
      return "id:\(txID)"
    }
    return "hash:\(rawValue)"
  }

  /// Human-readable representation of the normalized identifier.
  public var description: String {
    rawValue
  }

  /// Orders torrent identifiers lexicographically by their normalized string value.
  public static func < (lhs: TorrentID, rhs: TorrentID) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  /// Decodes a canonical torrent identifier from a single string value.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(String.self)
    let normalized = Self.normalize(raw)
    guard !normalized.isEmpty else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "TorrentID cannot be empty."
      )
    }
    self.rawValue = normalized
  }

  /// Encodes the normalized torrent identifier as a single string value.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }
}
