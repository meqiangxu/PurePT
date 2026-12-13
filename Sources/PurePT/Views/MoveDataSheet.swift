import AppKit
import SwiftUI

enum MoveDataPolicy: Sendable {
  static func normalizedPath(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.count > 1 && trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    return trimmed
  }

  static func isUnchangedDestination(
    _ destinationPath: String,
    currentDownloadDirs: [String]
  ) -> Bool {
    let normalizedDestination = normalizedPath(destinationPath)
    guard !currentDownloadDirs.isEmpty, !normalizedDestination.isEmpty else {
      return false
    }
    return currentDownloadDirs.allSatisfy { normalizedPath($0) == normalizedDestination }
  }

  static func canSubmit(destinationPath: String, currentDownloadDirs: [String]) -> Bool {
    let normalizedDestination = normalizedPath(destinationPath)
    guard !currentDownloadDirs.isEmpty, !normalizedDestination.isEmpty else {
      return false
    }
    return !isUnchangedDestination(destinationPath, currentDownloadDirs: currentDownloadDirs)
  }

  static func totalDataBytes(for torrents: [Torrent]) -> Int64 {
    torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.effectiveTotalBytes)) }
  }
}

struct MoveDataSheet: View {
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

  @State private var destinationPath: String = ""
  @State private var moveExistingData: Bool = true
  @State private var isSubmitting: Bool = false
  @State private var errorMessage: String?
  @State private var freeSpaceState: FreeSpaceProbeState = .idle
  @State private var hasCompletedInitialSpaceProbe: Bool = false

  private var targets: [Torrent] {
    appState.moveDataTargetTorrents
  }

  private var isBatch: Bool {
    targets.count > 1
  }

  private var totalDataBytes: Int64 {
    MoveDataPolicy.totalDataBytes(for: targets)
  }

