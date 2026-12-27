import AppKit
import PurePTCore
import SwiftUI

enum DaemonSettingsValidationPolicy: Sendable {
  static let peerPortRange = SessionUpdate.peerPortRange
  static let peerLimitRange = SessionUpdate.peerLimitRange
  static let queueSizeRange = SessionUpdate.queueSizeRange
  static let cacheSizeMBRange = SessionUpdate.cacheSizeMBRange

  static func normalizePath(_ text: String) -> String? {
    guard !text.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) else {
      return nil
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  static func parsePeerPort(_ text: String) -> Int? {
    parseInt(text, in: peerPortRange)
  }

  static func parsePeerLimit(_ text: String) -> Int? {
    parseInt(text, in: peerLimitRange)
  }

  static func parseQueueSize(_ text: String) -> Int? {
    parseInt(text, in: queueSizeRange)
  }

  static func parseCacheSizeMB(_ text: String) -> Int? {
    parseInt(text, in: cacheSizeMBRange)
  }

  static func draftQueueSizeText(for size: Int) -> String {
    size >= 1 ? "\(size)" : ""
  }

  static func isValid(
    downloadDir: String,
    incompleteDirEnabled: Bool,
    incompleteDir: String,
    peerPortRandomOnStart: Bool,
    peerPortText: String,
    peerLimitGlobalText: String,
    peerLimitPerTorrentText: String,
    downloadQueueEnabled: Bool,
    downloadQueueSizeText: String,
    seedQueueEnabled: Bool,
    seedQueueSizeText: String,
    cacheSizeMBText: String,
    diskCacheAutomatic: Bool = false
  ) -> Bool {
    guard normalizePath(downloadDir) != nil,
      parsePeerLimit(peerLimitGlobalText) != nil,
      parsePeerLimit(peerLimitPerTorrentText) != nil,
      diskCacheAutomatic || parseCacheSizeMB(cacheSizeMBText) != nil
    else {
      return false
    }
    if incompleteDirEnabled && normalizePath(incompleteDir) == nil {
      return false
    }
    if !peerPortRandomOnStart && parsePeerPort(peerPortText) == nil {
      return false
    }
    if downloadQueueEnabled && parseQueueSize(downloadQueueSizeText) == nil {
      return false
    }
    if seedQueueEnabled && parseQueueSize(seedQueueSizeText) == nil {
      return false
    }
    return true
  }

  static func buildSessionUpdate(
    downloadDir: String,
    incompleteDirEnabled: Bool,
    incompleteDir: String,
    renamePartialFiles: Bool,
    peerPortRandomOnStart: Bool,
    peerPortText: String,
    portForwardingEnabled: Bool,
    utpEnabled: Bool,
    encryption: PeerEncryptionMode,
    peerLimitGlobalText: String,
    peerLimitPerTorrentText: String,
    downloadQueueEnabled: Bool,
    downloadQueueSizeText: String,
    seedQueueEnabled: Bool,
    seedQueueSizeText: String,
    cacheSizeMBText: String,
    bittorrentProtocol: BittorrentTransportProtocol? = nil,
    diskCacheAutomatic: Bool? = nil,
    baseline: SessionConfig? = nil
  ) -> SessionUpdate? {
    let isAutomaticCache = diskCacheAutomatic == true
    guard
      isValid(
        downloadDir: downloadDir,
        incompleteDirEnabled: incompleteDirEnabled,
        incompleteDir: incompleteDir,
        peerPortRandomOnStart: peerPortRandomOnStart,
        peerPortText: peerPortText,
        peerLimitGlobalText: peerLimitGlobalText,
        peerLimitPerTorrentText: peerLimitPerTorrentText,
        downloadQueueEnabled: downloadQueueEnabled,
        downloadQueueSizeText: downloadQueueSizeText,
        seedQueueEnabled: seedQueueEnabled,
        seedQueueSizeText: seedQueueSizeText,
        cacheSizeMBText: cacheSizeMBText,
        diskCacheAutomatic: isAutomaticCache
      ),
      let normalizedDownloadDir = normalizePath(downloadDir),
      let globalLimit = parsePeerLimit(peerLimitGlobalText),
      let perTorrentLimit = parsePeerLimit(peerLimitPerTorrentText)
    else {
      return nil
    }

    let resolvedCacheSizeMB = isAutomaticCache ? nil : parseCacheSizeMB(cacheSizeMBText)
    if !isAutomaticCache && resolvedCacheSizeMB == nil {
      return nil
    }

    let resolvedPeerPort = peerPortRandomOnStart ? nil : parsePeerPort(peerPortText)
    let resolvedIncompleteDir = normalizePath(incompleteDir)
    let resolvedDownloadQueueSize = parseQueueSize(downloadQueueSizeText)
    let resolvedSeedQueueSize = parseQueueSize(seedQueueSizeText)

    guard let baseline else {
      return SessionUpdate(
        downloadDir: normalizedDownloadDir,
        peerPort: resolvedPeerPort,
        peerPortRandomOnStart: peerPortRandomOnStart,
        portForwardingEnabled: portForwardingEnabled,
        utpEnabled: bittorrentProtocol == nil ? utpEnabled : nil,
        bittorrentProtocol: bittorrentProtocol,
        encryption: encryption,
        peerLimitGlobal: globalLimit,
        peerLimitPerTorrent: perTorrentLimit,
        downloadQueueEnabled: downloadQueueEnabled,
        downloadQueueSize: resolvedDownloadQueueSize,
        seedQueueEnabled: seedQueueEnabled,
        seedQueueSize: resolvedSeedQueueSize,
        incompleteDirEnabled: incompleteDirEnabled,
        incompleteDir: resolvedIncompleteDir,
        renamePartialFiles: renamePartialFiles,
        cacheSizeMB: resolvedCacheSizeMB,
        diskCacheAutomatic: diskCacheAutomatic
      )
    }

    var update = SessionUpdate()
    if normalizedDownloadDir != baseline.downloadDir {
      update.downloadDir = normalizedDownloadDir
    }
    if let resolvedPeerPort, resolvedPeerPort != baseline.peerPort {
      update.peerPort = resolvedPeerPort
    }
    if peerPortRandomOnStart != baseline.peerPortRandomOnStart {
      update.peerPortRandomOnStart = peerPortRandomOnStart
    }
    if portForwardingEnabled != baseline.portForwardingEnabled {
      update.portForwardingEnabled = portForwardingEnabled
    }
    if let bittorrentProtocol {
      if bittorrentProtocol != baseline.bittorrentProtocol {
        update.bittorrentProtocol = bittorrentProtocol
      }
    } else if utpEnabled != baseline.utpEnabled {
      update.utpEnabled = utpEnabled
    }
    if encryption != baseline.encryption {
      update.encryption = encryption
    }
    if globalLimit != baseline.peerLimitGlobal {
      update.peerLimitGlobal = globalLimit
    }
    if perTorrentLimit != baseline.peerLimitPerTorrent {
      update.peerLimitPerTorrent = perTorrentLimit
    }
    if downloadQueueEnabled != baseline.downloadQueueEnabled {
      update.downloadQueueEnabled = downloadQueueEnabled
    }
    if let resolvedDownloadQueueSize, resolvedDownloadQueueSize != baseline.downloadQueueSize {
      update.downloadQueueSize = resolvedDownloadQueueSize
    }
    if seedQueueEnabled != baseline.seedQueueEnabled {
      update.seedQueueEnabled = seedQueueEnabled
    }
    if let resolvedSeedQueueSize, resolvedSeedQueueSize != baseline.seedQueueSize {
      update.seedQueueSize = resolvedSeedQueueSize
    }
    if incompleteDirEnabled != baseline.incompleteDirEnabled {
      update.incompleteDirEnabled = incompleteDirEnabled
    }
    if let resolvedIncompleteDir, resolvedIncompleteDir != baseline.incompleteDir {
      update.incompleteDir = resolvedIncompleteDir
    }
    if renamePartialFiles != baseline.renamePartialFiles {
      update.renamePartialFiles = renamePartialFiles
    }
    if let diskCacheAutomatic {
      if diskCacheAutomatic {
        if !baseline.diskCacheAutomatic {
          update.diskCacheAutomatic = true
        }
      } else if let resolvedCacheSizeMB,
        baseline.diskCacheAutomatic || resolvedCacheSizeMB != baseline.cacheSizeMB
      {
        update.diskCacheAutomatic = false
        update.cacheSizeMB = resolvedCacheSizeMB
      }
    } else if let resolvedCacheSizeMB, resolvedCacheSizeMB != baseline.cacheSizeMB {
      update.cacheSizeMB = resolvedCacheSizeMB
    }
    return update
  }

  private static func parseInt(_ text: String, in range: ClosedRange<Int>) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let value = Int(trimmed), range.contains(value) else { return nil }
    return value
  }
}

