import AppKit
import PurePTCore
import SwiftUI

struct LoadedOverrideEditorState: Equatable, Sendable {
  let hoursChoice: Double
  let customHoursText: String
  let ratioChoice: Double
  let customRatioText: String
}

enum HitAndRunOverrideEditorPolicy: Sendable {
  static let customSentinel: Double = -1.0

  static func formatHoursInput(_ hours: Double) -> String {
    let clamped = min(max(hours, 0), HitAndRunRule.maxSeedHours)
    if clamped.rounded() == clamped {
      return String(format: "%.0f", clamped)
    }
    return String(format: "%.1f", clamped)
  }

  static func formatRatioInput(_ ratio: Double) -> String {
    let clamped = min(max(ratio, 0), HitAndRunRule.maxTargetRatio)
    if abs((clamped * 100).rounded() - (clamped * 100)) < 0.0001 {
      return String(format: "%.2f", clamped)
    }
    return String(clamped)
  }

  static func parseValidHours(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed),
      value.isFinite,
      value > 0,
      value <= HitAndRunRule.maxSeedHours
    else {
      return nil
    }
    return value
  }

  static func parseValidRatio(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Double(trimmed),
      value.isFinite,
      value > 0,
      value <= HitAndRunRule.maxTargetRatio
    else {
      return nil
    }
    return value
  }

  static func loadChoices(
    from rule: HitAndRunRule,
    hourPresets: [Double],
    ratioPresets: [Double]
  ) -> LoadedOverrideEditorState {
    let hours = rule.minimumSeedHours ?? 0
    let hoursChoice: Double
    let customHoursText: String
    if hours <= 0 {
      hoursChoice = 0
      customHoursText = "72"
    } else if let matchedHours = hourPresets.first(where: { abs($0 - hours) < 0.001 }) {
      hoursChoice = matchedHours
      customHoursText = formatHoursInput(matchedHours)
    } else {
      hoursChoice = customSentinel
      customHoursText = formatHoursInput(hours)
    }

    let ratio = rule.targetRatio ?? 0
    let ratioChoice: Double
    let customRatioText: String
    if ratio <= 0 {
      ratioChoice = 0
      customRatioText = "1.00"
    } else if let matchedRatio = ratioPresets.first(where: { abs($0 - ratio) < 0.001 }) {
      ratioChoice = matchedRatio
      customRatioText = String(format: "%.2f", matchedRatio)
    } else {
      ratioChoice = customSentinel
      customRatioText = formatRatioInput(ratio)
    }

    return LoadedOverrideEditorState(
      hoursChoice: hoursChoice,
      customHoursText: customHoursText,
      ratioChoice: ratioChoice,
      customRatioText: customRatioText
    )
  }

  static func resolvedRule(
    isEnabled: Bool,
    hoursChoice: Double,
    customHoursText: String,
    ratioChoice: Double,
    customRatioText: String,
    conditionMode: HitAndRunRule.ConditionMode
  ) -> HitAndRunRule? {
    guard isEnabled else {
      return HitAndRunRule(
        isEnabled: false,
        minimumSeedHours: nil,
        targetRatio: nil,
        conditionMode: conditionMode
      )
    }

    let resolvedHours: Double?
    if hoursChoice < 0 {
      guard let parsed = parseValidHours(customHoursText) else { return nil }
      resolvedHours = parsed
    } else {
      resolvedHours = hoursChoice > 0 ? hoursChoice : nil
    }

    let resolvedRatio: Double?
    if ratioChoice < 0 {
      guard let parsed = parseValidRatio(customRatioText) else { return nil }
      resolvedRatio = parsed
    } else {
      resolvedRatio = ratioChoice > 0 ? ratioChoice : nil
    }

    guard resolvedHours != nil || resolvedRatio != nil else {
      return nil
    }

    return HitAndRunRule(
      isEnabled: true,
      minimumSeedHours: resolvedHours,
      targetRatio: resolvedRatio,
      conditionMode: conditionMode
    )
  }

  static func canSave(
    hostText: String,
    isEnabled: Bool,
    hoursChoice: Double,
    customHoursText: String,
    ratioChoice: Double,
    customRatioText: String
  ) -> Bool {
    guard !TrackerHitAndRunOverride.normalizeHost(hostText).isEmpty else {
      return false
    }
    return resolvedRule(
      isEnabled: isEnabled,
      hoursChoice: hoursChoice,
      customHoursText: customHoursText,
      ratioChoice: ratioChoice,
      customRatioText: customRatioText,
      conditionMode: .either
    ) != nil
  }
}

