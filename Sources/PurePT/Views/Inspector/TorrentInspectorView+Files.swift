import AppKit
import PurePTCore
import SwiftUI

extension TorrentInspectorView {
  // MARK: - Files Tab

  func filesTab(for torrent: Torrent) -> some View {
    let effectiveInputExpandedIDs =
      expandedFileDirIdentityKey == torrent.stableIdentityKey
      ? expandedFileDirIDs
      : []
    let snapshot = fileTreeCache.resolve(
      identityKey: torrent.stableIdentityKey,
      files: torrent.files,
      fileStats: torrent.fileStats,
      searchQuery: fileSearchQuery,
      expandedDirIDs: effectiveInputExpandedIDs
    )
    let fileCount = torrent.files.count
    let allIndices = snapshot.topology.allIndices
    let wantedCount = snapshot.stats.wantedCount
    let wantedBytes = snapshot.stats.wantedBytes
    let totalBytes = snapshot.stats.totalBytes
    let trimmedQuery = fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let isFiltering = !trimmedQuery.isEmpty
    let displayedTreeNodes = snapshot.displayedTreeNodes
    let allDirIDs = snapshot.topology.allDirIDs
    let effectiveExpandedIDs = snapshot.effectiveExpandedIDs
    let visibleRows = snapshot.visibleRows
    let matchingIndices = snapshot.matchingIndices
    let matchingWantedCount = snapshot.stats.matchingWantedCount

    return VStack(alignment: .leading, spacing: 8) {
      if fileCount == 0 && appState.isLoadingSelectedTorrentFiles {
        ProgressView("Loading file list...")
          .controlSize(.small)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 20)
      } else if fileCount == 0 {
        Text("File list not yet available (waiting for torrent metadata).")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.vertical, 20)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 6) {
            Text(L10n.format("%lld / %lld wanted", wantedCount, fileCount))
              .font(.caption.weight(.semibold).monospacedDigit())
            if isFiltering {
              Text("·")
                .font(.caption)
                .foregroundStyle(.tertiary)
              Text(L10n.format("%lld of %lld files", matchingIndices.count, fileCount))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(Formatters.compactBytes(wantedBytes)) / \(Formatters.compactBytes(totalBytes))")
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }

          HStack(spacing: 6) {
            HStack(spacing: 4) {
              Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
              TextField("Filter files...", text: $fileSearchQuery)
                .textFieldStyle(.plain)
                .font(.caption)
              if !fileSearchQuery.isEmpty {
                Button {
                  fileSearchQuery = ""
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
              }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.05))
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
          }

          HStack(spacing: 6) {
            if isFiltering {
              Button("Select Matching") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: matchingIndices,
                    wanted: true
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(matchingIndices.isEmpty || matchingWantedCount == matchingIndices.count)

              Button("Deselect Matching") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: matchingIndices,
                    wanted: false
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(matchingWantedCount == 0)
            } else {
              Button("Select All") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: allIndices,
                    wanted: true
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(wantedCount == fileCount)

              Button("Deselect All") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: allIndices,
                    wanted: false
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(wantedCount == 0)
            }

            Spacer()

            if !allDirIDs.isEmpty && !isFiltering {
              Button("Expand All") {
                expandedFileDirIDs = allDirIDs
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(allDirIDs.isSubset(of: expandedFileDirIDs))

              Button("Collapse All") {
                expandedFileDirIDs.removeAll()
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(expandedFileDirIDs.isEmpty)
            }
          }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

        if displayedTreeNodes.isEmpty {
          HStack(spacing: 6) {
            Text(L10n.format("No files matching \"%@\"", trimmedQuery))
              .font(.caption)
              .foregroundStyle(.secondary)
            Button("Clear") {
              fileSearchQuery = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          }
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(14)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
        } else {
          LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(visibleRows) { row in
              let rowMetrics = snapshot.stats.metricsByNodeID[row.node.id] ?? .empty
              InspectorFileRowView(
                node: row.node,
                metrics: rowMetrics,
                depth: row.depth,
                isExpanded: effectiveExpandedIDs.contains(row.node.id),
                isFilterActive: isFiltering,
                localURL: existingLocalURLsByNodeID[row.node.id],
                hardlinkCount: hardlinkCountsByNodeID[row.node.id],
                isIINAInstalled: appState.isIINAInstalled,
                supportedFilePriorities: appState.backendCapabilities.supportedFilePriorities,
                onToggleExpand: {
                  guard !isFiltering else { return }
                  if expandedFileDirIDs.contains(row.node.id) {
                    expandedFileDirIDs.remove(row.node.id)
                  } else {
                    expandedFileDirIDs.insert(row.node.id)
                  }
                },
                onToggleWanted: {
                  let targetWanted = InspectorFileTreeBuilder.targetWantedValue(
                    forToggling: rowMetrics)
                  Task {
                    await appState.setFilesWanted(
                      torrentID: torrent.id,
                      fileIndices: row.node.descendantFileIndices,
                      wanted: targetWanted
                    )
                  }
                },
                onSetPriority: { priority in
                  Task {
                    await appState.setFilesPriority(
                      torrentID: torrent.id,
                      fileIndices: row.node.descendantFileIndices,
                      priority: priority
                    )
                  }
                },
                onOpenInIINA: { url in
                  Task { await appState.openLocalFileInIINA(url) }
                },
                onOpenWithDefaultApp: { url in
                  Task { await appState.openLocalFileWithDefaultApp(url) }
                },
                onRevealInFinder: { url in
                  Task { await appState.revealLocalURLInFinder(url) }
                }
              )
            }
          }
          .padding(8)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme))
          )
          .id(torrent.id)
        }
      }
    }
    .onAppear {
      initializeExpandedDirectoriesIfNeeded(
        identityKey: torrent.stableIdentityKey,
        topLevelDirIDs: snapshot.topology.topLevelDirIDs
      )
    }
    .onChange(of: torrent.stableIdentityKey) { _, newKey in
      fileSearchQuery = ""
      expandedFileDirIdentityKey = nil
      expandedFileDirIDs = []
      initializeExpandedDirectoriesIfNeeded(
        identityKey: newKey,
        topLevelDirIDs: snapshot.topology.topLevelDirIDs
      )
    }
    .onChange(of: torrent.files.count) { _, _ in
      initializeExpandedDirectoriesIfNeeded(
        identityKey: torrent.stableIdentityKey,
        topLevelDirIDs: snapshot.topology.topLevelDirIDs
      )
    }
    .task(
      id: localFilesKey(
        for: torrent,
        visibleRows: visibleRows,
        metricsByNodeID: snapshot.stats.metricsByNodeID
      )
    ) {
      await refreshExistingLocalFiles(
        for: torrent,
        visibleRows: visibleRows,
        metricsByNodeID: snapshot.stats.metricsByNodeID
      )
    }
  }

  func initializeExpandedDirectoriesIfNeeded(
    identityKey: String,
    topLevelDirIDs: Set<String>
  ) {
    guard expandedFileDirIdentityKey != identityKey, !topLevelDirIDs.isEmpty else { return }
    expandedFileDirIdentityKey = identityKey
    expandedFileDirIDs = topLevelDirIDs
  }

  static func makeLocalFilesKey(
    for torrent: Torrent,
    visibleRows: [FlattenedInspectorTopologyRow],
    metricsByNodeID: [String: InspectorFileNodeMetrics],
    profile: ServerProfile,
    selectedTab: InspectorTab,
    isInspectorPresented: Bool
  ) -> InspectorLocalFilesKey {
    var hasher = Hasher()
    let cappedRows = visibleRows.prefix(InspectorLocalFileScanner.defaultMaxProbedNodes)
    hasher.combine(cappedRows.count)
    for row in cappedRows {
      hasher.combine(row.id)
      hasher.combine(row.node.relativePath)
      hasher.combine(metricsByNodeID[row.id]?.isCompleted ?? false)
    }
    return InspectorLocalFilesKey(
      torrentID: torrent.id,
      downloadDir: torrent.downloadDir,
      profileID: profile.id,
      isLocalProfile: profile.isLocal,
      remotePathMappings: profile.remotePathMappings,
      selectedTab: selectedTab,
      isInspectorPresented: isInspectorPresented,
      fileCompletionSignature: hasher.finalize()
    )
  }

  func localFilesKey(
    for torrent: Torrent,
    visibleRows: [FlattenedInspectorTopologyRow],
    metricsByNodeID: [String: InspectorFileNodeMetrics]
  ) -> InspectorLocalFilesKey {
    Self.makeLocalFilesKey(
      for: torrent,
      visibleRows: visibleRows,
      metricsByNodeID: metricsByNodeID,
      profile: appState.selectedProfile,
      selectedTab: appState.selectedInspectorTab,
      isInspectorPresented: appState.isInspectorPresented
    )
  }

  func refreshExistingLocalFiles(
    for torrent: Torrent,
    visibleRows: [FlattenedInspectorTopologyRow],
    metricsByNodeID: [String: InspectorFileNodeMetrics]
  ) async {
    let baseDirectory = appState.resolveLocalBaseDirectory(for: torrent)
    guard
      InspectorProbePolicy.shouldScanLocalFiles(
        isInspectorPresented: appState.isInspectorPresented,
        selectedTab: appState.selectedInspectorTab,
        hasLocalBaseDirectory: baseDirectory != nil
      ),
      let baseDirectory
    else {
      existingLocalURLsByNodeID = [:]
      hardlinkCountsByNodeID = [:]
      existingLocalURLsIdentityKey = nil
      return
    }

    let expectedIdentityKey = torrent.stableIdentityKey
    let resolved = await Task.detached(priority: .utility) {
      InspectorLocalFileScanner.scan(
        rows: visibleRows,
        metricsByNodeID: metricsByNodeID,
        baseDirectory: baseDirectory
      )
    }.value

    guard !Task.isCancelled,
      appState.selectedTorrent?.stableIdentityKey == expectedIdentityKey
    else {
      return
    }
    existingLocalURLsByNodeID = resolved.urls
    hardlinkCountsByNodeID = resolved.linkCounts
    existingLocalURLsIdentityKey = expectedIdentityKey
  }

}

