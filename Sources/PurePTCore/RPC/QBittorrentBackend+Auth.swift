import Foundation

extension QBittorrentBackend {
  // MARK: - HTTP Transport, Auth & 403 Re-Auth

  func validateBoundProfile() throws {
    try BackendProfileBinding.current?.validate(
      for: self,
      currentProfileID: profile.id,
      currentEpoch: profileEpoch
    )
  }

  private func captureProfileSnapshot(expectedEpoch: UInt64? = nil) throws -> ProfileSnapshot {
    try validateBoundProfile()
    if let expectedEpoch, profileEpoch != expectedEpoch {
      throw TransmissionRPCError.profileChanged
    }
    guard let baseURL = profile.rpcURL else {
      throw TransmissionRPCError.invalidURL(profile.displayAddress)
    }
    var origin: String?
    if let scheme = baseURL.scheme, let host = baseURL.host {
      let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
      if let port = baseURL.port {
        origin = "\(scheme)://\(formattedHost):\(port)"
      } else {
        origin = "\(scheme)://\(formattedHost)"
      }
    }
    return ProfileSnapshot(
      profile: profile,
      epoch: profileEpoch,
      baseURL: baseURL,
      originHeader: origin
    )
  }

  private func endpointURL(
    baseURL: URL,
    endpoint: String,
    queryItems: [URLQueryItem] = []
  ) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw TransmissionRPCError.invalidURL(baseURL.absoluteString)
    }
    var basePath = components.percentEncodedPath
    while basePath.hasSuffix("/") {
      basePath.removeLast()
    }
    let cleanEndpoint = endpoint.hasPrefix("/") ? String(endpoint.dropFirst()) : endpoint
    var suffix = URLComponents()
    suffix.path = "/" + cleanEndpoint
    components.percentEncodedPath = basePath + suffix.percentEncodedPath
    if !queryItems.isEmpty {
      var merged = components.queryItems ?? []
      merged.append(contentsOf: queryItems)
      components.queryItems = merged
    }
    guard let url = components.url else {
      throw TransmissionRPCError.invalidURL(baseURL.absoluteString)
    }
    return url
  }

  private func hasCredentials(for snapshot: ProfileSnapshot) -> Bool {
    !snapshot.profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !snapshot.profile.password.isEmpty
  }

  private func ensureAuthenticated(
    for snapshot: ProfileSnapshot,
    timeout: TimeInterval,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    if let expectedCacheResetGeneration, cache.cacheResetGeneration != expectedCacheResetGeneration
    {
      throw TransmissionRPCError.profileChanged
    }
    guard hasCredentials(for: snapshot) else { return }
    if auth.authenticatedEpoch == snapshot.epoch {
      return
    }
    try await performSingleFlightLogin(
      for: snapshot,
      timeout: timeout,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
  }

  private func performSingleFlightLogin(
    for snapshot: ProfileSnapshot,
    timeout: TimeInterval,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws {
    while true {
      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration,
        cache.cacheResetGeneration != expectedCacheResetGeneration
      {
        throw TransmissionRPCError.profileChanged
      }
      if auth.authenticatedEpoch == snapshot.epoch {
        return
      }
      if let existing = auth.activeLoginHandshake, existing.epoch == snapshot.epoch {
        onLoginWaiterQueued?()
        do {
          try await existing.wait()
        } catch is CancellationError where !Task.isCancelled {
        }
        try await checkSubmissionAllowed(
          snapshot: snapshot,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
        continue
      }

      let handshake = LoginHandshake(epoch: snapshot.epoch)
      auth.activeLoginHandshake = handshake

      do {
        try await executeLogin(for: snapshot, timeout: timeout)
        if auth.activeLoginHandshake === handshake {
          auth.activeLoginHandshake = nil
        }
        handshake.finish(with: .success(()))
        return
      } catch {
        if auth.activeLoginHandshake === handshake {
          auth.activeLoginHandshake = nil
        }
        handshake.finish(with: .failure(error))
        throw error
      }
    }
  }

  private static func sanitizedTimeout(_ timeout: TimeInterval) -> TimeInterval {
    (timeout.isFinite && timeout > 0) ? timeout : 10
  }

  private func executeLogin(
    for snapshot: ProfileSnapshot,
    timeout: TimeInterval
  ) async throws {
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let expectedResetGeneration = cache.cacheResetGeneration
    if let allowed = BackendProfileBinding.submissionAllowed {
      guard await allowed(), snapshot.epoch == profileEpoch,
        cache.cacheResetGeneration == expectedResetGeneration
      else { throw TransmissionRPCError.profileChanged }
      try Task.checkCancellation()
    }
    let url = try endpointURL(baseURL: snapshot.baseURL, endpoint: "auth/login")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.timeoutInterval = Self.sanitizedTimeout(timeout)
    request.setValue(
      "application/x-www-form-urlencoded; charset=utf-8",
      forHTTPHeaderField: "Content-Type"
    )
    if let origin = snapshot.originHeader {
      request.setValue(origin, forHTTPHeaderField: "Referer")
      request.setValue(origin, forHTTPHeaderField: "Origin")
    }
    request.httpBody = formEncode([
      ("username", snapshot.profile.username),
      ("password", snapshot.profile.password),
    ])

    let (data, response) = try await executeTransport(request)
    guard snapshot.epoch == profileEpoch,
      cache.cacheResetGeneration == expectedResetGeneration
    else {
      throw TransmissionRPCError.profileChanged
    }
    guard let http = response as? HTTPURLResponse else {
      throw TransmissionRPCError.networkError(L10n.string("Invalid HTTP response from daemon."))
    }
    if http.statusCode == 403 {
      throw TransmissionRPCError.forbidden
    }
    if http.statusCode == 401 {
      throw TransmissionRPCError.unauthorized
    }
    guard (200...299).contains(http.statusCode) else {
      let snippet = String(data: data.prefix(200), encoding: .utf8)
      throw TransmissionRPCError.httpError(statusCode: http.statusCode, message: snippet)
    }

    let body =
      String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if body == "Fails." {
      throw TransmissionRPCError.unauthorized
    }

    if let extractedCookie = Self.extractSessionCookie(from: http, for: snapshot.baseURL) {
      auth.recordLogin(cookie: extractedCookie, epoch: snapshot.epoch)
    } else if body == "Ok." || (http.statusCode == 204 && body.isEmpty) {
      auth.recordLogin(cookie: nil, epoch: snapshot.epoch)
    } else {
      throw TransmissionRPCError.unauthorized
    }
  }

  typealias SubmissionCheck = @Sendable () async throws -> Bool

  func postForm(
    endpoint: String,
    fields: [(String, String)],
    timeout: TimeInterval = 10,
    canSubmit: SubmissionCheck? = nil,
    expectedEpoch: UInt64? = nil,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> Data {
    try await requestData(
      endpoint: endpoint,
      method: "POST",
      contentType: "application/x-www-form-urlencoded; charset=utf-8",
      body: formEncode(fields),
      timeout: timeout,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
  }

  func postMultipartTorrent(
    torrentData: Data,
    fields: [(String, String)],
    canSubmit: SubmissionCheck?,
    expectedEpoch: UInt64? = nil
  ) async throws -> Data {
    let boundary = "PurePT-\(UUID().uuidString)"
    var body = Data()
    for (name, value) in fields {
      body.append(Data("--\(boundary)\r\n".utf8))
      body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
      body.append(Data("\(value)\r\n".utf8))
    }
    body.append(Data("--\(boundary)\r\n".utf8))
    body.append(
      Data(
        "Content-Disposition: form-data; name=\"torrents\"; filename=\"torrent.torrent\"\r\n".utf8
      )
    )
    body.append(Data("Content-Type: application/x-bittorrent\r\n\r\n".utf8))
    body.append(torrentData)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))

    return try await requestData(
      endpoint: "torrents/add",
      method: "POST",
      contentType: "multipart/form-data; boundary=\(boundary)",
      body: body,
      timeout: 30,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch
    )
  }

  func requestData(
    endpoint: String,
    method: String,
    queryItems: [URLQueryItem] = [],
    contentType: String? = nil,
    body: Data? = nil,
    timeout: TimeInterval = 10,
    canSubmit: SubmissionCheck? = nil,
    expectedEpoch: UInt64? = nil,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> Data {
    try await requestResponse(
      endpoint: endpoint,
      method: method,
      queryItems: queryItems,
      contentType: contentType,
      body: body,
      timeout: timeout,
      canSubmit: canSubmit,
      expectedEpoch: expectedEpoch,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    ).data
  }

  func requestResponse(
    endpoint: String,
    method: String,
    queryItems: [URLQueryItem] = [],
    contentType: String? = nil,
    body: Data? = nil,
    timeout: TimeInterval = 10,
    canSubmit: SubmissionCheck? = nil,
    expectedEpoch: UInt64? = nil,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> (data: Data, contentType: String?) {
    if let beforeRequestSnapshot {
      await beforeRequestSnapshot(endpoint)
    }
    let snapshot = try captureProfileSnapshot(expectedEpoch: expectedEpoch)
    if let expectedCacheResetGeneration, cache.cacheResetGeneration != expectedCacheResetGeneration
    {
      throw TransmissionRPCError.profileChanged
    }
    try await checkSubmissionAllowed(
      snapshot: snapshot,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
    try await ensureAuthenticated(
      for: snapshot,
      timeout: timeout,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
    if let expectedCacheResetGeneration, cache.cacheResetGeneration != expectedCacheResetGeneration
    {
      throw TransmissionRPCError.profileChanged
    }

    let sentCookie = auth.activeCookie(forEpoch: snapshot.epoch)
    let sentAuthGeneration = auth.authGeneration
    do {
      return try await sendOnce(
        snapshot: snapshot,
        endpoint: endpoint,
        method: method,
        queryItems: queryItems,
        contentType: contentType,
        body: body,
        timeout: timeout,
        sessionCookie: sentCookie,
        expectedAuthGeneration: sentAuthGeneration,
        canSubmit: canSubmit,
        expectedCacheResetGeneration: expectedCacheResetGeneration
      )
    } catch TransmissionRPCError.forbidden {
      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration,
        cache.cacheResetGeneration != expectedCacheResetGeneration
      {
        throw TransmissionRPCError.profileChanged
      }
      guard hasCredentials(for: snapshot) else {
        throw TransmissionRPCError.forbidden
      }
      try await checkSubmissionAllowed(
        snapshot: snapshot,
        expectedCacheResetGeneration: expectedCacheResetGeneration
      )

      if let existing = auth.activeLoginHandshake, existing.epoch == snapshot.epoch {
        try await performSingleFlightLogin(
          for: snapshot,
          timeout: timeout,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
      } else if auth.authGeneration == sentAuthGeneration {
        auth.invalidateForReauth(bumpRotationCount: true)
        try await performSingleFlightLogin(
          for: snapshot,
          timeout: timeout,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
      } else if auth.authenticatedEpoch != snapshot.epoch {
        auth.invalidateForReauth(bumpRotationCount: false)
        try await performSingleFlightLogin(
          for: snapshot,
          timeout: timeout,
          expectedCacheResetGeneration: expectedCacheResetGeneration
        )
      }

      try Task.checkCancellation()
      guard snapshot.epoch == profileEpoch else {
        throw TransmissionRPCError.profileChanged
      }
      if let expectedCacheResetGeneration,
        cache.cacheResetGeneration != expectedCacheResetGeneration
      {
        throw TransmissionRPCError.profileChanged
      }
      let rotatedCookie = auth.activeCookie(forEpoch: snapshot.epoch)
      let rotatedAuthGeneration = auth.authGeneration
      return try await sendOnce(
        snapshot: snapshot,
        endpoint: endpoint,
        method: method,
        queryItems: queryItems,
        contentType: contentType,
        body: body,
        timeout: timeout,
        sessionCookie: rotatedCookie,
        expectedAuthGeneration: rotatedAuthGeneration,
        canSubmit: canSubmit,
        expectedCacheResetGeneration: expectedCacheResetGeneration
      )
    }
  }

  private func checkSubmissionAllowed(
    snapshot: ProfileSnapshot,
    expectedCacheResetGeneration: UInt64?
  ) async throws {
    try Task.checkCancellation()
    if let allowed = BackendProfileBinding.submissionAllowed, !(await allowed()) {
      throw TransmissionRPCError.profileChanged
    }
    try Task.checkCancellation()
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    if let expectedCacheResetGeneration,
      cache.cacheResetGeneration != expectedCacheResetGeneration
    {
      throw TransmissionRPCError.profileChanged
    }
  }

  private func sendOnce(
    snapshot: ProfileSnapshot,
    endpoint: String,
    method: String,
    queryItems: [URLQueryItem],
    contentType: String?,
    body: Data?,
    timeout: TimeInterval,
    sessionCookie: SessionCookie?,
    expectedAuthGeneration: UInt64,
    canSubmit: SubmissionCheck?,
    expectedCacheResetGeneration: UInt64? = nil
  ) async throws -> (data: Data, contentType: String?) {
    if let canSubmit, !(try await canSubmit()) { throw CancellationError() }
    try await checkSubmissionAllowed(
      snapshot: snapshot,
      expectedCacheResetGeneration: expectedCacheResetGeneration
    )
    try BackendProfileBinding.validateConfirmedSession(for: self, state: sessionSyncState)
    let url = try endpointURL(baseURL: snapshot.baseURL, endpoint: endpoint, queryItems: queryItems)
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    request.timeoutInterval = Self.sanitizedTimeout(timeout)
    if let contentType {
      request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    if let origin = snapshot.originHeader {
      request.setValue(origin, forHTTPHeaderField: "Referer")
      request.setValue(origin, forHTTPHeaderField: "Origin")
    }
    if let sessionCookie {
      request.setValue(sessionCookie.headerValue, forHTTPHeaderField: "Cookie")
    }
    request.httpBody = body

    let (data, response) = try await executeTransport(request)
    guard snapshot.epoch == profileEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    if let expectedCacheResetGeneration, cache.cacheResetGeneration != expectedCacheResetGeneration
    {
      throw TransmissionRPCError.profileChanged
    }
    guard let http = response as? HTTPURLResponse else {
      throw TransmissionRPCError.networkError(L10n.string("Invalid HTTP response from daemon."))
    }
    if http.statusCode == 401 {
      throw TransmissionRPCError.unauthorized
    }
    if http.statusCode == 403 {
      throw TransmissionRPCError.forbidden
    }
    guard (200...299).contains(http.statusCode) else {
      let snippet = String(data: data.prefix(200), encoding: .utf8)
      throw TransmissionRPCError.httpError(statusCode: http.statusCode, message: snippet)
    }
    // Only login can select a different cookie name. A proxy may set its own SID.
    if let sessionCookie,
      let refreshedCookie = Self.extractSessionCookie(
        from: http, for: snapshot.baseURL, matching: sessionCookie.name
      )
    {
      auth.refreshCookieIfCurrent(
        refreshedCookie,
        previousCookie: sessionCookie,
        epoch: snapshot.epoch,
        expectedAuthGeneration: expectedAuthGeneration
      )
    }
    return (data, http.value(forHTTPHeaderField: "Content-Type"))
  }

  private func executeTransport(_ request: URLRequest) async throws -> (Data, URLResponse) {
    do {
      return try await transport.data(for: request)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as TransmissionRPCError {
      throw error
    } catch let error as URLError {
      if Task.isCancelled {
        throw CancellationError()
      }
      NetworkErrorObservation.current?.record(urlErrorCode: error.code.rawValue)
      throw TransmissionRPCError.networkError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    } catch {
      if Task.isCancelled {
        throw CancellationError()
      }
      throw TransmissionRPCError.networkError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do {
      return try decoder.decode(T.self, from: data)
    } catch {
      throw TransmissionRPCError.decodingError(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  private func formEncode(_ fields: [(String, String)]) -> Data {
    let encoded = fields.map { key, value in
      let k = DiagnosticsBuilder.percentEncodeRFC3986(key)
      let v = DiagnosticsBuilder.percentEncodeRFC3986(value)
      return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(encoded.utf8)
  }

  /// Extracts a recognized session cookie (`QBT_SID_<port>` or legacy `SID`) from `Set-Cookie`.
  ///
  /// Preserves the exact cookie name casing returned by the daemon, ignores empty, expired, and
  /// unrelated cookies, and prefers port-qualified `QBT_SID_<port>` over legacy `SID`.
  public static func extractSessionCookie(from response: HTTPURLResponse) -> SessionCookie? {
    extractSessionCookie(from: response, for: nil)
  }

  private static func extractSessionCookie(
    from response: HTTPURLResponse,
    for apiBaseURL: URL?,
    matching name: String? = nil
  ) -> SessionCookie? {
    guard let url = response.url else { return nil }
    // The actor replays a single cookie across all endpoints. Match the API directory
    // on a path boundary before considering same-name replacements or clears.
    var scope = (apiBaseURL ?? url).path(percentEncoded: true)
    if apiBaseURL != nil {
      while scope.hasSuffix("/") { scope.removeLast() }
      scope += "/"
    }
    var stringHeaders: [String: String] = [:]
    for (rawKey, rawValue) in response.allHeaderFields {
      if let key = rawKey as? String, let value = rawValue as? String {
        stringHeaders[key] = value
      }
    }
    let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
    let now = Date()
    var seenNames = Set<String>()
    var portQualified: [SessionCookie] = []
    var legacy: [SessionCookie] = []

    // The last directive wins for each exact name, including empty or expired clears.
    for cookie in cookies.reversed() {
      if let name, cookie.name != name { continue }
      let directory = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
      guard scope == cookie.path || scope.hasPrefix(directory) else { continue }
      guard seenNames.insert(cookie.name).inserted, !cookie.value.isEmpty else { continue }
      if let expiry = cookie.expiresDate, expiry <= now { continue }

      if isPortQualifiedSessionCookieName(cookie.name) {
        portQualified.append(SessionCookie(name: cookie.name, value: cookie.value))
      } else if cookie.name.lowercased() == "sid" {
        legacy.append(SessionCookie(name: cookie.name, value: cookie.value))
      }
    }
    // Prefer the daemon's canonical spelling when a proxy sets a case variant.
    return portQualified.first { $0.name.hasPrefix("QBT_SID_") } ?? portQualified.first
      ?? legacy.first { $0.name == "SID" } ?? legacy.first
  }

  /// Extracts the session cookie value (`QBT_SID_<port>` or legacy `SID`) from `Set-Cookie`.
  public static func extractSIDCookie(from response: HTTPURLResponse) -> String? {
    extractSessionCookie(from: response)?.value
  }

  private static func isPortQualifiedSessionCookieName(_ name: String) -> Bool {
    let prefix = "qbt_sid_"
    let lower = name.lowercased()
    guard lower.hasPrefix(prefix) else { return false }
    let portSuffix = lower.dropFirst(prefix.count)
    guard !portSuffix.isEmpty, portSuffix.first != "0" else { return false }
    guard portSuffix.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
    guard let port = Int(portSuffix), (1...65535).contains(port) else { return false }
    return true
  }

  func refreshVersionsIfNeeded(
    timeout: TimeInterval = 10,
    expectedEpoch: UInt64? = nil
  ) async throws {
    // Version discovery is best-effort, but a caller must never continue on another daemon.
    try validateBoundProfile()
    let targetEpoch = expectedEpoch ?? profileEpoch
    guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
    if cachedWebAPIVersion == nil {
      do {
        let data = try await requestData(
          endpoint: "app/webapiVersion",
          method: "GET",
          timeout: timeout,
          expectedEpoch: targetEpoch
        )
        guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
        if let raw = String(data: data, encoding: .utf8) {
          cachedWebAPIVersion = QBittorrentWebAPIVersion(parsing: raw)
        }
      } catch TransmissionRPCError.profileChanged {
        throw TransmissionRPCError.profileChanged
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // Ignore non-identity version discovery failures.
      }
    }
    guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
    if cachedAppVersion == nil {
      do {
        let data = try await requestData(
          endpoint: "app/version",
          method: "GET",
          timeout: timeout,
          expectedEpoch: targetEpoch
        )
        guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
        if let raw = String(data: data, encoding: .utf8) {
          let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            cachedAppVersion = trimmed
          }
        }
      } catch TransmissionRPCError.profileChanged {
        throw TransmissionRPCError.profileChanged
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // Ignore non-identity version discovery failures.
      }
    }
    guard profileEpoch == targetEpoch else { throw TransmissionRPCError.profileChanged }
  }
}