struct PTSafetySettingsTab: View {
  private enum CustomRuleField: Hashable {
    case hours
    case ratio
  }

  @Environment(AppState.self) private var appState
  @FocusState private var focusedCustomField: CustomRuleField?

  @State private var customHoursText: String = "72"
  @State private var customRatioText: String = "1.00"
  @State private var isUsingCustomHours: Bool = false
  @State private var isUsingCustomRatio: Bool = false

  @State private var editingOverrideID: UUID?
  @State private var overrideSaveError: String?
  @State private var overrideHostText: String = ""
  @State private var overrideEnabled: Bool = true
  @State private var overrideHoursChoice: Double = 120
  @State private var overrideCustomHoursText: String = "72"
  @State private var overrideRatioChoice: Double = 1.0
  @State private var overrideCustomRatioText: String = "1.00"
  @State private var overrideConditionMode: HitAndRunRule.ConditionMode = .either
  @State private var activeTemplateSheetMode: HitAndRunTemplateSheetMode?

  private let hourPresets: [Double] = [0, 24, 48, 72, 96, 120, 168, 336]
  private let ratioPresets: [Double] = [0, 0.5, 1.0, 1.5, 2.0]

  var body: some View {
    @Bindable var state = appState

    Form {
      Section {
        Toggle(isOn: $state.ptSafeModeEnabled) {
          VStack(alignment: .leading, spacing: 3) {
            Text("PT Safe Mode (Recommended)")
              .font(.headline)
            Text(
              L10n.string(
                "Automatically enforces PT Safe settings on connect to disable DHT, PEX, and LPD "
                  + "for full compliance with NexusPHP, Gazelle, and UNIT3D private trackers."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
      } header: {
        Text("Compliance Protection")
      }

      Section {
        Toggle(isOn: $state.hitAndRunPolicy.isEnabled) {
          VStack(alignment: .leading, spacing: 3) {
            Text("H&R Seeding Guardrails (Recommended)")
              .font(.headline)
            Text(
              L10n.string(
                "Master switch for tracking per-torrent seeding time and warning before pausing "
                  + "or removing torrents under default or per-tracker H&R rules."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }

        if appState.hitAndRunPolicy.isEnabled {
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Architecture Presets")
              Text("Apply standard NexusPHP, UNIT3D, or Gazelle H&R templates.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            let matchingPreset = HitAndRunPreset.matchingPreset(
              for: appState.hitAndRunPolicy.defaultRule
            )
            Menu(matchingPreset?.title ?? L10n.string("Choose Preset...")) {
              ForEach(HitAndRunPreset.builtInPresets) { preset in
                Button {
                  appState.hitAndRunPolicy.defaultRule = preset.rule
                  syncDefaultCustomFields()
                } label: {
                  if preset.matches(appState.hitAndRunPolicy.defaultRule) {
                    Label(preset.title, systemImage: "checkmark")
                  } else {
                    Text(preset.title)
                  }
                }
              }
            }
            .controlSize(.small)
          }

          Picker("Minimum Seeding Duration", selection: defaultHoursSelectionBinding) {
            ForEach(hourPresets, id: \.self) { hours in
              Text(hoursPresetLabel(hours)).tag(hours)
            }
            Text("Custom...").tag(-1.0)
          }

          if isUsingCustomHours {
            HStack(spacing: 8) {
              Text("Custom Hours (max 87,600)")
                .font(.caption)
                .foregroundStyle(.secondary)
              Spacer()
              TextField("Hours", text: $customHoursText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 80)
                .focused($focusedCustomField, equals: .hours)
                .onSubmit { applyCustomDefaultHours() }
              Button("Apply") {
                applyCustomDefaultHours()
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(parseValidHours(customHoursText) == nil)
            }
          }

          Picker("Target Share Ratio", selection: defaultRatioSelectionBinding) {
            ForEach(ratioPresets, id: \.self) { ratio in
              Text(ratioPresetLabel(ratio)).tag(ratio)
            }
            Text("Custom...").tag(-1.0)
          }

          if isUsingCustomRatio {
            HStack(spacing: 8) {
              Text("Custom Ratio (max 10,000)")
                .font(.caption)
                .foregroundStyle(.secondary)
              Spacer()
              TextField("Ratio", text: $customRatioText)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 80)
                .focused($focusedCustomField, equals: .ratio)
                .onSubmit { applyCustomDefaultRatio() }
              Button("Apply") {
                applyCustomDefaultRatio()
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(parseValidRatio(customRatioText) == nil)
            }
          }

          if appState.hitAndRunPolicy.defaultRule.hasBothTargets {
            Picker("Clearance Rule", selection: $state.hitAndRunPolicy.defaultRule.conditionMode) {
              ForEach(HitAndRunRule.ConditionMode.allCases) { mode in
                Text(mode.pickerLabel).tag(mode)
              }
            }
          }

          Toggle(isOn: $state.hitAndRunPolicy.privateTorrentsOnly) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Apply default rule only to private torrents (private=1)")
              Text("Explicit per-tracker host overrides below always apply to matching trackers.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }

          Toggle(isOn: $state.hitAndRunPolicy.confirmBeforePausingProtected) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Confirm before pausing H&R-protected torrents")
              Text(
                L10n.string(
                  "When off, pausing an H&R-protected torrent proceeds immediately with an "
                    + "amber warning toast."
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }

          Toggle(isOn: $state.hitAndRunPolicy.allowExternalPauseOfProtected) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Allow external automation to pause H&R-protected torrents")
              Text(
                L10n.string(
                  "When off, MCP, CLI, and Shortcuts automation always spare H&R-protected "
                    + "torrents even if requested to pause all."
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
        }
      } header: {
        Text("Hit & Run (H&R) Guardrails")
      }

      if appState.hitAndRunPolicy.isEnabled {
        Section("Per-Tracker H&R Overrides") {
          HStack(spacing: 8) {
            Button(L10n.string("Import Template…")) {
              activeTemplateSheetMode = .importTemplate
            }
            .controlSize(.small)

            Button(L10n.string("Export Template…")) {
              activeTemplateSheetMode = .exportTemplate
            }
            .controlSize(.small)
            .disabled(appState.hitAndRunPolicy.trackerOverrides.isEmpty)

            if appState.lastHitAndRunPolicyBackup != nil {
              Spacer()
              Button(L10n.string("Revert Last Import")) {
                appState.revertLastHitAndRunPolicy()
              }
              .controlSize(.small)
            }
          }

          if appState.hitAndRunPolicy.trackerOverrides.isEmpty {
            Text(
              L10n.string(
                "No tracker overrides yet. Add a tracker host below to enforce stricter hours "
                  + "(e.g. 120h / 168h) or exempt a no-H&R tracker."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          } else {
            ForEach(appState.hitAndRunPolicy.trackerOverrides) { item in
              HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                  Text(item.trackerHost)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                  Text(item.rule.summaryLabel)
                    .font(.caption2)
                    .foregroundStyle(item.rule.hasActiveTargets ? .orange : .secondary)
                }

                Spacer()

                Button("Edit") {
                  loadOverrideIntoEditor(item)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button {
                  if editingOverrideID == item.id {
                    resetOverrideEditor()
                  }
                  appState.removeTrackerOverride(id: item.id)
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove tracker override")
                .accessibilityLabel(L10n.format("Remove override for %@", item.trackerHost))
              }
            }
          }

          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
              TextField("tracker.example.com", text: $overrideHostText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .onChange(of: overrideHostText) { _, _ in overrideSaveError = nil }

              if !appState.knownTrackerHosts.isEmpty {
                Menu("Pick Host") {
                  ForEach(appState.knownTrackerHosts, id: \.self) { host in
                    Button(host) {
                      overrideHostText = host
                    }
                  }
                }
                .controlSize(.small)
              }
            }

            if let overrideSaveError {
              Text(overrideSaveError).font(.caption).foregroundStyle(.red)
            }

            Toggle("Enforce H&R rule for this tracker (uncheck to exempt)", isOn: $overrideEnabled)
              .font(.caption)

            if overrideEnabled {
              HStack(spacing: 8) {
                Text("Quick Preset")
                  .font(.caption)
                  .foregroundStyle(.secondary)
                Spacer()
                Menu("Apply Preset") {
                  ForEach(HitAndRunPreset.builtInPresets) { preset in
                    Button(preset.title) {
                      applyPresetToOverrideEditor(preset)
                    }
                  }
                }
                .controlSize(.small)
              }

              HStack(spacing: 10) {
                Picker("Duration", selection: $overrideHoursChoice) {
                  ForEach(hourPresets, id: \.self) { hours in
                    Text(hoursPresetLabel(hours, markDefault: false)).tag(hours)
                  }
                  Text("Custom...").tag(HitAndRunOverrideEditorPolicy.customSentinel)
                }
                .controlSize(.small)

                Picker("Ratio", selection: $overrideRatioChoice) {
                  ForEach(ratioPresets, id: \.self) { ratio in
                    Text(ratioPresetLabel(ratio, markDefault: false)).tag(ratio)
                  }
                  Text("Custom...").tag(HitAndRunOverrideEditorPolicy.customSentinel)
                }
                .controlSize(.small)
              }

              if overrideHoursChoice < 0 {
                VStack(alignment: .leading, spacing: 4) {
                  HStack(spacing: 8) {
                    Text("Custom Hours (max 87,600)")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Hours", text: $overrideCustomHoursText)
                      .textFieldStyle(.roundedBorder)
                      .font(.caption.monospacedDigit())
                      .frame(width: 80)
                  }
                  if HitAndRunOverrideEditorPolicy.parseValidHours(overrideCustomHoursText) == nil {
                    Text("Enter a positive duration up to 87,600 hours.")
                      .font(.caption2)
                      .foregroundStyle(.orange)
                  }
                }
              }

              if overrideRatioChoice < 0 {
                VStack(alignment: .leading, spacing: 4) {
                  HStack(spacing: 8) {
                    Text("Custom Ratio (max 10,000)")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Ratio", text: $overrideCustomRatioText)
                      .textFieldStyle(.roundedBorder)
                      .font(.caption.monospacedDigit())
                      .frame(width: 80)
                  }
                  if HitAndRunOverrideEditorPolicy.parseValidRatio(overrideCustomRatioText) == nil {
                    Text("Enter a positive share ratio up to 10,000.")
                      .font(.caption2)
                      .foregroundStyle(.orange)
                  }
                }
              }

              let previewRule = HitAndRunOverrideEditorPolicy.resolvedRule(
                isEnabled: overrideEnabled,
                hoursChoice: overrideHoursChoice,
                customHoursText: overrideCustomHoursText,
                ratioChoice: overrideRatioChoice,
                customRatioText: overrideCustomRatioText,
                conditionMode: overrideConditionMode
              )
              if previewRule?.hasBothTargets == true {
                Picker("Condition", selection: $overrideConditionMode) {
                  ForEach(HitAndRunRule.ConditionMode.allCases) { mode in
                    Text(mode.shortLabel).tag(mode)
                  }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
              } else if overrideHoursChoice == 0 && overrideRatioChoice == 0 {
                Text(
                  L10n.string(
                    "Set at least a minimum seeding duration or a target share ratio, "
                      + "or uncheck to exempt this tracker."
                  )
                )
                .font(.caption2)
                .foregroundStyle(.orange)
              }
            }

            HStack {
              Spacer()
              if editingOverrideID != nil {
                Button("Cancel") {
                  resetOverrideEditor()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
              Button(
                editingOverrideID == nil
                  ? L10n.string("Add Override") : L10n.string("Save Override")
              ) {
                saveTrackerOverride()
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(
                !HitAndRunOverrideEditorPolicy.canSave(
                  hostText: overrideHostText,
                  isEnabled: overrideEnabled,
                  hoursChoice: overrideHoursChoice,
                  customHoursText: overrideCustomHoursText,
                  ratioChoice: overrideRatioChoice,
                  customRatioText: overrideCustomRatioText
                )
              )
            }
          }
          .padding(.vertical, 4)
        }
      }

      Section(L10n.format("Live Daemon Status (%@)", appState.selectedProfile.name)) {
        if let config = appState.sessionConfig {
          protocolRow(title: "DHT (dht-enabled)", enabled: config.dhtEnabled)
          protocolRow(title: "PEX (pex-enabled)", enabled: config.pexEnabled)
          protocolRow(title: "LPD (lpd-enabled)", enabled: config.lpdEnabled)

          HStack {
            if config.isPTSafe {
              Label(
                "All public peer discovery protocols are disabled.",
                systemImage: "checkmark.shield.fill"
              )
              .font(.caption)
              .foregroundStyle(.green)
            } else {
              Label(
                L10n.format(
                  "Warning: %@ currently enabled!",
                  config.unsafeProtocols.joined(separator: ", ")
                ),
                systemImage: "exclamationmark.shield.fill"
              )
              .font(.caption)
              .foregroundStyle(.orange)
            }

            Spacer()

            Button("Enforce PT Safe Now") {
              Task { await appState.enforcePTSafeModeNow() }
            }
            .buttonStyle(.borderedProminent)
            .tint(config.isPTSafe ? .accentColor : .orange)
            .controlSize(.small)
          }
        } else {
          Text(
            L10n.format(
              "Connect to a %@ daemon to inspect live DHT/PEX/LPD settings.",
              appState.selectedProfile.engine.displayName
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      Section("Peer Port & Connectability") {
        if let config = appState.sessionConfig {
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
              Text("Listening Port (peer-port)")
              Text(
                L10n.format(
                  "Forward TCP/UDP port %lld on your router so private trackers mark your client "
                    + "as Connectable: Yes.",
                  config.peerPort
                )
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }

            Spacer()

            PortStatusBadge(
              reachability: appState.portReachability,
              peerPort: config.peerPort,
              lastTestedAt: appState.lastPortTestedAt
            )

            Button("Test Port") {
              Task { await appState.testPortReachability() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(appState.portReachability.isTesting)
          }

          if case .failed(let reason) = appState.portReachability {
            Text(L10n.format("Port check error: %@", reason))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } else {
          Text(
            L10n.format(
              "Connect to a %@ daemon to test incoming peer-port reachability.",
              appState.selectedProfile.engine.displayName
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
    .sheet(
      isPresented: Binding(
        get: { activeTemplateSheetMode != nil },
        set: { presented in
          if !presented {
            activeTemplateSheetMode = nil
          }
        }
      )
    ) {
      if let mode = activeTemplateSheetMode {
        HitAndRunTemplateSheet(mode: mode)
      }
    }
    .onAppear {
      syncDefaultCustomFields()
    }
    .onChange(of: focusedCustomField) { previousField, _ in
      if previousField == .hours {
        applyCustomDefaultHours()
      } else if previousField == .ratio {
        applyCustomDefaultRatio()
      }
    }
    .onDisappear {
      if isUsingCustomHours {
        applyCustomDefaultHours()
      }
      if isUsingCustomRatio {
        applyCustomDefaultRatio()
      }
    }
  }

  private var defaultHoursSelectionBinding: Binding<Double> {
    Binding(
      get: {
        if isUsingCustomHours { return -1.0 }
        let current = appState.hitAndRunPolicy.defaultRule.minimumSeedHours ?? 0
        return hourPresets.contains(current) ? current : -1.0
      },
      set: { newValue in
        if newValue < 0 {
          isUsingCustomHours = true
          let current = appState.hitAndRunPolicy.defaultRule.minimumSeedHours ?? 72
          customHoursText = formatHoursInput(current)
        } else {
          isUsingCustomHours = false
          appState.hitAndRunPolicy.defaultRule.minimumSeedHours = newValue > 0 ? newValue : nil
        }
      }
    )
  }

  private var defaultRatioSelectionBinding: Binding<Double> {
    Binding(
      get: {
        if isUsingCustomRatio { return -1.0 }
        let current = appState.hitAndRunPolicy.defaultRule.targetRatio ?? 0
        return ratioPresets.contains(where: { abs($0 - current) < 0.001 }) ? current : -1.0
      },
      set: { newValue in
        if newValue < 0 {
          isUsingCustomRatio = true
          let current = appState.hitAndRunPolicy.defaultRule.targetRatio ?? 1.0
          customRatioText = String(format: "%.2f", current)
        } else {
          isUsingCustomRatio = false
          appState.hitAndRunPolicy.defaultRule.targetRatio = newValue > 0 ? newValue : nil
        }
      }
    )
  }

  private func syncDefaultCustomFields() {
    let hours = appState.hitAndRunPolicy.defaultRule.minimumSeedHours ?? 0
    isUsingCustomHours = !hourPresets.contains(hours)
    if hours > 0 {
      customHoursText = formatHoursInput(hours)
    }

    let ratio = appState.hitAndRunPolicy.defaultRule.targetRatio ?? 0
    isUsingCustomRatio = !ratioPresets.contains(where: { abs($0 - ratio) < 0.001 })
    if ratio > 0 {
      customRatioText = String(format: "%.2f", ratio)
    }
  }

  private func applyCustomDefaultHours() {
    guard let value = parseValidHours(customHoursText) else { return }
    appState.hitAndRunPolicy.defaultRule.minimumSeedHours = value
    appState.hitAndRunPolicy.defaultRule.isEnabled = true
    isUsingCustomHours = !hourPresets.contains(value)
  }

  private func applyCustomDefaultRatio() {
    guard let value = parseValidRatio(customRatioText) else { return }
    appState.hitAndRunPolicy.defaultRule.targetRatio = value
    appState.hitAndRunPolicy.defaultRule.isEnabled = true
    isUsingCustomRatio = !ratioPresets.contains(where: { abs($0 - value) < 0.001 })
  }

  private func loadOverrideIntoEditor(_ item: TrackerHitAndRunOverride) {
    let loaded = HitAndRunOverrideEditorPolicy.loadChoices(
      from: item.rule,
      hourPresets: hourPresets,
      ratioPresets: ratioPresets
    )
    editingOverrideID = item.id
    overrideHostText = item.trackerHost
    overrideEnabled = item.rule.isEnabled
    overrideHoursChoice = loaded.hoursChoice
    overrideCustomHoursText = loaded.customHoursText
    overrideRatioChoice = loaded.ratioChoice
    overrideCustomRatioText = loaded.customRatioText
    overrideConditionMode = item.rule.conditionMode
  }

  private func applyPresetToOverrideEditor(_ preset: HitAndRunPreset) {
    let loaded = HitAndRunOverrideEditorPolicy.loadChoices(
      from: preset.rule,
      hourPresets: hourPresets,
      ratioPresets: ratioPresets
    )
    overrideEnabled = true
    overrideHoursChoice = loaded.hoursChoice
    overrideCustomHoursText = loaded.customHoursText
    overrideRatioChoice = loaded.ratioChoice
    overrideCustomRatioText = loaded.customRatioText
    overrideConditionMode = preset.rule.conditionMode
  }

  private func saveTrackerOverride() {
    let normalized = TrackerHitAndRunOverride.normalizeHost(overrideHostText)
    guard !normalized.isEmpty,
      let rule = HitAndRunOverrideEditorPolicy.resolvedRule(
        isEnabled: overrideEnabled,
        hoursChoice: overrideHoursChoice,
        customHoursText: overrideCustomHoursText,
        ratioChoice: overrideRatioChoice,
        customRatioText: overrideCustomRatioText,
        conditionMode: overrideConditionMode
      )
    else { return }
    let override = TrackerHitAndRunOverride(
      id: editingOverrideID ?? UUID(),
      trackerHost: normalized,
      rule: rule
    )
    if appState.upsertTrackerOverride(override) {
      resetOverrideEditor()
    } else {
      overrideSaveError = L10n.string("This host has a linked H&R rule. Edit that rule directly.")
    }
  }

  private func resetOverrideEditor() {
    overrideSaveError = nil
    editingOverrideID = nil
    overrideHostText = ""
    overrideEnabled = true
    overrideHoursChoice = 120
    overrideCustomHoursText = "72"
    overrideRatioChoice = 1.0
    overrideCustomRatioText = "1.00"
    overrideConditionMode = .either
  }

  private func hoursPresetLabel(_ hours: Double, markDefault: Bool = true) -> String {
    if hours <= 0 { return L10n.string("Off") }
    if abs(hours - 72) < 0.001 {
      return markDefault
        ? L10n.string("72 hours (Default)") : L10n.string("72 hours (3d)")
    }
    if abs(hours - 120) < 0.001 { return L10n.string("120 hours (5d)") }
    if abs(hours - 168) < 0.001 { return L10n.string("168 hours (7d)") }
    if abs(hours - 336) < 0.001 { return L10n.string("336 hours (14d)") }
    return L10n.format("%@ hours", formatHoursInput(hours))
  }

  private func ratioPresetLabel(_ ratio: Double, markDefault: Bool = true) -> String {
    if ratio <= 0 { return L10n.string("Off") }
    if abs(ratio - 1.0) < 0.001 {
      return markDefault ? L10n.string("1.00 (Default)") : "1.00"
    }
    return Formatters.ratio(ratio)
  }

  private func formatHoursInput(_ hours: Double) -> String {
    HitAndRunOverrideEditorPolicy.formatHoursInput(hours)
  }

  private func parseValidHours(_ text: String) -> Double? {
    HitAndRunOverrideEditorPolicy.parseValidHours(text)
  }

  private func parseValidRatio(_ text: String) -> Double? {
    HitAndRunOverrideEditorPolicy.parseValidRatio(text)
  }

  private func protocolRow(title: String, enabled: Bool) -> some View {
    HStack {
      Text(L10n.string(title))
      Spacer()
      Text(enabled ? L10n.string("Enabled (Risk)") : L10n.string("Disabled (Safe)"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(enabled ? .orange : .green)
    }
  }
}

// MARK: - General Tab
