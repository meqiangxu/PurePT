import PurePTCore
import SwiftUI

struct PushNotificationSettingsSection: View {
  @Environment(AppState.self) private var appState

  @State private var editingChannel: PushChannelConfig?
  @State private var isPresentingAddSheet: Bool = false
  @State private var channelErrorMessage: String?

  var body: some View {
    @Bindable var state = appState

    Section("Push & Webhooks") {
      Toggle(isOn: $state.pushNotificationSettings.isEnabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Enable outgoing push & webhook notifications")
            .font(.headline)
          Text(
            """
            Desktop and push notifications fire while PurePT is running \
            (ideal for Mac mini or always-on Macs).
            """
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      if appState.pushNotificationSettings.isEnabled {
        channelsSubsection
        triggersSubsection
        cooldownSubsection
      }

      if let channelErrorMessage {
        Text(channelErrorMessage)
          .font(.caption)
          .foregroundStyle(.red)
      } else if let deliveryError = appState.lastPushDeliveryError {
        Text(deliveryError)
          .font(.caption)
          .foregroundStyle(.orange)
      }

      Text(
        """
        Webhook URLs, bot tokens, and API keys are stored exclusively in macOS Keychain. \
        Tracker passkeys and credentials are automatically redacted before sending.
        """
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
    .sheet(isPresented: $isPresentingAddSheet) {
      PushChannelEditorSheet(existingChannel: nil)
        .environment(appState)
    }
    .sheet(item: $editingChannel) { channel in
      PushChannelEditorSheet(existingChannel: channel)
        .environment(appState)
    }
  }

  @ViewBuilder
  private var channelsSubsection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Channels")
          .font(.subheadline.weight(.semibold))
        Spacer()
        Button("Add Channel…") {
          channelErrorMessage = nil
          isPresentingAddSheet = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if appState.pushNotificationSettings.channels.isEmpty {
        Text("No push channels configured yet.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        ForEach(appState.pushNotificationSettings.channels) { channel in
          channelRow(for: channel)
        }
      }
    }
  }

  @ViewBuilder
  private func channelRow(for channel: PushChannelConfig) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Image(systemName: channel.kind.symbolName)
          .foregroundStyle(channel.isEnabled ? .blue : .secondary)
          .frame(width: 16)

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(channel.name.isEmpty ? channel.kind.displayName : channel.name)
              .font(.callout.weight(.medium))
            Text(channel.kind.displayName)
              .font(.caption2)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(.quaternary, in: Capsule())
              .foregroundStyle(.secondary)
          }
        }

        Spacer()

        Toggle(
          "",
          isOn: Binding(
            get: { channel.isEnabled },
            set: { appState.setPushChannelEnabled($0, id: channel.id) }
          )
        )
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityLabel(L10n.string("Channel Enabled"))

        if appState.pushTestingChannelIDs.contains(channel.id) {
          ProgressView()
            .controlSize(.small)
        } else {
          Button("Send Test") {
            channelErrorMessage = nil
            Task {
              await appState.sendTestPushNotification(for: channel.id)
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(appState.restoreSafetyHold.isPushChannelHeld(channel.id))
        }

        Button(
          appState.restoreSafetyHold.isPushChannelHeld(channel.id)
            ? L10n.string("Review…") : L10n.string("Edit")
        ) {
          channelErrorMessage = nil
          editingChannel = channel
        }
        .buttonStyle(.bordered)
        .controlSize(.small)

        Button("Remove", role: .destructive) {
          do {
            channelErrorMessage = nil
            try appState.deletePushChannel(id: channel.id)
          } catch {
            channelErrorMessage = SensitiveTextRedactor.redactSensitiveText(
              error.localizedDescription
            )
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if appState.restoreSafetyHold.isPushChannelHeld(channel.id) {
        HStack(spacing: 6) {
          Image(systemName: "hand.raised.fill")
            .foregroundStyle(.orange)
          Text(
            channel.kind.supportsDestinationConfirmation
              ? L10n.string(
                "Paused after restore. Enter fresh secrets or confirm its "
                  + "existing destination first."
              )
              : L10n.string("Paused after restore. Enter fresh secrets to resume this channel.")
          )
          .font(.caption)
          .foregroundStyle(.orange)
        }
        .padding(.leading, 24)
      }

      if let failure = appState.pushCredentialFailures[channel.id] {
        HStack(spacing: 6) {
          Image(systemName: "key.slash.fill")
            .foregroundStyle(.orange)
          Text(failure.redactedMessage)
            .font(.caption)
            .foregroundStyle(.orange)
            .lineLimit(2)
          Spacer()
          Button(L10n.string("Retry Access")) {
            _ = appState.retryPushChannelCredentialAccess(for: channel.id)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
        .padding(.leading, 24)
      }

      if let result = appState.pushTestResultsByChannelID[channel.id],
        appState.pushCredentialFailures[channel.id] == nil
      {
        HStack(spacing: 4) {
          Image(
            systemName: result.succeeded
              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(result.succeeded ? .green : .orange)
          Text(result.message)
            .font(.caption)
            .foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
        }
        .padding(.leading, 24)
      }
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var triggersSubsection: some View {
    @Bindable var state = appState

    Toggle(
      "Download Completed",
      isOn: $state.pushNotificationSettings.triggers.notifyOnDownloadCompleted
    )

    Toggle(
      "Persistent Tracker Error",
      isOn: $state.pushNotificationSettings.triggers.notifyOnPersistentTrackerError
    )

    if appState.pushNotificationSettings.triggers.notifyOnPersistentTrackerError {
      Stepper(
        value: $state.pushNotificationSettings.triggers.trackerErrorGraceMinutes,
        in: 0...120,
        step: 1
      ) {
        Text(
          L10n.format(
            "Tracker error grace window: %lld min",
            Int64(appState.pushNotificationSettings.triggers.trackerErrorGraceMinutes)
          )
        )
        .font(.caption)
      }
      .padding(.leading, 16)
    }

    Toggle(
      "Port Unreachable",
      isOn: $state.pushNotificationSettings.triggers.notifyOnPortUnreachable
    )

    Toggle(
      "Disk Free Space Below Threshold",
      isOn: $state.pushNotificationSettings.triggers.notifyOnLowDiskSpace
    )

    if appState.pushNotificationSettings.triggers.notifyOnLowDiskSpace {
      HStack {
        Text("Low disk space threshold (GB)")
          .font(.caption)
        Spacer()
        TextField(
          "20",
          value: $state.pushNotificationSettings.triggers.lowDiskSpaceThresholdGB,
          format: .number
        )
        .textFieldStyle(.roundedBorder)
        .frame(width: 80)
        .multilineTextAlignment(.trailing)
      }
      .padding(.leading, 16)
    }

    Toggle(
      "H&R Requirement Satisfied",
      isOn: $state.pushNotificationSettings.triggers.notifyOnHitAndRunSatisfied
    )

    Toggle(
      "Daemon Disconnected",
      isOn: $state.pushNotificationSettings.triggers.notifyOnDaemonDisconnected
    )
  }

  @ViewBuilder
  private var cooldownSubsection: some View {
    @Bindable var state = appState

    Stepper(
      value: $state.pushNotificationSettings.cooldownMinutes,
      in: 0...1440,
      step: 5
    ) {
      VStack(alignment: .leading, spacing: 2) {
        Text(
          L10n.format(
            "Alert cooldown: %lld min",
            Int64(appState.pushNotificationSettings.cooldownMinutes)
          )
        )
        Text("Deduplicates repeated alerts per server, torrent, and event type.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }
}

struct PushChannelEditorSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  private let existingChannel: PushChannelConfig?

  @State private var config: PushChannelConfig
  @State private var secrets: PushChannelSecrets
  @State private var validationMessage: String?
  @State private var saveErrorMessage: String?
  @State private var didFailLoadingSecrets: Bool = false
  @State private var destinationInspection: PushChannelDestinationInspection?
  @State private var destinationSummaryError: String?
  @State private var testResult: PushDeliveryResult?
  @State private var isTesting: Bool = false

  private var isHeldAfterRestore: Bool {
    existingChannel.map { appState.restoreSafetyHold.isPushChannelHeld($0.id) } ?? false
  }

  init(existingChannel: PushChannelConfig?) {
    self.existingChannel = existingChannel
    self._config = State(initialValue: existingChannel ?? PushChannelConfig())
    self._secrets = State(initialValue: PushChannelSecrets())
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        if isHeldAfterRestore {
          Section(L10n.string("Post-restore destination review")) {
            Text(
              (existingChannel?.kind.supportsDestinationConfirmation ?? false)
                ? L10n.string(
                  "Paused after restore. Enter fresh secrets below and save, or inspect and "
                    + "confirm the existing Keychain destination."
                )
                : L10n.string(
                  "Paused after restore. Stored recipient cannot be verified without exposing "
                    + "secrets. Enter fresh secrets below and save."
                )
            )
            .font(.caption)
            .foregroundStyle(.orange)
            if let destinationInspection {
              Text(verbatim: destinationInspection.summary)
                .font(.caption.monospaced())
              if !destinationInspection.canConfirmStoredDestination {
                Text(
                  L10n.string(
                    "This provider does not expose a verifiable recipient. Enter fresh secrets "
                      + "below and save to resume this channel."
                  )
                )
                .font(.caption)
                .foregroundStyle(.orange)
              }
            }
            if let destinationSummaryError {
              Text(destinationSummaryError)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
              Button(L10n.string("Inspect Stored Destination")) {
                inspectStoredDestination()
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              if let fingerprint = destinationInspection?.approvalFingerprint,
                destinationInspection?.canConfirmStoredDestination == true,
                !appState.restoreSafetyHold.holdAllAfterCorruptState
              {
                Button(L10n.string("Confirm Stored Destination")) {
                  if let existingChannel {
                    if appState.confirmRestoredPushChannelDestination(
                      id: existingChannel.id, expectedFingerprint: fingerprint
                    ) {
                      dismiss()
                    } else {
                      destinationInspection = nil
                      destinationSummaryError = L10n.string(
                        "The stored destination changed or could not be verified. "
                          + "Inspect again or enter fresh secrets below."
                      )
                    }
                  }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
            }
          }
        }

        Section("Channel") {
          Picker("Provider", selection: $config.kind) {
            ForEach(PushProviderKind.allCases) { kind in
              Label(kind.displayName, systemImage: kind.symbolName).tag(kind)
            }
          }
          TextField("Channel Name", text: $config.name)
          Toggle("Enabled", isOn: $config.isEnabled)
        }

        providerSpecificSection

        if let validationMessage {
          Section {
            Text(validationMessage)
              .font(.caption)
              .foregroundStyle(.red)
          }
        }

        if let saveErrorMessage {
          Section {
            Text(saveErrorMessage)
              .font(.caption)
              .foregroundStyle(.red)
          }
        }

        if let testResult {
          Section {
            HStack(spacing: 6) {
              Image(
                systemName: testResult.succeeded
                  ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
              )
              .foregroundStyle(testResult.succeeded ? .green : .orange)
              Text(testResult.message)
                .font(.caption)
                .foregroundStyle(testResult.succeeded ? Color.primary : Color.orange)
            }
          }
        }
      }
      .formStyle(.grouped)

      Divider()

      HStack {
        Button("Send Test Notification") {
          runTestNotification()
        }
        .disabled(isTesting)

        if isTesting {
          ProgressView()
            .controlSize(.small)
        }

        Spacer()

        Button("Cancel") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        if didFailLoadingSecrets {
          Button(L10n.string("Retry Access")) {
            loadExistingSecretsIfNeeded()
          }
          .buttonStyle(.bordered)
        }

        Button("Save") {
          saveChannel()
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
      }
      .padding(16)
    }
    .frame(width: 520, height: 540)
    .onChange(of: config.kind) { _, _ in
      destinationInspection = nil
      destinationSummaryError = nil
    }
    .onChange(of: config.ntfyAuthMode) { _, _ in
      destinationInspection = nil
      destinationSummaryError = nil
    }
    .onAppear {
      loadExistingSecretsIfNeeded()
    }
  }

  @ViewBuilder
  private var providerSpecificSection: some View {
    switch config.kind {
    case .bark:
      Section("Bark Configuration") {
        TextField("Server URL", text: $secrets.barkServerURL, prompt: Text("https://api.day.app"))
        SecureField("Device Key", text: $secrets.barkDeviceKey)
        TextField("Group", text: $config.barkGroup)
        TextField("Sound (optional)", text: $config.barkSound)
        Picker("Notification Level", selection: $config.barkLevel) {
          ForEach(BarkNotificationLevel.allCases) { level in
            Text(level.displayName).tag(level)
          }
        }
      }

    case .telegram:
      Section("Telegram Bot Configuration") {
        SecureField("Bot Token", text: $secrets.telegramBotToken)
        SecureField("Chat ID", text: $secrets.telegramChatID)
        Picker("Parse Mode", selection: $config.telegramParseMode) {
          ForEach(TelegramParseMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        Toggle("Disable Notification Sound", isOn: $config.telegramDisableNotification)
      }

    case .ntfy:
      Section("ntfy Configuration") {
        TextField("Server URL", text: $secrets.ntfyServerURL, prompt: Text("https://ntfy.sh"))
        SecureField("Topic", text: $secrets.ntfyTopic)
        Picker("Priority", selection: $config.ntfyPriority) {
          ForEach(NtfyPriority.allCases) { priority in
            Text(priority.displayName).tag(priority)
          }
        }
        TextField("Tags (comma-separated, optional)", text: $config.ntfyTags)
        Picker("Authentication", selection: $config.ntfyAuthMode) {
          ForEach(NtfyAuthMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        if config.ntfyAuthMode == .basic {
          TextField("Username", text: $secrets.ntfyUsername)
        }
        if config.ntfyAuthMode != .none {
          SecureField("Token or Password", text: $secrets.ntfyPasswordOrToken)
        }
      }

    case .pushover:
      Section("Pushover Configuration") {
        SecureField("Application API Token", text: $secrets.pushoverAppToken)
        SecureField("User / Group Key", text: $secrets.pushoverUserKey)
        Picker("Priority", selection: $config.pushoverPriority) {
          ForEach(PushoverPriority.allCases) { priority in
            Text(priority.displayName).tag(priority)
          }
        }
      }

    case .genericWebhook:
      Section("Webhook Configuration") {
        SecureField("Webhook URL", text: $secrets.webhookURL)
        Picker("Payload Preset", selection: $config.webhookPreset) {
          ForEach(GenericWebhookPreset.allCases) { preset in
            Text(preset.displayName).tag(preset)
          }
        }
        .onChange(of: config.webhookPreset) { _, newPreset in
          config.webhookPayloadTemplate = newPreset.defaultPayloadTemplate
        }

        VStack(alignment: .leading, spacing: 4) {
          Text("JSON Payload Template (optional)")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextEditor(text: $config.webhookPayloadTemplate)
            .font(.system(size: 11, design: .monospaced))
            .frame(minHeight: 72)
            .overlay(
              RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
            )
        }

        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("Custom Headers")
              .font(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            Button("Add Header") {
              secrets.webhookCustomHeaders.append(PushWebhookHeader())
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          ForEach($secrets.webhookCustomHeaders) { $header in
            HStack(spacing: 6) {
              TextField("Header", text: $header.name)
              SecureField("Value", text: $header.value)
              Button {
                let id = header.id
                secrets.webhookCustomHeaders.removeAll { $0.id == id }
              } label: {
                Image(systemName: "minus.circle.fill")
              }
              .buttonStyle(.plain)
              .foregroundStyle(.red)
              .accessibilityLabel(L10n.string("Remove Header"))
            }
          }
        }
      }
    }
  }

  private func loadExistingSecretsIfNeeded() {
    guard let existingChannel else { return }
    // Keep masked secret fields empty for restored channels until explicitly replaced or confirmed.
    guard !isHeldAfterRestore else { return }
    do {
      secrets = try appState.loadPushChannelSecrets(for: existingChannel.id)
      didFailLoadingSecrets = false
      saveErrorMessage = nil
    } catch {
      didFailLoadingSecrets = true
      saveErrorMessage = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    }
  }

  private func inspectStoredDestination() {
    guard let existingChannel else { return }
    destinationInspection = nil
    destinationSummaryError = nil
    do {
      destinationInspection = try appState.loadPushChannelDestinationInspection(
        for: existingChannel.id)
    } catch {
      destinationSummaryError = SensitiveTextRedactor.redactSensitiveText(
        error.localizedDescription)
    }
  }

  static func canPreserveSecrets(
    existing: PushChannelConfig?, draft: PushChannelConfig, secrets: PushChannelSecrets
  ) -> Bool {
    existing?.kind == draft.kind && existing?.ntfyAuthMode == draft.ntfyAuthMode
      && secrets == PushChannelSecrets()
  }

  private func validateDraft(preservingSecrets: Bool = false) -> Bool {
    validationMessage = nil
    if config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      validationMessage = PushValidationError.missingChannelName.localizedDescription
      return false
    }
    if !preservingSecrets,
      let secretError = secrets.validate(for: config.kind, ntfyAuthMode: config.ntfyAuthMode)
    {
      validationMessage = secretError.localizedDescription
      return false
    }
    if config.kind == .genericWebhook {
      let template = config.webhookPayloadTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
      if !template.isEmpty {
        let preview = RedactedPushEvent(
          sanitizing: PushNotificationEvent(
            eventType: .downloadCompleted,
            severity: .info,
            serverID: UUID(),
            serverName: "Server",
            torrentName: "Test",
            title: "Title",
            subtitle: "Subtitle",
            body: "Body"
          )
        )
        let rendered = PushAdapterBuilder.renderWebhookTemplate(template, event: preview)
        if (try? JSONSerialization.jsonObject(with: Data(rendered.utf8))) == nil {
          validationMessage = PushValidationError.invalidWebhookTemplate.localizedDescription
          return false
        }
      }
    }
    return true
  }

  private func runTestNotification() {
    saveErrorMessage = nil
    testResult = nil
    guard validateDraft() else { return }
    isTesting = true
    Task {
      let result = await appState.sendTestPushNotification(config: config, secrets: secrets)
      isTesting = false
      testResult = result
    }
  }

  static func shouldReplaceSecrets(
    didFailLoadingSecrets: Bool,
    isHeldAfterRestore: Bool,
    hasCredentialFailure: Bool,
    hasDestinationSummaryError: Bool
  ) -> Bool {
    didFailLoadingSecrets || isHeldAfterRestore || hasCredentialFailure
      || hasDestinationSummaryError
  }

  private func saveChannel() {
    saveErrorMessage = nil
    if didFailLoadingSecrets,
      Self.canPreserveSecrets(existing: existingChannel, draft: config, secrets: secrets)
    {
      guard validateDraft(preservingSecrets: true) else { return }
      appState.savePushChannelMetadata(config)
      dismiss()
      return
    }
    guard validateDraft() else { return }
    let shouldReplace = Self.shouldReplaceSecrets(
      didFailLoadingSecrets: didFailLoadingSecrets,
      isHeldAfterRestore: isHeldAfterRestore,
      hasCredentialFailure: appState.pushCredentialFailures[config.id] != nil,
      hasDestinationSummaryError: destinationSummaryError != nil
    )
    do {
      if shouldReplace {
        try appState.replacePushChannel(config, secrets: secrets)
      } else {
        try appState.savePushChannel(config, secrets: secrets)
      }
      dismiss()
    } catch {
      saveErrorMessage = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    }
  }
}
