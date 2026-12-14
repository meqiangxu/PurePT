import Foundation
import Security

/// Abstraction for persisting and loading per-server RPC passwords.
public protocol CredentialStoring: Sendable {
  /// Loads the stored password for `profileID`, or `nil` when absent.
  func loadPassword(for profileID: UUID) throws -> String?
  /// Persists `password` for `profileID`, deleting it if empty.
  func savePassword(_ password: String, for profileID: UUID) throws
  /// Deletes any stored password for `profileID`.
  func deletePassword(for profileID: UUID) throws
}

/// Abstraction for persisting and loading arbitrary named secrets such as RSS feed URLs.
public protocol PushSecretStoring: Sendable {
  /// Loads the stored secret for `key`, or `nil` when absent.
  func loadSecret(forKey key: String) throws -> String?
  /// Persists `secret` for `key`, deleting it if empty.
  func saveSecret(_ secret: String, forKey key: String) throws
  /// Deletes any stored secret for `key`.
  func deleteSecret(forKey key: String) throws
}

/// Errors surfaced by `KeychainCredentialStore`.
public enum KeychainCredentialStoreError: LocalizedError, Equatable, Sendable {
  /// Underlying Security framework returned an unexpected `OSStatus` code.
  case unexpectedStatus(OSStatus)
  /// Secret payload could not be converted to or from UTF-8 data.
  case invalidData

  /// Human-readable error description without leaking secret values.
  public var errorDescription: String? {
    switch self {
    case .unexpectedStatus(let status):
      let message: String
      #if os(macOS)
        message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
      #else
        message = "OSStatus \(status)"
      #endif
      return "Keychain error (\(status)): \(message)"
    case .invalidData:
      return "Keychain credential data could not be encoded or decoded as UTF-8."
    }
  }
}

/// Injectable Security framework Keychain operations for deterministic unit testing.
public struct KeychainOperations: Sendable {
  /// Wrapper around `SecItemCopyMatching`.
  public let copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  /// Wrapper around `SecItemUpdate`.
  public let update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
  /// Wrapper around `SecItemAdd`.
  public let add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  /// Wrapper around `SecItemDelete`.
  public let delete: @Sendable (CFDictionary) -> OSStatus

  /// Creates an operations bundle with custom Keychain callouts.
  public init(
    copyMatching: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
    update: @escaping @Sendable (CFDictionary, CFDictionary) -> OSStatus,
    add: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
    delete: @escaping @Sendable (CFDictionary) -> OSStatus
  ) {
    self.copyMatching = copyMatching
    self.update = update
    self.add = add
    self.delete = delete
  }

  /// Live Keychain operations backed by the Security framework.
  public static let live = KeychainOperations(
    copyMatching: { query, result in SecItemCopyMatching(query, result) },
    update: { query, attributes in SecItemUpdate(query, attributes) },
    add: { attributes, result in SecItemAdd(attributes, result) },
    delete: { query in SecItemDelete(query) }
  )
}

/// Keychain-backed store for PurePT server RPC passwords and sensitive feed/webhook secrets.
public struct KeychainCredentialStore: CredentialStoring, PushSecretStoring {
  /// Keychain service identifier for server RPC passwords.
  public static let defaultService = "com.purept.app.rpc-credentials"
  /// Keychain service identifier for RSS feed URLs containing passkeys.
  public static let rssFeedURLService = "com.purept.app.rss-feed-urls"
  /// Keychain service identifier for push webhook secrets.
  public static let pushWebhookService = "com.purept.app.push-credentials"

  private let service: String
  private let itemLabel: String
  private let operations: KeychainOperations

  /// Creates a Keychain store targeting `service` with `itemLabel`.
  public init(
    service: String = KeychainCredentialStore.defaultService,
    itemLabel: String = "PurePT Server RPC Password",
    operations: KeychainOperations = .live
  ) {
    self.service = service
    self.itemLabel = itemLabel
    self.operations = operations
  }

  /// Loads the RPC password stored for `profileID`.
  public func loadPassword(for profileID: UUID) throws -> String? {
    try loadSecret(forKey: profileID.uuidString)
  }

  /// Saves or deletes the RPC password for `profileID`.
  public func savePassword(_ password: String, for profileID: UUID) throws {
    try saveSecret(password, forKey: profileID.uuidString)
  }

  /// Deletes the RPC password stored for `profileID`.
  public func deletePassword(for profileID: UUID) throws {
    try deleteSecret(forKey: profileID.uuidString)
  }

  /// Loads a UTF-8 secret stored under `key`.
  public func loadSecret(forKey key: String) throws -> String? {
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

  /// Saves a UTF-8 secret under `key`, deleting the entry if `secret` is empty.
  public func saveSecret(_ secret: String, forKey key: String) throws {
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

  /// Deletes any secret stored under `key`.
  public func deleteSecret(forKey key: String) throws {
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

/// Thread-safe in-memory `CredentialStoring` and `PushSecretStoring` test double.
public final class InMemoryCredentialStore: CredentialStoring, PushSecretStoring,
  @unchecked Sendable
{
  private let lock = NSLock()
  private var storage: [UUID: String]
  private var secretsStorage: [String: String]
  private var forcedLoadError: Error?
  private var forcedSaveError: Error?
  private var forcedDeleteError: Error?

  /// Creates an in-memory credential store with optional pre-populated secrets and error hooks.
  public init(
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

  /// Loads the password for `profileID`, or throws `forcedLoadError` if configured.
  public func loadPassword(for profileID: UUID) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let forcedLoadError {
      throw forcedLoadError
    }
    return storage[profileID]
  }

  /// Stores or deletes the password for `profileID`, or throws `forcedSaveError` if configured.
  public func savePassword(_ password: String, for profileID: UUID) throws {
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

  /// Deletes the password for `profileID`, or throws `forcedDeleteError` if configured.
  public func deletePassword(for profileID: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    if let forcedDeleteError {
      throw forcedDeleteError
    }
    storage.removeValue(forKey: profileID)
  }

  /// Overrides the forced error thrown by `savePassword` / `saveSecret`.
  public func setForcedSaveError(_ error: Error?) {
    lock.lock()
    defer { lock.unlock() }
    forcedSaveError = error
  }

  /// Overrides the forced error thrown by `deletePassword` / `deleteSecret`.
  public func setForcedDeleteError(_ error: Error?) {
    lock.lock()
    defer { lock.unlock() }
    forcedDeleteError = error
  }

  /// Returns a snapshot of currently stored profile passwords.
  public func snapshot() -> [UUID: String] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  /// Loads a named secret, or throws `forcedLoadError` if configured.
  public func loadSecret(forKey key: String) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let forcedLoadError {
      throw forcedLoadError
    }
    return secretsStorage[key]
  }

  /// Stores or deletes a named secret, or throws `forcedSaveError` if configured.
  public func saveSecret(_ secret: String, forKey key: String) throws {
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

  /// Deletes a named secret, or throws `forcedDeleteError` if configured.
  public func deleteSecret(forKey key: String) throws {
    lock.lock()
    defer { lock.unlock() }
    if let forcedDeleteError {
      throw forcedDeleteError
    }
    secretsStorage.removeValue(forKey: key)
  }

  /// Returns a snapshot of currently stored named secrets.
  public func secretSnapshot() -> [String: String] {
    lock.lock()
    defer { lock.unlock() }
    return secretsStorage
  }
}
