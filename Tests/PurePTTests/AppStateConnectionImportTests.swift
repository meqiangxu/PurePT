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

  @Test(
    "Single-server Add, pending-save, and commit reject invalid presets consistently"
  )
  func singleServerPresetFlowsRejectInvalidValuesAndNeverPersist() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-presets-reject")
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

    let invalidInputs = [
      "../outside",
      "relative/dir",
      "./movies",
      "~/Downloads",
      "/volume1/../outside",
      "C:\\PT\\..\\outside",
      "D:\\PT\\..\\\u{0301}x",
      "\\\\nas\\share\\..\\outside",
      "https://bad.example.com/movies",
      "file:///volume1/movies",
      "/volume1/Movies\n",
      "/volume1/Movies\0bad",
      "\\\\server",
    ]

    for invalid in invalidInputs {
      // 1. Add / Return path must reject without mutating presets.
      var presets = ["/volume1/Valid"]
      let addResult = SingleServerEditorFields.appendValidatedPreset(invalid, to: &presets)
      if case .success = addResult {
        Issue.record("Expected Add/Return validator to reject \(invalid)")
      }
      #expect(presets == ["/volume1/Valid"])

      // 2. Pending text on Save Connection must reject without mutating presets.
      let pendingResult = ConnectExistingServerSheet.preparePresetsForSave(
        pendingInput: invalid,
        existingPresets: presets
      )
      if case .success = pendingResult {
        Issue.record("Expected pending-save validator to reject \(invalid)")
      }

      // 3. Already-present invalid preset must also be rejected before commit.
      let injectedResult = ConnectExistingServerSheet.preparePresetsForSave(
        pendingInput: "",
        existingPresets: ["/volume1/Valid", invalid]
      )
      if case .success = injectedResult {
        Issue.record("Expected save validator to reject pre-existing invalid preset \(invalid)")
      }

      // 4. Final commit must fail closed with zero profile or Keychain writes.
      let draft = ServerEndpointDraft(
        name: "Blocked Server",
        engine: .transmission,
        host: "https://blocked-\(UUID().uuidString.prefix(8)).example.com/transmission/rpc",
        username: "admin",
        password: "secret"
      )
      let commitResult = appState.connectSingleExistingServer(
        draft: draft,
        downloadDirPresets: ["/volume1/Valid", invalid]
      )
      #expect(commitResult.savedProfileID == nil)
      if case .failed = commitResult.outcome {
        // Expected fail-closed outcome.
      } else {
        Issue.record("Expected commit failure for \(invalid), got \(commitResult.outcome)")
      }
    }

    // Empty element passed directly to commit must also fail closed rather than be skipped.
    let emptyPresetCommit = appState.connectSingleExistingServer(
      draft: ServerEndpointDraft(
        name: "Empty Preset Server",
        engine: .transmission,
        host: "https://empty-preset.example.com/transmission/rpc",
        username: "admin",
        password: "secret"
      ),
      downloadDirPresets: ["/volume1/Valid", "   "]
    )
    #expect(emptyPresetCommit.savedProfileID == nil)
    #expect(appState.profiles.count == initialCount)
    #expect(credentials.storedPasswords.isEmpty)
    #expect(transport.requestCount == 0)
  }

  @Test(
    "Single-server Add, pending-save, and commit accept and normalize supported absolute paths"
  )
  func singleServerPresetFlowsAcceptSupportedAbsolutePaths() throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-presets-accept")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let credentials = SelectiveCredentialStore()
    let transport = SpyConnectionImportTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )

    var presets: [String] = []
    #expect(
      SingleServerEditorFields.appendValidatedPreset("  /volume1/Media/Movies/  ", to: &presets)
        == .success("/volume1/Media/Movies")
    )
    #expect(
      SingleServerEditorFields.appendValidatedPreset("D:\\PT\\Movies\\", to: &presets)
        == .success("D:\\PT\\Movies")
    )
    #expect(
      SingleServerEditorFields.appendValidatedPreset("/volume1/Media/Movies", to: &presets)
        == .success("/volume1/Media/Movies")
    )
    #expect(presets == ["/volume1/Media/Movies", "D:\\PT\\Movies"])

    let prepared = ConnectExistingServerSheet.preparePresetsForSave(
      pendingInput: "\\\\nas\\media\\TV\\",
      existingPresets: presets
    )
    guard case .success(let savedPresets) = prepared else {
      Issue.record("Expected valid pending UNC preset to succeed, got \(prepared)")
      return
    }
    #expect(savedPresets == ["/volume1/Media/Movies", "D:\\PT\\Movies", "\\\\nas\\media\\TV"])

    // Whitespace-only pending input is ignored (no pending preset to add).
    let withBlankPending = ConnectExistingServerSheet.preparePresetsForSave(
      pendingInput: "   ",
      existingPresets: ["C:\\", "//nas/share/Audio/"]
    )
    #expect(withBlankPending == .success(["C:\\", "//nas/share/Audio"]))

    let draft = ServerEndpointDraft(
      name: "Valid Presets Server",
      engine: .qbittorrent,
      host: "https://presets.example.com/api/v2"
    )
    let commitResult = appState.connectSingleExistingServer(
      draft: draft,
      downloadDirPresets: savedPresets + ["D:\\PT\\Movies\\", "//nas/share/Audio/"]
    )
    guard let savedID = commitResult.savedProfileID,
      let savedProfile = appState.profiles.first(where: { $0.id == savedID })
    else {
      Issue.record("Expected profile with valid absolute presets to be saved.")
      return
    }
    #expect(
      savedProfile.downloadDirPresets == [
        "/volume1/Media/Movies",
        "D:\\PT\\Movies",
        "\\\\nas\\media\\TV",
        "//nas/share/Audio",
      ]
    )
    #expect(transport.requestCount == 0)
  }

  @Test("Importing unapproved alias keeps running background FleetMonitor live on existing address")
  func importingAliasReconcilesRunningBackgroundFleetMonitor() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "connection-import-live-monitor")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "purept-connection-import-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let selectedProfile = ServerProfile(
      name: "Selected A",
      host: "selected-a.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "secret-a",
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
    let backgroundProfile = ServerProfile(
      name: "Background B",
      host: "existing-b.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "secret-b",
      fleetMonitoringEnabled: true,
      engine: .transmission
    )

    let credentials = SelectiveCredentialStore()
    credentials.storedPasswords[selectedProfile.id] = "secret-a"
    credentials.storedPasswords[backgroundProfile.id] = "secret-b"
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.saveProfiles([selectedProfile, backgroundProfile])
    isolated.defaults.set(selectedProfile.id.uuidString, forKey: "PurePT.selectedProfileID")

    let transport = AliasMonitoringTransport(
      initialDownloadSpeed: 1024,
      initialTorrentCount: 2
    )
    let sleepGate = ImportFleetSleepGate()
    let fleetMonitor = FleetMonitor(
      transport: transport,
      requestTimeout: 15.0,
      sleepHandler: { _ in try await sleepGate.sleep() }
    )
    let appState = AppState(
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: true,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: credentials,
      rssCredentialStore: InMemoryCredentialStore(),
      rssFileURL: tempDir.appendingPathComponent("rss-feeds-v1.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: ImportTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader(),
      fleetMonitor: fleetMonitor
    )
    defer { appState.stopPolling() }

    @MainActor
    func formatDiagnostics(label: String) async -> String {
      let existingRequests = await transport.requestCount(for: "existing-b.example.com")
      let aliasRequests = await transport.requestCount(for: "alias-b.example.com")
      let sleepCount = await sleepGate.currentSleepCount()
      let generation = appState.fleetConnectionGeneration(for: backgroundProfile.id)
      let snapshotDesc = String(describing: appState.backgroundFleetSnapshots[backgroundProfile.id])
      return "\(label) diagnostics: existingRequests=\(existingRequests) "
        + "aliasRequests=\(aliasRequests) sleepCount=\(sleepCount) "
        + "generation=\(generation) snapshot=\(snapshotDesc)"
    }

    // Wait for initial automatic poll on Background B and confirm monitor is live.
    let initialSnapshot = await appState.waitForBackgroundFleetSnapshotForTesting(
      for: backgroundProfile.id,
      timeout: .seconds(30)
    ) { snapshot in
      snapshot.isConnected
        && snapshot.downloadSpeed == 1024
        && snapshot.totalTorrentCount == 2
    }
    if initialSnapshot == nil {
      Issue.record(Comment(rawValue: await formatDiagnostics(label: "initialLive")))
    }
    #expect(initialSnapshot != nil)
    do {
      try await sleepGate.waitForSleepCount(atLeast: 1)
    } catch {
      Issue.record(Comment(rawValue: await formatDiagnostics(label: "initialSleep")))
      throw error
    }

    let previousToken = backgroundProfile.fleetConnectionToken
    let previousGeneration = appState.fleetConnectionGeneration(for: backgroundProfile.id)
    let initialSelectedID = appState.selectedProfileID
    let initialAutomation = appState.backgroundAutomationEnabled
    let requestsBeforeImport = await transport.requestCount(for: "existing-b.example.com")

    // Change telemetry returned by the existing address so we prove fresh post-import data.
    await transport.setTelemetry(downloadSpeed: 4096, torrentCount: 5)
    let sleepCountBeforeImport = await sleepGate.currentSleepCount()

    let aliasJSON = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Unapproved Alias",
            "endpoint": "http://alias-b.example.com:9091/transmission/rpc"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(
      jsonText: aliasJSON,
      existingProfiles: appState.profiles
    )
    let importResult = appState.importConnectionList(
      preview: preview,
      decisions: [
        0: ServerConnectionRowDecision(action: .addAsAlias(targetProfileID: backgroundProfile.id))
      ]
    )

    #expect(importResult.savedAliasCount == 1)
    #expect(appState.selectedProfileID == initialSelectedID)
    #expect(appState.backgroundAutomationEnabled == initialAutomation)

    guard let updatedB = appState.profiles.first(where: { $0.id == backgroundProfile.id }) else {
      Issue.record("Expected background profile to remain present after alias import.")
      return
    }
    #expect(updatedB.fleetMonitoringEnabled == true)
    #expect(updatedB.activeEndpointID == nil)
    #expect(updatedB.alternativeEndpoints.count == 1)
    #expect(updatedB.alternativeEndpoints[0].isApproved == false)
    #expect(updatedB.alternativeEndpoints[0].allowStoredCredentials == false)
    #expect(updatedB.fleetConnectionToken != previousToken)
    #expect(appState.fleetConnectionGeneration(for: backgroundProfile.id) > previousGeneration)

    // Verify reconciled monitoring starts immediately and delivers fresh telemetry without waking
    // the superseded pre-import loop.
    let recoveredSnapshot = await appState.waitForBackgroundFleetSnapshotForTesting(
      for: backgroundProfile.id,
      timeout: .seconds(30)
    ) { snapshot in
      snapshot.isConnected
        && snapshot.downloadSpeed == 4096
        && snapshot.totalTorrentCount == 5
        && snapshot.displayAddress == backgroundProfile.primaryEndpoint.displayAddress
    }
    if recoveredSnapshot == nil {
      Issue.record(Comment(rawValue: await formatDiagnostics(label: "recovered")))
    }
    #expect(recoveredSnapshot != nil)
    #expect(await transport.requestCount(for: "existing-b.example.com") > requestsBeforeImport)
    #expect(await transport.requestCount(for: "alias-b.example.com") == 0)

    // Advance one more scheduled automatic poll cycle and verify continued live updates.
    do {
      try await sleepGate.waitForSleepCount(atLeast: sleepCountBeforeImport + 1)
    } catch {
      Issue.record(Comment(rawValue: await formatDiagnostics(label: "nextSleep")))
      throw error
    }
    let requestsBeforeNextTick = await transport.requestCount(for: "existing-b.example.com")
    await transport.setTelemetry(downloadSpeed: 8192, torrentCount: 7)
    await sleepGate.releaseAll()

    let nextPollSnapshot = await appState.waitForBackgroundFleetSnapshotForTesting(
      for: backgroundProfile.id,
      timeout: .seconds(30)
    ) { snapshot in
      snapshot.isConnected
        && snapshot.downloadSpeed == 8192
        && snapshot.totalTorrentCount == 7
        && snapshot.displayAddress == backgroundProfile.primaryEndpoint.displayAddress
    }
    if nextPollSnapshot == nil {
      Issue.record(Comment(rawValue: await formatDiagnostics(label: "nextPollLive")))
    }
    #expect(nextPollSnapshot != nil)
    #expect(await transport.requestCount(for: "existing-b.example.com") > requestsBeforeNextTick)
    #expect(await transport.requestCount(for: "alias-b.example.com") == 0)
  }
}

