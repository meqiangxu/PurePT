import PurePTCore
import SwiftUI

/// Presents Free vs Mobile Pro tiers with local test entitlement switching prior to StoreKit 2.
struct MobileEntitlementSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let model: MobileShellModel

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent(L10n.string("Current Tier")) {
            Text(model.purchaseState.displayLabel)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(
                model.hasProAccess
                  ? MobileTheme.successForeground.color(for: colorScheme)
                  : .secondary
              )
          }
          LabeledContent(
            L10n.string("Saved Servers"),
            value: Formatters.count(model.savedServers.count)
          )
        } header: {
          Text(L10n.string("PurePT Mobile Pro"))
        } footer: {
          Text(
            L10n.string(
              "Use this local test entitlement until StoreKit 2 purchase integration is enabled."
            )
          )
        }

        Section(L10n.string("Included in Free")) {
          Label(
            L10n.string("One fully functional Transmission or qBittorrent server"),
            systemImage: "server.rack"
          )
          Label(
            L10n.string("PT Safe Mode, H&R rules, and passkey redaction"),
            systemImage: "lock.shield.fill"
          )
          Label(
            L10n.string("Manual torrent/magnet import, controls, and tracker errors"),
            systemImage: "arrow.up.arrow.down.circle"
          )
        }

        Section(L10n.string("Included in Mobile Pro")) {
          Label(
            L10n.string("Unlimited saved servers across Transmission and qBittorrent"),
            systemImage: "square.stack.3d.up.fill"
          )
          Label(
            L10n.string("Fast server switching and combined transfer list"),
            systemImage: "arrow.left.arrow.right.circle.fill"
          )
          Label(
            L10n.string("If Pro access is revoked, all saved profiles stay intact"),
            systemImage: "checkmark.shield"
          )
        }

        Section {
          Picker(
            L10n.string("Test Entitlement"),
            selection: Binding(
              get: { model.purchaseState },
              set: { model.setPurchaseState($0) }
            )
          ) {
            ForEach(MobilePurchaseState.allCases, id: \.self) { tier in
              Text(tier.displayLabel).tag(tier)
            }
          }
          .pickerStyle(.segmented)
        } header: {
          Text(L10n.string("Test Entitlement"))
        } footer: {
          Text(
            L10n.string(
              "Revoking Pro retains every profile and lets you pick which server stays "
                + "active on Free."
            )
          )
        }
      }
      .navigationTitle(L10n.string("Mobile Pro"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.string("Done")) {
            dismiss()
          }
        }
      }
    }
  }
}
