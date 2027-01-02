import Foundation
import Security

/// Abstraction for persisting and loading per-server RPC passwords.
public protocol CredentialStoring: Sendable {
  /// Loads the stored password for `profileID`, or `nil` when absent.
  func loadPassword(for profileID: UUID) throws -> String?
  /// Persists `password` for `profileID`, deleting it if empty.
  func savePassword(_ password: String, for profileID: UUID) throws
  /// Explicitly replaces `password` for `profileID`, allowing ACL reset on authorization failure.
  func replacePassword(_ password: String, for profileID: UUID) throws
  /// Deletes any stored password for `profileID`.
  func deletePassword(for profileID: UUID) throws
}

extension CredentialStoring {
  /// Default explicit replacement delegating to `savePassword`.
  public func replacePassword(_ password: String, for profileID: UUID) throws {
    try savePassword(password, for: profileID)
  }
}

/// Abstraction for persisting and loading arbitrary named secrets such as RSS feed URLs.
public protocol PushSecretStoring: Sendable {
  /// Loads the stored secret for `key`, or `nil` when absent.
  func loadSecret(forKey key: String) throws -> String?
  /// Persists `secret` for `key`, deleting it if empty.
  func saveSecret(_ secret: String, forKey key: String) throws
  /// Explicitly replaces `secret` for `key`, allowing ACL reset on authorization failure.
  func replaceSecret(_ secret: String, forKey key: String) throws
  /// Deletes any stored secret for `key`.
  func deleteSecret(forKey key: String) throws
}

extension PushSecretStoring {
  /// Default explicit replacement delegating to `saveSecret`.
  public func replaceSecret(_ secret: String, forKey key: String) throws {
    try saveSecret(secret, forKey: key)
  }
}

/// Structured classification of Keychain access failures without exposing secrets.
public enum KeychainAccessFailureKind: String, Equatable, Hashable, Codable, Sendable {
  /// Access was denied due to Keychain ACL or signing identity mismatch.
  case denied
  /// Keychain is locked or non-interactive helper access is not allowed.
  case locked
  /// User cancelled the Keychain authorization prompt.
  case cancelled
  /// Stored Keychain payload could not be decoded as valid UTF-8 data.
  case invalidData
  /// Any other unexpected Security framework error status.
  case other
}

/// Classified, redacted representation of a failed Keychain read or write.
public struct KeychainAccessFailure: Equatable, Hashable, Sendable {
  /// Structured failure category.
  public let kind: KeychainAccessFailureKind
  /// Underlying Security framework status code when applicable.
  public let status: OSStatus?
  /// Human-readable redacted error message safe to display in UI and logs.
  public let redactedMessage: String

  /// Creates a classified Keychain access failure.
  public init(kind: KeychainAccessFailureKind, status: OSStatus? = nil, redactedMessage: String) {
    self.kind = kind
    self.status = status
    self.redactedMessage = SensitiveTextRedactor.redactSensitiveText(redactedMessage)
  }

  /// Classifies `error` if it originated from `KeychainCredentialStore`, otherwise returns `nil`.
  public static func classify(_ error: Error) -> KeychainAccessFailure? {
    guard let keychainError = error as? KeychainCredentialStoreError else {
      return nil
    }
    let detail =
      keychainError.errorDescription
      ?? SensitiveTextRedactor.redactSensitiveText(keychainError.localizedDescription)
    switch keychainError {
    case .invalidData:
      return KeychainAccessFailure(kind: .invalidData, status: nil, redactedMessage: detail)
    case .unexpectedStatus(let status):
      let kind: KeychainAccessFailureKind
      switch status {
      case errSecAuthFailed, errSecInteractionRequired:
        kind = .denied
      case errSecInteractionNotAllowed:
        kind = .locked
      case errSecUserCanceled:
        kind = .cancelled
      default:
        kind = .other
      }
      return KeychainAccessFailure(kind: kind, status: status, redactedMessage: detail)
    }
  }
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
      return CorePlatformAdapter.keychainErrorDescription(for: status)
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
  /// Keychain service identifier for opt-in external AI provider API keys.
  public static let externalAIProviderService = "com.purept.app.external-ai-credentials"
  /// Shared Keychain Access Group suffix for Developer ID signed PurePT binaries.
  public static let sharedAccessGroupSuffix = "com.purept.shared"
  /// Info.plist key advertising a configured Keychain Access Group suffix.
  public static let infoPlistAccessGroupSuffixKey = "PurePTKeychainAccessGroupSuffix"
  /// Environment variable overriding the Keychain Access Group used by `KeychainCredentialStore`.
  public static let accessGroupEnvKey = "PUREPT_KEYCHAIN_ACCESS_GROUP"

