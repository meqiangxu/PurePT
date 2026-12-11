import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AddTorrentSheet: View {
  enum SourceMode: String, CaseIterable, Identifiable {
    case torrentFile = ".torrent File"
    case magnetOrURL = "Magnet / URL"

    var id: String { rawValue }
  }

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var mode: SourceMode = .torrentFile
  @State private var parsedMetadata: TorrentFileMetadata?
  @State private var magnetInput: String = ""
  @State private var downloadDir: String = ""
  @State private var startPaused: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var isDropTargeted: Bool = false
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      // Header
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Add Torrent")
            .font(.title3.weight(.semibold))
          let profile = appState.selectedProfile
          Text("Target server: \(profile.name) (\(profile.displayAddress))")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Picker("Source", selection: $mode) {
          ForEach(SourceMode.allCases) { item in
            Text(item.rawValue).tag(item)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 220)
      }

      // Source content
      if mode == .torrentFile {
        torrentFileSection
      } else {
        magnetSection
      }

      Divider()

      // Download directory & presets
      downloadDirSection

      Toggle("Add in paused state (verify settings before announcing)", isOn: $startPaused)
        .font(.callout)

      if let errorMessage {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
          Text(errorMessage)
            .font(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
      }

      HStack {
        Spacer()
        Button("Cancel", role: .cancel) {
          clearPendingAndDismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button {
          Task { await submit() }
        } label: {
          if isSubmitting {
            ProgressView()
              .controlSize(.small)
              .frame(width: 70)
          } else {
            Text("Add Torrent")
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSubmit || isSubmitting)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 520)
    .onAppear {
      initializeFromPendingState()
    }
    .onChange(of: appState.pendingTorrentFileURL) { _, newURL in
      if let newURL {
        mode = .torrentFile
        loadTorrentFile(url: newURL)
      }
    }
  }

  private var torrentFileSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let meta = parsedMetadata {
        VStack(alignment: .leading, spacing: 8) {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: "doc.fill")
              .font(.system(size: 24))
              .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 3) {
              Text(meta.name)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(2)

              HStack(spacing: 10) {
                Text(Formatters.bytes(meta.totalSize))
                  .monospacedDigit()
                Text("·")
                Text("\(meta.fileCount) \(meta.fileCount == 1 ? "file" : "files")")
                  .monospacedDigit()

                if let host = meta.trackerHost {
                  Text("·")
                  Text(host)
                }
              }
              .font(.caption)
              .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 4) {
              Image(systemName: meta.isPrivate ? "lock.fill" : "globe")
                .font(.system(size: 9.5))
              Text(meta.isPrivate ? "Private" : "Public")
                .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
              Capsule().fill(
                meta.isPrivate ? Color.green.opacity(0.14) : Color.secondary.opacity(0.12))
            )
            .foregroundStyle(meta.isPrivate ? Color.green : Color.secondary)
          }

          HStack {
            if let path = meta.sourceURL?.lastPathComponent {
              Text(path)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
            Spacer()
            Button("Choose Another...") {
              chooseTorrentFile()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
        .padding(12)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
        )
      } else {
        VStack(spacing: 10) {
          Image(systemName: "arrow.down.doc")
            .font(.system(size: 28, weight: .light))
            .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)

          Text("Drop a .torrent file here or browse from disk")
            .font(.callout.weight(.medium))

          Button("Choose .torrent File...") {
            chooseTorrentFile()
          }
          .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isDropTargeted ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.03))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(
              isDropTargeted ? Color.accentColor : Color.primary.opacity(0.15),
              style: StrokeStyle(lineWidth: 1.25, dash: [6, 4])
            )
        )
      }
    }
    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
      handleLocalFileDrop(providers: providers)
    }
  }

  private var magnetSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Magnet link or .torrent URL")
          .font(.caption.weight(.medium))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          if let pasted = NSPasteboard.general.string(forType: .string) {
            magnetInput = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
            errorMessage = nil
          }
        } label: {
          Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      TextEditor(text: $magnetInput)
        .font(.system(size: 12, design: .monospaced))
        .frame(height: 84)
        .padding(6)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.75)
        )
    }
  }

  private var downloadDirSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Download Directory")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        let trimmed = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !appState.downloadDirPresetsForActiveServer.contains(trimmed) {
          Button {
            appState.addDownloadDirPreset(trimmed)
          } label: {
            Label("Save Preset", systemImage: "bookmark.fill")
              .font(.caption2)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
      }

      HStack(spacing: 8) {
        TextField("Daemon default directory", text: $downloadDir)
          .textFieldStyle(.roundedBorder)
          .font(.system(size: 12.5, design: .monospaced))

        if appState.selectedProfile.isLocal {
          Button("Browse...") {
            chooseDownloadDirectory()
          }
          .buttonStyle(.bordered)
        }
      }

      let presets = appState.downloadDirPresetsForActiveServer
      if !presets.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(presets, id: \.self) { preset in
              let isSelected = downloadDir == preset
              Button {
                downloadDir = preset
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: "folder")
                    .font(.system(size: 10))
                  Text(shortPresetLabel(preset))
                    .font(.caption)
                    .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                  Capsule()
                    .fill(
                      isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .overlay(
                  Capsule()
                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 0.75)
                )
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
              }
              .buttonStyle(.plain)
              .help(preset)
            }
          }
        }
      }
    }
  }

  private var canSubmit: Bool {
    switch mode {
    case .torrentFile:
      return parsedMetadata != nil
    case .magnetOrURL:
      return !magnetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  private func initializeFromPendingState() {
    if downloadDir.isEmpty {
      downloadDir =
        appState.sessionConfig?.downloadDir
        ?? appState.selectedProfile.downloadDirPresets.first
        ?? ""
    }

    if let pendingFile = appState.pendingTorrentFileURL {
      mode = .torrentFile
      loadTorrentFile(url: pendingFile)
    } else if let pendingMagnet = appState.pendingMagnetURL, !pendingMagnet.isEmpty {
      mode = .magnetOrURL
      magnetInput = pendingMagnet
    } else if let clipboard = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(
      in: .whitespacesAndNewlines),
      clipboard.lowercased().hasPrefix("magnet:?")
    {
      magnetInput = clipboard
    }
  }

  private func chooseTorrentFile() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Select Torrent"
    if let torrentType = UTType(filenameExtension: "torrent") {
      panel.allowedContentTypes = [torrentType]
    }

    if panel.runModal() == .OK, let url = panel.url {
      loadTorrentFile(url: url)
    }
  }

  private func chooseDownloadDirectory() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = "Choose Folder"
    if !downloadDir.isEmpty {
      panel.directoryURL = URL(fileURLWithPath: downloadDir)
    }

    if panel.runModal() == .OK, let url = panel.url {
      downloadDir = url.path
    }
  }

  private func loadTorrentFile(url: URL) {
    errorMessage = nil
    do {
      parsedMetadata = try TorrentFileParser.parse(url: url)
    } catch {
      parsedMetadata = nil
      errorMessage = error.localizedDescription
    }
  }

  private func submit() async {
    errorMessage = nil
    isSubmitting = true
    defer { isSubmitting = false }

    let targetDir = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    let dirArg = targetDir.isEmpty ? nil : targetDir

    do {
      switch mode {
      case .torrentFile:
        guard let meta = parsedMetadata else { return }
        _ = try await appState.addTorrent(
          metainfoBase64: meta.metainfoBase64,
          downloadDir: dirArg,
          paused: startPaused
        )
      case .magnetOrURL:
        let input = magnetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        _ = try await appState.addTorrent(
          filenameOrMagnet: input,
          downloadDir: dirArg,
          paused: startPaused
        )
      }
      clearPendingAndDismiss()
    } catch {
      errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }

  private func clearPendingAndDismiss() {
    appState.pendingTorrentFileURL = nil
    appState.pendingMagnetURL = nil
    dismiss()
  }

  private func shortPresetLabel(_ path: String) -> String {
    let components = URL(fileURLWithPath: path).pathComponents.filter { $0 != "/" }
    if components.count >= 2 {
      return components.suffix(2).joined(separator: "/")
    }
    return components.last ?? path
  }

  private func handleLocalFileDrop(providers: [NSItemProvider]) -> Bool {
    let matching = providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
    guard let provider = matching.first else { return false }

    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
      let url: URL?
      if let data = item as? Data {
        url = URL(dataRepresentation: data, relativeTo: nil)
      } else if let directURL = item as? URL {
        url = directURL
      } else {
        url = nil
      }
      guard let url, url.pathExtension.lowercased() == "torrent" else { return }
      Task { @MainActor in
        loadTorrentFile(url: url)
      }
    }
    return true
  }
}
