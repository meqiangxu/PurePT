import Foundation

/// Precompiled representation of an `RSSFilterRule` ready for item matching.
public struct CompiledRSSRule: Sendable {
  /// Source filter rule.
  public let rule: RSSFilterRule
  /// Whether the rule is enabled and has valid matching criteria.
  public let isValid: Bool
  /// Optional minimum payload size in bytes.
  public let minSizeBytes: Int64?
  /// Optional maximum payload size in bytes.
  public let maxSizeBytes: Int64?
  /// Keyword OR-of-AND include clauses.
  public let includeClauses: [[String]]
  /// Keyword OR-of-AND exclude clauses.
  public let excludeClauses: [[String]]
  /// Compiled include regular expression for regex rules.
  public let includeRegex: NSRegularExpression?
  /// Compiled exclude regular expression for regex rules.
  public let excludeRegex: NSRegularExpression?
}

/// Validates, compiles, and evaluates RSS filter rules against feed items.
public enum RSSRuleEngine {
  /// Validates a filter rule, returning an `RSSRuleValidationError` on failure.
  public static func validateRule(_ rule: RSSFilterRule) -> RSSRuleValidationError? {
    let trimmedName = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      return .emptyName
    }

    if let minSize = rule.minSizeBytes, minSize < 0 {
      return .negativeSizeBound
    }
    if let maxSize = rule.maxSizeBytes, maxSize < 0 {
      return .negativeSizeBound
    }
    if let minSize = rule.minSizeBytes, let maxSize = rule.maxSizeBytes, minSize > maxSize {
      return .minSizeExceedsMaxSize
    }

    let include = rule.includePattern.trimmingCharacters(in: .whitespacesAndNewlines)
    if include.isEmpty, rule.minSizeBytes == nil, rule.maxSizeBytes == nil {
      return .emptyMatchCriteria
    }

    if rule.matchMode == .keywords, !include.isEmpty, parseKeywordClauses(include).isEmpty {
      return .emptyMatchCriteria
    }

    if rule.matchMode == .regex {
      let options: NSRegularExpression.Options = rule.caseSensitive ? [] : [.caseInsensitive]
      if !include.isEmpty {
        do {
          _ = try NSRegularExpression(pattern: include, options: options)
        } catch {
          return .invalidIncludeRegex(error.localizedDescription)
        }
      }

      let exclude = rule.excludePattern.trimmingCharacters(in: .whitespacesAndNewlines)
      if !exclude.isEmpty {
        do {
          _ = try NSRegularExpression(pattern: exclude, options: options)
        } catch {
          return .invalidExcludeRegex(error.localizedDescription)
        }
      }
    }

