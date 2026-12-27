import AppKit
import PurePTCore
import SwiftUI

/// Pure presentation helpers for the Torrent Inspector with strict passkey/credential redaction.
enum TorrentInspectorPresentation: Sendable {
  static func overviewErrorMessage(for torrent: Torrent) -> String? {
    guard torrent.hasError, let message = torrent.displayErrorMessage else {
      return nil
    }
    let sanitized = SensitiveTextRedactor.redactSensitiveText(message)
    return sanitized.isEmpty ? nil : sanitized
  }

  static func overviewErrorDiagnosis(
    for torrent: Torrent,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) -> TrackerErrorDiagnosis? {
    guard let message = overviewErrorMessage(for: torrent) else {
      return nil
    }
    return dictionary.diagnose(rawError: message, locale: locale)
  }

  static func trackerAnnounceURL(for tracker: TrackerStat) -> String {
    tracker.redactedAnnounceURL
  }

  static func trackerAnnounceResult(for tracker: TrackerStat) -> String? {
    let sanitized = tracker.redactedLastAnnounceResult
    return sanitized.isEmpty ? nil : sanitized
  }

  static func trackerErrorDiagnosis(
    for tracker: TrackerStat,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) -> TrackerErrorDiagnosis? {
    guard !tracker.lastAnnounceSucceeded, let result = trackerAnnounceResult(for: tracker) else {
      return nil
    }
    return dictionary.diagnose(rawError: result, locale: locale)
  }
}

enum InspectorSpeedLimitPolicy {
  static func parsePositiveKBps(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value >= 1 else { return nil }
    return value
  }

  static func autoApplyValueOnToggleOn(draftText: String) -> Int? {
    parsePositiveKBps(draftText)
  }

  static func autoApplyValueOnCommit(
    isLimited: Bool,
    draftText: String,
    appliedLimited: Bool,
    appliedLimit: Int
  ) -> Int? {
    guard isLimited, let parsed = parsePositiveKBps(draftText) else { return nil }
    if !appliedLimited || parsed != appliedLimit {
      return parsed
    }
    return nil
  }
}

enum InspectorSeedingLimitPolicy: Sendable {
  static func parseNonNegativeRatio(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
    return value
  }

  static func parsePositiveIdleMinutes(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value > 0 else { return nil }
    return value
  }

  static func autoApplyRatioOnCommit(
    mode: SeedLimitMode,
    draftText: String,
    appliedMode: SeedLimitMode,
    appliedRatio: Double
  ) -> Double? {
    guard mode == .single, let parsed = parseNonNegativeRatio(draftText) else {
      return nil
    }
    let baseline = Double(String(format: "%.2f", max(0, appliedRatio))) ?? max(0, appliedRatio)
    if appliedMode != .single || abs(parsed - baseline) > 1e-6 {
      return parsed
    }
    return nil
  }

  static func autoApplyIdleOnCommit(
    mode: SeedLimitMode,
    draftText: String,
    appliedMode: SeedLimitMode,
    appliedMinutes: Int
  ) -> Int? {
    guard mode == .single, let parsed = parsePositiveIdleMinutes(draftText) else {
      return nil
    }
    if appliedMode != .single || parsed != max(1, appliedMinutes) {
      return parsed
    }
    return nil
  }
}

struct InspectorDraftOwner: Equatable, Sendable {
  let profileID: UUID
  let connectionEpoch: Int
  let torrentID: TorrentID
}

enum InspectorDraftOwnershipPolicy: Sendable {
  static func canDispatchUserEdit(
    targetTorrentID: TorrentID,
    selectedTorrentID: TorrentID?,
    isSaving: Bool
  ) -> Bool {
    !isSaving && selectedTorrentID == targetTorrentID
  }

  static func canCommitDraft(
    owner: InspectorDraftOwner?,
    expectedTorrentID: TorrentID,
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool,
    torrentExists: Bool,
    isSaving: Bool
  ) -> Bool {
    guard let owner else { return false }
    return !isSaving
      && isConnected
      && torrentExists
      && owner.torrentID == expectedTorrentID
      && owner.profileID == activeProfileID
      && owner.connectionEpoch == activeConnectionEpoch
  }

  static func canDispatchUserEdit(
    owner: InspectorDraftOwner?,
    targetTorrentID: TorrentID,
    selectedTorrentID: TorrentID?,
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool,
    torrentExists: Bool,
    isSaving: Bool
  ) -> Bool {
    selectedTorrentID == targetTorrentID
      && canCommitDraft(
        owner: owner,
        expectedTorrentID: targetTorrentID,
        activeProfileID: activeProfileID,
        activeConnectionEpoch: activeConnectionEpoch,
        isConnected: isConnected,
        torrentExists: torrentExists,
        isSaving: isSaving
      )
  }

  static func shouldCommitPendingBandwidthOnSwitch(
    previousTorrentID: TorrentID,
    nextTorrentID: TorrentID,
    draftOwnerTorrentID: TorrentID?,
    isSaving: Bool
  ) -> Bool {
    !isSaving && previousTorrentID != nextTorrentID && draftOwnerTorrentID == previousTorrentID
  }

  static func shouldCommitPendingBandwidthOnSwitch(
    previousOwner: InspectorDraftOwner?,
    previousTorrentID: TorrentID,
    nextTorrentID: TorrentID,
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool,
    previousTorrentExists: Bool,
    isSaving: Bool
  ) -> Bool {
    guard previousTorrentID != nextTorrentID else { return false }
    return canCommitDraft(
      owner: previousOwner,
      expectedTorrentID: previousTorrentID,
      activeProfileID: activeProfileID,
      activeConnectionEpoch: activeConnectionEpoch,
      isConnected: isConnected,
      torrentExists: previousTorrentExists,
      isSaving: isSaving
    )
  }

  static func shouldCommitPendingLimitsOnSwitch(
    previousTorrentID: TorrentID,
    nextTorrentID: TorrentID,
    draftOwnerTorrentID: TorrentID?,
    isSaving: Bool
  ) -> Bool {
    !isSaving && previousTorrentID != nextTorrentID && draftOwnerTorrentID == previousTorrentID
  }

  static func shouldCommitPendingLimitsOnSwitch(
    previousOwner: InspectorDraftOwner?,
    previousTorrentID: TorrentID,
    nextTorrentID: TorrentID,
    activeProfileID: UUID,
    activeConnectionEpoch: Int,
    isConnected: Bool,
    previousTorrentExists: Bool,
    isSaving: Bool
  ) -> Bool {
    guard previousTorrentID != nextTorrentID else { return false }
    return canCommitDraft(
      owner: previousOwner,
      expectedTorrentID: previousTorrentID,
      activeProfileID: activeProfileID,
      activeConnectionEpoch: activeConnectionEpoch,
      isConnected: isConnected,
      torrentExists: previousTorrentExists,
      isSaving: isSaving
    )
  }
}

enum InspectorProbePolicy: Sendable {
  static func shouldLoadFreeSpace(
    isInspectorPresented: Bool,
    isConnected: Bool,
    trimmedPath: String
  ) -> Bool {
    isInspectorPresented && isConnected && !trimmedPath.isEmpty
  }

  static func shouldScanLocalFiles(
    isInspectorPresented: Bool,
    selectedTab: InspectorTab,
    hasLocalBaseDirectory: Bool
  ) -> Bool {
    isInspectorPresented && selectedTab == .files && hasLocalBaseDirectory
  }

  static func shouldInspectHardlinks(
    isInspectorPresented: Bool,
    hasLocalBaseDirectory: Bool
  ) -> Bool {
    isInspectorPresented && hasLocalBaseDirectory
  }
}
