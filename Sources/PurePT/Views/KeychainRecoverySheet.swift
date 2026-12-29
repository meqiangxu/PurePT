import PurePTCore
import SwiftUI

/// Lists affected Keychain items by domain and provides explicit retry or replacement actions.
struct KeychainRecoverySheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var serverPasswords: [UUID: String] = [:]
  @State private var rssReplacementURLs: [UUID: String] = [:]
  @State private var expandedReplacementIDs: Set<UUID> = []
  @State private var editingPushChannel: PushChannelConfig?
  @State private var statusMessage: String?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.string("Keychain Access Recovery"))
            .font(.title3.weight(.semibold))
          Text(
            L10n.string(
              "PurePT keeps your settings intact and pauses only affected items. Retry access "
                + "or explicitly replace unreadable secrets."
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Button(L10n.string("Retry All")) {
          statusMessage = nil
          appState.retryAllKeychainCredentialAccess()
        }
        .buttonStyle(.bordered)
        .disabled(!appState.hasKeychainRecoveryIssues)
      }
      .padding(16)

      Divider()

      if !appState.hasKeychainRecoveryIssues {
        ContentUnavailableView(
          L10n.string("All Keychain Secrets Accessible"),
          systemImage: "checkmark.shield.fill",
          description: Text(
            L10n.string("No server, RSS feed, or push channel has an unresolved Keychain error.")
          )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          if !appState.serverCredentialFailures.isEmpty {
            Section(L10n.string("Servers")) {
              ForEach(affectedServers) { profile in
                if let failure = appState.serverCredentialFailures[profile.id] {
                  serverRow(profile: profile, failure: failure)
                }
              }
            }
          }

          if !appState.rssCredentialFailures.isEmpty {
            Section(L10n.string("RSS Feeds")) {
              ForEach(affectedFeeds) { feed in
                if let failure = appState.rssCredentialFailures[feed.id] {
                  rssRow(feed: feed, failure: failure)
                }
              }
            }
          }

          if !appState.pushCredentialFailures.isEmpty {
            Section(L10n.string("Push Channels")) {
              ForEach(affectedPushChannels) { channel in
                if let failure = appState.pushCredentialFailures[channel.id] {
                  pushRow(channel: channel, failure: failure)
                }
              }
            }
          }
        }
      }

      if let statusMessage {
        Divider()
        Text(statusMessage)
          .font(.caption)
          .foregroundStyle(.orange)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
      }

      Divider()

      HStack {
        Spacer()
        Button(L10n.string("Done")) {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(.borderedProminent)
      }
      .padding(16)
    }
    .frame(width: 620, height: 480)
    .sheet(item: $editingPushChannel) { channel in
      PushChannelEditorSheet(existingChannel: channel)
        .environment(appState)
    }
  }

  private var affectedServers: [ServerProfile] {
    appState.profiles.filter { appState.serverCredentialFailures[$0.id] != nil }
  }

  private var affectedFeeds: [RSSFeed] {
    appState.rssFeeds.filter { appState.rssCredentialFailures[$0.id] != nil }
  }

  private var affectedPushChannels: [PushChannelConfig] {
    appState.pushNotificationSettings.channels.filter {
      appState.pushCredentialFailures[$0.id] != nil
    }
  }

  private func failureBadge(_ kind: KeychainAccessFailureKind) -> some View {
    let label: String
    switch kind {
    case .denied:
      label = L10n.string("Access Denied")
    case .locked:
      label = L10n.string("Keychain Locked")
    case .cancelled:
      label = L10n.string("Prompt Cancelled")
    case .invalidData:
      label = L10n.string("Invalid Data")
    case .other:
      label = L10n.string("Keychain Error")
    }
    return Text(label)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(Color.orange.opacity(0.18), in: Capsule())
      .foregroundStyle(.orange)
  }

  private func serverRow(profile: ServerProfile, failure: KeychainAccessFailure) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(profile.name)
              .font(.body.weight(.medium))
            failureBadge(failure.kind)
          }
          Text(failure.redactedMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Spacer()
        Button(L10n.string("Retry Access")) {
          statusMessage = nil
          _ = appState.retryServerCredentialAccess(for: profile.id)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        Button(L10n.string("Replace")) {
          toggleReplacement(for: profile.id)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if expandedReplacementIDs.contains(profile.id) {
        HStack(spacing: 8) {
          SecureField(
            L10n.string("New RPC password"),
            text: Binding(
              get: { serverPasswords[profile.id] ?? "" },
              set: { serverPasswords[profile.id] = $0 }
            )
          )
          .textFieldStyle(.roundedBorder)
          Button(L10n.string("Save Replacement")) {
            let newPassword = serverPasswords[profile.id] ?? ""
            let result = appState.replaceServerPassword(newPassword, for: profile.id)
            if case .failed(let message) = result {
              statusMessage = message
            } else {
              serverPasswords.removeValue(forKey: profile.id)
              expandedReplacementIDs.remove(profile.id)
              statusMessage = nil
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled((serverPasswords[profile.id] ?? "").isEmpty)
        }
      }
    }
    .padding(.vertical, 4)
  }

  private func rssRow(feed: RSSFeed, failure: KeychainAccessFailure) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(feed.name)
              .font(.body.weight(.medium))
            failureBadge(failure.kind)
          }
          Text(failure.redactedMessage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Spacer()
        Button(L10n.string("Retry Access")) {
          statusMessage = nil
          _ = appState.retryRSSFeedCredentialAccess(for: feed.id)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        Button(L10n.string("Replace")) {
          toggleReplacement(for: feed.id)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if expandedReplacementIDs.contains(feed.id) {
        HStack(spacing: 8) {
          SecureField(
            L10n.string("New RSS feed URL"),
            text: Binding(
              get: { rssReplacementURLs[feed.id] ?? "" },
              set: { rssReplacementURLs[feed.id] = $0 }
            )
          )
          .textFieldStyle(.roundedBorder)
          Button(L10n.string("Save Replacement")) {
            let newURL = rssReplacementURLs[feed.id] ?? ""
            if appState.saveRSSFeed(feed, rawURL: newURL) {
              rssReplacementURLs.removeValue(forKey: feed.id)
              expandedReplacementIDs.remove(feed.id)
              statusMessage = nil
            } else {
              statusMessage = L10n.string("Enter a valid http:// or https:// RSS feed URL.")
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(
            (rssReplacementURLs[feed.id] ?? "")
              .trimmingCharacters(in: .whitespacesAndNewlines)
              .isEmpty
          )
        }
      }
    }
    .padding(.vertical, 4)
  }

  private func pushRow(
    channel: PushChannelConfig,
    failure: KeychainAccessFailure
  ) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(channel.name)
            .font(.body.weight(.medium))
          failureBadge(failure.kind)
        }
        Text(failure.redactedMessage)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      Spacer()
      Button(L10n.string("Retry Access")) {
        statusMessage = nil
        _ = appState.retryPushChannelCredentialAccess(for: channel.id)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      Button(L10n.string("Replace…")) {
        editingPushChannel = channel
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(.vertical, 4)
  }

  private func toggleReplacement(for id: UUID) {
    if expandedReplacementIDs.contains(id) {
      expandedReplacementIDs.remove(id)
    } else {
      expandedReplacementIDs.insert(id)
    }
  }
}
