import PurePTCore
import SwiftUI

/// An accepted replacement belongs to AppState until it is committed or superseded.
///
/// Subsequent settings saves must only submit text edited since that handoff.
@MainActor
struct RSSSettingsURLDraft {
  var text = "" {
    didSet { submittedFeedID = nil }
  }
  private var submittedFeedID: UUID?

  func isCommitted(in state: AppState) -> Bool {
    guard let submittedFeedID else { return false }
    return !state.hasPendingRSSURLReplacement(for: submittedFeedID)
  }

  @discardableResult
  mutating func save(_ feed: RSSFeed, in state: AppState) -> Bool {
    let replacement = submittedFeedID == nil && !text.isEmpty ? text : nil
    guard state.saveRSSFeed(feed, rawURL: replacement) else { return false }
    if replacement != nil {
      submittedFeedID = feed.id
    }
    if isCommitted(in: state) {
      text = ""
    }
    return true
  }
}

struct RSSManagerSheet: View {
  private enum DetailTab: String, CaseIterable, Identifiable {
    case items
    case rules
    case settings

    var id: String { rawValue }

    var label: String {
      switch self {
      case .items:
        return L10n.string("Items & Preview")
      case .rules:
        return L10n.string("Rules")
      case .settings:
        return L10n.string("Feed Settings")
      }
    }
  }

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var selectedFeedID: UUID?
  @State private var selectedTab: DetailTab = .items
  @State private var showMatchingOnly: Bool = false
  @State private var isNewFeedSheetPresented: Bool = false
  @State private var editingRule: RSSFilterRule?
  @State private var isNewRuleSheetPresented: Bool = false

  private struct EvaluationTaskKey: Equatable {
    let feedID: UUID
    let rules: [RSSFilterRule]
    let seenKeys: [String]
    let previewItems: [RSSFeedItem]
  }

  @State private var settingsName: String = ""
  @State private var settingsURL = RSSSettingsURLDraft()
  @State private var settingsPollInterval: Int = RSSFeed.defaultPollIntervalMinutes
  @State private var settingsIsEnabled: Bool = true
  @State private var loadedSettingsFeedID: UUID?
  @State private var inspectedSource: RSSFeedSourceVerification?
  @State private var inspectedSourceFeedID: UUID?
  @State private var sourceInspectionError: String?
  @State private var evaluatedItems: [RSSItemEvaluation] = []

