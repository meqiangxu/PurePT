import Foundation
import PurePTCore
import Security
import Testing

private final class KeychainCallRecorder: @unchecked Sendable {
  typealias CopyHandler =
    @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  typealias UpdateHandler = @Sendable (CFDictionary, CFDictionary) -> OSStatus
  typealias AddHandler = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  typealias DeleteHandler = @Sendable (CFDictionary) -> OSStatus

  struct RecordedCall: Sendable {
    let operation: String
    let service: String?
    let account: String?
    let accessGroup: String?
    let useDataProtectionKeychain: Bool?
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var copyHandlers: [CopyHandler]
  private var updateHandlers: [UpdateHandler]
  private var addHandlers: [AddHandler]
  private var deleteHandlers: [DeleteHandler]

  init(
    copyHandlers: [CopyHandler] = [],
    updateHandlers: [UpdateHandler] = [],
    addHandlers: [AddHandler] = [],
    deleteHandlers: [DeleteHandler] = []
  ) {
    self.copyHandlers = copyHandlers
    self.updateHandlers = updateHandlers
    self.addHandlers = addHandlers
    self.deleteHandlers = deleteHandlers
  }

  func makeOperations() -> KeychainOperations {
    KeychainOperations(
      copyMatching: { query, result in
        self.record(operation: "copyMatching", query: query)
        let handler = self.popCopyHandler()
        return handler?(query, result) ?? errSecItemNotFound
      },
      update: { query, attributes in
        self.record(operation: "update", query: query)
        let handler = self.popUpdateHandler()
        return handler?(query, attributes) ?? errSecSuccess
      },
      add: { attributes, result in
        self.record(operation: "add", query: attributes)
        let handler = self.popAddHandler()
        return handler?(attributes, result) ?? errSecSuccess
      },
      delete: { query in
        self.record(operation: "delete", query: query)
        let handler = self.popDeleteHandler()
        return handler?(query) ?? errSecSuccess
      }
    )
  }

  func snapshotCalls() -> [RecordedCall] {
    lock.withLock { calls }
  }

  private func record(operation: String, query: CFDictionary) {
    let dict = query as NSDictionary
    let service = dict[kSecAttrService as String] as? String
    let account = dict[kSecAttrAccount as String] as? String
    let group = dict[kSecAttrAccessGroup as String] as? String
    #if os(macOS)
      let useDP = dict[kSecUseDataProtectionKeychain as String] as? Bool
    #else
      let useDP: Bool? = nil
    #endif
    let entry = RecordedCall(
      operation: operation,
      service: service,
      account: account,
      accessGroup: group,
      useDataProtectionKeychain: useDP
    )
    lock.withLock {
      calls.append(entry)
    }
  }

  private func popCopyHandler() -> CopyHandler? {
    lock.withLock { copyHandlers.isEmpty ? nil : copyHandlers.removeFirst() }
  }

  private func popUpdateHandler() -> UpdateHandler? {
    lock.withLock { updateHandlers.isEmpty ? nil : updateHandlers.removeFirst() }
  }

  private func popAddHandler() -> AddHandler? {
    lock.withLock { addHandlers.isEmpty ? nil : addHandlers.removeFirst() }
  }

