import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct BackupSettingsSection: View {
  @Environment(AppState.self) private var appState

  @State private var isBackupSheetPresented = false
  @State private var isTestSheetPresented = false
  @State private var isRestoreSheetPresented = false
  @State private var isRecoveryRestoreSheetPresented = false
  @State private var isTaskArchiveSheetPresented = false
  @State private var taskArchiveInitialMode: TaskMetadataArchiveSheet.Mode = .capture
  @State private var watchedFiles: [URL]?
  @State private var copyFeedbackMessage: String?
  @State private var copyWarnings: [BackupCopyDestinationWarning] = []
  @State private var copyErrorMessage: String?

  var body: some View {
    Section("Settings Backup & Restore") {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          L10n.string(
            "Saves an encrypted offline backup of Mac settings (profiles, PT safety, H&R rules, "
              + "RSS subscriptions, watch folder, notifications, and preferences). Passwords, RSS "
              + "URLs, push secrets, history, and daemon tasks are excluded."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)

        if let metadata = appState.lastBackupMetadata {
          backupMetadataSummary(metadata)
        } else {
          Text(L10n.string("No local settings backup created yet."))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      HStack(spacing: 8) {
        Button("Back up settings…") {
          isBackupSheetPresented = true
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)

        Button("Save encrypted copy…") {
          saveEncryptedCopyWithPanel()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(appState.lastBackupMetadata == nil)

        Button("Test backup…") {
          isTestSheetPresented = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button("Restore settings…") {
          isRestoreSheetPresented = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      HStack(spacing: 8) {
        Button("Back up tasks…") {
          taskArchiveInitialMode = .capture
          isTaskArchiveSheetPresented = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button("Recover tasks offline…") {
          taskArchiveInitialMode = .recover
          isTaskArchiveSheetPresented = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if let copyFeedbackMessage {
        Text(copyFeedbackMessage)
          .font(.caption)
          .foregroundStyle(.green)
      }
      if !copyWarnings.isEmpty {
        ForEach(Array(copyWarnings.enumerated()), id: \.offset) { _, warning in
          Text(warningDescription(warning))
            .font(.caption)
            .foregroundStyle(.orange)
        }
      }
      if let copyErrorMessage {
        Text(copyErrorMessage)
          .font(.caption)
          .foregroundStyle(.red)
      }

      if appState.trackerProfilesUnreadable {
        VStack(alignment: .leading, spacing: 6) {
          Label(
            ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription,
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.caption)
          .foregroundStyle(.red)
          Button(L10n.string("Recover from Backup…")) {
            isRecoveryRestoreSheetPresented = true
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      }

      if appState.restoreSafetyHold.hasAnyActiveHold {
        postRestoreHoldBanner
      }
    }
    .sheet(isPresented: $isBackupSheetPresented) {
      SettingsBackupSheet()
    }
    .sheet(isPresented: $isTestSheetPresented) {
      SettingsBackupTestSheet()
    }
    .sheet(isPresented: $isRestoreSheetPresented) {
      SettingsRestoreSheet(isFromOnboarding: false)
    }
    .sheet(isPresented: $isRecoveryRestoreSheetPresented) {
      SettingsRestoreSheet(
        isFromOnboarding: false,
        allowUnreadableTrackerProfilesRecovery: true
      )
    }
    .sheet(isPresented: $isTaskArchiveSheetPresented) {
      TaskMetadataArchiveSheet(initialMode: taskArchiveInitialMode)
    }
  }

  private func backupMetadataSummary(_ metadata: BackupMetadataRecord) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(
        L10n.format(
          "Last backup: %@ (%@)",
          Formatters.absoluteDate(metadata.capturedAt.timeIntervalSince1970),
          Formatters.bytes(metadata.byteSize)
        )
      )
      .font(.caption)

      Text(
        L10n.format(
          "Contains %lld server(s), %lld H&R override(s), %lld RSS feed(s), %lld rule(s), "
            + "%lld push channel(s).",
          Int64(metadata.recordCounts.serverProfiles),
          Int64(metadata.recordCounts.trackerOverrides),
          Int64(metadata.recordCounts.rssFeeds),
          Int64(metadata.recordCounts.rssRules),
          Int64(metadata.recordCounts.pushChannels)
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)

      if let verifiedAt = metadata.lastVerifiedAt {
        Text(
          metadata.lastVerificationSucceeded
            ? L10n.format(
              "Last verified offline: %@",
              Formatters.absoluteDate(verifiedAt.timeIntervalSince1970)
            )
            : L10n.format(
              "Last verification failed: %@",
              Formatters.absoluteDate(verifiedAt.timeIntervalSince1970)
            )
        )
        .font(.caption2)
        .foregroundStyle(metadata.lastVerificationSucceeded ? Color.green : Color.orange)
      }
    }
  }

  private var postRestoreHoldBanner: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label(
        L10n.string("Post-restore safety hold active"),
        systemImage: "hand.raised.fill"
      )
      .font(.caption.weight(.semibold))
      .foregroundStyle(.orange)

      Text(
        L10n.string(
          "Connections, RSS polling, watch folder auto-add, and outgoing notifications stay paused "
            + "until you review and re-enable each category."
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)

      HStack(spacing: 8) {
        if !appState.restoreSafetyHold.heldProfileIDs.isEmpty
          || appState.restoreSafetyHold.holdAllAfterCorruptState
        {
          Button("Reconnect servers") {
            appState.releaseRestoredConnectionsHold()
          }
          .disabled(!appState.hasCompletedInitialRSSLoad)
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
        if !appState.releasableRestoredRSSFeedIDs.isEmpty {
          Button("Enable RSS polling") {
            appState.releaseAllRestoredRSSFeedsHold()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
        if appState.restoreSafetyHold.holdWatchFolder {
          Button("Review existing files") {
            watchedFiles = appState.listExistingWatchedTorrentFiles()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .sheet(
            isPresented: Binding(
              get: { watchedFiles != nil }, set: { if !$0 { watchedFiles = nil } }
            )
          ) {
            VStack(alignment: .leading) {
              Text("Existing files stay in place. Only new files will be processed.")
              List(watchedFiles ?? [], id: \.self) { file in
                Text(verbatim: file.lastPathComponent)
              }
              HStack {
                Button("Cancel") { watchedFiles = nil }
                Button("Resume watch folder") {
                  watchedFiles = nil
                  appState.releaseRestoredWatchFolderHold()
                }
              }
            }
            .padding()
            .frame(width: 460, height: 300)
          }
        }
        if appState.restoreSafetyHold.holdOutgoingNotifications {
          Button("Enable notifications") {
            appState.releaseRestoredNotificationsHold()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
      }
      let pendingRSSCount = appState.restoreSafetyHold.pendingRSSFeedURLReentryIDs.count
      if pendingRSSCount > 0 {
        Text(
          L10n.format(
            "%lld RSS feed(s) remain paused until you re-enter the URL or inspect and confirm "
              + "the saved source in RSS Manager.",
            Int64(pendingRSSCount)
          )
        )
        .font(.caption2)
        .foregroundStyle(.orange)
      }
      if !appState.restoreSafetyHold.heldPushChannelIDs.isEmpty {
        Text(
          L10n.format(
            "%lld push channel(s) remain paused until you enter fresh secrets in Push & Webhooks.",
            Int64(appState.restoreSafetyHold.heldPushChannelIDs.count)
          )
        )
        .font(.caption2)
        .foregroundStyle(.orange)
      }
    }
    .padding(10)
    .background(Color.orange.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private func saveEncryptedCopyWithPanel() {
    copyFeedbackMessage = nil
    copyWarnings = []
    copyErrorMessage = nil

    let panel = NSSavePanel()
    panel.allowedContentTypes = [
      UTType(filenameExtension: SettingsBackupStorage.archiveExtension) ?? .data
    ]
    panel.nameFieldStringValue = "PurePT-Settings.\(SettingsBackupStorage.archiveExtension)"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let destinationURL = panel.url else {
      return
    }

    switch appState.saveEncryptedBackupCopy(to: destinationURL, overwrite: false) {
    case .success(let result):
      copyWarnings = result.warnings
      copyFeedbackMessage = L10n.format(
        "Verified encrypted copy saved to %@ (%@).",
        result.destinationURL.lastPathComponent,
        Formatters.bytes(result.byteSize)
      )
    case .failure(let error):
      copyErrorMessage = error.errorDescription ?? error.localizedDescription
    }
  }

  private func warningDescription(_ warning: BackupCopyDestinationWarning) -> String {
    switch warning {
    case .sameVolumeAsLocalBackup:
      return L10n.string(
        "Warning: This copy is on the same disk as the local backup and will not protect against "
          + "disk failure."
      )
    case .cloudSyncedLocation(let provider):
      return L10n.format(
        "Warning: %@ folder detected. Saving locally does not confirm cloud upload succeeded.",
        provider
      )
    case .uncertainProtection:
      return L10n.string("Warning: Storage volume protection could not be verified.")
    }
  }
}
