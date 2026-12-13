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

  @State private var selectedCandidateIDs: Set<Int> = []
  @State private var searchQuery: String = ""
  @State private var sortOption: ReclaimSortOption = .score
  @State private var sortAscending: Bool = false
  @State private var isLockedSectionExpanded: Bool = false
  @State private var freeSpaceState: FreeSpaceProbeState = .idle
  @State private var freeSpaceProbeNonce: Int = 0
  @State private var pendingRemovalRequest: PendingRemovalRequest?
  @State private var isRemoving: Bool = false

  private var report: ReclaimReport {
    appState.reclaimReport()
  }

  private var sortedCandidates: [ReclaimCandidate] {
    report.sortedCandidates(by: sortOption, ascending: sortAscending)
  }

  private var trimmedSearchQuery: String {
    searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var visibleCandidates: [ReclaimCandidate] {
    let query = trimmedSearchQuery
    guard !query.isEmpty else { return sortedCandidates }
    return sortedCandidates.filter { candidate in
      if candidate.torrent.name.localizedCaseInsensitiveContains(query) { return true }
      if let host = candidate.displayTrackerHost,
        host.localizedCaseInsensitiveContains(query)
      {
        return true
      }
      if candidate.torrent.downloadDir.localizedCaseInsensitiveContains(query) { return true }
      return false
    }
  }

  private var primaryStoragePath: String? {
    SeedingReclaimer.primaryStoragePath(
      sessionDownloadDir: appState.sessionConfig?.downloadDir,
      torrents: appState.torrents,
      presets: appState.downloadDirPresetsForActiveServer
    )
  }

  private var freeSpaceQueryKey: FreeSpaceQueryKey {
    FreeSpaceQueryKey(
      profileID: appState.selectedProfileID,
      isConnected: appState.connectionState.isConnected,
      path: primaryStoragePath ?? "",
      nonce: freeSpaceProbeNonce
    )
  }

  private var activeSelectedIDs: Set<Int> {
    let validVisibleIDs = Set(visibleCandidates.map(\.id))
    return selectedCandidateIDs.intersection(validVisibleIDs)
  }

  private var selectedBytes: Int64 {
    report.selectedReclaimableBytes(for: activeSelectedIDs)
  }

  private var currentFreeBytes: Int64? {
    if case .loaded(let result) = freeSpaceState, result.hasKnownFreeSpace {
      return result.sizeBytes
    }
    return nil
  }

  private var projectedFreeBytes: Int64? {
    guard !activeSelectedIDs.isEmpty else { return nil }
    return report.projectedFreeSpaceBytes(
      currentFreeBytes: currentFreeBytes,
      selectedIDs: activeSelectedIDs
    )
  }

  var body: some View {
    @Bindable var state = appState

    VStack(spacing: 0) {
      headerBar
      Divider()

      VStack(alignment: .leading, spacing: 12) {
        summaryStrip
        filterControlsSection(state: $state)
        candidateListSection
        if !report.lockedHitAndRun.isEmpty {
          lockedHitAndRunSection
        }
      }
      .padding(16)

      Divider()
      footerBar
    }
    .frame(minWidth: 820, idealWidth: 880, minHeight: 620, idealHeight: 680)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: freeSpaceQueryKey) {
      await queryFreeSpace(for: freeSpaceQueryKey)
    }
    .onChange(of: sortOption) { _, newOption in
      sortAscending = newOption.defaultAscending
    }
    .onChange(of: appState.selectedProfileID) { _, _ in
      selectedCandidateIDs.removeAll()
      pendingRemovalRequest = nil
      appState.reclaimCriteria.trackerHostFilter = nil
      freeSpaceProbeNonce += 1
    }
    .onChange(of: appState.torrents) { _, _ in
      pruneSelectionsAndPendingRequest()
    }
    .onChange(of: appState.hitAndRunPolicy) { _, _ in
      pruneSelectionsAndPendingRequest()
    }
    .onChange(of: appState.reclaimCriteria) { _, _ in
      pruneSelectionsAndPendingRequest()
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
        onConfirm: { deleteFiles in
          let liveTargets = appState.liveTorrents(for: request)
          let targetIDs = Set(liveTargets.map(\.id))
          pendingRemovalRequest = nil
          guard !liveTargets.isEmpty else { return }
          isRemoving = true
          Task {
            await appState.removeTorrents(liveTargets, deleteLocalData: deleteFiles)
            selectedCandidateIDs.subtract(targetIDs)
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

  private var summaryStrip: some View {
    HStack(spacing: 10) {
      summaryCard(
        title: "Reclaimable Space",
        value: Formatters.bytes(report.totalReclaimableBytes),
        subtitle: reclaimableCardSubtitle,
        symbol: "externaldrive.fill.badge.minus",
        tint: report.totalReclaimableBytes > 0 ? .accentColor : .secondary
      )

      summaryCard(
        title: "Disk Free Space",
        value: freeSpaceCardValue,
        subtitle: freeSpaceCardSubtitle,
        symbol: "internaldrive",
        tint: projectedFreeBytes != nil ? .green : .blue,
        helpText: freeSpaceErrorTooltip
      )

      summaryCard(
        title: "Safety Guardrails",
        value: L10n.format("%lld protected", report.exclusions.hitAndRunProtectedCount),
        subtitle: report.crossSeedCandidateCount > 0
          ? L10n.format(
            "%lld downloading/verifying · %lld cross-seeded",
            report.exclusions.downloadingOrVerifyingCount,
            report.crossSeedCandidateCount
          )
          : L10n.format(
            "%lld downloading/verifying",
            report.exclusions.downloadingOrVerifyingCount
          ),
        symbol: "checkmark.shield.fill",
        tint: report.exclusions.hitAndRunProtectedCount > 0 ? .orange : .green
      )
    }
  }

  private var reclaimableCardSubtitle: String {
    let count = activeSelectedIDs.count
    if count > 0 {
      return L10n.format("%lld selected (%@)", count, Formatters.bytes(selectedBytes))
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

  private var freeSpaceCardSubtitle: String {
    switch freeSpaceState {
    case .idle, .checking:
      return primaryStoragePath ?? L10n.string("Daemon storage path")
    case .loaded(let space):
      if let projectedFreeBytes {
        return L10n.format("→ %@ free", Formatters.bytes(projectedFreeBytes))
      }
      if let totalSize = space.totalSize {
        return L10n.format("of %@ total", Formatters.bytes(totalSize))
      }
      return space.path.isEmpty ? (primaryStoragePath ?? "") : space.path
    case .unavailable:
      return primaryStoragePath ?? L10n.string("Unable to query daemon disk space")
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

  private func filterControlsSection(state: Bindable<AppState>) -> some View {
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
          ForEach(report.availableTrackerHosts, id: \.self) { host in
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

  private var candidateListSection: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Button("Select All") {
          selectedCandidateIDs.formUnion(visibleCandidates.map(\.id))
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(visibleCandidates.isEmpty)

        Button("Deselect All") {
          selectedCandidateIDs.removeAll()
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(activeSelectedIDs.isEmpty)

        Spacer()

        Text(
          L10n.format(
            "%lld of %lld selected · %@",
            activeSelectedIDs.count,
            visibleCandidates.count,
            Formatters.bytes(selectedBytes)
          )
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(Color.primary.opacity(0.03))

      Divider()

      if visibleCandidates.isEmpty {
        emptyCandidatesView
      } else {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(Array(visibleCandidates.enumerated()), id: \.element.id) { index, candidate in
              candidateRow(candidate)
              if index < visibleCandidates.count - 1 {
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

  private var emptyCandidatesView: some View {
    VStack(spacing: 8) {
      Image(systemName: "checkmark.circle")
        .font(.system(size: 26, weight: .light))
        .foregroundStyle(.secondary)
      Text(
        report.candidates.isEmpty
          ? L10n.string("No torrents match the current cleanup filters.")
          : L10n.format("No candidates match \"%@\".", trimmedSearchQuery)
      )
      .font(.callout.weight(.medium))

      Text(
        L10n.format(
          "%lld H&R protected · %lld downloading/verifying · %lld filtered out",
          report.exclusions.hitAndRunProtectedCount,
          report.exclusions.downloadingOrVerifyingCount,
          report.exclusions.filteredOutCount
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

  private func candidateRow(_ candidate: ReclaimCandidate) -> some View {
    let isSelected = activeSelectedIDs.contains(candidate.id)
    let toggleBinding = Binding<Bool>(
      get: { isSelected },
      set: { checked in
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

  private var lockedHitAndRunSection: some View {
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

  private var footerBar: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        if activeSelectedIDs.isEmpty {
          Text("Select torrents to reclaim disk space.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          HStack(spacing: 6) {
            Text(
              L10n.format(
                "%lld selected · %@ reclaimable",
                activeSelectedIDs.count,
                Formatters.bytes(selectedBytes)
              )
            )
            .font(.callout.weight(.medium).monospacedDigit())

            if let projectedFreeBytes {
              Text(L10n.format("→ %@ free", Formatters.bytes(projectedFreeBytes)))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.green)
            }
          }

          let selectedCandidates = report.candidates.filter {
            activeSelectedIDs.contains($0.id)
          }
          if selectedCandidates.contains(where: \.hasProtectedCrossSeedSibling) {
            Text("Selection shares files with an H&R-protected sibling.")
              .font(.caption2)
              .foregroundStyle(.red)
          } else if selectedCandidates.contains(where: \.hasCrossSeedSiblings),
            selectedBytes == 0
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
        pendingRemovalRequest = appState.makeReclaimRemovalRequest(
          for: activeSelectedIDs,
          in: report
        )
      }
      .buttonStyle(.borderedProminent)
      .tint(.red)
      .disabled(activeSelectedIDs.isEmpty || isRemoving)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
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

  private func pruneSelectionsAndPendingRequest() {
    if let hostFilter = appState.reclaimCriteria.trackerHostFilter,
      !report.availableTrackerHosts.contains(where: {
        $0.caseInsensitiveCompare(hostFilter) == .orderedSame
      })
    {
      appState.reclaimCriteria.trackerHostFilter = nil
    }

    let validIDs = Set(report.candidates.map(\.id))
    selectedCandidateIDs.formIntersection(validIDs)

    if let request = pendingRemovalRequest {
      let remainingIDs = request.torrentIDs.filter { appState.torrent(withID: $0) != nil }
      if remainingIDs.isEmpty {
        pendingRemovalRequest = nil
      } else if remainingIDs != request.torrentIDs {
        pendingRemovalRequest = PendingRemovalRequest(
          id: request.id,
          torrentIDs: remainingIDs,
          defaultDeleteLocalData: request.defaultDeleteLocalData
        )
      }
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
