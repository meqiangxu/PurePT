import AppKit
import PurePTCore
import SwiftUI

struct MenuBarLabelView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.displayScale) private var displayScale
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Group {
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
          .renderingMode(.template)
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
          .renderingMode(.template)
          .accessibilityLabel(summary)
      }
    }
    .onAppear {
      appState.registerMainWindowOpener {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
      }
    }
  }
}

enum MenuBarChartRenderingPolicy {
  static func shouldRenderCharts(isPopoverVisible: Bool, isConnected: Bool) -> Bool {
    isPopoverVisible && isConnected
  }
}

private struct MenuBarSparklineSlot: View {
  @Environment(AppState.self) private var appState
  let metric: ThroughputMetric
  let tint: Color
  let isPopoverVisible: Bool

  var body: some View {
    if MenuBarChartRenderingPolicy.shouldRenderCharts(
      isPopoverVisible: isPopoverVisible,
      isConnected: appState.connectionState.isConnected
    ) {
      SingleMetricSparklineView(
        samples: appState.globalThroughputHistory.samples,
        metric: metric,
        tint: tint,
        height: 26
      )
    } else {
      Color.clear
        .frame(height: 26)
    }
  }
}

private struct MenuBarWindowVisibilityObserver: NSViewRepresentable {
  let onVisibilityChanged: (Bool) -> Void

  @MainActor
  final class Coordinator: NSObject {
    var onVisibilityChanged: (Bool) -> Void
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var lastReportedVisibility: Bool?

    init(onVisibilityChanged: @escaping (Bool) -> Void) {
      self.onVisibilityChanged = onVisibilityChanged
    }

    func attach(to view: NSView) {
      let window = view.window
      if observedWindow !== window {
        removeObservers()
        observedWindow = window
        if let window {
          let center = NotificationCenter.default
          let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.didChangeOcclusionStateNotification,
          ]
          observers = names.map { name in
            center.addObserver(forName: name, object: window, queue: .main) {
              [weak self, weak window] _ in
              Task { @MainActor [weak self, weak window] in
                guard let self else { return }
                if name == NSWindow.willCloseNotification {
                  self.report(false)
                } else {
                  self.evaluate(window: window)
                }
              }
            }
          }
        }
      }
      evaluate(window: window)
    }

    private func evaluate(window: NSWindow?) {
      let isVisible =
        window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
      report(isVisible)
    }

    private func report(_ visible: Bool) {
      guard lastReportedVisibility != visible else { return }
      lastReportedVisibility = visible
      onVisibilityChanged(visible)
    }

    func removeObservers() {
      let center = NotificationCenter.default
      for observer in observers {
        center.removeObserver(observer)
      }
      observers.removeAll()
    }
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.removeObservers()
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(onVisibilityChanged: onVisibilityChanged)
  }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    DispatchQueue.main.async {
      context.coordinator.attach(to: view)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.onVisibilityChanged = onVisibilityChanged
    DispatchQueue.main.async {
      context.coordinator.attach(to: nsView)
    }
  }
}

