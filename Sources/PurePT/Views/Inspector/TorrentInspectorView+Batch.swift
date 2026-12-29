import AppKit
import PurePTCore
import SwiftUI

/// Single-pass O(N * K) aggregate summary of a multi-torrent selection for the batch Inspector.
struct BatchSelectionSummary: Sendable {
  struct TrackerEntry: Equatable, Sendable {
    let host: String
    let count: Int
  }

  let selectedCount: Int
  let totalSize: Int64
  let completedBytes: Int64
  let totalDownloadSpeed: Int64
  let totalUploadSpeed: Int64
  let totalUploaded: Int64
  let totalDownloaded: Int64
  let progress: Double
  let pausedCount: Int
  let runningCount: Int
  let seedingCount: Int
  let downloadingCount: Int
  let errorCount: Int
  let protectedCount: Int
  let hasAnyTrackers: Bool
  let trackerEntries: [TrackerEntry]
  let labelIndex: BatchLabelIndex
  private let lowPriorityCount: Int
  private let normalPriorityCount: Int
  private let highPriorityCount: Int

  init(
    torrents selected: [Torrent],
    isProtected: (Torrent) -> Bool
  ) {
    var totalSize: Int64 = 0
    var completedBytes: Int64 = 0
    var totalDownloadSpeed: Int64 = 0
    var totalUploadSpeed: Int64 = 0
    var totalUploaded: Int64 = 0
    var totalDownloaded: Int64 = 0
    var displayedProgressSum: Double = 0
    var pausedCount = 0
    var seedingCount = 0
    var downloadingCount = 0
    var errorCount = 0
    var protectedCount = 0
    var hasAnyTrackers = false
    var lowPriorityCount = 0
    var normalPriorityCount = 0
    var highPriorityCount = 0
    var trackerCountsByKey: [String: (host: String, count: Int)] = [:]
    var labelBuilder = BatchLabelIndex.Builder()

    for torrent in selected {
      totalSize += torrent.effectiveTotalBytes
      completedBytes += torrent.completedBytes
      totalDownloadSpeed += torrent.rateDownload
      totalUploadSpeed += torrent.rateUpload
      totalUploaded += torrent.uploadedEver
      totalDownloaded += torrent.downloadedEver
      displayedProgressSum += torrent.displayedProgress

      if torrent.status.isPaused { pausedCount += 1 }
      if torrent.status.isSeedingGroup { seedingCount += 1 }
      if torrent.status.isDownloadingGroup { downloadingCount += 1 }
      if torrent.hasError { errorCount += 1 }
      if isProtected(torrent) { protectedCount += 1 }

      switch torrent.bandwidthPriority {
      case .low:
        lowPriorityCount += 1
      case .normal:
        normalPriorityCount += 1
      case .high:
        highPriorityCount += 1
      }

      if !hasAnyTrackers && !torrent.trackerStats.isEmpty {
        hasAnyTrackers = true
      }

      if let host = torrent.primaryTrackerHost {
        let key = host.lowercased()
        if let existing = trackerCountsByKey[key] {
          trackerCountsByKey[key] = (host: existing.host, count: existing.count + 1)
        } else {
          trackerCountsByKey[key] = (host: host, count: 1)
        }
      }

      labelBuilder.record(labels: torrent.labels)
    }

    let count = selected.count
    self.selectedCount = count
    self.totalSize = totalSize
    self.completedBytes = completedBytes
    self.totalDownloadSpeed = totalDownloadSpeed
    self.totalUploadSpeed = totalUploadSpeed
    self.totalUploaded = totalUploaded
    self.totalDownloaded = totalDownloaded
    self.progress =
      totalSize > 0
      ? min(max(Double(completedBytes) / Double(totalSize), 0), 1)
      : (displayedProgressSum / Double(max(1, count)))
    self.pausedCount = pausedCount
    self.runningCount = count - pausedCount
    self.seedingCount = seedingCount
    self.downloadingCount = downloadingCount
    self.errorCount = errorCount
    self.protectedCount = protectedCount
    self.hasAnyTrackers = hasAnyTrackers
    self.trackerEntries = trackerCountsByKey.values
      .map { TrackerEntry(host: $0.host, count: $0.count) }
      .sorted { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }
    self.labelIndex = labelBuilder.build()
    self.lowPriorityCount = lowPriorityCount
    self.normalPriorityCount = normalPriorityCount
    self.highPriorityCount = highPriorityCount
  }

