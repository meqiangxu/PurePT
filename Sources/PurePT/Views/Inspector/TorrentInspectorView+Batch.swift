import AppKit
import PurePTCore
import SwiftUI

extension TorrentInspectorView {
  // MARK: - Batch Selection Summary & Labels Card

  func batchSelectionSummaryView(for selected: [Torrent]) -> some View {
    let totalSize = selected.reduce(Int64(0)) { $0 + $1.effectiveTotalBytes }
    let completedBytes = selected.reduce(Int64(0)) { $0 + $1.completedBytes }
    let totalDownloadSpeed = selected.reduce(Int64(0)) { $0 + $1.rateDownload }
    let totalUploadSpeed = selected.reduce(Int64(0)) { $0 + $1.rateUpload }
    let totalUploaded = selected.reduce(Int64(0)) { $0 + $1.uploadedEver }
    let totalDownloaded = selected.reduce(Int64(0)) { $0 + $1.downloadedEver }
    let progress =
      totalSize > 0
      ? min(max(Double(completedBytes) / Double(totalSize), 0), 1)
      : (selected.reduce(0.0) { $0 + $1.displayedProgress } / Double(max(1, selected.count)))

    let pausedCount = selected.filter { $0.status.isPaused }.count
    let runningCount = selected.count - pausedCount
    let seedingCount = selected.filter { $0.status.isSeedingGroup }.count
    let downloadingCount = selected.filter { $0.status.isDownloadingGroup }.count
    let errorCount = selected.filter { $0.hasError }.count
    let protectedCount = selected.filter { appState.hitAndRunEvaluation(for: $0).isProtected }.count
    let trackerHosts = Array(Set(selected.compactMap(\.primaryTrackerHost))).sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }

    return VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.format("%lld Torrents Selected", selected.count))
              .font(.system(size: 14, weight: .semibold))
            Text(L10n.format("%@ combined", Formatters.bytes(totalSize)))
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
          if pausedCount > 0 {
            Button {
              Task { await appState.startTorrents(selected) }
            } label: {
              Label("Resume", systemImage: "play.fill")
                .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          if runningCount > 0 {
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
              Text(Formatters.percent(progress))
                .font(.caption.weight(.semibold).monospacedDigit())
            }
            ProgressView(value: progress)
              .tint(errorCount > 0 ? .red : .accentColor)
          }

          LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            metricTile(title: "Total Size", value: Formatters.bytes(totalSize))
            metricTile(title: "Completed", value: Formatters.bytes(completedBytes))
            metricTile(title: "Download Speed", value: Formatters.compactSpeed(totalDownloadSpeed))
            metricTile(title: "Upload Speed", value: Formatters.compactSpeed(totalUploadSpeed))
            metricTile(title: "Total Downloaded", value: Formatters.bytes(totalDownloaded))
            metricTile(title: "Total Uploaded", value: Formatters.bytes(totalUploaded))
          }

          // Status & Guardrail breakdown
          VStack(alignment: .leading, spacing: 6) {
            Text("Selection Breakdown")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            HStack(spacing: 6) {
              if seedingCount > 0 {
                batchBadge(L10n.format("%lld Seeding", seedingCount), tint: .green)
              }
              if downloadingCount > 0 {
                batchBadge(L10n.format("%lld Active DL", downloadingCount), tint: .blue)
              }
              if pausedCount > 0 {
                batchBadge(L10n.format("%lld Paused", pausedCount), tint: .secondary)
              }
            }

            if protectedCount > 0 || errorCount > 0 {
              HStack(spacing: 6) {
                if protectedCount > 0 {
                  batchBadge(L10n.format("%lld H&R Protected", protectedCount), tint: .orange)
                }
                if errorCount > 0 {
                  batchBadge(L10n.format("%lld Errors", errorCount), tint: .red)
                }
              }
            }
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

          labelsCard(for: selected)

          batchBandwidthAndQueueCard(for: selected)

          let hasAnyTrackers = selected.contains { !$0.trackerStats.isEmpty }
          if !trackerHosts.isEmpty || hasAnyTrackers {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text(L10n.format("Trackers (%lld)", trackerHosts.count))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(.secondary)
                Spacer()
                if hasAnyTrackers {
                  Button("Replace URL...") {
                    appState.openBatchTrackerReplaceSheet(for: selected)
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.mini)
                }
              }

              ForEach(trackerHosts.prefix(8), id: \.self) { host in
                let hostCount = selected.filter {
                  $0.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
                }.count
                HStack(spacing: 6) {
                  TrackerMonogramBadge(host: host, size: 15)
                  Text(host)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer()
                  Text("\(hostCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
              }

              if trackerHosts.count > 8 {
                Text(L10n.format("+%lld more trackers", trackerHosts.count - 8))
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

  func labelsCard(for targets: [Torrent]) -> some View {
    let appliedLabels = TorrentLabelUtility.normalizeList(targets.flatMap(\.labels)).sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }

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
              let membership = appState.labelMembership(label, in: targets)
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

  func batchBandwidthAndQueueCard(for selected: [Torrent]) -> some View {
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
            let membership = appState.priorityMembership(priority, in: selected)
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
