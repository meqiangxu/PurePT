import AppKit
import PurePTCore
import SwiftUI

struct TorrentInspectorView: View {
  enum BandwidthField: Hashable {
    case downloadLimit
    case uploadLimit
  }

  struct InspectorFreeSpaceKey: Equatable {
    let profileID: UUID
    let isConnected: Bool
    let isInspectorPresented: Bool
    let path: String
  }

  struct InspectorLimitSyncKey: Equatable {
    let profileID: UUID
    let connectionEpoch: Int
    let torrentID: TorrentID
    let seedRatioMode: SeedLimitMode
    let seedRatioLimit: Double
    let seedIdleMode: SeedLimitMode
    let seedIdleLimit: Int
  }

  struct InspectorBandwidthSyncKey: Equatable {
    let profileID: UUID
    let connectionEpoch: Int
    let torrentID: TorrentID
    let downloadLimited: Bool
    let downloadLimit: Int
    let uploadLimited: Bool
    let uploadLimit: Int
    let honorsSessionLimits: Bool
    let bandwidthPriority: TorrentBandwidthPriority
  }

  struct InspectorLocalFilesKey: Equatable {
    let torrentID: TorrentID
    let downloadDir: String
    let profileID: UUID
    let isLocalProfile: Bool
    let remotePathMappings: [RemotePathMapping]
    let selectedTab: InspectorTab
    let isInspectorPresented: Bool
    let fileCompletionSignature: Int
  }

  struct InspectorHardlinkKey: Equatable {
    let torrentID: TorrentID
    let downloadDir: String
    let profileID: UUID
    let isLocalProfile: Bool
    let remotePathMappings: [RemotePathMapping]
    let isInspectorPresented: Bool
    let effectiveFileCount: Int
    let effectiveFilePathsSignature: Int
    let isCompleted: Bool
  }

  @Environment(AppState.self) var appState
  @Environment(\.colorScheme) var colorScheme
  @State var savePathFreeSpace: FreeSpaceResult?
  @State var loadedFreeSpaceQueryPath: String?
  @State var isLoadingFreeSpace: Bool = false
  @State var draftRatioMode: SeedLimitMode = .global
  @State var draftRatioLimitText: String = "2.00"
  @State var draftIdleMode: SeedLimitMode = .global
  @State var draftIdleLimitText: String = "30"
  @State var isSavingSeedingLimits: Bool = false
  @State var syncedLimitTorrentID: TorrentID?
  @State var draftDownloadLimited: Bool = false
  @State var draftDownloadLimitText: String = "0"
  @State var draftUploadLimited: Bool = false
  @State var draftUploadLimitText: String = "0"
  @State var draftHonorsSessionLimits: Bool = true
  @State var draftBandwidthPriority: TorrentBandwidthPriority = .normal
  enum LimitField: Hashable {
    case ratioLimit
    case idleLimit
  }

  @State var limitDraftTorrent: Torrent?
  @State var limitDraftOwner: InspectorDraftOwner?
  @FocusState var focusedLimitField: LimitField?
  @State var isSavingBandwidth: Bool = false
  @State var syncedBandwidthTorrentID: TorrentID?
  @State var bandwidthDraftTorrent: Torrent?
  @State var bandwidthDraftOwner: InspectorDraftOwner?
  @FocusState var focusedBandwidthField: BandwidthField?
  @State var existingLocalURLsByNodeID: [String: URL] = [:]
  @State var hardlinkCountsByNodeID: [String: Int] = [:]
  @State var existingLocalURLsIdentityKey: String?
  @State var hardlinkSummary: HardlinkInspectionSummary?
  @State var hardlinkSummaryTorrentID: TorrentID?
  @State var hardlinkSummaryDownloadDir: String?
  @State var hardlinkSummaryProfileID: UUID?
  @State var fileSearchQuery: String = ""
  @State var expandedFileDirIDs: Set<String> = []
  @State var expandedFileDirIdentityKey: String?
  @State var fileTreeCache = InspectorFileTreeCacheStore()
  @State var pendingTrackerRemoval: PendingTrackerRemoval?

