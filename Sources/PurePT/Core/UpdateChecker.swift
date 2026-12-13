import Foundation

/// SemVer 2.0.0 representation for comparing app and release versions.
struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
  /// Arbitrary-precision non-negative numeric pre-release identifier without leading zeros.
  struct NumericIdentifier:
    Comparable, Equatable, Hashable, Sendable, CustomStringConvertible, ExpressibleByIntegerLiteral
  {
    let rawValue: String

    var description: String { rawValue }

    init(integerLiteral value: Int) {
      self.rawValue = String(max(0, value))
    }

    init?(parsing slice: Substring) {
      guard !slice.isEmpty, slice.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
        return nil
      }
      guard slice.count == 1 || slice.first != "0" else {
        return nil
      }
      self.rawValue = String(slice)
    }

    static func < (lhs: NumericIdentifier, rhs: NumericIdentifier) -> Bool {
      if lhs.rawValue.count != rhs.rawValue.count {
        return lhs.rawValue.count < rhs.rawValue.count
      }
      return lhs.rawValue.utf8.lexicographicallyPrecedes(rhs.rawValue.utf8)
    }
  }

  /// Pre-release dot-separated identifier per SemVer 2.0.0 precedence rules.
  enum PrereleaseIdentifier: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case numeric(NumericIdentifier)
    case alphanumeric(String)

    var description: String {
      switch self {
      case .numeric(let value):
        return value.description
      case .alphanumeric(let value):
        return value
      }
    }

    static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
      switch (lhs, rhs) {
      case (.numeric(let lhsNum), .numeric(let rhsNum)):
        return lhsNum < rhsNum
      case (.alphanumeric(let lhsText), .alphanumeric(let rhsText)):
        return lhsText.utf8.lexicographicallyPrecedes(rhsText.utf8)
      case (.numeric, .alphanumeric):
        return true
      case (.alphanumeric, .numeric):
        return false
      }
    }
  }

  let major: Int
  let minor: Int
  let patch: Int
  let prerelease: [PrereleaseIdentifier]

  var description: String {
    let base = "\(major).\(minor).\(patch)"
    guard !prerelease.isEmpty else { return base }
    let suffix = prerelease.map(\.description).joined(separator: ".")
    return "\(base)-\(suffix)"
  }

  /// Creates a `SemanticVersion` from explicit numeric and pre-release components.
  init(
    major: Int,
    minor: Int,
    patch: Int,
    prerelease: [PrereleaseIdentifier] = []
  ) {
    self.major = major
    self.minor = minor
    self.patch = patch
    self.prerelease = prerelease
  }

  /// Parses a semantic version string with optional leading `v`, pre-release, and build metadata.
  init?(_ raw: String) {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      trimmed.removeFirst()
    }
    guard !trimmed.isEmpty else { return nil }

    // Strip and validate build metadata (`+...`), which does not affect precedence.
    let versionWithoutBuild: String
    if let plusIndex = trimmed.firstIndex(of: "+") {
      let buildMetadata = String(trimmed[trimmed.index(after: plusIndex)...])
      guard Self.isValidDotSeparatedIdentifiers(buildMetadata) else { return nil }
      versionWithoutBuild = String(trimmed[..<plusIndex])
    } else {
      versionWithoutBuild = trimmed
    }

    let corePart: String
    let prereleaseIdentifiers: [PrereleaseIdentifier]
    if let hyphenIndex = versionWithoutBuild.firstIndex(of: "-") {
      corePart = String(versionWithoutBuild[..<hyphenIndex])
      let prePart = String(versionWithoutBuild[versionWithoutBuild.index(after: hyphenIndex)...])
      guard let parsedPre = Self.parsePrereleaseIdentifiers(prePart) else { return nil }
      prereleaseIdentifiers = parsedPre
    } else {
      corePart = versionWithoutBuild
      prereleaseIdentifiers = []
    }

    let components = corePart.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count == 2 || components.count == 3 else { return nil }
    guard
      let parsedMajor = Self.parseASCIINonNegativeInt(components[0]),
      let parsedMinor = Self.parseASCIINonNegativeInt(components[1])
    else {
      return nil
    }
    let parsedPatch: Int
    if components.count == 3 {
      guard let patchValue = Self.parseASCIINonNegativeInt(components[2]) else { return nil }
      parsedPatch = patchValue
    } else {
      parsedPatch = 0
    }

    self.major = parsedMajor
    self.minor = parsedMinor
    self.patch = parsedPatch
    self.prerelease = prereleaseIdentifiers
  }

  static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

    if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty {
      return false
    }
    if lhs.prerelease.isEmpty {
      return false
    }
    if rhs.prerelease.isEmpty {
      return true
    }

    let count = min(lhs.prerelease.count, rhs.prerelease.count)
    for index in 0..<count where lhs.prerelease[index] != rhs.prerelease[index] {
      return lhs.prerelease[index] < rhs.prerelease[index]
    }
    return lhs.prerelease.count < rhs.prerelease.count
  }

  private static func isAllASCIIDigits(_ slice: Substring) -> Bool {
    !slice.isEmpty && slice.allSatisfy { $0 >= "0" && $0 <= "9" }
  }

  private static func parseASCIINonNegativeInt(_ slice: Substring) -> Int? {
    guard isAllASCIIDigits(slice), slice.count == 1 || slice.first != "0" else {
      return nil
    }
    return Int(slice)
  }

  private static func isValidDotSeparatedIdentifiers(_ raw: String) -> Bool {
    guard !raw.isEmpty else { return false }
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    return parts.allSatisfy { isValidIdentifier($0) }
  }

  private static func parsePrereleaseIdentifiers(_ raw: String) -> [PrereleaseIdentifier]? {
    guard !raw.isEmpty else { return nil }
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    var parsed: [PrereleaseIdentifier] = []
    parsed.reserveCapacity(parts.count)

    for part in parts {
      guard isValidIdentifier(part) else { return nil }
      if isAllASCIIDigits(part) {
        guard let numeric = NumericIdentifier(parsing: part) else { return nil }
        parsed.append(.numeric(numeric))
      } else {
        parsed.append(.alphanumeric(String(part)))
      }
    }
    return parsed
  }

  private static func isValidIdentifier(_ slice: Substring) -> Bool {
    guard !slice.isEmpty else { return false }
    return slice.allSatisfy { char in
      (char >= "0" && char <= "9")
        || (char >= "A" && char <= "Z")
        || (char >= "a" && char <= "z")
        || char == "-"
    }
  }
}

