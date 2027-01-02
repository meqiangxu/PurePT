import Foundation

/// Freshness classification for guidance metadata in an H&R rule template.
public enum HitAndRunTemplateFreshness: Equatable, Hashable, Sendable {
  /// Verified within the configured freshness window.
  case verified(daysOld: Int)
  /// Verification date is older than the configured freshness threshold.
  case stale(daysOld: Int)
  /// No verification date was supplied.
  case unverified
  /// Verification date is in the future relative to the review clock.
  case futureDate

  /// Returns `true` when guidance is unverified, stale, or dated in the future.
  public var needsCaution: Bool {
    switch self {
    case .verified:
      return false
    case .stale, .unverified, .futureDate:
      return true
    }
  }

  /// Localized badge label describing template freshness.
  public var badgeLabel: String {
    switch self {
    case .verified(let daysOld):
      if daysOld <= 0 {
        return L10n.string("Verified today")
      }
      return L10n.format("Verified %lldd ago", Int64(daysOld))
    case .stale(let daysOld):
      return L10n.format("Stale (%lldd old)", Int64(daysOld))
    case .unverified:
      return L10n.string("Unverified")
    case .futureDate:
      return L10n.string("Future verification date")
    }
  }
}

/// Sanitized provenance metadata describing where a shareable H&R template came from.
public struct HitAndRunTemplateProvenance: Equatable, Hashable, Sendable {
  /// Non-empty human-readable source name (for example, community guide or site wiki).
  public let source: String
  /// Optional short notes explaining rule nuances without private URLs or account details.
  public let notes: String?

  /// Creates provenance metadata with trimmed text.
  public init(source: String, notes: String? = nil) {
    self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
    if let notes {
      let cleaned = notes.trimmingCharacters(in: .whitespacesAndNewlines)
      self.notes = cleaned.isEmpty ? nil : cleaned
    } else {
      self.notes = nil
    }
  }

  static func sanitizeText(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return SensitiveTextRedactor.redactSensitiveText(trimmed)
  }
}

/// Errors thrown while decoding, validating, exporting, or applying an H&R rule template.
public enum HitAndRunTemplateError: LocalizedError, Equatable, Sendable {
  /// Input data is not valid UTF-8 JSON matching the template structure.
  case malformedDocument(String)
  /// Schema version is newer than this app version supports.
  case unsupportedNewerSchema(found: Int, supported: Int)
  /// Schema version is missing, zero, or negative.
  case invalidSchemaVersion(Int)
  /// Rule revision is missing or less than 1.
  case invalidRuleRevision(Int)
  /// Document contains an unknown field representing an unsupported requirement.
  case unsupportedField(String)
  /// Document contains a forbidden private field such as server IDs, credentials, or paths.
  case forbiddenPrivateField(String)
  /// Text field contains a private URL, passkey, or sensitive token.
  case sensitiveTextRejected(String)
  /// Entry contains an invalid or non-host-only tracker host value.
  case invalidHost(String)
  /// Rule contains invalid thresholds, unknown mode, or no active targets when enabled.
  case invalidRuleConstraint(String)
  /// Document does not contain any rule entries.
  case emptyTemplate
  /// Template entry is missing required hosts.
  case emptyHosts(entryID: String)
  /// Template entry contains a duplicate entry ID.
  case duplicateEntryID(String)
  /// Date string is not a valid ISO-8601 timestamp or date.
  case invalidDate(String)
  /// Template file exceeds the maximum supported payload size.
  case fileTooLarge(maxBytes: Int)
  /// Selected changes include conflicting entries targeting the same normalized host.
  case conflictingHostSelection(String)
  /// Selected protection-reducing changes were not explicitly acknowledged.
  case unacknowledgedProtectionReduction([String])

  /// Localized, redacted error description safe to display in UI.
  public var errorDescription: String? {
    switch self {
    case .malformedDocument(let reason):
      return L10n.format(
        "Malformed H&R template: %@",
        SensitiveTextRedactor.redactSensitiveText(reason)
      )
    case .unsupportedNewerSchema(let found, let supported):
      return L10n.format(
        "Template schema v%lld is newer than supported v%lld. Update PurePT before importing.",
        Int64(found),
        Int64(supported)
      )
    case .invalidSchemaVersion(let found):
      return L10n.format("Invalid template schema version: %lld.", Int64(found))
    case .invalidRuleRevision(let revision):
      return L10n.format("Template rule revision must be at least 1 (got %lld).", Int64(revision))
    case .unsupportedField(let field):
      return L10n.format(
        "Unsupported template requirement field \"%@\". "
          + "Import aborted to avoid approximating rules.",
        SensitiveTextRedactor.redactSensitiveText(field)
      )
    case .forbiddenPrivateField(let field):
      return L10n.format(
        "Template contains forbidden private field \"%@\" and cannot be imported.",
        SensitiveTextRedactor.redactSensitiveText(field)
      )
    case .sensitiveTextRejected(let field):
      return L10n.format(
        "Template field \"%@\" contains a private URL, path, or secret token.",
        SensitiveTextRedactor.redactSensitiveText(field)
      )
    case .invalidHost(let raw):
      return L10n.format(
        "Invalid tracker host \"%@\" in template. Use host-only domains with no URL or passkey.",
        SensitiveTextRedactor.redactSensitiveText(raw)
      )
    case .invalidRuleConstraint(let reason):
      return L10n.format(
        "Invalid H&R rule constraint: %@",
        SensitiveTextRedactor.redactSensitiveText(reason)
      )
    case .emptyTemplate:
      return L10n.string("Template does not contain any H&R rule entries.")
    case .emptyHosts(let entryID):
      return L10n.format(
        "Template entry \"%@\" does not specify any tracker hosts.",
        SensitiveTextRedactor.redactSensitiveText(entryID)
      )
    case .duplicateEntryID(let entryID):
      return L10n.format(
        "Template contains duplicate entry ID \"%@\".",
        SensitiveTextRedactor.redactSensitiveText(entryID)
      )
    case .invalidDate(let raw):
      return L10n.format(
        "Invalid verification date \"%@\". Use ISO-8601 format (for example, 2026-01-15).",
        SensitiveTextRedactor.redactSensitiveText(raw)
      )
    case .fileTooLarge(let maxBytes):
      return L10n.format(
        "Template file exceeds the maximum supported size (%lld bytes).",
        Int64(maxBytes)
      )
    case .conflictingHostSelection(let host):
      return L10n.format(
        "Multiple selected template entries target \"%@\". Select only one rule for that host.",
        SensitiveTextRedactor.redactSensitiveText(host)
      )
    case .unacknowledgedProtectionReduction(let hosts):
      let joined = hosts.map { SensitiveTextRedactor.redactSensitiveText($0) }.joined(
        separator: ", ")
      return L10n.format(
        "Acknowledge protection-reducing changes before applying: %@",
        joined
      )
    }
  }
}