    return nil
  }

  /// Precompiles a filter rule into keywords clauses or `NSRegularExpression` matchers.
  public static func compileRule(_ rule: RSSFilterRule) -> CompiledRSSRule {
    guard rule.isEnabled else {
      return CompiledRSSRule(
        rule: rule,
        isValid: false,
        minSizeBytes: nil,
        maxSizeBytes: nil,
        includeClauses: [],
        excludeClauses: [],
        includeRegex: nil,
        excludeRegex: nil
      )
    }

    let include = rule.includePattern.trimmingCharacters(in: .whitespacesAndNewlines)
    if include.isEmpty, rule.minSizeBytes == nil, rule.maxSizeBytes == nil {
      return CompiledRSSRule(
        rule: rule,
        isValid: false,
        minSizeBytes: nil,
        maxSizeBytes: nil,
        includeClauses: [],
        excludeClauses: [],
        includeRegex: nil,
        excludeRegex: nil
      )
    }

    if let minSize = rule.minSizeBytes, minSize < 0 {
      return CompiledRSSRule(
        rule: rule,
        isValid: false,
        minSizeBytes: nil,
        maxSizeBytes: nil,
        includeClauses: [],
        excludeClauses: [],
        includeRegex: nil,
        excludeRegex: nil
      )
    }
    if let maxSize = rule.maxSizeBytes, maxSize < 0 {
      return CompiledRSSRule(
        rule: rule,
        isValid: false,
        minSizeBytes: nil,
        maxSizeBytes: nil,
        includeClauses: [],
        excludeClauses: [],
        includeRegex: nil,
        excludeRegex: nil
      )
    }
    if let minSize = rule.minSizeBytes, let maxSize = rule.maxSizeBytes, minSize > maxSize {
      return CompiledRSSRule(
        rule: rule,
        isValid: false,
        minSizeBytes: nil,
        maxSizeBytes: nil,
        includeClauses: [],
        excludeClauses: [],
        includeRegex: nil,
        excludeRegex: nil
      )
    }

    let exclude = rule.excludePattern.trimmingCharacters(in: .whitespacesAndNewlines)
    var includeClauses: [[String]] = []
    var excludeClauses: [[String]] = []
    var includeRegex: NSRegularExpression?
    var excludeRegex: NSRegularExpression?

    switch rule.matchMode {
    case .keywords:
      if !include.isEmpty {
        includeClauses = parseKeywordClauses(include)
        if includeClauses.isEmpty {
          return CompiledRSSRule(
            rule: rule,
            isValid: false,
            minSizeBytes: nil,
            maxSizeBytes: nil,
            includeClauses: [],
            excludeClauses: [],
            includeRegex: nil,
            excludeRegex: nil
          )
        }
      }
      if !exclude.isEmpty {
        excludeClauses = parseKeywordClauses(exclude)
      }
    case .regex:
      let options: NSRegularExpression.Options = rule.caseSensitive ? [] : [.caseInsensitive]
      if !include.isEmpty {
        guard let regex = try? NSRegularExpression(pattern: include, options: options) else {
          return CompiledRSSRule(
            rule: rule,
            isValid: false,
            minSizeBytes: nil,
            maxSizeBytes: nil,
            includeClauses: [],
            excludeClauses: [],
            includeRegex: nil,
            excludeRegex: nil
          )
        }
        includeRegex = regex
      }
      if !exclude.isEmpty {
        guard let regex = try? NSRegularExpression(pattern: exclude, options: options) else {
          return CompiledRSSRule(
            rule: rule,
            isValid: false,
            minSizeBytes: nil,
            maxSizeBytes: nil,
            includeClauses: [],
            excludeClauses: [],
            includeRegex: nil,
            excludeRegex: nil
          )
        }
        excludeRegex = regex
      }
    }

    return CompiledRSSRule(
      rule: rule,
      isValid: true,
      minSizeBytes: rule.minSizeBytes,
      maxSizeBytes: rule.maxSizeBytes,
      includeClauses: includeClauses,
      excludeClauses: excludeClauses,
      includeRegex: includeRegex,
      excludeRegex: excludeRegex
    )
  }

  /// Precompiles an array of filter rules for repeated item evaluation.
  public static func compileRules(_ rules: [RSSFilterRule]) -> [CompiledRSSRule] {
    rules.map(compileRule)
  }

  /// Evaluates whether `item` matches a precompiled rule.
  public static func matches(item: RSSFeedItem, compiledRule: CompiledRSSRule) -> Bool {
    guard compiledRule.isValid else { return false }

    if compiledRule.minSizeBytes != nil || compiledRule.maxSizeBytes != nil {
      guard let itemSize = item.sizeBytes else {
        return false
      }
      if let minSize = compiledRule.minSizeBytes, itemSize < minSize {
        return false
      }
      if let maxSize = compiledRule.maxSizeBytes, itemSize > maxSize {
        return false
      }
    }

    let title = item.title
    let caseSensitive = compiledRule.rule.caseSensitive
    switch compiledRule.rule.matchMode {
    case .keywords:
      if !compiledRule.includeClauses.isEmpty,
        !clausesMatch(compiledRule.includeClauses, in: title, caseSensitive: caseSensitive)
      {
        return false
      }
      if !compiledRule.excludeClauses.isEmpty,
        clausesMatch(compiledRule.excludeClauses, in: title, caseSensitive: caseSensitive)
      {
        return false
      }
    case .regex:
      let range = NSRange(title.startIndex..., in: title)
      if let includeRegex = compiledRule.includeRegex,
        includeRegex.firstMatch(in: title, range: range) == nil
      {
        return false
      }
      if let excludeRegex = compiledRule.excludeRegex,
        excludeRegex.firstMatch(in: title, range: range) != nil
      {
        return false
      }
    }

    return true
  }

  /// Evaluates whether `item` matches the given filter rule.
  public static func matches(item: RSSFeedItem, rule: RSSFilterRule) -> Bool {
    matches(item: item, compiledRule: compileRule(rule))
  }

  /// Returns the first enabled rule matching `item`, if any.
  public static func firstMatchingRule(
    for item: RSSFeedItem,
    in rules: [RSSFilterRule]
  ) -> RSSFilterRule? {
    firstMatchingRule(for: item, inCompiled: compileRules(rules))
  }

  /// Returns the first precompiled rule matching `item`, if any.
  public static func firstMatchingRule(
    for item: RSSFeedItem,
    inCompiled compiledRules: [CompiledRSSRule]
  ) -> RSSFilterRule? {
    compiledRules.first { matches(item: item, compiledRule: $0) }?.rule
  }

  /// Evaluates a list of items against uncompiled rules and seen deduplication keys.
  public static func evaluateItems(
    _ items: [RSSFeedItem],
    rules: [RSSFilterRule],
    seenKeys: Set<String>
  ) -> [RSSItemEvaluation] {
    let compiledRules = compileRules(rules)
    return evaluateItems(items, compiledRules: compiledRules, seenKeys: seenKeys)
  }

  /// Evaluates a list of items against precompiled rules and seen deduplication keys.
  public static func evaluateItems(
    _ items: [RSSFeedItem],
    compiledRules: [CompiledRSSRule],
    seenKeys: Set<String>
  ) -> [RSSItemEvaluation] {
    items.map { item in
      RSSItemEvaluation(
        item: item,
        matchedRule: firstMatchingRule(for: item, inCompiled: compiledRules),
        isSeen: seenKeys.contains(item.id)
      )
    }
  }

  private static func parseKeywordClauses(_ pattern: String) -> [[String]] {
    pattern
      .components(separatedBy: CharacterSet(charactersIn: ",\n\r"))
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .map { clause in
        clause.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
      }
      .filter { !$0.isEmpty }
  }

  private static func clausesMatch(
    _ clauses: [[String]],
    in text: String,
    caseSensitive: Bool
  ) -> Bool {
    clauses.contains { terms in
      terms.allSatisfy { term in
        if caseSensitive {
          return text.contains(term)
        }
        return text.localizedCaseInsensitiveContains(term)
      }
    }
  }
}
