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

/// Lifecycle state for testing connectivity against the configured server profile.
enum MobileServerTestState: Equatable, Sendable {
  case idle
  case testing
  case succeeded(ServerConnectionTestSummary)
  case failed(ServerConnectionDiagnosis)
}

/// Observable state model for the PurePT iPhone and iPad application shell.
@MainActor
@Observable
final class MobileShellModel {
  let appVersion: String
  let operatingSystemName: String
  let ptSafeModeEnabled: Bool
  let usesStubBackend: Bool
  let transferBrowser: RemoteTransferBrowser

  private(set) var resourceStatus: MobileCoreResourceStatus
  private(set) var probeState: BackendProbeState = .idle

  private(set) var savedServer: SavedServerState?
  private(set) var storeLoadError: String?
  private(set) var serverTestState: MobileServerTestState = .idle
  private(set) var lastActionError: String?

  private let environment: MobileAppEnvironment
  private let serverController: SingleServerProfileController
  private var serverTestGeneration: UInt64 = 0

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
    self.serverController = environment.makeServerController()
    self.transferBrowser = RemoteTransferBrowser(
      backendFactory: environment.backendFactory,
      initialSceneActivity: .inactive
    )
    self.appVersion = Self.resolveAppVersion()
    self.operatingSystemName = CorePlatformAdapter.operatingSystemName
    self.ptSafeModeEnabled = environment.store.isPTSafeModeEnabled()
    self.usesStubBackend = environment.usesStubBackendByDefault
    self.resourceStatus = environment.resourceChecker()
    reloadSavedServer()
  }

  /// Forwards app foreground/background transitions to the remote transfer browser.
  func handleSceneActivity(_ activity: TransferSceneActivity) {
    transferBrowser.setSceneActivity(activity)
  }

  private func syncTransferBrowserServer() {
    if let storeLoadError {
      transferBrowser.configureUnavailable(message: storeLoadError)
    } else if let saved = savedServer {
      if let warning = saved.credentialLoadWarning {
        transferBrowser.configureUnavailable(message: warning)
      } else {
        transferBrowser.configureServer(saved.profile)
      }
    } else {
      transferBrowser.configureServer(nil)
    }
  }

  /// Reloads the single persisted server profile and its local Keychain credential status.
  func reloadSavedServer() {
    serverTestGeneration &+= 1
    serverTestState = .idle
    switch serverController.loadSavedServer() {
    case .empty:
      savedServer = nil
      storeLoadError = nil
    case .loaded(let state):
      savedServer = state
      storeLoadError = nil
    case .corruptStore(let detail):
      savedServer = nil
      storeLoadError = detail
    }
    syncTransferBrowserServer()
  }

  /// Re-evaluates `PurePTCore` localization and tracker error dictionary lookup.
  func refreshResourceStatus() {
    resourceStatus = environment.resourceChecker()
  }

  /// Tests connectivity against the currently saved server profile.
  func testSavedServerConnection() async {
    if savedServer?.credentialLoadWarning != nil {
      reloadSavedServer()
      if let warning = savedServer?.credentialLoadWarning {
        lastActionError = warning
        return
      }
      lastActionError = nil
    }
    guard let current = savedServer else { return }
    serverTestGeneration &+= 1
    let generation = serverTestGeneration
    let targetID = current.profile.id
    serverTestState = .testing
    let result = await serverController.testConnection(
      profile: current.profile,
      usedStubBackend: usesStubBackend
    )
    guard generation == serverTestGeneration, savedServer?.profile.id == targetID else {
      return
    }
    switch result {
    case .success(let summary):
      serverTestState = .succeeded(summary)
    case .failure(let diagnosis):
      serverTestState = .failed(diagnosis)
    }
  }

  private func editorProfile(
    matching expected: ServerProfile?, recoverPassword: Bool
  ) throws(SingleServerSaveError) -> ServerProfile? {
    let changed = SingleServerSaveError.persistenceFailed(
      L10n.string("The server configuration changed while testing. Please try again."))
    guard expected == savedServer?.profile else { throw changed }
    guard recoverPassword, let warning = savedServer?.credentialLoadWarning, var expected else {
      return expected
    }
    // A previously unreadable password may now belong to a different endpoint under the same ID.
    let current: ServerProfile
    do {
      current = try environment.store.resolveProfile(id: expected.id)
    } catch {
      throw .persistenceFailed(warning)
    }
    expected.password = current.password
    guard expected == current else { throw changed }
    return current
  }

  /// Validates and tests a server draft without mutating persisted metadata or Keychain.
  func testDraftConnection(
    _ draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    expectedProfile: ServerProfile?
  ) async -> Result<ServerConnectionTestSummary, SingleServerSaveError> {
    let snapshot: ServerProfile?
    do {
      snapshot = try editorProfile(
        matching: expectedProfile, recoverPassword: draft.credentialMode == .keepExisting)
    } catch {
      return .failure(error)
    }
    return await serverController.testConnection(
      draft: draft,
      mode: mode,
      existingProfile: snapshot,
      usedStubBackend: usesStubBackend
    )
  }

  /// Saves a new, edited, or replacement server while preserving the working profile on failure.
  func saveServer(
    draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    expectedProfile: ServerProfile? = nil,
    verifyConnection: Bool = true
  ) async -> Result<SavedServerResult, SingleServerSaveError> {
    let snapshot = savedServer?.profile
    let expected: ServerProfile?
    do {
      expected = try editorProfile(matching: expectedProfile ?? snapshot, recoverPassword: true)
    } catch {
      return .failure(error)
    }
    let result = await serverController.saveServer(
      draft: draft,
      mode: mode,
      existingProfile: expected,
      verifyConnection: verifyConnection,
      usedStubBackend: usesStubBackend
    )
    if case .success(let savedResult) = result {
      guard savedServer?.profile == snapshot else {
        reloadSavedServer()
        return result
      }
      serverTestGeneration &+= 1
      savedServer = savedResult.state
      storeLoadError = nil
      lastActionError = nil
      if let summary = savedResult.summary {
        serverTestState = .succeeded(summary)
      } else {
        serverTestState = .idle
      }
      syncTransferBrowserServer()
    }
    return result
  }

  /// Removes the saved server profile and only its associated Keychain credentials.
  @discardableResult
  func removeSavedServer(confirmedID: UUID) -> Bool {
    guard let current = savedServer, current.profile.id == confirmedID else {
      lastActionError = L10n.string("Server Changed")
      return false
    }
    do {
      try serverController.removeServer(id: current.profile.id)
      serverTestGeneration &+= 1
      savedServer = nil
      storeLoadError = nil
      lastActionError = nil
      serverTestState = .idle
      syncTransferBrowserServer()
      return true
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      lastActionError = ServerConnectionErrorClassifier.redact(
        rawDetail,
        secrets: [current.profile.password]
      )
      return false
    }
  }

  /// Clears any transient action error alert message.
  func clearLastActionError() {
    lastActionError = nil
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