/// Single reusable H&R rule entry inside a versioned template document.
public struct HitAndRunTemplateEntry: Identifiable, Equatable, Hashable, Sendable {
  /// Stable identifier for this rule entry within the template.
  public let id: String
  /// Optional human-readable label for the rule entry.
  public let label: String?
  /// Normalized host-only tracker domains or IP literals covered by this entry.
  public let hosts: [String]
  /// Supported H&R constraint rule applied to matching hosts.
  public let rule: HitAndRunRule
  /// Provenance metadata specific to this entry (or inherited from document defaults).
  public let provenance: HitAndRunTemplateProvenance
  /// Optional date when this rule was last verified against tracker documentation.
  public let lastVerifiedAt: Date?
  /// Monotonic revision number for this rule entry.
  public let ruleRevision: Int

  /// Creates a validated template entry.
  public init(
    id: String,
    label: String? = nil,
    hosts: [String],
    rule: HitAndRunRule,
    provenance: HitAndRunTemplateProvenance,
    lastVerifiedAt: Date? = nil,
    ruleRevision: Int = 1
  ) {
    self.id = id.trimmingCharacters(in: .whitespacesAndNewlines)
    if let label {
      let cleaned = label.trimmingCharacters(in: .whitespacesAndNewlines)
      self.label = cleaned.isEmpty ? nil : cleaned
    } else {
      self.label = nil
    }
    self.hosts = hosts
    self.rule = rule
    self.provenance = provenance
    self.lastVerifiedAt = lastVerifiedAt
    self.ruleRevision = ruleRevision
  }

  /// Evaluates freshness status relative to `now` and `staleAfterDays`.
  public func freshness(
    now: Date = Date(),
    staleAfterDays: Int = HitAndRunRuleTemplateDocument.defaultStaleAfterDays
  ) -> HitAndRunTemplateFreshness {
    HitAndRunRuleTemplateDocument.classifyFreshness(
      lastVerifiedAt: lastVerifiedAt,
      now: now,
      staleAfterDays: staleAfterDays
    )
  }
}

/// Local, shareable, versioned JSON document containing H&R rule templates.
public struct HitAndRunRuleTemplateDocument: Equatable, Hashable, Sendable {
  /// Current supported template schema version.
  public static let currentSchemaVersion = 1
  /// Maximum allowed byte size when reading a local template JSON file (1 MiB).
  public static let maxPayloadBytes = 1_048_576
  /// Default age threshold in days after which verification guidance is labeled stale.
  public static let defaultStaleAfterDays = 180

  /// Template schema version (must equal `currentSchemaVersion` for import).
  public let schemaVersion: Int
  /// Optional stable template identifier.
  public let templateID: String?
  /// Human-readable name for this template bundle.
  public let name: String
  /// Monotonic revision number for this template bundle.
  public let ruleRevision: Int
  /// Default provenance metadata for the template bundle.
  public let provenance: HitAndRunTemplateProvenance
  /// Optional default last-verification date for entries without their own date.
  public let lastVerifiedAt: Date?
  /// Rule entries contained in this template.
  public let entries: [HitAndRunTemplateEntry]

  /// Creates a shareable H&R rule template document.
  public init(
    schemaVersion: Int = HitAndRunRuleTemplateDocument.currentSchemaVersion,
    templateID: String? = nil,
    name: String,
    ruleRevision: Int = 1,
    provenance: HitAndRunTemplateProvenance,
    lastVerifiedAt: Date? = nil,
    entries: [HitAndRunTemplateEntry]
  ) {
    self.schemaVersion = schemaVersion
    if let templateID {
      let trimmed = templateID.trimmingCharacters(in: .whitespacesAndNewlines)
      self.templateID = trimmed.isEmpty ? nil : trimmed
    } else {
      self.templateID = nil
    }
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.ruleRevision = ruleRevision
    self.provenance = provenance
    self.lastVerifiedAt = lastVerifiedAt
    self.entries = entries
  }

  /// Evaluates document-level freshness relative to `now` and `staleAfterDays`.
  public func freshness(
    now: Date = Date(),
    staleAfterDays: Int = HitAndRunRuleTemplateDocument.defaultStaleAfterDays
  ) -> HitAndRunTemplateFreshness {
    Self.classifyFreshness(
      lastVerifiedAt: lastVerifiedAt,
      now: now,
      staleAfterDays: staleAfterDays
    )
  }

  /// Classifies a verification timestamp as verified, stale, unverified, or future-dated.
  public static func classifyFreshness(
    lastVerifiedAt: Date?,
    now: Date = Date(),
    staleAfterDays: Int = defaultStaleAfterDays
  ) -> HitAndRunTemplateFreshness {
    guard let lastVerifiedAt else { return .unverified }
    let elapsedSeconds = now.timeIntervalSince(lastVerifiedAt)
    guard elapsedSeconds.isFinite else { return .unverified }
    if elapsedSeconds < -86_400 {
      return .futureDate
    }
    let daysOld = max(0, Int(floor(elapsedSeconds / 86_400)))
    let threshold = max(1, staleAfterDays)
    if daysOld > threshold {
      return .stale(daysOld: daysOld)
    }
    return .verified(daysOld: daysOld)
  }

