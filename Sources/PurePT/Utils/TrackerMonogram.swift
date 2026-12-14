import Foundation
import PurePTCore
import SwiftUI

struct TrackerRGB: Equatable, Hashable, Sendable {
  let red: Double
  let green: Double
  let blue: Double

  var swiftUIColor: Color {
    Color(red: red, green: green, blue: blue)
  }

  var relativeLuminance: Double {
    0.2126 * Self.linearize(red)
      + 0.7152 * Self.linearize(green)
      + 0.0722 * Self.linearize(blue)
  }

  func contrastRatio(with other: TrackerRGB) -> Double {
    let lighter = max(relativeLuminance, other.relativeLuminance)
    let darker = min(relativeLuminance, other.relativeLuminance)
    return (lighter + 0.05) / (darker + 0.05)
  }

  private static func linearize(_ channel: Double) -> Double {
    let clamped = min(max(channel, 0), 1)
    if clamped <= 0.04045 {
      return clamped / 12.92
    }
    return pow((clamped + 0.055) / 1.055, 2.4)
  }
}

struct TrackerPaletteEntry: Equatable, Hashable, Sendable {
  let name: String
  let lightForeground: TrackerRGB
  let darkForeground: TrackerRGB
  let lightBadgeFill: TrackerRGB
  let darkBadgeFill: TrackerRGB
}

struct TrackerMonogramIdentity: Equatable, Hashable, Sendable {
  let displayHost: String
  let rootDomain: String
  let monogram: String
  let paletteIndex: Int
  let palette: TrackerPaletteEntry
}

private final class TrackerMonogramIdentityCache: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: TrackerMonogramIdentity] = [:]
  private let maxEntries = 512

  func value(forKey key: String) -> TrackerMonogramIdentity? {
    lock.lock()
    defer { lock.unlock() }
    return storage[key]
  }

  func setValue(_ value: TrackerMonogramIdentity, forKey key: String) {
    lock.lock()
    defer { lock.unlock() }
    if storage.count >= maxEntries, storage[key] == nil {
      storage.removeAll(keepingCapacity: true)
    }
    storage[key] = value
  }
}

enum TrackerMonogramUtility {
  private static let identityCache = TrackerMonogramIdentityCache()
  private static let twoPartPublicSuffixes: Set<String> = [
    "ac.jp", "ac.uk", "co.in", "co.jp", "co.kr", "co.nz", "co.uk", "co.za",
    "com.au", "com.br", "com.cn", "com.hk", "com.mx", "com.ru", "com.sg",
    "com.tr", "com.tw", "edu.cn", "gov.cn", "gov.uk", "ne.jp", "net.au",
    "net.cn", "net.ru", "net.uk", "or.jp", "org.au", "org.cn", "org.ru",
    "org.tw", "org.uk",
  ]

