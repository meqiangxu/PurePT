import Foundation

struct HitAndRunRule: Codable, Equatable, Hashable, Sendable {
  enum ConditionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case either
    case both

    var id: String { rawValue }

    var shortLabel: String {
      switch self {
      case .either: return "Either (OR)"
      case .both: return "Both (AND)"
      }
    }

    var pickerLabel: String {
      switch self {
      case .either: return "Either seeding time OR target ratio (Standard PT)"
      case .both: return "Both seeding time AND target ratio"
      }
    }

    var conjunction: String {
      switch self {
      case .either: return "or"
      case .both: return "and"
      }
    }
  }

  var isEnabled: Bool
  var minimumSeedHours: Double?
  var targetRatio: Double?
  var conditionMode: ConditionMode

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
    self.minimumSeedHours = minimumSeedHours
    self.targetRatio = targetRatio
    self.conditionMode = conditionMode
  }

  var effectiveMinimumSeedSeconds: Int64? {
    guard let minimumSeedHours, minimumSeedHours > 0 else { return nil }
    return Int64((minimumSeedHours * 3_600).rounded())
  }

  var effectiveTargetRatio: Double? {
    guard let targetRatio, targetRatio > 0 else { return nil }
    return targetRatio
  }

  var hasActiveTargets: Bool {
    isEnabled && (effectiveMinimumSeedSeconds != nil || effectiveTargetRatio != nil)
  }

  var hasBothTargets: Bool {
    effectiveMinimumSeedSeconds != nil && effectiveTargetRatio != nil
  }

  var summaryLabel: String {
    guard isEnabled else { return "Exempt (Off)" }
    var parts: [String] = []
    if let hours = minimumSeedHours, hours > 0 {
      parts.append(Formatters.targetHours(hours))
    }
    if let ratio = effectiveTargetRatio {
      parts.append("R \(Formatters.ratio(ratio))")
    }
    guard !parts.isEmpty else { return "Off" }
    return parts.joined(separator: " \(conditionMode.conjunction) ")
  }
}

struct TrackerHitAndRunOverride: Codable, Identifiable, Equatable, Hashable, Sendable {
  let id: UUID
  var trackerHost: String
  var rule: HitAndRunRule

  init(id: UUID = UUID(), trackerHost: String, rule: HitAndRunRule) {
    self.id = id
    self.trackerHost = Self.normalizeHost(trackerHost)
    self.rule = rule
  }

  static func normalizeHost(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return "" }

    if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
      return stripWildcardAndDots(host)
    }
    if let url = URL(string: "https://\(trimmed)"), let host = url.host, !host.isEmpty {
      return stripWildcardAndDots(host)
    }
    return stripWildcardAndDots(trimmed)
  }

  private static func stripWildcardAndDots(_ host: String) -> String {
    var result = host.lowercased()
    if result.hasPrefix("*.") {
      result = String(result.dropFirst(2))
    }
    return result.trimmingCharacters(in: CharacterSet(charactersIn: "."))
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
    status == .protected || status == .pendingCompletion
  }

  var ruleSourceLabel: String {
    if let matchedTrackerHost {
      return "Override: \(matchedTrackerHost)"
    }
    return "Default PT Rule"
  }

  var shortRemainingSummary: String {
    guard let rule = appliedRule else { return "" }

    let needsDuration = requiredSeedSeconds != nil && !isDurationMet
    let needsRatio = requiredRatio != nil && !isRatioMet

    if needsDuration && needsRatio, let requiredRatio {
      return "\(Formatters.hoursDuration(remainingSeedSeconds)) "
        + "\(rule.conditionMode.conjunction) R \(Formatters.ratio(requiredRatio))"
    }
    if needsDuration {
      return "\(Formatters.hoursDuration(remainingSeedSeconds)) more"
    }
    if needsRatio, let requiredRatio {
      return "R \(Formatters.ratio(requiredRatio))"
    }
    return "target met"
  }

  var compactBadgeLabel: String {
    if requiredSeedSeconds != nil && !isDurationMet {
      return "H&R · \(Formatters.hoursDuration(remainingSeedSeconds)) left"
    }
    if let requiredRatio, !isRatioMet {
      return "H&R · R < \(Formatters.ratio(requiredRatio))"
    }
    return "H&R"
  }

  var detailedRemainingDescription: String {
    guard let rule = appliedRule else { return "" }

    if status == .pendingCompletion {
      return "Download is incomplete. After completion, this torrent requires \(rule.summaryLabel)."
    }

    var remainingParts: [String] = []
    if requiredSeedSeconds != nil && !isDurationMet {
      remainingParts.append("\(Formatters.hoursDuration(remainingSeedSeconds)) more seeding")
    }
    if let requiredRatio, !isRatioMet {
      let delta = String(format: "%.2f", remainingRatio)
      remainingParts.append("+\(delta) ratio to reach \(Formatters.ratio(requiredRatio))")
    }

    guard !remainingParts.isEmpty else {
      return "H&R target satisfied (\(rule.summaryLabel))."
    }

    let joined = remainingParts.joined(separator: " \(rule.conditionMode.conjunction) ")
    return "Needs \(joined) (rule: \(rule.summaryLabel))."
  }

  var tooltipText: String {
    guard let rule = appliedRule else {
      return "No H&R rule active for this torrent."
    }
    let seededText = Formatters.hoursDuration(secondsSeeding)
    let ratioText = Formatters.ratio(currentRatio)
    switch status {
    case .notApplicable:
      return "No H&R rule active for this torrent."
    case .pendingCompletion:
      return "\(ruleSourceLabel) (\(rule.summaryLabel)) · Download incomplete"
    case .protected:
      return "\(ruleSourceLabel) (\(rule.summaryLabel)) · Seeded \(seededText) · "
        + "Ratio \(ratioText) · \(detailedRemainingDescription)"
    case .satisfied:
      return "H&R Cleared · \(ruleSourceLabel) (\(rule.summaryLabel)) · "
        + "Seeded \(seededText) · Ratio \(ratioText)"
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
            "Ratio stop limit (\(Formatters.ratio(effectiveRatio))) is below the H&R target "
              + "(\(Formatters.ratio(targetRatio)))."
          )
        } else if rule.conditionMode == .both, let reqSec = requiredSeedSeconds, !isDurationMet {
          warnings.append(
            "Ratio stop limit (\(Formatters.ratio(effectiveRatio))) may auto-pause seeding "
              + "before the \(Formatters.hoursDuration(reqSec)) H&R duration target is met."
          )
        }
      } else if let reqSec = requiredSeedSeconds, !isDurationMet {
        warnings.append(
          "Ratio stop limit (\(Formatters.ratio(effectiveRatio))) may auto-pause seeding "
            + "before the \(Formatters.hoursDuration(reqSec)) H&R duration target is met."
        )
      }
    }

    if let effectiveIdle = torrent.effectiveSeedIdleMinutes(session: session),
      requiredSeedSeconds != nil,
      !isDurationMet
    {
      warnings.append(
        "Idle stop limit (\(effectiveIdle)m) may auto-pause seeding during quiet periods before "
          + "H&R seeding time is complete."
      )
    }

    guard !warnings.isEmpty else { return nil }
    return warnings.joined(separator: " ")
  }
}

