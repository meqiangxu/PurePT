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
    .frame(width: 660, height: 520)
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
  @Environment(AppState.self) private var appState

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
