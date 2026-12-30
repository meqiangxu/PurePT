import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsRestoreSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  let isFromOnboarding: Bool
  var allowUnreadableTrackerProfilesRecovery: Bool = false

  @State private var selectedURL: URL?
  @State private var password = ""
  @State private var isLoadingPreview = false
  @State private var isCommitting = false
  @State private var errorMessage: String?
  @State private var preview: SettingsRestorePreview?
  @State private var conflictChoices: [String: RestoreConflictChoice] = [:]
  @State private var acknowledgedWeakeningIDs: Set<String> = []
  @State private var commitResult: RestoreCommitResult?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Image(systemName: "arrow.counterclockwise.circle.fill")
          .font(.title2)
          .foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 2) {
          Text("Restore Settings Offline")
            .font(.headline)
          Text(
            "Preview changes first. Restored servers, RSS, watch folder, and alerts start paused."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
      }

      if allowUnreadableTrackerProfilesRecovery {
        Label(
          L10n.string(
            "Recovery mode: unreadable saved tracker profiles will be preserved before restoring "
              + "a backup that contains tracker profiles."
          ),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      }

      if let commitResult {
        ScrollView { committedSummaryView(commitResult) }.frame(maxHeight: 340)
      } else if let preview {
        previewContentView(preview)
      } else {
        selectArchiveView.disabled(isLoadingPreview)
      }

      if let errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
      }

      HStack {
        Button(commitResult == nil ? "Cancel" : "Done") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Spacer()

        if commitResult == nil {
          if preview == nil {
            Button {
              Task { await loadPreview() }
            } label: {
              if isLoadingPreview {
                ProgressView()
                  .controlSize(.small)
              } else {
                Text("Preview Restore")
              }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isLoadingPreview || selectedURL == nil || password.isEmpty)
          } else {
            Button("Restore Now") {
              Task { await commitRestore() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isCommitting || !canCommit)
          }
        }
      }
    }
    .padding(20)
    .frame(width: 560)
    .onAppear {
      if selectedURL == nil {
        selectedURL = appState.backupStorage.activeArchiveURL()
      }
    }
  }

  private var selectArchiveView: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(selectedURL?.lastPathComponent ?? L10n.string("No backup file selected"))
          .font(.caption.monospaced())
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer()
        Button("Choose File…") {
          chooseArchiveFile()
        }
        .controlSize(.small)
      }
      SecureField("Backup password", text: $password)
        .textFieldStyle(.roundedBorder)
    }
  }

  private func previewContentView(_ preview: SettingsRestorePreview) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if !preview.applicableWarnings(for: conflictChoices).isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            Text("Safety Weakening Warnings")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
            ForEach(preview.applicableWarnings(for: conflictChoices)) { warning in
              Toggle(
                isOn: Binding(
                  get: { acknowledgedWeakeningIDs.contains(warning.id) },
                  set: { checked in
                    if checked {
                      acknowledgedWeakeningIDs.insert(warning.id)
                    } else {
                      acknowledgedWeakeningIDs.remove(warning.id)
                    }
                  }
                )
              ) {
                VStack(alignment: .leading, spacing: 1) {
                  Text(warning.title)
                    .font(.caption.weight(.medium))
                  Text(warning.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
              }
            }
          }
          .padding(8)
          .background(Color.orange.opacity(0.08))
          .clipShape(RoundedRectangle(cornerRadius: 8))
        }

        if !preview.folderWarnings.isEmpty {
          VStack(alignment: .leading, spacing: 4) {
            Text("Folder & Mount Review")
              .font(.caption.weight(.semibold))
            ForEach(preview.folderWarnings) { warning in
              Text("\(warning.sourceLabel): \(warning.path)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }
          }
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("Changes to Apply")
            .font(.caption.weight(.semibold))
          ForEach(preview.diffItems) { item in
            HStack(alignment: .top, spacing: 8) {
              statusBadge(item.status)
              VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                  .font(.caption.weight(.medium))
                if !item.detail.isEmpty {
                  Text(item.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
              }
              Spacer()
              if item.status == .conflicting {
                Picker(
                  "",
                  selection: Binding(
                    get: { conflictChoices[item.id] },
                    set: { conflictChoices[item.id] = $0 }
                  )
                ) {
                  Text(L10n.string("Choose...")).tag(Optional<RestoreConflictChoice>.none)
                  ForEach(item.availableChoices, id: \.self) { choice in
                    Text(choiceLabel(choice)).tag(Optional(choice))
                  }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 150)
              }
            }
          }
        }

        credentialList(
          Self.previewCredentialsRequiringReentry(
            in: preview, conflictChoices: conflictChoices
          )
        )
      }
    }
    .frame(maxHeight: 340)
  }

  static func previewCredentialsRequiringReentry(
    in preview: SettingsRestorePreview,
    conflictChoices: [String: RestoreConflictChoice]
  ) -> [CredentialReentryItem] {
    func needsImport(_ id: String) -> Bool {
      guard let item = preview.diffItems.first(where: { $0.id == id }) else { return false }
      return item.status == .new
        || (item.status == .conflicting && conflictChoices[id] != .keepLocal)
    }

    var items: [CredentialReentryItem] = []
    var seenIDs = Set<String>()
    for item in preview.credentialsRequiringReentry {
      switch item.kind {
      case .serverPassword:
        if needsImport("profile:\(item.targetID.uuidString)"), seenIDs.insert(item.id).inserted {
          items.append(item)
        }
      case .rssFeedURL:
        if needsImport("rss:\(item.targetID.uuidString)"), seenIDs.insert(item.id).inserted {
          items.append(item)
        }
      case .pushChannelSecret:
        continue
      }
    }

    if needsImport("pushNotifications") {
      let liveChannelsByID = Dictionary(
        preview.liveSnapshot.pushNotifications.channels.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
      )
      let secretChannelSet = Set(preview.payload.pushNotifications.channelIDsRequiringSecrets)
      let reentryPushChannelIDs = Set(
        preview.credentialsRequiringReentry
          .filter { $0.kind == .pushChannelSecret }
          .map(\.targetID)
      )
      for channel in preview.payload.pushNotifications.channels
      where liveChannelsByID[channel.id] != channel
        || secretChannelSet.contains(channel.id)
        || reentryPushChannelIDs.contains(channel.id)
      {
        let entry = CredentialReentryItem(
          kind: .pushChannelSecret,
          targetID: channel.id,
          displayName: channel.name
        )
        if seenIDs.insert(entry.id).inserted {
          items.append(entry)
        }
      }
    }

    return items
  }

  @ViewBuilder private func credentialList(_ items: [CredentialReentryItem]) -> some View {
    if !items.isEmpty {
      VStack(alignment: .leading) {
        Text(
          L10n.format("%lld credential(s) must be re-entered after restore.", Int64(items.count)))
        ForEach(items) { item in
          Text(verbatim: "\(credentialLabel(item.kind)) · \(item.displayName)")
        }
      }
      .font(.caption)
    }
  }

  private func credentialLabel(_ kind: CredentialReentryItem.Kind) -> String {
    switch kind {
    case .serverPassword: return L10n.string("Server credentials and RPC query")
    case .rssFeedURL: return L10n.string("RSS Feed URL (stored in Keychain)")
    case .pushChannelSecret: return L10n.string("Push & Webhooks")
    }
  }

  private func committedSummaryView(_ result: RestoreCommitResult) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(L10n.string("Settings restored safely"), systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
        .font(.subheadline.weight(.semibold))
      Text(
        L10n.format(
          "Restored %lld server profile(s) and %lld RSS feed(s). Connections, RSS polling, watch "
            + "folder, and notifications remain paused until reviewed.",
          Int64(result.profileCount),
          Int64(result.rssFeedCount)
        )
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      credentialList(result.safetyHoldState.credentialsRequiringReentry)
    }
    .padding(10)
    .background(Color.green.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }

  private var canCommit: Bool {
    guard let preview else { return false }
    let conflictsResolved = preview.diffItems.allSatisfy {
      $0.status != .conflicting || conflictChoices[$0.id] != nil
    }
    let weakeningsAcked = preview.applicableWarnings(for: conflictChoices).allSatisfy {
      acknowledgedWeakeningIDs.contains($0.id)
    }
    return conflictsResolved && weakeningsAcked
  }

  private func statusBadge(_ status: RestoreDiffStatus) -> some View {
    let label: String
    let color: Color
    switch status {
    case .new:
      label = L10n.string("New")
      color = .blue
    case .matched:
      label = L10n.string("Matched")
      color = .green
    case .conflicting:
      label = L10n.string("Conflict")
      color = .orange
    case .unsupported:
      label = L10n.string("Unsupported")
      color = .secondary
    }
    return Text(label)
      .font(.caption2.weight(.semibold))
      .foregroundStyle(color)
      .frame(width: 72, alignment: .leading)
  }

  private func choiceLabel(_ choice: RestoreConflictChoice) -> String {
    switch choice {
    case .keepLocal:
      return L10n.string("Keep Local")
    case .useBackup:
      return L10n.string("Use Backup")
    case .keepBothRemapped:
      return L10n.string("Keep Both")
    }
  }

  private func chooseArchiveFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [
      UTType(filenameExtension: SettingsBackupStorage.archiveExtension) ?? .data
    ]
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
      selectedURL = url
      errorMessage = nil
    }
  }

  private func loadPreview() async {
    guard let url = selectedURL else { return }
    errorMessage = nil
    isLoadingPreview = true
    defer { isLoadingPreview = false }

    switch await appState.previewSettingsRestore(
      at: url,
      password: password,
      allowUnreadableTrackerProfilesRecovery: allowUnreadableTrackerProfilesRecovery
    ) {
    case .success(let loaded):
      preview = loaded
      conflictChoices = [:]
      acknowledgedWeakeningIDs = []
      password = ""
    case .failure(let error):
      errorMessage = error.errorDescription ?? error.localizedDescription
    }
  }

  private func commitRestore() async {
    guard let preview else { return }
    errorMessage = nil
    isCommitting = true
    defer { isCommitting = false }

    switch await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: conflictChoices,
      acknowledgedWeakeningIDs: acknowledgedWeakeningIDs,
      fromOnboarding: isFromOnboarding
    ) {
    case .success(let result):
      commitResult = result
    case .failure(let error):
      errorMessage = error.errorDescription ?? error.localizedDescription
    }
  }
}
