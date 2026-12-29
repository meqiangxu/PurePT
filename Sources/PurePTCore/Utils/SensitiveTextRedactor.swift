import Foundation

/// Centralized redactor for tracker URLs, credentials, passkeys, and error strings.
public enum SensitiveTextRedactor: Sendable {
  private static let compoundSensitiveStems: [String] = [
    "passkey",
    "torrent_pass",
    "authkey",
    "rsskey",
    "dlkey",
    "passhash",
    "downhash",
    "session_id",
    "session-id",
    "sessionid",
    "api_key",
    "apikey",
    "password",
    "passwd",
    "secret",
    "token",
    "auth",
  ]

  private static let delimitedSensitiveKeys: Set<String> = [
    "key",
    "pid",
    "pk",
    "pwd",
    "sid",
    "sig",
    "sign",
    "signature",
    "pass",
  ]

  private static let explicitSecretPathLabels: Set<String> = [
    "passkey",
    "torrent_pass",
    "pid",
    "auth",
    "authkey",
    "rsskey",
    "dlkey",
    "passhash",
    "downhash",
    "sid",
    "session_id",
    "session-id",
    "sessionid",
    "token",
    "key",
    "apikey",
    "api_key",
    "pk",
    "secret",
    "password",
    "passwd",
    "pwd",
    "sig",
    "sign",
    "signature",
  ]

  private static let benignRoutingWords: Set<String> = [
    "tracker",
    "bt",
    "bittorrent",
    "torrent",
    "torrents",
    "api",
    "rpc",
    "public",
    "private",
    "ssl",
    "tls",
    "ipv4",
    "ipv6",
    "http",
    "https",
    "udp",
    "ws",
    "wss",
    "php",
    "cgi-bin",
    "transmission",
    "redacted",
  ]

  private static let genericIdentityPathSegments: Set<String> = [
    "dl",
    "download",
    "downloads",
    "fetch",
    "get",
    "rss",
    "feed",
    "feeds",
    "item",
    "items",
    "file",
    "files",
    "release",
    "releases",
    "details",
    "info",
  ]

  private static let scriptExtensions: [String] = [
    ".php",
    ".cgi",
    ".py",
    ".pl",
    ".aspx",
    ".asp",
    ".jsp",
    ".html",
    ".htm",
  ]

