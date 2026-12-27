import PurePTCore
import SwiftUI

struct DiskReclaimerSheet: View {
  private enum FreeSpaceProbeState: Equatable {
    case idle
    case checking
    case loaded(FreeSpaceResult)
    case unavailable(String)
  }

  private struct FreeSpaceQueryKey: Equatable {
    let profileID: UUID
    let isConnected: Bool
    let path: String
    let nonce: Int
  }

  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dismiss) private var dismiss

  @State private var selectedCandidateIDs: Set<TorrentID> = []
  @State private var searchQuery: String = ""
  @State private var sortOption: ReclaimSortOption = .score
  @State private var sortAscending: Bool = false
  @State private var isLockedSectionExpanded: Bool = false
  @State private var freeSpaceState: FreeSpaceProbeState = .idle
  @State private var freeSpaceProbeNonce: Int = 0
  @State private var pendingRemovalRequest: PendingRemovalRequest?
  @State private var isRemoving: Bool = false
  @State private var loadedReport: ReclaimReport?
  @State private var loadedReportKey: AppState.ReclaimReportRequestKey?
  @State private var loadedReportRevision: UInt64 = 0
  @State private var candidateCache = CandidateSnapshotCache()
  @State private var isLoadingReport: Bool = false
  @State private var reportLoadToken: UInt64 = 0
  @State private var prepareRemovalTask: Task<Void, Never>?
  @State private var prepareRemovalToken: UInt64 = 0
  @State private var isPreparingRemoval: Bool = false

  struct CandidateSnapshot: Equatable {
    let sortedCandidates: [ReclaimCandidate]
    let visibleCandidates: [ReclaimCandidate]
    let validVisibleIDs: Set<TorrentID>

    static let empty = CandidateSnapshot(
      sortedCandidates: [],
      visibleCandidates: [],
      validVisibleIDs: []
    )
  }

  /// Memoizes sorted/filtered reclaim candidates across unrelated SwiftUI body evaluations.
  final class CandidateSnapshotCache {
    private struct SortKey: Equatable {
      let reportRevision: UInt64
      let sortOption: ReclaimSortOption
      let sortAscending: Bool
    }

    private struct FilterKey: Equatable {
      let sortKey: SortKey
      let trimmedSearchQuery: String
    }

    private var cachedSortKey: SortKey?
    private var cachedSortedCandidates: [ReclaimCandidate] = []
    private var cachedFilterKey: FilterKey?
    private var cachedSnapshot: CandidateSnapshot = .empty

    private(set) var sortRecomputeCount: Int = 0
    private(set) var filterRecomputeCount: Int = 0

    func reset() {
      cachedSortKey = nil
      cachedSortedCandidates = []
      cachedFilterKey = nil
      cachedSnapshot = .empty
    }

    func snapshot(
      for report: ReclaimReport?,
      reportRevision: UInt64,
      sortOption: ReclaimSortOption,
      sortAscending: Bool,
      trimmedSearchQuery: String
    ) -> CandidateSnapshot {
      guard let report else {
        return .empty
      }
      let sortKey = SortKey(
        reportRevision: reportRevision,
        sortOption: sortOption,
        sortAscending: sortAscending
      )
      let filterKey = FilterKey(
        sortKey: sortKey,
        trimmedSearchQuery: trimmedSearchQuery
      )
      if cachedFilterKey == filterKey {
        return cachedSnapshot
      }

      let sortedCandidates: [ReclaimCandidate]
      if cachedSortKey == sortKey {
        sortedCandidates = cachedSortedCandidates
      } else {
        sortedCandidates = report.sortedCandidates(by: sortOption, ascending: sortAscending)
        cachedSortKey = sortKey
        cachedSortedCandidates = sortedCandidates
        sortRecomputeCount += 1
      }

      let visibleCandidates: [ReclaimCandidate]
      if trimmedSearchQuery.isEmpty {
        visibleCandidates = sortedCandidates
      } else {
        visibleCandidates = sortedCandidates.filter { candidate in
          if candidate.torrent.name.localizedCaseInsensitiveContains(trimmedSearchQuery) {
            return true
          }
          if let host = candidate.displayTrackerHost,
            host.localizedCaseInsensitiveContains(trimmedSearchQuery)
          {
            return true
          }
          if candidate.torrent.downloadDir.localizedCaseInsensitiveContains(trimmedSearchQuery) {
            return true
          }
          return false
        }
      }
      let snapshot = CandidateSnapshot(
        sortedCandidates: sortedCandidates,
        visibleCandidates: visibleCandidates,
        validVisibleIDs: Set(visibleCandidates.map(\.id))
      )
      cachedFilterKey = filterKey
      cachedSnapshot = snapshot
      filterRecomputeCount += 1
      return snapshot
    }
  }

  /// Derives the primary storage path from cached directory metadata without observing `torrents`.
  static func primaryStoragePath(
    sessionDownloadDir: String?,
    discoveredDirectories: [DiscoveredDownloadDirectory],
    presets: [String]
  ) -> String? {
    if let sessionDir = sessionDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines),
      !sessionDir.isEmpty
    {
      return sessionDir
    }
    if let bestDir = discoveredDirectories.first(where: { !$0.path.isEmpty })?.path {
      return bestDir
    }
    for preset in presets {
      let trimmed = preset.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed
      }
    }
    return nil
  }

  private struct SheetSnapshot {
    let report: ReclaimReport?
    let isReportCurrent: Bool
    let trimmedSearchQuery: String
    let sortedCandidates: [ReclaimCandidate]
    let visibleCandidates: [ReclaimCandidate]
    let validVisibleIDs: Set<TorrentID>
    let activeSelectedIDs: Set<TorrentID>
    let selectedBytes: Int64
    let currentFreeBytes: Int64?
    let projectedFreeBytes: Int64?
    let primaryStoragePath: String?
  }

  private var currentFreeBytes: Int64? {
    if case .loaded(let result) = freeSpaceState, result.hasKnownFreeSpace {
      return result.sizeBytes
    }
    return nil
  }

  private func makeSnapshot(
    currentReportKey: AppState.ReclaimReportRequestKey
  ) -> SheetSnapshot {
    let matchesCurrentServer =
      loadedReportKey?.profileID == currentReportKey.profileID
      && loadedReportKey?.connectionEpoch == currentReportKey.connectionEpoch
    let report = matchesCurrentServer ? loadedReport : nil
    let isReportCurrent =
      report != nil
      && loadedReportKey == currentReportKey
    let trimmedSearchQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let candidates = candidateCache.snapshot(
      for: report,
      reportRevision: loadedReportRevision,
      sortOption: sortOption,
      sortAscending: sortAscending,
      trimmedSearchQuery: trimmedSearchQuery
    )
    let activeSelectedIDs = selectedCandidateIDs.intersection(candidates.validVisibleIDs)
    let selectedBytes = report?.selectedReclaimableBytes(for: activeSelectedIDs) ?? 0
    let freeBytes = currentFreeBytes
    let projectedFreeBytes: Int64?
    if activeSelectedIDs.isEmpty {
      projectedFreeBytes = nil
    } else if let freeBytes, freeBytes >= 0 {
      projectedFreeBytes = SeedingAnalyticsBuilder.saturatingAdd(freeBytes, selectedBytes)
    } else {
      projectedFreeBytes = nil
    }

    let primaryStoragePath = Self.primaryStoragePath(
      sessionDownloadDir: appState.sessionConfig?.downloadDir,
      discoveredDirectories: appState.discoveredDownloadDirs,
      presets: appState.downloadDirPresetsForActiveServer
    )

    return SheetSnapshot(
      report: report,
      isReportCurrent: isReportCurrent,
      trimmedSearchQuery: trimmedSearchQuery,
      sortedCandidates: candidates.sortedCandidates,
      visibleCandidates: candidates.visibleCandidates,
      validVisibleIDs: candidates.validVisibleIDs,
      activeSelectedIDs: activeSelectedIDs,
      selectedBytes: selectedBytes,
      currentFreeBytes: freeBytes,
      projectedFreeBytes: projectedFreeBytes,
      primaryStoragePath: primaryStoragePath
    )
  }

  private func freeSpaceQueryKey(primaryStoragePath: String?) -> FreeSpaceQueryKey {
    FreeSpaceQueryKey(
      profileID: appState.selectedProfileID,
      isConnected: appState.connectionState.isConnected,
      path: primaryStoragePath ?? "",
      nonce: freeSpaceProbeNonce
    )
  }

  var body: some View {
    @Bindable var state = appState
    let currentReportKey = appState.currentReclaimReportRequestKey()
    let snapshot = makeSnapshot(currentReportKey: currentReportKey)
    let queryKey = freeSpaceQueryKey(primaryStoragePath: snapshot.primaryStoragePath)

    VStack(spacing: 0) {
      headerBar
      Divider()

      VStack(alignment: .leading, spacing: 12) {
        summaryStrip(snapshot: snapshot)
        filterControlsSection(
          state: $state,
          availableTrackerHosts: snapshot.report?.availableTrackerHosts ?? []
        )
        candidateListSection(snapshot: snapshot)
        if let report = snapshot.report, !report.lockedHitAndRun.isEmpty {
          lockedHitAndRunSection(report: report)
        }
      }
      .padding(16)

      Divider()
      footerBar(snapshot: snapshot, currentReportKey: currentReportKey)
    }
    .frame(minWidth: 820, idealWidth: 880, minHeight: 620, idealHeight: 680)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: currentReportKey) {
      await loadReport(for: currentReportKey)
    }
    .task(id: queryKey) {
      await queryFreeSpace(for: queryKey)
    }
    .onChange(of: sortOption) { _, newOption in
      sortAscending = newOption.defaultAscending
    }
    .onChange(of: appState.selectedProfileID) { _, _ in
      cancelPrepareRemovalTask()
      loadedReport = nil
      loadedReportKey = nil
      loadedReportRevision &+= 1
      candidateCache.reset()
      selectedCandidateIDs.removeAll()
      pendingRemovalRequest = nil
      appState.reclaimCriteria.trackerHostFilter = nil
      freeSpaceProbeNonce += 1
    }
    .onChange(of: currentReportKey.connectionEpoch) { _, _ in
      cancelPrepareRemovalTask()
      selectedCandidateIDs.removeAll()
      pendingRemovalRequest = nil
    }
    .onDisappear {
      cancelPrepareRemovalTask()
    }
    .onChange(of: currentReportKey.payloadGroupingRevision) { _, _ in
      // A replacement report can be superseded before it ever observes the missing ID.
      selectedCandidateIDs = appState.liveReclaimSelection(
        selectedCandidateIDs, from: loadedReportKey
      )
      prunePendingRequestIfTargetsMissing()
    }
    .onChange(of: appState.hitAndRunPolicy) { _, _ in
      prunePendingRequestIfTargetsMissing()
    }
    .onChange(of: appState.reclaimCriteria) { _, _ in
      prunePendingRequestIfTargetsMissing()
    }
    .sheet(item: $pendingRemovalRequest) { request in
      let initialWarning = appState.liveTorrents(for: request).contains {
        appState.hitAndRunEvaluation(for: $0).requiresRemovalWarning
      }
      RemoveTorrentConfirmationSheet(
        request: request,
        initialRequiresRemovalWarning: initialWarning,
        onCancel: {
          pendingRemovalRequest = nil
        },
        onConfirm: { deleteFiles, key in
          guard pendingRemovalRequest?.id == request.id,
            appState.hasAllRemovalTargets(for: request)
          else {
            pendingRemovalRequest = nil
            return
          }
          let liveTargets = appState.liveTorrents(for: request)
          let targetIDs = Set(liveTargets.map(\.id))
          pendingRemovalRequest = nil
          guard !liveTargets.isEmpty else { return }
          isRemoving = true
          Task {
            await appState.removeTorrents(
              liveTargets, deleteLocalData: deleteFiles, verifiedKey: key)
            selectedCandidateIDs.subtract(targetIDs.filter { appState.torrent(withID: $0) == nil })
            freeSpaceProbeNonce += 1
            isRemoving = false
          }
        }
      )
      .id(request.id)
      .environment(appState)
      .environment(\.locale, appState.languageMode.effectiveLocale)
      .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
  }

  private var headerBar: some View {
    HStack(spacing: 12) {
      Image(systemName: "externaldrive.badge.minus")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(.tint)
        .frame(width: 32, height: 32)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))

      VStack(alignment: .leading, spacing: 2) {
        Text("Disk Reclaimer")
          .font(.system(size: 15, weight: .semibold))
        Text("\(appState.selectedProfile.name) · \(appState.selectedProfile.displayAddress)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer()

      Button {
        appState.refreshNow()
        freeSpaceProbeNonce += 1
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Button("Close") {
        closeSheet()
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }

  private func summaryStrip(snapshot: SheetSnapshot) -> some View {
    let totalReclaimable = snapshot.report?.totalReclaimableBytes ?? 0
    let protectedCount = snapshot.report?.exclusions.hitAndRunProtectedCount ?? 0
    let crossSeedCount = snapshot.report?.crossSeedCandidateCount ?? 0
    let downloadingCount = snapshot.report?.exclusions.downloadingOrVerifyingCount ?? 0

    return HStack(spacing: 10) {
      summaryCard(
        title: "Reclaimable Space",
        value: snapshot.report == nil
          ? L10n.string("Checking…") : Formatters.bytes(totalReclaimable),
        subtitle: reclaimableCardSubtitle(snapshot: snapshot),
        symbol: "externaldrive.fill.badge.minus",
        tint: totalReclaimable > 0 ? .accentColor : .secondary
      )

      summaryCard(
        title: "Disk Free Space",
        value: freeSpaceCardValue,
        subtitle: freeSpaceCardSubtitle(snapshot: snapshot),
        symbol: "internaldrive",
        tint: snapshot.projectedFreeBytes != nil ? .green : .blue,
        helpText: freeSpaceErrorTooltip
      )

      summaryCard(
        title: "Safety Guardrails",
        value: snapshot.report == nil
          ? L10n.string("Checking…")
          : L10n.format("%lld protected", protectedCount),
        subtitle: crossSeedCount > 0
          ? L10n.format(
            "%lld downloading/verifying · %lld cross-seeded",
            downloadingCount,
            crossSeedCount
          )
          : L10n.format(
            "%lld downloading/verifying",
            downloadingCount
          ),
        symbol: "checkmark.shield.fill",
        tint: protectedCount > 0 ? .orange : .green
      )
    }
  }

  private func reclaimableCardSubtitle(snapshot: SheetSnapshot) -> String {
    guard let report = snapshot.report else {
      return L10n.string("Checking…")
    }
    let count = snapshot.activeSelectedIDs.count
    if count > 0 {
      return L10n.format("%lld selected (%@)", count, Formatters.bytes(snapshot.selectedBytes))
    }
    if report.candidates.count == 1 {
      return L10n.string("1 eligible torrent")
    }
    return L10n.format("%lld eligible torrents", report.candidates.count)
  }

  private var freeSpaceCardValue: String {
    switch freeSpaceState {
    case .idle, .checking:
      return L10n.string("Checking…")
    case .loaded(let space):
      return Formatters.bytes(space.sizeBytes)
    case .unavailable:
      return L10n.string("Free space unavailable")
    }
  }

  private func freeSpaceCardSubtitle(snapshot: SheetSnapshot) -> String {
    switch freeSpaceState {
    case .idle, .checking:
      return snapshot.primaryStoragePath ?? L10n.string("Daemon storage path")
    case .loaded(let space):
      if let projectedFreeBytes = snapshot.projectedFreeBytes {
        return L10n.format("→ %@ free", Formatters.bytes(projectedFreeBytes))
      }
      if let totalSize = space.totalSize {
        return L10n.format("of %@ total", Formatters.bytes(totalSize))
      }
      return space.path.isEmpty ? (snapshot.primaryStoragePath ?? "") : space.path
    case .unavailable:
      return snapshot.primaryStoragePath ?? L10n.string("Unable to query daemon disk space")
    }
  }

  private var freeSpaceErrorTooltip: String? {
    if case .unavailable(let detail) = freeSpaceState, !detail.isEmpty {
      return detail
    }
    return nil
  }

  private func summaryCard(
    title: String,
    value: String,
    subtitle: String,
    symbol: String,
    tint: Color,
    helpText: String? = nil
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 5) {
        Image(systemName: symbol)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(tint)
        Text(L10n.string(title))
          .font(.caption2.weight(.medium))
          .foregroundStyle(.secondary)
      }
      Text(value)
        .font(.system(size: 15, weight: .semibold).monospacedDigit())
        .lineLimit(1)
      Text(subtitle)
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .padding(11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
    .help(helpText ?? "")
  }

  private func filterControlsSection(
    state: Bindable<AppState>,
    availableTrackerHosts: [String]
  ) -> some View {
    let trackerSelection = Binding<String>(
      get: { appState.reclaimCriteria.trackerHostFilter ?? "" },
      set: { newValue in
        appState.reclaimCriteria.trackerHostFilter = newValue.isEmpty ? nil : newValue
      }
    )

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        labeledPicker(title: "Min Inactive") {
          Picker("Min Inactive", selection: state.reclaimCriteria.minInactiveDays) {
            ForEach(ReclaimInactivityPreset.allCases) { preset in
              Text(preset.localizedTitle).tag(preset.days)
            }
            if !ReclaimInactivityPreset.allCases.contains(where: {
              $0.days == appState.reclaimCriteria.minInactiveDays
            }) {
              Text(L10n.format("%lldd", appState.reclaimCriteria.minInactiveDays))
                .tag(appState.reclaimCriteria.minInactiveDays)
            }
          }
          .labelsHidden()
        }

        labeledPicker(title: "Min Size") {
          Picker("Min Size", selection: state.reclaimCriteria.minSizeBytes) {
            ForEach(ReclaimMinSizePreset.allCases) { preset in
              Text(preset.localizedTitle).tag(preset.bytes)
            }
            if !ReclaimMinSizePreset.allCases.contains(where: {
              $0.bytes == appState.reclaimCriteria.minSizeBytes
            }) {
              Text(Formatters.bytes(appState.reclaimCriteria.minSizeBytes))
                .tag(appState.reclaimCriteria.minSizeBytes)
            }
          }
          .labelsHidden()
        }

        labeledPicker(title: "Min Seeders") {
          Picker("Min Seeders", selection: state.reclaimCriteria.minSeeders) {
            ForEach(ReclaimMinSeedersPreset.allCases) { preset in
              Text(preset.localizedTitle).tag(preset.count)
            }
            if !ReclaimMinSeedersPreset.allCases.contains(where: {
              $0.count == appState.reclaimCriteria.minSeeders
            }) {
              Text(L10n.format("≥ %lld", appState.reclaimCriteria.minSeeders))
                .tag(appState.reclaimCriteria.minSeeders)
            }
          }
          .labelsHidden()
        }

        labeledPicker(title: "Min Ratio") {
          Picker("Min Ratio", selection: state.reclaimCriteria.minRatio) {
            ForEach(ReclaimMinRatioPreset.allCases) { preset in
              Text(preset.localizedTitle).tag(preset.ratio)
            }
            if !ReclaimMinRatioPreset.allCases.contains(where: {
              $0.ratio == appState.reclaimCriteria.minRatio
            }) {
              Text(L10n.format("≥ %@", String(format: "%.1f", appState.reclaimCriteria.minRatio)))
                .tag(appState.reclaimCriteria.minRatio)
            }
          }
          .labelsHidden()
        }

        Spacer(minLength: 0)
      }

      HStack(spacing: 10) {
        Picker("Tracker", selection: trackerSelection) {
          Text("All Trackers").tag("")
          ForEach(availableTrackerHosts, id: \.self) { host in
            Text(host).tag(host)
          }
        }
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 170)
        .accessibilityLabel(L10n.string("Tracker"))

        Toggle("Include unknown seeders", isOn: state.reclaimCriteria.includeUnknownSeederCount)
          .toggleStyle(.checkbox)
          .font(.caption)
          .disabled(appState.reclaimCriteria.minSeeders == 0)

        Spacer(minLength: 4)

        TextField("Filter torrents...", text: $searchQuery)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
          .frame(width: 170)

        Picker("Sort", selection: $sortOption) {
          ForEach(ReclaimSortOption.allCases) { option in
            Text(option.localizedTitle).tag(option)
          }
        }
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 128)
        .accessibilityLabel(L10n.string("Sort"))

        Button {
          sortAscending.toggle()
        } label: {
          Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
            .font(.system(size: 11, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(sortAscending ? L10n.string("Sort Ascending") : L10n.string("Sort Descending"))

        Button("Reset") {
          resetFilters()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(11)
    .background(RoundedRectangle(cornerRadius: 9).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func labeledPicker<Content: View>(
    title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    HStack(spacing: 5) {
      Text(L10n.string(title))
        .font(.caption)
        .foregroundStyle(.secondary)
      content()
        .controlSize(.small)
    }
  }

  private func candidateListSection(snapshot: SheetSnapshot) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Button("Select All") {
          guard snapshot.isReportCurrent else { return }
          selectedCandidateIDs.formUnion(snapshot.validVisibleIDs)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(snapshot.visibleCandidates.isEmpty || !snapshot.isReportCurrent)

        Button("Deselect All") {
          selectedCandidateIDs.removeAll()
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(snapshot.activeSelectedIDs.isEmpty)

        if isLoadingReport || (snapshot.report != nil && !snapshot.isReportCurrent) {
          ProgressView()
            .controlSize(.mini)
        }

        Spacer()

        Text(
          L10n.format(
            "%lld of %lld selected · %@",
            snapshot.activeSelectedIDs.count,
            snapshot.visibleCandidates.count,
            Formatters.bytes(snapshot.selectedBytes)
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(Color.primary.opacity(0.03))

      Divider()

      if snapshot.report == nil {
        VStack(spacing: 8) {
          ProgressView()
            .controlSize(.small)
          Text("Checking…")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
      } else if snapshot.visibleCandidates.isEmpty {
        emptyCandidatesView(snapshot: snapshot)
      } else {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(Array(snapshot.visibleCandidates.enumerated()), id: \.element.id) {
              index, candidate in
              candidateRow(
                candidate,
                isSelected: snapshot.activeSelectedIDs.contains(candidate.id),
                selectionEnabled: snapshot.isReportCurrent
              )
              if index < snapshot.visibleCandidates.count - 1 {
                Divider()
                  .padding(.leading, 36)
              }
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
    .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func emptyCandidatesView(snapshot: SheetSnapshot) -> some View {
    let reportCandidatesEmpty = snapshot.report?.candidates.isEmpty ?? true
    let protectedCount = snapshot.report?.exclusions.hitAndRunProtectedCount ?? 0
    let downloadingCount = snapshot.report?.exclusions.downloadingOrVerifyingCount ?? 0
    let filteredOutCount = snapshot.report?.exclusions.filteredOutCount ?? 0

    return VStack(spacing: 8) {
      Image(systemName: "checkmark.circle")
        .font(.system(size: 26, weight: .light))
        .foregroundStyle(.secondary)
      Text(
        reportCandidatesEmpty
          ? L10n.string("No torrents match the current cleanup filters.")
          : L10n.format("No candidates match \"%@\".", snapshot.trimmedSearchQuery)
      )
      .font(.callout.weight(.medium))

      Text(
        L10n.format(
          "%lld H&R protected · %lld downloading/verifying · %lld filtered out",
          protectedCount,
          downloadingCount,
          filteredOutCount
        )
      )
      .font(.caption.monospacedDigit())
      .foregroundStyle(.secondary)

      Button("Reset Filters") {
        resetFilters()
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(24)
  }

  private func candidateRow(
    _ candidate: ReclaimCandidate,
    isSelected: Bool,
    selectionEnabled: Bool
  ) -> some View {
    let toggleBinding = Binding<Bool>(
      get: { isSelected },
      set: { checked in
        guard selectionEnabled else { return }
        if checked {
          selectedCandidateIDs.insert(candidate.id)
        } else {
          selectedCandidateIDs.remove(candidate.id)
        }
      }
    )

    return HStack(spacing: 10) {
      Toggle("", isOn: toggleBinding)
        .toggleStyle(.checkbox)
        .labelsHidden()
        .disabled(!selectionEnabled)
        .accessibilityLabel(candidate.torrent.name)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(candidate.torrent.name)
            .font(.system(size: 12.5, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(candidate.torrent.name)

          candidateStatusBadge(for: candidate.hitAndRunEvaluation)

          if candidate.hasProtectedCrossSeedSibling {
            Text("H&R Sibling")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.red)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color.red.opacity(0.14)))
              .help(
                L10n.string(
                  "A cross-seeded sibling sharing this payload is H&R-protected. Deleting local "
                    + "files would break it."
                )
              )
          } else if candidate.hasCrossSeedSiblings {
            Text(L10n.format("Cross-Seed (%lld)", candidate.crossSeedSiblingCount))
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.orange)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color.orange.opacity(0.14)))
              .help(
                L10n.format(
                  "%lld sibling torrent(s) share this payload. Disk space is reclaimed only when "
                    + "all siblings are removed.",
                  candidate.crossSeedSiblingCount
                )
              )
          }
        }

        HStack(spacing: 8) {
          Text(candidate.displayTrackerHost ?? L10n.string("No Tracker"))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)

          Text("·")
            .foregroundStyle(.tertiary)

          Text(inactiveLabel(for: candidate))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

          Text("·")
            .foregroundStyle(.tertiary)

          Text(seederLabel(for: candidate))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

          Text("·")
            .foregroundStyle(.tertiary)

          Text(L10n.format("Ratio %@", Formatters.ratio(candidate.normalizedRatio)))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }

      Spacer(minLength: 8)

      Text(Formatters.bytes(candidate.reclaimableBytes))
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
        .frame(width: 84, alignment: .trailing)

      scoreBadge(score: candidate.score)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .contentShape(Rectangle())
    .onTapGesture {
      toggleBinding.wrappedValue.toggle()
    }
  }

  @ViewBuilder
  private func candidateStatusBadge(for evaluation: HitAndRunEvaluation) -> some View {
    if evaluation.status == .satisfied {
      Text("H&R Cleared")
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(ThemePalette.successForegroundPair.color(for: colorScheme))
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(
          Capsule().fill(ThemePalette.successFillPair.color(for: colorScheme))
        )
        .overlay(
          Capsule().strokeBorder(
            ThemePalette.successBorderPair.color(for: colorScheme),
            lineWidth: 0.6
          )
        )
    } else {
      Text("No H&R Rule")
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
  }

  private func inactiveLabel(for candidate: ReclaimCandidate) -> String {
    guard let seconds = candidate.inactiveSeconds else {
      return L10n.string("Inactive: Unknown")
    }
    return L10n.format("Inactive %@", Formatters.duration(seconds))
  }

  private func seederLabel(for candidate: ReclaimCandidate) -> String {
    guard let seeders = candidate.seederCount else {
      return L10n.string("Seeders: Unknown")
    }
    return L10n.format("%lld seeders", seeders)
  }

  private func scoreBadge(score: Double) -> some View {
    let rounded = Int(score.rounded())
    let tint: Color = rounded >= 70 ? .green : (rounded >= 40 ? .blue : .secondary)
    return Text(L10n.format("Score %lld", rounded))
      .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
      .padding(.horizontal, 7)
      .padding(.vertical, 2.5)
      .background(Capsule().fill(tint.opacity(0.14)))
      .foregroundStyle(tint)
      .frame(width: 72, alignment: .trailing)
  }

  private func lockedHitAndRunSection(report: ReclaimReport) -> some View {
    DisclosureGroup(isExpanded: $isLockedSectionExpanded) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 7) {
          Image(systemName: "lock.shield.fill")
            .foregroundStyle(ThemePalette.warningForegroundPair.color(for: colorScheme))
          Text(
            L10n.string(
              "These torrents have not yet met H&R seeding requirements and are locked to prevent "
                + "accidental deletion."
            )
          )
          .font(.caption)
          .foregroundStyle(ThemePalette.warningForegroundPair.color(for: colorScheme))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(ThemePalette.warningFillPair.color(for: colorScheme))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(ThemePalette.warningBorderPair.color(for: colorScheme), lineWidth: 0.75)
        )

        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(Array(report.lockedHitAndRun.enumerated()), id: \.element.id) { index, locked in
              lockedRow(locked)
              if index < report.lockedHitAndRun.count - 1 {
                Divider()
                  .padding(.leading, 28)
              }
            }
          }
        }
        .frame(maxHeight: 140)
      }
      .padding(.top, 6)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "lock.fill")
          .font(.caption)
          .foregroundStyle(.orange)
        Text(L10n.format("H&R Protected (Excluded · %lld)", report.lockedHitAndRun.count))
          .font(.caption.weight(.semibold))
        Spacer()
        Text(Formatters.bytes(report.lockedHitAndRunBytes))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .padding(11)
    .background(RoundedRectangle(cornerRadius: 9).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 9)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func lockedRow(_ locked: ReclaimLockedTorrent) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.fill")
        .font(.system(size: 11))
        .foregroundStyle(.orange)

      VStack(alignment: .leading, spacing: 2) {
        Text(locked.torrent.name)
          .font(.caption.weight(.medium))
          .lineLimit(1)
          .truncationMode(.middle)
        HStack(spacing: 6) {
          Text(locked.displayTrackerHost ?? L10n.string("No Tracker"))
          Text("·")
          Text(locked.hitAndRunEvaluation.shortRemainingSummary)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
      }

      Spacer()

      Text(Formatters.bytes(locked.reclaimableBytes))
        .font(.caption.weight(.medium).monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 5)
    .padding(.horizontal, 4)
    .opacity(0.78)
    .help(locked.hitAndRunEvaluation.tooltipText)
  }

  private func footerBar(
    snapshot: SheetSnapshot,
    currentReportKey: AppState.ReclaimReportRequestKey
  ) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        if snapshot.activeSelectedIDs.isEmpty {
          Text("Select torrents to reclaim disk space.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          HStack(spacing: 6) {
            Text(
              L10n.format(
                "%lld selected · %@ reclaimable",
                snapshot.activeSelectedIDs.count,
                Formatters.bytes(snapshot.selectedBytes)
              )
            )
            .font(.callout.weight(.medium).monospacedDigit())

            if let projectedFreeBytes = snapshot.projectedFreeBytes {
              Text(L10n.format("→ %@ free", Formatters.bytes(projectedFreeBytes)))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.green)
            }
          }

          let selectedCandidates =
            snapshot.report?.candidates.filter {
              snapshot.activeSelectedIDs.contains($0.id)
            } ?? []
          if selectedCandidates.contains(where: \.hasProtectedCrossSeedSibling) {
            Text("Selection shares files with an H&R-protected sibling.")
              .font(.caption2)
              .foregroundStyle(.red)
          } else if selectedCandidates.contains(where: \.hasCrossSeedSiblings),
            snapshot.selectedBytes == 0
              || selectedCandidates.contains(where: { $0.nonCandidateSiblingCount > 0 })
          {
            Text("Shared cross-seed files won't be freed while unselected siblings remain.")
              .font(.caption2)
              .foregroundStyle(.orange)
          }
        }
      }

      Spacer()

      Button("Close", role: .cancel) {
        closeSheet()
      }
      .keyboardShortcut(.cancelAction)

      Button("Remove Selected...", role: .destructive) {
        guard !isPreparingRemoval, snapshot.isReportCurrent, let report = snapshot.report else {
          return
        }
        let key = appState.currentReclaimReportRequestKey()
        let ids = snapshot.activeSelectedIDs
        if key == currentReportKey {
          startPrepareRemoval(key: key, ids: ids, report: report, reloadFirst: false)
        } else if appState.currentReclaimReportRequestKey(now: currentReportKey.referenceNow)
          == currentReportKey
        {
          // The clock rolled over before the next poll. Refresh and recheck the exact selection.
          startPrepareRemoval(key: key, ids: ids, report: report, reloadFirst: true)
        }
      }
      .buttonStyle(.borderedProminent)
      .tint(.red)
      .disabled(
        snapshot.activeSelectedIDs.isEmpty
          || isRemoving
          || isPreparingRemoval
          || !snapshot.isReportCurrent
          || snapshot.report == nil
      )
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }

  private func cancelPrepareRemovalTask() {
    prepareRemovalToken &+= 1
    prepareRemovalTask?.cancel()
    prepareRemovalTask = nil
    isPreparingRemoval = false
  }

  private func startPrepareRemoval(
    key: AppState.ReclaimReportRequestKey,
    ids: Set<TorrentID>,
    report: ReclaimReport,
    reloadFirst: Bool
  ) {
    cancelPrepareRemovalTask()
    let token = prepareRemovalToken
    isPreparingRemoval = true
    prepareRemovalTask = Task {
      defer {
        if prepareRemovalToken == token {
          prepareRemovalTask = nil
          isPreparingRemoval = false
        }
      }
      let targetReport: ReclaimReport
      if reloadFirst {
        await loadReport(for: key)
        guard !Task.isCancelled, prepareRemovalToken == token, !isRemoving,
          pendingRemovalRequest == nil, loadedReportKey == key,
          appState.currentReclaimReportRequestKey() == key,
          makeSnapshot(currentReportKey: key).activeSelectedIDs == ids,
          let loadedReport
        else { return }
        targetReport = loadedReport
      } else {
        targetReport = report
      }
      guard let request = await appState.prepareReclaimRemovalRequest(for: ids, in: targetReport),
        !Task.isCancelled, prepareRemovalToken == token, !isRemoving,
        pendingRemovalRequest == nil, loadedReportKey == key,
        appState.currentReclaimReportRequestKey() == key,
        makeSnapshot(currentReportKey: key).activeSelectedIDs == ids
      else { return }
      pendingRemovalRequest = request
    }
  }

  private func queryFreeSpace(for key: FreeSpaceQueryKey) async {
    guard key.isConnected, !key.path.isEmpty else {
      freeSpaceState = .unavailable("")
      return
    }
    freeSpaceState = .checking
    do {
      let result = try await appState.getFreeSpace(path: key.path)
      guard !Task.isCancelled else { return }
      if result.hasKnownFreeSpace {
        freeSpaceState = .loaded(result)
      } else {
        freeSpaceState = .unavailable(L10n.string("Free space unavailable"))
      }
    } catch {
      guard !Task.isCancelled else { return }
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      freeSpaceState = .unavailable(redacted)
    }
  }

  private func loadReport(for requestKey: AppState.ReclaimReportRequestKey) async {
    if loadedReportKey?.profileID != requestKey.profileID
      || loadedReportKey?.connectionEpoch != requestKey.connectionEpoch
    {
      loadedReport = nil
      loadedReportKey = nil
      loadedReportRevision &+= 1
      candidateCache.reset()
    }
    if let fresh = appState.cachedReclaimReportIfFresh(for: requestKey),
      appState.currentReclaimReportRequestKey() == requestKey
    {
      applyLoadedReport(fresh, for: requestKey)
      reportLoadToken &+= 1
      isLoadingReport = false
      return
    }
    reportLoadToken &+= 1
    let myToken = reportLoadToken
    isLoadingReport = true
    defer {
      if reportLoadToken == myToken {
        isLoadingReport = false
      }
    }
    guard let report = await appState.loadReclaimReport() else { return }
    guard !Task.isCancelled,
      appState.currentReclaimReportRequestKey() == requestKey
    else {
      return
    }
    applyLoadedReport(report, for: requestKey)
  }

  private func applyLoadedReport(
    _ report: ReclaimReport,
    for requestKey: AppState.ReclaimReportRequestKey
  ) {
    if loadedReport != report {
      loadedReport = report
      loadedReportRevision &+= 1
    }
    loadedReportKey = requestKey

    if let hostFilter = appState.reclaimCriteria.trackerHostFilter,
      !report.availableTrackerHosts.contains(where: {
        $0.caseInsensitiveCompare(hostFilter) == .orderedSame
      })
    {
      appState.reclaimCriteria.trackerHostFilter = nil
      return
    }

    let validIDs = Set(report.candidates.map(\.id))
    selectedCandidateIDs.formIntersection(validIDs)
    if let request = pendingRemovalRequest,
      !request.torrentIDs.allSatisfy(validIDs.contains)
    {
      pendingRemovalRequest = nil
    }
  }

  private func prunePendingRequestIfTargetsMissing() {
    if let request = pendingRemovalRequest, !appState.hasAllRemovalTargets(for: request) {
      pendingRemovalRequest = nil
    }
  }

  private func resetFilters() {
    appState.reclaimCriteria = ReclaimCriteria()
    searchQuery = ""
    sortOption = .score
    sortAscending = false
  }

  private func closeSheet() {
    dismiss()
  }
}