/// Decoded payload from GitHub's `/releases/latest` REST endpoint.
struct GitHubRelease: Decodable, Equatable, Sendable {
  /// Downloadable release asset entry attached to a GitHub release.
  struct Asset: Decodable, Equatable, Sendable {
    let name: String
    let browserDownloadURL: String
    let size: Int?

    private enum CodingKeys: String, CodingKey {
      case name
      case browserDownloadURL = "browser_download_url"
      case size
    }
  }

  let tagName: String
  let name: String?
  let body: String?
  let htmlURL: String
  let draft: Bool
  let prerelease: Bool
  let publishedAt: Date?
  let assets: [Asset]

  private enum CodingKeys: String, CodingKey {
    case tagName = "tag_name"
    case name
    case body
    case htmlURL = "html_url"
    case draft
    case prerelease
    case publishedAt = "published_at"
    case assets
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    tagName = try container.decode(String.self, forKey: .tagName)
    name = try container.decodeIfPresent(String.self, forKey: .name)
    body = try container.decodeIfPresent(String.self, forKey: .body)
    htmlURL = try container.decode(String.self, forKey: .htmlURL)
    draft = try container.decodeIfPresent(Bool.self, forKey: .draft) ?? false
    prerelease = try container.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
    publishedAt = try container.decodeIfPresent(Date.self, forKey: .publishedAt)
    assets = try container.decodeIfPresent([Asset].self, forKey: .assets) ?? []
  }
}

/// Metadata describing a newer PurePT release available for download.
struct UpdateReleaseInfo: Equatable, Sendable {
  let currentVersion: SemanticVersion
  let latestVersion: SemanticVersion
  let releaseName: String
  let releaseNotes: String
  let releasePageURL: URL
  let downloadURL: URL
  let publishedAt: Date?
}

/// Outcome returned after checking GitHub Releases for updates.
enum UpdateCheckResult: Equatable, Sendable {
  case updateAvailable(UpdateReleaseInfo)
  case upToDate(currentVersion: SemanticVersion, latestVersion: SemanticVersion)
}

/// Localized errors surfaced during an update check.
enum UpdateCheckError: LocalizedError, Equatable, Sendable {
  case invalidCurrentVersion(String)
  case noPublishedRelease
  case rateLimited(retryAfterSeconds: Int?)
  case httpError(statusCode: Int)
  case invalidReleaseVersion(String)
  case insecureReleaseURL
  case decodingError(String)
  case networkError(String)