  private static let urlMatchRegex: NSRegularExpression? = {
    let pattern =
      #"(?i)(?:\b(?:https?|wss?|udp|ftp|purept)://[^\s'"<>]+|\bmagnet:\?[^\s'"<>]+)"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let schemelessUserinfoURLRegex: NSRegularExpression? = {
    let pattern = #"(?i)(?:^|(?<=[\s(\[{"']))(?!mailto:)[^\s/@:'"<>]+:[^\s/@'"<>]+@[^\s'"<>]+"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let schemelessHostURLRegex: NSRegularExpression? = {
    let host =
      #"(?:(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}"#
      + #"|(?:\d{1,3}\.){3}\d{1,3}|localhost|\[[0-9a-fA-F:]+\])"#
    let pattern = #"(?<![A-Za-z0-9._~:/@-])"# + host + #"(?::\d{1,5})?/[^\s'"<>]+"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let schemelessPathRegex: NSRegularExpression? = {
    let pattern = #"(?<![A-Za-z0-9._~:/-])/(?:[^\s'"<>?#)]+)"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let authHeaderRegex: NSRegularExpression? = {
    let pattern = #"(?i)(\bauthorization\s*:\s*(?:(?:bearer|basic|token)\s+)?)([^\s,;\"']+)"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let bearerTokenRegex: NSRegularExpression? = {
    let pattern = #"(?i)(\b(?:bearer|basic)\s+)([A-Za-z0-9._~+/=-]{8,})"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  // In a transfer title, "Basic" can introduce an ordinary word. Explicit authorization
  // headers are always scrubbed first, even if the credential looks like a word.
  private static let transferTitleTokenRegex: NSRegularExpression? = {
    let basic = #"(?i:basic)\s+(?![A-Z]?[a-z]+(?:[\s.,:;!?()]|$))"#
    let pattern = #"(\b(?:(?i:bearer)\s+|\#(basic)))([A-Za-z0-9._~+/=-]{8,})"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  // Matches any character matched by ICU `.` (default options) except `\`.
  private static let nonBackslashSingleLineChar = #"[^\\\r\n\u000B\u000C\u0085\u2028\u2029]"#

  private static let jsonKeyValueRegex: NSRegularExpression? = {
    let pattern =
      #"(?i)(["'])([a-z0-9_-]+)\1(\s*:\s*)"#
      + #"(?:(["'])((?:\\.|(?!\4)"# + nonBackslashSingleLineChar + #")*)\4"#
      + #"|([A-Za-z0-9._~+/=-]+))"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let colonKeyValueRegex: NSRegularExpression? = {
    let pattern =
      #"(?:^|(?<=[\s(\[{"',;]))([a-zA-Z0-9_-]+)(\s*:\s*)"#
      + #"(?:(['"])((?:\\.|(?!\3)"# + nonBackslashSingleLineChar + #")+)\3"#
      + #"|([^\s"',);\]{}#]+))"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  // Handle grouped tracker credentials before colon and equals parsing splits the group.
  private static let groupedPasskeyRegex = try? NSRegularExpression(
    pattern: #"(?i)(\bpass[_-]?key[ \t]*[:=]?[ \t]*)(?:\([^\r\n)]*\)|\[[^\r\n\]]*\]|\{[^\r\n}]*\})"#
  )

  private static let spaceKeyValueRegex: NSRegularExpression? = {
    let pattern =
      #"(?:^|(?<=[\s(\[{"',;]))([a-zA-Z0-9_-]+)([ \t]+(?:[\(\[\{][ \t]*)?)"#
      + #"(?:(['"])((?:\\.|(?!\3)"# + nonBackslashSingleLineChar + #")+)\3"#
      + #"|([^\s"',);\]{}#:=]+))"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let keyValueRegex: NSRegularExpression? = {
    let pattern =
      #"(?i)((?:^|[?&\s,(;\[{:'"])(?:(?:set-)?cookie\s*=\s*)?([a-z0-9_-]+)\s*=\s*)"#
      + #"(?:(['"])((?:\\.|(?!\3)"# + nonBackslashSingleLineChar + #")*)\3"#
      + #"|([^&\s"',);\]{}#]+))"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let benignSecretStatusWords: Set<String> = [
    "invalid",
    "unknown",
    "missing",
    "expired",
    "disabled",
    "enabled",
    "required",
    "failed",
    "error",
    "denied",
    "rejected",
    "blocked",
    "banned",
    "unregistered",
    "unauthorized",
    "forbidden",
    "not",
    "none",
    "null",
    "nil",
    "empty",
    "true",
    "false",
    "ok",
    "valid",
    "redacted",
    "please",
    "check",
    "reset",
    "mismatch",
    "bearer",
    "basic",
  ]

  private static let uuidRegex: NSRegularExpression? = {
    let pattern = #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let hex16Regex: NSRegularExpression? = {
    let pattern = #"^[0-9a-fA-F]{16,}$"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let versionSegmentRegex: NSRegularExpression? = {
    let pattern = #"^v\d+$"#
    return try? NSRegularExpression(pattern: pattern)
  }()

  private static let magnetQueryValueAllowed: CharacterSet = {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return allowed
  }()

  /// Path slot identifying a segment position inside a feed item URL.
  struct FeedPathSlot: Hashable, Sendable {
    let origin: String
    let segmentCount: Int
    let index: Int
    let prevLiteral: String
  }

  /// Redacts passkeys, credentials, userinfo, and secret query/path segments in a tracker URL.
  public static func redactTrackerURL(_ rawURL: String) -> String {
    redactURL(rawURL, isKnownTrackerURL: true)
  }

  /// Redacts volatile credentials from an item identity URL while keeping non-secret path
  /// identifiers intact, reporting when redaction left no distinguishing component.
  static func redactURLPreservingItemIdentity(
    _ rawURL: String,
    invariantSlotTokens: [FeedPathSlot: String] = [:]
  ) -> (redacted: String, lostDistinguishingComponents: Bool) {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return (trimmed, false) }
    var redacted = redactURL(
      trimmed,
      isKnownTrackerURL: false,
      preserveItemIdentity: true
    )
    if !invariantSlotTokens.isEmpty {
      redacted = redactInvariantPathSlots(in: redacted, slotTokens: invariantSlotTokens)
    }
    let shouldInspect =
      redacted != trimmed
      || redacted.contains("://")
      || redacted.lowercased().hasPrefix("magnet:?")
      || redacted.range(of: "REDACTED", options: .caseInsensitive) != nil
    guard shouldInspect else { return (redacted, false) }
    return (redacted, !hasDistinguishingURLComponent(in: redacted))
  }

  /// Redacts embedded URLs and explicit credential key/value pairs in a free-form title
  /// without treating the whole title as a URL or scrubbing benign space-delimited words.
  static func redactTitlePreservingItemIdentity(_ title: String) -> String {
    guard !title.isEmpty, mayContainSensitiveTokens(title) else { return title }
    var result = redactEmbeddedURLs(in: title)
    result = redactSchemelessUserinfoURLs(in: result)
    result = redactSchemelessHostURLs(in: result)
    result = redactJSONKeyValuePairs(in: result)
    result = redactKeyValuePairs(in: result)
    return result
  }

  /// Identifies high-entropy path tokens that remain strictly invariant across multiple distinct
  /// items sharing the same URL template (indicating an unlabeled feed-wide path passkey).
  static func invariantHighEntropyPathSlots(in itemURLGroups: [[String]]) -> [FeedPathSlot: String]
  {
    struct SlotStats {
      var tokens: Set<String> = []
      var distinctURLs: Set<String> = []
      var itemIndices: Set<Int> = []
    }

    var statsBySlot: [FeedPathSlot: SlotStats] = [:]

    for (itemIndex, urls) in itemURLGroups.enumerated() {
      for rawURL in urls {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("://") else { continue }
        let redacted = redactURL(trimmed, isKnownTrackerURL: false, preserveItemIdentity: true)
        guard let components = URLComponents(string: redacted),
          let origin = normalizedOrigin(for: components),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
        else {
          continue
        }
        let segments = components.path.split(separator: "/").map(String.init)
        guard segments.count >= 2 else { continue }

        for index in segments.indices {
          let segment = segments[index]
          let lower = segment.lowercased()
          guard !isEndpointSegment(lower),
            !isTrackerPHPSegment(lower),
            !isBenignRoutingSegment(lower),
            !hasScriptExtension(lower),
            isHighEntropyToken(segment)
          else {
            continue
          }
          let prevLiteral = pathSlotPrevLiteral(segments: segments, index: index)
          let slot = FeedPathSlot(
            origin: origin,
            segmentCount: segments.count,
            index: index,
            prevLiteral: prevLiteral
          )
          var stats = statsBySlot[slot] ?? SlotStats()
          stats.tokens.insert(segment)
          stats.distinctURLs.insert(redacted)
          stats.itemIndices.insert(itemIndex)
          statsBySlot[slot] = stats
        }
      }
    }

    var result: [FeedPathSlot: String] = [:]
    for (slot, stats) in statsBySlot {
      if stats.tokens.count == 1,
        stats.distinctURLs.count >= 2,
        stats.itemIndices.count >= 2,
        let token = stats.tokens.first
      {
        result[slot] = token
      }
    }
    return result
  }

  /// Redacts a torrent source URL or fallback display name.
  ///
  /// Applies known-tracker redaction independently to each HTTP(S) URL line (including verbatim
  /// or percent-decoded source URLs containing whitespace, and URL-valued `magnet:` `dn=`
  /// parameters).
  static func redactTorrentSourceName(
    _ value: String, matchesSource: String? = nil, isTransferTitle: Bool = false
  ) -> String {
    let sourceCandidates = torrentSourceMatchCandidates(from: matchesSource)
    let segments = splitPreservingLineBreaks(value)
    guard !segments.isEmpty else { return value }

    var output = ""
    output.reserveCapacity(value.count)
    for (line, breakText) in segments {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      let lower = trimmed.lowercased()
      if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
        if !trimmed.contains(where: \.isWhitespace) || sourceCandidates.contains(trimmed) {
          output += redactTrackerURL(trimmed)
        } else {
          output += redactSensitiveText(line)
        }
      } else {
        output += redactSensitiveText(line, isTransferTitle: isTransferTitle)
      }
      output += breakText
    }
    return output
  }

  private static func torrentSourceMatchCandidates(from matchesSource: String?) -> Set<String> {
    guard let matchesSource, !matchesSource.isEmpty else { return [] }
    var candidates: Set<String> = []
    for (rawLine, _) in splitPreservingLineBreaks(matchesSource) {
      let trimmedLine = rawLine.trimmingCharacters(in: .whitespaces)
      guard !trimmedLine.isEmpty else { continue }
      candidates.insert(trimmedLine)
      if let decoded = trimmedLine.removingPercentEncoding {
        for (decodedLine, _) in splitPreservingLineBreaks(decoded) {
          let trimmedDecoded = decodedLine.trimmingCharacters(in: .whitespaces)
          if !trimmedDecoded.isEmpty {
            candidates.insert(trimmedDecoded)
          }
        }
      }
      if trimmedLine.lowercased().hasPrefix("magnet:?"),
        let rawDN = lastNonEmptyRawMagnetDN(in: trimmedLine),
        !rawDN.contains(where: \.isWhitespace),
        let decodedDN = rawDN.removingPercentEncoding
      {
        for (decodedLine, _) in splitPreservingLineBreaks(decodedDN) {
          let trimmedDecoded = decodedLine.trimmingCharacters(in: .whitespaces)
          if !trimmedDecoded.isEmpty {
            candidates.insert(trimmedDecoded)
          }
        }
      }
    }
    return candidates
  }

  private static func lastNonEmptyRawMagnetDN(in magnetURI: String) -> String? {
    guard let items = URLComponents(string: magnetURI)?.percentEncodedQueryItems else {
      return nil
    }
    var lastDN: String?
    for item in items where item.name.lowercased() == "dn" {
      if let value = item.value, !value.isEmpty {
        lastDN = value
      }
    }
    return lastDN
  }

  private static func splitPreservingLineBreaks(
    _ text: String
  ) -> [(line: String, breakText: String)] {
    var result: [(String, String)] = []
    var lineStart = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
      let ch = text[index]
      if ch == "\r\n" || ch == "\n" || ch == "\r" {
        result.append((String(text[lineStart..<index]), String(ch)))
        index = text.index(after: index)
        lineStart = index
      } else {
        index = text.index(after: index)
      }
    }
    if lineStart < text.endIndex {
      result.append((String(text[lineStart..<text.endIndex]), ""))
    }
    return result
  }

