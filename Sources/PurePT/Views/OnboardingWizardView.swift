import AppKit
import PurePTCore
import SwiftUI

enum OnboardingFreeSpaceState: Equatable, Sendable {
  case idle
  case checking
  case known(Int64)
  case unknown
}

enum OnboardingWizardPolicy {
  static func freeSpaceState(for result: FreeSpaceResult) -> OnboardingFreeSpaceState {
    result.hasKnownFreeSpace ? .known(result.sizeBytes) : .unknown
  }

  static func downloadDirAfterModeSwitch(toRemote: Bool, localDefaultDir: String?) -> String {
    toRemote ? "" : (localDefaultDir ?? "")
  }

  static func resolvedStep2DownloadDir(
    current: String,
    testedDownloadDir: String?,
    isRemote: Bool,
    localDefaultDir: String?
  ) -> String {
    let trimmedCurrent = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedCurrent.isEmpty {
      return trimmedCurrent
    }
    let trimmedTested = testedDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedTested.isEmpty {
      return trimmedTested
    }
    return isRemote ? "" : (localDefaultDir ?? "")
  }

  static func shouldAutoProbeLocalDaemonOnAppear(
    isLocalMode: Bool,
    initialProfileID: UUID,
    currentSelectedProfileID: UUID,
    localDaemonStatus: DaemonManager.LocalDaemonStatus,
    restoreSafetyHold: RestoreSafetyHoldState
  ) -> Bool {
    guard isLocalMode, initialProfileID == currentSelectedProfileID else { return false }
    guard case .running = localDaemonStatus else { return false }
    return !restoreSafetyHold.isProfileHeld(currentSelectedProfileID)
  }
}

struct OnboardingWizardView: View {
  @Environment(AppState.self) private var appState

  private enum Step: Int, CaseIterable {
    case serverSetup = 1
    case safetyAndFolder = 2

    var title: String {
      switch self {
      case .serverSetup: return L10n.string("Server Setup")
      case .safetyAndFolder: return L10n.string("PT Safety & Save Folder")
      }
    }
  }

  private enum SetupMode: String, CaseIterable, Identifiable {
    case local = "Local Mac Setup"
    case remote = "Remote NAS / Seedbox"

    var id: String { rawValue }
  }

  private struct FreeSpaceProbeKey: Equatable {
    let step: Step
    let trimmedPath: String
    let hasTestedSession: Bool
  }

  private struct Step1ConnectionDraftKey: Equatable {
    let setupMode: SetupMode
    let localPortText: String
    let localUsername: String
    let localPassword: String
    let remoteEngine: EngineKind
    let remoteHost: String
    let remotePortText: String
    let remoteRPCPath: String
    let remoteUseHTTPS: Bool
    let remoteUsername: String
    let remotePassword: String
  }

  @State private var currentStep: Step = .serverSetup
  @State private var setupMode: SetupMode = .local

  @State private var localPortText: String = "9091"
  @State private var localUsername: String = ""
  @State private var localPassword: String = ""
  @State private var hasEditedLocalPassword: Bool = false
  @State private var showLocalAdvanced: Bool = false

  @State private var remoteEngine: EngineKind = .transmission
  @State private var remoteName: String = L10n.string("Remote Seedbox")
  @State private var remoteHost: String = ""
  @State private var remotePortText: String = "9091"
  @State private var remoteRPCPath: String = "/transmission/rpc"
  @State private var remoteUseHTTPS: Bool = false
  @State private var remoteUsername: String = ""
  @State private var remotePassword: String = ""
  @State private var hasEditedRemotePassword: Bool = false

  @State private var isTestingConnection: Bool = false
  @State private var testedSessionConfig: SessionConfig?
  @State private var connectionErrorMessage: String?
  @State private var profileSaveError: String?

  @State private var ptSafeMode: Bool = true
  @State private var downloadDir: String = ""
  @State private var freeSpaceState: OnboardingFreeSpaceState = .idle
  @State private var step2ErrorMessage: String?
  @State private var hasCompletedInitialStep2FreeSpaceProbe: Bool = false
  @State private var launchAtLogin: Bool = false
  @State private var isEnforcingPTSafeMode: Bool = false
  @State private var isFinishing: Bool = false
  @State private var didCopyInstallCommand: Bool = false
  @State private var isRestoreSheetPresented: Bool = false
  @State private var isConnectExistingSheetPresented: Bool = false

