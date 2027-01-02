import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #347 H&R Rule Templates")
struct Issue347HitAndRunTemplateTests {
  private let fixedNow = Date(timeIntervalSince1970: 1_798_761_600)  // 2027-01-01T00:00:00Z

  @Test("Round-trips synthetic template with overlapping domains and AND/OR rules")
  func roundTripsTemplateWithOverlappingDomainsAndModes() throws {
    let verified = fixedNow.addingTimeInterval(-10 * 86_400)
    let provenance = HitAndRunTemplateProvenance(
      source: "Community Wiki",
      notes: "Synthetic test fixture"
    )
    let doc = HitAndRunRuleTemplateDocument(
      schemaVersion: HitAndRunRuleTemplateDocument.currentSchemaVersion,
      templateID: "synthetic-bundle-v1",
      name: "Synthetic PT Bundle",
      ruleRevision: 3,
      provenance: provenance,
      lastVerifiedAt: verified,
      entries: [
        HitAndRunTemplateEntry(
          id: "root-domain",
          label: "Root Tracker",
          hosts: ["tracker.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance,
          lastVerifiedAt: verified,
          ruleRevision: 3
        ),
        HitAndRunTemplateEntry(
          id: "sub-domain",
          label: "Strict Subdomain",
          hosts: ["vip.tracker.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 2.0,
            conditionMode: .both
          ),
          provenance: provenance,
          lastVerifiedAt: verified,
          ruleRevision: 4
        ),
      ]
    )

    let encoded = try doc.encodeShareable()
    let decoded = try HitAndRunRuleTemplateDocument.decodeStrict(from: encoded)

    #expect(decoded.schemaVersion == 1)
    #expect(decoded.templateID == "synthetic-bundle-v1")
    #expect(decoded.name == "Synthetic PT Bundle")
    #expect(decoded.ruleRevision == 3)
    #expect(decoded.entries.count == 2)
    #expect(decoded.entries[0].hosts == ["tracker.example"])
    #expect(decoded.entries[0].rule.conditionMode == .either)
    #expect(decoded.entries[1].hosts == ["vip.tracker.example"])
    #expect(decoded.entries[1].rule.conditionMode == .both)
    #expect(decoded.entries[1].rule.minimumSeedHours == 168)
    #expect(decoded.entries[1].rule.targetRatio == 2.0)
    #expect(decoded.entries[1].ruleRevision == 4)
  }

  @Test("Rejects newer schema version and invalid schema versions")
  func rejectsNewerAndInvalidSchemaVersions() {
    let newerJSON = """
      {
        "schemaVersion": 2,
        "name": "Future Template",
        "ruleRevision": 1,
        "provenance": { "source": "Wiki" },
        "entries": [
          {
            "id": "e1",
            "hosts": ["a.example"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": 72,
              "targetRatio": 1.0,
              "conditionMode": "either"
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.unsupportedNewerSchema(found: 2, supported: 1)) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(newerJSON.utf8))
    }

    let zeroJSON = newerJSON.replacingOccurrences(
      of: "\"schemaVersion\": 2",
      with: "\"schemaVersion\": 0"
    )
    #expect(throws: HitAndRunTemplateError.invalidSchemaVersion(0)) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(zeroJSON.utf8))
    }
  }

  @Test("Rejects unknown requirement fields instead of approximating")
  func rejectsUnknownRequirementFields() {
    let json = """
      {
        "schemaVersion": 1,
        "name": "Unsupported Constraint",
        "ruleRevision": 1,
        "provenance": { "source": "Wiki" },
        "entries": [
          {
            "id": "e1",
            "hosts": ["a.example"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": 72,
              "targetRatio": 1.0,
              "conditionMode": "either",
              "bonusPointsRequired": 500
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.unsupportedField("bonusPointsRequired")) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(json.utf8))
    }
  }

  @Test("Rejects forbidden private fields and sensitive URLs or passkeys")
  func rejectsForbiddenPrivateFieldsAndSensitiveText() {
    let privateFieldJSON = """
      {
        "schemaVersion": 1,
        "name": "Bad Template",
        "ruleRevision": 1,
        "serverID": "12345",
        "provenance": { "source": "Wiki" },
        "entries": [
          {
            "id": "e1",
            "hosts": ["a.example"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": 72,
              "targetRatio": 1.0,
              "conditionMode": "either"
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.forbiddenPrivateField("serverID")) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(privateFieldJSON.utf8))
    }

    let urlHostJSON = """
      {
        "schemaVersion": 1,
        "name": "Leaked Host",
        "ruleRevision": 1,
        "provenance": { "source": "Wiki" },
        "entries": [
          {
            "id": "e1",
            "hosts": ["https://a.example/announce?passkey=secret123456"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": 72,
              "targetRatio": 1.0,
              "conditionMode": "either"
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.self) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(urlHostJSON.utf8))
    }

    let sensitiveNotesJSON = """
      {
        "schemaVersion": 1,
        "name": "Leaked Notes",
        "ruleRevision": 1,
        "provenance": {
          "source": "Wiki",
          "notes": "Use https://private.example/announce?passkey=abcdef1234567890"
        },
        "entries": [
          {
            "id": "e1",
            "hosts": ["a.example"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": 72,
              "targetRatio": 1.0,
              "conditionMode": "either"
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("provenance.notes")) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(sensitiveNotesJSON.utf8))
    }
  }

  @Test("Rejects malformed JSON, invalid thresholds, and empty targets")
  func rejectsMalformedAndInvalidThresholds() {
    #expect(throws: HitAndRunTemplateError.self) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data("{not-json".utf8))
    }

    let negativeHours = """
      {
        "schemaVersion": 1,
        "name": "Bad Hours",
        "ruleRevision": 1,
        "provenance": { "source": "Wiki" },
        "entries": [
          {
            "id": "e1",
            "hosts": ["a.example"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": -12,
              "targetRatio": 1.0,
              "conditionMode": "either"
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.self) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(negativeHours.utf8))
    }

    let emptyTargets = negativeHours.replacingOccurrences(
      of: "\"minimumSeedHours\": -12,\n        \"targetRatio\": 1.0,",
      with: "\"minimumSeedHours\": null,\n        \"targetRatio\": null,"
    )
    #expect(throws: HitAndRunTemplateError.self) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(emptyTargets.utf8))
    }

    let badMode =
      negativeHours
      .replacingOccurrences(of: "-12", with: "72")
      .replacingOccurrences(of: "\"either\"", with: "\"xor\"")
    #expect(throws: HitAndRunTemplateError.self) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(badMode.utf8))
    }
  }

  @Test("Classifies freshness as verified, stale, unverified, or future-dated")
  func classifiesFreshnessCorrectly() {
    let recent = fixedNow.addingTimeInterval(-5 * 86_400)
    let stale = fixedNow.addingTimeInterval(-200 * 86_400)
    let future = fixedNow.addingTimeInterval(10 * 86_400)

    #expect(
      HitAndRunRuleTemplateDocument.classifyFreshness(lastVerifiedAt: recent, now: fixedNow)
        == .verified(daysOld: 5)
    )
    #expect(
      HitAndRunRuleTemplateDocument.classifyFreshness(lastVerifiedAt: stale, now: fixedNow)
        == .stale(daysOld: 200)
    )
    #expect(
      HitAndRunRuleTemplateDocument.classifyFreshness(lastVerifiedAt: nil, now: fixedNow)
        == .unverified
    )
    #expect(
      HitAndRunRuleTemplateDocument.classifyFreshness(lastVerifiedAt: future, now: fixedNow)
        == .futureDate
    )
    #expect(HitAndRunTemplateFreshness.unverified.needsCaution)
    #expect(HitAndRunTemplateFreshness.stale(daysOld: 200).needsCaution)
    #expect(!HitAndRunTemplateFreshness.verified(daysOld: 5).needsCaution)
  }

  @Test("Preview detects conflicts, affected profiles, and protection-reducing changes")
  func previewDetectsConflictsProfilesAndProtectionReduction() {
    let existingID = UUID()
    let currentPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          id: existingID,
          trackerHost: "tracker.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 2.0,
            conditionMode: .both
          )
        ),
        TrackerHitAndRunOverride(
          trackerHost: "untouched.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 96,
            targetRatio: 1.5,
            conditionMode: .either
          )
        ),
      ]
    )
    let profile = TrackerProfile(
      displayName: "Example Site",
      hostRules: [TrackerHostRule(host: "tracker.example", matchKind: .domainSuffix)],
      linkedHitAndRunOverrideID: existingID
    )
    let provenance = HitAndRunTemplateProvenance(source: "Wiki")
    let doc = HitAndRunRuleTemplateDocument(
      name: "Review Bundle",
      ruleRevision: 2,
      provenance: provenance,
      lastVerifiedAt: nil,
      entries: [
        HitAndRunTemplateEntry(
          id: "weaker",
          hosts: ["tracker.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "overlap-sub",
          hosts: ["sub.tracker.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 240,
            targetRatio: 2.0,
            conditionMode: .both
          ),
          provenance: provenance
        ),
      ]
    )

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: currentPolicy,
      trackerProfiles: [profile],
      now: fixedNow
    )

    #expect(preview.hasProtectionReduction)
    #expect(preview.hasUnverifiedOrStaleGuidance)
    #expect(preview.items.count == 2)

    let weakerItem = preview.items[0]
    #expect(weakerItem.actionKind == .update)
    #expect(weakerItem.reducesProtection)
    #expect(weakerItem.affectedProfileNames == ["Example Site"])
    #expect(weakerItem.freshness == .unverified)

    let overlapItem = preview.items[1]
    #expect(overlapItem.actionKind == .add)
    #expect(!overlapItem.reducesProtection)
    #expect(overlapItem.overlappingHosts == ["tracker.example"])
    #expect(overlapItem.affectedProfileNames == ["Example Site"])
  }

  @Test("Apply honors explicit selection, requires ack for weakening, and preserves prior policy")
  func applyHonorsSelectionAckAndRollback() throws {
    let existingID = UUID()
    let originalPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          id: existingID,
          trackerHost: "alpha.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 2.0,
            conditionMode: .both
          )
        ),
        TrackerHitAndRunOverride(
          trackerHost: "keepme.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 120,
            targetRatio: 1.5,
            conditionMode: .either
          )
        ),
      ]
    )
    let provenance = HitAndRunTemplateProvenance(source: "Wiki")
    let doc = HitAndRunRuleTemplateDocument(
      name: "Selective Bundle",
      ruleRevision: 1,
      provenance: provenance,
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: "alpha-weak",
          hosts: ["alpha.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 48,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "beta-new",
          hosts: ["beta.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 96,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
      ]
    )

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: originalPolicy,
      trackerProfiles: [],
      now: fixedNow
    )

    // Selecting weakening rule without acknowledgement must fail.
    #expect(throws: HitAndRunTemplateError.unacknowledgedProtectionReduction(["alpha.example"])) {
      _ = try HitAndRunRuleTemplateEngine.apply(
        preview: preview,
        selectedItemIDs: ["alpha-weak|alpha.example"],
        currentPolicy: originalPolicy
      )
    }

    // Applying only selected acknowledged item leaves unrelated rules intact.
    let result = try HitAndRunRuleTemplateEngine.apply(
      preview: preview,
      selectedItemIDs: ["alpha-weak|alpha.example"],
      currentPolicy: originalPolicy,
      acknowledgedReductionIDs: ["alpha-weak|alpha.example"]
    )
    #expect(result.previousPolicy == originalPolicy)
    #expect(result.appliedHosts == ["alpha.example"])
    #expect(result.skippedHosts == ["beta.example"])
    #expect(result.preservedUnrelatedHostCount == 1)

    let updatedAlpha = result.updatedPolicy.trackerOverrides.first {
      $0.trackerHost == "alpha.example"
    }
    #expect(updatedAlpha?.id == existingID)
    #expect(updatedAlpha?.rule.minimumSeedHours == 48)
    #expect(
      result.updatedPolicy.trackerOverrides.contains { $0.trackerHost == "keepme.example" }
    )
    #expect(
      !result.updatedPolicy.trackerOverrides.contains { $0.trackerHost == "beta.example" }
    )
  }

  @Test("Apply rejects conflicting duplicate-host entries selected simultaneously")
  func applyRejectsConflictingDuplicateHostSelection() {
    let provenance = HitAndRunTemplateProvenance(source: "Wiki")
    let doc = HitAndRunRuleTemplateDocument(
      name: "Conflict Bundle",
      ruleRevision: 1,
      provenance: provenance,
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: "e1",
          hosts: ["dup.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "e2",
          hosts: ["dup.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 2.0,
            conditionMode: .both
          ),
          provenance: provenance
        ),
      ]
    )
    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: HitAndRunPolicy(),
      trackerProfiles: [],
      now: fixedNow
    )
    #expect(preview.duplicateHostConflicts == ["dup.example"])
    #expect(throws: HitAndRunTemplateError.conflictingHostSelection("dup.example")) {
      _ = try HitAndRunRuleTemplateEngine.apply(
        preview: preview,
        selectedItemIDs: ["e1|dup.example", "e2|dup.example"],
        currentPolicy: HitAndRunPolicy()
      )
    }
  }

  @Test("Export rejects sensitive text and round-trips clean templates")
  func exportExcludesPrivateData() throws {
    let override = TrackerHitAndRunOverride(
      trackerHost: "https://tracker.example/announce?passkey=supersecret123456",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 120,
        targetRatio: 1.5,
        conditionMode: .both
      )
    )
    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("provenance.notes")) {
      _ = try HitAndRunRuleTemplateDocument.makeExport(
        name: "My Export",
        ruleRevision: 1,
        provenance: HitAndRunTemplateProvenance(
          source: "Local Policy",
          notes: "No secrets passkey=shouldberedacted"
        ),
        lastVerifiedAt: fixedNow,
        overrides: [override]
      )
    }

    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("provenance.notes")) {
      _ = try HitAndRunRuleTemplateDocument.makeExport(
        name: "My Export",
        ruleRevision: 1,
        provenance: HitAndRunTemplateProvenance(
          source: "Local Policy",
          notes: "Exported from /Users/alice/rules.json"
        ),
        lastVerifiedAt: fixedNow,
        overrides: [override]
      )
    }

    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("name")) {
      _ = try HitAndRunRuleTemplateDocument.makeExport(
        name: "https://private-tracker.example/rules.php",
        ruleRevision: 1,
        provenance: HitAndRunTemplateProvenance(source: "Local Policy"),
        lastVerifiedAt: fixedNow,
        overrides: [override]
      )
    }

    let doc = try HitAndRunRuleTemplateDocument.makeExport(
      name: "My Export",
      ruleRevision: 1,
      provenance: HitAndRunTemplateProvenance(
        source: "Local Policy",
        notes: "Clean community notes"
      ),
      lastVerifiedAt: fixedNow,
      overrides: [override]
    )
    let jsonData = try doc.encodeShareable()
    let jsonText = String(decoding: jsonData, as: UTF8.self)
    #expect(!jsonText.contains("supersecret123456"))
    #expect(!jsonText.contains("serverID"))
    #expect(!jsonText.contains("downloadDir"))
    #expect(jsonText.contains("\"tracker.example\""))

    let roundTripped = try HitAndRunRuleTemplateDocument.decodeStrict(from: jsonData)
    #expect(roundTripped.entries.first?.hosts == ["tracker.example"])
    #expect(roundTripped.entries.first?.rule.conditionMode == .both)
  }

  @Test("Rejects sensitive entry IDs and invalid wildcard hosts")
  func rejectsSensitiveEntryIDAndInvalidWildcards() {
    let sensitiveIDJSON = """
      {
        "schemaVersion": 1,
        "name": "Bad Entry ID",
        "ruleRevision": 1,
        "provenance": { "source": "Wiki" },
        "entries": [
          {
            "id": "file-/Users/alice/secret",
            "hosts": ["a.example"],
            "rule": {
              "isEnabled": true,
              "minimumSeedHours": 72,
              "targetRatio": 1.0,
              "conditionMode": "either"
            }
          }
        ]
      }
      """
    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("entries[0].id")) {
      _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(sensitiveIDJSON.utf8))
    }

    for badWildcard in ["*.1.2.3.4", "*.2001:db8::1", "*.com"] {
      let json = """
        {
          "schemaVersion": 1,
          "name": "Bad Wildcard",
          "ruleRevision": 1,
          "provenance": { "source": "Wiki" },
          "entries": [
            {
              "id": "e1",
              "hosts": ["\(badWildcard)"],
              "rule": {
                "isEnabled": true,
                "minimumSeedHours": 72,
                "targetRatio": 1.0,
                "conditionMode": "either"
              }
            }
          ]
        }
        """
      #expect(throws: HitAndRunTemplateError.invalidHost(badWildcard)) {
        _ = try HitAndRunRuleTemplateDocument.decodeStrict(from: Data(json.utf8))
      }
    }
  }

  @Test("Baseline ignores weaker child override and honors linked profile rules")
  func baselineHandlesChildOverridesAndLinkedProfiles() {
    let linkedID = UUID()
    let currentPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      ),
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "sub.tracker.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 24,
            targetRatio: 0.5,
            conditionMode: .either
          )
        ),
        TrackerHitAndRunOverride(
          id: linkedID,
          trackerHost: "primary-linked.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 2.0,
            conditionMode: .both
          )
        ),
      ]
    )
    let linkedProfile = TrackerProfile(
      displayName: "Linked Site",
      hostRules: [TrackerHostRule(host: "alias.linked.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: linkedID
    )
    let subProfile = TrackerProfile(
      displayName: "Subdomain Site",
      hostRules: [TrackerHostRule(host: "dl.parent.example", matchKind: .exact)]
    )
    let provenance = HitAndRunTemplateProvenance(source: "Wiki")
    let doc = HitAndRunRuleTemplateDocument(
      name: "Baseline Check",
      ruleRevision: 1,
      provenance: provenance,
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: "parent-weaker-than-default",
          hosts: ["tracker.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 48,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "alias-weaker-than-linked",
          hosts: ["alias.linked.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "parent-matches-sub-profile",
          hosts: ["parent.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 96,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
      ]
    )

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: currentPolicy,
      trackerProfiles: [linkedProfile, subProfile],
      now: fixedNow
    )

    // Child override (24h) must NOT mask reduction relative to defaultRule (72h).
    #expect(preview.items[0].reducesProtection)
    #expect(preview.items[0].previousEffectiveRule == currentPolicy.defaultRule)
    // Linked profile override (168h AND 2.0) must be used as baseline for alias.
    #expect(preview.items[1].reducesProtection)
    #expect(preview.items[1].previousEffectiveRule?.minimumSeedHours == 168)
    // Parent domain host should include matching subdomain profile.
    #expect(preview.items[2].affectedProfileNames == ["Subdomain Site"])
  }

  @Test("Apply re-evaluates live policy reductions and skips unchanged overrides")
  func applyReevaluatesLivePolicyAndSkipsUnchanged() throws {
    let initialPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "same.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          )
        )
      ]
    )
    let provenance = HitAndRunTemplateProvenance(source: "Wiki")
    let doc = HitAndRunRuleTemplateDocument(
      name: "Live Check",
      ruleRevision: 1,
      provenance: provenance,
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: "same",
          hosts: ["same.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "target",
          hosts: ["live.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: provenance
        ),
      ]
    )
    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: initialPolicy,
      trackerProfiles: [],
      now: fixedNow
    )
    #expect(!preview.items[1].reducesProtection)

    // Policy becomes stricter AFTER preview was generated.
    var stricterPolicy = initialPolicy
    stricterPolicy.trackerOverrides.append(
      TrackerHitAndRunOverride(
        trackerHost: "live.example",
        rule: HitAndRunRule(
          isEnabled: true,
          minimumSeedHours: 168,
          targetRatio: 2.0,
          conditionMode: .both
        )
      )
    )
    #expect(throws: HitAndRunTemplateError.unacknowledgedProtectionReduction(["live.example"])) {
      _ = try HitAndRunRuleTemplateEngine.apply(
        preview: preview,
        selectedItemIDs: ["target|live.example"],
        currentPolicy: stricterPolicy
      )
    }

    // Selecting only an unchanged override must be a clean no-op.
    let noop = try HitAndRunRuleTemplateEngine.apply(
      preview: preview,
      selectedItemIDs: ["same|same.example"],
      currentPolicy: initialPolicy
    )
    #expect(noop.appliedHosts.isEmpty)
    #expect(noop.updatedPolicy == noop.previousPolicy)
  }

  @Test("Export rejects authkey/secret without pre-redacting and uses index in entry.id error")
  func exportRejectsUnredactedSecretsAndUsesIndexedFieldName() {
    let override = TrackerHitAndRunOverride(
      trackerHost: "tracker.example",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )
    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("provenance.notes")) {
      _ = try HitAndRunRuleTemplateDocument.makeExport(
        name: "Secret Export",
        ruleRevision: 1,
        provenance: HitAndRunTemplateProvenance(
          source: "Local",
          notes: "authkey=abcdef0123456789"
        ),
        overrides: [override]
      )
    }

    let doc = HitAndRunRuleTemplateDocument(
      name: "Bad Entry ID Export",
      ruleRevision: 1,
      provenance: HitAndRunTemplateProvenance(source: "Local"),
      entries: [
        HitAndRunTemplateEntry(
          id: "path-/Users/alice/secret",
          hosts: ["tracker.example"],
          rule: override.rule,
          provenance: HitAndRunTemplateProvenance(source: "Local")
        )
      ]
    )
    #expect(throws: HitAndRunTemplateError.sensitiveTextRejected("entries[0].id")) {
      _ = try doc.encodeShareable()
    }
  }

  @Test("Baseline ignores linked rule weaker than defaultRule and selects relaxing baseline")
  func baselineIgnoresWeakerLinkedRule() {
    let weakLinkedID = UUID()
    let strictDefault = HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: 168,
      targetRatio: 2.0,
      conditionMode: .both
    )
    let currentPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: strictDefault,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          id: weakLinkedID,
          trackerHost: "linked.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 24,
            targetRatio: 0.5,
            conditionMode: .either
          )
        )
      ]
    )
    let profile = TrackerProfile(
      displayName: "Linked Weak Profile",
      hostRules: [TrackerHostRule(host: "alias.weak.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: weakLinkedID
    )
    let doc = HitAndRunRuleTemplateDocument(
      name: "Weaker Linked Test",
      ruleRevision: 1,
      provenance: HitAndRunTemplateProvenance(source: "Wiki"),
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: "alias-mid",
          hosts: ["alias.weak.example"],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 72,
            targetRatio: 1.0,
            conditionMode: .either
          ),
          provenance: HitAndRunTemplateProvenance(source: "Wiki")
        )
      ]
    )
    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: currentPolicy,
      trackerProfiles: [profile],
      now: fixedNow
    )
    #expect(preview.items[0].reducesProtection)
    #expect(preview.items[0].previousEffectiveRule == strictDefault)
  }
}