  private func popDeleteHandler() -> DeleteHandler? {
    lock.withLock { deleteHandlers.isEmpty ? nil : deleteHandlers.removeFirst() }
  }
}

@Suite("Issue #152 Privacy Redaction, Storage & Keychain Hardening Tests")
struct Issue152AuditFixesTests {
  @Test("PurePTStoreError redacts matches and profileName across error cases")
  func testStoreErrorRedactsMatchesAndProfileName() {
    L10n.withLanguageMode(.english) {
      let ambiguous = PurePTStoreError.ambiguousProfileName(
        name: "Box?downhash=store_dh_1",
        matches: [
          "Alpha https://u:pw1@tracker.org/announce?passkey=store_pk_1",
          "Beta SID=store_sid_1",
        ]
      )
      let ambiguousDesc = ambiguous.errorDescription ?? ""
      #expect(!ambiguousDesc.contains("store_dh_1"))
      #expect(!ambiguousDesc.contains("store_pk_1"))
      #expect(!ambiguousDesc.contains("store_sid_1"))
      #expect(!ambiguousDesc.contains(":pw1@"))
      #expect(ambiguousDesc.contains("REDACTED"))

      let loadErr = PurePTStoreError.credentialLoadFailed(
        profileName: "NAS?passkey=load_pk_1",
        detail: "Keychain failure SID=load_sid_1"
      )
      let loadDesc = loadErr.errorDescription ?? ""
      #expect(!loadDesc.contains("load_pk_1"))
      #expect(!loadDesc.contains("load_sid_1"))
      #expect(loadDesc.contains("REDACTED"))

      let saveErr = PurePTStoreError.credentialSaveFailed(
        profileName: "Seedbox?authkey=save_ak_1",
        detail: "Write error passkey=save_pk_1"
      )
      let saveDesc = saveErr.errorDescription ?? ""
      #expect(!saveDesc.contains("save_ak_1"))
      #expect(!saveDesc.contains("save_pk_1"))
      #expect(saveDesc.contains("REDACTED"))
    }
  }

  @Test("FleetModels redact torrent names, profile names, and display addresses on construction")
  func testFleetModelsRedactNamesAndAddresses() {
    let secretTorrentName = "Linux.ISO?passkey=fleet_tor_pk&SID=fleet_tor_sid"
    let summary = FleetTorrentSummary(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      name: secretTorrentName,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      rateDownload: 0,
      rateUpload: 512,
      hasError: false
    )
    #expect(!summary.name.contains("fleet_tor_pk"))
    #expect(!summary.name.contains("fleet_tor_sid"))
    #expect(summary.name.contains("passkey=REDACTED"))

    let secretProfileName = "Box https://alice:pw@tracker.org/announce?passkey=fleet_prof_pk"
    let secretAddress = "alice:addrpw@seedbox.example.org:9091/announce?downhash=fleet_addr_dh"
    let snapshot = FleetServerSnapshot(
      id: UUID(),
      profileName: secretProfileName,
      displayAddress: secretAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      torrentSummaries: [summary]
    )
    #expect(!snapshot.profileName.contains("fleet_prof_pk"))
    #expect(!snapshot.profileName.contains(":pw@"))
    #expect(!snapshot.displayAddress.contains("addrpw"))
    #expect(!snapshot.displayAddress.contains("fleet_addr_dh"))
    #expect(snapshot.profileName.contains("REDACTED"))
    #expect(snapshot.displayAddress.contains("REDACTED"))

    let telemetry = FleetServerTelemetry(
      id: snapshot.id,
      profileName: secretProfileName,
      displayAddress: secretAddress,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true
    )
    #expect(!telemetry.profileName.contains("fleet_prof_pk"))
    #expect(!telemetry.displayAddress.contains("addrpw"))
    #expect(!telemetry.displayAddress.contains("fleet_addr_dh"))

    let searchMatch = FleetSearchMatch(
      profileID: snapshot.id,
      profileName: secretProfileName,
      torrent: summary,
      matchedField: .name,
      score: 100
    )
    #expect(!searchMatch.profileName.contains("fleet_prof_pk"))
    #expect(searchMatch.profileName.contains("REDACTED"))

    let unsafeProfile = ServerProfile(
      name: "NAS?passkey=prof_unmon_pk",
      host: "127.0.0.1",
      port: 9091
    )
    let unmonitored = FleetServerSnapshot.unmonitored(for: unsafeProfile)
    let connecting = FleetServerSnapshot.connecting(for: unsafeProfile)
    #expect(!unmonitored.profileName.contains("prof_unmon_pk"))
    #expect(!connecting.profileName.contains("prof_unmon_pk"))
  }

