import AppKit
import PurePTCore
import SwiftUI

extension TorrentInspectorView {
  // MARK: - Peers Tab

  func peersTab(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(
          L10n.format(
            "%lld connected · ↓%lld · ↑%lld",
            torrent.peersConnected,
            torrent.peersSendingToUs,
            torrent.peersGettingFromUs
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        Spacer()
        Button {
          Task { await appState.refreshSelectedTorrentPeers() }
        } label: {
          Image(systemName: "arrow.clockwise")
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .help("Refresh peer list")
        .accessibilityLabel(L10n.string("Refresh peer list"))
      }

      if torrent.peers.isEmpty {
        VStack(spacing: 6) {
          Text(
            torrent.peersConnected == 0
              ? L10n.string("No active peers connected")
              : L10n.string("Loading peer details...")
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
      } else {
        ForEach(torrent.peers) { peer in
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              Text(peer.clientName)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
              Spacer()
              if peer.isEncrypted {
                Text("ENC")
                  .font(.system(size: 9, weight: .bold))
                  .padding(.horizontal, 4)
                  .padding(.vertical, 1)
                  .background(Capsule().fill(Color.green.opacity(0.15)))
                  .foregroundStyle(.green)
              }
              if peer.isUTP {
                Text("uTP")
                  .font(.system(size: 9, weight: .bold))
                  .padding(.horizontal, 4)
                  .padding(.vertical, 1)
                  .background(Capsule().fill(Color.blue.opacity(0.15)))
                  .foregroundStyle(.blue)
              }
              Text(Formatters.percent(peer.progress))
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack {
              Text(peer.formattedEndpoint)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
              Spacer()
              if peer.rateToClient > 0 {
                Text("↓ \(Formatters.compactSpeed(peer.rateToClient))")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.blue)
              }
              if peer.rateToPeer > 0 {
                Text("↑ \(Formatters.compactSpeed(peer.rateToPeer))")
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.green)
              }
            }
          }
          .padding(8)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
        }
      }
    }
  }

}

struct InspectorThroughputSparklineCard: View {
  let torrent: Torrent

  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let samples = inspectedSamples(for: torrent)
    let peakUpload = samples.reduce(Int64(0)) { max($0, $1.uploadSpeed) }
    let peakDownload = samples.reduce(Int64(0)) { max($0, $1.downloadSpeed) }

    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text("Live Throughput")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)

        Spacer()

        HStack(spacing: 8) {
          HStack(spacing: 3) {
            Image(systemName: "arrow.up")
              .font(.system(size: 9, weight: .bold))
              .foregroundStyle(ThroughputPalette.upload(for: colorScheme))
            Text(Formatters.compactSpeed(torrent.rateUpload))
              .font(.system(size: 11, weight: .semibold).monospacedDigit())
          }

          HStack(spacing: 3) {
            Image(systemName: "arrow.down")
              .font(.system(size: 9, weight: .bold))
              .foregroundStyle(ThroughputPalette.download(for: colorScheme))
            Text(Formatters.compactSpeed(torrent.rateDownload))
              .font(.system(size: 11, weight: .semibold).monospacedDigit())
          }
        }
      }

      DualThroughputSparklineView(samples: samples, height: 54)

      HStack {
        if samples.count >= 2 {
          Text(
            L10n.format(
              "Peak ↑ %@ · ↓ %@",
              Formatters.compactSpeed(peakUpload),
              Formatters.compactSpeed(peakDownload)
            )
          )
          .font(.system(size: 10, weight: .medium).monospacedDigit())
          .foregroundStyle(.secondary)
        } else {
          Text("Collecting samples...")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)
        }
        Spacer()
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  private func inspectedSamples(for torrent: Torrent) -> [ThroughputSample] {
    if appState.inspectedTorrentHistoryIdentityKey == torrent.stableIdentityKey {
      let recorded = appState.inspectedTorrentThroughputHistory.samples
      if !recorded.isEmpty {
        return recorded
      }
    }
    guard appState.connectionState.isConnected else { return [] }
    return [
      ThroughputSample(
        id: 0,
        timestamp: appState.lastUpdatedAt ?? Date(),
        uploadSpeed: torrent.rateUpload,
        downloadSpeed: torrent.rateDownload
      )
    ]
  }
}