  /// Resolves the shared Keychain Access Group suffix from Info.plist or the built-in default.
  public static func resolveSharedAccessGroupSuffix(
    infoDictionary: [String: Any]? = nil
  ) -> String {
    let resolvedInfo = infoDictionary ?? Bundle.main.infoDictionary
    if let raw = resolvedInfo?[infoPlistAccessGroupSuffixKey] as? String {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty && !trimmed.contains("$(") {
        return trimmed
      }
    }
    return sharedAccessGroupSuffix
  }

  private let service: String
  private let itemLabel: String
  /// Optional Keychain Access Group used with the Data Protection Keychain when entitled.
  public let accessGroup: String?
  private let operations: KeychainOperations

  /// Resolves the shared Keychain Access Group from environment or embedded entitlements.
  public static func resolveDefaultAccessGroup(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    entitledGroups: [String]? = nil
  ) -> String? {
    if let envGroup = environment[accessGroupEnvKey]?.trimmingCharacters(
      in: .whitespacesAndNewlines
    ),
      !envGroup.isEmpty
    {
      return envGroup
    }

    let groups = entitledGroups ?? currentProcessEntitledKeychainAccessGroups()
    for rawGroup in groups {
      let group = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
      if group == sharedAccessGroupSuffix || group.hasSuffix(".\(sharedAccessGroupSuffix)") {
        return group
      }
    }
    for rawGroup in groups {
      let group = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
      guard group.hasSuffix(".*") else { continue }
      let prefix = String(group.dropLast(2))
      if !prefix.isEmpty {
        return "\(prefix).\(sharedAccessGroupSuffix)"
      }
    }
    return nil
  }

  private static func currentProcessEntitledKeychainAccessGroups() -> [String] {
    CorePlatformAdapter.entitlementStringArray(forKey: "keychain-access-groups")
  }

  /// Creates a Keychain store targeting `service` with `itemLabel` and optional `accessGroup`.
  public init(
    service: String = KeychainCredentialStore.defaultService,
    itemLabel: String = "PurePT Server RPC Password",
    accessGroup: String? = KeychainCredentialStore.resolveDefaultAccessGroup(),
    operations: KeychainOperations = .live
  ) {
    self.service = service
    self.itemLabel = itemLabel
    let trimmedGroup = accessGroup?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.accessGroup = (trimmedGroup?.isEmpty == false) ? trimmedGroup : nil
    self.operations = operations
  }

  /// Loads the RPC password stored for `profileID`.
  public func loadPassword(for profileID: UUID) throws -> String? {
    try loadSecret(forKey: profileID.uuidString)
  }

  /// Reads the password and its opaque write ID in one query.
  ///
  /// Separate reads could pair a new password with the previous endpoint during a host save.
  func shareCredential(for profileID: UUID) throws -> (password: String, revision: UUID?)? {
    var query = baseQuery(forKey: profileID.uuidString, accessGroup: accessGroup)
    query[kSecReturnData] = true
    query[kSecReturnAttributes] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = operations.copyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else {
      throw KeychainCredentialStoreError.unexpectedStatus(status)
    }
    guard let item = result as? [String: Any],
      let data = item[kSecValueData as String] as? Data,
      let password = String(data: data, encoding: .utf8)
    else { throw KeychainCredentialStoreError.invalidData }
    guard let raw = item[kSecAttrGeneric as String] else { return (password, nil) }
    guard let bytes = raw as? Data,
      let revision = UUID(uuidString: String(decoding: bytes, as: UTF8.self))
    else { throw KeychainCredentialStoreError.invalidData }
    return (password, revision)
  }

