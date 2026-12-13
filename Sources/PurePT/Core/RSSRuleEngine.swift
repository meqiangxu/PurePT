import Foundation

enum RSSRuleEngine {
  static func validateRule(_ rule: RSSFilterRule) -> RSSRuleValidationError? {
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

  static func matches(item: RSSFeedItem, rule: RSSFilterRule) -> Bool {
    guard rule.isEnabled else { return false }

    let include = rule.includePattern.trimmingCharacters(in: .whitespacesAndNewlines)
    if include.isEmpty, rule.minSizeBytes == nil, rule.maxSizeBytes == nil {
      return false
    }

    if rule.minSizeBytes != nil || rule.maxSizeBytes != nil {
      if let minSize = rule.minSizeBytes, minSize < 0 { return false }
      if let maxSize = rule.maxSizeBytes, maxSize < 0 { return false }
      if let minSize = rule.minSizeBytes, let maxSize = rule.maxSizeBytes, minSize > maxSize {
        return false
      }
      guard let itemSize = item.sizeBytes else {
        return false
      }
      if let minSize = rule.minSizeBytes, itemSize < minSize {
        return false
      }
      if let maxSize = rule.maxSizeBytes, itemSize > maxSize {
        return false
      }
    }

    let title = item.title
    if !include.isEmpty {
      guard
        patternMatches(
          pattern: include,
          in: title,
          mode: rule.matchMode,
          caseSensitive: rule.caseSensitive
        )
      else {
        return false
      }
    }

    let exclude = rule.excludePattern.trimmingCharacters(in: .whitespacesAndNewlines)
    if !exclude.isEmpty {
      if patternMatches(
        pattern: exclude,
        in: title,
        mode: rule.matchMode,
        caseSensitive: rule.caseSensitive
      ) {
        return false
      }
    }

    return true
  }

  static func firstMatchingRule(
    for item: RSSFeedItem,
    in rules: [RSSFilterRule]
  ) -> RSSFilterRule? {
    rules.first { matches(item: item, rule: $0) }
  }

  static func evaluateItems(
    _ items: [RSSFeedItem],
    rules: [RSSFilterRule],
    seenKeys: Set<String>
  ) -> [RSSItemEvaluation] {
    items.map { item in
      RSSItemEvaluation(
        item: item,
        matchedRule: firstMatchingRule(for: item, in: rules),
        isSeen: seenKeys.contains(item.id)
      )
    }
  }

  private static func patternMatches(
    pattern: String,
    in text: String,
    mode: RSSMatchMode,
    caseSensitive: Bool
  ) -> Bool {
    switch mode {
    case .keywords:
      let clauses =
        pattern
        .components(separatedBy: CharacterSet(charactersIn: ",\n\r"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      guard !clauses.isEmpty else { return false }

      return clauses.contains { clause in
        let terms =
          clause
          .components(separatedBy: .whitespaces)
          .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return false }
        return terms.allSatisfy { term in
          if caseSensitive {
            return text.contains(term)
          }
          return text.localizedCaseInsensitiveContains(term)
        }
      }

    case .regex:
      let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
      guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
        return false
      }
      let range = NSRange(text.startIndex..., in: text)
      return regex.firstMatch(in: text, range: range) != nil
    }
  }
}