  /// Builds a sanitized, shareable template document from selected local tracker overrides.
  public static func makeExport(
    name: String,
    ruleRevision: Int = 1,
    provenance: HitAndRunTemplateProvenance,
    lastVerifiedAt: Date? = nil,
    overrides: [TrackerHitAndRunOverride]
  ) throws -> HitAndRunRuleTemplateDocument {
    guard ruleRevision >= 1 else {
      throw HitAndRunTemplateError.invalidRuleRevision(ruleRevision)
    }
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanName.isEmpty else {
      throw HitAndRunTemplateError.malformedDocument("Template name cannot be empty.")
    }
    try rejectSensitiveText(cleanName, field: "name")
    guard !provenance.source.isEmpty else {
      throw HitAndRunTemplateError.malformedDocument("Provenance source cannot be empty.")
    }
    try rejectSensitiveText(provenance.source, field: "provenance.source")
    if let notes = provenance.notes, !notes.isEmpty {
      try rejectSensitiveText(notes, field: "provenance.notes")
    }
    var seenHosts = Set<String>()
    var entries: [HitAndRunTemplateEntry] = []
    for override in overrides {
      let host = TrackerHitAndRunOverride.normalizeHost(override.trackerHost)
      guard !host.isEmpty else {
        throw HitAndRunTemplateError.invalidHost(override.trackerHost)
      }
      guard seenHosts.insert(host).inserted else { continue }
      try validateRule(override.rule)
      let slug = host.replacingOccurrences(of: ":", with: "_")
      entries.append(
        HitAndRunTemplateEntry(
          id: "host-\(slug)",
          label: host,
          hosts: [host],
          rule: override.rule,
          provenance: provenance,
          lastVerifiedAt: lastVerifiedAt,
          ruleRevision: ruleRevision
        )
      )
    }
    guard !entries.isEmpty else {
      throw HitAndRunTemplateError.emptyTemplate
    }
    return HitAndRunRuleTemplateDocument(
      schemaVersion: currentSchemaVersion,
      templateID: nil,
      name: cleanName,
      ruleRevision: ruleRevision,
      provenance: provenance,
      lastVerifiedAt: lastVerifiedAt,
      entries: entries
    )
  }

