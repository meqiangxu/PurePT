import PurePTCore
import PurePTFoundationModels
import SwiftUI

/// Pro-gated iOS settings view for opt-in Ollama and OpenAI-compatible Ask PurePT providers.
struct ExternalAIProviderSettingsView: View {
  @Environment(\.colorScheme) private var colorScheme

  let hasProAccess: Bool
  let configStore: AskPurePTExternalProviderConfigStore
  let credentialStore: AskPurePTExternalProviderCredentialStore
  let httpTransport: any AskPurePTExternalHTTPTransport
  let onOpenProOptions: () -> Void

  @State private var configuration: AskPurePTExternalProviderConfiguration
  @State private var lastSavedOrigin: String?
  @State private var hasStoredAPIKey: Bool = false
  @State private var apiKeyInput: String = ""
  @State private var testTask: Task<Void, Never>?
  @State private var testState: ConnectionTestState = .idle
  @State private var statusBannerMessage: String?
  @State private var isShowingDisconnectConfirmation = false

  private enum ConnectionTestState: Equatable {
    case idle
    case testing
    case succeeded(AskPurePTExternalConnectionTestResult)
    case failed(String)
  }

  init(
    hasProAccess: Bool,
    configStore: AskPurePTExternalProviderConfigStore = AskPurePTExternalProviderConfigStore(),
    credentialStore: AskPurePTExternalProviderCredentialStore =
      AskPurePTExternalProviderCredentialStore(),
    httpTransport: any AskPurePTExternalHTTPTransport = URLSessionExternalHTTPTransport(),
    onOpenProOptions: @escaping () -> Void
  ) {
    self.hasProAccess = hasProAccess
    self.configStore = configStore
    self.credentialStore = credentialStore
    self.httpTransport = httpTransport
    self.onOpenProOptions = onOpenProOptions
    let loaded = configStore.loadConfiguration()
    _configuration = State(initialValue: loaded)
    _lastSavedOrigin = State(initialValue: loaded.normalizedOrigin)
  }