  @Test("JSONValue.redactingStrings redacts object dictionary keys as well as values")
  func testJSONValueRedactsDictionaryKeys() throws {
    let payload: JSONValue = .object([
      "https://tracker.org/announce?passkey=secret_key_1": .string("rsskey=secret_val_1"),
      "nested": .array([
        .object([
          "Authorization: Bearer bearer_secret_key": .object([
            "downhash=dh_key_a": .string("safe"),
            "downhash=dh_key_b": .string("ok"),
          ])
        ])
      ]),
      "safe_key": .int(42),
    ])

    let redacted = payload.redactingStrings()
    let encodedData = try JSONEncoder().encode(redacted)
    let encodedString = String(decoding: encodedData, as: UTF8.self)

    #expect(!encodedString.contains("secret_key_1"))
    #expect(!encodedString.contains("secret_val_1"))
    #expect(!encodedString.contains("bearer_secret_key"))
    #expect(!encodedString.contains("dh_key_a"))
    #expect(!encodedString.contains("dh_key_b"))
    #expect(encodedString.contains("safe_key"))
    #expect(encodedString.contains("passkey=REDACTED"))
    #expect(encodedString.contains("downhash=REDACTED"))
    #expect(redacted.redactingStrings() == redacted)
  }

  @Test("WidgetSnapshotStore writes 0o600 atomically and decodes with redaction and clamping")
  func testWidgetSnapshotPermissionsAndDecodeSanitization() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-widget-152-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let snapshotURL = tempDir.appendingPathComponent("widget-snapshot.json")
    let store = WidgetSnapshotStore(fileURL: snapshotURL)

    let firstSnapshot = WidgetStatusSnapshot.placeholder
    try store.save(firstSnapshot)

    let attrs = try FileManager.default.attributesOfItem(atPath: snapshotURL.path)
    let perms = try #require(attrs[.posixPermissions] as? NSNumber)
    #expect((perms.intValue & 0o777) == 0o600)

    let secondSnapshot = WidgetStatusSnapshot(
      updatedAt: Date(timeIntervalSince1970: 1_760_000_000),
      serverID: UUID(),
      serverName: "Box https://tracker.org/announce?passkey=widget_pk_1",
      engine: .qbittorrent,
      isConnected: true,
      isPTSafe: true,
      unsafeProtocols: [],
      isTurtleModeEnabled: false,
      uploadSpeedBytesPerSecond: 1024,
      downloadSpeedBytesPerSecond: 2048,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      protectedHitAndRunCount: 0,
      topHitAndRunTimers: [],
      redactedErrorSummary: nil
    )
    try store.save(secondSnapshot)

    let attrsAfterOverwrite = try FileManager.default.attributesOfItem(atPath: snapshotURL.path)
    let permsAfterOverwrite = try #require(attrsAfterOverwrite[.posixPermissions] as? NSNumber)
    #expect((permsAfterOverwrite.intValue & 0o777) == 0o600)

    let filesInDir = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    #expect(filesInDir == ["widget-snapshot.json"])

    // Simulate tampered / unsanitized on-disk JSON and verify decode sanitizes and clamps.
    let profileID = UUID()
    let tamperedJSON = """
      {
        "schemaVersion": 1,
        "updatedAt": "2026-12-15T00:00:00Z",
        "serverID": "\(profileID.uuidString)",
        "serverName": "NAS https://alice:pw@tracker.org/announce?passkey=tamper_srv_pk",
        "engine": "transmission",
        "isConnected": true,
        "isPTSafe": false,
        "unsafeProtocols": ["DHT", "https://tracker.org/announce?downhash=tamper_proto_dh"],
        "isTurtleModeEnabled": false,
        "uploadSpeedBytesPerSecond": -500,
        "downloadSpeedBytesPerSecond": -10,
        "activeTorrentCount": -1,
        "seedingTorrentCount": -2,
        "pausedTorrentCount": -3,
        "totalTorrentCount": -4,
        "errorTorrentCount": -5,
        "protectedHitAndRunCount": -6,
        "topHitAndRunTimers": [
          {
            "id": "tid?passkey=tamper_id_pk",
            "torrentName": "Linux.ISO?torrent_pass=tamper_tor_tp",
            "trackerHost": "https://bob:pw2@tracker.example.org:8443/announce?passkey=host_sec",
            "remainingSeconds": -99,
            "progress": 1.75,
            "remainingSummary": "4h left authkey=tamper_sum_ak"
          },
          {
            "id": "tid-2",
            "torrentName": "Clean.ISO",
            "trackerHost": null,
            "remainingSeconds": 120,
            "progress": -0.25,
            "remainingSummary": "2m"
          }
        ],
        "redactedErrorSummary": "Tracker failed SID=tamper_err_sid"
      }
      """
    try Data(tamperedJSON.utf8).write(to: snapshotURL, options: [.atomic])
    let loadedTampered = try #require(try store.loadStrict())