  private var distinctCurrentPaths: [String] {
    var seen = Set<String>()
    var paths: [String] = []
    for torrent in targets {
      let trimmed = torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, seen.insert(trimmed).inserted {
        paths.append(trimmed)
      }
    }
    return paths
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      headerSection

      if !distinctCurrentPaths.isEmpty {
        currentLocationsSection
      }

      destinationSection
      moveExistingDataToggle

      if let warning = insufficientSpaceWarning {
        lowSpaceWarningBanner(warning)
      }

      if let errorMessage {
        errorBanner(errorMessage)
      }

      actionButtonsRow
    }
    .padding(20)
    .frame(width: 510)
    .onAppear {
      initializeDestinationPath()
    }
    .task(id: freeSpaceQueryKey) {
      await queryFreeSpace(for: freeSpaceQueryKey)
    }
  }

  private var headerSection: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "folder.badge.gearshape")
        .font(.system(size: 26))
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 2) {
        Text(
          isBatch
            ? L10n.format("Move Data for %lld Torrents", targets.count)
            : L10n.string("Move Torrent Data")
        )
        .font(.title3.weight(.semibold))
        if let subtitle = headerSubtitle {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      Spacer()
    }
  }

  private var headerSubtitle: String? {
    if targets.count == 1, let single = targets.first {
      return "\(single.name) · \(Formatters.bytes(single.effectiveTotalBytes))"
    }
    if !targets.isEmpty {
      let preview = targets.prefix(3).map(\.name).joined(separator: ", ")
      let suffix = targets.count > 3 ? L10n.format(" and %lld more", targets.count - 3) : ""
      return "\(preview)\(suffix) · \(Formatters.bytes(totalDataBytes))"
    }
    return nil
  }

  private var currentLocationsSection: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(
        distinctCurrentPaths.count == 1
          ? L10n.string("Current Location") : L10n.string("Current Locations")
      )
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      if distinctCurrentPaths.count == 1, let singlePath = distinctCurrentPaths.first {
        Text(singlePath)
          .font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .lineLimit(2)
      } else {
        Text(L10n.format("%lld different directories", distinctCurrentPaths.count))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
  }

  private var moveExistingDataToggle: some View {
    let helperText =
      moveExistingData
      ? L10n.string(
        "Relocates downloaded files on disk to the new path without breaking tracker sessions."
      )
      : L10n.string(
        "Updates the daemon's save path only — ideal when pointing at existing cross-seed or "
          + "pre-moved files."
      )

    return Toggle(isOn: $moveExistingData) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Move existing data files to new location")
          .font(.callout.weight(.medium))
        Text(helperText)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .toggleStyle(.checkbox)
  }

  private func lowSpaceWarningBanner(
    _ warning: (required: Int64, available: Int64, shortfall: Int64)
  ) -> some View {
    let requiredText = Formatters.bytes(warning.required)
    let availableText = Formatters.bytes(warning.available)
    let shortfallText = Formatters.bytes(warning.shortfall)
    let detail = L10n.format(
      "Selected torrents total %@, while the target reports %@ available (%@ short). Moving "
        + "within the same volume usually succeeds instantly.",
      requiredText,
      availableText,
      shortfallText
    )

    return HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      VStack(alignment: .leading, spacing: 2) {
        Text("Low Free Space on Target Path")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.orange)
        Text(detail)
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

  private func errorBanner(_ message: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.red)
      Text(message)
        .font(.caption)
        .foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
    }
    .padding(10)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
  }

  private var actionButtonsRow: some View {
    HStack {
      Spacer()
      Button("Cancel", role: .cancel) {
        closeSheet()
      }
      .keyboardShortcut(.cancelAction)

      Button {
        Task { await submit() }
      } label: {
        if isSubmitting {
          ProgressView()
            .controlSize(.small)
            .frame(width: 84)
        } else {
          Text(moveExistingData ? L10n.string("Move Data") : L10n.string("Update Location"))
        }
      }
      .buttonStyle(.borderedProminent)
      .disabled(!canSubmit || isSubmitting)
      .keyboardShortcut(.defaultAction)
    }
  }

  private var destinationSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text("Destination Directory")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)

        Spacer()

        freeSpaceBadge

        let trimmed = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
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
        TextField("/Volumes/Storage/PT", text: $destinationPath)
          .textFieldStyle(.roundedBorder)
          .font(.system(size: 12.5, design: .monospaced))

        if appState.selectedProfile.isLocal {
          Button("Browse...") {
            chooseDestinationDirectory()
          }
          .buttonStyle(.bordered)
        }
      }

      if MoveDataPolicy.isUnchangedDestination(
        destinationPath,
        currentDownloadDirs: targets.map(\.downloadDir)
      ) {
        Text("Choose a different directory from the current location.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      let presets = appState.downloadDirPresetsForActiveServer
      if !presets.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(presets, id: \.self) { preset in
              presetChip(for: preset)
            }
          }
        }
      }
    }
  }

  private func presetChip(for preset: String) -> some View {
    let isSelected = destinationPath == preset
    let fillColor: Color =
      isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)
    let borderColor: Color = isSelected ? Color.accentColor : Color.clear
    let labelColor: Color = isSelected ? Color.accentColor : Color.secondary

    return Button {
      destinationPath = preset
      errorMessage = nil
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
      .background(Capsule().fill(fillColor))
      .overlay(Capsule().strokeBorder(borderColor, lineWidth: 0.75))
      .foregroundStyle(labelColor)
    }
    .buttonStyle(.plain)
    .help(preset)
  }

  private var canSubmit: Bool {
    MoveDataPolicy.canSubmit(
      destinationPath: destinationPath,
      currentDownloadDirs: targets.map(\.downloadDir)
    )
  }

  private var effectiveQueryPath: String {
    destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var freeSpaceQueryKey: FreeSpaceQueryKey {
    FreeSpaceQueryKey(
      profileID: appState.selectedProfileID,
      isConnected: appState.connectionState.isConnected,
      path: effectiveQueryPath
    )
  }

  private var insufficientSpaceWarning: (required: Int64, available: Int64, shortfall: Int64)? {
    guard moveExistingData,
      totalDataBytes > 0,
      case .loaded(let space) = freeSpaceState,
      !space.hasSufficientSpace(for: totalDataBytes)
    else {
      return nil
    }
    return (
      required: totalDataBytes,
      available: space.sizeBytes,
      shortfall: space.shortfallBytes(for: totalDataBytes)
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
        Text(L10n.format("%@ available", Formatters.bytes(space.sizeBytes)))
          .font(.caption.weight(.medium).monospacedDigit())
      }
      .foregroundStyle(isInsufficient ? Color.orange : Color.secondary)
    case .unavailable(let detail):
      HStack(spacing: 4) {
        Image(systemName: "internaldrive")
          .font(.system(size: 10))
        Text("Space unknown")
          .font(.caption2)
      }
      .foregroundStyle(.tertiary)
      .help(L10n.format("Could not query free disk space for %@: %@", effectiveQueryPath, detail))
    }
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
        freeSpaceState = .unavailable(
          L10n.format("Daemon reported unknown free space for %@.", key.path)
        )
      }
    } catch {
      guard !Task.isCancelled else { return }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      freeSpaceState = .unavailable(SensitiveTextRedactor.redactSensitiveText(detail))
    }
  }

  private func initializeDestinationPath() {
    guard destinationPath.isEmpty else { return }
    if let firstPath = distinctCurrentPaths.first {
      destinationPath = firstPath
    } else if let daemonDir = appState.sessionConfig?.downloadDir, !daemonDir.isEmpty {
      destinationPath = daemonDir
    } else if let preset = appState.downloadDirPresetsForActiveServer.first {
      destinationPath = preset
    }
  }

  private func chooseDestinationDirectory() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L10n.string("Choose Destination")
    if let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(destinationPath) {
      panel.directoryURL = directoryURL
    }

    if panel.runModal() == .OK, let url = panel.url {
      destinationPath = url.path
      errorMessage = nil
    }
  }

  private func submit() async {
    errorMessage = nil
    isSubmitting = true
    defer { isSubmitting = false }

    do {
      try await appState.moveTorrents(targets, to: destinationPath, move: moveExistingData)
      closeSheet()
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      errorMessage = SensitiveTextRedactor.redactSensitiveText(detail)
    }
  }

  private func closeSheet() {
    appState.isMoveDataSheetPresented = false
    dismiss()
  }

  private func shortPresetLabel(_ path: String) -> String {
    let components = URL(fileURLWithPath: path).pathComponents.filter { $0 != "/" }
    if components.count >= 2 {
      return components.suffix(2).joined(separator: "/")
    }
    return components.last ?? path
  }
}
