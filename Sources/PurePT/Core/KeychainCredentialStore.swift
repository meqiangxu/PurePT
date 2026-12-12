import Foundation
import Security

protocol CredentialStoring: Sendable {
  func loadPassword(for profileID: UUID) throws -> String?
  func savePassword(_ password: String, for profileID: UUID) throws
  func deletePassword(for profileID: UUID) throws
}

enum KeychainCredentialStoreError: LocalizedError, Equatable, Sendable {
  case unexpectedStatus(OSStatus)
  case invalidData

  var errorDescription: String? {
    switch self {
    case .unexpectedStatus(let status):
      let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
      return "Keychain error (\(status)): \(message)"
    case .invalidData:
      return "Keychain credential data could not be encoded or decoded as UTF-8."
    }
  }
}

struct KeychainCredentialStore: CredentialStoring {
  static let defaultService = "com.purept.app.rpc-credentials"

  private let service: String

  init(service: String = KeychainCredentialStore.defaultService) {
    self.service = service
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: profileID.uuidString,
      kSecReturnData: true,
      kSecMatchLimit: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound {
      return nil
    }
    guard status == errSecSuccess else {
      throw KeychainCredentialStoreError.unexpectedStatus(status)
    }
    guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    return password
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    if password.isEmpty {
      try deletePassword(for: profileID)
      return
    }
    guard let data = password.data(using: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: profileID.uuidString,
    ]
    let updateAttributes: [CFString: Any] = [
      kSecValueData: data,
      kSecAttrLabel: "PurePT Server RPC Password",
    ]
    let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
    if updateStatus == errSecSuccess {
      return
    }
    guard updateStatus == errSecItemNotFound else {
      throw KeychainCredentialStoreError.unexpectedStatus(updateStatus)
    }

    var addAttributes = query
    addAttributes[kSecAttrLabel] = "PurePT Server RPC Password"
    addAttributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
    addAttributes[kSecValueData] = data
    let addStatus = SecItemAdd(addAttributes as CFDictionary, nil)
    if addStatus == errSecSuccess {
      return
    }
    if addStatus == errSecDuplicateItem {
      let retryStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
      guard retryStatus == errSecSuccess else {
        throw KeychainCredentialStoreError.unexpectedStatus(retryStatus)
      }
      return
    }
    throw KeychainCredentialStoreError.unexpectedStatus(addStatus)
  }

  func deletePassword(for profileID: UUID) throws {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: profileID.uuidString,
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainCredentialStoreError.unexpectedStatus(status)
    }
  }
}

final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [UUID: String]
  private var forcedLoadError: Error?
  private var forcedSaveError: Error?
  private var forcedDeleteError: Error?

  init(
    initialPasswords: [UUID: String] = [:],
    forcedLoadError: Error? = nil,
    forcedSaveError: Error? = nil,
    forcedDeleteError: Error? = nil
  ) {
    self.storage = initialPasswords
    self.forcedLoadError = forcedLoadError
    self.forcedSaveError = forcedSaveError
    self.forcedDeleteError = forcedDeleteError
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let forcedLoadError {
      throw forcedLoadError
    }
    return storage[profileID]
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    if let forcedSaveError {
      throw forcedSaveError
    }
    if password.isEmpty {
      storage.removeValue(forKey: profileID)
    } else {
      storage[profileID] = password
    }
  }

  func deletePassword(for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    if let forcedDeleteError {
      throw forcedDeleteError
    }
    storage.removeValue(forKey: profileID)
  }

  func setForcedSaveError(_ error: Error?) {
    lock.lock()
    defer { lock.unlock() }
    forcedSaveError = error
  }

  func snapshot() -> [UUID: String] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }
}
