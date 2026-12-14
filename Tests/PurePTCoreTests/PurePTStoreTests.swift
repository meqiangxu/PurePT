import Foundation
import PurePTCore
import Testing

private final class StubFailingCredentialStore: CredentialStoring, @unchecked Sendable {
  enum Mode {
    case failSave
    case failLoad
    case failDelete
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

  func deletePassword(for profileID: UUID) throws {
    if mode == .failDelete {
      throw NSError(
        domain: "TestCredential",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Delete failed passkey=topsecret"]
      )
    }
  }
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

  @Test("PurePTStore preserves unmigrated legacy passwords and handles duplicate UUIDs")
  func testLegacyPasswordPreservationAndDuplicateUUIDs() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "storeLegacySafety")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let id1 = UUID()
    let id2 = UUID()
    let legacyJSON = """
      [
        {
          "id": "\(id1.uuidString)",
          "name": "One",
          "host": "one.example.com",
          "port": 9091,
          "rpcPath": "/transmission/rpc",
          "useHTTPS": false,
          "username": "u1",
          "password": "legacy-secret-1"
        },
        {
          "id": "\(id2.uuidString)",
          "name": "Two",
          "host": "two.example.com",
          "port": 9091,
          "rpcPath": "/transmission/rpc",
          "useHTTPS": false,
          "username": "u2",
          "password": "legacy-secret-2"
        }
      ]
      """
    defaults.set(Data(legacyJSON.utf8), forKey: AppPersistenceKeys.profiles)

    let failingCredentials = FailingSaveCredentialStore(failingIDs: [id1])
    let store = PurePTStore(userDefaults: defaults, credentialStore: failingCredentials)

    // Metadata-only edit on id1 while Keychain save fails must preserve id1's legacy password.
    let editedOne = ServerProfile(
      id: id1,
      name: "One Renamed",
      host: "one.example.com",
      port: 9091,
      username: "u1",
      password: ""
    )
    try store.upsertProfile(editedOne, credentialUpdate: .keep)

    let rawAfterUpsert = try #require(defaults.data(forKey: AppPersistenceKeys.profiles))
    let decodedAfterUpsert = try JSONDecoder().decode([ServerProfile].self, from: rawAfterUpsert)
    #expect(decodedAfterUpsert.first(where: { $0.id == id1 })?.password == "legacy-secret-1")
    // id2 was migrated to Keychain cleanly and scrubbed from UserDefaults.
    #expect(try failingCredentials.loadPassword(for: id2) == "legacy-secret-2")
    #expect(decodedAfterUpsert.first(where: { $0.id == id2 })?.password.isEmpty == true)

    // Deleting id2 while id1 still cannot migrate keeps id1's legacy password intact.
    try store.deleteProfile(id: id2)
    let rawAfterDelete = try #require(defaults.data(forKey: AppPersistenceKeys.profiles))
    let decodedAfterDelete = try JSONDecoder().decode([ServerProfile].self, from: rawAfterDelete)
    #expect(decodedAfterDelete.first(where: { $0.id == id1 })?.password == "legacy-secret-1")