struct DaemonSettingsDraft: Equatable, Sendable {
  var downloadDir: String
  var incompleteDirEnabled: Bool
  var incompleteDir: String
  var renamePartialFiles: Bool
  var peerPortText: String
  var peerPortRandomOnStart: Bool
  var portForwardingEnabled: Bool
  var utpEnabled: Bool
  var bittorrentProtocol: BittorrentTransportProtocol?
  var encryption: PeerEncryptionMode
  var peerLimitGlobalText: String
  var peerLimitPerTorrentText: String
  var downloadQueueEnabled: Bool
  var downloadQueueSizeText: String
  var seedQueueEnabled: Bool
  var seedQueueSizeText: String
  var cacheSizeMBText: String
  var diskCacheAutomatic: Bool

  init(
    downloadDir: String,
    incompleteDirEnabled: Bool,
    incompleteDir: String,
    renamePartialFiles: Bool,
    peerPortText: String,
    peerPortRandomOnStart: Bool,
    portForwardingEnabled: Bool,
    utpEnabled: Bool,
    encryption: PeerEncryptionMode,
    peerLimitGlobalText: String,
    peerLimitPerTorrentText: String,
    downloadQueueEnabled: Bool,
    downloadQueueSizeText: String,
    seedQueueEnabled: Bool,
    seedQueueSizeText: String,
    cacheSizeMBText: String,
    bittorrentProtocol: BittorrentTransportProtocol? = nil,
    diskCacheAutomatic: Bool = false
  ) {
    self.downloadDir = downloadDir
    self.incompleteDirEnabled = incompleteDirEnabled
    self.incompleteDir = incompleteDir
    self.renamePartialFiles = renamePartialFiles
    self.peerPortText = peerPortText
    self.peerPortRandomOnStart = peerPortRandomOnStart
    self.portForwardingEnabled = portForwardingEnabled
    self.utpEnabled = utpEnabled
    self.bittorrentProtocol = bittorrentProtocol
    self.encryption = encryption
    self.peerLimitGlobalText = peerLimitGlobalText
    self.peerLimitPerTorrentText = peerLimitPerTorrentText
    self.downloadQueueEnabled = downloadQueueEnabled
    self.downloadQueueSizeText = downloadQueueSizeText
    self.seedQueueEnabled = seedQueueEnabled
    self.seedQueueSizeText = seedQueueSizeText
    self.cacheSizeMBText = cacheSizeMBText
    self.diskCacheAutomatic = diskCacheAutomatic
  }

