import Foundation
import Security

/// Narrow platform boundary isolating macOS-only APIs and defaults from shared `PurePTCore` logic.
public enum CorePlatformAdapter: Sendable {
  /// Canonical display name of the current operating system platform.
  public static var operatingSystemName: String {
    #if os(macOS)
      return "macOS"
    #elseif os(iOS)
      return "iOS"
    #else
      return "Apple"
    #endif
  }

  /// Whether shared Keychain access-group queries should explicitly enable the Data Protection
  /// Keychain attribute (required on macOS to opt out of the legacy login Keychain).
  public static var usesDataProtectionKeychainFlagForAccessGroup: Bool {
    #if os(macOS)
      return true
    #else
      return false
    #endif
  }

  /// Default local Downloads directory path for a local daemon profile, or `nil` on mobile
  /// platforms without a shared desktop Downloads folder.
  public static var defaultLocalDownloadsPath: String? {
    #if os(macOS)
      return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
        ?? "\(NSHomeDirectory())/Downloads"
    #else
      return nil
    #endif
  }

  /// Reads a string-array entitlement from the running process's code-signing dictionary.
  ///
  /// Returns an empty array on platforms where self-introspection via `SecCodeCopySelf` is
  /// unavailable (such as iOS and iPadOS).
  public static func entitlementStringArray(forKey key: String) -> [String] {
    #if os(macOS)
      var code: SecCode?
      guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else {
        return []
      }
      var staticCode: SecStaticCode?
      guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
        let staticCode
      else {
        return []
      }
      var signingInfo: CFDictionary?
      guard
        SecCodeCopySigningInformation(
          staticCode,
          SecCSFlags(rawValue: kSecCSSigningInformation),
          &signingInfo
        ) == errSecSuccess,
        let info = signingInfo as? [String: Any],
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
        let values = entitlements[key] as? [String]
      else {
        return []
      }
      return values
    #else
      return []
    #endif
  }

  /// Formats a human-readable Keychain error message for `status` without leaking secret values.
  public static func keychainErrorDescription(for status: OSStatus) -> String {
    #if os(macOS)
      let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
      if status == errSecUserCanceled {
        return "Keychain error (\(status)): \(message). The Keychain prompt was cancelled. "
          + "Retry access when you are ready to approve it."
      }
      if status == errSecAuthFailed || status == errSecInteractionRequired {
        return "Keychain error (\(status)): \(message). Keychain access was denied, which can "
          + "happen after an app signing identity change. Retry access and click Allow or "
          + "Always Allow, or explicitly replace the stored secret."
      }
      if status == errSecInteractionNotAllowed {
        return "Keychain error (\(status)): \(message). Unlock the macOS login Keychain or "
          + "grant access to the affected helper. purept and purept-mcp have separate ACLs. "
          + "In Terminal, use the same executable and server profile that failed. Run "
          + "purept status for the CLI or send the request shown by purept-mcp --help for MCP. "
          + "Click \"Always Allow\" when prompted. You can also add the helper in Keychain "
          + "Access -> Access Control or use a custom-signed, provisioned build whose app and "
          + "helpers share a Keychain Access Group entitlement."
      }
      return "Keychain error (\(status)): \(message)"
    #else
      let message = "OSStatus \(status)"
      if status == errSecUserCanceled {
        return "Keychain error (\(status)): \(message). The Keychain prompt was cancelled. "
          + "Retry when you are ready."
      }
      if status == errSecAuthFailed || status == errSecInteractionRequired {
        return "Keychain error (\(status)): \(message). Keychain access was denied. "
          + "Retry access or explicitly replace the stored secret."
      }
      if status == errSecInteractionNotAllowed {
        return "Keychain error (\(status)): \(message). Unlock the device and retry."
      }
      return "Keychain error (\(status)): \(message)"
    #endif
  }
}
