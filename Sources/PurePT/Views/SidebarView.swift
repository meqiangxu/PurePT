import PurePTCore
import SwiftUI

struct SidebarView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.openSettings) private var openSettings
  @State private var pendingCategoryRemoval: CategoryGroup?

  private var sidebarSelectionBinding: Binding<SidebarFilter?> {
    Binding(
      get: { appState.isFleetOverviewActive ? nil : appState.sidebarFilter },
      set: { newValue in
        if let filter = newValue {
          appState.selectSidebarFilter(filter)
        }
      }
    )
  }

  var body: some View {
    @Bindable var state = appState

    VStack(spacing: 0) {
      List(selection: sidebarSelectionBinding) {
        Section("Torrents") {
          ForEach(TorrentFilter.allCases) { filter in
            filterRow(for: filter)
              .tag(SidebarFilter.status(filter))
          }
        }

        if shouldShowTrackersSection {
          Section(isExpanded: $state.isSidebarTrackersExpanded) {
            ForEach(displayedTrackerGroups) { group in
              trackerRow(for: group)
                .tag(SidebarFilter.tracker(group.host))
            }
          } header: {
            Text("Trackers")
          }
        }

        if appState.supportsCategories {
          Section(isExpanded: $state.isSidebarCategoriesExpanded) {
            ForEach(displayedCategoryGroups) { group in
              categoryRow(for: group)
                .tag(
                  group.isUncategorized
                    ? SidebarFilter.uncategorized
                    : SidebarFilter.category(group.name)
                )
                .contextMenu {
                  if !group.isUncategorized {
                    Button("Edit Category…") {
                      appState.openCategoryManager(editing: group.name)
                    }
                    Button("Remove Category…", role: .destructive) {
                      pendingCategoryRemoval = group
                    }
                  }
                }
            }
          } header: {
            HStack {
              Text("Categories")
              Spacer()
              Button {
                appState.openCategoryManager()
              } label: {
                Image(systemName: "plus")
                  .font(.system(size: 11, weight: .semibold))
              }
              .buttonStyle(.plain)
              .foregroundStyle(.secondary)
              .help("Manage Categories")
              .accessibilityLabel(L10n.string("Manage Categories"))
            }
          }
        }

        if shouldShowLabelsSection {
          Section(isExpanded: $state.isSidebarLabelsExpanded) {
            if displayedLabelGroups.isEmpty {
              Text("No labels yet")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 2)
            } else {
              ForEach(displayedLabelGroups) { group in
                labelRow(for: group)
                  .tag(SidebarFilter.label(group.name))
              }
            }
          } header: {
            HStack {
              Text("Labels")
              Spacer()
              SidebarLabelsAddButton()
            }
          }
        }

        Section {
          if appState.profiles.count > 1 {
            SidebarAllServersRowView()
          }
          ForEach(appState.profiles) { profile in
            SidebarServerRowView(profile: profile)
          }
        } header: {
          HStack {
            Text("Servers")
            Spacer()
            Button {
              appState.openQuickSwitcher()
            } label: {
              Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Quick Switcher (⌘K)")
            .accessibilityLabel(L10n.string("Quick Switcher"))

            Button {
              appState.selectedSettingsTab = .servers
              openSettings()
            } label: {
              Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Manage servers in Settings")
            .accessibilityLabel(L10n.string("Manage servers in Settings"))
          }
        }
      }
      .listStyle(.sidebar)

      Divider()

      SidebarFooterView()
    }
    .navigationSplitViewColumnWidth(min: 205, ideal: 230, max: 270)
    .confirmationDialog(
      L10n.string("Remove Category?"),
      isPresented: Binding(
        get: { pendingCategoryRemoval != nil },
        set: { if !$0 { pendingCategoryRemoval = nil } }
      ),
      titleVisibility: .visible
    ) {
      if let group = pendingCategoryRemoval {
        Button("Remove", role: .destructive) {
          Task {
            await appState.removeCategories([group.name])
            pendingCategoryRemoval = nil
          }
        }
      }
      Button("Cancel", role: .cancel) {
        pendingCategoryRemoval = nil
      }
    } message: {
      if let group = pendingCategoryRemoval {
        Text(
          L10n.format(
            "Removing \"%@\" will leave %lld torrent(s) uncategorized. Tags are preserved.",
            group.name,
            group.torrentCount
          )
        )
      }
    }
  }

  private var shouldShowTrackersSection: Bool {
    if !appState.trackerGroups.isEmpty { return true }
    if case .tracker = appState.sidebarFilter { return true }
    return false
  }

  private var displayedTrackerGroups: [TrackerGroup] {
    var groups = appState.trackerGroups
    if case .tracker(let activeHost) = appState.sidebarFilter,
      !groups.contains(where: { $0.host.caseInsensitiveCompare(activeHost) == .orderedSame })
    {
      groups.append(TrackerGroup(host: activeHost, torrentCount: 0, errorCount: 0))
      groups.sort { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }
    }
    return groups
  }

  private var shouldShowLabelsSection: Bool {
    if !appState.labelGroups.isEmpty { return true }
    if case .label = appState.sidebarFilter { return true }
    return appState.supportsLabels && appState.hasSelectedTorrents
  }

  private var displayedLabelGroups: [LabelGroup] {
    var groups = appState.labelGroups
    if case .label(let activeLabel) = appState.sidebarFilter,
      !groups.contains(where: { $0.name.caseInsensitiveCompare(activeLabel) == .orderedSame })
    {
      groups.append(LabelGroup(name: activeLabel, torrentCount: 0))
      groups.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    return groups
  }

  private var displayedCategoryGroups: [CategoryGroup] {
    var groups = appState.categoryGroups
    if groups.isEmpty {
      groups.append(CategoryGroup(name: "", savePath: "", torrentCount: 0, isUncategorized: true))
    }
    if case .category(let activeCategory) = appState.sidebarFilter,
      !groups.contains(where: { !$0.isUncategorized && $0.name == activeCategory })
    {
      groups.append(
        CategoryGroup(name: activeCategory, savePath: "", torrentCount: 0, isUncategorized: false)
      )
    }
    return groups
  }

  private func categoryRow(for group: CategoryGroup) -> some View {
    HStack(spacing: 8) {
      Image(systemName: group.isUncategorized ? "folder" : "folder.fill")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(group.isUncategorized ? Color.secondary : Color.accentColor)
        .frame(width: 18)

      Text(group.isUncategorized ? L10n.string("Uncategorized") : group.name)
        .font(.system(size: 12.5, weight: .medium))
        .lineLimit(1)
        .truncationMode(.tail)
        .help(
          group.isUncategorized
            ? L10n.string("Uncategorized")
            : (group.savePath.isEmpty ? group.name : "\(group.name)\n\(group.savePath)"))

      Spacer(minLength: 4)

      Text("\(group.torrentCount)")
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 1)
  }

  private func trackerRow(for group: TrackerGroup) -> some View {
    HStack(spacing: 8) {
      TrackerMonogramBadge(host: group.host, size: 17)

      Text(group.host)
        .font(.system(size: 12.5, weight: .medium))
        .lineLimit(1)
        .truncationMode(.middle)
        .help(group.host)

      Spacer(minLength: 4)

      if group.hasError {
        let tooltip =
          group.errorCount == 1
          ? L10n.format("%lld torrent with announce error", group.errorCount)
          : L10n.format("%lld torrents with announce error", group.errorCount)
        Circle()
          .fill(Color.red)
          .frame(width: 6.5, height: 6.5)
          .help(tooltip)
          .accessibilityLabel(
            AccessibilityFormatter.trackerErrorDotLabel(errorCount: group.errorCount))
      }

      Text("\(group.torrentCount)")
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 1)
  }

  private func labelRow(for group: LabelGroup) -> some View {
    let tint = LabelPalette.tint(for: group.name, colorScheme: colorScheme)
    return HStack(spacing: 8) {
      Image(systemName: "tag.fill")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(tint)
        .frame(width: 18)

      Text(group.name)
        .font(.system(size: 12.5, weight: .medium))
        .lineLimit(1)
        .truncationMode(.tail)
        .help(group.name)

      Spacer(minLength: 4)

      Text("\(group.torrentCount)")
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 1)
  }

  private func filterRow(for filter: TorrentFilter) -> some View {
    let count = appState.count(for: filter)
    let isErrorHighlight = filter == .errors && count > 0
    let isHitAndRunHighlight = filter == .hitAndRun && count > 0

    return HStack(spacing: 8) {
      Image(systemName: filter.symbolName)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(iconColor(for: filter, count: count))
        .frame(width: 18)

      Text(filter.localizedTitle)
        .font(.system(size: 13, weight: .medium))

      Spacer()

      if count > 0 || filter == .all {
        Text("\(count)")
          .font(.system(size: 11, weight: .semibold).monospacedDigit())
          .padding(.horizontal, 6)
          .padding(.vertical, 1.5)
          .background(
            Capsule()
              .fill(
                isErrorHighlight
                  ? Color.red.opacity(0.9)
                  : (isHitAndRunHighlight
                    ? Color.orange.opacity(0.18) : Color.primary.opacity(0.08))
              )
          )
          .foregroundStyle(
            isErrorHighlight
              ? Color.white : (isHitAndRunHighlight ? Color.orange : Color.secondary)
          )
      }
    }
    .padding(.vertical, 1)
  }

  private func iconColor(for filter: TorrentFilter, count: Int) -> Color {
    switch filter {
    case .all: return .secondary
    case .active: return count > 0 ? .purple : .secondary
    case .downloading: return count > 0 ? .blue : .secondary
    case .seeding: return count > 0 ? .green : .secondary
    case .hitAndRun: return count > 0 ? .orange : .secondary
    case .paused: return .secondary
    case .errors: return count > 0 ? .red : .secondary
    }
  }

}

private struct SidebarAllServersRowView: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    let counts = appState.fleetConnectionCounts
    let isActive = appState.isFleetOverviewActive
    Button {
      appState.openFleetOverview()
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "square.grid.2x2.fill")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(isActive ? Color.accentColor : .secondary)
          .frame(width: 10)
          .accessibilityHidden(true)

        Text("All Servers")
          .font(.system(size: 12.5, weight: isActive ? .semibold : .regular))
          .foregroundStyle(isActive ? .primary : .secondary)
          .lineLimit(1)

        Spacer()

        Text("\(counts.connectedServerCount)/\(counts.totalServerCount)")
          .font(.system(size: 10.5, weight: .medium).monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .padding(.vertical, 4)
      .padding(.horizontal, 4)
      .background(
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(isActive ? Color.accentColor.opacity(0.12) : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(L10n.string("All Servers"))
    .accessibilityValue(
      L10n.format(
        "%lld of %lld connected",
        counts.connectedServerCount,
        counts.totalServerCount
      )
    )
    .accessibilityAddTraits(isActive ? .isSelected : [])
  }
}

private struct SidebarServerRowView: View {
  @Environment(AppState.self) private var appState
  let profile: ServerProfile

  var body: some View {
    let isSelected = profile.id == appState.selectedProfileID
    let telemetry = appState.fleetTelemetry(for: profile.id)
    let isHighlighted = isSelected && !appState.isFleetOverviewActive
    Button {
      appState.selectProfile(profile.id)
    } label: {
      HStack(spacing: 8) {
        Circle()
          .fill(statusDotColor(telemetry: telemetry))
          .frame(width: 8, height: 8)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 1) {
          Text(profile.name)
            .font(.system(size: 12.5, weight: isHighlighted ? .semibold : .regular))
            .foregroundStyle(isHighlighted ? .primary : .secondary)
            .lineLimit(1)

          HStack(spacing: 4) {
            if profile.engine == .qbittorrent {
              Text(profile.engine.shortBadge)
                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 3.5)
                .padding(.vertical, 0.5)
                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
            }
            if let telemetry, telemetry.isConnected,
              telemetry.downloadSpeed > 0 || telemetry.uploadSpeed > 0
            {
              let down = Formatters.speed(telemetry.downloadSpeed)
              let up = Formatters.speed(telemetry.uploadSpeed)
              Text("↓ \(down)  ↑ \(up)")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            } else {
              Text(profile.displayAddress)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
          }
        }

        Spacer(minLength: 4)

        if let telemetry, telemetry.isConnected, telemetry.isPTSafe == false {
          Image(systemName: "exclamationmark.shield.fill")
            .font(.system(size: 10))
            .foregroundStyle(.orange)
            .help("PT Safe Mode disabled on this server")
        }

        if let telemetry, telemetry.errorTorrentCount > 0 {
          Text("\(telemetry.errorTorrentCount)")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.red))
        }

        if isSelected {
          Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.accentColor)
            .accessibilityHidden(true)
        }
      }
      .padding(.vertical, 3)
      .padding(.horizontal, 4)
      .background(
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(isHighlighted ? Color.accentColor.opacity(0.12) : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      if !isSelected {
        Button(
          profile.fleetMonitoringEnabled
            ? L10n.string("Disable Background Monitoring")
            : L10n.string("Enable Background Monitoring")
        ) {
          appState.setFleetMonitoringEnabled(!profile.fleetMonitoringEnabled, for: profile.id)
        }
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue(
      telemetry.map { AccessibilityFormatter.fleetServerStatusValue(telemetry: $0) }
        ?? L10n.string("Connecting")
    )
    .accessibilityAddTraits(isHighlighted ? .isSelected : [])
  }

  private func statusDotColor(telemetry: FleetServerTelemetry?) -> Color {
    guard let telemetry else { return Color.secondary.opacity(0.35) }
    switch telemetry.health {
    case .unmonitored:
      return Color.secondary.opacity(0.35)
    case .connecting:
      return .orange
    case .healthy:
      return .green
    case .warning:
      return .orange
    case .error:
      return .red
    }
  }
}

private struct SidebarSpeedReadoutView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    HStack(spacing: 6) {
      HStack(spacing: 3) {
        Image(systemName: "arrow.up")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(ThroughputPalette.upload(for: colorScheme))
          .accessibilityHidden(true)
        Text(Formatters.compactSpeed(appState.totalUploadSpeed))
          .font(.system(size: 11.5, weight: .medium).monospacedDigit())
          .foregroundStyle(appState.totalUploadSpeed > 0 ? .primary : .secondary)
          .lineLimit(1)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(L10n.string("Total Upload Speed"))
      .accessibilityValue(Formatters.compactSpeed(appState.totalUploadSpeed))

      Spacer(minLength: 4)

      HStack(spacing: 3) {
        Image(systemName: "arrow.down")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(ThroughputPalette.download(for: colorScheme))
          .accessibilityHidden(true)
        Text(Formatters.compactSpeed(appState.totalDownloadSpeed))
          .font(.system(size: 11.5, weight: .medium).monospacedDigit())
          .foregroundStyle(appState.totalDownloadSpeed > 0 ? .primary : .secondary)
          .lineLimit(1)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(L10n.string("Total Download Speed"))
      .accessibilityValue(Formatters.compactSpeed(appState.totalDownloadSpeed))
    }
  }
}

private struct SidebarFooterView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var showingPTSafetyPopover = false
  @State private var showingBandwidthPopover = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        SidebarSpeedReadoutView()

        Button {
          withAnimation(MotionPolicy.disclosureAnimation(reduceMotion: reduceMotion)) {
            appState.isSidebarSparklineExpanded.toggle()
          }
        } label: {
          HStack(spacing: 2) {
            Image(systemName: "chart.xyaxis.line")
              .font(.system(size: 10, weight: .medium))
            Image(
              systemName: appState.isSidebarSparklineExpanded ? "chevron.up" : "chevron.down"
            )
            .font(.system(size: 8.5, weight: .bold))
          }
          .foregroundStyle(
            appState.isSidebarSparklineExpanded ? Color.primary : Color.secondary
          )
          .padding(.horizontal, 5)
          .padding(.vertical, 3)
          .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .fill(Color.primary.opacity(0.06))
          )
        }
        .buttonStyle(.plain)
        .help(
          appState.isSidebarSparklineExpanded
            ? L10n.string("Hide throughput sparkline")
            : L10n.string("Show throughput sparkline")
        )
        .accessibilityLabel(L10n.string("Throughput Sparkline"))
        .accessibilityValue(
          appState.isSidebarSparklineExpanded ? L10n.string("Expanded") : L10n.string("Collapsed")
        )
      }

      if appState.isSidebarSparklineExpanded && appState.connectionState.isConnected {
        SidebarSparklineCardView()
      }

      if appState.connectionState.isConnected {
        sidebarBandwidthRow
      }

      ptSafetyIndicator

      if appState.connectionState.isConnected {
        sidebarPortRow
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(.ultraThinMaterial)
  }

  private var sidebarBandwidthRow: some View {
    HStack(spacing: 6) {
      sidebarTurtleModeButton
      sidebarBandwidthPopoverButton
    }
  }

  private var sidebarTurtleModeButton: some View {
    let turtleOn = appState.isTurtleModeEnabled
    let altCapsText: String? = appState.sessionConfig.map { config in
      let downCap = Formatters.speedLimitKBps(config.altSpeedDown)
      let upCap = Formatters.speedLimitKBps(config.altSpeedUp)
      return "↓\(downCap) ↑\(upCap)"
    }
    let fillColor: Color = turtleOn ? Color.teal.opacity(0.16) : Color.primary.opacity(0.05)
    let borderColor: Color = turtleOn ? Color.teal.opacity(0.4) : Color.primary.opacity(0.08)
    let labelColor: Color = turtleOn ? Color.teal : Color.secondary

    return Button {
      Task { await appState.toggleTurtleMode() }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: turtleOn ? "tortoise.fill" : "tortoise")
          .font(.system(size: 11.5, weight: .semibold))
          .accessibilityHidden(true)
        Text(turtleOn ? L10n.string("Turtle On") : L10n.string("Turtle Mode"))
          .font(.system(size: 11, weight: .semibold))
          .lineLimit(1)
        if turtleOn, let altCapsText {
          Spacer(minLength: 2)
          Text(altCapsText)
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .opacity(0.9)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4.5)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fillColor))
      .overlay(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(borderColor, lineWidth: 0.6)
      )
      .foregroundStyle(labelColor)
    }
    .buttonStyle(.plain)
    .disabled(appState.isUpdatingGlobalBandwidth)
    .help(
      turtleOn
        ? L10n.string("Disable Turtle Mode (Alternative Speed Limits)")
        : L10n.string("Enable Turtle Mode (Alternative Speed Limits)")
    )
    .accessibilityLabel(L10n.string("Turtle Mode"))
    .accessibilityValue(turtleOn ? L10n.string("Enabled") : L10n.string("Disabled"))
  }

  private var sidebarBandwidthPopoverButton: some View {
    let fillColor: Color =
      hasAnyGlobalCap ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05)
    let borderColor: Color =
      hasAnyGlobalCap ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.08)
    let labelColor: Color = hasAnyGlobalCap ? Color.accentColor : Color.secondary

    return Button {
      showingBandwidthPopover.toggle()
    } label: {
      Image(systemName: "slider.horizontal.3")
        .font(.system(size: 11, weight: .semibold))
        .frame(width: 26, height: 24)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fillColor))
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(borderColor, lineWidth: 0.6)
        )
        .foregroundStyle(labelColor)
    }
    .buttonStyle(.plain)
    .help("Configure global speed limits & Turtle Mode")
    .accessibilityLabel(L10n.string("Configure global speed limits & Turtle Mode"))
    .popover(isPresented: $showingBandwidthPopover, arrowEdge: .top) {
      GlobalBandwidthPopover()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
  }

  private var hasAnyGlobalCap: Bool {
    guard let config = appState.sessionConfig else { return false }
    return config.altSpeedEnabled || config.speedLimitDownEnabled || config.speedLimitUpEnabled
  }

  private var sidebarPortRow: some View {
    HStack(spacing: 6) {
      PortStatusBadge(
        reachability: appState.portReachability,
        peerPort: appState.sessionConfig?.peerPort,
        lastTestedAt: appState.lastPortTestedAt
      )

      Spacer(minLength: 4)

      Button {
        Task { await appState.testPortReachability() }
      } label: {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .disabled(appState.portReachability.isTesting)
      .help("Test incoming peer-port reachability")
      .accessibilityLabel(L10n.string("Test incoming peer-port reachability"))
    }
  }

  @ViewBuilder
  private var ptSafetyIndicator: some View {
    if let safe = appState.isPTSafe {
      if safe {
        Button {
          showingPTSafetyPopover.toggle()
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "checkmark.shield.fill")
              .font(.system(size: 12))
              .foregroundStyle(ThemePalette.successForeground(for: colorScheme))
            Text("PT Safe")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(ThemePalette.successForeground(for: colorScheme))
            Spacer()
            Text("DHT · PEX · LPD Off")
              .font(.system(size: 10))
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
          .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .fill(ThemePalette.successFill(for: colorScheme))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(ThemePalette.successBorder(for: colorScheme), lineWidth: 0.5)
          )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.string("Private Tracker Safety Guard"))
        .accessibilityValue(AccessibilityFormatter.ptSafetyValue(isConnected: true, isPTSafe: true))
        .popover(isPresented: $showingPTSafetyPopover, arrowEdge: .top) {
          ptSafetyPopoverContent
            .environment(\.locale, appState.languageMode.effectiveLocale)
            .preferredColorScheme(appState.appearanceMode.colorScheme)
        }
      } else {
        HStack(spacing: 6) {
          Button {
            showingPTSafetyPopover.toggle()
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 12))
                .foregroundStyle(ThemePalette.warningForeground(for: colorScheme))
              Text(
                L10n.format("PT Warning: %@", appState.unsafeProtocols.joined(separator: "/"))
              )
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(ThemePalette.warningForeground(for: colorScheme))
              .lineLimit(1)
            }
          }
          .buttonStyle(.plain)
          .accessibilityLabel(L10n.string("Private Tracker Safety Guard"))
          .accessibilityValue(
            AccessibilityFormatter.ptSafetyValue(isConnected: true, isPTSafe: false)
          )
          .popover(isPresented: $showingPTSafetyPopover, arrowEdge: .top) {
            ptSafetyPopoverContent
              .environment(\.locale, appState.languageMode.effectiveLocale)
              .preferredColorScheme(appState.appearanceMode.colorScheme)
          }

          Spacer(minLength: 4)

          Button("Lock") {
            Task { await appState.enforcePTSafeModeNow() }
          }
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .controlSize(.mini)
          .accessibilityLabel(L10n.string("Disable DHT, PEX & LPD Now"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(ThemePalette.warningFill(for: colorScheme))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
        )
      }
    } else {
      HStack(spacing: 6) {
        Image(
          systemName: appState.connectionState == .connecting
            ? "shield.lefthalf.filled" : "shield.slash"
        )
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        Text(
          appState.connectionState == .connecting
            ? L10n.string("Checking PT Safety...")
            : L10n.string("Daemon Disconnected")
        )
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.secondary)
        Spacer()
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(Color.primary.opacity(0.05))
      )
      .accessibilityElement(children: .combine)
      .accessibilityLabel(L10n.string("Private Tracker Safety Guard"))
      .accessibilityValue(
        AccessibilityFormatter.ptSafetyValue(isConnected: false, isPTSafe: nil)
      )
    }
  }

  private var ptSafetyPopoverContent: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(
          systemName: (appState.isPTSafe == true)
            ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
        )
        .foregroundStyle((appState.isPTSafe == true) ? .green : .orange)
        Text("Private Tracker Safety Guard")
          .font(.headline)
      }

      Text(
        L10n.string(
          "Private trackers require DHT, PEX, and LPD disabled to protect passkeys and prevent "
            + "tracker bans."
        )
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)

      if let config = appState.sessionConfig {
        VStack(alignment: .leading, spacing: 5) {
          safetyFlagRow(name: "DHT (Distributed Hash Table)", isEnabled: config.dhtEnabled)
          safetyFlagRow(name: "PEX (Peer Exchange)", isEnabled: config.pexEnabled)
          safetyFlagRow(name: "LPD (Local Peer Discovery)", isEnabled: config.lpdEnabled)
        }
        .padding(.vertical, 2)

        if !config.version.isEmpty {
          Text(
            DaemonBrandingFormatter.versionSummary(
              engine: appState.selectedProfile.engine,
              version: config.version,
              rpcVersion: config.rpcVersion
            )
          )
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.tertiary)
        }

        if !config.isPTSafe {
          Button {
            Task { await appState.enforcePTSafeModeNow() }
          } label: {
            Label("Disable DHT, PEX & LPD Now", systemImage: "lock.shield")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .controlSize(.small)
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("Incoming Peer Port")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer()
            Button("Test Port") {
              Task { await appState.testPortReachability() }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(appState.portReachability.isTesting)
          }

          PortStatusBadge(
            reachability: appState.portReachability,
            peerPort: config.peerPort,
            lastTestedAt: appState.lastPortTestedAt
          )

          if appState.portReachability == .closed {
            Text(
              L10n.format(
                "Forward TCP/UDP port %lld on your router (or check for double-NAT / CGNAT) so "
                  + "private trackers report Connectable: Yes.",
                config.peerPort
              )
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
    .padding(14)
    .frame(width: 295)
  }

  private func safetyFlagRow(name: String, isEnabled: Bool) -> some View {
    HStack {
      Text(L10n.string(name))
        .font(.caption)
      Spacer()
      Text(isEnabled ? L10n.string("Enabled") : L10n.string("Disabled"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(isEnabled ? .orange : .green)
    }
  }
}

private struct SidebarSparklineCardView: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    let history = appState.globalThroughputHistory
    let peakUp = Formatters.compactSpeed(history.peakUploadSpeed)
    let peakDown = Formatters.compactSpeed(history.peakDownloadSpeed)

    VStack(alignment: .leading, spacing: 4) {
      DualThroughputSparklineView(samples: history.samples, height: 42)
      HStack(spacing: 4) {
        Text("Peak")
          .font(.system(size: 9.5, weight: .medium))
          .foregroundStyle(.tertiary)
        Spacer(minLength: 2)
        Text("↑ \(peakUp) · ↓ \(peakDown)")
          .font(.system(size: 9.5, weight: .medium).monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 6)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(Color.primary.opacity(0.04))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
    )
  }
}

private struct SidebarLabelsAddButton: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    if appState.hasSelectedTorrents && appState.supportsLabels {
      Button {
        appState.openLabelEditor(for: appState.selectedTorrents)
      } label: {
        Image(systemName: "plus")
          .font(.system(size: 11, weight: .semibold))
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .help("Assign labels to selected torrents")
      .accessibilityLabel(L10n.string("Assign labels to selected torrents"))
    }
  }
}