struct HitAndRunPolicy: Codable, Equatable, Hashable, Sendable {
  var defaultRule: HitAndRunRule
  var privateTorrentsOnly: Bool
  var confirmBeforePausingProtected: Bool
  var trackerOverrides: [TrackerHitAndRunOverride]

  enum CodingKeys: String, CodingKey {
    case defaultRule
    case privateTorrentsOnly
    case confirmBeforePausingProtected
    case trackerOverrides
  }

  init(
    defaultRule: HitAndRunRule = .defaultPTRule,
    privateTorrentsOnly: Bool = true,
    confirmBeforePausingProtected: Bool = false,
    trackerOverrides: [TrackerHitAndRunOverride] = []
  ) {
    self.defaultRule = defaultRule
    self.privateTorrentsOnly = privateTorrentsOnly
    self.confirmBeforePausingProtected = confirmBeforePausingProtected
    self.trackerOverrides = trackerOverrides
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    defaultRule =
      try c.decodeIfPresent(HitAndRunRule.self, forKey: .defaultRule) ?? .defaultPTRule
    privateTorrentsOnly = try c.decodeIfPresent(Bool.self, forKey: .privateTorrentsOnly) ?? true
    confirmBeforePausingProtected =
      try c.decodeIfPresent(Bool.self, forKey: .confirmBeforePausingProtected) ?? false
    trackerOverrides =
      try c.decodeIfPresent([TrackerHitAndRunOverride].self, forKey: .trackerOverrides) ?? []
  }

  func matchedOverride(for hosts: [String]) -> TrackerHitAndRunOverride? {
    let normalizedHosts = hosts.map { TrackerHitAndRunOverride.normalizeHost($0) }
      .filter { !$0.isEmpty }
    guard !normalizedHosts.isEmpty else { return nil }

    let validOverrides = trackerOverrides.filter {
      !TrackerHitAndRunOverride.normalizeHost($0.trackerHost).isEmpty
    }

    for host in normalizedHosts {
      if let exact = validOverrides.first(where: {
        TrackerHitAndRunOverride.normalizeHost($0.trackerHost) == host
      }) {
        return exact
      }
    }

    var bestSuffixMatch: (override: TrackerHitAndRunOverride, length: Int)?
    for host in normalizedHosts {
      for item in validOverrides {
        let overrideHost = TrackerHitAndRunOverride.normalizeHost(item.trackerHost)
        if host.hasSuffix(".\(overrideHost)") {
          if bestSuffixMatch == nil || overrideHost.count > (bestSuffixMatch?.length ?? 0) {
            bestSuffixMatch = (item, overrideHost.count)
          }
        }
      }
    }
    return bestSuffixMatch?.override
  }

  func evaluate(for torrent: Torrent) -> HitAndRunEvaluation {
    let resolvedRule: HitAndRunRule
    let matchedHost: String?

    if let override = matchedOverride(for: torrent.allTrackerHosts) {
      guard override.rule.hasActiveTargets else {
        return .notApplicable(for: torrent)
      }
      resolvedRule = override.rule
      matchedHost = TrackerHitAndRunOverride.normalizeHost(override.trackerHost)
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

    if let requiredSeconds {
      remainingSeconds = max(0, requiredSeconds - seededSeconds)
      isDurationMet = seededSeconds >= requiredSeconds
      durationProgress = min(max(Double(seededSeconds) / Double(requiredSeconds), 0), 1)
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
        ratioProgress = min(max(normalizedRatio / requiredRatio, 0), 1)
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

    return HitAndRunEvaluation(
      status: status,
      appliedRule: resolvedRule,
      matchedTrackerHost: matchedHost,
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
