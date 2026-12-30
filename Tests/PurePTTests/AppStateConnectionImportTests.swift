import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class SpyConnectionImportTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [(url: String, method: String?, hasAuth: Bool)] = []
  private let torrentCount: Int

  init(torrentCount: Int = 3) {
    self.torrentCount = torrentCount
  }

  var requestCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return recordedRequests.count
  }

  var requests: [(url: String, method: String?, hasAuth: Bool)] {
    lock.lock()
    defer { lock.unlock() }
    return recordedRequests
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let method: String?
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      method = json["method"] as? String
    } else {
      method = nil
    }
    let urlString = request.url?.absoluteString ?? ""
    let hasAuth = request.value(forHTTPHeaderField: "Authorization") != nil
    lock.withLock {
      recordedRequests.append((url: urlString, method: method, hasAuth: hasAuth))
    }

    let responsePayload: [String: Any]
    switch method {
    case "session-get":
      responsePayload = [
        "result": "success",
        "arguments": [
          "version": "4.0.6",
          "download-dir": "/volume1/Media",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
    case "session-stats":
      responsePayload = [
        "result": "success",
        "arguments": [
          "torrentCount": torrentCount,
          "activeTorrentCount": torrentCount,
          "pausedTorrentCount": 0,
          "downloadSpeed": 0,
          "uploadSpeed": 0,
        ],
      ]
    default:
      responsePayload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: responsePayload)
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      throw URLError(.badURL)
    }
    return (data, response)
  }
}

private final class SelectiveCredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  var failSaveForPasswords: Set<String> = []
  var storedPasswords: [UUID: String] = [:]
  var deletedProfileIDs: [UUID] = []

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    return storedPasswords[profileID]
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    if failSaveForPasswords.contains(password) {
      throw NSError(
        domain: "TestKeychain",
        code: -25300,
        userInfo: [NSLocalizedDescriptionKey: "Keychain write denied"]
      )
    }
    if password.isEmpty {
      storedPasswords.removeValue(forKey: profileID)
    } else {
      storedPasswords[profileID] = password
    }
  }

  func replacePassword(_ password: String, for profileID: UUID) throws {
    try savePassword(password, for: profileID)
  }

  func deletePassword(for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    deletedProfileIDs.append(profileID)
    storedPasswords.removeValue(forKey: profileID)
  }
}