  /// Redacts embedded tracker URLs, userinfo, path passkeys, auth headers, and key=value secrets.
  public static func redactSensitiveText(_ text: String) -> String {
    redactSensitiveText(text, isTransferTitle: false)
  }

  private static func redactSensitiveText(_ text: String, isTransferTitle: Bool) -> String {
    guard !text.isEmpty else { return text }
    guard mayContainSensitiveTokens(text) else { return text }

    var result = redactEmbeddedURLs(in: text)
    result = redactSchemelessUserinfoURLs(in: result)
    result = redactSchemelessHostURLs(in: result)
    result = redactSchemelessPaths(in: result)
    result = replaceRegex(authHeaderRegex, in: result, template: "$1REDACTED")
    let tokens = isTransferTitle ? transferTitleTokenRegex ?? bearerTokenRegex : bearerTokenRegex
    result = replaceRegex(tokens, in: result, template: "$1REDACTED")
    result = replaceRegex(groupedPasskeyRegex, in: result, template: "$1REDACTED")
    result = redactJSONKeyValuePairs(in: result)
    result = redactColonKeyValuePairs(in: result)
    result = redactSpaceDelimitedSecrets(in: result)
    result = redactKeyValuePairs(in: result)
    return result
  }

  // Scan for URL delimiters, whitespace or opening brackets before applying regexes.
  private static func mayContainSensitiveTokens(_ text: String) -> Bool {
    var hasNonASCII = false
    for byte in text.utf8 {
      if byte == 0x28 || byte == 0x5B || byte == 0x7B { return true }
      if byte == 0x2F || byte == 0x3A || byte == 0x3D || byte == 0x40 || byte <= 0x20 {
        return true
      }
      if byte >= 0x80 {
        hasNonASCII = true
      }
    }
    if hasNonASCII {
      return text.unicodeScalars.contains { $0.properties.isWhitespace }
    }
    return false
  }

  // MARK: - URL Redaction

  private static func redactURL(
    _ input: String,
    isKnownTrackerURL: Bool,
    preserveItemIdentity: Bool = false,
    depth: Int = 0
  ) -> String {
    guard depth < 4 else { return input }
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return input }
    // Trailing whitespace can hide a final path passkey from the token checks.
    let rawURL = (isKnownTrackerURL || preserveItemIdentity) ? trimmed : input

    if rawURL.lowercased().hasPrefix("magnet:?") {
      return redactMagnetURI(rawURL)
    }

    if rawURL.contains("://"),
      var components = URLComponents(string: rawURL),
      components.host != nil
    {
      if components.password != nil {
        components.user = "REDACTED"
        components.password = "REDACTED"
      } else if components.user != nil {
        components.user = "REDACTED"
      }

      if !components.path.isEmpty {
        components.path = redactPath(components.path, isKnownTrackerURL: isKnownTrackerURL)
      }

      if let queryItems = components.queryItems, !queryItems.isEmpty {
        let isPurePTScheme = components.scheme?.lowercased() == "purept"
        components.queryItems = queryItems.map { item in
          if isSensitiveParamName(item.name) {
            return URLQueryItem(name: item.name, value: "REDACTED")
          }
          let lowerName = item.name.lowercased()
          if isPurePTScheme,
            lowerName == "url" || lowerName == "uri" || lowerName == "magnet",
            let value = item.value,
            !value.isEmpty
          {
            let redactedTarget = redactURL(
              value,
              isKnownTrackerURL: !preserveItemIdentity,
              preserveItemIdentity: preserveItemIdentity,
              depth: depth + 1
            )
            return URLQueryItem(name: item.name, value: redactedTarget)
          }
          return item
        }
      }

      if let fragment = components.fragment, !fragment.isEmpty {
        components.fragment = redactFragment(fragment, isKnownTrackerURL: isKnownTrackerURL)
      }

      if let rendered = components.string {
        return rendered
      }
    }

