import PurePTCore
import SwiftUI

/// Adaptive iPhone and iPad foundation shell verifying `PurePTCore` linkage and stub injection.
struct MobileShellView: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @State private var selectedSection: ShellSection? = .overview

  let model: MobileShellModel

  enum ShellSection: String, CaseIterable, Identifiable {
    case overview
    case verification

    var id: String { rawValue }

    var title: String {
      switch self {
      case .overview: return "Overview"
      case .verification: return "Core Verification"
      }
    }

    var systemImage: String {
      switch self {
      case .overview: return "shield.checkered"
      case .verification: return "checkmark.seal"
      }
    }
  }

  var body: some View {
    if horizontalSizeClass == .regular {
      NavigationSplitView {
        List(ShellSection.allCases, selection: $selectedSection) { section in
          NavigationLink(value: section) {
            Label(section.title, systemImage: section.systemImage)
          }
        }
        .navigationTitle("PurePT")
      } detail: {
        detailContent(for: selectedSection ?? .overview)
      }
    } else {
      NavigationStack {
        detailContent(for: .overview)
      }
    }
  }

  @ViewBuilder
  private func detailContent(for section: ShellSection) -> some View {
    List {
      if section == .overview || horizontalSizeClass != .regular {
        foundationSection
      }
      resourcesSection
      stubProbeSection
      if section == .overview {
        roadmapSection
      }
    }
    .navigationTitle(horizontalSizeClass == .regular ? section.title : "PurePT")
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

  private var roadmapSection: some View {
    Section("Next Milestones") {
      Label("Server configuration & Keychain (#335)", systemImage: "server.rack")
      Label("Remote transfer list & search (#336)", systemImage: "list.bullet")
      Label("PT Safe Mode & H&R controls (#342)", systemImage: "checkmark.shield")
    }
    .font(.subheadline)
    .foregroundStyle(.secondary)
  }

  private func statusBadge(available: Bool) -> some View {
    Label(
      available ? "Found" : "Missing",
      systemImage: available ? "checkmark.circle.fill" : "xmark.circle.fill"
    )
    .foregroundStyle(available ? .green : .red)
  }
}
