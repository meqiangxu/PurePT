import Foundation

/// Errors thrown while parsing an RSS or Atom XML feed document.
public enum RSSFeedParserError: LocalizedError, Equatable, Sendable {
  /// Feed response body was empty.
  case emptyData
  /// Feed XML document exceeded `maxBytes`.
  case feedTooLarge(maxBytes: Int)
  /// XML parser reported malformed syntax.
  case invalidXML(String)
  /// Root element was neither RSS nor Atom.
  case unsupportedFormat

  /// Localized human-readable error message.
  public var errorDescription: String? {
    switch self {
    case .emptyData:
      return L10n.string("The RSS feed response was empty.")
    case .feedTooLarge(let maxBytes):
      return L10n.format(
        "The RSS feed exceeded the maximum allowed size (%@).",
        Formatters.bytes(Int64(maxBytes))
      )
    case .invalidXML(let detail):
      return L10n.format(
        "The RSS feed contains invalid XML: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .unsupportedFormat:
      return L10n.string("The response is not a recognized RSS or Atom feed.")
    }
  }
}

/// Bounded XML parser extracting items from RSS 2.0, RDF, and Atom feeds.
public enum RSSFeedParser {
  /// Default maximum accepted feed XML payload size (10 MiB).
  public static let maxFeedBytes: Int = 10 * 1024 * 1024
  /// Default maximum number of feed items parsed from one document.
  public static let maxItems: Int = 1000

  /// Parses an RSS or Atom feed XML payload into an `RSSParsedFeed`.
  public static func parse(
    data: Data,
    maxBytes: Int = maxFeedBytes,
    maxItems: Int = maxItems
  ) throws -> RSSParsedFeed {
    guard !data.isEmpty else {
      throw RSSFeedParserError.emptyData
    }
    let safeMaxBytes = max(1, maxBytes)
    guard data.count <= safeMaxBytes else {
      throw RSSFeedParserError.feedTooLarge(maxBytes: safeMaxBytes)
    }

    let delegate = XMLFeedDelegate(maxItems: max(1, maxItems))
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = false
    parser.shouldReportNamespacePrefixes = false
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate

    let success = parser.parse()
    if !success && !delegate.didReachItemLimit {
      if let parserError = parser.parserError {
        throw RSSFeedParserError.invalidXML(parserError.localizedDescription)
      }
      throw RSSFeedParserError.invalidXML("Unknown XML parsing error")
    }

    guard delegate.didRecognizeFeedRoot else {
      throw RSSFeedParserError.unsupportedFormat
    }

    return RSSParsedFeed(title: delegate.feedTitle, items: delegate.finalizeItems())
  }

  /// Parses ISO-8601 or RFC 2822 publication timestamps commonly emitted by RSS feeds.
  public static func parseRSSDate(_ raw: String) -> Date? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return RSSDateFormatterCache.shared.parse(trimmed)
  }

  fileprivate static let rfc2822DateFormats: [String] = [
    "EEE, dd MMM yyyy HH:mm:ss Z",
    "EEE, d MMM yyyy HH:mm:ss Z",
    "EEE, dd MMM yyyy HH:mm:ss zzz",
    "EEE, d MMM yyyy HH:mm:ss zzz",
    "dd MMM yyyy HH:mm:ss Z",
    "d MMM yyyy HH:mm:ss Z",
    "EEE, dd MMM yyyy HH:mm Z",
    "yyyy-MM-dd HH:mm:ss Z",
    "yyyy-MM-dd HH:mm:ss",
  ]
}

private final class RSSDateFormatterCache: @unchecked Sendable {
  static let shared = RSSDateFormatterCache()

  private let lock = NSLock()
  private let isoWithFractional: ISO8601DateFormatter
  private let isoStandard: ISO8601DateFormatter
  private let rfc2822Formatters: [DateFormatter]

  private init() {
    let withFractional = ISO8601DateFormatter()
    withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    self.isoWithFractional = withFractional

    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    self.isoStandard = standard

    let posixLocale = Locale(identifier: "en_US_POSIX")
    let gmtZone = TimeZone(secondsFromGMT: 0)
    self.rfc2822Formatters = RSSFeedParser.rfc2822DateFormats.map { format in
      let formatter = DateFormatter()
      formatter.locale = posixLocale
      formatter.timeZone = gmtZone
      formatter.dateFormat = format
      return formatter
    }
  }

  func parse(_ trimmed: String) -> Date? {
    lock.withLock {
      if let date = isoWithFractional.date(from: trimmed) {
        return date
      }
      if let date = isoStandard.date(from: trimmed) {
        return date
      }
      for formatter in rfc2822Formatters {
        if let date = formatter.date(from: trimmed) {
          return date
        }
      }
      return nil
    }
  }
}

private final class XMLFeedDelegate: NSObject, XMLParserDelegate {
  private enum FeedFlavor {
    case rss
    case atom
  }

