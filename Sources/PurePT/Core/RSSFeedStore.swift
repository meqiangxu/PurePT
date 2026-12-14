import Foundation

protocol RSSHTTPTransport: Sendable {
  func data(for request: URLRequest) async throws -> (Data, URLResponse)
  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse)
}

extension RSSHTTPTransport {
  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    try await data(for: request)
  }
}

extension URLSession: RSSHTTPTransport {}

final class LiveRSSHTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(
        LiveRSSHTTPTransport.redirectedRequest(
          original: task.originalRequest?.url,
          proposed: request
        )
      )
    }
  }

  private let session: URLSession

  init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 60
    self.session = URLSession(
      configuration: configuration,
      delegate: RedirectDelegate(),
      delegateQueue: nil
    )
  }

  deinit {
    session.finishTasksAndInvalidate()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await session.data(for: request)
  }

  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    guard maxBytes >= 0 else {
      throw RSSFeedStoreError.responseTooLarge(maxBytes: maxBytes)
    }

    let (bytes, response) = try await session.bytes(for: request)
    guard let httpResponse = response as? HTTPURLResponse else {
      throw RSSFeedStoreError.invalidResponse
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      throw RSSFeedStoreError.httpError(statusCode: httpResponse.statusCode)
    }
    if httpResponse.expectedContentLength > 0,
      httpResponse.expectedContentLength > Int64(maxBytes)
    {
      throw RSSFeedStoreError.responseTooLarge(maxBytes: maxBytes)
    }

    var data = Data()
    if httpResponse.expectedContentLength > 0 {
      data.reserveCapacity(min(Int(httpResponse.expectedContentLength), maxBytes))
    }
    for try await byte in bytes {
      if data.count >= maxBytes {
        throw RSSFeedStoreError.responseTooLarge(maxBytes: maxBytes)
      }
      data.append(byte)
    }
    return (data, response)
  }

  static func redirectedRequest(original: URL?, proposed request: URLRequest) -> URLRequest? {
    guard
      let original,
      let originalScheme = original.scheme?.lowercased(),
      let targetURL = request.url,
      let targetScheme = targetURL.scheme?.lowercased(),
      targetScheme == "http" || targetScheme == "https",
      let host = targetURL.host,
      !host.isEmpty
    else {
      return nil
    }
    if originalScheme == "https" && targetScheme == "http" {
      return nil
    }
    return request
  }
}

enum RSSFeedStoreError: LocalizedError, Equatable, Sendable {
  case invalidURL(RSSFeedURLValidationError)
  case missingFeedURL
  case httpError(statusCode: Int)
  case invalidResponse
  case responseTooLarge(maxBytes: Int)
  case invalidTorrentPayload(String)

  var errorDescription: String? {
    switch self {
    case .invalidURL(let validationError):
      return validationError.errorDescription
    case .missingFeedURL:
      return L10n.string("No RSS feed URL is stored in Keychain for this feed.")
    case .httpError(let statusCode):
      return L10n.format("RSS request failed with HTTP %lld.", Int64(statusCode))
    case .invalidResponse:
      return L10n.string("Received an invalid HTTP response from the RSS server.")
    case .responseTooLarge(let maxBytes):
      return L10n.format(
        "The downloaded file exceeded the maximum allowed size (%@).",
        Formatters.bytes(Int64(maxBytes))
      )
    case .invalidTorrentPayload(let detail):
      return L10n.format(
        "Downloaded payload is not a valid .torrent file: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    }
  }
}

struct RSSFeedLoadResult: Equatable, Sendable {
  let feeds: [RSSFeed]
  let loadErrorMessage: String?
}

private struct LossyRSSFeed: Decodable {
  let feed: RSSFeed?

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    feed = try? container.decode(RSSFeed.self)
  }
}

struct RSSFeedStore {
  private let userDefaults: UserDefaults
  private let userDefaultsKey: String
  private let credentialStore: any CredentialStoring
  private let fileURL: URL?
  private let writeQueue = DispatchQueue(
    label: "com.purept.rss-feeds.write",
    qos: .utility
  )

  init(
    userDefaults: UserDefaults,
    userDefaultsKey: String,
    credentialStore: any CredentialStoring,
    fileURL: URL? = nil
  ) {
    self.userDefaults = userDefaults
    self.userDefaultsKey = userDefaultsKey
    self.credentialStore = credentialStore
    self.fileURL = fileURL
  }

  static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("rss-feeds-v1.json", isDirectory: false)
  }

