import Foundation
import Security

protocol CredentialStoring: Sendable {
  func loadPassword(for profileID: UUID) throws -> String?
  func savePassword(_ password: String, for profileID: UUID) throws
  func deletePassword(for profileID: UUID) throws
}

protocol PushSecretStoring: Sendable {
  func loadSecret(forKey key: String) throws -> String?
  func saveSecret(_ secret: String, forKey key: String) throws
  func deleteSecret(forKey key: String) throws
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

struct KeychainOperations: Sendable {
  let copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  let update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
  let add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  let delete: @Sendable (CFDictionary) -> OSStatus

  static let live = KeychainOperations(
    copyMatching: { query, result in SecItemCopyMatching(query, result) },
    update: { query, attributes in SecItemUpdate(query, attributes) },
    add: { attributes, result in SecItemAdd(attributes, result) },
    delete: { query in SecItemDelete(query) }
  )
}

struct KeychainCredentialStore: CredentialStoring, PushSecretStoring {
  static let defaultService = "com.purept.app.rpc-credentials"
  static let rssFeedURLService = "com.purept.app.rss-feed-urls"
  static let pushWebhookService = "com.purept.app.push-credentials"

  private let service: String
  private let itemLabel: String
  private let operations: KeychainOperations

  init(
    service: String = KeychainCredentialStore.defaultService,
    itemLabel: String = "PurePT Server RPC Password",
    operations: KeychainOperations = .live
  ) {
    self.service = service
    self.itemLabel = itemLabel
    self.operations = operations
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    try loadSecret(forKey: profileID.uuidString)
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    try saveSecret(password, forKey: profileID.uuidString)
  }

  func deletePassword(for profileID: UUID) throws {
    try deleteSecret(forKey: profileID.uuidString)
  }

  func loadSecret(forKey key: String) throws -> String? {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: key,
      kSecReturnData: true,
      kSecMatchLimit: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = operations.copyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound {
      return nil
    }
    guard status == errSecSuccess else {
      throw KeychainCredentialStoreError.unexpectedStatus(status)
    }
    guard let data = item as? Data, let secret = String(data: data, encoding: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    return secret
  }

  func saveSecret(_ secret: String, forKey key: String) throws {
    if secret.isEmpty {
      try deleteSecret(forKey: key)
      return
    }
    guard let data = secret.data(using: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: key,
    ]
    let updateAttributes: [CFString: Any] = [
      kSecValueData: data,
      kSecAttrLabel: itemLabel,
    ]
    let updateStatus = operations.update(query as CFDictionary, updateAttributes as CFDictionary)
    if updateStatus == errSecSuccess {
      return
    }
    if updateStatus == errSecAuthFailed || updateStatus == errSecInteractionNotAllowed {
      let deleteStatus = operations.delete(query as CFDictionary)
      guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
        throw KeychainCredentialStoreError.unexpectedStatus(updateStatus)
      }
    } else {
      guard updateStatus == errSecItemNotFound else {
        throw KeychainCredentialStoreError.unexpectedStatus(updateStatus)
      }
    }

    var addAttributes = query
    addAttributes[kSecAttrLabel] = itemLabel
    addAttributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
    addAttributes[kSecValueData] = data
    let addStatus = operations.add(addAttributes as CFDictionary, nil)
    if addStatus == errSecSuccess {
      return
    }
    if addStatus == errSecDuplicateItem {
      let retryStatus = operations.update(query as CFDictionary, updateAttributes as CFDictionary)
      guard retryStatus == errSecSuccess else {
        throw KeychainCredentialStoreError.unexpectedStatus(retryStatus)
      }
      return
    }
    throw KeychainCredentialStoreError.unexpectedStatus(addStatus)
  }

  func deleteSecret(forKey key: String) throws {
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: key,
    ]
    let status = operations.delete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainCredentialStoreError.unexpectedStatus(status)
    }
  }
}

final class InMemoryCredentialStore: CredentialStoring, PushSecretStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [UUID: String]
  private var secretsStorage: [String: String]
  private var forcedLoadError: Error?
  private var forcedSaveError: Error?
  private var forcedDeleteError: Error?

  init(
    initialPasswords: [UUID: String] = [:],
    initialSecrets: [String: String] = [:],
    forcedLoadError: Error? = nil,
    forcedSaveError: Error? = nil,
    forcedDeleteError: Error? = nil
  ) {
    self.storage = initialPasswords
    self.secretsStorage = initialSecrets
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

  func setForcedDeleteError(_ error: Error?) {
    lock.lock()
    defer { lock.unlock() }
    forcedDeleteError = error
  }

  func snapshot() -> [UUID: String] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func loadSecret(forKey key: String) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let forcedLoadError {
      throw forcedLoadError
    }
    return secretsStorage[key]
  }

  func saveSecret(_ secret: String, forKey key: String) throws {
    lock.lock()
    defer { lock.unlock() }
    if let forcedSaveError {
      throw forcedSaveError
    }
    if secret.isEmpty {
      secretsStorage.removeValue(forKey: key)
    } else {
      secretsStorage[key] = secret
    }
  }

  func deleteSecret(forKey key: String) throws {
    lock.lock()
    defer { lock.unlock() }
    if let forcedDeleteError {
      throw forcedDeleteError
    }
    secretsStorage.removeValue(forKey: key)
  }

  func secretSnapshot() -> [String: String] {
    lock.lock()
    defer { lock.unlock() }
    return secretsStorage
  }
}
