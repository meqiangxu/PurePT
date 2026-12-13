import Foundation

struct HitAndRunRule: Codable, Equatable, Hashable, Sendable {
  /// Upper bound for custom seeding duration (10 years in hours) to prevent integer overflow.
  static let maxSeedHours: Double = 24 * 365 * 10
  /// Upper bound for custom share ratio targets.
  static let maxTargetRatio: Double = 10_000

  enum ConditionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case either
    case both

    var id: String { rawValue }

    var shortLabel: String {
      switch self {
      case .either: return L10n.string("Either (OR)")
      case .both: return L10n.string("Both (AND)")
      }
    }

    var pickerLabel: String {
      switch self {
      case .either: return L10n.string("Either seeding time OR target ratio (Standard PT)")
      case .both: return L10n.string("Both seeding time AND target ratio")
      }
    }

    var conjunction: String {
      switch self {
      case .either: return L10n.string("or")
      case .both: return L10n.string("and")
      }
    }
  }

  var isEnabled: Bool
  var minimumSeedHours: Double? {
    didSet {
      let sanitized = Self.sanitizeHours(minimumSeedHours)
      if minimumSeedHours != sanitized {
        minimumSeedHours = sanitized
      }
    }
  }
  var targetRatio: Double? {
    didSet {
      let sanitized = Self.sanitizeRatio(targetRatio)
      if targetRatio != sanitized {
        targetRatio = sanitized
      }
    }
  }
  var conditionMode: ConditionMode

  enum CodingKeys: String, CodingKey {
    case isEnabled
    case minimumSeedHours
    case targetRatio
    case conditionMode
  }

  static let defaultPTRule = HitAndRunRule(
    isEnabled: true,
    minimumSeedHours: 72,
    targetRatio: 1.0,
    conditionMode: .either
  )

  init(
    isEnabled: Bool = true,
    minimumSeedHours: Double? = 72,
    targetRatio: Double? = 1.0,
    conditionMode: ConditionMode = .either
  ) {
    self.isEnabled = isEnabled
    self.minimumSeedHours = Self.sanitizeHours(minimumSeedHours)
    self.targetRatio = Self.sanitizeRatio(targetRatio)
    self.conditionMode = conditionMode
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    let rawHours = try c.decodeIfPresent(Double.self, forKey: .minimumSeedHours)
    minimumSeedHours = Self.sanitizeHours(rawHours)
    let rawRatio = try c.decodeIfPresent(Double.self, forKey: .targetRatio)
    targetRatio = Self.sanitizeRatio(rawRatio)
    conditionMode = try c.decodeIfPresent(ConditionMode.self, forKey: .conditionMode) ?? .either
  }

  static func sanitizeHours(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value > 0 else { return nil }
    return min(value, maxSeedHours)
  }

  static func sanitizeRatio(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value > 0 else { return nil }
    return min(value, maxTargetRatio)
  }

  var effectiveMinimumSeedSeconds: Int64? {
    guard let hours = Self.sanitizeHours(minimumSeedHours) else { return nil }
    return max(1, Int64((hours * 3_600).rounded()))
  }

  var effectiveTargetRatio: Double? {
    Self.sanitizeRatio(targetRatio)
  }

  var hasActiveTargets: Bool {
    isEnabled && (effectiveMinimumSeedSeconds != nil || effectiveTargetRatio != nil)
  }

  var hasBothTargets: Bool {
    effectiveMinimumSeedSeconds != nil && effectiveTargetRatio != nil
  }

  var summaryLabel: String {
    guard isEnabled else { return L10n.string("Exempt (Off)") }
    var parts: [String] = []
    if let hours = Self.sanitizeHours(minimumSeedHours) {
      parts.append(Formatters.targetHours(hours))
    }
    if let ratio = effectiveTargetRatio {
      parts.append(L10n.format("R %@", Formatters.ratio(ratio)))
    }
    guard !parts.isEmpty else { return L10n.string("Off") }
    return parts.joined(separator: " \(conditionMode.conjunction) ")
  }
}

