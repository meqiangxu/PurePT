import PurePTCore
import SwiftUI

/// Presentation mode for `ServerEditorSheet`.
enum ServerEditorPresentation: Identifiable, Equatable {
  case add
  case edit(SavedServerState)
  case replace(SavedServerState)

  var id: String {
    switch self {
    case .add:
      return "add"
    case .edit(let state):
      return "edit-\(state.profile.id.uuidString)"
    case .replace(let state):
      return "replace-\(state.profile.id.uuidString)"
    }
  }

  var title: String {
    switch self {
    case .add: return L10n.string("Add Server")
    case .edit: return L10n.string("Edit Server")
    case .replace: return L10n.string("Replace Server")
    }
  }

  static var credentialStorageFooter: String {
    L10n.string(
      "Passwords stay in this device’s Keychain. Usernames are saved with the server profile."
    )
  }

  var saveButtonTitle: String {
    switch self {
    case .add: return L10n.string("Add Server")
    case .edit: return L10n.string("Save")
    case .replace: return L10n.string("Replace")
    }
  }

  var saveMode: SingleServerSaveMode {
    switch self {
    case .add:
      return .add
    case .edit(let state):
      return .edit(existingID: state.profile.id)
    case .replace(let state):
      return .replace(existingID: state.profile.id)
    }
  }

  var expectedProfile: ServerProfile? {
    switch self {
    case .add: return nil
    case .edit(let state), .replace(let state): return state.profile
    }
  }

  var initialDraft: ServerEndpointDraft {
    switch self {
    case .add, .replace:
      return ServerEndpointDraft()
    case .edit(let state):
      return ServerEndpointDraft(
        editing: state.profile,
        hasStoredPassword: state.hasStoredPassword
      )
    }
  }
}

/// Visual tone for the PT Safe Mode assessment shown in `ServerEditorSheet`.
enum ServerEditorPTSafeTone: Equatable, Sendable {
  case verified
  case warning
  case unavailable
}

/// Presentation data mapping a `PTSafeModeAssessment` to the server editor test summary.
struct ServerEditorPTSafePresentation: Equatable, Sendable {
  let badgeTitle: String
  let symbolName: String
  let tone: ServerEditorPTSafeTone
  let detailText: String?

  init(assessment: PTSafeModeAssessment) {
    badgeTitle = assessment.badgeTitle
    symbolName = assessment.symbolName
    switch assessment.state {
    case .verified:
      tone = .verified
      detailText = nil
    case .unsafe:
      tone = .warning
      detailText = assessment.explanation
    case .unavailable:
      tone = .unavailable
      detailText = assessment.explanation
    }
  }
}

/// Modal form for adding, testing, editing, or replacing the single configured server.
struct ServerEditorSheet: View {
  enum Field: Hashable {
    case host
    case username
    case password
  }

  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @FocusState private var focusedField: Field?

  @State private var draft: ServerEndpointDraft
  @State private var isTesting = false
  @State private var isSaving = false
  @State private var feedbackGeneration: UInt64 = 0
  @State private var testSummary: ServerConnectionTestSummary?
  @State private var validationMessage: String?
  @State private var persistenceMessage: String?
  @State private var diagnosis: ServerConnectionDiagnosis?
  @State private var showProRequired = false

  let presentation: ServerEditorPresentation
  let model: MobileShellModel
  let onOpenProOptions: (() -> Void)?

  init(
    presentation: ServerEditorPresentation,
    model: MobileShellModel,
    onOpenProOptions: (() -> Void)? = nil
  ) {
    self.presentation = presentation
    self.model = model
    self.onOpenProOptions = onOpenProOptions
    self._draft = State(initialValue: presentation.initialDraft)
  }