    #expect(!loadedTampered.serverName.contains("tamper_srv_pk"))
    #expect(!loadedTampered.serverName.contains(":pw@"))
    #expect(loadedTampered.serverName.contains("REDACTED"))
    #expect(!loadedTampered.unsafeProtocols.joined(separator: ",").contains("tamper_proto_dh"))
    #expect(loadedTampered.uploadSpeedBytesPerSecond == 0)
    #expect(loadedTampered.downloadSpeedBytesPerSecond == 0)
    #expect(loadedTampered.activeTorrentCount == 0)
    #expect(loadedTampered.seedingTorrentCount == 0)
    #expect(loadedTampered.pausedTorrentCount == 0)
    #expect(loadedTampered.totalTorrentCount == 0)
    #expect(loadedTampered.errorTorrentCount == 0)
    #expect(loadedTampered.protectedHitAndRunCount == 0)
    #expect(!(loadedTampered.redactedErrorSummary ?? "").contains("tamper_err_sid"))
    #expect(loadedTampered.redactedErrorSummary?.contains("REDACTED") == true)

    let firstTimer = try #require(loadedTampered.topHitAndRunTimers.first)
    #expect(!firstTimer.id.contains("tamper_id_pk"))
    #expect(!firstTimer.torrentName.contains("tamper_tor_tp"))
    #expect(firstTimer.trackerHost == "tracker.example.org")
    #expect(firstTimer.remainingSeconds == 0)
    #expect(firstTimer.progress == 1.0)
    #expect(!firstTimer.remainingSummary.contains("tamper_sum_ak"))

    let secondTimer = try #require(loadedTampered.topHitAndRunTimers.last)
    #expect(secondTimer.progress == 0.0)
  }