struct TrackerHitAndRunOverride: Codable, Identifiable, Equatable, Hashable, Sendable {
  let id: UUID
  var trackerHost: String {
    didSet {
      let normalized = Self.normalizeHost(trackerHost)
      if trackerHost != normalized {
        trackerHost = normalized
      }
    }
  }
  var rule: HitAndRunRule

  enum CodingKeys: String, CodingKey {
    case id
    case trackerHost
    case rule
  }

  init(id: UUID = UUID(), trackerHost: String, rule: HitAndRunRule) {
    self.id = id
    self.trackerHost = Self.normalizeHost(trackerHost)
    self.rule = rule
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    let rawHost = try c.decodeIfPresent(String.self, forKey: .trackerHost) ?? ""
    trackerHost = Self.normalizeHost(rawHost)
    rule = try c.decodeIfPresent(HitAndRunRule.self, forKey: .rule) ?? .defaultPTRule
  }

  /// Normalizes a tracker domain, IP literal, or full announce URL into a clean host without
  /// scheme, credentials, port, path, or query parameters (preventing passkey leaks).
  static func normalizeHost(_ raw: String) -> String {
    var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !candidate.isEmpty else { return "" }

    if let schemeRange = candidate.range(of: "://") {
      candidate = String(candidate[schemeRange.upperBound...])
    }
    if let boundary = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
      candidate = String(candidate[..<boundary])
    }
    if let atIndex = candidate.lastIndex(of: "@") {
      candidate = String(candidate[candidate.index(after: atIndex)...])
    }
    if candidate.hasPrefix("*.") {
      candidate = String(candidate.dropFirst(2))
    }

    // Bracketed IPv6 literal, optionally followed by :port (e.g. [2001:db8::1]:8443)
    if candidate.hasPrefix("[") {
      guard let closing = candidate.firstIndex(of: "]") else { return "" }
      let ipv6 = String(candidate[candidate.index(after: candidate.startIndex)..<closing])
      let remainder = String(candidate[candidate.index(after: closing)...])
      if !remainder.isEmpty {
        guard remainder.hasPrefix(":"), isValidPort(String(remainder.dropFirst())) else {
          return ""
        }
      }
      return isValidIPv6Literal(ipv6) ? ipv6 : ""
    }

    // Raw unbracketed IPv6 literal (2+ colons)
    let colonCount = candidate.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
    if colonCount >= 2 {
      return isValidIPv6Literal(candidate) ? candidate : ""
    }

    // Hostname or IPv4, optionally followed by :port
    if let colonIndex = candidate.firstIndex(of: ":") {
      let portPart = String(candidate[candidate.index(after: colonIndex)...])
      guard isValidPort(portPart) else { return "" }
      candidate = String(candidate[..<colonIndex])
    }

    candidate = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    guard isValidDNSOrIPv4Host(candidate) else { return "" }
    return candidate
  }

  static func isIPLiteral(_ host: String) -> Bool {
    guard !host.isEmpty else { return false }
    if host.contains(":") { return true }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.isEmpty else { return false }
    return labels.allSatisfy { label in
      !label.isEmpty && label.allSatisfy(\.isASCIIWholeNumber)
    }
  }

  private static func isValidPort(_ text: String) -> Bool {
    guard !text.isEmpty, text.allSatisfy(\.isASCIIWholeNumber), let port = Int(text) else {
      return false
    }
    return (1...65_535).contains(port)
  }

  private static func isValidIPv6Literal(_ text: String) -> Bool {
    guard text.contains(":"), !text.isEmpty else { return false }
    return text.unicodeScalars.allSatisfy { scalar in
      switch scalar.value {
      case 0x30...0x39, 0x61...0x66, 0x3A, 0x2E:  // 0-9, a-f, ':', '.'
        return true
      default:
        return false
      }
    }
  }

  private static func isValidDNSOrIPv4Host(_ host: String) -> Bool {
    guard !host.isEmpty else { return false }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.isEmpty else { return false }
    for label in labels {
      guard !label.isEmpty, label.first != "-", label.last != "-" else {
        return false
      }
      let validChars = label.unicodeScalars.allSatisfy { scalar in
        switch scalar.value {
        case 0x30...0x39, 0x61...0x7A, 0x2D:  // 0-9, a-z, '-'
          return true
        default:
          return false
        }
      }
      if !validChars { return false }
    }
    return true
  }
}