  init(from config: SessionConfig) {
    self.downloadDir = config.downloadDir
    self.incompleteDirEnabled = config.incompleteDirEnabled
    self.incompleteDir = config.incompleteDir
    self.renamePartialFiles = config.renamePartialFiles
    self.peerPortText = "\(config.peerPort)"
    self.peerPortRandomOnStart = config.peerPortRandomOnStart
    self.portForwardingEnabled = config.portForwardingEnabled
    self.utpEnabled = config.utpEnabled
    self.bittorrentProtocol = config.bittorrentProtocol
    self.encryption = config.encryption
    self.peerLimitGlobalText = "\(config.peerLimitGlobal)"
    self.peerLimitPerTorrentText = "\(config.peerLimitPerTorrent)"
    self.downloadQueueEnabled = config.downloadQueueEnabled
    self.downloadQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.downloadQueueSize
    )
    self.seedQueueEnabled = config.seedQueueEnabled
    self.seedQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.seedQueueSize
    )
    self.cacheSizeMBText = "\(config.cacheSizeMB)"
    self.diskCacheAutomatic = config.diskCacheAutomatic
  }
}

enum DaemonSettingsDraftPolicy {
  static func hasUnsavedChanges(draft: DaemonSettingsDraft, config: SessionConfig?) -> Bool {
    guard let config else { return false }
    return draft != DaemonSettingsDraft(from: config)
  }

