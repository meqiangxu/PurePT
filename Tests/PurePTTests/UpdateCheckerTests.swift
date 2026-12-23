import Foundation
import PurePTCore
import Testing

@testable import PurePT

private enum UpdateCheckGateError: Error, Equatable, CustomStringConvertible, Sendable {
  case invalidExpectedCall(Int)
  case timedOutWaitingForCall(expectedCall: Int, actualCalls: Int, timeout: Duration)
  case timedOutWaitingForPendingArrivals(expectedCount: Int, actualCount: Int, timeout: Duration)
  case timedOutWaitingForResolution(callNumber: Int, timeout: Duration)
  case missingPendingInvocation(expectedCall: Int, pendingCalls: [Int], totalCalls: Int)

  var description: String {
    switch self {
    case .invalidExpectedCall(let expectedCall):
      return "Expected update check call number must be >= 1, got \(expectedCall)."
    case .timedOutWaitingForCall(let expectedCall, let actualCalls, let timeout):
      return "Timed out after \(timeout) waiting for update check call \(expectedCall) "
        + "(observed \(actualCalls))."
    case .timedOutWaitingForPendingArrivals(let expectedCount, let actualCount, let timeout):
      return "Timed out after \(timeout) waiting for \(expectedCount) pending arrival waiter(s) "
        + "(observed \(actualCount))."
    case .timedOutWaitingForResolution(let callNumber, let timeout):
      return "Timed out after \(timeout) waiting for test to resolve update check call "
        + "\(callNumber)."
    case .missingPendingInvocation(let expectedCall, let pendingCalls, let totalCalls):
      return "Cannot resolve update check call \(expectedCall): no matching pending invocation "
        + "(pending: \(pendingCalls), totalCalls: \(totalCalls))."
    }
  }
}

private actor UpdateCheckGate {
  private struct ArrivalWaiter {
    let expectedCall: Int
    let timeout: Duration
    let continuation: CheckedContinuation<Void, Error>
    let timeoutTask: Task<Void, Never>
  }

  private struct ReleaseWaiter {
    let callNumber: Int
    let timeout: Duration
    let continuation: CheckedContinuation<UpdateCheckResult, Error>
    let timeoutTask: Task<Void, Never>
  }

  private let defaultTimeout: Duration
  private var invocationCount: Int = 0
  private var arrivalWaiters: [UUID: ArrivalWaiter] = [:]
  private var releaseWaiters: [UUID: ReleaseWaiter] = [:]
  private var releaseIDByCall: [Int: UUID] = [:]

  init(defaultTimeout: Duration = .seconds(10)) {
    self.defaultTimeout = defaultTimeout
  }

  var calls: Int {
    invocationCount
  }

  var pendingArrivalCount: Int {
    arrivalWaiters.count
  }

  var pendingReleaseCount: Int {
    releaseWaiters.count
  }

  func waitForPendingArrivals(
    _ expectedCount: Int,
    timeout: Duration = .seconds(2)
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while arrivalWaiters.count < expectedCount {
      try Task.checkCancellation()
      let remaining = deadline - ContinuousClock.now
      guard remaining > .zero else {
        throw UpdateCheckGateError.timedOutWaitingForPendingArrivals(
          expectedCount: expectedCount,
          actualCount: arrivalWaiters.count,
          timeout: timeout
        )
      }
      try await Task.sleep(for: min(remaining, .milliseconds(5)))
    }
  }

  func waitForCall(_ expectedCall: Int, timeout: Duration? = nil) async throws {
    guard expectedCall >= 1 else {
      throw UpdateCheckGateError.invalidExpectedCall(expectedCall)
    }
    if invocationCount >= expectedCall {
      return
    }
    try Task.checkCancellation()
    let waiterID = UUID()
    let resolvedTimeout = timeout ?? defaultTimeout
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if invocationCount >= expectedCall {
          continuation.resume()
          return
        }
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        let timeoutTask = Task.detached { [weak self] in
          do {
            try await Task.sleep(for: resolvedTimeout)
          } catch {
            return
          }
          await self?.timeoutArrivalWaiter(id: waiterID)
        }
        arrivalWaiters[waiterID] = ArrivalWaiter(
          expectedCall: expectedCall,
          timeout: resolvedTimeout,
          continuation: continuation,
          timeoutTask: timeoutTask
        )
      }
    } onCancel: {
      Task { await self.cancelArrivalWaiter(id: waiterID) }
    }
  }

  func awaitResult(timeout: Duration? = nil) async throws -> UpdateCheckResult {
    try Task.checkCancellation()
    let waiterID = UUID()
    let resolvedTimeout = timeout ?? defaultTimeout
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        invocationCount += 1
        let callNumber = invocationCount
        let timeoutTask = Task.detached { [weak self] in
          do {
            try await Task.sleep(for: resolvedTimeout)
          } catch {
            return
          }
          await self?.timeoutReleaseWaiter(id: waiterID)
        }
        releaseWaiters[waiterID] = ReleaseWaiter(
          callNumber: callNumber,
          timeout: resolvedTimeout,
          continuation: continuation,
          timeoutTask: timeoutTask
        )
        releaseIDByCall[callNumber] = waiterID
        resumeSatisfiedArrivalWaiters()
      }
    } onCancel: {
      Task { await self.cancelReleaseWaiter(id: waiterID) }
    }
  }

  func resolve(call callNumber: Int, with result: Result<UpdateCheckResult, Error>) throws {
    guard
      let waiterID = releaseIDByCall.removeValue(forKey: callNumber),
      let waiter = releaseWaiters.removeValue(forKey: waiterID)
    else {
      let pendingCalls = releaseWaiters.values.map(\.callNumber).sorted()
      throw UpdateCheckGateError.missingPendingInvocation(
        expectedCall: callNumber,
        pendingCalls: pendingCalls,
        totalCalls: invocationCount
      )
    }
    waiter.timeoutTask.cancel()
    switch result {
    case .success(let value):
      waiter.continuation.resume(returning: value)
    case .failure(let error):
      waiter.continuation.resume(throwing: error)
    }
  }

  private func resumeSatisfiedArrivalWaiters() {
    let satisfiedIDs = arrivalWaiters.compactMap { id, waiter in
      waiter.expectedCall <= invocationCount ? id : nil
    }
    for id in satisfiedIDs {
      guard let waiter = arrivalWaiters.removeValue(forKey: id) else { continue }
      waiter.timeoutTask.cancel()
      waiter.continuation.resume()
    }
  }

  private func timeoutArrivalWaiter(id: UUID) {
    guard let waiter = arrivalWaiters.removeValue(forKey: id) else { return }
    waiter.timeoutTask.cancel()
    waiter.continuation.resume(
      throwing: UpdateCheckGateError.timedOutWaitingForCall(
        expectedCall: waiter.expectedCall,
        actualCalls: invocationCount,
        timeout: waiter.timeout
      )
    )
  }

  private func cancelArrivalWaiter(id: UUID) {
    guard let waiter = arrivalWaiters.removeValue(forKey: id) else { return }
    waiter.timeoutTask.cancel()
    waiter.continuation.resume(throwing: CancellationError())
  }

  private func timeoutReleaseWaiter(id: UUID) {
    guard let waiter = releaseWaiters.removeValue(forKey: id) else { return }
    releaseIDByCall.removeValue(forKey: waiter.callNumber)
    waiter.timeoutTask.cancel()
    waiter.continuation.resume(
      throwing: UpdateCheckGateError.timedOutWaitingForResolution(
        callNumber: waiter.callNumber,
        timeout: waiter.timeout
      )
    )
  }

  private func cancelReleaseWaiter(id: UUID) {
    guard let waiter = releaseWaiters.removeValue(forKey: id) else { return }
    releaseIDByCall.removeValue(forKey: waiter.callNumber)
    waiter.timeoutTask.cancel()
    waiter.continuation.resume(throwing: CancellationError())
  }
}

private struct MockUpdateChecker: UpdateChecking {
  let handler: @Sendable (String) async throws -> UpdateCheckResult

  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult {
    try await handler(currentVersion)
  }
}

@MainActor
private final class MockInAppUpdater: InAppUpdating {
  var isActive: Bool = false
  var canCheckForUpdates: Bool = true
  var automaticallyChecksForUpdates: Bool = true
  var updateCheckInterval: TimeInterval = 86_400
  var lastUpdateCheckDate: Date?
  var onStateChange: (@MainActor () -> Void)?

  var shouldSucceedStart: Bool = true
  private(set) var startCalls: Int = 0
  private(set) var checkForUpdatesCalls: Int = 0
  private(set) var backgroundCheckCalls: Int = 0

  func startIfNeeded() -> Bool {
    startCalls += 1
    guard shouldSucceedStart else {
      isActive = false
      return false
    }
    isActive = true
    return true
  }

  func checkForUpdates() {
    checkForUpdatesCalls += 1
  }

  func checkForUpdatesInBackground() {
    backgroundCheckCalls += 1
  }

  func setCanCheckForUpdates(_ allowed: Bool) {
    canCheckForUpdates = allowed
    onStateChange?()
  }

  func simulateCycleCompletion(at date: Date) {
    lastUpdateCheckDate = date
    onStateChange?()
  }
}

private final class RequestRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var captured: [URLRequest] = []

  func append(_ request: URLRequest) {
    lock.withLock {
      captured.append(request)
    }
  }

  var requests: [URLRequest] {
    lock.withLock { captured }
  }
}

private final class MutableClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) {
    self.current = initial
  }

  var now: Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock {
      current = current.addingTimeInterval(seconds)
    }
  }
}

