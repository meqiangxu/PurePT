import Foundation
import PurePTCore
import Testing

private final class StubFailingCredentialStore: CredentialStoring, @unchecked Sendable {
  enum Mode {
    case failSave
    case failLoad
  }

  let mode: Mode

  init(mode: Mode) {
    self.mode = mode
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    if mode == .failLoad {
      throw NSError(
        domain: "TestCredential",
        code: 1,
        userInfo: [
          NSLocalizedDescriptionKey: "https://tracker.org/announce?passkey=secret123 failed"
        ]
      )
    }
    return nil
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    if mode == .failSave {
      throw NSError(
        domain: "TestCredential",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Keychain locked passkey=topsecret"]
      )
    }
  }

  func deletePassword(for profileID: UUID) throws {}
}

@Suite("PurePTStore Persistence Boundary")
struct PurePTStoreTests {
  @Test("PurePTStore migrates legacy passwords, scrubs JSON, and redacts store errors")
  func testProfileMigrationAndRedaction() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "storeMigration")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileID = UUID()
    let legacyPayload = """
      [{
        "id": "\(profileID.uuidString)",
        "name": "Seedbox",
        "host": "seedbox.example.com",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": true,
        "username": "alice",
        "password": "my-secret-password",
        "downloadDirPresets": [],
        "remotePathMappings": []
      }]
      """
    defaults.set(Data(legacyPayload.utf8), forKey: AppPersistenceKeys.profiles)

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let loaded = store.loadProfilesWithCredentials()
    #expect(loaded.profiles.count == 1)
    #expect(loaded.profiles[0].password == "my-secret-password")
    #expect(loaded.pendingMigrationIDs.isEmpty)
    #expect(try credentials.loadPassword(for: profileID) == "my-secret-password")

    let scrubbedData = try #require(defaults.data(forKey: AppPersistenceKeys.profiles))
    let scrubbedText = String(decoding: scrubbedData, as: UTF8.self)
    #expect(!scrubbedText.contains("my-secret-password"))

    // Failed Keychain load redacts sensitive URLs/passkeys in PurePTStoreError.
    let failingStore = PurePTStore(
      userDefaults: defaults,
      credentialStore: StubFailingCredentialStore(mode: .failLoad)
    )
    do {
      _ = try failingStore.resolveProfile(id: profileID)
      Issue.record("Expected resolveProfile to throw when credential lookup fails")
    } catch let error as PurePTStoreError {
      let description = error.errorDescription ?? ""
      #expect(!description.contains("secret123"))
    }
  }

  @Test("PurePTStore enforces fail-closed PT Safe Mode, profile selection, and H&R fallback")
  func testPTSafeModeSelectionAndHitAndRunPolicy() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "storePolicy")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())

    // PT Safe Mode defaults true when unset.
    #expect(store.isPTSafeModeEnabled())
    store.setPTSafeModeEnabled(false)
    #expect(!store.isPTSafeModeEnabled())

    let p1 = ServerProfile(id: UUID(), name: "Alpha", host: "10.0.0.1", port: 9091)
    let p2 = ServerProfile(id: UUID(), name: "Alpha Two", host: "10.0.0.2", port: 9091)
    try store.upsertProfile(p1)
    try store.upsertProfile(p2)

    let exact = try store.selectProfile(named: "Alpha")
    #expect(exact.id == p1.id)
    #expect(store.selectedProfileID() == p1.id)

    #expect(throws: PurePTStoreError.self) {
      _ = try store.selectProfile(named: "Nonexistent")
    }

    defaults.set(Data("not-json".utf8), forKey: AppPersistenceKeys.hitAndRunPolicy)
    #expect(store.loadHitAndRunPolicy() == HitAndRunPolicy())

    let customPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 120, targetRatio: 2.0, conditionMode: .both)
    )
    try store.saveHitAndRunPolicy(customPolicy)
    #expect(store.loadHitAndRunPolicy() == customPolicy)
  }

  @Test("PurePTStore preserves credentials on metadata upsert and guards corrupt profile JSON")
  func testMetadataUpsertAndCorruptProfileGuard() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "storeMutatorSafety")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)

    // Absent store upsert saves only the explicit profile without injecting .defaultLocal.
    let profileID = UUID()
    let initial = ServerProfile(
      id: profileID,
      name: "Seedbox",
      host: "seedbox.example.com",
      port: 9091,
      password: "rpc-secret-password"
    )
    try store.upsertProfile(initial)
    let stored = store.loadStoredProfiles()
    #expect(stored.count == 1)
    #expect(stored[0].id == profileID)
    #expect(stored[0].password.isEmpty)
    #expect(try credentials.loadPassword(for: profileID) == "rpc-secret-password")

    // Metadata-only upsert (empty password) must preserve stored Keychain credential.
    var metadataEdit = try #require(stored.first)
    metadataEdit.name = "Seedbox Renamed"
    try store.upsertProfile(metadataEdit)
    #expect(store.loadStoredProfiles().map(\.name) == ["Seedbox Renamed"])
    #expect(try credentials.loadPassword(for: profileID) == "rpc-secret-password")

    // Explicit .clear removes the stored credential.
    try store.upsertProfile(metadataEdit, credentialUpdate: .clear)
    #expect(try credentials.loadPassword(for: profileID) == nil)

    // Corrupt profile JSON must cause mutators to throw without clobbering existing data.
    let corruptPayload = Data("corrupt-profile-json".utf8)
    defaults.set(corruptPayload, forKey: AppPersistenceKeys.profiles)

    // Non-throwing read path still falls back gracefully.
    #expect(store.loadStoredProfiles() == [.defaultLocal])

    do {
      try store.upsertProfile(initial)
      Issue.record("Expected upsertProfile to throw on corrupt profile JSON")
    } catch let error as PurePTStoreError {
      if case .decodingFailed = error {
        // Expected.
      } else {
        Issue.record("Expected decodingFailed error, got \(error)")
      }
    }
    #expect(defaults.data(forKey: AppPersistenceKeys.profiles) == corruptPayload)

    do {
      try store.deleteProfile(id: profileID)
      Issue.record("Expected deleteProfile to throw on corrupt profile JSON")
    } catch let error as PurePTStoreError {
      if case .decodingFailed = error {
        // Expected.
      } else {
        Issue.record("Expected decodingFailed error, got \(error)")
      }
    }
    #expect(defaults.data(forKey: AppPersistenceKeys.profiles) == corruptPayload)
  }
}
