import Foundation
import PurePTCore
import SwiftUI
import Testing

@testable import PurePTMobile

@Suite("Issue #665 LabeledContent status helper and diagnostics PT Safe alignment")
struct Issue665LabeledContentAndDiagnosticsTests {
  private final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
      lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
      lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
      lock.withLock { values[key] = nil }
    }
  }

  private struct NoopLocalNetworkProber: LocalNetworkPermissionProbing {
    func checkLocalNetworkAccess(host: String, port: Int) async -> LocalNetworkAccessStatus {
      .allowed
    }
  }

  private static func makeModel(
    sessionConfig: SessionConfig,
    forcedError: (any Error)? = nil
  ) async throws -> (MobileShellModel, StubTorrentBackend) {
    let defaults = try #require(InMemoryDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = ServerProfile(
      name: "Remote Box",
      host: "box.example.org",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "user",
      password: "secret-pass",
      engine: .transmission
    )
    try store.upsertProfile(profile, credentialUpdate: .set)
    let backend = StubTorrentBackend(
      profile: profile,
      sessionConfig: sessionConfig,
      torrents: []
    )
    if let forcedError {
      await backend.setForcedError(forcedError)
    }
    let model = await MainActor.run {
      MobileShellModel(
        environment: .stub(
          backend: backend,
          store: store,
          localNetworkProber: NoopLocalNetworkProber()
        )
      )
    }
    return (model, backend)
  }

  @Test("MobileLabeledStatusValue preserves title and system image")
  @MainActor
  func testMobileLabeledStatusValueStoresProperties() {
    let value = MobileLabeledStatusValue("PT Safe Verified", systemImage: "lock.shield.fill")
    #expect(value.title == "PT Safe Verified")
    #expect(value.systemImage == "lock.shield.fill")
  }

  @Test("Diagnostics PT Safe status aligns with sanitized diagnostics when disconnected")
  @MainActor
  func testDiagnosticsAlignmentWhenDisconnected() async throws {
    let (model, _) = try await Self.makeModel(
      sessionConfig: SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    )
    defer { model.transferBrowser.stopPolling() }

    L10n.withLanguageMode(.english) {
      let status = model.diagnosticsPTSafeStatus
      let diagnostics = model.sanitizedDiagnostics

      #expect(status.policyEnabled)
      #expect(status.policyLabel == "Enabled")
      #expect(status.daemonBadgeTitle == "PT Safe Unavailable")
      #expect(!status.isDaemonVerified)
      #expect(!status.isDaemonUnsafe)
      #expect(diagnostics.ptSafeModeOption == .disconnectedOrUnknown)
      #expect(diagnostics.transmissionFieldValue.hasPrefix("Disconnected"))
    }
  }

  @Test("Diagnostics PT Safe status aligns when verified, unsafe, and disabled")
  @MainActor
  func testDiagnosticsAlignmentAcrossDaemonStates() async throws {
    let (model, backend) = try await Self.makeModel(
      sessionConfig: SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: true,
        pexEnabled: false,
        lpdEnabled: true
      )
    )
    defer { model.transferBrowser.stopPolling() }

    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    L10n.withLanguageMode(.english) {
      let status = model.diagnosticsPTSafeStatus
      let diagnostics = model.sanitizedDiagnostics
      #expect(status.policyEnabled)
      #expect(status.daemonBadgeTitle == "PT Safe Warning")
      #expect(status.isDaemonUnsafe)
      #expect(!status.isDaemonVerified)
      #expect(diagnostics.ptSafeModeOption == .warningShown)
    }

    try await backend.setSession(
      SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    )
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    L10n.withLanguageMode(.english) {
      let status = model.diagnosticsPTSafeStatus
      let diagnostics = model.sanitizedDiagnostics
      #expect(status.policyEnabled)
      #expect(status.daemonBadgeTitle == "PT Safe Verified")
      #expect(status.isDaemonVerified)
      #expect(!status.isDaemonUnsafe)
      #expect(diagnostics.ptSafeModeOption == .enabledSafe)
    }

    model.setPTSafeModeEnabled(false)
    L10n.withLanguageMode(.english) {
      let status = model.diagnosticsPTSafeStatus
      let diagnostics = model.sanitizedDiagnostics
      #expect(!status.policyEnabled)
      #expect(status.policyLabel == "Disabled")
      #expect(status.daemonBadgeTitle == "PT Safe Verified")
      #expect(status.isDaemonVerified)
      #expect(diagnostics.ptSafeModeOption == .disabledInSettings)
      #expect(diagnostics.daemonSafetyNote == "PT Safe (DHT/PEX/LPD disabled)")
    }
  }

  @Test("Diagnostics PT Safe status falls back cleanly after transport failure")
  @MainActor
  func testDiagnosticsAlignmentAfterDisconnectError() async throws {
    let (model, backend) = try await Self.makeModel(
      sessionConfig: SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    )
    defer { model.transferBrowser.stopPolling() }

    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.diagnosticsPTSafeStatus.isDaemonVerified)

    await backend.setForcedError(URLError(.cannotConnectToHost))
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)

    L10n.withLanguageMode(.english) {
      let status = model.diagnosticsPTSafeStatus
      let diagnostics = model.sanitizedDiagnostics
      #expect(status.policyEnabled)
      #expect(status.daemonBadgeTitle == "PT Safe Unavailable")
      #expect(!status.isDaemonVerified)
      #expect(!status.isDaemonUnsafe)
      #expect(diagnostics.ptSafeModeOption == .disconnectedOrUnknown)
    }
  }

  @Test("Diagnostics PT Safe status reports neutral checking state while test is in flight")
  @MainActor
  func testDiagnosticsAlignmentWhileServerTestInFlight() async throws {
    final class GatedTransport: RPCTransport, @unchecked Sendable {
      private let lock = NSLock()
      private var pending: CheckedContinuation<(Data, URLResponse), Error>?
      private var entryWaiter: CheckedContinuation<Void, Never>?
      private var didEnter = false

      func waitForEntry() async {
        await withCheckedContinuation { continuation in
          lock.lock()
          if didEnter {
            lock.unlock()
            continuation.resume()
            return
          }
          entryWaiter = continuation
          lock.unlock()
        }
      }

      func resumeWithTimeout() {
        lock.lock()
        let continuation = pending
        pending = nil
        lock.unlock()
        continuation?.resume(throwing: URLError(.timedOut))
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
          lock.lock()
          didEnter = true
          pending = continuation
          let waiter = entryWaiter
          entryWaiter = nil
          lock.unlock()
          waiter?.resume()
        }
      }
    }

    let defaults = try #require(InMemoryDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = ServerProfile(
      name: "Remote Box",
      host: "box.example.org",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "user",
      password: "secret-pass",
      engine: .transmission
    )
    try store.upsertProfile(profile, credentialUpdate: .set)
    let backend = StubTorrentBackend(
      profile: profile,
      sessionConfig: SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      ),
      torrents: []
    )
    let transport = GatedTransport()
    let environment = MobileAppEnvironment(
      store: store,
      backendFactory: { _ in backend },
      transportFactory: { _ in transport },
      localNetworkProber: NoopLocalNetworkProber(),
      resourceChecker: MobileCoreResourceStatus.checkLive,
      proStoreClient: StubMobileProStoreClient(),
      sharedEntitlementMirror: .disabled,
      sharedExtensionStateMirror: .disabled,
      usesStubBackendByDefault: false,
      syncGlobalLanguageMode: false
    )
    let model = MobileShellModel(environment: environment)
    defer { model.transferBrowser.stopPolling() }

    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.diagnosticsPTSafeStatus.isDaemonVerified)

    let serverID = try #require(model.activeServerID)
    let testTask = Task {
      await model.testServerConnection(id: serverID)
    }
    await transport.waitForEntry()

    L10n.withLanguageMode(.english) {
      let status = model.diagnosticsPTSafeStatus
      let diagnostics = model.sanitizedDiagnostics
      #expect(status.policyEnabled)
      #expect(status.daemonBadgeTitle == "Checking...")
      #expect(status.daemonSymbolName == "arrow.triangle.2.circlepath")
      #expect(!status.isDaemonVerified)
      #expect(!status.isDaemonUnsafe)
      #expect(diagnostics.ptSafeModeOption == .disconnectedOrUnknown)
      #expect(diagnostics.transmissionFieldValue.hasPrefix("Connecting"))
    }

    transport.resumeWithTimeout()
    await testTask.value
  }
}