private actor AliasMonitoringTransport: RPCTransport {
  private var downloadSpeed: Int
  private var torrentCount: Int
  private var requestCountsByHost: [String: Int] = [:]

  init(initialDownloadSpeed: Int, initialTorrentCount: Int) {
    self.downloadSpeed = initialDownloadSpeed
    self.torrentCount = initialTorrentCount
  }

  func setTelemetry(downloadSpeed: Int, torrentCount: Int) {
    self.downloadSpeed = downloadSpeed
    self.torrentCount = torrentCount
  }

  func requestCount(for host: String) -> Int {
    requestCountsByHost[host] ?? 0
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let host = request.url?.host ?? ""
    requestCountsByHost[host, default: 0] += 1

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

    let method: String?
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      method = json["method"] as? String
    } else {
      method = nil
    }

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "version": "4.0.6",
          "rpc-version": 17,
          "download-dir": "/volume1/Media",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "torrentCount": torrentCount,
          "activeTorrentCount": torrentCount,
          "pausedTorrentCount": 0,
          "downloadSpeed": downloadSpeed,
          "uploadSpeed": 0,
        ],
      ]
    default:
      payload = ["result": "success", "arguments": ["torrents": []]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

@MainActor
private final class ImportTestUpdater: InAppUpdating {
  let isActive = true
  let canCheckForUpdates = true
  var automaticallyChecksForUpdates = false
  var updateCheckInterval: TimeInterval = 0
  var lastUpdateCheckDate: Date?
  var onStateChange: (@MainActor () -> Void)?
  func startIfNeeded() -> Bool { true }
  func checkForUpdates() {}
  func checkForUpdatesInBackground() {}
}

private actor ImportFleetSleepGate {
  private struct ThresholdWaiter {
    let target: Int
    let continuation: CheckedContinuation<Void, Never>
  }

  private var sleepCount = 0
  private var sleepWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var countWaiters: [UUID: ThresholdWaiter] = [:]

  func currentSleepCount() -> Int {
    sleepCount
  }

  func sleep() async throws {
    let sleeperID = UUID()
    try Task.checkCancellation()
    await withTaskCancellationHandler {
      await self.parkSleeper(id: sleeperID)
    } onCancel: {
      Task { await self.cancelSleeper(id: sleeperID) }
    }
    try Task.checkCancellation()
  }

  func releaseAll() {
    let waiters = Array(sleepWaiters.values)
    sleepWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }

  func waitForSleepCount(atLeast target: Int, timeout: Duration = .seconds(30)) async throws {
    if sleepCount >= target {
      return
    }
    let waiterID = UUID()
    let reached = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.registerCountWaiter(id: waiterID, target: target)
        return true
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      self.cancelCountWaiter(id: waiterID)
      return first
    }
    if !reached {
      throw URLError(.timedOut)
    }
  }

  private func parkSleeper(id: UUID) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      if Task.isCancelled {
        continuation.resume()
      } else {
        sleepWaiters[id] = continuation
        sleepCount += 1
        notifyCountWaiters()
      }
    }
  }

  private func cancelSleeper(id: UUID) {
    sleepWaiters.removeValue(forKey: id)?.resume()
  }

  private func registerCountWaiter(id: UUID, target: Int) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      if sleepCount >= target || Task.isCancelled {
        continuation.resume()
      } else {
        countWaiters[id] = ThresholdWaiter(target: target, continuation: continuation)
      }
    }
  }

  private func cancelCountWaiter(id: UUID) {
    countWaiters.removeValue(forKey: id)?.continuation.resume()
  }

  private func notifyCountWaiters() {
    let readyIDs = countWaiters.compactMap { id, waiter in
      sleepCount >= waiter.target ? id : nil
    }
    for id in readyIDs {
      countWaiters.removeValue(forKey: id)?.continuation.resume()
    }
  }
}