  var errorDescription: String? {
    switch self {
    case .invalidCurrentVersion(let version):
      return L10n.format("Current app version (%@) could not be parsed.", version)
    case .noPublishedRelease:
      return L10n.string("No published releases were found on GitHub yet.")
    case .rateLimited(let retryAfterSeconds):
      if let retryAfterSeconds, retryAfterSeconds > 0 {
        return L10n.format(
          "GitHub API rate limit reached. Please try again in %lld seconds.",
          retryAfterSeconds
        )
      }
      return L10n.string("GitHub API rate limit reached. Please try again later.")
    case .httpError(let statusCode):
      return L10n.format("GitHub returned HTTP %lld while checking for updates.", statusCode)
    case .invalidReleaseVersion(let tag):
      return L10n.format("Latest GitHub release tag (%@) is not a valid version.", tag)
    case .insecureReleaseURL:
      return L10n.string("GitHub release metadata contained an insecure download URL.")
    case .decodingError(let detail):
      return L10n.format(
        "Could not parse GitHub release metadata: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .networkError(let detail):
      return L10n.format(
        "Unable to reach GitHub Releases: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    }
  }
}

/// Abstraction enabling unit-testable update checking.
protocol UpdateChecking: Sendable {
  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult
}

/// Rejects HTTP downgrades and non-GitHub redirect targets on update checks.
final class GitHubRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  static func allowedRedirectRequest(for request: URLRequest) -> URLRequest? {
    guard let url = request.url, GitHubUpdateChecker.isAllowedGitHubURL(url) else {
      return nil
    }
    return request
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(Self.allowedRedirectRequest(for: request))
  }
}

/// Queries GitHub Releases to check whether a newer version of PurePT is available.
struct GitHubUpdateChecker: UpdateChecking, Sendable {
  typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  static let defaultRepository = "meqiangxu/PurePT"
  static let allowedGitHubHosts: Set<String> = [
    "api.github.com",
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
  ]

  private static let redirectGuardDelegate = GitHubRedirectGuardDelegate()
  private static let defaultSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 20
    return URLSession(
      configuration: configuration,
      delegate: redirectGuardDelegate,
      delegateQueue: nil
    )
  }()

  let repository: String
  private let dataLoader: DataLoader

  init(
    repository: String = GitHubUpdateChecker.defaultRepository,
    dataLoader: DataLoader? = nil
  ) {
    self.repository = repository
    self.dataLoader =
      dataLoader
      ?? { request in
        try await Self.defaultSession.data(for: request)
      }
  }

  static func normalizedRepository(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count == 2 else { return nil }
    for segment in segments {
      guard !segment.isEmpty, segment != ".", segment != ".." else { return nil }
      let validChars = segment.allSatisfy { char in
        (char >= "A" && char <= "Z")
          || (char >= "a" && char <= "z")
          || (char >= "0" && char <= "9")
          || char == "."
          || char == "_"
          || char == "-"
      }
      guard validChars else { return nil }
    }
    return trimmed
  }

  static func isValidRepository(_ raw: String) -> Bool {
    normalizedRepository(raw) != nil
  }

  static func isAllowedGitHubURL(_ url: URL) -> Bool {
    guard
      url.scheme?.lowercased() == "https",
      let host = url.host?.lowercased(),
      !host.isEmpty,
      allowedGitHubHosts.contains(host),
      url.user == nil,
      url.password == nil,
      url.port == nil || url.port == 443
    else {
      return false
    }
    return true
  }

  func checkForUpdates(currentVersion: String) async throws -> UpdateCheckResult {
    guard let localVersion = SemanticVersion(currentVersion) else {
      throw UpdateCheckError.invalidCurrentVersion(currentVersion)
    }

    guard let validatedRepo = Self.normalizedRepository(repository) else {
      throw UpdateCheckError.networkError("Invalid repository URL.")
    }

    var endpointComponents = URLComponents()
    endpointComponents.scheme = "https"
    endpointComponents.host = "api.github.com"
    endpointComponents.path = "/repos/\(validatedRepo)/releases/latest"
    guard let endpointURL = endpointComponents.url else {
      throw UpdateCheckError.networkError("Invalid repository URL.")
    }

    var request = URLRequest(url: endpointURL)
    request.httpMethod = "GET"
    request.timeoutInterval = 15
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    request.setValue("PurePT/\(localVersion.description)", forHTTPHeaderField: "User-Agent")

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await dataLoader(request)
    } catch {
      throw UpdateCheckError.networkError(error.localizedDescription)
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      throw UpdateCheckError.networkError("Unexpected non-HTTP response.")
    }

    guard let finalURL = httpResponse.url, Self.isAllowedGitHubURL(finalURL) else {
      throw UpdateCheckError.insecureReleaseURL
    }

    try validateHTTPStatus(httpResponse)

    let release = try decodeRelease(from: data)
    guard !release.draft else {
      throw UpdateCheckError.noPublishedRelease
    }

    guard let latestVersion = SemanticVersion(release.tagName) else {
      throw UpdateCheckError.invalidReleaseVersion(release.tagName)
    }

    guard
      let releasePageURL = URL(string: release.htmlURL),
      Self.isAllowedGitHubURL(releasePageURL)
    else {
      throw UpdateCheckError.insecureReleaseURL
    }

    guard latestVersion > localVersion else {
      return .upToDate(currentVersion: localVersion, latestVersion: latestVersion)
    }

    let downloadURL = preferredDownloadURL(from: release.assets, fallback: releasePageURL)
    let trimmedName = release.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let displayName = trimmedName.isEmpty ? "PurePT v\(latestVersion.description)" : trimmedName
    let notes = release.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    return .updateAvailable(
      UpdateReleaseInfo(
        currentVersion: localVersion,
        latestVersion: latestVersion,
        releaseName: displayName,
        releaseNotes: notes,
        releasePageURL: releasePageURL,
        downloadURL: downloadURL,
        publishedAt: release.publishedAt
      )
    )
  }

