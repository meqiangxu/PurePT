import Foundation

private final class FormatterCache: @unchecked Sendable {
  private let lock = NSLock()
  private var byteCountFormatter: ByteCountFormatter?
  private var byteCountLocaleIdentifier: String?
  private var absoluteDateFormatters: [String: DateFormatter] = [:]
  private var abbreviatedRelativeFormatters: [String: RelativeDateTimeFormatter] = [:]
  private var fullRelativeFormatters: [String: RelativeDateTimeFormatter] = [:]
  private var countFormatters: [String: NumberFormatter] = [:]
  private let maxEntries = 16

  func formatCount(_ value: Int, locale: String) -> String {
    let resolvedLocale = L10n.locale(for: locale)
    let key = "\(locale)|\(resolvedLocale.identifier)"
    lock.lock()
    defer { lock.unlock() }
    let formatter: NumberFormatter
    if let cached = countFormatters[key] {
      formatter = cached
    } else {
      if countFormatters.count >= maxEntries {
        countFormatters.removeAll(keepingCapacity: true)
      }
      let created = NumberFormatter()
      created.numberStyle = .decimal
      created.locale = resolvedLocale
      countFormatters[key] = created
      formatter = created
    }
    return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
  }

  func formatBytes(_ count: Int64) -> String {
    let localeID = Locale.current.identifier
    lock.lock()
    defer { lock.unlock() }
    if byteCountFormatter == nil || byteCountLocaleIdentifier != localeID {
      let formatter = ByteCountFormatter()
      formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB, .usePB]
      formatter.countStyle = .binary
      formatter.isAdaptive = true
      byteCountFormatter = formatter
      byteCountLocaleIdentifier = localeID
    }
    return byteCountFormatter?.string(fromByteCount: count) ?? "\(count) B"
  }

  func formatAbsoluteDate(_ date: Date, locale: String) -> String {
    let resolvedLocale = L10n.locale(for: locale)
    let key = "\(locale)|\(resolvedLocale.identifier)|\(TimeZone.current.identifier)"
    lock.lock()
    defer { lock.unlock() }
    let formatter: DateFormatter
    if let cached = absoluteDateFormatters[key] {
      formatter = cached
    } else {
      if absoluteDateFormatters.count >= maxEntries {
        absoluteDateFormatters.removeAll(keepingCapacity: true)
      }
      let created = DateFormatter()
      created.dateStyle = .medium
      created.timeStyle = .short
      created.locale = resolvedLocale
      absoluteDateFormatters[key] = created
      formatter = created
    }
    return formatter.string(from: date)
  }

  func formatAbbreviatedRelativeDate(_ date: Date, relativeTo now: Date, locale: String) -> String {
    let resolvedLocale = L10n.locale(for: locale)
    lock.lock()
    defer { lock.unlock() }
    let formatter: RelativeDateTimeFormatter
    if let cached = abbreviatedRelativeFormatters[locale] {
      formatter = cached
    } else {
      if abbreviatedRelativeFormatters.count >= maxEntries {
        abbreviatedRelativeFormatters.removeAll(keepingCapacity: true)
      }
      let created = RelativeDateTimeFormatter()
      created.unitsStyle = .abbreviated
      created.locale = resolvedLocale
      abbreviatedRelativeFormatters[locale] = created
      formatter = created
    }
    return formatter.localizedString(for: date, relativeTo: now)
  }

  func formatFullRelativeDate(_ date: Date, relativeTo now: Date, locale: String) -> String {
    lock.lock()
    defer { lock.unlock() }
    let formatter: RelativeDateTimeFormatter
    if let cached = fullRelativeFormatters[locale] {
      formatter = cached
    } else {
      if fullRelativeFormatters.count >= maxEntries {
        fullRelativeFormatters.removeAll(keepingCapacity: true)
      }
      let created = RelativeDateTimeFormatter()
      created.unitsStyle = .full
      created.locale = L10n.locale(for: locale)
      fullRelativeFormatters[locale] = created
      formatter = created
    }
    return formatter.localizedString(for: date, relativeTo: now)
  }
}

