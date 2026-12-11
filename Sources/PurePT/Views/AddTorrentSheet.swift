import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AddTorrentSheet: View {
  enum SourceMode: String, CaseIterable, Identifiable {
    case torrentFile = ".torrent File"
    case magnetOrURL = "Magnet / URL"

    var id: String { rawValue }
  }

  private enum FreeSpaceProbeState: Equatable {
    case idle
    case checking
    case loaded(FreeSpaceResult)
    case unavailable(String)
  }

  private struct FreeSpaceQueryKey: Equatable {
    let profileID: UUID
    let isConnected: Bool
    let path: String
  }

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var mode: SourceMode = .torrentFile
  @State private var parsedMetadata: TorrentFileMetadata?
  @State private var magnetInput: String = ""
  @State private var downloadDir: String = ""
  @State private var labelsInput: String = ""
  @State private var startPaused: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var isDropTargeted: Bool = false
  @State private var errorMessage: String?
  @State private var freeSpaceState: FreeSpaceProbeState = .idle
  @State private var hasCompletedInitialSpaceProbe: Bool = false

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

      // Optional labels (Transmission RPC v16+)
      if appState.supportsLabels {
        labelsSection
      }

      Toggle("Add in paused state (verify settings before announcing)", isOn: $startPaused)
        .font(.callout)

      if let warning = insufficientSpaceWarning {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          VStack(alignment: .leading, spacing: 2) {
            Text("Insufficient Disk Space on Target Path")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
            Text(
              "This torrent requires \(Formatters.bytes(warning.required)), but only "
                + "\(Formatters.bytes(warning.available)) is available "
                + "(\(Formatters.bytes(warning.shortfall)) short). You can still add it paused "
                + "or for cross-seeding."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
          Spacer()
        }
        .padding(10)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.orange.opacity(0.11))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.3), lineWidth: 0.75)
        )
      }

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
    .task(id: freeSpaceQueryKey) {
      await queryFreeSpace(for: freeSpaceQueryKey)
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
      HStack(spacing: 8) {
        Text("Download Directory")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)

        Spacer()

        freeSpaceBadge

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

  private var labelsSection: some View {
    let parsedCurrent = Set(TorrentLabelUtility.parseInput(labelsInput).map { $0.lowercased() })
    let chips = TorrentLabelUtility.normalizeList(
      appState.knownLabels + TorrentLabelUtility.suggestedLabels
    )

    return VStack(alignment: .leading, spacing: 6) {
      Text("Labels (optional, comma-separated)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      TextField("e.g. Movies, Cross-Seed", text: $labelsInput)
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12))

      if !chips.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 5) {
            ForEach(chips, id: \.self) { label in
              let isIncluded = parsedCurrent.contains(label.lowercased())
              Button {
                toggleDraftLabel(label)
              } label: {
                HStack(spacing: 3) {
                  Image(systemName: isIncluded ? "checkmark" : "plus")
                    .font(.system(size: 9, weight: .bold))
                  Text(label)
                    .font(.caption2.weight(.medium))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                  Capsule().fill(
                    isIncluded ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .foregroundStyle(isIncluded ? Color.accentColor : .secondary)
              }
              .buttonStyle(.plain)
            }
          }
        }
      }
    }
  }

  private func toggleDraftLabel(_ label: String) {
    let current = TorrentLabelUtility.parseInput(labelsInput)
    let updated: [String]
    if current.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
      updated = TorrentLabelUtility.removing(label, from: current)
    } else {
      updated = TorrentLabelUtility.merging(existing: current, adding: [label])
    }
    labelsInput = updated.joined(separator: ", ")
  }

  private var canSubmit: Bool {
    switch mode {
    case .torrentFile:
      return parsedMetadata != nil
    case .magnetOrURL:
      return !magnetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  private var effectiveDownloadDir: String {
    let trimmed = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      return trimmed
    }
    return appState.sessionConfig?.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
      ?? ""
  }

  private var freeSpaceQueryKey: FreeSpaceQueryKey {
    FreeSpaceQueryKey(
      profileID: appState.selectedProfileID,
      isConnected: appState.connectionState.isConnected,
      path: effectiveDownloadDir
    )
  }

  private var insufficientSpaceWarning: (required: Int64, available: Int64, shortfall: Int64)? {
    guard mode == .torrentFile,
      let meta = parsedMetadata,
      meta.totalSize > 0,
      case .loaded(let space) = freeSpaceState,
      !space.hasSufficientSpace(for: meta.totalSize)
    else {
      return nil
    }
    return (
      required: meta.totalSize,
      available: space.sizeBytes,
      shortfall: space.shortfallBytes(for: meta.totalSize)
    )
  }

  @ViewBuilder
  private var freeSpaceBadge: some View {
    switch freeSpaceState {
    case .idle:
      EmptyView()
    case .checking:
      HStack(spacing: 4) {
        ProgressView()
          .controlSize(.mini)
        Text("Checking space…")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    case .loaded(let space):
      let isInsufficient = insufficientSpaceWarning != nil
      HStack(spacing: 4) {
        Image(systemName: isInsufficient ? "exclamationmark.triangle.fill" : "internaldrive")
          .font(.system(size: 10))
        Text("\(Formatters.bytes(space.sizeBytes)) available")
          .font(.caption.weight(.medium).monospacedDigit())
      }
      .foregroundStyle(isInsufficient ? Color.orange : Color.secondary)
      .help(freeSpaceTooltip(for: space))
    case .unavailable(let detail):
      HStack(spacing: 4) {
        Image(systemName: "internaldrive")
          .font(.system(size: 10))
        Text("Space unknown")
          .font(.caption2)
      }
      .foregroundStyle(.tertiary)
      .help("Could not query free disk space for \(effectiveDownloadDir): \(detail)")
    }
  }

  private func freeSpaceTooltip(for space: FreeSpaceResult) -> String {
    if let total = space.totalSize {
      return
        "\(Formatters.bytes(space.sizeBytes)) free of \(Formatters.bytes(total)) on \(space.path)"
    }
    return "\(Formatters.bytes(space.sizeBytes)) available on \(space.path)"
  }

  private func queryFreeSpace(for key: FreeSpaceQueryKey) async {
    guard key.isConnected, !key.path.isEmpty else {
      freeSpaceState = .idle
      return
    }

    let shouldDebounce = hasCompletedInitialSpaceProbe
    hasCompletedInitialSpaceProbe = true

    if shouldDebounce {
      try? await Task.sleep(nanoseconds: 300_000_000)
      guard !Task.isCancelled else { return }
    }

    freeSpaceState = .checking

    do {
      let result = try await appState.getFreeSpace(path: key.path)
      guard !Task.isCancelled else { return }
      if result.hasKnownFreeSpace {
        freeSpaceState = .loaded(result)
      } else {
        freeSpaceState = .unavailable("Daemon reported unknown free space for \(key.path).")
      }
    } catch {
      guard !Task.isCancelled else { return }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      freeSpaceState = .unavailable(detail)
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
    let parsedLabels = appState.supportsLabels ? TorrentLabelUtility.parseInput(labelsInput) : []

    do {
      switch mode {
      case .torrentFile:
        guard let meta = parsedMetadata else { return }
        _ = try await appState.addTorrent(
          metainfoBase64: meta.metainfoBase64,
          downloadDir: dirArg,
          paused: startPaused,
          labels: parsedLabels
        )
      case .magnetOrURL:
        let input = magnetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        _ = try await appState.addTorrent(
          filenameOrMagnet: input,
          downloadDir: dirArg,
          paused: startPaused,
          labels: parsedLabels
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
