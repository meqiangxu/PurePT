import PurePTCore
import SwiftUI

/// Reusable single-server connection editor backed by `ServerEndpointDraft`.
struct SingleServerEditorFields: View {
  @Binding var draft: ServerEndpointDraft
  @Binding var newPresetPath: String
  @Binding var downloadDirPresets: [String]
  var presetError: Binding<String?>?
  var showPresetEditor: Bool = true
  @State private var localPresetError: String?

  private var activePresetError: String? {
    presetError?.wrappedValue ?? localPresetError
  }

  private var validationError: ServerEndpointValidationError? {
    let trimmedHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedPort = draft.portText.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedHost.isEmpty && !trimmedPort.isEmpty && Int(trimmedPort) != nil {
      return nil
    }
    do {
      _ = try draft.normalized()
      return nil
    } catch let error as ServerEndpointValidationError {
      return error
    } catch {
      return .invalidEndpointURL
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
        GridRow {
          Text(L10n.string("Engine"))
            .font(.caption)
            .foregroundStyle(.secondary)
          Picker(
            L10n.string("Engine"),
            selection: Binding(
              get: { draft.engine },
              set: { draft.applyEngineChange($0) }
            )
          ) {
            ForEach(EngineKind.allCases) { engine in
              Text(engine.displayName).tag(engine)
            }
          }
          .labelsHidden()
        }

        GridRow {
          Text(L10n.string("Profile Name"))
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(L10n.string("Remote Seedbox"), text: $draft.name)
            .textFieldStyle(.roundedBorder)
        }

        GridRow {
          Text(L10n.string("Host"))
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack(spacing: 8) {
            TextField(
              L10n.string("192.168.1.100 or https://nas.example.com"),
              text: $draft.host
            )
            .textFieldStyle(.roundedBorder)
            .onChange(of: draft.host) { _, _ in
              _ = draft.ingestPastedURLIfNeeded()
            }
            Text(L10n.string("Port"))
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField(String(draft.engine.defaultPort), text: $draft.portText)
              .textFieldStyle(.roundedBorder)
              .frame(width: 72)
          }
        }

        GridRow {
          Text(
            draft.engine == .transmission
              ? L10n.string("RPC Path")
              : L10n.string("API Path")
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          HStack(spacing: 12) {
            TextField(draft.engine.defaultRPCPath, text: $draft.basePath)
              .textFieldStyle(.roundedBorder)
              .font(.system(size: 12, design: .monospaced))
            Toggle(
              L10n.string("Use HTTPS"),
              isOn: Binding(
                get: { draft.useHTTPS },
                set: { draft.applyHTTPSChange($0) }
              )
            )
            .toggleStyle(.checkbox)
          }
        }

        GridRow {
          Text(L10n.string("Username"))
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(L10n.string("Optional"), text: $draft.username)
            .textFieldStyle(.roundedBorder)
        }

        GridRow {
          Text(L10n.string("Password"))
            .font(.caption)
            .foregroundStyle(.secondary)
          SecureField(L10n.string("Stored securely in macOS Keychain"), text: $draft.password)
            .textFieldStyle(.roundedBorder)
        }
      }

      if let validationError {
        Label(
          validationError.errorDescription ?? L10n.string("Invalid connection settings."),
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption2)
        .foregroundStyle(.red)
      } else if let preview = draft.redactedEndpointPreview {
        HStack(spacing: 6) {
          Text(draft.endpointScope.displayLabel)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
          Text(preview)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }

      if showPresetEditor {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          Text(L10n.string("Download Directory Presets (Optional)"))
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

          HStack(spacing: 8) {
            TextField("/volume1/Media/Movies", text: $newPresetPath)
              .textFieldStyle(.roundedBorder)
              .font(.system(size: 12, design: .monospaced))
              .onChange(of: newPresetPath) { _, _ in
                setPresetError(nil)
              }
              .onSubmit {
                addPreset()
              }
            Button(L10n.string("Add")) {
              addPreset()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }

          if let activePresetError {
            Label(activePresetError, systemImage: "exclamationmark.triangle.fill")
              .font(.caption2)
              .foregroundStyle(.red)
          }

          if !downloadDirPresets.isEmpty {
            ForEach(downloadDirPresets, id: \.self) { preset in
              HStack {
                Text(preset)
                  .font(.caption.monospaced())
                  .lineLimit(1)
                  .truncationMode(.middle)
                Spacer()
                Button {
                  downloadDirPresets.removeAll { $0 == preset }
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.format("Remove preset %@", preset))
              }
            }
          }
        }
      }

      Label(
        L10n.string("Credentials are stored in macOS Keychain, never in UserDefaults."),
        systemImage: "key.fill"
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
  }

  @discardableResult
  static func appendValidatedPreset(
    _ rawPath: String,
    to presets: inout [String]
  ) -> Result<String, ServerConnectionListImporter.DirectoryPresetValidationError> {
    switch ServerConnectionListImporter.validateDirectoryPreset(rawPath) {
    case .success(let normalized):
      if !presets.contains(normalized) {
        presets.append(normalized)
      }
      return .success(normalized)
    case .failure(let error):
      return .failure(error)
    }
  }

  private func setPresetError(_ message: String?) {
    if let presetError {
      presetError.wrappedValue = message
    } else {
      localPresetError = message
    }
  }

  private func addPreset() {
    guard !newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    switch Self.appendValidatedPreset(newPresetPath, to: &downloadDirPresets) {
    case .success:
      newPresetPath = ""
      setPresetError(nil)
    case .failure(let error):
      setPresetError(
        error.errorDescription ?? L10n.string("Directory preset must be an absolute path.")
      )
    }
  }
}