  private var selectedFeed: RSSFeed? {
    if let selectedFeedID, let match = appState.rssFeeds.first(where: { $0.id == selectedFeedID }) {
      return match
    }
    return appState.rssFeeds.first
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      if appState.hasPendingRSSSave, let errorMessage = appState.lastRSSPersistErrorMessage {
        Divider()
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
          Text(L10n.format("Could not save RSS feeds: %@", errorMessage))
            .font(.caption)
            .foregroundStyle(.primary)
            .lineLimit(2)
          Spacer()
          Button("Retry") {
            appState.retryRSSFeedSave()
          }
          .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.red.opacity(0.08))
      }
      if appState.trackerProfilesUnreadable {
        Divider()
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
          Text(ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription)
            .font(.caption)
            .foregroundStyle(.primary)
            .lineLimit(2)
          Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.red.opacity(0.08))
      }
      Divider()
      HStack(spacing: 0) {
        feedSidebar
        Divider()
        detailPane
      }
    }
    .frame(minWidth: 820, idealWidth: 920, minHeight: 540, idealHeight: 600)
    .onAppear {
      if selectedFeedID == nil {
        selectedFeedID = appState.rssFeeds.first?.id
      }
      syncSettingsDraftIfNeeded()
    }
    .onChange(of: selectedFeed?.id) { _, _ in
      syncSettingsDraftIfNeeded()
    }
    .onChange(of: settingsURL.isCommitted(in: appState)) { _, committed in
      if committed && settingsURL.isCommitted(in: appState) {
        settingsURL.text = ""
      }
    }
    .onDisappear {
      appState.clearRSSPreviewCache()
    }
    .sheet(isPresented: $isNewFeedSheetPresented) {
      RSSFeedEditorSheet { newFeed, rawURL in
        if appState.saveRSSFeed(newFeed, rawURL: rawURL) {
          selectedFeedID = newFeed.id
          syncSettingsDraftIfNeeded()
          return nil
        }
        return appState.actionNotice?.message
          ?? appState.lastRSSPersistErrorMessage
          ?? L10n.format("Could not save RSS feeds: %@", "")
      }
    }
    .sheet(isPresented: $isNewRuleSheetPresented) {
      if let feed = selectedFeed {
        RSSRuleEditorSheet(rule: nil) { rule in
          if appState.saveRSSRule(rule, forFeedID: feed.id) {
            return nil
          }
          return appState.actionNotice?.message
            ?? appState.lastRSSPersistErrorMessage
            ?? L10n.format("Could not save RSS feeds: %@", "")
        }
      }
    }
    .sheet(item: $editingRule) { rule in
      if let feed = selectedFeed {
        RSSRuleEditorSheet(rule: rule) { updated in
          if appState.saveRSSRule(updated, forFeedID: feed.id) {
            return nil
          }
          return appState.actionNotice?.message
            ?? appState.lastRSSPersistErrorMessage
            ?? L10n.format("Could not save RSS feeds: %@", "")
        }
      }
    }
  }

  private var headerBar: some View {
    HStack(spacing: 12) {
      Label("RSS Watcher", systemImage: "dot.radiowaves.up.forward")
        .font(.headline)

      Spacer()

      Button {
        Task { await appState.pollAllEnabledRSSFeeds(dueOnly: false) }
      } label: {
        Label("Poll All Enabled", systemImage: "arrow.triangle.2.circlepath")
      }
      .disabled(!appState.canPollAllEnabledRSSFeeds)

      Button {
        isNewFeedSheetPresented = true
      } label: {
        Label("Add Feed", systemImage: "plus")
      }

      Button("Done") {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }

  private var feedSidebar: some View {
    VStack(spacing: 0) {
      if appState.rssFeeds.isEmpty {
        ContentUnavailableView(
          "No RSS Feeds",
          systemImage: "dot.radiowaves.up.forward",
          description: Text("Add a private tracker RSS feed URL to watch for matching releases.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List(appState.rssFeeds, selection: $selectedFeedID) { feed in
          feedRow(feed)
            .tag(feed.id)
        }
        .listStyle(.sidebar)
      }

      Divider()
      HStack(spacing: 8) {
        Button {
          isNewFeedSheetPresented = true
        } label: {
          Image(systemName: "plus")
        }
        .buttonStyle(.borderless)
        .help("Add Feed")

        Button {
          if let feed = selectedFeed {
            appState.deleteRSSFeed(id: feed.id)
            selectedFeedID = appState.rssFeeds.first?.id
          }
        } label: {
          Image(systemName: "minus")
        }
        .buttonStyle(.borderless)
        .disabled(selectedFeed == nil)
        .help("Delete Feed")

        Spacer()
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
    }
    .frame(minWidth: 230, idealWidth: 250, maxWidth: 280)
  }

  private func feedRow(_ feed: RSSFeed) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 6) {
        Circle()
          .fill(feed.isEnabled ? Color.green : Color.secondary.opacity(0.4))
          .frame(width: 8, height: 8)
        Text(feed.name)
          .font(.body.weight(.medium))
          .lineLimit(1)
        Spacer()
        if appState.inFlightRSSFeedIDs.contains(feed.id) {
          ProgressView()
            .controlSize(.small)
        } else if feed.lastErrorMessage != nil {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .font(.caption)
        }
      }

      Text(feed.redactedURLPreview)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)

      if appState.restoreSafetyHold.isRSSFeedHeld(feed.id) {
        Text(L10n.string("Paused after restore"))
          .font(.caption2.weight(.medium))
          .foregroundStyle(.orange)
      }

      Text(
        L10n.format(
          "%lld rules · every %lld min",
          Int64(feed.rules.count),
          Int64(feed.pollIntervalMinutes)
        )
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
    .padding(.vertical, 2)
  }

  @ViewBuilder
  private var detailPane: some View {
    if let feed = selectedFeed {
      VStack(spacing: 0) {
        HStack {
          Picker("", selection: $selectedTab) {
            ForEach(DetailTab.allCases) { tab in
              Text(tab.label).tag(tab)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .frame(maxWidth: 360)

          Spacer()

          if let lastFetchedAt = feed.lastFetchedAt {
            Text(
              L10n.format(
                "Last fetched %@",
                lastFetchedAt.formatted(date: .omitted, time: .shortened)
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)

        if appState.restoreSafetyHold.hasPendingRSSFeedURLReentry(feed.id) {
          HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
              .foregroundStyle(.orange)
            Text(
              L10n.string(
                "Paused after restore. Re-enter the feed URL or inspect and confirm the saved "
                  + "source before polling."
              )
            )
            .font(.caption)
            .lineLimit(2)
            Spacer()
            if selectedTab != .settings {
              Button(L10n.string("Review Source")) {
                selectedTab = .settings
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 6)
          .background(Color.orange.opacity(0.1))
        }

        if let error = feed.lastErrorMessage, !error.isEmpty {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text(error)
              .font(.caption)
              .lineLimit(2)
            Spacer()
            if appState.rssCredentialFailures[feed.id] != nil {
              Button(L10n.string("Retry Access")) {
                _ = appState.retryRSSFeedCredentialAccess(for: feed.id)
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 6)
          .background(Color.orange.opacity(0.1))
        }

        Divider()

        switch selectedTab {
        case .items:
          itemsTab(for: feed)
        case .rules:
          rulesTab(for: feed)
        case .settings:
          settingsTab(for: feed)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ContentUnavailableView(
        "Select an RSS Feed",
        systemImage: "dot.radiowaves.up.forward",
        description: Text("Choose a feed on the left or click Add Feed to configure a new one.")
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func evaluationTaskKey(for feed: RSSFeed) -> EvaluationTaskKey {
    EvaluationTaskKey(
      feedID: feed.id,
      rules: feed.rules,
      seenKeys: feed.seenItemKeys,
      previewItems: appState.rssPreviewItemsByFeedID[feed.id] ?? []
    )
  }

  private func itemsTab(for feed: RSSFeed) -> some View {
    let allEvaluations = evaluatedItems
    let visibleEvaluations =
      showMatchingOnly
      ? allEvaluations.filter { $0.matchedRule != nil }
      : allEvaluations
    let isBusy = appState.inFlightRSSFeedIDs.contains(feed.id)
    let taskKey = evaluationTaskKey(for: feed)

    return VStack(spacing: 0) {
      HStack(spacing: 10) {
        Button {
          Task { await appState.testFetchRSSFeed(id: feed.id) }
        } label: {
          Label("Fetch & Preview", systemImage: "arrow.clockwise")
        }
        .disabled(isBusy || appState.restoreSafetyHold.hasPendingRSSFeedURLReentry(feed.id))

        Button {
          Task { await appState.pollRSSFeed(id: feed.id) }
        } label: {
          Label("Poll & Auto-Add", systemImage: "bolt.horizontal")
        }
        .disabled(!appState.canPollRSSFeed(id: feed.id))

        Button("Mark All Seen") {
          appState.markAllRSSItemsSeen(forFeedID: feed.id)
        }
        .disabled(allEvaluations.isEmpty || appState.restoreSafetyHold.isRSSFeedHeld(feed.id))

        Spacer()

        Toggle("Matching Only", isOn: $showMatchingOnly)
          .toggleStyle(.checkbox)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)

      Divider()

      if visibleEvaluations.isEmpty {
        ContentUnavailableView(
          allEvaluations.isEmpty ? "No Feed Items Loaded" : "No Matching Items",
          systemImage: "doc.text.magnifyingglass",
          description: Text(
            allEvaluations.isEmpty
              ? "Click Fetch & Preview to load items without adding torrents."
              : "No loaded items match your current filter rules."
          )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List(visibleEvaluations) { evaluation in
          itemRow(evaluation, feedID: feed.id)
        }
        .listStyle(.inset)
      }
    }
    .task(id: taskKey) {
      let items = taskKey.previewItems
      let rules = taskKey.rules
      let seenSet = Set(taskKey.seenKeys)
      let evaluated = await Task.detached(priority: .userInitiated) {
        let compiled = RSSRuleEngine.compileRules(rules)
        return RSSRuleEngine.evaluateItems(items, compiledRules: compiled, seenKeys: seenSet)
      }.value
      guard !Task.isCancelled else { return }
      evaluatedItems = evaluated
    }
  }

  private func itemRow(_ evaluation: RSSItemEvaluation, feedID: UUID) -> some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(SensitiveTextRedactor.redactSensitiveText(evaluation.item.title))
          .font(.body)
          .lineLimit(2)

        HStack(spacing: 8) {
          if let sizeBytes = evaluation.item.sizeBytes {
            Text(Formatters.bytes(sizeBytes))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          if let publishedAt = evaluation.item.publishedAt {
            Text(publishedAt.formatted(date: .abbreviated, time: .shortened))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          if let rule = evaluation.matchedRule {
            Text(L10n.format("Matches: %@", rule.name))
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.accentColor.opacity(0.15))
              .clipShape(Capsule())
          }
          if evaluation.isSeen {
            Text("Seen")
              .font(.caption2.weight(.medium))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.secondary.opacity(0.15))
              .clipShape(Capsule())
          }
        }
      }

      Spacer()

      Button("Add Now") {
        Task {
          await appState.addRSSItemNow(
            feedID: feedID,
            item: evaluation.item,
            matchedRule: evaluation.matchedRule
          )
        }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(evaluation.item.downloadURL == nil)
    }
    .padding(.vertical, 4)
  }

  private func rulesTab(for feed: RSSFeed) -> some View {
    VStack(spacing: 0) {
      HStack {
        Text("Rules are evaluated from top to bottom; the first matching enabled rule applies.")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          isNewRuleSheetPresented = true
        } label: {
          Label("Add Rule", systemImage: "plus")
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)

      Divider()

      if feed.rules.isEmpty {
        ContentUnavailableView(
          "No Filter Rules",
          systemImage: "line.3.horizontal.decrease.circle",
          description: Text("Add a keyword or regex rule to automatically download matching items.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          ForEach(Array(feed.rules.enumerated()), id: \.element.id) { index, rule in
            ruleRow(rule, index: index, total: feed.rules.count, feedID: feed.id)
          }
        }
        .listStyle(.inset)
      }
    }
  }

  private func ruleRow(
    _ rule: RSSFilterRule,
    index: Int,
    total: Int,
    feedID: UUID
  ) -> some View {
    HStack(spacing: 12) {
      Toggle(
        "",
        isOn: Binding(
          get: { rule.isEnabled },
          set: { newValue in
            var updated = rule
            updated.isEnabled = newValue
            _ = appState.saveRSSRule(updated, forFeedID: feedID)
          }
        )
      )
      .labelsHidden()

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(rule.name)
            .font(.body.weight(.medium))
          Text(rule.matchMode.label)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.15))
            .clipShape(Capsule())
          if rule.addPaused {
            Text("Paused")
              .font(.caption2)
              .padding(.horizontal, 6)
              .padding(.vertical, 1)
              .background(Color.orange.opacity(0.15))
              .clipShape(Capsule())
          }
        }

        if !rule.includePattern.isEmpty {
          Text(L10n.format("Include: %@", rule.includePattern))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        if !rule.excludePattern.isEmpty {
          Text(L10n.format("Exclude: %@", rule.excludePattern))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }

      Spacer()

      Button {
        appState.moveRSSRule(id: rule.id, offset: -1, inFeedID: feedID)
      } label: {
        Image(systemName: "chevron.up")
      }
      .buttonStyle(.borderless)
      .disabled(index == 0)

      Button {
        appState.moveRSSRule(id: rule.id, offset: 1, inFeedID: feedID)
      } label: {
        Image(systemName: "chevron.down")
      }
      .buttonStyle(.borderless)
      .disabled(index >= total - 1)

      Button("Edit") {
        editingRule = rule
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Button(role: .destructive) {
        appState.deleteRSSRule(id: rule.id, fromFeedID: feedID)
      } label: {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
    }
    .padding(.vertical, 4)
  }

  private func settingsTab(for feed: RSSFeed) -> some View {
    Form {
      if appState.restoreSafetyHold.hasPendingRSSFeedURLReentry(feed.id) {
        Section(L10n.string("Post-restore source review")) {
          Text(
            L10n.string(
              "Paused after restore. Re-enter the feed URL below and save, or inspect and "
                + "confirm the saved local Keychain source."
            )
          )
          .font(.caption)
          .foregroundStyle(.orange)
          if let inspectedSource, inspectedSourceFeedID == feed.id {
            Text(verbatim: inspectedSource.redactedURLPreview)
              .font(.caption.monospaced())
            Text(
              L10n.format("Source fingerprint: %@", inspectedSource.shortFingerprint)
            )
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
          }
          if let sourceInspectionError, inspectedSourceFeedID == feed.id {
            Text(sourceInspectionError)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          HStack(spacing: 8) {
            Button(L10n.string("Inspect Stored Source")) {
              inspectStoredSource(for: feed.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let inspectedSource,
              inspectedSourceFeedID == feed.id,
              !appState.restoreSafetyHold.holdAllAfterCorruptState
            {
              Button(L10n.string("Confirm Stored Source")) {
                if appState.confirmRestoredRSSFeedSource(
                  id: feed.id,
                  expectedFingerprint: inspectedSource.fingerprint
                ) {
                  clearInspectedSource()
                } else {
                  clearInspectedSource()
                  sourceInspectionError = L10n.string(
                    "The stored RSS feed URL could not be confirmed. Inspect it again."
                  )
                  inspectedSourceFeedID = feed.id
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
          }
        }
      }

      Section("Feed Configuration") {
        TextField("Feed Name", text: $settingsName)

        LabeledContent("Current URL Preview") {
          Text(feed.redactedURLPreview)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
        }

        SecureField(
          "Replace Feed URL (blank keeps current or pending URL)",
          text: $settingsURL.text
        )

        Stepper(
          L10n.format("Poll every %lld minutes", Int64(settingsPollInterval)),
          value: $settingsPollInterval,
          in: RSSFeed.minPollIntervalMinutes...RSSFeed.maxPollIntervalMinutes,
          step: 5
        )

        Toggle("Enable automatic polling", isOn: $settingsIsEnabled)
      }

      Section {
        HStack {
          if appState.hasPendingRSSSave && appState.lastRSSPersistErrorMessage == nil {
            ProgressView()
              .controlSize(.small)
          }
          Spacer()
          Button("Save Feed Settings") {
            var updated = feed
            updated.name = settingsName
            updated.pollIntervalMinutes = settingsPollInterval
            updated.isEnabled = settingsIsEnabled
            settingsURL.save(updated, in: appState)
          }
          .buttonStyle(.borderedProminent)
        }
      }
    }
    .formStyle(.grouped)
  }

  private func clearInspectedSource() {
    inspectedSource = nil
    inspectedSourceFeedID = nil
    sourceInspectionError = nil
  }

  private func inspectStoredSource(for feedID: UUID) {
    do {
      inspectedSource = try appState.loadRSSFeedSourceVerification(for: feedID)
      inspectedSourceFeedID = feedID
      sourceInspectionError = nil
    } catch {
      inspectedSource = nil
      inspectedSourceFeedID = feedID
      sourceInspectionError = SensitiveTextRedactor.redactSensitiveText(
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      )
    }
  }

  private func syncSettingsDraftIfNeeded() {
    guard let feed = selectedFeed else {
      loadedSettingsFeedID = nil
      clearInspectedSource()
      return
    }
    guard loadedSettingsFeedID != feed.id else { return }
    loadedSettingsFeedID = feed.id
    clearInspectedSource()
    settingsName = feed.name
    settingsURL.text = ""
    settingsPollInterval = feed.pollIntervalMinutes
    settingsIsEnabled = feed.isEnabled
  }
}

private struct RSSFeedEditorSheet: View {
  @Environment(\.dismiss) private var dismiss

  @State private var name: String = ""
  @State private var rawURL: String = ""
  @State private var pollIntervalMinutes: Int = RSSFeed.defaultPollIntervalMinutes
  @State private var isEnabled: Bool = true
  @State private var validationMessage: String?

  let onSave: (RSSFeed, String) -> String?

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section("New RSS Feed") {
          TextField("Feed Name (optional)", text: $name)
          SecureField("RSS Feed URL (stored in Keychain)", text: $rawURL)
          Stepper(
            L10n.format("Poll every %lld minutes", Int64(pollIntervalMinutes)),
            value: $pollIntervalMinutes,
            in: RSSFeed.minPollIntervalMinutes...RSSFeed.maxPollIntervalMinutes,
            step: 5
          )
          Toggle("Enable automatic polling", isOn: $isEnabled)
        }

        if let validationMessage {
          Section {
            Text(validationMessage)
              .foregroundStyle(.red)
              .font(.caption)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack {
        Button("Cancel") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Spacer()

        Button("Add Feed") {
          switch RSSFeedStore.validateFeedURL(rawURL) {
          case .success:
            let feed = RSSFeed(
              name: name,
              redactedURLPreview: SensitiveTextRedactor.redactTrackerURL(rawURL),
              pollIntervalMinutes: pollIntervalMinutes,
              isEnabled: isEnabled
            )
            if let errorMessage = onSave(feed, rawURL) {
              validationMessage = errorMessage
            } else {
              dismiss()
            }
          case .failure(let error):
            validationMessage = error.errorDescription
          }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
      .padding(14)
    }
    .frame(width: 460, height: 320)
  }
}

private struct RSSRuleEditorSheet: View {
  @Environment(\.dismiss) private var dismiss

  private let existingID: UUID?
  @State private var name: String
  @State private var isEnabled: Bool
  @State private var matchMode: RSSMatchMode
  @State private var includePattern: String
  @State private var excludePattern: String
  @State private var caseSensitive: Bool
  @State private var minSizeMBText: String
  @State private var maxSizeMBText: String
  @State private var downloadDir: String
  @State private var labelsText: String
  @State private var addPaused: Bool
  @State private var validationMessage: String?

  let onSave: (RSSFilterRule) -> String?

  init(rule: RSSFilterRule?, onSave: @escaping (RSSFilterRule) -> String?) {
    self.existingID = rule?.id
    _name = State(initialValue: rule?.name ?? "")
    _isEnabled = State(initialValue: rule?.isEnabled ?? true)
    _matchMode = State(initialValue: rule?.matchMode ?? .keywords)
    _includePattern = State(initialValue: rule?.includePattern ?? "")
    _excludePattern = State(initialValue: rule?.excludePattern ?? "")
    _caseSensitive = State(initialValue: rule?.caseSensitive ?? false)
    _minSizeMBText = State(
      initialValue: rule?.minSizeBytes.map { String($0 / (1024 * 1024)) } ?? ""
    )
    _maxSizeMBText = State(
      initialValue: rule?.maxSizeBytes.map { String($0 / (1024 * 1024)) } ?? ""
    )
    _downloadDir = State(initialValue: rule?.downloadDir ?? "")
    _labelsText = State(initialValue: rule?.labels.joined(separator: ", ") ?? "")
    _addPaused = State(initialValue: rule?.addPaused ?? false)
    self.onSave = onSave
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section("Rule Matching") {
          TextField("Rule Name", text: $name)
          Toggle("Enabled", isOn: $isEnabled)
          Picker("Match Mode", selection: $matchMode) {
            ForEach(RSSMatchMode.allCases) { mode in
              Text(mode.label).tag(mode)
            }
          }
          TextField("Include Pattern", text: $includePattern)
          TextField("Exclude Pattern", text: $excludePattern)
          Toggle("Case Sensitive", isOn: $caseSensitive)
        }

        Section("Size Bounds (MiB)") {
          TextField("Minimum Size (MiB, optional)", text: $minSizeMBText)
          TextField("Maximum Size (MiB, optional)", text: $maxSizeMBText)
        }

        Section("Torrent Options") {
          TextField("Download Directory (optional)", text: $downloadDir)
          TextField("Labels (comma-separated, optional)", text: $labelsText)
          Toggle("Add Paused", isOn: $addPaused)
        }

        if let validationMessage {
          Section {
            Text(validationMessage)
              .foregroundStyle(.red)
              .font(.caption)
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack {
        Button("Cancel") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Spacer()

        Button("Save Rule") {
          guard let minBytes = parseOptionalMiB(minSizeMBText),
            let maxBytes = parseOptionalMiB(maxSizeMBText)
          else {
            validationMessage = L10n.string("Enter valid non-negative integer MiB size bounds.")
            return
          }
          let labels =
            labelsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
          let rule = RSSFilterRule(
            id: existingID ?? UUID(),
            name: name,
            isEnabled: isEnabled,
            matchMode: matchMode,
            includePattern: includePattern,
            excludePattern: excludePattern,
            caseSensitive: caseSensitive,
            minSizeBytes: minBytes,
            maxSizeBytes: maxBytes,
            downloadDir: downloadDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              ? nil : downloadDir,
            labels: labels,
            addPaused: addPaused
          )
          if let error = RSSRuleEngine.validateRule(rule) {
            validationMessage = error.errorDescription
            return
          }
          if let errorMessage = onSave(rule) {
            validationMessage = errorMessage
          } else {
            dismiss()
          }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
      .padding(14)
    }
    .frame(width: 480, height: 520)
  }

  private func parseOptionalMiB(_ text: String) -> Int64?? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return .some(nil)
    }
    guard let mib = Int64(trimmed), mib >= 0 else {
      return nil
    }
    let (bytes, overflow) = mib.multipliedReportingOverflow(by: 1024 * 1024)
    return overflow ? nil : .some(bytes)
  }
}