  static func shouldResync(
    lastSyncedProfileID: UUID?,
    currentProfileID: UUID,
    draft: DaemonSettingsDraft,
    lastSyncedDraft: DaemonSettingsDraft?
  ) -> Bool {
    guard let lastSyncedProfileID, let lastSyncedDraft else { return true }
    if lastSyncedProfileID != currentProfileID { return true }
    return draft == lastSyncedDraft
  }
}

struct DaemonSettingsTab: View {
  private struct ConfigSyncKey: Equatable {
    let profileID: UUID
    let downloadDir: String
    let incompleteDirEnabled: Bool
    let incompleteDir: String
    let renamePartialFiles: Bool
    let peerPort: Int
    let peerPortRandomOnStart: Bool
    let portForwardingEnabled: Bool
    let utpEnabled: Bool
    let bittorrentProtocol: BittorrentTransportProtocol?
    let encryption: PeerEncryptionMode
    let peerLimitGlobal: Int
    let peerLimitPerTorrent: Int
    let downloadQueueEnabled: Bool
    let downloadQueueSize: Int
    let seedQueueEnabled: Bool
    let seedQueueSize: Int
    let cacheSizeMB: Int
    let diskCacheAutomatic: Bool
  }

  @Environment(AppState.self) private var appState

  var onDirtyStateChanged: ((SettingsTabDirtyRegistration) -> Void)? = nil

  @State private var lastSyncedProfileID: UUID?
  @State private var lastSyncedDraft: DaemonSettingsDraft?
  @State private var downloadDir: String = ""
  @State private var incompleteDirEnabled: Bool = false
  @State private var incompleteDir: String = ""
  @State private var renamePartialFiles: Bool = true
  @State private var peerPortText: String = "51413"
  @State private var peerPortRandomOnStart: Bool = false
  @State private var portForwardingEnabled: Bool = false
  @State private var utpEnabled: Bool = true
  @State private var bittorrentProtocol: BittorrentTransportProtocol?
  @State private var encryption: PeerEncryptionMode = .preferred
  @State private var peerLimitGlobalText: String = "200"
  @State private var peerLimitPerTorrentText: String = "50"
  @State private var downloadQueueEnabled: Bool = true
  @State private var downloadQueueSizeText: String = "5"
  @State private var seedQueueEnabled: Bool = false
  @State private var seedQueueSizeText: String = "10"
  @State private var cacheSizeMBText: String = "4"
  @State private var diskCacheAutomatic: Bool = false

