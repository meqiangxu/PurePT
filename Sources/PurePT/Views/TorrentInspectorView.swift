import AppKit
import PurePTCore
import SwiftUI

/// Pure presentation helpers for the Torrent Inspector with strict passkey/credential redaction.
enum TorrentInspectorPresentation: Sendable {
  static func overviewErrorMessage(for torrent: Torrent) -> String? {
    guard torrent.hasError, let message = torrent.displayErrorMessage else {
      return nil
    }
    let sanitized = SensitiveTextRedactor.redactSensitiveText(message)
    return sanitized.isEmpty ? nil : sanitized
  }

  static func overviewErrorDiagnosis(
    for torrent: Torrent,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) -> TrackerErrorDiagnosis? {
    guard let message = overviewErrorMessage(for: torrent) else {
      return nil
    }
    return dictionary.diagnose(rawError: message, locale: locale)
  }

  static func trackerAnnounceURL(for tracker: TrackerStat) -> String {
    tracker.redactedAnnounceURL
  }

  static func trackerAnnounceResult(for tracker: TrackerStat) -> String? {
    let sanitized = tracker.redactedLastAnnounceResult
    return sanitized.isEmpty ? nil : sanitized
  }

  static func trackerErrorDiagnosis(
    for tracker: TrackerStat,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) -> TrackerErrorDiagnosis? {
    guard !tracker.lastAnnounceSucceeded, let result = trackerAnnounceResult(for: tracker) else {
      return nil
    }
    return dictionary.diagnose(rawError: result, locale: locale)
  }
}

enum InspectorSpeedLimitPolicy {
  static func parsePositiveKBps(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value >= 1 else { return nil }
    return value
  }

  static func autoApplyValueOnToggleOn(draftText: String) -> Int? {
    parsePositiveKBps(draftText)
  }

  static func autoApplyValueOnCommit(
    isLimited: Bool,
    draftText: String,
    appliedLimited: Bool,
    appliedLimit: Int
  ) -> Int? {
    guard isLimited, let parsed = parsePositiveKBps(draftText) else { return nil }
    if !appliedLimited || parsed != appliedLimit {
      return parsed
    }
    return nil
  }
}

enum InspectorSeedingLimitPolicy: Sendable {
  static func parseNonNegativeRatio(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
    return value
  }

  static func parsePositiveIdleMinutes(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value > 0 else { return nil }
    return value
  }

  static func autoApplyRatioOnCommit(
    mode: SeedLimitMode,
    draftText: String,
    appliedMode: SeedLimitMode,
    appliedRatio: Double
  ) -> Double? {
    guard mode == .single, let parsed = parseNonNegativeRatio(draftText) else {
      return nil
    }
    let baseline = Double(String(format: "%.2f", max(0, appliedRatio))) ?? max(0, appliedRatio)
    if appliedMode != .single || abs(parsed - baseline) > 1e-6 {
      return parsed
    }
    return nil
  }

  static func autoApplyIdleOnCommit(
    mode: SeedLimitMode,
    draftText: String,
    appliedMode: SeedLimitMode,
    appliedMinutes: Int
  ) -> Int? {
    guard mode == .single, let parsed = parsePositiveIdleMinutes(draftText) else {
      return nil
    }
    if appliedMode != .single || parsed != max(1, appliedMinutes) {
      return parsed
    }
    return nil
  }
}

enum InspectorDraftOwnershipPolicy: Sendable {
  static func canDispatchUserEdit(
    targetTorrentID: TorrentID,
    selectedTorrentID: TorrentID?,
    isSaving: Bool
  ) -> Bool {
    !isSaving && selectedTorrentID == targetTorrentID
  }

  static func shouldCommitPendingBandwidthOnSwitch(
    previousTorrentID: TorrentID,
    nextTorrentID: TorrentID,
    draftOwnerTorrentID: TorrentID?,
    isSaving: Bool
  ) -> Bool {
    !isSaving && previousTorrentID != nextTorrentID && draftOwnerTorrentID == previousTorrentID
  }

  static func shouldCommitPendingLimitsOnSwitch(
    previousTorrentID: TorrentID,
    nextTorrentID: TorrentID,
    draftOwnerTorrentID: TorrentID?,
    isSaving: Bool
  ) -> Bool {
    !isSaving && previousTorrentID != nextTorrentID && draftOwnerTorrentID == previousTorrentID
  }
}

enum InspectorProbePolicy: Sendable {
  static func shouldLoadFreeSpace(
    isInspectorPresented: Bool,
    isConnected: Bool,
    trimmedPath: String
  ) -> Bool {
    isInspectorPresented && isConnected && !trimmedPath.isEmpty
  }

  static func shouldScanLocalFiles(
    isInspectorPresented: Bool,
    selectedTab: InspectorTab,
    hasLocalBaseDirectory: Bool
  ) -> Bool {
    isInspectorPresented && selectedTab == .files && hasLocalBaseDirectory
  }

  static func shouldInspectHardlinks(
    isInspectorPresented: Bool,
    hasLocalBaseDirectory: Bool
  ) -> Bool {
    isInspectorPresented && hasLocalBaseDirectory
  }
}

struct TorrentInspectorView: View {
  private enum BandwidthField: Hashable {
    case downloadLimit
    case uploadLimit
  }

  private struct InspectorFreeSpaceKey: Equatable {
    let profileID: UUID
    let isConnected: Bool
    let isInspectorPresented: Bool
    let path: String
  }

  private struct InspectorLimitSyncKey: Equatable {
    let torrentID: TorrentID
    let seedRatioMode: SeedLimitMode
    let seedRatioLimit: Double
    let seedIdleMode: SeedLimitMode
    let seedIdleLimit: Int
  }

  private struct InspectorBandwidthSyncKey: Equatable {
    let torrentID: TorrentID
    let downloadLimited: Bool
    let downloadLimit: Int
    let uploadLimited: Bool
    let uploadLimit: Int
    let honorsSessionLimits: Bool
    let bandwidthPriority: TorrentBandwidthPriority
  }

  private struct InspectorLocalFilesKey: Equatable {
    let torrentID: TorrentID
    let downloadDir: String
    let profileID: UUID
    let isLocalProfile: Bool
    let remotePathMappings: [RemotePathMapping]
    let selectedTab: InspectorTab
    let isInspectorPresented: Bool
    let fileCompletionSignature: Int
  }

  private struct InspectorHardlinkKey: Equatable {
    let torrentID: TorrentID
    let downloadDir: String
    let profileID: UUID
    let isLocalProfile: Bool
    let remotePathMappings: [RemotePathMapping]
    let isInspectorPresented: Bool
    let effectiveFileCount: Int
    let isCompleted: Bool
  }

  @Environment(AppState.self) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @State private var savePathFreeSpace: FreeSpaceResult?
  @State private var loadedFreeSpaceQueryPath: String?
  @State private var isLoadingFreeSpace: Bool = false
  @State private var draftRatioMode: SeedLimitMode = .global
  @State private var draftRatioLimitText: String = "2.00"
  @State private var draftIdleMode: SeedLimitMode = .global
  @State private var draftIdleLimitText: String = "30"
  @State private var isSavingSeedingLimits: Bool = false
  @State private var syncedLimitTorrentID: TorrentID?
  @State private var draftDownloadLimited: Bool = false
  @State private var draftDownloadLimitText: String = "0"
  @State private var draftUploadLimited: Bool = false
  @State private var draftUploadLimitText: String = "0"
  @State private var draftHonorsSessionLimits: Bool = true
  @State private var draftBandwidthPriority: TorrentBandwidthPriority = .normal
  private enum LimitField: Hashable {
    case ratioLimit
    case idleLimit
  }

  @State private var limitDraftTorrent: Torrent?
  @FocusState private var focusedLimitField: LimitField?
  @State private var isSavingBandwidth: Bool = false
  @State private var syncedBandwidthTorrentID: TorrentID?
  @State private var bandwidthDraftTorrent: Torrent?
  @FocusState private var focusedBandwidthField: BandwidthField?
  @State private var existingLocalURLsByNodeID: [String: URL] = [:]
  @State private var hardlinkCountsByNodeID: [String: Int] = [:]
  @State private var existingLocalURLsIdentityKey: String?
  @State private var hardlinkSummary: HardlinkInspectionSummary?
  @State private var hardlinkSummaryTorrentID: TorrentID?
  @State private var hardlinkSummaryDownloadDir: String?
  @State private var hardlinkSummaryProfileID: UUID?
  @State private var fileSearchQuery: String = ""
  @State private var expandedFileDirIDs: Set<String> = []
  @State private var expandedFileDirIdentityKey: String?
  @State private var fileTreeCache = InspectorFileTreeCacheStore()
  @State private var pendingTrackerRemoval: PendingTrackerRemoval?

  private struct PendingTrackerRemoval: Identifiable {
    let torrent: Torrent
    let torrentIdentityKey: String
    let tracker: TrackerStat
    let expectedAnnounce: String
    var id: String { "\(torrent.id)-\(torrentIdentityKey)-\(tracker.id)" }

    init(torrent: Torrent, tracker: TrackerStat) {
      self.torrent = torrent
      self.torrentIdentityKey = torrent.stableIdentityKey
      self.tracker = tracker
      self.expectedAnnounce = tracker.announce
    }
  }