  func priorityMembership(for priority: TorrentBandwidthPriority) -> BatchLabelMembership {
    guard selectedCount > 0 else { return .none }
    let count: Int
    switch priority {
    case .low:
      count = lowPriorityCount
    case .normal:
      count = normalPriorityCount
    case .high:
      count = highPriorityCount
    }
    if count == 0 { return .none }
    if count >= selectedCount { return .all }
    return .partial
  }
}

extension TorrentInspectorView {
  // MARK: - Batch Selection Summary & Labels Card

  func batchSelectionSummaryView(for selected: [Torrent]) -> some View {
    let summary = BatchSelectionSummary(torrents: selected) {
      appState.hitAndRunEvaluation(for: $0).isProtected
    }

    return VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.format("%lld Torrents Selected", summary.selectedCount))
              .font(.system(size: 14, weight: .semibold))
            Text(L10n.format("%@ combined", Formatters.bytes(summary.totalSize)))
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("Clear") {
            appState.clearSelection()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }

        HStack(spacing: 6) {
          if summary.pausedCount > 0 {
            Button {
              Task { await appState.startTorrents(selected) }
            } label: {
              Label("Resume", systemImage: "play.fill")
                .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          if summary.runningCount > 0 {
            Button {
              Task { await appState.pauseTorrents(selected) }
            } label: {
              Label("Pause", systemImage: "pause.fill")
                .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          Button {
            Task { await appState.reannounceTorrents(selected) }
          } label: {
            Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        HStack(spacing: 6) {
          Button {
            Task { await appState.verifyTorrents(selected) }
          } label: {
            Label("Verify", systemImage: "checkmark.seal")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button {
            appState.openLabelEditor(for: selected)
          } label: {
            Label("Labels", systemImage: "tag")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(!appState.supportsLabels)

          Button {
            appState.openMoveDataSheet(for: selected)
          } label: {
            Label("Move", systemImage: "folder.badge.gearshape")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button(role: .destructive) {
            appState.requestRemoveTorrents(selected)
          } label: {
            Label("Remove", systemImage: "trash")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
      .padding(12)

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text("Combined Progress")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
              Spacer()
              Text(Formatters.percent(summary.progress))
                .font(.caption.weight(.semibold).monospacedDigit())
            }
            ProgressView(value: summary.progress)
              .tint(summary.errorCount > 0 ? .red : .accentColor)
          }

          LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            metricTile(title: "Total Size", value: Formatters.bytes(summary.totalSize))
            metricTile(title: "Completed", value: Formatters.bytes(summary.completedBytes))
            metricTile(
              title: "Download Speed",
              value: Formatters.compactSpeed(summary.totalDownloadSpeed)
            )
            metricTile(
              title: "Upload Speed",
              value: Formatters.compactSpeed(summary.totalUploadSpeed)
            )
            metricTile(title: "Total Downloaded", value: Formatters.bytes(summary.totalDownloaded))
            metricTile(title: "Total Uploaded", value: Formatters.bytes(summary.totalUploaded))
          }

          // Status & Guardrail breakdown
          VStack(alignment: .leading, spacing: 6) {
            Text("Selection Breakdown")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            HStack(spacing: 6) {
              if summary.seedingCount > 0 {
                batchBadge(L10n.format("%lld Seeding", summary.seedingCount), tint: .green)
              }
              if summary.downloadingCount > 0 {
                batchBadge(L10n.format("%lld Active DL", summary.downloadingCount), tint: .blue)
              }
              if summary.pausedCount > 0 {
                batchBadge(L10n.format("%lld Paused", summary.pausedCount), tint: .secondary)
              }
            }

            if summary.protectedCount > 0 || summary.errorCount > 0 {
              HStack(spacing: 6) {
                if summary.protectedCount > 0 {
                  batchBadge(
                    L10n.format("%lld H&R Protected", summary.protectedCount),
                    tint: .orange
                  )
                }
                if summary.errorCount > 0 {
                  batchBadge(L10n.format("%lld Errors", summary.errorCount), tint: .red)
                }
              }
            }
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

          if appState.supportsCategories {
            categoryCard(for: selected)
          }

          labelsCard(for: selected, labelIndex: summary.labelIndex)

          batchBandwidthAndQueueCard(for: selected, summary: summary)

          if !summary.trackerEntries.isEmpty || summary.hasAnyTrackers {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text(L10n.format("Trackers (%lld)", summary.trackerEntries.count))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(.secondary)
                Spacer()
                if summary.hasAnyTrackers {
                  Button("Replace URL...") {
                    appState.openBatchTrackerReplaceSheet(for: selected)
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.mini)
                }
              }

              ForEach(summary.trackerEntries.prefix(8), id: \.host) { entry in
                HStack(spacing: 6) {
                  TrackerMonogramBadge(host: entry.host, size: 15)
                  Text(entry.host)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer()
                  Text("\(entry.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
              }

              if summary.trackerEntries.count > 8 {
                Text(L10n.format("+%lld more trackers", summary.trackerEntries.count - 8))
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
              RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme))
            )
          }

          // Selected items preview
          VStack(alignment: .leading, spacing: 5) {
            Text("Selected Items")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            ForEach(selected.prefix(10)) { torrent in
              HStack(spacing: 6) {
                Image(
                  systemName: torrent.hasError
                    ? "exclamationmark.circle.fill" : torrent.status.symbolName
                )
                .font(.caption2)
                .foregroundStyle(torrent.hasError ? .red : .secondary)
                Text(torrent.name)
                  .font(.caption)
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
            }

            if selected.count > 10 {
              Text(L10n.format("+%lld more torrents", selected.count - 10))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
        }
        .padding(14)
      }
    }
  }

  @ViewBuilder
  func categoryCard(for targets: [Torrent]) -> some View {
    if appState.supportsCategories {
      TorrentCategoryCardView(targets: targets)
    }
  }

  func labelsCard(for targets: [Torrent], labelIndex: BatchLabelIndex? = nil) -> some View {
    let resolvedLabelIndex = labelIndex ?? BatchLabelIndex(targets: targets)
    let appliedLabels = resolvedLabelIndex.sortedLabels

    return VStack(alignment: .leading, spacing: 7) {
      HStack {
        Text("Labels")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          appState.openLabelEditor(for: targets)
        } label: {
          Label("Manage", systemImage: "tag")
            .font(.caption2)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(!appState.supportsLabels)
      }

      if !appState.supportsLabels {
        Text("Transmission RPC v16+ is required to edit torrent labels.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }

      if appliedLabels.isEmpty {
        Text("No labels assigned")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(appliedLabels, id: \.self) { label in
              let membership = resolvedLabelIndex.membership(for: label)
              TorrentLabelChip(
                label: label,
                suffix: membership == .partial ? L10n.string("(partial)") : nil,
                compact: false,
                onRemove: appState.supportsLabels
                  ? {
                    Task { await appState.removeLabel(label, from: targets) }
                  } : nil
              )
            }
          }
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  func bandwidthAndQueueCard(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Bandwidth & Queue")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text(L10n.format("Queue #%lld", torrent.queuePosition + 1))
          .font(.caption2.weight(.semibold).monospacedDigit())
          .foregroundStyle(.secondary)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Capsule().fill(Color.primary.opacity(0.07)))
      }

      if appState.backendCapabilities.supportsTorrentBandwidthPriority {
        bandwidthPriorityRow(for: torrent)
      }

      VStack(alignment: .leading, spacing: 6) {
        downloadLimitSection(for: torrent)
        uploadLimitSection(for: torrent)
        if appState.backendCapabilities.supportsHonorsSessionLimits {
          honorsSessionLimitsToggle(for: torrent)
        }
      }

      Divider()

      queueMovementRow(for: [torrent], includeCountInHelp: false)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  func bandwidthPriorityRow(for torrent: Torrent) -> some View {
    let activePriority =
      syncedBandwidthTorrentID == torrent.id ? draftBandwidthPriority : torrent.bandwidthPriority
    return HStack(spacing: 8) {
      Text("Priority")
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: 58, alignment: .leading)

      Picker("Bandwidth Priority", selection: bandwidthPriorityBinding(for: torrent)) {
        ForEach(TorrentBandwidthPriority.allCases) { priority in
          Text(priority.label).tag(priority)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.small)
      .disabled(isSavingBandwidth)
      .accessibilityLabel(L10n.string("Bandwidth Priority"))
      .accessibilityValue(activePriority.label)
    }
  }

  @ViewBuilder
  func downloadLimitSection(for torrent: Torrent) -> some View {
    let isLimited =
      syncedBandwidthTorrentID == torrent.id ? draftDownloadLimited : torrent.downloadLimited
    let parsedLimit = parsePositiveInt(draftDownloadLimitText)
    HStack(spacing: 6) {
      Toggle("Limit download", isOn: downloadLimitedBinding(for: torrent))
        .font(.caption)
        .disabled(isSavingBandwidth)
      Spacer()
      TextField("KB/s", text: $draftDownloadLimitText)
        .textFieldStyle(.roundedBorder)
        .font(.caption.monospacedDigit())
        .frame(width: 68)
        .focused($focusedBandwidthField, equals: .downloadLimit)
        .disabled(!isLimited || isSavingBandwidth)
        .onSubmit {
          if isLimited {
            submitDownloadLimit(for: torrent)
          }
        }
      Text("KB/s")
        .font(.caption2)
        .foregroundStyle(.secondary)
      if isLimited {
        Button("Apply") {
          submitDownloadLimit(for: torrent)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(isSavingBandwidth || parsedLimit == nil)
      }
    }

    if isLimited {
      if parsedLimit == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if !torrent.downloadLimited || parsedLimit != torrent.downloadLimit {
        Text("Press Return or click Apply to enforce download cap.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  func uploadLimitSection(for torrent: Torrent) -> some View {
    let isLimited =
      syncedBandwidthTorrentID == torrent.id ? draftUploadLimited : torrent.uploadLimited
    let parsedLimit = parsePositiveInt(draftUploadLimitText)
    HStack(spacing: 6) {
      Toggle("Limit upload", isOn: uploadLimitedBinding(for: torrent))
        .font(.caption)
        .disabled(isSavingBandwidth)
      Spacer()
      TextField("KB/s", text: $draftUploadLimitText)
        .textFieldStyle(.roundedBorder)
        .font(.caption.monospacedDigit())
        .frame(width: 68)
        .focused($focusedBandwidthField, equals: .uploadLimit)
        .disabled(!isLimited || isSavingBandwidth)
        .onSubmit {
          if isLimited {
            submitUploadLimit(for: torrent)
          }
        }
      Text("KB/s")
        .font(.caption2)
        .foregroundStyle(.secondary)
      if isLimited {
        Button("Apply") {
          submitUploadLimit(for: torrent)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(isSavingBandwidth || parsedLimit == nil)
      }
    }

    if isLimited {
      if parsedLimit == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stop seeding and risk H&R).")
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if !torrent.uploadLimited || parsedLimit != torrent.uploadLimit {
        Text("Press Return or click Apply to enforce upload cap.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  func honorsSessionLimitsToggle(for torrent: Torrent) -> some View {
    Toggle(
      "Honor global speed limits & Turtle Mode",
      isOn: honorsSessionLimitsBinding(for: torrent)
    )
    .font(.caption)
    .disabled(isSavingBandwidth)
  }

  func queueMovementRow(for targets: [Torrent], includeCountInHelp: Bool) -> some View {
    HStack(spacing: 6) {
      Text("Queue")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      ForEach(TorrentQueueAction.allCases) { action in
        let helpText =
          includeCountInHelp
          ? L10n.format("%@ (%lld torrents)", action.label, targets.count)
          : action.label
        Button {
          Task { await appState.moveTorrentsInQueue(targets, action: action) }
        } label: {
          Image(systemName: action.symbolName)
            .font(.system(size: 10.5, weight: .semibold))
            .frame(width: 22, height: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .help(helpText)
        .accessibilityLabel(helpText)
      }
    }
  }

  func batchBandwidthAndQueueCard(
    for selected: [Torrent],
    summary: BatchSelectionSummary? = nil
  ) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      Text("Bandwidth & Queue")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      if appState.backendCapabilities.supportsTorrentBandwidthPriority {
        HStack(spacing: 6) {
          Text("Priority")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          ForEach(TorrentBandwidthPriority.allCases) { priority in
            let membership =
              summary?.priorityMembership(for: priority)
              ?? appState.priorityMembership(priority, in: selected)
            Button(priority.label) {
              Task { await appState.setBandwidthPriority(priority, for: selected) }
            }
            .buttonStyle(.bordered)
            .tint(membership == .all ? .accentColor : nil)
            .controlSize(.mini)
          }
        }
      }

      queueMovementRow(for: selected, includeCountInHelp: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  func batchBadge(_ text: String, tint: Color) -> some View {
    Text(text)
      .font(.caption2.weight(.semibold).monospacedDigit())
      .padding(.horizontal, 6.5)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint.opacity(0.14)))
      .foregroundStyle(tint)
  }

}

private struct TorrentCategoryCardView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme

  let targets: [Torrent]

  @State private var isConfirmingAutoManageEnable = false

  var body: some View {
    let categories = Set(targets.compactMap(\.category))
    let commonCategory: String? = categories.count == 1 ? categories.first : nil
    let hasMixed =
      categories.count > 1
      || (categories.count == 1 && targets.contains(where: \.isUncategorized))
    let autoValues = Set(targets.compactMap(\.autoManaged))
    let autoLabel: String =
      autoValues.count == 1
      ? (autoValues.first == true ? L10n.string("On") : L10n.string("Off"))
      : (autoValues.isEmpty ? L10n.string("Unknown") : L10n.string("Mixed"))

    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Category")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Button("Manage…") {
          appState.openCategoryManager(editing: commonCategory)
        }
        .buttonStyle(.plain)
        .font(.caption2)
        .foregroundStyle(Color.accentColor)
      }

      HStack(spacing: 6) {
        Menu {
          Button {
            Task { await appState.setCategory(nil, for: targets) }
          } label: {
            HStack {
              Text("Uncategorized")
              if !hasMixed && commonCategory == nil {
                Image(systemName: "checkmark")
              }
            }
          }

          if !appState.serverCategories.isEmpty {
            Divider()
            ForEach(appState.serverCategories) { category in
              Button {
                Task { await appState.setCategory(category.name, for: targets) }
              } label: {
                HStack {
                  Text(category.name)
                  if !hasMixed && commonCategory == category.name {
                    Image(systemName: "checkmark")
                  }
                }
              }
            }
          }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: commonCategory != nil ? "folder.fill" : "folder")
              .font(.caption2)
            Text(
              hasMixed
                ? L10n.string("Mixed")
                : (commonCategory ?? L10n.string("Uncategorized"))
            )
            .font(.caption)
            .lineLimit(1)
            Spacer()
            Image(systemName: "chevron.up.chevron.down")
              .font(.system(size: 8))
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        }
        .menuStyle(.borderlessButton)

        Menu {
          Button("Enable Auto Management…") {
            isConfirmingAutoManageEnable = true
          }
          Button("Disable Auto Management") {
            Task { await appState.setAutoManagement(false, for: targets) }
          }
        } label: {
          Text(L10n.format("Auto TMM: %@", autoLabel))
            .font(.caption2)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme))
    )
    .confirmationDialog(
      L10n.string("Enable Auto Management?"),
      isPresented: $isConfirmingAutoManageEnable,
      titleVisibility: .visible
    ) {
      Button("Enable Auto Management") {
        Task { await appState.setAutoManagement(true, for: targets) }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        L10n.format(
          "Enabling automatic torrent management on %lld torrent(s) may move their files on disk.",
          targets.count
        )
      )
    }
  }
}
