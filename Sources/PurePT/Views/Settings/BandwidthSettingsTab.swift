import AppKit
import PurePTCore
import SwiftUI

struct BandwidthSettingsDraft: Equatable, Sendable {
  var speedLimitDownEnabled: Bool
  var speedLimitDownText: String
  var speedLimitUpEnabled: Bool
  var speedLimitUpText: String
  var altSpeedEnabled: Bool
  var altSpeedDownText: String
  var altSpeedUpText: String
  var altSpeedTimeEnabled: Bool
  var beginHour: Int
  var beginMinute: Int
  var endHour: Int
  var endMinute: Int
  var scheduleDays: AltSpeedScheduleDays

  init(
    speedLimitDownEnabled: Bool,
    speedLimitDownText: String,
    speedLimitUpEnabled: Bool,
    speedLimitUpText: String,
    altSpeedEnabled: Bool,
    altSpeedDownText: String,
    altSpeedUpText: String,
    altSpeedTimeEnabled: Bool,
    beginHour: Int,
    beginMinute: Int,
    endHour: Int,
    endMinute: Int,
    scheduleDays: AltSpeedScheduleDays
  ) {
    self.speedLimitDownEnabled = speedLimitDownEnabled
    self.speedLimitDownText = speedLimitDownText
    self.speedLimitUpEnabled = speedLimitUpEnabled
    self.speedLimitUpText = speedLimitUpText
    self.altSpeedEnabled = altSpeedEnabled
    self.altSpeedDownText = altSpeedDownText
    self.altSpeedUpText = altSpeedUpText
    self.altSpeedTimeEnabled = altSpeedTimeEnabled
    self.beginHour = beginHour
    self.beginMinute = beginMinute
    self.endHour = endHour
    self.endMinute = endMinute
    self.scheduleDays = scheduleDays
  }

  init(from config: SessionConfig) {
    self.speedLimitDownEnabled = config.speedLimitDownEnabled
    self.speedLimitDownText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitDown)
    self.speedLimitUpEnabled = config.speedLimitUpEnabled
    self.speedLimitUpText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitUp)
    self.altSpeedEnabled = config.altSpeedEnabled
    self.altSpeedDownText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedDown)
    self.altSpeedUpText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedUp)
    self.altSpeedTimeEnabled = config.altSpeedTimeEnabled
    self.beginHour = config.altSpeedTimeBegin / 60
    self.beginMinute = config.altSpeedTimeBegin % 60
    self.endHour = config.altSpeedTimeEnd / 60
    self.endMinute = config.altSpeedTimeEnd % 60
    self.scheduleDays = config.altSpeedScheduleDays
  }
}

enum BandwidthSettingsDraftPolicy {
  static func hasUnsavedChanges(draft: BandwidthSettingsDraft, config: SessionConfig?) -> Bool {
    guard let config else { return false }
    return draft != BandwidthSettingsDraft(from: config)
  }

  static func shouldResync(
    lastSyncedProfileID: UUID?,
    currentProfileID: UUID,
    draft: BandwidthSettingsDraft,
    lastSyncedDraft: BandwidthSettingsDraft?
  ) -> Bool {
    guard let lastSyncedProfileID, let lastSyncedDraft else { return true }
    if lastSyncedProfileID != currentProfileID { return true }
    return draft == lastSyncedDraft
  }
}

struct BandwidthSettingsTab: View {
  private struct ConfigSyncKey: Equatable {
    let profileID: UUID
    let speedLimitDownEnabled: Bool
    let speedLimitDown: Int
    let speedLimitUpEnabled: Bool
    let speedLimitUp: Int
    let altSpeedEnabled: Bool
    let altSpeedDown: Int
    let altSpeedUp: Int
    let altSpeedTimeEnabled: Bool
    let altSpeedTimeBegin: Int
    let altSpeedTimeEnd: Int
    let altSpeedTimeDay: Int
  }

  @Environment(AppState.self) private var appState

  var onDirtyStateChanged: ((SettingsTabDirtyRegistration) -> Void)? = nil

  @State private var lastSyncedProfileID: UUID?
  @State private var lastSyncedDraft: BandwidthSettingsDraft?
  @State private var speedLimitDownEnabled: Bool = false
  @State private var speedLimitDownText: String = ""
  @State private var speedLimitUpEnabled: Bool = false
  @State private var speedLimitUpText: String = ""
  @State private var altSpeedEnabled: Bool = false
  @State private var altSpeedDownText: String = "50"
  @State private var altSpeedUpText: String = "50"
  @State private var altSpeedTimeEnabled: Bool = false
  @State private var beginHour: Int = 9
  @State private var beginMinute: Int = 0
  @State private var endHour: Int = 17
  @State private var endMinute: Int = 0
  @State private var scheduleDays: AltSpeedScheduleDays = .everyDay

