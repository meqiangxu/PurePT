import PurePTCore
import SwiftUI
import UIKit

/// Adaptive iPhone and iPad shell supporting single-server setup and `PurePTCore` diagnostics.
struct MobileShellView: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @State private var selectedSection: ShellSection? = .transfers
  @State private var selectedTab: ShellSection = .transfers
  @State private var editorPresentation: ServerEditorPresentation?
  @State private var isAddTorrentPresented = false
  @State private var removalTarget: UUID?
  @State private var inspectorOwner = MobileShellModel.InspectorOwner()
  @State private var isTaskDetailPresented: Bool = false

  let model: MobileShellModel

  enum ShellSection: String, CaseIterable, Identifiable {
    case transfers
    case safety
    case server
    case verification

    var id: String { rawValue }

    var title: String {
      switch self {
      case .transfers: return L10n.string("Transfers")
      case .safety: return L10n.string("Safety")
      case .server: return "Server"
      case .verification: return "Diagnostics"
      }
    }

    var systemImage: String {
      switch self {
      case .transfers: return "arrow.up.arrow.down.circle"
      case .safety: return "lock.shield"
      case .server: return "server.rack"
      case .verification: return "checkmark.seal"
      }
    }
  }

  var body: some View {
    Group {
      if horizontalSizeClass == .regular {
        NavigationSplitView {
          List(ShellSection.allCases, selection: $selectedSection) { section in
            NavigationLink(value: section) {
              Label(section.title, systemImage: section.systemImage)
            }
          }
          .navigationTitle("PurePT")
        } detail: {
          NavigationStack {
            detailContent(for: selectedSection ?? .transfers)
          }
        }
      } else {
        TabView(selection: $selectedTab) {
          ForEach(ShellSection.allCases) { section in
            NavigationStack {
              detailContent(for: section)
            }
            .tabItem {
              Label(section.title, systemImage: section.systemImage)
            }
            .tag(section)
          }
        }
      }
    }
    .sheet(item: $editorPresentation) { presentation in
      ServerEditorSheet(presentation: presentation, model: model)
    }
    .sheet(isPresented: $isAddTorrentPresented) {
      if let saved = model.savedServer {
        AddTorrentSheet(
          profile: saved.profile,
          redactedEndpoint: saved.redactedEndpoint,
          coordinator: model.makeImportCoordinator(),
          onCompleted: { outcome in
            switch outcome {
            case .added, .uncertainAfterConnectionLoss, .unconfirmedUpload:
              Task {
                await model.transferBrowser.refreshNow(forceFullSync: true)
              }
            case .duplicate, .cancelled:
              break
            }
          }
        )
      }
    }
    .sheet(
      isPresented: $isTaskDetailPresented,
      onDismiss: {
        model.dismissInspector(owner: inspectorOwner)
      }
    ) {
      TaskDetailView(controller: model.taskController)
    }
    .confirmationDialog(
      L10n.string("Remove Saved Server?"),
      isPresented: Binding(
        get: { removalTarget != nil },
        set: { if !$0 { removalTarget = nil } }
      ),
      titleVisibility: .visible,
      presenting: removalTarget
    ) { confirmedID in
      Button(L10n.string("Remove Server & Credentials"), role: .destructive) {
        model.removeSavedServer(confirmedID: confirmedID)
      }
      Button(L10n.string("Cancel"), role: .cancel) {}
    } message: { _ in
      Text(
        L10n.string(
          "This removes the saved server configuration and deletes only its stored password from "
            + "this device's Keychain."
        )
      )
    }
    .alert(
      L10n.string("Action Failed"),
      isPresented: Binding(
        get: { model.lastActionError != nil },
        set: { presented in
          if !presented {
            model.clearLastActionError()
          }
        }
      )
    ) {
      Button("OK", role: .cancel) {
        model.clearLastActionError()
      }
    } message: {
      Text(model.lastActionError ?? "")
    }
  }

  @ViewBuilder
  private func detailContent(for section: ShellSection) -> some View {
    switch section {
    case .transfers:
      TransferBrowserView(
        browser: model.transferBrowser,
        ptSafeAssessment: model.ptSafeAssessment,
        onAddServer: {
          editorPresentation = .add
        },
        onAddTransfer: {
          isAddTorrentPresented = true
        },
        onOpenServerSettings: {
          selectedSection = .server
          selectedTab = .server
        },
        onOpenSafety: {
          selectedSection = .safety
          selectedTab = .safety
        },
        onEnforcePTSafeMode: {
          Task {
            await model.enforcePTSafeModeNow()
          }
        },
        canInspectTask: model.inspectorOwner == nil && !model.taskController.isCommandPending,
        onInspectTask: { torrentID in
          if model.inspectTask(torrentID: torrentID, owner: inspectorOwner) {
            isTaskDetailPresented = true
          }
        }
      )
    case .safety:
      SafetySettingsView(model: model)
    case .server:
      List {
        serverSection
      }
      .navigationTitle(section.title)
    case .verification:
      List {
        foundationSection
        sanitizedDiagnosticsSection
        resourcesSection
        stubProbeSection
      }
      .navigationTitle(section.title)
    }
  }

  @ViewBuilder
  private var serverSection: some View {
    if let storeLoadError = model.storeLoadError {
      Section("Storage Error") {
        Label(storeLoadError, systemImage: "exclamationmark.triangle.fill")
          .font(.footnote)
          .foregroundStyle(.red)
        Button(L10n.string("Retry Loading Server")) {
          model.reloadSavedServer()
        }
      }
    }

    if let saved = model.savedServer {
      Section("Connected Server") {
        LabeledContent("Name", value: saved.profile.name)
        LabeledContent("Engine", value: saved.profile.engine.displayName)
        LabeledContent("Endpoint") {
          Text(saved.redactedEndpoint)
            .font(.caption.monospaced())
            .multilineTextAlignment(.trailing)
            .textSelection(.enabled)
        }
        LabeledContent(
          "Network",
          value: ServerEndpointScope.classify(host: saved.profile.host).displayLabel
        )
        LabeledContent(
          L10n.string("Username"),
          value: saved.profile.username.isEmpty ? "None" : saved.profile.username
        )
        LabeledContent("Keychain") {
          Label(
            saved.hasStoredPassword ? "Password Stored" : "No Password",
            systemImage: saved.hasStoredPassword ? "key.fill" : "key"
          )
          .foregroundStyle(saved.hasStoredPassword ? .green : .secondary)
        }
        if let warning = saved.credentialLoadWarning {
          Label(warning, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
        }
      }

      Section("Connection Status") {
        Button {
          Task {
            await model.testSavedServerConnection()
          }
        } label: {
          Label(L10n.string("Test Connection"), systemImage: "network")
        }
        .disabled(model.serverTestState == .testing)

        switch model.serverTestState {
        case .idle:
          Text("Tap Test Connection to verify reachability and credentials.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        case .testing:
          HStack(spacing: 8) {
            ProgressView()
            Text("Testing connection...")
              .foregroundStyle(.secondary)
          }
        case .succeeded(let summary):
          LabeledContent("Status") {
            Label("Connected", systemImage: "checkmark.circle.fill")
              .foregroundStyle(.green)
          }
          LabeledContent("Version", value: summary.daemonVersion)
          LabeledContent("PT Safe") {
            Label(
              model.ptSafeAssessment.badgeTitle,
              systemImage: model.ptSafeAssessment.symbolName
            )
            .foregroundStyle(
              model.ptSafeAssessment.isVerified
                ? .green : (model.ptSafeAssessment.isUnsafe ? .orange : .secondary)
            )
          }
          LabeledContent("Active Torrents", value: "\(summary.activeTorrentCount)")
        case .failed(let diagnosis):
          ConnectionDiagnosisCard(
            diagnosis: diagnosis,
            onRetry: {
              Task {
                await model.testSavedServerConnection()
              }
            },
            onEditServer: {
              editorPresentation = .edit(saved)
            },
            onEditCredentials: {
              editorPresentation = .edit(saved)
            }
          )
        }
      }

      Section("Manage Server") {
        Button {
          editorPresentation = .edit(saved)
        } label: {
          Label(L10n.string("Edit Server"), systemImage: "pencil")
        }
        Button {
          editorPresentation = .replace(saved)
        } label: {
          Label(L10n.string("Replace Server"), systemImage: "arrow.triangle.2.circlepath")
        }
        Button(role: .destructive) {
          removalTarget = saved.profile.id
        } label: {
          Label(L10n.string("Remove Server"), systemImage: "trash")
        }
      }
    } else if model.storeLoadError == nil {
      Section("Direct Server Connection") {
        VStack(alignment: .leading, spacing: 8) {
          Label("No Server Configured", systemImage: "server.rack")
            .font(.headline)
          Text(
            "Connect directly to one Transmission or qBittorrent server over LAN, Tailscale, "
              + "or an HTTPS reverse proxy. No Mac app, account, or iCloud is required."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
          Button {
            editorPresentation = .add
          } label: {
            Label(L10n.string("Add Server"), systemImage: "plus.circle.fill")
          }
          .buttonStyle(.borderedProminent)
          .padding(.top, 4)
        }
        .padding(.vertical, 6)
      }
    }
  }

  private var foundationSection: some View {
    Section("Foundation Shell") {
      LabeledContent("Version", value: model.appVersion)
      LabeledContent("Platform", value: model.operatingSystemName)
      LabeledContent("PT Safe Mode") {
        Label(
          model.ptSafeModeEnabled ? "Enabled" : "Disabled",
          systemImage: model.ptSafeModeEnabled ? "lock.shield.fill" : "exclamationmark.shield"
        )
        .foregroundStyle(model.ptSafeModeEnabled ? .green : .orange)
      }
      LabeledContent(
        "Backend Mode",
        value: model.usesStubBackend ? "Stub (No Credentials)" : "Live (Ready)"
      )
    }
  }

  private var sanitizedDiagnosticsSection: some View {
    let summary = model.sanitizedDiagnostics.formattedSummary
    return Section(L10n.string("Sanitized Diagnostics")) {
      Text(summary)
        .font(.caption2.monospaced())
        .textSelection(.enabled)
      Button {
        UIPasteboard.general.string = summary
      } label: {
        Label(L10n.string("Copy Sanitized Diagnostics"), systemImage: "doc.on.doc")
      }
    }
  }

  private var resourcesSection: some View {
    Section("PurePTCore Resources") {
      LabeledContent("Localization Catalog") {
        statusBadge(available: model.resourceStatus.catalogFound)
      }
      LabeledContent("Tracker Error Dictionary") {
        statusBadge(available: model.resourceStatus.trackerDictionaryFound)
      }
      LabeledContent(
        "Dictionary Entries",
        value: "\(model.resourceStatus.trackerErrorEntryCount)"
      )
      LabeledContent(
        "Sample Localized Label",
        value: model.resourceStatus.localizedPTSafeLabel
      )
      Button("Re-check Core Resources") {
        model.refreshResourceStatus()
      }
    }
  }

  private var stubProbeSection: some View {
    Section("Stubbed Backend Check") {
      Button {
        Task {
          await model.runStubVerificationProbe()
        }
      } label: {
        Label("Run Stubbed Backend Probe", systemImage: "network")
      }
      .disabled(model.probeState == .probing)

      switch model.probeState {
      case .idle:
        Text("Runs a local, credential-free backend request through TorrentBackend.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      case .probing:
        HStack(spacing: 8) {
          ProgressView()
          Text("Probing stubbed backend...")
            .foregroundStyle(.secondary)
        }
      case .succeeded(let summary):
        LabeledContent("Server", value: summary.serverName)
        LabeledContent("Engine", value: summary.engineName)
        LabeledContent("Version", value: summary.daemonVersion)
        LabeledContent("Active Torrents", value: "\(summary.activeTorrentCount)")
        LabeledContent("Daemon PT Safe", value: summary.isPTSafe ? "Yes" : "No")
        if summary.usedStubBackend {
          Text("Verified using StubTorrentBackend (no network credentials used).")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      case .failed(let message):
        Text(message)
          .font(.footnote)
          .foregroundStyle(.red)
      }
    }
  }

  private func statusBadge(available: Bool) -> some View {
    Label(
      available ? "Found" : "Missing",
      systemImage: available ? "checkmark.circle.fill" : "xmark.circle.fill"
    )
    .foregroundStyle(available ? .green : .red)
  }
}
