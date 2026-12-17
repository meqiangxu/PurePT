import AppKit
import PurePTCore
import SwiftUI

extension TorrentInspectorView {
  // MARK: - Trackers Tab

  func trackersTab(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Button {
          appState.openAddTrackerEditor(for: torrent)
        } label: {
          Label("Add Tracker", systemImage: "plus")
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        if !torrent.trackerStats.isEmpty {
          Button {
            appState.openBatchTrackerReplaceSheet(for: [torrent])
          } label: {
            Label("Replace URL...", systemImage: "arrow.triangle.2.circlepath")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        Spacer()
      }

      if torrent.trackerStats.isEmpty {
        Text("No tracker statistics reported by daemon.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.vertical, 20)
      } else {
        ForEach(torrent.trackerStats) { tracker in
          VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
              TrackerMonogramPill(host: tracker.displayHost, compact: false)
              Spacer()
              Text(L10n.format("Tier %lld", tracker.tier))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.primary.opacity(0.06)))

              trackerStatusBadge(tracker)

              Button {
                appState.openEditTrackerEditor(for: torrent, tracker: tracker)
              } label: {
                Image(systemName: "pencil")
                  .font(.caption)
              }
              .buttonStyle(.borderless)
              .help(L10n.string("Edit Tracker"))
              .accessibilityLabel(L10n.string("Edit Tracker"))

              Button(role: .destructive) {
                pendingTrackerRemoval = PendingTrackerRemoval(torrent: torrent, tracker: tracker)
              } label: {
                Image(systemName: "trash")
                  .font(.caption)
              }
              .buttonStyle(.borderless)
              .help(L10n.string("Remove Tracker"))
              .accessibilityLabel(L10n.string("Remove Tracker"))
            }

            Text(TorrentInspectorPresentation.trackerAnnounceURL(for: tracker))
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .textSelection(.enabled)

            if let announceResult = TorrentInspectorPresentation.trackerAnnounceResult(
              for: tracker
            ) {
              VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 5) {
                  Image(
                    systemName: tracker.lastAnnounceSucceeded
                      ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                  )
                  .font(.caption)
                  .foregroundStyle(tracker.lastAnnounceSucceeded ? Color.green : Color.red)
                  Text(announceResult)
                    .font(.caption)
                    .foregroundStyle(tracker.lastAnnounceSucceeded ? Color.secondary : Color.red)
                    .textSelection(.enabled)
                }

                if let diagnosis = TorrentInspectorPresentation.trackerErrorDiagnosis(for: tracker)
                {
                  VStack(alignment: .leading, spacing: 2) {
                    Text(diagnosis.title)
                      .font(.caption.weight(.semibold))
                      .foregroundStyle(.primary)
                    Text(diagnosis.explanation)
                      .font(.caption2)
                      .foregroundStyle(.secondary)
                    Text(L10n.format("Next Step: %@", diagnosis.action))
                      .font(.caption2.weight(.medium))
                      .foregroundStyle(.primary)
                  }
                  .padding(.top, 2)
                }
              }
              .padding(7)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(
                RoundedRectangle(cornerRadius: 6)
                  .fill(
                    tracker.lastAnnounceSucceeded
                      ? Color.primary.opacity(0.04) : Color.red.opacity(0.1))
              )
            }

            HStack(spacing: 12) {
              trackerStatPill(
                label: "Seeders",
                value: tracker.seederCount >= 0 ? "\(tracker.seederCount)" : "—"
              )
              trackerStatPill(
                label: "Leechers",
                value: tracker.leecherCount >= 0 ? "\(tracker.leecherCount)" : "—")
              trackerStatPill(
                label: "Snatched",
                value: tracker.downloadCount >= 0 ? "\(tracker.downloadCount)" : "—")
            }

            HStack {
              Text(L10n.format("Last: %@", Formatters.relativeDate(tracker.lastAnnounceTime)))
              Spacer()
              Text(L10n.format("Next: %@", Formatters.relativeDate(tracker.nextAnnounceTime)))
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
          }
          .padding(10)
          .background(
            RoundedRectangle(cornerRadius: 9).fill(ThemePalette.cardFill(for: colorScheme))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 9)
              .strokeBorder(
                (!tracker.lastAnnounceSucceeded && tracker.hasAnnounced)
                  ? Color.red.opacity(0.35) : Color.primary.opacity(0.07),
                lineWidth: 0.75
              )
          )
        }
      }
    }
  }

}