private final class RedirectTestURLProtocol: URLProtocol, @unchecked Sendable {
  private struct ScenarioResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
  }

  private final class Storage: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String: ScenarioResponse] = [:]
    private var requestedURLs: [String] = []

    func register(url: String, statusCode: Int, headers: [String: String], body: Data) {
      lock.withLock {
        responses[url] = ScenarioResponse(statusCode: statusCode, headers: headers, body: body)
      }
    }

    func recordAndLookup(url: String) -> ScenarioResponse? {
      lock.withLock {
        requestedURLs.append(url)
        return responses[url]
      }
    }

    func recordedURLs() -> [String] {
      lock.withLock { requestedURLs }
    }

    func reset() {
      lock.withLock {
        responses.removeAll()
        requestedURLs.removeAll()
      }
    }
  }

  private static let storage = Storage()

  static func register(
    url: String,
    statusCode: Int,
    headers: [String: String] = [:],
    body: Data = Data()
  ) {
    storage.register(url: url, statusCode: statusCode, headers: headers, body: body)
  }

  static func recordedURLs() -> [String] {
    storage.recordedURLs()
  }

  static func reset() {
    storage.reset()
  }

  override class func canInit(with request: URLRequest) -> Bool {
    true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    guard let scenario = Self.storage.recordAndLookup(url: url.absoluteString) else {
      client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
      return
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: scenario.statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: scenario.headers
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }

    if [301, 302, 303, 307, 308].contains(scenario.statusCode),
      let location = scenario.headers["Location"],
      let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL
    {
      var redirectedRequest = URLRequest(url: redirectURL)
      redirectedRequest.httpMethod = request.httpMethod
      client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
    }

    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !scenario.body.isEmpty {
      client?.urlProtocol(self, didLoad: scenario.body)
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

@Suite("Update Checker & Release Versioning")
struct UpdateCheckerTests {
  private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "updateChecker")
  }

  private func makeHTTPResponse(
    urlString: String = "https://api.github.com/repos/meqiangxu/PurePT/releases/latest",
    statusCode: Int,
    headers: [String: String] = [:]
  ) throws -> HTTPURLResponse {
    let url = try #require(URL(string: urlString))
    return try #require(
      HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    )
  }

  @Test("SemanticVersion parses valid tags and rejects malformed strings")
  func semanticVersionParsing() throws {
    let v123 = try #require(SemanticVersion("v1.2.3"))
    #expect(v123.major == 1)
    #expect(v123.minor == 2)
    #expect(v123.patch == 3)
    #expect(v123.description == "1.2.3")

    let uppercaseV = try #require(SemanticVersion("  V2.4.1  "))
    #expect(uppercaseV == SemanticVersion(major: 2, minor: 4, patch: 1))

    let twoPart = try #require(SemanticVersion("1.5"))
    #expect(twoPart == SemanticVersion(major: 1, minor: 5, patch: 0))

    let preAndBuild = try #require(SemanticVersion("1.2.3-beta.1+build.9"))
    #expect(preAndBuild.description == "1.2.3-beta.1")
    #expect(
      preAndBuild.prerelease == [
        .alphanumeric("beta"),
        .numeric(1),
      ]
    )

    let invalidInputs = [
      "",
      "   ",
      "v",
      "abc",
      "1",
      "1.2.3.4",
      "-1.0.0",
      "1.2.",
      "1..3",
      "1.2.3-",
      "1.2.3+",
      "1.2.3-beta..1",
      "1.2.3+build..1",
      "01.2.3",
      "1.02.3",
      "1.2.03",
      "1.0.0-01",
      "1.0.0-00",
      "1.0.0-alpha.01",
    ]
    for input in invalidInputs {
      #expect(SemanticVersion(input) == nil, "Expected nil for invalid SemVer '\(input)'")
    }

    let zeroCore = try #require(SemanticVersion("0.0.0"))
    #expect(zeroCore.description == "0.0.0")
    let zeroPre = try #require(SemanticVersion("1.0.0-0"))
    #expect(zeroPre.prerelease == [.numeric(0)])
    let zeroAlphaPre = try #require(SemanticVersion("1.0.0-01a"))
    #expect(zeroAlphaPre.prerelease == [.alphanumeric("01a")])
    let leadingZeroBuild = try #require(SemanticVersion("1.0.0+001"))
    #expect(leadingZeroBuild.description == "1.0.0")
  }

  @Test("SemanticVersion handles arbitrary-precision numeric pre-release identifiers")
  func semanticVersionLargeNumericPrerelease() throws {
    let maxInt64 = try #require(SemanticVersion("1.0.0-9223372036854775807"))
    let aboveInt64 = try #require(SemanticVersion("1.0.0-9223372036854775808"))
    let hugeA = try #require(SemanticVersion("1.0.0-99999999999999999999"))
    let hugeB = try #require(SemanticVersion("1.0.0-100000000000000000000"))
    let ultraHuge = try #require(SemanticVersion("1.0.0-99999999999999999999999999"))
    let alpha = try #require(SemanticVersion("1.0.0-alpha"))
    let alpha1a = try #require(SemanticVersion("1.0.0-1a"))

    #expect(maxInt64 < aboveInt64)
    #expect(aboveInt64 < hugeA)
    #expect(hugeA < hugeB)
    #expect(hugeB < ultraHuge)
    #expect(ultraHuge < alpha)
    #expect(ultraHuge < alpha1a)
    #expect(alpha1a < alpha)
  }

  @Test("SemanticVersion follows SemVer 2.0.0 precedence and ignores build metadata")
  func semanticVersionOrdering() throws {
    let v100 = try #require(SemanticVersion("1.0.0"))
    let v101 = try #require(SemanticVersion("1.0.1"))
    let v110 = try #require(SemanticVersion("1.1.0"))
    let v200 = try #require(SemanticVersion("2.0.0"))
    #expect(v100 < v101)
    #expect(v101 < v110)
    #expect(v110 < v200)

    let alpha1 = try #require(SemanticVersion("1.0.0-1"))
    let alphaText = try #require(SemanticVersion("1.0.0-alpha"))
    let alphaBeta = try #require(SemanticVersion("1.0.0-alpha.beta"))
    let beta = try #require(SemanticVersion("1.0.0-beta"))
    let beta2 = try #require(SemanticVersion("1.0.0-beta.2"))
    let beta10 = try #require(SemanticVersion("1.0.0-beta.10"))
    let rc1 = try #require(SemanticVersion("1.0.0-rc.1"))

    #expect(alpha1 < alphaText)
    #expect(alphaText < alphaBeta)
    #expect(alphaBeta < beta)
    #expect(beta < beta2)
    #expect(beta2 < beta10)
    #expect(beta10 < rc1)
    #expect(rc1 < v100)

    let buildA = try #require(SemanticVersion("1.2.3+20260101"))
    let buildB = try #require(SemanticVersion("1.2.3+exp.sha.5114f85"))
    #expect(buildA == buildB)
    #expect(!(buildA < buildB))
    #expect(!(buildB < buildA))
  }

  @Test("GitHubUpdateChecker prefers DMG over ZIP over HTML and sends expected REST headers")
  func checkerPrefersDMGAndValidatesHeaders() async throws {
    let recorder = RequestRecorder()
    let releaseBase = "https://github.com/meqiangxu/PurePT/releases/download/v1.3.0"
    let json = """
      {
        "tag_name": "v1.3.0",
        "name": "PurePT 1.3.0",
        "body": "Added release engineering.",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/v1.3.0",
        "draft": false,
        "prerelease": false,
        "published_at": "2026-06-01T12:00:00Z",
        "assets": [
          {
            "name": "PurePT-1.3.0-macOS.zip",
            "browser_download_url": "\(releaseBase)/PurePT-1.3.0-macOS.zip",
            "size": 12345
          },
          {
            "name": "PurePT-1.3.0.dmg",
            "browser_download_url": "\(releaseBase)/PurePT-1.3.0.dmg",
            "size": 23456
          }
        ]
      }
      """
    let response = try makeHTTPResponse(statusCode: 200)
    let checker = GitHubUpdateChecker { request in
      recorder.append(request)
      return (Data(json.utf8), response)
    }

    let result = try await checker.checkForUpdates(currentVersion: "1.2.0")
    guard case .updateAvailable(let info) = result else {
      Issue.record("Expected .updateAvailable, got \(result)")
      return
    }

    #expect(info.currentVersion == SemanticVersion(major: 1, minor: 2, patch: 0))
    #expect(info.latestVersion == SemanticVersion(major: 1, minor: 3, patch: 0))
    #expect(info.releaseName == "PurePT 1.3.0")
    #expect(info.releaseNotes == "Added release engineering.")
    #expect(
      info.downloadURL.absoluteString
        == "https://github.com/meqiangxu/PurePT/releases/download/v1.3.0/PurePT-1.3.0.dmg"
    )
    #expect(
      info.releasePageURL.absoluteString
        == "https://github.com/meqiangxu/PurePT/releases/tag/v1.3.0"
    )
    #expect(info.publishedAt != nil)

    let request = try #require(recorder.requests.first)
    #expect(
      request.url?.absoluteString == "https://api.github.com/repos/meqiangxu/PurePT/releases/latest"
    )
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
    #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
    #expect(request.value(forHTTPHeaderField: "User-Agent") == "PurePT/1.2.0")
  }

  @Test("GitHubUpdateChecker falls back to ZIP then HTML and treats insecure asset URLs safely")
  func checkerDownloadURLFallbackAndHTTPSOnly() async throws {
    let releaseBase = "https://github.com/meqiangxu/PurePT/releases/download/v1.4.0"
    let zipJSON = """
      {
        "tag_name": "v1.4.0",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/v1.4.0",
        "draft": false,
        "prerelease": false,
        "assets": [
          {
            "name": "PurePT-1.4.0.dmg",
            "browser_download_url": "http://insecure.example.com/PurePT-1.4.0.dmg"
          },
          {
            "name": "PurePT-1.4.0-macOS.zip",
            "browser_download_url": "\(releaseBase)/PurePT-1.4.0-macOS.zip"
          }
        ]
      }
      """
    let okResponse = try makeHTTPResponse(statusCode: 200)
    let zipChecker = GitHubUpdateChecker { _ in (Data(zipJSON.utf8), okResponse) }
    let zipResult = try await zipChecker.checkForUpdates(currentVersion: "1.0.0")
    guard case .updateAvailable(let zipInfo) = zipResult else {
      Issue.record("Expected .updateAvailable for zip fallback")
      return
    }
    #expect(
      zipInfo.downloadURL.absoluteString
        == "https://github.com/meqiangxu/PurePT/releases/download/v1.4.0/PurePT-1.4.0-macOS.zip"
    )
    #expect(zipInfo.releaseName == "PurePT v1.4.0")

    let htmlFallbackJSON = """
      {
        "tag_name": "v1.4.0",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/v1.4.0",
        "draft": false,
        "prerelease": false,
        "assets": [
          {
            "name": "PurePT-1.4.0.dmg",
            "browser_download_url": "http://insecure.example.com/PurePT-1.4.0.dmg"
          }
        ]
      }
      """
    let htmlChecker = GitHubUpdateChecker { _ in (Data(htmlFallbackJSON.utf8), okResponse) }
    let htmlResult = try await htmlChecker.checkForUpdates(currentVersion: "1.0.0")
    guard case .updateAvailable(let htmlInfo) = htmlResult else {
      Issue.record("Expected .updateAvailable for HTML fallback")
      return
    }
    #expect(
      htmlInfo.downloadURL.absoluteString
        == "https://github.com/meqiangxu/PurePT/releases/tag/v1.4.0"
    )
  }

  @Test("GitHubUpdateChecker returns upToDate when local version equals or exceeds latest")
  func checkerUpToDateWhenEqualOrNewer() async throws {
    let json = """
      {
        "tag_name": "v1.2.0",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/v1.2.0",
        "draft": false,
        "prerelease": false,
        "assets": []
      }
      """
    let response = try makeHTTPResponse(statusCode: 200)
    let checker = GitHubUpdateChecker { _ in (Data(json.utf8), response) }

    let equalResult = try await checker.checkForUpdates(currentVersion: "1.2.0")
    #expect(
      equalResult
        == .upToDate(
          currentVersion: SemanticVersion(major: 1, minor: 2, patch: 0),
          latestVersion: SemanticVersion(major: 1, minor: 2, patch: 0)
        )
    )

    let newerLocalResult = try await checker.checkForUpdates(currentVersion: "2.0.0")
    #expect(
      newerLocalResult
        == .upToDate(
          currentVersion: SemanticVersion(major: 2, minor: 0, patch: 0),
          latestVersion: SemanticVersion(major: 1, minor: 2, patch: 0)
        )
    )
  }

  @Test("GitHubUpdateChecker maps HTTP, security, decoding, and transport errors accurately")
  func checkerErrorMapping() async throws {
    // 404 -> noPublishedRelease
    let notFoundResponse = try makeHTTPResponse(statusCode: 404)
    let notFoundChecker = GitHubUpdateChecker { _ in (Data(), notFoundResponse) }
    await #expect(throws: UpdateCheckError.noPublishedRelease) {
      _ = try await notFoundChecker.checkForUpdates(currentVersion: "1.0.0")
    }

    // Draft -> noPublishedRelease
    let draftJSON = """
      {
        "tag_name": "v2.0.0",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/v2.0.0",
        "draft": true,
        "prerelease": false,
        "assets": []
      }
      """
    let okResponse = try makeHTTPResponse(statusCode: 200)
    let draftChecker = GitHubUpdateChecker { _ in (Data(draftJSON.utf8), okResponse) }
    await #expect(throws: UpdateCheckError.noPublishedRelease) {
      _ = try await draftChecker.checkForUpdates(currentVersion: "1.0.0")
    }

    // 403 rate limited
    let rate403Response = try makeHTTPResponse(
      statusCode: 403,
      headers: ["X-RateLimit-Remaining": "0", "Retry-After": "45"]
    )
    let rate403Checker = GitHubUpdateChecker { _ in (Data(), rate403Response) }
    await #expect(throws: UpdateCheckError.rateLimited(retryAfterSeconds: 45)) {
      _ = try await rate403Checker.checkForUpdates(currentVersion: "1.0.0")
    }

    // 429 rate limited
    let rate429Response = try makeHTTPResponse(statusCode: 429)
    let rate429Checker = GitHubUpdateChecker { _ in (Data(), rate429Response) }
    await #expect(throws: UpdateCheckError.rateLimited(retryAfterSeconds: nil)) {
      _ = try await rate429Checker.checkForUpdates(currentVersion: "1.0.0")
    }

    // 500 -> httpError(500)
    let serverErrorResponse = try makeHTTPResponse(statusCode: 500)
    let serverErrorChecker = GitHubUpdateChecker { _ in (Data(), serverErrorResponse) }
    await #expect(throws: UpdateCheckError.httpError(statusCode: 500)) {
      _ = try await serverErrorChecker.checkForUpdates(currentVersion: "1.0.0")
    }

    // Invalid JSON -> decodingError
    let badJSONChecker = GitHubUpdateChecker { _ in (Data("not-json".utf8), okResponse) }
    do {
      _ = try await badJSONChecker.checkForUpdates(currentVersion: "1.0.0")
      Issue.record("Expected decodingError")
    } catch let error as UpdateCheckError {
      guard case .decodingError = error else {
        Issue.record("Expected decodingError, got \(error)")
        return
      }
    }

    // Invalid tag_name -> invalidReleaseVersion
    let badTagJSON = """
      {
        "tag_name": "nightly",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/nightly",
        "draft": false,
        "prerelease": false,
        "assets": []
      }
      """
    let badTagChecker = GitHubUpdateChecker { _ in (Data(badTagJSON.utf8), okResponse) }
    await #expect(throws: UpdateCheckError.invalidReleaseVersion("nightly")) {
      _ = try await badTagChecker.checkForUpdates(currentVersion: "1.0.0")
    }

    // Invalid local version -> invalidCurrentVersion
    await #expect(throws: UpdateCheckError.invalidCurrentVersion("bad")) {
      _ = try await badTagChecker.checkForUpdates(currentVersion: "bad")
    }

    // Non-HTTPS html_url -> insecureReleaseURL
    let insecureHTMLJSON = """
      {
        "tag_name": "v2.0.0",
        "html_url": "http://github.com/meqiangxu/PurePT/releases/tag/v2.0.0",
        "draft": false,
        "prerelease": false,
        "assets": []
      }
      """
    let insecureHTMLChecker = GitHubUpdateChecker { _ in
      (Data(insecureHTMLJSON.utf8), okResponse)
    }
    await #expect(throws: UpdateCheckError.insecureReleaseURL) {
      _ = try await insecureHTMLChecker.checkForUpdates(currentVersion: "1.0.0")
    }

    // Transport error -> networkError
    let transportChecker = GitHubUpdateChecker { _ in
      throw URLError(.notConnectedToInternet)
    }
    do {
      _ = try await transportChecker.checkForUpdates(currentVersion: "1.0.0")
      Issue.record("Expected networkError")
    } catch let error as UpdateCheckError {
      guard case .networkError = error else {
        Issue.record("Expected networkError, got \(error)")
        return
      }
    }
  }

  @Test("AppState checkForUpdates transitions state, manages sheet, and deduplicates checks")
  @MainActor
  func appStateUpdateCheckFlowAndDeduplication() async throws {
    let gate = UpdateCheckGate()
    let checker = MockUpdateChecker { _ in
      try await gate.awaitResult()
    }
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      updateChecker: checker,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "10"
    )

    #expect(appState.updateCheckState == .idle)
    #expect(!appState.isUpdateSheetPresented)
    #expect(!appState.isAnyModalSheetPresented)

    let firstTask = Task {
      await appState.checkForUpdates(presentSheet: true)
    }
    defer { firstTask.cancel() }
    try await gate.waitForCall(1)

    #expect(appState.updateCheckState == .checking)
    #expect(appState.isUpdateSheetPresented)
    #expect(appState.isAnyModalSheetPresented)

    // A second concurrent check while `.checking` deduplicates and awaits completion.
    let secondTask = Task {
      await appState.checkForUpdates(presentSheet: true)
    }
    defer { secondTask.cancel() }
    try await TestAsyncWait.waitUntil(
      description: "second checkForUpdates waiter registration"
    ) {
      appState.updateCheckWaiterCountForTesting == 1
    }
    #expect(appState.updateCheckWaiterCountForTesting == 1)
    #expect(await gate.calls == 1)

    let expectedRelease = UpdateReleaseInfo(
      currentVersion: SemanticVersion(major: 1, minor: 0, patch: 0),
      latestVersion: SemanticVersion(major: 1, minor: 1, patch: 0),
      releaseName: "PurePT 1.1.0",
      releaseNotes: "Improvements",
      releasePageURL: try #require(
        URL(string: "https://github.com/meqiangxu/PurePT/releases/tag/v1.1.0")
      ),
      downloadURL: try #require(
        URL(string: "https://github.com/meqiangxu/PurePT/releases/download/v1.1.0/PurePT-1.1.0.dmg")
      ),
      publishedAt: nil
    )
    try await gate.resolve(call: 1, with: .success(.updateAvailable(expectedRelease)))
    await firstTask.value
    await secondTask.value

    #expect(appState.updateCheckState == .updateAvailable(expectedRelease))

    // Verify upToDate transition without re-presenting sheet when presentSheet is false.
    appState.isUpdateSheetPresented = false
    let upToDateChecker = MockUpdateChecker { _ in
      .upToDate(
        currentVersion: SemanticVersion(major: 1, minor: 1, patch: 0),
        latestVersion: SemanticVersion(major: 1, minor: 1, patch: 0)
      )
    }
    let (upToDateDefaults, upToDateSuiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: upToDateDefaults, suiteName: upToDateSuiteName) }
    let upToDateState = AppState(
      userDefaults: upToDateDefaults,
      autoStartPolling: false,
      updateChecker: upToDateChecker,
      currentAppVersion: "1.1.0",
      currentAppBuildNumber: "11"
    )
    await upToDateState.checkForUpdates(presentSheet: false)
    #expect(!upToDateState.isUpdateSheetPresented)
    #expect(
      upToDateState.updateCheckState
        == .upToDate(
          currentVersion: SemanticVersion(major: 1, minor: 1, patch: 0),
          latestVersion: SemanticVersion(major: 1, minor: 1, patch: 0)
        )
    )

    // Verify failed transition surfaces localized error.
    let failingChecker = MockUpdateChecker { _ in
      throw UpdateCheckError.noPublishedRelease
    }
    let (failingDefaults, failingSuiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: failingDefaults, suiteName: failingSuiteName) }
    let failingState = AppState(
      userDefaults: failingDefaults,
      autoStartPolling: false,
      updateChecker: failingChecker,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "1"
    )
    await failingState.checkForUpdates(presentSheet: true)
    #expect(failingState.isUpdateSheetPresented)
    #expect(
      failingState.updateCheckState
        == .failed(L10n.string("No published releases were found on GitHub yet."))
    )
  }

  @Test("AppVersionProvider falls back cleanly and update UI keys are localized")
  func versionProviderAndLocalization() {
    #expect(AppVersionProvider.shortVersion(bundle: Bundle(for: RequestRecorder.self)) == "1.0.0")
    #expect(AppVersionProvider.buildNumber(bundle: Bundle(for: RequestRecorder.self)) == "1")

    #expect(L10n.string("Check for Updates...", locale: "en") == "Check for Updates...")
    #expect(L10n.string("Check for Updates...", locale: "zh-Hans") == "检查更新...")
    #expect(L10n.string("About & Updates", locale: "zh-Hans") == "关于与更新")
    #expect(
      L10n.format("Current version: %@ (build %@)", locale: "zh-Hans", "1.2.0", "42")
        == "当前版本：1.2.0（构建 42）"
    )
    #expect(
      L10n.string("Automatically check for updates", locale: "zh-Hans") == "自动检查更新"
    )
    #expect(L10n.string("Check Frequency", locale: "zh-Hans") == "检查频率")
    #expect(L10n.string("On Launch", locale: "zh-Hans") == "启动时")
    #expect(L10n.string("Daily", locale: "zh-Hans") == "每天")
    #expect(L10n.string("Weekly", locale: "zh-Hans") == "每周")
    #expect(L10n.string("Update Available", locale: "zh-Hans") == "有可用更新")
    #expect(L10n.string("Download Release", locale: "zh-Hans") == "下载版本")
    #expect(L10n.string("Remind Me Later", locale: "zh-Hans") == "稍后提醒")
    #expect(L10n.string("Skip This Version", locale: "zh-Hans") == "跳过此版本")
    #expect(
      L10n.format("Skipped version: v%@", locale: "zh-Hans", "1.3.0")
        == "已跳过版本：v1.3.0"
    )
  }

  private func makeSampleRelease(
    current: String = "1.0.0",
    latest: String = "1.3.0"
  ) throws -> UpdateReleaseInfo {
    UpdateReleaseInfo(
      currentVersion: try #require(SemanticVersion(current)),
      latestVersion: try #require(SemanticVersion(latest)),
      releaseName: "PurePT \(latest)",
      releaseNotes: "Release notes for \(latest)",
      releasePageURL: try #require(
        URL(string: "https://github.com/meqiangxu/PurePT/releases/tag/v\(latest)")
      ),
      downloadURL: try #require(
        URL(
          string:
            "https://github.com/meqiangxu/PurePT/releases/download/v\(latest)/PurePT-\(latest).dmg"
        )
      ),
      publishedAt: nil
    )
  }

  @Test("UpdateSchedulePolicy enforces frequency intervals and suppression rules")
  func updateSchedulePolicyIntervalsAndSuppression() throws {
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    #expect(
      !UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: false,
        frequency: .daily,
        lastCheckAt: nil,
        now: base,
        isLaunchCheck: true
      )
    )
    #expect(
      UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .onLaunch,
        lastCheckAt: base,
        now: base,
        isLaunchCheck: true
      )
    )
    #expect(
      !UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .onLaunch,
        lastCheckAt: nil,
        now: base,
        isLaunchCheck: false
      )
    )
    #expect(
      UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .daily,
        lastCheckAt: nil,
        now: base,
        isLaunchCheck: false
      )
    )
    #expect(
      !UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .daily,
        lastCheckAt: base,
        now: base.addingTimeInterval(86_399),
        isLaunchCheck: false
      )
    )
    #expect(
      UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .daily,
        lastCheckAt: base,
        now: base.addingTimeInterval(86_400),
        isLaunchCheck: false
      )
    )
    #expect(
      !UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .weekly,
        lastCheckAt: base,
        now: base.addingTimeInterval(7 * 86_400 - 1),
        isLaunchCheck: false
      )
    )
    #expect(
      UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .weekly,
        lastCheckAt: base,
        now: base.addingTimeInterval(7 * 86_400),
        isLaunchCheck: false
      )
    )
    // Future clock skew must not trigger immediate re-check.
    #expect(
      !UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: true,
        frequency: .daily,
        lastCheckAt: base.addingTimeInterval(3_600),
        now: base,
        isLaunchCheck: false
      )
    )

    let release130 = try makeSampleRelease(latest: "1.3.0")
    let release140 = try makeSampleRelease(latest: "1.4.0")

    #expect(UpdateSchedulePolicy.normalizedVersionKey("  v1.3.0  ") == "1.3.0")
    #expect(UpdateSchedulePolicy.normalizedVersionKey("   ") == nil)
    #expect(
      UpdateSchedulePolicy.isUpdateSuppressed(
        release130,
        skippedVersion: "v1.3.0",
        remindLaterUntil: nil,
        now: base
      )
    )
    #expect(
      !UpdateSchedulePolicy.isUpdateSuppressed(
        release140,
        skippedVersion: "1.3.0",
        remindLaterUntil: nil,
        now: base
      )
    )
    #expect(
      UpdateSchedulePolicy.isUpdateSuppressed(
        release140,
        skippedVersion: nil,
        remindLaterUntil: base.addingTimeInterval(60),
        now: base
      )
    )
    #expect(
      !UpdateSchedulePolicy.isUpdateSuppressed(
        release140,
        skippedVersion: nil,
        remindLaterUntil: base,
        now: base
      )
    )
  }

  @Test("AppState persists update schedule preferences and snooze/skip state")
  @MainActor
  func updatePreferencesPersistenceRoundTrip() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "updatePrefs")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let first = AppState(userDefaults: defaults, autoStartPolling: false)
    #expect(first.autoCheckForUpdates)
    #expect(first.updateCheckFrequency == .daily)
    #expect(first.lastUpdateCheckAt == nil)
    #expect(first.skippedUpdateVersion == nil)
    #expect(first.remindLaterUntil == nil)

    let checkedAt = Date(timeIntervalSince1970: 1_700_000_123)
    let snoozedUntil = Date(timeIntervalSince1970: 1_700_086_523)
    first.autoCheckForUpdates = false
    first.updateCheckFrequency = .weekly
    first.lastUpdateCheckAt = checkedAt
    first.skippedUpdateVersion = "v1.3.0"
    first.remindLaterUntil = snoozedUntil

    let second = AppState(userDefaults: defaults, autoStartPolling: false)
    #expect(!second.autoCheckForUpdates)
    #expect(second.updateCheckFrequency == .weekly)
    #expect(second.lastUpdateCheckAt == checkedAt)
    #expect(second.skippedUpdateVersion == "1.3.0")
    #expect(second.remindLaterUntil == snoozedUntil)
  }

  @Test("Background update checks respect schedule intervals and never open sheet")
  @MainActor
  func backgroundUpdateCheckScheduling() async throws {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let release = try makeSampleRelease(latest: "1.3.0")
    let callCount = RequestRecorder()
    let checker = MockUpdateChecker { _ in
      callCount.append(URLRequest(url: try #require(URL(string: "https://example.invalid"))))
      return .updateAvailable(release)
    }

    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      updateChecker: checker,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "10",
      nowProvider: { clock.now }
    )

    let firstRan = await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: true)
    #expect(firstRan)
    #expect(callCount.requests.count == 1)
    #expect(appState.lastUpdateCheckAt == clock.now)
    #expect(appState.visibleAvailableUpdate == release)
    #expect(!appState.isUpdateSheetPresented)

    // Before 24h elapses, daily check does not fire again.
    clock.advance(by: 3_600)
    let skippedBeforeInterval = await appState.performBackgroundUpdateCheckIfNeeded(
      isLaunchCheck: false
    )
    #expect(!skippedBeforeInterval)
    #expect(callCount.requests.count == 1)

    // Advancing past 24h triggers the next daily check.
    clock.advance(by: 86_400)
    let ranAfterDaily = await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
    #expect(ranAfterDaily)
    #expect(callCount.requests.count == 2)

    // Disabling autoCheckForUpdates suppresses checks.
    appState.autoCheckForUpdates = false
    clock.advance(by: 86_400)
    let suppressedWhenDisabled = await appState.performBackgroundUpdateCheckIfNeeded(
      isLaunchCheck: true
    )
    #expect(!suppressedWhenDisabled)
    #expect(callCount.requests.count == 2)

    // .onLaunch runs only on launch trigger.
    appState.autoCheckForUpdates = true
    appState.updateCheckFrequency = .onLaunch
    let nonLaunchIgnored = await appState.performBackgroundUpdateCheckIfNeeded(
      isLaunchCheck: false
    )
    #expect(!nonLaunchIgnored)
    let launchTriggered = await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: true)
    #expect(launchTriggered)
    #expect(callCount.requests.count == 3)
  }

  @Test("Skip This Version and Remind Me Later manage banner visibility and manual checks")
  @MainActor
  func skipAndRemindLaterFlows() async throws {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let release130 = try makeSampleRelease(latest: "1.3.0")
    let release140 = try makeSampleRelease(latest: "1.4.0")
    let gate = UpdateCheckGate()
    let checker = MockUpdateChecker { _ in
      try await gate.awaitResult()
    }

    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      updateChecker: checker,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "10",
      nowProvider: { clock.now }
    )

    let checkTask = Task {
      await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: true)
    }
    defer { checkTask.cancel() }
    try await gate.waitForCall(1)
    try await gate.resolve(call: 1, with: .success(.updateAvailable(release130)))
    _ = await checkTask.value

    #expect(appState.visibleAvailableUpdate == release130)

    // Skip 1.3.0 hides banner and dismisses sheet.
    appState.presentAvailableUpdateSheet()
    #expect(appState.isUpdateSheetPresented)
    appState.skipUpdateVersion(release130.latestVersion)
    #expect(!appState.isUpdateSheetPresented)
    #expect(appState.skippedUpdateVersion == "1.3.0")
    #expect(appState.visibleAvailableUpdate == nil)

    // Clearing skip restores visibility.
    appState.clearSkippedUpdateVersion()
    #expect(appState.visibleAvailableUpdate == release130)

    // Re-skip 1.3.0, then verify manual check still shows 1.3.0 in sheet.
    appState.skipUpdateVersion(release130.latestVersion)
    let manualTask = Task {
      await appState.checkForUpdates(presentSheet: true)
    }
    defer { manualTask.cancel() }
    try await gate.waitForCall(2)
    try await gate.resolve(call: 2, with: .success(.updateAvailable(release130)))
    await manualTask.value
    #expect(appState.isUpdateSheetPresented)
    #expect(appState.updateCheckState == .updateAvailable(release130))
    #expect(appState.visibleAvailableUpdate == nil)
    appState.isUpdateSheetPresented = false

    // Newer version 1.4.0 is not suppressed by skipped 1.3.0.
    clock.advance(by: 86_400)
    let newerTask = Task {
      await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
    }
    defer { newerTask.cancel() }
    try await gate.waitForCall(3)
    try await gate.resolve(call: 3, with: .success(.updateAvailable(release140)))
    _ = await newerTask.value
    #expect(appState.visibleAvailableUpdate == release140)

    // Remind Me Later snoozes until deadline, then clears and resurfaces.
    appState.remindAboutUpdateLater(duration: 3_600)
    #expect(appState.visibleAvailableUpdate == nil)
    clock.advance(by: 3_599)
    #expect(appState.visibleAvailableUpdate == nil)
    clock.advance(by: 1)
    #expect(appState.visibleAvailableUpdate == release140)
    appState.clearExpiredRemindLaterIfNeeded()
    #expect(appState.remindLaterUntil == nil)
  }

  @Test("Background errors stay silent and manual check promotes in-flight background check")
  @MainActor
  func silentBackgroundErrorsAndPromotion() async throws {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let gate = UpdateCheckGate()
    let checker = MockUpdateChecker { _ in
      try await gate.awaitResult()
    }

    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      updateChecker: checker,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "10",
      nowProvider: { clock.now }
    )

    // Silent background failure preserves prior state, nil lastUpdateCheckAt, and no sheet/toast.
    let bgTask = Task {
      await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: true)
    }
    defer { bgTask.cancel() }
    try await gate.waitForCall(1)
    #expect(appState.isBackgroundCheckingForUpdates)
    #expect(appState.updateCheckState == .idle)
    try await gate.resolve(
      call: 1,
      with: .failure(UpdateCheckError.rateLimited(retryAfterSeconds: 60))
    )
    _ = await bgTask.value

    #expect(appState.updateCheckState == .idle)
    #expect(appState.lastUpdateCheckAt == nil)
    #expect(!appState.isUpdateSheetPresented)
    #expect(appState.actionNotice == nil)

    // Background check promoted to manual check deduplicates to 1 call and surfaces failure.
    clock.advance(by: 10)
    let promotedBgTask = Task {
      await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
    }
    defer { promotedBgTask.cancel() }
    try await gate.waitForCall(2)
    #expect(appState.isBackgroundCheckingForUpdates)

    let promotedCheckTask = Task {
      await appState.checkForUpdates(presentSheet: true)
    }
    defer { promotedCheckTask.cancel() }
    try await TestAsyncWait.waitUntil(
      description: "promoted manual check state and waiter registration"
    ) {
      appState.isUpdateSheetPresented
        && appState.updateCheckState == .checking
        && appState.updateCheckWaiterCountForTesting == 1
    }
    #expect(await gate.calls == 2)
    #expect(appState.isUpdateSheetPresented)
    #expect(appState.updateCheckState == .checking)
    #expect(appState.updateCheckWaiterCountForTesting == 1)

    try await gate.resolve(call: 2, with: .failure(UpdateCheckError.noPublishedRelease))
    _ = await promotedBgTask.value
    await promotedCheckTask.value

    #expect(
      appState.updateCheckState
        == .failed(L10n.string("No published releases were found on GitHub yet."))
    )
  }

  @Test("UpdateCheckGate waits per invocation, fails bounded waits, and cleans up continuations")
  func updateCheckGateTracksInvocationsTimeoutsAndCancellation() async throws {
    let release130 = try makeSampleRelease(latest: "1.3.0")
    let release140 = try makeSampleRelease(latest: "1.4.0")
    let gate = UpdateCheckGate(defaultTimeout: .milliseconds(80))

    // Call 1 completes before call 2 begins.
    let call1 = Task { try await gate.awaitResult(timeout: .seconds(2)) }
    defer { call1.cancel() }
    try await gate.waitForCall(1, timeout: .seconds(2))
    try await gate.resolve(call: 1, with: .success(.updateAvailable(release130)))
    #expect(try await call1.value == .updateAvailable(release130))

    // waitForCall(2) blocks until invocation 2 actually enters awaitResult().
    let waitFor2 = Task { try await gate.waitForCall(2, timeout: .seconds(2)) }
    defer { waitFor2.cancel() }
    try await gate.waitForPendingArrivals(1)
    #expect(await gate.pendingArrivalCount == 1)

    let call2 = Task { try await gate.awaitResult(timeout: .seconds(2)) }
    defer { call2.cancel() }
    try await waitFor2.value
    #expect(await gate.pendingArrivalCount == 0)
    try await gate.resolve(call: 2, with: .success(.updateAvailable(release140)))
    #expect(try await call2.value == .updateAvailable(release140))

    // Missing pending invocation fails loudly instead of silently dropping.
    do {
      try await gate.resolve(call: 3, with: .success(.updateAvailable(release140)))
      Issue.record("Expected missingPendingInvocation error")
    } catch let error as UpdateCheckGateError {
      #expect(
        error
          == .missingPendingInvocation(expectedCall: 3, pendingCalls: [], totalCalls: 2)
      )
    }

    // Bounded arrival wait fails with diagnostic error and removes continuation.
    do {
      try await gate.waitForCall(3)
      Issue.record("Expected timedOutWaitingForCall error")
    } catch let error as UpdateCheckGateError {
      #expect(
        error
          == .timedOutWaitingForCall(
            expectedCall: 3,
            actualCalls: 2,
            timeout: .milliseconds(80)
          )
      )
    }
    #expect(await gate.pendingArrivalCount == 0)

    // Bounded release wait fails with diagnostic error and removes continuation.
    let timedOutCall = Task { try await gate.awaitResult() }
    defer { timedOutCall.cancel() }
    try await gate.waitForCall(3, timeout: .seconds(2))
    do {
      _ = try await timedOutCall.value
      Issue.record("Expected timedOutWaitingForResolution error")
    } catch let error as UpdateCheckGateError {
      #expect(
        error
          == .timedOutWaitingForResolution(callNumber: 3, timeout: .milliseconds(80))
      )
    }
    #expect(await gate.pendingReleaseCount == 0)

    // Cancellation cleans up both arrival and release continuations.
    let cancelledWait = Task { try await gate.waitForCall(4, timeout: .seconds(5)) }
    defer { cancelledWait.cancel() }
    try await gate.waitForPendingArrivals(1)
    #expect(await gate.pendingArrivalCount == 1)
    cancelledWait.cancel()
    do {
      try await cancelledWait.value
      Issue.record("Expected CancellationError for cancelled waitForCall")
    } catch is CancellationError {
      // Expected.
    }
    #expect(await gate.pendingArrivalCount == 0)

    let cancelledCall = Task { try await gate.awaitResult(timeout: .seconds(5)) }
    defer { cancelledCall.cancel() }
    try await gate.waitForCall(4, timeout: .seconds(2))
    #expect(await gate.pendingReleaseCount == 1)
    cancelledCall.cancel()
    do {
      _ = try await cancelledCall.value
      Issue.record("Expected CancellationError for cancelled awaitResult")
    } catch is CancellationError {
      // Expected.
    }
    #expect(await gate.pendingReleaseCount == 0)
  }

  @Test("lastCheckedDescription formats nil, recent, and elapsed dates in en and zh-Hans")
  @MainActor
  func lastCheckedFormattingAndSmokeIsolation() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    #expect(
      Formatters.lastCheckedDescription(nil, now: now, locale: "en") == "Last checked: Never"
    )
    #expect(
      Formatters.lastCheckedDescription(nil, now: now, locale: "zh-Hans") == "上次检查：从未"
    )
    #expect(
      Formatters.lastCheckedDescription(
        now.addingTimeInterval(-20),
        now: now,
        locale: "en"
      ) == "Last checked: Just now"
    )
    #expect(
      Formatters.lastCheckedDescription(
        now.addingTimeInterval(-20),
        now: now,
        locale: "zh-Hans"
      ) == "上次检查：刚刚"
    )
    let elapsedEn = Formatters.lastCheckedDescription(
      now.addingTimeInterval(-7_200),
      now: now,
      locale: "en"
    )
    #expect(elapsedEn.hasPrefix("Last checked: "))
    #expect(!elapsedEn.isEmpty)

    let (smokeDefaults, smokeSuiteName) = try TestUserDefaults.makeIsolated(scope: "smoke")
    defer { TestUserDefaults.cleanup(defaults: smokeDefaults, suiteName: smokeSuiteName) }
    let smokeState = AppState.makeForLaunch(
      environment: [
        AppLaunchConfiguration.smokeTestEnvKey: "1",
        AppLaunchConfiguration.smokeDefaultsSuiteEnvKey: smokeSuiteName,
      ],
      smokeUserDefaults: smokeDefaults
    )
    #expect(smokeState.isSmokeIsolatedForTesting)
  }

  @Test("GitHubUpdateChecker rejects invalid repositories before invoking dataLoader")
  func repositoryValidationBeforeNetwork() async {
    let invalidRepos = [
      "",
      "onlyowner",
      "a/b/c",
      "../evil",
      "owner/..",
      "owner/repo?x=1",
      "owner/repo#frag",
    ]

    for repo in invalidRepos {
      let recorder = RequestRecorder()
      let checker = GitHubUpdateChecker(repository: repo) { request in
        recorder.append(request)
        throw URLError(.badURL)
      }
      do {
        _ = try await checker.checkForUpdates(currentVersion: "1.0.0")
        Issue.record("Expected networkError for invalid repository '\(repo)'")
      } catch let error as UpdateCheckError {
        guard case .networkError = error else {
          Issue.record("Expected networkError for '\(repo)', got \(error)")
          return
        }
      } catch {
        Issue.record("Unexpected error for '\(repo)': \(error)")
      }
      #expect(recorder.requests.isEmpty)
    }
  }

  @Test("GitHubUpdateChecker enforces HTTPS GitHub host allowlist and blocks redirects")
  func redirectGuardAndHostAllowlist() async throws {
    let allowed = [
      "https://api.github.com/repos/meqiangxu/PurePT/releases/latest",
      "https://github.com/meqiangxu/PurePT/releases/tag/v1.2.0",
      "https://objects.githubusercontent.com/github-production-release-asset/1.dmg",
      "https://release-assets.githubusercontent.com/1/PurePT-1.2.0.dmg",
    ]
    for urlString in allowed {
      let url = try #require(URL(string: urlString))
      #expect(GitHubUpdateChecker.isAllowedGitHubURL(url))
    }

    let disallowed = [
      "http://api.github.com/repos/meqiangxu/PurePT/releases/latest",
      "https:///repos/meqiangxu/PurePT/releases/latest",
      "https://evil.example/PurePT.dmg",
      "https://github.com.evil.example/PurePT.dmg",
      "https://github.com:8443/meqiangxu/PurePT",
      "https://user@github.com/meqiangxu/PurePT",
    ]
    for urlString in disallowed {
      let url = try #require(URL(string: urlString))
      #expect(!GitHubUpdateChecker.isAllowedGitHubURL(url))
    }

    let delegate = GitHubRedirectGuardDelegate()
    let allowedReq = URLRequest(
      url: try #require(URL(string: "https://api.github.com/repos/a/b/releases/latest"))
    )
    let blockedHTTPReq = URLRequest(
      url: try #require(URL(string: "http://api.github.com/repos/a/b/releases/latest"))
    )
    let blockedHostReq = URLRequest(
      url: try #require(URL(string: "https://evil.example/releases/latest"))
    )
    #expect(GitHubRedirectGuardDelegate.allowedRedirectRequest(for: allowedReq) != nil)
    #expect(GitHubRedirectGuardDelegate.allowedRedirectRequest(for: blockedHTTPReq) == nil)
    #expect(GitHubRedirectGuardDelegate.allowedRedirectRequest(for: blockedHostReq) == nil)

    RedirectTestURLProtocol.reset()
    defer { RedirectTestURLProtocol.reset() }

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RedirectTestURLProtocol.self]
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

    // 1. 302 to http://api.github.com/... is blocked and maps to .insecureReleaseURL.
    let httpStart = "https://api.github.com/repos/test-owner/redirect-http/releases/latest"
    let httpTarget = "http://api.github.com/repos/test-owner/redirect-http-target"
    RedirectTestURLProtocol.register(
      url: httpStart,
      statusCode: 302,
      headers: ["Location": httpTarget]
    )
    RedirectTestURLProtocol.register(url: httpTarget, statusCode: 200)
    let httpChecker = GitHubUpdateChecker(repository: "test-owner/redirect-http") { request in
      try await session.data(for: request)
    }
    await #expect(throws: UpdateCheckError.insecureReleaseURL) {
      _ = try await httpChecker.checkForUpdates(currentVersion: "1.0.0")
    }
    #expect(!RedirectTestURLProtocol.recordedURLs().contains(httpTarget))

    // 2. 302 to https://evil.example/... is blocked and maps to .insecureReleaseURL.
    let evilStart = "https://api.github.com/repos/test-owner/redirect-evil/releases/latest"
    let evilTarget = "https://evil.example/releases/latest"
    RedirectTestURLProtocol.register(
      url: evilStart,
      statusCode: 302,
      headers: ["Location": evilTarget]
    )
    RedirectTestURLProtocol.register(url: evilTarget, statusCode: 200)
    let evilChecker = GitHubUpdateChecker(repository: "test-owner/redirect-evil") { request in
      try await session.data(for: request)
    }
    await #expect(throws: UpdateCheckError.insecureReleaseURL) {
      _ = try await evilChecker.checkForUpdates(currentVersion: "1.0.0")
    }
    #expect(!RedirectTestURLProtocol.recordedURLs().contains(evilTarget))

    // 3. 302 to https://api.github.com/... is followed and succeeds.
    let okStart = "https://api.github.com/repos/test-owner/redirect-ok/releases/latest"
    let okTarget = "https://api.github.com/repos/test-owner/redirect-ok-target"
    let okJSON = """
      {
        "tag_name": "v2.0.0",
        "html_url": "https://github.com/meqiangxu/PurePT/releases/tag/v2.0.0",
        "draft": false,
        "prerelease": false,
        "assets": []
      }
      """
    RedirectTestURLProtocol.register(
      url: okStart,
      statusCode: 302,
      headers: ["Location": okTarget]
    )
    RedirectTestURLProtocol.register(
      url: okTarget,
      statusCode: 200,
      body: Data(okJSON.utf8)
    )
    let okChecker = GitHubUpdateChecker(repository: "test-owner/redirect-ok") { request in
      try await session.data(for: request)
    }
    let okResult = try await okChecker.checkForUpdates(currentVersion: "1.0.0")
    guard case .updateAvailable(let okInfo) = okResult else {
      Issue.record("Expected .updateAvailable after allowed redirect, got \(okResult)")
      return
    }
    #expect(okInfo.latestVersion == SemanticVersion(major: 2, minor: 0, patch: 0))
    #expect(RedirectTestURLProtocol.recordedURLs().contains(okTarget))

    // 4. httpResponse.url with untrusted host or HTTP on 200 -> .insecureReleaseURL.
    let untrustedResp = try makeHTTPResponse(
      urlString: "https://evil.example/releases/latest",
      statusCode: 200
    )
    let untrustedChecker = GitHubUpdateChecker { _ in (Data(okJSON.utf8), untrustedResp) }
    await #expect(throws: UpdateCheckError.insecureReleaseURL) {
      _ = try await untrustedChecker.checkForUpdates(currentVersion: "1.0.0")
    }

    // 5. Hostless and non-GitHub html_url -> .insecureReleaseURL.
    let okResp = try makeHTTPResponse(statusCode: 200)
    for badHTMLURL in ["https:///releases/tag/v2.0.0", "https://evil.example/tag/v2.0.0"] {
      let badHTMLJSON = """
        {
          "tag_name": "v2.0.0",
          "html_url": "\(badHTMLURL)",
          "draft": false,
          "prerelease": false,
          "assets": []
        }
        """
      let badHTMLChecker = GitHubUpdateChecker { _ in (Data(badHTMLJSON.utf8), okResp) }
      await #expect(throws: UpdateCheckError.insecureReleaseURL) {
        _ = try await badHTMLChecker.checkForUpdates(currentVersion: "1.0.0")
      }
    }
  }

  @Test("GitHubUpdateChecker filters auxiliary/Intel assets and prefers arm64 DMG")
  func assetFilteringAndArchitecturePreference() async throws {
    let okResponse = try makeHTTPResponse(statusCode: 200)
    let pageURL = "https://github.com/meqiangxu/PurePT/releases/tag/v1.5.0"
    let dlBase = "https://github.com/meqiangxu/PurePT/releases/download/v1.5.0"
    let relAssets = "https://release-assets.githubusercontent.com"

    // Only auxiliary archives -> falls back to releasePageURL.
    let auxiliaryJSON = """
      {
        "tag_name": "v1.5.0",
        "html_url": "\(pageURL)",
        "draft": false,
        "prerelease": false,
        "assets": [
          {
            "name": "PurePT-1.5.0.dSYM.zip",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0.dSYM.zip"
          },
          {
            "name": "PurePT-1.5.0-symbols.zip",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0-symbols.zip"
          },
          {
            "name": "PurePT-1.5.0-source.zip",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0-source.zip"
          },
          {
            "name": "PurePT-1.5.0-checksums.zip",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0-checksums.zip"
          }
        ]
      }
      """
    let auxChecker = GitHubUpdateChecker { _ in (Data(auxiliaryJSON.utf8), okResponse) }
    guard
      case .updateAvailable(let auxInfo) = try await auxChecker.checkForUpdates(
        currentVersion: "1.0.0"
      )
    else {
      Issue.record("Expected .updateAvailable")
      return
    }
    #expect(auxInfo.downloadURL.absoluteString == pageURL)

    // Prefers arm64 over universal over generic, and DMG over ZIP; excludes Intel-only.
    let rankedJSON = """
      {
        "tag_name": "v1.5.0",
        "html_url": "\(pageURL)",
        "draft": false,
        "prerelease": false,
        "assets": [
          {
            "name": "PurePT-1.5.0-x86_64.dmg",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0-x86_64.dmg"
          },
          {
            "name": "PurePT-1.5.0-intel.dmg",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0-intel.dmg"
          },
          {
            "name": "PurePT-1.5.0.dmg",
            "browser_download_url": "https://objects.githubusercontent.com/PurePT-1.5.0.dmg"
          },
          {
            "name": "PurePT-1.5.0-universal.dmg",
            "browser_download_url": "\(relAssets)/PurePT-1.5.0-universal.dmg"
          },
          {
            "name": "PurePT-1.5.0-arm64.dmg",
            "browser_download_url": "\(relAssets)/PurePT-1.5.0-arm64.dmg"
          }
        ]
      }
      """
    let rankedChecker = GitHubUpdateChecker { _ in (Data(rankedJSON.utf8), okResponse) }
    guard
      case .updateAvailable(let rankedInfo) = try await rankedChecker.checkForUpdates(
        currentVersion: "1.0.0"
      )
    else {
      Issue.record("Expected .updateAvailable")
      return
    }
    #expect(
      rankedInfo.downloadURL.absoluteString
        == "https://release-assets.githubusercontent.com/PurePT-1.5.0-arm64.dmg"
    )

    // Intel-only DMG is excluded so arm64.zip is chosen; non-GitHub/hostless assets are rejected.
    let zipAndHostsJSON = """
      {
        "tag_name": "v1.5.0",
        "html_url": "\(pageURL)",
        "draft": false,
        "prerelease": false,
        "assets": [
          {
            "name": "PurePT-1.5.0-arm64.dmg",
            "browser_download_url": "https://evil.example/PurePT-1.5.0-arm64.dmg"
          },
          {
            "name": "PurePT-1.5.0-universal.dmg",
            "browser_download_url": "https:///PurePT-1.5.0-universal.dmg"
          },
          {
            "name": "PurePT-1.5.0-x86_64.dmg",
            "browser_download_url": "\(dlBase)/PurePT-1.5.0-x86_64.dmg"
          },
          {
            "name": "PurePT-1.5.0-arm64.zip",
            "browser_download_url": "https://objects.githubusercontent.com/PurePT-1.5.0-arm64.zip"
          }
        ]
      }
      """
    let zipHostsChecker = GitHubUpdateChecker { _ in (Data(zipAndHostsJSON.utf8), okResponse) }
    guard
      case .updateAvailable(let zipHostsInfo) = try await zipHostsChecker.checkForUpdates(
        currentVersion: "1.0.0"
      )
    else {
      Issue.record("Expected .updateAvailable")
      return
    }
    #expect(
      zipHostsInfo.downloadURL.absoluteString
        == "https://objects.githubusercontent.com/PurePT-1.5.0-arm64.zip"
    )
  }

  @Test("SparkleUpdateConfiguration validates bundle, framework, feed URL, and EdDSA key")
  func sparkleConfigurationValidation() throws {
    #expect(UpdateCheckFrequency.onLaunch.sparkleCheckInterval == nil)
    #expect(UpdateCheckFrequency.daily.sparkleCheckInterval == 86_400.0)
    #expect(UpdateCheckFrequency.weekly.sparkleCheckInterval == TimeInterval(7 * 86_400))
    #expect(
      !UpdateCheckFrequency.onLaunch.sparkleAutomaticallyChecksForUpdates(autoCheckEnabled: true))
    #expect(UpdateCheckFrequency.daily.sparkleAutomaticallyChecksForUpdates(autoCheckEnabled: true))
    #expect(
      UpdateCheckFrequency.weekly.sparkleAutomaticallyChecksForUpdates(autoCheckEnabled: true))
    #expect(
      !UpdateCheckFrequency.daily.sparkleAutomaticallyChecksForUpdates(autoCheckEnabled: false))

    let validKey = Data(repeating: 0x2A, count: 32).base64EncodedString()
    #expect(SparkleUpdateConfiguration.isValidPublicEDKey(validKey))
    #expect(!SparkleUpdateConfiguration.isValidPublicEDKey(""))
    #expect(!SparkleUpdateConfiguration.isValidPublicEDKey("   "))
    #expect(!SparkleUpdateConfiguration.isValidPublicEDKey("not-valid-base64!"))
    #expect(
      !SparkleUpdateConfiguration.isValidPublicEDKey(
        Data(repeating: 0x2A, count: 16).base64EncodedString()
      )
    )
    #expect(
      !SparkleUpdateConfiguration.isValidPublicEDKey(
        Data(repeating: 0x2A, count: 64).base64EncodedString()
      )
    )

    let allowedFeeds = [
      "https://github.com/meqiangxu/PurePT/releases/latest/download/appcast.xml",
      "https://meqiangxu.github.io/PurePT/appcast.xml",
      "https://github.com:443/meqiangxu/PurePT/releases/latest/download/appcast.xml",
    ]
    for feed in allowedFeeds {
      let url = try #require(URL(string: feed))
      #expect(SparkleUpdateConfiguration.isAllowedFeedURL(url))
    }

    let disallowedFeeds = [
      "http://github.com/meqiangxu/PurePT/releases/latest/download/appcast.xml",
      "https://evil.example/appcast.xml",
      "https://github.io/appcast.xml",
      "https://user@github.com/meqiangxu/PurePT/appcast.xml",
      "https://github.com:8443/meqiangxu/PurePT/appcast.xml",
    ]
    for feed in disallowedFeeds {
      let url = try #require(URL(string: feed))
      #expect(!SparkleUpdateConfiguration.isAllowedFeedURL(url))
    }

    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-sparkle-cfg-\(UUID().uuidString)")
    let appURL = tempRoot.appendingPathComponent("Fixture.app")
    let contentsURL = appURL.appendingPathComponent("Contents")
    let frameworksURL = contentsURL.appendingPathComponent("Frameworks/Sparkle.framework")
    try FileManager.default.createDirectory(at: frameworksURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    func writeFixturePlist(feedURL: String?, publicKey: String?) throws {
      var dict: [String: Any] = [
        "CFBundleIdentifier": "com.purept.fixture",
        "CFBundleShortVersionString": "1.2.0",
        "CFBundleVersion": "1",
      ]
      if let feedURL {
        dict["SUFeedURL"] = feedURL
      }
      if let publicKey {
        dict["SUPublicEDKey"] = publicKey
      }
      let data = try PropertyListSerialization.data(
        fromPropertyList: dict,
        format: .xml,
        options: 0
      )
      try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
    }

    try writeFixturePlist(
      feedURL: SparkleUpdateConfiguration.defaultFeedURLString,
      publicKey: validKey
    )
    let bundle = try #require(Bundle(url: appURL))

    #expect(
      SparkleUpdateConfiguration.resolve(
        bundle: bundle,
        environment: [:],
        sparkleCompiledIn: false
      ) == nil
    )
    #expect(
      SparkleUpdateConfiguration.resolve(
        bundle: bundle,
        environment: [AppLaunchConfiguration.smokeTestEnvKey: "1"],
        sparkleCompiledIn: true
      ) == nil
    )
    #expect(
      SparkleUpdateConfiguration.resolve(
        bundle: bundle,
        environment: [:],
        sparkleCompiledIn: true,
        frameworkExists: false
      ) == nil
    )

    let resolved = try #require(
      SparkleUpdateConfiguration.resolve(
        bundle: bundle,
        environment: [:],
        sparkleCompiledIn: true
      )
    )
    #expect(resolved.feedURL.absoluteString == SparkleUpdateConfiguration.defaultFeedURLString)
    #expect(resolved.publicEDKey == validKey)

    try writeFixturePlist(feedURL: SparkleUpdateConfiguration.defaultFeedURLString, publicKey: nil)
    let missingKeyAppURL = tempRoot.appendingPathComponent("MissingKey.app")
    try FileManager.default.copyItem(at: appURL, to: missingKeyAppURL)
    let missingKeyBundle = try #require(Bundle(url: missingKeyAppURL))
    #expect(
      SparkleUpdateConfiguration.resolve(
        bundle: missingKeyBundle,
        environment: [:],
        sparkleCompiledIn: true
      ) == nil
    )

    try writeFixturePlist(
      feedURL: "http://github.com/meqiangxu/PurePT/appcast.xml", publicKey: validKey)
    let insecureFeedAppURL = tempRoot.appendingPathComponent("InsecureFeed.app")
    try FileManager.default.copyItem(at: appURL, to: insecureFeedAppURL)
    let insecureBundle = try #require(Bundle(url: insecureFeedAppURL))
    #expect(
      SparkleUpdateConfiguration.resolve(
        bundle: insecureBundle,
        environment: [:],
        sparkleCompiledIn: true
      ) == nil
    )
  }

  @Test("AppState delegates to InAppUpdating, syncs preferences, and prevents double polling")
  @MainActor
  func appStateInAppUpdaterDelegationAndPreferenceSync() async throws {
    let fallbackCalls = RequestRecorder()
    let fallbackChecker = MockUpdateChecker { _ in
      fallbackCalls.append(
        URLRequest(url: try #require(URL(string: "https://example.invalid/fallback")))
      )
      return .upToDate(
        currentVersion: SemanticVersion(major: 1, minor: 0, patch: 0),
        latestVersion: SemanticVersion(major: 1, minor: 0, patch: 0)
      )
    }
    let mockUpdater = MockInAppUpdater()
    let (defaults, suiteName) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      updateChecker: fallbackChecker,
      inAppUpdater: mockUpdater,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "10"
    )

    #expect(!appState.isUsingInAppUpdater)
    let started = appState.startInAppUpdaterIfNeeded()
    #expect(started)
    #expect(mockUpdater.startCalls == 1)
    #expect(appState.isUsingInAppUpdater)
    #expect(appState.canCheckForUpdates)
    #expect(mockUpdater.automaticallyChecksForUpdates)
    #expect(mockUpdater.updateCheckInterval == 86_400)
    #expect(mockUpdater.backgroundCheckCalls == 0)

    appState.autoCheckForUpdates = false
    #expect(!mockUpdater.automaticallyChecksForUpdates)

    appState.updateCheckFrequency = .weekly
    #expect(mockUpdater.updateCheckInterval == 7 * 86_400)

    let didFallbackPoll = await appState.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: true)
    #expect(!didFallbackPoll)
    #expect(fallbackCalls.requests.isEmpty)

    await appState.checkForUpdates(presentSheet: true)
    #expect(mockUpdater.checkForUpdatesCalls == 1)
    #expect(!appState.isUpdateSheetPresented)
    #expect(fallbackCalls.requests.isEmpty)

    mockUpdater.setCanCheckForUpdates(false)
    #expect(!appState.canCheckForUpdates)
    await appState.checkForUpdates(presentSheet: true)
    #expect(mockUpdater.checkForUpdatesCalls == 1)

    let completedAt = Date(timeIntervalSince1970: 1_700_005_000)
    mockUpdater.simulateCycleCompletion(at: completedAt)
    #expect(appState.lastUpdateCheckAt == completedAt)
  }

  @Test("AppState triggers Sparkle background check once on launch and falls back on start error")
  @MainActor
  func appStateInAppUpdaterOnLaunchAndFallbackOnFailure() async throws {
    let (launchDefaults, launchSuite) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: launchDefaults, suiteName: launchSuite) }
    launchDefaults.set(
      UpdateCheckFrequency.onLaunch.rawValue, forKey: "PurePT.updateCheckFrequency")

    let launchUpdater = MockInAppUpdater()
    let launchState = AppState(
      userDefaults: launchDefaults,
      autoStartPolling: false,
      inAppUpdater: launchUpdater
    )
    #expect(launchState.startInAppUpdaterIfNeeded())
    #expect(!launchUpdater.automaticallyChecksForUpdates)
    #expect(launchUpdater.backgroundCheckCalls == 1)
    #expect(launchState.startInAppUpdaterIfNeeded())
    #expect(launchUpdater.backgroundCheckCalls == 1)

    launchState.updateCheckFrequency = .daily
    #expect(launchUpdater.automaticallyChecksForUpdates)
    #expect(launchUpdater.updateCheckInterval == 86_400)

    launchState.updateCheckFrequency = .onLaunch
    #expect(!launchUpdater.automaticallyChecksForUpdates)

    launchState.updateCheckFrequency = .weekly
    #expect(launchUpdater.automaticallyChecksForUpdates)
    #expect(launchUpdater.updateCheckInterval == 7 * 86_400)

    let fallbackCalls = RequestRecorder()
    let fallbackChecker = MockUpdateChecker { _ in
      fallbackCalls.append(
        URLRequest(url: try #require(URL(string: "https://example.invalid/fallback")))
      )
      return .upToDate(
        currentVersion: SemanticVersion(major: 1, minor: 0, patch: 0),
        latestVersion: SemanticVersion(major: 1, minor: 0, patch: 0)
      )
    }
    let failingUpdater = MockInAppUpdater()
    failingUpdater.shouldSucceedStart = false
    let (failDefaults, failSuite) = try makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: failDefaults, suiteName: failSuite) }

    let failState = AppState(
      userDefaults: failDefaults,
      autoStartPolling: false,
      updateChecker: fallbackChecker,
      inAppUpdater: failingUpdater,
      currentAppVersion: "1.0.0",
      currentAppBuildNumber: "1"
    )
    #expect(!failState.startInAppUpdaterIfNeeded())
    #expect(!failState.isUsingInAppUpdater)
    #expect(failState.canCheckForUpdates)

    await failState.checkForUpdates(presentSheet: false)
    #expect(fallbackCalls.requests.count == 1)
  }

  @Test("SparkleUpdaterFactory returns nil when unconfigured and constructs updater when valid")
  @MainActor
  func sparkleUpdaterFactoryConfigurationGuards() throws {
    #expect(SparkleUpdaterFactory.makeDefaultIfConfigured(bundle: .main, environment: [:]) == nil)

    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-sparkle-factory-\(UUID().uuidString)")
    let appURL = tempRoot.appendingPathComponent("FactoryFixture.app")
    let contentsURL = appURL.appendingPathComponent("Contents")
    let frameworksURL = contentsURL.appendingPathComponent("Frameworks/Sparkle.framework")
    try FileManager.default.createDirectory(at: frameworksURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    func writeInfoPlist(feedURL: String?, publicKey: String?) throws {
      var dict: [String: Any] = [
        "CFBundleIdentifier": "com.purept.factoryfixture",
        "CFBundleShortVersionString": "1.3.0",
        "CFBundleVersion": "1",
      ]
      if let feedURL { dict["SUFeedURL"] = feedURL }
      if let publicKey { dict["SUPublicEDKey"] = publicKey }
      let data = try PropertyListSerialization.data(
        fromPropertyList: dict,
        format: .xml,
        options: 0
      )
      try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
    }

    let validKey = Data(repeating: 0x3B, count: 32).base64EncodedString()
    try writeInfoPlist(
      feedURL: SparkleUpdateConfiguration.defaultFeedURLString,
      publicKey: validKey
    )
    let validBundle = try #require(Bundle(url: appURL))

    #expect(
      SparkleUpdaterFactory.makeDefaultIfConfigured(
        bundle: validBundle,
        environment: [AppLaunchConfiguration.smokeTestEnvKey: "1"]
      ) == nil
    )

    let noKeyAppURL = tempRoot.appendingPathComponent("NoKey.app")
    try FileManager.default.copyItem(at: appURL, to: noKeyAppURL)
    let noKeyPlist: [String: Any] = [
      "CFBundleIdentifier": "com.purept.nokey",
      "CFBundleShortVersionString": "1.3.0",
      "CFBundleVersion": "1",
      "SUFeedURL": SparkleUpdateConfiguration.defaultFeedURLString,
    ]
    let noKeyData = try PropertyListSerialization.data(
      fromPropertyList: noKeyPlist,
      format: .xml,
      options: 0
    )
    try noKeyData.write(to: noKeyAppURL.appendingPathComponent("Contents/Info.plist"))
    let noKeyBundle = try #require(Bundle(url: noKeyAppURL))
    #expect(
      SparkleUpdaterFactory.makeDefaultIfConfigured(bundle: noKeyBundle, environment: [:]) == nil
    )

    let httpAppURL = tempRoot.appendingPathComponent("InsecureFeed.app")
    try FileManager.default.copyItem(at: appURL, to: httpAppURL)
    let httpPlist: [String: Any] = [
      "CFBundleIdentifier": "com.purept.http",
      "CFBundleShortVersionString": "1.3.0",
      "CFBundleVersion": "1",
      "SUFeedURL": "http://github.com/meqiangxu/PurePT/appcast.xml",
      "SUPublicEDKey": validKey,
    ]
    let httpData = try PropertyListSerialization.data(
      fromPropertyList: httpPlist,
      format: .xml,
      options: 0
    )
    try httpData.write(to: httpAppURL.appendingPathComponent("Contents/Info.plist"))
    let httpBundle = try #require(Bundle(url: httpAppURL))
    #expect(
      SparkleUpdaterFactory.makeDefaultIfConfigured(bundle: httpBundle, environment: [:]) == nil
    )

    let noFwAppURL = tempRoot.appendingPathComponent("NoFramework.app")
    try FileManager.default.copyItem(at: appURL, to: noFwAppURL)
    try FileManager.default.removeItem(
      at: noFwAppURL.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
    )
    let noFwBundle = try #require(Bundle(url: noFwAppURL))
    #expect(
      SparkleUpdaterFactory.makeDefaultIfConfigured(bundle: noFwBundle, environment: [:]) == nil
    )

    let result = SparkleUpdaterFactory.makeDefaultIfConfigured(
      bundle: validBundle,
      environment: [:]
    )
    #if canImport(Sparkle)
      let updater = try #require(result as? SparkleInAppUpdater)
      #expect(!updater.isActive)
      #expect(!updater.canCheckForUpdates)
    #else
      #expect(result == nil)
    #endif
  }

  #if canImport(Sparkle)
    @Test("SparkleInAppUpdater guards inactive checks and fails gracefully outside app bundle")
    @MainActor
    func sparkleInAppUpdaterInactiveAndIdempotentStartGuards() throws {
      let feedURL = try #require(URL(string: SparkleUpdateConfiguration.defaultFeedURLString))
      let validKey = Data(repeating: 0x4C, count: 32).base64EncodedString()
      let config = SparkleUpdateConfiguration(feedURL: feedURL, publicEDKey: validKey)
      let updater = SparkleInAppUpdater(configuration: config)

      #expect(!updater.isActive)
      #expect(!updater.canCheckForUpdates)

      updater.checkForUpdates()
      updater.checkForUpdatesInBackground()
      #expect(!updater.isActive)

      var stateChangeCount = 0
      updater.onStateChange = { stateChangeCount += 1 }

      let firstStart = updater.startIfNeeded()
      #expect(!firstStart)
      #expect(!updater.isActive)
      #expect(!updater.canCheckForUpdates)
      #expect(stateChangeCount == 1)

      let secondStart = updater.startIfNeeded()
      #expect(!secondStart)
      #expect(stateChangeCount == 1)
    }
  #endif

  @Test("Sparkle update status captions are localized in en, es, and zh-Hans")
  func sparkleStatusCaptionsLocalization() {
    let sparkleEn = "Automatic in-app updates with EdDSA signature verification are enabled."
    let fallbackEn = "Uses GitHub Releases in browser when signed in-app updates are unavailable."

    L10n.withLanguageMode(.english) {
      #expect(L10n.string(sparkleEn) == sparkleEn)
      #expect(L10n.string(fallbackEn) == fallbackEn)
    }
    L10n.withLanguageMode(.spanish) {
      let sparkleEs =
        "Las actualizaciones automáticas en la app con verificación de firma EdDSA "
        + "están activadas."
      let fallbackEs =
        "Usa GitHub Releases en el navegador cuando las actualizaciones firmadas en la app "
        + "no están disponibles."
      #expect(L10n.string(sparkleEn) == sparkleEs)
      #expect(L10n.string(fallbackEn) == fallbackEs)
    }
    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(L10n.string(sparkleEn) == "已启用带 EdDSA 签名验证的应用内自动更新。")
      #expect(
        L10n.string(fallbackEn)
          == "当签名应用内更新不可用时，将通过浏览器检查 GitHub Releases。"
      )
    }
  }
}
