import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsBackupSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var password = ""
  @State private var confirmPassword = ""
  @State private var isCreating = false
  @State private var errorMessage: String?
  @State private var createdRecord: BackupMetadataRecord?
  @State private var copyStatusMessage: String?
  @State private var copyWarnings: [BackupCopyDestinationWarning] = []

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Image(systemName: "lock.doc.fill")
          .font(.title2)
          .foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 2) {
          Text("Back Up Settings Offline")
            .font(.headline)
          Text("AES-256-GCM encrypted archive stored privately on this Mac.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
      }

      Text(
        L10n.string(
          "PurePT cannot reset or recover a lost backup password. Server passwords, RSS feed URLs, "
            + "and push secrets are excluded from backups and must be re-entered on restore."
        )
      )
      .font(.caption)
      .foregroundStyle(.orange)
      .padding(10)
      .background(Color.orange.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 8))

      if let createdRecord {
        VStack(alignment: .leading, spacing: 6) {
          Label(
            L10n.string("Backup created and verified offline"),
            systemImage: "checkmark.circle.fill"
          )
          .foregroundStyle(.green)
          .font(.subheadline.weight(.semibold))

          Text(
            L10n.format(
              "Size: %@ • %lld server(s), %lld RSS feed(s), %lld H&R override(s).",
              Formatters.bytes(createdRecord.byteSize),
              Int64(createdRecord.recordCounts.serverProfiles),
              Int64(createdRecord.recordCounts.rssFeeds),
              Int64(createdRecord.recordCounts.trackerOverrides)
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          if let copyStatusMessage {
            Text(copyStatusMessage)
              .font(.caption)
              .foregroundStyle(.green)
          }
          ForEach(Array(copyWarnings.enumerated()), id: \.offset) { _, warning in
            if case .cloudSyncedLocation(let provider) = warning {
              Text(
                L10n.format(
                  "Warning: %@ folder detected. Local write does not confirm cloud upload.",
                  provider
                )
              )
              .font(.caption2)
              .foregroundStyle(.orange)
            } else if case .sameVolumeAsLocalBackup = warning {
              Text(L10n.string("Warning: Same disk as local backup."))
                .font(.caption2)
                .foregroundStyle(.orange)
            }
          }
        }
      } else {
        VStack(alignment: .leading, spacing: 10) {
          SecureField("Backup password", text: $password)
            .textFieldStyle(.roundedBorder)
          SecureField("Confirm backup password", text: $confirmPassword)
            .textFieldStyle(.roundedBorder)
        }
      }

      if let errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
      }

      HStack {
        Button("Close") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Spacer()

        if createdRecord != nil {
          Button("Save encrypted copy…") {
            saveCopy()
          }
          .buttonStyle(.borderedProminent)
        } else {
          Button {
            Task { await createBackup() }
          } label: {
            if isCreating {
              ProgressView()
                .controlSize(.small)
            } else {
              Text("Create & Verify Backup")
            }
          }
          .buttonStyle(.borderedProminent)
          .disabled(isCreating || password.isEmpty || confirmPassword.isEmpty)
        }
      }
    }
    .padding(20)
    .frame(width: 460)
  }

  private func createBackup() async {
    errorMessage = nil
    guard !password.isEmpty else {
      errorMessage = SettingsBackupError.emptyPassword.errorDescription
      return
    }
    guard password == confirmPassword else {
      errorMessage = SettingsBackupError.passwordMismatch.errorDescription
      return
    }
    isCreating = true
    defer { isCreating = false }

    switch await appState.createSettingsBackup(password: password) {
    case .success(let record):
      createdRecord = record
      password = ""
      confirmPassword = ""
    case .failure(let error):
      errorMessage = error.errorDescription ?? error.localizedDescription
    }
  }

  private func saveCopy() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [
      UTType(filenameExtension: SettingsBackupStorage.archiveExtension) ?? .data
    ]
    panel.nameFieldStringValue = "PurePT-Settings.\(SettingsBackupStorage.archiveExtension)"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

    switch appState.saveEncryptedBackupCopy(to: destinationURL, overwrite: false) {
    case .success(let result):
      copyWarnings = result.warnings
      copyStatusMessage = L10n.format(
        "Encrypted copy verified at %@.",
        result.destinationURL.lastPathComponent
      )
    case .failure(let error):
      errorMessage = error.errorDescription ?? error.localizedDescription
    }
  }
}