extension Character {
  fileprivate var isASCIIWholeNumber: Bool {
    guard let ascii = asciiValue else { return false }
    return ascii >= 0x30 && ascii <= 0x39
  }
}

enum HitAndRunStatus: Equatable, Hashable, Sendable {
  case notApplicable
  case pendingCompletion
  case protected
  case satisfied
}

struct HitAndRunEvaluation: Equatable, Hashable, Sendable {
  let status: HitAndRunStatus
  let appliedRule: HitAndRunRule?
  let matchedTrackerHost: String?
  let hasDownloadedData: Bool
  let secondsSeeding: Int64
  let requiredSeedSeconds: Int64?
  let remainingSeedSeconds: Int64
  let currentRatio: Double
  let requiredRatio: Double?
  let remainingRatio: Double
  let isDurationMet: Bool
  let isRatioMet: Bool
  let progress: Double

  static func notApplicable(for torrent: Torrent) -> HitAndRunEvaluation {
    HitAndRunEvaluation(
      status: .notApplicable,
      appliedRule: nil,
      matchedTrackerHost: nil,
      hasDownloadedData: torrent.downloadedEver > 0 || torrent.completedBytes > 0,
      secondsSeeding: max(0, torrent.secondsSeeding),
      requiredSeedSeconds: nil,
      remainingSeedSeconds: 0,
      currentRatio: torrent.uploadRatio,
      requiredRatio: nil,
      remainingRatio: 0,
      isDurationMet: true,
      isRatioMet: true,
      progress: 1.0
    )
  }

  var isProtected: Bool { status == .protected }

  var requiresRemovalWarning: Bool {
    status == .protected || (status == .pendingCompletion && hasDownloadedData)
  }

  var ruleSourceLabel: String {
    if let matchedTrackerHost {
      return L10n.format("Override: %@", matchedTrackerHost)
    }
    return L10n.string("Default PT Rule")
  }

  var shortRemainingSummary: String {
    guard let rule = appliedRule else { return "" }

    let needsDuration = requiredSeedSeconds != nil && !isDurationMet
    let needsRatio = requiredRatio != nil && !isRatioMet

    if needsDuration && needsRatio, let requiredRatio {
      return L10n.format(
        "%@ %@ R %@",
        Formatters.hoursDuration(remainingSeedSeconds),
        rule.conditionMode.conjunction,
        Formatters.ratio(requiredRatio)
      )
    }
    if needsDuration {
      return L10n.format("%@ more", Formatters.hoursDuration(remainingSeedSeconds))
    }
    if needsRatio, let requiredRatio {
      return L10n.format("R %@", Formatters.ratio(requiredRatio))
    }
    return L10n.string("target met")
  }

  var compactBadgeLabel: String {
    let needsDuration = requiredSeedSeconds != nil && !isDurationMet
    let needsRatio = requiredRatio != nil && !isRatioMet

    if needsDuration && needsRatio, let requiredRatio, let rule = appliedRule {
      let sep = rule.conditionMode == .either ? L10n.string("or") : "&"
      return L10n.format(
        "H&R · %@ %@ R %@",
        Formatters.hoursDuration(remainingSeedSeconds),
        sep,
        Formatters.ratio(requiredRatio)
      )
    }
    if needsDuration {
      return L10n.format("H&R · %@ left", Formatters.hoursDuration(remainingSeedSeconds))
    }
    if let requiredRatio, !isRatioMet {
      return L10n.format("H&R · R < %@", Formatters.ratio(requiredRatio))
    }
    return L10n.string("H&R")
  }

