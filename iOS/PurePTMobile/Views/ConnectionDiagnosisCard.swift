import PurePTCore
import SwiftUI
import UIKit

/// Actionable, redacted diagnosis card for connectivity test and save failures.
struct ConnectionDiagnosisCard: View {
  @Environment(\.openURL) private var openURL

  let diagnosis: ServerConnectionDiagnosis
  let onRetry: () -> Void
  let onEditServer: (() -> Void)?
  let onEditCredentials: (() -> Void)?

  init(
    diagnosis: ServerConnectionDiagnosis,
    onRetry: @escaping () -> Void,
    onEditServer: (() -> Void)? = nil,
    onEditCredentials: (() -> Void)? = nil
  ) {
    self.diagnosis = diagnosis
    self.onRetry = onRetry
    self.onEditServer = onEditServer
    self.onEditCredentials = onEditCredentials
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label {
        Text(diagnosis.title)
          .font(.subheadline.weight(.semibold))
      } icon: {
        Image(systemName: iconName)
          .foregroundStyle(iconColor)
      }

      Text(diagnosis.message)
        .font(.footnote)
        .foregroundStyle(.primary)

      if let note = diagnosis.certificateValidationNote {
        Label(note, systemImage: "lock.shield.fill")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if !diagnosis.recoverySteps.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(diagnosis.recoverySteps.enumerated()), id: \.offset) { _, step in
            HStack(alignment: .top, spacing: 6) {
              Text("•")
                .foregroundStyle(.secondary)
              Text(step)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      if !diagnosis.detail.isEmpty {
        Text(diagnosis.detail)
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
      }

      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          recoveryButtons
        }
        VStack(alignment: .leading, spacing: 8) {
          recoveryButtons
        }
      }
      .padding(.top, 2)
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var recoveryButtons: some View {
    Button(L10n.string("Retry Test"), action: onRetry)
      .buttonStyle(.borderedProminent)
      .controlSize(.small)

    if diagnosis.actions.contains(.openSystemSettings),
      let settingsURL = URL(string: UIApplication.openSettingsURLString)
    {
      Button(L10n.string("Open Settings")) {
        openURL(settingsURL)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }

    if diagnosis.actions.contains(.editCredentials), let onEditCredentials {
      Button(L10n.string("Edit Credentials"), action: onEditCredentials)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    if diagnosis.actions.contains(.editServer), let onEditServer {
      Button(L10n.string("Edit Server"), action: onEditServer)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
  }

  private var iconName: String {
    switch diagnosis.kind {
    case .localNetworkPermissionDenied:
      return "wifi.exclamationmark"
    case .invalidCredentials:
      return "key.slash"
    case .accessForbidden:
      return "hand.raised.slash"
    case .certificateFailure:
      return "lock.slash"
    case .timeout:
      return "clock.badge.exclamationmark"
    case .unreachableHost:
      return "network.slash"
    case .invalidEndpoint:
      return "link.badge.plus"
    case .daemonError, .unknown:
      return "exclamationmark.triangle.fill"
    }
  }

  private var iconColor: Color {
    switch diagnosis.kind {
    case .certificateFailure, .accessForbidden, .invalidCredentials:
      return .red
    case .localNetworkPermissionDenied, .timeout, .unreachableHost, .invalidEndpoint:
      return .orange
    case .daemonError, .unknown:
      return .red
    }
  }
}