  /// Encodes this template document into deterministic, pretty-printed shareable JSON.
  public func encodeShareable() throws -> Data {
    guard schemaVersion == Self.currentSchemaVersion else {
      if schemaVersion > Self.currentSchemaVersion {
        throw HitAndRunTemplateError.unsupportedNewerSchema(
          found: schemaVersion,
          supported: Self.currentSchemaVersion
        )
      }
      throw HitAndRunTemplateError.invalidSchemaVersion(schemaVersion)
    }
    guard ruleRevision >= 1 else {
      throw HitAndRunTemplateError.invalidRuleRevision(ruleRevision)
    }
    guard !entries.isEmpty else {
      throw HitAndRunTemplateError.emptyTemplate
    }
    try Self.rejectSensitiveText(name, field: "name")
    try Self.rejectSensitiveText(provenance.source, field: "provenance.source")
    if let notes = provenance.notes, !notes.isEmpty {
      try Self.rejectSensitiveText(notes, field: "provenance.notes")
    }
    var root: [String: Any] = [
      "schemaVersion": schemaVersion,
      "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
      "ruleRevision": ruleRevision,
      "provenance": Self.encodeProvenanceDict(provenance),
    ]
    if let templateID, !templateID.isEmpty {
      try Self.rejectSensitiveText(templateID, field: "templateID")
      root["templateID"] = templateID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let lastVerifiedAt {
      root["lastVerifiedAt"] = Self.formatDate(lastVerifiedAt)
    }
    var seenEntryIDs = Set<String>()
    var encodedEntries: [[String: Any]] = []
    for (index, entry) in entries.enumerated() {
      guard !entry.id.isEmpty else {
        throw HitAndRunTemplateError.malformedDocument("Entry id cannot be empty.")
      }
      try Self.rejectSensitiveText(entry.id, field: "entries[\(index)].id")
      guard seenEntryIDs.insert(entry.id).inserted else {
        throw HitAndRunTemplateError.duplicateEntryID(entry.id)
      }
      guard entry.ruleRevision >= 1 else {
        throw HitAndRunTemplateError.invalidRuleRevision(entry.ruleRevision)
      }
      guard !entry.hosts.isEmpty else {
        throw HitAndRunTemplateError.emptyHosts(entryID: entry.id)
      }
      try Self.rejectSensitiveText(
        entry.provenance.source,
        field: "entries[\(index)].provenance.source"
      )
      if let notes = entry.provenance.notes, !notes.isEmpty {
        try Self.rejectSensitiveText(notes, field: "entries[\(index)].provenance.notes")
      }
      var cleanHosts: [String] = []
      for rawHost in entry.hosts {
        let host = TrackerHitAndRunOverride.normalizeHost(rawHost)
        guard !host.isEmpty else {
          throw HitAndRunTemplateError.invalidHost(rawHost)
        }
        if !cleanHosts.contains(host) {
          cleanHosts.append(host)
        }
      }
      try Self.validateRule(entry.rule)
      var entryDict: [String: Any] = [
        "id": entry.id,
        "hosts": cleanHosts,
        "rule": Self.encodeRuleDict(entry.rule),
        "ruleRevision": entry.ruleRevision,
        "provenance": Self.encodeProvenanceDict(entry.provenance),
      ]
      if let label = entry.label, !label.isEmpty {
        try Self.rejectSensitiveText(label, field: "entries[\(index)].label")
        entryDict["label"] = label.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let verified = entry.lastVerifiedAt {
        entryDict["lastVerifiedAt"] = Self.formatDate(verified)
      }
      encodedEntries.append(entryDict)
    }
    root["entries"] = encodedEntries
    return try JSONSerialization.data(
      withJSONObject: root,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
  }

  /// Strictly decodes and validates a local JSON template document.
  public static func decodeStrict(from data: Data) throws -> HitAndRunRuleTemplateDocument {
    let rawObject: Any
    do {
      rawObject = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
      throw HitAndRunTemplateError.malformedDocument(error.localizedDescription)
    }
    guard let root = rawObject as? [String: Any] else {
      throw HitAndRunTemplateError.malformedDocument("Root JSON value must be an object.")
    }
    try validateAllowedKeys(root, allowed: allowedRootKeys)

    guard let schemaVersion = strictInt(root["schemaVersion"]) else {
      throw HitAndRunTemplateError.malformedDocument("Missing or invalid schemaVersion integer.")
    }
    if schemaVersion > currentSchemaVersion {
      throw HitAndRunTemplateError.unsupportedNewerSchema(
        found: schemaVersion,
        supported: currentSchemaVersion
      )
    }
    guard schemaVersion == currentSchemaVersion else {
      throw HitAndRunTemplateError.invalidSchemaVersion(schemaVersion)
    }

    guard let name = root["name"] as? String else {
      throw HitAndRunTemplateError.malformedDocument("Missing or invalid template name.")
    }
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanName.isEmpty else {
      throw HitAndRunTemplateError.malformedDocument("Template name cannot be empty.")
    }
    try rejectSensitiveText(cleanName, field: "name")

    let templateID: String?
    if let rawID = root["templateID"] {
      guard let str = rawID as? String else {
        throw HitAndRunTemplateError.malformedDocument("templateID must be a string.")
      }
      let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
      try rejectSensitiveText(trimmed, field: "templateID")
      templateID = trimmed.isEmpty ? nil : trimmed
    } else {
      templateID = nil
    }

    guard let ruleRevision = strictInt(root["ruleRevision"]) else {
      throw HitAndRunTemplateError.malformedDocument("Missing or invalid ruleRevision integer.")
    }
    guard ruleRevision >= 1 else {
      throw HitAndRunTemplateError.invalidRuleRevision(ruleRevision)
    }

    let docProvenance = try decodeProvenance(root["provenance"], fieldPrefix: "provenance")
    let docVerifiedAt = try decodeOptionalDate(root["lastVerifiedAt"])

    guard let rawEntries = root["entries"] as? [Any] else {
      throw HitAndRunTemplateError.malformedDocument("Missing or invalid entries array.")
    }
    guard !rawEntries.isEmpty else {
      throw HitAndRunTemplateError.emptyTemplate
    }

    var entries: [HitAndRunTemplateEntry] = []
    var seenEntryIDs = Set<String>()
    for (index, item) in rawEntries.enumerated() {
      guard let dict = item as? [String: Any] else {
        throw HitAndRunTemplateError.malformedDocument(
          "Entry at index \(index) must be an object."
        )
      }
      try validateAllowedKeys(dict, allowed: allowedEntryKeys)

      guard let rawEntryID = dict["id"] as? String else {
        throw HitAndRunTemplateError.malformedDocument("Entry \(index) is missing string id.")
      }
      let entryID = rawEntryID.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !entryID.isEmpty else {
        throw HitAndRunTemplateError.malformedDocument("Entry \(index) id cannot be empty.")
      }
      try rejectSensitiveText(entryID, field: "entries[\(index)].id")
      guard seenEntryIDs.insert(entryID).inserted else {
        throw HitAndRunTemplateError.duplicateEntryID(entryID)
      }

      let label: String?
      if let rawLabel = dict["label"] {
        guard let str = rawLabel as? String else {
          throw HitAndRunTemplateError.malformedDocument("Entry \(entryID) label must be a string.")
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        try rejectSensitiveText(trimmed, field: "entries[\(entryID)].label")
        label = trimmed.isEmpty ? nil : trimmed
      } else {
        label = nil
      }

      guard let rawHosts = dict["hosts"] as? [Any] else {
        throw HitAndRunTemplateError.malformedDocument(
          "Entry \(entryID) must include a hosts array."
        )
      }
      guard !rawHosts.isEmpty else {
        throw HitAndRunTemplateError.emptyHosts(entryID: entryID)
      }
      var hosts: [String] = []
      var seenEntryHosts = Set<String>()
      for rawHostValue in rawHosts {
        guard let rawHost = rawHostValue as? String else {
          throw HitAndRunTemplateError.invalidHost(String(describing: rawHostValue))
        }
        let host = try validateStrictHost(rawHost)
        if seenEntryHosts.insert(host).inserted {
          hosts.append(host)
        }
      }

      let rule = try decodeStrictRule(dict["rule"])

      let entryRevision: Int
      if let rawRev = dict["ruleRevision"] {
        guard let rev = strictInt(rawRev) else {
          throw HitAndRunTemplateError.malformedDocument(
            "Entry \(entryID) ruleRevision must be an integer."
          )
        }
        guard rev >= 1 else {
          throw HitAndRunTemplateError.invalidRuleRevision(rev)
        }
        entryRevision = rev
      } else {
        entryRevision = ruleRevision
      }

      let entryProvenance: HitAndRunTemplateProvenance
      if let rawProv = dict["provenance"] {
        entryProvenance = try decodeProvenance(
          rawProv, fieldPrefix: "entries[\(entryID)].provenance")
      } else {
        entryProvenance = docProvenance
      }

      let entryVerifiedAt: Date?
      if dict["lastVerifiedAt"] != nil {
        entryVerifiedAt = try decodeOptionalDate(dict["lastVerifiedAt"])
      } else {
        entryVerifiedAt = docVerifiedAt
      }

      entries.append(
        HitAndRunTemplateEntry(
          id: entryID,
          label: label,
          hosts: hosts,
          rule: rule,
          provenance: entryProvenance,
          lastVerifiedAt: entryVerifiedAt,
          ruleRevision: entryRevision
        )
      )
    }

    return HitAndRunRuleTemplateDocument(
      schemaVersion: schemaVersion,
      templateID: templateID,
      name: cleanName,
      ruleRevision: ruleRevision,
      provenance: docProvenance,
      lastVerifiedAt: docVerifiedAt,
      entries: entries
    )
  }

  // MARK: - Strict Validation Helpers

  private static let allowedRootKeys: Set<String> = [
    "schemaVersion",
    "templateID",
    "name",
    "ruleRevision",
    "provenance",
    "lastVerifiedAt",
    "entries",
  ]

  private static let allowedEntryKeys: Set<String> = [
    "id",
    "label",
    "hosts",
    "rule",
    "ruleRevision",
    "provenance",
    "lastVerifiedAt",
  ]

  private static let allowedProvenanceKeys: Set<String> = [
    "source",
    "notes",
  ]

  private static let allowedRuleKeys: Set<String> = [
    "isEnabled",
    "minimumSeedHours",
    "targetRatio",
    "conditionMode",
  ]

  private static let forbiddenPrivateKeys: Set<String> = [
    "serverid",
    "server_id",
    "serverprofileid",
    "serverurl",
    "server_url",
    "account",
    "accountid",
    "username",
    "user",
    "password",
    "passkey",
    "apikey",
    "api_key",
    "token",
    "cookie",
    "sid",
    "announceurl",
    "announce_url",
    "privateurl",
    "private_url",
    "downloaddir",
    "download_dir",
    "downloaddirectorypreset",
    "path",
    "filepath",
    "localpath",
    "credentials",
  ]

  private static func validateAllowedKeys(
    _ dict: [String: Any],
    allowed: Set<String>
  ) throws {
    for key in dict.keys.sorted() {
      if forbiddenPrivateKeys.contains(key.lowercased()) {
        throw HitAndRunTemplateError.forbiddenPrivateField(key)
      }
      if !allowed.contains(key) {
        throw HitAndRunTemplateError.unsupportedField(key)
      }
    }
  }

  private static func strictInt(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber else { return nil }
    if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
    let doubleValue = number.doubleValue
    guard doubleValue.isFinite, doubleValue == floor(doubleValue) else { return nil }
    return Int(exactly: doubleValue)
  }

  private static func strictDouble(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber else { return nil }
    if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
    let doubleValue = number.doubleValue
    guard doubleValue.isFinite else { return nil }
    return doubleValue
  }

  private static func decodeProvenance(
    _ raw: Any?,
    fieldPrefix: String
  ) throws -> HitAndRunTemplateProvenance {
    guard let dict = raw as? [String: Any] else {
      throw HitAndRunTemplateError.malformedDocument("\(fieldPrefix) must be an object.")
    }
    try validateAllowedKeys(dict, allowed: allowedProvenanceKeys)
    guard let rawSource = dict["source"] as? String else {
      throw HitAndRunTemplateError.malformedDocument("\(fieldPrefix).source must be a string.")
    }
    let source = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !source.isEmpty else {
      throw HitAndRunTemplateError.malformedDocument("\(fieldPrefix).source cannot be empty.")
    }
    try rejectSensitiveText(source, field: "\(fieldPrefix).source")

    let notes: String?
    if let rawNotes = dict["notes"], !(rawNotes is NSNull) {
      guard let str = rawNotes as? String else {
        throw HitAndRunTemplateError.malformedDocument("\(fieldPrefix).notes must be a string.")
      }
      let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
      try rejectSensitiveText(trimmed, field: "\(fieldPrefix).notes")
      notes = trimmed.isEmpty ? nil : trimmed
    } else {
      notes = nil
    }
    return HitAndRunTemplateProvenance(source: source, notes: notes)
  }

  private static func decodeStrictRule(_ raw: Any?) throws -> HitAndRunRule {
    guard let dict = raw as? [String: Any] else {
      throw HitAndRunTemplateError.malformedDocument("Entry rule must be an object.")
    }
    try validateAllowedKeys(dict, allowed: allowedRuleKeys)

    guard let rawEnabled = dict["isEnabled"] as? NSNumber,
      CFGetTypeID(rawEnabled) == CFBooleanGetTypeID()
    else {
      throw HitAndRunTemplateError.invalidRuleConstraint("isEnabled must be a boolean.")
    }
    let isEnabled = rawEnabled.boolValue

    let hours: Double?
    if let rawHours = dict["minimumSeedHours"], !(rawHours is NSNull) {
      guard let value = strictDouble(rawHours) else {
        throw HitAndRunTemplateError.invalidRuleConstraint(
          "minimumSeedHours must be a finite number."
        )
      }
      guard value > 0, value <= HitAndRunRule.maxSeedHours else {
        throw HitAndRunTemplateError.invalidRuleConstraint(
          "minimumSeedHours must be between 0 (exclusive) and \(Int(HitAndRunRule.maxSeedHours))."
        )
      }
      hours = value
    } else {
      hours = nil
    }

    let ratio: Double?
    if let rawRatio = dict["targetRatio"], !(rawRatio is NSNull) {
      guard let value = strictDouble(rawRatio) else {
        throw HitAndRunTemplateError.invalidRuleConstraint(
          "targetRatio must be a finite number."
        )
      }
      guard value > 0, value <= HitAndRunRule.maxTargetRatio else {
        throw HitAndRunTemplateError.invalidRuleConstraint(
          "targetRatio must be between 0 (exclusive) and \(Int(HitAndRunRule.maxTargetRatio))."
        )
      }
      ratio = value
    } else {
      ratio = nil
    }

    guard let rawMode = dict["conditionMode"] as? String else {
      throw HitAndRunTemplateError.invalidRuleConstraint(
        "conditionMode must be \"either\" or \"both\"."
      )
    }
    guard let conditionMode = HitAndRunRule.ConditionMode(rawValue: rawMode) else {
      throw HitAndRunTemplateError.invalidRuleConstraint(
        "Unsupported conditionMode \"\(rawMode)\"."
      )
    }

    let rule = HitAndRunRule(
      isEnabled: isEnabled,
      minimumSeedHours: hours,
      targetRatio: ratio,
      conditionMode: conditionMode
    )
    try validateRule(rule)
    return rule
  }

  private static func validateRule(_ rule: HitAndRunRule) throws {
    if let hours = rule.minimumSeedHours {
      guard hours.isFinite, hours > 0, hours <= HitAndRunRule.maxSeedHours else {
        throw HitAndRunTemplateError.invalidRuleConstraint("minimumSeedHours is out of range.")
      }
    }
    if let ratio = rule.targetRatio {
      guard ratio.isFinite, ratio > 0, ratio <= HitAndRunRule.maxTargetRatio else {
        throw HitAndRunTemplateError.invalidRuleConstraint("targetRatio is out of range.")
      }
    }
    if rule.isEnabled && !rule.hasActiveTargets {
      throw HitAndRunTemplateError.invalidRuleConstraint(
        "Enabled H&R rule must define minimumSeedHours, targetRatio, or both."
      )
    }
  }

  private static func validateStrictHost(_ raw: String) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else {
      throw HitAndRunTemplateError.invalidHost(raw)
    }
    // Reject full URLs, credentials, paths, query strings, ports, or fragments.
    if trimmed.contains("://") || trimmed.contains("/") || trimmed.contains("?")
      || trimmed.contains("#") || trimmed.contains("@") || trimmed.contains(" ")
      || trimmed.contains("\t")
    {
      throw HitAndRunTemplateError.invalidHost(raw)
    }
    let hasWildcard = trimmed.hasPrefix("*.")
    let stripped = hasWildcard ? String(trimmed.dropFirst(2)) : trimmed
    if hasWildcard {
      // Wildcards require a multi-label non-IP domain matching TrackerHostRule validation.
      guard stripped.contains("."), !TrackerHitAndRunOverride.isIPLiteral(stripped) else {
        throw HitAndRunTemplateError.invalidHost(raw)
      }
    }
    let normalized = TrackerHitAndRunOverride.normalizeHost(trimmed)
    guard !normalized.isEmpty, normalized == stripped else {
      throw HitAndRunTemplateError.invalidHost(raw)
    }
    return normalized
  }

  private static func rejectSensitiveText(_ text: String, field: String) throws {
    guard !text.isEmpty else { return }
    let lowered = text.lowercased()
    let sensitiveSubstrings = [
      "://",
      "passkey=",
      "sid=",
      "qbt_sid_",
      "cookie:",
      "authorization:",
      "bearer ",
      "api_key=",
      "apikey=",
      "token=",
      "password=",
      "/users/",
      "/home/",
      "/volumes/",
      "/private/",
      "/var/",
      "/tmp/",
      "~/",
    ]
    if sensitiveSubstrings.contains(where: { lowered.contains($0) })
      || SensitiveTextRedactor.redactSensitiveText(text) != text
    {
      throw HitAndRunTemplateError.sensitiveTextRejected(field)
    }
    // Reject embedded Windows drive paths (e.g. C:\Users\... or D:/data/...).
    if lowered.range(of: #"[a-z]:[\\/]"#, options: .regularExpression) != nil {
      throw HitAndRunTemplateError.sensitiveTextRejected(field)
    }
  }

  private static func sanitizeExportText(_ text: String) -> String {
    HitAndRunTemplateProvenance.sanitizeText(text)
  }

  private static func encodeProvenanceDict(
    _ provenance: HitAndRunTemplateProvenance
  ) -> [String: Any] {
    var dict: [String: Any] = ["source": sanitizeExportText(provenance.source)]
    if let notes = provenance.notes, !notes.isEmpty {
      dict["notes"] = sanitizeExportText(notes)
    }
    return dict
  }

  private static func encodeRuleDict(_ rule: HitAndRunRule) -> [String: Any] {
    var dict: [String: Any] = [
      "isEnabled": rule.isEnabled,
      "conditionMode": rule.conditionMode.rawValue,
    ]
    if let hours = rule.minimumSeedHours {
      dict["minimumSeedHours"] = hours
    } else {
      dict["minimumSeedHours"] = NSNull()
    }
    if let ratio = rule.targetRatio {
      dict["targetRatio"] = ratio
    } else {
      dict["targetRatio"] = NSNull()
    }
    return dict
  }

  private static func decodeOptionalDate(_ raw: Any?) throws -> Date? {
    guard let raw, !(raw is NSNull) else { return nil }
    guard let rawString = raw as? String else {
      throw HitAndRunTemplateError.invalidDate(String(describing: raw))
    }
    let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let full = makeISODateTimeFormatter().date(from: trimmed) {
      return full
    }
    if let fractional = makeISOFractionalFormatter().date(from: trimmed) {
      return fractional
    }
    if let dateOnly = makeISODateOnlyFormatter().date(from: trimmed) {
      return dateOnly
    }
    throw HitAndRunTemplateError.invalidDate(trimmed)
  }

  private static func formatDate(_ date: Date) -> String {
    makeISODateOnlyFormatter().string(from: date)
  }

  private static func makeISODateOnlyFormatter() -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withFullDate]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }

  private static func makeISODateTimeFormatter() -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }

