import Foundation
import PurePTCore
import Security
import Testing

@testable import PurePT

private final class MockKeychainCallLog: @unchecked Sendable {
  private let lock = NSLock()
  var events: [String] = []
  var updateStatuses: [OSStatus] = []
  var addStatuses: [OSStatus] = []
  var deleteStatuses: [OSStatus] = []
  var copyMatchingStatus: OSStatus = errSecSuccess
  var copyMatchingResult: CFTypeRef?

  func record(_ event: String) {
    lock.lock()
    defer { lock.unlock() }
    events.append(event)
  }

  func nextUpdateStatus() -> OSStatus {
    lock.lock()
    defer { lock.unlock() }
    if updateStatuses.isEmpty {
      return errSecSuccess
    }
    return updateStatuses.removeFirst()
  }

  func nextAddStatus() -> OSStatus {
    lock.lock()
    defer { lock.unlock() }
    if addStatuses.isEmpty {
      return errSecSuccess
    }
    return addStatuses.removeFirst()
  }

  func nextDeleteStatus() -> OSStatus {
    lock.lock()
    defer { lock.unlock() }
    if deleteStatuses.isEmpty {
      return errSecSuccess
    }
    return deleteStatuses.removeFirst()
  }

  func snapshotEvents() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }
}

@Suite("KeychainCredentialStore Tests")
struct KeychainCredentialStoreTests {
  private func makeIsolatedService() -> String {
    "com.purept.tests.keychain.\(UUID().uuidString)"
  }

  private func isAllowedLockedKeychainSkip(_ error: Error) -> Bool {
    guard ProcessInfo.processInfo.environment["PUREPT_ALLOW_LOCKED_KEYCHAIN_SKIP"] == "1" else {
      return false
    }
    guard case .unexpectedStatus(let status) = error as? KeychainCredentialStoreError else {
      return false
    }
    return status == errSecInteractionNotAllowed || status == errSecNoSuchKeychain
  }

  private func makeInjectedOperations(log: MockKeychainCallLog) -> KeychainOperations {
    KeychainOperations(
      copyMatching: { _, result in
        log.record("copyMatching")
        if let result {
          result.pointee = log.copyMatchingResult
        }
        return log.copyMatchingStatus
      },
      update: { _, _ in
        let status = log.nextUpdateStatus()
        log.record("update(\(status))")
        return status
      },
      add: { _, _ in
        let status = log.nextAddStatus()
        log.record("add(\(status))")
        return status
      },
      delete: { _ in
        let status = log.nextDeleteStatus()
        log.record("delete(\(status))")
        return status
      }
    )
  }

  @Test("Real Keychain round-trip: add, update, delete, and profile isolation")
  func realKeychainRoundTrip() throws {
    let service = makeIsolatedService()
    let store = KeychainCredentialStore(service: service)
    let profileA = UUID()
    let profileB = UUID()
    defer {
      try? store.deletePassword(for: profileA)
      try? store.deletePassword(for: profileB)
    }

    do {
      #expect(try store.loadPassword(for: profileA) == nil)
      try store.deletePassword(for: profileA)

      let initialPassword = "p@ss-🔑-αβγ-\(UUID().uuidString)"
      try store.savePassword(initialPassword, for: profileA)
      #expect(try store.loadPassword(for: profileA) == initialPassword)
      #expect(try store.loadPassword(for: profileB) == nil)

      let updatedPassword = "updated-🔒-\(UUID().uuidString)"
      try store.savePassword(updatedPassword, for: profileA)
      try store.savePassword("other-secret", for: profileB)
      #expect(try store.loadPassword(for: profileA) == updatedPassword)
      #expect(try store.loadPassword(for: profileB) == "other-secret")

      // Empty password deletes only profileA
      try store.savePassword("", for: profileA)
      #expect(try store.loadPassword(for: profileA) == nil)
      #expect(try store.loadPassword(for: profileB) == "other-secret")

      try store.deletePassword(for: profileB)
      #expect(try store.loadPassword(for: profileB) == nil)
    } catch {
      if isAllowedLockedKeychainSkip(error) {
        return
      }
      throw error
    }
  }