  private func validateHTTPStatus(_ response: HTTPURLResponse) throws {
    let status = response.statusCode
    if [301, 302, 303, 307, 308].contains(status) {
      let location = response.value(forHTTPHeaderField: "Location")?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard
        let location,
        !location.isEmpty,
        let resolvedURL = URL(string: location, relativeTo: response.url)?.absoluteURL,
        Self.isAllowedGitHubURL(resolvedURL)
      else {
        throw UpdateCheckError.insecureReleaseURL
      }
      throw UpdateCheckError.httpError(statusCode: status)
    }
    if status == 404 {
      throw UpdateCheckError.noPublishedRelease
    }
    if status == 429 {
      throw UpdateCheckError.rateLimited(retryAfterSeconds: parseRetryAfter(response))
    }
    if status == 403 {
      let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if remaining == "0" {
        throw UpdateCheckError.rateLimited(retryAfterSeconds: parseRetryAfter(response))
      }
      throw UpdateCheckError.httpError(statusCode: status)
    }
    guard (200...299).contains(status) else {
      throw UpdateCheckError.httpError(statusCode: status)
    }
  }

  private func parseRetryAfter(_ response: HTTPURLResponse) -> Int? {
    guard let raw = response.value(forHTTPHeaderField: "Retry-After") else {
      return nil
    }
    return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private func decodeRelease(from data: Data) throws -> GitHubRelease {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { dateDecoder in
      let container = try dateDecoder.singleValueContainer()
      let rawDate = try container.decode(String.self)
      if let date = Self.parseISO8601Date(rawDate) {
        return date
      }
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Invalid ISO-8601 date: \(rawDate)"
      )
    }
    do {
      return try decoder.decode(GitHubRelease.self, from: data)
    } catch {
      throw UpdateCheckError.decodingError(error.localizedDescription)
    }
  }