  struct PendingTrackerRemoval: Identifiable {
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
            previousOwner: limitDraftOwner,
            previousTorrentID: previous.id,
            nextTorrentID: torrent.id,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            previousTorrentExists: appState.torrent(withID: previous.id) != nil,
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
            previousOwner: bandwidthDraftOwner,
            previousTorrentID: previous.id,
            nextTorrentID: torrent.id,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            previousTorrentExists: appState.torrent(withID: previous.id) != nil,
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
        limitDraftOwner = nil
        bandwidthDraftTorrent = nil
        bandwidthDraftOwner = nil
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
          canCommitLimitDraft(for: owner.id)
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
          canCommitBandwidthDraft(for: owner.id)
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

  func tabTitle(_ tab: InspectorTab, for torrent: Torrent) -> String {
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

  func inspectorHeader(for torrent: Torrent) -> some View {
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

  // MARK: - Helpers

  func metricTile(title: String, value: String) -> some View {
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

  func infoRow(label: String, value: String) -> some View {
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

  func hitAndRunAndTargetsCard(for torrent: Torrent) -> some View {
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
            guard let owner = resolvedLimitOwnerForAction(torrentID: torrent.id) else { return }
            isSavingSeedingLimits = true
            Task {
              await saveLimits(
                for: torrent,
                update: TorrentSeedingLimitsUpdate(
                  seedRatioMode: .unlimited,
                  seedIdleMode: .unlimited
                ),
                owner: owner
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

  func hitAndRunStatusPill(for evaluation: HitAndRunEvaluation, isPaused: Bool) -> some View {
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

  func hitAndRunTint(for evaluation: HitAndRunEvaluation, isPaused: Bool) -> Color {
    switch evaluation.status {
    case .notApplicable: return .secondary
    case .pendingCompletion: return .blue
    case .protected: return isPaused ? .red : .orange
    case .satisfied: return .green
    }
  }

  var globalRatioSummary: String {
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

  var globalIdleSummary: String {
    guard let config = appState.sessionConfig else {
      return L10n.string("Follows daemon global idle setting")
    }
    if config.idleSeedingLimitEnabled {
      return L10n.format("Daemon global: Stop after %lld min idle", config.idleSeedingLimit)
    }
    return L10n.string("Daemon global: Unlimited")
  }

  func canCommitLimitDraft(for torrentID: TorrentID) -> Bool {
    InspectorDraftOwnershipPolicy.canCommitDraft(
      owner: limitDraftOwner,
      expectedTorrentID: torrentID,
      activeProfileID: appState.selectedProfileID,
      activeConnectionEpoch: appState.connectionEpoch,
      isConnected: appState.connectionState.isConnected,
      torrentExists: appState.torrent(withID: torrentID) != nil,
      isSaving: isSavingSeedingLimits
    )
  }

  func canCommitBandwidthDraft(for torrentID: TorrentID) -> Bool {
    InspectorDraftOwnershipPolicy.canCommitDraft(
      owner: bandwidthDraftOwner,
      expectedTorrentID: torrentID,
      activeProfileID: appState.selectedProfileID,
      activeConnectionEpoch: appState.connectionEpoch,
      isConnected: appState.connectionState.isConnected,
      torrentExists: appState.torrent(withID: torrentID) != nil,
      isSaving: isSavingBandwidth
    )
  }

  private func resolvedLimitOwnerForAction(torrentID: TorrentID) -> InspectorDraftOwner? {
    let candidate =
      limitDraftOwner
      ?? InspectorDraftOwner(
        profileID: appState.selectedProfileID,
        connectionEpoch: appState.connectionEpoch,
        torrentID: torrentID
      )
    guard
      InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        owner: candidate,
        targetTorrentID: torrentID,
        selectedTorrentID: appState.selectedTorrentID,
        activeProfileID: appState.selectedProfileID,
        activeConnectionEpoch: appState.connectionEpoch,
        isConnected: appState.connectionState.isConnected,
        torrentExists: appState.torrent(withID: torrentID) != nil,
        isSaving: isSavingSeedingLimits
      )
    else { return nil }
    return candidate
  }

  private func canResyncDraftOwner(_ owner: InspectorDraftOwner?, for torrentID: TorrentID) -> Bool
  {
    guard appState.connectionState.isConnected,
      appState.selectedTorrentID == torrentID,
      appState.torrent(withID: torrentID) != nil
    else { return false }
    guard let owner else { return true }
    return owner.profileID == appState.selectedProfileID
      && owner.connectionEpoch == appState.connectionEpoch
  }

  func limitSyncKey(for torrent: Torrent) -> InspectorLimitSyncKey {
    InspectorLimitSyncKey(
      profileID: appState.selectedProfileID,
      connectionEpoch: appState.connectionEpoch,
      torrentID: torrent.id,
      seedRatioMode: torrent.seedRatioMode,
      seedRatioLimit: torrent.seedRatioLimit,
      seedIdleMode: torrent.seedIdleMode,
      seedIdleLimit: torrent.seedIdleLimit
    )
  }

  func syncLimitDrafts(from torrent: Torrent) {
    limitDraftTorrent = torrent
    limitDraftOwner = InspectorDraftOwner(
      profileID: appState.selectedProfileID,
      connectionEpoch: appState.connectionEpoch,
      torrentID: torrent.id
    )
    syncedLimitTorrentID = torrent.id
    draftRatioMode = torrent.seedRatioMode
    draftRatioLimitText = String(format: "%.2f", max(0, torrent.seedRatioLimit))
    draftIdleMode = torrent.seedIdleMode
    draftIdleLimitText = "\(max(1, torrent.seedIdleLimit))"
  }

  func commitPendingLimitDrafts(for previous: Torrent) {
    guard syncedLimitTorrentID == previous.id,
      let owner = limitDraftOwner,
      canCommitLimitDraft(for: previous.id)
    else { return }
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
      await saveLimits(for: previous, update: update, owner: owner)
    }
  }

  func ratioModeBinding(for torrent: Torrent) -> Binding<SeedLimitMode> {
    Binding(
      get: {
        syncedLimitTorrentID == torrent.id ? draftRatioMode : torrent.seedRatioMode
      },
      set: { newMode in
        if syncedLimitTorrentID != torrent.id {
          guard canResyncDraftOwner(limitDraftOwner, for: torrent.id) else { return }
          syncLimitDrafts(from: torrent)
        }
        guard let owner = limitDraftOwner,
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            owner: owner,
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            torrentExists: appState.torrent(withID: torrent.id) != nil,
            isSaving: isSavingSeedingLimits
          )
        else { return }
        draftRatioMode = newMode
        guard newMode != torrent.seedRatioMode else { return }
        let customRatio =
          parseNonNegativeDouble(draftRatioLimitText) ?? max(0, torrent.seedRatioLimit)
        isSavingSeedingLimits = true
        Task {
          await saveLimits(
            for: torrent,
            update: TorrentSeedingLimitsUpdate(
              seedRatioMode: newMode,
              seedRatioLimit: newMode == .single ? customRatio : nil
            ),
            owner: owner
          )
        }
      }
    )
  }

  func idleModeBinding(for torrent: Torrent) -> Binding<SeedLimitMode> {
    Binding(
      get: {
        syncedLimitTorrentID == torrent.id ? draftIdleMode : torrent.seedIdleMode
      },
      set: { newMode in
        if syncedLimitTorrentID != torrent.id {
          guard canResyncDraftOwner(limitDraftOwner, for: torrent.id) else { return }
          syncLimitDrafts(from: torrent)
        }
        guard let owner = limitDraftOwner,
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            owner: owner,
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            torrentExists: appState.torrent(withID: torrent.id) != nil,
            isSaving: isSavingSeedingLimits
          )
        else { return }
        draftIdleMode = newMode
        guard newMode != torrent.seedIdleMode else { return }
        let customMinutes =
          parsePositiveInt(draftIdleLimitText) ?? max(torrent.seedIdleLimit, 30)
        isSavingSeedingLimits = true
        Task {
          await saveLimits(
            for: torrent,
            update: TorrentSeedingLimitsUpdate(
              seedIdleMode: newMode,
              seedIdleLimit: newMode == .single ? customMinutes : nil
            ),
            owner: owner
          )
        }
      }
    )
  }

  func submitRatioLimit(for torrent: Torrent, allowPreviousOnBlur: Bool = false) {
    let canDispatch =
      allowPreviousOnBlur
      ? canCommitLimitDraft(for: torrent.id)
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        owner: limitDraftOwner,
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        activeProfileID: appState.selectedProfileID,
        activeConnectionEpoch: appState.connectionEpoch,
        isConnected: appState.connectionState.isConnected,
        torrentExists: appState.torrent(withID: torrent.id) != nil,
        isSaving: isSavingSeedingLimits
      )
    guard canDispatch,
      let owner = limitDraftOwner,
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
        ),
        owner: owner
      )
    }
  }

  func submitIdleLimit(for torrent: Torrent, allowPreviousOnBlur: Bool = false) {
    let canDispatch =
      allowPreviousOnBlur
      ? canCommitLimitDraft(for: torrent.id)
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        owner: limitDraftOwner,
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        activeProfileID: appState.selectedProfileID,
        activeConnectionEpoch: appState.connectionEpoch,
        isConnected: appState.connectionState.isConnected,
        torrentExists: appState.torrent(withID: torrent.id) != nil,
        isSaving: isSavingSeedingLimits
      )
    guard canDispatch,
      let owner = limitDraftOwner,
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
        ),
        owner: owner
      )
    }
  }

  func saveLimits(
    for torrent: Torrent,
    update: TorrentSeedingLimitsUpdate,
    owner: InspectorDraftOwner
  ) async {
    isSavingSeedingLimits = true
    defer {
      isSavingSeedingLimits = false
      if let current = appState.selectedTorrent,
        current.id == torrent.id || syncedLimitTorrentID != current.id
          || limitDraftOwner?.profileID != appState.selectedProfileID
          || limitDraftOwner?.connectionEpoch != appState.connectionEpoch
      {
        syncLimitDrafts(from: current)
      }
    }
    await appState.updateTorrentSeedingLimits(
      for: torrent,
      update: update,
      expectedProfileID: owner.profileID,
      expectedEpoch: owner.connectionEpoch
    )
  }

  func parseNonNegativeDouble(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
    return value
  }

  func parsePositiveInt(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value > 0 else { return nil }
    return value
  }

  func bandwidthSyncKey(for torrent: Torrent) -> InspectorBandwidthSyncKey {
    InspectorBandwidthSyncKey(
      profileID: appState.selectedProfileID,
      connectionEpoch: appState.connectionEpoch,
      torrentID: torrent.id,
      downloadLimited: torrent.downloadLimited,
      downloadLimit: torrent.downloadLimit,
      uploadLimited: torrent.uploadLimited,
      uploadLimit: torrent.uploadLimit,
      honorsSessionLimits: torrent.honorsSessionLimits,
      bandwidthPriority: torrent.bandwidthPriority
    )
  }

  func commitPendingBandwidthDrafts(for previous: Torrent) {
    guard syncedBandwidthTorrentID == previous.id,
      let owner = bandwidthDraftOwner,
      canCommitBandwidthDraft(for: previous.id)
    else { return }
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
        owner: owner,
        successMessage: L10n.format("Updated bandwidth limits for %@", previous.name)
      )
    }
  }

  func syncBandwidthDrafts(from torrent: Torrent) {
    syncedBandwidthTorrentID = torrent.id
    bandwidthDraftTorrent = torrent
    bandwidthDraftOwner = InspectorDraftOwner(
      profileID: appState.selectedProfileID,
      connectionEpoch: appState.connectionEpoch,
      torrentID: torrent.id
    )
    draftDownloadLimited = torrent.downloadLimited
    draftDownloadLimitText = "\(torrent.downloadLimit)"
    draftUploadLimited = torrent.uploadLimited
    draftUploadLimitText = "\(torrent.uploadLimit)"
    draftHonorsSessionLimits = torrent.honorsSessionLimits
    draftBandwidthPriority = torrent.bandwidthPriority
  }

  func bandwidthPriorityBinding(for torrent: Torrent) -> Binding<TorrentBandwidthPriority> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftBandwidthPriority : torrent.bandwidthPriority
      },
      set: { newPriority in
        if syncedBandwidthTorrentID != torrent.id {
          guard canResyncDraftOwner(bandwidthDraftOwner, for: torrent.id) else { return }
          syncBandwidthDrafts(from: torrent)
        }
        guard let owner = bandwidthDraftOwner,
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            owner: owner,
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            torrentExists: appState.torrent(withID: torrent.id) != nil,
            isSaving: isSavingBandwidth
          )
        else { return }
        draftBandwidthPriority = newPriority
        guard newPriority != torrent.bandwidthPriority else { return }
        isSavingBandwidth = true
        Task {
          await saveBandwidth(
            for: torrent,
            update: TorrentBandwidthUpdate(bandwidthPriority: newPriority),
            owner: owner,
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

  func downloadLimitedBinding(for torrent: Torrent) -> Binding<Bool> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftDownloadLimited : torrent.downloadLimited
      },
      set: { isLimited in
        if syncedBandwidthTorrentID != torrent.id {
          guard canResyncDraftOwner(bandwidthDraftOwner, for: torrent.id) else { return }
          syncBandwidthDrafts(from: torrent)
        }
        guard let owner = bandwidthDraftOwner,
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            owner: owner,
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            torrentExists: appState.torrent(withID: torrent.id) != nil,
            isSaving: isSavingBandwidth
          )
        else { return }
        draftDownloadLimited = isLimited
        if !isLimited && torrent.downloadLimited {
          isSavingBandwidth = true
          Task {
            await saveBandwidth(
              for: torrent,
              update: TorrentBandwidthUpdate(downloadLimited: false),
              owner: owner,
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

  func uploadLimitedBinding(for torrent: Torrent) -> Binding<Bool> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftUploadLimited : torrent.uploadLimited
      },
      set: { isLimited in
        if syncedBandwidthTorrentID != torrent.id {
          guard canResyncDraftOwner(bandwidthDraftOwner, for: torrent.id) else { return }
          syncBandwidthDrafts(from: torrent)
        }
        guard let owner = bandwidthDraftOwner,
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            owner: owner,
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            torrentExists: appState.torrent(withID: torrent.id) != nil,
            isSaving: isSavingBandwidth
          )
        else { return }
        draftUploadLimited = isLimited
        if !isLimited && torrent.uploadLimited {
          isSavingBandwidth = true
          Task {
            await saveBandwidth(
              for: torrent,
              update: TorrentBandwidthUpdate(uploadLimited: false),
              owner: owner,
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

  func honorsSessionLimitsBinding(for torrent: Torrent) -> Binding<Bool> {
    Binding(
      get: {
        syncedBandwidthTorrentID == torrent.id
          ? draftHonorsSessionLimits : torrent.honorsSessionLimits
      },
      set: { honors in
        if syncedBandwidthTorrentID != torrent.id {
          guard canResyncDraftOwner(bandwidthDraftOwner, for: torrent.id) else { return }
          syncBandwidthDrafts(from: torrent)
        }
        guard let owner = bandwidthDraftOwner,
          InspectorDraftOwnershipPolicy.canDispatchUserEdit(
            owner: owner,
            targetTorrentID: torrent.id,
            selectedTorrentID: appState.selectedTorrentID,
            activeProfileID: appState.selectedProfileID,
            activeConnectionEpoch: appState.connectionEpoch,
            isConnected: appState.connectionState.isConnected,
            torrentExists: appState.torrent(withID: torrent.id) != nil,
            isSaving: isSavingBandwidth
          )
        else { return }
        draftHonorsSessionLimits = honors
        guard honors != torrent.honorsSessionLimits else { return }
        isSavingBandwidth = true
        Task {
          await saveBandwidth(
            for: torrent,
            update: TorrentBandwidthUpdate(honorsSessionLimits: honors),
            owner: owner
          )
        }
      }
    )
  }

  func submitDownloadLimit(
    for torrent: Torrent,
    allowPreviousOnBlur: Bool = false
  ) {
    let canDispatch =
      allowPreviousOnBlur
      ? canCommitBandwidthDraft(for: torrent.id)
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        owner: bandwidthDraftOwner,
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        activeProfileID: appState.selectedProfileID,
        activeConnectionEpoch: appState.connectionEpoch,
        isConnected: appState.connectionState.isConnected,
        torrentExists: appState.torrent(withID: torrent.id) != nil,
        isSaving: isSavingBandwidth
      )
    guard canDispatch,
      let owner = bandwidthDraftOwner,
      syncedBandwidthTorrentID == torrent.id,
      let value = parsePositiveInt(draftDownloadLimitText)
    else { return }
    isSavingBandwidth = true
    Task {
      await saveBandwidth(
        for: torrent,
        update: TorrentBandwidthUpdate(downloadLimited: true, downloadLimit: value),
        owner: owner,
        successMessage: L10n.format(
          "Set download limit to %@ for %@",
          Formatters.speedLimitKBps(value),
          torrent.name
        )
      )
    }
  }

  func submitUploadLimit(
    for torrent: Torrent,
    allowPreviousOnBlur: Bool = false
  ) {
    let canDispatch =
      allowPreviousOnBlur
      ? canCommitBandwidthDraft(for: torrent.id)
      : InspectorDraftOwnershipPolicy.canDispatchUserEdit(
        owner: bandwidthDraftOwner,
        targetTorrentID: torrent.id,
        selectedTorrentID: appState.selectedTorrentID,
        activeProfileID: appState.selectedProfileID,
        activeConnectionEpoch: appState.connectionEpoch,
        isConnected: appState.connectionState.isConnected,
        torrentExists: appState.torrent(withID: torrent.id) != nil,
        isSaving: isSavingBandwidth
      )
    guard canDispatch,
      let owner = bandwidthDraftOwner,
      syncedBandwidthTorrentID == torrent.id,
      let value = parsePositiveInt(draftUploadLimitText)
    else { return }
    isSavingBandwidth = true
    Task {
      await saveBandwidth(
        for: torrent,
        update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: value),
        owner: owner,
        successMessage: L10n.format(
          "Set upload limit to %@ for %@",
          Formatters.speedLimitKBps(value),
          torrent.name
        )
      )
    }
  }

  func saveBandwidth(
    for torrent: Torrent,
    update: TorrentBandwidthUpdate,
    owner: InspectorDraftOwner,
    successMessage: String? = nil
  ) async {
    isSavingBandwidth = true
    defer {
      isSavingBandwidth = false
      if let current = appState.selectedTorrent,
        current.id == torrent.id || syncedBandwidthTorrentID != current.id
          || bandwidthDraftOwner?.profileID != appState.selectedProfileID
          || bandwidthDraftOwner?.connectionEpoch != appState.connectionEpoch
      {
        syncBandwidthDrafts(from: current)
      }
    }
    await appState.updateTorrentBandwidth(
      for: [torrent],
      update: update,
      successMessage: successMessage,
      expectedProfileID: owner.profileID,
      expectedEpoch: owner.connectionEpoch
    )
  }

  func trackerStatusBadge(_ tracker: TrackerStat) -> some View {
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

  func trackerStatPill(label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(L10n.string(label))
        .font(.system(size: 9.5))
        .foregroundStyle(.tertiary)
      Text(value)
        .font(.caption.weight(.semibold).monospacedDigit())
    }
  }

  func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  @ViewBuilder
  func savePathFreeSpaceRow(space: FreeSpaceResult, torrent: Torrent) -> some View {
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
  func hardlinkOverviewRow(summary: HardlinkInspectionSummary) -> some View {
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

  static func makeHardlinkInspectionKey(
    for torrent: Torrent,
    selectedTorrentFilesID: TorrentID?,
    selectedTorrentFilesIdentityKey: String?,
    selectedTorrentFiles: [TorrentFile],
    profile: ServerProfile,
    isInspectorPresented: Bool
  ) -> InspectorHardlinkKey {
    let effectiveFiles: [TorrentFile]
    if !torrent.files.isEmpty {
      effectiveFiles = torrent.files
    } else if selectedTorrentFilesID == torrent.id,
      selectedTorrentFilesIdentityKey == torrent.stableIdentityKey
    {
      effectiveFiles = selectedTorrentFiles
    } else {
      effectiveFiles = []
    }
    var pathsHasher = Hasher()
    pathsHasher.combine(effectiveFiles.count)
    for file in effectiveFiles {
      pathsHasher.combine(file.name)
    }
    return InspectorHardlinkKey(
      torrentID: torrent.id,
      downloadDir: torrent.downloadDir,
      profileID: profile.id,
      isLocalProfile: profile.isLocal,
      remotePathMappings: profile.remotePathMappings,
      isInspectorPresented: isInspectorPresented,
      effectiveFileCount: effectiveFiles.count,
      effectiveFilePathsSignature: pathsHasher.finalize(),
      isCompleted: torrent.leftUntilDone == 0
    )
  }

  func hardlinkInspectionKey(for torrent: Torrent) -> InspectorHardlinkKey {
    Self.makeHardlinkInspectionKey(
      for: torrent,
      selectedTorrentFilesID: appState.selectedTorrentFilesID,
      selectedTorrentFilesIdentityKey: appState.selectedTorrentFilesIdentityKey,
      selectedTorrentFiles: appState.selectedTorrentFiles,
      profile: appState.selectedProfile,
      isInspectorPresented: appState.isInspectorPresented
    )
  }

  func loadHardlinkSummary(for torrent: Torrent) async {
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

  func freeSpaceKey(for torrent: Torrent) -> InspectorFreeSpaceKey {
    InspectorFreeSpaceKey(
      profileID: appState.selectedProfileID,
      isConnected: appState.connectionState.isConnected,
      isInspectorPresented: appState.isInspectorPresented,
      path: torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  func loadFreeSpace(for torrent: Torrent) async {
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

  func fetchFreeSpaceSnapshot(for trimmedPath: String) async {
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