  private struct DraftItem {
    var title: String = ""
    var guid: String?
    var link: String?
    var bittorrentEnclosureURL: String?
    var anyEnclosureURL: String?
    var atomEnclosureURL: String?
    var magnetURI: String?
    var enclosureLength: Int64?
    var torrentContentLength: Int64?
    var torznabSize: Int64?
    var publishedAt: Date?
    var categories: [String] = []
  }

  let maxItems: Int
  var didRecognizeFeedRoot = false
  var didReachItemLimit = false
  var feedTitle: String?
  private var draftItems: [DraftItem] = []

  private var flavor: FeedFlavor?
  private var elementStack: [String] = []
  private var currentText = ""
  private var inChannel = false
  private var currentItem: DraftItem?

  init(maxItems: Int) {
    self.maxItems = maxItems
  }

  func parser(
    _ parser: XMLParser,
    didStartElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?,
    attributes attributeDict: [String: String]
  ) {
    let lower = elementName.lowercased()
    elementStack.append(lower)
    currentText = ""

    if elementStack.count == 1 {
      if lower == "rss" || lower == "rdf:rdf" {
        flavor = .rss
        didRecognizeFeedRoot = true
      } else if lower == "feed" {
        flavor = .atom
        didRecognizeFeedRoot = true
      }
      return
    }

    guard didRecognizeFeedRoot else { return }

    switch flavor {
    case .rss:
      if lower == "channel" {
        inChannel = true
      } else if lower == "item", currentItem == nil, draftItems.count < maxItems {
        currentItem = DraftItem()
      } else if var item = currentItem {
        handleRSSStartAttribute(lower: lower, attributes: attributeDict, item: &item)
        currentItem = item
      }

    case .atom:
      if lower == "entry", currentItem == nil, draftItems.count < maxItems {
        currentItem = DraftItem()
      } else if var item = currentItem, lower == "link" {
        handleAtomLinkAttribute(attributes: attributeDict, item: &item)
        currentItem = item
      } else if var item = currentItem, lower == "category" {
        if let term = attributeDict["term"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          !term.isEmpty
        {
          item.categories.append(term)
          currentItem = item
        }
      }

    case .none:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    currentText.append(string)
  }

  func parser(_ parser: XMLParser, foundCDATA cdataBlock: Data) {
    if let text = String(data: cdataBlock, encoding: .utf8) {
      currentText.append(text)
    }
  }

  func parser(
    _ parser: XMLParser,
    didEndElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    let lower = elementName.lowercased()
    let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

    if let flavor {
      switch flavor {
      case .rss:
        if lower == "item", let finished = currentItem {
          draftItems.append(finished)
          currentItem = nil
          if draftItems.count >= maxItems {
            didReachItemLimit = true
            parser.abortParsing()
          }
        } else if var item = currentItem {
          handleRSSEndElement(lower: lower, text: trimmed, item: &item)
          currentItem = item
        } else if lower == "title", inChannel, elementStack.dropLast().last == "channel",
          feedTitle == nil, !trimmed.isEmpty
        {
          feedTitle = trimmed
        } else if lower == "channel" {
          inChannel = false
        }

      case .atom:
        if lower == "entry", let finished = currentItem {
          draftItems.append(finished)
          currentItem = nil
          if draftItems.count >= maxItems {
            didReachItemLimit = true
            parser.abortParsing()
          }
        } else if var item = currentItem {
          handleAtomEndElement(lower: lower, text: trimmed, item: &item)
          currentItem = item
        } else if lower == "title", elementStack.dropLast().last == "feed",
          feedTitle == nil, !trimmed.isEmpty
        {
          feedTitle = trimmed
        }
      }
    }

    currentText = ""
    if !elementStack.isEmpty {
      elementStack.removeLast()
    }
  }

  private func handleRSSStartAttribute(
    lower: String,
    attributes: [String: String],
    item: inout DraftItem
  ) {
    if lower == "enclosure" {
      if let rawURL = attributes["url"], let safeURL = normalizedAllowedURL(rawURL) {
        let type = (attributes["type"] ?? "").lowercased()
        if type.contains("bittorrent") || safeURL.lowercased().hasSuffix(".torrent") {
          if item.bittorrentEnclosureURL == nil {
            item.bittorrentEnclosureURL = safeURL
          }
        } else if item.anyEnclosureURL == nil {
          item.anyEnclosureURL = safeURL
        }
      }
      if item.enclosureLength == nil, let rawLength = attributes["length"],
        let parsed = parsePositiveByteLength(rawLength)
      {
        item.enclosureLength = parsed
      }
    } else if lower == "torznab:attr" || lower == "newznab:attr" {
      let attrName = (attributes["name"] ?? "").lowercased()
      if attrName == "size", item.torznabSize == nil,
        let rawValue = attributes["value"],
        let parsed = parsePositiveByteLength(rawValue)
      {
        item.torznabSize = parsed
      }
    }
  }

  private func handleAtomLinkAttribute(attributes: [String: String], item: inout DraftItem) {
    guard let href = attributes["href"], let safeURL = normalizedAllowedURL(href) else {
      return
    }
    let rel = (attributes["rel"] ?? "alternate").lowercased()
    let type = (attributes["type"] ?? "").lowercased()

    if rel == "enclosure" {
      if type.contains("bittorrent") || safeURL.lowercased().hasSuffix(".torrent") {
        if item.bittorrentEnclosureURL == nil {
          item.bittorrentEnclosureURL = safeURL
        }
      } else if item.atomEnclosureURL == nil {
        item.atomEnclosureURL = safeURL
      }
      if item.enclosureLength == nil, let rawLength = attributes["length"],
        let parsed = parsePositiveByteLength(rawLength)
      {
        item.enclosureLength = parsed
      }
    } else if rel == "alternate" && item.link == nil {
      item.link = safeURL
    }
  }

  private func handleRSSEndElement(lower: String, text: String, item: inout DraftItem) {
    guard !text.isEmpty else { return }
    switch lower {
    case "title":
      if item.title.isEmpty { item.title = text }
    case "guid":
      if item.guid == nil { item.guid = text }
    case "link":
      if item.link == nil, let safeURL = normalizedAllowedURL(text) {
        item.link = safeURL
      }
    case "pubdate":
      if item.publishedAt == nil {
        item.publishedAt = RSSFeedParser.parseRSSDate(text)
      }
    case "category":
      item.categories.append(text)
    case "torrent:contentlength", "contentlength":
      if item.torrentContentLength == nil {
        item.torrentContentLength = parsePositiveByteLength(text)
      }
    case "magneturi", "torrent:magneturi":
      if item.magnetURI == nil, let safeURL = normalizedAllowedURL(text) {
        item.magnetURI = safeURL
      }
    default:
      break
    }
  }

  private func handleAtomEndElement(lower: String, text: String, item: inout DraftItem) {
    guard !text.isEmpty else { return }
    switch lower {
    case "title":
      if item.title.isEmpty { item.title = text }
    case "id":
      if item.guid == nil { item.guid = text }
    case "published", "updated":
      if item.publishedAt == nil {
        item.publishedAt = RSSFeedParser.parseRSSDate(text)
      }
    case "category":
      item.categories.append(text)
    case "magneturi", "torrent:magneturi":
      if item.magnetURI == nil, let safeURL = normalizedAllowedURL(text) {
        item.magnetURI = safeURL
      }
    default:
      break
    }
  }

  func finalizeItems() -> [RSSFeedItem] {
    typealias ResolvedDraft = (draft: DraftItem, download: String?, title: String)
    let resolvedDrafts: [ResolvedDraft] = draftItems.map { draft in
      let resolvedDownloadURL =
        draft.bittorrentEnclosureURL
        ?? draft.anyEnclosureURL
        ?? draft.atomEnclosureURL
        ?? draft.magnetURI
        ?? draft.link
      let resolvedTitle =
        draft.title.isEmpty
        ? (resolvedDownloadURL.map { SensitiveTextRedactor.redactTrackerURL($0) } ?? "Untitled")
        : draft.title
      return (draft, resolvedDownloadURL, resolvedTitle)
    }

    let itemURLGroups: [[String]] = resolvedDrafts.map { entry in
      [entry.draft.guid, entry.download, entry.draft.link].compactMap { $0 }
    }
    let invariantSlotTokens = SensitiveTextRedactor.invariantHighEntropyPathSlots(in: itemURLGroups)

    return resolvedDrafts.map { entry in
      let resolvedSize =
        entry.draft.torrentContentLength
        ?? entry.draft.torznabSize
        ?? entry.draft.enclosureLength
      let id = RSSFeedItem.makeDedupeKey(
        guid: entry.draft.guid,
        downloadURL: entry.download,
        link: entry.draft.link,
        title: entry.title,
        invariantSlotTokens: invariantSlotTokens
      )
      return RSSFeedItem(
        id: id,
        title: entry.title,
        guid: entry.draft.guid,
        link: entry.draft.link,
        downloadURL: entry.download,
        sizeBytes: resolvedSize,
        publishedAt: entry.draft.publishedAt,
        categories: entry.draft.categories
      )
    }
  }

  private func normalizedAllowedURL(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https" || scheme == "magnet"
    else {
      return nil
    }
    if scheme == "http" || scheme == "https" {
      guard let host = url.host, !host.isEmpty else {
        return nil
      }
    }
    return trimmed
  }

  private func parsePositiveByteLength(_ raw: String) -> Int64? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int64(trimmed), value > 0 else {
      return nil
    }
    return value
  }
}
