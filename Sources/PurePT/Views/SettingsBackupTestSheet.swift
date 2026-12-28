import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsBackupTestSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var selectedURL: URL?
  @State private var password = ""
  @State private var isTesting = false
  @State private var errorMessage: String?
  @State private var report: BackupVerificationReport?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Image(systemName: "checkmark.shield.fill")
          .font(.title2)
          .foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 2) {
          Text("Test Backup Offline")
            .font(.headline)
          Text(
            "Verifies readability and runs an isolated rehearsal without modifying live settings."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
      }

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
        .disabled(isTesting)
      }

      SecureField("Backup password", text: $password)
        .textFieldStyle(.roundedBorder)

      if let report {
        VStack(alignment: .leading, spacing: 4) {
          Label(
            L10n.string("Archive readable and isolated rehearsal passed"),
            systemImage: "checkmark.circle.fill"
          )
          .foregroundStyle(.green)
          .font(.subheadline.weight(.semibold))

          Text(
            L10n.format(
              "Format v%lld • Schema v%lld • App %@",
              Int64(report.formatVersion),
              Int64(report.schemaVersion),
              report.appVersion
            )
          )
          .font(.caption)

          Text(
            L10n.format(
              "%lld server(s), %lld H&R override(s), %lld RSS feed(s), %lld rule(s), "
                + "%lld push channel(s).",
              Int64(report.recordCounts.serverProfiles),
              Int64(report.recordCounts.trackerOverrides),
              Int64(report.recordCounts.rssFeeds),
              Int64(report.recordCounts.rssRules),
              Int64(report.recordCounts.pushChannels)
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          Text(
            L10n.string("No live settings, Keychain items, or servers were changed.")
          )
          .font(.caption2)
          .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.green.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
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

        Button {
          Task { await runTest() }
        } label: {
          if isTesting {
            ProgressView()
              .controlSize(.small)
          } else {
            Text("Run Offline Test")
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(isTesting || selectedURL == nil || password.isEmpty)
      }
    }
    .padding(20)
    .frame(width: 460)
    .onAppear {
      if selectedURL == nil {
        selectedURL = appState.backupStorage.activeArchiveURL()
      }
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
      report = nil
      errorMessage = nil
    }
  }

  private func runTest() async {
    guard let url = selectedURL else { return }
    errorMessage = nil
    report = nil
    isTesting = true
    defer { isTesting = false }

    switch await appState.testSettingsBackup(at: url, password: password) {
    case .success(let verified):
      report = verified
      password = ""
    case .failure(let error):
      errorMessage = error.errorDescription ?? error.localizedDescription
    }
  }
}
