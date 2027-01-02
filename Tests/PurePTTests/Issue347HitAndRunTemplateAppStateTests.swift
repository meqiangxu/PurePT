import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #347 H&R Rule Template AppState Tests")
struct Issue347HitAndRunTemplateAppStateTests {
  private let fixedNow = Date(timeIntervalSince1970: 1_798_761_600)

  @Test("Applies selected template, reverts prior policy, and clears backup on manual edit")
  func applyRevertAndBackupInvalidation() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue347-appstate")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let initialOverride = TrackerHitAndRunOverride(
      trackerHost: "existing.example",
      rule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 120,
        targetRatio: 1.5,
        conditionMode: .either
      )
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      trackerOverrides: [initialOverride]
    )
    let baselinePolicy = state.hitAndRunPolicy

    let provenance = HitAndRunTemplateProvenance(source: "Wiki")
    let doc = HitAndRunRuleTemplateDocument(
      name: "AppState Bundle",
      ruleRevision: 1,
      provenance: provenance,
      lastVerifiedAt: fixedNow,
      entries: [
        HitAndRunTemplateEntry(
          id: "same",
          hosts: ["existing.example"],
          rule: initialOverride.rule,
          provenance: provenance
        ),
        HitAndRunTemplateEntry(
          id: "new-host",
          hosts: ["added.example"],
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
    let preview = state.previewHitAndRunTemplate(doc, now: fixedNow)

    // No-op unchanged selection must not set a backup snapshot.
    let noopResult = state.applyHitAndRunTemplate(
      preview: preview,
      selectedItemIDs: ["same|existing.example"]
    )
    let noopValue = try noopResult.get()
    #expect(noopValue.appliedHosts.isEmpty)
    #expect(state.lastHitAndRunPolicyBackup == nil)

    // Applying a new host saves prior policy for recovery.
    let applyResult = state.applyHitAndRunTemplate(
      preview: preview,
      selectedItemIDs: ["new-host|added.example"]
    )
    let applied = try applyResult.get()
    #expect(applied.appliedHosts == ["added.example"])
    #expect(state.lastHitAndRunPolicyBackup == baselinePolicy)
    #expect(
      state.hitAndRunPolicy.trackerOverrides.contains { $0.trackerHost == "added.example" }
    )

    // Reverting restores the exact prior policy and clears the backup.
    #expect(state.revertLastHitAndRunPolicy())
    #expect(state.hitAndRunPolicy == baselinePolicy)
    #expect(state.lastHitAndRunPolicyBackup == nil)

    // Applying again then making a manual edit invalidates the stale backup.
    _ = try state.applyHitAndRunTemplate(
      preview: preview,
      selectedItemIDs: ["new-host|added.example"]
    ).get()
    #expect(state.lastHitAndRunPolicyBackup != nil)
    state.upsertTrackerOverride(
      TrackerHitAndRunOverride(
        trackerHost: "manual.example",
        rule: HitAndRunRule(
          isEnabled: true,
          minimumSeedHours: 168,
          targetRatio: 2.0,
          conditionMode: .both
        )
      )
    )
    #expect(state.lastHitAndRunPolicyBackup == nil)
    #expect(!state.revertLastHitAndRunPolicy())
  }
}
