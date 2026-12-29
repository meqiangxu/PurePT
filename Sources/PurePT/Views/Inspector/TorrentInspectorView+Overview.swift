import AppKit
import PurePTCore
import SwiftUI

extension TorrentInspectorView {
  // MARK: - Overview Tab

  func overviewTab(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if let msg = TorrentInspectorPresentation.overviewErrorMessage(for: torrent) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.white)
            Text(torrent.errorCategoryLabel)
              .font(.caption.weight(.bold))
              .foregroundStyle(.white)
          }
          Text(msg)
            .font(.caption)
            .foregroundStyle(.white)
            .textSelection(.enabled)

          if let diagnosis = TorrentInspectorPresentation.overviewErrorDiagnosis(for: torrent) {
            VStack(alignment: .leading, spacing: 3) {
              Text(diagnosis.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
              Text(diagnosis.explanation)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.92))
              Text(L10n.format("Next Step: %@", diagnosis.action))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.18)))
          }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.red.opacity(0.88)))
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("Progress")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Text(Formatters.percent(torrent.displayedProgress))
            .font(.caption.weight(.semibold).monospacedDigit())
        }
        ProgressView(value: torrent.displayedProgress)
          .tint(torrent.hasError ? .red : (torrent.status == .seed ? .green : .blue))
      }

      PieceMapCardView(
        pieceMap: appState.cachedPieceMap(for: torrent),
        expectedPieceCount: torrent.pieceCount,
        expectedPieceSize: torrent.pieceSize,
        isLoading: appState.isLoadingSelectedTorrentPieceMap,
        accentColor: torrent.hasError ? .red : (torrent.status == .seed ? .green : .blue)
      )

      InspectorThroughputSparklineCard(torrent: torrent)

      LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
        metricTile(title: "Total Size", value: Formatters.bytes(torrent.effectiveTotalBytes))
        metricTile(title: "Share Ratio", value: Formatters.ratio(torrent.uploadRatio))
        metricTile(title: "Downloaded", value: Formatters.bytes(torrent.downloadedEver))
        metricTile(title: "Uploaded", value: Formatters.bytes(torrent.uploadedEver))
        metricTile(title: "Download Speed", value: Formatters.compactSpeed(torrent.rateDownload))
        metricTile(title: "Upload Speed", value: Formatters.compactSpeed(torrent.rateUpload))
        metricTile(title: "ETA", value: Formatters.eta(torrent.eta))
        metricTile(
          title: "Peers",
          value: "\(torrent.peersConnected) "
            + "(↓\(torrent.peersSendingToUs) ↑\(torrent.peersGettingFromUs))"
        )
        metricTile(
          title: "Seeding Time",
          value: (torrent.secondsSeeding > 0 || torrent.isCompleted)
            ? Formatters.hoursDuration(torrent.secondsSeeding) : "—"
        )
        metricTile(
          title: "Download Time",
          value: torrent.secondsDownloading > 0
            ? Formatters.duration(torrent.secondsDownloading) : "—"
        )
      }

      hitAndRunAndTargetsCard(for: torrent)

      bandwidthAndQueueCard(for: torrent)

      if appState.supportsCategories {
        categoryCard(for: [torrent])
      }

      labelsCard(for: [torrent])

      // Save path card
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("Save Path")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          if isLoadingFreeSpace && savePathFreeSpace == nil {
            ProgressView()
              .controlSize(.mini)
          }
          Button {
            appState.openMoveDataSheet(for: [torrent])
          } label: {
            Label("Move...", systemImage: "folder.badge.gearshape")
              .font(.caption2)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .help("Move Data or Relink Location")

          Button {
            copyToPasteboard(torrent.downloadDir)
          } label: {
            Image(systemName: "doc.on.doc")
              .font(.caption)
          }
          .buttonStyle(.plain)
          .help("Copy Save Path")
          .accessibilityLabel(L10n.string("Copy Save Path"))

          if appState.resolveTorrentRootLocation(for: torrent) != nil {
            Button {
              Task { await appState.revealTorrentInFinder(torrent) }
            } label: {
              Image(systemName: "folder")
                .font(.caption)
            }
            .buttonStyle(.plain)
            .help("Reveal in Finder")
            .accessibilityLabel(L10n.string("Reveal in Finder"))
          }
        }

        Text(torrent.downloadDir.isEmpty ? "—" : torrent.downloadDir)
          .font(.system(size: 11.5, design: .monospaced))
          .textSelection(.enabled)
          .foregroundStyle(.primary)

        if let space = savePathFreeSpace {
          savePathFreeSpaceRow(space: space, torrent: torrent)
        }

        if let hardlinkSummary, hardlinkSummary.availability == .inspected {
          hardlinkOverviewRow(summary: hardlinkSummary)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

      // Added, Completed, Activity & Hash metadata
      VStack(alignment: .leading, spacing: 6) {
        infoRow(label: "Added", value: Formatters.absoluteDate(torrent.addedDate))
        if torrent.doneDate > 0 {
          infoRow(label: "Completed", value: Formatters.absoluteDate(torrent.doneDate))
        }
        if torrent.activityDate > 0 {
          infoRow(label: "Activity", value: Formatters.relativeDate(torrent.activityDate))
            .help(Formatters.absoluteDate(torrent.activityDate))
        }
        if !torrent.hashString.isEmpty {
          HStack(alignment: .top) {
            Text("Hash")
              .font(.caption)
              .foregroundStyle(.secondary)
              .frame(width: 68, alignment: .leading)
            Text(torrent.hashString)
              .font(.system(size: 11, design: .monospaced))
              .textSelection(.enabled)
              .lineLimit(2)
            Spacer()
            Button {
              copyToPasteboard(torrent.hashString)
            } label: {
              Image(systemName: "doc.on.doc")
                .font(.caption2)
            }
            .buttonStyle(.plain)
            .help("Copy Info Hash")
            .accessibilityLabel(L10n.string("Copy Info Hash"))
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
    }
  }

}