  private var step1ConnectionDraftKey: Step1ConnectionDraftKey {
    Step1ConnectionDraftKey(
      setupMode: setupMode,
      localPortText: localPortText,
      localUsername: localUsername,
      localPassword: localPassword,
      remoteEngine: remoteEngine,
      remoteHost: remoteHost,
      remotePortText: remotePortText,
      remoteRPCPath: remoteRPCPath,
      remoteUseHTTPS: remoteUseHTTPS,
      remoteUsername: remoteUsername,
      remotePassword: remotePassword
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      headerView
      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          switch currentStep {
          case .serverSetup:
            step1Content
          case .safetyAndFolder:
            step2Content
          }
        }
        .padding(20)
      }

      Divider()
      footerView
    }
    .frame(width: 580)
    .frame(minHeight: 460, maxHeight: 620)
    .onAppear {
      initializeFromAppState()
    }
    .onChange(of: step1ConnectionDraftKey) { _, _ in
      profileSaveError = nil
      testedSessionConfig = nil
      connectionErrorMessage = nil
      freeSpaceState = .idle
    }
    .sheet(isPresented: $isRestoreSheetPresented) {
      SettingsRestoreSheet(isFromOnboarding: true)
    }
    .sheet(isPresented: $isConnectExistingSheetPresented) {
      ConnectExistingServerSheet()
    }
  }

  // MARK: - Header & Progress

  private var headerView: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        Image(systemName: "shield.checkered")
          .font(.system(size: 26, weight: .semibold))
          .foregroundStyle(.tint)

        VStack(alignment: .leading, spacing: 2) {
          Text("Welcome to PurePT")
            .font(.title3.weight(.semibold))
          Text("Private-tracker-safe BitTorrent client for macOS")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
      }

      HStack(spacing: 10) {
        ForEach(Step.allCases, id: \.rawValue) { step in
          let isActive = currentStep == step
          let isCompleted = currentStep.rawValue > step.rawValue
          HStack(spacing: 6) {
            ZStack {
              Circle()
                .fill(isActive || isCompleted ? Color.accentColor : Color.secondary.opacity(0.2))
                .frame(width: 20, height: 20)
              if isCompleted {
                Image(systemName: "checkmark")
                  .font(.system(size: 10, weight: .bold))
                  .foregroundStyle(.white)
              } else {
                Text("\(step.rawValue)")
                  .font(.caption2.weight(.bold))
                  .foregroundStyle(isActive ? .white : .secondary)
              }
            }
            Text(step.title)
              .font(.caption.weight(isActive ? .semibold : .regular))
              .foregroundStyle(isActive ? .primary : .secondary)
          }
          if step != Step.allCases.last {
            Rectangle()
              .fill(Color.secondary.opacity(0.25))
              .frame(height: 1)
          }
        }
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 16)
    .background(.bar)
  }

  // MARK: - Step 1: Server Setup

  private var step1Content: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Choose how you connect to your daemon:")
        .font(.headline)

      HStack(spacing: 12) {
        modeCard(
          mode: .local,
          icon: "desktopmac",
          title: L10n.string("Local Mac Setup"),
          subtitle: L10n.string("Connect to transmission-daemon running on this Mac (127.0.0.1).")
        )
        modeCard(
          mode: .remote,
          icon: "server.rack",
          title: L10n.string("Remote NAS / Seedbox"),
          subtitle: L10n.string("Connect over LAN, Tailscale, or HTTPS to a remote daemon.")
        )
      }

      if setupMode == .local {
        localSetupSection
      } else {
        remoteSetupSection
      }

      connectionStatusBanner
      if let profileSaveError {
        Label(profileSaveError, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
      }

      HStack(spacing: 8) {
        Button {
          isConnectExistingSheetPresented = true
        } label: {
          Label("Connect to an Existing Server…", systemImage: "server.rack")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button {
          isRestoreSheetPresented = true
        } label: {
          Label("Restore Settings from Backup…", systemImage: "arrow.counterclockwise.circle")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        Spacer()
      }
    }
  }

  private func modeCard(
    mode: SetupMode,
    icon: String,
    title: String,
    subtitle: String
  ) -> some View {
    let isSelected = setupMode == mode
    return Button {
      selectSetupMode(mode)
    } label: {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Image(systemName: icon)
            .font(.title3)
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
          Spacer()
          if isSelected {
            Image(systemName: "checkmark.circle.fill")
              .foregroundStyle(Color.accentColor)
          }
        }
        Text(title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
        Text(subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 10)
          .fill(
            isSelected
              ? Color.accentColor.opacity(0.08)
              : Color(nsColor: .controlBackgroundColor)
          )
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .stroke(
            isSelected ? Color.accentColor : Color.secondary.opacity(0.25),
            lineWidth: isSelected ? 1.5 : 1
          )
      )
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(title)
    .accessibilityValue(subtitle)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private var localSetupSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Local Daemon Status")
          .font(.subheadline.weight(.semibold))
        Spacer()
        localDaemonBadge
      }

      switch appState.localDaemonStatus {
      case .running:
        Text("transmission-daemon is running on this Mac and ready to connect.")
          .font(.caption)
          .foregroundStyle(.secondary)
      case .installedNotRunning:
        HStack(spacing: 10) {
          Text("Installed via Homebrew, currently stopped.")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          Button {
            Task {
              await appState.startLocalDaemonViaBrew()
              if case .running = appState.localDaemonStatus {
                await runConnectionTest()
              }
            }
          } label: {
            if appState.isStartingLocalDaemon {
              ProgressView()
                .controlSize(.small)
            } else {
              Label("Start Local Daemon", systemImage: "play.fill")
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(appState.isStartingLocalDaemon)
        }
      case .notInstalled, .unknown:
        VStack(alignment: .leading, spacing: 8) {
          Text(
            "Install Transmission daemon via Homebrew, or skip and install later:"
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          HStack(spacing: 8) {
            Text(DaemonManager.installCommand)
              .font(.system(size: 11.5, design: .monospaced))
              .textSelection(.enabled)
              .padding(.horizontal, 8)
              .padding(.vertical, 6)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(Color(nsColor: .textBackgroundColor))
              .clipShape(RoundedRectangle(cornerRadius: 6))

            Button(didCopyInstallCommand ? L10n.string("Copied") : L10n.string("Copy")) {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(DaemonManager.installCommand, forType: .string)
              didCopyInstallCommand = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Recheck") {
              Task {
                await appState.checkLocalDaemonStatus()
                if case .running = appState.localDaemonStatus {
                  await runConnectionTest()
                }
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
      }

      DisclosureGroup("Custom Local Port & Credentials", isExpanded: $showLocalAdvanced) {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Port")
              .frame(width: 90, alignment: .leading)
            TextField("9091", text: $localPortText)
              .textFieldStyle(.roundedBorder)
              .frame(width: 100)
          }
          HStack {
            Text("Username")
              .frame(width: 90, alignment: .leading)
            TextField("Optional", text: $localUsername)
              .textFieldStyle(.roundedBorder)
          }
          HStack {
            Text("Password")
              .frame(width: 90, alignment: .leading)
            SecureField(
              "Optional (saved in Keychain)",
              text: Binding(
                get: { localPassword },
                set: {
                  localPassword = $0
                  hasEditedLocalPassword = true
                }
              )
            )
            .textFieldStyle(.roundedBorder)
          }
          if !isCurrentPortValid {
            Text("Port must be a number between 1 and 65535.")
              .font(.caption2)
              .foregroundStyle(.red)
          }
        }
        .padding(.top, 6)
      }
      .font(.caption)

      HStack {
        Spacer()
        Button {
          Task { await runConnectionTest() }
        } label: {
          if isTestingConnection {
            ProgressView()
              .controlSize(.small)
          } else {
            Label("Test Connection", systemImage: "bolt.horizontal")
          }
        }
        .buttonStyle(.bordered)
        .disabled(!canRunStep1Action)
      }
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  private var localDaemonBadge: some View {
    let (label, color): (String, Color) = {
      switch appState.localDaemonStatus {
      case .running: return (L10n.string("Running"), .green)
      case .installedNotRunning: return (L10n.string("Installed (Stopped)"), .orange)
      case .notInstalled: return (L10n.string("Not Installed"), .secondary)
      case .unknown: return (L10n.string("Checking..."), .secondary)
      }
    }()

    return HStack(spacing: 5) {
      Circle()
        .fill(color)
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
      Text(label)
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(L10n.string("Local Daemon Status"))
    .accessibilityValue(label)
  }

  private var remoteSetupSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
        GridRow {
          Text("Engine")
            .font(.caption)
            .foregroundStyle(.secondary)
          Picker(
            "Engine",
            selection: Binding(
              get: { remoteEngine },
              set: { newEngine in
                let draft = ServerProfile(
                  name: remoteName,
                  host: remoteHost,
                  port: ServerProfileDraftPolicy.parsePort(remotePortText)
                    ?? remoteEngine.defaultPort,
                  rpcPath: remoteRPCPath,
                  engine: remoteEngine
                )
                let result = ServerProfileDraftPolicy.applyingEngineChange(
                  to: draft,
                  portText: remotePortText,
                  newEngine: newEngine
                )
                remoteEngine = result.profile.engine
                remotePortText = result.portText
                remoteRPCPath = result.profile.rpcPath
              }
            )
          ) {
            ForEach(EngineKind.allCases) { engine in
              Text(engine.displayName).tag(engine)
            }
          }
          .labelsHidden()
        }
        GridRow {
          Text("Profile Name")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField("Remote Seedbox", text: $remoteName)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(L10n.string("Profile Name"))
        }
        GridRow {
          Text("Host")
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack(spacing: 8) {
            TextField("192.168.1.100 or nas.local", text: $remoteHost)
              .textFieldStyle(.roundedBorder)
              .accessibilityLabel(L10n.string("Host"))
            Text("Port")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField("\(remoteEngine.defaultPort)", text: $remotePortText)
              .textFieldStyle(.roundedBorder)
              .frame(width: 70)
              .accessibilityLabel(L10n.string("Port"))
          }
        }
        GridRow {
          Text(remoteEngine == .transmission ? "RPC Path" : "API Path")
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack(spacing: 12) {
            TextField(remoteEngine.defaultRPCPath, text: $remoteRPCPath)
              .textFieldStyle(.roundedBorder)
              .accessibilityLabel(
                L10n.string(remoteEngine == .transmission ? "RPC Path" : "API Path")
              )
            Toggle("Use HTTPS", isOn: $remoteUseHTTPS)
              .toggleStyle(.checkbox)
          }
        }
        GridRow {
          Text("Username")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField("Optional", text: $remoteUsername)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(L10n.string("Username"))
        }
        GridRow {
          Text("Password")
            .font(.caption)
            .foregroundStyle(.secondary)
          SecureField(
            "Stored securely in macOS Keychain",
            text: Binding(
              get: { remotePassword },
              set: {
                remotePassword = $0
                hasEditedRemotePassword = true
              }
            )
          )
          .textFieldStyle(.roundedBorder)
          .accessibilityLabel(L10n.string("Password"))
        }
      }

      if let remoteValidationError {
        Label(remoteValidationError.localizedMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption2)
          .foregroundStyle(.red)
      }

      HStack {
        Label("Credentials are stored in macOS Keychain", systemImage: "key.fill")
          .font(.caption2)
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          Task { await runConnectionTest() }
        } label: {
          if isTestingConnection {
            ProgressView()
              .controlSize(.small)
          } else {
            Label("Test Connection", systemImage: "bolt.horizontal")
          }
        }
        .buttonStyle(.bordered)
        .disabled(!canRunStep1Action)
      }
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  @ViewBuilder private var connectionStatusBanner: some View {
    if let config = testedSessionConfig {
      HStack(spacing: 8) {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(.green)
        VStack(alignment: .leading, spacing: 2) {
          let activeEngine = setupMode == .local ? EngineKind.transmission : remoteEngine
          Text(
            DaemonBrandingFormatter.connectedBanner(
              engine: activeEngine,
              version: config.version
            )
          )
          .font(.caption.weight(.semibold))
          Text(
            config.isPTSafe
              ? L10n.string("PT Safe Mode verified (DHT, PEX, and LPD are disabled).")
              : L10n.format(
                "Warning: %@ currently enabled. You can enforce PT Safe Mode in the next step.",
                config.unsafeProtocols.joined(separator: ", ")
              )
          )
          .font(.caption2)
          .foregroundStyle(.secondary)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.green.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 8))
    } else if let error = connectionErrorMessage {
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
        VStack(alignment: .leading, spacing: 2) {
          Text("Connection check failed")
            .font(.caption.weight(.semibold))
          Text(error)
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.orange.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 8))
    }
  }

  // MARK: - Step 2: PT Safe Mode, Save Folder, Launch at Login

  private var step2Content: some View {
    VStack(alignment: .leading, spacing: 14) {
      step2ErrorBanner
      ptSafeModeCard
      saveFolderCard
      startupCard
    }
    .task(id: freeSpaceProbeKey) {
      await handleStep2FreeSpaceProbeChange()
    }
  }

  @ViewBuilder private var step2ErrorBanner: some View {
    if let step2ErrorMessage {
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.red)
        Text(step2ErrorMessage)
          .font(.caption)
          .foregroundStyle(.primary)
        Spacer()
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.red.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 8))
    }
  }

  private var ptSafeModeCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Toggle(isOn: $ptSafeMode) {
        VStack(alignment: .leading, spacing: 2) {
          Text("PT Safe Mode (Recommended)")
            .font(.subheadline.weight(.semibold))
          Text("Keeps DHT, PEX, and Local Peer Discovery (LPD) disabled to protect PT accounts.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      if let config = testedSessionConfig {
        HStack(spacing: 12) {
          protocolBadge("DHT", disabled: !config.dhtEnabled)
          protocolBadge("PEX", disabled: !config.pexEnabled)
          protocolBadge("LPD", disabled: !config.lpdEnabled)
          Spacer()
          if !config.isPTSafe && ptSafeMode {
            Button {
              Task { await enforcePTSafeModeNow() }
            } label: {
              if isEnforcingPTSafeMode {
                ProgressView().controlSize(.small)
              } else {
                Text("Enforce PT Safe Mode Now")
              }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isEnforcingPTSafeMode)
          }
        }
      } else {
        Text("Daemon is currently offline — PT Safe Mode will be enforced on first connect.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  private func protocolBadge(_ name: String, disabled: Bool) -> some View {
    HStack(spacing: 4) {
      Image(systemName: disabled ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
        .foregroundStyle(disabled ? .green : .orange)
        .font(.caption2)
      Text("\(name): \(disabled ? L10n.string("Off") : L10n.string("On"))")
        .font(.caption2.weight(.medium))
        .foregroundStyle(disabled ? Color.primary : Color.orange)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(Color(nsColor: .windowBackgroundColor))
    .clipShape(Capsule())
    .accessibilityElement(children: .combine)
    .accessibilityLabel(name)
    .accessibilityValue(disabled ? L10n.string("Off") : L10n.string("On"))
  }

  private var saveFolderCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Default Save Folder")
        .font(.subheadline.weight(.semibold))

      HStack(spacing: 8) {
        TextField("/path/to/downloads", text: $downloadDir)
          .textFieldStyle(.roundedBorder)
          .font(.system(size: 12, design: .monospaced))

        if setupMode == .local {
          Button("Browse...") {
            chooseLocalFolder()
          }
          .buttonStyle(.bordered)
        }
      }

      switch freeSpaceState {
      case .idle:
        EmptyView()
      case .checking:
        HStack(spacing: 6) {
          ProgressView()
            .controlSize(.mini)
          Text("Checking space…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      case .known(let bytes):
        Text(L10n.format("Available disk space: %@", Formatters.bytes(bytes)))
          .font(.caption)
          .foregroundStyle(.secondary)
      case .unknown:
        Text("Available disk space: Unknown")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  private var startupCard: some View {
    VStack(alignment: .leading, spacing: 6) {
      Toggle("Launch PurePT at Login", isOn: $launchAtLogin)
        .disabled(appState.launchAtLoginStatus == .unavailable)

      HStack {
        Text(appState.launchAtLoginStatus.summary)
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        if appState.launchAtLoginStatus == .requiresApproval {
          Button("Open Login Items Settings") {
            appState.openSystemSettingsLoginItems()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 10))
  }

  // MARK: - Footer

  private var footerView: some View {
    HStack {
      if currentStep == .serverSetup {
        Button("Skip Setup") {
          appState.dismissOnboarding()
        }
        .buttonStyle(.bordered)

        Spacer()

        Button("Continue") {
          Task { await continueToStep2() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canRunStep1Action)
      } else {
        Button("Back") {
          currentStep = .serverSetup
        }
        .buttonStyle(.bordered)
        .disabled(isFinishing)

        Spacer()

        Button {
          Task { await finishSetup() }
        } label: {
          if isFinishing {
            ProgressView()
              .controlSize(.small)
          } else {
            Text("Finish Setup")
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(isFinishing)
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
    .background(.bar)
  }

  // MARK: - Helpers & Actions

  private var remoteHostTrimmed: String {
    remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var existingOrDefaultLocalDownloadDir: String? {
    let existingLocal = appState.profiles.first(where: { $0.isLocal })?.downloadDirPresets.first
    return existingLocal ?? ServerProfile.defaultLocal.downloadDirPresets.first
  }

  private var isCurrentPortValid: Bool {
    if setupMode == .local {
      return ServerProfileDraftPolicy.parsePort(localPortText) != nil
    }
    return ServerProfileDraftPolicy.parsePort(remotePortText) != nil
  }

  private var remoteValidationError: ServerProfileValidationError? {
    guard setupMode == .remote else { return nil }
    if remoteHostTrimmed.isEmpty && isCurrentPortValid {
      return nil
    }
    return ServerProfileDraftPolicy.validate(buildDraftProfile(), portText: remotePortText)
  }

  private var canRunStep1Action: Bool {
    guard !isTestingConnection, isCurrentPortValid else { return false }
    if setupMode == .local {
      return true
    }
    return !remoteHostTrimmed.isEmpty
      && ServerProfileDraftPolicy.validate(buildDraftProfile(), portText: remotePortText) == nil
  }

  private var freeSpaceProbeKey: FreeSpaceProbeKey {
    FreeSpaceProbeKey(
      step: currentStep,
      trimmedPath: downloadDir.trimmingCharacters(in: .whitespacesAndNewlines),
      hasTestedSession: testedSessionConfig != nil
    )
  }

  private func selectSetupMode(_ mode: SetupMode) {
    guard setupMode != mode else { return }
    setupMode = mode
    testedSessionConfig = nil
    connectionErrorMessage = nil
    step2ErrorMessage = nil
    freeSpaceState = .idle
    downloadDir = OnboardingWizardPolicy.downloadDirAfterModeSwitch(
      toRemote: mode == .remote,
      localDefaultDir: existingOrDefaultLocalDownloadDir
    )
  }

  private func buildDraftProfile() -> ServerProfile {
    if setupMode == .local {
      let port = ServerProfileDraftPolicy.parsePort(localPortText) ?? 9091
      let defaultDownloads = ServerProfile.defaultLocal.downloadDirPresets
      return ServerProfile(
        name: "Local Mac",
        host: "127.0.0.1",
        port: port,
        rpcPath: "/transmission/rpc",
        useHTTPS: false,
        username: localUsername.trimmingCharacters(in: .whitespacesAndNewlines),
        password: localPassword,
        downloadDirPresets: defaultDownloads
      )
    }

    let port = ServerProfileDraftPolicy.parsePort(remotePortText) ?? remoteEngine.defaultPort
    let trimmedName = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
    return ServerProfile(
      name: trimmedName.isEmpty ? remoteHostTrimmed : trimmedName,
      host: remoteHostTrimmed,
      port: port,
      rpcPath: remoteRPCPath.trimmingCharacters(in: .whitespacesAndNewlines),
      useHTTPS: remoteUseHTTPS,
      username: remoteUsername.trimmingCharacters(in: .whitespacesAndNewlines),
      password: remotePassword,
      downloadDirPresets: [],
      engine: remoteEngine
    )
  }

  private func initializeFromAppState() {
    appState.refreshLaunchAtLoginStatus()
    launchAtLogin = appState.isLaunchAtLoginEnabled
    ptSafeMode = appState.ptSafeModeEnabled
    hasEditedLocalPassword = false
    hasEditedRemotePassword = false

    let profile = appState.selectedProfile
    if profile.isLocalTransmission {
      setupMode = .local
      localPortText = "\(profile.port)"
      localUsername = profile.username
      localPassword = profile.password
      downloadDir =
        profile.downloadDirPresets.first
        ?? ServerProfile.defaultLocal.downloadDirPresets.first
        ?? ""
    } else {
      setupMode = .remote
      remoteEngine = profile.engine
      remoteName = profile.name
      remoteHost = profile.host
      remotePortText = "\(profile.port)"
      remoteRPCPath = profile.rpcPath
      remoteUseHTTPS = profile.useHTTPS
      remoteUsername = profile.username
      remotePassword = profile.password
      downloadDir = profile.downloadDirPresets.first ?? ""
    }

    if setupMode == .local {
      let initialProfileID = profile.id
      Task {
        await appState.checkLocalDaemonStatus()
        guard
          OnboardingWizardPolicy.shouldAutoProbeLocalDaemonOnAppear(
            isLocalMode: setupMode == .local,
            initialProfileID: initialProfileID,
            currentSelectedProfileID: appState.selectedProfileID,
            localDaemonStatus: appState.localDaemonStatus,
            restoreSafetyHold: appState.restoreSafetyHold
          )
        else {
          return
        }
        await runConnectionTest()
      }
    }
  }

  private func runConnectionTest() async {
    isTestingConnection = true
    connectionErrorMessage = nil
    defer { isTestingConnection = false }

    let profile = buildDraftProfile()
    let result = await appState.testConnection(for: profile)
    switch result {
    case .success(let config):
      testedSessionConfig = config
      if !config.downloadDir.isEmpty {
        downloadDir = config.downloadDir
      }
      await refreshFreeSpace(for: profile, path: downloadDir)
    case .failure(let error):
      testedSessionConfig = nil
      let detail = error.errorDescription ?? error.localizedDescription
      connectionErrorMessage = SensitiveTextRedactor.redactSensitiveText(detail)
    }
  }

  private func continueToStep2() async {
    guard canRunStep1Action else { return }
    let draft = buildDraftProfile()
    if testedSessionConfig == nil {
      await runConnectionTest()
    }
    let hasExplicitPasswordEntry =
      setupMode == .remote ? hasEditedRemotePassword : hasEditedLocalPassword
    let saveStatus = appState.applyOnboardingServerProfile(
      draft,
      isRemote: setupMode == .remote,
      confirmRestoredPasswordReentry: hasExplicitPasswordEntry && !draft.password.isEmpty
    )
    if case .notApplied(let message) = saveStatus {
      profileSaveError = SensitiveTextRedactor.redactSensitiveText(message)
      return
    }
    profileSaveError = nil
    step2ErrorMessage = saveStatus.errorMessage.map {
      L10n.format(
        "Could not save password to Keychain: %@",
        SensitiveTextRedactor.redactSensitiveText($0)
      )
    }
    downloadDir = OnboardingWizardPolicy.resolvedStep2DownloadDir(
      current: downloadDir,
      testedDownloadDir: testedSessionConfig?.downloadDir,
      isRemote: setupMode == .remote,
      localDefaultDir: existingOrDefaultLocalDownloadDir
    )
    hasCompletedInitialStep2FreeSpaceProbe = false
    currentStep = .safetyAndFolder
  }

  private func enforcePTSafeModeNow() async {
    isEnforcingPTSafeMode = true
    defer { isEnforcingPTSafeMode = false }

    let profile = buildDraftProfile()
    switch await appState.enforcePTSafeMode(for: profile) {
    case .success(let config):
      testedSessionConfig = config
      step2ErrorMessage = nil
    case .failure(let error):
      let detail = error.errorDescription ?? error.localizedDescription
      step2ErrorMessage = SensitiveTextRedactor.redactSensitiveText(detail)
    }
  }

  private func handleStep2FreeSpaceProbeChange() async {
    guard currentStep == .safetyAndFolder else { return }
    let trimmed = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      freeSpaceState = .idle
      return
    }
    if !hasCompletedInitialStep2FreeSpaceProbe {
      hasCompletedInitialStep2FreeSpaceProbe = true
      if case .known = freeSpaceState {
        return
      }
      if case .unknown = freeSpaceState {
        return
      }
      await refreshFreeSpace(for: buildDraftProfile(), path: trimmed)
      return
    }
    try? await Task.sleep(for: .milliseconds(300))
    guard !Task.isCancelled else { return }
    await refreshFreeSpace(for: buildDraftProfile(), path: trimmed)
  }

  private func refreshFreeSpace(for profile: ServerProfile, path: String) async {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      freeSpaceState = .idle
      return
    }
    freeSpaceState = .checking
    let result = await appState.fetchFreeSpace(for: profile, path: trimmed)
    guard !Task.isCancelled else { return }
    guard downloadDir.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
    switch result {
    case .success(let space):
      freeSpaceState = OnboardingWizardPolicy.freeSpaceState(for: space)
    case .failure:
      freeSpaceState = testedSessionConfig == nil ? .idle : .unknown
    }
  }

  private func chooseLocalFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    if let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(downloadDir) {
      panel.directoryURL = directoryURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      downloadDir = url.path
    }
  }

  private func finishSetup() async {
    isFinishing = true
    defer { isFinishing = false }

    _ = await appState.applyOnboardingStep2(
      ptSafeMode: ptSafeMode,
      downloadDir: downloadDir,
      launchAtLogin: launchAtLogin
    )
  }
}
