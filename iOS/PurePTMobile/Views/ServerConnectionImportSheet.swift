import PurePTCore
import SwiftUI
import UIKit

/// Sheet for importing non-secret server connection metadata from macOS PurePT JSON.
struct ServerConnectionImportSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  @State private var jsonText = ""
  @State private var preview: ServerConnectionImportPreview?
  @State private var clipboardMessage: String?

  let existingProfiles: [ServerProfile]
  let onSelectCandidate: (ServerConnectionCandidate) -> Void

  var body: some View {
    NavigationStack {
      Form {
        inputSection
        if let preview {
          resultsSection(preview)
        }
      }
      .navigationTitle(L10n.string("Import from Mac"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) {
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.string("Preview")) {
            runPreview()
          }
          .disabled(jsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
  }

  private var inputSection: some View {
    Section {
      TextEditor(
        text: Binding(
          get: { jsonText },
          set: { newValue in
            if newValue != jsonText {
              jsonText = newValue
              preview = nil
              clipboardMessage = nil
            }
          }
        )
      )
      .font(.caption.monospaced())
      .frame(minHeight: 140)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()

      Button {
        guard let clipboard = UIPasteboard.general.string,
          !clipboard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
          clipboardMessage = L10n.string(
            "Clipboard is empty. Copy a connection list JSON first."
          )
          return
        }
        clipboardMessage = nil
        jsonText = clipboard
        runPreview()
      } label: {
        Label(L10n.string("Paste & Preview"), systemImage: "doc.on.clipboard")
      }

      if let clipboardMessage {
        Label(clipboardMessage, systemImage: "info.circle")
          .font(.caption)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }
    } header: {
      Text(L10n.string("Connection List JSON"))
    } footer: {
      Text(
        L10n.string(
          "Only server name, engine, host, port, path, and HTTPS are imported. "
            + "Passwords are never included and stay in this device’s Keychain."
        )
      )
    }
  }

  @ViewBuilder
  private func resultsSection(_ preview: ServerConnectionImportPreview) -> some View {
    let candidates = preview.rows.compactMap { $0.candidate }

    if !preview.globalErrors.isEmpty {
      Section(L10n.string("Import Errors")) {
        ForEach(preview.globalErrors) { error in
          Label(error.message, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }

    if preview.globalErrors.isEmpty && !candidates.isEmpty {
      Section(L10n.string("Select a Server")) {
        ForEach(Array(candidates.enumerated()), id: \.offset) { _, candidate in
          Button {
            onSelectCandidate(candidate)
            dismiss()
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(candidate.name)
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(.primary)
                Spacer()
                Text(candidate.engine.displayName)
                  .font(.caption2.weight(.semibold))
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Color.secondary.opacity(0.15), in: Capsule())
                  .foregroundStyle(.secondary)
              }
              Text(candidate.redactedEndpoint)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
          }
        }
      }
    }

    let invalidRows = preview.rows.filter { $0.candidate == nil && !$0.errors.isEmpty }
    if !invalidRows.isEmpty {
      Section(L10n.string("Skipped Entries")) {
        ForEach(invalidRows) { row in
          VStack(alignment: .leading, spacing: 2) {
            Text(row.displayName)
              .font(.caption.weight(.semibold))
            ForEach(row.errors) { error in
              Text(error.message)
                .font(.caption2)
                .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      }
    }

    if preview.globalErrors.isEmpty && candidates.isEmpty && invalidRows.isEmpty {
      Section(L10n.string("Preview")) {
        Text(L10n.string("No servers found in this connection list."))
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func runPreview() {
    preview = ServerConnectionListImporter.preview(
      jsonText: jsonText,
      existingProfiles: existingProfiles
    )
  }
}
