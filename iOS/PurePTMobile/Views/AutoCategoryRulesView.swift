import PurePTCore
import SwiftUI

/// Lists and manages automatic category, label, and preset rules (Pro feature).
struct AutoCategoryRulesView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let model: MobileShellModel

  @State private var editingRule: RuleEditorTarget?
  @State private var errorMessage: String?

  private enum RuleEditorTarget: Identifiable {
    case create
    case edit(MobileAutoCategoryRule)

    var id: String {
      switch self {
      case .create: return "create"
      case .edit(let rule): return rule.id.uuidString
      }
    }
  }

  var body: some View {
    NavigationStack {
      List {
        if let errorMessage {
          Section {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }
        }

        Section {
          if model.autoCategoryRules.isEmpty {
            Text(
              L10n.string(
                "No automatic rules configured yet. Create rules to preview categories, labels, "
                  + "and directory presets before adding transfers."
              )
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
          } else {
            ForEach(model.autoCategoryRules) { rule in
              ruleRow(rule)
            }
            .onMove { source, destination in
              do {
                try model.moveAutoCategoryRules(fromOffsets: source, toOffset: destination)
                errorMessage = nil
              } catch {
                errorMessage =
                  (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
              }
            }
            .onDelete { offsets in
              let targetIDs = Set(
                offsets.compactMap { index -> UUID? in
                  model.autoCategoryRules.indices.contains(index)
                    ? model.autoCategoryRules[index].id : nil
                }
              )
              guard !targetIDs.isEmpty else { return }
              do {
                try model.deleteAutoCategoryRules(ids: targetIDs)
                errorMessage = nil
              } catch {
                errorMessage =
                  (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
              }
            }
          }
        } header: {
          Text(L10n.string("Rules (Sorted by Priority)"))
        } footer: {
          Text(
            L10n.string(
              "Rules match tracker hosts and filename keywords deterministically. Reordering "
                + "updates priorities to 10, 20, 30... On backends without categories (such as "
                + "Transmission), fallback labels are applied instead."
            )
          )
        }
      }
      .navigationTitle(L10n.string("Auto Category & Label Rules"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Done")) {
            dismiss()
          }
        }
        ToolbarItem(placement: .primaryAction) {
          HStack(spacing: 12) {
            if !model.autoCategoryRules.isEmpty {
              EditButton()
            }
            Button {
              editingRule = .create
            } label: {
              Image(systemName: "plus")
            }
            .accessibilityLabel(L10n.string("Add Rule"))
          }
        }
      }
      .sheet(item: $editingRule) { target in
        switch target {
        case .create:
          AutoCategoryRuleEditorSheet(
            existingRule: nil,
            servers: model.savedServers,
            onSave: saveRule
          )
        case .edit(let rule):
          AutoCategoryRuleEditorSheet(
            existingRule: rule,
            servers: model.savedServers,
            onSave: saveRule
          )
        }
      }
    }
  }

  private func ruleRow(_ rule: MobileAutoCategoryRule) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button {
          editingRule = .edit(rule)
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(rule.name)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(rule.isEnabled ? .primary : .secondary)
            Text(ruleSummary(rule))
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }
        }
        .buttonStyle(.plain)
        Spacer()
        Toggle(
          L10n.string("Enabled"),
          isOn: Binding(
            get: { rule.isEnabled },
            set: { enabled in
              do {
                try model.setAutoCategoryRuleEnabled(id: rule.id, enabled: enabled)
                errorMessage = nil
              } catch {
                errorMessage =
                  (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
              }
            }
          )
        )
        .labelsHidden()
      }
    }
    .padding(.vertical, 2)
  }

  private func ruleSummary(_ rule: MobileAutoCategoryRule) -> String {
    var parts: [String] = []
    if let host = rule.trackerHost {
      let pattern = rule.trackerMatchKind == .domainSuffix ? "*.\(host)" : host
      parts.append(pattern)
    }
    if !rule.nameKeywords.isEmpty {
      parts.append(rule.nameKeywords.joined(separator: ", "))
    }
    if let category = rule.category {
      parts.append(L10n.format("Cat: %@", category))
    }
    if !rule.labels.isEmpty {
      parts.append(L10n.format("Labels: %@", rule.labels.joined(separator: ", ")))
    }
    if let preset = rule.directoryPreset {
      parts.append(SensitiveTextRedactor.redactSensitiveText(preset))
    }
    return parts.joined(separator: " · ")
  }

  private func saveRule(_ rule: MobileAutoCategoryRule) -> String? {
    do {
      try model.upsertAutoCategoryRule(rule)
      errorMessage = nil
      return nil
    } catch {
      return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }
}

private struct AutoCategoryRuleEditorSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let existingRule: MobileAutoCategoryRule?
  let servers: [SavedServerState]
  let onSave: (MobileAutoCategoryRule) -> String?

  @State private var name: String
  @State private var isEnabled: Bool
  @State private var priorityText: String
  @State private var selectedServerID: UUID?
  @State private var trackerHost: String
  @State private var trackerMatchKind: TrackerHostMatchKind
  @State private var keywordsText: String
  @State private var keywordMatchMode: MobileAutoRuleKeywordMatchMode
  @State private var category: String
  @State private var labelsText: String
  @State private var fallbackLabel: String
  @State private var directoryPreset: String
  @State private var validationError: String?

  init(
    existingRule: MobileAutoCategoryRule?,
    servers: [SavedServerState],
    onSave: @escaping (MobileAutoCategoryRule) -> String?
  ) {
    self.existingRule = existingRule
    self.servers = servers
    self.onSave = onSave
    self._name = State(initialValue: existingRule?.name ?? "")
    self._isEnabled = State(initialValue: existingRule?.isEnabled ?? true)
    self._priorityText = State(initialValue: String(existingRule?.priority ?? 100))
    self._selectedServerID = State(initialValue: existingRule?.serverID)
    self._trackerHost = State(initialValue: existingRule?.trackerHost ?? "")
    self._trackerMatchKind = State(initialValue: existingRule?.trackerMatchKind ?? .exact)
    self._keywordsText = State(
      initialValue: existingRule?.nameKeywords.joined(separator: ", ") ?? "")
    self._keywordMatchMode = State(initialValue: existingRule?.keywordMatchMode ?? .any)
    self._category = State(initialValue: existingRule?.category ?? "")
    self._labelsText = State(initialValue: existingRule?.labels.joined(separator: ", ") ?? "")
    self._fallbackLabel = State(
      initialValue: existingRule?.fallbackLabelWhenCategoryUnsupported ?? ""
    )
    self._directoryPreset = State(initialValue: existingRule?.directoryPreset ?? "")
  }

  private var availablePresetsForScope: [String] {
    if let selectedServerID,
      let server = servers.first(where: { $0.id == selectedServerID })
    {
      return server.profile.downloadDirPresets
    }
    var seen = Set<String>()
    var combined: [String] = []
    for server in servers {
      for preset in server.profile.downloadDirPresets where seen.insert(preset).inserted {
        combined.append(preset)
      }
    }
    return combined
  }

  var body: some View {
    NavigationStack {
      Form {
        if let validationError {
          Section {
            Label(validationError, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
              .fixedSize(horizontal: false, vertical: true)
          }
        }

        Section(L10n.string("Rule Details")) {
          TextField(L10n.string("Rule Name"), text: $name)
          Toggle(L10n.string("Enabled"), isOn: $isEnabled)
          HStack {
            Text(L10n.string("Priority (Lower Wins)"))
            Spacer()
            TextField("100", text: $priorityText)
              .keyboardType(.numberPad)
              .multilineTextAlignment(.trailing)
              .frame(width: 80)
          }
          Picker(L10n.string("Server Scope"), selection: $selectedServerID) {
            Text(L10n.string("All Servers")).tag(UUID?.none)
            ForEach(servers) { server in
              Text("\(server.redactedName) (\(server.profile.engine.shortBadge))")
                .tag(Optional(server.id))
            }
          }
        }

        Section(L10n.string("Match Criteria")) {
          TextField(L10n.string("Tracker Host (Optional)"), text: $trackerHost)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          Picker(L10n.string("Host Matching"), selection: $trackerMatchKind) {
            ForEach(TrackerHostMatchKind.allCases) { kind in
              Text(kind.shortLabel).tag(kind)
            }
          }
          TextField(L10n.string("Keywords (comma-separated)"), text: $keywordsText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          Picker(L10n.string("Keyword Mode"), selection: $keywordMatchMode) {
            ForEach(MobileAutoRuleKeywordMatchMode.allCases) { mode in
              Text(mode.displayLabel).tag(mode)
            }
          }
        }

        Section(L10n.string("Actions")) {
          TextField(L10n.string("Category (qBittorrent)"), text: $category)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField(L10n.string("Labels (comma-separated)"), text: $labelsText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField(L10n.string("Fallback Label (Transmission)"), text: $fallbackLabel)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField(L10n.string("Directory Preset (Optional)"), text: $directoryPreset)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())

          if !availablePresetsForScope.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 8) {
                ForEach(availablePresetsForScope, id: \.self) { preset in
                  Button(SensitiveTextRedactor.redactSensitiveText(preset)) {
                    directoryPreset = preset
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.mini)
                }
              }
            }
          }
        }
      }
      .navigationTitle(
        existingRule == nil ? L10n.string("New Rule") : L10n.string("Edit Rule")
      )
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) {
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.string("Save")) {
            save()
          }
        }
      }
    }
  }

  private func save() {
    let trimmedPriority = priorityText.trimmingCharacters(in: .whitespacesAndNewlines)
    let priority = Int(trimmedPriority) ?? 100
    let keywords =
      keywordsText
      .split(separator: ",")
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let labels =
      labelsText
      .split(separator: ",")
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    let rule = MobileAutoCategoryRule(
      id: existingRule?.id ?? UUID(),
      name: name,
      isEnabled: isEnabled,
      priority: priority,
      serverID: selectedServerID,
      trackerHost: trackerHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : trackerHost,
      trackerMatchKind: trackerMatchKind,
      nameKeywords: keywords,
      keywordMatchMode: keywordMatchMode,
      category: category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : category,
      labels: labels,
      fallbackLabelWhenCategoryUnsupported:
        fallbackLabel
        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : fallbackLabel,
      directoryPreset: directoryPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : directoryPreset
    )

    if let error = onSave(rule) {
      validationError = error
    } else {
      dismiss()
    }
  }
}
