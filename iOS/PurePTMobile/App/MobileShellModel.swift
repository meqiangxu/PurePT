import Foundation
import Observation
import PurePTCore

/// Summary returned by a backend connectivity verification probe.
struct BackendProbeSummary: Equatable, Sendable {
  let serverName: String
  let engineName: String
  let daemonVersion: String
  let isPTSafe: Bool
  let activeTorrentCount: Int
  let usedStubBackend: Bool
}

/// Lifecycle state for the foundation shell's backend verification probe.
enum BackendProbeState: Equatable, Sendable {
  case idle
  case probing
  case succeeded(BackendProbeSummary)
  case failed(String)
}

/// Observable state model for the PurePT iPhone and iPad foundation shell.
@MainActor
@Observable
final class MobileShellModel {
  let appVersion: String
  let operatingSystemName: String
  let ptSafeModeEnabled: Bool
  let usesStubBackend: Bool

  private(set) var resourceStatus: MobileCoreResourceStatus
  private(set) var probeState: BackendProbeState = .idle

  private let environment: MobileAppEnvironment

  /// Resolves the iOS app version from `CFBundleShortVersionString`, including custom
  /// Personal Team bundle identifiers, falling back to `PurePTBuildInfo.resolveVersion()`.
  nonisolated static func resolveAppVersion(
    bundleIdentifier: String? = Bundle.main.bundleIdentifier,
    infoDictionary: [String: Any]? = Bundle.main.infoDictionary
  ) -> String {
    if let rawVersion = infoDictionary?["CFBundleShortVersionString"] as? String {
      let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
      let core = trimmed.prefix { $0 != "-" && $0 != "+" }
      if core.split(separator: ".").count == 3,
        !trimmed.hasPrefix("v"),
        !trimmed.hasPrefix("V"),
        SemanticVersion(trimmed) != nil
      {
        return trimmed
      }
    }
    return PurePTBuildInfo.resolveVersion(
      bundleIdentifier: bundleIdentifier,
      infoDictionary: infoDictionary
    )
  }

  /// Initializes the shell model against the supplied environment.
  init(environment: MobileAppEnvironment = .live()) {
    self.environment = environment
    self.appVersion = Self.resolveAppVersion()
    self.operatingSystemName = CorePlatformAdapter.operatingSystemName
    self.ptSafeModeEnabled = environment.store.isPTSafeModeEnabled()
    self.usesStubBackend = environment.usesStubBackendByDefault
    self.resourceStatus = environment.resourceChecker()
  }

  /// Re-evaluates `PurePTCore` localization and tracker error dictionary lookup.
  func refreshResourceStatus() {
    resourceStatus = environment.resourceChecker()
  }

  /// Executes a connectivity probe against the injected backend factory.
  func runBackendProbe(profile: ServerProfile? = nil) async {
    let targetProfile = profile ?? StubTorrentBackend.defaultProfile
    let backend = environment.backendFactory(targetProfile)
    await executeProbe(
      using: backend,
      profile: targetProfile,
      usedStubBackend: usesStubBackend || backend is StubTorrentBackend
    )
  }

  /// Probes the injected stub or uses an offline fixture in live mode.
  func runStubVerificationProbe() async {
    let backend: any TorrentBackend =
      usesStubBackend
      ? environment.backendFactory(StubTorrentBackend.defaultProfile)
      : StubTorrentBackend()
    await executeProbe(using: backend, profile: backend.currentProfile, usedStubBackend: true)
  }

  private func executeProbe(
    using backend: any TorrentBackend,
    profile: ServerProfile,
    usedStubBackend: Bool
  ) async {
    probeState = .probing
    do {
      async let sessionTask = backend.getSession()
      async let statsTask = backend.getSessionStats()
      let (session, stats) = try await (sessionTask, statsTask)
      let isPTSafe = !session.dhtEnabled && !session.pexEnabled && !session.lpdEnabled
      let summary = BackendProbeSummary(
        serverName: profile.name,
        engineName: profile.engine.displayName,
        daemonVersion: session.version.isEmpty ? "Unknown" : session.version,
        isPTSafe: isPTSafe,
        activeTorrentCount: stats.activeTorrentCount,
        usedStubBackend: usedStubBackend
      )
      probeState = .succeeded(summary)
    } catch {
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      probeState = .failed(SensitiveTextRedactor.redactSensitiveText(rawMessage))
    }
  }
}