  var detailedRemainingDescription: String {
    guard let rule = appliedRule else { return "" }

    if status == .pendingCompletion {
      return L10n.format(
        "Download is incomplete. After completion, this torrent requires %@.",
        rule.summaryLabel
      )
    }

    var remainingParts: [String] = []
    if requiredSeedSeconds != nil && !isDurationMet {
      remainingParts.append(
        L10n.format("%@ more seeding", Formatters.hoursDuration(remainingSeedSeconds))
      )
    }
    if let requiredRatio, !isRatioMet {
      remainingParts.append(
        L10n.format(
          "+%@ ratio to reach %@",
          formattedRemainingRatioDelta,
          Formatters.ratio(requiredRatio)
        )
      )
    }

    guard !remainingParts.isEmpty else {
      return L10n.format("H&R target satisfied (%@).", rule.summaryLabel)
    }

    let joined = remainingParts.joined(separator: " \(rule.conditionMode.conjunction) ")
    return L10n.format("Needs %@ (rule: %@).", joined, rule.summaryLabel)
  }

  private var ratioDisplayDecimals: Int {
    guard let requiredRatio,
      !isRatioMet,
      currentRatio.isFinite,
      currentRatio >= 0
    else {
      return 2
    }
    if String(format: "%.2f", remainingRatio) != "0.00"
      && String(format: "%.2f", currentRatio) != Formatters.ratio(requiredRatio)
    {
      return 2
    }
    if String(format: "%.3f", remainingRatio) != "0.000"
      && String(format: "%.3f", currentRatio) != String(format: "%.3f", requiredRatio)
    {
      return 3
    }
    return 4
  }

  var formattedCurrentRatio: String {
    guard currentRatio.isFinite, currentRatio >= 0 else {
      return Formatters.ratio(currentRatio)
    }
    let decimals = ratioDisplayDecimals
    if decimals == 2 {
      return Formatters.ratio(currentRatio)
    }
    return String(format: "%.\(decimals)f", currentRatio)
  }

  var formattedRemainingRatioDelta: String {
    let decimals = ratioDisplayDecimals
    return String(format: "%.\(decimals)f", remainingRatio)
  }

  var tooltipText: String {
    guard let rule = appliedRule else {
      return L10n.string("No H&R rule active for this torrent.")
    }
    let seededText = Formatters.hoursDuration(secondsSeeding)
    let ratioText = formattedCurrentRatio
    switch status {
    case .notApplicable:
      return L10n.string("No H&R rule active for this torrent.")
    case .pendingCompletion:
      return L10n.format("%@ (%@) · Download incomplete", ruleSourceLabel, rule.summaryLabel)
    case .protected:
      return L10n.format(
        "%@ (%@) · Seeded %@ · Ratio %@ · %@",
        ruleSourceLabel,
        rule.summaryLabel,
        seededText,
        ratioText,
        detailedRemainingDescription
      )
    case .satisfied:
      return L10n.format(
        "H&R Cleared · %@ (%@) · Seeded %@ · Ratio %@",
        ruleSourceLabel,
        rule.summaryLabel,
        seededText,
        ratioText
      )
    }
  }