/// Locale-aware formatting helpers for byte sizes, transfer speeds, ratios, and timestamps.
public enum Formatters {
  private static let cache = FormatterCache()

  /// Formats a byte count using binary units (e.g. `1.5 GiB`).
  public static func bytes(_ count: Int64) -> String {
    if count <= 0 { return "0 B" }
    return cache.formatBytes(count)
  }

  /// Formats a compact byte count using fixed decimal precision.
  public static func compactBytes(_ count: Int64) -> String {
    if count <= 0 { return "0 B" }
    return formatBinaryValue(
      Double(count), wholeBytes: count, suffix: "", includeTerabytePlus: true)
  }

  /// Formats a transfer rate in bytes/sec (e.g. `12.4 MB/s`).
  public static func speed(_ bytesPerSecond: Int64) -> String {
    if bytesPerSecond <= 0 { return "0 B/s" }
    return "\(bytes(bytesPerSecond))/s"
  }

  /// Formats a compact transfer rate suitable for menu bar and sparkline labels.
  public static func compactSpeed(_ bytesPerSecond: Int64) -> String {
    if bytesPerSecond <= 0 { return "0 B/s" }
    return formatBinaryValue(
      Double(bytesPerSecond),
      wholeBytes: bytesPerSecond,
      suffix: "/s",
      includeTerabytePlus: false
    )
  }

  /// Formats a compact speed label for the macOS menu bar item.
  public static func menuBarSpeed(_ bytesPerSecond: Int64) -> String {
    compactSpeed(bytesPerSecond)
  }

  private static func formatBinaryValue(
    _ value: Double,
    wholeBytes: Int64,
    suffix: String,
    includeTerabytePlus: Bool
  ) -> String {
    let kb = 1024.0
    let mb = kb * 1024.0
    let gb = mb * 1024.0
    let tb = gb * 1024.0
    let pb = tb * 1024.0

    if includeTerabytePlus {
      if value >= pb || (value >= tb && value / tb >= 1023.5) {
        return formatHighPrecisionBinaryUnit(value / pb, unit: "PB\(suffix)")
      }
      if value >= tb || (value >= gb && value / gb >= 1023.5) {
        return formatHighPrecisionBinaryUnit(value / tb, unit: "TB\(suffix)")
      }
    }
    if value >= gb || (value >= mb && value / mb >= 1023.5) {
      if includeTerabytePlus {
        return formatStandardBinaryUnit(value / gb, unit: "GB\(suffix)")
      }
      return formatHighPrecisionBinaryUnit(value / gb, unit: "GB\(suffix)")
    }
    if value >= mb || (value >= kb && value / kb >= 1023.5) {
      return formatStandardBinaryUnit(value / mb, unit: "MB\(suffix)")
    }
    if value >= kb {
      return formatStandardBinaryUnit(value / kb, unit: "KB\(suffix)")
    }
    return "\(wholeBytes) B\(suffix)"
  }

  private static func formatHighPrecisionBinaryUnit(_ scaled: Double, unit: String) -> String {
    if scaled >= 99.95 {
      return String(format: "%.0f %@", scaled, unit)
    }
    if scaled >= 9.995 {
      return String(format: "%.1f %@", scaled, unit)
    }
    return String(format: "%.2f %@", scaled, unit)
  }

  private static func formatStandardBinaryUnit(_ scaled: Double, unit: String) -> String {
    if scaled >= 99.95 {
      return String(format: "%.0f %@", scaled, unit)
    }
    return String(format: "%.1f %@", scaled, unit)
  }

  /// Left-pads `menuBarSpeed` to `width` characters for monospaced alignment.
  public static func fixedWidthSpeed(_ bytesPerSecond: Int64, width: Int = 9) -> String {
    let formatted = menuBarSpeed(bytesPerSecond)
    let targetWidth = max(0, width)
    guard formatted.count < targetWidth else { return formatted }
    return String(repeating: " ", count: targetWidth - formatted.count) + formatted
  }

