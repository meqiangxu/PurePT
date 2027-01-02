import AppKit
import PurePTCore
import SwiftUI

/// SwiftUI `SortComparator` adapter mapping table header clicks to `FleetBrowserSortColumn`.
struct FleetBrowserSortComparator: SortComparator, Hashable {
  var column: FleetBrowserSortColumn
  var order: SortOrder

  init(column: FleetBrowserSortColumn, order: SortOrder = .forward) {
    self.column = column
    self.order = order
  }

  func compare(_ lhs: FleetBrowserRow, _ rhs: FleetBrowserRow) -> ComparisonResult {
    let ascending = order == .forward
    let left: String
    let right: String
    switch column {
    case .name:
      left = lhs.summary.name
      right = rhs.summary.name
    case .server:
      left = lhs.serverName
      right = rhs.serverName
    default:
      return lhs.id < rhs.id
        ? .orderedAscending : (lhs.id > rhs.id ? .orderedDescending : .orderedSame)
    }
    let result = left.localizedStandardCompare(right)
    return ascending
      ? result
      : (result == .orderedAscending
        ? .orderedDescending : (result == .orderedDescending ? .orderedAscending : .orderedSame))
  }
}

/// Read-only cross-server macOS table browsing all monitored/stale servers with composite identity.
struct FleetBrowserTableView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @State private var coordinator = FleetBrowserCoordinator()
  @State private var filter: FleetBrowserFilter = .defaultFilter
  @State private var isTableHovered: Bool = false
  @State private var evaluationNow: Date = Date()

  private var datasetKey: FleetBrowserDatasetKey {
    .current(in: appState, now: evaluationNow)
  }

  private var facetPickerBindingTracker: Binding<String> {
    Binding(
      get: { facetTag(filter.tracker) },
      set: { filter.tracker = parseFacetTag($0) }
    )
  }

  private var facetPickerBindingLabel: Binding<String> {
    Binding(
      get: { facetTag(filter.label) },
      set: { filter.label = parseFacetTag($0) }
    )
  }

  private var facetPickerBindingCategory: Binding<String> {
    Binding(
      get: { facetTag(filter.category) },
      set: { filter.category = parseFacetTag($0) }
    )
  }

  private var facetPickerBindingDirectory: Binding<String> {
    Binding(
      get: { facetTag(filter.directory) },
      set: { filter.directory = parseFacetTag($0) }
    )
  }

  private var sortOrderBinding: Binding<[FleetBrowserSortComparator]> {
    Binding(
      get: {
        [
          FleetBrowserSortComparator(
            column: filter.sortColumn,
            order: filter.sortAscending ? .forward : .reverse
          )
        ]
      },
      set: { newOrder in
        guard let primary = newOrder.first else { return }
        filter.sortColumn = primary.column
        filter.sortAscending = primary.order == .forward
      }
    )
  }

  var body: some View {
    let referenceNow = evaluationNow
    let staleAfter = appState.fleetBrowserStaleThreshold
    let telemetryList = appState.fleetTelemetryList

    VStack(spacing: 0) {
      availabilityStrip(
        telemetryList: telemetryList,
        counts: coordinator.availabilityCounts,
        now: referenceNow,
        staleAfter: staleAfter
      )

      Divider()

      filterBar(telemetryList: telemetryList, facets: coordinator.facets)

      Divider()

      tableArea(referenceNow: referenceNow)

      Divider()

      selectionFooter
    }
    .task(id: appState.fleetOverviewTab) {
      guard appState.isFleetOverviewActive, appState.fleetOverviewTab == .torrents else { return }
      evaluationNow = Date()
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: .seconds(15))
        } catch {
          return
        }
        guard !Task.isCancelled, appState.isFleetOverviewActive,
          appState.fleetOverviewTab == .torrents
        else { return }
        evaluationNow = Date()
      }
    }
    .task(id: datasetKey) { [key = datasetKey] in
      guard appState.isFleetOverviewActive, appState.fleetOverviewTab == .torrents else { return }
      let snapshotNow = evaluationNow
      var startRateRevision: UInt64 = 0
      await coordinator.rebuild(
        key: key,
        makeInput: {
          startRateRevision = appState.fleetBrowserRateRevision
          return appState.makeFleetBrowserBuildInput(now: snapshotNow, staleAfter: staleAfter)
        },
        filter: filter,
        currentFilter: { filter },
        isCurrent: {
          appState.isFleetOverviewActive
            && appState.fleetOverviewTab == .torrents
            && datasetKey == key
        },
        onBuiltActiveSummaries: { summaries, revision, summariesGeneration, profileID in
          appState.cacheActiveFleetSummariesIfCurrent(
            summaries,
            revision: revision,
            summariesGeneration: summariesGeneration,
            profileID: profileID
          )
        },
        consumePendingRatePatches: {
          guard appState.fleetBrowserRateRevision != startRateRevision else { return [] }
          return appState.consumeActiveFleetRatePatches()
        },
        onCommitted: {
          if appState.fleetBrowserRateRevision == startRateRevision {
            appState.clearPendingFleetRateChanges()
          }
        }
      )
    }
    .task(id: filter) { [requestedFilter = filter] in
      guard appState.isFleetOverviewActive, appState.fleetOverviewTab == .torrents else { return }
      guard coordinator.lastDatasetKey != nil else {
        coordinator.recordPendingFilter(requestedFilter)
        return
      }
      await coordinator.refilter(
        filter: requestedFilter,
        isCurrent: {
          appState.isFleetOverviewActive
            && appState.fleetOverviewTab == .torrents
            && filter == requestedFilter
        }
      )
    }
    .onChange(of: appState.fleetBrowserRateRevision) { _, _ in
      guard appState.isFleetOverviewActive, appState.fleetOverviewTab == .torrents else { return }
      guard coordinator.lastDatasetKey != nil || coordinator.isLoading else { return }
      coordinator.applyRatePatches(
        appState.consumeActiveFleetRatePatches(),
        filter: filter,
        freezeSortOrder: isTableHovered
      )
    }
    .onChange(of: appState.profiles) { _, newProfiles in
      if let serverID = filter.serverID, !newProfiles.contains(where: { $0.id == serverID }) {
        filter.serverID = nil
      }
    }
  }

  private func availabilityStrip(
    telemetryList: [FleetServerTelemetry],
    counts: FleetBrowserAvailabilityCounts,
    now: Date,
    staleAfter: TimeInterval
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 12) {
        HStack(spacing: 6) {
          Text(L10n.string("Live Totals"))
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Text("↓ \(Formatters.compactSpeed(counts.liveDownloadSpeed))")
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(ThroughputPalette.download(for: colorScheme))
          Text("↑ \(Formatters.compactSpeed(counts.liveUploadSpeed))")
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(ThroughputPalette.upload(for: colorScheme))
          Text(
            L10n.format(
              "%lld/%lld live torrents",
              counts.liveActiveTorrentCount,
              counts.liveTotalTorrentCount
            )
          )
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)

        Spacer()

        HStack(spacing: 8) {
          availabilityCountBadge(
            availability: .live,
            count: counts.liveCount,
            tint: .green
          )
          if counts.staleCount > 0 {
            availabilityCountBadge(
              availability: .stale,
              count: counts.staleCount,
              tint: .orange
            )
          }
          if counts.connectingCount > 0 {
            availabilityCountBadge(
              availability: .connecting,
              count: counts.connectingCount,
              tint: .blue
            )
          }
          if counts.disconnectedCount > 0 {
            availabilityCountBadge(
              availability: .disconnected,
              count: counts.disconnectedCount,
              tint: .red
            )
          }
          if counts.unmonitoredCount > 0 {
            availabilityCountBadge(
              availability: .unmonitored,
              count: counts.unmonitoredCount,
              tint: .secondary
            )
          }
        }
      }

      if counts.staleCount > 0 || counts.disconnectedCount > 0 || counts.unmonitoredCount > 0 {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(telemetryList) { telemetry in
              let state = telemetry.availability(now: now, staleAfter: staleAfter)
              serverStatusChip(telemetry: telemetry, availability: state)
            }
          }
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
    .background(ThemePalette.cardFill(for: colorScheme))
  }

  private func availabilityCountBadge(
    availability: FleetServerAvailability,
    count: Int,
    tint: Color
  ) -> some View {
    let label = AccessibilityFormatter.fleetAvailabilityLabel(availability)
    return HStack(spacing: 4) {
      Circle()
        .fill(tint)
        .frame(width: 6, height: 6)
        .accessibilityHidden(true)
      Text("\(count) \(label)")
        .font(.caption2.weight(.medium).monospacedDigit())
        .foregroundStyle(availability == .unmonitored ? .secondary : tint)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(label): \(count)")
  }

  private func serverStatusChip(
    telemetry: FleetServerTelemetry,
    availability: FleetServerAvailability
  ) -> some View {
    let tint = availabilityColor(availability)
    let isFiltered = filter.serverID == telemetry.id
    return HStack(spacing: 5) {
      Button {
        filter.serverID = isFiltered ? nil : telemetry.id
      } label: {
        HStack(spacing: 4) {
          Circle()
            .fill(tint)
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
          Text(telemetry.profileName)
            .font(.caption2.weight(.medium))
          Text(AccessibilityFormatter.fleetAvailabilityLabel(availability))
            .font(.caption2)
            .foregroundStyle(tint)
        }
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        "\(telemetry.profileName), \(AccessibilityFormatter.fleetAvailabilityLabel(availability))"
      )
      .accessibilityHint(L10n.string("Filters the table to this server"))

      if availability == .unmonitored && !telemetry.isSelected {
        Button(L10n.string("Monitor")) {
          appState.setFleetMonitoringEnabled(true, for: telemetry.id)
        }
        .font(.caption2.weight(.semibold))
        .buttonStyle(.link)
        .accessibilityLabel(L10n.format("Enable monitoring for %@", telemetry.profileName))
      }
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 3)
    .background(
      Capsule()
        .fill(isFiltered ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
    )
    .overlay(
      Capsule()
        .strokeBorder(
          isFiltered ? Color.accentColor.opacity(0.45) : tint.opacity(0.28),
          lineWidth: 0.75
        )
    )
  }

  private func filterBar(
    telemetryList: [FleetServerTelemetry],
    facets: FleetBrowserFacets
  ) -> some View {
    VStack(spacing: 8) {
      HStack(spacing: 8) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          TextField(
            L10n.string("Filter by name, hash, tracker, label, category, directory, or error..."),
            text: $filter.query
          )
          .textFieldStyle(.plain)
          .accessibilityLabel(L10n.string("Search all monitored torrents"))
          if !filter.query.isEmpty {
            Button {
              filter.query = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string("Clear search"))
          }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 1)
        )

        Toggle(L10n.string("Errors Only"), isOn: $filter.errorsOnly)
          .toggleStyle(.checkbox)
          .font(.caption)

        Toggle(L10n.string("Same Hash"), isOn: $filter.sameHashOnly)
          .toggleStyle(.checkbox)
          .font(.caption)
          .help(
            L10n.string(
              "Shows canonical infohashes present on 2+ monitored servers. "
                + "Does not imply shared storage."
            )
          )
          .accessibilityHint(
            L10n.string(
              "Shows canonical infohashes present on 2+ monitored servers. "
                + "Does not imply shared storage."
            )
          )

        if filter.hasActiveFilters {
          Button(L10n.string("Clear")) {
            let sortColumn = filter.sortColumn
            let sortAscending = filter.sortAscending
            filter = FleetBrowserFilter(
              sortColumn: sortColumn,
              sortAscending: sortAscending
            )
          }
          .controlSize(.small)
        }
      }

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          Picker(L10n.string("Server"), selection: $filter.serverID) {
            Text(L10n.string("All Servers")).tag(UUID?.none)
            ForEach(telemetryList) { telemetry in
              Text(telemetry.profileName).tag(UUID?.some(telemetry.id))
            }
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 150)
          .accessibilityLabel(L10n.string("Filter by server"))

          Picker(L10n.string("Activity"), selection: $filter.activity) {
            Text(L10n.string("All Activity")).tag(FleetActivityFilter.all)
            Text(L10n.string("Active")).tag(FleetActivityFilter.active)
            Text(L10n.string("Downloading")).tag(FleetActivityFilter.downloading)
            Text(L10n.string("Seeding")).tag(FleetActivityFilter.seeding)
            Text(L10n.string("Paused")).tag(FleetActivityFilter.paused)
            Text(L10n.string("Verifying")).tag(FleetActivityFilter.verifying)
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 140)
          .accessibilityLabel(L10n.string("Filter by activity"))

          Picker(L10n.string("Tracker"), selection: facetPickerBindingTracker) {
            Text(L10n.string("All Trackers")).tag(FacetTag.any)
            if facets.hasNoTracker {
              Text(L10n.string("No Tracker")).tag(FacetTag.none)
            }
            if facets.hasUnknownTracker {
              Text(L10n.string("Unknown Tracker")).tag(FacetTag.unknown)
            }
            if !facets.trackers.isEmpty {
              Divider()
              ForEach(facets.trackers, id: \.self) { host in
                Text(host).tag(FacetTag.valuePrefix + host)
              }
            }
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 155)
          .accessibilityLabel(L10n.string("Filter by tracker"))

          Picker(L10n.string("Label"), selection: facetPickerBindingLabel) {
            Text(L10n.string("All Labels")).tag(FacetTag.any)
            if facets.hasNoLabel {
              Text(L10n.string("No Label")).tag(FacetTag.none)
            }
            if !facets.labels.isEmpty {
              Divider()
              ForEach(facets.labels, id: \.self) { label in
                Text(label).tag(FacetTag.valuePrefix + label)
              }
            }
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 135)
          .accessibilityLabel(L10n.string("Filter by label"))

          Picker(L10n.string("Category"), selection: facetPickerBindingCategory) {
            Text(L10n.string("All Categories")).tag(FacetTag.any)
            if facets.hasUncategorized {
              Text(L10n.string("Uncategorized")).tag(FacetTag.none)
            }
            if facets.hasUnknownCategory {
              Text(L10n.string("Unknown Category")).tag(FacetTag.unknown)
            }
            if !facets.categories.isEmpty {
              Divider()
              ForEach(facets.categories, id: \.self) { cat in
                Text(cat).tag(FacetTag.valuePrefix + cat)
              }
            }
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 150)
          .accessibilityLabel(L10n.string("Filter by category"))

          Picker(L10n.string("Directory"), selection: facetPickerBindingDirectory) {
            Text(L10n.string("All Directories")).tag(FacetTag.any)
            if facets.hasUnknownDirectory {
              Text(L10n.string("Unknown Directory")).tag(FacetTag.unknown)
            }
            if !facets.directories.isEmpty {
              Divider()
              ForEach(facets.directories, id: \.self) { dir in
                Text(dir).tag(FacetTag.valuePrefix + dir)
              }
            }
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 165)
          .accessibilityLabel(L10n.string("Filter by directory"))

          Picker(L10n.string("H&R"), selection: $filter.hitAndRun) {
            Text(L10n.string("All H&R")).tag(FleetHitAndRunFilter.all)
            Text(L10n.string("At Risk")).tag(FleetHitAndRunFilter.atRisk)
            Text(L10n.string("Protected")).tag(FleetHitAndRunFilter.protected)
            Text(L10n.string("Pending")).tag(FleetHitAndRunFilter.pendingCompletion)
            Text(L10n.string("Satisfied")).tag(FleetHitAndRunFilter.satisfied)
            Text(L10n.string("N/A")).tag(FleetHitAndRunFilter.notApplicable)
            Text(L10n.string("Unknown")).tag(FleetHitAndRunFilter.unknown)
          }
          .pickerStyle(.menu)
          .controlSize(.small)
          .frame(maxWidth: 125)
          .accessibilityLabel(L10n.string("Filter by H&R status"))
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
  }

  private func tableArea(referenceNow: Date) -> some View {
    Group {
      if coordinator.isLoading && coordinator.rows.isEmpty {
        VStack(spacing: 10) {
          ProgressView()
          Text(L10n.string("Loading monitored server summaries..."))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if coordinator.rows.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "tablecells")
            .font(.system(size: 28))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
          Text(L10n.string("No matching torrents across monitored servers."))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Table(
          coordinator.rows,
          selection: $coordinator.selection,
          sortOrder: sortOrderBinding
        ) {
          // Split across two Group blocks to satisfy TableColumnBuilder's 10-child limit.
          Group {
            TableColumn(
              L10n.string("Server"), sortUsing: FleetBrowserSortComparator(column: .server)
            ) {
              row in
              serverCell(row)
            }
            .width(min: 100, ideal: 130, max: 190)

            TableColumn(L10n.string("Name"), sortUsing: FleetBrowserSortComparator(column: .name)) {
              row in
              nameCell(row)
            }
            .width(min: 200, ideal: 290)

            TableColumn(L10n.string("Size"), sortUsing: FleetBrowserSortComparator(column: .size)) {
              row in
              Text(Formatters.compactBytes(row.summary.totalSize))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(row.isStale ? .tertiary : .secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(Formatters.bytes(row.summary.totalSize))
            }
            .width(min: 66, ideal: 78, max: 110)

            TableColumn(
              L10n.string("Progress"),
              sortUsing: FleetBrowserSortComparator(column: .progress)
            ) { row in
              Text(Formatters.percent(row.summary.percentDone))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(row.isStale ? .tertiary : .secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 62, ideal: 72, max: 96)

            TableColumn(
              L10n.string("Status"),
              sortUsing: FleetBrowserSortComparator(column: .status)
            ) { row in
              statusCell(row)
            }
            .width(min: 92, ideal: 118, max: 160)

            TableColumn(
              L10n.string("Down Speed"),
              sortUsing: FleetBrowserSortComparator(column: .downloadSpeed)
            ) { row in
              Text(
                row.summary.rateDownload > 0
                  ? Formatters.compactSpeed(row.summary.rateDownload) : "—"
              )
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(
                row.isStale
                  ? Color.secondary.opacity(0.6)
                  : (row.summary.rateDownload > 0
                    ? ThroughputPalette.download(for: colorScheme) : .secondary)
              )
              .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 72, ideal: 86, max: 115)

            TableColumn(
              L10n.string("Up Speed"),
              sortUsing: FleetBrowserSortComparator(column: .uploadSpeed)
            ) { row in
              Text(
                row.summary.rateUpload > 0 ? Formatters.compactSpeed(row.summary.rateUpload) : "—"
              )
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(
                row.isStale
                  ? Color.secondary.opacity(0.6)
                  : (row.summary.rateUpload > 0
                    ? ThroughputPalette.upload(for: colorScheme) : .secondary)
              )
              .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 72, ideal: 86, max: 115)
          }

          Group {
            TableColumn(L10n.string("Ratio"), sortUsing: FleetBrowserSortComparator(column: .ratio))
            {
              row in
              Text(row.summary.uploadRatio.map(Formatters.ratio) ?? "—")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(row.summary.uploadRatio == nil ? .tertiary : .secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(
                  row.summary.uploadRatio == nil
                    ? L10n.string("Ratio unavailable in this summary")
                    : Formatters.ratio(row.summary.uploadRatio ?? 0)
                )
            }
            .width(min: 52, ideal: 64, max: 90)

            TableColumn(
              L10n.string("Tracker"),
              sortUsing: FleetBrowserSortComparator(column: .tracker)
            ) { row in
              trackerCell(row)
            }
            .width(min: 95, ideal: 135, max: 220)

            TableColumn(
              L10n.string("Category"),
              sortUsing: FleetBrowserSortComparator(column: .category)
            ) { row in
              categoryCell(row)
            }
            .width(min: 80, ideal: 110, max: 170)

            TableColumn(
              L10n.string("Directory"),
              sortUsing: FleetBrowserSortComparator(column: .directory)
            ) { row in
              Text(row.summary.downloadDir ?? L10n.string("Unknown"))
                .font(.system(size: 12))
                .foregroundStyle(row.summary.downloadDir == nil ? .tertiary : .secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help(
                  row.summary.downloadDir
                    ?? L10n.string("Directory unavailable in this summary")
                )
            }
            .width(min: 100, ideal: 150, max: 260)

            TableColumn(
              L10n.string("H&R"),
              sortUsing: FleetBrowserSortComparator(column: .hitAndRun)
            ) { row in
              hitAndRunCell(row)
            }
            .width(min: 76, ideal: 92, max: 125)

            TableColumn(
              L10n.string("Peers"),
              sortUsing: FleetBrowserSortComparator(column: .peers)
            ) { row in
              Text(Self.peerCountDisplayText(row.summary.peersConnected))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(row.summary.peersConnected == nil ? .tertiary : .secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 50, ideal: 62, max: 84)

            TableColumn(
              L10n.string("Added"),
              sortUsing: FleetBrowserSortComparator(column: .addedDate)
            ) { row in
              Text(
                row.summary.addedDate.map {
                  Formatters.compactRelativeDate($0, now: referenceNow)
                } ?? "—"
              )
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(row.summary.addedDate == nil ? .tertiary : .secondary)
              .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 88, max: 130)
          }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .onHover { hovering in
          isTableHovered = hovering
          coordinator.setSortOrderFrozen(hovering, filter: filter)
        }
        .onDisappear {
          isTableHovered = false
          coordinator.setSortOrderFrozen(false, filter: filter)
        }
        .onKeyPress(.return) {
          let visibleSelected = coordinator.visibleSelectedRows
          guard visibleSelected.count == 1, let row = visibleSelected.first else {
            return .ignored
          }
          appState.openFleetBrowserRow(row, openInspector: false)
          return .handled
        }
        .contextMenu(forSelectionType: FleetRowID.self) { ids in
          if ids.count == 1, let id = ids.first, let row = coordinator.visibleRow(for: id) {
            Button(L10n.format("Open on %@", row.serverName)) {
              appState.openFleetBrowserRow(row, openInspector: false)
            }
            Button(L10n.format("Inspect on %@", row.serverName)) {
              appState.openFleetBrowserRow(row, openInspector: true)
            }
            if row.summary.id.isCanonicalInfoHash {
              Divider()
              Button(L10n.string("Copy Infohash")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.summary.id.rawValue, forType: .string)
              }
            }
          } else if ids.count > 1 {
            let visible = ids.compactMap { coordinator.visibleRow(for: $0) }
            if !visible.isEmpty {
              ForEach(FleetBatchActionKind.allCases) { action in
                Button {
                  Task {
                    _ = await appState.prepareFleetBatchPreview(action: action, rows: visible)
                  }
                } label: {
                  Label(
                    L10n.format("Preview %@ (%lld)", action.localizedTitle, visible.count),
                    systemImage: action.symbolName
                  )
                }
              }
            }
          }
        } primaryAction: { ids in
          guard ids.count == 1, let id = ids.first, let row = coordinator.visibleRow(for: id) else {
            return
          }
          appState.openFleetBrowserRow(row, openInspector: false)
        }
      }
    }
  }

  private func serverCell(_ row: FleetBrowserRow) -> some View {
    HStack(spacing: 5) {
      Circle()
        .fill(availabilityColor(row.serverAvailability))
        .frame(width: 6.5, height: 6.5)
        .accessibilityHidden(true)
      Text(row.serverName)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(row.isStale ? .secondary : .primary)
        .lineLimit(1)
      if row.isStale {
        Text(L10n.string("Stale"))
          .font(.system(size: 9.5, weight: .semibold))
          .padding(.horizontal, 4)
          .padding(.vertical, 1)
          .background(Capsule().fill(Color.orange.opacity(0.18)))
          .foregroundStyle(.orange)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "\(row.serverName), \(AccessibilityFormatter.fleetAvailabilityLabel(row.serverAvailability))"
    )
  }

  private func nameCell(_ row: FleetBrowserRow) -> some View {
    let nameColor: Color =
      row.isStale
      ? .secondary
      : (row.summary.hasError ? .red : .primary)
    return HStack(spacing: 6) {
      if row.summary.hasError {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.red)
          .accessibilityHidden(true)
      }
      Text(row.summary.name)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(nameColor)
        .lineLimit(1)
        .truncationMode(.middle)
      if row.isSameHashAcrossServers {
        Text("×\(row.sameHashServerCount)")
          .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
          .padding(.horizontal, 4.5)
          .padding(.vertical, 1)
          .background(Capsule().fill(Color.purple.opacity(0.16)))
          .foregroundStyle(.purple)
          .help(
            L10n.format(
              "Same canonical infohash on %lld servers (does not imply shared storage).",
              row.sameHashServerCount
            )
          )
      }
    }
    .help(row.summary.redactedErrorMessage ?? row.summary.name)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(AccessibilityFormatter.fleetBrowserRowLabel(row: row))
    .accessibilityValue(AccessibilityFormatter.fleetBrowserRowValue(row: row))
    .accessibilityHint(L10n.format("Double-click or press Return to open on %@", row.serverName))
  }

  private func statusCell(_ row: FleetBrowserRow) -> some View {
    let label =
      row.summary.hasError
      ? L10n.string("Error")
      : row.summary.status.label
    let text = row.isStale ? "\(L10n.string("Stale")) · \(label)" : label
    return Text(text)
      .font(.system(size: 12))
      .foregroundStyle(
        row.isStale ? .orange : (row.summary.hasError ? .red : .secondary)
      )
      .lineLimit(1)
  }

  private func trackerCell(_ row: FleetBrowserRow) -> some View {
    Group {
      if !row.summary.hasTrackerEvidence {
        Text(L10n.string("Unknown"))
          .font(.system(size: 12))
          .foregroundStyle(.tertiary)
      } else if let host = row.summary.primaryTrackerHost {
        HStack(spacing: 5) {
          TrackerMonogramBadge(host: host, size: 13)
          Text(host)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      } else {
        Text(L10n.string("No Tracker"))
          .font(.system(size: 12))
          .foregroundStyle(.tertiary)
      }
    }
  }

  private func categoryCell(_ row: FleetBrowserRow) -> some View {
    Group {
      if !row.summary.hasCategoryEvidence {
        Text(L10n.string("Unknown"))
          .font(.system(size: 12))
          .foregroundStyle(.tertiary)
      } else if let category = row.summary.category {
        Text(category)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      } else {
        Text(L10n.string("Uncategorized"))
          .font(.system(size: 12))
          .foregroundStyle(.tertiary)
      }
    }
  }

  private func hitAndRunCell(_ row: FleetBrowserRow) -> some View {
    let label = AccessibilityFormatter.fleetHitAndRunLabel(row.hitAndRunState)
    let color: Color
    switch row.hitAndRunState {
    case .protected: color = .orange
    case .pendingCompletion: color = .blue
    case .satisfied: color = .green
    case .notApplicable: color = .secondary
    case .unknown: color = .secondary.opacity(0.7)
    }
    return Text(label)
      .font(.system(size: 11.5, weight: row.hitAndRunState == .protected ? .semibold : .regular))
      .foregroundStyle(color)
      .lineLimit(1)
      .help(
        row.hitAndRunState == .unknown
          ? L10n.string("Summary lacks required evidence to evaluate H&R.")
          : label
      )
  }

  private var selectionFooter: some View {
    let selected = coordinator.visibleSelectedRows
    let distinctServers = Set(selected.map(\.serverID)).count
    let totalSize = selected.reduce(Int64(0)) { $0 + $1.summary.totalSize }
    let hasSameHashSelection = selected.contains { $0.isSameHashAcrossServers }

    return HStack(spacing: 12) {
      Text(L10n.format("%lld rows", coordinator.rows.count))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)

      if !selected.isEmpty {
        Divider().frame(height: 12)
        Text(
          L10n.format(
            "%lld selected across %lld server(s) · %@",
            selected.count,
            distinctServers,
            Formatters.compactBytes(totalSize)
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.primary)

        if hasSameHashSelection {
          Text(L10n.string("Same hash does not imply shared storage"))
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      Spacer()

      if !selected.isEmpty {
        HStack(spacing: 6) {
          ForEach(FleetBatchActionKind.allCases) { action in
            Button {
              let frozen = selected
              Task {
                _ = await appState.prepareFleetBatchPreview(action: action, rows: frozen)
              }
            } label: {
              Label(action.localizedTitle, systemImage: action.symbolName)
            }
            .controlSize(.small)
            .disabled(appState.isFleetBatchRunning || appState.isFleetBatchReconciling)
            .accessibilityLabel(
              L10n.format("Preview %@ for %lld selected", action.localizedTitle, selected.count)
            )
          }
        }
      } else {
        Text(L10n.string("Select rows for batch actions"))
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }

      if selected.count == 1, let single = selected.first {
        Button(L10n.format("Open on %@", single.serverName)) {
          appState.openFleetBrowserRow(single, openInspector: false)
        }
        .controlSize(.small)
        .accessibilityHint(L10n.string("Switches to the owning server and selects this torrent"))
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 7)
    .background(ThemePalette.cardFill(for: colorScheme))
  }

  static func peerCountDisplayText(_ peersConnected: Int?) -> String {
    peersConnected.map { "\($0)" } ?? "—"
  }

  private func availabilityColor(_ availability: FleetServerAvailability) -> Color {
    switch availability {
    case .live: return .green
    case .stale: return .orange
    case .connecting: return .blue
    case .disconnected: return .red
    case .unmonitored: return Color.secondary.opacity(0.45)
    }
  }

  private enum FacetTag {
    static let any = "__any__"
    static let none = "__none__"
    static let unknown = "__unknown__"
    static let valuePrefix = "v:"
  }

  private func facetTag(_ facet: FleetFacetFilter) -> String {
    switch facet {
    case .any: return FacetTag.any
    case .none: return FacetTag.none
    case .unknown: return FacetTag.unknown
    case .value(let value): return FacetTag.valuePrefix + value
    }
  }

  private func parseFacetTag(_ tag: String) -> FleetFacetFilter {
    switch tag {
    case FacetTag.any: return .any
    case FacetTag.none: return .none
    case FacetTag.unknown: return .unknown
    default:
      if tag.hasPrefix(FacetTag.valuePrefix) {
        return .value(String(tag.dropFirst(FacetTag.valuePrefix.count)))
      }
      return .any
    }
  }
}