  var body: some View {
    Form {
      if let config = appState.sessionConfig {
        directoriesSection
        networkAndPortSection(for: config)
        encryptionAndPeerLimitsSection
        queuesAndCacheSection
        actionsFooterSection(for: config)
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
        if DaemonSettingsDraftPolicy.shouldResync(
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

  private var directoriesSection: some View {
    Section(L10n.format("Directories (%@)", appState.selectedProfile.name)) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Default download directory")
        HStack(spacing: 8) {
          TextField("Default download directory", text: $downloadDir)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .labelsHidden()
            .accessibilityLabel(L10n.string("Default download directory"))

          let suggestions = appState.downloadDirSuggestionsForActiveServer
          if !suggestions.isEmpty {
            Menu("Preset") {
              DownloadDirectoryMenuContent(suggestions: suggestions) { selected in
                downloadDir = selected.path
              }
            }
            .controlSize(.small)
          }

          if appState.selectedProfile.isLocal {
            Button("Browse...") {
              chooseDirectory(initialPath: downloadDir) { selectedPath in
                downloadDir = selectedPath
              }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }

        if DaemonSettingsValidationPolicy.normalizePath(downloadDir) == nil {
          Text("Enter a valid download directory path.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }

      Toggle("Use separate folder for incomplete downloads", isOn: $incompleteDirEnabled)

      if incompleteDirEnabled {
        VStack(alignment: .leading, spacing: 6) {
          Text("Incomplete downloads directory")
          HStack(spacing: 8) {
            TextField("Incomplete downloads directory", text: $incompleteDir)
              .textFieldStyle(.roundedBorder)
              .font(.system(size: 12, design: .monospaced))
              .labelsHidden()
              .accessibilityLabel(L10n.string("Incomplete downloads directory"))

            if appState.selectedProfile.isLocal {
              Button("Browse...") {
                chooseDirectory(initialPath: incompleteDir) { selectedPath in
                  incompleteDir = selectedPath
                }
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
            }
          }

          if DaemonSettingsValidationPolicy.normalizePath(incompleteDir) == nil {
            Text("Enter a valid incomplete directory path.")
              .font(.caption2)
              .foregroundStyle(.orange)
          }
        }
      }

      Toggle("Append .part to incomplete files", isOn: $renamePartialFiles)
    }
  }

  private func networkAndPortSection(for config: SessionConfig) -> some View {
    Section("Network & Port") {
      HStack(spacing: 10) {
        PortStatusBadge(
          reachability: appState.portReachability,
          peerPort: config.peerPort,
          lastTestedAt: appState.lastPortTestedAt
        )

        Spacer()

        Button("Test Port") {
          Task { await appState.testPortReachability() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(appState.portReachability.isTesting)
      }

      if case .failed(let reason) = appState.portReachability {
        let redactedReason = SensitiveTextRedactor.redactSensitiveText(reason)
        Text(L10n.format("Port check error: %@", redactedReason))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      numericSettingRow(
        titleKey: "Listening Port (peer-port)",
        text: $peerPortText,
        prompt: "1–65535",
        disabled: peerPortRandomOnStart
      )
      if !peerPortRandomOnStart
        && DaemonSettingsValidationPolicy.parsePeerPort(peerPortText) == nil
      {
        Text("Enter a peer port between 1 and 65535.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }

      Toggle(isOn: $peerPortRandomOnStart) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Randomize port on daemon start")
          Text(
            L10n.string(
              "Private trackers prefer a fixed, forwarded port so peers can reconnect reliably "
                + "across restarts."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      Toggle("Enable UPnP / NAT-PMP port forwarding", isOn: $portForwardingEnabled)
      if bittorrentProtocol != nil {
        Picker(
          "Peer Transport Protocol",
          selection: Binding(
            get: { bittorrentProtocol ?? .tcpAndUTP },
            set: { selected in
              bittorrentProtocol = selected
              utpEnabled = selected != .tcpOnly
            }
          )
        ) {
          ForEach(BittorrentTransportProtocol.allCases) { mode in
            Text(mode.label).tag(mode)
          }
        }
      } else {
        Toggle("Enable uTP (µTP) peer transport", isOn: $utpEnabled)
      }
    }
  }

  private var encryptionAndPeerLimitsSection: some View {
    Section("Encryption & Peer Limits") {
      Picker("Peer Encryption", selection: $encryption) {
        ForEach(PeerEncryptionMode.allCases) { mode in
          Text(mode.label).tag(mode)
        }
      }
      Text(encryption.subtitle)
        .font(.caption)
        .foregroundStyle(.secondary)

      numericSettingRow(
        titleKey: "Global peer limit",
        text: $peerLimitGlobalText,
        prompt: "1–65535"
      )
      if DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitGlobalText) == nil {
        Text("Enter a peer limit between 1 and 65535.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }

      numericSettingRow(
        titleKey: "Per-torrent peer limit",
        text: $peerLimitPerTorrentText,
        prompt: "1–65535"
      )
      if DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitPerTorrentText) == nil {
        Text("Enter a peer limit between 1 and 65535.")
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if let global = DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitGlobalText),
        let perTorrent = DaemonSettingsValidationPolicy.parsePeerLimit(peerLimitPerTorrentText),
        perTorrent > global
      {
        Text(
          L10n.format(
            "Per-torrent limit exceeds the global limit; %@ will cap total connections at the "
              + "global limit.",
            appState.selectedProfile.engine.displayName
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    }
  }

  private var queuesAndCacheSection: some View {
    Section("Queues & Cache") {
      if appState.backendCapabilities.supportsSeparateSeedQueueToggle {
        queueToggleRow(
          titleKey: "Limit active downloads",
          isOn: $downloadQueueEnabled,
          text: $downloadQueueSizeText
        )
        if downloadQueueEnabled
          && DaemonSettingsValidationPolicy.parseQueueSize(downloadQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }

        queueToggleRow(
          titleKey: "Limit active seeds",
          isOn: $seedQueueEnabled,
          text: $seedQueueSizeText
        )
        if seedQueueEnabled
          && DaemonSettingsValidationPolicy.parseQueueSize(seedQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      } else {
        let queueBinding = Binding<Bool>(
          get: { downloadQueueEnabled || seedQueueEnabled },
          set: { enabled in
            downloadQueueEnabled = enabled
            seedQueueEnabled = enabled
          }
        )
        Toggle(L10n.string("Enable torrent queueing"), isOn: queueBinding)

        numericSettingRow(
          titleKey: "Max active downloads",
          text: $downloadQueueSizeText,
          prompt: "1–10000",
          disabled: !queueBinding.wrappedValue
        )
        if queueBinding.wrappedValue
          && DaemonSettingsValidationPolicy.parseQueueSize(downloadQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }

        numericSettingRow(
          titleKey: "Max active seeds",
          text: $seedQueueSizeText,
          prompt: "1–10000",
          disabled: !queueBinding.wrappedValue
        )
        if queueBinding.wrappedValue
          && DaemonSettingsValidationPolicy.parseQueueSize(seedQueueSizeText) == nil
        {
          Text("Enter a queue size between 1 and 10000.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }

      if appState.selectedProfile.engine == .qbittorrent {
        Toggle("Automatic disk cache size", isOn: $diskCacheAutomatic)
      }

      numericSettingRow(
        titleKey: "Disk cache size",
        text: $cacheSizeMBText,
        prompt: "0–4096",
        unit: "MB",
        disabled: appState.selectedProfile.engine == .qbittorrent && diskCacheAutomatic
      )
      if !(appState.selectedProfile.engine == .qbittorrent && diskCacheAutomatic)
        && DaemonSettingsValidationPolicy.parseCacheSizeMB(cacheSizeMBText) == nil
      {
        Text("Enter a disk cache size between 0 and 4096 MB.")
          .font(.caption2)
          .foregroundStyle(.orange)
      }
    }
  }

  private func actionsFooterSection(for config: SessionConfig) -> some View {
    Section {
      HStack {
        Text(footerSummary(for: config))
          .font(.caption)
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
        .disabled(!hasUnsavedChanges || appState.isUpdatingDaemonSettings)

        Button("Apply Daemon Settings") {
          Task { _ = await applyChanges() }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!isInputValid || appState.isUpdatingDaemonSettings)
      }
    }
  }

  private var disconnectedSection: some View {
    Section("Daemon & Network") {
      Text(
        L10n.format(
          "Connect to a %@ daemon to view and configure directories, peer port, "
            + "encryption, queues, and disk cache.",
          appState.selectedProfile.engine.displayName
        )
      )
      .font(.callout)
      .foregroundStyle(.secondary)
    }
  }

  private func numericSettingRow(
    titleKey: String,
    text: Binding<String>,
    prompt: String,
    unit: String? = nil,
    disabled: Bool = false
  ) -> some View {
    HStack(spacing: 10) {
      Text(L10n.string(titleKey))
      Spacer()
      TextField("", text: text, prompt: Text(verbatim: prompt))
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
        .disabled(disabled)
        .accessibilityLabel(L10n.string(titleKey))
      if let unit {
        Text(verbatim: unit)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func queueToggleRow(
    titleKey: String,
    isOn: Binding<Bool>,
    text: Binding<String>
  ) -> some View {
    HStack(spacing: 10) {
      Toggle(L10n.string(titleKey), isOn: isOn)
      Spacer()
      TextField("", text: text, prompt: Text(verbatim: "1–10000"))
        .textFieldStyle(.roundedBorder)
        .font(.callout.monospacedDigit())
        .frame(width: 96)
        .disabled(!isOn.wrappedValue)
        .accessibilityLabel(L10n.string(titleKey))
    }
  }

  private func footerSummary(for config: SessionConfig) -> String {
    if config.version.isEmpty {
      return L10n.string("DHT/PEX/LPD locked in PT Safety")
    }
    return L10n.format(
      "%@ %@ · DHT/PEX/LPD locked in PT Safety",
      appState.selectedProfile.engine.displayName,
      config.version
    )
  }

  private func chooseDirectory(initialPath: String, onSelect: (String) -> Void) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L10n.string("Choose Folder")
    let trimmed = initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty,
      let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(trimmed)
    {
      panel.directoryURL = directoryURL
    }
    if panel.runModal() == .OK, let url = panel.url {
      onSelect(url.path)
    }
  }

  private var syncKey: ConfigSyncKey? {
    guard let config = appState.sessionConfig else { return nil }
    return ConfigSyncKey(
      profileID: appState.selectedProfileID,
      downloadDir: config.downloadDir,
      incompleteDirEnabled: config.incompleteDirEnabled,
      incompleteDir: config.incompleteDir,
      renamePartialFiles: config.renamePartialFiles,
      peerPort: config.peerPort,
      peerPortRandomOnStart: config.peerPortRandomOnStart,
      portForwardingEnabled: config.portForwardingEnabled,
      utpEnabled: config.utpEnabled,
      bittorrentProtocol: config.bittorrentProtocol,
      encryption: config.encryption,
      peerLimitGlobal: config.peerLimitGlobal,
      peerLimitPerTorrent: config.peerLimitPerTorrent,
      downloadQueueEnabled: config.downloadQueueEnabled,
      downloadQueueSize: config.downloadQueueSize,
      seedQueueEnabled: config.seedQueueEnabled,
      seedQueueSize: config.seedQueueSize,
      cacheSizeMB: config.cacheSizeMB,
      diskCacheAutomatic: config.diskCacheAutomatic
    )
  }

  private var isInputValid: Bool {
    DaemonSettingsValidationPolicy.isValid(
      downloadDir: downloadDir,
      incompleteDirEnabled: incompleteDirEnabled,
      incompleteDir: incompleteDir,
      peerPortRandomOnStart: peerPortRandomOnStart,
      peerPortText: peerPortText,
      peerLimitGlobalText: peerLimitGlobalText,
      peerLimitPerTorrentText: peerLimitPerTorrentText,
      downloadQueueEnabled: downloadQueueEnabled,
      downloadQueueSizeText: downloadQueueSizeText,
      seedQueueEnabled: seedQueueEnabled,
      seedQueueSizeText: seedQueueSizeText,
      cacheSizeMBText: cacheSizeMBText,
      diskCacheAutomatic: appState.selectedProfile.engine == .qbittorrent && diskCacheAutomatic
    )
  }

  private var currentDraft: DaemonSettingsDraft {
    DaemonSettingsDraft(
      downloadDir: downloadDir,
      incompleteDirEnabled: incompleteDirEnabled,
      incompleteDir: incompleteDir,
      renamePartialFiles: renamePartialFiles,
      peerPortText: peerPortText,
      peerPortRandomOnStart: peerPortRandomOnStart,
      portForwardingEnabled: portForwardingEnabled,
      utpEnabled: utpEnabled,
      encryption: encryption,
      peerLimitGlobalText: peerLimitGlobalText,
      peerLimitPerTorrentText: peerLimitPerTorrentText,
      downloadQueueEnabled: downloadQueueEnabled,
      downloadQueueSizeText: downloadQueueSizeText,
      seedQueueEnabled: seedQueueEnabled,
      seedQueueSizeText: seedQueueSizeText,
      cacheSizeMBText: cacheSizeMBText,
      bittorrentProtocol: bittorrentProtocol,
      diskCacheAutomatic: diskCacheAutomatic
    )
  }

  private var hasUnsavedChanges: Bool {
    DaemonSettingsDraftPolicy.hasUnsavedChanges(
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
    downloadDir = config.downloadDir
    incompleteDirEnabled = config.incompleteDirEnabled
    incompleteDir = config.incompleteDir
    renamePartialFiles = config.renamePartialFiles
    peerPortText = "\(config.peerPort)"
    peerPortRandomOnStart = config.peerPortRandomOnStart
    portForwardingEnabled = config.portForwardingEnabled
    utpEnabled = config.utpEnabled
    bittorrentProtocol = config.bittorrentProtocol
    encryption = config.encryption
    peerLimitGlobalText = "\(config.peerLimitGlobal)"
    peerLimitPerTorrentText = "\(config.peerLimitPerTorrent)"
    downloadQueueEnabled = config.downloadQueueEnabled
    downloadQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.downloadQueueSize
    )
    seedQueueEnabled = config.seedQueueEnabled
    seedQueueSizeText = DaemonSettingsValidationPolicy.draftQueueSizeText(
      for: config.seedQueueSize
    )
    cacheSizeMBText = "\(config.cacheSizeMB)"
    diskCacheAutomatic = config.diskCacheAutomatic
    lastSyncedDraft = DaemonSettingsDraft(from: config)
  }

  private func applyChanges() async -> Bool {
    guard
      let update = DaemonSettingsValidationPolicy.buildSessionUpdate(
        downloadDir: downloadDir,
        incompleteDirEnabled: incompleteDirEnabled,
        incompleteDir: incompleteDir,
        renamePartialFiles: renamePartialFiles,
        peerPortRandomOnStart: peerPortRandomOnStart,
        peerPortText: peerPortText,
        portForwardingEnabled: portForwardingEnabled,
        utpEnabled: utpEnabled,
        encryption: encryption,
        peerLimitGlobalText: peerLimitGlobalText,
        peerLimitPerTorrentText: peerLimitPerTorrentText,
        downloadQueueEnabled: downloadQueueEnabled,
        downloadQueueSizeText: downloadQueueSizeText,
        seedQueueEnabled: seedQueueEnabled,
        seedQueueSizeText: seedQueueSizeText,
        cacheSizeMBText: cacheSizeMBText,
        bittorrentProtocol: bittorrentProtocol,
        diskCacheAutomatic: appState.selectedProfile.engine == .qbittorrent
          ? diskCacheAutomatic : nil,
        baseline: appState.sessionConfig
      )
    else {
      return false
    }
    if update == SessionUpdate(), let config = appState.sessionConfig {
      syncDrafts(from: config)
      lastSyncedProfileID = appState.selectedProfileID
      notifyDirtyState()
      return true
    }
    let succeeded = await appState.updateDaemonSettings(update)
    if succeeded, let config = appState.sessionConfig {
      syncDrafts(from: config)
      lastSyncedProfileID = appState.selectedProfileID
      notifyDirtyState()
    }
    return succeeded
  }
}

// MARK: - Bandwidth Tab