    return redactMalformedOrSchemelessURL(rawURL, isKnownTrackerURL: isKnownTrackerURL)
  }

  private static func redactMagnetURI(_ rawURI: String) -> String {
    let prefixCount = "magnet:?".count
    let prefix = String(rawURI.prefix(prefixCount))
    let rest = String(rawURI.dropFirst(prefixCount))

    let fragmentSplit = rest.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
    let queryPart = String(fragmentSplit[0])
    let fragmentPart = fragmentSplit.count > 1 ? String(fragmentSplit[1]) : nil

    let pairs = queryPart.split(separator: "&", omittingEmptySubsequences: false).map { segment in
      let rawSegment = String(segment)
      guard let eqIndex = rawSegment.firstIndex(of: "=") else {
        return rawSegment
      }
      let name = String(rawSegment[..<eqIndex])
      let value = String(rawSegment[rawSegment.index(after: eqIndex)...])
      let decodedName = name.removingPercentEncoding ?? name
      if isSensitiveParamName(decodedName) {
        return "\(name)=REDACTED"
      }
      if decodedName.lowercased() == "xt" {
        // Validate each topic separately. One valid hash does not validate other xt fields.
        return MagnetLinkParser.parse("magnet:?xt=\(value)") == nil
          ? "\(name)=REDACTED" : rawSegment
      }
      let lowerName = name.lowercased()
      if isMagnetURLParamName(lowerName) {
        let decoded = value.removingPercentEncoding ?? value
        let redactedTarget = redactURL(decoded, isKnownTrackerURL: true)
        let wasPercentEncoded = value.contains("%") && decoded != value
        if wasPercentEncoded,
          let reencoded = redactedTarget.addingPercentEncoding(
            withAllowedCharacters: magnetQueryValueAllowed
          )
        {
          return "\(name)=\(reencoded)"
        }
        return "\(name)=\(redactedTarget)"
      }
      if lowerName == "dn" {
        let decoded = value.removingPercentEncoding ?? value
        let redactedTarget = redactTorrentSourceName(
          decoded,
          matchesSource: rawURI,
          isTransferTitle: true
        )
        guard redactedTarget != decoded else { return rawSegment }
        let wasPercentEncoded = value.contains("%") && decoded != value
        if wasPercentEncoded,
          let reencoded = redactedTarget.addingPercentEncoding(
            withAllowedCharacters: magnetQueryValueAllowed
          )
        {
          return "\(name)=\(reencoded)"
        }
        return "\(name)=\(redactedTarget)"
      }
      let decoded = value.removingPercentEncoding ?? value
      let redactedTarget = redactSensitiveText(decoded)
      guard redactedTarget != decoded else { return rawSegment }
      let wasPercentEncoded = value.contains("%") && decoded != value
      if wasPercentEncoded,
        let reencoded = redactedTarget.addingPercentEncoding(
          withAllowedCharacters: magnetQueryValueAllowed
        )
      {
        return "\(name)=\(reencoded)"
      }
      return "\(name)=\(redactedTarget)"
    }

    var output = prefix + pairs.joined(separator: "&")
    if let fragmentPart {
      output += "#" + redactFragment(fragmentPart, isKnownTrackerURL: true)
    }
    return output
  }

  private static func isMagnetURLParamName(_ lowerName: String) -> Bool {
    let base: Substring
    if let dotIndex = lowerName.firstIndex(of: ".") {
      let suffix = lowerName[lowerName.index(after: dotIndex)...]
      guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else {
        return false
      }
      base = lowerName[..<dotIndex]
    } else {
      base = lowerName[...]
    }
    return base == "tr" || base == "ws" || base == "as" || base == "xs" || base == "mt"
  }

  private static func redactMalformedOrSchemelessURL(
    _ rawURL: String,
    isKnownTrackerURL: Bool
  ) -> String {
    let firstQuery = rawURL.firstIndex(of: "?")
    let firstFragment = rawURL.firstIndex(of: "#")

    let baseEnd: String.Index
    let queryPart: String?
    let fragmentPart: String?

    switch (firstQuery, firstFragment) {
    case (let q?, let f?) where q < f:
      baseEnd = q
      queryPart = String(rawURL[rawURL.index(after: q)..<f])
      fragmentPart = String(rawURL[rawURL.index(after: f)...])
    case (let q?, let f?):
      baseEnd = f
      queryPart = nil
      let afterF = rawURL.index(after: f)
      _ = q
      fragmentPart = String(rawURL[afterF...])
    case (let q?, nil):
      baseEnd = q
      queryPart = String(rawURL[rawURL.index(after: q)...])
      fragmentPart = nil
    case (nil, let f?):
      baseEnd = f
      queryPart = nil
      fragmentPart = String(rawURL[rawURL.index(after: f)...])
    case (nil, nil):
      baseEnd = rawURL.endIndex
      queryPart = nil
      fragmentPart = nil
    }

    let base = String(rawURL[..<baseEnd])
    var output = redactBaseAuthorityAndPath(base, isKnownTrackerURL: isKnownTrackerURL)
    if let queryPart {
      output += "?" + redactQueryString(queryPart)
    }
    if let fragmentPart {
      output += "#" + redactFragment(fragmentPart, isKnownTrackerURL: isKnownTrackerURL)
    }
    return output
  }

  private static func redactBaseAuthorityAndPath(
    _ base: String,
    isKnownTrackerURL: Bool
  ) -> String {
    if let schemeRange = base.range(of: "://") {
      let schemePrefix = String(base[..<schemeRange.upperBound])
      let remainder = base[schemeRange.upperBound...]
      let slashIndex = remainder.firstIndex(of: "/") ?? remainder.endIndex
      let authority = String(remainder[..<slashIndex])
      let path = String(remainder[slashIndex...])
      let redactedAuthority = redactUserinfoInAuthority(authority)
      let redactedPath = path.isEmpty ? "" : redactPath(path, isKnownTrackerURL: isKnownTrackerURL)
      return schemePrefix + redactedAuthority + redactedPath
    }

    if base.hasPrefix("/") {
      return redactPath(base, isKnownTrackerURL: isKnownTrackerURL)
    }

    let slashIndex = base.firstIndex(of: "/") ?? base.endIndex
    let firstPart = String(base[..<slashIndex])
    let path = String(base[slashIndex...])
    let redactedFirst = redactUserinfoInAuthority(firstPart)
    let redactedPath = path.isEmpty ? "" : redactPath(path, isKnownTrackerURL: isKnownTrackerURL)
    return redactedFirst + redactedPath
  }

  private static func redactUserinfoInAuthority(_ authority: String) -> String {
    guard let atIndex = authority.lastIndex(of: "@") else {
      return authority
    }
    let userinfo = authority[..<atIndex]
    let hostPart = authority[authority.index(after: atIndex)...]
    if userinfo.contains(":") {
      return "REDACTED:REDACTED@\(hostPart)"
    }
    return "REDACTED@\(hostPart)"
  }

  private static func redactQueryString(_ query: String) -> String {
    query.split(separator: "&", omittingEmptySubsequences: false).map { pair in
      let rawPair = String(pair)
      guard let eqIndex = rawPair.firstIndex(of: "=") else {
        return rawPair
      }
      let key = String(rawPair[..<eqIndex])
      if isSensitiveParamName(key) {
        return "\(key)=REDACTED"
      }
      return rawPair
    }.joined(separator: "&")
  }

  private static func redactFragment(_ fragment: String, isKnownTrackerURL: Bool) -> String {
    if let qIndex = fragment.firstIndex(of: "?") {
      let prefix = String(fragment[..<qIndex])
      let query = String(fragment[fragment.index(after: qIndex)...])
      let redactedPrefix =
        prefix.contains("/")
        ? redactPath(prefix, isKnownTrackerURL: isKnownTrackerURL) : prefix
      return "\(redactedPrefix)?\(redactQueryString(query))"
    }
    if fragment.contains("=") {
      return redactQueryString(fragment)
    }
    if fragment.contains("/") {
      return redactPath(fragment, isKnownTrackerURL: isKnownTrackerURL)
    }
    return fragment
  }

  // MARK: - Item Identity Checks

  private static func normalizedOrigin(for components: URLComponents) -> String? {
    guard let scheme = components.scheme?.lowercased(),
      let host = components.host?.lowercased(),
      !host.isEmpty
    else {
      return nil
    }
    let portSuffix = components.port.map { ":\($0)" } ?? ""
    return "\(scheme)://\(host)\(portSuffix)"
  }

  private static func pathSlotPrevLiteral(segments: [String], index: Int) -> String {
    guard index > 0 else { return "" }
    let prev = segments[index - 1]
    return isHighEntropyToken(prev) ? "*" : prev.lowercased()
  }

  private static func redactInvariantPathSlots(
    in url: String,
    slotTokens: [FeedPathSlot: String]
  ) -> String {
    guard url.contains("://"),
      var components = URLComponents(string: url),
      let origin = normalizedOrigin(for: components),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else {
      return url
    }
    var rawComponents = components.path.split(separator: "/", omittingEmptySubsequences: false)
      .map(String.init)
    let nonEmptyIndices = rawComponents.indices.filter { !rawComponents[$0].isEmpty }
    let segments = nonEmptyIndices.map { rawComponents[$0] }
    guard segments.count >= 2 else { return url }

    var didChange = false
    for index in segments.indices {
      let slot = FeedPathSlot(
        origin: origin,
        segmentCount: segments.count,
        index: index,
        prevLiteral: pathSlotPrevLiteral(segments: segments, index: index)
      )
      if slotTokens[slot] == segments[index] {
        rawComponents[nonEmptyIndices[index]] = "REDACTED"
        didChange = true
      }
    }
    guard didChange else { return url }
    components.path = rawComponents.joined(separator: "/")
    return components.string ?? url
  }

  private static func isPurePTNestedURLParam(_ lowerName: String) -> Bool {
    lowerName == "url" || lowerName == "uri" || lowerName == "magnet"
  }

  private static func hasDistinguishingURLComponent(in url: String, depth: Int = 0) -> Bool {
    guard depth < 4, !url.isEmpty else { return false }

    if url.lowercased().hasPrefix("magnet:?") {
      let rest = String(url.dropFirst("magnet:?".count))
      let fragmentSplit = rest.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
      let queryPart = String(fragmentSplit[0])
      if hasDistinguishingMagnetQuery(queryPart, depth: depth) {
        return true
      }
      if fragmentSplit.count > 1 {
        return hasDistinguishingFragment(String(fragmentSplit[1]))
      }
      return false
    }

    if url.contains("://"),
      let components = URLComponents(string: url),
      components.host != nil
    {
      let isPurePTScheme = components.scheme?.lowercased() == "purept"
      if !isPurePTScheme && hasDistinguishingPath(components.path) {
        return true
      }
      if let queryItems = components.queryItems,
        hasDistinguishingQueryItems(queryItems, isPurePTScheme: isPurePTScheme, depth: depth)
      {
        return true
      }
      if let fragment = components.fragment, hasDistinguishingFragment(fragment) {
        return true
      }
      return false
    }

    let firstQuery = url.firstIndex(of: "?")
    let firstFragment = url.firstIndex(of: "#")
    let baseEnd: String.Index
    let queryPart: String?
    let fragmentPart: String?

    switch (firstQuery, firstFragment) {
    case (let q?, let f?) where q < f:
      baseEnd = q
      queryPart = String(url[url.index(after: q)..<f])
      fragmentPart = String(url[url.index(after: f)...])
    case (_, let f?):
      baseEnd = f
      queryPart = nil
      fragmentPart = String(url[url.index(after: f)...])
    case (let q?, nil):
      baseEnd = q
      queryPart = String(url[url.index(after: q)...])
      fragmentPart = nil
    case (nil, nil):
      baseEnd = url.endIndex
      queryPart = nil
      fragmentPart = nil
    }

    let base = String(url[..<baseEnd])
    let isPurePTScheme = base.lowercased().hasPrefix("purept://")
    let path: String
    if let schemeRange = base.range(of: "://") {
      let remainder = base[schemeRange.upperBound...]
      path = remainder.firstIndex(of: "/").map { String(remainder[$0...]) } ?? ""
    } else if base.hasPrefix("/") {
      path = base
    } else {
      path = base.firstIndex(of: "/").map { String(base[$0...]) } ?? ""
    }

    if !isPurePTScheme && hasDistinguishingPath(path) {
      return true
    }
    if let queryPart,
      hasDistinguishingQueryString(queryPart, isPurePTScheme: isPurePTScheme, depth: depth)
    {
      return true
    }
    if let fragmentPart, hasDistinguishingFragment(fragmentPart) {
      return true
    }
    return false
  }

  private static func hasDistinguishingPath(_ path: String) -> Bool {
    path.split(separator: "/").contains { rawSegment in
      let lower = rawSegment.lowercased()
      return lower != "redacted"
        && !explicitSecretPathLabels.contains(lower)
        && !isEndpointSegment(lower)
        && !isTrackerPHPSegment(lower)
        && !isBenignRoutingSegment(lower)
        && !genericIdentityPathSegments.contains(lower)
        && !hasScriptExtension(lower)
    }
  }

  private static func hasDistinguishingQueryItems(
    _ items: [URLQueryItem],
    isPurePTScheme: Bool,
    depth: Int
  ) -> Bool {
    items.contains { item in
      guard !isSensitiveParamName(item.name),
        let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
        !value.isEmpty,
        value.caseInsensitiveCompare("REDACTED") != .orderedSame
      else {
        return false
      }
      if isPurePTScheme {
        guard isPurePTNestedURLParam(item.name.lowercased()) else { return false }
        return hasDistinguishingURLComponent(in: value, depth: depth + 1)
      }
      return true
    }
  }

  private static func hasDistinguishingQueryString(
    _ query: String,
    isPurePTScheme: Bool = false,
    depth: Int = 0
  ) -> Bool {
    query.split(separator: "&", omittingEmptySubsequences: false).contains { pair in
      let rawPair = String(pair)
      guard let eqIndex = rawPair.firstIndex(of: "=") else {
        return false
      }
      let key = String(rawPair[..<eqIndex])
      let rawValue = String(rawPair[rawPair.index(after: eqIndex)...])
      let value = (rawValue.removingPercentEncoding ?? rawValue)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !isSensitiveParamName(key),
        !value.isEmpty,
        value.caseInsensitiveCompare("REDACTED") != .orderedSame
      else {
        return false
      }
      if isPurePTScheme {
        guard isPurePTNestedURLParam(key.lowercased()) else { return false }
        return hasDistinguishingURLComponent(in: value, depth: depth + 1)
      }
      return true
    }
  }

  private static func hasDistinguishingMagnetQuery(_ query: String, depth: Int) -> Bool {
    query.split(separator: "&", omittingEmptySubsequences: false).contains { pair in
      let rawPair = String(pair)
      guard let eqIndex = rawPair.firstIndex(of: "=") else {
        return false
      }
      let key = String(rawPair[..<eqIndex])
      let rawValue = String(rawPair[rawPair.index(after: eqIndex)...])
      let decoded = (rawValue.removingPercentEncoding ?? rawValue)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !decoded.isEmpty,
        !isSensitiveParamName(key),
        decoded.caseInsensitiveCompare("REDACTED") != .orderedSame
      else {
        return false
      }
      if isMagnetURLParamName(key.lowercased()) {
        return hasDistinguishingURLComponent(in: decoded, depth: depth + 1)
      }
      return true
    }
  }

  private static func hasDistinguishingFragment(_ fragment: String) -> Bool {
    let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if let qIndex = trimmed.firstIndex(of: "?") {
      let prefix = String(trimmed[..<qIndex])
      let query = String(trimmed[trimmed.index(after: qIndex)...])
      return (prefix.contains("/") && hasDistinguishingPath(prefix))
        || hasDistinguishingQueryString(query)
    }
    if trimmed.contains("=") {
      return hasDistinguishingQueryString(trimmed)
    }
    if trimmed.contains("/") {
      return hasDistinguishingPath(trimmed)
    }
    let lower = trimmed.lowercased()
    return lower != "redacted"
      && !explicitSecretPathLabels.contains(lower)
      && !isEndpointSegment(lower)
      && !isTrackerPHPSegment(lower)
      && !isBenignRoutingSegment(lower)
      && !genericIdentityPathSegments.contains(lower)
  }

  // MARK: - Path Redaction

  /// Redacts passkey-like segments inside a URL path.
  public static func redactPath(_ path: String, isKnownTrackerURL: Bool) -> String {
    guard !path.isEmpty, path.contains("/") else { return path }

    var rawComponents = path.split(separator: "/", omittingEmptySubsequences: false).map(
      String.init)
    let nonEmptyIndices = rawComponents.indices.filter { !rawComponents[$0].isEmpty }
    guard !nonEmptyIndices.isEmpty else { return path }

    let segments = nonEmptyIndices.map { rawComponents[$0] }
    var shouldRedact = Array(repeating: false, count: segments.count)

    for index in segments.indices {
      let segment = segments[index]
      let lower = segment.lowercased()

      // Rule 1: Segment immediately following an explicit secret label (e.g., /passkey/<token>).
      if index > 0 {
        let previous = segments[index - 1]
        let prevLower = (previous.removingPercentEncoding ?? previous).lowercased()
        if explicitSecretPathLabels.contains(prevLower) && !isEndpointSegment(lower) {
          shouldRedact[index] = true
          continue
        }
      }

      // Skip redacting endpoints, benign routing words, and script files themselves.
      if isEndpointSegment(lower) || isTrackerPHPSegment(lower) || isBenignRoutingSegment(lower)
        || hasScriptExtension(lower)
      {
        continue
      }

      // Rule 2: Any non-benign segment after /announce/, /scrape/, or /tracker.php/
      let hasPrecedingEndpoint = (0..<index).contains {
        let prev = segments[$0].lowercased()
        return isEndpointSegment(prev) || isTrackerPHPSegment(prev)
      }
      if hasPrecedingEndpoint {
        shouldRedact[index] = true
        continue
      }

      // Rule 3: Segment immediately before /announce, /scrape, or /tracker.php (Gazelle, MAM,
      // etc.).
      if index + 1 < segments.count {
        let nextLower = segments[index + 1].lowercased()
        if isEndpointSegment(nextLower) || isTrackerPHPSegment(nextLower) {
          if segment.count >= 8
            || segment.unicodeScalars.contains(where: CharacterSet.decimalDigits.contains)
          {
            shouldRedact[index] = true
            continue
          }
        }
      }

      // Rule 4: Earlier high-entropy token segment preceding an endpoint or /tracker.php, or any
      // high-entropy segment in a known tracker URL.
      let hasFollowingEndpoint = ((index + 1)..<segments.count).contains {
        let next = segments[$0].lowercased()
        return isEndpointSegment(next) || isTrackerPHPSegment(next)
      }
      if (hasFollowingEndpoint || isKnownTrackerURL) && isHighEntropyToken(segment) {
        shouldRedact[index] = true
      }
    }

    for (segIdx, compIdx) in nonEmptyIndices.enumerated() where shouldRedact[segIdx] {
      rawComponents[compIdx] = "REDACTED"
    }
    return rawComponents.joined(separator: "/")
  }

  // MARK: - Free-Text Redaction Helpers

  private static func redactEmbeddedURLs(in text: String) -> String {
    redactMatchedURLs(in: text, using: urlMatchRegex)
  }

  private static func redactSchemelessUserinfoURLs(in text: String) -> String {
    redactMatchedURLs(in: text, using: schemelessUserinfoURLRegex)
  }

  private static func redactSchemelessHostURLs(in text: String) -> String {
    redactMatchedURLs(in: text, using: schemelessHostURLRegex)
  }

  private static let trackerPasskeyRegex = try? NSRegularExpression(
    pattern: #"(?i)(\bpass[_-]?key(?:\s+is\b)?[\s:：=]+)([a-z0-9_+/-]{12,})"#
  )

  /// Tracker messages can embed download URLs whose path contains a private key.
  static func redactTrackerMessage(_ message: String) -> String {
    var result = message.trimmingCharacters(in: .whitespacesAndNewlines)
    for regex in [urlMatchRegex, schemelessUserinfoURLRegex, schemelessHostURLRegex] {
      result = redactMatchedURLs(in: result, using: regex, isKnownTrackerURL: true)
    }
    if let regex = trackerPasskeyRegex {
      let range = NSRange(result.startIndex..., in: result)
      for match in regex.matches(in: result, range: range).reversed() {
        guard let token = Range(match.range(at: 2), in: result) else { continue }
        if benignSecretStatusWords.contains(result[token].lowercased()),
          let prefix = Range(match.range(at: 1), in: result),
          !result[prefix].contains(where: { ":：=".contains($0) })
        {
          continue
        }
        result.replaceSubrange(token, with: "REDACTED")
      }
    }
    return redactSensitiveText(redactSchemelessPaths(in: result, isKnownTrackerURL: true))
  }

  private static func redactMatchedURLs(
    in text: String,
    using regex: NSRegularExpression?,
    isKnownTrackerURL: Bool = false
  ) -> String {
    guard let regex else { return text }
    let nsText = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
    guard !matches.isEmpty else { return text }

    var output = text
    for match in matches.reversed() {
      guard let range = Range(match.range, in: output) else { continue }
      let rawCandidate = String(output[range])
      let (urlPart, trailing) = splitTrailingPunctuation(rawCandidate)
      let redacted = redactURL(urlPart, isKnownTrackerURL: isKnownTrackerURL) + trailing
      if redacted != rawCandidate {
        output.replaceSubrange(range, with: redacted)
      }
    }
    return output
  }

  private static func redactSchemelessPaths(in text: String, isKnownTrackerURL: Bool = false)
    -> String
  {
    guard let regex = schemelessPathRegex else { return text }
    let nsText = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
    guard !matches.isEmpty else { return text }

    var output = text
    for match in matches.reversed() {
      guard let range = Range(match.range, in: output) else { continue }
      let rawPath = String(output[range])
      let (pathPart, trailing) = splitTrailingPunctuation(rawPath)
      let redacted = redactPath(pathPart, isKnownTrackerURL: isKnownTrackerURL) + trailing
      if redacted != rawPath {
        output.replaceSubrange(range, with: redacted)
      }
    }
    return output
  }

  private static func redactJSONKeyValuePairs(in text: String) -> String {
    guard let regex = jsonKeyValueRegex else { return text }
    let nsText = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
    guard !matches.isEmpty else { return text }

    var output = text
    for match in matches.reversed() {
      guard match.numberOfRanges >= 7,
        let keyQuoteRange = Range(match.range(at: 1), in: output),
        let keyRange = Range(match.range(at: 2), in: output),
        let sepRange = Range(match.range(at: 3), in: output),
        let fullRange = Range(match.range, in: output)
      else {
        continue
      }
      let key = String(output[keyRange])
      guard isSensitiveParamName(key) else { continue }
      let keyQuote = String(output[keyQuoteRange])
      let sep = String(output[sepRange])

      if let valQuoteRange = Range(match.range(at: 4), in: output),
        let valRange = Range(match.range(at: 5), in: output)
      {
        let value = String(output[valRange])
        guard !value.isEmpty, value.caseInsensitiveCompare("REDACTED") != .orderedSame else {
          continue
        }
        let valQuote = String(output[valQuoteRange])
        output.replaceSubrange(
          fullRange,
          with: "\(keyQuote)\(key)\(keyQuote)\(sep)\(valQuote)REDACTED\(valQuote)"
        )
      } else if let unquotedRange = Range(match.range(at: 6), in: output) {
        let value = String(output[unquotedRange])
        let lower = value.lowercased()
        guard lower != "null", lower != "true", lower != "false", lower != "redacted" else {
          continue
        }
        output.replaceSubrange(
          fullRange,
          with: "\(keyQuote)\(key)\(keyQuote)\(sep)REDACTED"
        )
      }
    }
    return output
  }

  private static func redactColonKeyValuePairs(in text: String) -> String {
    guard let regex = colonKeyValueRegex else { return text }
    let nsText = text as NSString
    var matches: [NSTextCheckingResult] = []
    var searchLocation = 0
    while searchLocation < nsText.length {
      let searchRange = NSRange(location: searchLocation, length: nsText.length - searchLocation)
      guard let match = regex.firstMatch(in: text, range: searchRange) else { break }
      if match.numberOfRanges >= 6,
        let keyRange = Range(match.range(at: 1), in: text),
        isSensitiveParamName(String(text[keyRange]))
      {
        matches.append(match)
        searchLocation = max(match.range.upperBound, searchLocation + 1)
      } else {
        searchLocation = max(match.range(at: 1).upperBound, searchLocation + 1)
      }
    }
    guard !matches.isEmpty else { return text }

    var output = text
    for match in matches.reversed() {
      guard match.numberOfRanges >= 6,
        let keyRange = Range(match.range(at: 1), in: output),
        let sepRange = Range(match.range(at: 2), in: output),
        let fullRange = Range(match.range, in: output)
      else {
        continue
      }
      let key = String(output[keyRange])
      let sep = String(output[sepRange])

      if let quoteRange = Range(match.range(at: 3), in: output),
        let valRange = Range(match.range(at: 4), in: output)
      {
        let value = String(output[valRange])
        guard value.caseInsensitiveCompare("REDACTED") != .orderedSame else { continue }
        let quote = String(output[quoteRange])
        output.replaceSubrange(fullRange, with: "\(key)\(sep)\(quote)REDACTED\(quote)")
      } else if let valRange = Range(match.range(at: 5), in: output) {
        let value = String(output[valRange])
        let lower = value.lowercased()
        guard lower != "redacted", !benignSecretStatusWords.contains(lower) else { continue }
        output.replaceSubrange(fullRange, with: "\(key)\(sep)REDACTED")
      }
    }
    return output
  }

  private static func redactSpaceDelimitedSecrets(in text: String) -> String {
    guard let regex = spaceKeyValueRegex else { return text }
    let nsText = text as NSString
    var matches: [NSTextCheckingResult] = []
    var searchLocation = 0
    while searchLocation < nsText.length {
      let searchRange = NSRange(location: searchLocation, length: nsText.length - searchLocation)
      guard let match = regex.firstMatch(in: text, range: searchRange) else { break }
      if match.numberOfRanges >= 6,
        let keyRange = Range(match.range(at: 1), in: text),
        isSensitiveParamName(String(text[keyRange]))
      {
        // A rejected value can itself be a key, as in "passkey ( token ... )".
        if let valueRange = Range(match.range(at: 5), in: text),
          !isLikelySpaceDelimitedSecretToken(String(text[valueRange]))
        {
          searchLocation = match.range(at: 1).upperBound
          continue
        }
        matches.append(match)
        searchLocation = max(match.range.upperBound, searchLocation + 1)
      } else {
        searchLocation = max(match.range(at: 1).upperBound, searchLocation + 1)
      }
    }
    guard !matches.isEmpty else { return text }

    var output = text
    for match in matches.reversed() {
      guard match.numberOfRanges >= 6,
        let keyRange = Range(match.range(at: 1), in: output),
        let sepRange = Range(match.range(at: 2), in: output),
        let fullRange = Range(match.range, in: output)
      else {
        continue
      }
      let key = String(output[keyRange])
      let sep = String(output[sepRange])

      if let quoteRange = Range(match.range(at: 3), in: output),
        let valRange = Range(match.range(at: 4), in: output)
      {
        let value = String(output[valRange])
        let lower = value.lowercased()
        guard !value.isEmpty, lower != "redacted", !benignSecretStatusWords.contains(lower) else {
          continue
        }
        let quote = String(output[quoteRange])
        output.replaceSubrange(fullRange, with: "\(key)\(sep)\(quote)REDACTED\(quote)")
      } else {
        output.replaceSubrange(fullRange, with: "\(key)\(sep)REDACTED")
      }
    }
    return output
  }

  private static func redactKeyValuePairs(in text: String) -> String {
    guard let regex = keyValueRegex else { return text }
    let nsText = text as NSString
    var matches: [NSTextCheckingResult] = []
    var searchLocation = 0
    while searchLocation < nsText.length {
      let searchRange = NSRange(location: searchLocation, length: nsText.length - searchLocation)
      guard let match = regex.firstMatch(in: text, range: searchRange) else { break }
      let keyRange = match.range(at: 2)
      if isSensitiveParamName(nsText.substring(with: keyRange)) {
        matches.append(match)
        searchLocation = match.range.upperBound
      } else {
        // A quoted value can itself contain credentials, such as a Cookie header.
        searchLocation = keyRange.upperBound
      }
    }
    guard !matches.isEmpty else { return text }

    var output = text
    for match in matches.reversed() {
      guard match.numberOfRanges >= 6,
        let prefixRange = Range(match.range(at: 1), in: output),
        let fullRange = Range(match.range, in: output)
      else {
        continue
      }
      let prefix = String(output[prefixRange])

      if let quoteRange = Range(match.range(at: 3), in: output),
        let valRange = Range(match.range(at: 4), in: output)
      {
        let value = String(output[valRange])
        guard !value.isEmpty, value.caseInsensitiveCompare("REDACTED") != .orderedSame else {
          continue
        }
        let quote = String(output[quoteRange])
        output.replaceSubrange(fullRange, with: "\(prefix)\(quote)REDACTED\(quote)")
      } else if let valRange = Range(match.range(at: 5), in: output) {
        let value = String(output[valRange])
        guard value.caseInsensitiveCompare("REDACTED") != .orderedSame else { continue }
        output.replaceSubrange(fullRange, with: "\(prefix)REDACTED")
      }
    }
    return output
  }

  private static func replaceRegex(
    _ regex: NSRegularExpression?,
    in text: String,
    template: String
  ) -> String {
    guard let regex else { return text }
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.stringByReplacingMatches(
      in: text,
      options: [],
      range: fullRange,
      withTemplate: template
    )
  }

  private static func splitTrailingPunctuation(_ candidate: String) -> (String, String) {
    var core = candidate
    var trailing = ""
    let simplePunctuation: Set<Character> = [".", ",", ";", ":", "!", "?"]

    while let last = core.last {
      if simplePunctuation.contains(last) {
        trailing.insert(core.removeLast(), at: trailing.startIndex)
        continue
      }
      if last == ")" && core.filter({ $0 == ")" }).count > core.filter({ $0 == "(" }).count {
        trailing.insert(core.removeLast(), at: trailing.startIndex)
        continue
      }
      if last == "]" && core.filter({ $0 == "]" }).count > core.filter({ $0 == "[" }).count {
        trailing.insert(core.removeLast(), at: trailing.startIndex)
        continue
      }
      if last == "}" && core.filter({ $0 == "}" }).count > core.filter({ $0 == "{" }).count {
        trailing.insert(core.removeLast(), at: trailing.startIndex)
        continue
      }
      break
    }

    return (core, trailing)
  }

  // MARK: - Classification Helpers

  static func isSensitiveParamName(_ name: String) -> Bool {
    let lower = name.lowercased()
    guard !lower.isEmpty else { return false }

    if compoundSensitiveStems.contains(where: { lower.contains($0) }) {
      return true
    }

    let parts = lower.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
    return parts.contains { delimitedSensitiveKeys.contains($0) }
  }

  private static func isEndpointSegment(_ lowerSegment: String) -> Bool {
    lowerSegment == "announce" || lowerSegment == "scrape" || lowerSegment.hasPrefix("announce.")
      || lowerSegment.hasPrefix("scrape.")
  }

  private static func isTrackerPHPSegment(_ lowerSegment: String) -> Bool {
    lowerSegment == "tracker.php"
  }

  private static func isBenignRoutingSegment(_ lowerSegment: String) -> Bool {
    if benignRoutingWords.contains(lowerSegment) {
      return true
    }
    return matchesFull(versionSegmentRegex, text: lowerSegment)
  }

  private static func hasScriptExtension(_ lowerSegment: String) -> Bool {
    scriptExtensions.contains { lowerSegment.hasSuffix($0) }
  }

  private static func isLikelySpaceDelimitedSecretToken(_ value: String) -> Bool {
    let lower = value.lowercased()
    guard !value.isEmpty, lower != "redacted", !benignSecretStatusWords.contains(lower) else {
      return false
    }
    if isHighEntropyToken(value) {
      return true
    }

    var allDigits = true
    var hasDigit = false
    var hasUpper = false
    var hasLower = false
    var hasTokenPunct = false
    let tokenPunct: Set<Unicode.Scalar> = ["_", "-", "+", "/", "=", "."]

    for scalar in value.unicodeScalars {
      if CharacterSet.decimalDigits.contains(scalar) {
        hasDigit = true
      } else {
        allDigits = false
        if scalar.value >= 65 && scalar.value <= 90 {
          hasUpper = true
        } else if scalar.value >= 97 && scalar.value <= 122 {
          hasLower = true
        } else if tokenPunct.contains(scalar) {
          hasTokenPunct = true
        } else {
          return false
        }
      }
    }

    if allDigits && value.count >= 4 {
      return true
    }
    if value.count >= 6 && hasDigit {
      return true
    }
    return value.count >= 12 && ((hasUpper && hasLower) || hasTokenPunct)
  }

  private static func isHighEntropyToken(_ segment: String) -> Bool {
    if matchesFull(uuidRegex, text: segment) || matchesFull(hex16Regex, text: segment) {
      return true
    }
    guard segment.count >= 16, !segment.contains(".") else { return false }

    var hasLetter = false
    var hasDigit = false
    for scalar in segment.unicodeScalars {
      if CharacterSet.decimalDigits.contains(scalar) {
        hasDigit = true
      } else if (scalar.value >= 65 && scalar.value <= 90)
        || (scalar.value >= 97 && scalar.value <= 122)
      {
        hasLetter = true
      } else if scalar != "_" && scalar != "-" {
        return false
      }
    }
    return hasLetter && hasDigit
  }

  private static func matchesFull(_ regex: NSRegularExpression?, text: String) -> Bool {
    guard let regex else { return false }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, range: range) != nil
  }
}