    // Duplicate UUIDs in saveProfiles with pendingMigrationIDs must not trap.
    let dupA = ServerProfile(id: id1, name: "Dup A", host: "a.local", port: 9091, password: "p1")
    let dupB = ServerProfile(id: id1, name: "Dup B", host: "b.local", port: 9091, password: "")
    try store.saveProfiles([dupA, dupB], pendingMigrationIDs: [id1])
    let rawAfterDup = try #require(defaults.data(forKey: AppPersistenceKeys.profiles))
    let decodedAfterDup = try JSONDecoder().decode([ServerProfile].self, from: rawAfterDup)
    #expect(decodedAfterDup.count == 2)
    #expect(decodedAfterDup[0].password == "p1")
  }

  @Test("Concurrent upsertProfile calls serialize cleanly without losing updates")
  func testConcurrentUpsertSerialization() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "storeConcurrency")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)

    let ids = (0..<8).map { _ in UUID() }
    try await withThrowingTaskGroup(of: Void.self) { group in
      for (idx, id) in ids.enumerated() {
        group.addTask {
          let profile = ServerProfile(
            id: id,
            name: "Concurrent \(idx)",
            host: "127.0.0.\(idx + 1)",
            port: 9091,
            password: "pw-\(idx)"
          )
          try store.upsertProfile(profile)
        }
      }
      try await group.waitForAll()
    }

    let loaded = store.loadStoredProfiles()
    #expect(loaded.count == 8)
    for id in ids {
      #expect(loaded.contains(where: { $0.id == id }))
    }
  }

  @Test("CoreInMemoryUserDefaults round-trips Float, URL, dictionaryRepresentation, and domain")
  func testCoreInMemoryUserDefaultsOverrides() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "inMemoryOverrides")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    defaults.set(Float(1.5), forKey: "floatKey")
    #expect(defaults.float(forKey: "floatKey") == 1.5)

    let sampleURL = try #require(URL(string: "https://example.org/path"))
    defaults.set(sampleURL, forKey: "urlKey")
    #expect(defaults.url(forKey: "urlKey") == sampleURL)
    defaults.set(nil as URL?, forKey: "urlKey")
    #expect(defaults.url(forKey: "urlKey") == nil)

    let dict = defaults.dictionaryRepresentation()
    #expect((dict["floatKey"] as? Float) == 1.5)

    defaults.setPersistentDomain(["domainKey": "hello"], forName: suiteName)
    #expect(defaults.string(forKey: "domainKey") == "hello")
  }

  @Test("Legacy migration failures track pendingMigrationIDs and failedLoadIDs")
  func testMigrationFailuresAndPendingIDs() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "migrationFailures")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let id1 = UUID()
    let id2 = UUID()
    let payload = """
      [
        {
          "id":"\(id1.uuidString)","name":"P1","host":"h1","port":9091,
          "rpcPath":"/transmission/rpc","useHTTPS":false,"username":"u1","password":"pw1",
          "downloadDirPresets":[],"remotePathMappings":[]
        },
        {
          "id":"\(id2.uuidString)","name":"P2","host":"h2","port":9091,
          "rpcPath":"/transmission/rpc","useHTTPS":false,"username":"u2","password":"pw2",
          "downloadDirPresets":[],"remotePathMappings":[]
        }
      ]
      """
    defaults.set(Data(payload.utf8), forKey: AppPersistenceKeys.profiles)

    let failSaveStore = PurePTStore(
      userDefaults: defaults,
      credentialStore: StubFailingCredentialStore(mode: .failSave)
    )
    let loadFailSave = failSaveStore.loadProfilesWithCredentials()
    #expect(loadFailSave.pendingMigrationIDs == Set([id1, id2]))
    #expect(loadFailSave.failedLoadIDs.isEmpty)

    try failSaveStore.saveProfiles(loadFailSave.profiles, pendingMigrationIDs: Set([id1]))
    let rawSaved = try #require(defaults.data(forKey: AppPersistenceKeys.profiles))
    let decodedRaw = try JSONDecoder().decode([ServerProfile].self, from: rawSaved)
    #expect(decodedRaw.first(where: { $0.id == id1 })?.password == "pw1")
    #expect(decodedRaw.first(where: { $0.id == id2 })?.password.isEmpty == true)

    let failLoadStore = PurePTStore(
      userDefaults: defaults,
      credentialStore: StubFailingCredentialStore(mode: .failLoad)
    )
    let loadFailCreds = failLoadStore.loadProfilesWithCredentials()
    #expect(loadFailCreds.failedLoadIDs.contains(id2))
  }

  @Test("Keychain load/save/delete error paths and deleteProfile selection promotion")
  func testKeychainErrorsAndDeletePromotion() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "keychainErrors")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let p1 = ServerProfile(name: "One", host: "10.0.0.1", port: 9091, password: "p1")
    let p2 = ServerProfile(name: "Two", host: "10.0.0.2", port: 9091, password: "p2")

    // upsertProfile with .failSave throws credentialSaveFailed without mutating stored profiles
    let failSaveStore = PurePTStore(
      userDefaults: defaults,
      credentialStore: StubFailingCredentialStore(mode: .failSave)
    )
    do {
      try failSaveStore.upsertProfile(p1)
      Issue.record("Expected credentialSaveFailed")
    } catch PurePTStoreError.credentialSaveFailed(profileName: _, detail: let detail) {
      #expect(!detail.contains("topsecret"))
    }

    let memCreds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: memCreds)
    try store.upsertProfile(p1)
    try store.upsertProfile(p2)
    store.setSelectedProfileID(p1.id)

    // Empty password with .set deletes stored credential
    var p1Cleared = p1
    p1Cleared.password = ""
    try store.upsertProfile(p1Cleared, credentialUpdate: .set)
    #expect(try memCreds.loadPassword(for: p1.id) == nil)

    // .set with empty password on .failDelete throws credentialSaveFailed
    let failDeleteStore = PurePTStore(
      userDefaults: defaults,
      credentialStore: StubFailingCredentialStore(mode: .failDelete)
    )
    do {
      try failDeleteStore.upsertProfile(p2, credentialUpdate: .set)
    } catch {
      Issue.record("Unexpected error for non-empty password: \(error)")
    }
    var p2Cleared = p2
    p2Cleared.password = ""
    do {
      try failDeleteStore.upsertProfile(p2Cleared, credentialUpdate: .set)
      Issue.record("Expected credentialSaveFailed on failDelete")
    } catch PurePTStoreError.credentialSaveFailed(profileName: _, detail: let detail) {
      #expect(!detail.contains("topsecret"))
    }

    // deleteProfile with .failDelete removes profile from UserDefaults without throwing
    try failDeleteStore.deleteProfile(id: p1.id)
    #expect(store.selectedProfileID() == p2.id)

    // Deleting final profile clears UserDefaults keys
    try store.deleteProfile(id: p2.id)
    #expect(defaults.data(forKey: AppPersistenceKeys.profiles) == nil)
    #expect(defaults.string(forKey: AppPersistenceKeys.selectedProfileID) == nil)

    // Deleting unknown UUID throws .profileNotFound
    do {
      try store.deleteProfile(id: UUID())
      Issue.record("Expected profileNotFound")
    } catch PurePTStoreError.profileNotFound {
      // Expected
    }
  }

  @Test("selectProfile(named:) and matchingProfiles(query:) resolution and ranking")
  func testSelectProfileNamedAndMatchingProfiles() throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "selectNamed")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(
      userDefaults: defaults,
      credentialStore: InMemoryCredentialStore()
    )
    let p1 = ServerProfile(name: "Alpha", host: "alpha.internal", port: 9091)
    let p2 = ServerProfile(name: "AlphaNAS", host: "nas.internal", port: 9091)
    let p3 = ServerProfile(name: "BetaBox", host: "beta.internal", port: 9091)
    try store.saveProfiles([p1, p2, p3], pendingMigrationIDs: [])

    // Exact case-insensitive match
    let exact = try store.selectProfile(named: "alpha")
    #expect(exact.id == p1.id)

    // Unambiguous substring match (name & displayAddress)
    let subName = try store.selectProfile(named: "Beta")
    #expect(subName.id == p3.id)
    let subAddr = try store.selectProfile(named: "nas.internal")
    #expect(subAddr.id == p2.id)

    // Ambiguous substring throws .ambiguousProfileName
    do {
      _ = try store.selectProfile(named: "internal")
      Issue.record("Expected ambiguousProfileName")
    } catch PurePTStoreError.ambiguousProfileName {
      // Expected
    }

    // Blank query throws .profileNotFound
    do {
      _ = try store.selectProfile(named: "   ")
      Issue.record("Expected profileNotFound for blank query")
    } catch PurePTStoreError.profileNotFound {
      // Expected
    }

    // matchingProfiles ranking: blank returns all; non-blank ranks exact -> prefix -> substring
    #expect(store.matchingProfiles(query: "  ").count == 3)
    let ranked = store.matchingProfiles(query: "alpha")
    #expect(ranked.map(\.id) == [p1.id, p2.id])
  }
}

private final class FailingSaveCredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [UUID: String] = [:]
  private let failingIDs: Set<UUID>

  init(failingIDs: Set<UUID>) {
    self.failingIDs = failingIDs
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    return storage[profileID]
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    if failingIDs.contains(profileID) {
      throw KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed)
    }
    lock.lock()
    storage[profileID] = password
    lock.unlock()
  }

  func deletePassword(for profileID: UUID) throws {
    lock.lock()
    storage.removeValue(forKey: profileID)
    lock.unlock()
  }
}
