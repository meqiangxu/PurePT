import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #681 Parent-Domain Template vs Linked Subdomain Rules")
struct Issue681ParentTemplateSubdomainRuleTests {
  private let fixedNow = Date(timeIntervalSince1970: 1_798_761_600)  // 2027-01-01T00:00:00Z
  private let provenance = HitAndRunTemplateProvenance(source: "Wiki")

  private func makePolicy(
    defaultHours: Double = 72,
    defaultRatio: Double = 1.0,
    defaultMode: HitAndRunRule.ConditionMode = .either,
    overrides: [TrackerHitAndRunOverride]
  ) -> HitAndRunPolicy {
    HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: defaultHours,
        targetRatio: defaultRatio,
        conditionMode: defaultMode
      ),
      trackerOverrides: overrides
    )
  }

  private func makeDoc(
    id: String,
    host: String,
    hours: Double,
    ratio: Double = 1.0,
    mode: HitAndRunRule.ConditionMode = .either
  ) -> HitAndRunRuleTemplateDocument {
    HitAndRunRuleTemplateDocument(
      name: "Parent Template",
      ruleRevision: 1,
      provenance: provenance,
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: id,
          hosts: [host],
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: hours,
            targetRatio: ratio,
            conditionMode: mode
          ),
          provenance: provenance
        )
      ]
    )
  }

  @Test("Parent template weakening linked exact subdomain rule requires acknowledgement")
  func parentTemplateWeakeningLinkedSubdomainRequiresAck() throws {
    let linkedID = UUID()
    let linkedOverride = TrackerHitAndRunOverride(
      id: linkedID,
      trackerHost: "other-host.example",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 168,
        targetRatio: 1.0,
        conditionMode: .either
      )
    )
    let policy = makePolicy(defaultHours: 72, overrides: [linkedOverride])
    let subProfile = TrackerProfile(
      displayName: "Subdomain Site",
      hostRules: [TrackerHostRule(host: "dl.parent.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: linkedID
    )
    let doc = makeDoc(id: "parent-96h", host: "parent.example", hours: 96)

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: policy,
      trackerProfiles: [subProfile],
      now: fixedNow
    )

    let item = try #require(preview.items.first)
    #expect(item.reducesProtection)
    #expect(item.previousEffectiveRule?.minimumSeedHours == 168)
    #expect(item.affectedProfileNames == ["Subdomain Site"])

    #expect(
      throws: HitAndRunTemplateError.unacknowledgedProtectionReduction(["parent.example"])
    ) {
      _ = try HitAndRunRuleTemplateEngine.apply(
        preview: preview,
        selectedItemIDs: [item.id],
        currentPolicy: policy,
        trackerProfiles: [subProfile]
      )
    }

    let applied = try HitAndRunRuleTemplateEngine.apply(
      preview: preview,
      selectedItemIDs: [item.id],
      currentPolicy: policy,
      trackerProfiles: [subProfile],
      acknowledgedReductionIDs: [item.id]
    )
    #expect(applied.appliedHosts == ["parent.example"])
  }

  @Test("Exact child override shadows linked rule on descendant profile")
  func exactChildOverrideShadowsLinkedRule() throws {
    let linkedID = UUID()
    let policy = makePolicy(
      defaultHours: 72,
      overrides: [
        TrackerHitAndRunOverride(
          id: linkedID,
          trackerHost: "other-host.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 1.0,
            conditionMode: .either
          )
        ),
        TrackerHitAndRunOverride(
          trackerHost: "dl.parent.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 24,
            targetRatio: 0.5,
            conditionMode: .either
          )
        ),
      ]
    )
    let subProfile = TrackerProfile(
      displayName: "Shadowed Subdomain",
      hostRules: [TrackerHostRule(host: "dl.parent.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: linkedID
    )
    let doc = makeDoc(id: "parent-96h", host: "parent.example", hours: 96)

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: policy,
      trackerProfiles: [subProfile],
      now: fixedNow
    )

    let item = try #require(preview.items.first)
    #expect(!item.reducesProtection)
    #expect(item.previousEffectiveRule == policy.defaultRule)
    #expect(item.affectedProfileNames.isEmpty)

    let applied = try HitAndRunRuleTemplateEngine.apply(
      preview: preview,
      selectedItemIDs: [item.id],
      currentPolicy: policy,
      trackerProfiles: [subProfile]
    )
    #expect(applied.appliedHosts == ["parent.example"])
  }

  @Test("More-specific suffix override shadows deeper descendant linked rule")
  func suffixOverrideShadowsDeeperDescendantLinkedRule() throws {
    let linkedID = UUID()
    let policy = makePolicy(
      defaultHours: 72,
      overrides: [
        TrackerHitAndRunOverride(
          id: linkedID,
          trackerHost: "other-host.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 1.0,
            conditionMode: .either
          )
        ),
        TrackerHitAndRunOverride(
          trackerHost: "sub.parent.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 48,
            targetRatio: 1.0,
            conditionMode: .either
          )
        ),
      ]
    )
    let deepProfile = TrackerProfile(
      displayName: "Deep Subdomain",
      hostRules: [TrackerHostRule(host: "dl.sub.parent.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: linkedID
    )
    let doc = makeDoc(id: "parent-96h", host: "parent.example", hours: 96)

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: policy,
      trackerProfiles: [deepProfile],
      now: fixedNow
    )

    let item = try #require(preview.items.first)
    #expect(!item.reducesProtection)
    #expect(item.previousEffectiveRule == policy.defaultRule)
    #expect(item.affectedProfileNames.isEmpty)
  }

  @Test("Flags reduction when any unshadowed descendant has a stronger linked rule")
  func flagsReductionAgainstStrongestUnshadowedDescendant() throws {
    let linked168ID = UUID()
    let linked240ID = UUID()
    let policy = makePolicy(
      defaultHours: 72,
      overrides: [
        TrackerHitAndRunOverride(
          id: linked168ID,
          trackerHost: "link-a.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 1.0,
            conditionMode: .either
          )
        ),
        TrackerHitAndRunOverride(
          id: linked240ID,
          trackerHost: "link-b.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 240,
            targetRatio: 1.0,
            conditionMode: .either
          )
        ),
      ]
    )
    let profileA = TrackerProfile(
      displayName: "Standard Subdomain",
      hostRules: [TrackerHostRule(host: "dl.parent.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: linked168ID
    )
    let profileB = TrackerProfile(
      displayName: "VIP Subdomain",
      hostRules: [TrackerHostRule(host: "vip.parent.example", matchKind: .domainSuffix)],
      linkedHitAndRunOverrideID: linked240ID
    )
    let doc = makeDoc(id: "parent-192h", host: "parent.example", hours: 192)

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: policy,
      trackerProfiles: [profileA, profileB],
      now: fixedNow
    )

    let item = try #require(preview.items.first)
    #expect(item.reducesProtection)
    #expect(item.previousEffectiveRule?.minimumSeedHours == 240)
    #expect(item.affectedProfileNames == ["Standard Subdomain", "VIP Subdomain"])
  }

  @Test("Equal or stronger parent template does not flag linked subdomain rule")
  func equalOrStrongerParentTemplateDoesNotFlag() throws {
    let linkedID = UUID()
    let policy = makePolicy(
      defaultHours: 72,
      overrides: [
        TrackerHitAndRunOverride(
          id: linkedID,
          trackerHost: "other-host.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 168,
            targetRatio: 1.0,
            conditionMode: .either
          )
        )
      ]
    )
    let subProfile = TrackerProfile(
      displayName: "Subdomain Site",
      hostRules: [TrackerHostRule(host: "dl.parent.example", matchKind: .exact)],
      linkedHitAndRunOverrideID: linkedID
    )
    let doc = makeDoc(id: "parent-168h", host: "parent.example", hours: 168)

    let preview = HitAndRunRuleTemplateEngine.buildPreview(
      document: doc,
      currentPolicy: policy,
      trackerProfiles: [subProfile],
      now: fixedNow
    )

    let item = try #require(preview.items.first)
    #expect(!item.reducesProtection)

    let applied = try HitAndRunRuleTemplateEngine.apply(
      preview: preview,
      selectedItemIDs: [item.id],
      currentPolicy: policy,
      trackerProfiles: [subProfile]
    )
    #expect(applied.appliedHosts == ["parent.example"])
  }
}