  var body: some View {
    List {
      if !hasProAccess {
        proGateSection
      } else {
        optInSection
        endpointSection
        credentialSection
        connectionTestSection
        disconnectSection
      }
      privacySection
    }
    .navigationTitle(L10n.string("External AI Providers"))
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      reloadState()
    }
    .onDisappear {
      cancelConnectionTest()
    }
    .onChange(of: configuration.kind) { _, newKind in
      resetTransientStateOnTargetChange()
      configuration.isEnabled = false
      configuration.endpointURLString = newKind.defaultEndpointURLString
      lastSavedOrigin = configuration.normalizedOrigin
      hasStoredAPIKey = credentialStore.hasAPIKey(
        for: newKind,
        endpointOrigin: configuration.normalizedOrigin
      )
      configStore.saveConfiguration(configuration)
    }
    .onChange(of: configuration.endpointURLString) { _, newValue in
      resetTransientStateOnTargetChange()
      if AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(newValue) {
        configuration.isEnabled = false
        hasStoredAPIKey = false
        statusBannerMessage = L10n.string(
          "Do not embed credentials or query parameters in the endpoint URL."
        )
        return
      }
      let newOrigin = configuration.normalizedOrigin
      if newOrigin != lastSavedOrigin {
        configuration.isEnabled = false
        lastSavedOrigin = newOrigin
        hasStoredAPIKey = credentialStore.hasAPIKey(
          for: configuration.kind,
          endpointOrigin: newOrigin
        )
      }
      configStore.saveConfiguration(configuration)
    }
    .onChange(of: configuration.modelName) { _, _ in
      resetTransientStateOnTargetChange()
      configStore.saveConfiguration(configuration)
    }
    .onChange(of: configuration.isEnabled) { _, _ in
      configStore.saveConfiguration(configuration)
    }
    .confirmationDialog(
      L10n.string("Disconnect External Provider?"),
      isPresented: $isShowingDisconnectConfirmation,
      titleVisibility: .visible
    ) {
      Button(L10n.string("Disconnect & Remove Key"), role: .destructive) {
        disconnectProvider()
      }
      Button(L10n.string("Cancel"), role: .cancel) {}
    } message: {
      Text(
        L10n.string(
          "Disables external AI sharing, clears the configured endpoint, and deletes stored "
            + "provider API keys from Keychain."
        )
      )
    }
  }

  private var proGateSection: some View {
    Section {
      VStack(alignment: .leading, spacing: 8) {
        Label(
          L10n.string("PurePT Mobile Pro Required"),
          systemImage: "sparkles"
        )
        .font(.headline)
        .foregroundStyle(MobileTheme.infoForeground.color(for: colorScheme))
        Text(
          L10n.string(
            "Configuring opt-in Ollama or OpenAI-compatible providers on iOS requires PurePT "
              + "Mobile Pro. Provider keys and choices are stored separately from StoreKit."
          )
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        Button {
          onOpenProOptions()
        } label: {
          Text(L10n.string("Upgrade to Pro"))
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .mobilePrimaryProminentButton()
      }
      .padding(.vertical, 4)
    } header: {
      Text(L10n.string("Mobile Pro"))
    }
  }

  private var optInSection: some View {
    Section {
      Toggle(isOn: $configuration.isEnabled) {
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.string("Allow Opt-In External Provider"))
          Text(
            L10n.string(
              "Off by default. Local failures never automatically route to an external provider."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }
      }
    } header: {
      Text(L10n.string("External Processing"))
    } footer: {
      Text(configuration.kind.billingNotice(locale: L10n.currentLocale))
    }
  }

  private var endpointSection: some View {
    Section {
      Picker(L10n.string("Provider Format"), selection: $configuration.kind) {
        ForEach(AskPurePTExternalProviderKind.allCases) { kind in
          Text(kind.displayName).tag(kind)
        }
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.string("Endpoint URL"))
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField(
          configuration.kind.defaultEndpointURLString,
          text: $configuration.endpointURLString
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.string("Model Name"))
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField(
          configuration.kind == .ollama ? "llama3.2" : "gpt-4o-mini",
          text: $configuration.modelName
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      }

      if !configuration.redactedEndpointLabel.isEmpty {
        LabeledContent(L10n.string("Destination"), value: configuration.redactedEndpointLabel)
      }
    } header: {
      Text(L10n.string("Destination & Model"))
    } footer: {
      Text(
        L10n.string(
          "PurePT sends requests only to this explicit endpoint and never silently substitutes "
            + "another address."
        )
      )
    }
  }

  private var credentialSection: some View {
    Section {
      LabeledContent(L10n.string("Keychain API Key")) {
        MobileLabeledStatusValue(
          hasStoredAPIKey ? L10n.string("Stored") : L10n.string("Not Set"),
          systemImage: hasStoredAPIKey ? "lock.shield.fill" : "key.slash"
        )
        .foregroundStyle(
          hasStoredAPIKey
            ? MobileTheme.successForeground.color(for: colorScheme)
            : .secondary
        )
      }

      SecureField(
        hasStoredAPIKey
          ? L10n.string("Enter new API key to replace")
          : L10n.string("Enter API key (stored in Keychain)"),
        text: $apiKeyInput
      )
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()

      Button {
        saveAPIKey()
      } label: {
        Text(
          hasStoredAPIKey
            ? L10n.string("Replace API Key")
            : L10n.string("Save API Key")
        )
      }
      .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

      if hasStoredAPIKey {
        Button(role: .destructive) {
          removeAPIKey()
        } label: {
          Text(L10n.string("Remove API Key"))
        }
      }

      if let statusBannerMessage {
        Text(statusBannerMessage)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    } header: {
      Text(L10n.string("API Key (Keychain Only)"))
    } footer: {
      Text(
        L10n.string(
          "Stored strictly in Keychain. API keys are excluded from prompts, logs, diagnostics, "
            + "and configuration sync."
        )
      )
    }
  }

  private var connectionTestSection: some View {
    Section {
      if case .testing = testState {
        HStack(spacing: 8) {
          ProgressView()
          Text(L10n.string("Testing connection with synthetic input..."))
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        Button(role: .cancel) {
          cancelConnectionTest()
        } label: {
          Text(L10n.string("Cancel Test"))
        }
      } else {
        Button {
          startConnectionTest()
        } label: {
          Label(
            L10n.string("Test Connection (Synthetic Input)"),
            systemImage: "waveform.path.ecg"
          )
        }
      }

      switch testState {
      case .idle, .testing:
        EmptyView()
      case .succeeded(let result):
        Label(
          L10n.format(
            "Connected to %@ (%@) in %lld ms using synthetic input only.",
            result.endpointHost,
            result.modelName,
            Int64(result.latencyMilliseconds)
          ),
          systemImage: "checkmark.circle.fill"
        )
        .font(.caption)
        .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
      case .failed(let message):
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }
    } header: {
      Text(L10n.string("Connection Test"))
    }
  }

  private var disconnectSection: some View {
    Section {
      Button(role: .destructive) {
        isShowingDisconnectConfirmation = true
      } label: {
        Text(L10n.string("Disconnect Provider"))
      }
    }
  }

  private var privacySection: some View {
    Section {
      Text(
        L10n.string(
          "Every external request requires reviewing a minimized, redacted preview and approving "
            + "it explicitly. Raw task names, infohashes, server addresses, tracker details, and "
            + "RPC secrets are never included."
        )
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    } header: {
      Text(L10n.string("Data Minimization & Approval"))
    }
  }

  private func reloadState() {
    configuration = configStore.loadConfiguration()
    lastSavedOrigin = configuration.normalizedOrigin
    hasStoredAPIKey = credentialStore.hasAPIKey(
      for: configuration.kind,
      endpointOrigin: configuration.normalizedOrigin
    )
  }

  private func resetTransientStateOnTargetChange() {
    cancelConnectionTest()
    if testState != .idle {
      testState = .idle
    }
    statusBannerMessage = nil
  }

  private func saveAPIKey() {
    let candidate = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !candidate.isEmpty else { return }
    let origin = configuration.normalizedOrigin
    guard origin != nil else {
      statusBannerMessage = L10n.string(
        "Enter a valid endpoint URL before saving an API key."
      )
      return
    }
    do {
      if hasStoredAPIKey {
        try credentialStore.replaceAPIKey(
          candidate,
          for: configuration.kind,
          endpointOrigin: origin
        )
        statusBannerMessage = L10n.string("API key replaced in Keychain.")
      } else {
        try credentialStore.saveAPIKey(
          candidate,
          for: configuration.kind,
          endpointOrigin: origin
        )
        statusBannerMessage = L10n.string("API key saved in Keychain.")
      }
      apiKeyInput = ""
      hasStoredAPIKey = credentialStore.hasAPIKey(
        for: configuration.kind,
        endpointOrigin: origin
      )
    } catch {
      statusBannerMessage = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
    }
  }

  private func removeAPIKey() {
    let origin = configuration.normalizedOrigin
    do {
      try credentialStore.removeAPIKey(for: configuration.kind, endpointOrigin: origin)
      hasStoredAPIKey = false
      apiKeyInput = ""
      statusBannerMessage = L10n.string("API key removed from Keychain.")
    } catch {
      statusBannerMessage = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
    }
  }

  private func disconnectProvider() {
    cancelConnectionTest()
    do {
      configuration = try configStore.disconnect(credentialStore: credentialStore)
      lastSavedOrigin = configuration.normalizedOrigin
      hasStoredAPIKey = false
      apiKeyInput = ""
      testState = .idle
      statusBannerMessage = L10n.string("Provider disconnected and stored keys removed.")
    } catch {
      configuration = configStore.loadConfiguration()
      lastSavedOrigin = configuration.normalizedOrigin
      hasStoredAPIKey = credentialStore.hasAPIKey(
        for: configuration.kind,
        endpointOrigin: configuration.normalizedOrigin
      )
      apiKeyInput = ""
      testState = .idle
      statusBannerMessage = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
    }
  }

  private func startConnectionTest() {
    cancelConnectionTest()
    let snapshot = configuration
    let store = credentialStore
    let transport = httpTransport
    testState = .testing
    testTask = Task {
      do {
        let result = try await AskPurePTExternalProviderAdapter.testConnection(
          configuration: snapshot,
          credentialStore: store,
          transport: transport
        )
        guard !Task.isCancelled else { return }
        testState = .succeeded(result)
      } catch {
        guard !Task.isCancelled else { return }
        let safeMessage = AskPurePTTextSanitizer.sanitizeLogText(error.localizedDescription)
        testState = .failed(safeMessage)
      }
      testTask = nil
    }
  }

  private func cancelConnectionTest() {
    testTask?.cancel()
    testTask = nil
    if case .testing = testState {
      testState = .idle
    }
  }
}