  static let palette: [TrackerPaletteEntry] = [
    TrackerPaletteEntry(
      name: "Cobalt",
      lightForeground: TrackerRGB(red: 0.09, green: 0.30, blue: 0.72),
      darkForeground: TrackerRGB(red: 0.55, green: 0.76, blue: 1.00),
      lightBadgeFill: TrackerRGB(red: 0.90, green: 0.94, blue: 0.99),
      darkBadgeFill: TrackerRGB(red: 0.13, green: 0.21, blue: 0.34)
    ),
    TrackerPaletteEntry(
      name: "Indigo",
      lightForeground: TrackerRGB(red: 0.24, green: 0.20, blue: 0.68),
      darkForeground: TrackerRGB(red: 0.70, green: 0.69, blue: 1.00),
      lightBadgeFill: TrackerRGB(red: 0.92, green: 0.91, blue: 0.99),
      darkBadgeFill: TrackerRGB(red: 0.17, green: 0.16, blue: 0.32)
    ),
    TrackerPaletteEntry(
      name: "Violet",
      lightForeground: TrackerRGB(red: 0.42, green: 0.16, blue: 0.64),
      darkForeground: TrackerRGB(red: 0.80, green: 0.66, blue: 1.00),
      lightBadgeFill: TrackerRGB(red: 0.95, green: 0.91, blue: 0.99),
      darkBadgeFill: TrackerRGB(red: 0.22, green: 0.14, blue: 0.31)
    ),
    TrackerPaletteEntry(
      name: "Plum",
      lightForeground: TrackerRGB(red: 0.55, green: 0.14, blue: 0.48),
      darkForeground: TrackerRGB(red: 0.95, green: 0.64, blue: 0.88),
      lightBadgeFill: TrackerRGB(red: 0.98, green: 0.91, blue: 0.96),
      darkBadgeFill: TrackerRGB(red: 0.27, green: 0.13, blue: 0.24)
    ),
    TrackerPaletteEntry(
      name: "Teal",
      lightForeground: TrackerRGB(red: 0.04, green: 0.40, blue: 0.44),
      darkForeground: TrackerRGB(red: 0.40, green: 0.84, blue: 0.86),
      lightBadgeFill: TrackerRGB(red: 0.89, green: 0.96, blue: 0.97),
      darkBadgeFill: TrackerRGB(red: 0.11, green: 0.24, blue: 0.26)
    ),
    TrackerPaletteEntry(
      name: "Cyan",
      lightForeground: TrackerRGB(red: 0.04, green: 0.37, blue: 0.56),
      darkForeground: TrackerRGB(red: 0.44, green: 0.82, blue: 0.98),
      lightBadgeFill: TrackerRGB(red: 0.89, green: 0.95, blue: 0.99),
      darkBadgeFill: TrackerRGB(red: 0.11, green: 0.22, blue: 0.30)
    ),
    TrackerPaletteEntry(
      name: "Emerald",
      lightForeground: TrackerRGB(red: 0.05, green: 0.43, blue: 0.26),
      darkForeground: TrackerRGB(red: 0.42, green: 0.86, blue: 0.62),
      lightBadgeFill: TrackerRGB(red: 0.89, green: 0.97, blue: 0.93),
      darkBadgeFill: TrackerRGB(red: 0.11, green: 0.24, blue: 0.17)
    ),
    TrackerPaletteEntry(
      name: "Forest",
      lightForeground: TrackerRGB(red: 0.16, green: 0.41, blue: 0.12),
      darkForeground: TrackerRGB(red: 0.58, green: 0.85, blue: 0.46),
      lightBadgeFill: TrackerRGB(red: 0.92, green: 0.97, blue: 0.90),
      darkBadgeFill: TrackerRGB(red: 0.14, green: 0.23, blue: 0.12)
    ),
    TrackerPaletteEntry(
      name: "Ochre",
      lightForeground: TrackerRGB(red: 0.48, green: 0.32, blue: 0.03),
      darkForeground: TrackerRGB(red: 0.94, green: 0.74, blue: 0.34),
      lightBadgeFill: TrackerRGB(red: 0.98, green: 0.95, blue: 0.88),
      darkBadgeFill: TrackerRGB(red: 0.26, green: 0.19, blue: 0.09)
    ),
    TrackerPaletteEntry(
      name: "Amber",
      lightForeground: TrackerRGB(red: 0.56, green: 0.26, blue: 0.05),
      darkForeground: TrackerRGB(red: 0.98, green: 0.69, blue: 0.42),
      lightBadgeFill: TrackerRGB(red: 0.99, green: 0.93, blue: 0.88),
      darkBadgeFill: TrackerRGB(red: 0.28, green: 0.17, blue: 0.10)
    ),
    TrackerPaletteEntry(
      name: "Slate",
      lightForeground: TrackerRGB(red: 0.22, green: 0.31, blue: 0.42),
      darkForeground: TrackerRGB(red: 0.67, green: 0.77, blue: 0.88),
      lightBadgeFill: TrackerRGB(red: 0.92, green: 0.94, blue: 0.97),
      darkBadgeFill: TrackerRGB(red: 0.16, green: 0.20, blue: 0.26)
    ),
    TrackerPaletteEntry(
      name: "Berry",
      lightForeground: TrackerRGB(red: 0.58, green: 0.13, blue: 0.31),
      darkForeground: TrackerRGB(red: 0.98, green: 0.62, blue: 0.76),
      lightBadgeFill: TrackerRGB(red: 0.99, green: 0.91, blue: 0.94),
      darkBadgeFill: TrackerRGB(red: 0.28, green: 0.13, blue: 0.19)
    ),
  ]

