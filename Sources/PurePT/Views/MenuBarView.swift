import AppKit
import SwiftUI

struct MenuBarLabelView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let isConnected = appState.connectionState.isConnected
    let uploadSpeed = appState.totalUploadSpeed
    let downloadSpeed = appState.totalDownloadSpeed
    let symbolName = MenuBarStatusImageRenderer.symbolName(
      isConnected: isConnected,
      isPTSafe: appState.isPTSafe,
      isTurtleModeEnabled: appState.isTurtleModeEnabled
    )
    let summary = MenuBarStatusImageRenderer.accessibilitySummary(
      isConnected: isConnected,
      uploadSpeed: uploadSpeed,
      downloadSpeed: downloadSpeed,
      isPTSafe: appState.isPTSafe,
      isTurtleModeEnabled: appState.isTurtleModeEnabled
    )

    if MenuBarStatusImageRenderer.shouldCollapseToIconOnly(
      mode: appState.menuBarDisplayMode,
      isConnected: isConnected,
      uploadSpeed: uploadSpeed,
      downloadSpeed: downloadSpeed
    ) {
      Image(systemName: symbolName)
        .accessibilityLabel(summary)
    } else if !isConnected {
      HStack(spacing: 4) {
        Image(systemName: "bolt.horizontal.circle")
        Text("Offline")
          .font(.system(size: 12, weight: .medium))
      }
      .accessibilityLabel(summary)
    } else {
      let spec = MenuBarRenderSpec(
        mode: appState.menuBarDisplayMode,
        isConnected: isConnected,
        uploadSpeed: uploadSpeed,
        downloadSpeed: downloadSpeed,
        isPTSafe: appState.isPTSafe,
        isTurtleModeEnabled: appState.isTurtleModeEnabled,
        backingScale: displayScale
      )
      Image(nsImage: MenuBarStatusImageRenderer.renderImage(for: spec))
        .accessibilityLabel(summary)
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
          .accessibilityLabel(L10n.string("Connection Status"))
          .accessibilityValue(
            AccessibilityFormatter.connectionStatusValue(
              isActiveProfile: true,
              isConnected: appState.connectionState.isConnected,
              isConnecting: appState.connectionState == .connecting
            )
          )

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
        let historySamples = appState.globalThroughputHistory.samples
        HStack(spacing: 8) {
          speedCard(
            title: "Upload",
            speed: Formatters.compactSpeed(appState.totalUploadSpeed),
            capLabel: appState.sessionConfig?.effectiveUploadCapKBps.map {
              L10n.format("Cap %@", Formatters.speedLimitKBps($0))
            },
            symbol: "arrow.up",
            tint: ThroughputPalette.upload,
            samples: historySamples,
            metric: .upload
          )
          speedCard(
            title: "Download",
            speed: Formatters.compactSpeed(appState.totalDownloadSpeed),
            capLabel: appState.sessionConfig?.effectiveDownloadCapKBps.map {
              L10n.format("Cap %@", Formatters.speedLimitKBps($0))
            },
            symbol: "arrow.down",
            tint: ThroughputPalette.download,
            samples: historySamples,
            metric: .download
          )
        }
        .fixedSize(horizontal: false, vertical: true)

        turtleModeToggleButton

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
          Text(appState.connectionState.errorMessage ?? L10n.string("Connecting to daemon..."))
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

        menuActionButton(
          title: "Seeding Statistics...",
          symbol: "chart.bar.xaxis",
          shortcut: "⌘⇧S"
        ) {
          openWindow(id: "statistics")
          NSApp.activate(ignoringOtherApps: true)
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
      return L10n.format("%@ · Connected", appState.selectedProfile.name)
    case .connecting:
      return L10n.format("%@ · Connecting...", appState.selectedProfile.name)
    case .disconnected:
      return L10n.format("%@ · Disconnected", appState.selectedProfile.name)
    }
  }

  @ViewBuilder
  private var ptSafetyBadge: some View {
    if let safe = appState.isPTSafe {
      HStack(spacing: 3) {
        Image(systemName: safe ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
          .font(.system(size: 10))
          .accessibilityHidden(true)
        Text(safe ? L10n.string("PT Safe") : L10n.string("Warning"))
          .font(.system(size: 10, weight: .semibold))
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 2.5)
      .background(Capsule().fill(safe ? Color.green.opacity(0.14) : Color.orange.opacity(0.16)))
      .foregroundStyle(safe ? Color.green : Color.orange)
      .accessibilityElement(children: .combine)
      .accessibilityLabel(L10n.string("Private Tracker Safety Guard"))
      .accessibilityValue(
        AccessibilityFormatter.ptSafetyValue(isConnected: true, isPTSafe: safe)
      )
    }
  }

  private var turtleModeToggleButton: some View {
    let isEnabled = appState.isTurtleModeEnabled
    let altCapsSubtitle: String? = appState.sessionConfig.map { config in
      let downCap = Formatters.speedLimitKBps(config.altSpeedDown)
      let upCap = Formatters.speedLimitKBps(config.altSpeedUp)
      return "↓ \(downCap) · ↑ \(upCap)"
    }
    let badgeFill: Color = isEnabled ? Color.teal.opacity(0.22) : Color.primary.opacity(0.08)
    let cardFill: Color = isEnabled ? Color.teal.opacity(0.13) : Color.primary.opacity(0.05)
    let borderColor: Color = isEnabled ? Color.teal.opacity(0.4) : Color.primary.opacity(0.08)
    let foreground: Color = isEnabled ? Color.teal : Color.primary

    return Button {
      Task { await appState.toggleTurtleMode() }
    } label: {
      HStack(spacing: 7) {
        Image(systemName: isEnabled ? "tortoise.fill" : "tortoise")
          .font(.system(size: 12, weight: .semibold))
        VStack(alignment: .leading, spacing: 1) {
          Text(
            isEnabled
              ? L10n.string("Turtle Mode Active") : L10n.string("Turtle Mode (Alt-Speed)")
          )
          .font(.system(size: 11.5, weight: .semibold))
          if let altCapsSubtitle {
            Text(altCapsSubtitle)
              .font(.caption2.monospacedDigit())
              .opacity(0.85)
          }
        }
        Spacer()
        Text(isEnabled ? L10n.string("ON") : L10n.string("OFF"))
          .font(.system(size: 10, weight: .bold))
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Capsule().fill(badgeFill))
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 7)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardFill))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(borderColor, lineWidth: 0.75)
      )
      .foregroundStyle(foreground)
    }
    .buttonStyle(.plain)
    .disabled(appState.isUpdatingGlobalBandwidth)
    .accessibilityLabel(L10n.string("Turtle Mode"))
    .accessibilityValue(isEnabled ? L10n.string("Enabled") : L10n.string("Disabled"))
  }

  private func speedCard(
    title: String,
    speed: String,
    capLabel: String? = nil,
    symbol: String,
    tint: Color,
    samples: [ThroughputSample],
    metric: ThroughputMetric
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.system(size: 9.5, weight: .bold))
          .foregroundStyle(tint)
        Text(L10n.string(title))
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      Text(speed)
        .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
        .lineLimit(1)
      if let capLabel {
        Text(capLabel)
          .font(.system(size: 9.5, weight: .medium).monospacedDigit())
          .foregroundStyle(appState.isTurtleModeEnabled ? Color.teal : Color.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
      SingleMetricSparklineView(
        samples: samples,
        metric: metric,
        tint: tint,
        height: 26
      )
    }
    .padding(9)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
  }

  private func statItem(label: String, value: String, tint: Color = .primary) -> some View {
    HStack(spacing: 4) {
      Text(L10n.string(label))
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
        Text(L10n.string(title))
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