  @Test("Default savePassword fails closed on errSecAuthFailed without deleting item")
  func aclAuthFailedFailsClosedByDefault() throws {
    let log = MockKeychainCallLog()
    log.updateStatuses = [errSecAuthFailed]
    log.deleteStatuses = [errSecSuccess]
    log.addStatuses = [errSecSuccess]

    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: log)
    )
    #expect(throws: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)) {
      try store.savePassword("secret-1", for: UUID())
    }

    #expect(
      log.snapshotEvents() == [
        "update(\(errSecAuthFailed))"
      ]
    )
  }

  @Test("Explicit replacePassword recovers from errSecAuthFailed via delete and re-add")
  func replacePasswordRecoversFromAuthFailed() throws {
    let log = MockKeychainCallLog()
    log.updateStatuses = [errSecAuthFailed]
    log.deleteStatuses = [errSecSuccess]
    log.addStatuses = [errSecSuccess]

    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: log)
    )
    try store.replacePassword("secret-1", for: UUID())

    #expect(
      log.snapshotEvents() == [
        "update(\(errSecAuthFailed))",
        "delete(\(errSecSuccess))",
        "add(\(errSecSuccess))",
      ]
    )
  }

  @Test("errSecInteractionNotAllowed fails closed without deleting or re-adding Keychain item")
  func aclInteractionNotAllowedRecoversViaDeleteAndAdd() throws {
    let log = MockKeychainCallLog()
    log.updateStatuses = [errSecInteractionNotAllowed]

    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: log)
    )
    #expect(throws: KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed)) {
      try store.savePassword("secret-2", for: UUID())
    }

    #expect(
      log.snapshotEvents() == [
        "update(\(errSecInteractionNotAllowed))"
      ]
    )
  }

  @Test("ACL recovery throws original update status if stale item deletion fails")
  func aclRecoveryThrowsWhenDeleteFails() {
    let log = MockKeychainCallLog()
    log.updateStatuses = [errSecAuthFailed]
    log.deleteStatuses = [errSecIO]

    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: log)
    )
    #expect(throws: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)) {
      try store.replacePassword("secret-3", for: UUID())
    }
  }

  @Test("SecItemAdd errSecDuplicateItem retries SecItemUpdate and succeeds")
  func duplicateItemOnAddRetriesUpdate() throws {
    let log = MockKeychainCallLog()
    log.updateStatuses = [errSecItemNotFound, errSecSuccess]
    log.addStatuses = [errSecDuplicateItem]

    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: log)
    )
    try store.savePassword("secret-4", for: UUID())

    #expect(
      log.snapshotEvents() == [
        "update(\(errSecItemNotFound))",
        "add(\(errSecDuplicateItem))",
        "update(\(errSecSuccess))",
      ]
    )
  }

  @Test("Non-UTF-8 data from Keychain throws invalidData")
  func nonUTF8DataThrowsInvalidData() {
    let log = MockKeychainCallLog()
    log.copyMatchingStatus = errSecSuccess
    log.copyMatchingResult = Data([0xFF, 0xFE, 0xFD]) as CFData

    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: log)
    )
    #expect(throws: KeychainCredentialStoreError.invalidData) {
      _ = try store.loadPassword(for: UUID())
    }
  }

  @Test("KeychainCredentialStoreError formats error descriptions cleanly")
  func errorDescriptionsFormatCleanly() {
    let statusError = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let statusMessage = statusError.errorDescription ?? ""
    #expect(statusMessage.contains("\(errSecAuthFailed)"))

    let invalidDataMessage = KeychainCredentialStoreError.invalidData.errorDescription ?? ""
    #expect(invalidDataMessage.contains("UTF-8"))
  }

  @Test("KeychainAccessFailure classifies denied, locked, cancelled, invalidData, and missing")
  func classifiesKeychainFailures() {
    let denied = KeychainAccessFailure.classify(
      KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    #expect(denied?.kind == .denied)
    #expect(denied?.status == errSecAuthFailed)

    let locked = KeychainAccessFailure.classify(
      KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed)
    )
    #expect(locked?.kind == .locked)
    #expect(locked?.status == errSecInteractionNotAllowed)

    let cancelled = KeychainAccessFailure.classify(
      KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled)
    )
    #expect(cancelled?.kind == .cancelled)
    #expect(cancelled?.status == errSecUserCanceled)

    let invalidData = KeychainAccessFailure.classify(KeychainCredentialStoreError.invalidData)
    #expect(invalidData?.kind == .invalidData)
    #expect(invalidData?.status == nil)

    let missingLog = MockKeychainCallLog()
    missingLog.copyMatchingStatus = errSecItemNotFound
    let store = KeychainCredentialStore(
      service: makeIsolatedService(),
      operations: makeInjectedOperations(log: missingLog)
    )
    let missingValue = try? store.loadPassword(for: UUID())
    #expect(missingValue == nil)

    let nonKeychain = KeychainAccessFailure.classify(URLError(.timedOut))
    #expect(nonKeychain == nil)
  }

  @Test("CorePlatformAdapter produces distinct non-secret descriptions for Keychain statuses")
  func platformAdapterKeychainCopyIsDistinct() {
    let denied = CorePlatformAdapter.keychainErrorDescription(for: errSecAuthFailed)
    let locked = CorePlatformAdapter.keychainErrorDescription(for: errSecInteractionNotAllowed)
    let cancelled = CorePlatformAdapter.keychainErrorDescription(for: errSecUserCanceled)

    #expect(denied.contains("denied"))
    #expect(locked.contains("Unlock"))
    #expect(cancelled.contains("cancelled"))
    #expect(denied != locked)
    #expect(locked != cancelled)
    #expect(denied != cancelled)
  }
}
