import SwiftUI

struct GlobalBandwidthPopover: View {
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
  @Environment(\.openSettings) private var openSettings
  @Environment(\.dismiss) private var dismiss

  @State private var speedLimitDownEnabled: Bool = false
  @State private var speedLimitDownText: String = "0"
  @State private var speedLimitUpEnabled: Bool = false
  @State private var speedLimitUpText: String = "0"
  @State private var altSpeedDownText: String = "50"
  @State private var altSpeedUpText: String = "50"
  @State private var altSpeedTimeEnabled: Bool = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      headerRow

      if let config = appState.sessionConfig {
        turtleModeBanner(for: config)
        Divider()
        globalSpeedLimitsSection
        Divider()
        turtleModeCapsSection
        Divider()
        scheduleSummaryRow(for: config)
        applyButtonRow
      } else {
        disconnectedNotice
      }
    }
    .padding(14)
    .frame(width: 315)
    .task(id: syncKey) {
      if let config = appState.sessionConfig {
        syncDrafts(from: config)
      }
    }
  }

  private var headerRow: some View {
    HStack(spacing: 6) {
      Image(systemName: appState.isTurtleModeEnabled ? "tortoise.fill" : "speedometer")
        .foregroundStyle(appState.isTurtleModeEnabled ? .teal : .accentColor)
      Text("Bandwidth & Turtle Mode")
        .font(.headline)
      Spacer()
      if appState.isTurtleModeEnabled {
        Text("Active")
          .font(.caption2.weight(.semibold))
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Capsule().fill(Color.teal.opacity(0.16)))
          .foregroundStyle(.teal)
      }
    }
  }

  private func turtleModeBanner(for config: SessionConfig) -> some View {
    let downCap = Formatters.speedLimitKBps(config.altSpeedDown)
    let upCap = Formatters.speedLimitKBps(config.altSpeedUp)
    let isEnabled = appState.isTurtleModeEnabled
    let fillColor: Color = isEnabled ? Color.teal.opacity(0.12) : Color.primary.opacity(0.05)
    let borderColor: Color = isEnabled ? Color.teal.opacity(0.35) : Color.clear

    return HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Turtle Mode (Alt-Speed)")
          .font(.callout.weight(.semibold))
        Text(L10n.format("Caps speeds to ↓ %@ · ↑ %@", downCap, upCap))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      Spacer()

      Toggle("Turtle Mode", isOn: turtleModeToggleBinding)
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(appState.isUpdatingGlobalBandwidth)
        .accessibilityLabel(L10n.string("Turtle Mode"))
        .accessibilityValue(isEnabled ? L10n.string("Enabled") : L10n.string("Disabled"))
    }
    .padding(9)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(fillColor)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(borderColor, lineWidth: 0.75)
    )
  }

  private var turtleModeToggleBinding: Binding<Bool> {
    Binding(
      get: { appState.isTurtleModeEnabled },
      set: { enabled in
        Task { await appState.setTurtleModeEnabled(enabled) }
      }
    )
  }

  private var globalSpeedLimitsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Global Speed Limits (KB/s)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      limitFieldRow(
        title: "Download",
        symbol: "arrow.down",
        tint: .blue,
        isEnabled: $speedLimitDownEnabled,
        text: $speedLimitDownText
      )

      limitFieldRow(
        title: "Upload",
        symbol: "arrow.up",
        tint: .green,
        isEnabled: $speedLimitUpEnabled,
        text: $speedLimitUpText
      )
    }
  }

  private var turtleModeCapsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Turtle Mode Caps (KB/s)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      HStack(spacing: 8) {
        HStack(spacing: 4) {
          Image(systemName: "arrow.down")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(.blue)
            .accessibilityHidden(true)
          TextField("KB/s", text: $altSpeedDownText)
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospacedDigit())
            .frame(width: 68)
            .accessibilityLabel(L10n.string("Alternative download limit (KB/s)"))
        }

        HStack(spacing: 4) {
          Image(systemName: "arrow.up")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(.green)
            .accessibilityHidden(true)
          TextField("KB/s", text: $altSpeedUpText)
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospacedDigit())
            .frame(width: 68)
            .accessibilityLabel(L10n.string("Alternative upload limit (KB/s)"))
        }

        Text("KB/s")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func scheduleSummaryRow(for config: SessionConfig) -> some View {
    let beginText = Formatters.minutesOfDay(config.altSpeedTimeBegin)
    let endText = Formatters.minutesOfDay(config.altSpeedTimeEnd)
    let daysText = config.altSpeedScheduleDays.summaryLabel

    return HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Toggle("Scheduled Turtle Mode", isOn: $altSpeedTimeEnabled)
          .font(.caption.weight(.medium))
        Text("\(beginText) – \(endText) · \(daysText)")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      Spacer()

      Button("Schedule...") {
        appState.selectedSettingsTab = .bandwidth
        dismiss()
        openSettings()
      }
      .buttonStyle(.bordered)
      .controlSize(.mini)
    }
  }

  private var applyButtonRow: some View {
    HStack(spacing: 8) {
      Spacer()
      Button("Apply Limits") {
        Task { await applyChanges() }
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
      .disabled(!isInputValid || appState.isUpdatingGlobalBandwidth)
    }
  }

  private var disconnectedNotice: some View {
    Text("Connect to a Transmission daemon to configure global speed limits and Turtle Mode.")
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func limitFieldRow(
    title: String,
    symbol: String,
    tint: Color,
    isEnabled: Binding<Bool>,
    text: Binding<String>
  ) -> some View {
    HStack(spacing: 6) {
      Toggle(isOn: isEnabled) {
        HStack(spacing: 4) {
          Image(systemName: symbol)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(tint)
          Text(L10n.string(title))
            .font(.caption)
        }
      }
      .toggleStyle(.checkbox)

      Spacer()

      TextField("KB/s", text: text)
        .textFieldStyle(.roundedBorder)
        .font(.caption.monospacedDigit())
        .frame(width: 78)
        .disabled(!isEnabled.wrappedValue)

      Text("KB/s")
        .font(.caption2)
        .foregroundStyle(.secondary)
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
    guard parseNonNegativeInt(altSpeedDownText) != nil,
      parseNonNegativeInt(altSpeedUpText) != nil
    else {
      return false
    }
    if speedLimitDownEnabled && parseNonNegativeInt(speedLimitDownText) == nil {
      return false
    }
    if speedLimitUpEnabled && parseNonNegativeInt(speedLimitUpText) == nil {
      return false
    }
    return true
  }

  private func syncDrafts(from config: SessionConfig) {
    speedLimitDownEnabled = config.speedLimitDownEnabled
    speedLimitDownText = "\(config.speedLimitDown)"
    speedLimitUpEnabled = config.speedLimitUpEnabled
    speedLimitUpText = "\(config.speedLimitUp)"
    altSpeedDownText = "\(config.altSpeedDown)"
    altSpeedUpText = "\(config.altSpeedUp)"
    altSpeedTimeEnabled = config.altSpeedTimeEnabled
  }

  private func applyChanges() async {
    guard let config = appState.sessionConfig,
      let altDown = parseNonNegativeInt(altSpeedDownText),
      let altUp = parseNonNegativeInt(altSpeedUpText)
    else {
      return
    }
    let downLimit = parseNonNegativeInt(speedLimitDownText) ?? config.speedLimitDown
    let upLimit = parseNonNegativeInt(speedLimitUpText) ?? config.speedLimitUp

    let update = SessionUpdate(
      speedLimitDownEnabled: speedLimitDownEnabled,
      speedLimitDown: downLimit,
      speedLimitUpEnabled: speedLimitUpEnabled,
      speedLimitUp: upLimit,
      altSpeedDown: altDown,
      altSpeedUp: altUp,
      altSpeedTimeEnabled: altSpeedTimeEnabled
    )
    let saved = await appState.updateGlobalBandwidth(update)
    if saved {
      dismiss()
    }
  }

  private func parseNonNegativeInt(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), value >= 0 else { return nil }
    return value
  }
}