  /// Formats a KB/s speed cap as `KB/s` or `MB/s`.
  public static func speedLimitKBps(_ kbPerSecond: Int) -> String {
    let clamped = max(0, kbPerSecond)
    if clamped >= 1_024 {
      if clamped.isMultiple(of: 1_024) {
        return "\(clamped / 1_024) MB/s"
      }
      let scaled = Double(clamped) / 1_024.0
      return scaled >= 99.95
        ? String(format: "%.0f MB/s", scaled)
        : String(format: "%.1f MB/s", scaled)
    }
    return "\(clamped) KB/s"
  }

  /// Formats minutes since midnight as `HH:mm`.
  public static func minutesOfDay(_ minutes: Int) -> String {
    let normalized = ((minutes % 1_440) + 1_440) % 1_440
    let hours = normalized / 60
    let mins = normalized % 60
    return String(format: "%02d:%02d", hours, mins)
  }

  /// Formats a share ratio with special markers for infinite or negative values.
  public static func ratio(_ value: Double) -> String {
    if value == -2 || value.isInfinite {
      return "∞"
    }
    if value < 0 || value.isNaN {
      return "—"
    }
    return String(format: "%.2f", value)
  }

  /// Formats a `0...1` completion fraction as a percentage string.
  public static func percent(_ progress: Double) -> String {
    if progress.isNaN || progress == -.infinity {
      return "0.0%"
    }
    if progress == .infinity {
      return "100%"
    }
    let clamped = min(max(progress, 0), 1) * 100
    if clamped >= 99.95 {
      return "100%"
    }
    return String(format: "%.1f%%", clamped)
  }

  /// Formats an estimated time remaining in seconds.
  public static func eta(_ seconds: Int64) -> String {
    if seconds < 0 { return "—" }
    if seconds == 0 { return L10n.string("Done") }

    let days = seconds / 86_400
    let hours = (seconds % 86_400) / 3_600
    let minutes = (seconds % 3_600) / 60
    let secs = seconds % 60

    if days > 0 {
      return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }
    if hours > 0 {
      return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
    }
    if minutes > 0 {
      return secs > 0 ? "\(minutes)m \(secs)s" : "\(minutes)m"
    }
    return "\(secs)s"
  }

  /// Formats a seeding or elapsed duration in seconds.
  public static func duration(_ seconds: Int64) -> String {
    if seconds <= 0 { return "0m" }
    if seconds < 60 { return "\(seconds)s" }

    let days = seconds / 86_400
    let hours = (seconds % 86_400) / 3_600
    let minutes = (seconds % 3_600) / 60

    if days > 0 {
      return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }
    if hours > 0 {
      return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
    }
    return "\(minutes)m"
  }

  /// Formats daemon uptime in seconds using years, days, hours, or minutes.
  public static func uptime(_ seconds: Int64) -> String {
    if seconds <= 0 { return "0m" }
    if seconds < 60 { return "\(seconds)s" }

    let yearSeconds: Int64 = 365 * 86_400
    if seconds >= yearSeconds {
      let years = seconds / yearSeconds
      let remainingDays = (seconds % yearSeconds) / 86_400
      return remainingDays > 0 ? "\(years)y \(remainingDays)d" : "\(years)y"
    }
    if seconds >= 86_400 {
      let days = seconds / 86_400
      let hours = (seconds % 86_400) / 3_600
      return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }
    if seconds >= 3_600 {
      let hours = seconds / 3_600
      let minutes = (seconds % 3_600) / 60
      return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
    }
    let minutes = seconds / 60
    return "\(minutes)m"
  }

  /// Formats a signed byte delta with an explicit sign prefix.
  public static func signedBytesDelta(_ delta: Int64) -> String {
    if delta == 0 { return "0 B" }
    let magnitude = Int64(min(delta.magnitude, UInt64(Int64.max)))
    return delta > 0 ? "+\(bytes(magnitude))" : "-\(bytes(magnitude))"
  }

  /// Formats a duration in total hours and minutes when under 1,000 hours.
  public static func hoursDuration(_ seconds: Int64) -> String {
    if seconds <= 0 { return "0m" }
    if seconds < 60 { return "\(seconds)s" }

    let totalHours = seconds / 3_600
    let minutes = (seconds % 3_600) / 60

    if totalHours >= 1_000 {
      return duration(seconds)
    }
    if totalHours > 0 {
      return minutes > 0 ? "\(totalHours)h \(minutes)m" : "\(totalHours)h"
    }
    return "\(minutes)m"
  }