  /// Saves or deletes the RPC password for `profileID` without resetting Keychain ACLs.
  public func savePassword(_ password: String, for profileID: UUID) throws {
    try saveSecret(password, forKey: profileID.uuidString)
  }

  /// Explicitly replaces the RPC password for `profileID`, allowing ACL reset on denial.
  public func replacePassword(_ password: String, for profileID: UUID) throws {
    try replaceSecret(password, forKey: profileID.uuidString)
  }

  /// Deletes the RPC password stored for `profileID`.
  public func deletePassword(for profileID: UUID) throws {
    try deleteSecret(forKey: profileID.uuidString)
  }

  /// Loads a UTF-8 secret stored under `key`.
  public func loadSecret(forKey key: String) throws -> String? {
    if let accessGroup {
      do {
        if let sharedSecret = try loadSecret(forKey: key, usingAccessGroup: accessGroup) {
          return sharedSecret
        }
      } catch KeychainCredentialStoreError.unexpectedStatus(errSecMissingEntitlement) {
        // Fall back to the legacy login Keychain when the access-group entitlement is absent.
      }
    }
    return try loadSecret(forKey: key, usingAccessGroup: nil)
  }

  /// Saves a UTF-8 secret under `key` without resetting ACLs, deleting if `secret` is empty.
  public func saveSecret(_ secret: String, forKey key: String) throws {
    try saveSecret(secret, forKey: key, allowACLReset: false)
  }

  /// Explicitly replaces a UTF-8 secret under `key`, allowing ACL reset on authorization failure.
  public func replaceSecret(_ secret: String, forKey key: String) throws {
    try saveSecret(secret, forKey: key, allowACLReset: true)
  }

  /// A failed in-place profile edit must never delete the working password to retry an update.
  func updatePasswordWithoutReset(_ password: String, for id: UUID) throws {
    try saveSecret(password, forKey: id.uuidString, allowACLReset: false)
  }