  func daemonLimitConflictWarning(for torrent: Torrent, session: SessionConfig?) -> String? {
    guard status == .protected || status == .pendingCompletion, let rule = appliedRule else {
      return nil
    }

    var warnings: [String] = []

    if let effectiveRatio = torrent.effectiveSeedRatioTarget(session: session) {
      if let targetRatio = requiredRatio {
        if effectiveRatio + 0.0001 < targetRatio {
          warnings.append(
            L10n.format(
              "Ratio stop limit (%@) is below the H&R target (%@).",
              Formatters.ratio(effectiveRatio),
              Formatters.ratio(targetRatio)
            )
          )
        } else if rule.conditionMode == .both, let reqSec = requiredSeedSeconds, !isDurationMet {
          warnings.append(
            L10n.format(
              "Ratio stop limit (%@) may auto-pause seeding before the %@ H&R duration target is "
                + "met.",
              Formatters.ratio(effectiveRatio),
              Formatters.hoursDuration(reqSec)
            )
          )
        }
      } else if let reqSec = requiredSeedSeconds, !isDurationMet {
        warnings.append(
          L10n.format(
            "Ratio stop limit (%@) may auto-pause seeding before the %@ H&R duration target is "
              + "met.",
            Formatters.ratio(effectiveRatio),
            Formatters.hoursDuration(reqSec)
          )
        )
      }
    }

    if let effectiveIdle = torrent.effectiveSeedIdleMinutes(session: session) {
      if requiredSeedSeconds != nil && !isDurationMet {
        warnings.append(
          L10n.format(
            "Idle stop limit (%lldm) may auto-pause seeding during quiet periods before H&R "
              + "seeding time is complete.",
            effectiveIdle
          )
        )
      } else if requiredRatio != nil && !isRatioMet {
        warnings.append(
          L10n.format(
            "Idle stop limit (%lldm) may auto-pause seeding during quiet periods before the H&R "
              + "target ratio is reached.",
            effectiveIdle
          )
        )
      }
    }

    guard !warnings.isEmpty else { return nil }
    return warnings.joined(separator: " ")
  }
}

struct HitAndRunPolicy: Codable, Equatable, Hashable, Sendable {
  /// Master switch enabling or disabling all H&R guardrails (including per-tracker overrides).
  var isEnabled: Bool
  var defaultRule: HitAndRunRule
  var privateTorrentsOnly: Bool
  var confirmBeforePausingProtected: Bool
  var trackerOverrides: [TrackerHitAndRunOverride]

  enum CodingKeys: String, CodingKey {
    case isEnabled
    case defaultRule
    case privateTorrentsOnly
    case confirmBeforePausingProtected
    case trackerOverrides
  }

  init(
    isEnabled: Bool = true,
    defaultRule: HitAndRunRule = .defaultPTRule,
    privateTorrentsOnly: Bool = true,
    confirmBeforePausingProtected: Bool = false,
    trackerOverrides: [TrackerHitAndRunOverride] = []
  ) {
    self.isEnabled = isEnabled
    self.defaultRule = defaultRule
    self.privateTorrentsOnly = privateTorrentsOnly
    self.confirmBeforePausingProtected = confirmBeforePausingProtected
    self.trackerOverrides = trackerOverrides
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    defaultRule =
      try c.decodeIfPresent(HitAndRunRule.self, forKey: .defaultRule) ?? .defaultPTRule
    privateTorrentsOnly = try c.decodeIfPresent(Bool.self, forKey: .privateTorrentsOnly) ?? true
    confirmBeforePausingProtected =
      try c.decodeIfPresent(Bool.self, forKey: .confirmBeforePausingProtected) ?? false
    trackerOverrides =
      try c.decodeIfPresent([TrackerHitAndRunOverride].self, forKey: .trackerOverrides) ?? []
  }

  private func bestOverride(
    for host: String,
    in validOverrides: [TrackerHitAndRunOverride]
  ) -> TrackerHitAndRunOverride? {
    if let exact = validOverrides.first(where: { $0.trackerHost == host }) {
      return exact
    }
    guard !TrackerHitAndRunOverride.isIPLiteral(host) else {
      return nil
    }
    var bestSuffixMatch: (override: TrackerHitAndRunOverride, length: Int)?
    for item in validOverrides {
      let overrideHost = item.trackerHost
      // Require multi-label non-IP domain (e.g. "example.org") to prevent TLD or IP suffix hits.
      guard overrideHost.contains("."),
        !TrackerHitAndRunOverride.isIPLiteral(overrideHost)
      else {
        continue
      }
      if host.hasSuffix(".\(overrideHost)") {
        if bestSuffixMatch == nil || overrideHost.count > (bestSuffixMatch?.length ?? 0) {
          bestSuffixMatch = (item, overrideHost.count)
        }
      }
    }
    return bestSuffixMatch?.override
  }

