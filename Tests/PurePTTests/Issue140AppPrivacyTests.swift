import Foundation
import PurePTCore
import Testing

@testable import PurePT

private struct SecretThrowingError: LocalizedError {
  let message: String

  var errorDescription: String? {
    message
  }
}

private final class ThrowingRPCTransport: RPCTransport, @unchecked Sendable {
  let errorToThrow: Error

  init(errorToThrow: Error) {
    self.errorToThrow = errorToThrow
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    throw errorToThrow
  }
}

private final class FailingCredentialStore: CredentialStoring, @unchecked Sendable {
  let errorToThrow: Error

  init(errorToThrow: Error) {
    self.errorToThrow = errorToThrow
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    nil
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    throw errorToThrow
  }

  func deletePassword(for profileID: UUID) throws {
    throw errorToThrow
  }
}

@Suite("Issue #140 App Privacy & Redaction")
struct Issue140AppPrivacyTests {
  @Test("AppState.buildSanitizedDiagnostics includes fleet summary and zero profile leaks")
  @MainActor
  func sanitizedDiagnosticsFleetSummaryAndPrivacy() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue140-diagnostics-fleet"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let selected = ServerProfile(
      name: "SecretSelectedNAS",
      host: "10.1.2.3",
      fleetMonitoringEnabled: false,
      engine: .transmission
    )
    let monitoredQB = ServerProfile(
      name: "SecretQBSeedbox",
      host: "qb.secret.example.org",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let unmonitoredTX = ServerProfile(
      name: "SecretUnmonitoredTX",
      host: "tx.secret.example.org",
      fleetMonitoringEnabled: false,
      engine: .transmission
    )

    let state = AppState(
      profiles: [selected, monitoredQB, unmonitoredTX],
      selectedProfileID: selected.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let diagnostics = state.buildSanitizedDiagnostics()
    #expect(
      diagnostics.fleetSummaryLine == "Fleet: 2/3 monitored (Transmission: 2, qBittorrent: 1)"
    )
    #expect(
      diagnostics.formattedSummary.contains(
        "Fleet: 2/3 monitored (Transmission: 2, qBittorrent: 1)"
      )
    )
    #expect(diagnostics.formattedSummary.contains("Daemon: "))
    #expect(!diagnostics.formattedSummary.contains("SecretSelectedNAS"))
    #expect(!diagnostics.formattedSummary.contains("SecretQBSeedbox"))
    #expect(!diagnostics.formattedSummary.contains("SecretUnmonitoredTX"))
    #expect(!diagnostics.formattedSummary.contains("qb.secret.example.org"))
    #expect(!diagnostics.formattedSummary.contains("tx.secret.example.org"))
  }

  @Test("AppState RPC helper methods redact non-TransmissionRPCError descriptions")
  @MainActor
  func rpcHelperMethodsRedactUnknownErrors() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue140-rpc-helper-redaction"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let secretError = SecretThrowingError(
      message: "Request failed with passkey=rpc_secret_1 SID=sid_rpc_1 "
        + "X-Transmission-Session-Id: tx_rpc_1"
    )
    let transport = ThrowingRPCTransport(errorToThrow: secretError)
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = ServerProfile(name: "Test", host: "localhost", port: 9091)

    let testConnResult = await state.testConnection(for: profile)
    if case .failure(.networkError(let msg)) = testConnResult {
      #expect(!msg.contains("rpc_secret_1"))
      #expect(!msg.contains("sid_rpc_1"))
      #expect(!msg.contains("tx_rpc_1"))
      #expect(msg.contains("REDACTED"))
    } else {
      Issue.record("Expected redacted .networkError from testConnection")
    }

    let safeModeResult = await state.enforcePTSafeMode(for: profile)
    if case .failure(.networkError(let msg)) = safeModeResult {
      #expect(!msg.contains("rpc_secret_1"))
      #expect(!msg.contains("sid_rpc_1"))
      #expect(!msg.contains("tx_rpc_1"))
      #expect(msg.contains("REDACTED"))
    } else {
      Issue.record("Expected redacted .networkError from enforcePTSafeMode")
    }

    let freeSpaceResult = await state.fetchFreeSpace(for: profile, path: "/downloads")
    if case .failure(.networkError(let msg)) = freeSpaceResult {
      #expect(!msg.contains("rpc_secret_1"))
      #expect(!msg.contains("sid_rpc_1"))
      #expect(!msg.contains("tx_rpc_1"))
      #expect(msg.contains("REDACTED"))
    } else {
      Issue.record("Expected redacted .networkError from fetchFreeSpace")
    }
  }

  @Test("AppState credential store failures redact secrets in status and actionNotice")
  @MainActor
  func credentialStoreFailuresRedactSecrets() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue140-credential-redaction"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let secretError = SecretThrowingError(
      message: "Keychain failure passkey=kc_secret_1 SID=kc_sid_1"
    )
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: FailingCredentialStore(errorToThrow: secretError)
    )

    let newProfile = ServerProfile(
      name: "NewProfile",
      host: "127.0.0.1",
      port: 9091,
      password: "my-password"
    )
    let saveStatus = state.addProfile(newProfile)
    if case .failed(let msg) = saveStatus {
      #expect(!msg.contains("kc_secret_1"))
      #expect(!msg.contains("kc_sid_1"))
      #expect(msg.contains("REDACTED"))
    } else {
      Issue.record("Expected redacted .failed status from addProfile")
    }
    if let noticeText = state.actionNotice?.message {
      #expect(!noticeText.contains("kc_secret_1"))
      #expect(!noticeText.contains("kc_sid_1"))
    }

    let clearStatus = state.clearStoredPassword(for: newProfile.id)
    if case .failed(let msg) = clearStatus {
      #expect(!msg.contains("kc_secret_1"))
      #expect(!msg.contains("kc_sid_1"))
      #expect(msg.contains("REDACTED"))
    } else {
      Issue.record("Expected redacted .failed status from clearStoredPassword")
    }
    if let noticeText = state.actionNotice?.message {
      #expect(!noticeText.contains("kc_secret_1"))
      #expect(!noticeText.contains("kc_sid_1"))
    }
  }

  @Test("PurePTIntentError redacts secrets in query, name, matches, and profileName")
  func intentErrorRedactsAllFields() {
    L10n.withLanguageMode(.english) {
      let notFound = PurePTIntentError.profileNotFound(
        "NAS passkey=intent_pk_1 SID=intent_sid_1"
      )
      let notFoundMsg = notFound.localizedMessage(locale: "en")
      #expect(!notFoundMsg.contains("intent_pk_1"))
      #expect(!notFoundMsg.contains("intent_sid_1"))
      #expect(notFoundMsg.contains("REDACTED"))

      let ambiguous = PurePTIntentError.ambiguousProfileName(
        name: "Box?downhash=amb_dh_1",
        matches: ["Box1 passkey=amb_pk_1", "Box2 SID=amb_sid_2"]
      )
      let ambiguousMsg = ambiguous.localizedMessage(locale: "en")
      #expect(!ambiguousMsg.contains("amb_dh_1"))
      #expect(!ambiguousMsg.contains("amb_pk_1"))
      #expect(!ambiguousMsg.contains("amb_sid_2"))

      let rpcFailed = PurePTIntentError.rpcFailed(
        profileName: "Seedbox?authkey=rpc_ak_1",
        detail: "X-Transmission-Session-Id: rpc_tx_1"
      )
      let rpcMsg = rpcFailed.localizedMessage(locale: "en")
      #expect(!rpcMsg.contains("rpc_ak_1"))
      #expect(!rpcMsg.contains("rpc_tx_1"))
      #expect(
        String(localized: rpcFailed.localizedStringResource(locale: "en")) == rpcMsg
      )

      let ptBlocked = PurePTIntentError.ptSafeModeBlocked(
        profileName: "PrivateNAS?passkey=pt_pk_1",
        unsafeProtocols: ["DHT"]
      )
      let ptMsg = ptBlocked.localizedMessage(locale: "en")
      #expect(!ptMsg.contains("pt_pk_1"))
      #expect(ptMsg.contains("REDACTED"))
    }
  }

  @Test("Source audit: PurePT/App avoids public error.localizedDescription logging")
  func appStateSourceAuditNoRawPublicErrorLogging() throws {
    let appDirURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Sources/PurePT/App", isDirectory: true)
    let files = try FileManager.default.contentsOfDirectory(
      at: appDirURL,
      includingPropertiesForKeys: nil
    )
    .filter { $0.pathExtension == "swift" }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }

    #expect(!files.isEmpty)
    for fileURL in files {
      let source = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = source.components(separatedBy: .newlines)
      for (index, line) in lines.enumerated() {
        if line.contains("privacy: .public") && line.contains("error.localizedDescription") {
          Issue.record(
            "\(fileURL.lastPathComponent) line \(index + 1) logs raw error.localizedDescription"
          )
        }
      }
    }
  }
}
