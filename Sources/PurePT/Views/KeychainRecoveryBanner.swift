import PurePTCore
import SwiftUI

/// Displays a concise summary when any server, RSS feed, or push channel needs Keychain recovery.
struct KeychainRecoveryBanner: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    if appState.hasKeychainRecoveryIssues {
      HStack(spacing: 10) {
        Image(systemName: "key.slash.fill")
          .foregroundStyle(.orange)
        Text(bannerMessage)
          .font(.callout)
          .lineLimit(2)
        Spacer()
        Button(L10n.string("Retry Access")) {
          appState.retryAllKeychainCredentialAccess()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        Button(L10n.string("Review & Fix…")) {
          appState.isKeychainRecoverySheetPresented = true
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(Color.orange.opacity(0.12))
      .overlay(alignment: .bottom) {
        Divider()
      }
    }
  }

  private var bannerMessage: String {
    let count = appState.keychainRecoveryIssueCount
    if count == 1 {
      return L10n.string(
        "One saved secret could not be read from Keychain. Automatic polling for that item is "
          + "paused."
      )
    }
    return L10n.format(
      "%lld saved secrets could not be read from Keychain. Automatic polling for affected items "
        + "is paused.",
      Int64(count)
    )
  }
}