  private let minuteSteps: [Int] = [0, 15, 30, 45]

  var body: some View {
    Form {
      if let config = appState.sessionConfig {
        globalSpeedLimitsSection
        turtleModeSection
        scheduledTurtleModeSection
        applyActionsSection(for: config)
      } else {
        disconnectedSection
      }
    }
    .formStyle(.grouped)
    .onAppear {
      notifyDirtyState()
    }
    .onChange(of: currentDraft) { _, _ in
      notifyDirtyState()
    }
    .onChange(of: appState.sessionConfig) { _, _ in
      notifyDirtyState()
    }
    .task(id: syncKey) {
      if let config = appState.sessionConfig {
        let profileID = appState.selectedProfileID
        if BandwidthSettingsDraftPolicy.shouldResync(
          lastSyncedProfileID: lastSyncedProfileID,
          currentProfileID: profileID,
          draft: currentDraft,
          lastSyncedDraft: lastSyncedDraft
        ) {
          syncDrafts(from: config)
          lastSyncedProfileID = profileID
        }
      } else {
        lastSyncedProfileID = nil
        lastSyncedDraft = nil
      }
      notifyDirtyState()
    }
  }

  private var globalSpeedLimitsSection: some View {
    Section(L10n.format("Global Speed Limits (%@)", appState.selectedProfile.name)) {
      speedLimitToggleRow(
        title: "Limit global download speed",
        isOn: $speedLimitDownEnabled,
        text: $speedLimitDownText
      )
      if speedLimitDownEnabled
        && GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitDownText) == nil
      {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
      speedLimitToggleRow(
        title: "Limit global upload speed",
        isOn: $speedLimitUpEnabled,
        text: $speedLimitUpText
      )
      if speedLimitUpEnabled
        && GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitUpText) == nil
      {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
    }
  }

  private var turtleModeSection: some View {
    let description = L10n.string(
      "Temporarily cap global speeds during calls or gaming without pausing active seeding."
    )
    return Section("Turtle Mode (Alternative Speed Limits)") {
      Toggle(isOn: $altSpeedEnabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Enable Turtle Mode now")
            .font(.headline)
          Text(description)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      speedLimitFieldRow(title: "Alternative download limit", text: $altSpeedDownText)
      if GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedDownText) == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
      speedLimitFieldRow(title: "Alternative upload limit", text: $altSpeedUpText)
      if GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedUpText) == nil {
        Text("Enter at least 1 KB/s (0 KB/s would stall transfers).")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
    }
  }

  private var scheduledTurtleModeSection: some View {
    Section("Scheduled Turtle Mode") {
      Toggle("Automatically switch Turtle Mode on a schedule", isOn: $altSpeedTimeEnabled)

      if altSpeedTimeEnabled {
        scheduleTimeWindowRow
        scheduleDaysPicker
      }
    }
  }

  private var scheduleTimeWindowRow: some View {
    HStack(spacing: 12) {
      Text("From")
        .frame(width: 44, alignment: .leading)
      timePickerRow(hour: $beginHour, minute: $beginMinute)
      Spacer()
      Text("To")
        .frame(width: 24, alignment: .leading)
      timePickerRow(hour: $endHour, minute: $endMinute)
    }
  }

