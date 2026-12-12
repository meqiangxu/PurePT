import Foundation
import Testing

@testable import PurePT

private actor UpdateCheckGate {
  private var invocationCount: Int = 0
  private var arrivalContinuations: [CheckedContinuation<Void, Never>] = []
  private var releaseContinuations: [CheckedContinuation<UpdateCheckResult, Error>] = []

  var calls: Int {
    invocationCount
  }

  func waitForCall() async {
    if invocationCount > 0 { return }
    await withCheckedContinuation { continuation in
      arrivalContinuations.append(continuation)
    }
  }

  func awaitResult() async throws -> UpdateCheckResult {
    invocationCount += 1
    let arrivals = arrivalContinuations
    arrivalContinuations.removeAll()
    for continuation in arrivals {
      continuation.resume()
    }

    return try await withCheckedThrowingContinuation { continuation in
      releaseContinuations.append(continuation)
    }
  }

  func resolve(with result: Result<UpdateCheckResult, Error>) {
    guard !releaseContinuations.isEmpty else { return }
    let continuation = releaseContinuations.removeFirst()
    switch result {
    case .success(let value):
      continuation.resume(returning: value)
    case .failure(let error):
      continuation.resume(throwing: error)
    }
  }
}

private struct MockUpdateChecker: UpdateChecking {
  let handler: @Sendable (String) async throws -> UpdateCheckResult

  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult {
    try await handler(currentVersion)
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

@Suite("Update Checker & Release Versioning")
struct UpdateCheckerTests {
  private func makeIsolatedDefaults() -> UserDefaults {
    let suiteName = "PurePTTests.UpdateChecker.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defaults.removePersistentDomain(forName: suiteName)
    return defaults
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
    ]
    for input in invalidInputs {
      #expect(SemanticVersion(input) == nil, "Expected nil for invalid SemVer '\(input)'")
    }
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
    let appState = AppState(
      userDefaults: makeIsolatedDefaults(),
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
    await gate.waitForCall()

    #expect(appState.updateCheckState == .checking)
    #expect(appState.isUpdateSheetPresented)
    #expect(appState.isAnyModalSheetPresented)

    // A second concurrent check while `.checking` must be ignored.
    await appState.checkForUpdates(presentSheet: true)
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
    await gate.resolve(with: .success(.updateAvailable(expectedRelease)))
    await firstTask.value

    #expect(appState.updateCheckState == .updateAvailable(expectedRelease))

    // Verify upToDate transition without re-presenting sheet when presentSheet is false.
    appState.isUpdateSheetPresented = false
    let upToDateChecker = MockUpdateChecker { _ in
      .upToDate(
        currentVersion: SemanticVersion(major: 1, minor: 1, patch: 0),
        latestVersion: SemanticVersion(major: 1, minor: 1, patch: 0)
      )
    }
    let upToDateState = AppState(
      userDefaults: makeIsolatedDefaults(),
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
    let failingState = AppState(
      userDefaults: makeIsolatedDefaults(),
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
  }
}
