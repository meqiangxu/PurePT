import PurePTCore
import SwiftUI

struct ServerEndpointsSection: View {
  @Environment(AppState.self) private var appState

  let profile: ServerProfile

  @State private var newLabel = ""
  @State private var newHost = ""
  @State private var newPortText = ""
  @State private var newRPCPath = ""
  @State private var newUseHTTPS = true
  @State private var addErrorMessage: String?
  @State private var isRetrying = false

  private struct SyncTaskKey: Equatable {
    let profileID: UUID
    let fleetMonitoringEnabled: Bool
    let isSelected: Bool
  }

  static func collidingDisplayAddresses(for profile: ServerProfile) -> Set<String> {
    var seen: Set<String> = [profile.primaryEndpoint.displayAddress]
    var duplicates: Set<String> = []
    for endpoint in profile.alternativeEndpoints {
      let address = endpoint.displayAddress
      if !seen.insert(address).inserted {
        duplicates.insert(address)
      }
    }
    return duplicates
  }

  static func formattedAddress(
    for endpoint: ServerEndpoint,
    collidingAddresses: Set<String>
  ) -> String {
    let base = endpoint.displayAddress
    guard collidingAddresses.contains(base) else {
      return SensitiveTextRedactor.redactSensitiveText(base)
    }
    let rawPath = endpoint.rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if rawPath.isEmpty {
      return SensitiveTextRedactor.redactSensitiveText(base)
    }
    let normalizedPath = rawPath.hasPrefix("/") ? rawPath : "/\(rawPath)"
    return SensitiveTextRedactor.redactSensitiveText("\(base)\(normalizedPath)")
  }

  private var records: [UUID: ServerEndpointConnectionRecord] {
    appState.endpointRecords(for: profile.id)
  }

  private var activeEndpoint: ServerEndpoint {
    appState.activeEndpoint(for: profile)
  }

  private var collidingAddresses: Set<String> {
    Self.collidingDisplayAddresses(for: profile)
  }

  private var syncTaskKey: SyncTaskKey {
    SyncTaskKey(
      profileID: profile.id,
      fleetMonitoringEnabled: profile.fleetMonitoringEnabled,
      isSelected: profile.id == appState.selectedProfileID
    )
  }

  private var isHeldAfterRestore: Bool {
    appState.restoreSafetyHold.isProfileHeld(profile.id)
  }

  private var isProbing: Bool {
    appState.isProbingEndpointsForProfileID.contains(profile.id) || isRetrying
  }

