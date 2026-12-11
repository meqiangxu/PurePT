import AppKit
import SwiftUI

struct MenuBarLabelView: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    HStack(spacing: 5) {
      if appState.connectionState.isConnected {
        Image(
          systemName: appState.isPTSafe == false
            ? "exclamationmark.shield.fill" : "arrow.up.arrow.down.circle.fill")
        let upSpeed = Formatters.compactSpeed(appState.totalUploadSpeed)
        let downSpeed = Formatters.compactSpeed(appState.totalDownloadSpeed)
        Text("↑ \(upSpeed)  ↓ \(downSpeed)")
          .font(.system(size: 12, weight: .medium).monospacedDigit())
      } else {
        Image(systemName: "bolt.horizontal.circle")
        Text("Offline")
          .font(.system(size: 12, weight: .medium))
      }
    }
  }
}

struct MenuBarView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      // Header
      HStack(spacing: 8) {
        Circle()
          .fill(statusColor)
          .frame(width: 8, height: 8)

        VStack(alignment: .leading, spacing: 1) {
          Text("PurePT")
            .font(.system(size: 13.5, weight: .semibold))
          Text(statusSubtitle)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

        Spacer()

        ptSafetyBadge
      }

      // Live speeds & counts
      if appState.connectionState.isConnected {
        HStack(spacing: 8) {
          speedCard(
            title: "Upload",
            speed: Formatters.compactSpeed(appState.totalUploadSpeed),
            symbol: "arrow.up",
            tint: .green
          )
          speedCard(
            title: "Download",
            speed: Formatters.compactSpeed(appState.totalDownloadSpeed),
            symbol: "arrow.down",
            tint: .blue
          )
        }

        let protectedCount = appState.protectedTorrentCount
        HStack(spacing: 12) {
          statItem(label: "Active", value: "\(appState.activeCount)")
          statItem(label: "Total", value: "\(appState.torrents.count)")
          if protectedCount > 0 {
            statItem(label: "H&R", value: "\(protectedCount)", tint: .orange)
          }
          if appState.errorCount > 0 {
            statItem(label: "Errors", value: "\(appState.errorCount)", tint: .red)
          }
          Spacer()
        }
        .padding(.horizontal, 2)

        // Quick Pause All / Resume All
        HStack(spacing: 8) {
          Button {
            Task {
              await appState.pauseAllTorrents()
              if appState.pendingPauseConfirmation != nil {
                openMainWindow()
              }
            }
          } label: {
            Label("Pause All", systemImage: "pause.fill")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button {
            Task { await appState.startAllTorrents() }
          } label: {
            Label("Resume All", systemImage: "play.fill")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if let notice = appState.actionNotice {
          menuBarNoticeRow(notice)
        }
      } else {
        VStack(alignment: .leading, spacing: 8) {
          Text(appState.connectionState.errorMessage ?? "Connecting to daemon...")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(3)

          Button {
            appState.refreshNow()
          } label: {
            Label("Retry Connection", systemImage: "arrow.clockwise")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
      }

      Divider()

      // Navigation & App actions
      VStack(spacing: 4) {
        menuActionButton(title: "Add Torrent...", symbol: "plus.circle", shortcut: "⌘O") {
          openMainWindow()
          appState.openAddTorrentSheet()
        }

        menuActionButton(title: "Open PurePT", symbol: "macwindow") {
          openMainWindow()
        }

        menuActionButton(title: "Settings...", symbol: "gearshape", shortcut: "⌘,") {
          NSApp.activate(ignoringOtherApps: true)
          openSettings()
        }

        Divider()
          .padding(.vertical, 2)

        menuActionButton(title: "Quit PurePT", symbol: "power", shortcut: "⌘Q") {
          NSApp.terminate(nil)
        }
      }
    }
    .padding(14)
    .frame(width: 280)
  }

  private var statusColor: Color {
    switch appState.connectionState {
    case .connected: return .green
    case .connecting: return .orange
    case .disconnected: return .red
    }
  }

  private var statusSubtitle: String {
    switch appState.connectionState {
    case .connected:
      return "\(appState.selectedProfile.name) · Connected"
    case .connecting:
      return "\(appState.selectedProfile.name) · Connecting..."
    case .disconnected:
      return "\(appState.selectedProfile.name) · Disconnected"
    }
  }

  @ViewBuilder
  private var ptSafetyBadge: some View {
    if let safe = appState.isPTSafe {
      HStack(spacing: 3) {
        Image(systemName: safe ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
          .font(.system(size: 10))
        Text(safe ? "PT Safe" : "Warning")
          .font(.system(size: 10, weight: .semibold))
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 2.5)
      .background(Capsule().fill(safe ? Color.green.opacity(0.14) : Color.orange.opacity(0.16)))
      .foregroundStyle(safe ? Color.green : Color.orange)
    }
  }

  private func speedCard(title: String, speed: String, symbol: String, tint: Color) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.system(size: 9.5, weight: .bold))
          .foregroundStyle(tint)
        Text(title)
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      Text(speed)
        .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
        .lineLimit(1)
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
  }

  private func statItem(label: String, value: String, tint: Color = .primary) -> some View {
    HStack(spacing: 4) {
      Text(label)
        .font(.caption)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.caption.weight(.semibold).monospacedDigit())
        .foregroundStyle(tint)
    }
  }

  private func menuBarNoticeRow(_ notice: ActionNotice) -> some View {
    let icon: String
    let tint: Color
    switch notice.style {
    case .info:
      icon = "info.circle.fill"
      tint = .blue
    case .success:
      icon = "checkmark.circle.fill"
      tint = .green
    case .warning:
      icon = "exclamationmark.triangle.fill"
      tint = .orange
    case .error:
      icon = "xmark.octagon.fill"
      tint = .red
    }

    return HStack(alignment: .top, spacing: 6) {
      Image(systemName: icon)
        .font(.system(size: 10.5))
        .foregroundStyle(tint)
      Text(notice.message)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.primary)
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 7).fill(tint.opacity(0.12)))
    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(tint.opacity(0.3), lineWidth: 0.5))
  }

  private func menuActionButton(
    title: String,
    symbol: String,
    shortcut: String? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: symbol)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .frame(width: 16)
        Text(title)
          .font(.system(size: 12.5))
        Spacer()
        if let shortcut {
          Text(shortcut)
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func openMainWindow() {
    openWindow(id: "main")
    NSApp.activate(ignoringOtherApps: true)
  }
}
