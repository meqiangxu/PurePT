import CommonCrypto
import CryptoKit
import Foundation

/// Errors thrown during encrypted settings backup, verification, copy, or restore.
public enum SettingsBackupError: LocalizedError, Equatable, Sendable {
  /// The supplied passphrase was empty.
  case emptyPassword
  /// The supplied passphrase did not match the confirmation passphrase.
  case passwordMismatch
  /// The archive could not be authenticated due to a wrong password or tampering.
  case authenticationFailed
  /// The archive uses a format version newer than this app supports.
  case unsupportedFormatVersion(Int)
  /// The archive payload schema version is newer than this app supports.
  case unsupportedSchemaVersion(Int)
  /// The archive type header did not match the expected container type.
  case unexpectedArchiveType(String)
  /// The archive framing, header, or payload is truncated or corrupted.
  case corruptedArchive(String)
  /// A persisted store is partially decoded or corrupted, preventing safe capture.
  case incompleteOrCorruptSource(String)
  /// A cryptographic key derivation operation failed.
  case cryptoFailure(String)
  /// No managed local backup archive exists yet.
  case noActiveBackup
  /// Reading or writing backup files failed.
  case storageFailed(String)
  /// Copy destination already exists and overwrite was not requested.
  case destinationAlreadyExists(String)
  /// Copy destination is unavailable, not a directory, or on an unmounted volume.
  case destinationUnavailable(String)
  /// Verifying the encrypted copy bytes failed.
  case copyVerificationFailed(String)
  /// Live local settings changed after the restore preview was generated.
  case stalePreview
  /// One or more conflicting items are missing an explicit resolution choice.
  case unresolvedConflicts([String])
  /// One or more safety weakening changes were not explicitly acknowledged.
  case unacknowledgedSafetyWeakenings([String])
  /// Backup metadata record counts or internal references failed validation.
  case validationFailed(String)

