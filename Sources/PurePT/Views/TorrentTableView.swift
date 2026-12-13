import AppKit
import SwiftUI

/// Pure presentation helpers for compact table cells, formatting, and passkey-safe tooltips.
enum TorrentTableCellPresentation {
  static func hasVisibleError(_ torrent: Torrent) -> Bool {
    torrent.hasError || torrent.hasTrackerAnnounceError
  }

  static func errorTooltip(for torrent: Torrent) -> String? {
    if torrent.hasError, let message = torrent.displayErrorMessage {
      let sanitized = NotificationEventTracker.redactSensitiveText(message)
      return "\(torrent.errorCategoryLabel): \(sanitized)"
    }
    if let failingTracker = torrent.trackerStats.first(where: {
      $0.hasAnnounced && !$0.lastAnnounceSucceeded
    }) {
      let host = failingTracker.displayHost
      let result = failingTracker.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
      if !result.isEmpty {
        let sanitized = NotificationEventTracker.redactSensitiveText(result)
        return "\(host): \(sanitized)"
      }
      return L10n.format("Tracker announce failed (%@)", host)
    }
    return nil
  }

  static func statusLabel(for torrent: Torrent) -> String {
    if torrent.hasError {
      return torrent.errorCategoryLabel
    }
    if torrent.hasTrackerAnnounceError {
      return L10n.string("Tracker Error")
    }
    return torrent.status.label
  }

  static func statusTint(for torrent: Torrent) -> Color {
    if hasVisibleError(torrent) {
      return .red
    }
    switch torrent.status {
    case .stopped:
      return .secondary
    case .checkWait, .check:
      return .orange
    case .downloadWait, .download:
      return .blue
    case .seedWait, .seed:
      return .green
    }
  }

  static func peersLabel(for torrent: Torrent) -> String {
    torrent.peersConnected > 0 ? "\(torrent.peersConnected)" : "—"
  }

  static func peersTooltip(for torrent: Torrent) -> String {
    L10n.format(
      "Connected: %lld · Downloading from: %lld · Uploading to: %lld",
      torrent.peersConnected,
      torrent.peersSendingToUs,
      torrent.peersGettingFromUs
    )
  }

  static func speedLabel(for bytesPerSecond: Int64) -> String {
    bytesPerSecond > 0 ? Formatters.compactSpeed(bytesPerSecond) : "—"
  }
}