  func matchedOverride(for hosts: [String]) -> TrackerHitAndRunOverride? {
    guard !hosts.isEmpty, !trackerOverrides.isEmpty else { return nil }

    let validOverrides = trackerOverrides.filter { !$0.trackerHost.isEmpty }
    guard !validOverrides.isEmpty else { return nil }

    for (index, host) in hosts.enumerated() {
      guard let match = bestOverride(for: host, in: validOverrides) else { continue }
      if index == 0 || match.rule.hasActiveTargets {
        return match
      }
    }
    return nil
  }

  func evaluate(for torrent: Torrent) -> HitAndRunEvaluation {
    guard isEnabled else {
      return .notApplicable(for: torrent)
    }

    let resolvedRule: HitAndRunRule
    let matchedHost: String?

    if let override = matchedOverride(for: torrent.allTrackerHosts) {
      guard override.rule.hasActiveTargets else {
        return .notApplicable(for: torrent)
      }
      resolvedRule = override.rule
      matchedHost = override.trackerHost
    } else {
      if privateTorrentsOnly && !torrent.isPrivate {
        return .notApplicable(for: torrent)
      }
      guard defaultRule.hasActiveTargets else {
        return .notApplicable(for: torrent)
      }
      resolvedRule = defaultRule
      matchedHost = nil
    }

    let seededSeconds = max(0, torrent.secondsSeeding)
    let requiredSeconds = resolvedRule.effectiveMinimumSeedSeconds
    let remainingSeconds: Int64
    let isDurationMet: Bool
    let durationProgress: Double?

    if let requiredSeconds, requiredSeconds > 0 {
      remainingSeconds = max(0, requiredSeconds - seededSeconds)
      isDurationMet = seededSeconds >= requiredSeconds
      let rawProgress = Double(seededSeconds) / Double(requiredSeconds)
      durationProgress = rawProgress.isFinite ? min(max(rawProgress, 0), 1) : 0
    } else {
      remainingSeconds = 0
      isDurationMet = true
      durationProgress = nil
    }

    let requiredRatio = resolvedRule.effectiveTargetRatio
    let isInfiniteRatio = torrent.uploadRatio == -2 || torrent.uploadRatio.isInfinite
    let normalizedRatio =
      isInfiniteRatio
      ? Double.infinity : max(0, torrent.uploadRatio.isNaN ? 0 : torrent.uploadRatio)

    let remainingRatio: Double
    let isRatioMet: Bool
    let ratioProgress: Double?

    if let requiredRatio {
      if isInfiniteRatio {
        remainingRatio = 0
        isRatioMet = true
        ratioProgress = 1.0
      } else {
        remainingRatio = max(0, requiredRatio - normalizedRatio)
        isRatioMet = normalizedRatio + 0.0001 >= requiredRatio
        let rawProgress = normalizedRatio / requiredRatio
        ratioProgress = rawProgress.isFinite ? min(max(rawProgress, 0), 1) : 0
      }
    } else {
      remainingRatio = 0
      isRatioMet = true
      ratioProgress = nil
    }

    let isSatisfied: Bool
    let overallProgress: Double

    switch (durationProgress, ratioProgress) {
    case (let dProg?, let rProg?):
      switch resolvedRule.conditionMode {
      case .either:
        isSatisfied = isDurationMet || isRatioMet
        overallProgress = max(dProg, rProg)
      case .both:
        isSatisfied = isDurationMet && isRatioMet
        overallProgress = min(dProg, rProg)
      }
    case (let dProg?, nil):
      isSatisfied = isDurationMet
      overallProgress = dProg
    case (nil, let rProg?):
      isSatisfied = isRatioMet
      overallProgress = rProg
    case (nil, nil):
      isSatisfied = true
      overallProgress = 1.0
    }

    let status: HitAndRunStatus
    if !torrent.isCompleted {
      status = .pendingCompletion
    } else if isSatisfied {
      status = .satisfied
    } else {
      status = .protected
    }

    let hasDownloaded = torrent.downloadedEver > 0 || torrent.completedBytes > 0

    return HitAndRunEvaluation(
      status: status,
      appliedRule: resolvedRule,
      matchedTrackerHost: matchedHost,
      hasDownloadedData: hasDownloaded,
      secondsSeeding: seededSeconds,
      requiredSeedSeconds: requiredSeconds,
      remainingSeedSeconds: remainingSeconds,
      currentRatio: torrent.uploadRatio,
      requiredRatio: requiredRatio,
      remainingRatio: remainingRatio,
      isDurationMet: isDurationMet,
      isRatioMet: isRatioMet,
      progress: status == .pendingCompletion ? 0 : overallProgress
    )
  }
}