  private static func makeISOFractionalFormatter() -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }
}

/// Preview line item representing one proposed host change from an H&R rule template.
public struct HitAndRunTemplateChangeItem: Identifiable, Equatable, Sendable {
  /// Kind of change relative to the user's current tracker overrides.
  public enum ActionKind: String, Equatable, Sendable {
    /// Adds a new per-tracker override for this host.
    case add
    /// Updates an existing per-tracker override for this host.
    case update
    /// Matches the existing per-tracker override exactly.
    case unchanged

    /// Localized compact label for preview badges.
    public var badgeLabel: String {
      switch self {
      case .add:
        return L10n.string("New")
      case .update:
        return L10n.string("Update")
      case .unchanged:
        return L10n.string("Unchanged")
      }
    }
  }

  /// Stable unique identifier combining entry ID and normalized host.
  public let id: String
  /// Source entry ID within the template document.
  public let entryID: String
  /// Optional human-readable entry label.
  public let entryLabel: String?
  /// Normalized tracker host affected by this item.
  public let trackerHost: String
  /// Revision number of the source rule entry.
  public let ruleRevision: Int
  /// Provenance metadata for this rule.
  public let provenance: HitAndRunTemplateProvenance
  /// Optional last verification date for this rule.
  public let lastVerifiedAt: Date?
  /// Freshness status computed relative to the review date.
  public let freshness: HitAndRunTemplateFreshness
  /// Whether this item adds, updates, or leaves unchanged an override.
  public let actionKind: ActionKind
  /// Existing direct override for `trackerHost`, if any.
  public let previousOverride: TrackerHitAndRunOverride?
  /// Previous effective rule (existing override, overlapping override, or active global default).
  public let previousEffectiveRule: HitAndRunRule?
  /// Proposed new rule from the template.
  public let newRule: HitAndRunRule
  /// True when applying `newRule` could weaken protection relative to `previousEffectiveRule`.
  public let reducesProtection: Bool
  /// IDs of saved `TrackerProfile` records matching or linked to `trackerHost`.
  public let affectedProfileIDs: [UUID]
  /// Display names of saved `TrackerProfile` records matching or linked to `trackerHost`.
  public let affectedProfileNames: [String]
  /// Existing override hosts that overlap with `trackerHost` via subdomain boundaries.
  public let overlappingHosts: [String]
  /// Other template entry IDs targeting the same normalized host.
  public let conflictingEntryIDs: [String]
}