/// High-density native macOS columnar table view for 500–2,000+ torrents.
struct TorrentTableView<MenuContent: View>: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @ViewBuilder let contextMenuBuilder: ([Torrent]) -> MenuContent

  var body: some View {
    @Bindable var state = appState
    let referenceNow = appState.lastUpdatedAt ?? Date()

    ScrollViewReader { proxy in
      Table(
        appState.filteredTorrents,
        selection: visibleSelectionBinding,
        sortOrder: sortOrderBinding,
        columnCustomization: $state.tableColumnCustomization
      ) {
        // Split 11 columns across two Group blocks to satisfy TableColumnBuilder's 10-child limit.
        Group {
          TableColumn("Name", sortUsing: TorrentSortComparator(column: .name)) { torrent in
            cellContainer(for: torrent, alignment: .leading) {
              nameCell(for: torrent)
            }
            .help(TorrentTableCellPresentation.errorTooltip(for: torrent) ?? torrent.name)
          }
          .width(min: 180, ideal: 280)
          .customizationID("name")

          TableColumn("Size", sortUsing: TorrentSortComparator(column: .size)) { torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(Formatters.compactBytes(torrent.effectiveTotalBytes))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
                .lineLimit(1)
            }
            .help(Formatters.bytes(torrent.effectiveTotalBytes))
          }
          .width(min: 64, ideal: 76, max: 110)
          .customizationID("size")

          TableColumn("Progress", sortUsing: TorrentSortComparator(column: .progress)) { torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              progressCell(for: torrent)
            }
          }
          .width(min: 92, ideal: 114, max: 160)
          .customizationID("progress")

          TableColumn("Status", sortUsing: TorrentSortComparator(column: .status)) { torrent in
            cellContainer(for: torrent, alignment: .leading) {
              statusCell(for: torrent)
            }
            .help(
              TorrentTableCellPresentation.errorTooltip(for: torrent)
                ?? TorrentTableCellPresentation.statusLabel(for: torrent)
            )
          }
          .width(min: 84, ideal: 108, max: 150)
          .customizationID("status")

          TableColumn("Down Speed", sortUsing: TorrentSortComparator(column: .downloadSpeed)) {
            torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(TorrentTableCellPresentation.speedLabel(for: torrent.rateDownload))
                .font(
                  .system(size: 12, weight: torrent.rateDownload > 0 ? .medium : .regular)
                    .monospacedDigit()
                )
                .foregroundStyle(downSpeedColor(for: torrent))
                .lineLimit(1)
            }
          }
          .width(min: 74, ideal: 86, max: 120)
          .customizationID("downSpeed")

          TableColumn("Up Speed", sortUsing: TorrentSortComparator(column: .uploadSpeed)) {
            torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(TorrentTableCellPresentation.speedLabel(for: torrent.rateUpload))
                .font(
                  .system(size: 12, weight: torrent.rateUpload > 0 ? .medium : .regular)
                    .monospacedDigit()
                )
                .foregroundStyle(upSpeedColor(for: torrent))
                .lineLimit(1)
            }
          }
          .width(min: 74, ideal: 86, max: 120)
          .customizationID("upSpeed")
        }

        Group {
          TableColumn("Ratio", sortUsing: TorrentSortComparator(column: .ratio)) { torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(Formatters.ratio(torrent.uploadRatio))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(ratioColor(for: torrent))
                .lineLimit(1)
            }
          }
          .width(min: 52, ideal: 62, max: 90)
          .customizationID("ratio")

          TableColumn("Uploaded", sortUsing: TorrentSortComparator(column: .uploaded)) { torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(
                torrent.uploadedEver > 0 ? Formatters.compactBytes(torrent.uploadedEver) : "—"
              )
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
              .lineLimit(1)
            }
          }
          .width(min: 66, ideal: 78, max: 115)
          .customizationID("uploaded")

          TableColumn("Peers", sortUsing: TorrentSortComparator(column: .peers)) { torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(TorrentTableCellPresentation.peersLabel(for: torrent))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
                .lineLimit(1)
            }
            .help(TorrentTableCellPresentation.peersTooltip(for: torrent))
          }
          .width(min: 54, ideal: 66, max: 95)
          .customizationID("peers")

          TableColumn("Tracker", sortUsing: TorrentSortComparator(column: .tracker)) { torrent in
            cellContainer(for: torrent, alignment: .leading) {
              if let host = torrent.primaryTrackerHost {
                HStack(spacing: 5) {
                  TrackerMonogramBadge(host: host, size: 14)
                  Text(host)
                    .font(.system(size: 12))
                    .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
              } else {
                Text("—")
                  .font(.system(size: 12))
                  .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
                  .lineLimit(1)
              }
            }
            .help(
              TorrentTableCellPresentation.errorTooltip(for: torrent)
                ?? torrent.primaryTrackerHost
                ?? L10n.string("No Tracker")
            )
          }
          .width(min: 95, ideal: 135, max: 240)
          .customizationID("tracker")

          TableColumn("Added", sortUsing: TorrentSortComparator(column: .addedDate)) { torrent in
            cellContainer(for: torrent, alignment: .trailing) {
              Text(Formatters.compactRelativeDate(torrent.addedDate, now: referenceNow))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
                .lineLimit(1)
            }
            .help(Formatters.absoluteDate(torrent.addedDate))
          }
          .width(min: 74, ideal: 90, max: 145)
          .customizationID("added")
        }
      }
      .tableStyle(.inset(alternatesRowBackgrounds: true))
      .contextMenu(forSelectionType: Torrent.ID.self) { ids in
        let targets = appState.contextMenuTargets(forSelectionIDs: ids)
        if targets.isEmpty {
          Button {
            appState.openAddTorrentSheet()
          } label: {
            Label("Add Torrent...", systemImage: "plus")
          }

          Button {
            appState.refreshNow()
          } label: {
            Label("Refresh Now", systemImage: "arrow.clockwise")
          }

          Divider()

          Button {
            appState.resetTableColumnCustomization()
          } label: {
            Label("Reset Table Columns", systemImage: "arrow.counterclockwise")
          }
        } else {
          contextMenuBuilder(targets)
        }
      } primaryAction: { ids in
        guard ids.count == 1, let singleID = ids.first else { return }
        appState.selectSingleTorrent(singleID)
        appState.isInspectorPresented = true
      }
      .onChange(of: appState.keyboardScrollTargetID) { _, targetID in
        guard let targetID else { return }
        proxy.scrollTo(targetID)
      }
      .onHover { hovering in
        appState.setTorrentListHovered(hovering)
      }
      .onDisappear {
        appState.setTorrentListHovered(false)
      }
    }
  }

  private var visibleSelectionBinding: Binding<Set<Torrent.ID>> {
    Binding(
      get: {
        let visibleIDs = Set(appState.filteredTorrents.map(\.id))
        return appState.selectedTorrentIDs.intersection(visibleIDs)
      },
      set: { newValue in
        let visibleIDs = Set(appState.filteredTorrents.map(\.id))
        let currentVisible = appState.selectedTorrentIDs.intersection(visibleIDs)
        guard newValue != currentVisible else { return }
        appState.selectedTorrentIDs = newValue
      }
    )
  }

  private var sortOrderBinding: Binding<[TorrentSortComparator]> {
    Binding(
      get: {
        [
          TorrentSortComparator(
            column: appState.sortOption,
            order: appState.sortAscending ? .forward : .reverse
          )
        ]
      },
      set: { newOrder in
        guard let primary = newOrder.first else { return }
        appState.sortOption = primary.column
        appState.sortAscending = primary.order == .forward
      }
    )
  }

  private func isErrorTinted(_ torrent: Torrent) -> Bool {
    TorrentTableCellPresentation.hasVisibleError(torrent)
      && !appState.selectedTorrentIDs.contains(torrent.id)
  }

  @ViewBuilder
  private func cellContainer<Content: View>(
    for torrent: Torrent,
    alignment: Alignment,
    @ViewBuilder content: () -> Content
  ) -> some View {
    let highlightError = isErrorTinted(torrent)
    content()
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
      .padding(.horizontal, 4)
      .background(
        RoundedRectangle(cornerRadius: 4, style: .continuous)
          .fill(highlightError ? ThemePalette.tableErrorRowFill(for: colorScheme) : Color.clear)
      )
  }

  private func nameCell(for torrent: Torrent) -> some View {
    let hasError = TorrentTableCellPresentation.hasVisibleError(torrent)
    let isProtected = appState.hitAndRunEvaluation(for: torrent).isProtected

    return HStack(spacing: 6) {
      if hasError {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.red)
          .accessibilityLabel(torrent.errorCategoryLabel)
      } else {
        Circle()
          .fill(TorrentTableCellPresentation.statusTint(for: torrent))
          .frame(width: 7, height: 7)
          .accessibilityHidden(true)
      }

      Text(torrent.name)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(isErrorTinted(torrent) ? Color.red : Color.primary)
        .lineLimit(1)
        .truncationMode(.middle)

      if torrent.isPrivate {
        Image(systemName: "lock.fill")
          .font(.system(size: 9))
          .foregroundStyle(.secondary)
          .accessibilityLabel(L10n.string("Private Torrent"))
      }

      if torrent.bandwidthPriority != .normal {
        let isHigh = torrent.bandwidthPriority == .high
        Image(systemName: isHigh ? "chevron.up" : "chevron.down")
          .font(.system(size: 8.5, weight: .bold))
          .foregroundStyle(isHigh ? Color.orange : Color.secondary)
          .accessibilityLabel(
            L10n.format("Bandwidth Priority: %@", torrent.bandwidthPriority.label)
          )
      }

      if isProtected {
        Image(systemName: "hourglass")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(.orange)
          .accessibilityLabel(L10n.string("H&R Protected"))
      }
    }
  }

  private func progressCell(for torrent: Torrent) -> some View {
    let tint = TorrentTableCellPresentation.statusTint(for: torrent)
    let progress = torrent.displayedProgress

    return HStack(spacing: 6) {
      GeometryReader { geo in
        ZStack(alignment: .leading) {
          Capsule()
            .fill(ThemePalette.subtleTrackFill(for: colorScheme))
          Capsule()
            .fill(tint)
            .frame(width: max(progress > 0 ? 3 : 0, geo.size.width * progress))
        }
      }
      .frame(width: 44, height: 4)
      .accessibilityHidden(true)

      Text(Formatters.percent(progress))
        .font(.system(size: 11.5).monospacedDigit())
        .foregroundStyle(isErrorTinted(torrent) ? .red : .secondary)
        .frame(minWidth: 40, alignment: .trailing)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(L10n.string("Progress"))
    .accessibilityValue(AccessibilityFormatter.progressValue(percentDone: progress))
  }

  private func statusCell(for torrent: Torrent) -> some View {
    let tint = TorrentTableCellPresentation.statusTint(for: torrent)
    return HStack(spacing: 5) {
      Circle()
        .fill(tint)
        .frame(width: 6.5, height: 6.5)
        .accessibilityHidden(true)

      Text(TorrentTableCellPresentation.statusLabel(for: torrent))
        .font(.system(size: 12))
        .foregroundStyle(isErrorTinted(torrent) ? Color.red : Color.primary)
        .lineLimit(1)
    }
  }

  private func downSpeedColor(for torrent: Torrent) -> Color {
    if isErrorTinted(torrent) { return .red }
    if appState.selectedTorrentIDs.contains(torrent.id) { return .primary }
    return torrent.rateDownload > 0 ? .blue : .secondary
  }

  private func upSpeedColor(for torrent: Torrent) -> Color {
    if isErrorTinted(torrent) { return .red }
    if appState.selectedTorrentIDs.contains(torrent.id) { return .primary }
    return torrent.rateUpload > 0 ? .green : .secondary
  }

  private func ratioColor(for torrent: Torrent) -> Color {
    if isErrorTinted(torrent) { return .red }
    if appState.selectedTorrentIDs.contains(torrent.id) { return .primary }
    if torrent.uploadRatio >= 1.0 || torrent.uploadRatio == -2 {
      return .green
    }
    if torrent.uploadRatio >= 0.5 {
      return .blue
    }
    return .secondary
  }
}