  private static func parseISO8601Date(_ raw: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: raw) {
      return date
    }
    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    return standard.date(from: raw)
  }

  private static let excludedAssetTokens: [String] = [
    "dsym", "symbols", "source", "sources", "src", "sbom",
    "checksum", "checksums", "sha256", "sha512", "metadata",
    "debug", "docs", "doc", "test", "tests",
  ]

  private static let intelArchMarkers: [String] = [
    "x86-64", "x64", "amd64", "intel", "i386",
  ]

  private static let appleSiliconArchMarkers: [String] = [
    "arm64", "aarch64", "apple-silicon", "applesilicon",
  ]

  private struct RankedAssetCandidate {
    let url: URL
    let formatRank: Int
    let archRank: Int
    let originalIndex: Int
  }

  private func preferredDownloadURL(
    from assets: [GitHubRelease.Asset],
    fallback: URL
  ) -> URL {
    let candidates = assets.enumerated().compactMap { index, asset -> RankedAssetCandidate? in
      rankedCandidate(for: asset, originalIndex: index)
    }
    let best = candidates.min { lhs, rhs in
      if lhs.formatRank != rhs.formatRank { return lhs.formatRank < rhs.formatRank }
      if lhs.archRank != rhs.archRank { return lhs.archRank < rhs.archRank }
      return lhs.originalIndex < rhs.originalIndex
    }
    return best?.url ?? fallback
  }

  private func rankedCandidate(
    for asset: GitHubRelease.Asset,
    originalIndex: Int
  ) -> RankedAssetCandidate? {
    guard
      let url = URL(string: asset.browserDownloadURL),
      Self.isAllowedGitHubURL(url)
    else {
      return nil
    }

    let lowercased = asset.name.lowercased()
    let formatRank: Int
    if lowercased.hasSuffix(".dmg") {
      formatRank = 0
    } else if lowercased.hasSuffix(".zip") {
      formatRank = 1
    } else {
      return nil
    }

    let normalized = Self.normalizedDelimitedAssetName(lowercased)
    if lowercased.contains(".dsym")
      || Self.excludedAssetTokens.contains(where: { normalized.contains("-\($0)-") })
    {
      return nil
    }

    let hasAppleSilicon = Self.appleSiliconArchMarkers.contains { normalized.contains("-\($0)-") }
    let hasUniversal = normalized.contains("-universal-")
    let hasIntel = Self.intelArchMarkers.contains { normalized.contains("-\($0)-") }

    if hasIntel && !hasAppleSilicon && !hasUniversal {
      return nil
    }

    let archRank: Int
    if hasAppleSilicon {
      archRank = 0
    } else if hasUniversal {
      archRank = 1
    } else {
      archRank = 2
    }

    return RankedAssetCandidate(
      url: url,
      formatRank: formatRank,
      archRank: archRank,
      originalIndex: originalIndex
    )
  }

  private static func normalizedDelimitedAssetName(_ lowercasedName: String) -> String {
    let replaced = lowercasedName.map { char -> Character in
      if char == "." || char == "_" || char == " " {
        return "-"
      }
      return char
    }
    return "-\(String(replaced))-"
  }
}

/// Reads version and build metadata from the running bundle.
enum AppVersionProvider: Sendable {
  static func shortVersion(bundle: Bundle = .main) -> String {
    let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? "1.0.0" : trimmed
  }

  static func buildNumber(bundle: Bundle = .main) -> String {
    let raw = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? "1" : trimmed
  }
}

/// Frequency options for automatic background update checks.
enum UpdateCheckFrequency: String, CaseIterable, Identifiable, Codable, Sendable {
  case onLaunch
  case daily
  case weekly

  var id: String { rawValue }

  var interval: TimeInterval? {
    switch self {
    case .onLaunch:
      return nil
    case .daily:
      return 86_400
    case .weekly:
      return 7 * 86_400
    }
  }

  /// Whether Sparkle 2 should arm its periodic background timer for this frequency.
  func sparkleAutomaticallyChecksForUpdates(autoCheckEnabled: Bool) -> Bool {
    autoCheckEnabled && self != .onLaunch
  }

  /// Scheduled check interval used when delegating periodic checks to Sparkle 2.
  var sparkleCheckInterval: TimeInterval? {
    interval
  }

  var label: String {
    switch self {
    case .onLaunch:
      return L10n.string("On Launch")
    case .daily:
      return L10n.string("Daily")
    case .weekly:
      return L10n.string("Weekly")
    }
  }
}

/// Pure scheduling and suppression rules for background update checks.
enum UpdateSchedulePolicy: Sendable {
  static let defaultRemindLaterInterval: TimeInterval = 86_400
  static let defaultLaunchCheckDelay: Duration = .seconds(5)
  static let defaultPeriodicPollInterval: Duration = .seconds(3_600)

  static func shouldRunBackgroundCheck(
    autoCheckEnabled: Bool,
    frequency: UpdateCheckFrequency,
    lastCheckAt: Date?,
    now: Date,
    isLaunchCheck: Bool
  ) -> Bool {
    guard autoCheckEnabled else { return false }
    guard let interval = frequency.interval else {
      return isLaunchCheck
    }
    guard let lastCheckAt else { return true }
    return now >= lastCheckAt.addingTimeInterval(interval)
  }

  static func normalizedVersionKey(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else {
      return nil
    }
    return SemanticVersion(trimmed)?.description ?? trimmed
  }

  static func isUpdateSuppressed(
    _ release: UpdateReleaseInfo,
    skippedVersion: String?,
    remindLaterUntil: Date?,
    now: Date
  ) -> Bool {
    if let skipped = normalizedVersionKey(skippedVersion),
      skipped == release.latestVersion.description
    {
      return true
    }
    if let remindLaterUntil, now < remindLaterUntil {
      return true
    }
    return false
  }
}