  private func saveSecret(_ secret: String, forKey key: String, allowACLReset: Bool) throws {
    if secret.isEmpty {
      try deleteSecret(forKey: key)
      return
    }
    guard let data = secret.data(using: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    if let accessGroup {
      do {
        try saveSecret(
          data: data, forKey: key, usingAccessGroup: accessGroup, allowACLReset: allowACLReset)
        return
      } catch KeychainCredentialStoreError.unexpectedStatus(errSecMissingEntitlement) {
        // Fall back to the legacy login Keychain when the access-group entitlement is absent.
      }
    }
    try saveSecret(data: data, forKey: key, usingAccessGroup: nil, allowACLReset: allowACLReset)
    #if os(iOS)
      if accessGroup == nil {
        cleanupLegacyItems(
          forKey: key,
          targetSuffix: Self.resolveSharedAccessGroupSuffix(),
          requireTargetPresent: true
        )
      }
    #endif
  }

  /// Deletes any secret stored under `key`.
  public func deleteSecret(forKey key: String) throws {
    if let accessGroup {
      do {
        try deleteSecret(forKey: key, usingAccessGroup: accessGroup)
      } catch KeychainCredentialStoreError.unexpectedStatus(errSecMissingEntitlement) {
        // Ignore missing entitlement when clearing legacy entries as well.
      }
    }
    try deleteSecret(forKey: key, usingAccessGroup: nil)
    #if os(iOS)
      if accessGroup == nil {
        cleanupLegacyItems(
          forKey: key,
          targetSuffix: Self.resolveSharedAccessGroupSuffix(),
          requireTargetPresent: false
        )
      }
    #endif
  }

  /// Migrates a legacy private Keychain password into the shared access group when entitled.
  @discardableResult
  public func migratePasswordToSharedAccessGroupIfNeeded(
    for profileID: UUID,
    targetSuffix: String = KeychainCredentialStore.resolveSharedAccessGroupSuffix()
  ) -> Bool {
    migrateSecretToSharedAccessGroupIfNeeded(
      forKey: profileID.uuidString, targetSuffix: targetSuffix)
  }

  /// Migrates a legacy private Keychain secret into the shared access group without overwriting
  /// newer entries already stored in the target group.
  @discardableResult
  public func migrateSecretToSharedAccessGroupIfNeeded(
    forKey key: String,
    targetSuffix: String = KeychainCredentialStore.resolveSharedAccessGroupSuffix()
  ) -> Bool {
    let trimmedSuffix = targetSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedSuffix = trimmedSuffix.isEmpty ? Self.sharedAccessGroupSuffix : trimmedSuffix
    let groups = matchingAccessGroups(forKey: key)
    guard !groups.isEmpty else { return false }

    let resolvedTargetGroup: String?
    if let accessGroup {
      resolvedTargetGroup = accessGroup
    } else if let sample = groups.first(where: { $0.contains(".") }),
      let dotIndex = sample.firstIndex(of: ".")
    {
      let prefix = String(sample[..<dotIndex])
      resolvedTargetGroup = prefix.isEmpty ? nil : "\(prefix).\(resolvedSuffix)"
    } else {
      resolvedTargetGroup = nil
    }
    guard let targetGroup = resolvedTargetGroup else { return false }

    // Never overwrite a newer shared entry with a stale legacy copy; remove legacy duplicates.
    if groups.contains(targetGroup) {
      for group in groups where group != targetGroup {
        try? deleteSecret(forKey: key, usingAccessGroup: group)
      }
      return false
    }

    guard let legacyGroup = groups.first(where: { $0 != targetGroup }) else {
      return false
    }
    guard let legacySecret = try? loadSecret(forKey: key, usingAccessGroup: legacyGroup),
      let data = legacySecret.data(using: .utf8)
    else {
      return false
    }

    do {
      try saveSecret(
        data: data,
        forKey: key,
        usingAccessGroup: targetGroup,
        allowACLReset: false
      )
    } catch {
      return false
    }

    guard (try? loadSecret(forKey: key, usingAccessGroup: targetGroup)) != nil else {
      return false
    }
    for group in groups where group != targetGroup {
      try? deleteSecret(forKey: key, usingAccessGroup: group)
    }
    return true
  }

  /// Removes stale legacy private items after saving or deleting a secret on shared-group builds.
  func cleanupLegacyItems(
    forKey key: String,
    targetSuffix: String,
    requireTargetPresent: Bool
  ) {
    let trimmedSuffix = targetSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedSuffix = trimmedSuffix.isEmpty ? Self.sharedAccessGroupSuffix : trimmedSuffix
    let groups = matchingAccessGroups(forKey: key)
    guard !groups.isEmpty else { return }

    let isTargetGroup: (String) -> Bool = { group in
      if let accessGroup, group == accessGroup { return true }
      guard let dotIndex = group.firstIndex(of: ".") else { return false }
      let suffix = String(group[group.index(after: dotIndex)...])
      return suffix == resolvedSuffix
    }

    if requireTargetPresent && !groups.contains(where: isTargetGroup) {
      return
    }
    for group in groups {
      if requireTargetPresent && isTargetGroup(group) { continue }
      try? deleteSecret(forKey: key, usingAccessGroup: group)
    }
  }

  private func matchingAccessGroups(forKey key: String) -> [String] {
    var query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: key,
      kSecReturnAttributes: true,
      kSecMatchLimit: kSecMatchLimitAll,
    ]
    if CorePlatformAdapter.usesDataProtectionKeychainFlagForAccessGroup {
      query[kSecUseDataProtectionKeychain] = true
    }
    var result: CFTypeRef?
    let status = operations.copyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess else { return [] }

    var groups: [String] = []
    if let list = result as? [[String: Any]] {
      for entry in list {
        if let group = entry[kSecAttrAccessGroup as String] as? String,
          !group.isEmpty,
          !groups.contains(group)
        {
          groups.append(group)
        }
      }
    } else if let single = result as? [String: Any],
      let group = single[kSecAttrAccessGroup as String] as? String,
      !group.isEmpty
    {
      groups.append(group)
    }
    return groups
  }

