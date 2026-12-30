import Darwin
import Foundation

/// HTTP transport abstraction used by `RSSFeedFetcher`.
public protocol RSSHTTPTransport: Sendable {
  /// Fetches response data and metadata for an HTTP request.
  func data(for request: URLRequest) async throws -> (Data, URLResponse)
  /// Downloads response data enforcing a strict byte ceiling.
  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse)
}

extension RSSHTTPTransport {
  /// Default implementation falling back to `data(for:)`.
  public func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    try await data(for: request)
  }
}

extension URLSession: RSSHTTPTransport {}

/// Ephemeral, cookie-free HTTP transport supporting safe RSS and `.torrent` downloads.
public final class LiveRSSHTTPTransport: RSSHTTPTransport, @unchecked Sendable {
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

  /// Creates an isolated ephemeral `URLSession` transport for RSS requests.
  public init() {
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

  /// Performs an HTTP GET request and returns body data and response metadata.
  public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await session.data(for: request)
  }

  /// Streams an HTTP GET response while aborting if it exceeds `maxBytes`.
  public func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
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

  /// Validates proposed HTTP redirects, blocking scheme downgrades or invalid hosts.
  public static func redirectedRequest(original: URL?, proposed request: URLRequest) -> URLRequest?
  {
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

/// Errors thrown when loading, saving, validating, or fetching RSS feeds.
public enum RSSFeedStoreError: LocalizedError, Equatable, Sendable {
  /// Feed URL failed scheme or host validation.
  case invalidURL(RSSFeedURLValidationError)
  /// Secret feed URL could not be loaded from credential storage.
  case missingFeedURL
  /// HTTP endpoint returned a non-2xx status code.
  case httpError(statusCode: Int)
  /// Server returned a non-HTTP response.
  case invalidResponse
  /// Downloaded feed or `.torrent` payload exceeded `maxBytes`.
  case responseTooLarge(maxBytes: Int)
  /// Downloaded bytes could not be parsed as a valid `.torrent` file.
  case invalidTorrentPayload(String)

  /// Localized error summary with passkey redaction applied.
  public var errorDescription: String? {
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

/// Result of read-only inspection of persisted RSS feed storage without mutating files.
public enum RSSFeedInspection: Equatable, Sendable {
  /// No persisted RSS feed file or defaults entry exists.
  case empty
  /// All persisted RSS feeds decoded cleanly.
  case loaded([RSSFeed])
  /// Some persisted RSS feed entries failed to decode.
  case partial(valid: [RSSFeed], failedCount: Int)
  /// The persisted RSS feed store could not be read or decoded as a JSON array.
  case corrupt(String)
}

/// Result of loading persisted RSS feeds along with an optional recovery warning.
public struct RSSFeedLoadResult: Equatable, Sendable {
  /// Successfully decoded feed subscriptions.
  public let feeds: [RSSFeed]
  /// Optional localized warning when some or all entries could not be read.
  public let loadErrorMessage: String?

  /// Creates an RSS feed load result.
  public init(feeds: [RSSFeed], loadErrorMessage: String?) {
    self.feeds = feeds
    self.loadErrorMessage = loadErrorMessage
  }
}

private struct LossyRSSFeed: Decodable {
  let feed: RSSFeed?

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    feed = try? container.decode(RSSFeed.self)
  }
}

/// Persists RSS feed definitions and stores sensitive feed URLs in `CredentialStoring`.
public struct RSSFeedStore: @unchecked Sendable {
  private enum WritePayload: Sendable {
    case feeds([RSSFeed])
    case encodedData(Data)
  }

  private struct PendingWrite {
    let payload: WritePayload
    let urlChanges: [UUID: URLChange]
    let generation: UInt64
    var completions: [@Sendable (Result<Void, any Error>) -> Void]
  }

  /// One credential change shared by snapshots queued before a save completes.
  ///
  /// Each new edit gets its own instance, even when it repeats a previous URL. The writer
  /// acknowledges changes before the next snapshot runs, independently of UI callbacks.
  public final class URLChange: @unchecked Sendable {
    private let lock = NSLock()
    private var replacement: String?
    private var committed = false
    /// Whether this change replaces or writes a feed URL (as opposed to deleting it).
    public let writesFeedURL: Bool
    /// Whether this change is an explicit user-initiated replacement allowing ACL reset.
    public let isExplicitReplacement: Bool

    private let previousFeed: RSSFeed?
    private var replacementResult: Result<Void, any Error>?
    private var metadataPublished = false

    /// Creates a URL edit, retaining the previous source metadata for recovery on failure.
    public init(
      replacement: String?, isExplicitReplacement: Bool = false, previousFeed: RSSFeed? = nil
    ) {
      self.replacement = replacement
      self.writesFeedURL = replacement != nil
      self.isExplicitReplacement = isExplicitReplacement
      self.previousFeed = previousFeed
    }

    /// Reports a failed replacement even before the main actor receives the write completion.
    public var replacementError: (any Error)? {
      lock.withLock {
        if case .failure(let error) = replacementResult { return error }
        return nil
      }
    }

    // Snapshots share this edit until the user explicitly retries or changes the URL.
    fileprivate func suspendIfAccessFailed(_ error: any Error) {
      switch KeychainAccessFailure.classify(error)?.kind {
      case .denied, .locked, .cancelled:
        lock.withLock { replacementResult = .failure(error) }
      default:
        break
      }
    }

    /// Restores the original source while preserving intervening edits to unrelated settings.
    public func restoreSource(in feed: inout RSSFeed) {
      guard let previousFeed else { return }
      feed.redactedURLPreview = previousFeed.redactedURLPreview
      feed.hasCompletedInitialBaseline = previousFeed.hasCompletedInitialBaseline
      feed.seenItemKeys = previousFeed.seenItemKeys
      feed.lastFetchedAt = previousFeed.lastFetchedAt
      feed.lastErrorMessage = previousFeed.lastErrorMessage
    }

    // Only the serial file writer calls this. Overlapping snapshots share one attempt.
    fileprivate func applyOnce(for id: UUID, in credentials: any CredentialStoring) {
      guard lock.withLock({ replacementResult == nil }), let url = pendingURL else { return }
      let result = Result { try credentials.replacePassword(url, for: id) }
      lock.withLock { replacementResult = result }
    }

    /// The URL to use until the writer has published its matching metadata.
    public var pendingURL: String? {
      lock.withLock { replacement }
    }

    /// Whether this change has already been applied.
    public var isCommitted: Bool {
      lock.withLock { committed }
    }

    /// Whether the metadata snapshot covering this change has been durably published.
    public var isMetadataPublished: Bool {
      lock.withLock { metadataPublished }
    }

    fileprivate func markMetadataPublished() {
      lock.withLock { metadataPublished = true }
    }

    fileprivate func acknowledge() {
      lock.withLock {
        committed = true
        metadataPublished = true
        replacement = nil
      }
    }
  }

  private final class WriteState: @unchecked Sendable {
    private let lock = NSLock()
    private var lastError: (any Error)?
    private var lastCompletedGeneration: UInt64 = 0
    private var nextGeneration: UInt64 = 0
    private var pendingWrite: PendingWrite?
    private var isWorkerScheduled: Bool = false
    private var backgroundEncodeCounter: Int = 0
    private var backgroundWriteCounter: Int = 0
    private var beforeWriteHook: (@Sendable () -> Void)?

    func setBeforeWriteHook(_ hook: (@Sendable () -> Void)?) {
      lock.lock()
      beforeWriteHook = hook
      lock.unlock()
    }

    func currentBeforeWriteHook() -> (@Sendable () -> Void)? {
      lock.lock()
      defer { lock.unlock() }
      return beforeWriteHook
    }

    func enqueue(
      payload: WritePayload,
      urlChanges: [UUID: URLChange],
      completion: (@Sendable (Result<Void, any Error>) -> Void)?,
      on queue: DispatchQueue,
      execute: @escaping @Sendable (WritePayload, [UUID: URLChange]) -> Result<Void, any Error>
    ) {
      lock.lock()
      nextGeneration &+= 1
      let generation = nextGeneration
      var completions: [@Sendable (Result<Void, any Error>) -> Void] =
        pendingWrite?.completions ?? []
      if let completion {
        completions.append(completion)
      }
      pendingWrite = PendingWrite(
        payload: payload,
        urlChanges: urlChanges,
        generation: generation,
        completions: completions
      )
      if !isWorkerScheduled {
        // Publish the worker before another producer can return and flush an empty queue.
        isWorkerScheduled = true
        queue.async {
          self.drainPending(execute: execute)
        }
      }
      lock.unlock()
    }

    private func drainPending(
      execute: @Sendable (WritePayload, [UUID: URLChange]) -> Result<Void, any Error>
    ) {
      while true {
        lock.lock()
        guard let work = pendingWrite else {
          isWorkerScheduled = false
          lock.unlock()
          return
        }
        pendingWrite = nil
        lock.unlock()

        let result = execute(work.payload, work.urlChanges)
        record(result: result, generation: work.generation)
        for completion in work.completions {
          completion(result)
        }
      }
    }

    func recordBackgroundEncode() {
      lock.lock()
      backgroundEncodeCounter += 1
      lock.unlock()
    }

    func recordBackgroundWrite() {
      lock.lock()
      backgroundWriteCounter += 1
      lock.unlock()
    }

    func backgroundEncodeCount() -> Int {
      lock.lock()
      defer { lock.unlock() }
      return backgroundEncodeCounter
    }

    func backgroundWriteCount() -> Int {
      lock.lock()
      defer { lock.unlock() }
      return backgroundWriteCounter
    }

    func record(result: Result<Void, any Error>, generation: UInt64) {
      lock.lock()
      defer { lock.unlock() }
      guard generation >= lastCompletedGeneration else { return }
      lastCompletedGeneration = generation
      switch result {
      case .success:
        lastError = nil
      case .failure(let error):
        lastError = error
      }
    }

    func recordImmediate(_ result: Result<Void, any Error>) {
      lock.lock()
      defer { lock.unlock() }
      nextGeneration &+= 1
      let generation = nextGeneration
      guard generation >= lastCompletedGeneration else { return }
      lastCompletedGeneration = generation
      switch result {
      case .success:
        lastError = nil
      case .failure(let error):
        lastError = error
      }
    }

    func currentError() -> (any Error)? {
      lock.lock()
      defer { lock.unlock() }
      return lastError
    }
  }

  private let userDefaults: UserDefaults
  private let userDefaultsKey: String
  private let credentialStore: any CredentialStoring
  private let fileURL: URL?
  private let writeQueue = DispatchQueue(
    label: "com.purept.rss-feeds.write",
    qos: .utility
  )
  private let writeState = WriteState()

  /// Creates an RSS feed store backed by a JSON file or `UserDefaults`.
  public init(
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

  /// Returns the default Application Support JSON file location for RSS feed storage.
  public static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("rss-feeds-v1.json", isDirectory: false)
  }

  /// Validates that an RSS feed URL is non-empty and uses HTTP or HTTPS.
  public static func validateFeedURL(_ rawURL: String) -> Result<URL, RSSFeedURLValidationError> {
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

  /// Whether this store persists feeds to an on-disk JSON file.
  public var isFileBacked: Bool {
    fileURL != nil
  }

  /// Number of JSON encode operations executed on the background write queue.
  public var backgroundEncodeCount: Int {
    writeState.backgroundEncodeCount()
  }

  /// Number of disk write operations executed on the background write queue.
  public var backgroundWriteCount: Int {
    writeState.backgroundWriteCount()
  }

  /// Installs an optional hook invoked on the background queue immediately before each disk write.
  public func setBeforeWriteHookForTesting(_ hook: (@Sendable () -> Void)?) {
    writeState.setBeforeWriteHook(hook)
  }

  /// Loads persisted RSS feeds and reports partial decode or read errors.
  public func loadFeedsResult() -> RSSFeedLoadResult {
    Self.loadFeedsResult(
      fileURL: fileURL,
      userDefaults: userDefaults,
      userDefaultsKey: userDefaultsKey
    )
  }

  /// Inspects persisted RSS feeds read-only without migrating defaults or rewriting files.
  public func inspectPersistedFeedsReadOnly() -> RSSFeedInspection {
    let data: Data?
    if let fileURL {
      if FileManager.default.fileExists(atPath: fileURL.path) {
        do {
          data = try Data(contentsOf: fileURL)
        } catch {
          return .corrupt(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
        }
      } else {
        data = userDefaults.data(forKey: userDefaultsKey)
      }
    } else {
      data = userDefaults.data(forKey: userDefaultsKey)
    }

    guard let data else {
      if userDefaults.object(forKey: userDefaultsKey) != nil {
        return .corrupt("Invalid RSS metadata.")
      }
      return .empty
    }
    // Interactive loading can synthesize missing identifiers. A backup must never do so.
    struct Identity: Decodable {
      let id: UUID
      let name: String
    }
    struct StoredFeed: Decodable {
      let id: UUID
      let name: String
      let rules: [Identity]?
    }
    do {
      let decoded = try JSONDecoder().decode([LossyRSSFeed].self, from: data)
      let validFeeds = decoded.compactMap(\.feed)
      if validFeeds.count < decoded.count {
        return .partial(valid: validFeeds, failedCount: decoded.count - validFeeds.count)
      }
      let identities = try JSONDecoder().decode([StoredFeed].self, from: data)
      guard Set(identities.map(\.id)).count == identities.count else {
        return .corrupt("Duplicate RSS identifiers.")
      }
      return .loaded(validFeeds)
    } catch {
      return .corrupt(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
    }
  }

  /// Reads raw persisted RSS feed bytes synchronously on the write queue for rollback snapshots.
  public func rawPersistedDataForRollback() throws -> Data? {
    if let fileURL {
      return try writeQueue.sync {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
          return userDefaults.data(forKey: userDefaultsKey)
        }
        return try Data(contentsOf: fileURL)
      }
    }
    return userDefaults.data(forKey: userDefaultsKey)
  }

  /// Restores raw persisted RSS feed bytes synchronously on the write queue during commit/rollback.
  public func restoreRawPersistedData(_ data: Data?) throws {
    if let fileURL {
      try writeQueue.sync {
        if let data {
          try Self.writeDataAtomically(data, to: fileURL)
        } else if FileManager.default.fileExists(atPath: fileURL.path) {
          try FileManager.default.removeItem(at: fileURL)
        }
      }
    } else {
      if let data {
        userDefaults.set(data, forKey: userDefaultsKey)
      } else {
        userDefaults.removeObject(forKey: userDefaultsKey)
      }
    }
  }

  /// A single background read shared by asynchronous startup and synchronous shutdown.
  public final class PendingLoad: @unchecked Sendable {
    private let ready = DispatchGroup()
    // Written once before leaving the group and only read after the group completes.
    private var result: RSSFeedLoadResult?

    fileprivate init(store: RSSFeedStore) {
      ready.enter()
      store.writeQueue.async {
        self.result = store.loadFeedsResult()
        self.ready.leave()
      }
    }

    /// Waits for the background read without requiring the main actor to run a callback.
    public func wait() -> RSSFeedLoadResult {
      ready.wait()
      guard let result else { preconditionFailure("RSS load finished without a result") }
      return result
    }

    /// Suspends until the archive is ready.
    public func value() async -> RSSFeedLoadResult {
      await withCheckedContinuation { continuation in
        ready.notify(queue: .global(qos: .utility)) {
          continuation.resume(returning: self.wait())
        }
      }
    }
  }

  /// Schedules one archive load on the store's serial queue.
  public func startLoadingFeeds() -> PendingLoad {
    PendingLoad(store: self)
  }

  /// Loads persisted RSS feeds off the caller's thread when file-backed.
  public func loadFeedsResultAsync() async -> RSSFeedLoadResult {
    guard isFileBacked else { return loadFeedsResult() }
    return await startLoadingFeeds().value()
  }

  private static func loadFeedsResult(
    fileURL: URL?,
    userDefaults: UserDefaults,
    userDefaultsKey: String
  ) -> RSSFeedLoadResult {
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

  /// Loads all validly decoded RSS feeds.
  public func loadFeeds() -> [RSSFeed] {
    loadFeedsResult().feeds
  }

  /// Encodes and persists the supplied RSS feed list.
  ///
  /// When file-backed, encoding runs on the caller's thread while disk I/O runs asynchronously on
  /// a coalescing background queue. `completion` is invoked once the write covering this call
  /// finishes or fails.
  public func saveFeeds(
    _ feeds: [RSSFeed],
    completion: (@Sendable (Result<Void, any Error>) -> Void)? = nil
  ) throws {
    let data: Data
    do {
      data = try JSONEncoder().encode(feeds)
    } catch {
      writeState.recordImmediate(.failure(error))
      throw error
    }
    try saveEncodedFeeds(data, completion: completion)
  }

  /// Enqueues an RSS feed snapshot to be encoded and written off the caller's thread when
  /// file-backed.
  ///
  /// Pending snapshots are coalesced to the latest accepted state while preserving monotonic
  /// generation ordering and invoking every caller's completion callback with the covering write's
  /// outcome. When backed by `UserDefaults`, encoding and persistence run synchronously.
  public func enqueueSaveFeeds(
    _ feeds: [RSSFeed],
    completion: (@Sendable (Result<Void, any Error>) -> Void)? = nil
  ) {
    do {
      try enqueueSaveFeeds(feeds, urlChanges: [:], completion: completion)
    } catch {
      writeState.recordImmediate(.failure(error))
      completion?(.failure(error))
    }
  }

  /// Enqueues a complete snapshot including all outstanding credential changes.
  ///
  /// Only the latest pending snapshot is written. A file-backed store performs encoding,
  /// credential updates and publication on its writer. Defaults can fail synchronously.
  public func enqueueSaveFeeds(
    _ feeds: [RSSFeed],
    urlChanges: [UUID: URLChange],
    completion: (@Sendable (Result<Void, any Error>) -> Void)? = nil
  ) throws {
    if let fileURL {
      enqueueFileWrite(
        payload: .feeds(feeds), urlChanges: urlChanges, fileURL: fileURL, completion: completion)
    } else {
      try saveEncodedFeeds(
        JSONEncoder().encode(feeds), urlChanges: urlChanges, completion: completion)
    }
  }

  /// Saves a snapshot and its credential changes together on the serial writer.
  ///
  /// UserDefaults saves throw before publication if credentials cannot be staged. File-backed
  /// failures and post-publication cleanup errors reach both the completion and `flush()`.
  public func saveEncodedFeeds(
    _ data: Data,
    urlChanges: [UUID: URLChange] = [:],
    completion: (@Sendable (Result<Void, any Error>) -> Void)? = nil
  ) throws {
    let credentials = credentialStore
    if let fileURL {
      enqueueFileWrite(
        payload: .encodedData(data), urlChanges: urlChanges, fileURL: fileURL,
        completion: completion)
    } else {
      try Self.commitURLs(urlChanges, in: credentials) {
        userDefaults.set(data, forKey: userDefaultsKey)
        for change in urlChanges.values where !change.writesFeedURL {
          change.markMetadataPublished()
        }
      }
      let result = Result {
        try Self.finishURLChanges(urlChanges, in: credentials)
      }
      writeState.recordImmediate(result)
      completion?(result)
    }
  }

  private func publish(
    _ data: Data, to fileURL: URL, urlChanges: [UUID: URLChange],
    in credentials: any CredentialStoring
  ) throws {
    // Do not replay a denied edit on later snapshots. When a denial first occurs
    // during staging, the ordinary transaction rolls back before any replacement.
    var remaining = urlChanges
    var snapshot = data
    var firstError: (any Error)?
    while true {
      let denied = remaining.filter {
        !$0.value.isExplicitReplacement && $0.value.replacementError != nil
      }
      if let error = denied.values.first?.replacementError {
        if firstError == nil { firstError = error }
        // Every pass removes at least one failed edit. Retain its durable row,
        // including the source baseline, or omit it if it has never been saved.
        remaining = remaining.filter { denied[$0.key] == nil }
        // Match startup precedence when migration from defaults could not write a file.
        let archive: Data?
        if FileManager.default.fileExists(atPath: fileURL.path) {
          archive = try Data(contentsOf: fileURL)
        } else {
          archive = userDefaults.data(forKey: userDefaultsKey)
        }
        let previous =
          try archive.map {
            try JSONDecoder().decode([LossyRSSFeed].self, from: $0).compactMap(\.feed)
          } ?? []
        // Rows may share a credential but have different rules and baselines.
        var rows = Dictionary(grouping: previous.reversed(), by: \.id)
        let feeds = try JSONDecoder().decode([RSSFeed].self, from: snapshot)
        snapshot = try JSONEncoder().encode(
          feeds.compactMap { feed -> RSSFeed? in
            guard denied[feed.id] != nil else { return feed }
            return rows[feed.id]?.popLast()
          })
      }
      do {
        try Self.publishSnapshot(snapshot, to: fileURL, urlChanges: remaining, in: credentials)
        break
      } catch {
        guard
          remaining.values.contains(where: {
            !$0.isExplicitReplacement && $0.replacementError != nil
          })
        else { throw error }
      }
    }
    if let firstError { throw firstError }
  }

  private static func publishSnapshot(
    _ data: Data, to fileURL: URL, urlChanges: [UUID: URLChange],
    in credentials: any CredentialStoring
  ) throws {
    let replacements = urlChanges.filter { $0.value.isExplicitReplacement && !$0.value.isCommitted }
    if !replacements.isEmpty {
      // An unreadable URL cannot be rolled back. Publish a neutral, unbaselined source
      // before replacing it, so even an interrupted final rename cannot import a backlog.
      var feeds = try JSONDecoder().decode([RSSFeed].self, from: data)
      var staging = feeds
      for index in staging.indices where replacements[staging[index].id] != nil {
        staging[index].redactedURLPreview = ""
        staging[index].hasCompletedInitialBaseline = false
        staging[index].seenItemKeys = []
      }
      let ordinary = urlChanges.filter { !$0.value.isExplicitReplacement }
      // A pending deletion is cleanup, not a prerequisite for publishing another feed.
      try publishSnapshot(
        JSONEncoder().encode(staging), to: fileURL,
        urlChanges: ordinary.filter { $0.value.pendingURL != nil }, in: credentials)
      var firstError: (any Error)?
      for (id, change) in replacements {
        change.applyOnce(for: id, in: credentials)
        if let error = change.replacementError {
          if firstError == nil { firstError = error }
          for index in feeds.indices where feeds[index].id == id {
            change.restoreSource(in: &feeds[index])
          }
        }
      }
      try writeDataAtomically(JSONEncoder().encode(feeds), to: fileURL)
      for change in ordinary.values where !change.writesFeedURL {
        change.markMetadataPublished()
      }
      for change in replacements.values where change.replacementError == nil {
        change.acknowledge()
      }
      do {
        try finishURLChanges(ordinary, in: credentials)
      } catch {
        if firstError == nil { firstError = error }
      }
      if let firstError { throw firstError }
      return
    }
    let hasURLWrites = urlChanges.values.contains { $0.pendingURL != nil }
    if !hasURLWrites {
      try Self.writeDataAtomically(data, to: fileURL)
      for change in urlChanges.values where !change.writesFeedURL {
        change.markMetadataPublished()
      }
    } else {
      // Stage the bytes first. A blocked directory must leave the Keychain untouched.
      let directory = fileURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true)
      let staged = directory.appendingPathComponent(".rss-" + UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: staged) }
      try data.write(to: staged, options: .withoutOverwriting)
      try Self.commitURLs(urlChanges, in: credentials) {
        guard Darwin.rename(staged.path, fileURL.path) == 0 else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        for change in urlChanges.values where !change.writesFeedURL {
          change.markMetadataPublished()
        }
      }
    }
    // Never delete a credential while the published feed list can still reference it.
    try Self.finishURLChanges(urlChanges, in: credentials)
  }

  private static func finishURLChanges(
    _ changes: [UUID: URLChange], in credentials: any CredentialStoring
  ) throws {
    // A denied entry must not prevent cleanup of unrelated credentials in the same snapshot.
    var firstError: (any Error)?
    for (id, change) in changes where !change.isCommitted {
      do {
        if change.pendingURL == nil {
          try credentials.deletePassword(for: id)
        }
        change.acknowledge()
      } catch {
        if firstError == nil {
          firstError = error
        }
      }
    }
    if let firstError { throw firstError }
  }

  private static func commitURLs(
    _ urlChanges: [UUID: URLChange], in credentials: any CredentialStoring,
    publish: () throws -> Void
  ) throws {
    var originals: [(UUID, String?)] = []
    var currentEdit: URLChange?
    do {
      for (id, change) in urlChanges {
        guard let url = change.pendingURL else { continue }
        if change.isExplicitReplacement {
          currentEdit = nil
          // Skip reading the already-unreadable item to avoid an extra ACL prompt.
          try credentials.replacePassword(url, for: id)
          continue
        }
        currentEdit = change
        let previous: String?
        do {
          previous = try credentials.loadPassword(for: id)
        } catch KeychainCredentialStoreError.invalidData {
          // An explicit replacement can repair non-UTF-8 data. Only undo a successful
          // replacement here, since the original has no usable URL to restore.
          try credentials.savePassword(url, for: id)
          originals.append((id, nil))
          continue
        }
        if let previous, previous.utf8.elementsEqual(url.utf8) { continue }
        try credentials.savePassword(url, for: id)
        originals.append((id, previous))
      }
      currentEdit = nil
      try publish()
    } catch {
      // A later credential or the atomic rename failed. Attempt every restoration even if
      // one Keychain entry has become inaccessible.
      var rollbackError: (any Error)?
      for (id, previous) in originals {
        do {
          if let previous {
            try credentials.savePassword(previous, for: id)
          } else {
            try credentials.deletePassword(for: id)
          }
        } catch {
          rollbackError = error
        }
      }
      if let rollbackError { throw rollbackError }
      currentEdit?.suspendIfAccessFailed(error)
      throw error
    }
  }

  private func enqueueFileWrite(
    payload: WritePayload,
    urlChanges: [UUID: URLChange],
    fileURL: URL,
    completion: (@Sendable (Result<Void, any Error>) -> Void)?
  ) {
    let state = writeState
    let credentials = credentialStore
    state.enqueue(
      payload: payload, urlChanges: urlChanges, completion: completion, on: writeQueue
    ) { work, changes in
      do {
        let data: Data
        switch work {
        case .feeds(let feeds):
          state.recordBackgroundEncode()
          data = try JSONEncoder().encode(feeds)
        case .encodedData(let encoded):
          data = encoded
        }
        state.recordBackgroundWrite()
        if let beforeWrite = state.currentBeforeWriteHook() {
          beforeWrite()
        }
        try self.publish(data, to: fileURL, urlChanges: changes, in: credentials)
        return .success(())
      } catch {
        return .failure(error)
      }
    }
  }

  /// Waits for pending asynchronous file writes to finish and throws the latest write error.
  public func flush() throws {
    if fileURL != nil {
      writeQueue.sync {}
    }
    if let error = writeState.currentError() {
      throw error
    }
  }

  private static func writeDataAtomically(_ data: Data, to fileURL: URL) throws {
    let directory = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: fileURL, options: [.atomic])
  }

  /// Loads the raw unredacted RSS feed URL for a feed from credential storage.
  public func loadFeedURL(for feedID: UUID) throws -> String? {
    try credentialStore.loadPassword(for: feedID)
  }

  /// Validates and saves the raw feed URL in credential storage, returning a redacted preview.
  public func saveFeedURL(_ rawURL: String, for feedID: UUID) throws -> String {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    switch Self.validateFeedURL(trimmed) {
    case .success:
      try credentialStore.savePassword(trimmed, for: feedID)
      return SensitiveTextRedactor.redactTrackerURL(trimmed)
    case .failure(let error):
      throw RSSFeedStoreError.invalidURL(error)
    }
  }

  /// Explicitly replaces the raw feed URL in credential storage, allowing ACL reset on denial.
  public func replaceFeedURL(_ rawURL: String, for feedID: UUID) throws -> String {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    switch Self.validateFeedURL(trimmed) {
    case .success:
      try credentialStore.replacePassword(trimmed, for: feedID)
      return SensitiveTextRedactor.redactTrackerURL(trimmed)
    case .failure(let error):
      throw RSSFeedStoreError.invalidURL(error)
    }
  }

  /// Removes the stored secret RSS feed URL for the given feed identifier.
  public func deleteFeedURL(for feedID: UUID) throws {
    try credentialStore.deletePassword(for: feedID)
  }
}

/// Downloads and validates RSS feed XML documents and `.torrent` enclosures.
public struct RSSFeedFetcher: Sendable {
  private let transport: any RSSHTTPTransport

  /// Creates an RSS feed fetcher backed by the specified HTTP transport.
  public init(transport: any RSSHTTPTransport = RSSFeedFetcher.makeDefaultTransport()) {
    self.transport = transport
  }

  /// Constructs the default ephemeral `LiveRSSHTTPTransport`.
  public static func makeDefaultTransport() -> any RSSHTTPTransport {
    LiveRSSHTTPTransport()
  }

  /// Fetches and parses an RSS or Atom feed document from the given URL.
  public func fetchFeed(url: URL) async throws -> RSSParsedFeed {
    let data = try await performGET(url: url, maxBytes: RSSFeedParser.maxFeedBytes)
    return try RSSFeedParser.parse(data: data)
  }

  /// Downloads and validates a `.torrent` file from the given URL, returning its raw bytes.
  public func downloadTorrentData(url: URL) async throws -> Data {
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

  /// Downloads and parses a `.torrent` file from the given URL into metadata.
  public func downloadTorrentMetadata(url: URL) async throws -> TorrentFileMetadata {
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