  var body: some View {
    @Bindable var state = appState

    if let torrent = appState.selectedTorrent {
      VStack(spacing: 0) {
        inspectorHeader(for: torrent)

        Picker("Inspector Section", selection: $state.selectedInspectorTab) {
          ForEach(InspectorTab.allCases) { tab in
            Text(tabTitle(tab, for: torrent)).tag(tab)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .accessibilityLabel(L10n.string("Inspector Section"))
        .accessibilityValue(tabTitle(appState.selectedInspectorTab, for: torrent))

        Divider()

        ScrollView {
          Group {
            switch appState.selectedInspectorTab {
            case .overview:
              overviewTab(for: torrent)
            case .trackers:
              trackersTab(for: torrent)
            case .files:
              filesTab(for: torrent)
            case .peers:
              peersTab(for: torrent)
            }
          }
          .padding(14)
        }
      }
      .background(Color(nsColor: .windowBackgroundColor))
      .task(id: freeSpaceKey(for: torrent)) {
        await loadFreeSpace(for: torrent)
      }
      .task(id: hardlinkInspectionKey(for: torrent)) {
        await loadHardlinkSummary(for: torrent)
      }
      .task(id: limitSyncKey(for: torrent)) {
        if let previous = limitDraftTorrent,
          InspectorDraftOwnershipPolicy.shouldCommitPendingLimitsOnSwitch(
            previousTorrentID: previous.id,
            nextTorrentID: torrent.id,
            draftOwnerTorrentID: syncedLimitTorrentID,
            isSaving: isSavingSeedingLimits
          )
        {
          commitPendingLimitDrafts(for: previous)
        }
        syncLimitDrafts(from: torrent)
      }
      .task(id: bandwidthSyncKey(for: torrent)) {
        if let previous = bandwidthDraftTorrent,
          InspectorDraftOwnershipPolicy.shouldCommitPendingBandwidthOnSwitch(
            previousTorrentID: previous.id,
            nextTorrentID: torrent.id,
            draftOwnerTorrentID: syncedBandwidthTorrentID,
            isSaving: isSavingBandwidth
          )
        {
          commitPendingBandwidthDrafts(for: previous)
        }
        syncBandwidthDrafts(from: torrent)
      }
      .onDisappear {
        if let current = limitDraftTorrent,
          syncedLimitTorrentID == current.id
        {
          commitPendingLimitDrafts(for: current)
        }
        if let current = bandwidthDraftTorrent,
          syncedBandwidthTorrentID == current.id
        {
          commitPendingBandwidthDrafts(for: current)
        }
        limitDraftTorrent = nil
        bandwidthDraftTorrent = nil
        syncedBandwidthTorrentID = nil
        syncedLimitTorrentID = nil
        existingLocalURLsByNodeID = [:]
        hardlinkCountsByNodeID = [:]
        existingLocalURLsIdentityKey = nil
        pendingTrackerRemoval = nil
      }
      .onChange(of: torrent.id) { _, _ in
        existingLocalURLsByNodeID = [:]
        hardlinkCountsByNodeID = [:]
        existingLocalURLsIdentityKey = nil
        pendingTrackerRemoval = nil
      }
      .onChange(of: torrent.stableIdentityKey) { _, _ in
        existingLocalURLsByNodeID = [:]
        hardlinkCountsByNodeID = [:]
        existingLocalURLsIdentityKey = nil
        pendingTrackerRemoval = nil
      }
      .onChange(of: focusedLimitField) { oldField, newField in
        guard let owner = limitDraftTorrent,
          syncedLimitTorrentID == owner.id,
          !isSavingSeedingLimits
        else { return }
        if oldField == .ratioLimit && newField != .ratioLimit {
          if InspectorSeedingLimitPolicy.autoApplyRatioOnCommit(
            mode: draftRatioMode,
            draftText: draftRatioLimitText,
            appliedMode: owner.seedRatioMode,
            appliedRatio: owner.seedRatioLimit
          ) != nil {
            submitRatioLimit(for: owner, allowPreviousOnBlur: true)
          }
        }
        if oldField == .idleLimit && newField != .idleLimit {
          if InspectorSeedingLimitPolicy.autoApplyIdleOnCommit(
            mode: draftIdleMode,
            draftText: draftIdleLimitText,
            appliedMode: owner.seedIdleMode,
            appliedMinutes: owner.seedIdleLimit
          ) != nil {
            submitIdleLimit(for: owner, allowPreviousOnBlur: true)
          }
        }
      }
      .confirmationDialog(
        L10n.string("Remove Tracker?"),
        isPresented: Binding(
          get: { pendingTrackerRemoval != nil },
          set: { if !$0 { pendingTrackerRemoval = nil } }
        ),
        presenting: pendingTrackerRemoval
      ) { item in
        Button("Remove Tracker", role: .destructive) {
          pendingTrackerRemoval = nil
          Task {
            await appState.removeTracker(
              trackerID: item.tracker.id,
              expectedAnnounce: item.expectedAnnounce,
              from: item.torrent
            )
          }
        }
        Button("Cancel", role: .cancel) {
          pendingTrackerRemoval = nil
        }
      } message: { item in
        Text(
          L10n.format(
            "Remove tracker %@ from %@?",
            item.tracker.redactedAnnounceURL,
            item.torrent.name
          )
        )
      }
      .onChange(of: focusedBandwidthField) { oldField, newField in
        guard let owner = bandwidthDraftTorrent,
          syncedBandwidthTorrentID == owner.id,
          !isSavingBandwidth
        else { return }
        if oldField == .downloadLimit && newField != .downloadLimit {
          if InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
            isLimited: draftDownloadLimited,
            draftText: draftDownloadLimitText,
            appliedLimited: owner.downloadLimited,
            appliedLimit: owner.downloadLimit
          ) != nil {
            submitDownloadLimit(for: owner, allowPreviousOnBlur: true)
          }
        } else if oldField == .uploadLimit && newField != .uploadLimit {
          if InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
            isLimited: draftUploadLimited,
            draftText: draftUploadLimitText,
            appliedLimited: owner.uploadLimited,
            appliedLimit: owner.uploadLimit
          ) != nil {
            submitUploadLimit(for: owner, allowPreviousOnBlur: true)
          }
        }
      }
    } else if appState.selectedTorrents.count > 1 {
      batchSelectionSummaryView(for: appState.selectedTorrents)
        .background(Color(nsColor: .windowBackgroundColor))
    } else {
      VStack(spacing: 10) {
        Image(systemName: "sidebar.right")
          .font(.system(size: 28, weight: .light))
          .foregroundStyle(.tertiary)
        Text("No Torrent Selected")
          .font(.headline)
        Text("Click any torrent in the list to inspect trackers, files, peers, and save path.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .padding(.horizontal, 20)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func tabTitle(_ tab: InspectorTab, for torrent: Torrent) -> String {
    switch tab {
    case .overview: return L10n.string("Info")
    case .trackers: return L10n.format("Trackers (%lld)", torrent.trackerStats.count)
    case .files:
      if appState.isLoadingSelectedTorrentFiles && torrent.files.isEmpty {
        return L10n.string("Files")
      }
      return L10n.format("Files (%lld)", torrent.files.count)
    case .peers: return L10n.format("Peers (%lld)", torrent.peersConnected)
    }
  }

  private func inspectorHeader(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 8) {
        VStack(alignment: .leading, spacing: 4) {
          Text(torrent.name)
            .font(.system(size: 13.5, weight: .semibold))
            .lineLimit(2)
            .textSelection(.enabled)

          HStack(spacing: 6) {
            Text(torrent.status.label)
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color.primary.opacity(0.08)))

            if torrent.isPrivate {
              Label("Private", systemImage: "lock.fill")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.green.opacity(0.14)))
                .foregroundStyle(.green)
            }

            if let hardlinkSummary, hardlinkSummary.hasHardlinks {
              Label("Hardlinked", systemImage: "link")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.teal.opacity(0.16)))
                .foregroundStyle(.teal)
                .help(
                  L10n.format(
                    "%lld of %lld inspected file(s) are hardlinked elsewhere (up to ×%lld links).",
                    hardlinkSummary.hardlinkedFileCount,
                    hardlinkSummary.inspectedFileCount,
                    hardlinkSummary.maxLinkCount
                  )
                )
            }
          }
        }

        Spacer()
      }

      HStack(spacing: 6) {
        Button {
          Task { await appState.toggleStartPause(for: torrent) }
        } label: {
          Label(
            torrent.status.isPaused ? L10n.string("Resume") : L10n.string("Pause"),
            systemImage: torrent.status.isPaused ? "play.fill" : "pause.fill"
          )
          .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button {
          Task { await appState.reannounceTorrent(torrent) }
        } label: {
          Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button {
          Task { await appState.verifyTorrent(torrent) }
        } label: {
          Label("Verify", systemImage: "checkmark.seal")
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(12)
  }

  // MARK: - Overview Tab

  private func overviewTab(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if let msg = TorrentInspectorPresentation.overviewErrorMessage(for: torrent) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.white)
            Text(torrent.errorCategoryLabel)
              .font(.caption.weight(.bold))
              .foregroundStyle(.white)
          }
          Text(msg)
            .font(.caption)
            .foregroundStyle(.white)
            .textSelection(.enabled)

          if let diagnosis = TorrentInspectorPresentation.overviewErrorDiagnosis(for: torrent) {
            VStack(alignment: .leading, spacing: 3) {
              Text(diagnosis.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
              Text(diagnosis.explanation)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.92))
              Text(L10n.format("Next Step: %@", diagnosis.action))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.18)))
          }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.red.opacity(0.88)))
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("Progress")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Text(Formatters.percent(torrent.displayedProgress))
            .font(.caption.weight(.semibold).monospacedDigit())
        }
        ProgressView(value: torrent.displayedProgress)
          .tint(torrent.hasError ? .red : (torrent.status == .seed ? .green : .blue))
      }

      PieceMapCardView(
        pieceMap: appState.cachedPieceMap(for: torrent),
        expectedPieceCount: torrent.pieceCount,
        expectedPieceSize: torrent.pieceSize,
        isLoading: appState.isLoadingSelectedTorrentPieceMap,
        accentColor: torrent.hasError ? .red : (torrent.status == .seed ? .green : .blue)
      )

      InspectorThroughputSparklineCard(torrent: torrent)

      LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
        metricTile(title: "Total Size", value: Formatters.bytes(torrent.effectiveTotalBytes))
        metricTile(title: "Share Ratio", value: Formatters.ratio(torrent.uploadRatio))
        metricTile(title: "Downloaded", value: Formatters.bytes(torrent.downloadedEver))
        metricTile(title: "Uploaded", value: Formatters.bytes(torrent.uploadedEver))
        metricTile(title: "Download Speed", value: Formatters.compactSpeed(torrent.rateDownload))
        metricTile(title: "Upload Speed", value: Formatters.compactSpeed(torrent.rateUpload))
        metricTile(title: "ETA", value: Formatters.eta(torrent.eta))
        metricTile(
          title: "Peers",
          value: "\(torrent.peersConnected) "
            + "(↓\(torrent.peersSendingToUs) ↑\(torrent.peersGettingFromUs))"
        )
        metricTile(
          title: "Seeding Time",
          value: (torrent.secondsSeeding > 0 || torrent.isCompleted)
            ? Formatters.hoursDuration(torrent.secondsSeeding) : "—"
        )
        metricTile(
          title: "Download Time",
          value: torrent.secondsDownloading > 0
            ? Formatters.duration(torrent.secondsDownloading) : "—"
        )
      }

      hitAndRunAndTargetsCard(for: torrent)

      bandwidthAndQueueCard(for: torrent)

      labelsCard(for: [torrent])

      // Save path card
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("Save Path")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          if isLoadingFreeSpace && savePathFreeSpace == nil {
            ProgressView()
              .controlSize(.mini)
          }
          Button {
            appState.openMoveDataSheet(for: [torrent])
          } label: {
            Label("Move...", systemImage: "folder.badge.gearshape")
              .font(.caption2)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .help("Move Data or Relink Location")

          Button {
            copyToPasteboard(torrent.downloadDir)
          } label: {
            Image(systemName: "doc.on.doc")
              .font(.caption)
          }
          .buttonStyle(.plain)
          .help("Copy Save Path")
          .accessibilityLabel(L10n.string("Copy Save Path"))

          if appState.resolveTorrentRootLocation(for: torrent) != nil {
            Button {
              Task { await appState.revealTorrentInFinder(torrent) }
            } label: {
              Image(systemName: "folder")
                .font(.caption)
            }
            .buttonStyle(.plain)
            .help("Reveal in Finder")
            .accessibilityLabel(L10n.string("Reveal in Finder"))
          }
        }

        Text(torrent.downloadDir.isEmpty ? "—" : torrent.downloadDir)
          .font(.system(size: 11.5, design: .monospaced))
          .textSelection(.enabled)
          .foregroundStyle(.primary)

        if let space = savePathFreeSpace {
          savePathFreeSpaceRow(space: space, torrent: torrent)
        }

        if let hardlinkSummary, hardlinkSummary.availability == .inspected {
          hardlinkOverviewRow(summary: hardlinkSummary)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

      // Added, Completed, Activity & Hash metadata
      VStack(alignment: .leading, spacing: 6) {
        infoRow(label: "Added", value: Formatters.absoluteDate(torrent.addedDate))
        if torrent.doneDate > 0 {
          infoRow(label: "Completed", value: Formatters.absoluteDate(torrent.doneDate))
        }
        if torrent.activityDate > 0 {
          infoRow(label: "Activity", value: Formatters.relativeDate(torrent.activityDate))
            .help(Formatters.absoluteDate(torrent.activityDate))
        }
        if !torrent.hashString.isEmpty {
          HStack(alignment: .top) {
            Text("Hash")
              .font(.caption)
              .foregroundStyle(.secondary)
              .frame(width: 68, alignment: .leading)
            Text(torrent.hashString)
              .font(.system(size: 11, design: .monospaced))
              .textSelection(.enabled)
              .lineLimit(2)
            Spacer()
            Button {
              copyToPasteboard(torrent.hashString)
            } label: {
              Image(systemName: "doc.on.doc")
                .font(.caption2)
            }
            .buttonStyle(.plain)
            .help("Copy Info Hash")
            .accessibilityLabel(L10n.string("Copy Info Hash"))
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
    }
  }

  // MARK: - Trackers Tab

  private func trackersTab(for torrent: Torrent) -> some View {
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

  // MARK: - Files Tab

  private func filesTab(for torrent: Torrent) -> some View {
    let effectiveInputExpandedIDs =
      expandedFileDirIdentityKey == torrent.stableIdentityKey
      ? expandedFileDirIDs
      : []
    let snapshot = fileTreeCache.resolve(
      identityKey: torrent.stableIdentityKey,
      files: torrent.files,
      fileStats: torrent.fileStats,
      searchQuery: fileSearchQuery,
      expandedDirIDs: effectiveInputExpandedIDs
    )
    let fileCount = torrent.files.count
    let allIndices = snapshot.topology.allIndices
    let wantedCount = snapshot.stats.wantedCount
    let wantedBytes = snapshot.stats.wantedBytes
    let totalBytes = snapshot.stats.totalBytes
    let trimmedQuery = fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let isFiltering = !trimmedQuery.isEmpty
    let displayedTreeNodes = snapshot.displayedTreeNodes
    let allDirIDs = snapshot.topology.allDirIDs
    let effectiveExpandedIDs = snapshot.effectiveExpandedIDs
    let visibleRows = snapshot.visibleRows
    let matchingIndices = snapshot.matchingIndices
    let matchingWantedCount = snapshot.stats.matchingWantedCount

    return VStack(alignment: .leading, spacing: 8) {
      if fileCount == 0 && appState.isLoadingSelectedTorrentFiles {
        ProgressView("Loading file list...")
          .controlSize(.small)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 20)
      } else if fileCount == 0 {
        Text("File list not yet available (waiting for torrent metadata).")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.vertical, 20)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 6) {
            Text(L10n.format("%lld / %lld wanted", wantedCount, fileCount))
              .font(.caption.weight(.semibold).monospacedDigit())
            if isFiltering {
              Text("·")
                .font(.caption)
                .foregroundStyle(.tertiary)
              Text(L10n.format("%lld of %lld files", matchingIndices.count, fileCount))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(Formatters.compactBytes(wantedBytes)) / \(Formatters.compactBytes(totalBytes))")
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }

          HStack(spacing: 6) {
            HStack(spacing: 4) {
              Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
              TextField("Filter files...", text: $fileSearchQuery)
                .textFieldStyle(.plain)
                .font(.caption)
              if !fileSearchQuery.isEmpty {
                Button {
                  fileSearchQuery = ""
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
              }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.05))
            )
            .overlay(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
          }

          HStack(spacing: 6) {
            if isFiltering {
              Button("Select Matching") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: matchingIndices,
                    wanted: true
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(matchingIndices.isEmpty || matchingWantedCount == matchingIndices.count)

              Button("Deselect Matching") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: matchingIndices,
                    wanted: false
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(matchingWantedCount == 0)
            } else {
              Button("Select All") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: allIndices,
                    wanted: true
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(wantedCount == fileCount)

              Button("Deselect All") {
                Task {
                  await appState.setFilesWanted(
                    torrentID: torrent.id,
                    fileIndices: allIndices,
                    wanted: false
                  )
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(wantedCount == 0)
            }

            Spacer()

            if !allDirIDs.isEmpty && !isFiltering {
              Button("Expand All") {
                expandedFileDirIDs = allDirIDs
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(allDirIDs.isSubset(of: expandedFileDirIDs))

              Button("Collapse All") {
                expandedFileDirIDs.removeAll()
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(expandedFileDirIDs.isEmpty)
            }
          }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

        if displayedTreeNodes.isEmpty {
          HStack(spacing: 6) {
            Text(L10n.format("No files matching \"%@\"", trimmedQuery))
              .font(.caption)
              .foregroundStyle(.secondary)
            Button("Clear") {
              fileSearchQuery = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          }
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(14)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
        } else {
          LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(visibleRows) { row in
              let rowMetrics = snapshot.stats.metricsByNodeID[row.node.id] ?? .empty
              InspectorFileRowView(
                node: row.node,
                metrics: rowMetrics,
                depth: row.depth,
                isExpanded: effectiveExpandedIDs.contains(row.node.id),
                isFilterActive: isFiltering,
                localURL: existingLocalURLsByNodeID[row.node.id],
                hardlinkCount: hardlinkCountsByNodeID[row.node.id],
                isIINAInstalled: appState.isIINAInstalled,
                supportedFilePriorities: appState.backendCapabilities.supportedFilePriorities,
                onToggleExpand: {
                  guard !isFiltering else { return }
                  if expandedFileDirIDs.contains(row.node.id) {
                    expandedFileDirIDs.remove(row.node.id)
                  } else {
                    expandedFileDirIDs.insert(row.node.id)
                  }
                },
                onToggleWanted: {
                  let targetWanted = InspectorFileTreeBuilder.targetWantedValue(
                    forToggling: rowMetrics)
                  Task {
                    await appState.setFilesWanted(
                      torrentID: torrent.id,
                      fileIndices: row.node.descendantFileIndices,
                      wanted: targetWanted
                    )
                  }
                },
                onSetPriority: { priority in
                  Task {
                    await appState.setFilesPriority(
                      torrentID: torrent.id,
                      fileIndices: row.node.descendantFileIndices,
                      priority: priority
                    )
                  }
                },
                onOpenInIINA: { url in
                  Task { await appState.openLocalFileInIINA(url) }
                },
                onOpenWithDefaultApp: { url in
                  Task { await appState.openLocalFileWithDefaultApp(url) }
                },
                onRevealInFinder: { url in
                  Task { await appState.revealLocalURLInFinder(url) }
                }
              )
            }
          }
          .padding(8)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme))
          )
          .id(torrent.id)
        }
      }
    }
    .onAppear {
      initializeExpandedDirectoriesIfNeeded(
        identityKey: torrent.stableIdentityKey,
        topLevelDirIDs: snapshot.topology.topLevelDirIDs
      )
    }
    .onChange(of: torrent.stableIdentityKey) { _, newKey in
      fileSearchQuery = ""
      expandedFileDirIdentityKey = nil
      expandedFileDirIDs = []
      initializeExpandedDirectoriesIfNeeded(
        identityKey: newKey,
        topLevelDirIDs: snapshot.topology.topLevelDirIDs
      )
    }
    .onChange(of: torrent.files.count) { _, _ in
      initializeExpandedDirectoriesIfNeeded(
        identityKey: torrent.stableIdentityKey,
        topLevelDirIDs: snapshot.topology.topLevelDirIDs
      )
    }
    .task(
      id: localFilesKey(
        for: torrent,
        visibleRows: visibleRows,
        metricsByNodeID: snapshot.stats.metricsByNodeID
      )
    ) {
      await refreshExistingLocalFiles(
        for: torrent,
        visibleRows: visibleRows,
        metricsByNodeID: snapshot.stats.metricsByNodeID
      )
    }
  }

  private func initializeExpandedDirectoriesIfNeeded(
    identityKey: String,
    topLevelDirIDs: Set<String>
  ) {
    guard expandedFileDirIdentityKey != identityKey, !topLevelDirIDs.isEmpty else { return }
    expandedFileDirIdentityKey = identityKey
    expandedFileDirIDs = topLevelDirIDs
  }

  private func localFilesKey(
    for torrent: Torrent,
    visibleRows: [FlattenedInspectorTopologyRow],
    metricsByNodeID: [String: InspectorFileNodeMetrics]
  ) -> InspectorLocalFilesKey {
    var hasher = Hasher()
    let cappedRows = visibleRows.prefix(InspectorLocalFileScanner.defaultMaxProbedNodes)
    hasher.combine(cappedRows.count)
    for row in cappedRows {
      hasher.combine(row.id)
      hasher.combine(metricsByNodeID[row.id]?.isCompleted ?? false)
    }
    return InspectorLocalFilesKey(
      torrentID: torrent.id,
      downloadDir: torrent.downloadDir,
      profileID: appState.selectedProfile.id,
      isLocalProfile: appState.selectedProfile.isLocal,
      remotePathMappings: appState.selectedProfile.remotePathMappings,
      selectedTab: appState.selectedInspectorTab,
      isInspectorPresented: appState.isInspectorPresented,
      fileCompletionSignature: hasher.finalize()
    )
  }

  private func refreshExistingLocalFiles(
    for torrent: Torrent,
    visibleRows: [FlattenedInspectorTopologyRow],
    metricsByNodeID: [String: InspectorFileNodeMetrics]
  ) async {
    let baseDirectory = appState.resolveLocalBaseDirectory(for: torrent)
    guard
      InspectorProbePolicy.shouldScanLocalFiles(
        isInspectorPresented: appState.isInspectorPresented,
        selectedTab: appState.selectedInspectorTab,
        hasLocalBaseDirectory: baseDirectory != nil
      ),
      let baseDirectory
    else {
      existingLocalURLsByNodeID = [:]
      hardlinkCountsByNodeID = [:]
      existingLocalURLsIdentityKey = nil
      return
    }

    let expectedIdentityKey = torrent.stableIdentityKey
    let resolved = await Task.detached(priority: .utility) {
      InspectorLocalFileScanner.scan(
        rows: visibleRows,
        metricsByNodeID: metricsByNodeID,
        baseDirectory: baseDirectory
      )
    }.value

    guard !Task.isCancelled,
      appState.selectedTorrent?.stableIdentityKey == expectedIdentityKey
    else {
      return
    }
    existingLocalURLsByNodeID = resolved.urls
    hardlinkCountsByNodeID = resolved.linkCounts
    existingLocalURLsIdentityKey = expectedIdentityKey
  }

  // MARK: - Peers Tab

  private func peersTab(for torrent: Torrent) -> some View {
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

  // MARK: - Batch Selection Summary & Labels Card

  private func batchSelectionSummaryView(for selected: [Torrent]) -> some View {
    let totalSize = selected.reduce(Int64(0)) { $0 + $1.effectiveTotalBytes }
    let completedBytes = selected.reduce(Int64(0)) { $0 + $1.completedBytes }
    let totalDownloadSpeed = selected.reduce(Int64(0)) { $0 + $1.rateDownload }
    let totalUploadSpeed = selected.reduce(Int64(0)) { $0 + $1.rateUpload }
    let totalUploaded = selected.reduce(Int64(0)) { $0 + $1.uploadedEver }
    let totalDownloaded = selected.reduce(Int64(0)) { $0 + $1.downloadedEver }
    let progress =
      totalSize > 0
      ? min(max(Double(completedBytes) / Double(totalSize), 0), 1)
      : (selected.reduce(0.0) { $0 + $1.displayedProgress } / Double(max(1, selected.count)))

    let pausedCount = selected.filter { $0.status.isPaused }.count
    let runningCount = selected.count - pausedCount
    let seedingCount = selected.filter { $0.status.isSeedingGroup }.count
    let downloadingCount = selected.filter { $0.status.isDownloadingGroup }.count
    let errorCount = selected.filter { $0.hasError }.count
    let protectedCount = selected.filter { appState.hitAndRunEvaluation(for: $0).isProtected }.count
    let trackerHosts = Array(Set(selected.compactMap(\.primaryTrackerHost))).sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }

    return VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.format("%lld Torrents Selected", selected.count))
              .font(.system(size: 14, weight: .semibold))
            Text(L10n.format("%@ combined", Formatters.bytes(totalSize)))
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("Clear") {
            appState.clearSelection()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }

        HStack(spacing: 6) {
          if pausedCount > 0 {
            Button {
              Task { await appState.startTorrents(selected) }
            } label: {
              Label("Resume", systemImage: "play.fill")
                .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          if runningCount > 0 {
            Button {
              Task { await appState.pauseTorrents(selected) }
            } label: {
              Label("Pause", systemImage: "pause.fill")
                .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          Button {
            Task { await appState.reannounceTorrents(selected) }
          } label: {
            Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        HStack(spacing: 6) {
          Button {
            Task { await appState.verifyTorrents(selected) }
          } label: {
            Label("Verify", systemImage: "checkmark.seal")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button {
            appState.openLabelEditor(for: selected)
          } label: {
            Label("Labels", systemImage: "tag")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(!appState.supportsLabels)

          Button {
            appState.openMoveDataSheet(for: selected)
          } label: {
            Label("Move", systemImage: "folder.badge.gearshape")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button(role: .destructive) {
            appState.requestRemoveTorrents(selected)
          } label: {
            Label("Remove", systemImage: "trash")
              .font(.caption)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
      .padding(12)

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text("Combined Progress")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
              Spacer()
              Text(Formatters.percent(progress))
                .font(.caption.weight(.semibold).monospacedDigit())
            }
            ProgressView(value: progress)
              .tint(errorCount > 0 ? .red : .accentColor)
          }

          LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            metricTile(title: "Total Size", value: Formatters.bytes(totalSize))
            metricTile(title: "Completed", value: Formatters.bytes(completedBytes))
            metricTile(title: "Download Speed", value: Formatters.compactSpeed(totalDownloadSpeed))
            metricTile(title: "Upload Speed", value: Formatters.compactSpeed(totalUploadSpeed))
            metricTile(title: "Total Downloaded", value: Formatters.bytes(totalDownloaded))
            metricTile(title: "Total Uploaded", value: Formatters.bytes(totalUploaded))
          }

          // Status & Guardrail breakdown
          VStack(alignment: .leading, spacing: 6) {
            Text("Selection Breakdown")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            HStack(spacing: 6) {
              if seedingCount > 0 {
                batchBadge(L10n.format("%lld Seeding", seedingCount), tint: .green)
              }
              if downloadingCount > 0 {
                batchBadge(L10n.format("%lld Active DL", downloadingCount), tint: .blue)
              }
              if pausedCount > 0 {
                batchBadge(L10n.format("%lld Paused", pausedCount), tint: .secondary)
              }
            }

            if protectedCount > 0 || errorCount > 0 {
              HStack(spacing: 6) {
                if protectedCount > 0 {
                  batchBadge(L10n.format("%lld H&R Protected", protectedCount), tint: .orange)
                }
                if errorCount > 0 {
                  batchBadge(L10n.format("%lld Errors", errorCount), tint: .red)
                }
              }
            }
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))

          labelsCard(for: selected)

          batchBandwidthAndQueueCard(for: selected)

          let hasAnyTrackers = selected.contains { !$0.trackerStats.isEmpty }
          if !trackerHosts.isEmpty || hasAnyTrackers {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text(L10n.format("Trackers (%lld)", trackerHosts.count))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(.secondary)
                Spacer()
                if hasAnyTrackers {
                  Button("Replace URL...") {
                    appState.openBatchTrackerReplaceSheet(for: selected)
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.mini)
                }
              }

              ForEach(trackerHosts.prefix(8), id: \.self) { host in
                let hostCount = selected.filter {
                  $0.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
                }.count
                HStack(spacing: 6) {
                  TrackerMonogramBadge(host: host, size: 15)
                  Text(host)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer()
                  Text("\(hostCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
              }

              if trackerHosts.count > 8 {
                Text(L10n.format("+%lld more trackers", trackerHosts.count - 8))
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
              RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme))
            )
          }

          // Selected items preview
          VStack(alignment: .leading, spacing: 5) {
            Text("Selected Items")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            ForEach(selected.prefix(10)) { torrent in
              HStack(spacing: 6) {
                Image(
                  systemName: torrent.hasError
                    ? "exclamationmark.circle.fill" : torrent.status.symbolName
                )
                .font(.caption2)
                .foregroundStyle(torrent.hasError ? .red : .secondary)
                Text(torrent.name)
                  .font(.caption)
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
            }

            if selected.count > 10 {
              Text(L10n.format("+%lld more torrents", selected.count - 10))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
        }
        .padding(14)
      }
    }
  }

  private func labelsCard(for targets: [Torrent]) -> some View {
    let appliedLabels = TorrentLabelUtility.normalizeList(targets.flatMap(\.labels)).sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }

    return VStack(alignment: .leading, spacing: 7) {
      HStack {
        Text("Labels")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          appState.openLabelEditor(for: targets)
        } label: {
          Label("Manage", systemImage: "tag")
            .font(.caption2)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(!appState.supportsLabels)
      }

      if !appState.supportsLabels {
        Text("Transmission RPC v16+ is required to edit torrent labels.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }

      if appliedLabels.isEmpty {
        Text("No labels assigned")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(appliedLabels, id: \.self) { label in
              let membership = appState.labelMembership(label, in: targets)
              TorrentLabelChip(
                label: label,
                suffix: membership == .partial ? L10n.string("(partial)") : nil,
                compact: false,
                onRemove: appState.supportsLabels
                  ? {
                    Task { await appState.removeLabel(label, from: targets) }
                  } : nil
              )
            }
          }
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  private func bandwidthAndQueueCard(for torrent: Torrent) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Bandwidth & Queue")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text(L10n.format("Queue #%lld", torrent.queuePosition + 1))
          .font(.caption2.weight(.semibold).monospacedDigit())
          .foregroundStyle(.secondary)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Capsule().fill(Color.primary.opacity(0.07)))
      }

      if appState.backendCapabilities.supportsTorrentBandwidthPriority {
        bandwidthPriorityRow(for: torrent)
      }

      VStack(alignment: .leading, spacing: 6) {
        downloadLimitSection(for: torrent)
        uploadLimitSection(for: torrent)
        if appState.backendCapabilities.supportsHonorsSessionLimits {
          honorsSessionLimitsToggle(for: torrent)
        }
      }

      Divider()

      queueMovementRow(for: [torrent], includeCountInHelp: false)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  private func bandwidthPriorityRow(for torrent: Torrent) -> some View {
    let activePriority =
      syncedBandwidthTorrentID == torrent.id ? draftBandwidthPriority : torrent.bandwidthPriority
    return HStack(spacing: 8) {
      Text("Priority")
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: 58, alignment: .leading)

      Picker("Bandwidth Priority", selection: bandwidthPriorityBinding(for: torrent)) {
        ForEach(TorrentBandwidthPriority.allCases) { priority in
          Text(priority.label).tag(priority)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.small)
      .disabled(isSavingBandwidth)
      .accessibilityLabel(L10n.string("Bandwidth Priority"))
      .accessibilityValue(activePriority.label)
    }
  }

  @ViewBuilder
  private func downloadLimitSection(for torrent: Torrent) -> some View {
    let isLimited =
      syncedBandwidthTorrentID == torrent.id ? draftDownloadLimited : torrent.downloadLimited
    let parsedLimit = parsePositiveInt(draftDownloadLimitText)
    HStack(spacing: 6) {
      Toggle("Limit download", isOn: downloadLimitedBinding(for: torrent))
        .font(.caption)
        .disabled(isSavingBandwidth)
      Spacer()
      TextField("KB/s", text: $draftDownloadLimitText)
        .textFieldStyle(.roundedBorder)
        .font(.caption.monospacedDigit())
        .frame(width: 68)
        .focused($focusedBandwidthField, equals: .downloadLimit)
        .disabled(!isLimited || isSavingBandwidth)
        .onSubmit {
          if isLimited {
            submitDownloadLimit(for: torrent)
          }
        }
      Text("KB/s")
        .font(.caption2)
        .foregroundStyle(.secondary)
      if isLimited {
        Button("Apply") {
          submitDownloadLimit(for: torrent)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(isSavingBandwidth || parsedLimit == nil)
      }
    }

    if isLimited {
      if parsedLimit == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if !torrent.downloadLimited || parsedLimit != torrent.downloadLimit {
        Text("Press Return or click Apply to enforce download cap.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func uploadLimitSection(for torrent: Torrent) -> some View {
    let isLimited =
      syncedBandwidthTorrentID == torrent.id ? draftUploadLimited : torrent.uploadLimited
    let parsedLimit = parsePositiveInt(draftUploadLimitText)
    HStack(spacing: 6) {
      Toggle("Limit upload", isOn: uploadLimitedBinding(for: torrent))
        .font(.caption)
        .disabled(isSavingBandwidth)
      Spacer()
      TextField("KB/s", text: $draftUploadLimitText)
        .textFieldStyle(.roundedBorder)
        .font(.caption.monospacedDigit())
        .frame(width: 68)
        .focused($focusedBandwidthField, equals: .uploadLimit)
        .disabled(!isLimited || isSavingBandwidth)
        .onSubmit {
          if isLimited {
            submitUploadLimit(for: torrent)
          }
        }
      Text("KB/s")
        .font(.caption2)
        .foregroundStyle(.secondary)
      if isLimited {
        Button("Apply") {
          submitUploadLimit(for: torrent)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(isSavingBandwidth || parsedLimit == nil)
      }
    }

    if isLimited {
      if parsedLimit == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stop seeding and risk H&R).")
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if !torrent.uploadLimited || parsedLimit != torrent.uploadLimit {
        Text("Press Return or click Apply to enforce upload cap.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func honorsSessionLimitsToggle(for torrent: Torrent) -> some View {
    Toggle(
      "Honor global speed limits & Turtle Mode",
      isOn: honorsSessionLimitsBinding(for: torrent)
    )
    .font(.caption)
    .disabled(isSavingBandwidth)
  }

  private func queueMovementRow(for targets: [Torrent], includeCountInHelp: Bool) -> some View {
    HStack(spacing: 6) {
      Text("Queue")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      ForEach(TorrentQueueAction.allCases) { action in
        let helpText =
          includeCountInHelp
          ? L10n.format("%@ (%lld torrents)", action.label, targets.count)
          : action.label
        Button {
          Task { await appState.moveTorrentsInQueue(targets, action: action) }
        } label: {
          Image(systemName: action.symbolName)
            .font(.system(size: 10.5, weight: .semibold))
            .frame(width: 22, height: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .help(helpText)
        .accessibilityLabel(helpText)
      }
    }
  }

  private func batchBandwidthAndQueueCard(for selected: [Torrent]) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      Text("Bandwidth & Queue")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      if appState.backendCapabilities.supportsTorrentBandwidthPriority {
        HStack(spacing: 6) {
          Text("Priority")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          ForEach(TorrentBandwidthPriority.allCases) { priority in
            let membership = appState.priorityMembership(priority, in: selected)
            Button(priority.label) {
              Task { await appState.setBandwidthPriority(priority, for: selected) }
            }
            .buttonStyle(.bordered)
            .tint(membership == .all ? .accentColor : nil)
            .controlSize(.mini)
          }
        }
      }

      queueMovementRow(for: selected, includeCountInHelp: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  private func batchBadge(_ text: String, tint: Color) -> some View {
    Text(text)
      .font(.caption2.weight(.semibold).monospacedDigit())
      .padding(.horizontal, 6.5)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint.opacity(0.14)))
      .foregroundStyle(tint)
  }

  // MARK: - Helpers

  private func metricTile(title: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(L10n.string(title))
        .font(.caption2)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
        .lineLimit(1)
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  private func infoRow(label: String, value: String) -> some View {
    HStack {
      Text(L10n.string(label))
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: 68, alignment: .leading)
      Text(value)
        .font(.caption.monospacedDigit())
      Spacer()
    }
  }

  private func hitAndRunAndTargetsCard(for torrent: Torrent) -> some View {
    let evaluation = appState.hitAndRunEvaluation(for: torrent)
    let conflictWarning = evaluation.daemonLimitConflictWarning(
      for: torrent, session: appState.sessionConfig
    )

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text("H&R Guardrail & Seeding Limits")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        hitAndRunStatusPill(for: evaluation, isPaused: torrent.status.isPaused)
      }

      if let rule = evaluation.appliedRule, evaluation.status != .notApplicable {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(evaluation.ruleSourceLabel)
              .font(.caption2.weight(.medium))
              .foregroundStyle(.secondary)
            Spacer()
            Text(rule.summaryLabel)
              .font(.caption2.weight(.semibold).monospacedDigit())
              .foregroundStyle(.primary)
          }

          ProgressView(value: evaluation.progress)
            .tint(hitAndRunTint(for: evaluation, isPaused: torrent.status.isPaused))

          HStack(spacing: 10) {
            if let reqSec = evaluation.requiredSeedSeconds {
              HStack(spacing: 4) {
                Image(systemName: evaluation.isDurationMet ? "checkmark.circle.fill" : "clock")
                  .font(.system(size: 10))
                  .foregroundStyle(evaluation.isDurationMet ? Color.green : Color.secondary)
                Text(
                  "\(Formatters.hoursDuration(evaluation.secondsSeeding)) / "
                    + "\(Formatters.hoursDuration(reqSec))"
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
              }
            }

            if let reqRatio = evaluation.requiredRatio {
              HStack(spacing: 4) {
                Image(
                  systemName: evaluation.isRatioMet
                    ? "checkmark.circle.fill" : "chart.line.uptrend.xyaxis"
                )
                .font(.system(size: 10))
                .foregroundStyle(evaluation.isRatioMet ? Color.green : Color.secondary)
                Text(
                  "R \(evaluation.formattedCurrentRatio) / \(Formatters.ratio(reqRatio))"
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
              }
            }
          }

          if evaluation.status == .protected || evaluation.status == .pendingCompletion {
            Text(evaluation.detailedRemainingDescription)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }

      Divider()

      // Editable Transmission ratio stop limit
      let activeRatioMode =
        syncedLimitTorrentID == torrent.id ? draftRatioMode : torrent.seedRatioMode
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          Text("Ratio Stop")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 64, alignment: .leading)

          Picker("Ratio Stop Mode", selection: ratioModeBinding(for: torrent)) {
            ForEach(SeedLimitMode.allCases) { mode in
              Text(mode.label).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .controlSize(.small)
          .disabled(isSavingSeedingLimits)
          .accessibilityLabel(L10n.string("Ratio Stop Mode"))
          .accessibilityValue(activeRatioMode.label)
        }

        if activeRatioMode == .global {
          Text(globalRatioSummary)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
            .padding(.leading, 72)
        } else if activeRatioMode == .single {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
              TextField("Ratio", text: $draftRatioLimitText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 72)
                .focused($focusedLimitField, equals: .ratioLimit)
                .disabled(isSavingSeedingLimits)
                .onSubmit {
                  submitRatioLimit(for: torrent)
                }
              Text("target ratio")
                .font(.caption2)
                .foregroundStyle(.secondary)
              Spacer()
              Button("Apply") {
                submitRatioLimit(for: torrent)
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(
                isSavingSeedingLimits
                  || InspectorSeedingLimitPolicy.parseNonNegativeRatio(draftRatioLimitText) == nil
              )
            }
            if InspectorSeedingLimitPolicy.parseNonNegativeRatio(draftRatioLimitText) == nil {
              Text("Enter a non-negative target ratio (e.g. 1.50)")
                .font(.caption2)
                .foregroundStyle(.orange)
            } else if syncedLimitTorrentID == torrent.id,
              InspectorSeedingLimitPolicy.autoApplyRatioOnCommit(
                mode: draftRatioMode,
                draftText: draftRatioLimitText,
                appliedMode: torrent.seedRatioMode,
                appliedRatio: torrent.seedRatioLimit
              ) != nil
            {
              Text("Press Return or click Apply to save")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
          .padding(.leading, 72)
        }
      }

      // Editable Transmission idle stop limit
      let activeIdleMode = syncedLimitTorrentID == torrent.id ? draftIdleMode : torrent.seedIdleMode
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          Text("Idle Stop")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 64, alignment: .leading)

          Picker("Idle Stop Mode", selection: idleModeBinding(for: torrent)) {
            ForEach(SeedLimitMode.allCases) { mode in
              Text(mode.label).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .controlSize(.small)
          .disabled(isSavingSeedingLimits)
          .accessibilityLabel(L10n.string("Idle Stop Mode"))
          .accessibilityValue(activeIdleMode.label)
        }

        if activeIdleMode == .global {
          Text(globalIdleSummary)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
            .padding(.leading, 72)
        } else if activeIdleMode == .single {
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
              TextField("Minutes", text: $draftIdleLimitText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 72)
                .focused($focusedLimitField, equals: .idleLimit)
                .disabled(isSavingSeedingLimits)
                .onSubmit {
                  submitIdleLimit(for: torrent)
                }
              Text("min idle")
                .font(.caption2)
                .foregroundStyle(.secondary)
              Spacer()
              Button("Apply") {
                submitIdleLimit(for: torrent)
              }
              .buttonStyle(.bordered)
              .controlSize(.mini)
              .disabled(
                isSavingSeedingLimits
                  || InspectorSeedingLimitPolicy.parsePositiveIdleMinutes(draftIdleLimitText) == nil
              )
            }
            if InspectorSeedingLimitPolicy.parsePositiveIdleMinutes(draftIdleLimitText) == nil {
              Text("Enter an idle limit of at least 1 minute")
                .font(.caption2)
                .foregroundStyle(.orange)
            } else if syncedLimitTorrentID == torrent.id,
              InspectorSeedingLimitPolicy.autoApplyIdleOnCommit(
                mode: draftIdleMode,
                draftText: draftIdleLimitText,
                appliedMode: torrent.seedIdleMode,
                appliedMinutes: torrent.seedIdleLimit
              ) != nil
            {
              Text("Press Return or click Apply to save")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
          .padding(.leading, 72)
        }
      }

      if let conflictWarning {
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
            Text(conflictWarning)
              .font(.caption2)
              .foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
          }

          Button("Set Seeding Limits to Unlimited") {
            Task {
              await saveLimits(
                for: torrent,
                update: TorrentSeedingLimitsUpdate(
                  seedRatioMode: .unlimited,
                  seedIdleMode: .unlimited
                )
              )
            }
          }
          .buttonStyle(.bordered)
          .tint(.orange)
          .controlSize(.mini)
          .disabled(isSavingSeedingLimits)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.11)))
        .overlay(
          RoundedRectangle(cornerRadius: 7)
            .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
        )
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
  }

  private func hitAndRunStatusPill(for evaluation: HitAndRunEvaluation, isPaused: Bool) -> some View
  {
    let label: String
    switch evaluation.status {
    case .notApplicable: label = L10n.string("No H&R Rule")
    case .pendingCompletion: label = L10n.string("Downloading")
    case .protected:
      label = isPaused ? L10n.string("H&R Paused") : L10n.string("H&R Protected")
    case .satisfied: label = L10n.string("H&R Cleared")
    }
    let tint = hitAndRunTint(for: evaluation, isPaused: isPaused)

    return Text(label)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint.opacity(0.14)))
      .foregroundStyle(tint)
  }

  private func hitAndRunTint(for evaluation: HitAndRunEvaluation, isPaused: Bool) -> Color {
    switch evaluation.status {
    case .notApplicable: return .secondary
    case .pendingCompletion: return .blue
    case .protected: return isPaused ? .red : .orange
    case .satisfied: return .green
    }
  }

  private var globalRatioSummary: String {
    guard let config = appState.sessionConfig else {
      return L10n.string("Follows daemon global ratio setting")
    }
    if config.seedRatioLimited {
      return L10n.format(
        "Daemon global: Stop seeding at ratio %@",
        Formatters.ratio(config.seedRatioLimit)
      )
    }
    return L10n.string("Daemon global: Unlimited")
  }

  private var globalIdleSummary: String {
    guard let config = appState.sessionConfig else {
      return L10n.string("Follows daemon global idle setting")
    }
    if config.idleSeedingLimitEnabled {
      return L10n.format("Daemon global: Stop after %lld min idle", config.idleSeedingLimit)
    }
    return L10n.string("Daemon global: Unlimited")
  }

  private func limitSyncKey(for torrent: Torrent) -> InspectorLimitSyncKey {
    InspectorLimitSyncKey(
      torrentID: torrent.id,
      seedRatioMode: torrent.seedRatioMode,
      seedRatioLimit: torrent.seedRatioLimit,
      seedIdleMode: torrent.seedIdleMode,
      seedIdleLimit: torrent.seedIdleLimit
    )
  }

  private func syncLimitDrafts(from torrent: Torrent) {
    limitDraftTorrent = torrent
    syncedLimitTorrentID = torrent.id
    draftRatioMode = torrent.seedRatioMode
    draftRatioLimitText = String(format: "%.2f", max(0, torrent.seedRatioLimit))
    draftIdleMode = torrent.seedIdleMode
    draftIdleLimitText = "\(max(1, torrent.seedIdleLimit))"
  }

  private func commitPendingLimitDrafts(for previous: Torrent) {
    guard !isSavingSeedingLimits, syncedLimitTorrentID == previous.id else { return }
    let pendingRatio = InspectorSeedingLimitPolicy.autoApplyRatioOnCommit(
      mode: draftRatioMode,
      draftText: draftRatioLimitText,
      appliedMode: previous.seedRatioMode,
      appliedRatio: previous.seedRatioLimit
    )
    let pendingIdle = InspectorSeedingLimitPolicy.autoApplyIdleOnCommit(
      mode: draftIdleMode,
      draftText: draftIdleLimitText,
      appliedMode: previous.seedIdleMode,
      appliedMinutes: previous.seedIdleLimit
    )
    guard pendingRatio != nil || pendingIdle != nil else { return }

    isSavingSeedingLimits = true
    let update = TorrentSeedingLimitsUpdate(
      seedRatioMode: pendingRatio != nil ? .single : nil,
      seedRatioLimit: pendingRatio,
      seedIdleMode: pendingIdle != nil ? .single : nil,
      seedIdleLimit: pendingIdle
    )
    Task {
      await saveLimits(for: previous, update: update)
    }
  }

  private func ratioModeBinding(for torrent: Torrent) -> Binding<SeedLimitMode> {
    Binding(
      get: {
        syncedLimitTorrentID == torrent.id ? draftRatioMode : torrent.seedRatioMode
      },
      set: { newMode in
        if syncedLimitTorrentID != torrent.id {
          syncLimitDrafts(from: torrent)
        }
        draftRatioMode = newMode
        guard
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            isSaving: isSavingSeedingLimits
          ),
          newMode != torrent.seedRatioMode
        else { return }
        let customRatio =
          parseNonNegativeDouble(draftRatioLimitText) ?? max(0, torrent.seedRatioLimit)
        isSavingSeedingLimits = true
        Task {
          await saveLimits(
            for: torrent,
            update: TorrentSeedingLimitsUpdate(
              seedRatioMode: newMode,
              seedRatioLimit: newMode == .single ? customRatio : nil
            )
          )
        }
      }
    )
  }

  private func idleModeBinding(for torrent: Torrent) -> Binding<SeedLimitMode> {
    Binding(
      get: {
        syncedLimitTorrentID == torrent.id ? draftIdleMode : torrent.seedIdleMode
      },
      set: { newMode in
        if syncedLimitTorrentID != torrent.id {
          syncLimitDrafts(from: torrent)
        }
        draftIdleMode = newMode
        guard
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            isSaving: isSavingSeedingLimits
          ),
          newMode != torrent.seedIdleMode
        else { return }
        let customMinutes =
          parsePositiveInt(draftIdleLimitText) ?? max(torrent.seedIdleLimit, 30)
        isSavingSeedingLimits = true
        Task {
          await saveLimits(
            for: torrent,
            update: TorrentSeedingLimitsUpdate(
              seedIdleMode: newMode,
              seedIdleLimit: newMode == .single ? customMinutes : nil
            )
          )
        }
      }
    )
  }

  private func submitRatioLimit(for torrent: Torrent, allowPreviousOnBlur: Bool = false) {
    let canDispatch =
      allowPreviousOnBlur
      ? !isSavingSeedingLimits
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        isSaving: isSavingSeedingLimits
      )
    guard canDispatch,
      syncedLimitTorrentID == torrent.id,
      let value = InspectorSeedingLimitPolicy.parseNonNegativeRatio(draftRatioLimitText)
    else { return }
    isSavingSeedingLimits = true
    Task {
      await saveLimits(
        for: torrent,
        update: TorrentSeedingLimitsUpdate(
          seedRatioMode: .single,
          seedRatioLimit: value
        )
      )
    }
  }

  private func submitIdleLimit(for torrent: Torrent, allowPreviousOnBlur: Bool = false) {
    let canDispatch =
      allowPreviousOnBlur
      ? !isSavingSeedingLimits
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        isSaving: isSavingSeedingLimits
      )
    guard canDispatch,
      syncedLimitTorrentID == torrent.id,
      let minutes = InspectorSeedingLimitPolicy.parsePositiveIdleMinutes(draftIdleLimitText)
    else { return }
    isSavingSeedingLimits = true
    Task {
      await saveLimits(
        for: torrent,
        update: TorrentSeedingLimitsUpdate(
          seedIdleMode: .single,
          seedIdleLimit: minutes
        )
      )
    }
  }

  private func saveLimits(for torrent: Torrent, update: TorrentSeedingLimitsUpdate) async {
    isSavingSeedingLimits = true
    defer {
      isSavingSeedingLimits = false
      if let current = appState.selectedTorrent,
        current.id == torrent.id || syncedLimitTorrentID != current.id
      {
        syncLimitDrafts(from: current)
      }
    }
    await appState.updateTorrentSeedingLimits(for: torrent, update: update)
  }

  private func parseNonNegativeDouble(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
    return value
  }

  private func parsePositiveInt(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value > 0 else { return nil }
    return value
  }

  private func bandwidthSyncKey(for torrent: Torrent) -> InspectorBandwidthSyncKey {
    InspectorBandwidthSyncKey(
      torrentID: torrent.id,
      downloadLimited: torrent.downloadLimited,
      downloadLimit: torrent.downloadLimit,
      uploadLimited: torrent.uploadLimited,
      uploadLimit: torrent.uploadLimit,
      honorsSessionLimits: torrent.honorsSessionLimits,
      bandwidthPriority: torrent.bandwidthPriority
    )
  }

  private func commitPendingBandwidthDrafts(for previous: Torrent) {
    guard !isSavingBandwidth, syncedBandwidthTorrentID == previous.id else { return }
    let pendingDownload = InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
      isLimited: draftDownloadLimited,
      draftText: draftDownloadLimitText,
      appliedLimited: previous.downloadLimited,
      appliedLimit: previous.downloadLimit
    )
    let pendingUpload = InspectorSpeedLimitPolicy.autoApplyValueOnCommit(
      isLimited: draftUploadLimited,
      draftText: draftUploadLimitText,
      appliedLimited: previous.uploadLimited,
      appliedLimit: previous.uploadLimit
    )
    guard pendingDownload != nil || pendingUpload != nil else { return }

    isSavingBandwidth = true
    let update = TorrentBandwidthUpdate(
      downloadLimited: pendingDownload != nil ? true : nil,
      downloadLimit: pendingDownload,
      uploadLimited: pendingUpload != nil ? true : nil,
      uploadLimit: pendingUpload
    )
    Task {
      await saveBandwidth(
        for: previous,
        update: update,
        successMessage: L10n.format("Updated bandwidth limits for %@", previous.name)
      )
    }
  }

  private func syncBandwidthDrafts(from torrent: Torrent) {
    syncedBandwidthTorrentID = torrent.id
    bandwidthDraftTorrent = torrent
    draftDownloadLimited = torrent.downloadLimited
    draftDownloadLimitText = "\(torrent.downloadLimit)"
    draftUploadLimited = torrent.uploadLimited
    draftUploadLimitText = "\(torrent.uploadLimit)"
    draftHonorsSessionLimits = torrent.honorsSessionLimits
    draftBandwidthPriority = torrent.bandwidthPriority
  }

  private func bandwidthPriorityBinding(for torrent: Torrent) -> Binding<TorrentBandwidthPriority> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftBandwidthPriority : torrent.bandwidthPriority
      },
      set: { newPriority in
        if syncedBandwidthTorrentID != torrent.id {
          syncBandwidthDrafts(from: torrent)
        }
        draftBandwidthPriority = newPriority
        guard
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            isSaving: isSavingBandwidth
          ),
          newPriority != torrent.bandwidthPriority
        else { return }
        isSavingBandwidth = true
        Task {
          await saveBandwidth(
            for: torrent,
            update: TorrentBandwidthUpdate(bandwidthPriority: newPriority),
            successMessage: L10n.format(
              "Set priority to %@ for %@",
              newPriority.label,
              torrent.name
            )
          )
        }
      }
    )
  }

  private func downloadLimitedBinding(for torrent: Torrent) -> Binding<Bool> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftDownloadLimited : torrent.downloadLimited
      },
      set: { isLimited in
        if syncedBandwidthTorrentID != torrent.id {
          syncBandwidthDrafts(from: torrent)
        }
        draftDownloadLimited = isLimited
        guard
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            isSaving: isSavingBandwidth
          )
        else { return }
        if !isLimited && torrent.downloadLimited {
          isSavingBandwidth = true
          Task {
            await saveBandwidth(
              for: torrent,
              update: TorrentBandwidthUpdate(downloadLimited: false),
              successMessage: L10n.format("Removed download limit for %@", torrent.name)
            )
          }
        } else if isLimited && !torrent.downloadLimited {
          if InspectorSpeedLimitPolicy.autoApplyValueOnToggleOn(
            draftText: draftDownloadLimitText
          ) != nil {
            submitDownloadLimit(for: torrent)
          } else {
            focusedBandwidthField = .downloadLimit
          }
        }
      }
    )
  }

  private func uploadLimitedBinding(for torrent: Torrent) -> Binding<Bool> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftUploadLimited : torrent.uploadLimited
      },
      set: { isLimited in
        if syncedBandwidthTorrentID != torrent.id {
          syncBandwidthDrafts(from: torrent)
        }
        draftUploadLimited = isLimited
        guard
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            isSaving: isSavingBandwidth
          )
        else { return }
        if !isLimited && torrent.uploadLimited {
          isSavingBandwidth = true
          Task {
            await saveBandwidth(
              for: torrent,
              update: TorrentBandwidthUpdate(uploadLimited: false),
              successMessage: L10n.format("Removed upload limit for %@", torrent.name)
            )
          }
        } else if isLimited && !torrent.uploadLimited {
          if InspectorSpeedLimitPolicy.autoApplyValueOnToggleOn(
            draftText: draftUploadLimitText
          ) != nil {
            submitUploadLimit(for: torrent)
          } else {
            focusedBandwidthField = .uploadLimit
          }
        }
      }
    )
  }

  private func honorsSessionLimitsBinding(for torrent: Torrent) -> Binding<Bool> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftHonorsSessionLimits : torrent.honorsSessionLimits
      },
      set: { honors in
        if syncedBandwidthTorrentID != torrent.id {
          syncBandwidthDrafts(from: torrent)
        }
        draftHonorsSessionLimits = honors
        guard
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            isSaving: isSavingBandwidth
          ),
          honors != torrent.honorsSessionLimits
        else { return }
        isSavingBandwidth = true
        Task {
          await saveBandwidth(
            for: torrent,
            update: TorrentBandwidthUpdate(honorsSessionLimits: honors)
          )
        }
      }
    )
  }

  private func submitDownloadLimit(
    for torrent: Torrent,
    allowPreviousOnBlur: Bool = false
  ) {
    let canDispatch =
      allowPreviousOnBlur
      ? !isSavingBandwidth
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        isSaving: isSavingBandwidth
      )
    guard canDispatch,
      syncedBandwidthTorrentID == torrent.id,
      let value = parsePositiveInt(draftDownloadLimitText)
    else { return }
    isSavingBandwidth = true
    Task {
      await saveBandwidth(
        for: torrent,
        update: TorrentBandwidthUpdate(downloadLimited: true, downloadLimit: value),
        successMessage: L10n.format(
          "Set download limit to %@ for %@",
          Formatters.speedLimitKBps(value),
          torrent.name
        )
      )
    }
  }

  private func submitUploadLimit(
    for torrent: Torrent,
    allowPreviousOnBlur: Bool = false
  ) {
    let canDispatch =
      allowPreviousOnBlur
      ? !isSavingBandwidth
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        isSaving: isSavingBandwidth
      )
    guard canDispatch,
      syncedBandwidthTorrentID == torrent.id,
      let value = parsePositiveInt(draftUploadLimitText)
    else { return }
    isSavingBandwidth = true
    Task {
      await saveBandwidth(
        for: torrent,
        update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: value),
        successMessage: L10n.format(
          "Set upload limit to %@ for %@",
          Formatters.speedLimitKBps(value),
          torrent.name
        )
      )
    }
  }

  private func saveBandwidth(
    for torrent: Torrent,
    update: TorrentBandwidthUpdate,
    successMessage: String? = nil
  ) async {
    isSavingBandwidth = true
    defer {
      isSavingBandwidth = false
      if let current = appState.selectedTorrent,
        current.id == torrent.id || syncedBandwidthTorrentID != current.id
      {
        syncBandwidthDrafts(from: current)
      }
    }
    await appState.updateTorrentBandwidth(
      for: [torrent],
      update: update,
      successMessage: successMessage
    )
  }

  private func trackerStatusBadge(_ tracker: TrackerStat) -> some View {
    let label: String
    let color: Color
    if !tracker.hasAnnounced {
      label = tracker.announceStateLabel
      color = .secondary
    } else if tracker.lastAnnounceSucceeded {
      label = L10n.string("OK")
      color = .green
    } else {
      label = L10n.string("Error")
      color = .red
    }

    return Text(label)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Capsule().fill(color.opacity(0.15)))
      .foregroundStyle(color)
  }

  private func trackerStatPill(label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(L10n.string(label))
        .font(.system(size: 9.5))
        .foregroundStyle(.tertiary)
      Text(value)
        .font(.caption.weight(.semibold).monospacedDigit())
    }
  }

  private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  @ViewBuilder
  private func savePathFreeSpaceRow(space: FreeSpaceResult, torrent: Torrent) -> some View {
    let remaining = torrent.leftUntilDone
    let isLowSpace = remaining > 0 && !space.hasSufficientSpace(for: remaining)
    let summaryText: String = {
      if let total = space.totalSize {
        return L10n.format(
          "%@ available of %@",
          Formatters.bytes(space.sizeBytes),
          Formatters.bytes(total)
        )
      }
      return L10n.format("%@ available", Formatters.bytes(space.sizeBytes))
    }()

    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 5) {
        Image(systemName: isLowSpace ? "exclamationmark.triangle.fill" : "internaldrive")
          .font(.system(size: 10))
        Text(summaryText)
          .font(.caption.weight(.medium).monospacedDigit())
      }
      .foregroundStyle(isLowSpace ? Color.orange : Color.secondary)

      if isLowSpace {
        let shortfall = space.shortfallBytes(for: remaining)
        Text(L10n.format("%@ short for remaining download", Formatters.bytes(shortfall)))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.orange)
      }
    }
  }

  @ViewBuilder
  private func hardlinkOverviewRow(summary: HardlinkInspectionSummary) -> some View {
    HStack(alignment: .top, spacing: 6) {
      Image(systemName: summary.hasHardlinks ? "link.circle.fill" : "doc.on.doc")
        .font(.caption)
        .foregroundStyle(summary.hasHardlinks ? .teal : .secondary)
      if summary.hasHardlinks {
        let key =
          summary.hardlinkedFileCount == 1
          ? "%lld of %lld files hardlinked elsewhere (×%lld links) — safe to cross-seed or keep "
            + "media library copies."
          : "%lld of %lld files hardlinked elsewhere (up to ×%lld links) — safe to cross-seed or "
            + "keep media library copies."
        Text(
          L10n.format(
            key,
            summary.hardlinkedFileCount,
            summary.inspectedFileCount,
            summary.maxLinkCount
          )
        )
        .font(.caption2)
        .foregroundStyle(.teal)
      } else {
        Text(
          L10n.format(
            "No external hardlinks detected across %lld local file(s).",
            summary.inspectedFileCount
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    }
    .padding(.top, 2)
  }

  private func hardlinkInspectionKey(for torrent: Torrent) -> InspectorHardlinkKey {
    let effectiveFileCount: Int
    if !torrent.files.isEmpty {
      effectiveFileCount = torrent.files.count
    } else if appState.selectedTorrentFilesID == torrent.id,
      appState.selectedTorrentFilesIdentityKey == torrent.stableIdentityKey
    {
      effectiveFileCount = appState.selectedTorrentFiles.count
    } else {
      effectiveFileCount = 0
    }
    return InspectorHardlinkKey(
      torrentID: torrent.id,
      downloadDir: torrent.downloadDir,
      profileID: appState.selectedProfileID,
      isLocalProfile: appState.selectedProfile.isLocal,
      remotePathMappings: appState.selectedProfile.remotePathMappings,
      isInspectorPresented: appState.isInspectorPresented,
      effectiveFileCount: effectiveFileCount,
      isCompleted: torrent.leftUntilDone == 0
    )
  }

  private func loadHardlinkSummary(for torrent: Torrent) async {
    let profileID = appState.selectedProfileID
    if hardlinkSummaryTorrentID != torrent.id
      || hardlinkSummaryDownloadDir != torrent.downloadDir
      || hardlinkSummaryProfileID != profileID
    {
      hardlinkSummary = nil
      hardlinkSummaryTorrentID = nil
      hardlinkSummaryDownloadDir = nil
      hardlinkSummaryProfileID = nil
    }

    let hasBaseDir = appState.resolveLocalBaseDirectory(for: torrent) != nil
    guard
      InspectorProbePolicy.shouldInspectHardlinks(
        isInspectorPresented: appState.isInspectorPresented,
        hasLocalBaseDirectory: hasBaseDir
      )
    else {
      hardlinkSummary = nil
      hardlinkSummaryTorrentID = nil
      hardlinkSummaryDownloadDir = nil
      hardlinkSummaryProfileID = nil
      return
    }
    let summary = await appState.inspectHardlinks(for: torrent)
    guard !Task.isCancelled else { return }
    hardlinkSummary = summary
    hardlinkSummaryTorrentID = torrent.id
    hardlinkSummaryDownloadDir = torrent.downloadDir
    hardlinkSummaryProfileID = profileID
  }

  private func freeSpaceKey(for torrent: Torrent) -> InspectorFreeSpaceKey {
    InspectorFreeSpaceKey(
      profileID: appState.selectedProfileID,
      isConnected: appState.connectionState.isConnected,
      isInspectorPresented: appState.isInspectorPresented,
      path: torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  private func loadFreeSpace(for torrent: Torrent) async {
    let trimmedPath = torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      InspectorProbePolicy.shouldLoadFreeSpace(
        isInspectorPresented: appState.isInspectorPresented,
        isConnected: appState.connectionState.isConnected,
        trimmedPath: trimmedPath
      )
    else {
      if !appState.connectionState.isConnected || trimmedPath.isEmpty {
        savePathFreeSpace = nil
        loadedFreeSpaceQueryPath = nil
      }
      isLoadingFreeSpace = false
      return
    }

    if loadedFreeSpaceQueryPath != trimmedPath {
      savePathFreeSpace = nil
      loadedFreeSpaceQueryPath = nil
    }
    isLoadingFreeSpace = savePathFreeSpace == nil

    await fetchFreeSpaceSnapshot(for: trimmedPath)

    while !Task.isCancelled {
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      guard !Task.isCancelled,
        appState.isInspectorPresented,
        appState.connectionState.isConnected
      else { return }
      let hasActiveDownload =
        (appState.selectedTorrent?.leftUntilDone ?? 0) > 0 || appState.totalDownloadSpeed > 0
      if hasActiveDownload {
        await fetchFreeSpaceSnapshot(for: trimmedPath)
      }
    }
  }

  private func fetchFreeSpaceSnapshot(for trimmedPath: String) async {
    do {
      let result = try await appState.getFreeSpace(path: trimmedPath)
      guard !Task.isCancelled else { return }
      savePathFreeSpace = result.hasKnownFreeSpace ? result : nil
      loadedFreeSpaceQueryPath = result.hasKnownFreeSpace ? trimmedPath : nil
      isLoadingFreeSpace = false
    } catch {
      guard !Task.isCancelled else { return }
      savePathFreeSpace = nil
      loadedFreeSpaceQueryPath = nil
      isLoadingFreeSpace = false
    }
  }
}

private struct InspectorFileRowView: View {
  let node: InspectorFileTopologyNode
  let metrics: InspectorFileNodeMetrics
  let depth: Int
  let isExpanded: Bool
  let isFilterActive: Bool
  let localURL: URL?
  let hardlinkCount: Int?
  let isIINAInstalled: Bool
  let supportedFilePriorities: [TorrentFilePriority]
  let onToggleExpand: () -> Void
  let onToggleWanted: () -> Void
  let onSetPriority: (TorrentFilePriority) -> Void
  let onOpenInIINA: (URL) -> Void
  let onOpenWithDefaultApp: (URL) -> Void
  let onRevealInFinder: (URL) -> Void

  @State private var isHovered = false

  private var canPlayFile: Bool {
    !node.isDirectory && metrics.isCompleted && localURL != nil
  }

  private var canRevealDirectory: Bool {
    node.isDirectory && localURL != nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .center, spacing: 6) {
        if node.isDirectory {
          Button(action: onToggleExpand) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(width: 12, height: 12)
          }
          .buttonStyle(.plain)
          .disabled(isFilterActive)
        } else {
          Color.clear
            .frame(width: 12, height: 12)
        }

        Button(action: onToggleWanted) {
          Image(systemName: fileCheckboxSymbol(for: metrics.wantedState))
            .font(.system(size: 13))
            .foregroundStyle(metrics.wantedState == .none ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.plain)
        .help(
          metrics.wantedState == .all
            ? L10n.string(node.isDirectory ? "Skip folder" : "Skip file")
            : L10n.string(node.isDirectory ? "Download folder" : "Download file")
        )
        .accessibilityLabel(node.name)
        .accessibilityValue(
          AccessibilityFormatter.fileSelectionStateValue(
            wantedCount: metrics.wantedFileCount,
            totalCount: metrics.totalFileCount
          )
        )

        Image(systemName: node.isDirectory ? "folder.fill" : node.fileCategory.symbolName)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(fileIconColor)
          .frame(width: 14)

        Text(node.name)
          .font(.system(size: 11.5, weight: node.isDirectory ? .semibold : .medium))
          .foregroundStyle(metrics.wantedState == .none ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(node.name)

        Spacer(minLength: 4)

        if let hardlinkCount, hardlinkCount > 1 {
          HStack(spacing: 2) {
            Image(systemName: "link")
              .font(.system(size: 8.5, weight: .semibold))
            Text("×\(hardlinkCount)")
              .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
          }
          .foregroundStyle(.teal)
          .padding(.horizontal, 5)
          .padding(.vertical, 1.5)
          .background(Capsule().fill(Color.teal.opacity(0.14)))
          .help(
            L10n.format(
              "Hardlinked regular file (%lld directory entries on this volume)",
              hardlinkCount
            )
          )
        }

        if isHovered, let localURL {
          hoverQuickActions(for: localURL)
        }

        if let localURL, canPlayFile || canRevealDirectory {
          Menu {
            fileActionMenuItems(for: localURL)
          } label: {
            Image(systemName: "ellipsis.circle")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .help(L10n.string("File Actions"))
          .accessibilityLabel(L10n.string("File Actions"))
        }

        filePriorityMenu
      }

      HStack(spacing: 6) {
        if node.isDirectory {
          Text(
            "\(metrics.wantedFileCount)/\(metrics.totalFileCount) · "
              + "\(Formatters.compactBytes(metrics.completedBytes)) / "
              + "\(Formatters.compactBytes(metrics.totalBytes))"
          )
        } else {
          Text(
            "\(Formatters.compactBytes(metrics.completedBytes)) / "
              + "\(Formatters.compactBytes(metrics.totalBytes))"
          )
        }
        Spacer(minLength: 4)
        Text(Formatters.percent(metrics.progress))
      }
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.secondary)
      .padding(.leading, 20)

      ProgressView(value: metrics.progress)
        .controlSize(.mini)
        .tint(metrics.wantedState == .none ? .secondary : .accentColor)
        .padding(.leading, 20)
    }
    .padding(.vertical, 3)
    .contentShape(Rectangle())
    .onHover { isHovering in
      isHovered = isHovering
    }
    .padding(.leading, CGFloat(depth) * 14)
    .contextMenu {
      if let localURL, canPlayFile || canRevealDirectory {
        fileActionMenuItems(for: localURL)
      }
    }
    .accessibilityAction(named: L10n.string("Open in IINA")) {
      if canPlayFile, isIINAInstalled, let localURL {
        onOpenInIINA(localURL)
      }
    }
    .accessibilityAction(named: L10n.string("Open with Default App")) {
      if canPlayFile, let localURL {
        onOpenWithDefaultApp(localURL)
      }
    }
    .accessibilityAction(named: L10n.string("Reveal in Finder")) {
      if canPlayFile || canRevealDirectory, let localURL {
        onRevealInFinder(localURL)
      }
    }
  }

  @ViewBuilder
  private func hoverQuickActions(for localURL: URL) -> some View {
    if canPlayFile {
      if isIINAInstalled {
        Button {
          onOpenInIINA(localURL)
        } label: {
          Image(systemName: "play.circle")
            .font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .help("Open in IINA")
        .accessibilityLabel(L10n.string("Open in IINA"))
      }

      Button {
        onOpenWithDefaultApp(localURL)
      } label: {
        Image(systemName: "arrow.up.forward.app")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.plain)
      .help("Open with Default App")
      .accessibilityLabel(L10n.string("Open with Default App"))

      Button {
        onRevealInFinder(localURL)
      } label: {
        Image(systemName: "folder")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.plain)
      .help("Reveal in Finder")
      .accessibilityLabel(L10n.string("Reveal in Finder"))
    } else if canRevealDirectory {
      Button {
        onRevealInFinder(localURL)
      } label: {
        Image(systemName: "folder")
          .font(.system(size: 11.5))
      }
      .buttonStyle(.plain)
      .help("Reveal in Finder")
      .accessibilityLabel(L10n.string("Reveal in Finder"))
    }
  }

  @ViewBuilder
  private func fileActionMenuItems(for localURL: URL) -> some View {
    if canPlayFile {
      if isIINAInstalled {
        Button {
          onOpenInIINA(localURL)
        } label: {
          Label("Open in IINA", systemImage: "play.circle")
        }
      }

      Button {
        onOpenWithDefaultApp(localURL)
      } label: {
        Label("Open with Default App", systemImage: "arrow.up.forward.app")
      }

      Button {
        onRevealInFinder(localURL)
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
    } else if canRevealDirectory {
      Button {
        onRevealInFinder(localURL)
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
    }
  }

  private var filePriorityMenu: some View {
    let tint = filePriorityTint(for: metrics.priorityState)
    return Menu {
      ForEach(supportedFilePriorities) { priority in
        Button {
          onSetPriority(priority)
        } label: {
          if metrics.priorityState == .uniform(priority) {
            Label(priority.label, systemImage: "checkmark")
          } else {
            Text(priority.label)
          }
        }
      }
    } label: {
      HStack(spacing: 2.5) {
        Text(metrics.priorityState.label)
          .font(.system(size: 9.5, weight: .semibold))
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 7.5, weight: .semibold))
      }
      .foregroundStyle(tint)
      .padding(.horizontal, 5.5)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint.opacity(0.12)))
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .help(L10n.format("Priority: %@", metrics.priorityState.label))
    .accessibilityLabel(L10n.string("File Priority"))
    .accessibilityValue(metrics.priorityState.label)
  }

  private func fileCheckboxSymbol(for state: TorrentFileSelectionState) -> String {
    switch state {
    case .all: return "checkmark.square.fill"
    case .some: return "minus.square.fill"
    case .none: return "square"
    }
  }

  private var fileIconColor: Color {
    if metrics.wantedState == .none {
      return .secondary
    }
    if node.isDirectory {
      return Color.accentColor.opacity(0.85)
    }
    switch node.fileCategory {
    case .video: return .blue
    case .audio: return .purple
    case .subtitle: return .teal
    case .archive: return .orange
    case .textNFO: return .secondary
    case .image: return .pink
    case .other: return .secondary
    }
  }

  private func filePriorityTint(for state: InspectorFilePriorityState) -> Color {
    switch state {
    case .uniform(.high): return .orange
    case .uniform(.normal): return .secondary
    case .uniform(.low): return .blue
    case .mixed: return .purple
    }
  }
}

private struct InspectorThroughputSparklineCard: View {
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
