import PurePTCore
import PurePTFoundationModels
import SwiftUI

/// Testable state container driving `ExternalAIProviderSettingsView` transitions.
@MainActor
struct ExternalAIProviderSettingsState {
  var configuration: AskPurePTExternalProviderConfiguration
  var lastSavedOrigin: String?
  var hasUnsafeEndpointDraft: Bool = false
  var hasStoredAPIKey: Bool = false
  var statusBannerMessage: String?

  init(configuration: AskPurePTExternalProviderConfiguration) {
    self.configuration = configuration
    self.lastSavedOrigin = configuration.normalizedOrigin
    self.hasUnsafeEndpointDraft =
      AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
        configuration.endpointURLString
      )
  }

  mutating func reload(
    configStore: AskPurePTExternalProviderConfigStore,
    credentialStore: AskPurePTExternalProviderCredentialStore
  ) {
    let loaded = configStore.loadConfiguration()
    configuration = loaded
    lastSavedOrigin = loaded.normalizedOrigin
    let isUnsafe = AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
      loaded.endpointURLString
    )
    hasUnsafeEndpointDraft = isUnsafe
    hasStoredAPIKey =
      isUnsafe
      ? false
      : credentialStore.hasAPIKey(
        for: loaded.kind,
        endpointOrigin: loaded.normalizedOrigin
      )
  }

  mutating func handleKindChange(
    _ newKind: AskPurePTExternalProviderKind,
    configStore: AskPurePTExternalProviderConfigStore,
    credentialStore: AskPurePTExternalProviderCredentialStore
  ) {
    statusBannerMessage = nil
    hasUnsafeEndpointDraft = false
    configuration.kind = newKind
    configuration.isEnabled = false
    configuration.endpointURLString = newKind.defaultEndpointURLString
    lastSavedOrigin = configuration.normalizedOrigin
    hasStoredAPIKey = credentialStore.hasAPIKey(
      for: newKind,
      endpointOrigin: configuration.normalizedOrigin
    )
    configStore.saveConfiguration(configuration)
  }

  mutating func handleEndpointChange(
    _ newValue: String,
    configStore: AskPurePTExternalProviderConfigStore,
    credentialStore: AskPurePTExternalProviderCredentialStore
  ) {
    configuration.endpointURLString = newValue
    statusBannerMessage = nil
    if AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(newValue) {
      configuration.isEnabled = false
      hasStoredAPIKey = false
      hasUnsafeEndpointDraft = true
      statusBannerMessage = L10n.string(
        "Do not embed credentials or query parameters in the endpoint URL."
      )
      configStore.persistDisabledState()
      return
    }
    let newOrigin = configuration.normalizedOrigin
    let shouldRefreshKey = newOrigin != lastSavedOrigin || hasUnsafeEndpointDraft
    if newOrigin != lastSavedOrigin {
      configuration.isEnabled = false
      lastSavedOrigin = newOrigin
    }
    if shouldRefreshKey {
      hasStoredAPIKey = credentialStore.hasAPIKey(
        for: configuration.kind,
        endpointOrigin: newOrigin
      )
    }
    hasUnsafeEndpointDraft = false
    configStore.saveConfiguration(configuration)
  }

  mutating func handleModelNameChange(configStore: AskPurePTExternalProviderConfigStore) {
    if hasUnsafeEndpointDraft
      || AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
        configuration.endpointURLString
      )
    {
      hasUnsafeEndpointDraft = true
      if statusBannerMessage == nil {
        statusBannerMessage = L10n.string(
          "Do not embed credentials or query parameters in the endpoint URL."
        )
      }
      return
    }
    statusBannerMessage = nil
    configStore.saveConfiguration(configuration)
  }

  mutating func handleEnabledChange(
    _ isEnabled: Bool,
    configStore: AskPurePTExternalProviderConfigStore
  ) {
    if AskPurePTExternalProviderConfiguration.containsUnsafeURLComponents(
      configuration.endpointURLString
    ) {
      configuration.isEnabled = false
      hasUnsafeEndpointDraft = true
      if isEnabled || statusBannerMessage == nil {
        statusBannerMessage = L10n.string(
          "Do not embed credentials or query parameters in the endpoint URL."
        )
      }
      configStore.persistDisabledState()
      return
    }
    configuration.isEnabled = isEnabled
    configStore.saveConfiguration(configuration)
  }
}

/// Pro-gated iOS settings view for opt-in Ollama and OpenAI-compatible Ask PurePT providers.
struct ExternalAIProviderSettingsView: View {
  @Environment(\.colorScheme) private var colorScheme

  let hasProAccess: Bool
  let configStore: AskPurePTExternalProviderConfigStore
  let credentialStore: AskPurePTExternalProviderCredentialStore
  let httpTransport: any AskPurePTExternalHTTPTransport
  let onOpenProOptions: () -> Void