  static func rootDomain(from rawHostOrURL: String) -> String {
    let normalized = TrackerHitAndRunOverride.normalizeHost(rawHostOrURL)
    guard !normalized.isEmpty else { return "" }
    if TrackerHitAndRunOverride.isIPLiteral(normalized) {
      return normalized
    }

    let labels = normalized.split(separator: ".").map(String.init)
    guard labels.count > 2 else { return normalized }

    let lastTwo = labels.suffix(2).joined(separator: ".")
    if twoPartPublicSuffixes.contains(lastTwo), labels.count >= 3 {
      return labels.suffix(3).joined(separator: ".")
    }
    return lastTwo
  }

  static func monogram(forRootDomain rootDomain: String) -> String {
    let trimmed = rootDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return "?" }
    if TrackerHitAndRunOverride.isIPLiteral(trimmed) {
      return "IP"
    }

    let primaryLabel = trimmed.split(separator: ".").first.map(String.init) ?? trimmed
    let tokens =
      primaryLabel
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
      .map(String.init)
      .filter { !$0.isEmpty }

    if tokens.count >= 2,
      let firstChar = tokens[0].first,
      let secondChar = tokens[1].first
    {
      return "\(firstChar)\(secondChar)".uppercased()
    }

    if let onlyToken = tokens.first, !onlyToken.isEmpty {
      return String(onlyToken.prefix(2)).uppercased()
    }

    return "?"
  }

  static func paletteIndex(forRootDomain rootDomain: String, paletteCount: Int = palette.count)
    -> Int
  {
    guard paletteCount > 0 else { return 0 }
    let key = rootDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for byte in key.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01B3
    }
    return Int(hash % UInt64(paletteCount))
  }

  static func identity(for rawHostOrURL: String) -> TrackerMonogramIdentity {
    if let cached = identityCache.value(forKey: rawHostOrURL) {
      return cached
    }

    let normalized = TrackerHitAndRunOverride.normalizeHost(rawHostOrURL)
    let displayHost: String
    if !normalized.isEmpty {
      displayHost = normalized
    } else {
      displayHost = sanitizeFallbackHost(rawHostOrURL)
    }

    let root = rootDomain(from: normalized.isEmpty ? displayHost : normalized)
    let keyDomain = root.isEmpty ? displayHost : root
    let monogramText = monogram(forRootDomain: keyDomain)
    let idx = paletteIndex(forRootDomain: keyDomain, paletteCount: palette.count)
    let entry = palette[idx]

    let identity = TrackerMonogramIdentity(
      displayHost: displayHost,
      rootDomain: keyDomain,
      monogram: monogramText,
      paletteIndex: idx,
      palette: entry
    )
    identityCache.setValue(identity, forKey: rawHostOrURL)
    return identity
  }

  private static func sanitizeFallbackHost(_ raw: String) -> String {
    var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let schemeRange = candidate.range(of: "://") {
      candidate = String(candidate[schemeRange.upperBound...])
    }
    if let boundary = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
      candidate = String(candidate[..<boundary])
    }
    if let atIndex = candidate.lastIndex(of: "@") {
      candidate = String(candidate[candidate.index(after: atIndex)...])
    }
    return candidate.isEmpty ? "unknown" : candidate
  }
}
