import AppKit
import SwiftUI

struct TorrentListView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.openSettings) private var openSettings
  @State private var copiedInstallCommand = false

  var body: some View {
    VStack(spacing: 0) {
      listHeaderBar

      Divider()

      Group {
        switch appState.connectionState {
        case .connecting where appState.torrents.isEmpty:
          connectingStateView
        case .disconnected(let errorMessage):
          disconnectedStateView(errorMessage: errorMessage)
        default:
          if appState.torrents.isEmpty {
            emptyDaemonStateView
          } else if appState.filteredTorrents.isEmpty {
            emptyFilterStateView
          } else {
            torrentScrollList
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }

  private var listHeaderBar: some View {
    @Bindable var state = appState

    return HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
          Text(appState.selectedFilter.rawValue)
            .font(.system(size: 14, weight: .semibold))
          Text("\(appState.filteredTorrents.count)")
            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }

        if appState.connectionState.isConnected {
          Text("\(appState.selectedProfile.name) · \(appState.selectedProfile.displayAddress)")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
      }

      Spacer()

      if appState.errorCount > 0 && appState.selectedFilter != .errors {
        Button {
          appState.selectedFilter = .errors
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 10.5))
            Text("\(appState.errorCount) Tracker \(appState.errorCount == 1 ? "Error" : "Errors")")
              .font(.system(size: 11, weight: .semibold).monospacedDigit())
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Capsule().fill(Color.red.opacity(0.14)))
          .foregroundStyle(.red)
        }
        .buttonStyle(.plain)
      }

      // Inline compact search field
      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        TextField("Filter by name, tracker, or error...", text: $state.searchQuery)
          .textFieldStyle(.plain)
          .font(.system(size: 12))
          .frame(width: 195)

        if !appState.searchQuery.isEmpty {
          Button {
            appState.searchQuery = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(Color(nsColor: .controlBackgroundColor))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
      )

      // Sort menu
      Menu {
        ForEach(TorrentSortOption.allCases) { option in
          Button {
            if appState.sortOption == option {
              appState.sortAscending.toggle()
            } else {
              appState.sortOption = option
              appState.sortAscending = option.defaultAscending
            }
          } label: {
            HStack {
              Text(option.rawValue)
              if appState.sortOption == option {
                Image(systemName: appState.sortAscending ? "chevron.up" : "chevron.down")
              }
            }
          }
        }

        Divider()

        Button {
          appState.sortAscending.toggle()
        } label: {
          Label(
            appState.sortAscending ? "Order: Ascending" : "Order: Descending",
            systemImage: appState.sortAscending ? "arrow.up" : "arrow.down"
          )
        }
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "arrow.up.arrow.down")
            .font(.system(size: 11))
          Text(appState.sortOption.rawValue)
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
        )
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
  }

  private var torrentScrollList: some View {
    ScrollView {
      LazyVStack(spacing: 8) {
        ForEach(appState.filteredTorrents) { torrent in
          TorrentRowView(
            torrent: torrent,
            hitAndRunEvaluation: appState.hitAndRunEvaluation(for: torrent),
            isSelected: appState.selectedTorrentID == torrent.id,
            onToggleStartPause: {
              Task { await appState.toggleStartPause(for: torrent) }
            },
            onReannounce: {
              Task { await appState.reannounceTorrent(torrent) }
            }
          )
          .onTapGesture(count: 2) {
            appState.selectedTorrentID = torrent.id
            appState.isInspectorPresented = true
          }
          .onTapGesture {
            appState.selectedTorrentID = torrent.id
          }
          .contextMenu {
            torrentContextMenu(for: torrent)
          }
        }
      }
      .padding(14)
    }
  }

  @ViewBuilder
  private func torrentContextMenu(for torrent: Torrent) -> some View {
    Button {
      Task { await appState.toggleStartPause(for: torrent) }
    } label: {
      Label(
        torrent.status.isPaused ? "Resume" : "Pause",
        systemImage: torrent.status.isPaused ? "play.fill" : "pause.fill"
      )
    }

    Button {
      Task { await appState.reannounceTorrent(torrent) }
    } label: {
      Label("Reannounce to Tracker", systemImage: "antenna.radiowaves.left.and.right")
    }

    Button {
      Task { await appState.verifyTorrent(torrent) }
    } label: {
      Label("Verify Local Data", systemImage: "checkmark.seal")
    }

    Divider()

    Button {
      appState.selectedTorrentID = torrent.id
      appState.isInspectorPresented = true
    } label: {
      Label("Inspect Details", systemImage: "sidebar.right")
    }

    if appState.selectedProfile.isLocal && !torrent.downloadDir.isEmpty {
      Button {
        let targetPath = URL(fileURLWithPath: torrent.downloadDir)
          .appendingPathComponent(torrent.name)
        if FileManager.default.fileExists(atPath: targetPath.path) {
          NSWorkspace.shared.activateFileViewerSelecting([targetPath])
        } else {
          NSWorkspace.shared.open(URL(fileURLWithPath: torrent.downloadDir))
        }
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
    }

    Button {
      copyToPasteboard(torrent.name)
    } label: {
      Label("Copy Title", systemImage: "doc.on.doc")
    }

    if !torrent.downloadDir.isEmpty {
      Button {
        copyToPasteboard(torrent.downloadDir)
      } label: {
        Label("Copy Save Path", systemImage: "folder.badge.gearshape")
      }
    }

    Divider()

    Button(role: .destructive) {
      appState.requestRemoveTorrent(torrent)
    } label: {
      Label("Remove Torrent...", systemImage: "trash")
    }
  }

  private var connectingStateView: some View {
    VStack(spacing: 12) {
      ProgressView()
        .controlSize(.regular)
      Text("Connecting to \(appState.selectedProfile.name)...")
        .font(.headline)
      Text(appState.selectedProfile.displayAddress)
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func disconnectedStateView(errorMessage: String) -> some View {
    ScrollView {
      VStack(spacing: 20) {
        VStack(spacing: 10) {
          Image(systemName: "bolt.horizontal.circle")
            .font(.system(size: 42, weight: .light))
            .foregroundStyle(.secondary)

          Text("Disconnected from Transmission")
            .font(.title3.weight(.semibold))

          Text(errorMessage)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)
        }

        HStack(spacing: 10) {
          Button {
            appState.refreshNow()
          } label: {
            Label("Retry Connection", systemImage: "arrow.clockwise")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.large)

          if appState.selectedProfile.isLocal,
            case .installedNotRunning = appState.localDaemonStatus
          {
            Button {
              Task { await appState.startLocalDaemonViaBrew() }
            } label: {
              if appState.isStartingLocalDaemon {
                ProgressView()
                  .controlSize(.small)
              } else {
                Label("Start Local Daemon", systemImage: "play.fill")
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(appState.isStartingLocalDaemon)
          }

          Button {
            openSettings()
          } label: {
            Label("Server Settings", systemImage: "gearshape")
          }
          .buttonStyle(.bordered)
          .controlSize(.large)
        }

        if appState.selectedProfile.isLocal {
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
              Image(systemName: "terminal")
                .foregroundStyle(.secondary)
              Text("Quick Local Setup (macOS Homebrew)")
                .font(.subheadline.weight(.semibold))
              Spacer()
              Text(appState.localDaemonStatus.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Text(
              "PurePT communicates with transmission-daemon on 127.0.0.1:9091 for 100% "
                + "tracker whitelist compliance. Run this in Terminal:"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
              Text(DaemonManager.installCommand)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.primary)

              Spacer()

              Button {
                copyToPasteboard(DaemonManager.installCommand)
                copiedInstallCommand = true
                Task {
                  try? await Task.sleep(nanoseconds: 2_000_000_000)
                  copiedInstallCommand = false
                }
              } label: {
                Label(
                  copiedInstallCommand ? "Copied" : "Copy",
                  systemImage: copiedInstallCommand ? "checkmark" : "doc.on.doc"
                )
                .font(.caption.weight(.medium))
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
            .padding(10)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
            )
          }
          .padding(16)
          .frame(maxWidth: 560)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color(nsColor: .controlBackgroundColor))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
          )
        }
      }
      .padding(32)
      .frame(maxWidth: .infinity)
    }
  }

  private var emptyDaemonStateView: some View {
    VStack(spacing: 14) {
      Image(systemName: "arrow.down.doc")
        .font(.system(size: 38, weight: .light))
        .foregroundStyle(.secondary)

      Text("No Torrents Yet")
        .font(.title3.weight(.semibold))

      Text("Drop a .torrent file onto this window or click Add Torrent (⌘O) to get started.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 380)

      Button {
        appState.openAddTorrentSheet()
      } label: {
        Label("Add Torrent...", systemImage: "plus")
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .padding(.top, 4)
    }
    .padding(32)
  }

  private var emptyFilterStateView: some View {
    VStack(spacing: 12) {
      Image(systemName: "line.3.horizontal.decrease.circle")
        .font(.system(size: 34, weight: .light))
        .foregroundStyle(.secondary)

      Text("No Matching Torrents")
        .font(.headline)

      Text("Try clearing your search query or switching filter categories.")
        .font(.callout)
        .foregroundStyle(.secondary)

      Button("Show All Torrents") {
        appState.searchQuery = ""
        appState.selectedFilter = .all
      }
      .buttonStyle(.bordered)
    }
    .padding(32)
  }

  private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}