  @State private var settingsState: ExternalAIProviderSettingsState
  @State private var apiKeyInput: String = ""
  @State private var testTask: Task<Void, Never>?
  @State private var testState: ConnectionTestState = .idle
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
    _settingsState = State(initialValue: ExternalAIProviderSettingsState(configuration: loaded))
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
    .onChange(of: settingsState.configuration.kind) { _, newKind in
      resetConnectionTestState()
      settingsState.handleKindChange(
        newKind,
        configStore: configStore,
        credentialStore: credentialStore
      )
    }
    .onChange(of: settingsState.configuration.endpointURLString) { _, newValue in
      resetConnectionTestState()
      settingsState.handleEndpointChange(
        newValue,
        configStore: configStore,
        credentialStore: credentialStore
      )
    }
    .onChange(of: settingsState.configuration.modelName) { _, _ in
      resetConnectionTestState()
      settingsState.handleModelNameChange(configStore: configStore)
    }
    .onChange(of: settingsState.configuration.isEnabled) { _, newValue in
      settingsState.handleEnabledChange(newValue, configStore: configStore)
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
      Toggle(isOn: $settingsState.configuration.isEnabled) {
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
      .disabled(settingsState.hasUnsafeEndpointDraft)
    } header: {
      Text(L10n.string("External Processing"))
    } footer: {
      Text(settingsState.configuration.kind.billingNotice(locale: L10n.currentLocale))
    }
  }

  private var endpointSection: some View {
    Section {
      Picker(L10n.string("Provider Format"), selection: $settingsState.configuration.kind) {
        ForEach(AskPurePTExternalProviderKind.allCases) { kind in
          Text(kind.displayName).tag(kind)
        }
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.string("Endpoint URL"))
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField(
          settingsState.configuration.kind.defaultEndpointURLString,
          text: $settingsState.configuration.endpointURLString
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
          settingsState.configuration.kind == .ollama ? "llama3.2" : "gpt-4o-mini",
          text: $settingsState.configuration.modelName
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      }

      if !settingsState.configuration.redactedEndpointLabel.isEmpty {
        LabeledContent(
          L10n.string("Destination"),
          value: settingsState.configuration.redactedEndpointLabel
        )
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
          settingsState.hasStoredAPIKey ? L10n.string("Stored") : L10n.string("Not Set"),
          systemImage: settingsState.hasStoredAPIKey ? "lock.shield.fill" : "key.slash"
        )
        .foregroundStyle(
          settingsState.hasStoredAPIKey
            ? MobileTheme.successForeground.color(for: colorScheme)
            : .secondary
        )
      }

      SecureField(
        settingsState.hasStoredAPIKey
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
          settingsState.hasStoredAPIKey
            ? L10n.string("Replace API Key")
            : L10n.string("Save API Key")
        )
      }
      .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

      if settingsState.hasStoredAPIKey {
        Button(role: .destructive) {
          removeAPIKey()
        } label: {
          Text(L10n.string("Remove API Key"))
        }
      }

      if let statusBannerMessage = settingsState.statusBannerMessage {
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
    settingsState.reload(configStore: configStore, credentialStore: credentialStore)
  }

  private func resetConnectionTestState() {
    cancelConnectionTest()
    if testState != .idle {
      testState = .idle
    }
  }

  private func saveAPIKey() {
    let candidate = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !candidate.isEmpty else { return }
    let origin = settingsState.configuration.normalizedOrigin
    guard origin != nil else {
      settingsState.statusBannerMessage = L10n.string(
        "Enter a valid endpoint URL before saving an API key."
      )
      return
    }
    do {
      if settingsState.hasStoredAPIKey {
        try credentialStore.replaceAPIKey(
          candidate,
          for: settingsState.configuration.kind,
          endpointOrigin: origin
        )
        settingsState.statusBannerMessage = L10n.string("API key replaced in Keychain.")
      } else {
        try credentialStore.saveAPIKey(
          candidate,
          for: settingsState.configuration.kind,
          endpointOrigin: origin
        )
        settingsState.statusBannerMessage = L10n.string("API key saved in Keychain.")
      }
      apiKeyInput = ""
      settingsState.hasStoredAPIKey = credentialStore.hasAPIKey(
        for: settingsState.configuration.kind,
        endpointOrigin: origin
      )
    } catch {
      settingsState.statusBannerMessage = AskPurePTTextSanitizer.sanitizeLogText(
        error.localizedDescription
      )
    }
  }

  private func removeAPIKey() {
    let origin = settingsState.configuration.normalizedOrigin
    do {
      try credentialStore.removeAPIKey(
        for: settingsState.configuration.kind,
        endpointOrigin: origin
      )
      settingsState.hasStoredAPIKey = false
      apiKeyInput = ""
      settingsState.statusBannerMessage = L10n.string("API key removed from Keychain.")
    } catch {
      settingsState.statusBannerMessage = AskPurePTTextSanitizer.sanitizeLogText(
        error.localizedDescription
      )
    }
  }

  private func disconnectProvider() {
    cancelConnectionTest()
    do {
      let reset = try configStore.disconnect(credentialStore: credentialStore)
      settingsState.configuration = reset
      settingsState.lastSavedOrigin = reset.normalizedOrigin
      settingsState.hasUnsafeEndpointDraft = false
      settingsState.hasStoredAPIKey = false
      apiKeyInput = ""
      testState = .idle
      settingsState.statusBannerMessage = L10n.string(
        "Provider disconnected and stored keys removed."
      )
    } catch {
      settingsState.reload(configStore: configStore, credentialStore: credentialStore)
      apiKeyInput = ""
      testState = .idle
      settingsState.statusBannerMessage = AskPurePTTextSanitizer.sanitizeLogText(
        error.localizedDescription
      )
    }
  }

  private func startConnectionTest() {
    cancelConnectionTest()
    let snapshot = settingsState.configuration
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