@MainActor
@Suite("AppState Connection Import Tests")
struct AppStateConnectionImportTests {
  @Test("Preview performs zero daemon calls and import keeps selection, monitoring, automation")
  func previewIsOfflineAndImportHasNoSideEffects() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-offline")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = SpyConnectionImportTransport()
    let credentials = SelectiveCredentialStore()
    let existing = ServerProfile(
      name: "Existing NAS",
      host: "existing.example.com",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "admin",
      password: "existing-password",
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    credentials.storedPasswords[existing.id] = "existing-password"
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.saveProfiles([existing])

    let appState = AppState(
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    let initialSelectedID = appState.selectedProfileID
    let initialAutomation = appState.backgroundAutomationEnabled
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "New NAS A",
            "endpoint": "https://nas-a.example.com/apps/tr/transmission/rpc",
            "downloadDirPresets": ["/volume1/Downloads"]
          },
          {
            "engine": "transmission",
            "name": "Cancelled Creds NAS",
            "endpoint": "https://nas-b.example.com/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Possible Alias Proxy",
            "endpoint": "https://existing.example.com/proxy/transmission/rpc"
          },
          {
            "engine": "invalid",
            "name": "Bad Row",
            "endpoint": "https://bad.example.com/rpc"
          }
        ]
      }
      """

    let preview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: appState.profiles
    )
    #expect(transport.requestCount == 0)

    let decisions: [Int: ServerConnectionRowDecision] = [
      0: ServerConnectionRowDecision(
        action: .addAsNewProfile,
        credentialDecision: .entered(username: "truser", password: "tr-password")
      ),
      1: ServerConnectionRowDecision(
        action: .addAsNewProfile,
        credentialDecision: .cancelled
      ),
      2: ServerConnectionRowDecision(
        action: .addAsAlias(targetProfileID: existing.id)
      ),
      3: ServerConnectionRowDecision(
        action: .addAsNewProfile
      ),
    ]

    let result = appState.importConnectionList(preview: preview, decisions: decisions)
    #expect(transport.requestCount == 0)
    #expect(result.savedProfileCount == 1)
    #expect(result.savedAliasCount == 1)
    #expect(result.cancelledCount == 1)
    #expect(result.failedCount == 0)
    #expect(result.rows[3].outcome == .skippedInvalid)

    #expect(appState.selectedProfileID == initialSelectedID)
    #expect(appState.backgroundAutomationEnabled == initialAutomation)
    #expect(appState.profiles.count == 2)

    guard let newProfile = appState.profiles.first(where: { $0.name == "New NAS A" }) else {
      Issue.record("Expected New NAS A profile to be saved.")
      return
    }
    #expect(newProfile.fleetMonitoringEnabled == false)
    #expect(credentials.storedPasswords[newProfile.id] == "tr-password")

    guard let updatedExisting = appState.profiles.first(where: { $0.id == existing.id }) else {
      Issue.record("Expected existing profile to remain intact.")
      return
    }
    #expect(updatedExisting.fleetMonitoringEnabled == true)
    #expect(updatedExisting.primaryEndpoint.rpcPath == "/transmission/rpc")
    #expect(updatedExisting.activeEndpointID == nil)
    #expect(updatedExisting.alternativeEndpoints.count == 1)
    #expect(updatedExisting.alternativeEndpoints[0].isApproved == false)
    #expect(updatedExisting.alternativeEndpoints[0].allowStoredCredentials == false)
    #expect(credentials.storedPasswords[existing.id] == "existing-password")

    // Repeat import produces zero duplicates and zero overwrites.
    let repeatPreview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: appState.profiles
    )
    #expect(repeatPreview.alreadyPresentCount == 2)
    let repeatResult = appState.importConnectionList(
      preview: repeatPreview,
      decisions: [
        0: ServerConnectionRowDecision(action: .addAsNewProfile),
        2: ServerConnectionRowDecision(action: .addAsAlias(targetProfileID: existing.id)),
      ]
    )
    #expect(repeatResult.savedProfileCount == 0)
    #expect(repeatResult.savedAliasCount == 0)
    #expect(appState.profiles.count == 2)
    #expect(transport.requestCount == 0)
  }

  @Test("Per-row Keychain failure does not leave partial profile or block sibling rows")
  func perRowKeychainFailureIsIsolated() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-keychain-fail")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let credentials = SelectiveCredentialStore()
    credentials.failSaveForPasswords.insert("blocked-secret")
    let transport = SpyConnectionImportTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    let initialCount = appState.profiles.count
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Fail Save NAS",
            "endpoint": "https://fail.example.com/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Success NAS",
            "endpoint": "https://ok.example.com/transmission/rpc"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: appState.profiles
    )
    let result = appState.importConnectionList(
      preview: preview,
      decisions: [
        0: ServerConnectionRowDecision(
          action: .addAsNewProfile,
          credentialDecision: .entered(username: "u1", password: "blocked-secret")
        ),
        1: ServerConnectionRowDecision(
          action: .addAsNewProfile,
          credentialDecision: .entered(username: "u2", password: "ok-secret")
        ),
      ]
    )
    #expect(result.failedCount == 1)
    #expect(result.savedProfileCount == 1)
    #expect(appState.profiles.count == initialCount + 1)
    #expect(!appState.profiles.contains { $0.name == "Fail Save NAS" })
    #expect(appState.profiles.contains { $0.name == "Success NAS" })
    #expect(transport.requestCount == 0)
  }

  @Test("Separate read-only connection probe performs zero mutating RPC calls and preserves count")
  func separateReadOnlyProbePreservesLibraryCount() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-probe")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = SpyConnectionImportTransport(torrentCount: 7)
    let credentials = SelectiveCredentialStore()
    let appState = AppState(
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )

    let singleDraft = ServerEndpointDraft(
      name: "Existing Library",
      engine: .transmission,
      host: "https://library.example.com/apps/tr/transmission/rpc",
      username: "admin",
      password: "secret"
    )
    let saveResult = appState.connectSingleExistingServer(
      draft: singleDraft,
      downloadDirPresets: ["/volume1/Media"]
    )
    #expect(transport.requestCount == 0)
    guard let savedID = saveResult.savedProfileID else {
      Issue.record("Expected single existing server to be saved.")
      return
    }

    let probe = await appState.probeImportedConnection(for: savedID)
    #expect(probe.succeeded == true)
    #expect(probe.isPTSafe == true)
    #expect(probe.torrentCount == 7)

    let methods = transport.requests.compactMap(\.method)
    #expect(!methods.isEmpty)
    let allowedReadOnly: Set<String> = ["session-get", "session-stats"]
    for method in methods {
      #expect(allowedReadOnly.contains(method))
    }

    // Add a cross-origin unapproved alias and verify probe does NOT send stored credentials.
    let aliasPreview = ServerConnectionListImporter.preview(
      jsonText: """
        {
          "schemaVersion": 1,
          "connections": [
            {
              "engine": "transmission",
              "name": "HTTP Alias",
              "endpoint": "http://library.example.com:9091/transmission/rpc"
            }
          ]
        }
        """,
      existingProfiles: appState.profiles
    )
    let aliasImport = appState.importConnectionList(
      preview: aliasPreview,
      decisions: [0: ServerConnectionRowDecision(action: .addAsAlias(targetProfileID: savedID))]
    )
    guard let aliasID = aliasImport.rows[0].savedAliasEndpointID else {
      Issue.record("Expected alias endpoint to be saved.")
      return
    }
    let countBeforeAliasProbe = transport.requestCount
    let aliasProbe = await appState.probeImportedConnection(
      for: savedID,
      aliasEndpointID: aliasID
    )
    #expect(aliasProbe.succeeded == true)
    let aliasRequests = Array(transport.requests.dropFirst(countBeforeAliasProbe))
    #expect(!aliasRequests.isEmpty)
    #expect(aliasRequests.allSatisfy { !$0.hasAuth })

    // Missing aliasEndpointID must fail closed without falling back to primary endpoint.
    let countBeforeMissingAlias = transport.requestCount
    let missingAliasProbe = await appState.probeImportedConnection(
      for: savedID,
      aliasEndpointID: UUID()
    )
    #expect(missingAliasProbe.succeeded == false)
    #expect(transport.requestCount == countBeforeMissingAlias)
  }

  @Test("Profile store save failure rolls back Keychain write and global errors block import")
  func storeFailureRollsBackKeychainAndGlobalErrorsFailClosed() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-rollback")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let credentials = SelectiveCredentialStore()
    let transport = SpyConnectionImportTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    let initialCount = appState.profiles.count

    let validJSON = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Rollback NAS",
            "endpoint": "https://rollback.example.com/transmission/rpc"
          }
        ]
      }
      """
    let validPreview = ServerConnectionListImporter.preview(
      jsonText: validJSON,
      existingProfiles: appState.profiles
    )
    let rollbackResult = appState.importConnectionList(
      preview: validPreview,
      decisions: [
        0: ServerConnectionRowDecision(
          action: .addAsNewProfile,
          credentialDecision: .entered(username: "admin", password: "ephemeral-password")
        )
      ],
      saveProfilesOverride: { _, _ in
        throw NSError(
          domain: "TestStore",
          code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Disk full"]
        )
      }
    )
    #expect(rollbackResult.failedCount == 1)
    #expect(appState.profiles.count == initialCount)
    #expect(credentials.storedPasswords.isEmpty)
    #expect(credentials.deletedProfileIDs.count == 1)
    #expect(transport.requestCount == 0)

    // Preview with document-level globalErrors must reject all rows even if decisions are passed.
    let badRootJSON = """
      {
        "schemaVersion": 99,
        "password": "should-never-be-saved",
        "connections": [
          {
            "engine": "transmission",
            "name": "Should Not Import",
            "endpoint": "https://blocked.example.com/transmission/rpc"
          }
        ]
      }
      """
    let badPreview = ServerConnectionListImporter.preview(
      jsonText: badRootJSON,
      existingProfiles: appState.profiles
    )
    #expect(!badPreview.globalErrors.isEmpty)
    let blockedResult = appState.importConnectionList(
      preview: badPreview,
      decisions: [
        0: ServerConnectionRowDecision(
          action: .addAsNewProfile,
          credentialDecision: .entered(username: "admin", password: "blocked-password")
        )
      ]
    )
    #expect(blockedResult.savedProfileCount == 0)
    #expect(blockedResult.rows.allSatisfy { $0.outcome == .skippedInvalid })
    #expect(appState.profiles.count == initialCount)
    #expect(credentials.storedPasswords.isEmpty)
    #expect(transport.requestCount == 0)
  }
}