  var body: some View {
    NavigationStack {
      Form {
        engineSection
        endpointSection
        authenticationSection
        testSection
      }
      .disabled(isSaving)
      .navigationTitle(presentation.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) {
            dismiss()
          }
          .disabled(isSaving)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(presentation.saveButtonTitle) {
            Task {
              await save()
            }
          }
          .disabled(isBusy)
        }
      }
    }
    .interactiveDismissDisabled(isSaving)
  }

  private var isBusy: Bool {
    isTesting || isSaving
  }

  private var isEditingExistingWithPassword: Bool {
    if case .edit = presentation {
      return draft.hasStoredPassword
    }
    return false
  }

  private var engineSection: some View {
    Section(L10n.string("Engine")) {
      Picker(
        L10n.string("Backend"),
        selection: Binding(
          get: { draft.engine },
          set: { newEngine in
            draft.applyEngineChange(newEngine)
            clearFeedback()
          }
        )
      ) {
        ForEach(EngineKind.allCases) { engine in
          Text(engine.displayName).tag(engine)
        }
      }
      .pickerStyle(.segmented)
    }
  }

  private var endpointSection: some View {
    Section {
      TextField(L10n.string("Server Name (Optional)"), text: $draft.name)
        .textInputAutocapitalization(.words)
        .autocorrectionDisabled()

      TextField(L10n.string("Host, LAN IP, Tailscale, or Domain"), text: $draft.host)
        .focused($focusedField, equals: .host)
        .keyboardType(.URL)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: draft.host) { _, _ in
          draft.ingestPastedURLIfNeeded()
          clearFeedback()
        }

      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center) {
        Text(L10n.string("Port"))
        if !dynamicTypeSize.isAccessibilitySize {
          Spacer()
        }
        TextField(L10n.string("Port"), text: $draft.portText)
          .keyboardType(.numberPad)
          .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
          .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 100)
          .onChange(of: draft.portText) { _, _ in
            clearFeedback()
          }
      }

      TextField(
        draft.engine == .transmission ? "/transmission/rpc" : L10n.string("/api/v2 or /qbit"),
        text: $draft.basePath
      )
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .onChange(of: draft.basePath) { _, _ in
        clearFeedback()
      }

      Toggle(
        L10n.string("Use HTTPS"),
        isOn: Binding(
          get: { draft.useHTTPS },
          set: { enabled in
            draft.applyHTTPSChange(enabled)
            clearFeedback()
          }
        )
      )

      if let preview = draft.redactedEndpointPreview {
        VStack(alignment: .leading, spacing: 4) {
          MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center) {
            Text(L10n.string("Endpoint Preview"))
              .font(.caption)
              .foregroundStyle(.secondary)
            if !dynamicTypeSize.isAccessibilitySize {
              Spacer()
            }
            Text(draft.endpointScope.displayLabel)
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.secondary.opacity(0.15), in: Capsule())
          }
          Text(preview)
            .font(.caption.monospaced())
            .foregroundStyle(.primary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    } header: {
      Text(L10n.string("Server"))
    } footer: {
      Text(
        L10n.string(
          "Supports LAN IPs, Tailscale (100.x.y.z or *.ts.net), and HTTPS reverse proxies "
            + "with custom ports and base paths. Certificate validation always stays enabled."
        )
      )
    }
  }

  private var authenticationSection: some View {
    Section {
      TextField(L10n.string("Username"), text: $draft.username)
        .focused($focusedField, equals: .username)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: draft.username) { _, _ in
          clearFeedback()
        }

      if isEditingExistingWithPassword {
        Picker(L10n.string("Saved Password"), selection: $draft.credentialMode) {
          Text(L10n.string("Keep")).tag(DraftCredentialMode.keepExisting)
          Text(L10n.string("Replace")).tag(DraftCredentialMode.replace)
          Text(L10n.string("Remove")).tag(DraftCredentialMode.clear)
        }
        .pickerStyle(.segmented)
        .onChange(of: draft.credentialMode) { _, _ in
          clearFeedback()
        }
      }

      if !isEditingExistingWithPassword || draft.credentialMode == .replace {
        SecureField(
          isEditingExistingWithPassword ? L10n.string("New Password") : L10n.string("Password"),
          text: $draft.password
        )
        .focused($focusedField, equals: .password)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: draft.password) { _, _ in
          clearFeedback()
        }
      }
    } header: {
      Text(L10n.string("Credentials (Optional)"))
    } footer: {
      Label(
        ServerEditorPresentation.credentialStorageFooter,
        systemImage: "key.fill"
      )
    }
  }

  private var testSection: some View {
    Section(L10n.string("Connectivity")) {
      Button {
        Task {
          await runTest()
        }
      } label: {
        HStack {
          if isTesting || isSaving {
            ProgressView()
              .padding(.trailing, 4)
          } else {
            Image(systemName: "network")
          }
          Text(isSaving ? L10n.string("Verifying & Saving...") : L10n.string("Test Connection"))
        }
      }
      .disabled(isBusy)

      if let validationMessage {
        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.footnote)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }

      if let persistenceMessage {
        Label(persistenceMessage, systemImage: "externaldrive.badge.exclamationmark")
          .font(.footnote)
          .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }

      if showProRequired, let onOpenProOptions {
        Button {
          dismiss()
          onOpenProOptions()
        } label: {
          Label(L10n.string("View Mobile Pro Options"), systemImage: "star.circle.fill")
        }
        .buttonStyle(.borderedProminent)
      }

      if let testSummary {
        let ptSafe = ServerEditorPTSafePresentation(assessment: testSummary.ptSafeAssessment)
        VStack(alignment: .leading, spacing: 6) {
          Label(L10n.string("Connection Verified"), systemImage: "checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
          LabeledContent(L10n.string("Version"), value: testSummary.daemonVersion)
            .font(.footnote)
          LabeledContent(L10n.string("PT Safe")) {
            MobileLabeledStatusValue(ptSafe.badgeTitle, systemImage: ptSafe.symbolName)
              .foregroundStyle(ptSafeForegroundColor(for: ptSafe.tone))
              .fixedSize(horizontal: false, vertical: true)
          }
          .font(.footnote)
          if let detailText = ptSafe.detailText {
            Text(detailText)
              .font(.caption)
              .foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
          }
          LabeledContent(
            L10n.string("Active Torrents"),
            value: Formatters.count(testSummary.activeTorrentCount)
          )
          .font(.footnote)
        }
      }

      if let diagnosis {
        ConnectionDiagnosisCard(
          diagnosis: diagnosis,
          onRetry: {
            Task {
              await runTest()
            }
          },
          onEditServer: {
            focusedField = .host
          },
          onEditCredentials: {
            if isEditingExistingWithPassword && draft.credentialMode == .keepExisting {
              draft.credentialMode = .replace
            }
            focusedField = draft.username.isEmpty ? .username : .password
          }
        )
      }
    }
  }

  private func ptSafeForegroundColor(for tone: ServerEditorPTSafeTone) -> Color {
    switch tone {
    case .verified:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .warning:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .unavailable:
      return .secondary
    }
  }

  private func clearFeedback() {
    feedbackGeneration &+= 1
    testSummary = nil
    validationMessage = nil
    persistenceMessage = nil
    diagnosis = nil
    showProRequired = false
  }

  private func runTest() async {
    clearFeedback()
    let generation = feedbackGeneration
    isTesting = true
    defer { isTesting = false }

    let result = await model.testDraftConnection(
      draft, mode: presentation.saveMode, expectedProfile: presentation.expectedProfile)
    guard generation == feedbackGeneration else { return }
    switch result {
    case .success(let summary):
      testSummary = summary
    case .failure(let error):
      applyError(error)
    }
  }

  private func save() async {
    clearFeedback()
    isSaving = true
    defer { isSaving = false }

    let result = await model.saveServer(
      draft: draft,
      mode: presentation.saveMode,
      expectedProfile: presentation.expectedProfile,
      verifyConnection: true
    )
    switch result {
    case .success:
      dismiss()
    case .failure(let error):
      applyError(error)
    }
  }

  private func applyError(_ error: SingleServerSaveError) {
    switch error {
    case .validation(let validationError):
      validationMessage = validationError.localizedDescription
    case .connectionFailed(let failureDiagnosis):
      diagnosis = failureDiagnosis
    case .persistenceFailed(let detail):
      persistenceMessage = detail
    case .proRequired:
      validationMessage = SingleServerSaveError.proRequired.localizedDescription
      showProRequired = true
    }
  }
}