  var body: some View {
    Section("Addresses & Failover") {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          Label {
            Text(
              L10n.format(
                "Active address: %@",
                Self.formattedAddress(for: activeEndpoint, collidingAddresses: collidingAddresses)
              )
            )
            .font(.caption.monospacedDigit().weight(.medium))
          } icon: {
            Image(systemName: "network")
          }
          Spacer()
          Button {
            Task {
              isRetrying = true
              defer { isRetrying = false }
              await appState.retryEndpointConnection(for: profile.id)
            }
          } label: {
            if isRetrying {
              ProgressView().controlSize(.small)
            } else {
              Text(L10n.string("Retry Connection"))
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(isProbing || isHeldAfterRestore)
        }

        if isHeldAfterRestore {
          Label(
            L10n.string("Paused after restore. Review connection settings before reconnecting."),
            systemImage: "pause.circle.fill"
          )
          .font(.caption)
          .foregroundStyle(.orange)
        }

        Text(
          L10n.string(
            "Add LAN, VPN, or remote addresses for this same server. Failover stops on "
              + "TLS certificate or authentication errors and never downgrades HTTPS."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      if let confirmation = appState.pendingEndpointConfirmation(for: profile.id) {
        confirmationBanner(confirmation)
      }

      endpointRow(
        endpoint: profile.primaryEndpoint,
        isPrimary: true,
        index: -1,
        totalAlternatives: profile.alternativeEndpoints.count
      )

      ForEach(Array(profile.alternativeEndpoints.enumerated()), id: \.element.id) {
        index, endpoint in
        endpointRow(
          endpoint: endpoint,
          isPrimary: false,
          index: index,
          totalAlternatives: profile.alternativeEndpoints.count
        )
      }

      addEndpointForm
    }
    .onAppear {
      if newPortText.isEmpty {
        newPortText = String(profile.engine.defaultPort)
      }
      if newRPCPath.isEmpty {
        newRPCPath = profile.engine.defaultRPCPath
      }
      newUseHTTPS = profile.useHTTPS
    }
    .task(id: syncTaskKey) {
      await appState.syncFleetEndpointState(for: profile.id)
    }
  }

  private func confirmationBanner(
    _ request: ServerEndpointSwitchConfirmationRequest
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(
        L10n.string("Confirm Server Identity"),
        systemImage: "exclamationmark.shield.fill"
      )
      .font(.caption.weight(.semibold))
      .foregroundStyle(.orange)

      Text(request.reason)
        .font(.caption)

      Text(
        L10n.format(
          "Candidate: %@ · Version %@ · %lld torrent(s)",
          Self.formattedAddress(
            for: request.candidateEndpoint,
            collidingAddresses: collidingAddresses
          ),
          request.candidateVersion.isEmpty ? L10n.string("Unknown") : request.candidateVersion,
          Int64(request.candidateTorrentCount)
        )
      )
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.secondary)

      HStack(spacing: 8) {
        Button(L10n.string("Confirm Switch")) {
          appState.confirmPendingEndpointSwitch(for: profile.id)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)

        Button(L10n.string("Dismiss")) {
          appState.dismissPendingEndpointSwitch(for: profile.id)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
  }

  private func endpointRow(
    endpoint: ServerEndpoint,
    isPrimary: Bool,
    index: Int,
    totalAlternatives: Int
  ) -> some View {
    let isActive = activeEndpoint.id == endpoint.id
    let record = records[endpoint.id]
    let sameOrigin =
      isPrimary || ServerEndpointNormalizer.hasSameOrigin(profile.primaryEndpoint, endpoint)
    let isDowngrade = !isPrimary && profile.useHTTPS && !endpoint.useHTTPS

    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Circle()
          .fill(isActive ? Color.green : Color.secondary.opacity(0.35))
          .frame(width: 7, height: 7)
          .accessibilityHidden(true)

        Text(
          endpoint.label.isEmpty
            ? endpoint.scope.displayLabel
            : endpoint.label
        )
        .font(.caption.weight(.semibold))

        Text(Self.formattedAddress(for: endpoint, collidingAddresses: collidingAddresses))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)

        badge(endpoint.useHTTPS ? "HTTPS" : "HTTP", color: endpoint.useHTTPS ? .green : .secondary)
        badge(endpoint.scope.displayLabel, color: .accentColor)

        if isActive {
          badge(L10n.string("Active"), color: .green)
        }
        if !isPrimary && !endpoint.isEnabled {
          badge(L10n.string("Disabled"), color: .secondary)
        } else if !isPrimary && !endpoint.isApproved {
          badge(L10n.string("Needs Review"), color: .orange)
        }
        if isDowngrade {
          badge(L10n.string("No Auto-Downgrade"), color: .orange)
        }

        Spacer()

        if !isPrimary {
          Button {
            appState.moveAlternativeEndpoint(id: endpoint.id, moveUp: true, for: profile.id)
          } label: {
            Image(systemName: "arrow.up")
          }
          .buttonStyle(.borderless)
          .disabled(index <= 0)
          .accessibilityLabel(L10n.string("Move Endpoint Up"))

          Button {
            appState.moveAlternativeEndpoint(id: endpoint.id, moveUp: false, for: profile.id)
          } label: {
            Image(systemName: "arrow.down")
          }
          .buttonStyle(.borderless)
          .disabled(index >= totalAlternatives - 1)
          .accessibilityLabel(L10n.string("Move Endpoint Down"))
        }

        Button(L10n.string("Test")) {
          Task {
            await appState.testEndpoint(endpoint, for: profile.id)
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(isProbing)

        if !isPrimary {
          Button(role: .destructive) {
            appState.removeAlternativeEndpoint(id: endpoint.id, for: profile.id)
          } label: {
            Image(systemName: "trash")
          }
          .buttonStyle(.borderless)
          .accessibilityLabel(L10n.string("Remove Endpoint"))
        }
      }

      if let record {
        HStack(spacing: 4) {
          Image(
            systemName: record.succeeded
              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(record.succeeded ? .green : .orange)
          Text(
            SensitiveTextRedactor.redactSensitiveText(
              record.redactedMessage
                ?? (record.succeeded ? L10n.string("Connected") : L10n.string("Connection failed."))
            )
          )
          .font(.caption2)
          .foregroundStyle(record.succeeded ? Color.green : Color.secondary)
          Spacer()
          Text(Formatters.absoluteDate(record.timestamp.timeIntervalSince1970))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }

      if !isPrimary {
        HStack(spacing: 12) {
          Toggle(
            L10n.string("Enabled"),
            isOn: Binding(
              get: { endpoint.isEnabled },
              set: { newValue in
                appState.setAlternativeEndpointEnabled(
                  newValue,
                  endpointID: endpoint.id,
                  for: profile.id
                )
              }
            )
          )
          .toggleStyle(.checkbox)
          .font(.caption2)

          Toggle(
            L10n.string("Approved"),
            isOn: Binding(
              get: { endpoint.isApproved },
              set: { newValue in
                appState.setAlternativeEndpointApproval(
                  newValue,
                  allowStoredCredentials: newValue && endpoint.allowStoredCredentials,
                  endpointID: endpoint.id,
                  for: profile.id
                )
              }
            )
          )
          .toggleStyle(.checkbox)
          .font(.caption2)

          if !sameOrigin && endpoint.isApproved {
            Toggle(
              L10n.string("Send saved credentials"),
              isOn: Binding(
                get: { endpoint.allowStoredCredentials },
                set: { newValue in
                  appState.setAlternativeEndpointApproval(
                    true,
                    allowStoredCredentials: newValue,
                    endpointID: endpoint.id,
                    for: profile.id
                  )
                }
              )
            )
            .toggleStyle(.checkbox)
            .font(.caption2)
          }
        }
      }
    }
    .padding(.vertical, 3)
  }

  private var addEndpointForm: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        TextField(
          "",
          text: $newLabel,
          prompt: Text(L10n.string("Label (e.g. VPN)"))
        )
        .textFieldStyle(.roundedBorder)
        .frame(width: 110)

        TextField(
          "",
          text: $newHost,
          prompt: Text("100.64.0.10")
        )
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12, design: .monospaced))

        TextField(
          "",
          text: $newPortText,
          prompt: Text(String(profile.engine.defaultPort))
        )
        .textFieldStyle(.roundedBorder)
        .frame(width: 64)

        Toggle("HTTPS", isOn: $newUseHTTPS)
          .toggleStyle(.checkbox)
          .font(.caption)

        Button(L10n.string("Add")) {
          addAlternativeEndpoint()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(newHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      TextField(
        "",
        text: $newRPCPath,
        prompt: Text(profile.engine.defaultRPCPath)
      )
      .textFieldStyle(.roundedBorder)
      .font(.system(size: 11.5, design: .monospaced))

      if let addErrorMessage {
        Text(addErrorMessage)
          .font(.caption2)
          .foregroundStyle(.red)
      }
    }
    .padding(.top, 4)
  }

  private func addAlternativeEndpoint() {
    addErrorMessage = nil
    let trimmedPort = newPortText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let port = Int(trimmedPort), (1...65535).contains(port) else {
      addErrorMessage = L10n.string("Port must be a number between 1 and 65535.")
      return
    }
    let endpoint = ServerEndpoint(
      label: newLabel,
      host: newHost,
      port: port,
      rpcPath: newRPCPath.isEmpty ? profile.engine.defaultRPCPath : newRPCPath,
      useHTTPS: newUseHTTPS,
      isApproved: false,
      isEnabled: true,
      allowStoredCredentials: false
    )
    if appState.addAlternativeEndpoint(endpoint, for: profile.id) {
      newLabel = ""
      newHost = ""
    } else {
      addErrorMessage = L10n.string("Endpoint is invalid or already exists for this server.")
    }
  }

  private func badge(_ text: String, color: Color) -> some View {
    Text(text)
      .font(.system(size: 9.5, weight: .medium))
      .foregroundStyle(color)
      .padding(.horizontal, 5)
      .padding(.vertical, 1)
      .background(color.opacity(0.12), in: Capsule())
  }
}