/// Generic PT architecture H&R preset templates (no hardcoded tracker domains).
struct HitAndRunPreset: Identifiable, Equatable, Hashable, Sendable {
  let id: String
  let architecture: String
  let titleKey: String
  let detailKey: String
  let rule: HitAndRunRule

  var title: String {
    L10n.string(titleKey)
  }

  var detail: String {
    L10n.string(detailKey)
  }

  func matches(_ other: HitAndRunRule) -> Bool {
    guard other.isEnabled == rule.isEnabled else { return false }

    let hoursMatch: Bool
    switch (rule.effectiveMinimumSeedSeconds, other.effectiveMinimumSeedSeconds) {
    case (nil, nil):
      hoursMatch = true
    case (let lhs?, let rhs?):
      hoursMatch = lhs == rhs
    default:
      hoursMatch = false
    }

    let ratioMatch: Bool
    switch (rule.effectiveTargetRatio, other.effectiveTargetRatio) {
    case (nil, nil):
      ratioMatch = true
    case (let lhs?, let rhs?):
      ratioMatch = abs(lhs - rhs) < 0.001
    default:
      ratioMatch = false
    }

    let modeMatch = !rule.hasBothTargets || rule.conditionMode == other.conditionMode
    return hoursMatch && ratioMatch && modeMatch
  }

  static func matchingPreset(for rule: HitAndRunRule) -> HitAndRunPreset? {
    builtInPresets.first { $0.matches(rule) }
  }

  static let builtInPresets: [HitAndRunPreset] = [
    HitAndRunPreset(
      id: "nexusphp-standard",
      architecture: "NexusPHP",
      titleKey: "NexusPHP Standard (72h or R 1.00)",
      detailKey: "Common NexusPHP default: 72 hours seeding OR 1.00 share ratio.",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    ),
    HitAndRunPreset(
      id: "nexusphp-strict",
      architecture: "NexusPHP",
      titleKey: "NexusPHP Strict (120h or R 1.00)",
      detailKey: "Stricter NexusPHP policy: 120 hours (5 days) OR 1.00 share ratio.",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 120,
        targetRatio: 1.0,
        conditionMode: .either
      )
    ),
    HitAndRunPreset(
      id: "unit3d-standard",
      architecture: "UNIT3D",
      titleKey: "UNIT3D Standard (7d / 168h or R 1.00)",
      detailKey: "Typical UNIT3D tracker: 168 hours (7 days) OR 1.00 share ratio.",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 168,
        targetRatio: 1.0,
        conditionMode: .either
      )
    ),
    HitAndRunPreset(
      id: "unit3d-strict",
      architecture: "UNIT3D",
      titleKey: "UNIT3D Strict (14d / 336h or R 1.00)",
      detailKey: "Long-term UNIT3D policy: 336 hours (14 days) OR 1.00 share ratio.",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 336,
        targetRatio: 1.0,
        conditionMode: .either
      )
    ),
    HitAndRunPreset(
      id: "gazelle-ratio",
      architecture: "Gazelle",
      titleKey: "Gazelle Ratio-Only (R 1.00)",
      detailKey: "Music/Gazelle style: clear at 1.00 share ratio without a time cap.",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: nil,
        targetRatio: 1.0,
        conditionMode: .either
      )
    ),
    HitAndRunPreset(
      id: "strict-both",
      architecture: "Strict",
      titleKey: "Strict Both (72h AND R 1.00)",
      detailKey: "Requires BOTH 72 hours seeding AND 1.00 share ratio to clear.",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .both
      )
    ),
  ]
}