  @ViewBuilder
  private var scheduleDaysPicker: some View {
    if appState.backendCapabilities.supportsArbitraryTurtleScheduleDays {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Active Days")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Button("Every Day") { scheduleDays = .everyDay }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          Button("Weekdays") { scheduleDays = .weekdays }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          Button("Weekends") { scheduleDays = .weekends }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }

        HStack(spacing: 6) {
          ForEach(AltSpeedScheduleDays.orderedDays, id: \.shortName) { entry in
            scheduleDayButton(day: entry.day, shortName: entry.shortName)
          }
        }

        if scheduleDays.masked.isEmpty {
          Text("Select at least one day for scheduled Turtle Mode to activate.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }
    } else {
      Picker(
        "Active Days",
        selection: Binding(
          get: { TurtleSchedulePreset.nearest(for: scheduleDays) },
          set: { scheduleDays = $0.scheduleDays }
        )
      ) {
        ForEach(TurtleSchedulePreset.allCases) { preset in
          Text(L10n.string(preset.localizationKey)).tag(preset)
        }
      }
    }
  }

  private func scheduleDayButton(day: AltSpeedScheduleDays, shortName: String) -> some View {
    let selected = scheduleDays.contains(day)
    let fillColor: Color = selected ? Color.teal.opacity(0.18) : Color.primary.opacity(0.06)
    let borderColor: Color = selected ? Color.teal.opacity(0.5) : Color.clear
    let labelColor: Color = selected ? Color.teal : Color.secondary

    return Button {
      if selected {
        scheduleDays.remove(day)
      } else {
        scheduleDays.insert(day)
      }
    } label: {
      Text(L10n.string(shortName))
        .font(.caption.weight(.semibold))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(fillColor)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(borderColor, lineWidth: 0.75)
        )
        .foregroundStyle(labelColor)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(L10n.string(shortName))
    .accessibilityValue(selected ? L10n.string("Selected") : L10n.string("Unselected"))
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func applyActionsSection(for config: SessionConfig) -> some View {
    Section {
      HStack {
        Text(activeCapsSummary(for: config))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)

        if hasUnsavedChanges {
          Text("Unsaved changes")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(.orange.opacity(0.16)))
            .foregroundStyle(.orange)
        }

        Spacer()

        Button("Reset") {
          syncDrafts(from: config)
          lastSyncedProfileID = appState.selectedProfileID
          notifyDirtyState()
        }
        .buttonStyle(.bordered)
        .disabled(!hasUnsavedChanges || appState.isUpdatingGlobalBandwidth)

        Button("Apply Bandwidth Settings") {
          Task { _ = await applyChanges() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!isInputValid || appState.isUpdatingGlobalBandwidth)
      }
    }
  }

  private var disconnectedSection: some View {
    let message = L10n.format(
      "Connect to a %@ daemon to view and configure global speed limits and "
        + "scheduled Turtle Mode.",
      appState.selectedProfile.engine.displayName
    )
    return Section("Bandwidth & Turtle Mode") {
      Text(message)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
  }

  private func speedLimitToggleRow(
    title: String,
    isOn: Binding<Bool>,
    text: Binding<String>
  ) -> some View {
    HStack(spacing: 10) {
      Toggle(L10n.string(title), isOn: isOn)
      Spacer()
      TextField("KB/s", text: text)
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
        .disabled(!isOn.wrappedValue)
      Text("KB/s")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func speedLimitFieldRow(title: String, text: Binding<String>) -> some View {
    HStack(spacing: 10) {
      Text(L10n.string(title))
      Spacer()
      TextField("KB/s", text: text)
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
      Text("KB/s")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func activeCapsSummary(for config: SessionConfig) -> String {
    let downCap =
      config.effectiveDownloadCapKBps.map(Formatters.speedLimitKBps)
      ?? L10n.string("Unlimited")
    let upCap =
      config.effectiveUploadCapKBps.map(Formatters.speedLimitKBps)
      ?? L10n.string("Unlimited")
    return L10n.format("Active caps: ↓ %@ · ↑ %@", downCap, upCap)
  }

  private func timePickerRow(hour: Binding<Int>, minute: Binding<Int>) -> some View {
    let availableMinutes = Array(Set(minuteSteps + [minute.wrappedValue])).sorted()
    return HStack(spacing: 4) {
      Picker("Hour", selection: hour) {
        ForEach(0..<24, id: \.self) { h in
          Text(String(format: "%02d", h)).tag(h)
        }
      }
      .labelsHidden()
      .frame(width: 64)
      .accessibilityLabel(L10n.string("Hour"))

      Text(":")
        .font(.callout.monospacedDigit())
        .accessibilityHidden(true)

      Picker("Minute", selection: minute) {
        ForEach(availableMinutes, id: \.self) { m in
          Text(String(format: "%02d", m)).tag(m)
        }
      }
      .labelsHidden()
      .frame(width: 64)
      .accessibilityLabel(L10n.string("Minute"))
    }
  }

  private var syncKey: ConfigSyncKey? {
    guard let config = appState.sessionConfig else { return nil }
    return ConfigSyncKey(
      profileID: appState.selectedProfileID,
      speedLimitDownEnabled: config.speedLimitDownEnabled,
      speedLimitDown: config.speedLimitDown,
      speedLimitUpEnabled: config.speedLimitUpEnabled,
      speedLimitUp: config.speedLimitUp,
      altSpeedEnabled: config.altSpeedEnabled,
      altSpeedDown: config.altSpeedDown,
      altSpeedUp: config.altSpeedUp,
      altSpeedTimeEnabled: config.altSpeedTimeEnabled,
      altSpeedTimeBegin: config.altSpeedTimeBegin,
      altSpeedTimeEnd: config.altSpeedTimeEnd,
      altSpeedTimeDay: config.altSpeedTimeDay
    )
  }

  private var isInputValid: Bool {
    GlobalBandwidthValidationPolicy.isValid(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDownText: speedLimitDownText,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUpText: speedLimitUpText,
      altSpeedDownText: altSpeedDownText,
      altSpeedUpText: altSpeedUpText,
      altSpeedTimeEnabled: altSpeedTimeEnabled,
      scheduleDays: scheduleDays
    )
  }

  private var currentDraft: BandwidthSettingsDraft {
    BandwidthSettingsDraft(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDownText: speedLimitDownText,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUpText: speedLimitUpText,
      altSpeedEnabled: altSpeedEnabled,
      altSpeedDownText: altSpeedDownText,
      altSpeedUpText: altSpeedUpText,
      altSpeedTimeEnabled: altSpeedTimeEnabled,
      beginHour: beginHour,
      beginMinute: beginMinute,
      endHour: endHour,
      endMinute: endMinute,
      scheduleDays: scheduleDays
    )
  }

  private var hasUnsavedChanges: Bool {
    BandwidthSettingsDraftPolicy.hasUnsavedChanges(
      draft: currentDraft,
      config: appState.sessionConfig
    )
  }

  private func notifyDirtyState() {
    onDirtyStateChanged?(
      SettingsTabDirtyRegistration(
        isDirty: hasUnsavedChanges,
        subjectName: appState.selectedProfile.name,
        commit: { postSaveAction in
          Task {
            if await applyChanges() {
              postSaveAction()
            }
          }
        },
        discard: {
          if let config = appState.sessionConfig {
            syncDrafts(from: config)
            lastSyncedProfileID = appState.selectedProfileID
          }
          notifyDirtyState()
        }
      )
    )
  }

  private func syncDrafts(from config: SessionConfig) {
    speedLimitDownEnabled = config.speedLimitDownEnabled
    speedLimitDownText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitDown)
    speedLimitUpEnabled = config.speedLimitUpEnabled
    speedLimitUpText = GlobalBandwidthValidationPolicy.draftText(for: config.speedLimitUp)
    altSpeedEnabled = config.altSpeedEnabled
    altSpeedDownText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedDown)
    altSpeedUpText = GlobalBandwidthValidationPolicy.draftText(for: config.altSpeedUp)
    altSpeedTimeEnabled = config.altSpeedTimeEnabled
    beginHour = config.altSpeedTimeBegin / 60
    beginMinute = config.altSpeedTimeBegin % 60
    endHour = config.altSpeedTimeEnd / 60
    endMinute = config.altSpeedTimeEnd % 60
    scheduleDays = config.altSpeedScheduleDays
    lastSyncedDraft = BandwidthSettingsDraft(from: config)
  }

  private func applyChanges() async -> Bool {
    guard isInputValid,
      let altDown = GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedDownText),
      let altUp = GlobalBandwidthValidationPolicy.parsePositiveKBps(altSpeedUpText)
    else {
      return false
    }
    let downLimit = GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitDownText)
    let upLimit = GlobalBandwidthValidationPolicy.parsePositiveKBps(speedLimitUpText)
    let beginMinutes = (beginHour * 60) + beginMinute
    let endMinutes = (endHour * 60) + endMinute

    let update = SessionUpdate(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDown: downLimit,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUp: upLimit,
      altSpeedEnabled: altSpeedEnabled,
      altSpeedDown: altDown,
      altSpeedUp: altUp,
      altSpeedTimeEnabled: altSpeedTimeEnabled,
      altSpeedTimeBegin: beginMinutes,
      altSpeedTimeEnd: endMinutes,
      altSpeedTimeDay: scheduleDays.masked.rawValue
    )
    let succeeded = await appState.updateGlobalBandwidth(
      update,
      successMessage: L10n.string("Saved global bandwidth and Turtle Mode settings")
    )
    if succeeded, let config = appState.sessionConfig {
      syncDrafts(from: config)
      lastSyncedProfileID = appState.selectedProfileID
      notifyDirtyState()
    }
    return succeeded
  }
}

// MARK: - PT Safety Tab
