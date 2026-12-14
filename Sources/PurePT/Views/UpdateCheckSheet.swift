import AppKit
import PurePTCore
import SwiftUI

struct UpdateCheckSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      headerSection

      Divider()

      contentSection

      actionButtonsRow
    }
    .padding(20)
    .frame(width: 500)
  }

  private var headerSection: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: headerSymbolName)
        .font(.system(size: 26))
        .foregroundStyle(headerSymbolColor)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 3) {
        Text(headerTitle)
          .font(.title3.weight(.semibold))
        Text(headerSubtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()
    }
  }

  private var headerSymbolName: String {
    switch appState.updateCheckState {
    case .idle, .checking:
      return "arrow.triangle.2.circlepath.circle"
    case .updateAvailable:
      return "arrow.down.circle.fill"
    case .upToDate:
      return "checkmark.seal.fill"
    case .failed:
      return "exclamationmark.triangle.fill"
    }
  }

  private var headerSymbolColor: Color {
    switch appState.updateCheckState {
    case .idle, .checking:
      return .accentColor
    case .updateAvailable:
      return .accentColor
    case .upToDate:
      return .green
    case .failed:
      return .orange
    }
  }

  private var headerTitle: String {
    switch appState.updateCheckState {
    case .idle, .checking:
      return L10n.string("Checking for Updates...")
    case .updateAvailable(let info):
      return L10n.format("PurePT %@ is Available", info.latestVersion.description)
    case .upToDate:
      return L10n.string("PurePT is Up to Date")
    case .failed:
      return L10n.string("Update Check Failed")
    }
  }

  private var headerSubtitle: String {
    switch appState.updateCheckState {
    case .idle, .checking:
      return L10n.format(
        "Current version: %@ (build %@)",
        appState.currentAppVersion,
        appState.currentAppBuildNumber
      )
    case .updateAvailable(let info):
      return L10n.format(
        "You have %@ · Latest is %@",
        info.currentVersion.description,
        info.latestVersion.description
      )
    case .upToDate(let currentVersion, _):
      return L10n.format("Version %@ is the latest published release.", currentVersion.description)
    case .failed:
      return L10n.format(
        "Current version: %@ (build %@)",
        appState.currentAppVersion,
        appState.currentAppBuildNumber
      )
    }
  }

  @ViewBuilder
  private var contentSection: some View {
    switch appState.updateCheckState {
    case .idle, .checking:
      HStack(spacing: 10) {
        ProgressView()
          .controlSize(.small)
        Text("Checking GitHub Releases for updates...")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, alignment: .leading)

    case .updateAvailable(let info):
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Text(info.releaseName)
            .font(.subheadline.weight(.semibold))
          Spacer()
          if let publishedAt = info.publishedAt {
            Text(publishedAt.formatted(date: .abbreviated, time: .omitted))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Button {
            openHTTPSURL(info.releasePageURL)
          } label: {
            Label("View Release Notes", systemImage: "arrow.up.right.square")
              .font(.caption)
          }
          .buttonStyle(.link)
        }

        ScrollView {
          Text(
            info.releaseNotes.isEmpty
              ? L10n.string("No release notes provided.")
              : info.releaseNotes
          )
          .font(.callout)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
        }
        .frame(minHeight: 110, maxHeight: 200)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
      }

    case .upToDate:
      Text("You are already running the latest release of PurePT.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)

    case .failed(let message):
      Text(message)
        .font(.callout)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.orange.opacity(0.1))
        )
    }
  }

  private var actionButtonsRow: some View {
    HStack(spacing: 8) {
      switch appState.updateCheckState {
      case .idle, .checking:
        Spacer()
        Button("Close") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

      case .updateAvailable(let info):
        Button("Skip This Version") {
          appState.skipUpdateVersion(info.latestVersion)
          dismiss()
        }

        Spacer()

        Button("Remind Me Later") {
          appState.remindAboutUpdateLater()
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button("Download Release") {
          openHTTPSURL(info.downloadURL)
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)

      case .upToDate:
        Spacer()
        Button("Close") {
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)

      case .failed:
        Spacer()
        Button("Close") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button("Try Again") {
          Task { await appState.checkForUpdates(presentSheet: true) }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
    }
  }

  private func openHTTPSURL(_ url: URL) {
    guard url.scheme?.lowercased() == "https" else { return }
    NSWorkspace.shared.open(url)
  }
}