/// Complete review preview comparing a template document against local H&R policy.
public struct HitAndRunTemplatePreview: Equatable, Sendable {
  /// Decoded and validated template document.
  public let document: HitAndRunRuleTemplateDocument
  /// Per-host change items derived from the template document.
  public let items: [HitAndRunTemplateChangeItem]
  /// Normalized hosts referenced by more than one template entry.
  public let duplicateHostConflicts: [String]
  /// Timestamp used when evaluating freshness metadata.
  public let generatedAt: Date

  /// True if any preview item would weaken protection compared to existing policy.
  public var hasProtectionReduction: Bool {
    items.contains { $0.reducesProtection }
  }

  /// True if any preview item carries unverified, stale, or future-dated guidance.
  public var hasUnverifiedOrStaleGuidance: Bool {
    items.contains { $0.freshness.needsCaution }
  }
}

/// Result produced when applying selected changes from a template preview.
public struct HitAndRunTemplateApplyResult: Equatable, Sendable {
  /// Snapshot of the policy prior to applying template changes (for rollback/recovery).
  public let previousPolicy: HitAndRunPolicy
  /// Resulting policy after applying only explicitly selected template changes.
  public let updatedPolicy: HitAndRunPolicy
  /// Normalized hosts whose overrides were added or updated.
  public let appliedHosts: [String]
  /// Normalized hosts present in the preview that were not selected.
  public let skippedHosts: [String]
  /// Number of existing unrelated overrides preserved intact.
  public let preservedUnrelatedHostCount: Int
}