struct InspectorFileRowView: View {
  let node: InspectorFileTopologyNode
  let metrics: InspectorFileNodeMetrics
  let depth: Int
  let isExpanded: Bool
  let isFilterActive: Bool
  let localURL: URL?
  let hardlinkCount: Int?
  let isIINAInstalled: Bool
  let supportedFilePriorities: [TorrentFilePriority]
  let onToggleExpand: () -> Void
  let onToggleWanted: () -> Void
  let onSetPriority: (TorrentFilePriority) -> Void
  let onOpenInIINA: (URL) -> Void
  let onOpenWithDefaultApp: (URL) -> Void
  let onRevealInFinder: (URL) -> Void

  @State private var isHovered = false

  private var canPlayFile: Bool {
    !node.isDirectory && metrics.isCompleted && localURL != nil
  }

  private var canRevealDirectory: Bool {
    node.isDirectory && localURL != nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .center, spacing: 6) {
        if node.isDirectory {
          Button(action: onToggleExpand) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(width: 12, height: 12)
          }
          .buttonStyle(.plain)
          .disabled(isFilterActive)
        } else {
          Color.clear
            .frame(width: 12, height: 12)
        }

        Button(action: onToggleWanted) {
          Image(systemName: fileCheckboxSymbol(for: metrics.wantedState))
            .font(.system(size: 13))
            .foregroundStyle(metrics.wantedState == .none ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.plain)
        .help(
          metrics.wantedState == .all
            ? L10n.string(node.isDirectory ? "Skip folder" : "Skip file")
            : L10n.string(node.isDirectory ? "Download folder" : "Download file")
        )
        .accessibilityLabel(node.name)
        .accessibilityValue(
          AccessibilityFormatter.fileSelectionStateValue(
            wantedCount: metrics.wantedFileCount,
            totalCount: metrics.totalFileCount
          )
        )

        Image(systemName: node.isDirectory ? "folder.fill" : node.fileCategory.symbolName)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(fileIconColor)
          .frame(width: 14)

        Text(node.name)
          .font(.system(size: 11.5, weight: node.isDirectory ? .semibold : .medium))
          .foregroundStyle(metrics.wantedState == .none ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(node.name)

        Spacer(minLength: 4)

        if let hardlinkCount, hardlinkCount > 1 {
          HStack(spacing: 2) {
            Image(systemName: "link")
              .font(.system(size: 8.5, weight: .semibold))
            Text("×\(hardlinkCount)")
              .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
          }
          .foregroundStyle(.teal)
          .padding(.horizontal, 5)
          .padding(.vertical, 1.5)
          .background(Capsule().fill(Color.teal.opacity(0.14)))
          .help(
            L10n.format(
              "Hardlinked regular file (%lld directory entries on this volume)",
              hardlinkCount
            )
          )
        }

        if isHovered, let localURL {
          hoverQuickActions(for: localURL)
        }

        if let localURL, canPlayFile || canRevealDirectory {
          Menu {
            fileActionMenuItems(for: localURL)
          } label: {
            Image(systemName: "ellipsis.circle")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .help(L10n.string("File Actions"))
          .accessibilityLabel(L10n.string("File Actions"))
        }

        filePriorityMenu
      }

      HStack(spacing: 6) {
        if node.isDirectory {
          Text(
            "\(metrics.wantedFileCount)/\(metrics.totalFileCount) · "
              + "\(Formatters.compactBytes(metrics.completedBytes)) / "
              + "\(Formatters.compactBytes(metrics.totalBytes))"
          )
        } else {
          Text(
            "\(Formatters.compactBytes(metrics.completedBytes)) / "
              + "\(Formatters.compactBytes(metrics.totalBytes))"
          )
        }
        Spacer(minLength: 4)
        Text(Formatters.percent(metrics.progress))
      }
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.secondary)
      .padding(.leading, 20)

      ProgressView(value: metrics.progress)
        .controlSize(.mini)
        .tint(metrics.wantedState == .none ? .secondary : .accentColor)
        .padding(.leading, 20)
    }
    .padding(.vertical, 3)
    .contentShape(Rectangle())
    .onHover { isHovering in
      isHovered = isHovering
    }
    .padding(.leading, CGFloat(depth) * 14)
    .contextMenu {
      if let localURL, canPlayFile || canRevealDirectory {
        fileActionMenuItems(for: localURL)
      }
    }
    .accessibilityAction(named: L10n.string("Open in IINA")) {
      if canPlayFile, isIINAInstalled, let localURL {
        onOpenInIINA(localURL)
      }
    }
    .accessibilityAction(named: L10n.string("Open with Default App")) {
      if canPlayFile, let localURL {
        onOpenWithDefaultApp(localURL)
      }
    }
    .accessibilityAction(named: L10n.string("Reveal in Finder")) {
      if canPlayFile || canRevealDirectory, let localURL {
        onRevealInFinder(localURL)
      }
    }
  }

  @ViewBuilder
  private func hoverQuickActions(for localURL: URL) -> some View {
    if canPlayFile {
      if isIINAInstalled {
        Button {
          onOpenInIINA(localURL)
        } label: {
          Image(systemName: "play.circle")
            .font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .help("Open in IINA")
        .accessibilityLabel(L10n.string("Open in IINA"))
      }

      Button {
        onOpenWithDefaultApp(localURL)
      } label: {
        Image(systemName: "arrow.up.forward.app")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.plain)
      .help("Open with Default App")
      .accessibilityLabel(L10n.string("Open with Default App"))

      Button {
        onRevealInFinder(localURL)
      } label: {
        Image(systemName: "folder")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.plain)
      .help("Reveal in Finder")
      .accessibilityLabel(L10n.string("Reveal in Finder"))
    } else if canRevealDirectory {
      Button {
        onRevealInFinder(localURL)
      } label: {
        Image(systemName: "folder")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.plain)
      .help("Reveal in Finder")
      .accessibilityLabel(L10n.string("Reveal in Finder"))
    }
  }

  @ViewBuilder
  private func fileActionMenuItems(for localURL: URL) -> some View {
    if canPlayFile {
      if isIINAInstalled {
        Button {
          onOpenInIINA(localURL)
        } label: {
          Label("Open in IINA", systemImage: "play.circle")
        }
      }

      Button {
        onOpenWithDefaultApp(localURL)
      } label: {
        Label("Open with Default App", systemImage: "arrow.up.forward.app")
      }

      Button {
        onRevealInFinder(localURL)
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
    } else if canRevealDirectory {
      Button {
        onRevealInFinder(localURL)
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
    }
  }

  private var filePriorityMenu: some View {
    let tint = filePriorityTint(for: metrics.priorityState)
    return Menu {
      ForEach(supportedFilePriorities) { priority in
        Button {
          onSetPriority(priority)
        } label: {
          if metrics.priorityState == .uniform(priority) {
            Label(priority.label, systemImage: "checkmark")
          } else {
            Text(priority.label)
          }
        }
      }
    } label: {
      HStack(spacing: 2.5) {
        Text(metrics.priorityState.label)
          .font(.system(size: 9.5, weight: .semibold))
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 7.5, weight: .semibold))
      }
      .foregroundStyle(tint)
      .padding(.horizontal, 5.5)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint.opacity(0.12)))
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .help(L10n.format("Priority: %@", metrics.priorityState.label))
    .accessibilityLabel(L10n.string("File Priority"))
    .accessibilityValue(metrics.priorityState.label)
  }

  private func fileCheckboxSymbol(for state: TorrentFileSelectionState) -> String {
    switch state {
    case .all: return "checkmark.square.fill"
    case .some: return "minus.square.fill"
    case .none: return "square"
    }
  }

  private var fileIconColor: Color {
    if metrics.wantedState == .none {
      return .secondary
    }
    if node.isDirectory {
      return Color.accentColor.opacity(0.85)
    }
    switch node.fileCategory {
    case .video: return .blue
    case .audio: return .purple
    case .subtitle: return .teal
    case .archive: return .orange
    case .textNFO: return .secondary
    case .image: return .pink
    case .other: return .secondary
    }
  }

  private func filePriorityTint(for state: InspectorFilePriorityState) -> Color {
    switch state {
    case .uniform(.high): return .orange
    case .uniform(.normal): return .secondary
    case .uniform(.low): return .blue
    case .mixed: return .purple
    }
  }
}
