import Foundation
import PurePTCore

@MainActor
extension AppState {
  /// Builds a preview comparing a validated H&R template against the active policy.
  func previewHitAndRunTemplate(
    _ document: HitAndRunRuleTemplateDocument,
    now: Date = Date()
  ) -> HitAndRunTemplatePreview {
    HitAndRunRuleTemplateEngine.buildPreview(
      document: document,
      currentPolicy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      now: now
    )
  }

  /// Applies explicitly selected template changes atomically and records a rollback snapshot.
  func applyHitAndRunTemplate(
    preview: HitAndRunTemplatePreview,
    selectedItemIDs: Set<String>,
    acknowledgedReductionIDs: Set<String> = []
  ) -> Result<HitAndRunTemplateApplyResult, Error> {
    let result: HitAndRunTemplateApplyResult
    do {
      result = try HitAndRunRuleTemplateEngine.apply(
        preview: preview,
        selectedItemIDs: selectedItemIDs,
        currentPolicy: hitAndRunPolicy,
        trackerProfiles: trackerProfiles,
        acknowledgedReductionIDs: acknowledgedReductionIDs
      )
    } catch {
      return .failure(error)
    }
    guard result.updatedPolicy != result.previousPolicy, !result.appliedHosts.isEmpty else {
      return .success(result)
    }
    // Persist before mutating in-memory state so a save failure leaves policy intact.
    do {
      try profileStore.saveHitAndRunPolicy(result.updatedPolicy)
    } catch {
      return .failure(error)
    }
    isApplyingTemplatePolicyMutation = true
    defer { isApplyingTemplatePolicyMutation = false }
    lastHitAndRunPolicyBackup = result.previousPolicy
    hitAndRunPolicy = result.updatedPolicy
    let count = result.appliedHosts.count
    let msg =
      count == 1
      ? L10n.string("Applied H&R template rule to 1 tracker host.")
      : L10n.format("Applied H&R template rules to %lld tracker hosts.", Int64(count))
    showNotice(msg, style: .info)
    return .success(result)
  }

  /// Restores the H&R policy snapshot saved before the most recent template import.
  @discardableResult
  func revertLastHitAndRunPolicy() -> Bool {
    guard let backup = lastHitAndRunPolicyBackup else { return false }
    do {
      try profileStore.saveHitAndRunPolicy(backup)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let desc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not revert Hit & Run policy: %@", desc), style: .error)
      return false
    }
    isApplyingTemplatePolicyMutation = true
    defer { isApplyingTemplatePolicyMutation = false }
    hitAndRunPolicy = backup
    lastHitAndRunPolicyBackup = nil
    showNotice(L10n.string("Reverted Hit & Run policy to prior version."), style: .info)
    return true
  }

  /// Builds a sanitized, shareable template document from selected local tracker overrides.
  func makeShareableHitAndRunTemplate(
    name: String,
    ruleRevision: Int = 1,
    source: String,
    notes: String? = nil,
    lastVerifiedAt: Date? = nil,
    selectedHosts: Set<String>
  ) throws -> HitAndRunRuleTemplateDocument {
    let chosenOverrides = hitAndRunPolicy.trackerOverrides.filter {
      selectedHosts.contains($0.trackerHost)
    }
    let provenance = HitAndRunTemplateProvenance(source: source, notes: notes)
    return try HitAndRunRuleTemplateDocument.makeExport(
      name: name,
      ruleRevision: ruleRevision,
      provenance: provenance,
      lastVerifiedAt: lastVerifiedAt,
      overrides: chosenOverrides
    )
  }
}