  private func baseQuery(forKey key: String, accessGroup group: String?) -> [CFString: Any] {
    var query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: key,
    ]
    if let group {
      query[kSecAttrAccessGroup] = group
      if CorePlatformAdapter.usesDataProtectionKeychainFlagForAccessGroup {
        query[kSecUseDataProtectionKeychain] = true
      }
    }
    return query
  }

  private func loadSecret(forKey key: String, usingAccessGroup group: String?) throws -> String? {
    var query = baseQuery(forKey: key, accessGroup: group)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne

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

  private func saveSecret(
    data: Data,
    forKey key: String,
    usingAccessGroup group: String?,
    allowACLReset: Bool
  ) throws {
    let query = baseQuery(forKey: key, accessGroup: group)
    var updateAttributes: [CFString: Any] = [
      kSecValueData: data,
      kSecAttrLabel: itemLabel,
    ]
    #if os(iOS)
      if service == Self.defaultService {
        updateAttributes[kSecAttrGeneric] = Data(UUID().uuidString.utf8)
      }
    #endif
    let updateStatus = operations.update(query as CFDictionary, updateAttributes as CFDictionary)
    if updateStatus == errSecSuccess {
      return
    }
    if updateStatus == errSecAuthFailed && allowACLReset {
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
    addAttributes.merge(updateAttributes) { _, value in value }
    addAttributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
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

  private func deleteSecret(forKey key: String, usingAccessGroup group: String?) throws {
    let query = baseQuery(forKey: key, accessGroup: group)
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
  private var forcedLoadErrorsByProfileID: [UUID: Error] = [:]
  private var forcedLoadErrorsByKey: [String: Error] = [:]
  private var forcedSaveError: Error?
  private var forcedDeleteError: Error?

  /// Creates an in-memory credential store with optional pre-populated secrets and error hooks.
  public init(
    initialPasswords: [UUID: String] = [:],
    initialSecrets: [String: String] = [:],
    forcedLoadError: Error? = nil,
    forcedSaveError: Error? = nil,
    forcedDeleteError: Error? = nil,
    forcedLoadErrorsByProfileID: [UUID: Error] = [:],
    forcedLoadErrorsByKey: [String: Error] = [:]
  ) {
    self.storage = initialPasswords
    self.secretsStorage = initialSecrets
    self.forcedLoadError = forcedLoadError
    self.forcedSaveError = forcedSaveError
    self.forcedDeleteError = forcedDeleteError
    self.forcedLoadErrorsByProfileID = forcedLoadErrorsByProfileID
    self.forcedLoadErrorsByKey = forcedLoadErrorsByKey
  }

  /// Loads the password for `profileID`, or throws any configured forced load error.
  public func loadPassword(for profileID: UUID) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let profileError = forcedLoadErrorsByProfileID[profileID] {
      throw profileError
    }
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

  /// Overrides the global forced error thrown by `loadPassword` / `loadSecret`.
  public func setForcedLoadError(_ error: Error?) {
    lock.lock()
    defer { lock.unlock() }
    forcedLoadError = error
  }

  /// Overrides the forced error thrown by `loadPassword` for a specific `profileID`.
  public func setForcedLoadError(_ error: Error?, for profileID: UUID) {
    lock.lock()
    defer { lock.unlock() }
    if let error {
      forcedLoadErrorsByProfileID[profileID] = error
    } else {
      forcedLoadErrorsByProfileID.removeValue(forKey: profileID)
    }
  }

  /// Overrides the forced error thrown by `loadSecret` for a specific `key`.
  public func setForcedLoadError(_ error: Error?, forKey key: String) {
    lock.lock()
    defer { lock.unlock() }
    if let error {
      forcedLoadErrorsByKey[key] = error
    } else {
      forcedLoadErrorsByKey.removeValue(forKey: key)
    }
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

  /// Loads a named secret, or throws any configured forced load error.
  public func loadSecret(forKey key: String) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let keyError = forcedLoadErrorsByKey[key] {
      throw keyError
    }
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