  static func validateFeedURL(_ rawURL: String) -> Result<URL, RSSFeedURLValidationError> {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .failure(.emptyURL)
    }
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      let host = url.host,
      !host.isEmpty
    else {
      return .failure(.invalidURL)
    }
    guard scheme == "http" || scheme == "https" else {
      return .failure(.unsupportedScheme)
    }
    return .success(url)
  }

  func loadFeedsResult() -> RSSFeedLoadResult {
    let data: Data?
    if let fileURL {
      if FileManager.default.fileExists(atPath: fileURL.path) {
        do {
          data = try Data(contentsOf: fileURL)
        } catch {
          return RSSFeedLoadResult(
            feeds: [],
            loadErrorMessage: L10n.string(
              "Could not read saved RSS feeds; preserving existing data until a valid save."
            )
          )
        }
      } else if let legacyData = userDefaults.data(forKey: userDefaultsKey) {
        data = legacyData
        do {
          try Self.writeDataAtomically(legacyData, to: fileURL)
          userDefaults.removeObject(forKey: userDefaultsKey)
        } catch {
          // Non-fatal: legacy data will still be decoded and saved on next write.
        }
      } else {
        data = nil
      }
    } else {
      data = userDefaults.data(forKey: userDefaultsKey)
    }

    guard let data else {
      return RSSFeedLoadResult(feeds: [], loadErrorMessage: nil)
    }
    do {
      let decoded = try JSONDecoder().decode([LossyRSSFeed].self, from: data)
      let validFeeds = decoded.compactMap(\.feed)
      if validFeeds.count < decoded.count {
        return RSSFeedLoadResult(
          feeds: validFeeds,
          loadErrorMessage: L10n.string(
            "Some saved RSS feed entries could not be decoded and were skipped."
          )
        )
      }
      return RSSFeedLoadResult(feeds: validFeeds, loadErrorMessage: nil)
    } catch {
      return RSSFeedLoadResult(
        feeds: [],
        loadErrorMessage: L10n.string(
          "Could not read saved RSS feeds; preserving existing data until a valid save."
        )
      )
    }
  }

  func loadFeeds() -> [RSSFeed] {
    loadFeedsResult().feeds
  }

  func saveFeeds(_ feeds: [RSSFeed]) throws {
    let data = try JSONEncoder().encode(feeds)
    if let fileURL {
      writeQueue.async {
        try? Self.writeDataAtomically(data, to: fileURL)
      }
    } else {
      userDefaults.set(data, forKey: userDefaultsKey)
    }
  }

  func flush() {
    guard fileURL != nil else { return }
    writeQueue.sync {}
  }

  private static func writeDataAtomically(_ data: Data, to fileURL: URL) throws {
    let directory = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: fileURL, options: [.atomic])
  }

  func loadFeedURL(for feedID: UUID) throws -> String? {
    try credentialStore.loadPassword(for: feedID)
  }

  func saveFeedURL(_ rawURL: String, for feedID: UUID) throws -> String {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    switch Self.validateFeedURL(trimmed) {
    case .success:
      try credentialStore.savePassword(trimmed, for: feedID)
      return SensitiveTextRedactor.redactTrackerURL(trimmed)
    case .failure(let error):
      throw RSSFeedStoreError.invalidURL(error)
    }
  }

  func deleteFeedURL(for feedID: UUID) throws {
    try credentialStore.deletePassword(for: feedID)
  }
}

struct RSSFeedFetcher: Sendable {
  private let transport: any RSSHTTPTransport

  init(transport: any RSSHTTPTransport = RSSFeedFetcher.makeDefaultTransport()) {
    self.transport = transport
  }

  static func makeDefaultTransport() -> any RSSHTTPTransport {
    LiveRSSHTTPTransport()
  }

  func fetchFeed(url: URL) async throws -> RSSParsedFeed {
    let data = try await performGET(url: url, maxBytes: RSSFeedParser.maxFeedBytes)
    return try RSSFeedParser.parse(data: data)
  }

  func downloadTorrentData(url: URL) async throws -> Data {
    let data = try await performGET(url: url, maxBytes: TorrentFileParser.maxTorrentFileBytes)
    do {
      _ = try TorrentFileParser.parse(
        data: data,
        sourceURL: url,
        maxBytes: TorrentFileParser.maxTorrentFileBytes
      )
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      throw RSSFeedStoreError.invalidTorrentPayload(detail)
    }
    return data
  }

  func downloadTorrentMetadata(url: URL) async throws -> TorrentFileMetadata {
    let data = try await performGET(url: url, maxBytes: TorrentFileParser.maxTorrentFileBytes)
    do {
      return try TorrentFileParser.parse(
        data: data,
        sourceURL: url,
        maxBytes: TorrentFileParser.maxTorrentFileBytes
      )
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      throw RSSFeedStoreError.invalidTorrentPayload(detail)
    }
  }

  private func performGET(url: URL, maxBytes: Int) async throws -> Data {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
      throw RSSFeedStoreError.invalidURL(.unsupportedScheme)
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 30
    request.httpShouldHandleCookies = false

    let (data, response) = try await transport.download(for: request, maxBytes: maxBytes)
    guard let httpResponse = response as? HTTPURLResponse else {
      throw RSSFeedStoreError.invalidResponse
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      throw RSSFeedStoreError.httpError(statusCode: httpResponse.statusCode)
    }
    if httpResponse.expectedContentLength > 0,
      httpResponse.expectedContentLength > Int64(maxBytes)
    {
      throw RSSFeedStoreError.responseTooLarge(maxBytes: maxBytes)
    }
    guard data.count <= maxBytes else {
      throw RSSFeedStoreError.responseTooLarge(maxBytes: maxBytes)
    }
    return data
  }
}