struct MenuBarView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings
  @State private var isPopoverVisible: Bool = false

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

      if let availableUpdate = appState.visibleAvailableUpdate {
        Button {
          appState.presentAvailableUpdateSheet()
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle.fill")
              .font(.caption.weight(.semibold))
            Text(
              L10n.format(
                "Update Available · v%@",
                availableUpdate.latestVersion.description
              )
            )
            .font(.caption.weight(.semibold))
            Spacer()
            Image(systemName: "chevron.right")
              .font(.caption2.weight(.semibold))
          }
          .foregroundStyle(Color.accentColor)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(Color.accentColor.opacity(0.3), lineWidth: 1)
          )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          L10n.format(
            "Update Available: PurePT %@",
            availableUpdate.latestVersion.description
          )
        )
      }

      // Live speeds & counts
      if isPopoverVisible {
        if appState.connectionState.isConnected {
          HStack(spacing: 8) {
            speedCard(
              title: "Upload",
              speed: Formatters.compactSpeed(appState.totalUploadSpeed),
              capLabel: appState.sessionConfig?.effectiveUploadCapKBps.map {
                L10n.format("Cap %@", Formatters.speedLimitKBps($0))
              },
              symbol: "arrow.up",
              tint: ThroughputPalette.upload(for: colorScheme),
              metric: .upload
            )
            speedCard(
              title: "Download",
              speed: Formatters.compactSpeed(appState.totalDownloadSpeed),
              capLabel: appState.sessionConfig?.effectiveDownloadCapKBps.map {
                L10n.format("Cap %@", Formatters.speedLimitKBps($0))
              },
              symbol: "arrow.down",
              tint: ThroughputPalette.download(for: colorScheme),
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
              statItem(
                label: "H&R",
                value: "\(protectedCount)",
                tint: ThemePalette.warningForeground(for: colorScheme)
              )
            }
            if appState.errorCount > 0 {
              statItem(
                label: "Errors",
                value: "\(appState.errorCount)",
                tint: ThemePalette.dangerForeground(for: colorScheme)
              )
            }
            Spacer()
          }
          .padding(.horizontal, 2)

          // Quick Pause All / Resume All
          HStack(spacing: 8) {
            Button {
              Task {
                await appState.pauseAllTorrents()
                if appState.pendingPauseConfirmation != nil || appState.hasPendingMainWindowSheet {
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
          .background(
            RoundedRectangle(cornerRadius: 8)
              .fill(ThemePalette.cardFill(for: colorScheme))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 8)
              .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
          )
        }

        if appState.profiles.count > 1 {
          Divider()
          MenuBarFleetSectionView()
        }
      }

      Divider()

      // Navigation & App actions
      VStack(spacing: 4) {
        menuActionButton(title: "Quick Switcher...", symbol: "magnifyingglass", shortcut: "⌘K") {
          appState.openQuickSwitcher()
        }

        menuActionButton(title: "Add Torrent...", symbol: "plus.circle", shortcut: "⌘O") {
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
    .background(
      MenuBarWindowVisibilityObserver { visible in
        isPopoverVisible = visible
        appState.setMenuBarPopoverVisible(visible)
      }
    )
    .onAppear {
      isPopoverVisible = true
      appState.setMenuBarPopoverVisible(true)
      appState.registerMainWindowOpener {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
      }
    }
    .onDisappear {
      isPopoverVisible = false
      appState.setMenuBarPopoverVisible(false)
    }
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
      let fill =
        safe
        ? ThemePalette.successFill(for: colorScheme) : ThemePalette.warningFill(for: colorScheme)
      let foreground =
        safe
        ? ThemePalette.successForeground(for: colorScheme)
        : ThemePalette.warningForeground(for: colorScheme)
      let border =
        safe
        ? ThemePalette.successBorder(for: colorScheme)
        : ThemePalette.warningBorder(for: colorScheme)
      HStack(spacing: 3) {
        Image(systemName: safe ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
          .font(.system(size: 10))
          .accessibilityHidden(true)
        Text(safe ? L10n.string("PT Safe") : L10n.string("Warning"))
          .font(.system(size: 10, weight: .semibold))
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 2.5)
      .background(Capsule().fill(fill))
      .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
      .foregroundStyle(foreground)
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
      MenuBarSparklineSlot(
        metric: metric,
        tint: tint,
        isPopoverVisible: isPopoverVisible
      )
    }
    .padding(9)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(ThemePalette.cardFill(for: colorScheme))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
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
    let fill: Color
    let border: Color
    switch notice.style {
    case .info:
      icon = "info.circle.fill"
      tint = .blue
      fill = Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.10)
      border = Color.blue.opacity(colorScheme == .dark ? 0.42 : 0.28)
    case .success:
      icon = "checkmark.circle.fill"
      tint = ThemePalette.successForeground(for: colorScheme)
      fill = ThemePalette.successFill(for: colorScheme)
      border = ThemePalette.successBorder(for: colorScheme)
    case .warning:
      icon = "exclamationmark.triangle.fill"
      tint = ThemePalette.warningForeground(for: colorScheme)
      fill = ThemePalette.warningFill(for: colorScheme)
      border = ThemePalette.warningBorder(for: colorScheme)
    case .error:
      icon = "xmark.octagon.fill"
      tint = ThemePalette.dangerForeground(for: colorScheme)
      fill = ThemePalette.dangerFill(for: colorScheme)
      border = ThemePalette.dangerBorder(for: colorScheme)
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
    .background(RoundedRectangle(cornerRadius: 7).fill(fill))
    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(border, lineWidth: 0.5))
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

private struct MenuBarFleetSectionView: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    let aggregate = appState.fleetAggregate
    let telemetryList = appState.fleetTelemetryList
    let downSpeed = Formatters.compactSpeed(aggregate.totalDownloadSpeed)
    let upSpeed = Formatters.compactSpeed(aggregate.totalUploadSpeed)

    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Fleet")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text("↓ \(downSpeed) · ↑ \(upSpeed)")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      let rows = VStack(spacing: 3) {
        ForEach(telemetryList) { telemetry in
          Button {
            appState.selectProfile(telemetry.id)
          } label: {
            HStack(spacing: 6) {
              Circle()
                .fill(dotColor(telemetry.health))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

              Text(telemetry.profileName)
                .font(.caption.weight(telemetry.isSelected ? .semibold : .regular))
                .lineLimit(1)

              Spacer()

              if telemetry.isConnected, telemetry.isPTSafe == false {
                Image(systemName: "exclamationmark.shield.fill")
                  .font(.system(size: 10))
                  .foregroundStyle(.orange)
                  .accessibilityHidden(true)
              }

              if telemetry.errorTorrentCount > 0 {
                Text("\(telemetry.errorTorrentCount)")
                  .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                  .foregroundStyle(.white)
                  .padding(.horizontal, 4)
                  .padding(.vertical, 1)
                  .background(Capsule().fill(Color.red))
              }

              if telemetry.isConnected {
                let down = Formatters.compactSpeed(telemetry.downloadSpeed)
                let up = Formatters.compactSpeed(telemetry.uploadSpeed)
                Text("↓\(down) ↑\(up)")
                  .font(.system(size: 10).monospacedDigit())
                  .foregroundStyle(.secondary)
              } else if !telemetry.isMonitoringEnabled && !telemetry.isSelected {
                Text("Off")
                  .font(.system(size: 10))
                  .foregroundStyle(.tertiary)
              }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(telemetry.isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(telemetry.profileName)
          .accessibilityValue(AccessibilityFormatter.fleetServerStatusValue(telemetry: telemetry))
          .accessibilityAddTraits(telemetry.isSelected ? .isSelected : [])
        }
      }

      if telemetryList.count > 4 {
        ScrollView {
          rows
        }
        .frame(maxHeight: 160)
      } else {
        rows
      }
    }
  }

  private func dotColor(_ health: FleetHealthStatus) -> Color {
    switch health {
    case .unmonitored: return Color.secondary.opacity(0.35)
    case .connecting: return .orange
    case .healthy: return .green
    case .warning: return .orange
    case .error: return .red
    }
  }
}