  @Test("KeychainCredentialStore resolves access groups and falls back to legacy Keychain cleanly")
  func testKeychainAccessGroupResolutionAndFallback() throws {
    #expect(
      KeychainCredentialStore.resolveDefaultAccessGroup(
        environment: [
          KeychainCredentialStore.accessGroupEnvKey: "  TEAM12345.com.purept.shared  "
        ],
        entitledGroups: []
      ) == "TEAM12345.com.purept.shared"
    )
    #expect(
      KeychainCredentialStore.resolveDefaultAccessGroup(
        environment: [:],
        entitledGroups: ["OTHER.group", "TEAM12345.com.purept.shared"]
      ) == "TEAM12345.com.purept.shared"
    )
    #expect(
      KeychainCredentialStore.resolveDefaultAccessGroup(
        environment: [:],
        entitledGroups: ["TEAM12345.*"]
      ) == "TEAM12345.com.purept.shared"
    )
    #expect(
      KeychainCredentialStore.resolveDefaultAccessGroup(
        environment: [:],
        entitledGroups: ["TEAM12345.unrelated.group"]
      ) == nil
    )

    // 1. Entitled shared group succeeds directly and uses kSecAttrAccessGroup + Data Protection.
    let sharedData = Data("shared-secret".utf8)
    let sharedRecorder = KeychainCallRecorder(
      copyHandlers: [
        { _, result in
          if let result {
            result.pointee = sharedData as CFData
          }
          return errSecSuccess
        }
      ],
      updateHandlers: [{ _, _ in errSecSuccess }],
      deleteHandlers: [
        { _ in errSecSuccess },
        { _ in errSecItemNotFound },
      ]
    )
    let sharedStore = KeychainCredentialStore(
      service: "com.purept.tests.shared",
      accessGroup: "TEAM12345.com.purept.shared",
      operations: sharedRecorder.makeOperations()
    )
    let profileID = UUID()
    #expect(try sharedStore.loadPassword(for: profileID) == "shared-secret")
    try sharedStore.savePassword("updated-secret", for: profileID)
    try sharedStore.deletePassword(for: profileID)

    let sharedCalls = sharedRecorder.snapshotCalls()
    #expect(sharedCalls.count == 4)
    #expect(sharedCalls[0].operation == "copyMatching")
    #expect(sharedCalls[0].accessGroup == "TEAM12345.com.purept.shared")
    #expect(sharedCalls[1].operation == "update")
    #expect(sharedCalls[1].accessGroup == "TEAM12345.com.purept.shared")
    #expect(sharedCalls[2].operation == "delete")
    #expect(sharedCalls[2].accessGroup == "TEAM12345.com.purept.shared")
    #expect(sharedCalls[3].operation == "delete")
    #expect(sharedCalls[3].accessGroup == nil)
    #if os(macOS)
      #expect(sharedCalls[0].useDataProtectionKeychain == true)
      #expect(sharedCalls[3].useDataProtectionKeychain == nil)
    #endif

    // 2. Shared group miss/missing-entitlement falls back seamlessly to legacy login Keychain.
    let legacyData = Data("legacy-secret".utf8)
    let fallbackRecorder = KeychainCallRecorder(
      copyHandlers: [
        { _, _ in errSecItemNotFound },
        { _, result in
          if let result {
            result.pointee = legacyData as CFData
          }
          return errSecSuccess
        },
        { _, _ in errSecMissingEntitlement },
        { _, result in
          if let result {
            result.pointee = legacyData as CFData
          }
          return errSecSuccess
        },
      ],
      updateHandlers: [
        { _, _ in errSecMissingEntitlement },
        { _, _ in errSecSuccess },
      ]
    )
    let fallbackStore = KeychainCredentialStore(
      service: "com.purept.tests.fallback",
      accessGroup: "TEAM12345.com.purept.shared",
      operations: fallbackRecorder.makeOperations()
    )
    #expect(try fallbackStore.loadPassword(for: profileID) == "legacy-secret")
    #expect(try fallbackStore.loadPassword(for: profileID) == "legacy-secret")
    try fallbackStore.savePassword("legacy-updated", for: profileID)

    let fallbackCalls = fallbackRecorder.snapshotCalls()
    #expect(fallbackCalls.count == 6)
    #expect(fallbackCalls[0].accessGroup == "TEAM12345.com.purept.shared")
    #expect(fallbackCalls[1].accessGroup == nil)
    #expect(fallbackCalls[2].accessGroup == "TEAM12345.com.purept.shared")
    #expect(fallbackCalls[3].accessGroup == nil)
    #expect(fallbackCalls[4].accessGroup == "TEAM12345.com.purept.shared")
    #expect(fallbackCalls[5].accessGroup == nil)

    // 3. Actionable ACL guidance is included for errSecInteractionNotAllowed on macOS.
    let interactionMessage =
      KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed).errorDescription
      ?? ""
    #expect(interactionMessage.contains("\(errSecInteractionNotAllowed)"))
    #if os(macOS)
      #expect(interactionMessage.contains("Always Allow"))
      #expect(interactionMessage.contains("Keychain Access Group"))
      #expect(interactionMessage.contains("purept-mcp"))
      #expect(interactionMessage.contains("purept status"))
      #expect(interactionMessage.contains("purept-mcp --help"))
      #expect(interactionMessage.contains("separate ACLs"))
      #expect(interactionMessage.contains("custom-signed"))
      #expect(interactionMessage.contains("provisioned"))
    #endif
  }
}
