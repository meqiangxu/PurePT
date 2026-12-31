import PurePTCore
import SwiftUI

/// Per-server remote directory presets management screen (Pro feature).
struct ServerDirectoryPresetsView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let serverID: UUID
  let model: MobileShellModel

  @State private var newPresetPath: String = ""
  @State private var editingTarget: EditingPreset?
  @State private var errorMessage: String?

  private struct EditingPreset: Identifiable {
    let originalPath: String
    var id: String { originalPath }
  }

  private var serverState: SavedServerState? {
    model.savedServers.first { $0.id == serverID }
  }

  private var presets: [String] {
    serverState?.profile.downloadDirPresets ?? []
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          HStack(spacing: 8) {
            TextField(L10n.string("/downloads/movies"), text: $newPresetPath)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .font(.callout.monospaced())
            Button(L10n.string("Add")) {
              addPreset()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }

          if let errorMessage {
            Label(
              DirectoryPresetDraft.display(errorMessage, servers: model.savedServers),
              systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
          }
        } header: {
          Text(L10n.string("Add Directory Preset"))
        } footer: {
          Text(
            L10n.string(
              "Use absolute remote paths (POSIX, Windows drive, or UNC). Parent traversal ('..') "
                + "is rejected."
            )
          )
        }

        Section {
          if presets.isEmpty {
            Text(L10n.string("No saved directory presets for this server yet."))
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            ForEach(presets, id: \.self) { path in
              let display = DirectoryPresetDraft.display(path, servers: model.savedServers)
              HStack {
                Text(display)
                  .font(.callout.monospaced())
                  .lineLimit(2)
                  .textSelection(.enabled)
                Spacer()
                Button {
                  errorMessage = nil
                  editingTarget = EditingPreset(originalPath: path)
                } label: {
                  Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L10n.string("Edit Preset"))
              }
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                  deletePreset(path)
                } label: {
                  Label(L10n.string("Delete"), systemImage: "trash")
                }
              }
            }
          }
        } header: {
          Text(serverState?.redactedName ?? L10n.string("Presets"))
        }
      }
      .navigationTitle(L10n.string("Directory Presets"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Done")) {
            dismiss()
          }
        }
      }
      .sheet(item: $editingTarget) { target in
        EditDirectoryPresetSheet(
          draft: DirectoryPresetDraft(path: target.originalPath, servers: model.savedServers),
          onSave: { updatedPath in
            do {
              try model.editDirectoryPreset(
                oldPath: target.originalPath,
                to: updatedPath,
                for: serverID
              )
              errorMessage = nil
              return nil
            } catch {
              let detail =
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
              return DirectoryPresetDraft.display(detail, servers: model.savedServers)
            }
          }
        )
      }
    }
  }

  private func addPreset() {
    do {
      try model.addDirectoryPreset(newPresetPath, to: serverID)
      newPresetPath = ""
      errorMessage = nil
    } catch {
      errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }

  private func deletePreset(_ path: String) {
    do {
      try model.deleteDirectoryPreset(path, from: serverID)
      errorMessage = nil
    } catch {
      errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }
}

private struct EditDirectoryPresetSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let onSave: (String) -> String?

  @State private var editedPath: DirectoryPresetDraft
  @State private var validationError: String?

  init(draft: DirectoryPresetDraft, onSave: @escaping (String) -> String?) {
    self.onSave = onSave
    self._editedPath = State(initialValue: draft)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section(L10n.string("Remote Directory Path")) {
          TextField(
            editedPath.maskedPlaceholder ?? L10n.string("/downloads/movies"), text: $editedPath.text
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.callout.monospaced())
          if let validationError {
            Label(validationError, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .navigationTitle(L10n.string("Edit Preset"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) {
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.string("Save")) {
            if let error = onSave(editedPath.path) {
              validationError = error
            } else {
              dismiss()
            }
          }
          .disabled(editedPath.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
  }
}