  /// Localized human-readable description with sensitive details redacted.
  public var errorDescription: String? {
    switch self {
    case .emptyPassword:
      return L10n.string("Enter a backup password to encrypt your settings.")
    case .passwordMismatch:
      return L10n.string("The backup passwords do not match.")
    case .authenticationFailed:
      return L10n.string(
        "Could not unlock backup. The password may be incorrect or the file was modified."
      )
    case .unsupportedFormatVersion(let version):
      return L10n.format(
        "This backup uses archive format version %lld, which this version of PurePT cannot open.",
        Int64(version)
      )
    case .unsupportedSchemaVersion(let version):
      return L10n.format(
        "This backup uses settings schema version %lld, which this version of PurePT cannot open.",
        Int64(version)
      )
    case .unexpectedArchiveType(let found):
      return L10n.format(
        "Unexpected archive type \"%@\".",
        SensitiveTextRedactor.redactSensitiveText(found)
      )
    case .corruptedArchive(let detail):
      return L10n.format(
        "The backup archive is corrupted: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .incompleteOrCorruptSource(let detail):
      return L10n.format(
        "Cannot create a backup because saved settings are incomplete or damaged: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .cryptoFailure(let detail):
      return L10n.format(
        "Backup encryption failed: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .noActiveBackup:
      return L10n.string("No local settings backup is available yet.")
    case .storageFailed(let detail):
      return L10n.format(
        "Could not save or read backup file: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .destinationAlreadyExists(let name):
      return L10n.format(
        "A file named \"%@\" already exists at the destination.",
        SensitiveTextRedactor.redactSensitiveText(name)
      )
    case .destinationUnavailable(let detail):
      return L10n.format(
        "The chosen backup destination is unavailable: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .copyVerificationFailed(let detail):
      return L10n.format(
        "The encrypted backup copy failed verification: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .stalePreview:
      return L10n.string(
        "Local settings changed after the restore preview was generated. Refresh the preview."
      )
    case .unresolvedConflicts(let items):
      return L10n.format(
        "Choose how to handle %lld conflicting setting(s) before restoring.",
        Int64(items.count)
      )
    case .unacknowledgedSafetyWeakenings(let items):
      return L10n.format(
        "Confirm %lld safety weakening change(s) before restoring.",
        Int64(items.count)
      )
    case .validationFailed(let detail):
      return L10n.format(
        "Backup validation failed: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    }
  }
}

/// Key derivation parameters serialized in the authenticated archive header.
public struct PBKDF2Params: Codable, Equatable, Sendable {
  /// Password derivation algorithm identifier.
  public let algorithm: String
  /// Number of PBKDF2 iterations.
  public let iterations: Int
  /// Random 32-byte salt used to derive the encryption key.
  public let salt: Data

  /// Creates PBKDF2 parameters for archive header serialization.
  public init(algorithm: String = "pbkdf2-hmac-sha256", iterations: Int, salt: Data) {
    self.algorithm = algorithm
    self.iterations = iterations
    self.salt = salt
  }
}

/// Unencrypted, AAD-authenticated metadata header for `EncryptedArchiveContainer`.
public struct EncryptedArchiveHeader: Codable, Equatable, Sendable {
  /// Archive container framing version.
  public let formatVersion: Int
  /// Identifier for the type of archive contents.
  public let archiveType: String
  /// Key derivation parameters used to unlock the payload.
  public let kdf: PBKDF2Params
  /// Authenticated encryption algorithm identifier.
  public let cipher: String
  /// Random 12-byte AES-GCM nonce.
  public let nonce: Data

  /// Creates an archive header.
  public init(
    formatVersion: Int,
    archiveType: String,
    kdf: PBKDF2Params,
    cipher: String = "aes-256-gcm",
    nonce: Data
  ) {
    self.formatVersion = formatVersion
    self.archiveType = archiveType
    self.kdf = kdf
    self.cipher = cipher
    self.nonce = nonce
  }
}

/// Reusable AES-256-GCM + PBKDF2 encrypted container format for PurePT offline archives.
public enum EncryptedArchiveContainer: Sendable {
  /// Eight-byte magic prefix identifying PurePT encrypted archives.
  public static let magic = Data("PUREPTAR".utf8)
  /// Current container format version.
  public static let currentFormatVersion = 1
  /// Default archive type identifier for macOS settings backups.
  public static let settingsBackupArchiveType = "settings-backup"
  /// Archive type identifier for encrypted task metadata and original torrent backups.
  public static let taskArchiveType = "task-metadata-backup"
  /// Default PBKDF2-HMAC-SHA256 iteration count.
  public static let defaultPBKDF2Iterations = 600_000
  /// Minimum allowed PBKDF2 iteration count for sealing or opening.
  public static let minimumPBKDF2Iterations = 10_000
  /// Maximum allowed PBKDF2 iteration count to guard against DoS inputs.
  public static let maximumPBKDF2Iterations = 5_000_000
  /// Maximum permitted header JSON size in bytes.
  public static let maxHeaderBytes = 64 * 1024
  /// Expected salt length in bytes.
  public static let saltByteCount = 32
  /// Expected AES-GCM nonce length in bytes.
  public static let nonceByteCount = 12
  /// Expected AES-GCM authentication tag length in bytes.
  public static let tagByteCount = 16

  /// Encrypts `plaintext` with a passphrase using PBKDF2-HMAC-SHA256 and AES-256-GCM.
  public static func seal(
    plaintext: Data,
    password: String,
    archiveType: String = settingsBackupArchiveType,
    iterations: Int = defaultPBKDF2Iterations
  ) throws -> Data {
    guard !password.isEmpty else {
      throw SettingsBackupError.emptyPassword
    }
    guard iterations >= minimumPBKDF2Iterations && iterations <= maximumPBKDF2Iterations else {
      throw SettingsBackupError.cryptoFailure("Invalid KDF iteration count.")
    }

    let salt = try randomBytes(count: saltByteCount)
    let nonceBytes = try randomBytes(count: nonceByteCount)
    let keyData = try deriveKey(password: password, salt: salt, iterations: iterations)
    let symmetricKey = SymmetricKey(data: keyData)

    let header = EncryptedArchiveHeader(
      formatVersion: currentFormatVersion,
      archiveType: archiveType,
      kdf: PBKDF2Params(iterations: iterations, salt: salt),
      cipher: "aes-256-gcm",
      nonce: nonceBytes
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let headerData: Data
    do {
      headerData = try encoder.encode(header)
    } catch {
      throw SettingsBackupError.cryptoFailure("Failed to encode archive header.")
    }
    guard headerData.count <= maxHeaderBytes else {
      throw SettingsBackupError.cryptoFailure("Archive header exceeded maximum size.")
    }

    let sealedBox: AES.GCM.SealedBox
    do {
      let nonce = try AES.GCM.Nonce(data: nonceBytes)
      sealedBox = try AES.GCM.seal(
        plaintext,
        using: symmetricKey,
        nonce: nonce,
        authenticating: headerData
      )
    } catch {
      throw SettingsBackupError.cryptoFailure("AES-GCM encryption failed.")
    }

    var output = Data()
    output.reserveCapacity(
      magic.count + 4 + headerData.count + sealedBox.ciphertext.count + sealedBox.tag.count
    )
    output.append(magic)
    var headerLengthBE = UInt32(headerData.count).bigEndian
    withUnsafeBytes(of: &headerLengthBE) { output.append(contentsOf: $0) }
    output.append(headerData)
    output.append(sealedBox.ciphertext)
    output.append(sealedBox.tag)
    return output
  }

  /// Parses and validates the unencrypted archive header without deriving the encryption key.
  public static func inspectHeader(_ data: Data) throws -> EncryptedArchiveHeader {
    try parseFrame(data).header
  }

  /// Decrypts and authenticates an archive container, verifying version, type, and AAD.
  public static func open(
    _ data: Data,
    password: String,
    expectedArchiveType: String = settingsBackupArchiveType
  ) throws -> (header: EncryptedArchiveHeader, plaintext: Data) {
    guard !password.isEmpty else {
      throw SettingsBackupError.emptyPassword
    }
    let frame = try parseFrame(data)
    let header = frame.header

    guard header.formatVersion == currentFormatVersion else {
      if header.formatVersion > currentFormatVersion {
        throw SettingsBackupError.unsupportedFormatVersion(header.formatVersion)
      }
      throw SettingsBackupError.corruptedArchive("Unsupported legacy format version.")
    }
    guard header.archiveType == expectedArchiveType else {
      throw SettingsBackupError.unexpectedArchiveType(header.archiveType)
    }
    guard header.cipher == "aes-256-gcm" else {
      throw SettingsBackupError.corruptedArchive("Unsupported cipher.")
    }
    guard header.kdf.algorithm == "pbkdf2-hmac-sha256" else {
      throw SettingsBackupError.corruptedArchive("Unsupported KDF algorithm.")
    }
    guard header.kdf.iterations >= minimumPBKDF2Iterations,
      header.kdf.iterations <= maximumPBKDF2Iterations
    else {
      throw SettingsBackupError.corruptedArchive("KDF iteration count out of bounds.")
    }
    guard header.kdf.salt.count == saltByteCount else {
      throw SettingsBackupError.corruptedArchive("Invalid KDF salt length.")
    }
    guard header.nonce.count == nonceByteCount else {
      throw SettingsBackupError.corruptedArchive("Invalid AES-GCM nonce length.")
    }

    let keyData = try deriveKey(
      password: password,
      salt: header.kdf.salt,
      iterations: header.kdf.iterations
    )
    let symmetricKey = SymmetricKey(data: keyData)

    do {
      let nonce = try AES.GCM.Nonce(data: header.nonce)
      let sealedBox = try AES.GCM.SealedBox(
        nonce: nonce,
        ciphertext: frame.ciphertext,
        tag: frame.tag
      )
      let plaintext = try AES.GCM.open(
        sealedBox,
        using: symmetricKey,
        authenticating: frame.headerData
      )
      return (header, plaintext)
    } catch CryptoKitError.authenticationFailure {
      throw SettingsBackupError.authenticationFailed
    } catch {
      throw SettingsBackupError.authenticationFailed
    }
  }

  private struct ParsedFrame {
    let header: EncryptedArchiveHeader
    let headerData: Data
    let ciphertext: Data
    let tag: Data
  }

  private static func parseFrame(_ data: Data) throws -> ParsedFrame {
    let minimumSize = magic.count + 4 + tagByteCount
    guard data.count >= minimumSize else {
      throw SettingsBackupError.corruptedArchive("File is too short to be a valid archive.")
    }
    let prefix = data.prefix(magic.count)
    guard prefix == magic else {
      throw SettingsBackupError.corruptedArchive("Missing PurePT archive signature.")
    }

    let lengthStart = data.startIndex + magic.count
    let lengthEnd = lengthStart + 4
    var headerLengthBE: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &headerLengthBE) { dest in
      data.copyBytes(to: dest, from: lengthStart..<lengthEnd)
    }
    let headerLength = Int(UInt32(bigEndian: headerLengthBE))
    guard headerLength > 0 && headerLength <= maxHeaderBytes else {
      throw SettingsBackupError.corruptedArchive("Invalid archive header length.")
    }

    let headerStart = lengthEnd
    guard headerStart + headerLength + tagByteCount <= data.endIndex else {
      throw SettingsBackupError.corruptedArchive("Archive header or payload is truncated.")
    }
    let headerEnd = headerStart + headerLength
    let headerData = data[headerStart..<headerEnd]

    let header: EncryptedArchiveHeader
    do {
      header = try JSONDecoder().decode(EncryptedArchiveHeader.self, from: headerData)
    } catch {
      throw SettingsBackupError.corruptedArchive("Could not parse archive header JSON.")
    }

    let tagStart = data.endIndex - tagByteCount
    guard tagStart >= headerEnd else {
      throw SettingsBackupError.corruptedArchive("Missing authentication tag.")
    }
    let ciphertext = data[headerEnd..<tagStart]
    let tag = data[tagStart..<data.endIndex]

    return ParsedFrame(
      header: header,
      headerData: Data(headerData),
      ciphertext: Data(ciphertext),
      tag: Data(tag)
    )
  }

  private static func deriveKey(password: String, salt: Data, iterations: Int) throws -> Data {
    let passwordData = Data(password.utf8)
    var derivedKey = Data(count: 32)
    let status = derivedKey.withUnsafeMutableBytes { keyBytes in
      salt.withUnsafeBytes { saltBytes in
        passwordData.withUnsafeBytes { pwdBytes in
          guard let pwdBase = pwdBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
            let saltBase = saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let keyBase = keyBytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
          else {
            return Int32(kCCParamError)
          }
          return CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            pwdBase,
            passwordData.count,
            saltBase,
            salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            UInt32(iterations),
            keyBase,
            32
          )
        }
      }
    }
    guard status == kCCSuccess else {
      throw SettingsBackupError.cryptoFailure("PBKDF2 key derivation failed.")
    }
    return derivedKey
  }

  private static func randomBytes(count: Int) throws -> Data {
    var bytes = Data(count: count)
    let result = bytes.withUnsafeMutableBytes { buffer -> Int32 in
      guard let base = buffer.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    guard result == errSecSuccess else {
      throw SettingsBackupError.cryptoFailure("Secure random generation failed.")
    }
    return bytes
  }
}