  /// Formats a Hit & Run target duration in hours (e.g. `72h` or `12.5h`).
  public static func targetHours(_ hours: Double) -> String {
    guard hours.isFinite, hours > 0 else { return "0h" }
    let clamped = min(hours, HitAndRunRule.maxSeedHours)
    if clamped.rounded() == clamped {
      return String(format: "%.0fh", clamped)
    }
    return String(format: "%.1fh", clamped)
  }

  /// Formats a Unix timestamp as a localized medium date and short time string.
  public static func absoluteDate(_ timestamp: TimeInterval, locale: String? = nil) -> String {
    guard timestamp.isFinite, timestamp > 0 else { return "—" }
    let date = Date(timeIntervalSince1970: timestamp)
    return cache.formatAbsoluteDate(date, locale: locale ?? L10n.currentLocale)
  }

  /// Formats a Unix timestamp relative to `now` using abbreviated localized units.
  public static func relativeDate(
    _ timestamp: TimeInterval,
    now: Date = Date(),
    locale: String? = nil
  ) -> String {
    guard timestamp.isFinite, timestamp > 0, now.timeIntervalSince1970.isFinite else {
      return "—"
    }
    let date = Date(timeIntervalSince1970: timestamp)
    return cache.formatAbbreviatedRelativeDate(
      date,
      relativeTo: now,
      locale: locale ?? L10n.currentLocale
    )
  }

  /// Allocation-free relative timestamp formatter suited for high-density table cells.
  public static func compactRelativeDate(
    _ timestamp: TimeInterval,
    now: Date = Date(),
    locale: String? = nil
  ) -> String {
    let nowTimestamp = now.timeIntervalSince1970
    guard timestamp.isFinite, timestamp > 0, nowTimestamp.isFinite else { return "—" }
    let rawElapsed = nowTimestamp - timestamp
    guard rawElapsed.isFinite else { return "—" }
    if rawElapsed < 60 { return L10n.string("Just now", locale: locale) }

    // Double(Int64.max) equals 2^63 which exceeds Int64.max; clamp below nextDown.
    let maxConvertibleSeconds = Double(Int64.max).nextDown
    let elapsed = rawElapsed >= maxConvertibleSeconds ? Int64.max : Int64(rawElapsed)

    let minutes = elapsed / 60
    if minutes < 60 { return L10n.format("%lldm ago", locale: locale, minutes) }

    let hours = elapsed / 3_600
    if hours < 24 { return L10n.format("%lldh ago", locale: locale, hours) }

    let days = elapsed / 86_400
    if days < 7 { return L10n.format("%lldd ago", locale: locale, days) }

    let weeks = days / 7
    if days < 30 { return L10n.format("%lldw ago", locale: locale, weeks) }

    let months = max(1, days / 30)
    if days < 365 { return L10n.format("%lldmo ago", locale: locale, months) }

    let years = max(1, days / 365)
    return L10n.format("%lldy ago", locale: locale, years)
  }

  /// Formats an integer count using locale-aware decimal grouping.
  public static func count(_ value: Int, locale: String? = nil) -> String {
    cache.formatCount(value, locale: locale ?? L10n.currentLocale)
  }

  /// Formats the last update-check timestamp as a localized human-readable label.
  public static func lastCheckedDescription(
    _ date: Date?,
    now: Date = Date(),
    locale: String? = nil
  ) -> String {
    guard let date else {
      return L10n.string("Last checked: Never", locale: locale)
    }
    if abs(now.timeIntervalSince(date)) < 60 {
      return L10n.format(
        "Last checked: %@",
        locale: locale,
        L10n.string("Just now", locale: locale)
      )
    }
    let relative = cache.formatFullRelativeDate(
      date,
      relativeTo: now,
      locale: locale ?? L10n.currentLocale
    )
    return L10n.format("Last checked: %@", locale: locale, relative)
  }
}
