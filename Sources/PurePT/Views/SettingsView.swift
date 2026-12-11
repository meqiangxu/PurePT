import SwiftUI

struct SettingsView: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    TabView {
      ServersSettingsTab()
        .environment(appState)
        .tabItem {
          Label("Servers", systemImage: "server.rack")
        }

      PTSafetySettingsTab()
        .environment(appState)
        .tabItem {
          Label("PT Safety", systemImage: "checkmark.shield")
        }

      GeneralSettingsTab()
        .environment(appState)
        .tabItem {
          Label("General", systemImage: "gearshape")
        }
    }
    .frame(width: 660, height: 580)
  }
}

// MARK: - Servers Tab

private struct ServersSettingsTab: View {
  @Environment(AppState.self) private var appState

  @State private var editingProfileID: UUID?
  @State private var draftProfile: ServerProfile = .defaultLocal
  @State private var newPresetPath: String = ""
  @State private var isTestingConnection = false
  @State private var testStatusMessage: String?
  @State private var testSucceeded: Bool?

  var body: some View {
    HSplitView {
      // Left profile list
      VStack(spacing: 0) {
        List(selection: $editingProfileID) {
          ForEach(appState.profiles) { profile in
            HStack(spacing: 8) {
              Circle()
                .fill(
                  profile.id == appState.selectedProfileID
                    ? Color.accentColor : Color.secondary.opacity(0.3)
                )
                .frame(width: 7, height: 7)
              VStack(alignment: .leading, spacing: 1) {
                Text(profile.name)
                  .font(.system(size: 12.5, weight: .medium))
                Text(profile.displayAddress)
                  .font(.caption2.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
              Spacer()
            }
            .tag(profile.id)
          }
        }
        .listStyle(.inset)

        Divider()

        HStack(spacing: 4) {
          Button {
            let newProfile = ServerProfile(
              name: "Remote Mac mini",
              host: "192.168.1.100",
              port: 9091
            )
            appState.addProfile(newProfile, selectImmediately: false)
            editingProfileID = newProfile.id
            loadDraft(for: newProfile.id)
          } label: {
            Image(systemName: "plus")
          }
          .buttonStyle(.borderless)
          .help("Add Server Profile")

          Button {
            if let id = editingProfileID {
              appState.deleteProfile(id)
              editingProfileID = appState.selectedProfileID
              loadDraft(for: appState.selectedProfileID)
            }
          } label: {
            Image(systemName: "minus")
          }
          .buttonStyle(.borderless)
          .disabled(appState.profiles.count <= 1)
          .help("Delete Selected Server Profile")

          Spacer()
        }
        .padding(8)
      }
      .frame(minWidth: 180, idealWidth: 195, maxWidth: 220)

      // Right profile editor
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          Form {
            Section("Connection") {
              TextField("Profile Name", text: $draftProfile.name)
              HStack {
                TextField("Host", text: $draftProfile.host)
                TextField("Port", value: $draftProfile.port, format: .number.grouping(.never))
                  .frame(width: 85)
              }
              TextField("RPC Path", text: $draftProfile.rpcPath)
              Toggle("Use HTTPS", isOn: $draftProfile.useHTTPS)
            }

            Section("Authentication (Optional)") {
              TextField("Username", text: $draftProfile.username)
              SecureField("Password", text: $draftProfile.password)
            }
          }
          .formStyle(.grouped)
          .scrollDisabled(true)

          // Download directory presets
          VStack(alignment: .leading, spacing: 8) {
            Text("Download Directory Presets")
              .font(.subheadline.weight(.semibold))

            HStack(spacing: 6) {
              TextField("/Volumes/PT/Movies", text: $newPresetPath)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
              Button("Add") {
                let trimmed = newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                if !draftProfile.downloadDirPresets.contains(trimmed) {
                  draftProfile.downloadDirPresets.append(trimmed)
                }
                newPresetPath = ""
              }
              .buttonStyle(.bordered)
              .disabled(newPresetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !draftProfile.downloadDirPresets.isEmpty {
              VStack(spacing: 4) {
                ForEach(draftProfile.downloadDirPresets, id: \.self) { preset in
                  HStack {
                    Text(preset)
                      .font(.system(size: 11.5, design: .monospaced))
                      .lineLimit(1)
                    Spacer()
                    Button {
                      draftProfile.downloadDirPresets.removeAll { $0 == preset }
                    } label: {
                      Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                  }
                  .padding(.horizontal, 8)
                  .padding(.vertical, 5)
                  .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                }
              }
            }
          }
          .padding(.horizontal, 20)

          if let testStatusMessage {
            HStack(spacing: 6) {
              Image(
                systemName: (testSucceeded == true)
                  ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
              )
              .foregroundStyle((testSucceeded == true) ? .green : .red)
              Text(testStatusMessage)
                .font(.caption)
                .foregroundStyle((testSucceeded == true) ? .green : .red)
            }
            .padding(.horizontal, 20)
          }

          HStack(spacing: 8) {
            Button {
              Task { await runConnectionTest() }
            } label: {
              if isTestingConnection {
                ProgressView()
                  .controlSize(.small)
              } else {
                Text("Test Connection")
              }
            }
            .buttonStyle(.bordered)
            .disabled(isTestingConnection)

            Spacer()

            if draftProfile.id != appState.selectedProfileID {
              Button("Save & Connect") {
                appState.updateProfile(draftProfile)
                appState.selectProfile(draftProfile.id)
              }
              .buttonStyle(.bordered)
            }

            Button("Save Changes") {
              appState.updateProfile(draftProfile)
              testSucceeded = true
              testStatusMessage = "Saved \(draftProfile.name)"
            }
            .buttonStyle(.borderedProminent)
          }
          .padding(.horizontal, 20)
          .padding(.bottom, 16)
        }
      }
    }
    .onAppear {
      editingProfileID = appState.selectedProfileID
      loadDraft(for: appState.selectedProfileID)
    }
    .onChange(of: editingProfileID) { _, newID in
      if let newID {
        loadDraft(for: newID)
      }
    }
  }

  private func loadDraft(for id: UUID) {
    if let profile = appState.profiles.first(where: { $0.id == id }) {
      draftProfile = profile
      testStatusMessage = nil
      testSucceeded = nil
    }
  }

  private func runConnectionTest() async {
    isTestingConnection = true
    testStatusMessage = nil
    testSucceeded = nil
    defer { isTestingConnection = false }

    let result = await appState.testConnection(for: draftProfile)
    switch result {
    case .success(let config):
      testSucceeded = true
      let safety =
        config.isPTSafe ? "PT Safe" : "Unsafe: \(config.unsafeProtocols.joined(separator: ", "))"
      testStatusMessage = "Connected · Transmission \(config.version) · \(safety)"
    case .failure(let error):
      testSucceeded = false
      testStatusMessage = error.errorDescription ?? "Connection failed."
    }
  }
}

// MARK: - PT Safety Tab

private struct PTSafetySettingsTab: View {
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
  @State private var overrideHostText: String = ""
  @State private var overrideEnabled: Bool = true
  @State private var overrideHoursChoice: Double = 120
  @State private var overrideRatioChoice: Double = 1.0
  @State private var overrideConditionMode: HitAndRunRule.ConditionMode = .either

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
              "Automatically sends session-set on connect to disable DHT, PEX, and LPD for "
                + "full compliance with NexusPHP, Gazelle, and UNIT3D private trackers."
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
              "Master switch for tracking per-torrent seeding time and warning before pausing "
                + "or removing torrents under default or per-tracker H&R rules."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }

        if appState.hitAndRunPolicy.isEnabled {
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
                "When off, pausing an H&R-protected torrent proceeds immediately with an "
                  + "amber warning toast."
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
          if appState.hitAndRunPolicy.trackerOverrides.isEmpty {
            Text(
              "No tracker overrides yet. Add a tracker host below to enforce stricter hours "
                + "(e.g. 120h / 168h) or exempt a no-H&R tracker."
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
                    .foregroundStyle(item.rule.isEnabled ? .orange : .secondary)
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
              }
            }
          }

          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
              TextField("tracker.example.com", text: $overrideHostText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))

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

            Toggle("Enforce H&R rule for this tracker (uncheck to exempt)", isOn: $overrideEnabled)
              .font(.caption)

            if overrideEnabled {
              HStack(spacing: 10) {
                Picker("Duration", selection: $overrideHoursChoice) {
                  ForEach(hourPresets, id: \.self) { hours in
                    Text(hoursPresetLabel(hours, markDefault: false)).tag(hours)
                  }
                }
                .controlSize(.small)

                Picker("Ratio", selection: $overrideRatioChoice) {
                  ForEach(ratioPresets, id: \.self) { ratio in
                    Text(ratioPresetLabel(ratio, markDefault: false)).tag(ratio)
                  }
                }
                .controlSize(.small)
              }

              if overrideHoursChoice > 0 && overrideRatioChoice > 0 {
                Picker("Condition", selection: $overrideConditionMode) {
                  ForEach(HitAndRunRule.ConditionMode.allCases) { mode in
                    Text(mode.shortLabel).tag(mode)
                  }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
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
              Button(editingOverrideID == nil ? "Add Override" : "Save Override") {
                saveTrackerOverride()
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(TrackerHitAndRunOverride.normalizeHost(overrideHostText).isEmpty)
            }
          }
          .padding(.vertical, 4)
        }
      }

      Section("Live Daemon Status (\(appState.selectedProfile.name))") {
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
                "Warning: \(config.unsafeProtocols.joined(separator: ", ")) currently enabled!",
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
          Text("Connect to a Transmission daemon to inspect live DHT/PEX/LPD settings.")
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
                "Forward TCP/UDP port \(config.peerPort) on your router so private trackers mark "
                  + "your client as Connectable: Yes."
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
            Text("Port check error: \(reason)")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } else {
          Text("Connect to a Transmission daemon to test incoming peer-port reachability.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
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
    editingOverrideID = item.id
    overrideHostText = item.trackerHost
    overrideEnabled = item.rule.isEnabled
    let hours = item.rule.minimumSeedHours ?? 0
    overrideHoursChoice = hourPresets.contains(hours) ? hours : 72
    let ratio = item.rule.targetRatio ?? 0
    overrideRatioChoice =
      ratioPresets.first(where: { abs($0 - ratio) < 0.001 }) ?? 1.0
    overrideConditionMode = item.rule.conditionMode
  }

  private func saveTrackerOverride() {
    let normalized = TrackerHitAndRunOverride.normalizeHost(overrideHostText)
    guard !normalized.isEmpty else { return }
    let rule = HitAndRunRule(
      isEnabled: overrideEnabled,
      minimumSeedHours: overrideEnabled && overrideHoursChoice > 0 ? overrideHoursChoice : nil,
      targetRatio: overrideEnabled && overrideRatioChoice > 0 ? overrideRatioChoice : nil,
      conditionMode: overrideConditionMode
    )
    let override = TrackerHitAndRunOverride(
      id: editingOverrideID ?? UUID(),
      trackerHost: normalized,
      rule: rule
    )
    appState.upsertTrackerOverride(override)
    resetOverrideEditor()
  }

  private func resetOverrideEditor() {
    editingOverrideID = nil
    overrideHostText = ""
    overrideEnabled = true
    overrideHoursChoice = 120
    overrideRatioChoice = 1.0
    overrideConditionMode = .either
  }

  private func hoursPresetLabel(_ hours: Double, markDefault: Bool = true) -> String {
    if hours <= 0 { return "Off" }
    if abs(hours - 72) < 0.001 {
      return markDefault ? "72 hours (Default)" : "72 hours (3d)"
    }
    if abs(hours - 120) < 0.001 { return "120 hours (5d)" }
    if abs(hours - 168) < 0.001 { return "168 hours (7d)" }
    if abs(hours - 336) < 0.001 { return "336 hours (14d)" }
    return "\(formatHoursInput(hours)) hours"
  }

  private func ratioPresetLabel(_ ratio: Double, markDefault: Bool = true) -> String {
    if ratio <= 0 { return "Off" }
    if abs(ratio - 1.0) < 0.001 {
      return markDefault ? "1.00 (Default)" : "1.00"
    }
    return Formatters.ratio(ratio)
  }

  private func formatHoursInput(_ hours: Double) -> String {
    let clamped = min(max(hours, 0), HitAndRunRule.maxSeedHours)
    if clamped.rounded() == clamped {
      return String(format: "%.0f", clamped)
    }
    return String(format: "%.1f", clamped)
  }

  private func parseValidHours(_ text: String) -> Double? {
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

  private func parseValidRatio(_ text: String) -> Double? {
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

  private func protocolRow(title: String, enabled: Bool) -> some View {
    HStack {
      Text(title)
      Spacer()
      Text(enabled ? "Enabled (Risk)" : "Disabled (Safe)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(enabled ? .orange : .green)
    }
  }
}

// MARK: - General Tab

private struct GeneralSettingsTab: View {
  @Environment(AppState.self) private var appState

  private let intervals: [Double] = [1.0, 1.5, 2.0, 3.0, 5.0]

  var body: some View {
    @Bindable var state = appState

    Form {
      Section("Polling & Performance") {
        Picker("Refresh Interval", selection: $state.pollingInterval) {
          ForEach(intervals, id: \.self) { value in
            Text(
              value == 1.5 ? "1.5 seconds (Default)" : "\(String(format: "%.1f", value)) seconds"
            )
            .tag(value)
          }
        }

        Toggle(
          "Pause polling when PurePT is in the background", isOn: $state.pausePollingInBackground)
      }

      Section("Safety") {
        Toggle("Confirm before removing torrents", isOn: $state.confirmBeforeDelete)
      }

      Section("Local Transmission Daemon") {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(appState.localDaemonStatus.summary)
              .font(.callout)
            Text(DaemonManager.installCommand)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
          Spacer()
          Button("Recheck") {
            Task { await appState.checkLocalDaemonStatus() }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
    .formStyle(.grouped)
  }
}