/// Builds review previews and atomically applies selected H&R template changes.
public enum HitAndRunRuleTemplateEngine {
  /// Builds a review preview comparing `document` against `currentPolicy` and `trackerProfiles`.
  public static func buildPreview(
    document: HitAndRunRuleTemplateDocument,
    currentPolicy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile],
    now: Date = Date(),
    staleAfterDays: Int = HitAndRunRuleTemplateDocument.defaultStaleAfterDays
  ) -> HitAndRunTemplatePreview {
    var entryIDsByHost: [String: [String]] = [:]
    for entry in document.entries {
      for host in entry.hosts {
        entryIDsByHost[host, default: []].append(entry.id)
      }
    }
    let duplicateHosts =
      entryIDsByHost
      .filter { $0.value.count > 1 }
      .keys
      .sorted()

    var items: [HitAndRunTemplateChangeItem] = []
    for entry in document.entries {
      let itemFreshness = entry.freshness(now: now, staleAfterDays: staleAfterDays)
      for host in entry.hosts {
        let existingExact = currentPolicy.trackerOverrides.first { $0.trackerHost == host }
        let overlapping = findOverlappingHosts(for: host, in: currentPolicy.trackerOverrides)
        let baselineRules = resolveBaselineRules(
          host: host,
          existingExact: existingExact,
          currentPolicy: currentPolicy,
          trackerProfiles: trackerProfiles
        )
        let relaxingBaseline = baselineRules.first {
          entry.rule.couldRelaxProtection(comparedTo: $0)
        }
        let baselineRule = relaxingBaseline ?? baselineRules.first
        let actionKind: HitAndRunTemplateChangeItem.ActionKind
        if let existingExact {
          actionKind = existingExact.rule == entry.rule ? .unchanged : .update
        } else {
          actionKind = .add
        }
        let reducesProtection = relaxingBaseline != nil
        let affected = trackerProfiles.filter {
          profileMatches(
            profile: $0,
            host: host,
            linkedOverrideID: existingExact?.id,
            existingOverrides: currentPolicy.trackerOverrides
          )
        }
        let conflicts = (entryIDsByHost[host] ?? []).filter { $0 != entry.id }
        items.append(
          HitAndRunTemplateChangeItem(
            id: "\(entry.id)|\(host)",
            entryID: entry.id,
            entryLabel: entry.label,
            trackerHost: host,
            ruleRevision: entry.ruleRevision,
            provenance: entry.provenance,
            lastVerifiedAt: entry.lastVerifiedAt,
            freshness: itemFreshness,
            actionKind: actionKind,
            previousOverride: existingExact,
            previousEffectiveRule: baselineRule,
            newRule: entry.rule,
            reducesProtection: reducesProtection,
            affectedProfileIDs: affected.map(\.id),
            affectedProfileNames: affected.map(\.displayName),
            overlappingHosts: overlapping,
            conflictingEntryIDs: conflicts
          )
        )
      }
    }

    return HitAndRunTemplatePreview(
      document: document,
      items: items,
      duplicateHostConflicts: duplicateHosts,
      generatedAt: now
    )
  }

  /// Applies only the explicitly selected items from `preview`, leaving unrelated rules intact.
  public static func apply(
    preview: HitAndRunTemplatePreview,
    selectedItemIDs: Set<String>,
    currentPolicy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile] = [],
    acknowledgedReductionIDs: Set<String> = []
  ) throws -> HitAndRunTemplateApplyResult {
    let selectedItems = preview.items.filter { selectedItemIDs.contains($0.id) }
    var hostSelectionCounts: [String: Int] = [:]
    for item in selectedItems {
      hostSelectionCounts[item.trackerHost, default: 0] += 1
    }
    if let conflictHost =
      hostSelectionCounts
      .filter({ $0.value > 1 })
      .keys
      .sorted()
      .first
    {
      throw HitAndRunTemplateError.conflictingHostSelection(conflictHost)
    }

    // Re-evaluate protection reductions against live currentPolicy rather than stale preview.
    let unacknowledged = selectedItems.filter { item in
      let existingExact = currentPolicy.trackerOverrides.first {
        $0.trackerHost == item.trackerHost
      }
      let baselines = resolveBaselineRules(
        host: item.trackerHost,
        existingExact: existingExact,
        currentPolicy: currentPolicy,
        trackerProfiles: trackerProfiles
      )
      let reducesLive = baselines.contains { item.newRule.couldRelaxProtection(comparedTo: $0) }
      return reducesLive && !acknowledgedReductionIDs.contains(item.id)
    }.map(\.trackerHost)
    if !unacknowledged.isEmpty {
      throw HitAndRunTemplateError.unacknowledgedProtectionReduction(unacknowledged)
    }

    var updatedPolicy = currentPolicy
    var list = updatedPolicy.trackerOverrides
    var appliedHosts: [String] = []

    for item in selectedItems {
      let host = item.trackerHost
      if let existingIndex = list.firstIndex(where: { $0.trackerHost == host }) {
        let existing = list[existingIndex]
        if existing.rule == item.newRule {
          continue
        }
        // Preserve existing override UUID so linked TrackerProfiles remain connected.
        list[existingIndex] = TrackerHitAndRunOverride(
          id: existing.id,
          trackerHost: host,
          rule: item.newRule
        )
      } else {
        list.append(TrackerHitAndRunOverride(trackerHost: host, rule: item.newRule))
      }
      appliedHosts.append(host)
    }

    let appliedHostSet = Set(appliedHosts)
    updatedPolicy.trackerOverrides = list
    let skippedHosts = preview.items
      .filter { !appliedHostSet.contains($0.trackerHost) }
      .map(\.trackerHost)
    let preservedCount = currentPolicy.trackerOverrides
      .filter { !appliedHostSet.contains($0.trackerHost) }
      .count

    return HitAndRunTemplateApplyResult(
      previousPolicy: currentPolicy,
      updatedPolicy: updatedPolicy,
      appliedHosts: appliedHosts,
      skippedHosts: skippedHosts,
      preservedUnrelatedHostCount: preservedCount
    )
  }

  private static func resolveBaselineRules(
    host: String,
    existingExact: TrackerHitAndRunOverride?,
    currentPolicy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile]
  ) -> [HitAndRunRule] {
    if let existingExact {
      return [existingExact.rule]
    }
    guard currentPolicy.isEnabled else { return [] }
    if let matched = currentPolicy.matchedOverride(for: [host]) {
      return [matched.rule]
    }
    let linkedRules = resolveLinkedRulesForHost(
      host,
      currentPolicy: currentPolicy,
      trackerProfiles: trackerProfiles
    )
    if !linkedRules.isEmpty {
      return linkedRules
    }
    return currentPolicy.defaultRule.hasActiveTargets ? [currentPolicy.defaultRule] : []
  }

  private static func resolveLinkedRulesForHost(
    _ host: String,
    currentPolicy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile]
  ) -> [HitAndRunRule] {
    guard !host.isEmpty, !trackerProfiles.isEmpty else { return [] }
    let overridesByID = Dictionary(
      currentPolicy.trackerOverrides.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let hostCanSuffixMatch = host.contains(".") && !TrackerHitAndRunOverride.isIPLiteral(host)
    var seenRuleKeys = Set<HitAndRunRule>()
    var rules: [HitAndRunRule] = []
    for profile in trackerProfiles {
      guard let linkedID = profile.linkedHitAndRunOverrideID,
        let linked = overridesByID[linkedID],
        linked.rule.hasActiveTargets
      else {
        continue
      }
      // Match HitAndRunPolicy.resolveLinkedRules: ignore linked rules weaker than defaultRule.
      if currentPolicy.defaultRule.hasActiveTargets
        && linked.rule.couldRelaxProtection(comparedTo: currentPolicy.defaultRule)
      {
        continue
      }
      let matchesHost = profile.hostRules.contains { rule in
        guard !rule.host.isEmpty else { return false }
        if rule.host == host { return true }
        if rule.matchKind == .domainSuffix
          && !TrackerHitAndRunOverride.isIPLiteral(host)
          && host.hasSuffix(".\(rule.host)")
        {
          return true
        }
        return hostCanSuffixMatch
          && rule.host.hasSuffix(".\(host)")
          && !hasMoreSpecificOverride(
            for: rule.host,
            than: host,
            in: currentPolicy.trackerOverrides
          )
      }
      if matchesHost && seenRuleKeys.insert(linked.rule).inserted {
        rules.append(linked.rule)
      }
    }
    return rules
  }

  private static func hasMoreSpecificOverride(
    for patternHost: String,
    than host: String,
    in existingOverrides: [TrackerHitAndRunOverride]
  ) -> Bool {
    existingOverrides.contains { override in
      let other = override.trackerHost
      guard !other.isEmpty else { return false }
      if other == patternHost { return true }
      return other.count > host.count
        && !TrackerHitAndRunOverride.isIPLiteral(other)
        && other.contains(".")
        && patternHost.hasSuffix(".\(other)")
    }
  }

  private static func findOverlappingHosts(
    for host: String,
    in overrides: [TrackerHitAndRunOverride]
  ) -> [String] {
    guard !TrackerHitAndRunOverride.isIPLiteral(host) else { return [] }
    var matches: [String] = []
    for override in overrides {
      let other = override.trackerHost
      guard !other.isEmpty, other != host, !TrackerHitAndRunOverride.isIPLiteral(other) else {
        continue
      }
      if host.hasSuffix(".\(other)") || other.hasSuffix(".\(host)") {
        if !matches.contains(other) {
          matches.append(other)
        }
      }
    }
    return matches.sorted()
  }

  private static func profileMatches(
    profile: TrackerProfile,
    host: String,
    linkedOverrideID: UUID?,
    existingOverrides: [TrackerHitAndRunOverride]
  ) -> Bool {
    if let linkedOverrideID, profile.linkedHitAndRunOverrideID == linkedOverrideID {
      return true
    }
    let hostCanSuffixMatch = host.contains(".") && !TrackerHitAndRunOverride.isIPLiteral(host)
    return profile.hostRules.contains { rule in
      let patternHost = rule.host
      guard !patternHost.isEmpty else { return false }
      if patternHost == host { return true }
      if rule.matchKind == .domainSuffix && host.hasSuffix(".\(patternHost)") {
        return true
      }
      if hostCanSuffixMatch && patternHost.hasSuffix(".\(host)") {
        // Include subdomain profile unless an equally or more specific override shadows `host`.
        return !hasMoreSpecificOverride(
          for: patternHost,
          than: host,
          in: existingOverrides
        )
      }
      return false
    }
  }
}
